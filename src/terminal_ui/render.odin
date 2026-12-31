// Ported from xterm.js/addons/addon-webgl/src/{WebglRenderer,CursorBlinkStateManager}.ts and xterm.js/src/browser/renderer/dom/WidthCache.ts (MIT)
// Draws the grid: takes the changed rows from the session once per frame, keeps the commands of the others, and paints images,
// highlights, cursor and the text that an input method composes on top.
package terminal_ui

import "core:math"
import "core:slice"
import "core:time"
import "hc:base"
import "hc:dom"
import "hc:gfx"
import "hc:terminal"

@(private)
Row_Slot :: struct {
	id:      [2]u64,
	hash:    u64,
	built:   bool,
	drawing: Row_Drawing,
}

@(private)
Image_Key :: struct {
	id:         u32,
	generation: u64,
}

@(private)
Image_Texture :: struct {
	texture:       gfx.Texture, // 0 = the pixels could not be read
	width, height: int,
	used:          bool,
}

@(private)
Placed_Image :: struct {
	command:    gfx.Cmd_Image,
	above_text: bool,
	below_background: bool,
}

@(private)
Renderer :: struct {
	rows:            [dynamic]Row_Slot,
	rebuild:         bool, // every row has to be compared again: colours, focus or fonts changed
	cols:            int,
	offset:          int, // first visible row of the buffer
	top:             f64, // of the grid in the view
	cursor:          terminal.Frame_Cursor,
	cursor_drawing:  Row_Drawing,
	background, foreground: terminal.Rgb,
	palette:         [256]terminal.Rgb,
	textures:        map[Image_Key]Image_Texture,
	images:          [dynamic]Placed_Image,
	highlights:      [dynamic]terminal.Search_Span,

	blink_timer:     base.Timer,
	cursor_hidden:   bool, // now, by blinking
	text_hidden:     bool,
	has_blinking:    bool, // text
	last_activity:   time.Tick,
}

@(private = "file")
BLINK_INTERVAL :: 600 // ms
@(private = "file")
BLINK_IDLE_TIMEOUT :: 10 * time.Second // like the cursor of the editor, see BLINK_LIMIT there

@(private)
renderer_init :: proc(v: ^Terminal_View) {
	r := &v.renderer
	r.rows.allocator, r.images.allocator, r.highlights.allocator = v.allocator, v.allocator, v.allocator
	r.textures = make(map[Image_Key]Image_Texture, v.allocator)
	r.rebuild = true
}

@(private)
renderer_destroy :: proc(v: ^Terminal_View) {
	r := &v.renderer
	base.clear_timeout(r.blink_timer)
	renderer_clear(v)
	delete(r.rows)
	delete(r.images)
	delete(r.highlights)
	delete(r.textures)
}

// Forgets everything that was drawn, and gives the textures of images back.
@(private)
renderer_clear :: proc(v: ^Terminal_View) {
	r := &v.renderer
	for &slot in r.rows do row_drawing_destroy(&slot.drawing, v.allocator)
	clear(&r.rows)
	row_drawing_destroy(&r.cursor_drawing, v.allocator)
	r.cursor = {}
	clear(&r.images)
	clear(&r.highlights)
	for _, t in r.textures do if t.texture != 0 do v.doc.host.texture_destroy(v.doc.host.data, t.texture)
	clear(&r.textures)
	r.has_blinking = false
	if !v.destroyed do dom.canvas_commit(v.canvas)
}

// Brings everything that is on the screen up to date with the session. Runs before layout and painting.
@(private)
update_frame :: proc(v: ^Terminal_View) {
	s := v.session
	if s == nil || !v.visible do return
	context.allocator = v.allocator
	base.dispose(&v.frame_request)
	v.frame_request = {}
	v.frame_wanted = false
	r := &v.renderer

	frame := terminal.frame_begin(s)
	if frame.cols == 0 do return
	r.background, r.foreground = frame.background, frame.foreground
	r.palette = frame.palette
	r.cols = frame.cols
	was_rebuild := r.rebuild
	update_rows(v, frame)
	update_images(v)
	drawn := frame.dirty != .False || was_rebuild
	moved := frame.cursor.x != r.cursor.x || frame.cursor.y != r.cursor.y
	update_cursor(v, frame.cursor)
	if drawn do terminal.frame_end(s)

	position := terminal.session_scroll_position(s)
	scrolled := position.offset != r.offset
	r.offset = position.offset
	clear(&r.highlights)
	append(&r.highlights, ..terminal.session_search_rows(s))
	if moved do blink_restart(v)
	else do blink_update(v)

	if scrolled do link_leave(v)
	link_rows_changed(v)
	scrollbar_update(v)
	gutter_update(v)
	sticky_update(v)
	navigation_update(v)
	input_update_caret(v)
	speech_update(v)
	dom.canvas_commit(v.canvas)
}

