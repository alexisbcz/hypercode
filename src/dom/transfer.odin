// DataTransfer for the clipboard and drag and drop, and the drag session.
package dom

import "core:slice"
import "core:strings"
import "hc:base"
import "hc:gfx"

// `data` is UTF-8 for text formats. Formats are MIME types: "text/plain", "text/html", "text/uri-list" or private names.
Transfer_Item :: struct { format: string, data: []u8 }

Drop_Effect :: enum u8 { None, Copy, Move, Link }

Data_Transfer :: struct {
	items:          [dynamic]Transfer_Item, // owned copies
	files:          [dynamic]string, // paths of dropped files, owned
	doc:            ^Document,
	clipboard:      bool, // reads come from the system clipboard
	drop_effect:    Drop_Effect, // set it in dragover to choose the feedback
	effect_allowed: gfx.Drag_Operations, // set it in dragstart; empty = all
	label:          string16, // text of the drag image
}

@(private = "file")
allocator_of :: proc(t: ^Data_Transfer) -> (a: type_of(context.allocator)) {
	if t.items.allocator.procedure == nil do t.items.allocator = context.allocator
	return t.items.allocator
}

// dataTransfer.setData(format, data)
transfer_set_data :: proc(t: ^Data_Transfer, format, data: string) {
	a := allocator_of(t)
	bytes := slice.clone(transmute([]u8)data, a)
	for &it in t.items do if it.format == format {
		delete(it.data, a)
		it.data = bytes
		return
	}
	append(&t.items, Transfer_Item{strings.clone(format, a), bytes})
}

transfer_set_text :: proc(t: ^Data_Transfer, text: string16) {
	transfer_set_data(t, "text/plain", base.utf16_to_string(text, context.temp_allocator))
}

// dataTransfer.getData(format); "" when absent. Borrowed for the duration of the event.
transfer_get_data :: proc(t: ^Data_Transfer, format: string) -> string {
	for it in t.items do if it.format == format do return string(it.data)
	if t.clipboard && t.doc != nil && t.doc.host.clipboard_read != nil {
		return string(t.doc.host.clipboard_read(t.doc.host.data, format, context.temp_allocator))
	}
	return ""
}

transfer_get_text :: proc(t: ^Data_Transfer) -> string16 {
	return base.string_to_utf16(transfer_get_data(t, "text/plain"), context.temp_allocator)
}

// dataTransfer.types.includes(format). "Files" stands for dropped or copied files.
transfer_has :: proc(t: ^Data_Transfer, format: string) -> bool {
	if format == "Files" do return len(transfer_files(t)) > 0
	for it in t.items do if it.format == format do return true
	return t.clipboard && transfer_get_data(t, format) != ""
}

// Paths of the files. Borrowed.
transfer_files :: proc(t: ^Data_Transfer) -> []string {
	if t.clipboard && len(t.files) == 0 {
		list := transfer_get_data(t, "text/x-file-paths") // one path per line, see host_from_window
		t.files.allocator = allocator_of(t)
		for line in strings.split_lines(list, context.temp_allocator) do if line != "" do append(&t.files, strings.clone(line, t.files.allocator))
	}
	return t.files[:]
}

// dataTransfer.setDragImage: the native session draws `label` under the pointer.
transfer_set_drag_label :: proc(t: ^Data_Transfer, label: string16) {
	a := allocator_of(t)
	base.text_delete_utf16(t.label, a)
	t.label = string16(slice.clone(base.text_units(label), a))
}

// dataTransfer.clearData()
transfer_clear :: proc(t: ^Data_Transfer) {
	a := allocator_of(t)
	for it in t.items {
		delete(it.format, a)
		delete(it.data, a)
	}
	clear(&t.items)
	for f in t.files do delete(f, a)
	clear(&t.files)
	base.text_delete_utf16(t.label, a)
	t.label = {}
}

transfer_destroy :: proc(t: ^Data_Transfer) {
	transfer_clear(t)
	delete(t.items)
	delete(t.files)
	t^ = {}
}

// ---- drag session ----

@(private)
Drag_State :: struct {
	active:   bool,
	native:   bool, // the OS runs the session and reports Drag_Events
	source:   ^Element, // nil for drags from outside
	over:     ^Element,
	transfer: Data_Transfer,
	accepted: bool,
	x, y:     f64,
}

