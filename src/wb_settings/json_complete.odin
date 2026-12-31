// Suggestions and hovers in settings.json, keybindings.json and the other files of json_documents.odin. Behaviour follows
// vscode-json-languageservice (MIT) and vscode/extensions/configuration-editing (MIT); written for Hypercode.
package wb_settings

import "core:fmt"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"
import wb "hc:workbench"

// Where an offset is, found by reading the tokens in front of it, so it works in unfinished documents too.
@(private = "file")
Json_Place :: struct {
	in_comment:   bool,
	in_key:       bool, // else a value is expected
	nothing:      bool, // between a complete value and the next comma
	container:    int, // offset of the brace or bracket around it; -1 at the top
	in_array:     bool,
	index:        int, // in the array
	key:          string, // temp: the key whose value it is
	outer_key:    string, // temp: the key that the container belongs to
	token_start:  int, // the token under the cursor; both the offset itself without one
	token_end:    int,
	in_string:    bool,
	colon_follows: bool,
	comma_needed: bool,
}

@(private = "file")
Level :: struct {
	offset:    int,
	is_array:  bool,
	index:     int,
	key:       string,
	after_colon, has_value: bool,
}

@(private = "file")
place_of :: proc(text: string16, offset: int) -> (p: Json_Place) {
	scanner := base.json_scanner_create(text, false, context.temp_allocator)
	levels := make([dynamic]Level, context.temp_allocator)
	append(&levels, Level{offset = -1, is_array = true})
	p.token_start, p.token_end = offset, offset
	touched := false // the token under the cursor was found
	for {
		kind := base.json_scanner_scan(&scanner)
		start := scanner.token_offset
		end := scanner.pos
		if kind == .EOF do break
		is_word := kind >= .Null_Keyword && kind <= .Numeric_Literal || kind == .Unknown
		if kind == .Line_Comment_Trivia && offset > start && offset <= end do p.in_comment = true
		if kind == .Block_Comment_Trivia && offset > start && offset < end do p.in_comment = true
		if p.in_comment do return
		if start >= offset && !(is_word && start == offset) do break
		if is_word && offset >= start && offset <= end {
			closed := kind == .String_Literal && end - start >= 2 && scanner.token_error != .Unexpected_End_Of_String
			// Behind the closing quote nothing more belongs to the text, but the word can still be replaced
			p.token_start, p.token_end = start, end
			p.in_string = kind == .String_Literal && offset > start && (offset < end || !closed)
			touched = true
			break
		}
		level := &levels[len(levels) - 1]
		#partial switch kind {
		case .Open_Brace_Token, .Open_Bracket_Token:
			level.has_value = true
			append(&levels, Level{offset = start, is_array = kind == .Open_Bracket_Token})
		case .Close_Brace_Token, .Close_Bracket_Token:
			if len(levels) > 1 do pop(&levels)
		case .Comma_Token:
			level.index += 1
			level.after_colon, level.has_value, level.key = false, false, ""
		case .Colon_Token:
			level.after_colon, level.has_value = true, false
		case .String_Literal:
			if !level.is_array && !level.after_colon {
				if level.key != "" { // a comma is missing
					level.has_value = false
				}
				level.key = to8(scanner.value)
			} else do level.has_value = true
		case .Null_Keyword, .True_Keyword, .False_Keyword, .Numeric_Literal, .Unknown:
			level.has_value = true
		}
	}
	level := levels[len(levels) - 1]
	p.container, p.in_array, p.index = level.offset, level.is_array, level.index
	if len(levels) > 1 do p.outer_key = levels[len(levels) - 2].key
	p.in_key = !level.is_array && !level.after_colon
	p.key = level.key
	p.nothing = level.has_value || p.in_key && level.key != "" && !touched
	// What comes behind the cursor
	base.json_scanner_set_position(&scanner, p.token_end)
	for {
		kind := base.json_scanner_scan(&scanner)
		if kind >= .Line_Comment_Trivia && kind <= .Trivia do continue
		p.colon_follows = kind == .Colon_Token
		p.comma_needed = kind != .Colon_Token && kind != .Comma_Token && kind != .Close_Brace_Token && kind != .Close_Bracket_Token && kind != .EOF
		break
	}
	return
}

