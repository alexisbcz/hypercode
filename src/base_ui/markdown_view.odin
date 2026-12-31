// Ported from vscode/src/vs/base/browser/markdownRenderer.ts (MIT) and pierre/packages/words/{html/dom.ts,react.tsx} (Apache-2.0)
//
// Shows the tree of package `words` as elements. Each tree node keeps its element while it stays in the document, so streaming
// text updates in place. Links: a command link that the Markdown is not trusted to run, and a link that failed the URL rules, are
// plain text here: no `href`, no focus, never a callback. Raw HTML exists only as the elements that the allowed list of `words`
// kept in the tree.
package base_ui

import "core:fmt"
import "core:strconv"
import "core:strings"
import "hc:base"
import "hc:dom"
import "hc:words"

@(init, private = "file")
register_markdown_css :: proc "contextless" () {register_widget_css("markdown-view", MARKDOWN_VIEW_CSS)}

// Called for a click with the left or middle button, and for Enter and Space on a link. `link` is valid during the call.
Markdown_Action_Handler :: struct {
	data:     rawptr,
	callback: proc(data: rawptr, link: string, event: ^dom.Event),
}

// A colored range of the code, in bytes. Ranges are sorted and do not overlap; the text between them has no style.
Markdown_Code_Token :: struct {
	start, end: int,
	class:      string,
	style:      string, // CSS declarations, for example "color:#f00;font-weight:bold"
}

// A code block, for the callbacks. Borrowed during the call.
Markdown_Code_Block :: struct {
	key:        u32, // the same as long as the block stays in the document; unique among the blocks of the view
	language:   string, // the language id of the info string; "" = none
	meta:       string, // the rest of the info string
	text:       string, // without the last line break
	incomplete: bool, // the text has no closing fence yet
	first_line: int, // the first line that changed since the last call for this block, from 0
	element:    ^dom.Element, // what `render` returned for this block before, nil the first time
}

Markdown_Island :: struct {
	key:        u32,
	name, text: string,
	attributes: []words.Attribute,
	incomplete: bool,
	element:    ^dom.Element, // as in Markdown_Code_Block
}

// Everything is optional.
Markdown_View_Options :: struct {
	link_handler:   Markdown_Action_Handler, // without it, links do nothing
	// Colors code. The result may use the allocator, and tokens before `first_line` can be left out. When a highlighter becomes
	// ready later, call markdown_view_refresh_code.
	highlight_data: rawptr,
	highlight:      proc(data: rawptr, block: Markdown_Code_Block, allocator := context.temp_allocator) -> []Markdown_Code_Token,
	// Makes a whole code block. The view owns the element and destroys it with the block; a second call may return the same
	// element after an update. nil: the default.
	render_data:    rawptr,
	render_code:    proc(data: rawptr, block: Markdown_Code_Block) -> ^dom.Element,
	render_island:  proc(data: rawptr, island: Markdown_Island) -> ^dom.Element,
	config:         words.Markdown_String_Config, // copied, with borrowed lists; `html` defaults to the shared allowed list
	no_images:      bool, // leaves images out
	fade:           bool, // new text of a growing document fades in
	class_name:     string,
}

@(private = "file")
Fade :: struct {
	view:  ^Node_View,
	span:  ^dom.Element,
	to:    int, // where its text ends in the text of the node
	timer: base.Timer,
}

@(private = "file")
Node_View :: struct {
	view:             ^Markdown_View,
	id:               words.Node_Id,
	kind:             words.Node_Kind,
	tag:              string, // static or owned by the atom table
	element:          ^dom.Node,
	content:          ^dom.Element, // where the children go
	tail:             ^dom.Element, // stays behind the children
	parent:           ^Node_View,
	first, prev, next: ^Node_View, // children, in no order
	math:             ^Math_Canvas,
	custom:           bool, // `element` holds what a callback made in `content`
	lines:            [dynamic]^dom.Element, // of a default code block
	settled:          int, // the bytes of a Text that are in `element`; the fades have the rest
	fades:            [dynamic]^Fade,
}

Markdown_View :: struct {
	element:  ^dom.Element, // retained; append it to a container
	options:  Markdown_View_Options,
	session:  words.Document_Session,
	tree:     ^words.Tree, // what is shown; borrowed
	views:    map[words.Node_Id]^Node_View,
	root:     ^Node_View,
	breaks:   bool, // a line feed of the source is a line break
	checkbox: int,
}

