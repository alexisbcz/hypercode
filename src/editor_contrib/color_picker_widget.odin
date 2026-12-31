// Ported from vscode/src/vs/editor/contrib/colorPicker/browser/{colorPickerWidget,colorPickerParts/*}.ts (MIT)
package editor_contrib

import "core:fmt"
import "core:math"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import "hc:platform"

@(private)
Color_Picker_Widget_Type :: enum u8 {
	Hover,
	Standalone,
}

@(private = "file")
Strip_Kind :: enum u8 {
	Opacity,
	Hue,
}

@(private = "file")
Strip :: struct {
	owner:      ^Color_Picker_Widget,
	kind:       Strip_Kind,
	node:       ^dom.Element,
	overlay:    ^dom.Element,
	slider:     ^dom.Element,
	height:     f64,
	monitor:    ui.Global_Pointer_Move_Monitor,
	pointer_up: base.Disposable,
	origin:     f64, // the top while dragging
}

@(private = "file")
Saturation_Box :: struct {
	owner:         ^Color_Picker_Widget,
	node:          ^dom.Element,
	canvas:        ^dom.Element,
	selection:     ^dom.Element,
	width, height: f64,
	monitor:       ui.Global_Pointer_Move_Monitor,
	pointer_up:    base.Disposable,
	origin:        [2]f64, // left, top while dragging
}

// The elements are borrowed from the document.
@(private)
Color_Picker_Widget :: struct {
	model:               ^Color_Picker_Model, // retained
	type:                Color_Picker_Widget_Type,
	pixel_ratio:         f64,
	store:               base.Disposable_Store,
	node:                ^dom.Element,

	// Header
	header:              ^dom.Element,
	picked_color:        ^dom.Element,
	presentation:        ^dom.Element,
	original_color:      ^dom.Element,
	background_color:    base.Color,
	on_close:            base.Emitter(struct{}), // only standalone

	// Body
	body:                ^dom.Element,
	saturation_box:      Saturation_Box,
	opacity_strip:       Strip,
	hue_strip:           Strip,
	insert_button:       ^dom.Element, // only standalone
	on_insert:           base.Emitter(struct{}),
}

@(private)
color_picker_widget_create :: proc(container: ^dom.Node, model: ^Color_Picker_Model, pixel_ratio: f64, theme: ^platform.Theme_Service, type: Color_Picker_Widget_Type) -> ^Color_Picker_Widget {
	w := p2_new(Color_Picker_Widget)
	w.model, w.type, w.pixel_ratio = color_picker_model_retain(model), type, pixel_ratio
	w.node = ui.append_emmet(container, ".colorpicker-widget")
	p2_listen(&w.store, &ui.pixel_ratio_get_instance(container.doc).on_did_change, w, proc(data: rawptr, _: f64) {color_picker_widget_layout(cast(^Color_Picker_Widget)data)})
	create_header(w, theme)

	w.body = ui.append_emmet(w.node, ".colorpicker-body")
	saturation_box_init(w)
	strip_init(w, &w.opacity_strip, .Opacity)
	strip_init(w, &w.hue_strip, .Hue)
	if type == .Standalone {
		w.insert_button = ui.append_emmet(w.body, "button.insert-button")
		dom.set_text_utf8(w.insert_button, "Insert")
		p2_dom_listen(&w.store, w.insert_button, .Click, w, proc(data: rawptr, _: ^dom.Event) {base.fire(&(^Color_Picker_Widget)(data).on_insert, struct{}{})})
		dom.add_class(w.body, "standalone-colorpicker")
	}
	p2_listen(&w.store, &model.on_did_change_color, w, proc(data: rawptr, color: base.Color) {
		self := cast(^Color_Picker_Widget)data
		show_picked_color(self)
		if !ui.global_pointer_move_monitor_is_monitoring(&self.saturation_box.monitor) {
			paint(&self.saturation_box)
			hsva := base.color_hsva(color)
			paint_selection(&self.saturation_box, hsva.s, hsva.v)
		}
		strip_show_color(&self.opacity_strip)
		strip_show_color(&self.hue_strip)
	})
	return w
}

