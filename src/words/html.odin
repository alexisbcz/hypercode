// Ported from pierre/packages/words/src/{render,html,format}.wat (Apache-2.0)
#+private
package words

// The HTML writer. It walks the records of a finished block analysis and the marks of each
// leaf. With format flags it writes the final markup of the HTML renderer (html_render.odin):
// each tag names itself in `data-markdown`, links pass the URL rules, ids take a prefix,
// and code blocks get their header, line numbers, and line groups.

formatted :: #force_inline proc(c: ^Context) -> bool {
	return c.config.format != {}
}

// `<name>`, which formatted output marks with `data-markdown="name"`.
out_tag :: proc(c: ^Context, name: string) {
	out_byte(c, '<')
	out_str(c, name)
	if formatted(c) {
		out_str(c, " data-markdown=\"")
		out_str(c, name)
		out_byte(c, '"')
	}
	out_byte(c, '>')
}

// Start a new output line unless one has just started.
cr :: proc(c: ^Context) {
	if n := len(c.out); n > 0 && c.out[n - 1] != '\n' do out_byte(c, '\n')
}

out_id_prefix :: proc(c: ^Context) {
	if formatted(c) do out_str(c, c.config.id_prefix)
}

// Write the `href` of a footnote link: `fn-` or `fnref-` and reference `k` of footnote `n`. A
// URL hook sees it without the id prefix, and can drop it.
out_footnote_href :: proc(c: ^Context, name: string, n, k: u32) {
	at := len(c.out)
	out_str(c, " href=\"#")
	url := len(c.out) - 1
	if has_url_hook(c) {
		out_str(c, name)
		out_ref_id(c, n, k)
		if !hook_url(c, url, .Href, true) {
			resize(&c.out, at)
			return
		}
	} else {
		out_id_prefix(c)
		out_str(c, name)
		out_ref_id(c, n, k)
	}
	out_byte(c, '"')
}

// A paragraph is tight when it sits directly inside an item of a tight list.
tight_paragraph :: proc(c: ^Context) -> bool {
	return c.rsp >= 2 && c.levels[c.rsp - 1].type == .Li && c.levels[c.rsp - 2].tight
}

render_reset :: proc(c: ^Context) {
	clear(&c.out)
	c.rsp = 0
	c.plain = 0
	c.pending_task = 0
	c.fn_skip = 0
	c.allow_top = 0
	c.allow_safe = 0
	c.boundary_out = 0
	clear(&c.opaque)
}

html_blocks :: proc(c: ^Context) {
	render_reset(c)
	for r in 1 ..= c.rec_end {
		if r == c.boundary_rec do c.boundary_out = len(c.out)
		if r < c.rec_end do html_block(c, r)
	}
	html_allow_close(c, -1)
	html_footnotes(c)
}

// The definitions live where they were written, but render at the end in the order they were
// first referenced.
html_footnotes :: proc(c: ^Context) {
	if c.fn_used == 0 do return
	cr(c)
	if formatted(c) {
		out_str(
			c,
			"<section data-markdown=\"section\" class=\"footnotes\" data-footnotes>\n<ol data-markdown=\"ol\">\n",
		)
	} else {
		out_str(c, "<section class=\"footnotes\" data-footnotes>\n<ol>\n")
	}
	for i: u32 = 0; i < c.fn_used; i += 1 {
		def := c.fn_order[i]
		cr(c)
		out_str(c, formatted(c) ? "<li data-markdown=\"li\" id=\"" : "<li id=\"")
		out_id_prefix(c)
		out_str(c, "fn-")
		out_num(c, i + 1)
		out_str(c, "\">\n")
		depth := 1
		for r := def + 1; r < c.rec_end; r += 1 {
			rec := &c.recs[r]
			if rec.type == .Footnote {
				depth += .Closer in rec.flags ? -1 : 1
				if depth == 0 do break
			} else if depth == 1 do html_block(c, r)
		}
		html_allow_close(c, -1)
		html_footnote_close(c, i + 1, c.recs[def].aux)
	}
	cr(c)
	out_str(c, "</ol>\n</section>\n")
}

// The back references belong at the end of the last paragraph, so rewind over its closing tag
// and write them inside it.
html_footnote_close :: proc(c: ^Context, n, refs: u32) {
	closer := "</p>\n"
	inside := has_suffix(c.out[:], closer)
	if inside do resize(&c.out, len(c.out) - len(closer))
	for k: u32 = 1; k <= refs; k += 1 {
		out_str(c, formatted(c) ? " <a data-markdown=\"a\"" : " <a")
		out_footnote_href(c, "fnref-", n, k)
		out_str(c, " class=\"footnote-backref\" data-footnote-backref data-footnote-backref-idx=\"")
		out_ref_id(c, n, k)
		out_str(c, "\" aria-label=\"Back to reference ")
		out_ref_id(c, n, k)
		out_str(c, "\">↩")
		// Later back-links show their number, as cmark-gfm does.
		if k > 1 {
			out_str(
				c,
				formatted(c) ? "<sup data-markdown=\"sup\" class=\"footnote-ref\">" : "<sup class=\"footnote-ref\">",
			)
			out_num(c, k)
			out_str(c, "</sup>")
		}
		out_str(c, "</a>")
	}
	if inside do out_str(c, closer)
	cr(c)
	out_str(c, "</li>\n")
}