@(private = "file")
Collector :: struct {
	arena:   ^Answer_Arena,
	items:   [dynamic]ec.Completion_Item,
	labels:  base.Js_Set(string), // temp
	range:   ec.Completion_Item_Ranges,
	comma:   string,
	windows: bool,
}

@(private = "file")
propose :: proc(c: ^Collector, label: string, insert: string, kind: ec.Completion_Item_Kind, is_snippet: bool, documentation: string, filter := "", detail := "", sort := "", tags: ec.Completion_Item_Tags = {}) {
	if label == "" || !base.js_set_add(&c.labels, label) do return
	a := answer_arena_allocator(c.arena)
	item := ec.Completion_Item {
		label       = {label = base.string_to_utf16(label, a)},
		kind        = kind,
		tags        = tags,
		detail      = strings.clone(detail, a),
		insert_text = base.string_to_utf16(insert, a),
		filter_text = base.string_to_utf16(filter if filter != "" else label, a),
		sort_text   = base.string_to_utf16(sort, a),
		range       = c.range,
	}
	if is_snippet do item.insert_text_rules = {.Insert_As_Snippet}
	if documentation != "" {
		m: base.Markdown_String
		base.markdown_string_init(&m, documentation, {}, a)
		item.documentation = m
	}
	append(&c.items, item)
}

// The description of a schema as Markdown.
@(private)
schema_markdown :: proc(s: ^base.Json_Schema) -> string {
	if text, ok := s.markdown_description.?; ok do return text
	if text, ok := s.description.?; ok do return text
	return ""
}

@(private = "file")
schema_documentation :: proc(ref: Schema_Ref) -> string {
	list := make([dynamic]Schema_Ref, context.temp_allocator)
	schema_expand(ref, &list)
	for r in list do if text := schema_markdown(r.schema); text != "" do return text
	return ""
}

@(private)
snippet_escape :: proc(text: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for ch in transmute([]u8)text {
		if ch == '$' || ch == '}' || ch == '\\' do strings.write_byte(&b, '\\')
		strings.write_byte(&b, ch)
	}
	return strings.to_string(b)
}

// JSON as the text of a snippet. Strings of a schema's snippet may hold placeholders, and "^..." stands for text without quotes.
@(private = "file")
write_body :: proc(b: ^strings.Builder, value: base.Js_Value, depth: int, is_snippet: bool) {
	indent :: proc(b: ^strings.Builder, depth: int) {
		strings.write_byte(b, '\n')
		for _ in 0 ..< depth do strings.write_byte(b, '\t')
	}
	#partial switch v in value {
	case ^base.Js_Object:
		if base.js_map_len(&v.props) == 0 {
			strings.write_string(b, "{$1\\}" if !is_snippet else "{}")
			return
		}
		strings.write_byte(b, '{')
		cursor: base.Js_Map_Cursor
		first := true
		for key, child in base.js_map_next(&v.props, &cursor) {
			if !first do strings.write_byte(b, ',')
			first = false
			indent(b, depth + 1)
			write_body(b, base.Js_Value(key), depth + 1, is_snippet)
			strings.write_string(b, ": ")
			write_body(b, child, depth + 1, is_snippet)
		}
		indent(b, depth)
		strings.write_string(b, "}" if is_snippet else "\\}")
	case ^base.Js_Array:
		if len(v.items) == 0 {
			strings.write_string(b, "[$1]" if !is_snippet else "[]")
			return
		}
		strings.write_byte(b, '[')
		for child, i in v.items {
			if i > 0 do strings.write_byte(b, ',')
			indent(b, depth + 1)
			write_body(b, child, depth + 1, is_snippet)
		}
		indent(b, depth)
		strings.write_byte(b, ']')
	case string:
		if is_snippet && strings.has_prefix(v, "^") do strings.write_string(b, v[1:])
		else if is_snippet do strings.write_string(b, json_value_text(v))
		else do strings.write_string(b, snippet_escape(json_value_text(v)))
	case: strings.write_string(b, json_value_text(value))
	}
}

@(private = "file")
snippet_text :: proc(s: base.Json_Schema_Snippet) -> string {
	if text, ok := s.body_text.?; ok do return text
	b := strings.builder_make(context.temp_allocator)
	write_body(&b, s.body, 0, true)
	return strings.to_string(b)
}

