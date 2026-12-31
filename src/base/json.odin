// Ported from vscode/src/vs/base/common/json.ts (MIT)
//
// A fault tolerant scanner, parser and visitor for JSON with comments. It reads `string16`; all offsets and lengths are
// UTF-16 code units. Parsed keys and strings are UTF-8 (an escaped lone surrogate becomes U+FFFD).
package base

import "base:runtime"
import "core:mem/virtual"
import "core:strconv"

Json_Scan_Error :: enum u8 {
	None                      = 0,
	Unexpected_End_Of_Comment = 1,
	Unexpected_End_Of_String  = 2,
	Unexpected_End_Of_Number  = 3,
	Invalid_Unicode           = 4,
	Invalid_Escape_Character  = 5,
	Invalid_Character         = 6,
}

Json_Syntax_Kind :: enum u8 {
	Open_Brace_Token     = 1,
	Close_Brace_Token    = 2,
	Open_Bracket_Token   = 3,
	Close_Bracket_Token  = 4,
	Comma_Token          = 5,
	Colon_Token          = 6,
	Null_Keyword         = 7,
	True_Keyword         = 8,
	False_Keyword        = 9,
	String_Literal       = 10,
	Numeric_Literal      = 11,
	Line_Comment_Trivia  = 12,
	Block_Comment_Trivia = 13,
	Line_Break_Trivia    = 14,
	Trivia               = 15,
	Unknown              = 16,
	EOF                  = 17,
}

Json_Parse_Error_Code :: enum u8 {
	Invalid_Symbol            = 1,
	Invalid_Number_Format     = 2,
	Property_Name_Expected    = 3,
	Value_Expected            = 4,
	Colon_Expected            = 5,
	Comma_Expected            = 6,
	Close_Brace_Expected      = 7,
	Close_Bracket_Expected    = 8,
	End_Of_File_Expected      = 9,
	Invalid_Comment_Token     = 10,
	Unexpected_End_Of_Comment = 11,
	Unexpected_End_Of_String  = 12,
	Unexpected_End_Of_Number  = 13,
	Invalid_Unicode           = 14,
	Invalid_Escape_Character  = 15,
	Invalid_Character         = 16,
}

Json_Parse_Error :: struct {
	error:          Json_Parse_Error_Code,
	offset, length: int,
}

Json_Parse_Options :: struct {
	disallow_comments:    bool,
	allow_trailing_comma: bool,
	allow_empty_content:  bool,
}

JSON_PARSE_OPTIONS_DEFAULT :: Json_Parse_Options{allow_trailing_comma = true}

//#region Scanner

// Borrows the text. Free the decode buffer with json_scanner_destroy.
Json_Scanner :: struct {
	text:          string16,
	ignore_trivia: bool,
	pos:           int, // after the last read token
	value:         string16, // the last token's value (decoded for strings); borrowed until the next scan
	token_offset:  int,
	token:         Json_Syntax_Kind,
	token_error:   Json_Scan_Error,
	buffer:        [dynamic]u16,
}

// If ignore_trivia is set, whitespaces or comments are ignored.
json_scanner_create :: proc(text: string16, ignore_trivia := false, allocator := context.allocator) -> (s: Json_Scanner) {
	s = {text = text, ignore_trivia = ignore_trivia, token = .Unknown}
	s.buffer.allocator = allocator
	return
}

json_scanner_destroy :: proc(s: ^Json_Scanner) {
	delete(s.buffer)
	s^ = {}
}

// Sets the scan position to a new offset. A call to json_scanner_scan is needed to get the first token.
json_scanner_set_position :: proc(s: ^Json_Scanner, position: int) {
	s.pos = position
	s.value = ""
	s.token_offset = 0
	s.token = .Unknown
	s.token_error = .None
}

json_scanner_get_token_length :: proc(s: ^Json_Scanner) -> int {return s.pos - s.token_offset}

// Read the next token. Returns the token code.
json_scanner_scan :: proc(s: ^Json_Scanner) -> Json_Syntax_Kind {
	for {
		s.token = scan_next(s)
		if !s.ignore_trivia || s.token < .Line_Comment_Trivia || s.token > .Trivia do return s.token
	}
}