has_suffix :: proc(s: []u8, suffix: string) -> bool {
	return len(s) >= len(suffix) && string(s[len(s) - len(suffix):]) == suffix
}

// The id of the `k`-th reference of footnote `n`: "n", or "n-k" after the first.
out_ref_id :: proc(c: ^Context, n, k: u32) {
	out_num(c, n)
	if k > 1 {
		out_byte(c, '-')
		out_num(c, k)
	}
}

// Track the containers of a record. Returns whether there is something to write.
enter_record :: proc(c: ^Context, r: u32) -> bool {
	rec := &c.recs[r]
	if rec.type == .None || rec.type == .Linkdef {
		// With an allowed HTML list, block analysis marks each safe append boundary with an
		// empty record. It counts only where no allowed element is open.
		if .Boundary in rec.flags && c.allow_top == 0 {
			c.boundary_out = len(c.out)
			c.allow_safe = rec.data
		}
		return false
	}
	// Definitions render later, in reference order.
	if rec.type == .Footnote {
		c.fn_skip += .Closer in rec.flags ? -1 : 1
		return false
	}
	if c.fn_skip != 0 do return false
	if .Closer in rec.flags {
		if c.rsp != 0 do c.rsp -= 1
		// A task box never outlives its item.
		if rec.type == .Li do c.pending_task = 0
	} else if .Opener in rec.flags {
		if c.rsp < NEST {
			c.levels[c.rsp] = {rec.type, .Loose not_in rec.flags}
			c.rsp += 1
		}
		if rec.type == .Li && .Task in rec.flags do c.pending_task = .Task_Done in rec.flags ? 2 : 1
	}
	return true
}

html_block :: proc(c: ^Context, r: u32) {
	if !enter_record(c, r) do return
	rec := c.recs[r]
	if .Closer in rec.flags {
		html_allow_close(c, c.rsp)
		html_block_close(c, rec.type)
	} else if .Opener in rec.flags {
		html_block_open(c, rec)
	} else {
		html_leaf(c, r)
	}
}

html_block_open :: proc(c: ^Context, rec: Record) {
	cr(c)
	#partial switch rec.type {
	case .Quote:
		out_tag(c, "blockquote")
		out_byte(c, '\n')
	case .Li:
		out_tag(c, "li")
	case .Ol:
		if rec.data != 1 {
			out_str(c, formatted(c) ? "<ol data-markdown=\"ol\" start=\"" : "<ol start=\"")
			out_num(c, rec.data)
			out_str(c, "\">\n")
		} else {
			out_tag(c, "ol")
			out_byte(c, '\n')
		}
	case .Ul:
		out_tag(c, "ul")
		out_byte(c, '\n')
	}
}

html_block_close :: proc(c: ^Context, type: Block_Type) {
	if type == .Li {
		out_str(c, "</li>\n")
		return
	}
	cr(c)
	out_str(c, type == .Quote ? "</blockquote>\n" : type == .Ol ? "</ol>\n" : "</ul>\n")
}

html_leaf :: proc(c: ^Context, r: u32) {
	rec := c.recs[r]
	#partial switch rec.type {
	case .Hr:
		cr(c)
		out_str(c, formatted(c) ? "<hr data-markdown=\"hr\">\n" : "<hr />\n")
	case .Heading:
		names := [?]string{"h1", "h2", "h3", "h4", "h5", "h6"}
		name := names[rec.data - 1]
		cr(c)
		out_tag(c, name)
		html_inline(c, r)
		out_str(c, "</")
		out_str(c, name)
		out_str(c, ">\n")
	case .Code:
		if c.config.math && math_block(c, r) do return
		if formatted(c) {
			html_code_block_formatted(c, r)
		} else {
			html_code_block(c, r)
		}
	case .Html:
		if c.config.escape_html {
			html_paragraph(c, r)
		} else {
			html_raw_block(c, r)
		}
	case .P:
		html_paragraph(c, r)
	case .Table:
		html_table(c, r)
	}
}

// A paragraph, or with escape_html an HTML block as a paragraph of its source text.
html_paragraph :: proc(c: ^Context, r: u32) {
	// A tight list item's paragraph has no tags.
	tight := tight_paragraph(c)
	if !tight {
		cr(c)
		out_tag(c, "p")
	}
	html_task_box(c)
	if c.recs[r].type == .Html {
		block_content(c, r)
		append_escaped(&c.out, content_slice(c, 0, c.content_len))
	} else {
		html_inline(c, r)
	}
	if !tight do out_str(c, "</p>\n")
}

content_slice :: #force_inline proc(c: ^Context, beg, end: u32) -> []u8 {
	return c.text[c.content_base + beg:c.content_base + end]
}