// A value to start with, as the text of a snippet.
@(private = "file")
value_snippet :: proc(ref: Schema_Ref) -> string {
	list := make([dynamic]Schema_Ref, context.temp_allocator)
	schema_expand(ref, &list)
	for r in list {
		s := r.schema
		if len(s.default_snippets) == 1 do return snippet_text(s.default_snippets[0])
		if s.default != nil {
			#partial switch v in s.default {
			case string: return fmt.tprintf("\"${{1:%s}\"", snippet_escape(strings.trim_suffix(strings.trim_prefix(json_value_text(v), "\""), "\"")))
			case bool, f64: return fmt.tprintf("${{1:%s}", json_value_text(v))
			case base.Js_Null:
			case:
				b := strings.builder_make(context.temp_allocator)
				write_body(&b, v, 0, false)
				return strings.to_string(b)
			}
		}
	}
	for r in list {
		s := r.schema
		if len(s.enum_) == 1 do return snippet_escape(json_value_text(s.enum_[0]))
		if len(s.enum_) > 1 do return "$1"
		switch {
		case .Boolean in s.type: return "${1:false}"
		case .String in s.type: return "\"$1\""
		case .Object in s.type: return "{$1}"
		case .Array in s.type: return "[$1]"
		case .Integer in s.type || .Number in s.type: return "${1:0}"
		}
	}
	return "$1"
}

// The schemas of the values at the place.
@(private = "file")
schemas_of_values :: proc(p: Json_Place, matches: []Schema_Ref) -> []Schema_Ref {
	out := make([dynamic]Schema_Ref, context.temp_allocator)
	for m in matches {
		s := m.schema
		if p.in_array {
			if list, ok := s.items.([]^base.Json_Schema); ok && p.index < len(list) do schema_expand({list[p.index], m.root}, &out)
			else if p.index < len(s.prefix_items) do schema_expand({s.prefix_items[p.index], m.root}, &out)
			else if item, single := s.items.(^base.Json_Schema); single do schema_expand({item, m.root}, &out)
			else if extra, more := s.additional_items.(^base.Json_Schema); more do schema_expand({extra, m.root}, &out)
			continue
		}
		if child, ok := base.js_map_get(&s.properties, p.key); ok {
			schema_expand({child, m.root}, &out)
			continue
		}
		found := false
		cursor: base.Js_Map_Cursor
		for pattern, child in base.js_map_next(&s.pattern_properties, &cursor) do if pattern_matches(pattern, p.key) {
			schema_expand({child, m.root}, &out)
			found = true
		}
		if extra, ok := s.additional_properties.(^base.Json_Schema); ok && !found do schema_expand({extra, m.root}, &out)
	}
	return out[:]
}

@(private = "file")
find_container :: proc(node: ^base.Json_Node, offset: int) -> ^base.Json_Node {
	if node == nil do return nil
	if node.offset == offset && (node.type == .Object || node.type == .Array) do return node
	for child in node.children do if found := find_container(child, offset); found != nil do return found
	return nil
}

@(private = "file")
propose_properties :: proc(c: ^Collector, p: Json_Place, container: ^base.Json_Node, matches: []Schema_Ref) {
	insert_of :: proc(c: ^Collector, p: Json_Place, name: string, ref: Schema_Ref) -> (string, bool) {
		if p.colon_follows do return json_value_text(name), false
		return joined(snippet_escape(json_value_text(name)), ": ", value_snippet(ref), c.comma), true
	}
	present := make(map[string]bool, context.temp_allocator)
	if container != nil do for property in container.children {
		if len(property.children) == 0 do continue
		key := property.children[0]
		if p.token_start >= key.offset && p.token_start <= key.offset + max(key.length, 0) do continue // the one that is written now
		present[key.value.(string) or_else ""] = true
	}
	if container == nil || len(container.children) == 0 do propose_snippets(c, matches, true)
	for m in matches {
		cursor: base.Js_Map_Cursor
		for name, child in base.js_map_next(&m.schema.properties, &cursor) {
			if child == nil || name in present || (child.do_not_suggest.? or_else false) do continue
			_, is_deprecated := child.deprecation_message.?
			if is_deprecated do continue
			insert, is_snippet := insert_of(c, p, name, {child, m.root})
			propose(c, name, insert, .Property, is_snippet, schema_documentation({child, m.root}), json_value_text(name), sort = child.suggest_sort_text.? or_else "")
		}
		names := make([dynamic]Schema_Ref, context.temp_allocator)
		if m.schema.property_names != nil do schema_expand({m.schema.property_names, m.root}, &names)
		for n in names do for v in n.schema.enum_ do if name, ok := v.(string); ok && name not_in present {
			value: Schema_Ref
			if extra, has_extra := m.schema.additional_properties.(^base.Json_Schema); has_extra do value = {extra, m.root}
			insert, is_snippet := insert_of(c, p, name, value)
			propose(c, name, insert, .Property, is_snippet, "", json_value_text(name))
		}
	}
}

