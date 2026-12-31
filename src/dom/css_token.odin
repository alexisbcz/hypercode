// CSS tokenizer (CSS Syntax Level 3, for the input the editor ships and generates).
package dom

import "core:mem"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

Unit :: enum u8 {
	None, Percent, Px, Em, Rem, Ch, Ex, Lh, Vw, Vh, Vmin, Vmax, Cqw, Cqh, Cqi, Cqb, Pt, Pc, In, Cm, Mm,
	S, Ms, Deg, Rad, Grad, Turn, Fr, X, Unknown,
}

Token_Kind :: enum u8 {
	None, Ident, Function, At, Hash, String, Url, Number, Delim, Open, Close,
}

// Plain data: token lists can be compared and hashed as bytes.
Token :: struct {
	num:  f64,
	atom: Atom, // text of Ident, Function (without parenthesis), At, Hash, String, Url
	kind: Token_Kind,
	unit: Unit,
	ch:   u8, // Delim, Open and Close character
	ws:   bool, // white space before the token
}

@(private = "file", rodata)
UNIT_NAMES := [Unit]string{
	.None = "", .Percent = "%", .Px = "px", .Em = "em", .Rem = "rem", .Ch = "ch", .Ex = "ex", .Lh = "lh",
	.Vw = "vw", .Vh = "vh", .Vmin = "vmin", .Vmax = "vmax", .Cqw = "cqw", .Cqh = "cqh", .Cqi = "cqi", .Cqb = "cqb",
	.Pt = "pt", .Pc = "pc", .In = "in", .Cm = "cm", .Mm = "mm", .S = "s", .Ms = "ms", .Deg = "deg", .Rad = "rad",
	.Grad = "grad", .Turn = "turn", .Fr = "fr", .X = "x", .Unknown = "?",
}

@(private)
unit_from_string :: proc(s: string) -> Unit {
	for name, u in UNIT_NAMES do if u != .None && u != .Unknown && strings.equal_fold(name, s) do return u
	return .Unknown
}

@(private = "file")
is_name_start :: proc(c: u8) -> bool {
	return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c == '_' || c >= 0x80
}

@(private = "file")
is_name :: proc(c: u8) -> bool {return is_name_start(c) || c >= '0' && c <= '9' || c == '-'}

@(private = "file")
starts_ident :: proc(s: string, i: int) -> bool {
	if i >= len(s) do return false
	c := s[i]
	if c == '-' {
		return i + 1 < len(s) && (is_name_start(s[i + 1]) || s[i + 1] == '-' || s[i + 1] == '\\')
	}
	return is_name_start(c) || c == '\\' && i + 1 < len(s) && s[i + 1] != '\n'
}

@(private = "file")
starts_number :: proc(s: string, at: int) -> bool {
	i := at
	if i < len(s) && (s[i] == '+' || s[i] == '-') do i += 1
	if i < len(s) && s[i] == '.' do i += 1
	return i < len(s) && s[i] >= '0' && s[i] <= '9'
}

@(private = "file")
is_hex :: proc(c: u8) -> bool {return c >= '0' && c <= '9' || c >= 'a' && c <= 'f' || c >= 'A' && c <= 'F'}

// `i` is after the backslash.
@(private = "file")
read_escape :: proc(s: string, i: ^int, b: ^strings.Builder) {
	if i^ >= len(s) do return
	if !is_hex(s[i^]) {
		if s[i^] == '\n' {i^ += 1; return}
		r, n := utf8.decode_rune_in_string(s[i^:])
		strings.write_rune(b, r)
		i^ += n
		return
	}
	v: u32
	for k := 0; k < 6 && i^ < len(s) && is_hex(s[i^]); k += 1 {
		c := s[i^] | 0x20
		v = v * 16 + u32(c <= '9' ? c - '0' : c - 'a' + 10)
		i^ += 1
	}
	if i^ < len(s) && (s[i^] == ' ' || s[i^] == '\n' || s[i^] == '\t') do i^ += 1
	strings.write_rune(b, v == 0 || v > 0x10ffff ? 0xfffd : rune(v))
}

@(private = "file")
read_name :: proc(s: string, i: ^int) -> Atom {
	start := i^
	for i^ < len(s) && is_name(s[i^]) do i^ += 1
	if i^ >= len(s) || s[i^] != '\\' do return atom(s[start:i^])
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, s[start:i^])
	for i^ < len(s) {
		if s[i^] == '\\' {
			i^ += 1
			read_escape(s, i, &b)
		} else if is_name(s[i^]) {
			strings.write_byte(&b, s[i^])
			i^ += 1
		} else do break
	}
	return atom(strings.to_string(b))
}