// GFM renders a task list item's marker as a disabled checkbox.
html_task_box :: proc(c: ^Context) {
	if c.pending_task == 0 do return
	if formatted(c) {
		out_str(c, "<input data-markdown=\"input\"")
		if c.pending_task == 2 do out_str(c, " checked=\"\"")
		out_str(c, " disabled=\"\" type=\"checkbox\" readonly=\"\">")
	} else {
		out_str(c, "<input ")
		if c.pending_task == 2 do out_str(c, "checked=\"\" ")
		out_str(c, "disabled=\"\" type=\"checkbox\">")
	}
	c.pending_task = 0
}

// Code blocks.

html_code_block :: proc(c: ^Context, r: u32) {
	cr(c)
	out_str(c, "<pre")
	// Only sessions mark an open fence.
	if c.config.boundary && r == c.incomplete_code_rec do out_str(c, " data-markdown-incomplete")
	out_str(c, "><code")
	html_language_class(c, c.recs[r])
	out_byte(c, '>')
	code_lines(c, &c.out, r, true)
	out_str(c, "</code></pre>\n")
}

// Append the first word of a code block's info string, with entities and escapes resolved
// first as cmark does. Literal whitespace ends the word; decoded whitespace is trimmed before
// it and ends it after. Escaping never changes whitespace, so the cleaned text can be cut.
info_word :: proc(c: ^Context, dst: ^[dynamic]u8, rec: Record, escape: bool) {
	e := rec.data
	entity := false
	for e < rec.aux && !is_white_byte(c.text[e]) {
		entity |= c.text[e] == '&'
		e += 1
	}
	c.info_word_end = e
	start := len(dst)
	append_clean(dst, c.text[:], rec.data, e, {.Entities, .Backslashes}, escape)
	if !entity do return
	stop := u32(len(dst))
	from := skip_ws(dst[:], u32(start), stop)
	to := from
	for to < stop && !is_white_byte(dst[to]) do to += 1
	copy(dst[start:], dst[from:to])
	resize(dst, start + int(to - from))
}

// Append the info string after its first word, cleaned as the word is, and trimmed. As in
// micromark, literal whitespace splits the word from the meta. Call this after info_word for
// the same block.
info_meta :: proc(c: ^Context, dst: ^[dynamic]u8, rec: Record, escape: bool) {
	beg := skip_ws(c.text[:], c.info_word_end, rec.aux)
	if beg >= rec.aux do return
	start := len(dst)
	append_clean(dst, c.text[:], beg, rec.aux, {.Entities, .Backslashes}, escape)
	// Only entities can decode to whitespace.
	to := u32(len(dst))
	from := skip_ws(dst[:], u32(start), to)
	for to > from && is_white_byte(dst[to - 1]) do to -= 1
	copy(dst[start:], dst[from:to])
	resize(dst, start + int(to - from))
}

// Append the lines of a code block, each with its line feed.
code_lines :: proc(c: ^Context, dst: ^[dynamic]u8, r: u32, escape: bool) {
	for line in rec_lines(c, r) {
		for _ in 0 ..< line.pad do append(dst, ' ')
		append_text(dst, c.text[line.beg:line.end], escape)
		append(dst, '\n')
	}
}

count_lines :: proc(text: []u8) -> u32 {
	n: u32
	for ch in text do n += u32(ch == '\n')
	return n
}

// The lines of a code block. One range of a record can hold several.
code_line_count :: proc(c: ^Context, r: u32) -> u32 {
	n: u32
	for line in rec_lines(c, r) do n += count_lines(c.text[line.beg:line.end]) + 1
	return n
}

LINE_GROUP :: "<span data-markdown=\"code-lines\">"

// Write the lines of a code block in groups: a span around every 64 lines, so a consumer lays
// out only the group that changes. A block without lines still gets one group.
html_code_groups :: proc(c: ^Context, r: u32) {
	out_str(c, LINE_GROUP)
	left := 64
	for line in rec_lines(c, r) {
		pad := line.pad
		for p := line.beg; true; {
			if left == 0 {
				out_str(c, "</span>" + LINE_GROUP)
				left = 64
			}
			end := find_byte(c.text[:], p, line.end, '\n')
			out_spaces(c, pad)
			pad = 0
			append_escaped(&c.out, c.text[p:end])
			out_byte(c, '\n')
			left -= 1
			if end >= line.end do break
			p = end + 1
		}
	}
	out_str(c, "</span>")
}

// The language of a code block for an attribute or text: its info word with `'` escaped too,
// or "text".
html_language :: proc(c: ^Context, rec: Record) {
	start := len(c.out)
	info_word(c, &c.out, rec, true)
	if len(c.out) == start {
		out_str(c, "text")
		return
	}
	n := 0
	for ch in c.out[start:] do n += int(ch == '\'')
	if n == 0 do return
	// Each `'` grows to `&#39;`: move the word up from its end.
	src := len(c.out)
	dst := src + n * 4
	resize(&c.out, dst)
	for src > start {
		src -= 1
		if c.out[src] == '\'' {
			dst -= 5
			copy(c.out[dst:], "&#39;")
		} else {
			dst -= 1
			c.out[dst] = c.out[src]
		}
	}
}