@(private = "file")
code_at :: proc(s: ^Json_Scanner, i: int) -> int {return text_char_code_at(s.text, i)}

@(private = "file")
is_white_space :: proc(ch: int) -> bool {
	switch ch {
	case ' ', '\t', 0x0B, 0x0C, 0xA0, 0x1680, 0x2000 ..= 0x200B, 0x202F, 0x205F, 0x3000, 0xFEFF: return true
	}
	return false
}

@(private = "file")
is_line_break :: proc(ch: int) -> bool {return ch == '\n' || ch == '\r' || ch == 0x2028 || ch == 0x2029}

@(private = "file")
skip_digits :: proc(s: ^Json_Scanner) {for is_ascii_digit(code_at(s, s.pos)) do s.pos += 1}

// Returns the end of the number's value, which excludes an incomplete exponent.
@(private = "file")
scan_number :: proc(s: ^Json_Scanner) -> (end: int) {
	if code_at(s, s.pos) == '0' do s.pos += 1
	else do skip_digits(s)
	if code_at(s, s.pos) == '.' {
		s.pos += 1
		if !is_ascii_digit(code_at(s, s.pos)) {
			s.token_error = .Unexpected_End_Of_Number
			return s.pos
		}
		skip_digits(s)
	}
	end = s.pos
	if c := code_at(s, s.pos); c == 'E' || c == 'e' {
		s.pos += 1
		if sign := code_at(s, s.pos); sign == '+' || sign == '-' do s.pos += 1
		if is_ascii_digit(code_at(s, s.pos)) {
			skip_digits(s)
			end = s.pos
		} else {
			s.token_error = .Unexpected_End_Of_Number
		}
	}
	return
}

@(private = "file")
scan_hex_digits :: proc(s: ^Json_Scanner, count: int) -> int {
	value := 0
	for _ in 0 ..< count {
		ch := code_at(s, s.pos)
		switch ch {
		case '0' ..= '9': value = value * 16 + ch - '0'
		case 'A' ..= 'F': value = value * 16 + ch - 'A' + 10
		case 'a' ..= 'f': value = value * 16 + ch - 'a' + 10
		case: return -1
		}
		s.pos += 1
	}
	return value
}

@(private = "file")
scan_string :: proc(s: ^Json_Scanner) -> string16 {
	clear(&s.buffer)
	n := len(s.text)
	start := s.pos
	loop: for {
		if s.pos >= n {
			s.token_error = .Unexpected_End_Of_String
			break
		}
		ch := int(s.text[s.pos])
		if ch == '"' {
			tail := s.text[start:s.pos]
			s.pos += 1
			if len(s.buffer) == 0 do return tail // no escapes: borrow from the text
			text_append(&s.buffer, tail)
			return string16(s.buffer[:])
		}
		if ch == '\\' {
			text_append(&s.buffer, s.text[start:s.pos])
			s.pos += 1
			start = s.pos
			if s.pos >= n {
				s.token_error = .Unexpected_End_Of_String
				break
			}
			ch2 := s.text[s.pos]
			s.pos += 1
			switch ch2 {
			case '"', '\\', '/': append(&s.buffer, ch2)
			case 'b': append(&s.buffer, '\b')
			case 'f': append(&s.buffer, '\f')
			case 'n': append(&s.buffer, '\n')
			case 'r': append(&s.buffer, '\r')
			case 't': append(&s.buffer, '\t')
			case 'u':
				if ch3 := scan_hex_digits(s, 4); ch3 >= 0 do append(&s.buffer, u16(ch3))
				else do s.token_error = .Invalid_Unicode
			case: s.token_error = .Invalid_Escape_Character
			}
			start = s.pos
			continue
		}
		if ch <= 0x1F {
			if is_line_break(ch) {
				s.token_error = .Unexpected_End_Of_String
				break loop
			}
			s.token_error = .Invalid_Character // mark as error but continue with string
		}
		s.pos += 1
	}
	text_append(&s.buffer, s.text[start:s.pos])
	return string16(s.buffer[:])
}

@(private = "file")
is_unknown_content_character :: proc(code: int) -> bool {
	if is_white_space(code) || is_line_break(code) do return false
	switch code {
	case '}', ']', '{', '[', '"', ':', ',', '/': return false
	}
	return true
}

