// Per-node layout results.
package dom

import "core:math"

NAN :: math.nan_f64
@(private)
is_nan :: proc(v: f64) -> bool {return v != v}

Box :: struct { x, y, w, h: f64 }

@(private)
Layout_Key :: struct { w, h, cb_w, cb_h: f64 } // border-box width; NaN = auto height or indefinite

// Geometry is relative to the border box of `cb`, before its scrolling.
@(private)
Box_Data :: struct {
	cb:                 ^Node, // container the position refers to
	x, y, w, h:         f64, // border box
	static_x, static_y: f64, // where an absolutely positioned box would be in flow, relative to its flat parent box
	static_space:       [2]f64, // room the static position may be aligned in
	static_align:       [2]f32, // 0 start, 0.5 center, 1 end
	pad, bord:          [4]f64,
	mar:                [4]f64, // used margins
	base_first, base_last: f64, // baselines from the border-box top, NaN when none
	laid:               Layout_Key,
	min_w, max_w:       f64, // intrinsic border-box widths
	segs:               [dynamic]^Inline, // inline runs of a block container
	ifc:                ^Inline, // run an inline-level node or text belongs to
	first_frag:         i32,
	abs:                [dynamic]^Node, // absolutely positioned boxes this node contains
	scroll_x, scroll_y: f64,
	bar_w, bar_h:       f64, // space reserved for the vertical and horizontal scrollbar
	overflow:           Box, // scrollable overflow, relative to the padding box
	bounds:             Box, // painted area, relative to the border box
	layers:             ^Layers,
	chunk:              ^Chunk,
}

@(private)
box_init :: proc(n: ^Node) {
	n.segs.allocator = n.doc.allocator
	n.abs.allocator = n.doc.allocator
	n.base_first, n.base_last = NAN(), NAN()
	n.first_frag = -1
}

@(private)
box_free :: proc(n: ^Node) {
	for s in n.segs do inline_free(n.doc, s)
	delete(n.segs)
	delete(n.abs)
	layers_free(n)
	chunk_free(n)
}

@(private)
box_union :: proc(a, b: Box) -> Box {
	if a.w <= 0 && a.h <= 0 do return b
	if b.w <= 0 && b.h <= 0 do return a
	x, y := min(a.x, b.x), min(a.y, b.y)
	return {x, y, max(a.x + a.w, b.x + b.w) - x, max(a.y + a.h, b.y + b.h) - y}
}

@(private)
box_intersect :: proc(a, b: Box) -> Box {
	x, y := max(a.x, b.x), max(a.y, b.y)
	return {x, y, max(0, min(a.x + a.w, b.x + b.w) - x), max(0, min(a.y + a.h, b.y + b.h) - y)}
}

@(private)
box_overlaps :: proc(a, b: Box) -> bool {
	return a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h
}

box_contains :: proc(b: Box, x, y: f64) -> bool {return x >= b.x && x < b.x + b.w && y >= b.y && y < b.y + b.h}

@(private)
is_scroller :: proc(s: ^Style) -> bool {
	return s.overflow_x == .Auto || s.overflow_x == .Scroll || s.overflow_x == .Hidden || s.overflow_y == .Auto || s.overflow_y == .Scroll || s.overflow_y == .Hidden
}

@(private)
clips :: proc(s: ^Style) -> bool {return s.overflow_x != .Visible || s.overflow_y != .Visible || .Paint in s.contain}

@(private)
is_abs :: proc(s: ^Style) -> bool {return s.position == .Absolute || s.position == .Fixed}

@(private)
is_inline_level :: proc(s: ^Style) -> bool {
	#partial switch s.display {
	case .Inline, .Inline_Block, .Inline_Flex, .Inline_Grid, .Inline_Table: return true
	}
	return false
}