// Free with markdown_view_destroy. Fill it with one of the markdown_view_set_* procedures; use the same one each time.
markdown_view_create :: proc(doc: ^dom.Document, options := Markdown_View_Options{}) -> ^Markdown_View {
	context.allocator = ui_heap()
	v := w_new(Markdown_View)
	v.options = options
	v.options.class_name = ""
	v.views = make(map[words.Node_Id]^Node_View)
	words.document_session_init(&v.session, ui_heap())
	v.element = dom.node_retain(emmet(doc, ".rendered-markdown"))
	if options.class_name != "" do dom.add_class(v.element, options.class_name)
	v.root = w_new(Node_View)
	v.root^ = {view = v, kind = .Document, element = v.element, content = v.element}

	dom.add_listener(v.element, .Mouse_Down, v, proc(data: rawptr, e: ^dom.Event) {
		// Not the scrolling of a middle click
		if e.button == 1 && link_at((^Markdown_View)(data), e) != nil do dom.prevent_default(e)
	})
	dom.add_listener(v.element, .Click, v, on_click)
	dom.add_listener(v.element, .Auxclick, v, on_click)
	dom.add_listener(v.element, .Key_Down, v, proc(data: rawptr, e: ^dom.Event) {
		event := standard_keyboard_event(e)
		if !w_key(&event, .Space) && !w_key(&event, .Enter) do return
		if !activate_link((^Markdown_View)(data), e) do toggle_details((^Markdown_View)(data), e)
	})
	return v
}

markdown_view_destroy :: proc(v: ^Markdown_View) {
	context.allocator = ui_heap()
	for v.root.first != nil do view_forget(v.root.first)
	free(v.root)
	delete(v.views)
	words.document_session_destroy(&v.session)
	ui_release_node(&v.element)
	w_free_later(v)
}

// renderMarkdown: makes a view and fills it.
render_markdown :: proc(doc: ^dom.Document, markdown: base.Markdown_String, options := Markdown_View_Options{}) -> ^Markdown_View {
	v := markdown_view_create(doc, options)
	markdown_view_set_markdown(v, markdown)
	return v
}

// Shows a Markdown_String under the rules of Monaco's renderer. Call it again with a longer value while text arrives: only the
// end that can still change is parsed. Returns false when the text is too large; the view then stays as it was.
markdown_view_set_markdown :: proc(v: ^Markdown_View, markdown: base.Markdown_String) -> bool {
	config := v.options.config
	if config.html == nil do config.html = markdown_html()
	options := words.markdown_string_options(markdown, config)
	return markdown_view_set_text(v, words.truncate_markdown(markdown.value, context.temp_allocator), &options)
}

// The same with the full set of tree options, for documents and chats: math, footnotes, islands, `incomplete` for unfinished
// syntax. The caller decides about the URL schemes, command links and raw HTML there.
markdown_view_set_text :: proc(v: ^Markdown_View, text: string, options: ^words.Tree_Options) -> bool {
	if v.breaks != options.breaks {
		v.breaks = options.breaks
		words.document_session_invalidate(&v.session)
		markdown_view_clear(v)
	}
	update, err := words.document_session_update(&v.session, markdown_context(), text, options)
	if err != .None do return false
	if v.tree == nil do markdown_view_set_tree(v, update.tree)
	else do markdown_view_apply(v, update.tree, update.edits)
	return true
}

// Makes the next markdown_view_set_* parse everything again, for a changed `uris` map, URL hook or image filter. Blocks that stay
// the same keep their elements.
markdown_view_invalidate :: proc(v: ^Markdown_View) {words.document_session_invalidate(&v.session)}

markdown_view_clear :: proc(v: ^Markdown_View) {
	for v.root.first != nil do view_remove(v.root.first)
	v.tree = nil
}

// Shows a tree that the caller keeps, from the start. It must stay valid until the next call or the end of the view.
markdown_view_set_tree :: proc(v: ^Markdown_View, tree: ^words.Tree) {
	markdown_view_clear(v)
	v.tree = tree
	for id := tree.nodes[tree.root].first; id != 0; id = tree.nodes[id].next do view_insert(v, id, v.root, 0, .None)
}

// Applies the edits of a session that the caller runs. The view must show the state before them, except at the first update.
markdown_view_apply :: proc(v: ^Markdown_View, tree: ^words.Tree, edits: []words.Tree_Edit) {
	if v.tree != tree {
		markdown_view_set_tree(v, tree)
		return
	}
	for edit in edits {
		switch e in edit {
		case words.Node_Inserted:
			parent := v.root if e.parent == tree.root else v.views[e.parent]
			if parent != nil do view_insert(v, e.node, parent, e.before, e.fade if v.options.fade else .None)
		case words.Node_Removed:
			if at := v.views[e.node]; at != nil do view_remove(at)
		case words.Text_Changed:
			if at := v.views[e.node]; at != nil do view_text_changed(at, e)
		case words.Node_Changed:
			if at := v.views[e.node]; at != nil do view_changed(at, e.fields)
		}
	}
}

// Colors the code blocks again: a highlighter, a grammar or a theme became ready. `language` "" = all of them.
markdown_view_refresh_code :: proc(v: ^Markdown_View, language := "") {
	for _, at in v.views {
		if at.kind != .Code_Block do continue
		if language == "" || words.code_block_language_id(v.tree.nodes[at.id].language) == language do code_update(at, 0)
	}
}

// ---- views ----

@(private = "file")
node_of :: proc(at: ^Node_View) -> ^words.Node {return &at.view.tree.nodes[at.id]}