@(private)
drag_forget :: proc(d: ^Document, n: ^Node) {
	if d.drag.source == n do d.drag.source = nil
	if d.drag.over == n do d.drag.over = nil
}

@(private)
draggable_ancestor :: proc(el: ^Element) -> ^Element {
	for n := el; n != nil; n = flat_parent(n) do if n.kind == .Element do if v, ok := get_attribute(n, "draggable"); ok do return v == "true" ? n : nil
	return nil
}

@(private = "file")
drag_event :: proc(d: ^Document, type: Event_Type) -> Event {
	e := mouse_event(d, type)
	e.client_x, e.client_y = d.drag.x, d.drag.y
	e.transfer = &d.drag.transfer
	return e
}

@(private)
drag_begin :: proc(d: ^Document, source: ^Element) -> bool {
	g := &d.drag
	g.transfer.items.allocator, g.transfer.files.allocator = d.allocator, d.allocator
	transfer_clear(&g.transfer)
	g.transfer.doc = d
	g.transfer.effect_allowed = {}
	g.transfer.drop_effect = .None
	g.x, g.y = d.mouse.down_x, d.mouse.down_y
	g.source, g.over, g.accepted = source, nil, false
	e := drag_event(d, .Drag_Start)
	if !dispatch(source, &e) || .Destroyed in source.flags || g.source == nil {
		transfer_clear(&g.transfer)
		g.source = nil
		return false
	}
	g.active, g.native = true, false
	pressed := d.mouse.pressed[0]
	delete_key(&d.mouse.pressed, 0)
	if pressed != nil && .Destroyed not_in pressed.flags {
		c := mouse_event(d, .Pointer_Cancel)
		dispatch(pressed, &c)
	}
	if d.capture != nil do release_pointer_capture(d.capture)
	set_hover(d, nil)
	if d.host.start_drag != nil {
		content: gfx.Clipboard_Content
		custom := make([dynamic]gfx.Clipboard_Custom, 0, len(g.transfer.items) + 1, context.temp_allocator)
		for it in g.transfer.items do switch it.format {
		case "text/plain": content.text = base.string_to_utf16(string(it.data), context.temp_allocator)
		case "text/html": content.html = string(it.data)
		case: append(&custom, gfx.Clipboard_Custom{it.format, it.data})
		}
		if len(custom) == 0 && len(content.text) == 0 do append(&custom, gfx.Clipboard_Custom{"dom-drag", {1}})
		content.paths = g.transfer.files[:]
		content.custom = custom[:]
		allowed := g.transfer.effect_allowed
		if allowed == {} do allowed = {.Copy, .Move, .Link}
		label := g.transfer.label
		if len(label) == 0 do label = string16(text_content_visible(source))
		src := gfx.Drag_Source{
			content = content, allowed = allowed, label = base.utf16_to_string(label, context.temp_allocator), data = d,
			on_end = proc(data: rawptr, operation: gfx.Drag_Operation) {
				doc := (^Document)(data)
				if !doc.drag.active do return
				effects := [gfx.Drag_Operation]Drop_Effect{.None = .None, .Copy = .Copy, .Move = .Move, .Link = .Link}
				if operation == .None || !doc.drag.accepted do doc.drag.transfer.drop_effect = effects[operation]
				drag_end(doc)
				document_checkpoint(doc)
			},
		}
		g.native = d.host.start_drag(d.host.data, src)
	}
	if !g.native do drag_move(d, d.mouse.x, d.mouse.y)
	return true
}

@(private = "file")
text_content_visible :: proc(n: ^Node) -> []u16 {
	t := base.text_units(text_content(n, context.temp_allocator))
	return t[:min(len(t), 80)]
}