html_code_button :: proc(c: ^Context, download, disabled: bool) {
	out_str(c, "<button type=\"button\" data-code-action=\"")
	out_str(c, download ? "download" : "copy")
	out_str(c, "\" aria-label=\"")
	out_str(c, download ? "Download" : "Copy")
	out_str(c, " code\"")
	if disabled do out_str(c, " disabled=\"\"")
	out_str(c, download ? ">Download</button>" : ">Copy</button>")
}

// A formatted code block: a header with the language and buttons, a gutter of line numbers,
// and the code in line groups. Plugins can replace the block or its code.
html_code_block_formatted :: proc(c: ^Context, r: u32) {
	cr(c)
	rec := c.recs[r]
	format := c.config.format
	start := len(c.out)
	open := r == c.incomplete_code_rec
	live := open && .Active in format
	if excludes(c.config.html, "pre") || excludes(c.config.html, "code") {
		// A filter for these tags sees the plain block.
		out_str(c, "<pre data-markdown=\"pre\"")
		if open do out_str(c, " data-markdown-incomplete")
		out_byte(c, '>')
		html_code_tag(c, rec)
		code_lines(c, &c.out, r, true)
		out_str(c, "</code></pre>\n")
		return
	}
	out_str(c, CODE_BLOCK_OPEN)
	attributes := len(c.out)
	out_str(c, " data-language=\"")
	html_language(c, rec)
	at := len(c.out)
	out_str(c, "\" data-meta=\"")
	meta := len(c.out)
	info_meta(c, &c.out, rec, true)
	if len(c.out) == meta do resize(&c.out, at)
	if live do out_str(c, "\" data-incomplete=\"true")
	out_str(c, "\"><div data-markdown=\"code-header\"><span>")
	html_language(c, rec)
	out_str(c, "</span><span>")
	if .Copy in format do html_code_button(c, false, live)
	if .Download in format do html_code_button(c, true, live)
	out_str(c, "</span></div>")
	if has_plugins(c.config.html) {
		if html_custom_block(c, r, start, attributes, live) do return
	}
	out_str(c, "<pre dir=\"ltr\">")
	// An empty block shows line 1.
	if .Numbers in format do append_line_numbers(&c.out, max(code_line_count(c, r), 1))
	html_code_tag(c, rec)
	if !html_highlighted_code(c, r, live) do html_code_groups(c, r)
	out_str(c, "</code></pre></div>")
	append(&c.opaque, [2]int{start, len(c.out)})
	out_byte(c, '\n')
}

CODE_BLOCK_OPEN :: "<div data-markdown=\"code-block\""

// The `<code>` tag of a formatted block, with its language class.
html_code_tag :: proc(c: ^Context, rec: Record) {
	out_str(c, "<code data-markdown=\"code\"")
	html_language_class(c, rec)
	out_byte(c, '>')
}

html_language_class :: proc(c: ^Context, rec: Record) {
	at := len(c.out)
	out_str(c, " class=\"language-")
	word := len(c.out)
	info_word(c, &c.out, rec, true)
	if len(c.out) == word {
		resize(&c.out, at)
	} else {
		out_byte(c, '"')
	}
}

// The gutter: numbers in the same 64-line groups as the code. A line feed ends each number
// but the last.
append_line_numbers :: proc(dst: ^[dynamic]u8, count: u32) {
	append(dst, "<span data-markdown=\"line-numbers\" aria-hidden=\"true\">")
	for line in 1 ..= count {
		if line & 63 == 1 do append(dst, LINE_GROUP)
		append_number(dst, line)
		if line < count do append(dst, '\n')
		if line & 63 == 0 || line == count do append(dst, "</span>")
	}
	append(dst, "</span>")
}

// Raw HTML.

html_raw_block :: proc(c: ^Context, r: u32) {
	if c.config.allowed != nil {
		html_allow_block(c, r)
		return
	}
	// Skipped raw HTML leaves no line breaks behind.
	if c.config.skip_html do return
	cr(c)
	for line in rec_lines(c, r) {
		out_spaces(c, line.pad)
		html_filtered(c, line.beg, line.end, true)
		out_byte(c, '\n')
	}
}

// Raw HTML passes through, except that GFM escapes a handful of tag names. `line` says that the
// range is a whole raw line, whose end also ends a tag name.
html_filtered :: proc(c: ^Context, beg, end: u32, line: bool) {
	if c.config.skip_html do return
	s := c.text[:]
	for p := beg; p < end; {
		q := find_byte(s, p, end, '<')
		append_literal(&c.out, s[p:q])
		if q >= end do break
		tag := q + 1
		if tag < end && s[tag] == '/' do tag += 1
		n := scan_tag_name(c, tag, end)
		out_byte(c, '<')
		if n != 0 && word_lookup(FILTER_TAGS[:], s, tag, n) {
			// The name must end the tag: space, `>`, or `/>`.
			after := tag + n
			ends := line
			if after < end {
				ch := s[after]
				ends = is_white_byte(ch) || ch == '>' || (ch == '/' && after + 1 < end && s[after + 1] == '>')
			}
			if ends {
				pop(&c.out)
				out_str(c, "&lt;")
			}
		}
		p = q + 1
	}
}

