// Ported from pierre/packages/words/src/{render,html}.wat (Apache-2.0)
package words

import "core:strings"
import "hc:base"

// Builds the tree from the records and marks that the HTML writer also walks.

Tree_Options :: struct {
	using options:  Options, // raw HTML is dropped unless `allowed` or `escape_html` is set
	active:         bool, // the stream is active, so a directive at its end can still grow
	// Extras for hovers and other Markdown of the editor and its extensions; see
	// markdown_string.odin.
	breaks:         bool, // a line feed in a paragraph starts a new line
	icons:          bool, // `$(name)` and `$(name~modifier)` outside code; `\$(` escapes one
	alerts:         bool, // GitHub's `> [!NOTE]`
	image_sizes:    bool, // `![alt](url|width=100,height=50)`
	trust:          base.Markdown_Trust, // the command links that get the `Trusted` flag
	// The lowercase URL schemes to accept; nil for http, https, ftp, mailto, tel and xmpp.
	// Command links always pass, with the `Command` flag.
	link_schemes:   []string,
	image_schemes:  []string,
	// Block relative URLs that no `base_uri` resolves, except links to `#fragment`, and links
	// that contain `javascript:`. Keep only checkboxes of the raw `input` elements.
	editor_rules:   bool,
	// Show raw HTML tags that `allowed` does not keep as text.
	tags_as_text:   bool,
	// Resolves relative URLs. Without it they stay as they are.
	base_uri:       Maybe(base.Uri),
	// Replaces resolved URLs, by href. Of links only without `base_uri`. Borrowed.
	uris:           map[string]base.Uri,
	// Decides about images; nil accepts all that pass the scheme list.
	image_filter:   Image_Filter,
	// Changes a URL before it is checked and resolved, or blocks it.
	url_hook:       Url_Hook,
	// Names of the `:name[label]{attributes}` directives to report as islands.
	inline_islands: []string,
}

@(private)
Open_Node :: struct {
	id:      Node_Id,
	element: bool, // also in `Context.allow_stack`
}

@(private)
Tree_Builder :: struct {
	c:          ^Context,
	t:          ^Tree,
	options:    ^Tree_Options,
	offset:     int, // where the parsed text starts in the whole input
	open:       [dynamic]Open_Node, // the document, then the open containers, elements and inlines
	text:       [dynamic]u8, // text that is not in a node yet
	literal:    [dynamic]int, // offsets in `text` of `$` that start no icon
	scratch:    [dynamic]u8,
	image:      Node_Id, // the open image, whose label becomes its text
	// Paragraphs that start with an escaped bracket, so not with an alert marker.
	no_alert:   [dynamic]Node_Id,
	// The last block before the safe append boundary, when there is a boundary.
	completed:  Node_Id,
	boundary:   bool,
}

// Parse `input` into `t`, which must be initialized; its old content goes away.
tree_parse :: proc(c: ^Context, t: ^Tree, input: string, options: ^Tree_Options) -> Error {
	config := tree_config(options) or_return
	context_parse(c, input, config) or_return
	tree_clear(t)
	tree_build(c, t, options, 0)
	return .None
}

@(private)
tree_config :: proc(options: ^Tree_Options) -> (config: Config, err: Error) {
	for name in options.inline_islands do if !is_inline_island_name(name) do return {}, .Invalid_Island_Name
	config = config_from_options(options.options)
	config.skip_html = true
	config.inline_islands = options.inline_islands
	if options.active do config.format = {.Active}
	return
}