@(private = "file")
scan_next :: proc(s: ^Json_Scanner) -> Json_Syntax_Kind {
	text, n := s.text, len(s.text)
	s.value = ""
	s.token_error = .None
	s.token_offset = s.pos
	if s.pos >= n {
		// at the end
		s.token_offset = n
		return .EOF
	}

	start := s.pos
	code := code_at(s, s.pos)
	// trivia: whitespace
	if is_white_space(code) {
		for is_white_space(code_at(s, s.pos)) do s.pos += 1
		s.value = text[start:s.pos]
		return .Trivia
	}
	// trivia: newlines
	if is_line_break(code) {
		s.pos += 1
		if code == '\r' && code_at(s, s.pos) == '\n' do s.pos += 1
		s.value = text[start:s.pos]
		return .Line_Break_Trivia
	}

	switch code {
	case '{', '}', '[', ']', ':', ',':
		s.pos += 1
		switch code {
		case '{': return .Open_Brace_Token
		case '}': return .Close_Brace_Token
		case '[': return .Open_Bracket_Token
		case ']': return .Close_Bracket_Token
		case ':': return .Colon_Token
		}
		return .Comma_Token
	case '"':
		s.pos += 1
		s.value = scan_string(s)
		return .String_Literal
	case '/':
		// Like upstream, the value of a comment starts one character before the comment.
		value_start := max(s.pos - 1, 0)
		// Single-line comment
		if code_at(s, s.pos + 1) == '/' {
			s.pos += 2
			for s.pos < n && !is_line_break(code_at(s, s.pos)) do s.pos += 1
			s.value = text[value_start:s.pos]
			return .Line_Comment_Trivia
		}
		// Multi-line comment
		if code_at(s, s.pos + 1) == '*' {
			s.pos += 2
			closed := false
			for s.pos < n - 1 {
				if text[s.pos] == '*' && text[s.pos + 1] == '/' {
					s.pos += 2
					closed = true
					break
				}
				s.pos += 1
			}
			if !closed {
				s.pos += 1
				s.token_error = .Unexpected_End_Of_Comment
			}
			s.value = text[value_start:min(s.pos, n)]
			return .Block_Comment_Trivia
		}
		// just a single slash
		s.pos += 1
		s.value = text[start:s.pos]
		return .Unknown
	case '-', '0' ..= '9':
		if code == '-' {
			s.pos += 1
			if !is_ascii_digit(code_at(s, s.pos)) {
				s.value = text[start:s.pos]
				return .Unknown
			}
		}
		s.value = text[start:scan_number(s)]
		return .Numeric_Literal
	}

	// is a literal? Read the full word. Every character that cannot start one has been handled above.
	for s.pos < n && is_unknown_content_character(code_at(s, s.pos)) do s.pos += 1
	s.value = text[start:s.pos]
	switch s.value {
	case "true": return .True_Keyword
	case "false": return .False_Keyword
	case "null": return .Null_Keyword
	}
	return .Unknown
}

//#endregion

//#region Visitor

Json_Literal :: union {
	Js_Null,
	bool,
	f64,
	string16, // borrowed for the duration of the call
}

// All callbacks are optional and get `data` first. Offsets and lengths describe the token.
Json_Visitor :: struct {
	data:               rawptr,
	on_object_begin:    proc(data: rawptr, offset, length: int),
	on_object_property: proc(data: rawptr, property: string16, offset, length: int),
	on_object_end:      proc(data: rawptr, offset, length: int),
	on_array_begin:     proc(data: rawptr, offset, length: int),
	on_array_end:       proc(data: rawptr, offset, length: int),
	on_literal_value:   proc(data: rawptr, value: Json_Literal, offset, length: int),
	on_separator:       proc(data: rawptr, character: u16, offset, length: int), // ',' or ':'
	on_comment:         proc(data: rawptr, offset, length: int), // when comments are allowed
	on_error:           proc(data: rawptr, error: Json_Parse_Error_Code, offset, length: int),
}

@(private = "file")
Token_Set :: bit_set[Json_Syntax_Kind;u32]

