// Ported from vscode/src/vs/editor/common/viewModel/glyphLanesModel.ts (MIT)
package editor_common

@(private = "file")
Lane_Set :: bit_set[Glyph_Margin_Lane;u8]

// Which lanes of the glyph margin are used by which line.
Glyph_Margin_Lanes_Model :: struct {
	lanes:          [dynamic]Lane_Set, // by line number
	persist:        Lane_Set,
	required_lanes: int, // always render at least one lane
}

glyph_margin_lanes_model_init :: proc(m: ^Glyph_Margin_Lanes_Model, max_line: int, allocator := context.allocator) {
	m^ = {}
	m.lanes.allocator = allocator
	glyph_margin_lanes_model_reset(m, max_line)
}

glyph_margin_lanes_model_destroy :: proc(m: ^Glyph_Margin_Lanes_Model) {
	delete(m.lanes)
	m^ = {}
}

// Persistent lanes stay.
glyph_margin_lanes_model_reset :: proc(m: ^Glyph_Margin_Lanes_Model, max_line: int) {
	clear(&m.lanes)
	resize(&m.lanes, max_line + 1)
	m.required_lanes = 1
}

glyph_margin_lanes_model_push :: proc(m: ^Glyph_Margin_Lanes_Model, lane: Glyph_Margin_Lane, range: Range, persist := false) {
	if persist do m.persist += {lane}
	if range.end_line_number >= len(m.lanes) do resize(&m.lanes, range.end_line_number + 1)
	for i in range.start_line_number ..= range.end_line_number {
		m.lanes[i] += {lane}
		m.required_lanes = max(m.required_lanes, card(m.lanes[i] + m.persist))
	}
}

// At least one lane, from left to right. Only the first `count` entries are valid.
glyph_margin_lanes_model_get_lanes_at_line :: proc(
	m: ^Glyph_Margin_Lanes_Model,
	line_number: int,
) -> (
	lanes: [3]Glyph_Margin_Lane,
	count: int,
) {
	set := m.persist
	if line_number >= 0 && line_number < len(m.lanes) do set += m.lanes[line_number]
	for lane in Glyph_Margin_Lane {
		if lane not_in set do continue
		lanes[count] = lane
		count += 1
	}
	if count == 0 do return {0 = .Center}, 1
	return
}