// Close the open allowed elements whose key, the render depth plus 256 when inline, is above
// `keep`, innermost first. A block element's closer ends a line.
html_allow_close :: proc(c: ^Context, keep: int) {
	for c.allow_top > 0 {
		open := c.allow_stack[c.allow_top - 1]
		if open.depth + (open.inline ? 256 : 0) <= keep do break
		c.allow_top -= 1
		html_allow_closer(c, open.entry)
		if !open.inline do out_byte(c, '\n')
	}
}

html_allow_closer :: proc(c: ^Context, element: int) {
	out_str(c, "</")
	out_str(c, c.config.allowed.elements[element].name)
	out_byte(c, '>')
}

// Write a complete raw HTML construct if it is a tag on the allowed list, with only its
// allowed attributes. Returns where to go on.
html_allow_tag :: proc(c: ^Context, p, q, end: u32, inline: bool) -> u32 {
	res := allow_scan(c, p, q, end, inline)
	switch res.action {
	case .Skip:
	case .Close:
		for c.allow_top > res.keep {
			c.allow_top -= 1
			html_allow_closer(c, c.allow_stack[c.allow_top].entry)
		}
	case .Open, .Void, .Empty:
		out_byte(c, '<')
		out_str(c, c.config.allowed.elements[res.element].name)
		for attribute in c.allow_attrs {
			at := len(c.out)
			out_byte(c, ' ')
			out_str(c, attribute.rule.name)
			if !attribute.has_value do continue
			out_str(c, "=\"")
			value := len(c.out)
			append_clean(&c.out, c.text[:], attribute.beg, attribute.end, {.Entities})
			// Formatted output checks URLs as `default_url_transform` does.
			if allow_value(c.out[value:], attribute.rule, formatted(c)) {
				out_byte(c, '"')
			} else {
				resize(&c.out, at)
			}
		}
		out_str(c, res.action == .Void ? " />" : ">")
		if res.action == .Empty do html_allow_closer(c, res.element)
		if res.action == .Open do allow_push(c, res.element, inline)
	}
	return res.next
}

// The parts of an HTML block under an allowed list.
Allow_Part :: enum {
	Text, // shows only inside an allowed element
	Tag, // a complete construct with a tag name
	Other, // a construct that is always dropped
}

// The next part of the content of an HTML block at `p`, and its end. Positions are absolute.
allow_part :: proc(c: ^Context, p, end: u32) -> (part: Allow_Part, next: u32) {
	s := c.text[:]
	if s[p] != '<' do return .Text, find_byte(s, p, end, '<')
	next = scan_html_any(c, p, end)
	// A `<` that starts no construct is text.
	if next == 0 do return .Text, p + 1
	return is_alpha(s[p + (s[p + 1] == '/' ? 2 : 1)]) ? .Tag : .Other, next
}

// An HTML block through the allowed list: allowed tags pass, text shows only inside an allowed
// element, and anything else is dropped. A block that writes nothing leaves no line break.
html_allow_block :: proc(c: ^Context, r: u32) {
	start := len(c.out)
	cr(c)
	mark := len(c.out)
	end := block_content(c, r) + c.content_base
	c.html_no_close = 0
	for p := c.content_base; p < end; {
		part, next := allow_part(c, p, end)
		switch part {
		case .Text:
			if c.allow_top != 0 {
				if c.text[p] == '<' {
					out_str(c, "&lt;")
				} else {
					append_clean(&c.out, c.text[:], p, next, {.Entities})
				}
			}
		case .Tag:
			next = html_allow_tag(c, p, next, end, false)
		case .Other:
		}
		p = next
	}
	if len(c.out) == mark {
		resize(&c.out, start)
	} else {
		out_byte(c, '\n')
	}
}

// Tables.

// A row of a table: skip an optional leading pipe, then read a cell at a time.
row_start :: proc(c: ^Context, line: Line) -> u32 {
	if line.beg < line.end && c.text[line.beg] == '|' do return skip_space(c.text[:], line.beg + 1, line.end)
	return line.beg
}

// Read the cell at `p` into the context and leave the position of the next one there.
cell_range :: proc(c: ^Context, p, end: u32) -> bool {
	c.cell_next = end
	c.cell_unescape_pipe = false
	if p >= end do return false
	c.cell_beg = p
	c.cell_end = cell_end(c, p, end, &c.cell_unescape_pipe)
	if c.cell_end < end {
		c.cell_next = skip_space(c.text[:], c.cell_end + 1, end)
		return true
	}
	return c.cell_end > p
}