@(private = "file")
Visit :: struct {
	using scanner: Json_Scanner,
	visitor:       ^Json_Visitor,
	options:       Json_Parse_Options,
	depth:         int,
}

// Deeper texts are refused with an error: a file from somewhere else must not use up the stack.
@(private = "file")
MAX_NESTING :: 256

@(private = "file")
Position_Callback :: proc(data: rawptr, offset, length: int)

@(private = "file")
notify :: proc(v: ^Visit, callback: Position_Callback) {
	if callback != nil do callback(v.visitor.data, v.token_offset, json_scanner_get_token_length(&v.scanner))
}

@(private = "file")
notify_separator :: proc(v: ^Visit, character: u16) {
	if v.visitor.on_separator == nil do return
	v.visitor.on_separator(v.visitor.data, character, v.token_offset, json_scanner_get_token_length(&v.scanner))
}

@(private = "file")
visit_error :: proc(v: ^Visit, error: Json_Parse_Error_Code, skip_until_after := Token_Set{}, skip_until := Token_Set{}) {
	if v.visitor.on_error != nil {
		v.visitor.on_error(v.visitor.data, error, v.token_offset, json_scanner_get_token_length(&v.scanner))
	}
	if skip_until_after == {} && skip_until == {} do return
	token := v.token
	for token != .EOF {
		if token in skip_until_after {
			visit_scan(v)
			break
		}
		if token in skip_until do break
		token = visit_scan(v)
	}
}

@(private = "file")
visit_scan :: proc(v: ^Visit) -> Json_Syntax_Kind {
	for {
		token := json_scanner_scan(&v.scanner)
		switch v.token_error {
		case .None:
		case .Invalid_Unicode: visit_error(v, .Invalid_Unicode)
		case .Invalid_Escape_Character: visit_error(v, .Invalid_Escape_Character)
		case .Unexpected_End_Of_Number: visit_error(v, .Unexpected_End_Of_Number)
		case .Unexpected_End_Of_Comment: if !v.options.disallow_comments do visit_error(v, .Unexpected_End_Of_Comment)
		case .Unexpected_End_Of_String: visit_error(v, .Unexpected_End_Of_String)
		case .Invalid_Character: visit_error(v, .Invalid_Character)
		}
		#partial switch token {
		case .Line_Comment_Trivia, .Block_Comment_Trivia:
			if v.options.disallow_comments do visit_error(v, .Invalid_Comment_Token)
			else do notify(v, v.visitor.on_comment)
		case .Unknown:
			visit_error(v, .Invalid_Symbol)
		case .Trivia, .Line_Break_Trivia:
		case:
			return token
		}
	}
}

@(private = "file")
visit_literal :: proc(v: ^Visit) -> bool {
	value: Json_Literal
	#partial switch v.token {
	case .Numeric_Literal:
		digits: [dynamic; 64]u8
		text := v.value
		number: string
		if len(text) <= 64 {
			for i in 0 ..< len(text) do append(&digits, u8(text[i]))
			number = string(digits[:])
		} else {
			number = utf16_to_string(text, context.temp_allocator)
		}
		f: f64
		// `1.` is the only malformed number that the scanner lets through
		if text_ends_with(number, ".") do visit_error(v, .Invalid_Number_Format)
		else do f, _ = strconv.parse_f64(number)
		value = f
	case .Null_Keyword: value = Js_Null{}
	case .True_Keyword: value = true
	case .False_Keyword: value = false
	case .String_Literal: value = v.value
	case: return false
	}
	if v.visitor.on_literal_value != nil {
		v.visitor.on_literal_value(v.visitor.data, value, v.token_offset, json_scanner_get_token_length(&v.scanner))
	}
	visit_scan(v)
	return true
}

@(private = "file")
END_OF_PROPERTY :: Token_Set{.Close_Brace_Token, .Comma_Token}

@(private = "file")
visit_property :: proc(v: ^Visit) -> bool {
	if v.token != .String_Literal {
		visit_error(v, .Property_Name_Expected, {}, END_OF_PROPERTY)
		return false
	}
	if v.visitor.on_object_property != nil {
		v.visitor.on_object_property(v.visitor.data, v.value, v.token_offset, json_scanner_get_token_length(&v.scanner))
	}
	visit_scan(v)
	if v.token == .Colon_Token {
		notify_separator(v, ':')
		visit_scan(v) // consume colon
		if !visit_value(v) do visit_error(v, .Value_Expected, {}, END_OF_PROPERTY)
	} else {
		visit_error(v, .Colon_Expected, {}, END_OF_PROPERTY)
	}
	return true
}

