// Ported from pierre/packages/words/lib/utils.ts (Apache-2.0)
package words

import "core:strings"

// Append `value` escaped for HTML text and attributes, `'` included. NUL is kept.
escape_html_append :: proc(dst: ^[dynamic]u8, value: string) {
	from := 0
	for ch, i in transmute([]u8)value {
		entity: string
		switch ch {
		case '"':
			entity = "&quot;"
		case '&':
			entity = "&amp;"
		case '\'':
			entity = "&#39;"
		case '<':
			entity = "&lt;"
		case '>':
			entity = "&gt;"
		case:
			continue
		}
		append(dst, value[from:i])
		append(dst, entity)
		from = i + 1
	}
	append(dst, value[from:])
}

// The caller owns the result.
escape_html :: proc(value: string, allocator := context.allocator) -> string {
	out := make([dynamic]u8, 0, len(value), allocator)
	escape_html_append(&out, value)
	return string(out[:])
}

// Decode only the entities that the HTML writer writes. The caller owns the result, which is
// text, not HTML.
decode_html :: proc(value: string, allocator := context.allocator) -> string {
	out := make([dynamic]u8, 0, len(value), allocator)
	entities := [?][2]string{{"&amp;", "&"}, {"&lt;", "<"}, {"&gt;", ">"}, {"&quot;", "\""}, {"&#39;", "'"}, {"&#x27;", "'"}}
	from := 0
	scan: for at := 0; at < len(value); at += 1 {
		if value[at] != '&' do continue
		for e in entities {
			if !strings.has_prefix(value[at:], e[0]) do continue
			append(&out, value[from:at])
			append(&out, e[1])
			from = at + len(e[0])
			at = from - 1
			continue scan
		}
	}
	append(&out, value[from:])
	return string(out[:])
}

@(private, rodata)
DEFAULT_URL_SCHEMES := [?]string{"http", "https", "ftp", "mailto", "tel", "xmpp"}

// Whether `url` is relative or uses http, https, mailto, tel, or a scheme that the parser
// autolinks (ftp, xmpp). Network paths fail.
default_url_allowed :: proc(url: string) -> bool {
	return url_scheme_allowed(url, DEFAULT_URL_SCHEMES[:])
}

// The same check for other schemes, which are lowercase.
url_scheme_allowed :: proc(url: string, schemes: []string) -> bool {
	scheme: [32]u8
	length := 0 // of the URL without the characters that browsers ignore
	colon := -1
	first: u8
	scan: for r in url {
		// Browsers ignore spaces and control characters in URLs.
		if r <= 32 || (r >= 127 && r <= 159) do continue
		ch := r < 128 ? u8(r) : 0xff
		if length == 0 {
			first = ch
			// Browsers read `\` as `/`, so `/\host` and `\\host` are network paths too.
			if ch == '\\' do return false
		}
		if length == 1 && first == '/' && (ch == '/' || ch == '\\') do return false
		switch ch {
		case '#', '?':
			break scan
		case '/':
			// A second character is still to be checked after a leading slash.
			if length > 0 do break scan
		case ':':
			// The scheme ends at the last `:` before the path, query, or fragment.
			if first != '/' do colon = length
		}
		if length < len(scheme) do scheme[length] = ch - 'A' < 26 ? ch | 32 : ch
		length += 1
	}
	if colon < 0 do return true
	if colon > len(scheme) do return false
	return contains_name(schemes, string(scheme[:colon]))
}

// Whether a byte continues a tag name, as `\w` does.
@(private)
is_name_byte :: proc(ch: u8) -> bool {
	return is_alnum(ch) || ch == '_'
}
