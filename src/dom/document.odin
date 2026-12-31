// The document: host services, stylesheets, mutation bookkeeping and the frame pipeline.
package dom

import "base:runtime"
import "core:slice"
import "core:strings"
import "core:time"
import "hc:base"
import "hc:gfx"

// What a document needs from the native window. host_from_window (host_gfx.odin) fills it from gfx; any field but the font
// procedures may be nil.
Host :: struct {
	data:               rawptr,
	font_get:           proc(data: rawptr, desc: gfx.Font_Desc) -> gfx.Font,
	font_metrics:       proc(data: rawptr, font: gfx.Font) -> gfx.Font_Metrics,
	shape:              proc(data: rawptr, font: gfx.Font, text: string16, allocator := context.allocator) -> gfx.Glyph_Run,
	run_destroy:        proc(data: rawptr, run: ^gfx.Glyph_Run, allocator := context.allocator),
	font_register:      proc(data: rawptr, family: string, bytes: []u8) -> bool,
	texture_create:     proc(data: rawptr, w, h: int, rgba: []u8) -> gfx.Texture,
	texture_update:     proc(data: rawptr, t: gfx.Texture, x, y, w, h: int, rgba: []u8),
	texture_destroy:    proc(data: rawptr, t: gfx.Texture),
	request_frame:      proc(data: rawptr),
	present:            proc(data: rawptr, commands: []gfx.Command, clear: gfx.Color),
	set_cursor:         proc(data: rawptr, cursor: gfx.Cursor),
	set_ime_rect:       proc(data: rawptr, rect: gfx.Rect),
	set_ime_enabled:    proc(data: rawptr, enabled: bool),
	cancel_composition: proc(data: rawptr),
	clipboard_read:     proc(data: rawptr, format: string, allocator := context.allocator) -> []u8, // "text/plain" is UTF-8
	clipboard_write:    proc(data: rawptr, items: []Transfer_Item),
	start_drag:         proc(data: rawptr, source: gfx.Drag_Source) -> bool,
	// Bytes behind a url() that is not a data: URI. The caller frees them.
	load_resource:      proc(data: rawptr, url: string, allocator := context.allocator) -> (bytes: []u8, ok: bool),
	// For assistive technology; see accessibility_tree.odin.
	window_scale:       proc(data: rawptr) -> f64, // device pixels per point of the window; `Document.scale` also has the zoom
	accessible_event:   proc(data: rawptr, id: gfx.Accessible_Id, event: gfx.Accessible_Event),
	accessible_gone:    proc(data: rawptr, id: gfx.Accessible_Id),
	announce:           proc(data: rawptr, text: string, assertive: bool),
	source_ended:       proc(data: rawptr), // the document dies: its accessible_source must not be used any longer
}