// Add the parsed document to the root of `t`. Returns the last completed block, and whether
// there is a safe append boundary, whose place in the input is then in `c.boundary_in`.
@(private)
tree_build :: proc(c: ^Context, t: ^Tree, options: ^Tree_Options, offset: int) -> (completed: Node_Id, boundary: bool) {
	b := Tree_Builder {
		c       = c,
		t       = t,
		options = options,
		offset  = offset - INPUT,
	}
	b.open.allocator = context.temp_allocator
	b.text.allocator = context.temp_allocator
	b.literal.allocator = context.temp_allocator
	b.scratch.allocator = context.temp_allocator
	b.no_alert.allocator = context.temp_allocator
	append(&b.open, Open_Node{t.root, false})
	render_reset(c)
	for r in 1 ..= c.rec_end {
		if r == c.boundary_rec do b.completed, b.boundary = t.nodes[t.root].last, c.boundary_in != 0
		if r == c.rec_end do break
		if c.recs[r].type == .None && .Boundary in c.recs[r].flags && c.allow_top == 0 {
			b.completed, b.boundary = t.nodes[t.root].last, true
		}
		build_block(&b, r)
	}
	close_to(&b, 1)
	if c.config.allowed != nil do c.boundary_in = c.allow_safe
	build_footnotes(&b)
	if options.alerts do mark_alerts(t, b.no_alert[:])
	return b.completed, b.boundary
}

@(private = "file")
top :: proc(b: ^Tree_Builder) -> Node_Id {
	return b.open[len(b.open) - 1].id
}

// Add a node under the innermost open one.
@(private = "file")
add :: proc(b: ^Tree_Builder, node: Node) -> Node_Id {
	flush_text(b)
	return tree_add(b.t, top(b), node)
}

@(private = "file")
open_node :: proc(b: ^Tree_Builder, node: Node, element := false) -> Node_Id {
	id := add(b, node)
	append(&b.open, Open_Node{id, element})
	return id
}

// Close the innermost nodes until `count` are open. The raw HTML elements among them close in
// the parser too, so a closing tag that comes later is dropped.
@(private = "file")
close_to :: proc(b: ^Tree_Builder, count: int) {
	flush_text(b)
	for len(b.open) > count do if pop(&b.open).element do b.c.allow_top -= 1
}

@(private = "file")
own :: proc(b: ^Tree_Builder, bytes: []u8) -> string {
	return len(bytes) == 0 ? "" : strings.clone(string(bytes), b.t.allocator)
}

// Blocks.

@(private = "file")
build_block :: proc(b: ^Tree_Builder, r: u32) {
	c := b.c
	if !enter_record(c, r) do return
	rec := c.recs[r]
	if .Closer in rec.flags {
		// Past the raw HTML elements that were opened in the container.
		at := len(b.open) - 1
		for at > 1 && b.open[at].element do at -= 1
		id := b.open[at].id
		close_to(b, at)
		// The container covers its children.
		n := &b.t.nodes[id]
		if n.last != 0 do n.source[1] = max(n.source[1], b.t.nodes[n.last].source[1])
		return
	}
	if .Opener in rec.flags {
		node: Node
		tight := .Loose not_in rec.flags
		#partial switch rec.type {
		case .Quote:
			node.kind = .Quote
		case .Ul:
			node.kind = .Bullet_List
			if tight do node.flags = {.Tight}
		case .Ol:
			node.kind = .Ordered_List
			node.number = rec.data
			if tight do node.flags = {.Tight}
		case .Li:
			node.kind = .List_Item
			if .Task in rec.flags do node.flags += {.Task}
			if .Task_Done in rec.flags do node.flags += {.Task_Done}
		}
		node.source = next_source(b, r)
		open_node(b, node)
		return
	}
	build_leaf(b, r)
}

@(private = "file")
leaf_source :: proc(b: ^Tree_Builder, r: u32) -> (source: [2]int) {
	lines := rec_lines(b.c, r)
	if len(lines) == 0 do return
	return source_range(b, lines[0].beg, lines[len(lines) - 1].end)
}

// Completion can write past the end of the input, where no block has a source.
@(private = "file")
source_range :: proc(b: ^Tree_Builder, beg, end: u32) -> [2]int {
	return {int(min(beg, b.c.input_end)) + b.offset, int(min(end, b.c.input_end)) + b.offset}
}

// Where a container starts: at its first leaf with lines, or nowhere when it is empty.
@(private = "file")
next_source :: proc(b: ^Tree_Builder, r: u32) -> [2]int {
	depth := 0
	for i in r ..< b.c.rec_end {
		rec := &b.c.recs[i]
		if .Closer in rec.flags {
			depth -= 1
			if depth == 0 do break
		} else if .Opener in rec.flags {
			depth += 1
		} else if rec.n_lines != 0 {
			start := leaf_source(b, i)[0]
			return {start, start}
		}
	}
	return {}
}

