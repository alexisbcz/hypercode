// Ported from vscode/src/vs/platform/contextkey/common/scanner.ts (MIT)
package platform

import "core:fmt"
import "core:strings"
import "core:unicode"
import "hc:base"

Context_Key_Token_Type :: enum u8 {
	L_Paren,
	R_Paren,
	Neg,
	Eq,
	Not_Eq,
	Lt,
	Lt_Eq,
	Gt,
	Gt_Eq,
	Regex_Op,
	Regex_Str,
	True,
	False,
	In,
	Not,
	And,
	Or,
	Str,
	Quoted_Str,
	Error,
	Eof,
}

// `offset` counts UTF-8 bytes of the input.
Context_Key_Token :: struct {
	type:         Context_Key_Token_Type,
	offset:       int,
	lexeme:       string, // a slice of the input; Regex_Str, Str, Quoted_Str (without the quotes) and Error
	is_triple_eq: bool, // Eq and Not_Eq
}

// The offset does not take into account escape characters of the encoding the string came from.
Context_Key_Lexing_Error :: struct {
	offset:          int,
	lexeme:          string,
	additional_info: string, // static or from the scanner's allocator; "" when absent
}

@(private = "file")
HINT_QUOTE :: "Did you forget to open or close the quote?"
@(private = "file")
HINT_SLASH :: "Did you forget to escape the '/' (slash) character? Put two backslashes before it to escape, e.g., '\\\\/'."

context_key_token_get_lexeme :: proc(token: Context_Key_Token) -> string {
	switch token.type {
	case .L_Paren: return "("
	case .R_Paren: return ")"
	case .Neg: return "!"
	case .Eq: return "===" if token.is_triple_eq else "=="
	case .Not_Eq: return "!==" if token.is_triple_eq else "!="
	case .Lt: return "<"
	case .Lt_Eq: return "<="
	case .Gt: return ">"
	case .Gt_Eq: return ">="
	case .Regex_Op: return "=~"
	case .True: return "true"
	case .False: return "false"
	case .In: return "in"
	case .Not: return "not"
	case .And: return "&&"
	case .Or: return "||"
	case .Regex_Str, .Str, .Quoted_Str, .Error: return token.lexeme
	case .Eof: return "EOF"
	}
	return ""
}

// The input must outlive the scanner's results. Everything is allocated with `tokens.allocator` and `errors.allocator`.
Context_Key_Scanner :: struct {
	input:   string,
	start:   int,
	current: int,
	tokens:  [dynamic]Context_Key_Token,
	errors:  [dynamic]Context_Key_Lexing_Error,
}

context_key_scanner_init :: proc(s: ^Context_Key_Scanner, allocator := context.allocator) {
	s.tokens.allocator = allocator
	s.errors.allocator = allocator
}

context_key_scanner_destroy :: proc(s: ^Context_Key_Scanner) {
	delete(s.tokens)
	delete(s.errors)
	s^ = {}
}

context_key_scanner_reset :: proc(s: ^Context_Key_Scanner, value: string) {
	s.input = value
	s.start, s.current = 0, 0
	clear(&s.tokens)
	clear(&s.errors)
}