@(private = "file")
propose_snippets :: proc(c: ^Collector, schemas: []Schema_Ref, for_properties: bool) {
	for r in schemas do for s in r.schema.default_snippets {
		text: string
		if for_properties {
			// The braces are already there: only the content of the object
			o, ok := s.body.(^base.Js_Object)
			if !ok do continue
			b := strings.builder_make(context.temp_allocator)
			cursor: base.Js_Map_Cursor
			first := true
			for key, child in base.js_map_next(&o.props, &cursor) {
				if !first do strings.write_string(&b, ",\n")
				first = false
				write_body(&b, base.Js_Value(key), 0, true)
				strings.write_string(&b, ": ")
				write_body(&b, child, 0, true)
			}
			text = strings.to_string(b)
		} else do text = snippet_text(s)
		label := s.label.? or_else one_line(text)
		propose(c, label, joined(text, c.comma), .Snippet, true, s.description.? or_else "", joined("\"", label, "\""))
	}
}

@(private = "file")
one_line :: proc(text: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	in_space := false
	for ch in text {
		if ch == '\n' || ch == '\t' || ch == ' ' {
			if !in_space do strings.write_byte(&b, ' ')
			in_space = true
			continue
		}
		in_space = false
		strings.write_rune(&b, ch)
	}
	line := strings.to_string(b)
	return joined(line[:57], "...") if len(line) > 60 && line[56] < 0x80 && line[57] < 0x80 else line
}

