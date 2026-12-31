// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/tasks/common/{problemMatcher,problemCollectors}.ts (MIT)
// Reads the output of a task line by line and hands the problems in it to the marker service.
package wb_terminal

import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"
import "hc:regex"
import wb "hc:workbench"

@(private)
Collector_Event :: enum u8 {
	Active, // a background task starts a cycle
	Inactive, // it ended the cycle, its problems are in the marker service
	Done, // after collector_finish: all lines are handled
}

@(private = "file")
LINE_LIMIT :: 1 << 20

@(private = "file")
Watched :: struct {
	matcher: ^Problem_Matcher, // borrowed
	prefix:  string, // the variables are replaced
	include: []string,
	exclude: []string,
	active:  bool, // between begin and end
}

// What several lines of one problem say. Strings are in the arena of the current problem.
@(private = "file")
Problem :: struct {
	file, message, location, line, column, end_line, end_column, code, severity: Maybe(string),
	whole_file: bool,
}

@(private = "file")
Found :: struct {
	uri:     base.Uri, // owned
	key:     string, // owned
	owner:   string, // borrowed from the matcher
	markers: [dynamic]platform.Marker_Data, // owned
	keys:    map[string]struct{}, // owned
	dirty:   bool, // not delivered yet
}

@(private = "file")
Stale :: struct {
	owner: string, // borrowed
	uri:   base.Uri, // owned
	key:   string, // owned
}

@(private)
Collector :: struct {
	window:        int,
	refs:          int,
	closed:        bool,
	arena:         mem.Dynamic_Arena, // of the resolved prefixes
	watched:       []Watched,
	pattern_lines: int, // of the longest matcher
	background:    bool,
	regexes:       regex.Matcher,
	pending:       [dynamic]u8, // a line without its end
	queue:         [dynamic]string, // owned lines without escape sequences
	busy:          bool, // a file is being looked up
	finishing:     bool,
	buffer:        [dynamic]string, // the last lines, owned
	loop_matcher:  int, // index + 1 of the matcher whose last pattern goes on
	loop_problem:  Problem,
	loop_arena:    mem.Dynamic_Arena,
	found:         [dynamic]Found,
	stale:         [dynamic]Stale, // problems of the run before that were not seen again
	current:       int, // index + 1 in `found`
	errors, warnings, infos: int, // of the current cycle
	data:          rawptr,
	on_event:      proc(data: rawptr, event: Collector_Event),
	// The match that waits for its file
	waiting:       platform.Marker_Data, // owned
	waiting_index: int,
}

// The matchers are borrowed until collector_destroy. `cwd` is the directory of the process.
@(private)
collector_create :: proc(w: ^wb.Workbench, matchers: []^Problem_Matcher, folder: ^platform.Workspace_Folder, cwd: string, background: bool, data: rawptr, on_event: proc(data: rawptr, event: Collector_Event)) -> ^Collector {
	h := wb.sh_heap()
	c := wb.sh_new(Collector)
	c.window, c.refs, c.background, c.data, c.on_event = w.id, 1, background, data, on_event
	mem.dynamic_arena_init(&c.arena, h, h)
	mem.dynamic_arena_init(&c.loop_arena, h, h)
	regex.matcher_init(&c.regexes, h)
	c.pending.allocator, c.queue.allocator, c.buffer.allocator, c.found.allocator, c.stale.allocator = h, h, h, h, h
	a := mem.dynamic_arena_allocator(&c.arena)
	c.watched = make([]Watched, len(matchers), a)
	resolve :: proc(w: ^wb.Workbench, folder: ^platform.Workspace_Folder, cwd, text: string, a: mem.Allocator) -> string {
		out, err := variables_text({w = w, folder = folder, cwd = cwd}, text, a)
		base.error_destroy(err)
		return out
	}
	for m, i in matchers {
		x := &c.watched[i]
		x.matcher, x.prefix = m, resolve(w, folder, cwd, m.prefix, a)
		x.include, x.exclude = make([]string, len(m.include), a), make([]string, len(m.exclude), a)
		for s, j in m.include do x.include[j] = resolve(w, folder, cwd, s, a)
		for s, j in m.exclude do x.exclude[j] = resolve(w, folder, cwd, s, a)
		c.pattern_lines = max(c.pattern_lines, len(m.patterns))
		mark_stale(c, w, m.owner)
	}
	return c
}