// One window's content. Main thread only. Fields are read-only for users.
Document :: struct {
	allocator:        runtime.Allocator,
	host:             Host,
	root:             ^Node, // the Document node; parent of <html>
	window:           ^Node, // target for window-level listeners; last on every event path
	html, body:       ^Element,
	buffers:          Buffer_Pool,
	free_nodes:       ^Node,
	graveyard:        [dynamic]^Node,
	busy:             int, // > 0 while callbacks or layout run: frees are deferred
	has_slots:        bool,
	has_shadow:       bool,
	has_inert:        bool,
	// environment
	width, height:    f64,
	scale:            f64, // device pixels per point
	dark:             bool,
	high_contrast:    bool,
	reduced_motion:   bool,
	window_focused:   bool,
	lang:             string,
	root_font_size:   f64,
	started:          time.Tick,
	// styles
	ua_sheet:         ^Sheet,
	ua_rules:         ^Rule_Set,
	scopes:           [dynamic]^Node, // document and shadow roots that hold sheets
	fonts_loaded:     map[string]bool,
	rule_sets:        map[u64]^Rule_Set,
	dead_rule_sets:   [dynamic]^Rule_Set,
	has_lists:        [dynamic][]^Complex,
	style_cache:      map[u64][dynamic]^Style,
	style_cache_count: int,
	style_dirty:      bool,
	style_attr_selectors: bool,
	// text
	fonts:            map[Font_Key]^Font_Info,
	shape_cache:      map[u64][dynamic]^Shaped,
	shape_count:      int,
	// layout
	layout_roots:     [dynamic]^Node,
	containers:       [dynamic]^Node,
	scroll_check:     [dynamic]^Node,
	viewport_dirty:   bool,
	in_layout:        bool,
	geometry_version: u64,
	// frames
	frame:            u64,
	frame_time:       f64, // ms since the document was created, like performance.now()
	frame_requested:  bool,
	paint_dirty:      bool,
	repainted:        bool, // the last frame produced new commands
	animation_time:   f64, // clock of animations and transitions: frame_time without the time spent hidden
	hidden:           bool, // document.hidden, see document_set_visible
	hidden_since:     f64,
	hidden_total:     f64, // ms of completed hidden periods
	animation_frames: [dynamic]Frame_Callback,
	commands:         [dynamic]gfx.Command,
	paint_arena:      Paint_Arena,
	images:           map[Atom]^Image_Resource,
	gradients:        map[u64]^Gradient_Texture,
	running:          [dynamic]^Animation,
	resize_observers: [dynamic]^Resize_Observer,
	intersection_observers: [dynamic]^Intersection_Observer,
	mutation_observers: [dynamic]^Mutation_Observer,
	// events
	next_listener:    u64,
	listeners:        map[u64]^Node,
	event_queue:      [dynamic]Queued_Event,
	flushing_events:  bool,
	focus:            ^Element,
	focus_visible:    bool,
	hover:            ^Element,
	active:           ^Element,
	capture:          ^Element,
	mouse:            Mouse_State,
	drag:             Drag_State,
	composing:        bool,
	composition_target: ^Element, // where the running composition began; nil once that lost the focus
	commit_target:    ^Element, // receives the text event that follows a committed composition
	commit_dropped:   bool, // that text belongs to an abandoned composition
	ime_enabled:      bool,
	ime_owner:        ^Element, // see set_ime_caret
	ime_caret:        Box,
	cursor:           gfx.Cursor,
	scrollbar:        Scrollbar_State,
	selection:        Selection,
	highlights:       [dynamic]Highlight,
	accessibility:    ^Accessibility, // nil until a client asks
	user_data:        rawptr, // for the application
}

// Creates a document with <html>, <head> and <body>. Free with document_destroy.
document_create :: proc(host: Host, width, height, scale: f64, allocator := context.allocator) -> ^Document {
	props_init()
	attr_id, attr_class, attr_style = atom("id"), atom("class"), atom("style")
	d := new(Document, allocator)
	d.allocator = allocator
	d.host = host
	d.width, d.height, d.scale = width, height, scale > 0 ? scale : 1
	d.root_font_size = 16
	d.lang = "en"
	d.window_focused = true
	d.started = time.tick_now()
	d.graveyard.allocator = allocator
	d.scopes.allocator = allocator
	d.fonts_loaded.allocator = allocator
	d.rule_sets.allocator = allocator
	d.dead_rule_sets.allocator = allocator
	d.has_lists.allocator = allocator
	d.style_cache.allocator = allocator
	d.fonts.allocator = allocator
	d.shape_cache.allocator = allocator
	d.layout_roots.allocator = allocator
	d.containers.allocator = allocator
	d.animation_frames.allocator = allocator
	d.commands.allocator = allocator
	d.images.allocator = allocator
	d.gradients.allocator = allocator
	d.running.allocator = allocator
	d.resize_observers.allocator = allocator
	d.intersection_observers.allocator = allocator
	d.mutation_observers.allocator = allocator
	d.listeners.allocator = allocator
	d.event_queue.allocator = allocator
	d.highlights.allocator = allocator
	d.mouse.pressed.allocator = allocator
	d.drag.transfer.items.allocator = allocator
	d.drag.transfer.files.allocator = allocator
	d.selection.marks.allocator = allocator
	d.scroll_check.allocator = allocator
	d.root = node_new(d, .Document)
	d.window = node_new(d, .Window)
	d.root.style = style_new(d, &initial_style)
	d.root.style.display = .Block
	d.root.style_owned = true
	d.ua_sheet = sheet_create(UA_CSS)
	d.ua_rules = rule_set_build(d, {d.ua_sheet})
	d.html = append_child(d.root, create_element(d, "html"))
	append_child(d.html, create_element(d, "head"))
	d.body = append_child(d.html, create_element(d, "body"))
	d.viewport_dirty = true
	return d
}