// An object or an array: both have the same structure.
@(private = "file")
visit_container :: proc(v: ^Visit, is_object: bool) -> bool {
	if v.depth >= MAX_NESTING {
		visit_error(v, .Invalid_Symbol)
		json_scanner_set_position(&v.scanner, len(v.scanner.text))
		visit_scan(v)
		return true
	}
	v.depth += 1
	defer v.depth -= 1
	close: Json_Syntax_Kind = .Close_Brace_Token if is_object else .Close_Bracket_Token
	notify(v, v.visitor.on_object_begin if is_object else v.visitor.on_array_begin)
	visit_scan(v) // consume open brace

	needs_comma := false
	for v.token != close && v.token != .EOF {
		if v.token == .Comma_Token {
			if !needs_comma do visit_error(v, .Value_Expected)
			notify_separator(v, ',')
			visit_scan(v) // consume comma
			if v.token == close && v.options.allow_trailing_comma do break
		} else if needs_comma {
			visit_error(v, .Comma_Expected)
		}
		ok := visit_property(v) if is_object else visit_value(v)
		if !ok do visit_error(v, .Value_Expected, {}, {close, .Comma_Token})
		needs_comma = true
	}
	notify(v, v.visitor.on_object_end if is_object else v.visitor.on_array_end)
	if v.token != close {
		visit_error(v, .Close_Brace_Expected if is_object else .Close_Bracket_Expected, {close})
	} else {
		visit_scan(v) // consume close brace
	}
	return true
}

@(private = "file")
visit_value :: proc(v: ^Visit) -> bool {
	#partial switch v.token {
	case .Open_Bracket_Token: return visit_container(v, false)
	case .Open_Brace_Token: return visit_container(v, true)
	}
	return visit_literal(v)
}

// Parses the given text and invokes the visitor procedures for each object, array and literal reached.
json_visit :: proc(text: string16, visitor: ^Json_Visitor, options := JSON_PARSE_OPTIONS_DEFAULT) -> bool {
	v := Visit{scanner = json_scanner_create(text), visitor = visitor, options = options}
	defer delete(v.scanner.buffer)
	visit_scan(&v)
	if v.token == .EOF {
		if options.allow_empty_content do return true
		visit_error(&v, .Value_Expected)
		return false
	}
	if !visit_value(&v) {
		visit_error(&v, .Value_Expected)
		return false
	}
	if v.token != .EOF do visit_error(&v, .End_Of_File_Expected)
	return true
}

//#endregion

//#region Parser

@(private = "file")
literal_to_value :: proc(literal: Json_Literal, allocator: runtime.Allocator) -> Js_Value {
	switch x in literal {
	case Js_Null: return x
	case bool: return x
	case f64: return x
	case string16: return utf16_to_string(x, allocator)
	}
	return nil
}

@(private = "file")
Parser :: struct {
	root:             Js_Value,
	has_root:         bool,
	parents:          [dynamic]Js_Value,
	current_property: string, // owned
	has_property:     bool,
	errors:           ^[dynamic]Json_Parse_Error,
	allocator:        runtime.Allocator,
}

@(private = "file")
parser_add :: proc(p: ^Parser, value: Js_Value) {
	if len(p.parents) == 0 {
		// upstream collects all root values in an array and returns the first; the visitor reaches only one
		p.root = value
		return
	}
	#partial switch parent in p.parents[len(p.parents) - 1] {
	case ^Js_Array:
		append(&parent.items, value)
	case ^Js_Object:
		if p.has_property do js_object_set(parent, p.current_property, value)
		else do js_value_destroy(value, p.allocator)
	}
}

@(private = "file")
parser_open :: proc(p: ^Parser, value: Js_Value) {
	parser_add(p, value)
	append(&p.parents, value)
	p.has_property = false
}