// Frees the state of a subtree; the elements stay.
@(private = "file")
view_forget :: proc(at: ^Node_View) {
	context.allocator = ui_heap()
	for at.first != nil do view_forget(at.first)
	if at.prev != nil do at.prev.next = at.next
	else if at.parent != nil do at.parent.first = at.next
	if at.next != nil do at.next.prev = at.prev
	if at.math != nil do math_canvas_destroy(at.math)
	for f in at.fades {
		base.clear_timeout(f.timer)
		free(f)
	}
	delete(at.fades)
	delete(at.lines)
	if at.view.views[at.id] == at do delete_key(&at.view.views, at.id)
	free(at)
}

@(private = "file")
view_remove :: proc(at: ^Node_View) {
	element := at.element
	for f in at.fades do dom.destroy(f.span)
	view_forget(at)
	dom.destroy(element)
}

// The place for a child in front of `before`: tables have more than one parent for their rows.
@(private = "file")
slot_of :: proc(parent: ^Node_View, node: ^words.Node, before: words.Node_Id) -> (container: ^dom.Element, ref: ^dom.Node) {
	container = parent.content
	if parent.kind == .Table && .Header not_in node.flags do container = parent.tail
	if next := parent.view.views[before]; before != 0 && next != nil && next.parent == parent && next.element.parent == container {
		return container, next.element
	}
	if parent.kind == .Table do return container, nil
	return container, parent.tail
}

@(private = "file")
view_insert :: proc(v: ^Markdown_View, id: words.Node_Id, parent: ^Node_View, before: words.Node_Id, fade: words.Fade) {
	context.allocator = ui_heap()
	if old := v.views[id]; old != nil do view_remove(old)
	node := &v.tree.nodes[id]
	at := w_new(Node_View)
	at.view, at.id, at.kind, at.parent = v, id, node.kind, parent
	at.lines.allocator, at.fades.allocator = ui_heap(), ui_heap()
	at.next = parent.first
	if at.next != nil do at.next.prev = at
	parent.first = at
	v.views[id] = at

	doc := v.element.doc
	container, ref := slot_of(parent, node, before)
	if node.kind == .Text || (node.kind == .Soft_Break && !v.breaks) {
		text := node.text if node.kind == .Text else " "
		faded := node.kind == .Text && fade == .Text
		if !faded do at.settled = len(text)
		at.element = dom.create_text(doc, w_utf16("" if faded else text))
		dom.insert_before(container, at.element, ref)
		if faded do fade_add(at, 0, len(text))
		return
	}
	shell_create(at, node)
	for child := node.first; child != 0; child = v.tree.nodes[child].next do view_insert(v, child, at, 0, fade)
	dom.insert_before(container, at.element, ref)
	#partial switch node.kind {
	case .Code_Block: code_update(at, 0)
	case .Math, .Math_Block: math_update(at)
	case .Island: island_update(at)
	}
	if fade == .Blocks {
		#partial switch node.kind {
		case .Paragraph, .Heading, .Code_Block, .Rule, .Table_Row, .Math_Block:
			dom.animate(at.element, {{css = "opacity:0"}, {css = "opacity:1"}}, {duration = words.FADE_MILLISECONDS})
		}
	}
}

// The tag for a node. A changed tag needs a new element.
@(private = "file")
tag_of :: proc(v: ^Markdown_View, node: ^words.Node) -> string {
	#partial switch node.kind {
	case .Paragraph: return "span" if .Tight in node.flags else "p"
	case .Heading:
		TAGS := [?]string{"h1", "h2", "h3", "h4", "h5", "h6"}
		return TAGS[clamp(int(node.number), 1, 6) - 1]
	case .Quote: return "blockquote"
	case .Ordered_List: return "ol"
	case .Bullet_List: return "ul"
	case .List_Item, .Footnote: return "li"
	case .Rule: return "hr"
	case .Table: return "table"
	case .Table_Row: return "tr"
	case .Table_Cell: return "th" if .Header in node.flags else "td"
	case .Footnotes: return "section"
	case .Soft_Break, .Hard_Break: return "br"
	case .Emphasis: return "em"
	case .Strong: return "strong"
	case .Strikethrough: return "del"
	case .Code_Span: return "code"
	case .Link: return "a"
	case .Image: return "img" if node.url != "" && !v.options.no_images else "span"
	case .Footnote_Ref: return "sup"
	case .Icon, .Math, .Island: return "span"
	case .Element:
		if v.options.no_images && node.name == "img" do return "span"
		return node.name
	}
	return "div" // Code_Block, Math_Block
}

@(private = "file")
shell_create :: proc(at: ^Node_View, node: ^words.Node) {
	doc := at.view.element.doc
	at.tag = dom.atom_string(dom.atom(tag_of(at.view, node)))
	el := dom.create_element(doc, at.tag)
	at.element, at.content = el, el
	#partial switch node.kind {
	case .Table:
		at.content = dom.append_child(el, dom.create_element(doc, "thead"))
		at.tail = dom.append_child(el, dom.create_element(doc, "tbody"))
	case .Footnotes:
		dom.add_class(el, "footnotes")
		at.content = dom.append_child(el, dom.create_element(doc, "ol"))
	case .Footnote:
		at.tail = append_emmet(el, "span.footnote-backrefs")
	}
	shell_update(at, node, ~words.Node_Fields{})
}