// Frees the document with all nodes. Sheets created by the caller stay alive; disposables of listeners must be disposed before.
document_destroy :: proc(d: ^Document) {
	if d == nil do return
	if d.host.source_ended != nil do d.host.source_ended(d.host.data)
	accessibility_destroy(d)
	d.busy = 0
	d.focus, d.hover, d.active, d.capture = nil, nil, nil, nil
	for a in d.running do a.dead = true
	a := d.allocator
	destroy_detached(d.window)
	destroy_detached(d.root)
	graveyard_sweep(d)
	animations_free_all(d)
	for o in d.resize_observers do resize_observer_free(o)
	for o in d.intersection_observers do intersection_observer_free(o)
	for o in d.mutation_observers do mutation_observer_free(o)
	style_cache_clear(d)
	rule_set_release(d, d.ua_rules)
	rule_sets_sweep(d)
	for _, rs in d.rule_sets do rule_set_free(rs)
	sheet_destroy(d.ua_sheet)
	for d.free_nodes != nil {
		n := d.free_nodes
		d.free_nodes = n.next
		free(n, a)
	}
	for _, &list in d.shape_cache {
		for s in list {
			s.hash = 0
			s.refs = 1
			shaped_release(d, s)
		}
		delete(list)
	}
	for _, f in d.fonts do free(f, a)
	for _, img in d.images do image_free(d, img)
	for _, g in d.gradients do gradient_texture_free(d, g)
	paint_arena_free(d)
	transfer_destroy(&d.drag.transfer)
	delete(d.mouse.pressed)
	selection_free(d)
	for h in d.highlights do delete(h.ranges, a)
	delete(d.graveyard)
	delete(d.scopes)
	delete(d.fonts_loaded)
	delete(d.rule_sets)
	delete(d.dead_rule_sets)
	delete(d.has_lists)
	delete(d.style_cache)
	delete(d.fonts)
	delete(d.shape_cache)
	delete(d.layout_roots)
	delete(d.containers)
	delete(d.scroll_check)
	delete(d.animation_frames)
	delete(d.commands)
	delete(d.images)
	delete(d.gradients)
	delete(d.running)
	delete(d.resize_observers)
	delete(d.intersection_observers)
	delete(d.mutation_observers)
	delete(d.listeners)
	delete(d.event_queue)
	delete(d.highlights)
	buffers_release(d)
	free(d, a)
}

// Milliseconds since the document was created, like performance.now().
now_ms :: proc(d: ^Document) -> f64 {return time.duration_milliseconds(time.tick_since(d.started))}

// ---- sheets ----

// Appends a sheet to a document (root = doc.root) or shadow root, like adoptedStyleSheets.push. Not owned.
add_sheet :: proc(root: ^Node, s: ^Sheet, index := -1) {
	r := rare_get(root)
	if slice.contains(r.sheets[:], s) do return
	if index < 0 || index >= len(r.sheets) do append(&r.sheets, s)
	else do inject_at(&r.sheets, index, s)
	append(&s.docs, root.doc)
	if !slice.contains(root.doc.scopes[:], root) do append(&root.doc.scopes, root)
	scope_changed(root)
	load_font_faces(root.doc, s)
}

remove_sheet :: proc(root: ^Node, s: ^Sheet) {
	if root.rare == nil do return
	i, ok := slice.linear_search(root.rare.sheets[:], s)
	if !ok do return
	ordered_remove(&root.rare.sheets, i)
	sheet_unuse(root.doc, s)
	scope_changed(root)
}

// Sheets of a document or shadow root, in cascade order. Borrowed.
sheets_of :: proc(root: ^Node) -> []^Sheet {return root.rare == nil ? nil : root.rare.sheets[:]}