@(private = "file")
build_leaf :: proc(b: ^Tree_Builder, r: u32) {
	c := b.c
	rec := c.recs[r]
	node := Node {
		source = leaf_source(b, r),
	}
	open := r == c.incomplete_code_rec
	#partial switch rec.type {
	case .Hr:
		node.kind = .Rule
		add(b, node)
	case .Heading:
		node.kind = .Heading
		node.number = rec.data
		open_node(b, node)
		build_content(b, r)
		close_to(b, len(b.open) - 1)
	case .P:
		node.kind = .Paragraph
		if tight_paragraph(c) do node.flags = {.Tight}
		open_node(b, node)
		build_content(b, r)
		close_to(b, len(b.open) - 1)
	case .Code:
		if open do node.flags = {.Incomplete}
		if c.config.math && !c.config.math_as_code {
			if tex, ok := math_block_source(c, r); ok {
				node.kind = .Math_Block
				node.text = own(b, transmute([]u8)tex)
				add(b, node)
				return
			}
		}
		node.kind = .Code_Block
		clear(&b.scratch)
		code_lines(c, &b.scratch, r, false)
		node.text = own(b, b.scratch[:])
		node.count = u32(strings.count(node.text, "\n"))
		clear(&b.scratch)
		info_word(c, &b.scratch, rec, false)
		node.language = own(b, b.scratch[:])
		clear(&b.scratch)
		info_meta(c, &b.scratch, rec, false)
		node.meta = own(b, b.scratch[:])
		add(b, node)
	case .Html:
		if c.config.escape_html {
			node.kind = .Paragraph
			if tight_paragraph(c) do node.flags = {.Tight}
			open_node(b, node)
			block_content(c, r)
			literal_text(b, 0, c.content_len)
			close_to(b, len(b.open) - 1)
		} else if c.config.allowed != nil {
			build_html_block(b, r, node.source)
		}
	case .Table:
		build_table(b, r, node)
	}
}

// Definitions appear at the end in the order they were first referenced.
@(private = "file")
build_footnotes :: proc(b: ^Tree_Builder) {
	c := b.c
	if c.fn_used == 0 do return
	open_node(b, {kind = .Footnotes})
	for i: u32 = 0; i < c.fn_used; i += 1 {
		def := c.fn_order[i]
		note := open_node(b, {kind = .Footnote, number = i + 1, source = next_source(b, def)})
		level := len(b.open)
		depth := 1
		for r := def + 1; r < c.rec_end; r += 1 {
			rec := &c.recs[r]
			if rec.type == .Footnote {
				depth += .Closer in rec.flags ? -1 : 1
				if depth == 0 do break
			} else if depth == 1 do build_block(b, r)
		}
		close_to(b, level)
		close_to(b, level - 1)
		// References inside later definitions count too, up to here.
		b.t.nodes[note].count = c.recs[def].aux
	}
	close_to(b, 1)
}

@(private = "file")
build_table :: proc(b: ^Tree_Builder, r: u32, table: Node) {
	c := b.c
	rec := c.recs[r]
	node := table
	node.kind = .Table
	node.count = rec.data
	open_node(b, node)
	for i in 0 ..< rec.n_lines {
		line := c.lines[rec.line0 + i]
		flags: Node_Flags = i == 0 ? {.Header} : {}
		source := source_range(b, line.beg, line.end)
		open_node(b, {kind = .Table_Row, flags = flags, source = source})
		p := row_start(c, line)
		for column in 0 ..< rec.data {
			has := cell_range(c, p, line.end)
			p = c.cell_next
			source = has ? source_range(b, c.cell_beg, c.cell_end) : {}
			open_node(b, {kind = .Table_Cell, flags = flags, align = table_align(c, rec, column), source = source})
			if has {
				cell_content(c)
				inline_scan(c)
				build_inlines(b)
			}
			close_to(b, len(b.open) - 1)
		}
		close_to(b, len(b.open) - 1)
	}
	close_to(b, len(b.open) - 1)
}

// Raw HTML.