// Background tasks whose matcher starts active. Call it once after the task started.
@(private)
collector_start :: proc(c: ^Collector) {
	if !c.background do return
	any_active := false
	for &x in c.watched do if x.matcher.is_background && x.matcher.active_on_start {
		x.active = true
		any_active = true
	}
	if any_active do event(c, .Active)
}

@(private = "file")
retain :: proc(c: ^Collector) -> ^Collector {
	c.refs += 1
	return c
}

@(private = "file")
release :: proc(c: ^Collector) {
	c.refs -= 1
	if c.refs > 0 do return
	h := wb.sh_heap()
	for s in c.queue do delete(s, h)
	for s in c.buffer do delete(s, h)
	delete(c.queue)
	delete(c.buffer)
	delete(c.pending)
	clear_found(c)
	delete(c.found)
	for s in c.stale do free_stale(s)
	delete(c.stale)
	platform.marker_data_destroy(c.waiting, h)
	regex.matcher_destroy(&c.regexes)
	mem.dynamic_arena_destroy(&c.loop_arena)
	mem.dynamic_arena_destroy(&c.arena)
	free(c, h)
}

// The markers stay where they are.
@(private)
collector_destroy :: proc(c: ^Collector) {
	if c == nil || c.closed do return
	c.closed = true
	c.on_event = nil
	release(c)
}

// The output as it comes from the process.
@(private)
collector_feed :: proc(c: ^Collector, bytes: []u8) {
	retain(c)
	defer release(c)
	for b in bytes {
		if b == '\n' {
			end_line(c)
			continue
		}
		if len(c.pending) < LINE_LIMIT do append(&c.pending, b)
	}
	process(c)
}

// No more output comes. Sends .Done, maybe later.
@(private)
collector_finish :: proc(c: ^Collector) {
	retain(c)
	defer release(c)
	if len(c.pending) > 0 do end_line(c)
	c.finishing = true
	process(c)
}

@(private = "file")
end_line :: proc(c: ^Collector) {
	if len(c.watched) > 0 {
		line := strip_escapes(string(c.pending[:]), wb.sh_heap())
		append(&c.queue, line)
	}
	clear(&c.pending)
}

// The text that a terminal would show of one line: without escape sequences, and only what came after the last carriage return.
@(private)
strip_escapes :: proc(line: string, allocator := context.allocator) -> string {
	b := strings.builder_make(0, len(line), allocator)
	for i := 0; i < len(line); {
		ch := line[i]
		switch ch {
		case 0x1b:
			i += 1
			if i >= len(line) do break
			switch line[i] {
			case '[': // CSI: parameters, then a final byte
				i += 1
				for i < len(line) && !(line[i] >= 0x40 && line[i] <= 0x7e) do i += 1
				i += 1
			case ']', 'P', 'X', '^', '_': // strings up to BEL or ESC backslash
				i += 1
				for i < len(line) && line[i] != 0x07 && !(line[i] == 0x1b && i + 1 < len(line) && line[i + 1] == '\\') do i += 1
				i += 1 if i < len(line) && line[i] == 0x07 else 2
			case '(', ')', '*', '+', '#', ' ': i += 2
			case: i += 1
			}
		case '\r':
			i += 1
			// The end of the line, or more text writes over this one
			for i < len(line) && line[i] == '\r' do i += 1
			if i < len(line) do strings.builder_reset(&b)
		case 0x08:
			i += 1
			text := strings.to_string(b)
			if len(text) > 0 {
				_, size := utf8.decode_last_rune_in_string(text)
				resize(&b.buf, len(text) - size)
			}
		case 0x00 ..< 0x08, 0x0a ..< 0x0d, 0x0e ..< 0x1b, 0x1c ..< 0x20, 0x7f: i += 1
		case:
			strings.write_byte(&b, ch)
			i += 1
		}
	}
	return strings.to_string(b)
}

@(private = "file")
event :: proc(c: ^Collector, e: Collector_Event) {
	if c.on_event != nil do c.on_event(c.data, e)
}