// Convenience: parses `css` and adds it to the document. The caller owns the sheet.
add_css :: proc(d: ^Document, css: string) -> ^Sheet {
	s := sheet_create(css)
	add_sheet(d.root, s)
	return s
}

@(private)
sheet_unuse :: proc(d: ^Document, s: ^Sheet) {
	if i, ok := slice.linear_search(s.docs[:], d); ok do unordered_remove(&s.docs, i)
}

@(private = "file")
scope_changed :: proc(root: ^Node) {
	d := root.doc
	if root.rare.rules != nil {
		rule_set_release(d, root.rare.rules)
		root.rare.rules = nil
	}
	if .Destroyed in root.flags do return
	d.style_dirty = true
	if root.kind == .Shadow_Root do mark_style(root.rare.host, {.Style_Self, .Style_Subtree})
	else do for c := root.first; c != nil; c = c.next do if c.kind == .Element do mark_style(c, {.Style_Self, .Style_Subtree})
}

// The content of a sheet used by `d` changed.
@(private)
document_sheets_changed :: proc(d: ^Document) {
	for root in d.scopes {
		if root.rare == nil || root.rare.rules == nil do continue
		h: u64 = 0xcbf29ce484222325
		for s in root.rare.sheets do h = hash_mix(h, s.version)
		if h != root.rare.rules.hash do scope_changed(root)
	}
	for root in d.scopes do if root.rare != nil do for s in root.rare.sheets do load_font_faces(d, s)
}

@(private)
document_forget_sheet :: proc(d: ^Document, s: ^Sheet) {
	for root in d.scopes do if root.rare != nil do if i, ok := slice.linear_search(root.rare.sheets[:], s); ok {
		ordered_remove(&root.rare.sheets, i)
		scope_changed(root)
	}
	for i := len(s.docs) - 1; i >= 0; i -= 1 do if s.docs[i] == d do unordered_remove(&s.docs, i)
}

@(private = "file")
load_font_faces :: proc(d: ^Document, s: ^Sheet) {
	for ch in s.chunks do for f in ch.fonts {
		if f.family in d.fonts_loaded || d.host.font_register == nil do continue
		bytes, ok := load_url(d, f.url, context.temp_allocator)
		if !ok do continue
		if register_font(d, f.family, bytes) do d.fonts_loaded[f.family] = true
	}
}

// Makes a font usable under `family`, like @font-face. The bytes are copied by the host.
register_font :: proc(d: ^Document, family: string, bytes: []u8) -> bool {
	if d.host.font_register == nil || !d.host.font_register(d.host.data, family, bytes) do return false
	fonts_reset(d)
	relayout_all(d)
	return true
}

@(private = "file")
relayout_all :: proc(d: ^Document) {
	mark :: proc(n: ^Node) {
		n.flags += {.Layout_Dirty}
		n.flags -= {.Intrinsic_Valid, .Segs_Valid, .Overflow_Valid, .Bounds_Valid, .Chunk_Valid}
		it := flat_iter(n)
		for c in flat_next(&it) do mark(c)
	}
	mark(d.root)
	d.viewport_dirty = true
	mark_paint(d.root)
	request_frame(d)
}

// Keyframes by name, as seen from the scope of `n`.
@(private)
find_keyframes :: proc(n: ^Node, name: Atom) -> ^Keyframes {
	look :: proc(root: ^Node, name: Atom) -> ^Keyframes {
		if root == nil || root.rare == nil do return nil
		#reverse for s in root.rare.sheets do if !s.disabled do #reverse for ch in s.chunks do #reverse for &k in ch.keyframes {
			if k.name == name do return &k
		}
		return nil
	}
	root := root_node(n)
	if k := look(root, name); k != nil do return k
	if n.rare != nil && n.rare.shadow != nil do if k := look(n.rare.shadow, name); k != nil do return k
	return look(n.doc.root, name)
}

// ---- mutation hooks ----

@(private = "file")
is_style_tag :: proc(n: ^Node) -> bool {return n.kind == .Element && atom_string(n.tag) == "style"}