@(private = "file")
build_html_block :: proc(b: ^Tree_Builder, r: u32, source: [2]int) {
	c := b.c
	end := block_content(c, r) + c.content_base
	c.html_no_close = 0
	for p := c.content_base; p < end; {
		part, next := allow_part(c, p, end)
		switch part {
		case .Text:
			if c.allow_top != 0 || b.options.tags_as_text {
				if c.text[p] == '<' {
					append(&b.text, '<')
				} else {
					append_clean(&b.text, c.text[:], p, next, {.Entities}, false)
				}
			}
		case .Tag:
			// Line breaks and indentation between tags are layout, not text.
			if strings.trim_space(string(b.text[:])) == "" && strings.index_byte(string(b.text[:]), '\n') >= 0 do clear(&b.text)
			next = build_tag(b, p, next, end, false, source)
		case .Other:
		}
		p = next
	}
	if strings.trim_space(string(b.text[:])) == "" do clear(&b.text)
	flush_text(b)
}

@(private = "file")
is_media_attribute :: proc(name: string) -> bool {
	return name == "src" || name == "poster" || name == "background"
}

// Add or close the element of a complete raw HTML construct when its tag is on the allowed
// list. Returns where to go on.
@(private = "file")
build_tag :: proc(b: ^Tree_Builder, p, q, end: u32, inline: bool, source: [2]int) -> u32 {
	c := b.c
	res := allow_scan(c, p, q, end, inline)
	switch res.action {
	case .Skip:
		// Comments, declarations and the like have no name and never show.
		if !b.options.tags_as_text || !(is_alpha(c.text[p + 1]) || c.text[p + 1] == '/') do return res.next
		append_literal(&b.text, c.text[p:q])
		return q
	case .Close:
		at := len(b.open)
		for left := c.allow_top - res.keep; left > 0; {
			at -= 1
			if b.open[at].element do left -= 1
		}
		if inline do close_image(b)
		close_to(b, at)
	case .Open, .Void, .Empty:
		attributes := make([dynamic]Attribute, 0, len(c.allow_attrs), b.t.allocator)
		flags: Node_Flags
		name := c.config.allowed.elements[res.element].name
		for attribute in c.allow_attrs {
			value := ""
			if attribute.has_value {
				// The rules read the escaped value, as the HTML writer does.
				clear(&b.scratch)
				append_clean(&b.scratch, c.text[:], attribute.beg, attribute.end, {.Entities})
				if !allow_value(b.scratch[:], attribute.rule, false) do continue
				clear(&b.scratch)
				append_clean(&b.scratch, c.text[:], attribute.beg, attribute.end, {.Entities}, false)
				value = string(b.scratch[:])
				if attribute.rule.url {
					url, url_flags := check_tree_url(b, value, is_media_attribute(attribute.rule.name))
					flags += url_flags
					if .Blocked in url_flags do continue
					value = url
				}
				value = own(b, transmute([]u8)value)
			}
			append(&attributes, Attribute{strings.clone(attribute.rule.name, b.t.allocator), value})
		}
		if b.options.editor_rules && name == "input" {
			checkbox := false
			for a in attributes do checkbox |= a.name == "type" && a.value == "checkbox"
			if !checkbox {
				attributes_drop(attributes[:], b.t.allocator)
				return res.next
			}
		}
		node := Node {
			kind       = .Element,
			flags      = flags,
			name       = strings.clone(name, b.t.allocator),
			attributes = attributes[:],
			source     = source,
		}
		if res.action == .Void do node.flags += {.Void}
		if res.action == .Open {
			open_node(b, node, true)
			allow_push(c, res.element, inline)
		} else {
			add(b, node)
		}
	}
	return res.next
}

// Inlines.

// Text of the content without anything to decode.
@(private = "file")
literal_text :: proc(b: ^Tree_Builder, beg, end: u32) {
	if beg < end do append_literal(&b.text, content_slice(b.c, beg, end))
}

