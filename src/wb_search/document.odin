// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/searchEditor/browser/searchEditorSerialization.ts (MIT)
// Results as text, and back: the format of ".code-search" files.
package wb_search

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"
import wb "hc:workbench"

@(private)
Document_Match :: struct {
	range:   ec.Range, // in the document
	is_rest: bool, // of a match that began in a line above
}

// Without the header. In the allocator of document_build.
@(private)
Search_Document :: struct {
	text:    string,
	matches: []Document_Match, // in order
	paths:   []int, // the lines with the names of files
}

// What a file has in the document; the lines are in order.
@(private)
Document_File :: struct {
	uri:     base.Uri,
	lines:   []Context_Line,
	matches: []ec.Range, // in the file
	shifts:  []Line_Shift, // of lines that do not start at their first column
}

@(private)
Line_Shift :: struct {
	line:  int,
	shift: int, // to be added to a column of the file, in UTF-16 units
}

@(private = "file")
CUT :: "…"

// A file of the search view, which has only a part of each line.
@(private)
document_file_from_results :: proc(f: ^Result_File, allocator := context.temp_allocator) -> (out: Document_File) {
	out.uri = f.uri
	lines := make([dynamic]Context_Line, allocator)
	matches := make([dynamic]ec.Range, allocator)
	shifts := make([dynamic]Line_Shift, allocator)
	for &m, i in f.data.matches do if !f.dismissed[i] {
		append(&matches, m.range)
		// The first match of a line shows it
		if len(lines) > 0 && lines[len(lines) - 1].number == m.range.start_line_number do continue
		text := m.preview
		if m.cut_start {
			text = strings.concatenate({CUT, text}, allocator)
			append(&shifts, Line_Shift{m.range.start_line_number, 1 + base.utf16_length(m.preview[:m.highlight[0]]) + 1 - m.range.start_column})
		}
		append(&lines, Context_Line{m.range.start_line_number, text, true})
	}
	out.lines, out.matches, out.shifts = lines[:], matches[:], shifts[:]
	return
}

@(private)
document_file_from_search :: proc(f: ^File_Matches, allocator := context.temp_allocator) -> (out: Document_File) {
	out.uri = result_uri(f.path, allocator)
	out.lines = f.lines
	out.matches = make([]ec.Range, len(f.matches), allocator)
	for m, i in f.matches do out.matches[i] = m.range
	return
}

@(private)
document_build :: proc(w: ^wb.Workbench, files: []Document_File, outcome: Search_Outcome, allocator: runtime.Allocator) -> (out: Search_Document) {
	b := strings.builder_make(allocator)
	matches := make([dynamic]Document_Match, allocator)
	paths := make([dynamic]int, allocator)
	count := 0
	for f in files do count += len(f.matches)
	line := 1 // that is written next
	write_line :: proc(b: ^strings.Builder, line: ^int, text: string) {
		strings.write_string(b, text)
		strings.write_byte(b, '\n')
		line^ += 1
	}
	write_line(&b, &line, fmt.tprintf("%d result%s - %d file%s", count, "" if count == 1 else "s", len(files), "" if len(files) == 1 else "s") if count > 0 else "No Results")
	if notice := outcome_notice(outcome); notice != "" do write_line(&b, &line, notice)

	for f in files {
		write_line(&b, &line, "")
		append(&paths, line)
		write_line(&b, &line, strings.concatenate({document_path(w, f.uri), ":"}, context.temp_allocator))
		if len(f.lines) == 0 do continue
		width := len(fmt.tprint(f.lines[len(f.lines) - 1].number))
		next, shift := 0, 0 // the first match that may touch the line
		previous := 0
		for l in f.lines {
			// A gap, as soon as there is context
			if previous > 0 && l.number != previous + 1 && has_context(f.lines) do write_line(&b, &line, "")
			previous = l.number
			fmt.sbprintf(&b, "  %*d%s", width, l.number, ": " if l.is_match else "  ")
			prefix := 2 + width + 2
			offset := 0
			for shift < len(f.shifts) && f.shifts[shift].line < l.number do shift += 1
			if shift < len(f.shifts) && f.shifts[shift].line == l.number do offset = f.shifts[shift].shift
			length := base.utf16_length(l.text)
			for next < len(f.matches) && f.matches[next].end_line_number < l.number do next += 1
			for i in next ..< len(f.matches) {
				m := f.matches[i]
				if m.start_line_number > l.number do break
				if m.end_line_number < l.number do continue
				start := m.start_column + offset if m.start_line_number == l.number else 1
				end := m.end_column + offset if m.end_line_number == l.number else length + 1
				start, end = clamp(start, 1, length + 1), clamp(end, 1, length + 1)
				if m.start_line_number < l.number && end == 1 do continue // only the line end before
				append(&matches, Document_Match{{line, prefix + start, line, prefix + end}, m.start_line_number < l.number})
			}
			write_line(&b, &line, l.text)
		}
	}
	out.text, out.matches, out.paths = strings.to_string(b), matches[:], paths[:]
	return
}