// <style> elements own a sheet that follows their text and their place in the document.
@(private = "file")
style_element_update :: proc(n: ^Node) {
	root := root_node(n)
	attached := root.kind == .Document || root.kind == .Shadow_Root
	r := rare_get(n)
	if !attached {
		if r.owner_sheet != nil do for len(r.owner_sheet.docs) > 0 do document_forget_sheet(n.doc, r.owner_sheet)
		return
	}
	css := base.utf16_to_string(text_content(n, context.temp_allocator), context.temp_allocator)
	if r.owner_sheet == nil {
		r.owner_sheet = sheet_create(css)
		if m, ok := get_attribute(n, "media"); ok do sheet_set_media(r.owner_sheet, m)
	} else do sheet_set_text(r.owner_sheet, css)
	if len(r.owner_sheet.docs) > 0 do return
	// Cascade order is tree order among <style> elements; adopted sheets come after them.
	at := 0
	for p := root.first; p != nil && p != n; p = next_node(p, root) {
		if is_style_tag(p) && p.rare != nil && p.rare.owner_sheet != nil do if i, ok := slice.linear_search(rare_get(root).sheets[:], p.rare.owner_sheet); ok do at = i + 1
	}
	add_sheet(root, r.owner_sheet, at)
}

// Sheet of a <style> element, for insertRule and friends; created on demand. Owned by the element.
style_element_sheet :: proc(el: ^Element) -> ^Sheet {
	if rare_get(el).owner_sheet == nil {
		el.rare.owner_sheet = sheet_create("")
		style_element_update(el)
	}
	return el.rare.owner_sheet
}

@(private = "file")
subtree_inserted :: proc(n: ^Node) {
	if n.kind != .Element do return
	n.has_known, n.has_bits = 0, 0
	if is_style_tag(n) do style_element_update(n)
	if n.flags & {.Style_Self} == {} do n.flags += {.Style_Self}
	for c := n.first; c != nil; c = c.next do subtree_inserted(c)
}

@(private)
child_inserted :: proc(p, n: ^Node) {
	d := p.doc
	if n.kind == .Element {
		subtree_inserted(n)
		mark_style(n, {.Style_Self, .Style_Subtree})
	}
	if is_style_tag(p) do style_element_update(p)
	slots_changed(p, n)
	structure_changed(p, n.prev, n.next, {n})
	if .Svg in p.flags do svg_changed(p)
	mark_children_layout(p)
	if len(d.mutation_observers) > 0 do notify_children(p, {n}, nil, n.prev, n.next)
	if d.accessibility != nil do accessible_children_changed(p, {n})
}

@(private = "file")
slots_changed :: proc(p, n: ^Node) {
	d := p.doc
	if !d.has_shadow || !d.has_slots do return
	if p.rare != nil && p.rare.shadow != nil do assign_slots(p)
	if root := root_node(p); root.kind == .Shadow_Root do assign_slots(root.rare.host)
}

// `n` is about to leave the tree: nothing outside may keep pointing at its subtree's boxes.
@(private)
child_removing :: proc(p, n: ^Node) {
	d := p.doc
	if n.kind == .Text || n.kind == .Comment {
		selection_node_removed(d, n)
		return
	}
	leave_tree(n)
	if d.focus != nil && contains_composed(n, d.focus) {
		old := d.focus
		focus_forget(d)
		queue_event(old, .Blur)
		queue_event(old, .Focusout)
	}
	if d.capture != nil && contains_composed(n, d.capture) {
		queue_event(d.capture, .Lost_Pointer_Capture)
		d.capture = nil
	}
	if d.hover != nil && contains_composed(n, d.hover) {
		states_clear(d.hover, .Hover)
		d.hover = nil
	}
	if d.active != nil && contains_composed(n, d.active) {
		states_clear(d.active, .Active)
		d.active = nil
	}
	selection_node_removed(d, n)
}

@(private = "file")
states_clear :: proc(from: ^Node, s: State_Bit) {
	for n := from; n != nil; n = flat_parent(n) do set_state(n, s, false)
}