// Move the collected text into nodes, with the icons in it.
@(private = "file")
flush_text :: proc(b: ^Tree_Builder) {
	if len(b.text) == 0 || b.image != 0 do return
	text := string(b.text[:])
	parent := top(b)
	from := 0
	literal := 0
	if b.options.icons {
		for at := 0; at < len(text); {
			next := strings.index(text[at:], "$(")
			if next < 0 do break
			at += next
			for literal < len(b.literal) && b.literal[literal] < at do literal += 1
			name, modifier, size := icon_at(text[at:])
			if size == 0 || (literal < len(b.literal) && b.literal[literal] == at) {
				at += 2
				continue
			}
			// A backslash that is text escapes an icon too, and goes away.
			escaped := at > from && text[at - 1] == '\\'
			add_text(b, parent, text[from:escaped ? at - 1 : at])
			if escaped {
				from = at
			} else {
				from = at + size
				tree_add(
					b.t,
					parent,
					{kind = .Icon, name = own(b, transmute([]u8)name), meta = own(b, transmute([]u8)modifier)},
				)
			}
			at += size
		}
	}
	add_text(b, parent, text[from:])
	clear(&b.text)
	clear(&b.literal)
}

@(private = "file")
add_text :: proc(b: ^Tree_Builder, parent: Node_Id, text: string) {
	if text == "" do return
	last := b.t.nodes[parent].last
	if last != 0 && b.t.nodes[last].kind == .Text {
		n := &b.t.nodes[last]
		joined := strings.concatenate({n.text, text}, b.t.allocator)
		string_drop(n.text, b.t.allocator)
		n.text = joined
		return
	}
	tree_add(b.t, parent, {kind = .Text, text = strings.clone(text, b.t.allocator)})
}

@(private = "file")
build_content :: proc(b: ^Tree_Builder, r: u32) {
	c := b.c
	block_content(c, r)
	rec := &c.recs[r]
	if .Plain_Inline in rec.flags {
		// Literal text: only its line feeds are syntax.
		for p: u32 = 0; p < c.content_len; {
			end := find_byte(c.text[:], c.content_base + p, c.content_base + c.content_len, '\n') - c.content_base
			literal_text(b, p, end)
			if end < c.content_len do soft_break(b)
			p = end + 1
		}
		flush_text(b)
		return
	}
	c.single_line_content = rec.n_lines == 1 && .Joined_Lines not_in rec.flags
	inline_scan(c)
	build_inlines(b)
}

@(private = "file")
soft_break :: proc(b: ^Tree_Builder) {
	add(b, {kind = b.options.breaks ? .Hard_Break : .Soft_Break})
}

@(private = "file")
build_inlines :: proc(b: ^Tree_Builder) {
	c := b.c
	base := len(b.open)
	b.image = 0
	c.plain = 0
	p: u32
	for i in 0 ..< len(c.marks) {
		m := c.marks[i]
		if m.beg < p do continue
		literal_text(b, p, gap_end(c, m, p))
		build_mark(b, i, base)
		p = m.end
		if p >= c.content_len do break
	}
	literal_text(b, p, c.content_len)
	close_image(b)
	close_to(b, base)
}

// Give an image that is still open the text so far.
@(private = "file")
close_image :: proc(b: ^Tree_Builder) {
	if b.image == 0 do return
	b.t.nodes[b.image].text = own(b, b.text[:])
	b.image = 0
	b.c.plain = 0
	clear(&b.text)
	clear(&b.literal)
}

// Close the nearest open node of `kind` in this leaf, and the nodes opened after it.
@(private = "file")
close_kind :: proc(b: ^Tree_Builder, base: int, kind: Node_Kind) {
	#reverse for open, at in b.open {
		if at < base do return
		if b.t.nodes[open.id].kind == kind {
			close_to(b, at)
			return
		}
	}
}

@(private = "file", rodata)
TAG_NODES := [Tag_Kind]Node_Kind {
	.None   = .None,
	.Em     = .Emphasis,
	.Strong = .Strong,
	.Del    = .Strikethrough,
}

