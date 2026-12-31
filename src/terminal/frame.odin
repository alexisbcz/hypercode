// Ported from ghostty/example/c-vt-render/src/main.c (MIT)
// Colour resolution follows xterm.js/src/browser/renderer/dom/DomRendererRowFactory.ts (MIT).
// What a renderer needs for one frame:
//
//	frame := frame_begin(s)
//	for row in frame_next_row(s, only_dirty = frame.dirty == .Partial) { ... }
//	for image in frame_images(s) { ... }
//	frame_end(s) // only if the rows were drawn; otherwise they stay dirty
//
// Everything is borrowed until the next frame_begin, session_feed or change of the session.
package hc_terminal

import "base:runtime"
import "core:bytes"
import "core:image"
import "core:image/png"
import "core:sync"
import "core:time"
import "hc:base"
import "hc:ghostty"

Frame_Cell :: struct {
	text:            string, // one grapheme; "" = nothing to draw
	width:           u8,     // columns: 1 or 2; 0 = covered by the wide cell before it
	fg, bg:          Rgb,    // final colours, with inverse, bold, faint and contrast applied
	underline_color: Rgb,
	has_bg:          bool,   // false = the background of the frame shows through
	bold, italic, blink, invisible, strikethrough, overline: bool,
	underline:       ghostty.Sgr_Underline,
	has_link:        bool,   // OSC 8
	selected:        bool,
}

Frame_Row :: struct {
	y:         int, // viewport row
	id:        ghostty.Render_State_Row_Id, // stays with the row while it scrolls; a cache key
	cells:     []Frame_Cell,
	selection: Maybe([2]int), // first and last selected column
}

Frame_Cursor :: struct {
	visible:        bool, // in the viewport and not hidden by the program
	x, y:           int,
	width:          int,  // 2 on a wide character
	style:          ghostty.Cursor_Style, // hollow while the terminal has no focus
	blinking:       bool,
	password_input: bool, // the program reads a password: show a lock
	color:          Rgb,
	text_color:     Rgb,  // of the character under a block cursor
}

Frame :: struct {
	dirty:        ghostty.Render_State_Dirty, // .Full = draw all rows, .Partial = only the dirty ones
	cols, rows:   int,
	background:   Rgb,
	foreground:   Rgb,
	cursor:       Frame_Cursor,

	state:        ghostty.Render_State,
	iterator:     ghostty.Render_State_Row_Iterator,
	row_cells:    ghostty.Render_State_Row_Cells,
	palette:      [256]Rgb,
	started:      bool, // rows are being read
	cells:        [dynamic]Frame_Cell,
	text:         [dynamic]u8,
	contrast:     map[[6]u8]Rgb,
	last_cursor:  Frame_Cursor,
}

@(private)
frame_init :: proc(s: ^Session) -> ghostty.Result {
	f := &s.frame
	f.cells.allocator = s.allocator
	f.text.allocator = s.allocator
	f.contrast = make(map[[6]u8]Rgb, s.allocator)
	s.images.placements.allocator = s.allocator
	ghostty.render_state_new(nil, &f.state) or_return
	ghostty.render_state_row_iterator_new(nil, &f.iterator) or_return
	ghostty.render_state_row_cells_new(nil, &f.row_cells) or_return
	return ghostty.render_state_image_iterator_new(nil, &s.images.iterator)
}

@(private)
frame_destroy :: proc(s: ^Session) {
	f := &s.frame
	if f.row_cells != nil do ghostty.render_state_row_cells_free(f.row_cells)
	if f.iterator != nil do ghostty.render_state_row_iterator_free(f.iterator)
	if f.state != nil do ghostty.render_state_free(f.state)
	delete(f.cells)
	delete(f.text)
	delete(f.contrast)
}