// Takes the elements out of the document.
@(private)
color_picker_widget_destroy :: proc(w: ^Color_Picker_Widget) {
	base.store_destroy(&w.store)
	base.dispose(&w.saturation_box.pointer_up)
	ui.global_pointer_move_monitor_destroy(&w.saturation_box.monitor)
	for strip in ([2]^Strip{&w.opacity_strip, &w.hue_strip}) {
		base.dispose(&strip.pointer_up)
		ui.global_pointer_move_monitor_destroy(&strip.monitor)
	}
	base.emitter_destroy(&w.on_close)
	base.emitter_destroy(&w.on_insert)
	if w.node.parent != nil do dom.remove(w.node)
	color_picker_model_release(w.model)
	p2_free_later(w)
}

@(private)
color_picker_widget_layout :: proc(w: ^Color_Picker_Widget) {
	saturation_box_layout(&w.saturation_box)
	strip_layout(&w.opacity_strip)
	strip_layout(&w.hue_strip)
}

// ---- header ----

@(private = "file")
create_header :: proc(w: ^Color_Picker_Widget, theme: ^platform.Theme_Service) {
	w.header = ui.append_emmet(w.node, ".colorpicker-header")
	w.picked_color = ui.append_emmet(w.header, ".picked-color", {"title", "Click to toggle color options (rgb/hsl/hex)"})
	ui.append_emmet(w.picked_color, "span.codicon.codicon-color-mode")
	w.presentation = ui.append_emmet(w.picked_color, "span.picked-color-presentation")
	w.original_color = ui.append_emmet(w.header, ".original-color")
	dom.style_set(w.original_color, .Background_Color, base.color_css_format(w.model.original_color, context.temp_allocator))

	w.background_color = platform.color_theme_get_color(platform.theme_service_get_color_theme(theme), platform.EDITOR_HOVER_BACKGROUND).? or_else base.COLOR_WHITE
	p2_listen(&w.store, &theme.on_did_color_theme_change, w, proc(data: rawptr, new_theme: ^platform.Color_Theme) {
		(^Color_Picker_Widget)(data).background_color = platform.color_theme_get_color(new_theme, platform.EDITOR_HOVER_BACKGROUND).? or_else base.COLOR_WHITE
	})
	p2_dom_listen(&w.store, w.picked_color, .Click, w, proc(data: rawptr, _: ^dom.Event) {color_picker_model_select_next_presentation((^Color_Picker_Widget)(data).model)})
	p2_dom_listen(&w.store, w.original_color, .Click, w, proc(data: rawptr, _: ^dom.Event) {
		m := color_picker_model_retain((^Color_Picker_Widget)(data).model)
		color_picker_model_set_color(m, m.original_color)
		color_picker_model_flush_color(m)
		color_picker_model_release(m)
	})
	p2_listen(&w.store, &w.model.on_did_change_presentation, w, proc(data: rawptr, _: struct{}) {show_presentation(cast(^Color_Picker_Widget)data)})
	show_picked_color(w)

	if w.type != .Standalone do return
	dom.add_class(w.header, "standalone-colorpicker")
	close_button := ui.append_emmet(w.header, ".close-button")
	icon := ui.append_emmet(ui.append_emmet(close_button, ".close-button-inner-div"), ".button")
	dom.add_class(icon, base.theme_icon_as_class_name(platform.register_icon("color-picker-close", base.CODICON_CLOSE, "Icon to close the color picker"), context.temp_allocator))
	dom.add_class(icon, "close-icon")
	p2_dom_listen(&w.store, close_button, .Click, w, proc(data: rawptr, _: ^dom.Event) {base.fire(&(^Color_Picker_Widget)(data).on_close, struct{}{})})
}