@(private = "file")
build_mark :: proc(b: ^Tree_Builder, index, base: int) {
	c := b.c
	m := c.marks[index]
	plain := c.plain != 0
	switch m.type {
	case .Bracket, .None:
		literal_text(b, m.beg, m.end)
	case .Escape:
		switch content_byte(c, m.beg + 1) {
		case '$':
			append(&b.literal, len(b.text))
		case '[':
			if m.beg == 0 do append(&b.no_alert, top(b))
		}
		literal_text(b, m.beg + 1, m.end)
	case .Directive:
		if plain || m.data == 0 {
			literal_text(b, m.beg, m.end)
		} else {
			build_island(b, m)
		}
	case .Code, .Math:
		beg := u32(m.data)
		end := m.end + m.beg - beg
		if m.type == .Math && !plain && !c.config.math_as_code && end - beg < MATH_SOURCE_LIMIT {
			flags: Node_Flags = m.ch == 2 ? {.Display} : {}
			add(b, {kind = .Math, flags = flags, text = own(b, content_slice(c, beg, end))})
			return
		}
		beg, end = code_span_range(c, beg, end)
		if plain {
			append_code_span(c, &b.text, beg, end, false)
		} else {
			clear(&b.scratch)
			append_code_span(c, &b.scratch, beg, end, false)
			add(b, {kind = .Code_Span, text = own(b, b.scratch[:])})
		}
	case .Entity:
		buf: [8]u8
		append_literal(&b.text, entity_text(buf[:], m.data))
	case .Raw_Html:
		if plain || c.config.escape_html {
			literal_text(b, m.beg, m.end)
		} else if c.config.allowed != nil {
			beg, end := c.content_base + m.beg, c.content_base + m.end
			build_tag(b, beg, end, end, true, {})
		}
	case .Soft_Break:
		if plain {
			append(&b.text, ' ')
		} else {
			soft_break(b)
		}
	case .Hard_Break:
		if plain {
			append(&b.text, ' ')
		} else {
			add(b, {kind = .Hard_Break})
		}
	case .Link_Open:
		close := c.marks[m.data]
		image := .Image in close.flags
		if !plain {
			link_parts(c, close)
			node := link_node(b, image)
			if image {
				b.image = add(b, node)
			} else {
				open_node(b, node)
			}
		}
		if image do c.plain += 1
	case .Link_Close:
		if .Image not_in m.flags {
			if !plain do close_kind(b, base, .Link)
		} else if plain {
			c.plain -= 1
			if c.plain == 0 do close_image(b)
		}
	case .Autolink, .Ext_Link:
		kind, flags := autolink_parts(c, m)
		if plain {
			if m.type == .Autolink {
				append_clean(&b.text, link_source(c), c.link_url_beg, c.link_url_end, flags, false)
			} else {
				literal_text(b, m.beg, m.end)
			}
			return
		}
		clear(&b.scratch)
		append_clean(&b.scratch, link_source(c), c.link_url_beg, c.link_url_end, flags, false)
		text := own(b, b.scratch[:])
		node := Node {
			kind  = .Link,
			flags = {.Autolink},
		}
		set_url(b, &node, kind, flags)
		id := add(b, node)
		tree_add(b.t, id, {kind = .Text, text = text})
	case .Footnote:
		if n, k := footnote_ref(c, m); n != 0 && !plain do add(b, {kind = .Footnote_Ref, number = n, count = k})
	case .Emph:
		if m.close_tail != 0 && !plain {
			tag := c.tags[m.close_tail - 1].next
			for {
				close_kind(b, base, TAG_NODES[c.tags[tag - 1].kind])
				if tag == m.close_tail do break
				tag = c.tags[tag - 1].next
			}
		}
		// A run repeats one byte, so any `rem` of its bytes are the leftover text.
		literal_text(b, m.beg, m.beg + m.rem)
		if plain do return
		for tag := m.open_head; tag != 0; tag = c.tags[tag - 1].next {
			open_node(b, {kind = TAG_NODES[c.tags[tag - 1].kind]})
		}
	}
}

// Links and images.

// The node of the link that link_parts has read.
@(private = "file")
link_node :: proc(b: ^Tree_Builder, image: bool) -> (node: Node) {
	c := b.c
	node.kind = image ? .Image : .Link
	if link_is_pending(c) {
		node.flags += {.Pending}
		return
	}
	set_url(b, &node, .Verbatim, {.Entities, .Backslashes})
	clear(&b.scratch)
	append_clean(&b.scratch, link_source(c), c.link_title_beg, c.link_title_end, {.Entities, .Backslashes}, false)
	node.title = own(b, b.scratch[:])
	return
}