frame_begin :: proc(s: ^Session) -> ^Frame {
	f := &s.frame
	s.frame_requested = false
	f.started = false
	advance_animations(s)
	if s.render_held && f.cols > 0 {
		f.dirty = .False // the program is in the middle of a synchronized update
		return f
	}
	if ghostty.render_state_update(f.state, s.vt) != .Success {
		f.dirty = .False
		return f
	}
	cols, rows: u16
	ghostty.render_state_get(f.state, .Cols, &cols)
	ghostty.render_state_get(f.state, .Rows, &rows)
	ghostty.render_state_get(f.state, .Dirty, &f.dirty)
	f.cols, f.rows = int(cols), int(rows)

	colors := ghostty.sized(ghostty.Render_State_Colors)
	ghostty.render_state_get(f.state, .Colors, &colors)
	f.background, f.foreground, f.palette = colors.background, colors.foreground, colors.palette
	if len(f.contrast) > 4096 do clear(&f.contrast)

	cursor := ghostty.sized(ghostty.Render_State_Cursor)
	ghostty.render_state_get(f.state, .Cursor, &cursor)
	f.cursor = {
		visible        = cursor.visible && cursor.viewport_has_value,
		x              = int(cursor.viewport_x),
		y              = int(cursor.viewport_y),
		width          = 1,
		style          = cursor.visual_style if s.input.focused else .Block_Hollow,
		blinking       = cursor.blinking && s.input.focused,
		password_input = cursor.password_input,
		color          = colors.cursor if colors.cursor_has_value else f.foreground,
		text_color     = f.background,
	}
	if cursor.viewport_has_value && cursor.wide_tail do f.cursor.x -= 1
	if f.cursor.visible {
		wide: ghostty.Cell_Wide
		if ref, ok := cell_ref(s, f.cursor.x, f.cursor.y + grid_viewport_row(s)); ok {
			cell: ghostty.Cell
			ghostty.grid_ref_cell(&ref, &cell)
			ghostty.cell_get(cell, .Wide, &wide)
		}
		if wide == .Wide do f.cursor.width = 2
	}
	// The cursor alone is not a dirty row: report a change so that the caller draws.
	if f.cursor != f.last_cursor && f.dirty == .False do f.dirty = .Partial
	f.last_cursor = f.cursor
	return f
}

// The rows of the viewport from top to bottom, or only those that changed since the last frame_end.
frame_next_row :: proc(s: ^Session, only_dirty := false) -> (row: Frame_Row, ok: bool) {
	f := &s.frame
	if !f.started {
		if ghostty.render_state_get(f.state, .Row_Iterator, &f.iterator) != .Success do return
		f.started = true
	}
	if only_dirty {
		y: u16
		if !ghostty.render_state_row_iterator_next_dirty(f.iterator, &y) do return
		row.y = int(y)
	} else {
		if !ghostty.render_state_row_iterator_next(f.iterator) do return
		y: i32
		ghostty.render_state_row_get(f.iterator, .Viewport_Y, &y)
		row.y = int(y)
	}
	ghostty.render_state_row_get(f.iterator, .Id, &row.id)
	selection := ghostty.sized(ghostty.Render_State_Row_Selection)
	if ghostty.render_state_row_get(f.iterator, .Selection, &selection) == .Success {
		row.selection = [2]int{int(selection.start_x), int(selection.end_x)}
	}
	read_cells(s, &row)
	return row, true
}

// The rows that were read count as drawn.
frame_end :: proc(s: ^Session) {
	ghostty.render_state_clean(s.frame.state)
	s.frame.started = false
}

