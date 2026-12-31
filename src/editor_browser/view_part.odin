// Ported from vscode/src/vs/editor/browser/view/viewPart.ts (MIT)
package editor_browser

import "core:strconv"
import "hc:base"
import "hc:dom"
import ec "hc:editor_common"

// `ViewPart`: something of the view that receives view events and renders in every frame that needs it.
//
//	Rulers :: struct {
//		using part: View_Part,
//		...
//	}
//	rulers_create :: proc(ctx: ^ec.View_Context) -> ^Rulers {
//		r := new(Rulers)
//		view_part_init(&r.part, r, ctx)
//		r.render = proc(data: rawptr, ctx: ^Restricted_Rendering_Context) {...}
//		r.destroy = proc(data: rawptr) {...} // frees the DOM nodes and `data`
//		r.on_scroll_changed = proc(data: rawptr, e: ec.View_Scroll_Changed_Event) -> bool {...}
//		return r
//	}
//
// `data` belongs to View_Event_Handler and goes to every callback. Parts live on the heap: the view keeps pointers to them.
View_Part :: struct {
	using handler:    ec.View_Event_Handler,
	ctx:              ^ec.View_Context, // `_context`, borrowed from the view
	store:            base.Disposable_Store, // disposed before `destroy` is called
	on_before_render: proc(data: rawptr, viewport_data: ^ec.Viewport_Data), // may be nil
	prepare_render:   proc(data: rawptr, ctx: ^Rendering_Context), // may read geometry, must not write; may be nil
	render:           proc(data: rawptr, ctx: ^Restricted_Rendering_Context), // writes, must not read geometry; may be nil
	destroy:          proc(data: rawptr), // may be nil
}

// Subscribes to the view events. Set the callbacks afterwards.
view_part_init :: proc(p: ^View_Part, data: rawptr, ctx: ^ec.View_Context) {
	p^ = {ctx = ctx}
	ec.view_event_handler_init(&p.handler, data)
	ec.view_context_add_event_handler(ctx, &p.handler)
}

// `dispose` of every part.
view_part_destroy :: proc(p: ^View_Part) {
	if p == nil do return
	ec.view_context_remove_event_handler(p.ctx, &p.handler)
	base.store_destroy(&p.store)
	if p.destroy != nil do p.destroy(p.data)
}

Part_Fingerprint :: enum u8 {
	None,
	Content_Widgets,
	Overflowing_Content_Widgets,
	Overflow_Guard,
	Overlay_Widgets,
	Overflowing_Overlay_Widgets,
	Scrollable_Element,
	Text_Area,
	View_Lines,
	Minimap,
}

part_fingerprints_write :: proc(target: ^dom.Element, part_id: Part_Fingerprint) {
	buf: [8]u8
	dom.set_attribute(target, "data-mprt", strconv.write_int(buf[:], i64(part_id), 10))
}

part_fingerprints_read :: proc(target: ^dom.Element) -> Part_Fingerprint {
	r, ok := strconv.parse_int(dom.get_attribute(target, "data-mprt"), 10)
	if !ok || r < 0 || r > int(max(Part_Fingerprint)) do return .None
	return Part_Fingerprint(r)
}

// The fingerprints from below `stop_at` down to `child`.
part_fingerprints_collect :: proc(child: ^dom.Element, stop_at: ^dom.Element, allocator := context.temp_allocator) -> []Part_Fingerprint {
	count := 0
	for c := child; c != nil && c != c.doc.body && c != stop_at; c = dom.parent_element(c) do if c.kind == .Element do count += 1
	result := make([]Part_Fingerprint, count, allocator)
	i := count
	for c := child; i > 0; c = dom.parent_element(c) do if c.kind == .Element {
		i -= 1
		result[i] = part_fingerprints_read(c)
	}
	return result
}