@(private = "file")
leave_tree :: proc(n: ^Node) {
	if n.kind == .Element {
		if n.cb != nil && n.style != nil && is_abs(n.style) do unregister_abs(n)
		if len(n.abs) > 0 {
			for c in n.abs do if c.cb == n do c.cb = nil
			clear(&n.abs)
		}
		if n.rare != nil && len(n.rare.animations) > 0 do animations_cancel(n)
	}
	n.cb = nil
	n.flags -= {.Laid_Out}
	n.flags += {.Layout_Dirty, .Entered}
	// mark_layout stops at a dirty box and relies on this: a dirty box has no valid runs or sizes, nor has anything above it
	n.flags -= {.Intrinsic_Valid, .Segs_Valid}
	it := flat_iter(n)
	for c in flat_next(&it) do leave_tree(c)
}

@(private)
child_removed :: proc(p, n, prev, next: ^Node) {
	d := p.doc
	style_tags_left(n)
	if is_style_tag(p) do style_element_update(p)
	slots_changed(p, n)
	structure_changed(p, prev, next, {n})
	if .Svg in p.flags do svg_changed(p)
	mark_children_layout(p)
	if len(d.mutation_observers) > 0 do notify_children(p, nil, {n}, prev, next)
	if d.accessibility != nil do accessible_children_changed(p, nil)
}

@(private = "file")
style_tags_left :: proc(n: ^Node) {
	if n.kind != .Element do return
	if is_style_tag(n) do style_element_update(n)
	for c := n.first; c != nil; c = c.next do style_tags_left(c)
}

// Bulk version: `added` were linked next to each other, or all children were unlinked.
@(private)
children_changed :: proc(p: ^Node, added, removed: []^Node) {
	prev := len(added) > 0 ? added[0].prev : nil
	next := len(added) > 0 ? added[len(added) - 1].next : nil
	children_moved(p, added, removed, prev, next)
}

@(private)
children_removed :: proc(p: ^Node, removed: []^Node, prev, next: ^Node) {children_moved(p, nil, removed, prev, next)}

@(private = "file")
children_moved :: proc(p: ^Node, added, removed: []^Node, prev, next: ^Node) {
	d := p.doc
	for n in added do if n.kind == .Element {
		subtree_inserted(n)
		mark_style(n, {.Style_Self, .Style_Subtree})
	}
	for n in removed do style_tags_left(n)
	if is_style_tag(p) do style_element_update(p)
	slots_changed(p, nil)
	structure_changed(p, prev, next, len(added) > 0 ? added : removed)
	if .Svg in p.flags do svg_changed(p)
	mark_children_layout(p)
	if len(d.mutation_observers) > 0 do notify_children(p, added, removed, prev, next)
	if d.accessibility != nil do accessible_children_changed(p, added)
}

@(private)
text_changed :: proc(n: ^Node) {
	p := n.parent
	if p == nil do return
	if is_style_tag(p) do style_element_update(p)
	selection_text_changed(n)
	mark_layout(n)
	mark_paint(n)
	if len(n.doc.mutation_observers) > 0 do notify_text(n)
	if n.doc.accessibility != nil {
		accessible_changed(n, .Value)
		accessible_live_change(p, n)
	}
}

// Attributes with a direct effect besides styling.
@(private)
attribute_effect :: proc(n: ^Node, name: Atom) {
	if .Svg in n.flags do svg_changed(n)
	switch atom_string(name) {
	case "slot":
		if n.parent != nil do slots_changed(n.parent, n)
	case "name":
		if atom_string(n.tag) == "slot" do slots_changed(n, n)
	case "value", "type", "checked", "placeholder", "rows", "cols", "maxlength", "readonly":
		if n.rare != nil && n.rare.control != nil do control_attribute_changed(n, name)
	case "disabled":
		disabled := has_attribute(n, "disabled")
		set_state(n, .Disabled, disabled)
		if disabled && n.doc.focus == n do blur(n)
	case "src":
		if atom_string(n.tag) == "img" {
			image_source_changed(n)
		}
	case "width", "height":
		if n.rare != nil && n.rare.canvas != nil do canvas_size_changed(n)
		else if is_replaced(n) do mark_layout_child(n)
	case "colspan", "rowspan": mark_layout_child(n)
	case "media":
		if n.rare != nil && n.rare.owner_sheet != nil do sheet_set_media(n.rare.owner_sheet, get_attribute(n, "media"))
	case "lang":
		if n == n.doc.html do n.doc.lang = strings.clone(get_attribute(n, "lang"), heap())
		mark_style(n, {.Style_Self, .Style_Subtree})
	case "inert":
		n.doc.has_inert = true
		if has_attribute(n, "inert") && n.doc.focus != nil && contains_composed(n, n.doc.focus) do blur(n.doc.focus)
		mark_moved(n)
	}
}