// Make the current cell the inline content. It aliases the trimmed input; only a cell with an
// escaped pipe is rebuilt.
cell_content :: proc(c: ^Context) {
	c.single_line_content = true
	beg := skip_space(c.text[:], c.cell_beg, c.cell_end)
	end := trim_space_back(c.text[:], c.cell_end, beg)
	c.content_input_end = end
	c.content_base = beg
	c.content_len = end - beg
	if !c.cell_unescape_pipe do return
	resize(&c.text, max(len(c.text), int(c.scratch_base + end - beg + SLACK)))
	at := c.scratch_base
	for p := beg; p < end; p += 1 {
		if c.text[p] == '\\' && p + 1 < end && c.text[p + 1] == '|' do p += 1
		c.text[at] = c.text[p]
		at += 1
	}
	for &b in c.text[at:][:SLACK] do b = 0
	c.content_base = c.scratch_base
	c.content_len = at - c.scratch_base
}

table_align :: proc(c: ^Context, rec: Record, column: u32) -> Alignment {
	return Alignment(c.pool[rec.pool + column])
}

html_table :: proc(c: ^Context, r: u32) {
	cr(c)
	out_tag(c, "table")
	out_byte(c, '\n')
	out_tag(c, "thead")
	out_byte(c, '\n')
	html_table_row(c, r, 0, true)
	out_str(c, "</thead>\n")
	if c.recs[r].n_lines > 1 {
		out_tag(c, "tbody")
		out_byte(c, '\n')
		for row in 1 ..< c.recs[r].n_lines do html_table_row(c, r, row, false)
		out_str(c, "</tbody>\n")
	}
	out_str(c, "</table>\n")
}

html_table_row :: proc(c: ^Context, r, row: u32, head: bool) {
	rec := c.recs[r]
	line := c.lines[rec.line0 + row]
	p := row_start(c, line)
	out_tag(c, "tr")
	out_byte(c, '\n')
	for column in 0 ..< rec.data {
		out_tag(c, head ? "th" : "td")
		if align := table_align(c, rec, column); align != .None {
			pop(&c.out)
			out_str(c, formatted(c) ? " style=\"text-align:" : " align=\"")
			out_str(c, align == .Left ? "left\">" : align == .Center ? "center\">" : "right\">")
		}
		has := cell_range(c, p, line.end)
		p = c.cell_next
		if has {
			cell_content(c)
			inline_scan(c)
			html_walk_inlines(c)
		}
		out_str(c, head ? "</th>\n" : "</td>\n")
	}
	out_str(c, "</tr>\n")
}

// Inlines.

html_inline :: proc(c: ^Context, r: u32) {
	block_content(c, r)
	rec := &c.recs[r]
	if .Plain_Inline in rec.flags {
		append(&c.out, ..content_slice(c, 0, c.content_len))
		return
	}
	c.single_line_content = rec.n_lines == 1 && .Joined_Lines not_in rec.flags
	inline_scan(c)
	html_walk_inlines(c)
}

html_walk_inlines :: proc(c: ^Context) {
	p: u32
	for i in 0 ..< len(c.marks) {
		m := c.marks[i]
		if m.beg < p do continue
		html_gap(c, p, gap_end(c, m, p))
		html_mark(c, i)
		p = m.end
		if p >= c.content_len do break
	}
	html_gap(c, p, c.content_len)
	// Allowed HTML elements of inline content close with their leaf.
	html_allow_close(c, 255)
}

// The end of the text before a mark. Spaces before a line break are not text, but a backslash
// hard break starts at its backslash and keeps them.
gap_end :: proc(c: ^Context, m: Mark, p: u32) -> u32 {
	if (m.type == .Soft_Break || m.type == .Hard_Break) && m.beg > p && content_byte(c, m.beg) == '\n' {
		return max(p, trim_space_back(c.text[:], c.content_base + m.beg, c.content_base) - c.content_base)
	}
	return m.beg
}

// Text between marks. Inline analysis knows when none of it needs escaping.
html_gap :: proc(c: ^Context, beg, end: u32) {
	if beg >= end do return
	if c.literal_needs_escape {
		append_escaped(&c.out, content_slice(c, beg, end))
	} else {
		append(&c.out, ..content_slice(c, beg, end))
	}
}

html_text :: proc(c: ^Context, beg, end: u32) {
	if beg < end do append_escaped(&c.out, content_slice(c, beg, end))
}

// The content of a code span: strip one leading and trailing space together, unless all of it
// is spaces or line breaks.
code_span_range :: proc(c: ^Context, start, stop: u32) -> (beg, end: u32) {
	beg, end = start, stop
	if end - beg < 2 do return
	text := content_slice(c, beg, end)
	first, last := text[0], text[len(text) - 1]
	if (first != ' ' && first != '\n') || (last != ' ' && last != '\n') do return
	for ch in text {
		if ch != ' ' && ch != '\n' do return beg + 1, end - 1
	}
	return
}

// Append code with spaces for its line endings.
append_code_span :: proc(c: ^Context, dst: ^[dynamic]u8, start, end: u32, escape: bool) {
	for beg := start; true; {
		q := c.single_line_content ? end : find_byte(c.text[:], c.content_base + beg, c.content_base + end, '\n') - c.content_base
		append_text(dst, content_slice(c, beg, q), escape)
		if q >= end do return
		append(dst, ' ')
		beg = q + 1
	}
}