@(private = "file")
read_cells :: proc(s: ^Session, row: ^Frame_Row) {
	f := &s.frame
	clear(&f.cells)
	clear(&f.text)
	reserve(&f.text, f.cols * 32) // `text` slices must not move; long clusters are cut below
	view: ghostty.Cells_View
	ghostty.render_state_row_get(f.iterator, .Cells_Raw, &view)
	if ghostty.render_state_row_get(f.iterator, .Cells, &f.row_cells) != .Success do return
	span, has_selection := row.selection.?

	for x in 0 ..< int(view.len) {
		if !ghostty.render_state_row_cells_next(f.row_cells) do break
		raw := view.ptr[x]
		cell := Frame_Cell{width = 1, fg = f.foreground, bg = f.background}
		cell.selected = has_selection && x >= span[0] && x <= span[1]
		wide: ghostty.Cell_Wide
		ghostty.cell_get(raw, .Wide, &wide)
		if wide == .Wide do cell.width = 2
		if wide == .Spacer_Tail do cell.width = 0

		has_text: bool
		ghostty.cell_get(raw, .Has_Text, &has_text)
		if has_text {
			start := len(f.text)
			room := cap(f.text) - start
			non_zero_resize(&f.text, start + room)
			buffer := ghostty.Buffer{raw_data(f.text[start:]), uint(room), 0}
			if room == 0 || ghostty.render_state_row_cells_get(f.row_cells, .Graphemes_Utf8, &buffer) != .Success do buffer.len = 0
			non_zero_resize(&f.text, start + int(buffer.len))
			cell.text = string(f.text[start:])
		}
		ghostty.cell_get(raw, .Has_Hyperlink, &cell.has_link)

		cell.has_bg = ghostty.render_state_row_cells_get(f.row_cells, .Bg_Color, &cell.bg) == .Success
		has_styling: bool
		ghostty.cell_get(raw, .Has_Styling, &has_styling)
		if has_styling {
			style: ghostty.Style
			ghostty.render_state_row_cells_get(f.row_cells, .Style, &style)
			apply_style(s, &cell, style)
		} else {
			cell.underline_color = cell.fg
		}
		if s.settings.minimum_contrast > 1 && cell.text != "" && !is_drawn_shape(cell.text) {
			cell.fg = contrast_cached(s, cell.bg, cell.fg)
		}
		append(&f.cells, cell)
	}
	row.cells = f.cells[:]
}

@(private = "file")
apply_style :: proc(s: ^Session, cell: ^Frame_Cell, style: ghostty.Style) {
	f := &s.frame
	has :: proc(style: ghostty.Style, flag: ghostty.Style_Flags) -> bool {return style.flags & flag != 0}
	cell.bold = has(style, ghostty.STYLE_FLAG_BOLD)
	cell.italic = has(style, ghostty.STYLE_FLAG_ITALIC)
	cell.blink = has(style, ghostty.STYLE_FLAG_BLINK)
	cell.invisible = has(style, ghostty.STYLE_FLAG_INVISIBLE)
	cell.strikethrough = has(style, ghostty.STYLE_FLAG_STRIKETHROUGH)
	cell.overline = has(style, ghostty.STYLE_FLAG_OVERLINE)
	cell.underline = ghostty.style_underline(style)

	ghostty.render_state_row_cells_get(f.row_cells, .Fg_Color, &cell.fg)
	if cell.bold && s.settings.bold_is_bright && ghostty.Style_Color_Tag(style.fg_color.tag) == .Palette && style.fg_color.value.palette < 8 {
		cell.fg = f.palette[style.fg_color.value.palette + 8]
	}
	if has(style, ghostty.STYLE_FLAG_INVERSE) {
		cell.fg, cell.bg = cell.bg, cell.fg
		cell.has_bg = true
	}
	if has(style, ghostty.STYLE_FLAG_FAINT) {
		mix :: proc(a, b: u8) -> u8 {return u8((int(a) + int(b)) / 2)}
		cell.fg = {mix(cell.fg.r, cell.bg.r), mix(cell.fg.g, cell.bg.g), mix(cell.fg.b, cell.bg.b)}
	}
	switch ghostty.Style_Color_Tag(style.underline_color.tag) {
	case .None:    cell.underline_color = cell.fg
	case .Palette: cell.underline_color = f.palette[style.underline_color.value.palette]
	case .Rgb:     cell.underline_color = style.underline_color.value.rgb
	}
}