@(private = "file")
read_string :: proc(s: string, i: ^int) -> Atom {
	quote := s[i^]
	i^ += 1
	start := i^
	for i^ < len(s) && s[i^] != quote && s[i^] != '\\' && s[i^] != '\n' do i^ += 1
	if i^ < len(s) && s[i^] == quote {
		i^ += 1
		return atom(s[start:i^ - 1])
	}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, s[start:i^])
	for i^ < len(s) && s[i^] != quote && s[i^] != '\n' {
		if s[i^] == '\\' {
			i^ += 1
			read_escape(s, i, &b)
			continue
		}
		strings.write_byte(&b, s[i^])
		i^ += 1
	}
	if i^ < len(s) do i^ += 1
	return atom(strings.to_string(b))
}

// The result is owned by the caller.
css_tokenize :: proc(s: string, allocator := context.temp_allocator) -> []Token {
	out := make([dynamic]Token, 0, len(s) / 4 + 4, allocator)
	i := 0
	ws := false
	for i < len(s) {
		c := s[i]
		switch c {
		case ' ', '\t', '\n', '\r', '\f':
			ws = true
			i += 1
			continue
		case '/':
			if i + 1 < len(s) && s[i + 1] == '*' {
				end := strings.index(s[i + 2:], "*/")
				i = end < 0 ? len(s) : i + end + 4
				ws = true
				continue
			}
		case '<':
			if strings.has_prefix(s[i:], "<!--") {i += 4; continue}
		}
		t: Token
		t.ws = ws
		ws = false
		switch {
		case c == '"' || c == '\'':
			t.kind = .String
			t.atom = read_string(s, &i)
		case c == '#' && i + 1 < len(s) && (is_name(s[i + 1]) || s[i + 1] == '\\'):
			i += 1
			t.kind = .Hash
			t.atom = read_name(s, &i)
		case starts_number(s, i):
			start := i
			if s[i] == '+' || s[i] == '-' do i += 1
			for i < len(s) && (s[i] >= '0' && s[i] <= '9' || s[i] == '.' && i + 1 < len(s) && s[i + 1] >= '0' && s[i + 1] <= '9') do i += 1
			if i < len(s) && (s[i] == 'e' || s[i] == 'E') && i + 1 < len(s) {
				k := i + 1
				if (s[k] == '-' || s[k] == '+') && k + 1 < len(s) do k += 1
				if s[k] >= '0' && s[k] <= '9' {
					for k < len(s) && s[k] >= '0' && s[k] <= '9' do k += 1
					i = k
				}
			}
			t.kind = .Number
			t.num = css_parse_number(s[start:i])
			t.ch = s[start] == '+' || s[start] == '-' ? s[start] : 0
			if i < len(s) && s[i] == '%' {
				t.unit = .Percent
				i += 1
			} else if starts_ident(s, i) {
				ustart := i
				name := read_name(s, &i)
				t.unit = unit_from_string(s[ustart:i])
				if t.unit == .Unknown do t.atom = name
			}
		case starts_ident(s, i):
			name := read_name(s, &i)
			t.kind = .Ident
			t.atom = name
			if i < len(s) && s[i] == '(' {
				i += 1
				t.kind = .Function
				if strings.equal_fold(atom_string(name), "url") {
					k := i
					for k < len(s) && strings.is_space(rune(s[k])) do k += 1
					if k < len(s) && s[k] != '"' && s[k] != '\'' {
						end := strings.index_byte(s[k:], ')')
						if end < 0 do end = len(s) - k
						t.kind = .Url
						t.atom = atom(strings.trim_space(s[k:k + end]))
						i = min(len(s), k + end + 1)
					} else if k < len(s) {
						t.kind = .Url
						t.atom = read_string(s, &k)
						for k < len(s) && s[k] != ')' do k += 1
						i = min(len(s), k + 1)
					}
				}
			}
		case c == '@' && starts_ident(s, i + 1):
			i += 1
			t.kind = .At
			t.atom = read_name(s, &i)
		case c == '(' || c == '[' || c == '{':
			t.kind = .Open
			t.ch = c
			i += 1
		case c == ')' || c == ']' || c == '}':
			t.kind = .Close
			t.ch = c
			i += 1
		case:
			t.kind = .Delim
			t.ch = c
			i += 1
		}
		append(&out, t)
	}
	return out[:]
}