html_mark :: proc(c: ^Context, index: int) {
	m := c.marks[index]
	switch m.type {
	case .Bracket, .None, .Directive:
		html_text(c, m.beg, m.end)
	case .Escape:
		// An escaped character without its backslash.
		html_text(c, m.beg + 1, m.end)
	case .Code, .Math:
		beg := u32(m.data)
		end := m.end + m.beg - beg
		if m.type == .Math && c.plain == 0 && math_inline(c, beg, end, m.ch == 2) do return
		beg, end = code_span_range(c, beg, end)
		if c.plain == 0 do out_tag(c, "code")
		append_code_span(c, &c.out, beg, end, true)
		if c.plain == 0 do out_str(c, "</code>")
	case .Entity:
		buf: [8]u8
		append_escaped(&c.out, entity_text(buf[:], m.data))
	case .Raw_Html:
		base := c.content_base
		if c.plain != 0 || c.config.escape_html {
			html_text(c, m.beg, m.end)
		} else if c.config.allowed != nil {
			html_allow_tag(c, base + m.beg, base + m.end, base + m.end, true)
		} else {
			html_filtered(c, base + m.beg, base + m.end, false)
		}
	case .Soft_Break:
		out_byte(c, c.plain != 0 ? ' ' : '\n')
	case .Hard_Break:
		if c.plain != 0 {
			out_byte(c, ' ')
		} else {
			out_str(c, formatted(c) ? "<br data-markdown=\"br\">\n" : "<br />\n")
		}
	case .Link_Open:
		// An image's label becomes plain alt text.
		image := .Image in c.marks[m.data].flags
		if c.plain == 0 {
			link_parts(c, c.marks[m.data])
			html_link_open(c, image)
		}
		if image do c.plain += 1
	case .Link_Close:
		image := .Image in m.flags
		if image do c.plain -= 1
		if c.plain == 0 {
			link_parts(c, m)
			html_link_close(c, image)
		}
	case .Autolink, .Ext_Link:
		kind, flags := autolink_parts(c, m)
		if c.plain != 0 {
			// In alt text an autolink's entities decode as in its link text.
			if m.type == .Autolink {
				html_link_text(c, c.link_url_beg, c.link_url_end, flags)
			} else {
				html_text(c, m.beg, m.end)
			}
		} else {
			html_autolink(c, kind, flags)
		}
	case .Footnote:
		if n, k := footnote_ref(c, m); n != 0 && c.plain == 0 do html_footnote_ref(c, n, k)
	case .Emph:
		if m.close_tail != 0 && c.plain == 0 {
			for tag := c.tags[m.close_tail - 1].next; true; tag = c.tags[tag - 1].next {
				names := [Tag_Kind]string{.None = "", .Em = "</em>", .Strong = "</strong>", .Del = "</del>"}
				out_str(c, names[c.tags[tag - 1].kind])
				if tag == m.close_tail do break
			}
		}
		// A run repeats one byte, so any `rem` of its bytes are the leftover text.
		html_text(c, m.beg, m.beg + m.rem)
		if c.plain != 0 do return
		for tag := m.open_head; tag != 0; tag = c.tags[tag - 1].next {
			names := [Tag_Kind]string{.None = "", .Em = "em", .Strong = "strong", .Del = "del"}
			out_tag(c, names[c.tags[tag - 1].kind])
		}
	}
}

// Number a footnote on its first use, and count every use.
footnote_ref :: proc(c: ^Context, m: Mark) -> (n, k: u32) {
	def := &c.recs[m.data]
	if def.data == 0 && int(c.fn_used) < len(c.fn_order) {
		c.fn_order[c.fn_used] = u32(m.data)
		c.fn_used += 1
		def.data = c.fn_used
	}
	if def.data == 0 do return 0, 0
	def.aux += 1
	return def.data, def.aux
}

html_footnote_ref :: proc(c: ^Context, n, k: u32) {
	if formatted(c) {
		out_str(c, "<sup data-markdown=\"sup\" class=\"footnote-ref\"><a data-markdown=\"a\"")
	} else {
		out_str(c, "<sup class=\"footnote-ref\"><a")
	}
	out_footnote_href(c, "fn-", n, 1)
	out_str(c, " id=\"")
	out_id_prefix(c)
	out_str(c, "fnref-")
	out_ref_id(c, n, k)
	out_str(c, "\" data-footnote-ref>")
	out_num(c, n)
	out_str(c, "</a></sup>")
}

// Links.

// Resolve the URL and title ranges of a link: content offsets, or offsets into the definition
// pool.
link_parts :: proc(c: ^Context, close: Mark) {
	c.link_pending = .Pending in close.flags
	c.link_in_content = close.def == 0
	if close.def != 0 {
		def := &c.recs[close.def]
		c.link_url_beg = def.pool + def.label_len
		c.link_url_end = c.link_url_beg + def.data
		c.link_title_beg = c.link_url_end
		c.link_title_end = c.link_title_beg + def.aux
	} else {
		c.link_url_beg = close.url_beg
		c.link_url_end = close.url_end
		c.link_title_beg = close.title_beg
		c.link_title_end = close.title_end
	}
}