@(private = "file")
process :: proc(c: ^Collector) {
	taken := 0
	for !c.busy && !c.closed && taken < len(c.queue) {
		line := c.queue[taken]
		taken += 1
		handle_line(c, line)
	}
	h := wb.sh_heap()
	for s in c.queue[:taken] do delete(s, h)
	remove_range(&c.queue, 0, taken)
	if c.closed || c.busy || len(c.queue) > 0 || !c.finishing do return
	c.finishing = false
	w := wb.application_get_window(c.window)
	if w != nil {
		deliver_all(c, w)
		clean_stale(c, w, "")
	}
	event(c, .Done)
}

@(private = "file")
search :: proc(c: ^Collector, program: ^regex.Program, line: string16) -> []regex.Capture {
	match, status := regex.exec(&c.regexes, program, regex.input(line))
	return match.captures if status == .Match else nil
}

@(private = "file")
group_text :: proc(captures: []regex.Capture, group: int, line: string16) -> (text: string, ok: bool) {
	if group < 0 || group >= len(captures) || captures[group].start < 0 do return
	return base.utf16_to_string(line[captures[group].start:captures[group].end], context.temp_allocator), true
}

@(private = "file")
handle_line :: proc(c: ^Collector, line: string) {
	w := wb.application_get_window(c.window)
	if w == nil do return
	if c.background && (try_begin(c, w, line) || try_end(c, w, line)) do return
	index, marker, file, ok := find_problem(c, line)
	if !ok do return
	switch marker.severity {
	case .Error: c.errors += 1
	case .Warning: c.warnings += 1
	case .Info, .Hint: c.infos += 1
	}
	x := &c.watched[index]
	path, _ := strings.replace_all(file, "\\", "/", context.temp_allocator)
	absolute := base.posix_is_absolute(path)
	relative := path if absolute else base.posix_join(x.prefix, path, allocator = context.temp_allocator)
	root := path if absolute else strings.concatenate({"/", path}, context.temp_allocator)
	switch x.matcher.location {
	case .Absolute: record(c, w, index, marker, root)
	case .Relative: record(c, w, index, marker, relative)
	case .Auto_Detect:
		if absolute {
			record(c, w, index, marker, path)
			return
		}
		wait(c, index, marker)
		Lookup :: struct {
			c:              ^Collector,
			relative, root: string, // owned
		}
		l := wb.sh_new(Lookup)
		l^ = {retain(c), wb.sh_clone(relative), wb.sh_clone(root)}
		p := platform.file_service_exists(w.services.files, base.uri_file(relative, context.temp_allocator))
		defer base.promise_release(p)
		_ = wb.sh_then(p, l, proc(data: rawptr, exists: bool, _: base.Error) {
			l := (^Lookup)(data)
			resume(l.c, l.relative if exists else l.root)
		}, proc(data: rawptr) {
			l := (^Lookup)(data)
			release(l.c)
			wb.sh_drop(l.relative)
			wb.sh_drop(l.root)
			free(l, wb.sh_heap())
		})
	case .Search:
		if absolute {
			record(c, w, index, marker, path)
			return
		}
		wait(c, index, marker)
		Search :: struct {
			c:                ^Collector,
			file:             string, // owned
			include, exclude: []string, // owned
		}
		s := wb.sh_new(Search)
		s^ = {retain(c), wb.sh_clone(path), list_clone(x.include), list_clone(x.exclude)}
		p := base.promise_from_job(s, proc(data: rawptr, _: ^base.Job) -> (string, base.Error) {
			s := (^Search)(data)
			for folder in s.include do if found := search_file(folder, s.file, s.exclude, 0); found != "" do return found, nil
			return "", nil
		}, nil, nil, proc(path: string) {wb.sh_drop(path)})
		defer base.promise_release(p)
		_ = wb.sh_then(p, s, proc(data: rawptr, found: string, _: base.Error) {
			s := (^Search)(data)
			fallback := s.file if len(s.include) == 0 else base.posix_join(s.include[0], s.file, allocator = context.temp_allocator)
			resume(s.c, found if found != "" else fallback)
		}, proc(data: rawptr) {
			s := (^Search)(data)
			release(s.c)
			wb.sh_drop(s.file)
			list_free(s.include)
			list_free(s.exclude)
			free(s, wb.sh_heap())
		})
	}
}

