// Ported from vscode/src/vs/workbench/contrib/terminalContrib/links/browser/{terminalLinkManager,terminalLinkDetectorAdapter,
// terminalLinkResolver,terminalLinkHelpers,terminalLinkOpeners,terminalLocalLinkDetector,terminalMultiLineLinkDetector,
// terminalUriLinkDetector,terminalWordLinkDetector,terminalExternalLinkDetector}.ts (MIT)
// Links under the pointer: OSC 8 hyperlinks, paths that exist, URLs, and words to search for.
package hc_terminal

import "base:runtime"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import "hc:base"
import "hc:ghostty"
import "hc:gfx"
import "hc:pty"

Link_Type :: enum u8 {
	Local_File,                      // open in an editor at `selection`
	Local_Folder_In_Workspace,       // reveal in the explorer
	Local_Folder_Outside_Workspace,  // open in a new window
	Search,                          // see link_resolve_search
	Url,                             // hand `text` to the system, not the uri, which would re-encode it
	External,                        // from a Link_Provider
}

// 1-based lines and columns, as editors count.
Link_Selection :: struct {
	line, column:         int,
	end_line, end_column: Maybe(int),
}

Link :: struct {
	type:         Link_Type,
	text:         string,
	range:        Range,
	uri:          base.Uri, // not set for .Search and .External
	selection:    Maybe(Link_Selection),
	is_hyperlink: bool,     // OSC 8: the visible text may lie, so show `text` and check its scheme before opening
	context_line: string,   // .Search: the whole line
	label:        string,   // .External: hover text, "" = default
	provider:     int,      // .External: index into Link_Options.providers
	id:           int,      // .External: chosen by the provider
}

External_Link :: struct {
	start, length: int, // bytes in the line
	label:         string,
	id:            int,
}

Link_Provider :: struct {
	data:    rawptr,
	provide: proc(data: rawptr, line: string, allocator: runtime.Allocator) -> []External_Link,
}

// All memory is owned by the caller for the life of the session.
Link_Options :: struct {
	disable_file_links: bool,     // terminal.integrated.enableFileLinks
	workspace_folders:  []string, // absolute paths
	providers:          []Link_Provider,
}

PRODUCT_URL_SCHEME :: "hypercode"

@(private = "file")
Path_Kind :: enum u8 {
	Unknown, // being looked up
	Missing,
	File,
	Folder,
}

Path_Entry :: struct {
	kind:        Path_Kind,
	is_checking: bool,
	checked:     u64, // ns
}

@(private)
Link_Cache :: struct {
	options:       Link_Options,
	arena:         virtual.Arena, // links of `row`
	links:         []Link,
	row:           int,
	valid:         bool,
	links_pending: bool,
	detected:      u64,  // ns
	saw_unknown:   bool, // set by path_kind
	paths:         map[string]Path_Entry,
	wanted:        [dynamic]string, // keys of `paths` that wait for a job
	jobs:          int,
}

// Paths that a pool job looks up. Allocated on the heap, as it moves between threads.
@(private = "file")
Path_Check :: struct {
	wake:  ^Wake,
	paths: []string,
	kinds: []Path_Kind,
}

@(private = "file")
MAX_LINE_LENGTH :: 2000
@(private = "file")
MAX_RESOLVED_LINKS_IN_LINE :: 10
@(private = "file")
MAX_RESOLVED_LINK_LENGTH :: 1024
@(private = "file")
PATH_TTL :: 10_000_000_000 // ns; older answers are used once more while they are checked again
@(private = "file")
MAX_PATH_JOBS :: 2 // a dead network volume must not take all threads of the pool

session_set_link_options :: proc(s: ^Session, options: Link_Options) {
	s.links.options = options
	links_invalidate(s)
}

@(private)
links_destroy :: proc(s: ^Session) {
	for path in s.links.paths do delete(path, s.allocator)
	delete(s.links.paths)
	delete(s.links.wanted)
	virtual.arena_destroy(&s.links.arena)
}

@(private)
links_invalidate :: proc(s: ^Session) {s.links.valid = false}

// The link at a cell, for hover and click. Borrowed until the next call or until the session changes. `pending`: paths on
// this line are being looked up; ask again after Links_Checked.
session_link_at :: proc(s: ^Session, p: Position) -> (link: ^Link, ok, pending: bool) {
	links: []Link
	links, pending = session_links_at_row(s, p.y)
	for &candidate in links {
		if range_contains(candidate.range, p) do return &candidate, true, pending
	}
	return
}

session_link_at_point :: proc(s: ^Session, pos: gfx.Vec2) -> (link: ^Link, ok, pending: bool) {
	p, inside := session_position_at(s, pos)
	if !inside do return
	return session_link_at(s, p)
}