@(private = "file")
show_picked_color :: proc(w: ^Color_Picker_Widget) {
	color := w.model.color
	dom.style_set(w.picked_color, .Background_Color, base.color_css_format(color, context.temp_allocator))
	dom.toggle_class(w.picked_color, "light", base.color_is_lighter(w.background_color if color.rgba.a < 0.5 else color))
	show_presentation(w)
}

@(private = "file")
show_presentation :: proc(w: ^Color_Picker_Widget) {
	presentation := color_picker_model_presentation(w.model)
	dom.set_text(w.presentation, presentation.label if presentation != nil else "")
}

// ---- saturation box ----

@(private = "file")
saturation_box_init :: proc(w: ^Color_Picker_Widget) {
	b := &w.saturation_box
	b.owner = w
	b.node = ui.append_emmet(w.body, ".saturation-wrap")
	b.canvas = ui.append_emmet(b.node, "canvas.saturation-box")
	b.selection = ui.append_emmet(b.node, ".saturation-selection")
	saturation_box_layout(b)
	p2_dom_listen(&w.store, b.node, .Pointer_Down, b, proc(data: rawptr, e: ^dom.Event) {
		self := cast(^Saturation_Box)data
		origin := ui.get_dom_node_page_position(self.node)
		self.origin = {origin.left, origin.top}
		target := e.target
		if target != self.selection do set_position(self, e.client_x - origin.left, e.client_y - origin.top)
		ui.global_pointer_move_monitor_start_monitoring(&self.monitor, target, e.buttons, self, proc(data: rawptr, event: ^dom.Event) {
			box := cast(^Saturation_Box)data
			set_position(box, event.client_x - box.origin.x, event.client_y - box.origin.y)
		}, nil)
		base.dispose(&self.pointer_up)
		self.pointer_up = dom.add_listener(target.doc.root, .Pointer_Up, self, proc(data: rawptr, _: ^dom.Event) {
			box := cast(^Saturation_Box)data
			base.dispose(&box.pointer_up)
			ui.global_pointer_move_monitor_stop_monitoring(&box.monitor, true)
			color_picker_model_flush_color(box.owner.model)
		}, {capture = true})
	})
}

@(private = "file")
set_position :: proc(b: ^Saturation_Box, left, top: f64) {
	if b.width <= 0 || b.height <= 0 do return
	s, v := clamp(left / b.width, 0, 1), clamp(1 - top / b.height, 0, 1)
	paint_selection(b, s, v)
	hsva := base.color_hsva(b.owner.model.color)
	color_picker_model_set_color(b.owner.model, base.color_from_hsva(base.hsva_create(f64(hsva.h), s, v, hsva.a)))
}

@(private = "file")
saturation_box_layout :: proc(b: ^Saturation_Box) {
	b.width, b.height = dom.offset_width(b.node), dom.offset_height(b.node)
	dom.canvas_set_size(b.canvas, int(b.width * b.owner.pixel_ratio), int(b.height * b.owner.pixel_ratio))
	paint(b)
	hsva := base.color_hsva(b.owner.model.color)
	paint_selection(b, hsva.s, hsva.v)
}

// The saturated color, under a gradient to white on the left, under a gradient to black at the bottom.
@(private = "file")
paint :: proc(b: ^Saturation_Box) {
	width, height := dom.canvas_size(b.canvas)
	if width <= 0 || height <= 0 do return
	c := base.color_from_hsva(base.hsva_create(f64(base.color_hsva(b.owner.model.color).h), 1, 1, 1)).rgba
	saturated := [3]f64{f64(c.r), f64(c.g), f64(c.b)}
	pixels := dom.canvas_pixels(b.canvas)
	for x in 0 ..< width {
		white := 1 - (f64(x) + 0.5) / f64(width)
		column := saturated * (1 - white) + 255 * white
		for y in 0 ..< height {
			light := 1 - (f64(y) + 0.5) / f64(height)
			at := (y * width + x) * 4
			for i in 0 ..< 3 do pixels[at + i] = u8(math.round(column[i] * light))
			pixels[at + 3] = 255
		}
	}
	dom.canvas_commit(b.canvas)
}