@(private = "file")
has_context :: proc(lines: []Context_Line) -> bool {
	for l in lines do if !l.is_match do return true
	return false
}

// Paths ---------------------------------------------------------------------------------------------------------------

@(private = "file")
FOLDER_SEPARATOR :: " • "

// "src/a.odin", "folder • src/a.odin" with several folders, or the whole path. Temp allocator.
@(private = "file")
document_path :: proc(w: ^wb.Workbench, uri: base.Uri) -> string {
	t := context.temp_allocator
	if uri.scheme != "file" do return base.uri_to_string(uri, allocator = t)
	path := base.uri_fs_path(uri, t)
	folder := platform.workspace_get_folder(w.workspace, uri) if w.workspace != nil else nil
	if folder == nil do return path
	root := trim_slash(base.uri_fs_path(folder.uri, t))
	if !is_below(path, root) do return path
	rest := strings.trim_prefix(path[len(root):], "/")
	if len(w.workspace.folders) == 1 do return rest
	return strings.concatenate({folder.name, FOLDER_SEPARATOR, rest}, t)
}

// The other way round. Temp allocator.
@(private = "file")
document_uri :: proc(w: ^wb.Workbench, text: string) -> (uri: base.Uri, ok: bool) {
	t := context.temp_allocator
	if text == "" do return
	if base.path_is_absolute(text) do return base.uri_file(text, t), true
	if text == "~" || strings.has_prefix(text, "~/") {
		return base.uri_file(strings.concatenate({base.home_folder(t), text[1:]}, t), t), true
	}
	if strings.has_prefix(text, "untitled:") do return base.uri_parse(text, allocator = t), true
	if w.workspace == nil || len(w.workspace.folders) == 0 do return
	if at := strings.index(text, FOLDER_SEPARATOR); at > 0 && len(w.workspace.folders) > 1 {
		for folder in w.workspace.folders do if folder.name == text[:at] do return base.resources_join_path(folder.uri, text[at + len(FOLDER_SEPARATOR):], allocator = t), true
	}
	return base.resources_join_path(w.workspace.folders[0].uri, text, allocator = t), true
}

// Where a line of the document points to.
@(private)
document_target :: proc(w: ^wb.Workbench, model: ^ec.Text_Model, position: ec.Position) -> (uri: base.Uri, target: Maybe(ec.Position), ok: bool) {
	t := context.temp_allocator
	text := base.utf16_to_string(ec.text_model_get_line_content(model, position.line_number), t)
	line := 0
	if number, prefix, is_result := parse_result_line(text); is_result {
		target = ec.Position{number, max(1, position.column - prefix)}
		line = position.line_number - 1
	} else if strings.trim_space(text) == "" || !is_path_line(text) {
		return
	} else {
		line = position.line_number
	}
	for ; line >= 1; line -= 1 {
		above := base.utf16_to_string(ec.text_model_get_line_content(model, line), t)
		if !is_path_line(above) do continue
		uri, ok = document_uri(w, strings.trim_right_space(above)[:len(strings.trim_right_space(above)) - 1])
		return
	}
	return
}

@(private)
is_path_line :: proc(text: string) -> bool {
	s := strings.trim_right_space(text)
	return len(s) > 1 && s[len(s) - 1] == ':' && s[0] != ' ' && s[0] != '\t' && s[0] != '#'
}

