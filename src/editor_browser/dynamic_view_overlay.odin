// Ported from vscode/src/vs/editor/browser/view/dynamicViewOverlay.ts (MIT)
//
// Upstream's overlays return HTML text for a line, and the line is replaced if the text differs from the last one. Here they write into
// an Overlay_Html: the same description of nodes as bytes, cheap to compare and replayed through dom.Builder without parsing HTML.
package editor_browser

import "base:intrinsics"
import "base:runtime"
import "hc:base"
import "hc:dom"
import ec "hc:editor_common"

// Paints something in every visible line: selections, guides, line numbers. Set up like a View_Part (view_part.odin).
Dynamic_View_Overlay :: struct {
	using handler:  ec.View_Event_Handler,
	ctx:            ^ec.View_Context, // borrowed from the view
	store:          base.Disposable_Store, // disposed before `destroy` is called
	prepare_render: proc(data: rawptr, ctx: ^Rendering_Context),
	// Appends what the overlay shows in `line_number`; usually overlay_append of what prepare_render collected.
	render:         proc(data: rawptr, start_line_number, line_number: int, out: ^Overlay_Html),
	destroy:        proc(data: rawptr), // may be nil
}

// Subscribes to the view events. Set the callbacks afterwards.
dynamic_view_overlay_init :: proc(o: ^Dynamic_View_Overlay, data: rawptr, ctx: ^ec.View_Context) {
	o^ = {ctx = ctx}
	ec.view_event_handler_init(&o.handler, data)
	ec.view_context_add_event_handler(ctx, &o.handler)
}

dynamic_view_overlay_destroy :: proc(o: ^Dynamic_View_Overlay) {
	if o == nil do return
	ec.view_context_remove_event_handler(o.ctx, &o.handler)
	base.store_destroy(&o.store)
	if o.destroy != nil do o.destroy(o.data)
}

// ---------------------------------------------------------------------------------------------------------------------

// A list of nodes in a compact form. The zero value is ready to use; free with overlay_html_destroy. Strings are copied into it.
// Two of them show the same if their bytes are equal.
//
//	overlay_open(out, div, "cslr selected-text")       // div := dom.atom("div")
//	overlay_style_px(out, .Left, 12)
//	overlay_close(out)
Overlay_Html :: struct {
	bytes: [dynamic]u8,
}

overlay_html_destroy :: proc(h: ^Overlay_Html) {
	delete(h.bytes)
	h^ = {}
}

overlay_html_clear :: proc(h: ^Overlay_Html) {clear(&h.bytes)}

overlay_html_is_empty :: proc(h: ^Overlay_Html) -> bool {return len(h.bytes) == 0}

overlay_html_equals :: proc(a, b: ^Overlay_Html) -> bool {return string(a.bytes[:]) == string(b.bytes[:])}

@(private = "file")
Op :: enum u8 {
	Open,
	Open_Svg,
	Close,
	Px,
	Style,
	Var,
	Attr,
	Text,
}

@(private = "file")
put :: proc(h: ^Overlay_Html, value: $T) where !intrinsics.type_is_string(T) {
	if h.bytes.allocator.procedure == nil do h.bytes.allocator = runtime.heap_allocator()
	v := value
	append(&h.bytes, ..(cast([^]u8)&v)[:size_of(T)])
}

@(private = "file")
put_string :: proc(h: ^Overlay_Html, s: string) {
	put(h, u32(len(s)))
	append(&h.bytes, s)
}

// <tag class="...">
overlay_open :: proc(h: ^Overlay_Html, tag: dom.Atom, class := "") {
	put(h, Op.Open)
	put(h, tag)
	put_string(h, class)
}

// The same for <svg> and the elements in it.
overlay_open_svg :: proc(h: ^Overlay_Html, tag: dom.Atom, class := "") {
	put(h, Op.Open_Svg)
	put(h, tag)
	put_string(h, class)
}

overlay_close :: proc(h: ^Overlay_Html) {put(h, Op.Close)}

// style="left:12px"
overlay_style_px :: proc(h: ^Overlay_Html, prop: dom.Prop, value: f64) {
	put(h, Op.Px)
	put(h, prop)
	put(h, value)
}

// One property; `value` is CSS text.
overlay_style :: proc(h: ^Overlay_Html, prop: dom.Prop, value: string) {
	put(h, Op.Style)
	put(h, prop)
	put_string(h, value)
}

// style="--name:value"
overlay_var :: proc(h: ^Overlay_Html, name, value: string) {
	put(h, Op.Var)
	put_string(h, name)
	put_string(h, value)
}

overlay_attr :: proc(h: ^Overlay_Html, name, value: string) {
	put(h, Op.Attr)
	put_string(h, name)
	put_string(h, value)
}

overlay_text :: proc(h: ^Overlay_Html, text: string) {
	put(h, Op.Text)
	put_string(h, text)
}

// Concatenation.
overlay_append :: proc(h: ^Overlay_Html, other: ^Overlay_Html) {
	if h.bytes.allocator.procedure == nil do h.bytes.allocator = runtime.heap_allocator()
	append(&h.bytes, ..other.bytes[:])
}

@(private = "file")
take :: proc(rest: ^[]u8, $T: typeid) -> T {
	v := intrinsics.unaligned_load(cast(^T)raw_data(rest^))
	rest^ = rest[size_of(T):]
	return v
}

@(private = "file")
take_string :: proc(rest: ^[]u8) -> string {
	n := int(take(rest, u32))
	s := string(rest[:n])
	rest^ = rest[n:]
	return s
}

// Creates the nodes inside the open element of the builder.
overlay_build :: proc(h: ^Overlay_Html, b: ^dom.Builder) {
	rest := h.bytes[:]
	for len(rest) > 0 {
		switch take(&rest, Op) {
		case .Open:
			tag := take(&rest, dom.Atom)
			dom.build_open_atom(b, tag, take_string(&rest))
		case .Open_Svg:
			tag := take(&rest, dom.Atom)
			n := dom.build_open_atom(b, tag, take_string(&rest))
			n.flags += {.Svg}
		case .Close: dom.build_close(b)
		case .Px:
			prop := take(&rest, dom.Prop)
			dom.build_style_px(b, prop, take(&rest, f64))
		case .Style:
			prop := take(&rest, dom.Prop)
			dom.build_style(b, prop, take_string(&rest))
		case .Var:
			name := take_string(&rest)
			dom.build_var(b, name, take_string(&rest))
		case .Attr:
			name := take_string(&rest)
			dom.build_attr(b, name, take_string(&rest))
		case .Text: dom.build_text_utf8(b, take_string(&rest))
		}
	}
}