// Runs on a worker. The result is from the heap.
@(private = "file")
search_file :: proc(folder, file: string, exclude: []string, depth: int) -> string {
	if depth > 32 || contains_string(exclude, folder) do return ""
	candidate := base.posix_join(folder, file, allocator = context.temp_allocator)
	if os.exists(candidate) do return strings.clone(candidate, wb.sh_heap())
	entries, err := os.read_all_directory_by_path(folder, context.temp_allocator)
	if err != nil do return ""
	for e in entries do if e.type == .Directory && e.name != ".git" && e.name != "node_modules" {
		if found := search_file(base.posix_join(folder, e.name, allocator = context.temp_allocator), file, exclude, depth + 1); found != "" do return found
	}
	return ""
}

@(private = "file")
wait :: proc(c: ^Collector, index: int, marker: platform.Marker_Data) {
	h := wb.sh_heap()
	platform.marker_data_destroy(c.waiting, h)
	c.waiting = platform.marker_data_clone(marker, h)
	c.waiting_index = index
	c.busy = true
}

@(private = "file")
resume :: proc(c: ^Collector, path: string) {
	c.busy = false
	if c.closed do return
	w := wb.application_get_window(c.window)
	if w == nil do return
	record(c, w, c.waiting_index, c.waiting, path)
	process(c)
}

// ---------------------------------------------------------------------------------------------------------------------
// Matching

// The marker and the file name are in the temp allocator.
@(private = "file")
find_problem :: proc(c: ^Collector, line: string) -> (index: int, marker: platform.Marker_Data, file: string, ok: bool) {
	line16 := text16(line)
	if c.loop_matcher > 0 {
		m := c.watched[c.loop_matcher - 1].matcher
		last := m.patterns[len(m.patterns) - 1]
		if captures := search(c, last.program, line16); captures != nil {
			problem := c.loop_problem
			fill(&problem, last, captures, line16)
			if marker, file, ok = to_marker(m, problem); ok do return c.loop_matcher - 1, marker, file, true
		}
		c.loop_matcher = 0
	}
	h := wb.sh_heap()
	append(&c.buffer, strings.clone(line, h))
	if len(c.buffer) > c.pattern_lines {
		delete(c.buffer[0], h)
		ordered_remove(&c.buffer, 0)
	}
	for start in 0 ..< len(c.buffer) {
		length := len(c.buffer) - start
		for x, i in c.watched {
			m := x.matcher
			if len(m.patterns) != length do continue
			marker, file, ok = match_lines(c, i, c.buffer[start:])
			if !ok do continue
			for s in c.buffer do delete(s, h)
			clear(&c.buffer)
			return i, marker, file, true
		}
	}
	return
}

@(private = "file")
match_lines :: proc(c: ^Collector, index: int, lines: []string) -> (marker: platform.Marker_Data, file: string, ok: bool) {
	m := c.watched[index].matcher
	problem := Problem{whole_file = m.patterns[0].whole_file}
	before: Problem
	for pattern, i in m.patterns {
		line16 := text16(lines[i])
		captures := search(c, pattern.program, line16)
		if captures == nil do return
		before = problem
		fill(&problem, pattern, captures, line16)
	}
	marker, file, ok = to_marker(m, problem)
	if ok && len(m.patterns) > 1 && m.patterns[len(m.patterns) - 1].loop {
		// The lines before the last one belong to every problem that follows
		c.loop_matcher = index + 1
		mem.dynamic_arena_reset(&c.loop_arena)
		a := mem.dynamic_arena_allocator(&c.loop_arena)
		c.loop_problem = before
		for field in ([]^Maybe(string){&c.loop_problem.file, &c.loop_problem.message, &c.loop_problem.location, &c.loop_problem.line, &c.loop_problem.column, &c.loop_problem.end_line, &c.loop_problem.end_column, &c.loop_problem.code, &c.loop_problem.severity}) {
			if text, has := field.?; has do field^ = strings.clone(text, a)
		}
	}
	return
}

