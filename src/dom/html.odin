// HTML in and out: innerHTML, insertAdjacentHTML, templates.
package dom

import "core:slice"
import "core:strconv"
import "core:strings"
import "hc:base"

@(private = "file")
is_void :: proc(tag: string) -> bool {
	switch tag {
	case "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr": return true
	}
	return false
}

@(private = "file")
is_space :: proc(c: u8) -> bool {return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f'}

@(private = "file")
is_alpha :: proc(c: u8) -> bool {return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z'}

// Named references in the ported sources and in common Markdown. Others are kept as text.
@(private = "file")
entity :: proc(name: string) -> string {
	switch name {
	case "amp": return "&"
	case "lt": return "<"
	case "gt": return ">"
	case "quot": return "\""
	case "apos": return "'"
	case "nbsp": return "\u00a0"
	case "shy": return "\u00ad"
	case "copy": return "©"
	case "reg": return "®"
	case "trade": return "™"
	case "hellip": return "…"
	case "mdash": return "—"
	case "ndash": return "–"
	case "lsquo": return "‘"
	case "rsquo": return "’"
	case "ldquo": return "“"
	case "rdquo": return "”"
	case "laquo": return "«"
	case "raquo": return "»"
	case "bull": return "•"
	case "middot": return "·"
	case "times": return "×"
	case "divide": return "÷"
	case "deg": return "°"
	case "plusmn": return "±"
	case "para": return "¶"
	case "sect": return "§"
	case "larr": return "←"
	case "uarr": return "↑"
	case "rarr": return "→"
	case "darr": return "↓"
	case "harr": return "↔"
	case "crarr": return "↵"
	case "check": return "✓"
	case "cross": return "✗"
	case "zwj": return "\u200d"
	case "zwnj": return "\u200c"
	case "ensp": return "\u2002"
	case "emsp": return "\u2003"
	case "thinsp": return "\u2009"
	case "le": return "≤"
	case "ge": return "≥"
	case "ne": return "≠"
	case "infin": return "∞"
	case "euro": return "€"
	case "pound": return "£"
	case "yen": return "¥"
	case "cent": return "¢"
	}
	return ""
}

// Resolves character references. Returns `s` itself when there are none.
html_unescape :: proc(s: string, allocator := context.temp_allocator) -> string {
	if strings.index_byte(s, '&') < 0 do return s
	b := strings.builder_make(allocator)
	i := 0
	for i < len(s) {
		if s[i] != '&' {
			strings.write_byte(&b, s[i])
			i += 1
			continue
		}
		end := i + 1
		for end < len(s) && end - i < 34 && s[end] != ';' && s[end] != '&' && !is_space(s[end]) do end += 1
		if end < len(s) && s[end] == ';' && end > i + 1 {
			name := s[i + 1:end]
			if name[0] == '#' {
				cp, ok := 0, false
				if len(name) > 2 && (name[1] == 'x' || name[1] == 'X') do cp, ok = strconv.parse_int(name[2:], 16)
				else do cp, ok = strconv.parse_int(name[1:], 10)
				if ok {
					if cp <= 0 || cp > 0x10ffff || cp >= 0xd800 && cp <= 0xdfff do cp = 0xfffd
					strings.write_rune(&b, rune(cp))
					i = end + 1
					continue
				}
			} else if v := entity(name); v != "" {
				strings.write_string(&b, v)
				i = end + 1
				continue
			}
		}
		strings.write_byte(&b, '&')
		i += 1
	}
	return strings.to_string(b)
}

html_escape :: proc(s: string, allocator := context.temp_allocator) -> string {
	if strings.index_any(s, "&<>\"") < 0 do return s
	b := strings.builder_make(allocator)
	write_escaped(&b, s, true)
	return strings.to_string(b)
}

@(private = "file")
write_escaped :: proc(b: ^strings.Builder, s: string, quotes: bool) {
	for i in 0 ..< len(s) do switch s[i] {
	case '&': strings.write_string(b, "&amp;")
	case '<': strings.write_string(b, "&lt;")
	case '>': strings.write_string(b, "&gt;")
	case '"': strings.write_string(b, quotes ? "&quot;" : "\"")
	case: strings.write_byte(b, s[i])
	}
}

// Open elements that a new start tag closes.
@(private = "file")
closes :: proc(open, next: string) -> bool {
	switch open {
	case "li": return next == "li"
	case "option": return next == "option" || next == "optgroup"
	case "dt", "dd": return next == "dt" || next == "dd"
	case "td", "th": return next == "td" || next == "th" || next == "tr" || next == "tbody" || next == "tfoot"
	case "tr": return next == "tr" || next == "tbody" || next == "tfoot"
	case "thead", "tbody": return next == "tbody" || next == "tfoot"
	case "p":
		switch next {
		case "p", "div", "ul", "ol", "dl", "table", "pre", "blockquote", "h1", "h2", "h3", "h4", "h5", "h6", "section", "article", "header",
		     "footer", "nav", "aside", "main", "hr", "details", "form", "figure", "address": return true
		}
	}
	return false
}

// Parses an HTML fragment. The result is a detached DocumentFragment that belongs to the caller. The markup is trusted: there is
// no script to run, but callers decide which tags they accept.
parse_html :: proc(d: ^Document, html: string) -> ^Node {
	b := build_begin(d)
	i := 0
	n := len(html)
	for i < n {
		if html[i] != '<' || i + 1 >= n || !(is_alpha(html[i + 1]) || html[i + 1] == '/' || html[i + 1] == '!' || html[i + 1] == '?') {
			start := i
			i += 1
			for i < n && html[i] != '<' do i += 1
			text := html_unescape(html[start:i])
			if b.at.last != nil && b.at.last.kind == .Text {
				t := b.at.last
				joined := slice.concatenate([][]u16{t.text, base.text_units(base.string_to_utf16(text, context.temp_allocator))}, context.temp_allocator)
				buffer_set(d, &t.text, &t.text_capacity, joined)
			} else do build_text_utf8(&b, text)
			continue
		}
		if strings.has_prefix(html[i:], "<!--") {
			end := strings.index(html[i + 4:], "-->")
			body := end < 0 ? html[i + 4:] : html[i + 4:i + 4 + end]
			link_before(b.at, create_comment(d, base.string_to_utf16(body, context.temp_allocator)), nil)
			i = end < 0 ? n : i + 4 + end + 3
			continue
		}
		if html[i + 1] == '!' || html[i + 1] == '?' {
			end := strings.index_byte(html[i:], '>')
			i = end < 0 ? n : i + end + 1
			continue
		}
		if html[i + 1] == '/' {
			end := strings.index_byte(html[i:], '>')
			name := strings.trim_space(end < 0 ? html[i + 2:] : html[i + 2:i + end])
			i = end < 0 ? n : i + end + 1
			// Close up to the matching element; ignore stray end tags.
			for p := b.at; p != b.root; p = p.parent do if strings.equal_fold(atom_string(p.tag), name) {
				b.at = p.parent
				break
			}
			continue
		}
		// Start tag.
		i += 1
		start := i
		for i < n && !is_space(html[i]) && html[i] != '>' && html[i] != '/' do i += 1
		raw := html[start:i]
		in_svg := b.at != b.root && .Svg in b.at.flags
		tag := in_svg ? raw : strings.to_lower(raw, context.temp_allocator)
		for b.at != b.root && closes(atom_string(b.at.tag), tag) do b.at = b.at.parent
		el := build_open(&b, tag)
		if in_svg || tag == "svg" do el.flags += {.Svg}
		self_closed := false
		for i < n && html[i] != '>' {
			if is_space(html[i]) {
				i += 1
				continue
			}
			if html[i] == '/' {
				self_closed = i + 1 < n && html[i + 1] == '>'
				i += 1
				continue
			}
			ns := i
			for i < n && html[i] != '=' && html[i] != '>' && !is_space(html[i]) && !(html[i] == '/' && i + 1 < n && html[i + 1] == '>') do i += 1
			name := html[ns:i]
			if .Svg not_in el.flags do name = strings.to_lower(name, context.temp_allocator)
			k := i
			for k < n && is_space(html[k]) do k += 1
			value := ""
			if k < n && html[k] == '=' {
				i = k + 1
				for i < n && is_space(html[i]) do i += 1
				if i < n && (html[i] == '"' || html[i] == '\'') {
					q := html[i]
					i += 1
					vs := i
					for i < n && html[i] != q do i += 1
					value = html[vs:i]
					i = min(i + 1, n)
				} else {
					vs := i
					for i < n && !is_space(html[i]) && html[i] != '>' do i += 1
					value = html[vs:i]
				}
			}
			if name == "" {
				i += 1
				continue
			}
			if !has_attribute(el, name) do build_attr(&b, name, html_unescape(value))
		}
		i = min(i + 1, n)
		if is_void(tag) || self_closed && .Svg in el.flags {
			build_close(&b)
			continue
		}
		if tag == "style" || tag == "script" || tag == "textarea" || tag == "title" && !in_svg {
			close_ := strings.concatenate({"</", tag}, context.temp_allocator)
			end := i
			for end < n && !(html[end] == '<' && end + len(close_) <= n && strings.equal_fold(html[end:end + len(close_)], close_)) do end += 1
			body := html[i:end]
			if tag == "textarea" {
				body = html_unescape(strings.trim_prefix(body, "\n"))
				control_set_value(el, base.string_to_utf16(body, context.temp_allocator))
				el.rare.control.dirty = false
			} else if body != "" do build_text_utf8(&b, tag == "title" ? html_unescape(body) : body)
			gt := strings.index_byte(html[end:], '>')
			i = gt < 0 ? n : end + gt + 1
			build_close(&b)
		} else if tag == "pre" && i < n && html[i] == '\n' do i += 1
	}
	b.at = b.root
	return build_finish(&b)
}

// el.innerHTML = html
set_inner_html :: proc(n: ^Node, html: string) {
	f := parse_html(n.doc, html)
	b := Builder{n.doc, f, f}
	build_replace_children(&b, n)
}

Adjacent :: enum u8 { Before_Begin, After_Begin, Before_End, After_End }

// el.insertAdjacentHTML(position, html). Returns the inserted nodes, in the temp allocator.
insert_adjacent_html :: proc(el: ^Element, where_: Adjacent, html: string) -> []^Node {
	f := parse_html(el.doc, html)
	b := Builder{el.doc, f, f}
	switch where_ {
	case .Before_Begin: return build_insert_before(&b, el.parent, el)
	case .After_Begin: return build_insert_before(&b, el, el.first)
	case .Before_End: return build_insert_before(&b, el, nil)
	case .After_End: return build_insert_before(&b, el.parent, el.next)
	}
	return nil
}

insert_adjacent_element :: proc(el: ^Element, where_: Adjacent, child: ^Node) -> ^Node {
	switch where_ {
	case .Before_Begin: return insert_before(el.parent, child, el)
	case .After_Begin: return insert_before(el, child, el.first)
	case .Before_End: return insert_before(el, child, nil)
	case .After_End: return insert_before(el.parent, child, el.next)
	}
	return nil
}

// The only element of a snippet, detached; like template.content.firstElementChild.
element_from_html :: proc(d: ^Document, html: string) -> ^Element {
	f := parse_html(d, html)
	defer destroy(f)
	el := first_element(f)
	return el == nil ? nil : remove(el)
}

// el.outerHTML
outer_html :: proc(n: ^Node, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	write_node(&b, n)
	return strings.to_string(b)
}

// el.innerHTML
inner_html :: proc(n: ^Node, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for c := n.first; c != nil; c = c.next do write_node(&b, c)
	return strings.to_string(b)
}

@(private = "file")
write_node :: proc(b: ^strings.Builder, n: ^Node) {
	attr :: proc(b: ^strings.Builder, name, value: string) {
		strings.write_byte(b, ' ')
		strings.write_string(b, name)
		strings.write_string(b, "=\"")
		write_escaped(b, value, true)
		strings.write_byte(b, '"')
	}
	#partial switch n.kind {
	case .Text:
		text := base.utf16_to_string(string16(n.text), context.temp_allocator)
		raw := n.parent != nil && (atom_string(n.parent.tag) == "style" || atom_string(n.parent.tag) == "script")
		if raw do strings.write_string(b, text)
		else do write_escaped(b, text, false)
	case .Comment:
		strings.write_string(b, "<!--")
		strings.write_string(b, base.utf16_to_string(string16(n.text), context.temp_allocator))
		strings.write_string(b, "-->")
	case .Element:
		tag := atom_string(n.tag)
		strings.write_byte(b, '<')
		strings.write_string(b, tag)
		if n.id != 0 do attr(b, "id", atom_string(n.id))
		if n.class != nil do attr(b, "class", n.class.text)
		if len(n.inline) > 0 do attr(b, "style", style_css_text(n))
		for a in n.attrs do attr(b, atom_string(a.name), a.value)
		strings.write_byte(b, '>')
		if is_void(tag) do return
		if tag == "textarea" do write_escaped(b, base.utf16_to_string(control_value(n), context.temp_allocator), false)
		for c := n.first; c != nil; c = c.next do write_node(b, c)
		strings.write_string(b, "</")
		strings.write_string(b, tag)
		strings.write_byte(b, '>')
	case: for c := n.first; c != nil; c = c.next do write_node(b, c)
	}
}