@(private = "file")
propose_values :: proc(c: ^Collector, schemas: []Schema_Ref) {
	value_item :: proc(c: ^Collector, v: base.Js_Value, documentation, detail: string) {
		text := json_value_text(v)
		#partial switch _ in v {
		case ^base.Js_Object, ^base.Js_Array:
			b := strings.builder_make(context.temp_allocator)
			write_body(&b, v, 0, false)
			propose(c, one_line(text), joined(strings.to_string(b), c.comma), .Value, true, documentation, text, detail)
		case: propose(c, text, joined(text, c.comma), .Value, false, documentation, text, detail)
		}
	}
	for r in schemas {
		s := r.schema
		for v, i in s.enum_ {
			documentation := ""
			if i < len(s.markdown_enum_descriptions) do documentation = s.markdown_enum_descriptions[i]
			if documentation == "" && i < len(s.enum_descriptions) do documentation = s.enum_descriptions[i]
			value_item(c, v, documentation, "Default value" if base.js_value_equals(v, s.default) else "")
		}
		if s.const_ != nil do value_item(c, s.const_, schema_markdown(s), "")
	}
	propose_snippets(c, schemas, false)
	for r in schemas {
		s := r.schema
		if s.default != nil && len(s.enum_) == 0 {
			if _, is_null := s.default.(base.Js_Null); !is_null do value_item(c, s.default, "", "Default value")
		}
		for v in s.examples do value_item(c, v, "", "")
		if .Boolean in s.type {
			value_item(c, true, "", "")
			value_item(c, false, "", "")
		}
		if .Null in s.type do propose(c, "null", joined("null", c.comma), .Value, false, "")
		if len(c.items) == 0 {
			if .Object in s.type do propose(c, "{}", joined("{$1}", c.comma), .Value, true, "New object")
			if .Array in s.type do propose(c, "[]", joined("[$1]", c.comma), .Value, true, "New array")
		}
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Parts of strings

// Words of a `when` clause: context keys, and operators behind a key.
@(private)
context_key_proposals :: proc(before: string) -> (word_start: int, operators: bool) {
	word_start = len(before)
	for word_start > 0 {
		ch := before[word_start - 1]
		switch ch {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', '_', '-', ':': word_start -= 1; continue
		}
		break
	}
	rest := strings.trim_right_space(before[:word_start])
	if len(rest) > 0 && len(rest) < word_start {
		last := rest[len(rest) - 1]
		operators = last != '&' && last != '|' && last != '(' && last != '!' && last != '=' && last != '~' && last != '<' && last != '>' && !strings.has_suffix(rest, " in") && !strings.has_suffix(rest, " not")
	}
	return
}

@(private)
WHEN_OPERATORS := [?][2]string{
	{"&&", "And"}, {"||", "Or"}, {"==", "Equal"}, {"!=", "Not equal"}, {"=~", "Matches a regular expression"},
	{"in", "Is in a list"}, {"not in", "Is not in a list"}, {">", "Greater"}, {">=", "Greater or equal"}, {"<", "Less"}, {"<=", "Less or equal"},
}

@(private = "file")
TITLE_VARIABLES := [?][2]string{
	{"activeEditorShort", "the file name (e.g. myFile.txt)"}, {"activeEditorMedium", "the path of the file relative to the workspace folder (e.g. myFolder/myFileFolder/myFile.txt)"},
	{"activeEditorLong", "the full path of the file (e.g. /Users/Development/myFolder/myFileFolder/myFile.txt)"}, {"activeFolderShort", "the name of the folder the file is contained in (e.g. myFileFolder)"},
	{"activeFolderMedium", "the path of the folder the file is contained in, relative to the workspace folder (e.g. myFolder/myFileFolder)"}, {"activeFolderLong", "the full path of the folder the file is contained in (e.g. /Users/Development/myFolder/myFileFolder)"},
	{"rootName", "name of the workspace with optional remote name and workspace indicator if applicable"}, {"rootPath", "file path of the workspace (e.g. /Users/Development/myWorkspace)"},
	{"folderName", "name of the workspace folder the file is contained in (e.g. myFolder)"}, {"folderPath", "file path of the workspace folder the file is contained in (e.g. /Users/Development/myFolder)"},
	{"appName", "the name of the application"}, {"dirty", "an indicator for when the active editor has unsaved changes"}, {"separator", "a conditional separator (' - ') that only shows when surrounded by variables with values"},
}

@(private)
SNIPPET_VARIABLES := [?][2]string{
	{"TM_SELECTED_TEXT", "The currently selected text or the empty string"}, {"TM_CURRENT_LINE", "The contents of the current line"}, {"TM_CURRENT_WORD", "The contents of the word under cursor or the empty string"},
	{"TM_LINE_INDEX", "The zero-index based line number"}, {"TM_LINE_NUMBER", "The one-index based line number"}, {"TM_FILENAME", "The filename of the current document"},
	{"TM_FILENAME_BASE", "The filename of the current document without its extensions"}, {"TM_DIRECTORY", "The directory of the current document"}, {"TM_DIRECTORY_BASE", "The base directory name of the current document"},
	{"TM_FILEPATH", "The full file path of the current document"}, {"RELATIVE_FILEPATH", "The relative (to the opened workspace or folder) file path of the current document"}, {"CLIPBOARD", "The contents of the clipboard"},
	{"CURSOR_INDEX", "The zero-based cursor number"}, {"CURSOR_NUMBER", "The one-based cursor number"},
	{"WORKSPACE_NAME", "The name of the opened workspace or folder"}, {"WORKSPACE_FOLDER", "The path of the opened workspace or folder"}, {"CURRENT_YEAR", "The current year"}, {"CURRENT_YEAR_SHORT", "The current year's last two digits"},
	{"CURRENT_MONTH", "The month as two digits (example '02')"}, {"CURRENT_MONTH_NAME", "The full name of the month (example 'July')"}, {"CURRENT_MONTH_NAME_SHORT", "The short name of the month (example 'Jul')"},
	{"CURRENT_DATE", "The day of the month as two digits (example '08')"}, {"CURRENT_DAY_NAME", "The name of day (example 'Monday')"}, {"CURRENT_DAY_NAME_SHORT", "The short name of the day (example 'Mon')"},
	{"CURRENT_HOUR", "The current hour in 24-hour clock format"}, {"CURRENT_MINUTE", "The current minute as two digits"}, {"CURRENT_SECOND", "The current second as two digits"},
	{"CURRENT_SECONDS_UNIX", "The number of seconds since the Unix epoch"}, {"CURRENT_TIMEZONE_OFFSET", "The current UTC time zone offset as +HH:MM or -HH:MM (example \"-07:00\")."},
	{"RANDOM", "6 random Base-10 digits"}, {"RANDOM_HEX", "6 random Base-16 digits"}, {"UUID", "A Version 4 UUID"},
	{"BLOCK_COMMENT_START", "Example output: in PHP /* or in HTML <!--"}, {"BLOCK_COMMENT_END", "Example output: in PHP */ or in HTML -->"}, {"LINE_COMMENT", "Example output: in PHP //"},
}

// Suggestions for a word inside of a string. false when the strings have nothing special.
@(private = "file")
propose_in_string :: proc(c: ^Collector, w: ^wb.Workbench, kind: Json_Kind, p: Json_Place, text: string16, offset: int, position: ec.Position) -> bool {
	before := to8(text[p.token_start + 1:offset])
	set_range :: proc(c: ^Collector, position: ec.Position, back: int) {
		r := ec.Range{position.line_number, position.column - back, position.line_number, position.column}
		c.range = {r, r}
	}
	switch {
	case kind == .Keybindings && !p.in_key && p.key == "when":
		start, operators := context_key_proposals(before)
		set_range(c, position, base.utf16_length(before[start:]))
		if operators do for o in WHEN_OPERATORS do propose(c, o[0], joined(o[0], " "), .Operator, false, o[1])
		else do for info in platform.raw_context_key_all() do propose(c, info.key, info.key, .Constant, false, info.description, detail = info.type)
		return true
	case (kind == .User_Settings || kind == .Folder_Settings || kind == .Workspace_File) && !p.in_key && p.key == "window.title":
		i := strings.last_index(before, "${")
		if i < 0 || strings.contains(before[i:], "}") {
			set_range(c, position, 0)
			for v in TITLE_VARIABLES do propose(c, v[0], joined("${", v[0], "}"), .Variable, false, v[1])
		} else {
			set_range(c, position, base.utf16_length(before[i + 2:]))
			closed := offset < len(text) && base.text_units(text)[offset] == '}'
			for v in TITLE_VARIABLES do propose(c, v[0], v[0] if closed else joined(v[0], "}"), .Variable, false, v[1])
		}
		return true
	case (kind == .Language_Snippets || kind == .Global_Snippets) && !p.in_key && (p.key == "body" || p.in_array && p.outer_key == "body"):
		i := strings.last_index_byte(before, '$')
		if i < 0 || i > 0 && before[i - 1] == '\\' do return true
		word := strings.trim_prefix(before[i + 1:], "{")
		for ch in transmute([]u8)word do if !(ch >= 'A' && ch <= 'Z' || ch >= 'a' && ch <= 'z' || ch >= '0' && ch <= '9' || ch == '_') do return true
		set_range(c, position, base.utf16_length(word))
		for v in SNIPPET_VARIABLES do propose(c, v[0], v[0], .Variable, false, v[1])
		return true
	case kind == .Global_Snippets && !p.in_key && p.key == "scope":
		start := strings.last_index_byte(before, ',') + 1
		for start < len(before) && before[start] == ' ' do start += 1
		set_range(c, position, base.utf16_length(before[start:]))
		propose_languages(c, w, false)
		return true
	}
	return false
}

@(private = "file")
propose_languages :: proc(c: ^Collector, w: ^wb.Workbench, quoted: bool) {
	for l in ec.language_service_get_sorted_registered_language_names(w.editor_services.languages, context.temp_allocator) {
		id := l.language_id
		if quoted do propose(c, json_value_text(id), joined(json_value_text(id), c.comma), .Value, false, "", json_value_text(id), l.language_name)
		else do propose(c, id, id, .Value, false, "", detail = l.language_name)
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// The provider

@(private = "file")
Json_Providers :: struct {
	window:      int,
	completions: ec.Completion_Item_Provider,
	hovers:      ec.Hover_Provider,
	store:       base.Disposable_Store,
}

@(private = "file")
trigger_characters := [?]string16{"\"", ":", "$"}

// Files that may hold one of the kinds; json_kind_of decides.
@(private)
JSON_SELECTOR := [?]ec.Language_Selector_Item{
	ec.Language_Filter{pattern = "**/*.json"},
	ec.Language_Filter{pattern = "**/*.jsonc"},
	ec.Language_Filter{pattern = "**/*.code-workspace"},
	ec.Language_Filter{pattern = "**/*.code-snippets"},
}

@(private)
json_providers_create :: proc(w: ^wb.Workbench) -> rawptr {
	p := new(Json_Providers, heap())
	p.window = w.id
	p.store.items.allocator = heap()
	p.completions = {data = p, debug_display_name = "settingsJson", trigger_characters = trigger_characters[:], provide_completion_items = provide_completions}
	p.hovers = {data = p, provide_hover = provide_hover}
	base.store_add(&p.store, ec.language_feature_registry_register(&w.editor_services.language_features.completion_provider, JSON_SELECTOR[:], &p.completions))
	base.store_add(&p.store, ec.language_feature_registry_register(&w.editor_services.language_features.hover_provider, JSON_SELECTOR[:], &p.hovers))
	return p
}

@(private)
json_providers_destroy :: proc(data: rawptr) {
	p := (^Json_Providers)(data)
	base.store_destroy(&p.store)
	free(p, heap())
}

@(private = "file")
provide_completions :: proc(data: rawptr, model: ^ec.Text_Model, position: ec.Position, completion_context: ec.Completion_Context, _: base.Cancellation_Token) -> ^base.Promise(Maybe(ec.Completion_List)) {
	nothing :: proc() -> ^base.Promise(Maybe(ec.Completion_List)) {return base.promise_resolved(Maybe(ec.Completion_List)(nil))}
	w, kind := json_kind_of_model((^Json_Providers)(data).window, model)
	if kind == .None || kind == .Default_Settings || kind == .Default_Keybindings do return nothing()
	text := ec.text_model_get_value(model, allocator = context.temp_allocator)
	offset := ec.text_model_get_offset_at(model, position)
	p := place_of(text, offset)
	if p.in_comment || p.nothing do return nothing()

	arena := answer_arena_create()
	c := Collector{arena = arena, comma = "," if p.comma_needed else ""}
	c.items.allocator = answer_arena_allocator(arena)
	base.js_set_init(&c.labels, context.temp_allocator)
	start := ec.text_model_get_position_at(model, p.token_start)
	end := ec.text_model_get_position_at(model, p.token_end)
	if start.line_number != position.line_number do start = position
	if end.line_number != position.line_number do end = position
	c.range = {
		insert = {position.line_number, start.column, position.line_number, position.column},
		replace = {position.line_number, start.column, position.line_number, end.column},
	}
	if p.in_string && propose_in_string(&c, w, kind, p, text, offset, position) do return completion_answer(arena, c.items[:])

	tree: base.Json_Tree
	base.json_parse_tree(&tree, text, nil, {allow_trailing_comma = true, allow_empty_content = true})
	defer base.json_tree_destroy(&tree)
	schema := json_schema_of_kind(kind)
	if schema == nil do return completion_answer(arena, c.items[:])
	if p.container < 0 {
		list := make([dynamic]Schema_Ref, context.temp_allocator)
		schema_expand({schema, schema}, &list)
		propose_values(&c, list[:])
		return completion_answer(arena, c.items[:])
	}
	container := find_container(tree.root, p.container)
	matches := json_schemas_of(tree.root, container, schema)
	in_settings := kind == .User_Settings || kind == .Folder_Settings || kind == .Workspace_File
	if p.in_key {
		propose_properties(&c, p, container, matches)
		if in_settings && (p.outer_key == "files.exclude" || p.outer_key == "search.exclude" || p.outer_key == "files.watcherExclude") do propose_patterns(&c, p)
	} else {
		if in_settings && p.outer_key == "files.associations" do propose_languages(&c, w, true)
		propose_values(&c, schemas_of_values(p, matches))
	}
	return completion_answer(arena, c.items[:])
}

@(private = "file")
propose_patterns :: proc(c: ^Collector, p: Json_Place) {
	patterns := [?][3]string{
		{"Files by Extension", "**/*.${1:extension}", "Match all files of a specific file extension."},
		{"Files with Multiple Extensions", "**/*.{${1:ext1},${2:ext2}\\}", "Match all files with any of the file extensions."},
		{"Files with Path", "**/${1:/path/to/file}", "Match a file with a specific path"},
		{"Folder by Name (Top Level)", "${1:name}", "Match a top level folder with a specific name."},
		{"Folder by Name (Any Location)", "**/${1:name}", "Match a folder with a specific name in any location."},
	}
	for v in patterns do propose(c, v[0], joined("\"", v[1], "\"", "" if p.colon_follows else ": ${3:true}", c.comma if !p.colon_follows else ""), .Snippet, true, v[2], joined("\"", v[0], "\""))
}

// ---------------------------------------------------------------------------------------------------------------------
// Hover

@(private = "file")
provide_hover :: proc(data: rawptr, model: ^ec.Text_Model, position: ec.Position, _: base.Cancellation_Token, _: ec.Hover_Context) -> ^base.Promise(Maybe(ec.Hover)) {
	nothing :: proc() -> ^base.Promise(Maybe(ec.Hover)) {return base.promise_resolved(Maybe(ec.Hover)(nil))}
	w, kind := json_kind_of_model((^Json_Providers)(data).window, model)
	if kind == .None do return nothing()
	schema := json_schema_of_kind(kind)
	text := ec.text_model_get_value(model, allocator = context.temp_allocator)
	tree: base.Json_Tree
	base.json_parse_tree(&tree, text, nil, {allow_trailing_comma = true, allow_empty_content = true})
	defer base.json_tree_destroy(&tree)
	node := json_node_at(tree.root, ec.text_model_get_offset_at(model, position), len(text))
	if node == nil || node.type == .Object || node.type == .Array || node.type == .Property do return nothing()

	property := node.parent if node.parent != nil && node.parent.type == .Property else nil
	is_key := property != nil && property.children[0] == node
	name := property.children[0].value.(string) or_else "" if property != nil else ""
	b := strings.builder_make(context.temp_allocator)
	refs := make([dynamic]Schema_Ref, context.temp_allocator)
	if schema != nil {
		if is_key {
			for m in json_schemas_of(tree.root, property.parent, schema) do if child, ok := base.js_map_get(&m.schema.properties, name); ok do schema_expand({child, m.root}, &refs)
		}
		target := property.children[1] if is_key && len(property.children) > 1 else node
		if target != node || !is_key do append(&refs, ..json_schemas_of(tree.root, target, schema))
	}
	paragraph :: proc(b: ^strings.Builder, text: string) {
		if text == "" || strings.contains(strings.to_string(b^), text) do return
		if strings.builder_len(b^) > 0 do strings.write_string(b, "\n\n")
		strings.write_string(b, text)
	}
	for r in refs {
		if title, ok := r.schema.title.?; ok && title != "Keybindings configuration" do paragraph(&b, joined("**", title, "**"))
		paragraph(&b, schema_markdown(r.schema))
		if !is_key {
			value := base.json_get_node_value(node, context.temp_allocator)
			for v, i in r.schema.enum_ do if base.js_value_equals(v, value) {
				description := r.schema.markdown_enum_descriptions[i] if i < len(r.schema.markdown_enum_descriptions) else ""
				if description == "" && i < len(r.schema.enum_descriptions) do description = r.schema.enum_descriptions[i]
				if description != "" do paragraph(&b, fmt.tprintf("`%s`: %s", json_value_text(v), description))
			}
		}
		if message, ok := r.schema.markdown_deprecation_message.?; ok do paragraph(&b, message)
		else if plain, has_plain := r.schema.deprecation_message.?; has_plain do paragraph(&b, plain)
	}
	#partial switch kind {
	case .User_Settings, .Folder_Settings, .Workspace_File:
		if s, ok := base.js_map_get(platform.configuration_registry_get_configuration_properties(platform.get_configuration_registry()), name); ok && is_key {
			if s.default != nil do if _, big := s.default.(^base.Js_Object); !big do paragraph(&b, fmt.tprintf("Default: `%s`", json_value_text(s.default)))
			if kind != .User_Settings do paragraph(&b, scope_problem(w, kind, name, s))
		}
	case .Keybindings, .Default_Keybindings:
		if !is_key && name == "key" do for resolved in platform.keybinding_service_resolve_user_binding(w.services.keybindings, node.value.(string) or_else "") {
			if label, ok := resolved.get_label(resolved.data, context.temp_allocator).?; ok do paragraph(&b, fmt.tprintf("With the current keyboard layout: **%s**", label))
			break
		}
	}
	if strings.builder_len(b) == 0 do return nothing()
	start := ec.text_model_get_position_at(model, node.offset)
	end := ec.text_model_get_position_at(model, node_end(node, len(text)))
	return hover_answer(strings.to_string(b), {start.line_number, start.column, end.line_number, end.column})
}
