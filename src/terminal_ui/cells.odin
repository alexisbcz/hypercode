// Ported from xterm.js/addons/addon-webgl/src/CellColorResolver.ts (MIT)
// Rows of the whole buffer as cells with resolved colours. The visible rows come from terminal.frame_next_row; this is for the
// others: the sticky header, and the cell under the cursor.
package terminal_ui

import "hc:terminal"

@(private = "file")
Flag :: enum u16 {
	Bold,
	Italic,
	Faint,
	Blink,
	Inverse,
	Invisible,
	Strikethrough,
	Overline,
}

@(private = "file")
UNDERLINE_SHIFT :: 8

// The cells of a buffer row, in temporary memory.
@(private)
buffer_row :: proc(v: ^Terminal_View, y: int) -> (cells: []terminal.Frame_Cell, ok: bool) {
	text := terminal.grid_row_text(v.session, y) or_return
	cols := len(text.starts) - 1
	cells = make([]terminal.Frame_Cell, cols, context.temp_allocator)
	for x in 0 ..< cols do cells[x] = resolve_cell(v, text, x, y)
	return cells, true
}

@(private)
buffer_cell :: proc(v: ^Terminal_View, x, y: int) -> (cell: terminal.Frame_Cell) {
	text, ok := terminal.grid_row_text(v.session, y)
	if !ok || x < 0 || x >= len(text.starts) - 1 do return
	return resolve_cell(v, text, x, y)
}

@(private = "file")
resolve_cell :: proc(v: ^Terminal_View, row: terminal.Row_Text, x, y: int) -> (cell: terminal.Frame_Cell) {
	r := &v.renderer
	cols := len(row.starts) - 1
	is_empty :: proc(row: terminal.Row_Text, x: int) -> bool {return row.starts[x] == row.starts[x + 1]}
	// The last column stays empty when a wide character did not fit; elsewhere an empty column is the second half of one.
	is_spare :: proc(row: terminal.Row_Text, x, cols: int) -> bool {return x == cols - 1 && row.content < cols}
	cell.text = row.text[row.starts[x]:row.starts[x + 1]]
	cell.width = 1
	if cell.text == "" && !is_spare(row, x, cols) do cell.width = 0
	else if x + 1 < cols && cell.text != "" && is_empty(row, x + 1) && !is_spare(row, x + 1, cols) do cell.width = 2

	cell.fg, cell.bg = r.foreground, r.background
	cell.underline_color = cell.fg
	style, ok := terminal.grid_cell_style(v.session, x, y)
	if !ok do return
	flags := u16(style.flags)
	has :: proc(flags: u16, flag: Flag) -> bool {return flags & (1 << uint(flag)) != 0}
	cell.bold = has(flags, .Bold)
	cell.italic = has(flags, .Italic)
	cell.blink = has(flags, .Blink)
	cell.invisible = has(flags, .Invisible)
	cell.strikethrough = has(flags, .Strikethrough)
	cell.overline = has(flags, .Overline)
	switch flags >> UNDERLINE_SHIFT & 7 {
	case 1: cell.underline = .Single
	case 2: cell.underline = .Double
	case 3: cell.underline = .Curly
	case 4: cell.underline = .Dotted
	case 5: cell.underline = .Dashed
	}
	// Tags of a colour: 0 none, 1 palette, 2 RGB
	switch int(style.fg_color.tag) {
	case 1:
		index := style.fg_color.value.palette
		if cell.bold && v.session.settings.bold_is_bright && index < 8 do index += 8
		cell.fg = r.palette[index]
	case 2:
		cell.fg = style.fg_color.value.rgb
	}
	switch int(style.bg_color.tag) {
	case 1: cell.bg, cell.has_bg = r.palette[style.bg_color.value.palette], true
	case 2: cell.bg, cell.has_bg = style.bg_color.value.rgb, true
	}
	if has(flags, .Inverse) {
		cell.fg, cell.bg = cell.bg, cell.fg
		cell.has_bg = true
	}
	if has(flags, .Faint) {
		mix :: proc(a, b: u8) -> u8 {return u8((int(a) + int(b)) / 2)}
		cell.fg = {mix(cell.fg.r, cell.bg.r), mix(cell.fg.g, cell.bg.g), mix(cell.fg.b, cell.bg.b)}
	}
	cell.underline_color = cell.fg
	switch int(style.underline_color.tag) {
	case 1: cell.underline_color = r.palette[style.underline_color.value.palette]
	case 2: cell.underline_color = style.underline_color.value.rgb
	}
	if v.session.settings.minimum_contrast > 1 && cell.text != "" {
		if code, single := only_rune(cell.text); !single || !is_custom_glyph(code) {
			cell.fg = terminal.ensure_contrast(cell.bg, cell.fg, v.session.settings.minimum_contrast)
		}
	}
	return
}