// One dragover round. Returns whether a drop is possible here.
@(private = "file")
drag_over :: proc(d: ^Document, x, y: f64) -> bool {
	g := &d.drag
	g.x, g.y = x, y
	if g.source != nil {
		e := drag_event(d, .Drag)
		dispatch(g.source, &e)
	}
	el, _ := hit_test(d, x, y)
	if el == nil do el = d.html
	if el != g.over {
		old := g.over
		g.over = el
		e := drag_event(d, .Drag_Enter)
		e.related_target = old
		dispatch(el, &e)
		if old != nil && .Destroyed not_in old.flags {
			l := drag_event(d, .Drag_Leave)
			l.related_target = el
			dispatch(old, &l)
		}
	}
	if g.over == nil do return false
	g.transfer.drop_effect = .Copy
	if g.source != nil && g.transfer.effect_allowed == {.Move} do g.transfer.drop_effect = .Move
	e := drag_event(d, .Drag_Over)
	dispatch(g.over, &e)
	g.accepted = e.default_prevented && g.transfer.drop_effect != .None
	return g.accepted
}

@(private)
drag_move :: proc(d: ^Document, x, y: f64) {
	ok := drag_over(d, x, y)
	update_cursor(d, !ok ? .Not_Allowed : d.drag.transfer.drop_effect == .Copy ? .Copy : d.drag.transfer.drop_effect == .Link ? .Alias : .Default)
	d.paint_dirty = true
	request_frame(d)
}

@(private = "file")
drag_drop :: proc(d: ^Document) {
	g := &d.drag
	over := g.over
	g.over = nil
	if over == nil || .Destroyed in over.flags do return
	e := drag_event(d, g.accepted ? .Drop : .Drag_Leave)
	dispatch(over, &e)
}

@(private = "file")
drag_end :: proc(d: ^Document) {
	g := &d.drag
	source := g.source
	g.active, g.native, g.source, g.over = false, false, nil, nil
	if source != nil && .Destroyed not_in source.flags {
		e := drag_event(d, .Drag_End)
		dispatch(source, &e)
	}
	transfer_clear(&g.transfer)
	g.accepted = false
	d.mouse.version = 0
	d.paint_dirty = true
	request_frame(d)
}

// Ends a drag that this package runs itself.
@(private)
drag_finish :: proc(d: ^Document, drop: bool) {
	if !drop do d.drag.accepted = false
	drag_drop(d)
	if !d.drag.accepted do d.drag.transfer.drop_effect = .None
	drag_end(d)
	d.cursor = .None
	update_cursor(d, .Default)
}

@(private)
handle_drag :: proc(d: ^Document, e: gfx.Drag_Event) -> bool {
	g := &d.drag
	d.mouse.mods = e.mods
	x, y := f64(e.pos.x), f64(e.pos.y)
	switch e.phase {
	case .Enter, .Over:
		if g.source == nil && !g.active {
			g.active, g.native = true, true
			g.transfer.items.allocator, g.transfer.files.allocator = d.allocator, d.allocator
			transfer_clear(&g.transfer)
			g.transfer.doc = d
			for p in e.paths do append(&g.transfer.files, strings.clone(p, d.allocator))
			if len(e.text) > 0 do transfer_set_text(&g.transfer, e.text)
		}
		return drag_over(d, x, y)
	case .Leave:
		g.accepted = false
		drag_drop(d)
		if g.source == nil do drag_end(d)
		return false
	case .Drop:
		ok := drag_over(d, x, y)
		drag_drop(d)
		if g.source == nil do drag_end(d)
		return ok
	}
	return false
}

// Label next to the pointer for drags without a native session.
@(private)
paint_drag_label :: proc(p: ^Painter) {
	d := p.doc
	if !d.drag.active || d.drag.native || d.drag.source == nil || d.body == nil || d.body.style == nil do return
	text := base.text_units(d.drag.transfer.label)
	if len(text) == 0 do text = text_content_visible(d.drag.source)
	if len(text) == 0 do return
	sh := shape_text(d, d.body.style, text)
	defer shaped_release(d, sh)
	x, y := f32(d.drag.x + 12), f32(d.drag.y + 12)
	h := f32(sh.font.ascent + sh.font.descent) + 6
	append(p.out, gfx.Cmd_Rect{rect = {x, y, f32(sh.width) + 12, h}, radii = {4, 4, 4, 4}, fill = {0.15, 0.15, 0.15, 0.85}})
	glyphs := paint_alloc(p, gfx.Glyph, len(sh.run.glyphs))
	copy(glyphs, sh.run.glyphs)
	append(p.out, gfx.Cmd_Glyphs{{x + 6, y + 3 + f32(sh.font.ascent)}, glyphs, {1, 1, 1, 1}})
}
