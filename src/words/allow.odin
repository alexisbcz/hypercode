// Ported from pierre/packages/words/src/{html,format}.wat and lib/core.ts (Apache-2.0)
package words

import "core:strings"

// Raw HTML kept in the output: tags and attributes on a list, in balanced elements. The HTML
// writer and the tree builder share these rules.

// A raw HTML tag to keep, with the attributes it keeps. Names match in any case.
Allowed_Tag :: struct {
	name:       string,
	attributes: []string,
}

Allowed_Element :: struct {
	name:       string, // lowercase
	void:       bool,
	attributes: []Allowed_Attribute,
}

Allowed_Attribute :: struct {
	name:  string, // lowercase
	url:   bool,
	// Also decides about the value, which is escaped for HTML. Can be nil.
	check: proc(value: string) -> bool,
}

// A checked list of tags to keep.
Allowed_Html :: struct {
	elements: []Allowed_Element,
}

@(private)
Allowed_Attribute_Match :: struct {
	rule:      Allowed_Attribute,
	has_value: bool,
	beg, end:  u32, // the value in the source
}

@(private, rodata)
VOID_ELEMENTS := [?]string {
	"area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source",
	"track", "wbr",
}

// Attributes whose values are checked as URLs.
@(private, rodata)
URL_ATTRIBUTES := [?]string {
	"action", "background", "cite", "data", "formaction", "href", "poster", "src", "xlink:href",
}

@(private)
contains_name :: proc(names: []string, name: string) -> bool {
	for n in names do if n == name do return true
	return false
}

// Check a list and copy it with `allocator`. `script` tags and unsafe attributes are left out:
// `on*`, `srcdoc`, `data-markdown*` and `data-words*`. Fails on a name that cannot be a tag or
// an attribute.
allowed_html_create :: proc(
	tags: []Allowed_Tag,
	allocator := context.allocator,
) -> (
	list: Allowed_Html,
	err: Error,
) {
	elements := make([dynamic]Allowed_Element, 0, len(tags), allocator)
	defer if err != .None {
		list.elements = elements[:]
		allowed_html_destroy(&list, allocator)
	}
	for tag in tags {
		if len(tag.name) == 0 || len(tag.name) > 255 || !is_alpha(tag.name[0]) do return {}, .Invalid_Allowed_Tag
		for ch in transmute([]u8)tag.name {
			if !is_alnum(ch) && ch != '-' do return {}, .Invalid_Allowed_Tag
		}
		attributes := make([dynamic]Allowed_Attribute, 0, len(tag.attributes), allocator)
		name := strings.to_lower(tag.name, allocator)
		append(&elements, Allowed_Element{name, contains_name(VOID_ELEMENTS[:], name), {}})
		for attribute in tag.attributes {
			ok := len(attribute) > 0 && len(attribute) <= 255
			for ch, i in transmute([]u8)attribute {
				ok &&= byte_in(ch, i > 0 ? ATTRIBUTE_REST : ATTRIBUTE_START)
			}
			if !ok {
				elements[len(elements) - 1].attributes = attributes[:]
				return {}, .Invalid_Allowed_Attribute
			}
			key := strings.to_lower(attribute, allocator)
			if strings.has_prefix(key, "on") ||
			   key == "srcdoc" ||
			   strings.has_prefix(key, "data-markdown") ||
			   strings.has_prefix(key, "data-words") {
				delete(key, allocator)
				continue
			}
			append(&attributes, Allowed_Attribute{key, contains_name(URL_ATTRIBUTES[:], key), nil})
		}
		elements[len(elements) - 1].attributes = attributes[:]
		if name == "script" do allowed_element_destroy(pop(&elements), allocator)
	}
	return {elements[:]}, .None
}

@(private)
allowed_element_destroy :: proc(e: Allowed_Element, allocator := context.allocator) {
	for a in e.attributes do delete(a.name, allocator)
	delete(e.attributes, allocator)
	delete(e.name, allocator)
}

allowed_html_destroy :: proc(list: ^Allowed_Html, allocator := context.allocator) {
	for e in list.elements do allowed_element_destroy(e, allocator)
	delete(list.elements, allocator)
	list^ = {}
}

allowed_html_clone :: proc(list: Allowed_Html, allocator := context.allocator) -> Allowed_Html {
	elements := make([]Allowed_Element, len(list.elements), allocator)
	for e, i in list.elements {
		attributes := make([]Allowed_Attribute, len(e.attributes), allocator)
		for a, j in e.attributes do attributes[j] = {strings.clone(a.name, allocator), a.url, a.check}
		elements[i] = {strings.clone(e.name, allocator), e.void, attributes}
	}
	return {elements}
}

allowed_html_equal :: proc(a, b: ^Allowed_Html) -> bool {
	if a == nil || b == nil do return a == b
	if len(a.elements) != len(b.elements) do return false
	for x, i in a.elements {
		y := b.elements[i]
		if x.name != y.name || len(x.attributes) != len(y.attributes) do return false
		for attribute, j in x.attributes {
			if attribute.name != y.attributes[j].name || attribute.check != y.attributes[j].check do return false
		}
	}
	return true
}

// Whether [p, p+n) of the source is `name`, which is lowercase. Letters match in either case.
@(private)
name_matches :: proc(c: ^Context, p, n: u32, name: string) -> bool {
	if len(name) != int(n) do return false
	for i in 0 ..< n {
		ch := c.text[p + i]
		if ch - 'A' < 26 do ch |= 32
		if ch != name[i] do return false
	}
	return true
}

@(private)
Allow_Action :: enum {
	Skip,
	Open,
	Close,
	Void,
	Empty, // `<name/>` of an element that is not void: HTML ignores the `/`, but here it closes
}