// Sets what the fields say, on a new or an old element.
@(private = "file")
shell_update :: proc(at: ^Node_View, node: ^words.Node, fields: words.Node_Fields) {
	el := at.element
	#partial switch node.kind {
	case .Heading:
		// The level is the tag.
	case .Ordered_List:
		if .Number in fields do w_attr(el, "start", fmt.tprint(node.number) if node.number != 1 else "")
		if .Flags in fields do dom.toggle_class(el, "tight", .Tight in node.flags)
	case .Bullet_List:
		if .Flags in fields do dom.toggle_class(el, "tight", .Tight in node.flags)
	case .List_Item:
		if .Flags not_in fields do break
		is_task := .Task in node.flags
		dom.toggle_class(el, "task-list-item", is_task)
		box := dom.first_element(el)
		if box != nil && !dom.has_class(box, "task-list-item-checkbox") do box = nil
		if !is_task {
			if box != nil do dom.destroy(box)
			break
		}
		if box == nil {
			box = emmet(el.doc, "input.task-list-item-checkbox", {"type", "checkbox"}, {"disabled", ""})
			dom.prepend_child(el, box)
		}
		dom.control_set_checked(box, .Task_Done in node.flags)
	case .Quote:
		if .Alert not_in fields do break
		title := dom.first_element(el)
		if title != nil && dom.has_class(title, "markdown-alert-title") do dom.destroy(title)
		info := words.ALERTS[node.alert]
		w_attr(el, "data-severity", info.severity)
		if node.alert == .None do break
		title = emmet(el.doc, "p.markdown-alert-title")
		label := append_emmet(title, "span")
		w_append_icon(label, {id = info.icon})
		w_append_text(label, info.title)
		dom.prepend_child(el, title)
	case .Table_Cell:
		if .Align in fields {
			value := ""
			#partial switch node.align {
			case .Left: value = "left"
			case .Center: value = "center"
			case .Right: value = "right"
			}
			w_style(el, .Text_Align, value)
		}
	case .Code_Span:
		dom.set_text_utf8(el, node.text)
	case .Link:
		link_update(at, node)
	case .Image:
		image_update(at, node)
	case .Icon:
		dom.set_class_name(el, "")
		id := node.name if node.meta == "" else strings.concatenate({node.name, "~", node.meta}, context.temp_allocator)
		dom.add_class(el, base.theme_icon_as_class_name({id = id}, context.temp_allocator))
	case .Footnote:
		dom.set_attribute(el, "value", fmt.tprint(node.number))
		if .Count not_in fields do break
		dom.clear_children(at.tail)
		for i in 1 ..= node.count {
			w_append_text(at.tail, " ")
			back := append_emmet(at.tail, "a.footnote-backref", {"href", "#"}, {"data-footnote-ref", fmt.tprintf("%d:%d", node.number, i)}, {"aria-label", fmt.tprintf("Back to reference %d", node.number)})
			w_append_text(back, "\u21a9" if i == 1 else fmt.tprintf("\u21a9%d", i))
		}
	case .Footnote_Ref:
		dom.clear_children(el)
		link := append_emmet(el, "a.footnote-ref", {"href", "#"}, {"data-footnote", fmt.tprintf("%d:%d", node.number, max(node.count, 1))}, {"aria-label", fmt.tprintf("Footnote %d", node.number)})
		w_append_text(link, fmt.tprint(node.number))
	case .Element:
		element_update(at, node, fields)
	}
}

@(private = "file")
view_changed :: proc(at: ^Node_View, fields: words.Node_Fields) {
	node := node_of(at)
	if at.kind == .Text || (at.kind == .Soft_Break && at.tag == "") do return
	#partial switch at.kind {
	case .Code_Block:
		code_update(at, 0)
		return
	case .Math, .Math_Block:
		math_update(at)
		return
	case .Island:
		island_update(at)
		return
	}
	if at.tag == tag_of(at.view, node) {
		shell_update(at, node, fields)
		return
	}
	// Another tag: the children move to a new element.
	old, old_content := at.element, at.content
	children := make([dynamic]^dom.Node, context.temp_allocator)
	if at.first != nil do for n := old_content.first; n != nil; n = n.next do append(&children, n)
	shell_create(at, node)
	for n in children {
		dom.remove(n)
		dom.insert_before(at.content, n, at.tail)
	}
	dom.insert_before(old.parent, at.element, old)
	dom.destroy(old)
}

@(private = "file")
view_text_changed :: proc(at: ^Node_View, e: words.Text_Changed) {
	node := node_of(at)
	#partial switch at.kind {
	case .Text:
		if at.view.options.fade && e.fade == .Text && e.removed == 0 && e.at + e.inserted == len(node.text) {
			fade_add(at, e.at, len(node.text))
			return
		}
		fades_end(at)
		at.settled = len(node.text)
		dom.set_text_utf8(at.element, node.text)
	case .Code_Span: dom.set_text_utf8(at.element, node.text)
	case .Code_Block: code_update(at, e.line)
	case .Math, .Math_Block: math_update(at)
	case .Island: island_update(at)
	case .Image: image_update(at, node)
	}
}