// Parses the given text and returns the value the JSON content represents; nil if there is none. On invalid input, the
// parser tries to be as fault tolerant as possible, but still return a result. Therefore always check the errors list to
// find out if the input was valid. The value is owned by the caller (js_value_destroy with the same allocator).
json_parse_utf16 :: proc(
	text: string16,
	errors: ^[dynamic]Json_Parse_Error = nil,
	options := JSON_PARSE_OPTIONS_DEFAULT,
	allocator := context.allocator,
) -> Js_Value {
	p := Parser{errors = errors, allocator = allocator}
	defer {
		delete(p.parents)
		delete(p.current_property)
	}
	visitor := Json_Visitor {
		data = &p,
		on_object_begin = proc(data: rawptr, offset, length: int) {
			p := (^Parser)(data)
			parser_open(p, js_object_create(p.allocator))
		},
		on_object_property = proc(data: rawptr, property: string16, offset, length: int) {
			p := (^Parser)(data)
			delete(p.current_property)
			p.current_property = utf16_to_string(property)
			p.has_property = true
		},
		on_object_end = proc(data: rawptr, offset, length: int) {pop(&(^Parser)(data).parents)},
		on_array_begin = proc(data: rawptr, offset, length: int) {
			p := (^Parser)(data)
			parser_open(p, js_array_create(p.allocator))
		},
		on_array_end = proc(data: rawptr, offset, length: int) {pop(&(^Parser)(data).parents)},
		on_literal_value = proc(data: rawptr, value: Json_Literal, offset, length: int) {
			p := (^Parser)(data)
			parser_add(p, literal_to_value(value, p.allocator))
		},
		on_error = proc(data: rawptr, error: Json_Parse_Error_Code, offset, length: int) {
			if errors := (^Parser)(data).errors; errors != nil do append(errors, Json_Parse_Error{error, offset, length})
		},
	}
	json_visit(text, &visitor, options)
	return p.root
}
// The offsets of `errors` are still UTF-16 code units.
json_parse_utf8 :: proc(
	text: string,
	errors: ^[dynamic]Json_Parse_Error = nil,
	options := JSON_PARSE_OPTIONS_DEFAULT,
	allocator := context.allocator,
) -> Js_Value {
	units := string_to_utf16(text)
	defer text_delete_utf16(units)
	return json_parse_utf16(units, errors, options, allocator)
}
json_parse :: proc {
	json_parse_utf16,
	json_parse_utf8,
}

Json_Node_Type :: enum u8 {
	Object,
	Array,
	Property,
	String,
	Number,
	Boolean,
	Null,
}

Json_Node :: struct {
	type:           Json_Node_Type,
	value:          Js_Value, // of literals and property names
	offset, length: int,
	colon_offset:   Maybe(int),
	parent:         ^Json_Node, // nil for the root
	children:       [dynamic]^Json_Node, // of objects (properties), arrays (values) and properties (name, value)
}

// All nodes and strings live in the arena.
Json_Tree :: struct {
	root:  ^Json_Node, // nil if the text has no value
	arena: virtual.Arena,
}

@(private = "file")
Tree_Builder :: struct {
	current:   ^Json_Node,
	errors:    ^[dynamic]Json_Parse_Error,
	allocator: runtime.Allocator,
}

@(private = "file")
tree_add :: proc(b: ^Tree_Builder, type: Json_Node_Type, offset, length: int, value: Js_Value = nil) -> ^Json_Node {
	node := new(Json_Node, b.allocator)
	node^ = {type = type, value = value, offset = offset, length = length, parent = b.current}
	node.children.allocator = b.allocator
	append(&b.current.children, node)
	return node
}

@(private = "file")
tree_ensure_property_complete :: proc(b: ^Tree_Builder, end_offset: int) {
	if b.current.type != .Property do return
	b.current.length = end_offset - b.current.offset
	b.current = b.current.parent
}