// Box drawing, blocks and powerline symbols join with backgrounds, so their colour stays exact (excludeFromContrastRatioDemands).
@(private = "file")
is_drawn_shape :: proc(text: string) -> bool {
	for r in text do return r >= 0x2500 && r <= 0x259f || r >= 0xe0a4 && r <= 0xe0d6 || r >= 0x1fb00 && r <= 0x1fbff
	return false
}

@(private = "file")
contrast_cached :: proc(s: ^Session, bg, fg: Rgb) -> Rgb {
	key := [6]u8{bg.r, bg.g, bg.b, fg.r, fg.g, fg.b}
	if c, ok := s.frame.contrast[key]; ok do return c
	c := ensure_contrast(bg, fg, s.settings.minimum_contrast)
	s.frame.contrast[key] = c
	return c
}

// ---------------------------------------------------------------------------------------------------------------------
// Images (Kitty graphics)

Frame_Image :: struct {
	image_id:                 u32,
	generation:               u64, // with image_id: key for a texture cache
	placement_id:             u32,
	layer:                    ghostty.Image_Layer,
	z:                        int, // draw in this order within a layer
	col, row:                 int, // viewport cell of the top-left corner; may be negative
	cols, rows:               int,
	offset_x, offset_y:       int, // device pixels from that cell
	width, height:            int, // device pixels
	source_x, source_y, source_width, source_height: int, // image pixels
}

@(private)
Images :: struct {
	iterator:   ghostty.Render_State_Image_Iterator,
	placements: [dynamic]Frame_Image,
	generation: u64,
	read:       bool,
	timer:      base.Timer, // next animation frame
}

@(private)
images_destroy :: proc(s: ^Session) {
	base.clear_timeout(s.images.timer)
	if s.images.iterator != nil do ghostty.render_state_image_iterator_free(s.images.iterator)
	delete(s.images.placements)
}

// Placements that touch the viewport, sorted by layer and z.
frame_images :: proc(s: ^Session) -> []Frame_Image {
	im := &s.images
	generation: u64
	ghostty.render_state_get(s.frame.state, .Image_Placements_Generation, &generation)
	if im.read && generation == im.generation do return im.placements[:]
	im.read, im.generation = true, generation
	clear(&im.placements)
	if ghostty.render_state_get(s.frame.state, .Image_Iterator, &im.iterator) != .Success do return nil
	value :: proc(it: ghostty.Render_State_Image_Iterator, data: ghostty.Render_State_Image_Data, $T: typeid) -> (v: T) {
		ghostty.render_state_image_get(it, data, &v)
		return
	}
	for ghostty.render_state_image_iterator_next(im.iterator) {
		it := im.iterator
		item := Frame_Image {
			image_id      = value(it, .Image_Id, u32),
			generation    = value(it, .Image_Generation, u64),
			placement_id  = value(it, .Kitty_Placement_Id, u32),
			layer         = value(it, .Layer, ghostty.Image_Layer),
			z             = int(value(it, .Z, i32)),
			col           = int(value(it, .Viewport_Col, i32)),
			row           = int(value(it, .Viewport_Row, i32)),
			cols          = int(value(it, .Grid_Cols, u32)),
			rows          = int(value(it, .Grid_Rows, u32)),
			offset_x      = int(value(it, .Cell_Offset_X, u32)),
			offset_y      = int(value(it, .Cell_Offset_Y, u32)),
			width         = int(value(it, .Pixel_Width, u32)),
			height        = int(value(it, .Pixel_Height, u32)),
			source_x      = int(value(it, .Source_X, u32)),
			source_y      = int(value(it, .Source_Y, u32)),
			source_width  = int(value(it, .Source_Width, u32)),
			source_height = int(value(it, .Source_Height, u32)),
		}
		at := len(im.placements)
		for at > 0 {
			other := im.placements[at - 1]
			if other.layer < item.layer || other.layer == item.layer && other.z <= item.z do break
			at -= 1
		}
		inject_at(&im.placements, at, item)
	}
	return im.placements[:]
}