@(private)
css_parse_number :: proc(s: string) -> f64 {
	v, _ := strconv.parse_f64(s)
	return v
}

@(private)
tokens_equal :: proc(a, b: []Token) -> bool {
	return len(a) == len(b) && mem.compare(mem.slice_to_bytes(a), mem.slice_to_bytes(b)) == 0
}

// Serializes tokens back to CSS text.
css_tokens_to_string :: proc(tokens: []Token, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	for t, i in tokens {
		if t.ws && i > 0 do strings.write_byte(&b, ' ')
		switch t.kind {
		case .None:
		case .Ident: strings.write_string(&b, atom_string(t.atom))
		case .Function:
			strings.write_string(&b, atom_string(t.atom))
			strings.write_byte(&b, '(')
		case .At:
			strings.write_byte(&b, '@')
			strings.write_string(&b, atom_string(t.atom))
		case .Hash:
			strings.write_byte(&b, '#')
			strings.write_string(&b, atom_string(t.atom))
		case .String:
			strings.write_quoted_string(&b, atom_string(t.atom))
		case .Url:
			strings.write_string(&b, "url(")
			strings.write_quoted_string(&b, atom_string(t.atom))
			strings.write_byte(&b, ')')
		case .Number:
			write_number(&b, t.num)
			strings.write_string(&b, t.unit == .Unknown ? atom_string(t.atom) : UNIT_NAMES[t.unit])
		case .Delim, .Open, .Close: strings.write_byte(&b, t.ch)
		}
	}
	return strings.to_string(b)
}

// Shortest form, like JavaScript's number formatting for the magnitudes used in styles.
@(private)
write_number :: proc(b: ^strings.Builder, v: f64) {
	if v == f64(i64(v)) {
		strings.write_i64(b, i64(v))
		return
	}
	buf: [64]u8
	s := strconv.write_float(buf[:], v, 'f', -1, 64)
	if len(s) > 0 && s[0] == '+' do s = s[1:]
	strings.write_string(b, s)
}

@(private)
px_token :: proc(v: f64) -> Token {return Token{kind = .Number, unit = .Px, num = v}}

// End index (exclusive) of the group opened by the Function or Open token at `i`; includes the closing token.
@(private)
group_end :: proc(t: []Token, i: int) -> int {
	depth := 0
	for k in i ..< len(t) {
		#partial switch t[k].kind {
		case .Function, .Open: depth += 1
		case .Close:
			depth -= 1
			if depth == 0 do return k + 1
		}
	}
	return len(t)
}

// Arguments between the parentheses of the function at `i`.
@(private)
group_args :: proc(t: []Token, i: int) -> []Token {
	end := group_end(t, i)
	stop := end
	if end > i + 1 && t[end - 1].kind == .Close do stop = end - 1
	return t[i + 1:max(stop, i + 1)]
}

// Splits at top-level occurrences of `sep` (0 = white space and group boundaries).
@(private)
split_tokens :: proc(t: []Token, sep: u8, allocator := context.temp_allocator) -> [][]Token {
	out := make([dynamic][]Token, 0, 4, allocator)
	if len(t) == 0 do return out[:]
	start := 0
	i := 0
	for i < len(t) {
		if sep == 0 && i > start && t[i].ws && !(t[i].kind == .Delim && t[i].ch == ',') {
			append(&out, t[start:i])
			start = i
		}
		if sep != 0 && t[i].kind == .Delim && t[i].ch == sep {
			append(&out, t[start:i])
			start = i + 1
			i += 1
			continue
		}
		i = t[i].kind == .Function || t[i].kind == .Open ? group_end(t, i) : i + 1
		if sep == 0 && i < len(t) && !t[i].ws && t[i].kind != .Delim {
			append(&out, t[start:i])
			start = i
		}
	}
	append(&out, t[start:])
	return out[:]
}

@(private)
is_ident :: proc(t: []Token, name: string) -> bool {
	return len(t) == 1 && t[0].kind == .Ident && strings.equal_fold(atom_string(t[0].atom), name)
}

@(private)
is_delim :: proc(t: Token, ch: u8) -> bool {return t.kind == .Delim && t.ch == ch}