// Links that touch a row, most confident first, without overlaps. Borrowed like the result of session_link_at.
session_links_at_row :: proc(s: ^Session, y: int) -> (links: []Link, pending: bool) {
	c := &s.links
	now := monotonic_ns()
	if !c.valid || c.row != y || now - c.detected > PATH_TTL {
		virtual.arena_free_all(&c.arena)
		c.links, c.links_pending = detect_links(s, y, virtual.arena_allocator(&c.arena))
		c.row, c.valid, c.detected = y, true, now
	}
	return c.links, c.links_pending
}

// Links of the rows first ..= last from bottom to top, for a picker. `allocator` should be an arena: there is no other way
// to free the links. This runs on the main thread: read a long scrollback in parts of some hundred rows.
session_links_in_rows :: proc(s: ^Session, first, last: int, allocator: runtime.Allocator) -> (links: []Link, pending: bool) {
	out := make([dynamic]Link, allocator)
	for y := min(last, grid_total_rows(s) - 1); y >= max(first, 0); y -= 1 {
		row_links, row_pending := detect_links(s, y, allocator)
		pending ||= row_pending
		#reverse for link in row_links do if link.range.start.y == y || y == first && link.range.start.y < y do append(&out, link)
	}
	return out[:], pending
}

// The newest link of a type, from the bottom up to the top of the viewport.
session_recent_link :: proc(s: ^Session, type: Link_Type) -> (link: ^Link, ok, pending: bool) {
	top := grid_viewport_row(s)
	for y := grid_total_rows(s) - 1; y >= top; y -= 1 {
		links, row_pending := session_links_at_row(s, y)
		pending ||= row_pending
		if pending do continue // a newer link may turn up; go on to look up the paths of all rows at once
		for &candidate in links do if candidate.type == type do return &candidate, true, false
	}
	return
}

// While paths are being looked up only the links that do not depend on them are returned: showing a word to search for and
// then the file would flicker.
@(private = "file")
detect_links :: proc(s: ^Session, y: int, allocator: runtime.Allocator) -> (links: []Link, pending: bool) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	out := make([dynamic]Link, allocator)
	if y < 0 || y >= grid_total_rows(s) do return

	add :: proc(out: ^[dynamic]Link, found: []Link, y: int, allocator: runtime.Allocator) {
		count := len(out) // links of one detector may overlap each other
		search: for candidate in found {
			link := candidate
			if link.range.end.y < y || link.range.start.y > y do continue
			for other in out[:count] do if ranges_overlap_in_row(other.range, link.range, y) do continue search
			link.text = clone_string(link.text, allocator)
			link.context_line = clone_string(link.context_line, allocator)
			link.label = clone_string(link.label, allocator)
			link.uri = base.uri_clone(link.uri, allocator)
			append(out, link)
		}
	}
	add(&out, detect_hyperlinks(s, y), y, allocator)
	options := s.links.options
	for provider, i in options.providers do add(&out, detect_external(s, link_line(s, y, MAX_LINE_LENGTH), provider, i), y, allocator)
	independent := len(out)

	s.links.saw_unknown = false
	if !options.disable_file_links {
		line := link_line(s, y, 500)
		add(&out, detect_multi_line(s, line), y, allocator)
		add(&out, detect_local(s, line), y, allocator)
	}
	add(&out, detect_urls(s, link_line(s, y, 2048)), y, allocator)
	check_wanted_paths(s)
	if s.links.saw_unknown do return out[:independent], true
	add(&out, detect_words(s, link_line(s, y, 100)), y, allocator)
	return out[:], false
}

@(private = "file")
ranges_overlap_in_row :: proc(a, b: Range, y: int) -> bool {
	span :: proc(r: Range, y: int) -> (int, int) {
		if y < r.start.y || y > r.end.y do return 1, 0
		return r.start.x if y == r.start.y else 0, r.end.x if y == r.end.y else max(int)
	}
	a0, a1 := span(a, y)
	b0, b1 := span(b, y)
	return a0 <= a1 && b0 <= b1 && a0 <= b1 && b0 <= a1
}

// The wrapped line around a row, with only as much context as the longest link of a detector needs.
@(private = "file")
link_line :: proc(s: ^Session, y, max_link_length: int) -> Line_Text {
	cols := grid_columns(s)
	context_rows := (max(max_link_length, cols) + cols - 1) / cols
	first, last := grid_logical_line(s, y, context_rows)
	return grid_line_text(s, first, last)
}

@(private = "file")
is_too_long :: proc(line: Line_Text) -> bool {
	return line.text == "" || len(line.text) > MAX_LINE_LENGTH && utf8.rune_count_in_string(line.text) > MAX_LINE_LENGTH
}

// ---------------------------------------------------------------------------------------------------------------------
// Detectors. Their results are temporary.