// The bytes the current link's ranges refer to.
link_source :: proc(c: ^Context) -> []u8 {
	return c.link_in_content ? c.text[c.content_base:][:c.content_len] : c.pool[:]
}

// Whether the current link has no destination yet. Completion's placeholder is known by its
// input position, counted back from the end of the content, so a source that writes the same
// URL keeps it.
link_is_pending :: proc(c: ^Context) -> bool {
	return(
		c.link_pending ||
		(c.has_placeholder &&
				c.link_in_content &&
				c.complete_placeholder == c.content_input_end + c.link_url_beg - c.content_len) \
	)
}

Autolink_Kind :: enum {
	Verbatim,
	Http, // `http://` goes before the URL
	Mailto, // `mailto:` goes before the URL
}

// Resolve the URL range of an autolink. Its angle brackets are not part of it. Autolinks decode
// entities, extended ones do not.
autolink_parts :: proc(c: ^Context, m: Mark) -> (kind: Autolink_Kind, flags: Clean_Flags) {
	c.link_in_content = true
	c.link_url_beg = m.beg
	c.link_url_end = m.end
	if m.type == .Autolink {
		c.link_url_beg += 1
		c.link_url_end -= 1
		return m.data == 1 ? .Mailto : .Verbatim, {.Entities}
	}
	return Autolink_Kind(m.data), {}
}

html_link_text :: proc(c: ^Context, beg, end: u32, flags: Clean_Flags) {
	append_clean(&c.out, link_source(c), beg, end, flags)
}

html_url :: proc(c: ^Context, kind: Autolink_Kind, flags: Clean_Flags) {
	if kind == .Http do out_str(c, "http://")
	if kind == .Mailto do out_str(c, "mailto:")
	append_href(&c.out, link_source(c), c.link_url_beg, c.link_url_end, flags, formatted(c))
}

// Check the escaped URL that a formatted link or image has just written at `at`, through the
// URL hook when there is one. False when it must not stay.
check_url :: proc(c: ^Context, at: int, kind: Url_Kind) -> bool {
	if has_url_hook(c) do return hook_url(c, at, kind, false)
	return url_rules(c.out[at:])
}

// Write ` href="..."` for formatted output, or nothing when the URL fails the rules.
html_href :: proc(c: ^Context, kind: Autolink_Kind, flags: Clean_Flags) {
	at := len(c.out)
	out_str(c, " href=\"")
	url := len(c.out)
	html_url(c, kind, flags)
	if check_url(c, url, .Href) {
		out_byte(c, '"')
	} else {
		resize(&c.out, at)
	}
}

// Write ` title="..."` with the quote that closes the attribute before it, without its own.
html_title :: proc(c: ^Context) {
	if c.link_title_end == c.link_title_beg do return
	out_str(c, "\" title=\"")
	html_link_text(c, c.link_title_beg, c.link_title_end, {.Entities, .Backslashes})
}

html_link_open :: proc(c: ^Context, image: bool) {
	if image {
		c.img_drop = len(c.out)
		out_str(c, formatted(c) ? "<img data-markdown=\"img\" src=\"" : "<img src=\"")
		url := len(c.out)
		html_url(c, .Verbatim, {.Entities, .Backslashes})
		// A formatted image whose URL fails the rules is dropped when it closes.
		if !formatted(c) || check_url(c, url, .Src) do c.img_drop = -1
		out_str(c, "\" alt=\"")
		return
	}
	if link_is_pending(c) {
		// No destination yet: an inert anchor around the label.
		out_str(c, formatted(c) ? "<a data-markdown=\"incomplete-link\">" : "<a data-markdown-incomplete>")
		return
	}
	if formatted(c) {
		out_str(c, "<a data-markdown=\"a\"")
		html_href(c, .Verbatim, {.Entities, .Backslashes})
		if c.link_title_end != c.link_title_beg {
			out_str(c, " title=\"")
			html_link_text(c, c.link_title_beg, c.link_title_end, {.Entities, .Backslashes})
			out_byte(c, '"')
		}
		out_byte(c, '>')
		return
	}
	out_str(c, "<a href=\"")
	html_url(c, .Verbatim, {.Entities, .Backslashes})
	html_title(c)
	out_str(c, "\">")
}

html_link_close :: proc(c: ^Context, image: bool) {
	if !image {
		out_str(c, "</a>")
		return
	}
	html_title(c)
	if formatted(c) {
		out_str(c, "\" loading=\"lazy\">")
		if c.img_drop >= 0 do resize(&c.out, c.img_drop)
	} else {
		out_str(c, "\" />")
	}
}

html_autolink :: proc(c: ^Context, kind: Autolink_Kind, flags: Clean_Flags) {
	if formatted(c) {
		out_str(c, "<a data-markdown=\"a\"")
		html_href(c, kind, flags)
		out_byte(c, '>')
	} else {
		out_str(c, "<a href=\"")
		html_url(c, kind, flags)
		out_str(c, "\">")
	}
	html_link_text(c, c.link_url_beg, c.link_url_end, flags)
	out_str(c, "</a>")
}