@(private = "file")
fill :: proc(problem: ^Problem, p: Problem_Pattern, captures: []regex.Capture, line: string16) {
	set :: proc(field: ^Maybe(string), captures: []regex.Capture, group: int, line: string16) {
		if field^ != nil do return
		if text, ok := group_text(captures, group, line); ok do field^ = strings.trim_space(text)
	}
	set(&problem.file, captures, p.file, line)
	if text, ok := group_text(captures, p.message, line); ok {
		trimmed := strings.trim_space(text)
		if already, has := problem.message.?; has do problem.message = strings.concatenate({already, "\n", trimmed}, context.temp_allocator)
		else do problem.message = trimmed
	}
	set(&problem.code, captures, p.code, line)
	set(&problem.severity, captures, p.severity, line)
	set(&problem.location, captures, p.location, line)
	set(&problem.line, captures, p.line, line)
	set(&problem.column, captures, p.column, line)
	set(&problem.end_line, captures, p.end_line, line)
	set(&problem.end_column, captures, p.end_column, line)
}

@(private = "file")
to_marker :: proc(m: ^Problem_Matcher, p: Problem) -> (marker: platform.Marker_Data, file: string, ok: bool) {
	file = p.file.? or_else ""
	marker.message = p.message.? or_else ""
	if file == "" || marker.message == "" do return
	number :: proc(text: Maybe(string)) -> (int, bool) {
		s, has := text.?
		if !has || s == "" do return 0, false
		return strconv.parse_int(s, 10)
	}
	line, column, end_line, end_column: int
	has_column, has_end: bool
	if p.whole_file do line, column, end_line, end_column, has_column, has_end = 1, 1, 1, 1, true, true
	else if location, has := p.location.?; has && location != "" {
		parts := strings.split(location, ",", context.temp_allocator)
		line, ok = strconv.parse_int(parts[0], 10)
		if !ok do return
		if len(parts) > 1 do column, has_column = strconv.parse_int(parts[1], 10)
		if len(parts) > 3 {
			end_line, _ = strconv.parse_int(parts[2], 10)
			end_column, has_end = strconv.parse_int(parts[3], 10)
		}
	} else {
		line, ok = number(p.line)
		if !ok do return
		column, has_column = number(p.column)
		end_line, _ = number(p.end_line)
		end_column, has_end = number(p.end_column)
	}
	marker.start_line_number = line
	switch {
	case has_column && has_end: marker.start_column, marker.end_line_number, marker.end_column = column, end_line if end_line > 0 else line, end_column
	case has_column: marker.start_column, marker.end_line_number, marker.end_column = column, line, column
	case: marker.start_column, marker.end_line_number, marker.end_column = 1, line, int(max(i32))
	}
	marker.severity = severity_of(m, p.severity.? or_else "")
	marker.code.value, marker.source = p.code.? or_else "", m.source
	return marker, file, true
}

@(private = "file")
severity_of :: proc(m: ^Problem_Matcher, text: string) -> platform.Marker_Severity {
	if text != "" {
		if found, ok := severity_from_text(text).?; ok do return found
		switch text {
		case "E": return .Error
		case "W": return .Warning
		case "I": return .Info
		}
		if strings.has_prefix(strings.to_lower(text, context.temp_allocator), "fatal") do return .Error
	}
	return m.severity.? or_else .Error
}

// ---------------------------------------------------------------------------------------------------------------------
// Background tasks

@(private = "file")
try_begin :: proc(c: ^Collector, w: ^wb.Workbench, line: string) -> bool {
	line16 := text16(line)
	result, started := false, false
	for &x in c.watched {
		if !x.matcher.is_background do continue
		captures := search(c, x.matcher.begins.program, line16)
		if captures == nil do continue
		file, has_file := group_text(captures, x.matcher.begins.file, line16)
		if !result {
			deliver_all(c, w)
			clear_found(c)
			c.errors, c.warnings, c.infos = 0, 0, 0
		}
		result = true
		if !x.active do started = true
		x.active = true
		if has_file && file != "" {
			path := file if base.posix_is_absolute(file) else base.posix_join(x.prefix, file, allocator = context.temp_allocator)
			add_stale(c, x.matcher.owner, base.uri_file(path, context.temp_allocator))
		} else do mark_stale(c, w, x.matcher.owner)
	}
	if started do event(c, .Active)
	return result
}

@(private = "file")
try_end :: proc(c: ^Collector, w: ^wb.Workbench, line: string) -> bool {
	line16 := text16(line)
	result, ended := false, false
	for &x in c.watched {
		if !x.matcher.is_background || search(c, x.matcher.ends.program, line16) == nil do continue
		result = true
		if x.active do ended = true
		x.active = false
		deliver_all(c, w)
		clean_stale(c, w, x.matcher.owner)
	}
	if ended {
		for x in c.watched do if x.active do return result
		event(c, .Inactive)
	}
	return result
}