// What to do with a raw HTML construct. `next` is where the caller goes on: past it, or in an
// HTML block at the closing tag of a dropped raw text element such as script or style.
@(private)
Allow_Result :: struct {
	action:  Allow_Action,
	element: int,
	keep:    int, // for Close: how many open elements stay open
	next:    u32,
}

// Check the complete raw HTML construct [p, q) against the list. Leaves the allowed attributes
// in `c.allow_attrs`. The caller updates the stack of open elements.
@(private)
allow_scan :: proc(c: ^Context, p, q, end: u32, inline: bool) -> (res: Allow_Result) {
	res.next = q
	clear(&c.allow_attrs)
	s := c.text[:]
	close := s[p + 1] == '/'
	name := p + (close ? 2 : 1)
	// Comments, processing instructions, declarations, and CDATA have no name.
	n := scan_tag_name(c, name, q)
	if n == 0 do return
	res.element = -1
	for e, i in c.config.allowed.elements {
		if name_matches(c, name, n, e.name) {
			res.element = i
			break
		}
	}
	if res.element < 0 {
		if !inline && !close && word_lookup(FILTER_TAGS[:], s, name, n) {
			res.next = allow_skip_raw(c, q, end, name, n)
		}
		return
	}
	element := &c.config.allowed.elements[res.element]
	if close {
		// Close the nearest open element of this name in the same leaf or container, and the
		// elements opened after it. A void element has no closing tag.
		if element.void do return
		for i := c.allow_top - 1; i >= 0; i -= 1 {
			open := c.allow_stack[i]
			if open.inline != inline || open.depth != c.rsp do return
			if open.entry == res.element {
				res.action = .Close
				res.keep = i
				return
			}
		}
		return
	}
	if c.allow_top >= len(c.allow_stack) && !element.void do return
	// The scanner accepted this tag, so its attributes parse as they did there.
	a := name + n
	for {
		beg := skip_ws(s, a, q)
		if beg == a do break
		a = beg
		stop := scan_attribute_name(c, a, q)
		if stop == a do break
		match: Allowed_Attribute_Match
		found := false
		for rule in element.attributes {
			if name_matches(c, a, stop - a, rule.name) {
				match.rule = rule
				found = true
				break
			}
		}
		a = skip_ws(s, stop, q)
		if s[a] == '=' {
			match.has_value = true
			v := skip_ws(s, a + 1, q)
			if s[v] == '\'' || s[v] == '"' {
				match.beg = v + 1
				match.end = find_byte(s, v + 1, q, s[v])
				a = match.end + 1
			} else {
				a = v
				for !byte_in(s[a], UNQUOTED_END) do a += 1
				match.beg = v
				match.end = a
			}
		} else {
			a = stop
		}
		if found do append(&c.allow_attrs, match)
	}
	if element.void {
		res.action = .Void
	} else {
		res.action = s[skip_ws(s, a, q)] == '/' ? .Empty : .Open
	}
	return
}

@(private)
allow_push :: proc(c: ^Context, element: int, inline: bool) {
	c.allow_stack[c.allow_top] = {element, c.rsp, inline}
	c.allow_top += 1
}

// The `<` of the closing tag of the raw text element named [name, name+n), or `end`.
@(private)
allow_skip_raw :: proc(c: ^Context, start, end, name, n: u32) -> u32 {
	s := c.text[:]
	search: for p := start; true; p += 1 {
		p = find_byte(s, p, end, '<')
		if p + 2 + n > end do return end
		if s[p + 1] != '/' do continue
		for i in 0 ..< n do if s[p + 2 + i] | 32 != s[name + i] | 32 do continue search
		// A longer name is another element.
		after := s[p + 2 + n]
		if !is_alnum(after) && after != '-' do return p
	}
	return end
}

// Whether an escaped attribute value may stay. Browsers skip spaces and control bytes in URLs
// and read `\` as `/`, so the checks read the first 16 other bytes, with `\` as `/`. A
// `javascript:` or `vbscript:` URL never stays, and with `url` the value of a URL attribute must pass url_rules.
@(private)
allow_value :: proc(value: []u8, rule: Allowed_Attribute, url: bool) -> bool {
	if rule.check != nil && !rule.check(string(value)) do return false
	head: [16]u8
	n := 0
	for ch in value {
		if n == len(head) do break
		if ch <= 32 do continue
		head[n] = ch == '\\' ? '/' : ch
		n += 1
	}
	if has_fold_at(head[:], 0, "javascript") && head[10] == ':' do return false
	if has_fold_at(head[:], 0, "vbscript") && head[8] == ':' do return false
	return !url || !rule.url || url_rules(head[:n])
}

// The rules of `default_url_transform` for a percent-encoded or cleaned URL, which holds no
// space, control byte, or backslash: it is relative, or its scheme is http, https, ftp,
// mailto, tel, or xmpp, and it is not a network path.
@(private)
url_rules :: proc(url: []u8) -> bool {
	if has_at(url, 0, "//") do return false
	// The scheme ends at the last `:` before the path, query, or fragment.
	colon := -1
	for ch, i in url {
		if ch == '/' || ch == '?' do break
		// `&#39;` is an escaped quote, not a fragment.
		if ch == '#' && (i == 0 || url[i - 1] != '&') do break
		if ch == ':' do colon = i
	}
	if colon < 0 do return true
	scheme := url[:colon]
	switch len(scheme) {
	case 3:
		return has_fold_at(scheme, 0, "ftp") || has_fold_at(scheme, 0, "tel")
	case 4:
		return has_fold_at(scheme, 0, "http") || has_fold_at(scheme, 0, "xmpp")
	case 5:
		return has_fold_at(scheme, 0, "https")
	case 6:
		return has_fold_at(scheme, 0, "mailto")
	}
	return false
}