// Drops every reference the document holds to a dying node.
@(private)
forget_node :: proc(d: ^Document, n: ^Node) {
	if n.cb != nil && len(n.cb.abs) > 0 do unregister_abs(n)
	for c in n.abs do if c.cb == n do c.cb = nil
	if n.accessible_id != 0 do accessible_node_gone(n)
	if d.focus == n do focus_forget(d)
	if d.hover == n do d.hover = nil
	if d.active == n do d.active = nil
	if d.capture == n do d.capture = nil
	if d.ime_owner == n do d.ime_owner = nil
	if d.composition_target == n do d.composition_target = nil
	if d.commit_target == n do d.commit_target, d.commit_dropped = nil, true
	for i := len(d.event_queue) - 1; i >= 0; i -= 1 do if d.event_queue[i].node == n do ordered_remove(&d.event_queue, i)
	mouse_forget(d, n)
	drag_forget(d, n)
	selection_node_removed(d, n)
	if i, ok := slice.linear_search(d.layout_roots[:], n); ok do unordered_remove(&d.layout_roots, i)
	if i, ok := slice.linear_search(d.containers[:], n); ok do unordered_remove(&d.containers, i)
	if n.rare == nil do return
	if n.kind == .Shadow_Root || n.kind == .Document do if i, ok := slice.linear_search(d.scopes[:], n); ok do ordered_remove(&d.scopes, i)
	for l in n.rare.listeners do delete_key(&d.listeners, l.id)
	clear(&n.rare.listeners)
	observers_forget(d, n)
	animations_cancel(n)
	highlights_forget(d, n)
	if n.rare.slot != nil && n.rare.slot.rare != nil do if i, ok := slice.linear_search(n.rare.slot.rare.assigned[:], n); ok {
		ordered_remove(&n.rare.slot.rare.assigned, i)
	}
	for c in n.rare.assigned do if c.rare != nil && c.rare.slot == n do c.rare.slot = nil
}

// ---- frames ----

@(private)
request_frame :: proc(d: ^Document) {
	if d.frame_requested do return
	d.frame_requested = true
	if d.host.request_frame != nil do d.host.request_frame(d.host.data)
}

Frame_Callback :: struct { id: u64, data: rawptr, call: proc(data: rawptr, time: f64) }

// requestAnimationFrame. Dispose to cancel.
request_animation_frame :: proc(d: ^Document, data: rawptr, call: proc(data: rawptr, time: f64)) -> base.Disposable {
	id := new_id()
	append(&d.animation_frames, Frame_Callback{id, data, call})
	request_frame(d)
	return {d, id, proc(data: rawptr, id: u64) {
		doc := (^Document)(data)
		for f, i in doc.animation_frames do if f.id == id {
			ordered_remove(&doc.animation_frames, i)
			return
		}
	}}
}

// Runs one frame: animation frame callbacks, animations, style, layout, observers, painting. The commands are borrowed until
// the next call. document_handle_event calls this for gfx.Frame_Event and presents the result.
document_render :: proc(d: ^Document) -> []gfx.Command {
	d.frame += 1
	d.frame_requested = false
	d.frame_time = now_ms(d)
	d.animation_time = animation_clock(d)
	d.busy += 1
	if len(d.animation_frames) > 0 {
		list := slice.clone(d.animation_frames[:], context.temp_allocator)
		for f in list {
			// A callback may cancel a later one.
			for g, i in d.animation_frames do if g.id == f.id {
				ordered_remove(&d.animation_frames, i)
				f.call(f.data, d.frame_time)
				break
			}
		}
		checkpoint(d)
	}
	animations_tick(d)
	d.busy -= 1
	layout_flush(d)
	d.busy += 1
	for _ in 0 ..< 8 {
		if !resize_observers_run(d) do break
		checkpoint(d)
		d.busy -= 1
		layout_flush(d)
		d.busy += 1
	}
	intersection_observers_run(d)
	checkpoint(d)
	mouse_refresh(d)
	d.busy -= 1
	layout_flush(d)
	ime_update(d)
	paint_document(d)
	shape_cache_trim(d)
	images_trim(d)
	graveyard_sweep(d)
	return d.commands[:]
}