// Pixels of an image as RGBA8 for gfx.texture_create. The caller owns them.
image_pixels :: proc(s: ^Session, image_id: u32, allocator := context.allocator) -> (rgba: []u8, width, height: int, ok: bool) {
	graphics: ghostty.Kitty_Graphics
	if ghostty.terminal_get(s.vt, .Kitty_Graphics, &graphics) != .Success do return
	handle := ghostty.kitty_graphics_image(graphics, image_id)
	if handle == nil do return
	w, h: u32
	format: ghostty.Kitty_Image_Format
	data: ghostty.String
	ghostty.kitty_graphics_image_get(handle, .Width, &w)
	ghostty.kitty_graphics_image_get(handle, .Height, &h)
	ghostty.kitty_graphics_image_get(handle, .Format, &format)
	if ghostty.kitty_graphics_image_get(handle, .Pixels, &data) != .Success do return
	width, height = int(w), int(h)
	source := data.ptr[:data.len]
	channels: int
	switch format {
	case .Rgba:       channels = 4
	case .Rgb:        channels = 3
	case .Gray_Alpha: channels = 2
	case .Gray:       channels = 1
	case .Png:        return
	}
	if len(source) < width * height * channels do return
	rgba = make([]u8, width * height * 4, allocator)
	for i in 0 ..< width * height {
		p := source[i * channels:][:channels]
		out := rgba[i * 4:][:4]
		switch channels {
		case 4: copy(out, p)
		case 3: out[0], out[1], out[2], out[3] = p[0], p[1], p[2], 255
		case 2: out[0], out[1], out[2], out[3] = p[0], p[0], p[0], p[1]
		case 1: out[0], out[1], out[2], out[3] = p[0], p[0], p[0], 255
		}
	}
	return rgba, width, height, true
}

@(private = "file")
advance_animations :: proc(s: ^Session) {
	graphics: ghostty.Kitty_Graphics
	if !s.settings.enable_images || ghostty.terminal_get(s.vt, .Kitty_Graphics, &graphics) != .Success do return
	now := monotonic_ns() / 1_000_000
	next: u64
	if ghostty.kitty_graphics_animation_tick(graphics, now, &next) != .Success do return
	base.clear_timeout(s.images.timer)
	s.images.timer = base.set_timeout(f64(max(next, now + 1) - now), s, proc(data: rawptr) {
		session := cast(^Session)data
		session.images.timer = 0
		request_frame(session)
		dispatch_events(session)
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Process-wide setup

@(private = "file")
once: sync.Once

@(private)
global_init :: proc() {
	sync.once_do(&once, proc() {
		key_table_init()
		decode: ghostty.Sys_Decode_Png_Fn = decode_png
		ghostty.sys_set(.Decode_Png, rawptr(decode))
	})
}

@(private = "file")
decode_png :: proc "c" (userdata: rawptr, allocator: ^ghostty.Allocator, data: [^]u8, length: uint, out: ^ghostty.Sys_Image) -> bool {
	context = runtime.default_context() // any session may cause this
	decoded, err := png.load_from_bytes(data[:length], image.Options{.alpha_add_if_missing})
	if err != nil || decoded == nil do return false
	defer png.destroy(decoded)
	pixels := bytes.buffer_to_bytes(&decoded.pixels)
	count := decoded.width * decoded.height
	step := decoded.depth / 8 // 16-bit samples are big endian: keep the high byte
	if decoded.channels != 4 || step == 0 || len(pixels) < count * 4 * step do return false
	target := ghostty.alloc(allocator, uint(count * 4))
	if target == nil do return false
	for i in 0 ..< count * 4 do target[i] = pixels[i * step]
	out^ = {u32(decoded.width), u32(decoded.height), target, uint(count * 4)}
	return true
}

@(private)
monotonic_ns :: proc() -> u64 {
	return u64(time.tick_now()._nsec)
}