@(private = "file")
row_style :: proc(v: ^Terminal_View) -> Row_Style {
	return {
		background           = terminal.to_gfx_color(v.renderer.background),
		selection            = v.theme.selection_background if v.focused else v.theme.selection_inactive,
		selection_foreground = v.theme.selection_foreground,
		minimum_contrast     = v.session.settings.minimum_contrast,
	}
}

@(private = "file")
update_rows :: proc(v: ^Terminal_View, frame: ^terminal.Frame) {
	r := &v.renderer
	style := row_style(v)
	all := r.rebuild || frame.dirty == .Full || len(r.rows) != frame.rows
	if !all && frame.dirty == .False do return
	if !all {
		for row in terminal.frame_next_row(v.session, true) {
			if row.y < 0 || row.y >= len(r.rows) do continue
			current := row
			slot := &r.rows[row.y]
			hash := row_hash(&v.fonts, &current, &style)
			slot.id = row.id.bits
			if slot.built && slot.hash == hash do continue
			row_drawing_destroy(&slot.drawing, v.allocator)
			slot^ = {row.id.bits, hash, true, row_build(&v.fonts, &current, &style, v.allocator)}
		}
		find_blinking(r)
		return
	}

	// Rows that only moved keep their drawing.
	r.rebuild = false
	old := slice.clone(r.rows[:], context.temp_allocator)
	place := make(map[[2]u64]int, context.temp_allocator)
	for slot, i in old do if slot.built do place[slot.id] = i
	clear(&r.rows)
	resize(&r.rows, frame.rows)
	for row in terminal.frame_next_row(v.session) {
		if row.y < 0 || row.y >= len(r.rows) do continue
		current := row
		hash := row_hash(&v.fonts, &current, &style)
		if i, ok := place[row.id.bits]; ok && old[i].built && old[i].hash == hash {
			r.rows[row.y] = old[i]
			old[i] = {}
			continue
		}
		r.rows[row.y] = {row.id.bits, hash, true, row_build(&v.fonts, &current, &style, v.allocator)}
	}
	for &slot in old do row_drawing_destroy(&slot.drawing, v.allocator)
	find_blinking(r)
}

@(private = "file")
find_blinking :: proc(r: ^Renderer) {
	r.has_blinking = false
	for slot in r.rows do if len(slot.drawing.blinking) > 0 do r.has_blinking = true
}

@(private = "file")
update_images :: proc(v: ^Terminal_View) {
	r := &v.renderer
	host := &v.doc.host
	for _, &t in r.textures do t.used = false
	clear(&r.images)
	scale := v.fonts.scale
	for image in terminal.frame_images(v.session) {
		key := Image_Key{image.image_id, image.generation}
		if key not_in r.textures {
			loaded: Image_Texture
			if rgba, w, h, ok := terminal.image_pixels(v.session, image.image_id, context.temp_allocator); ok && w > 0 && h > 0 {
				loaded = {host.texture_create(host.data, w, h, rgba), w, h, true}
			}
			r.textures[key] = loaded
		}
		t := &r.textures[key]
		t.used = true
		if t.texture == 0 do continue
		x := f32(image.col * v.fonts.cell.x + image.offset_x) / scale
		y := f32(image.row * v.fonts.cell.y + image.offset_y) / scale
		w, h := f32(t.width), f32(t.height)
		append(&r.images, Placed_Image {
			command = {
				rect    = {x, y, f32(image.width) / scale, f32(image.height) / scale},
				uv      = {f32(image.source_x) / w, f32(image.source_y) / h, f32(image.source_width) / w, f32(image.source_height) / h},
				texture = t.texture,
				tint    = {1, 1, 1, 1},
			},
			above_text = image.layer == .Above_Text,
			below_background = image.layer == .Below_Background,
		})
	}
	unused := make([dynamic]Image_Key, context.temp_allocator)
	for key, t in r.textures do if !t.used do append(&unused, key)
	for key in unused {
		if texture := r.textures[key].texture; texture != 0 do host.texture_destroy(host.data, texture)
		delete_key(&r.textures, key)
	}
}