// ---- fading text ----

// Shows the bytes from `from` on in a span that fades in, and joins them with the text after that.
@(private = "file")
fade_add :: proc(at: ^Node_View, from, to: int) {
	if from >= to do return
	context.allocator = ui_heap()
	f := w_new(Fade)
	f.view, f.to = at, to
	f.span = dom.create_element(at.element.doc, "span")
	dom.set_text_utf8(f.span, node_of(at).text[from:to])
	last := at.element if len(at.fades) == 0 else at.fades[len(at.fades) - 1].span
	dom.insert_after(last, f.span)
	dom.animate(f.span, {{css = "color:transparent"}, {css = "color:inherit"}}, {duration = words.FADE_MILLISECONDS})
	f.timer = base.set_timeout(words.FADE_MILLISECONDS, f, proc(data: rawptr) {
		fade := (^Fade)(data)
		view := fade.view
		view.settled = fade.to
		dom.set_text_utf8(view.element, node_of(view).text[:view.settled])
		dom.destroy(fade.span)
		// They all take the same time, so the first one ends first.
		ordered_remove(&view.fades, 0)
		free(fade, ui_heap())
	})
	append(&at.fades, f)
}

@(private = "file")
fades_end :: proc(at: ^Node_View) {
	for f in at.fades {
		base.clear_timeout(f.timer)
		dom.destroy(f.span)
		free(f, ui_heap())
	}
	clear(&at.fades)
}

// ---- links ----

// The target of a link that may be followed. Everything else is inert.
@(private = "file")
link_target :: proc(node: ^words.Node) -> (url: string, ok: bool) {
	url = node.url
	if node.kind == .Element {
		if node.name != "a" do return "", false
		url = ""
		for a in node.attributes do if a.name == "href" do url = a.value
	} else if node.kind != .Link do return "", false
	if url == "" || .Blocked in node.flags || .Pending in node.flags do return "", false
	scheme_end := strings.index_byte(url, ':')
	scheme := strings.trim_space(url[:max(scheme_end, 0)])
	if (.Command in node.flags || strings.equal_fold(scheme, "command")) && .Trusted not_in node.flags do return "", false
	if strings.equal_fold(scheme, "javascript") || strings.equal_fold(scheme, "data") do return "", false
	return url, true
}

@(private = "file")
link_update :: proc(at: ^Node_View, node: ^words.Node) {
	el := at.element
	dom.set_attribute(el, "draggable", "false")
	url, ok := link_target(node)
	dom.toggle_class(el, "inert-link", !ok)
	dom.toggle_class(el, "pending-link", .Pending in node.flags)
	if !ok {
		for name in ([?]string{"href", "title", "tabindex", "data-href", "data-node"}) do dom.remove_attribute(el, name)
		return
	}
	dom.set_attribute(el, "href", url)
	dom.set_attribute(el, "data-href", url)
	dom.set_attribute(el, "data-node", fmt.tprint(u32(at.id)))
	dom.set_attribute(el, "tabindex", "0")
	title := words.link_tooltip(node, context.temp_allocator) if node.kind == .Link else ""
	if node.kind == .Element do for a in node.attributes do if a.name == "title" do title = a.value
	w_attr(el, "title", title)
}

// The active link that an event is about. Links that callbacks made are not ours.
@(private = "file")
link_at :: proc(v: ^Markdown_View, e: ^dom.Event) -> ^Node_View {
	if e.target == nil do return nil
	from := e.target if e.target.kind == .Element else e.target.parent
	if from == nil do return nil
	el := dom.closest(from, "a[data-node]")
	if el == nil || !dom.contains(v.element, el) do return nil
	id, ok := strconv.parse_uint(dom.get_attribute(el, "data-node"), 10)
	if !ok do return nil
	at := v.views[words.Node_Id(id)]
	return at if at != nil && at.element == el else nil
}

@(private = "file")
on_click :: proc(data: rawptr, e: ^dom.Event) {
	v := (^Markdown_View)(data)
	if e.button != 0 && e.button != 1 do return
	if activate_link(v, e) || e.button != 0 do return
	toggle_details(v, e)
}

@(private = "file")
activate_link :: proc(v: ^Markdown_View, e: ^dom.Event) -> bool {
	if follow_footnote(v, e) {
		event_helper_stop(e, true)
		return true
	}
	at := link_at(v, e)
	if at == nil || v.options.link_handler.callback == nil do return false
	url, ok := link_target(node_of(at)) // decided by the tree, not by the attributes
	if !ok do return false
	event_helper_stop(e, true)
	// The handler may change or destroy the view.
	h := v.options.link_handler
	h.callback(h.data, strings.clone(url, context.temp_allocator), e)
	return true
}

