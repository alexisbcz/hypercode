// Ported from pierre/packages/words/src/htmlscan.wat (Apache-2.0)
#+private
package words

import "core:slice"

// Tag names that open an HTML block of type 6, sorted.
@(rodata)
BLOCK_TAGS := [?]string {
	"address", "article", "aside", "base", "basefont", "blockquote", "body", "caption", "center",
	"col", "colgroup", "dd", "details", "dialog", "dir", "div", "dl", "dt", "fieldset",
	"figcaption", "figure", "footer", "form", "frame", "frameset", "h1", "h2", "h3", "h4", "h5",
	"h6", "head", "header", "hr", "html", "iframe", "legend", "li", "link", "main", "menu",
	"menuitem", "nav", "noframes", "ol", "optgroup", "option", "p", "param", "search", "section",
	"summary", "table", "tbody", "td", "tfoot", "th", "thead", "title", "tr", "track", "ul",
}

// Tag names GFM escapes instead of passing through (the tagfilter extension), sorted.
@(rodata)
FILTER_TAGS := [?]string {
	"iframe", "noembed", "noframes", "plaintext", "script", "style", "textarea", "title", "xmp",
}

// Look up [p, p+n) in sorted lowercase names, in any case. Tag names are letters, digits and
// `-`, and all of those but uppercase letters already have bit 0x20.
word_lookup :: proc(names: []string, s: []u8, p, n: u32) -> bool {
	buf: [12]u8
	if int(n) > len(buf) || int(p + n) > len(s) do return false
	for i in 0 ..< n do buf[i] = s[p + i] | 32
	_, found := slice.binary_search(names, string(buf[:n]))
	return found
}

// tagname = [A-Za-z][A-Za-z0-9-]*; returns the length, or 0. `tag_at_end` is set in the
// context when a tag scan fails only because the input ended. Completion clears and reads it.
scan_tag_name :: proc(c: ^Context, p, end: u32) -> u32 {
	if p >= end {
		c.tag_at_end = true
		return 0
	}
	if !is_alpha(c.text[p]) do return 0
	q := p + 1
	for q < end && (is_alnum(c.text[q]) || c.text[q] == '-') do q += 1
	return q - p
}

// attributename = [a-zA-Z_:][a-zA-Z0-9:._-]*
ATTRIBUTE_START :: Byte_Set{0x400000000000000, 0x7fffffe87fffffe}
ATTRIBUTE_REST :: Byte_Set{0x7ff600000000000, 0x7fffffe87fffffe}
// What ends an unquoted attribute value: [ \t\r\n\v\f"'=<>`]
UNQUOTED_END :: Byte_Set{0x7000008500003e00, 0x100000000}

scan_attribute_name :: proc(c: ^Context, p, end: u32) -> u32 {
	q := p
	for q < end && byte_in(c.text[q], q > p ? ATTRIBUTE_REST : ATTRIBUTE_START) do q += 1
	return q
}

// opentag = tagname attribute* space* [/]? [>], from the tag name. Returns the position just
// past `>`, or 0.
scan_open_tag :: proc(c: ^Context, start, end: u32) -> u32 {
	s := c.text[:]
	n := scan_tag_name(c, start, end)
	if n == 0 do return 0
	p := start + n
	for {
		// An attribute needs at least one space before its name.
		q := skip_ws(s, p, end)
		if q == p do break
		p = q
		q = scan_attribute_name(c, p, end)
		if q == p do break
		p = q
		q = skip_ws(s, p, end)
		if q >= end || s[q] != '=' do continue
		q = skip_ws(s, q + 1, end)
		if q >= end {
			c.tag_at_end = true
			return 0
		}
		if s[q] == '\'' || s[q] == '"' {
			p = find_byte(s, q + 1, end, s[q])
			if p >= end {
				c.tag_at_end = true
				return 0
			}
			p += 1
		} else {
			p = q
			for p < end && !byte_in(s[p], UNQUOTED_END) do p += 1
			if p == q do return 0
		}
	}
	p = skip_ws(s, p, end)
	if p < end && s[p] == '/' do p += 1
	if p >= end {
		c.tag_at_end = true
		return 0
	}
	return s[p] == '>' ? p + 1 : 0
}

// closetag = tagname space* [>], from just past the `/`.
scan_close_tag :: proc(c: ^Context, start, end: u32) -> u32 {
	n := scan_tag_name(c, start, end)
	if n == 0 do return 0
	p := skip_ws(c.text[:], start + n, end)
	if p >= end {
		c.tag_at_end = true
		return 0
	}
	return c.text[p] == '>' ? p + 1 : 0
}

// The position past the first `seq` in [p, end), or 0. A miss sets the bit `kind`, since a
// later opener of the same construct would search a suffix of the failed range; the leaf
// clears the bits.
find_seq :: proc(c: ^Context, start, end: u32, seq: string, kind: u8) -> u32 {
	if c.html_no_close & kind != 0 do return 0
	n := u32(len(seq))
	for p := start;; p += 1 {
		p = find_byte(c.text[:], p, end, seq[0])
		if p + n > end do break
		if has_at(c.text[:], p, seq) do return p + n
	}
	c.html_no_close |= kind
	return 0
}

// The end of a complete raw HTML construct that starts at `<`, or 0.
scan_html_any :: proc(c: ^Context, p, end: u32) -> u32 {
	if p + 1 >= end do return 0
	s := c.text[:]
	switch s[p + 1] {
	case '!':
		if p + 4 > end do return 0
		// A comment ends at the first `-->`; `<!-->` and `<!--->` are whole.
		if has_at(s, p + 2, "--") do return find_seq(c, p + 2, end, "-->", 1)
		if s[p + 2] == '[' {
			if p + 9 > end || !has_at(s, p + 3, "CDATA[") do return 0
			return find_seq(c, p + 9, end, "]]>", 4)
		}
		// declaration: `<!` letter+ [^>]* `>`
		q := p + 2
		for q < end && is_alpha(s[q]) do q += 1
		if q == p + 2 do return 0
		return find_seq(c, q, end, ">", 8)
	case '?':
		return find_seq(c, p + 2, end, "?>", 2)
	case '/':
		return scan_close_tag(c, p + 2, end)
	}
	return scan_open_tag(c, p + 1, end)
}