// ---------------------------------------------------------------------------------------------------------------------
// Markers

@(private = "file")
applies :: proc(w: ^wb.Workbench, to: Apply_To, uri: base.Uri) -> bool {
	if to == .All_Documents do return true
	open := w.editor_services.models != nil && ec.model_service_get_model(w.editor_services.models, uri) != nil
	return open == (to == .Open_Documents)
}

// The marker is borrowed.
@(private = "file")
record :: proc(c: ^Collector, w: ^wb.Workbench, index: int, marker: platform.Marker_Data, path: string) {
	h := wb.sh_heap()
	m := c.watched[index].matcher
	uri := base.uri_file(base.posix_normalize(path, context.temp_allocator), context.temp_allocator)
	key := base.uri_to_string(uri, allocator = context.temp_allocator)
	for i := len(c.stale) - 1; i >= 0; i -= 1 do if c.stale[i].owner == m.owner && c.stale[i].key == key {
		free_stale(c.stale[i])
		unordered_remove(&c.stale, i)
	}
	at := -1
	for f, i in c.found do if f.owner == m.owner && f.key == key do at = i
	if at < 0 {
		append(&c.found, Found{uri = base.uri_clone(uri, h), key = strings.clone(key, h), owner = m.owner, dirty = true})
		at = len(c.found) - 1
		c.found[at].markers.allocator, c.found[at].keys.allocator = h, h
	}
	f := &c.found[at]
	if applies(w, m.apply_to, uri) {
		marker_key := platform.marker_data_make_key_optional_message(marker, false, context.temp_allocator)
		if marker_key not_in f.keys {
			f.keys[strings.clone(marker_key, h)] = {}
			append(&f.markers, platform.marker_data_clone(marker, h))
			f.dirty = true
		}
	}
	if c.current != at + 1 {
		if c.current > 0 && c.current <= len(c.found) do deliver(c, w, &c.found[c.current - 1])
		c.current = at + 1
	}
}

@(private = "file")
deliver :: proc(c: ^Collector, w: ^wb.Workbench, f: ^Found) {
	if !f.dirty do return
	f.dirty = false
	platform.marker_service_change_one(w.services.markers, f.owner, f.uri, f.markers[:])
}

@(private = "file")
deliver_all :: proc(c: ^Collector, w: ^wb.Workbench) {
	for &f in c.found do deliver(c, w, &f)
	c.current = 0
}

@(private = "file")
clear_found :: proc(c: ^Collector) {
	h := wb.sh_heap()
	for &f in c.found {
		for m in f.markers do platform.marker_data_destroy(m, h)
		delete(f.markers)
		for key in f.keys do delete(key, h)
		delete(f.keys)
		base.uri_destroy(f.uri, h)
		delete(f.key, h)
	}
	clear(&c.found)
	c.current = 0
}

@(private = "file")
free_stale :: proc(s: Stale) {
	h := wb.sh_heap()
	base.uri_destroy(s.uri, h)
	delete(s.key, h)
}

@(private = "file")
add_stale :: proc(c: ^Collector, owner: string, uri: base.Uri) {
	h := wb.sh_heap()
	key := base.uri_to_string(uri, allocator = context.temp_allocator)
	for s in c.stale do if s.owner == owner && s.key == key do return
	append(&c.stale, Stale{owner, base.uri_clone(uri, h), strings.clone(key, h)})
}

// Everything that the owner has now is from the run before.
@(private = "file")
mark_stale :: proc(c: ^Collector, w: ^wb.Workbench, owner: string) {
	for m in platform.marker_service_read(w.services.markers, {owner = owner}, context.temp_allocator) do add_stale(c, owner, m.resource)
}

// "" = of every owner.
@(private = "file")
clean_stale :: proc(c: ^Collector, w: ^wb.Workbench, owner: string) {
	for i := len(c.stale) - 1; i >= 0; i -= 1 {
		s := c.stale[i]
		if owner != "" && s.owner != owner do continue
		platform.marker_service_remove(w.services.markers, s.owner, {s.uri})
		free_stale(s)
		ordered_remove(&c.stale, i)
	}
}