// Goes from a reference to its footnote, and back.
@(private = "file")
follow_footnote :: proc(v: ^Markdown_View, e: ^dom.Event) -> bool {
	if e.target == nil do return false
	from := e.target if e.target.kind == .Element else e.target.parent
	if from == nil do return false
	back := false
	el := dom.closest(from, "a[data-footnote]")
	if el == nil {
		el = dom.closest(from, "a[data-footnote-ref]")
		back = true
	}
	if el == nil || !dom.contains(v.element, el) do return false
	value := dom.get_attribute(el, "data-footnote-ref" if back else "data-footnote")
	colon := strings.index_byte(value, ':')
	if colon < 0 do return false
	number, _ := strconv.parse_uint(value[:colon], 10)
	count, _ := strconv.parse_uint(value[colon + 1:], 10)
	for _, at in v.views {
		node := node_of(at)
		if uint(node.number) != number do continue
		if !back && at.kind == .Footnote || back && at.kind == .Footnote_Ref && uint(max(node.count, 1)) == count {
			dom.scroll_into_view(at.element, .Nearest)
			break
		}
	}
	return true
}

// The default action of a <summary>.
@(private = "file")
toggle_details :: proc(v: ^Markdown_View, e: ^dom.Event) {
	if e.target == nil || e.default_prevented do return
	from := e.target if e.target.kind == .Element else e.target.parent
	if from == nil do return
	summary := dom.closest(from, "summary")
	if summary == nil || !dom.contains(v.element, summary) || summary.parent == nil do return
	details := summary.parent
	if dom.atom_string(details.tag) != "details" do return
	w_bool_attr(details, "open", !dom.has_attribute(details, "open"))
	dom.prevent_default(e)
}

// ---- images and raw elements ----

@(private = "file")
image_update :: proc(at: ^Node_View, node: ^words.Node) {
	el := at.element
	if at.tag == "span" {
		dom.add_class(el, "image-placeholder")
		dom.set_text_utf8(el, "" if at.view.options.no_images else node.text)
		return
	}
	dom.set_attribute(el, "src", node.url)
	w_attr(el, "alt", node.text)
	w_attr(el, "title", node.title)
	w_attr(el, "width", fmt.tprint(node.width) if node.width != 0 else "")
	w_attr(el, "height", fmt.tprint(node.height) if node.height != 0 else "")
}

@(private = "file")
element_update :: proc(at: ^Node_View, node: ^words.Node, fields: words.Node_Fields) {
	el := at.element
	if at.tag != node.name do return // an image that was left out
	if .Attributes in fields {
		for i := len(el.attrs) - 1; i >= 0; i -= 1 do dom.remove_attribute(el, dom.atom_string(el.attrs[i].name))
		for a in node.attributes {
			// Links get theirs from link_update. Event handlers and the like never pass the allowed list of the parser.
			if a.name == "href" || strings.has_prefix(a.name, "data-") do continue
			dom.set_attribute(el, a.name, a.value)
		}
	}
	switch node.name {
	case "a": link_update(at, node)
	case "input":
		// Only check boxes, and only to look at
		if dom.get_attribute(el, "type") != "checkbox" do dom.set_attribute(el, "type", "hidden")
		dom.set_attribute(el, "disabled", "")
	case "summary": dom.set_attribute(el, "tabindex", "0")
	}
}

// ---- code ----

@(private = "file")
code_block_of :: proc(at: ^Node_View, first_line: int) -> Markdown_Code_Block {
	node := node_of(at)
	return {
		key = u32(at.id),
		language = words.code_block_language_id(node.language),
		meta = node.meta,
		text = strings.trim_suffix(node.text, "\n"),
		incomplete = .Incomplete in node.flags,
		first_line = first_line,
		element = at.content if at.custom else nil,
	}
}

// Puts the element of a callback into the wrapper of the node. The same element stays where it is.
@(private = "file")
custom_place :: proc(at: ^Node_View, made: ^dom.Element) {
	if at.custom && at.content == made do return
	clear(&at.lines)
	dom.clear_children(at.element)
	dom.append_child(at.element, made)
	at.content, at.custom = made, true
}

@(private = "file")
code_update :: proc(at: ^Node_View, changed_line: int) {
	context.allocator = ui_heap()
	v := at.view
	block := code_block_of(at, changed_line)
	if v.options.render_code != nil {
		if made := v.options.render_code(v.options.render_data, block); made != nil {
			dom.set_class_name(at.element, "code")
			custom_place(at, made)
			return
		}
	}
	first_line := changed_line
	if at.custom || len(at.lines) == 0 {
		at.custom, first_line = false, 0
		clear(&at.lines)
		dom.clear_children(at.element)
		dom.set_class_name(at.element, "code code-block")
		pre := append_emmet(at.element, "pre")
		at.content = append_emmet(pre, "code")
	}
	block.first_line = first_line
	dom.set_class_name(at.content, "")
	w_attr(at.content, "data-language", block.language)

	tokens: []Markdown_Code_Token
	if v.options.highlight != nil do tokens = v.options.highlight(v.options.highlight_data, block, context.temp_allocator)

	// Lines from the first changed one on are made again.
	for len(at.lines) > first_line do dom.destroy(pop(&at.lines))
	line, start, token := 0, 0, 0
	builder := dom.build_begin(at.element.doc)
	made := make([dynamic]^dom.Element, context.temp_allocator)
	for {
		length := strings.index_byte(block.text[start:], '\n')
		last := length < 0
		end := len(block.text) if last else start + length + 1
		if line >= first_line {
			append(&made, dom.build_open(&builder, "span", "code-line"))
			for start_at := start; start_at < end; {
				for token < len(tokens) && tokens[token].end <= start_at do token += 1
				if token == len(tokens) || tokens[token].start >= end {
					dom.build_text(&builder, w_utf16(block.text[start_at:end]))
					break
				}
				t := tokens[token]
				if t.start > start_at {
					dom.build_text(&builder, w_utf16(block.text[start_at:t.start]))
					start_at = t.start
				}
				stop := min(t.end, end)
				dom.build_open(&builder, "span", t.class)
				if t.style != "" do dom.build_attr(&builder, "style", t.style)
				dom.build_text(&builder, w_utf16(block.text[start_at:stop]))
				dom.build_close(&builder)
				start_at = stop
			}
			dom.build_close(&builder)
		}
		if last do break
		start = end
		line += 1
	}
	dom.build_append_to(&builder, at.content)
	for el in made do append(&at.lines, el)
}