// Set the destination and URL of a link from its range, and the flags that tell what it is.
@(private = "file")
set_url :: proc(b: ^Tree_Builder, node: ^Node, kind: Autolink_Kind, flags: Clean_Flags) {
	c := b.c
	o := b.options
	source := link_source(c)
	clear(&b.scratch)
	append_clean(&b.scratch, source, c.link_url_beg, c.link_url_end, flags, false)
	node.destination = own(b, b.scratch[:])
	clear(&b.scratch)
	if kind == .Http do append(&b.scratch, "http://")
	if kind == .Mailto do append(&b.scratch, "mailto:")
	image := node.kind == .Image
	if image && o.image_sizes {
		path: string
		path, node.width, node.height = parse_href_and_dimensions(node.destination)
		append_href(&b.scratch, transmute([]u8)path, 0, u32(len(path)), {}, false, false)
	} else {
		append_href(&b.scratch, source, c.link_url_beg, c.link_url_end, flags, false, false)
	}
	url, url_flags := check_tree_url(b, string(b.scratch[:]), image)
	node.flags += url_flags
	if .Blocked not_in url_flags do node.url = own(b, transmute([]u8)url)
}

// Run a URL through the hook, the rules and the base URI. The result is scratch memory.
@(private = "file")
check_tree_url :: proc(b: ^Tree_Builder, source: string, image: bool) -> (url: string, flags: Node_Flags) {
	o := b.options
	url = source
	if o.url_hook.transform != nil {
		ok: bool
		url, ok = o.url_hook.transform(o.url_hook.data, url, image ? .Src : .Href, context.temp_allocator)
		if !ok do return "", {.Blocked}
	}
	if !image {
		if command, ok := command_of(url); ok {
			// Downloading is not for links in Markdown.
			if has_fold_prefix(strings.trim_prefix(command, "///"), "_workbench.downloadresource") do return "", {.Command, .Blocked}
			return url, command_trusted(o.trust, command) ? {.Command, .Trusted} : {.Command}
		}
		if o.editor_rules && strings.contains(strings.to_lower(url, context.temp_allocator), "javascript:") do return "", {.Blocked}
	}
	schemes := image ? o.image_schemes : o.link_schemes
	if !url_scheme_allowed(url, schemes == nil ? DEFAULT_URL_SCHEMES[:] : schemes) do return "", {.Blocked}
	base_uri, has_base := o.base_uri.?
	if o.editor_rules && !has_base && url != "" && !has_url_scheme(url) {
		if image || url[0] != '#' do return "", {.Blocked}
	}
	if image && o.image_filter.allowed != nil && !image_allowed(url, o) do return "", {.Blocked}
	if has_base && url != "" do url = resolve_with_base_uri(base_uri, url, context.temp_allocator)
	if image || !has_base {
		if uri, ok := o.uris[url]; ok do url = base.uri_to_string(uri, allocator = context.temp_allocator)
	}
	return
}

// `:name[label]{key="value"}`. Upstream mounts a component in its place.
@(private = "file")
build_island :: proc(b: ^Tree_Builder, m: Mark) {
	c := b.c
	pending := m.data < 0
	split := u32(abs(m.data))
	head := string(content_slice(c, m.beg, split))
	open := strings.index_byte(head, '[')
	node := Node {
		kind = .Island,
		name = strings.clone(head[1:open], b.t.allocator),
	}
	if pending {
		node.flags = {.Incomplete}
		add(b, node)
		return
	}
	attributes, ok := parse_island_attributes(string(content_slice(c, split, m.end)), b.t.allocator)
	if !ok {
		// Malformed attributes: the directive is text.
		string_drop(node.name, b.t.allocator)
		literal_text(b, m.beg, m.end)
		return
	}
	node.attributes = attributes
	label := unescape_punctuation(head[open + 1:len(head) - 1], context.temp_allocator)
	node.text = own(b, transmute([]u8)label)
	add(b, node)
}