@(private = "file")
detect_hyperlinks :: proc(s: ^Session, y: int) -> []Link {
	out := make([dynamic]Link, context.temp_allocator)
	current := ""
	for x in 0 ..< grid_columns(s) {
		uri := ""
		if ref, ok := cell_ref(s, x, y); ok {
			cell: ghostty.Cell
			has_link: bool
			ghostty.grid_ref_cell(&ref, &cell)
			ghostty.cell_get(cell, .Has_Hyperlink, &has_link)
			if has_link do uri = hyperlink_uri(&ref)
		}
		if uri != "" && uri == current {
			out[len(out) - 1].range.end.x = x
		} else if uri != "" {
			parsed, _ := base.uri_parse(uri, false, context.temp_allocator)
			append(&out, Link{type = .Url, text = uri, uri = parsed, range = {{x, y}, {x, y}}, is_hyperlink = true})
		}
		current = uri
	}
	return out[:]
}

@(private = "file")
hyperlink_uri :: proc(ref: ^ghostty.Grid_Ref) -> string {
	length: uint
	if ghostty.grid_ref_hyperlink_uri(ref, nil, 0, &length) != .Out_Of_Space || length == 0 do return ""
	buffer := make([]u8, int(length), context.temp_allocator)
	if ghostty.grid_ref_hyperlink_uri(ref, raw_data(buffer), length, &length) != .Success do return ""
	return string(buffer[:length])
}

@(private = "file")
detect_external :: proc(s: ^Session, line: Line_Text, provider: Link_Provider, index: int) -> []Link {
	out := make([dynamic]Link, context.temp_allocator)
	if is_too_long(line) || provider.provide == nil do return out[:]
	for found in provider.provide(provider.data, line.text, context.temp_allocator) {
		start := clamp(found.start, 0, len(line.text))
		end := clamp(found.start + found.length, start, len(line.text))
		if end == start do continue
		append(&out, Link {
			type = .External, text = line.text[start:end], range = line_text_range(line, start, end),
			label = found.label, provider = index, id = found.id,
		})
	}
	return out[:]
}

@(private = "file")
folder_type :: proc(s: ^Session, path: string, kind: Path_Kind) -> Link_Type {
	if kind != .Folder do return .Local_File
	for folder in s.links.options.workspace_folders {
		if base.extpath_is_equal_or_parent(path, folder, ODIN_OS != .Linux) do return .Local_Folder_In_Workspace
	}
	return .Local_Folder_Outside_Workspace
}

@(private = "file")
suffix_selection :: proc(suffix: Link_Suffix) -> Maybe(Link_Selection) {
	row, ok := suffix.row.?
	if !ok do return nil
	return Link_Selection{row, suffix.col.? or_else 1, suffix.row_end, suffix.col_end}
}

@(private = "file")
Candidate :: struct {
	path:    string,
	trimmed: int, // bytes that the visible link loses at its end
}

@(private = "file")
validated_link :: proc(s: ^Session, line: Line_Text, start, end: int, candidates: []Candidate) -> (link: Link, ok: bool) {
	for candidate in candidates {
		path, kind := resolve_path(s, candidate.path)
		if kind <= .Missing do continue
		link.type = folder_type(s, path, kind)
		link.uri = base.uri_file(path, context.temp_allocator)
		link.text = candidate.path
		link.range = line_text_range(line, start, max(end - candidate.trimmed, start + 1))
		return link, true
	}
	return
}