// ---- Cursor and blinking

@(private = "file")
update_cursor :: proc(v: ^Terminal_View, cursor: terminal.Frame_Cursor) {
	r := &v.renderer
	r.cursor = cursor
	row_drawing_destroy(&r.cursor_drawing, v.allocator)
	if !cursor.visible do return
	if cursor.password_input {
		lock := terminal.Frame_Cell{text = "\ue0a2", width = 1, fg = cursor.color, underline_color = cursor.color}
		r.cursor_drawing = cell_build(&v.fonts, &lock, cursor.x, cursor.y, v.allocator)
		return
	}
	if cursor.style != .Block do return
	cell := buffer_cell(v, cursor.x, cursor.y + terminal.grid_viewport_row(v.session))
	if cell.text == "" do return
	cell.width = u8(cursor.width)
	cell.fg = to_rgb(v.theme.cursor_text.? or_else terminal.to_gfx_color(cursor.text_color))
	cell.bg, cell.has_bg = cursor.color, false
	cell.underline_color = cell.fg
	r.cursor_drawing = cell_build(&v.fonts, &cell, cursor.x, cursor.y, v.allocator)
}

@(private = "file")
cursor_blinks :: proc(v: ^Terminal_View) -> bool {
	return v.focused && v.renderer.cursor.visible && v.renderer.cursor.blinking
}

// After input and movements the cursor stays on for a full interval.
@(private)
blink_restart :: proc(v: ^Terminal_View) {
	r := &v.renderer
	base.clear_timeout(r.blink_timer)
	r.blink_timer = 0
	r.last_activity = time.tick_now()
	if r.cursor_hidden {
		r.cursor_hidden = false
		dom.canvas_commit(v.canvas)
	}
	blink_update(v)
}

// Runs the timer exactly while something blinks.
@(private)
blink_update :: proc(v: ^Terminal_View) {
	r := &v.renderer
	text_blinks := r.has_blinking && v.settings.text_blinking
	is_idle := time.tick_since(r.last_activity) > BLINK_IDLE_TIMEOUT
	wanted := v.visible && v.session != nil && (text_blinks || cursor_blinks(v) && !is_idle)
	if !wanted {
		base.clear_timeout(r.blink_timer)
		r.blink_timer = 0
		if r.cursor_hidden || r.text_hidden {
			r.cursor_hidden, r.text_hidden = false, false
			dom.canvas_commit(v.canvas)
		}
		return
	}
	if r.blink_timer != 0 do return
	r.blink_timer = base.set_interval(BLINK_INTERVAL, v, proc(data: rawptr) {
		view := cast(^Terminal_View)data
		renderer := &view.renderer
		renderer.cursor_hidden = !renderer.cursor_hidden && cursor_blinks(view) && time.tick_since(renderer.last_activity) <= BLINK_IDLE_TIMEOUT
		renderer.text_hidden = !renderer.text_hidden && renderer.has_blinking && view.settings.text_blinking
		dom.canvas_commit(view.canvas)
		blink_update(view)
	})
}

// ---- Painting