// Delivers what scripts would see at the end of a task: slot changes, focus events of removed elements, mutation records.
@(private)
checkpoint :: proc(d: ^Document) {
	if d.flushing_events do return
	d.flushing_events = true
	for _ in 0 ..< 100 {
		if len(d.event_queue) == 0 && !mutation_observers_run(d) do break
		events_flush(d)
	}
	d.flushing_events = false
}

// Delivers pending mutation records and queued events now, for code that changes the document outside of a callback of this
// package (timers, async completions) and needs its observers to run before the next frame.
document_checkpoint :: proc(d: ^Document) {
	d.busy += 1
	checkpoint(d)
	d.busy -= 1
	graveyard_sweep(d)
}

@(private = "file")
environment_changed :: proc(d: ^Document) {
	changed, rebuild := media_refresh(d)
	if rebuild do for root in d.scopes do scope_changed(root)
	if changed do for c := d.root.first; c != nil; c = c.next do if c.kind == .Element do mark_style(c, {.Style_Self, .Style_Subtree})
	if changed do queue_event(d.window, .Media_Change)
}

// New viewport size in points and device pixel ratio. Fires `resize` on the window.
document_resize :: proc(d: ^Document, width, height, scale: f64) {
	if d.width == width && d.height == height && d.scale == scale do return
	rescale := d.scale != scale
	d.width, d.height, d.scale = width, height, scale
	d.viewport_dirty = true
	style_cache_clear(d) // may hold vw/vh lengths
	restyle_viewport_users(d.root)
	environment_changed(d)
	if rescale {
		for _, g in d.gradients do g.stale = true
		mark_paint(d.root)
	}
	request_frame(d)
	e := Event{type = .Resize}
	dispatch(d.window, &e)
}

@(private = "file")
restyle_viewport_users :: proc(n: ^Node) {
	it := flat_iter(n)
	for c in flat_next(&it) do if c.kind == .Element {
		if c.style != nil && c.style.uses_viewport do mark_style(c, {.Style_Self})
		restyle_viewport_users(c)
	}
}

// document.visibilityState. Call it with false when the window is minimized, hidden or fully covered, and with true when it can be
// seen again. Fires .Visibility_Change on doc.root. While hidden, transitions and animations (also those of `animate`) stand still
// and continue where they stopped; their events wait as well. Documents start visible.
document_set_visible :: proc(d: ^Document, visible: bool) {
	if d.hidden == !visible do return
	now := now_ms(d)
	if visible do d.hidden_total += now - d.hidden_since
	else do d.hidden_since = now
	d.hidden = !visible
	if visible do request_frame(d)
	e := Event{type = .Visibility_Change}
	dispatch(d.root, &e)
	document_checkpoint(d)
}

@(private)
animation_clock :: proc(d: ^Document) -> f64 {return (d.hidden ? d.hidden_since : now_ms(d)) - d.hidden_total}

document_set_appearance :: proc(d: ^Document, dark, high_contrast, reduced_motion: bool) {
	if d.dark == dark && d.high_contrast == high_contrast && d.reduced_motion == reduced_motion do return
	d.dark, d.high_contrast, d.reduced_motion = dark, high_contrast, reduced_motion
	style_cache_clear(d) // light-dark() depends on it
	environment_changed(d)
	for c := d.root.first; c != nil; c = c.next do if c.kind == .Element do mark_style(c, {.Style_Self, .Style_Subtree})
	mark_paint(d.root)
}