@(private = "file")
detect_local :: proc(s: ^Session, line: Line_Text) -> []Link {
	out := make([dynamic]Link, context.temp_allocator)
	text := line.text
	if is_too_long(line) do return out[:]
	resolved := 0
	for parsed in detect_path_links(text) {
		path := parsed.path.text
		if len(path) > MAX_RESOLVED_LINK_LENGTH do continue
		start := parsed.path.index
		if prefix, has_prefix := parsed.prefix.?; has_prefix do start = prefix.index
		end := parsed.path.index + len(path)
		suffix, has_suffix := parsed.suffix.?
		if has_suffix do end = suffix.index + suffix.length

		candidates := make([dynamic]Candidate, context.temp_allocator)
		if base.path_is_absolute(path) || path[0] == '~' || strings.has_prefix(path, "file://") {
			append(&candidates, Candidate{path, 0})
		} else {
			// The directory of the command that printed the line gives an exact path.
			if s.commands.enabled do for absolute in paths_in_command_cwd(s, line_text_range(line, start, end).start.y, path) {
				append(&candidates, Candidate{absolute, 0})
			}
			if len(candidates) == 0 {
				append(&candidates, Candidate{path, 0})
				stripped := path
				for strings.has_prefix(stripped, "../") || strings.has_prefix(stripped, `..\`) do stripped = stripped[3:]
				if len(stripped) < len(path) do append(&candidates, Candidate{stripped, 0})
			}
		}
		// Characters at the end that are more likely to belong to the sentence.
		for i in 0 ..< len(candidates) {
			shorter := candidates[i].path
			for trimmed := 1; len(shorter) > 0 && strings.index_byte("[]\"'.", shorter[len(shorter) - 1]) >= 0; trimmed += 1 {
				shorter = shorter[:len(shorter) - 1]
				append(&candidates, Candidate{shorter, 0 if has_suffix else trimmed})
			}
		}

		if link, ok := validated_link(s, line, start, end, candidates[:]); ok {
			link.text = text[start:end]
			if has_suffix do link.selection = suffix_selection(suffix)
			append(&out, link)
		}
		resolved += 1
		if resolved >= MAX_RESOLVED_LINKS_IN_LINE do break
	}

	// Formats that may contain paths with spaces.
	if len(out) == 0 {
		for matcher in FALLBACK_MATCHERS {
			m := matcher(text) or_continue
			if m.path == "" || m.end - m.start > MAX_RESOLVED_LINK_LENGTH do continue
			link := validated_link(s, line, m.start, m.end, {{m.path, 0}}) or_continue
			row, has_row := m.row.?
			if has_row {
				link.selection = Link_Selection{line = row, column = m.col.? or_else 1}
			} else if suffix, has_suffix := get_link_suffix(m.path); has_suffix {
				link.selection = suffix_selection(suffix)
			}
			append(&out, link)
		}
	}

	// Paths that stand out by their style.
	if len(out) == 0 {
		for r in ranges_by_style(s, line.first, line.last) {
			candidate := strings.trim_right_space(grid_range_text(s, r, context.temp_allocator))
			if candidate != "" {
				if path, kind := resolve_path(s, candidate); kind > .Missing {
					link := Link{type = folder_type(s, path, kind), text = candidate, range = r, uri = base.uri_file(path, context.temp_allocator)}
					if suffix, has_suffix := get_link_suffix(candidate); has_suffix do link.selection = suffix_selection(suffix)
					append(&out, link)
				}
			}
			resolved += 1
			if resolved >= MAX_RESOLVED_LINKS_IN_LINE do break
		}
	}
	trim_colons(out[:], grid_columns(s))
	return out[:]
}

// Runs of cells with the same attributes, without the last one, which is what follows the last change.
@(private = "file")
ranges_by_style :: proc(s: ^Session, first, last: int) -> []Range {
	out := make([dynamic]Range, context.temp_allocator)
	RELEVANT :: ghostty.STYLE_FLAG_BOLD | ghostty.STYLE_FLAG_INVERSE | ghostty.STYLE_FLAG_STRIKETHROUGH | ghostty.STYLE_FLAG_FAINT | ghostty.STYLE_FLAG_ITALIC
	Attributes :: struct {
		flags:         type_of(ghostty.Style{}.flags),
		is_underlined: bool,
	}
	start, previous: Position
	current: Attributes
	for y in first ..= last do for x in 0 ..< grid_columns(s) {
		style, _ := grid_cell_style(s, x, y)
		attributes := Attributes{style.flags & RELEVANT, ghostty.style_underline(style) != .None}
		if (Position{x, y}) != (Position{0, first}) && attributes != current {
			append(&out, Range{start, previous})
			start = {x, y}
		} else if (Position{x, y}) == (Position{0, first}) {
			start = {x, y}
		}
		current, previous = attributes, {x, y}
	}
	return out[:]
}

// A trailing colon makes links less useful.
@(private = "file")
trim_colons :: proc(links: []Link, columns: int) {
	for &link in links {
		if !strings.has_suffix(link.text, ":") do continue
		link.text = link.text[:len(link.text) - 1]
		link.range.end.x -= 1
		if link.range.end.x < 0 do link.range.end = {columns - 1, link.range.end.y - 1}
	}
}

// Absolute paths for a relative one, by the directory of the command at row y. When the end of the directory repeats the
// beginning of the path, both readings are offered: common/file in /home/common.
@(private = "file")
paths_in_command_cwd :: proc(s: ^Session, y: int, path: string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	cwd := commands_cwd_for_row(s, y)
	if cwd == "" do return nil
	resolve :: proc(cwd, path: string) -> string {
		return base.path_resolve(strings.concatenate({cwd, "/", path}, context.temp_allocator), allocator = context.temp_allocator)
	}
	if !strings.contains(path, "/") {
		append(&out, resolve(cwd, path))
		return out[:]
	}
	directories := strings.split(cwd, "/", context.temp_allocator)
	slice.reverse(directories)
	parts := strings.split(path, "/", context.temp_allocator)
	for directory, i in directories {
		if i > len(parts) do break
		append(&out, resolve(cwd, strings.join(parts[i:], "/", context.temp_allocator)))
		if i >= len(parts) || directory != parts[i] do break
	}
	return out[:]
}

// ---------------------------------------------------------------------------------------------------------------------
// Fallback matchers

@(private = "file")
Fallback_Match :: struct {
	start, end: int,
	path:       string,
	row, col:   Maybe(int),
}

@(private = "file")
FALLBACK_MATCHERS := [?]proc(text: string) -> (Fallback_Match, bool) {
	match_python, match_file_word, match_compiler_parens, match_compiler_colon, match_prompt, match_whole_line,
}

@(private = "file")
leading_spaces :: proc(text: string) -> int {
	n := 0
	for n < len(text) && text[n] == ' ' do n += 1
	return n
}

@(private = "file")
parse_digits :: proc(text: string, at: int) -> (value, end: int, ok: bool) {
	end = at
	for end < len(text) && text[end] >= '0' && text[end] <= '9' {
		value = min(value * 10 + int(text[end] - '0'), 1 << 40)
		end += 1
	}
	return value, end, end > at
}

// File "<path>", line <line>
@(private = "file")
match_python :: proc(text: string) -> (m: Fallback_Match, ok: bool) {
	start := leading_spaces(text)
	if !strings.has_prefix(text[start:], `File "`) do return
	start += 5
	close := strings.last_index_byte(text, '"')
	if close <= start + 1 do return
	m = {start = start, end = close + 1, path = text[start + 1:close]}
	if strings.has_prefix(text[m.end:], ", line ") {
		if row, end, found := parse_digits(text, m.end + 7); found do m.row, m.end = row, end
	}
	return m, true
}

//  FILE  <path>:<line>:<col>
@(private = "file")
match_file_word :: proc(text: string) -> (m: Fallback_Match, ok: bool) {
	start := leading_spaces(text)
	if start == 0 || !strings.has_prefix(text[start:], "FILE ") do return
	start += 5
	start += leading_spaces(text[start:])
	if start == len(text) do return
	return {start = start, end = len(text), path = text[start:]}, true // the suffix is removed when the path is resolved
}

// C:\foo\bar baz(339, 12) : error ...
@(private = "file")
match_compiler_parens :: proc(text: string) -> (m: Fallback_Match, ok: bool) {
	for open := len(text) - 1; open > 0; open -= 1 {
		if text[open] != '(' do continue
		row, end := parse_digits(text, open + 1) or_continue
		m = {path = text[:open], row = row}
		if end < len(text) && text[end] == ',' {
			end += 1
			if end < len(text) && text[end] == ' ' do end += 1
			col: int
			col, end = parse_digits(text, end) or_continue
			m.col = col
		}
		if end >= len(text) || text[end] != ')' do continue
		m.end = end + 1
		if strings.has_prefix(text[m.end:], ":") || strings.has_prefix(text[m.end:], " :") do return m, true
	}
	return {}, false
}

// C:\foo/bar baz:339:12 : error ...
@(private = "file")
match_compiler_colon :: proc(text: string) -> (m: Fallback_Match, ok: bool) {
	for colon := len(text) - 1; colon > 0; colon -= 1 {
		if text[colon] != ':' do continue
		row, end := parse_digits(text, colon + 1) or_continue
		if !strings.has_prefix(text[end:], ":") && !strings.has_prefix(text[end:], " :") do continue
		m = {end = end, path = text[:colon], row = row}
		// "baz:339:12:" - the last number is the column if there is another one before it.
		at := colon
		for at > 0 && text[at - 1] >= '0' && text[at - 1] <= '9' do at -= 1
		if at < colon && at > 1 && text[at - 1] == ':' {
			line, _, _ := parse_digits(text, at)
			m.path, m.row, m.col = text[:at - 1], line, row
		}
		return m, true
	}
	return
}

// PS C:\foo>
@(private = "file")
match_prompt :: proc(text: string) -> (m: Fallback_Match, ok: bool) {
	start := 0
	if strings.has_prefix(text, "PS ") do start = 3 + leading_spaces(text[3:])
	close := strings.index_byte(text, '>')
	if close <= start do return
	return {start = start, end = close, path = text[start:close]}, true
}

@(private = "file")
match_whole_line :: proc(text: string) -> (m: Fallback_Match, ok: bool) {
	start := leading_spaces(text)
	return {start = start, end = len(text), path = text[start:]}, start < len(text)
}

// ---------------------------------------------------------------------------------------------------------------------
// Links whose path is on an earlier line

@(private = "file")
detect_multi_line :: proc(s: ^Session, line: Line_Text) -> []Link {
	out := make([dynamic]Link, context.temp_allocator)
	text := line.text
	if is_too_long(line) do return out[:]

	// ripgrep "16:result" and eslint "  16:5  error" below a path
	start := leading_spaces(text)
	if row, end, found := parse_digits(text, start); found && end < len(text) && text[end] == ':' {
		col, col_end, has_col := parse_digits(text, end + 1)
		if path := path_above(s, line.first, .Not_A_Number); path != "" {
			if resolved, kind := resolve_path(s, path); kind > .Missing {
				append(&out, Link {
					type      = folder_type(s, resolved, kind),
					text      = text[start:col_end if has_col else end + 1],
					uri       = base.uri_file(resolved, context.temp_allocator),
					range     = line_text_range(line, 0, len(text)),
					selection = Link_Selection{line = row, column = col if has_col else 1},
				})
				return out[:]
			}
		}
	}

	// @@ -8,11 +8,11 @@ below "+++ b/path"
	if !strings.has_prefix(text, "@@ ") do return out[:]
	for plus := len(text) - 1; plus > 4; plus -= 1 {
		if text[plus] != '+' || text[plus - 1] != ' ' do continue
		row, comma := parse_digits(text, plus + 1) or_continue
		if comma >= len(text) || text[comma] != ',' do continue
		count, end := parse_digits(text, comma + 1) or_continue
		if !strings.has_prefix(text[end:], " @@") do continue
		path := path_above(s, line.first, .Diff_Header)
		if path == "" do break
		resolved, kind := resolve_path(s, path)
		if kind <= .Missing do break
		append(&out, Link {
			type      = folder_type(s, resolved, kind),
			text      = text[:end + 3],
			uri       = base.uri_file(resolved, context.temp_allocator),
			range     = line_text_range(line, 0, end + 3),
			selection = Link_Selection{line = row, column = 1, end_line = row + count},
		})
		break
	}
	return out[:]
}

@(private = "file")
Search_Above :: enum u8 {
	Not_A_Number,
	Diff_Header,
}

// The nearest line above that can hold the path. "" = none, or none within a few milliseconds.
@(private = "file")
path_above :: proc(s: ^Session, y: int, kind: Search_Above) -> string {
	start := monotonic_ns()
	for last := y - 1; last >= 0 && monotonic_ns() - start < 4_000_000; {
		first, _ := grid_logical_line(s, last, 1000)
		if kind == .Diff_Header || !starts_with_digit(s, first) {
			text := grid_line_text(s, first, last).text
			if kind == .Not_A_Number do return text // an empty line ends the block
			if at := strings.index(text, "+++ b/"); at >= 0 && at + 6 < len(text) do return text[at + 6:]
		}
		last = first - 1
	}
	return ""
}

@(private = "file")
starts_with_digit :: proc(s: ^Session, y: int) -> bool {
	for x in 0 ..< grid_columns(s) {
		ref := cell_ref(s, x, y) or_return
		cell: ghostty.Cell
		codepoint: u32
		ghostty.grid_ref_cell(&ref, &cell)
		ghostty.cell_get(cell, .Codepoint, &codepoint)
		if codepoint != 0 && codepoint != ' ' do return codepoint >= '0' && codepoint <= '9'
	}
	return false
}

// ---------------------------------------------------------------------------------------------------------------------
// URLs and words

// Without ":12" or ":12:5" at the end.
@(private = "file")
without_position :: proc(text: string) -> string {
	end := len(text)
	for _ in 0 ..< 2 {
		at := end
		for at > 0 && text[at - 1] >= '0' && text[at - 1] <= '9' do at -= 1
		if at == end || at == 0 || text[at - 1] != ':' do break
		end = at - 1
	}
	return text[:end]
}

@(private = "file")
detect_urls :: proc(s: ^Session, line: Line_Text) -> []Link {
	out := make([dynamic]Link, context.temp_allocator)
	resolved := 0
	for found in detect_url_links(line.text) {
		if len(found.text) > 2048 || found.text == "" do continue
		uri := base.uri_parse(without_position(found.text), false, context.temp_allocator) or_continue
		link := Link{type = .Url, text = found.text, uri = uri, range = line_text_range(line, found.index, found.index + len(found.text))}
		if !strings.equal_fold(uri.scheme, "file") {
			append(&out, link)
			continue
		}
		if len(uri.authority) != 2 && strings.has_suffix(uri.authority, ":") do continue
		// `ls --hyperlink` writes the host name into the URL: use the path alone.
		if kind := path_kind(s, uri.path); kind > .Missing {
			link.type = folder_type(s, uri.path, kind)
			link.uri = base.uri_file(uri.path, context.temp_allocator)
			if suffix, has_suffix := get_link_suffix(found.text); has_suffix do link.selection = suffix_selection(suffix)
			append(&out, link)
		}
		resolved += 1
		if resolved >= MAX_RESOLVED_LINKS_IN_LINE do break
	}
	trim_colons(out[:], grid_columns(s))
	return out[:]
}

@(private = "file")
detect_words :: proc(s: ^Session, line: Line_Text) -> []Link {
	out := make([dynamic]Link, context.temp_allocator)
	if is_too_long(line) do return out[:]
	add :: proc(out: ^[dynamic]Link, line: Line_Text, start, end: int) {
		last := end
		if last > start && line.text[last - 1] == ':' do last -= 1
		if last <= start do return
		word := line.text[start:last]
		link := Link{type = .Search, text = word, range = line_text_range(line, start, last), context_line = line.text}
		if len(word) > len(PRODUCT_URL_SCHEME) && word[len(PRODUCT_URL_SCHEME)] == ':' && strings.equal_fold(word[:len(PRODUCT_URL_SCHEME)], PRODUCT_URL_SCHEME) {
			link.type, link.context_line = .Url, ""
			link.uri = base.uri_parse(word, false, context.temp_allocator)
		}
		append(out, link)
	}
	start := 0
	for r, at in line.text {
		if !is_word_separator(s, r) do continue
		add(&out, line, start, at)
		start = at + utf8.rune_size(r)
	}
	add(&out, line, start, len(line.text))
	trim_colons(out[:], grid_columns(s))
	return out[:]
}

// ---------------------------------------------------------------------------------------------------------------------
// Resolving

// Existence of an absolute path, as far as it is known. New and old paths are looked up by check_wanted_paths.
@(private = "file")
path_kind :: proc(s: ^Session, path: string) -> Path_Kind {
	c := &s.links
	entry, ok := &c.paths[path]
	if !ok {
		if c.paths == nil {
			c.paths = make(map[string]Path_Entry, s.allocator)
			c.wanted.allocator = s.allocator
		}
		key := clone_string(path, s.allocator)
		c.paths[key] = {is_checking = true}
		append(&c.wanted, key)
		c.saw_unknown = true
		return .Unknown
	}
	if entry.kind == .Unknown do c.saw_unknown = true
	else if !entry.is_checking && monotonic_ns() - entry.checked > PATH_TTL {
		entry.is_checking = true
		for key in c.paths do if key == path {
			append(&c.wanted, key)
			break
		}
	}
	return entry.kind
}

@(private = "file")
check_wanted_paths :: proc(s: ^Session) {
	c := &s.links
	if len(c.wanted) == 0 || c.jobs >= MAX_PATH_JOBS do return
	heap := runtime.heap_allocator()
	check := new(Path_Check, heap)
	check.wake = wake_retain(s.wake)
	check.paths = make([]string, len(c.wanted), heap)
	check.kinds = make([]Path_Kind, len(c.wanted), heap)
	for path, i in c.wanted do check.paths[i] = clone_string(path, heap)
	clear(&c.wanted)
	c.jobs += 1
	base.job_run(check, proc(data: rawptr, job: ^base.Job) {
		// On a pool thread.
		work := cast(^Path_Check)data
		for path, i in work.paths {
			if base.job_is_cancelled(job) do return
			info, err := os.stat(path, context.temp_allocator)
			work.kinds[i] = .Missing if err != nil else .Folder if info.type == .Directory else .File
		}
	}, proc(data: rawptr, cancelled: bool) {
		finished := cast(^Path_Check)data
		if session := finished.wake.session; session != nil do paths_checked(session, finished)
		for path in finished.paths do delete(path, runtime.heap_allocator())
		delete(finished.paths, runtime.heap_allocator())
		delete(finished.kinds, runtime.heap_allocator())
		wake_release(finished.wake)
		free(finished, runtime.heap_allocator())
	})
}

@(private = "file")
paths_checked :: proc(s: ^Session, check: ^Path_Check) {
	c := &s.links
	c.jobs -= 1
	now := monotonic_ns()
	changed := false
	for path, i in check.paths {
		entry, ok := &c.paths[path]
		if !ok do continue
		entry.is_checking = false
		entry.checked = now
		if check.kinds[i] == .Unknown || check.kinds[i] == entry.kind do continue
		entry.kind = check.kinds[i]
		changed = true
	}
	// Forget what nobody asked for lately.
	if len(c.paths) > 4096 {
		old := make([dynamic]string, context.temp_allocator)
		for path, entry in c.paths do if !entry.is_checking && now - entry.checked > PATH_TTL do append(&old, path)
		for path in old {
			key, _ := delete_key(&c.paths, path)
			delete(key, s.allocator)
		}
	}
	check_wanted_paths(s)
	if changed {
		links_invalidate(s)
		emit(s, Links_Checked{})
	}
	dispatch_events(s)
}

// Absolute path of a link text, relative to the directory in which the session started. Temporary memory.
@(private = "file")
resolve_path :: proc(s: ^Session, link: string) -> (path: string, kind: Path_Kind) {
	if strings.has_prefix(link, "file://") {
		uri, ok := base.uri_parse(link, false, context.temp_allocator)
		if !ok do return
		path = base.uri_to_fs_path(uri, true, context.temp_allocator)
		return path, path_kind(s, path)
	}
	path = remove_link_query_string(remove_link_suffix(link))
	if path == "" do return "", .Missing
	if path[0] == '~' {
		path = base.path_join(pty.home_directory(context.temp_allocator), path[1:], allocator = context.temp_allocator)
	} else if !base.path_is_absolute(path) {
		if s.initial_cwd == "" do return "", .Missing
		path = base.path_join(s.initial_cwd, path, allocator = context.temp_allocator)
	}
	path = base.path_normalize(path, context.temp_allocator)
	return path, path_kind(s, path)
}

@(private = "file")
has_timestamp :: proc(text: string) -> bool {
	// ISO 8601 in the names of some logs: :dd:dd[+-]dd:dd.a
	PATTERN := ":00:00+00:00."
	outer: for start := 0; start + len(PATTERN) < len(text); start += 1 {
		for i in 0 ..< len(PATTERN) {
			c := text[start + i]
			switch PATTERN[i] {
			case '0': if c < '0' || c > '9' do continue outer
			case '+': if c != '+' && c != '-' do continue outer
			case:     if c != PATTERN[i] do continue outer
			}
		}
		next := text[start + len(PATTERN)]
		if next >= 'a' && next <= 'z' do return true
	}
	return false
}

Search_Link_Status :: enum u8 {
	Not_Found,
	Found,
	Pending,
}

// What to do with a .Search link that was activated. If the path exists the result is a link to open; otherwise look for
// `query` ("path:line:column") among the files of the workspace. `folder_names` are the names of the workspace folders.
// While the path is being looked up the result is .Pending: call again after Links_Checked, with a copy of the link.
// All strings are allocated with `allocator`; there are none for .Pending.
link_resolve_search :: proc(s: ^Session, link: ^Link, folder_names: []string, allocator := context.allocator) -> (target: Link, query: string, status: Search_Link_Status) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	text := link.text
	if strings.has_prefix(text, "file:///") do text = text[8:]
	else if strings.has_prefix(text, "file://") do text = text[7:]
	text = base.path_normalize(text, context.temp_allocator)
	for {
		dots := 0
		for dots < len(text) && text[dots] == '.' do dots += 1
		if dots == 0 || dots >= len(text) || text[dots] != '/' && text[dots] != '\\' do break
		text = text[dots + 1:]
	}

	// The line may tell the position in another format: "foo", line 10 becomes foo:10.
	if link.context_line != "" && !has_timestamp(link.text) {
		for parsed in detect_path_links(link.context_line) {
			suffix, has_suffix := parsed.suffix.?
			if !has_suffix || !strings.has_prefix(link.text, parsed.path.text) do continue
			if row, has_row := suffix.row.?; has_row {
				b := strings.builder_make(context.temp_allocator)
				strings.write_string(&b, parsed.path.text)
				strings.write_byte(&b, ':')
				strings.write_int(&b, row)
				if col, has_col := suffix.col.?; has_col {
					strings.write_byte(&b, ':')
					strings.write_int(&b, col)
				}
				text = strings.to_string(b)
			}
			break
		}
	}

	// "file.rb:in method" of stack traces and "file:result" of grep
	last_digit := strings.last_index_any(text, "0123456789")
	for i := 0; i + 1 < len(text); i += 1 {
		if text[i] != ':' || last_digit > i do continue
		if text[i + 1] == '/' || text[i + 1] == '\\' do continue
		text = text[:i]
		break
	}
	text = strings.trim_suffix(text, ".")
	for name in folder_names {
		if len(text) > len(name) && strings.has_prefix(text, name) && text[len(name)] == '/' do text = text[len(name) + 1:]
	}
	attempts := make([dynamic]string, context.temp_allocator)
	if s.commands.enabled do if paths := paths_in_command_cwd(s, link.range.start.y, text); len(paths) > 0 do append(&attempts, paths[0])
	append(&attempts, text)
	exact: string
	exact_path: string
	exact_kind := Path_Kind.Missing
	for attempt in attempts {
		path := without_position(attempt)
		if path == "" do continue
		if !base.path_is_absolute(path) {
			if s.initial_cwd == "" do continue
			path = base.path_join(s.initial_cwd, path, allocator = context.temp_allocator)
		}
		kind := path_kind(s, path) // of all attempts, so that one job looks them all up
		if exact_kind == .Missing do exact, exact_path, exact_kind = attempt, path, kind
	}
	check_wanted_paths(s)
	if exact_kind == .Unknown do return {}, "", .Pending
	query = clone_string(text, allocator)
	if exact_kind == .Missing do return {}, query, .Not_Found
	target = link^
	target.type = folder_type(s, exact_path, exact_kind)
	target.text = clone_string(exact, allocator)
	target.context_line, target.label = "", ""
	target.uri = base.uri_file(exact_path, allocator)
	if suffix, has_suffix := get_link_suffix(exact); has_suffix do target.selection = suffix_selection(suffix)
	return target, query, .Found
}