// Parses the given text into `tree`. On invalid input, the parser tries to be as fault tolerant as possible, but still
// return a result. Free with json_tree_destroy, also after errors.
json_parse_tree :: proc(
	tree: ^Json_Tree,
	text: string16,
	errors: ^[dynamic]Json_Parse_Error = nil,
	options := JSON_PARSE_OPTIONS_DEFAULT,
) {
	tree^ = {}
	alloc_error := virtual.arena_init_growing(&tree.arena)
	assert(alloc_error == nil, "out of memory")
	artificial_root := Json_Node{type = .Array, offset = -1, length = -1}
	b := Tree_Builder{&artificial_root, errors, virtual.arena_allocator(&tree.arena)}
	artificial_root.children.allocator = b.allocator

	begin :: proc(data: rawptr, type: Json_Node_Type, offset: int) {
		b := (^Tree_Builder)(data)
		b.current = tree_add(b, type, offset, -1)
	}
	end :: proc(data: rawptr, offset, length: int) {
		b := (^Tree_Builder)(data)
		b.current.length = offset + length - b.current.offset
		b.current = b.current.parent
		tree_ensure_property_complete(b, offset + length)
	}
	visitor := Json_Visitor {
		data = &b,
		on_object_begin = proc(data: rawptr, offset, length: int) {begin(data, .Object, offset)},
		on_object_property = proc(data: rawptr, property: string16, offset, length: int) {
			b := (^Tree_Builder)(data)
			begin(data, .Property, offset)
			tree_add(b, .String, offset, length, utf16_to_string(property, b.allocator))
		},
		on_object_end = end,
		on_array_begin = proc(data: rawptr, offset, length: int) {begin(data, .Array, offset)},
		on_array_end = end,
		on_literal_value = proc(data: rawptr, value: Json_Literal, offset, length: int) {
			b := (^Tree_Builder)(data)
			type: Json_Node_Type
			switch _ in value {
			case Js_Null: type = .Null
			case bool: type = .Boolean
			case f64: type = .Number
			case string16: type = .String
			}
			tree_add(b, type, offset, length, literal_to_value(value, b.allocator))
			tree_ensure_property_complete(b, offset + length)
		},
		on_separator = proc(data: rawptr, character: u16, offset, length: int) {
			b := (^Tree_Builder)(data)
			if b.current.type != .Property do return
			if character == ':' do b.current.colon_offset = offset
			else if character == ',' do tree_ensure_property_complete(b, offset)
		},
		on_error = proc(data: rawptr, error: Json_Parse_Error_Code, offset, length: int) {
			if errors := (^Tree_Builder)(data).errors; errors != nil do append(errors, Json_Parse_Error{error, offset, length})
		},
	}
	json_visit(text, &visitor, options)
	// Like upstream this is not the artificial root if an object ended inside of an incomplete property.
	if len(b.current.children) > 0 {
		tree.root = b.current.children[0]
		tree.root.parent = nil
	}
}

json_tree_destroy :: proc(tree: ^Json_Tree) {
	virtual.arena_destroy(&tree.arena)
	tree^ = {}
}

// A property key or an array index.
Json_Segment :: union {
	string,
	int,
}
Json_Path :: []Json_Segment

// Finds the node at the given path in a JSON DOM; nil if there is none.
json_find_node_at_location :: proc(root: ^Json_Node, path: Json_Path) -> ^Json_Node {
	node := root
	for segment in path {
		if node == nil do return nil
		switch s in segment {
		case string:
			if node.type != .Object do return nil
			found: ^Json_Node
			for property in node.children {
				if len(property.children) == 0 do continue
				if key, ok := property.children[0].value.(string); !ok || key != s do continue
				if len(property.children) > 1 do found = property.children[1]
				break
			}
			node = found
		case int:
			if node.type != .Array || s < 0 || s >= len(node.children) do return nil
			node = node.children[s]
		}
	}
	return node
}

// Evaluates the value of the given JSON DOM node. Owned by the caller; later duplicates of a key win.
json_get_node_value :: proc(node: ^Json_Node, allocator := context.allocator) -> Js_Value {
	switch node.type {
	case .Array:
		out := js_array_create(allocator)
		for child in node.children do append(&out.items, json_get_node_value(child, allocator))
		return out
	case .Object:
		out := js_object_create(allocator)
		for property in node.children {
			if len(property.children) < 2 do continue
			js_object_set(out, property.children[0].value.(string), json_get_node_value(property.children[1], allocator))
		}
		return out
	case .Null, .String, .Number, .Boolean:
		return js_value_clone(node.value, allocator)
	case .Property:
	}
	return nil
}

//#endregion
