// Ported from vscode/src/vs/base/common/layout.ts (MIT)
package base

Anchor :: struct {
	x, y:          f64,
	width, height: Maybe(f64),
}

Anchor_Alignment :: enum u8 {
	Left,
	Right,
}

Anchor_Position :: enum u8 {
	Below,
	Above,
}

Anchor_Axis_Alignment :: enum u8 {
	Vertical,
	Horizontal,
}

Layout_Rect :: struct {
	top, left, width, height: f64,
}

Layout_Size :: struct {
	width, height: f64,
}

Layout_Anchor_Position :: enum u8 {
	Before,
	After,
}

Layout_Anchor_Mode :: enum u8 {
	Avoid,
	Align,
}

Layout_Anchor :: struct {
	offset, size: f64,
	mode:         Layout_Anchor_Mode,
	position:     Layout_Anchor_Position,
}

Layout_Outcome :: enum u8 {
	Ok,
	Flipped,
	Overlap,
}

Layout_Result :: struct {
	position: f64,
	result:   Layout_Outcome,
}

// Lays out a one dimensional view next to an anchor in a viewport. Returns the view offset within the viewport.
layout :: proc(viewport_size, view_size: f64, anchor: Layout_Anchor) -> Layout_Result {
	is_align := anchor.mode == .Align
	after := anchor.offset if is_align else anchor.offset + anchor.size
	before := anchor.offset + anchor.size if is_align else anchor.offset

	if anchor.position == .Before {
		if view_size <= viewport_size - after do return {after, .Ok} // happy case, lay it out after the anchor
		if view_size <= before do return {before - view_size, .Flipped} // ok case, lay it out before the anchor
		return {max(viewport_size - view_size, 0), .Overlap} // sad case, lay it over the anchor
	}
	if view_size <= before do return {before - view_size, .Ok} // happy case, lay it out before the anchor
	if view_size <= viewport_size - after && before < view_size / 2 {
		return {after, .Flipped} // ok case, lay it out after the anchor
	}
	return {0, .Overlap} // sad case, lay it over the anchor
}

Layout_2d_Options :: struct {
	anchor_alignment:      Anchor_Alignment,
	anchor_position:       Anchor_Position,
	anchor_axis_alignment: Anchor_Axis_Alignment,
}

Layout_2d_Result :: struct {
	top, left, bottom, right: f64,
	anchor_alignment:         Anchor_Alignment,
	anchor_position:          Anchor_Position,
}

layout2d :: proc(viewport: Layout_Rect, view: Layout_Size, anchor: Layout_Rect, options := Layout_2d_Options{}) -> Layout_2d_Result {
	alignment, position := options.anchor_alignment, options.anchor_position
	is_vertical := options.anchor_axis_alignment == .Vertical
	vertical := Layout_Anchor {
		offset   = anchor.top - viewport.top if is_vertical else anchor.top,
		size     = anchor.height,
		position = .Before if position == .Below else .After,
		mode     = .Avoid if is_vertical else .Align,
	}
	horizontal := Layout_Anchor {
		offset   = anchor.left,
		size     = anchor.width,
		position = .Before if alignment == .Left else .After,
		mode     = .Align if is_vertical else .Avoid,
	}

	top, left: f64
	// The main axis comes first. If the view then intersects the anchor on that axis, it must avoid it on the other one.
	for step in 0 ..< 2 {
		if (step == 0) == is_vertical {
			result := layout(viewport.height, view.height, vertical)
			top = result.position + viewport.top
			if result.result == .Flipped do position = .Above if position == .Below else .Below
			if step == 0 && range_intersects({top, top + view.height}, {vertical.offset, vertical.offset + vertical.size}) {
				horizontal.mode = .Avoid
			}
		} else {
			result := layout(viewport.width, view.width, horizontal)
			left = result.position
			if result.result == .Flipped do alignment = .Right if alignment == .Left else .Left
			if step == 0 && range_intersects({left, left + view.width}, {horizontal.offset, horizontal.offset + horizontal.size}) {
				vertical.mode = .Avoid
			}
		}
	}
	return {
		top              = top,
		left             = left,
		bottom           = viewport.height - (top + view.height),
		right            = viewport.width - (left + view.width),
		anchor_alignment = alignment,
		anchor_position  = position,
	}
}