// The tokens, ending with Eof, are borrowed until the next reset.
context_key_scanner_scan :: proc(s: ^Context_Key_Scanner) -> []Context_Key_Token {
	add :: proc(s: ^Context_Key_Scanner, type: Context_Key_Token_Type) {
		append(&s.tokens, Context_Key_Token{type = type, offset = s.start})
	}
	match :: proc(s: ^Context_Key_Scanner, expected: u8) -> bool {
		if s.current >= len(s.input) || s.input[s.current] != expected do return false
		s.current += 1
		return true
	}
	fail :: proc(s: ^Context_Key_Scanner, info: string) {
		lexeme := s.input[s.start:s.current]
		append(&s.errors, Context_Key_Lexing_Error{s.start, lexeme, info})
		append(&s.tokens, Context_Key_Token{type = .Error, offset = s.start, lexeme = lexeme})
	}

	for s.current < len(s.input) {
		s.start = s.current
		cp, width := base.text_code_point_at(s.input, s.current)
		s.current += width
		switch cp {
		case '(': add(s, .L_Paren)
		case ')': add(s, .R_Paren)
		case '!':
			if match(s, '=') {
				triple := match(s, '=') // eat last `=` if `!==`
				append(&s.tokens, Context_Key_Token{type = .Not_Eq, offset = s.start, is_triple_eq = triple})
			} else {
				add(s, .Neg)
			}
		case '\'':
			end := strings.index_byte(s.input[s.current:], '\'')
			if end < 0 {
				s.current = len(s.input)
				fail(s, HINT_QUOTE)
			} else {
				lexeme := s.input[s.current:][:end]
				s.current += end + 1
				append(&s.tokens, Context_Key_Token{type = .Quoted_Str, offset = s.start + 1, lexeme = lexeme})
			}
		case '/': scan_regex(s, fail)
		case '=':
			if match(s, '=') { // support `==`
				triple := match(s, '=') // eat last `=` if `===`
				append(&s.tokens, Context_Key_Token{type = .Eq, offset = s.start, is_triple_eq = triple})
			} else if match(s, '~') {
				add(s, .Regex_Op)
			} else {
				fail(s, "Did you mean == or =~?")
			}
		case '<': add(s, .Lt_Eq if match(s, '=') else .Lt)
		case '>': add(s, .Gt_Eq if match(s, '=') else .Gt)
		case '&':
			if match(s, '&') do add(s, .And)
			else do fail(s, "Did you mean &&?")
		case '|':
			if match(s, '|') do add(s, .Or)
			else do fail(s, "Did you mean ||?")
		case ' ', '\r', '\t', '\n', 0xa0:
		case:
			end := s.start
			for end < len(s.input) {
				c, w := base.text_code_point_at(s.input, end)
				if !is_string_char(c) do break
				end += w
			}
			if end == s.start do break // an unknown character is skipped, like upstream
			s.current = end
			lexeme := s.input[s.start:end]
			switch lexeme {
			case "not": add(s, .Not)
			case "in": add(s, .In)
			case "false": add(s, .False)
			case "true": add(s, .True)
			case: append(&s.tokens, Context_Key_Token{type = .Str, offset = s.start, lexeme = lexeme})
			}
		}
	}
	s.start = s.current
	add(s, .Eof)
	return s.tokens[:]
}

// Double quotes are part of a string rather than a delimiter.
@(private = "file")
is_string_char :: proc(c: u32) -> bool {
	switch c {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9': return true
	case '_', '<', '>', '-', '.', '/', '\\', ':', '*', '?', '+', '[', ']', '^', ',', '#', '@', ';', '"', '%', '$': return true
	}
	return c >= 0x80 && unicode.is_letter(rune(c))
}

// Lexes /.../[igsmyu]*. Slashes within a regex have to be escaped.
@(private = "file")
scan_regex :: proc(s: ^Context_Key_Scanner, fail: proc(s: ^Context_Key_Scanner, info: string)) {
	p := s.current
	in_escape, in_class := false, false
	scan: for {
		if p >= len(s.input) {
			s.current = p
			fail(s, HINT_SLASH)
			return
		}
		c := s.input[p]
		switch {
		case in_escape: in_escape = false
		case c == '/' && !in_class:
			p += 1
			break scan
		case c == '[': in_class = true
		case c == '\\': in_escape = true
		case c == ']': in_class = false
		}
		p += 1
	}
	for p < len(s.input) && strings.index_byte("igsmyu", s.input[p]) >= 0 do p += 1
	s.current = p
	append(&s.tokens, Context_Key_Token{type = .Regex_Str, offset = s.start, lexeme = s.input[s.start:p]})
}

@(private)
context_key_utf16_offset :: proc(input: string, offset: int) -> int {
	return base.utf16_length(input[:clamp(offset, 0, len(input))])
}

@(private)
context_key_lexing_error_message :: proc(e: Context_Key_Lexing_Error, allocator := context.allocator) -> string {
	if e.additional_info != "" do return fmt.aprintf("Unexpected token. Hint: %s", e.additional_info, allocator = allocator)
	return strings.clone("Unexpected token.", allocator)
}