// ---- math and islands ----

@(private = "file")
math_update :: proc(at: ^Node_View) {
	node := node_of(at)
	if at.math != nil do math_canvas_destroy(at.math)
	at.math = nil
	el := at.element
	dom.clear_children(el)
	display := node.kind == .Math_Block || .Display in node.flags
	dom.set_class_name(el, "math math-display" if display else "math")
	at.math = math_canvas_create(markdown_math_state(), el, node.text, display, .Incomplete in node.flags)
	if at.math != nil {
		dom.set_attribute(el, "role", "img")
		dom.set_attribute(el, "aria-label", node.text)
		return
	}
	// Too complex: the source
	dom.remove_attribute(el, "role")
	dom.remove_attribute(el, "aria-label")
	parent := append_emmet(el, "pre") if node.kind == .Math_Block else el
	dom.set_text_utf8(append_emmet(parent, "code"), node.text)
}

@(private = "file")
island_update :: proc(at: ^Node_View) {
	v := at.view
	node := node_of(at)
	dom.set_class_name(at.element, "island")
	w_attr(at.element, "data-island", node.name)
	if v.options.render_island != nil {
		made := v.options.render_island(v.options.render_data, {
			key = u32(at.id),
			name = node.name,
			text = node.text,
			attributes = node.attributes,
			incomplete = .Incomplete in node.flags,
			element = at.content if at.custom else nil,
		})
		if made != nil {
			custom_place(at, made)
			return
		}
	}
	at.custom, at.content = false, at.element
	dom.set_text_utf8(at.element, node.text)
}

// ---- labels ----

// The first paragraph of `markdown` inside `target`, for buttons: text, code, icons, and of raw HTML only b, i, u, code and span
// with their class. Links, emphasis and the rest leave their text.
@(private)
render_inline_markdown :: proc(target: ^dom.Node, markdown: base.Markdown_String) {
	tree: words.Tree
	words.tree_init(&tree, ui_heap())
	defer words.tree_destroy(&tree)
	if words.markdown_string_parse(markdown_context(), &tree, markdown, {html = markdown_html()}) != .None {
		w_append_text(target, markdown.value)
		return
	}
	put :: proc(target: ^dom.Node, tree: ^words.Tree, id: words.Node_Id) {
		for at := tree.nodes[id].first; at != 0; at = tree.nodes[at].next {
			node := &tree.nodes[at]
			#partial switch node.kind {
			case .Text: w_append_text(target, node.text)
			case .Soft_Break, .Hard_Break: w_append_text(target, " ")
			case .Code_Span, .Math: dom.set_text_utf8(append_emmet(target, "code"), node.text)
			case .Icon:
				id_text := node.name if node.meta == "" else strings.concatenate({node.name, "~", node.meta}, context.temp_allocator)
				w_append_icon(target, {id = id_text})
			case .Island: w_append_text(target, node.text)
			case .Image, .Footnote_Ref: // nothing
			case .Element:
				inner := target
				switch node.name {
				case "b", "i", "u", "code", "span":
					inner = dom.append_child(target, dom.create_element(target.doc, node.name))
					for a in node.attributes do if a.name == "class" do dom.add_class(inner, a.value)
				}
				put(inner, tree, at)
			case: put(target, tree, at)
			}
		}
	}
	for id := tree.nodes[tree.root].first; id != 0; id = tree.nodes[id].next {
		if tree.nodes[id].kind != .Paragraph do continue
		put(target, &tree, id)
		return
	}
}

// The text of a label without syntax, in the temp allocator.
@(private)
label_plaintext :: proc(label: Label_Text) -> string {
	switch l in label {
	case string: return l
	case base.Markdown_String:
		text, err := words.render_as_plaintext(markdown_context(), l.value, {}, context.temp_allocator)
		return text if err == .None else l.value
	}
	return ""
}