// "  12: text" or "  12  text". `prefix`: what is before the text, in characters.
@(private)
parse_result_line :: proc(text: string) -> (number, prefix: int, ok: bool) {
	i := 0
	for i < len(text) && text[i] == ' ' do i += 1
	if i < 2 do return
	start := i
	for i < len(text) && text[i] >= '0' && text[i] <= '9' do i += 1
	if i == start || i - start > 9 do return
	if i == len(text) do return // a trimmed line without text
	if text[i] != ':' && text[i] != ' ' do return
	number = strconv.parse_int(text[start:i], 10) or_else 0
	i += 1
	if i < len(text) && text[i] == ' ' do i += 1
	else if i < len(text) do return 0, 0, false
	return number, i, number > 0
}

// The header ----------------------------------------------------------------------------------------------------------

@(private = "file")
HEADERS := [?]string{"# Query:", "# Flags:", "# Including:", "# Excluding:", "# ContextLines:"}

// Ends with an empty line. Temp allocator.
@(private)
document_header :: proc(s: Widget_State) -> string {
	b := strings.builder_make(context.temp_allocator)
	put :: proc(b: ^strings.Builder, name, value: string) {
		if value != "" do fmt.sbprintf(b, "%s %s\n", name, value)
	}
	escaped, _ := strings.replace_all(s.query, "\\", "\\\\", context.temp_allocator)
	escaped, _ = strings.replace_all(escaped, "\n", "\\n", context.temp_allocator)
	fmt.sbprintf(&b, "%s %s\n", HEADERS[0], escaped)
	flags := make([dynamic]string, context.temp_allocator)
	if s.match_case do append(&flags, "CaseSensitive")
	if s.whole_word do append(&flags, "WordMatch")
	if s.is_regex do append(&flags, "RegExp")
	if s.only_open_editors do append(&flags, "OpenEditors")
	if s.ignore_exclude_settings do append(&flags, "IgnoreExcludeSettings")
	put(&b, HEADERS[1], strings.join(flags[:], " ", context.temp_allocator))
	put(&b, HEADERS[2], s.include)
	put(&b, HEADERS[3], s.exclude)
	if s.context_lines > 0 do put(&b, HEADERS[4], wb.sh_int(s.context_lines))
	strings.write_byte(&b, '\n')
	return strings.to_string(b)
}

// Splits a file. Both borrow from `text`, except for the query, which is in the temp allocator.
@(private)
document_parse :: proc(text: string) -> (s: Widget_State, body: string) {
	body = text
	for len(body) > 0 && body[0] == '#' {
		end := strings.index_byte(body, '\n')
		line := body if end < 0 else body[:end]
		body = "" if end < 0 else body[end + 1:]
		line = strings.trim_suffix(line, "\r")
		for name, i in HEADERS {
			if !strings.has_prefix(line, name) do continue
			value := strings.trim_prefix(line[len(name):], " ")
			switch i {
			case 0: s.query = unescape(value)
			case 1:
				for flag in strings.fields(value, context.temp_allocator) do switch flag {
				case "CaseSensitive": s.match_case = true
				case "WordMatch": s.whole_word = true
				case "RegExp": s.is_regex = true
				case "OpenEditors": s.only_open_editors = true
				case "IgnoreExcludeSettings": s.ignore_exclude_settings = true
				}
			case 2: s.include = strings.trim_space(value)
			case 3: s.exclude = strings.trim_space(value)
			case 4: s.context_lines = clamp(strconv.parse_int(strings.trim_space(value), 10) or_else 0, 0, 1000)
			}
			break
		}
	}
	if strings.has_prefix(body, "\r\n") do body = body[2:]
	else if strings.has_prefix(body, "\n") do body = body[1:]
	s.show_details = s.include != "" || s.exclude != "" || s.only_open_editors || s.ignore_exclude_settings
	return
}

@(private = "file")
unescape :: proc(value: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(value); i += 1 {
		if value[i] == '\\' && i + 1 < len(value) && (value[i + 1] == 'n' || value[i + 1] == '\\') {
			i += 1
			strings.write_byte(&b, '\n' if value[i] == 'n' else '\\')
		} else do strings.write_byte(&b, value[i])
	}
	return strings.to_string(b)
}