@(private = "file")
paint_selection :: proc(b: ^Saturation_Box, s, v: f64) {
	dom.style_set_px(b.selection, .Left, s * b.width)
	dom.style_set_px(b.selection, .Top, b.height - v * b.height)
}

// ---- strips ----

@(private = "file")
strip_init :: proc(w: ^Color_Picker_Widget, s: ^Strip, kind: Strip_Kind) {
	s.owner, s.kind = w, kind
	s.node = ui.append_emmet(w.body, ".standalone-strip" if w.type == .Standalone else ".strip")
	s.overlay = ui.append_emmet(s.node, ".standalone-overlay" if w.type == .Standalone else ".overlay")
	s.slider = ui.append_emmet(s.node, ".slider")
	dom.add_class(s.node, "opacity-strip" if kind == .Opacity else "hue-strip")
	p2_dom_listen(&w.store, s.node, .Pointer_Down, s, proc(data: rawptr, e: ^dom.Event) {
		self := cast(^Strip)data
		self.origin = ui.get_dom_node_page_position(self.node).top
		dom.add_class(self.node, "grabbing")
		target := e.target
		if target != self.slider do set_top(self, e.client_y - self.origin)
		ui.global_pointer_move_monitor_start_monitoring(&self.monitor, target, e.buttons, self, proc(data: rawptr, event: ^dom.Event) {
			strip := cast(^Strip)data
			set_top(strip, event.client_y - strip.origin)
		}, nil)
		base.dispose(&self.pointer_up)
		self.pointer_up = dom.add_listener(target.doc.root, .Pointer_Up, self, proc(data: rawptr, _: ^dom.Event) {
			strip := cast(^Strip)data
			base.dispose(&strip.pointer_up)
			ui.global_pointer_move_monitor_stop_monitoring(&strip.monitor, true)
			dom.remove_class(strip.node, "grabbing")
			color_picker_model_flush_color(strip.owner.model)
		}, {capture = true})
	})
	strip_layout(s)
	strip_show_color(s)
}

@(private = "file")
strip_layout :: proc(s: ^Strip) {
	s.height = dom.offset_height(s.node) - dom.offset_height(s.slider)
	move_slider(s, strip_value(s))
}

@(private = "file")
strip_value :: proc(s: ^Strip) -> f64 {
	hsva := base.color_hsva(s.owner.model.color)
	return hsva.a if s.kind == .Opacity else 1 - f64(hsva.h) / 360
}

@(private = "file")
strip_show_color :: proc(s: ^Strip) {
	move_slider(s, strip_value(s))
	if s.kind != .Opacity do return
	c := s.owner.model.color.rgba
	dom.style_set_property(s.overlay, "background", fmt.tprintf("linear-gradient(to bottom, rgb(%d, %d, %d) 0%%, rgba(%d, %d, %d, 0) 100%%)", c.r, c.g, c.b, c.r, c.g, c.b))
}

@(private = "file")
set_top :: proc(s: ^Strip, top: f64) {
	if s.height <= 0 do return
	value := clamp(1 - top / s.height, 0, 1)
	move_slider(s, value)
	m := s.owner.model
	hsva := base.color_hsva(m.color)
	if s.kind == .Opacity {
		color_picker_model_set_color(m, base.color_from_hsva(base.hsva_create(f64(hsva.h), hsva.s, hsva.v, value)))
	} else {
		h := (1 - value) * 360
		color_picker_model_set_color(m, base.color_from_hsva(base.hsva_create(0 if h == 360 else h, hsva.s, hsva.v, hsva.a)))
	}
}

@(private = "file")
move_slider :: proc(s: ^Strip, value: f64) {dom.style_set_px(s.slider, .Top, (1 - value) * s.height)}