// Upstream leaves this to the hosts of the Markdown; these are the common parts of their rules.
MARKDOWN_VIEW_CSS :: `
.rendered-markdown {
	overflow-wrap: break-word;
	line-height: 1.5;
}

.rendered-markdown > :first-child {
	margin-top: 0;
}

.rendered-markdown > :last-child {
	margin-bottom: 0;
}

.rendered-markdown p {
	margin: 0 0 0.7em 0;
}

.rendered-markdown a {
	color: inherit;
	text-decoration: none;
	cursor: inherit;
}

.rendered-markdown a[href] {
	color: var(--vscode-textLink-foreground);
	cursor: pointer;
}

.rendered-markdown a[href]:hover,
.rendered-markdown a[href]:active {
	color: var(--vscode-textLink-activeForeground);
	text-decoration: underline;
}

.rendered-markdown a:focus {
	outline: 1px solid var(--vscode-focusBorder);
	outline-offset: -1px;
}

.rendered-markdown ul,
.rendered-markdown ol {
	margin: 0 0 0.7em 0;
	padding-left: 2em;
}

.rendered-markdown li > ul,
.rendered-markdown li > ol {
	margin-bottom: 0;
}

.rendered-markdown .task-list-item {
	list-style-type: none;
}

.rendered-markdown .task-list-item-checkbox {
	margin: 0 0.4em 0 -1.4em;
	vertical-align: middle;
}

.rendered-markdown .task-list-item > .task-list-item-checkbox + p {
	display: inline;
}

.rendered-markdown code {
	font-family: var(--monaco-monospace-font, monospace);
	color: var(--vscode-textPreformat-foreground);
	background-color: var(--vscode-textPreformat-background);
	padding: 1px 3px;
	border-radius: 4px;
}

.rendered-markdown pre {
	margin: 0 0 0.7em 0;
	padding: 8px 12px;
	overflow: auto;
	border-radius: 4px;
	background-color: var(--vscode-textCodeBlock-background);
}

.rendered-markdown pre code {
	color: inherit;
	background-color: transparent;
	padding: 0;
	border-radius: 0;
	white-space: pre;
	tab-size: 4;
}

.rendered-markdown blockquote {
	margin: 0 0 0.7em 0;
	padding: 0 10px;
	border-left: 4px solid var(--vscode-textBlockQuote-border);
	background: var(--vscode-textBlockQuote-background);
}

.rendered-markdown blockquote[data-severity] {
	background: transparent;
}

.rendered-markdown .markdown-alert-title {
	margin-bottom: 0.2em;
}

.rendered-markdown .markdown-alert-title > span {
	display: flex;
	align-items: center;
	gap: 4px;
	font-weight: 600;
}

.rendered-markdown blockquote[data-severity="note"] {
	border-left-color: var(--vscode-markdownAlert-note-foreground, #2f81f7);
}

.rendered-markdown blockquote[data-severity="note"] > .markdown-alert-title {
	color: var(--vscode-markdownAlert-note-foreground, #2f81f7);
}

.rendered-markdown blockquote[data-severity="tip"] {
	border-left-color: var(--vscode-markdownAlert-tip-foreground, #3fb950);
}

.rendered-markdown blockquote[data-severity="tip"] > .markdown-alert-title {
	color: var(--vscode-markdownAlert-tip-foreground, #3fb950);
}

.rendered-markdown blockquote[data-severity="important"] {
	border-left-color: var(--vscode-markdownAlert-important-foreground, #a371f7);
}

.rendered-markdown blockquote[data-severity="important"] > .markdown-alert-title {
	color: var(--vscode-markdownAlert-important-foreground, #a371f7);
}

.rendered-markdown blockquote[data-severity="warning"] {
	border-left-color: var(--vscode-markdownAlert-warning-foreground, #d29922);
}

.rendered-markdown blockquote[data-severity="warning"] > .markdown-alert-title {
	color: var(--vscode-markdownAlert-warning-foreground, #d29922);
}

.rendered-markdown blockquote[data-severity="caution"] {
	border-left-color: var(--vscode-markdownAlert-caution-foreground, #f85149);
}

.rendered-markdown blockquote[data-severity="caution"] > .markdown-alert-title {
	color: var(--vscode-markdownAlert-caution-foreground, #f85149);
}

.rendered-markdown table {
	margin: 0 0 0.7em 0;
	border-collapse: collapse;
}

.rendered-markdown th,
.rendered-markdown td {
	border: 1px solid var(--vscode-editorWidget-border, var(--vscode-widget-border));
	padding: 4px 6px;
}

.rendered-markdown th {
	font-weight: 600;
	text-align: left;
}

.rendered-markdown hr {
	height: 1px;
	margin: 1em 0;
	border: none;
	background-color: var(--vscode-textSeparator-foreground);
}

.rendered-markdown img {
	max-width: 100%;
}

.rendered-markdown .codicon {
	font-size: inherit;
	vertical-align: text-bottom;
}

.rendered-markdown .math-display {
	display: block;
	margin: 1em 0;
	text-align: center;
	overflow: auto;
}

.rendered-markdown .footnotes {
	margin-top: 1.5em;
	font-size: 0.9em;
}

.rendered-markdown details:not([open]) > :not(summary) {
	display: none;
}

.rendered-markdown summary {
	cursor: pointer;
}
`