@(private)
paint_grid :: proc(data: rawptr, c: ^dom.Canvas_Context) {
	v := cast(^Terminal_View)data
	r := &v.renderer
	if v.session == nil || r.cols == 0 do return
	scale := v.fonts.scale
	cell := gfx.Vec2{f32(v.fonts.cell.x), f32(v.fonts.cell.y)} / scale
	// Ancestors may lie between two pixels; the grid does not.
	box := dom.get_bounding_client_rect(c.el)
	origin := gfx.Vec2{c.x + snap(f32(box.x), scale) - f32(box.x), c.y + snap(f32(box.y), scale) - f32(box.y)}
	push_translation(c.out, origin)
	defer append(c.out, gfx.Cmd_Pop_Transform{})

	append(c.out, gfx.Cmd_Rect{rect = {0, 0, cell.x * f32(r.cols), cell.y * f32(len(r.rows))}, fill = terminal.to_gfx_color(r.background)})
	for image in r.images do if image.below_background do append(c.out, image.command)
	for slot, y in r.rows do paint_commands(c.out, slot.drawing.background, {0, f32(y) * cell.y})
	for image in r.images do if !image.below_background && !image.above_text do append(c.out, image.command)

	selection := v.theme.selection_background if v.focused else v.theme.selection_inactive
	for slot, y in r.rows do if span, ok := slot.drawing.selection.?; ok {
		append(c.out, gfx.Cmd_Rect{rect = {f32(span[0]) * cell.x, f32(y) * cell.y, f32(span[1] - span[0] + 1) * cell.x, cell.y}, fill = selection})
	}
	for pass in 0 ..< 2 do for h in r.highlights { // the selected match is on top
		if h.is_selected != (pass == 1) do continue
		border := v.theme.find_match_border if h.is_selected else v.theme.find_highlight_border
		append(c.out, gfx.Cmd_Rect {
			rect          = {f32(h.start_x) * cell.x, f32(h.y) * cell.y, f32(h.end_x - h.start_x + 1) * cell.x, cell.y},
			fill          = v.theme.find_match_background if h.is_selected else v.theme.find_highlight,
			border_widths = 1 if border.a > 0 else 0,
			border_colors = {border, border, border, border},
		})
	}
	paint_link(v, c.out, cell, false)

	for slot, y in r.rows {
		paint_commands(c.out, slot.drawing.text, {0, f32(y) * cell.y})
		if !r.text_hidden do paint_commands(c.out, slot.drawing.blinking, {0, f32(y) * cell.y})
	}
	paint_link(v, c.out, cell, true)
	for image in r.images do if image.above_text do append(c.out, image.command)
	if !paint_composition(v, c.out, cell) do paint_cursor(v, c.out, cell)
}

@(private)
push_translation :: proc(out: ^[dynamic]gfx.Command, by: gfx.Vec2) {
	append(out, gfx.Cmd_Push_Transform{{1, 0, 0, 1, by.x, by.y}})
}

@(private)
paint_commands :: proc(out: ^[dynamic]gfx.Command, commands: []gfx.Command, at: gfx.Vec2) {
	if len(commands) == 0 do return
	push_translation(out, at)
	append(out, ..commands)
	append(out, gfx.Cmd_Pop_Transform{})
}

@(private = "file")
paint_cursor :: proc(v: ^Terminal_View, out: ^[dynamic]gfx.Command, cell: gfx.Vec2) {
	r := &v.renderer
	cursor := &r.cursor
	if !cursor.visible || r.cursor_hidden || cursor.y >= len(r.rows) do return
	pixel := 1 / v.fonts.scale
	area := gfx.Rect{f32(cursor.x) * cell.x, f32(cursor.y) * cell.y, f32(max(cursor.width, 1)) * cell.x, cell.y}
	color := terminal.to_gfx_color(cursor.color)
	if !cursor.password_input do switch cursor.style {
	case .Block:
		append(out, gfx.Cmd_Rect{rect = area, fill = color})
	case .Bar:
		area.w = min(max(pixel, math.round(v.settings.cursor_width * v.fonts.scale) * pixel), area.w)
		append(out, gfx.Cmd_Rect{rect = area, fill = color})
	case .Underline:
		height := f32(v.fonts.line_width) * pixel
		append(out, gfx.Cmd_Rect{rect = {area.x, area.y + area.h - height, area.w, height}, fill = color})
	case .Block_Hollow:
		width := max(pixel, math.round(v.fonts.scale) * pixel)
		append(out, gfx.Cmd_Rect{rect = area, border_widths = width, border_colors = {color, color, color, color}})
	}
	paint_commands(out, r.cursor_drawing.background, {0, area.y})
	paint_commands(out, r.cursor_drawing.text, {0, area.y})
}
