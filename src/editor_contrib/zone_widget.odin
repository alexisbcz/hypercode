// Ported from vscode/src/vs/editor/contrib/zoneWidget/browser/{zoneWidget.ts,zoneWidget.css} (MIT)
//
// A widget inside of a view zone: it pushes the text down and stays below its position. The base of every peek view.
//
// Subclassing: embed `using zone: Zone_Widget` as the FIRST field of a struct allocated with runtime.heap_allocator(), set the
// procedures of `methods` that you override, call zone_widget_init and then zone_widget_create. A `methods` procedure gets the
// ^Zone_Widget, which is also the pointer to your struct. End a widget with zone_widget_dispose only: it runs the most derived
// `methods.dispose`, which cleans up and then calls that of its base class (zone_widget_dispose_base in the end). That one frees the
// struct in the next turn of the event loop, so disposing from inside of one of the widget's own callbacks is safe.
package editor_contrib

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"

@(private = "file")
ZONE_WIDGET_CSS :: `
.monaco-editor .zone-widget {
	position: absolute;
	z-index: 10;
}
.monaco-editor .zone-widget .zone-widget-container {
	border-top-style: solid;
	border-bottom-style: solid;
	border-top-width: 0;
	border-bottom-width: 0;
	position: relative;
}
`

@(init, private = "file")
register_css :: proc "contextless" () {ui.register_widget_css("zoneWidget", ZONE_WIDGET_CSS)}

// Nothing to register: here for register_all.
register_zone_widget :: proc() {}

// CSS text is borrowed for the life of the widget.
Zone_Widget_Color :: union {
	base.Color,
	string,
}

// `IOptions`. nil selects upstream's default.
Zone_Widget_Options :: struct {
	show_frame:            Maybe(bool), // default true
	show_arrow:            Maybe(bool), // default true
	frame_width:           Maybe(f64),
	class_name:            string, // borrowed for the call of zone_widget_create
	is_accessible:         bool,
	is_resizeable:         bool,
	frame_color:           Zone_Widget_Color, // default blue
	arrow_color:           Zone_Widget_Color, // default blue
	keep_editor_selection: bool,
	ordinal:               Maybe(int),
	show_in_hidden_areas:  bool,
}

// `IStyles`. nil leaves the color as it is.
Zone_Widget_Styles :: struct {
	frame_color: Zone_Widget_Color,
	arrow_color: Zone_Widget_Color,
}

Zone_Widget_Resize_Bounds :: struct {
	min_lines, max_lines: f64,
}

// What subclasses override. nil: the behaviour of the base class.
Zone_Widget_Methods :: struct {
	dispose:                     proc(w: ^Zone_Widget), // must call the base class
	fill_container:              proc(w: ^Zone_Widget, container: ^dom.Element), // required
	apply_styles:                proc(w: ^Zone_Widget), // must call the base class
	on_width:                    proc(w: ^Zone_Widget, width: f64),
	do_layout:                   proc(w: ^Zone_Widget, height, width: f64),
	get_width:                   proc(w: ^Zone_Widget, info: ec.Editor_Layout_Info) -> f64,
	get_maximum_height_in_lines: proc(w: ^Zone_Widget) -> Maybe(f64),
	get_resize_bounds:           proc(w: ^Zone_Widget) -> Zone_Widget_Resize_Bounds,
	reveal_range:                proc(w: ^Zone_Widget, range: ec.Range, is_last_line: bool),
	show:                        proc(w: ^Zone_Widget, where_: ec.Range, height_in_lines: f64), // default zone_widget_show_base
	hide:                        proc(w: ^Zone_Widget), // default zone_widget_hide_base
}

// Handed to the editor; lives until its callers have returned.
@(private = "file")
Zone_Delegate :: struct {
	using zone:  eb.View_Zone,
	widget:      ^Zone_Widget, // nil once the widget has let go of it
	id:          string, // owned
	overlay:     eb.Overlay_Widget,
	overlay_id:  string, // owned
	overlay_dom: ^dom.Element,
}

@(private = "file")
Zone_Arrow :: struct {
	decorations: eb.Editor_Decorations_Collection,
	rule_number: int,
	rule_name:   string, // owned
	color:       string, // owned
	height:      f64,
}

Zone_Widget :: struct {
	methods:             Zone_Widget_Methods,
	editor:              ^eb.Code_Editor,
	options:             Zone_Widget_Options,
	dom_node:            ^dom.Element, // retained
	container:           ^dom.Element, // nil before zone_widget_create
	disposables:         base.Disposable_Store,
	is_showing:          bool, // zone_widget_show is running
	is_disposed:         bool,

	// The rest is private.
	arrow:               ^Zone_Arrow,
	delegate:            ^Zone_Delegate, // `_viewZone`
	has_overlay_widget:  bool,
	resize_sash:         ^ui.Sash,
	is_sash_resize:      bool,
	position_marker_id:  eb.Editor_Decorations_Collection,
	drag:                Maybe(Zone_Drag),
}

@(private = "file")
Zone_Drag :: struct {
	start_y, height_in_lines: f64,
	using bounds:             Zone_Widget_Resize_Bounds,
}

@(private = "file")
round :: proc(x: f64) -> f64 {return math.floor(x + 0.5)}

@(private = "file")
default_color :: proc() -> Zone_Widget_Color {return base.color_from_rgba({0, 122, 204, 1})}

// Valid until the end of the callback.
zone_widget_color_css :: proc(color: Zone_Widget_Color) -> string {
	switch c in color {
	case base.Color: return base.color_to_string(c, context.temp_allocator)
	case string: return c
	}
	return ""
}

// ---------------------------------------------------------------------------------------------------------------------
// Creation

// `methods` must be set already.
zone_widget_init :: proc(w: ^Zone_Widget, editor: ^eb.Code_Editor, options := Zone_Widget_Options{}) {
	w.editor = editor
	w.position_marker_id = {editor = editor}
	w.options = options
	if w.options.show_arrow == nil do w.options.show_arrow = true
	if w.options.show_frame == nil do w.options.show_frame = true
	if w.options.frame_color == nil do w.options.frame_color = default_color()
	if w.options.arrow_color == nil do w.options.arrow_color = default_color()
	w.disposables.items.allocator = lf_heap()

	w.dom_node = dom.node_retain(dom.create_element(eb.code_editor_get_container_dom_node(editor).doc, "div"))
	if !w.options.is_accessible {
		dom.set_attribute(w.dom_node, "aria-hidden", "true")
		dom.set_attribute(w.dom_node, "role", "presentation")
	}
	base.store_add(&w.disposables, base.subscribe(&editor.on_did_layout_change, w, proc(data: rawptr, info: ec.Editor_Layout_Info) {
		w := cast(^Zone_Widget)data
		width := zone_widget_get_width(w, info)
		dom.style_set_px(w.dom_node, .Width, width)
		dom.style_set_px(w.dom_node, .Left, get_left(info))
		if w.methods.on_width != nil do w.methods.on_width(w, width)
	}))
}

// Builds the DOM. Call it once, after zone_widget_init.
zone_widget_create :: proc(w: ^Zone_Widget) {
	dom.add_class(w.dom_node, "zone-widget")
	if w.options.class_name != "" do dom.add_class(w.dom_node, w.options.class_name)
	w.options.class_name = ""

	w.container = dom.append_child(w.dom_node, dom.create_element(w.dom_node.doc, "div"))
	dom.add_class(w.container, "zone-widget-container")
	if w.options.show_arrow.? do w.arrow = arrow_create(w.editor)
	w.methods.fill_container(w, w.container)
	init_sash(w)
	zone_widget_apply_styles(w)
}

// Runs once; the widget must not be used afterwards.
zone_widget_dispose :: proc(w: ^Zone_Widget) {
	if w == nil || w.is_disposed do return
	if w.methods.dispose != nil do w.methods.dispose(w)
	else do zone_widget_dispose_base(w)
}

// The end of every `methods.dispose`.
zone_widget_dispose_base :: proc(w: ^Zone_Widget) {
	if w.is_disposed do return
	w.is_disposed = true
	remove_zone(w)
	eb.editor_decorations_collection_clear(&w.position_marker_id)
	eb.code_editor_decorations_collection_destroy(&w.position_marker_id)
	base.store_destroy(&w.disposables)
	if w.resize_sash != nil do ui.sash_destroy(w.resize_sash)
	w.resize_sash = nil
	arrow_destroy(w.arrow)
	w.arrow = nil
	w.container = nil
	lf_release_node(&w.dom_node)
	lf_free_later(w)
}

// Colors are used until the next call; see Zone_Widget_Color for strings.
zone_widget_style :: proc(w: ^Zone_Widget, styles: Zone_Widget_Styles) {
	if styles.frame_color != nil do w.options.frame_color = styles.frame_color
	if styles.arrow_color != nil do w.options.arrow_color = styles.arrow_color
	zone_widget_apply_styles(w)
}

zone_widget_apply_styles :: proc(w: ^Zone_Widget) {
	if w.methods.apply_styles != nil do w.methods.apply_styles(w)
	else do zone_widget_apply_styles_base(w)
}

zone_widget_apply_styles_base :: proc(w: ^Zone_Widget) {
	if frame := zone_widget_color_css(w.options.frame_color); w.container != nil && frame != "" {
		dom.style_set(w.container, .Border_Top_Color, frame)
		dom.style_set(w.container, .Border_Bottom_Color, frame)
	}
	if color := zone_widget_color_css(w.options.arrow_color); w.arrow != nil && color != "" && w.arrow.color != color {
		lf_assign(&w.arrow.color, color)
		arrow_update_style(w.arrow)
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Geometry

zone_widget_get_width :: proc(w: ^Zone_Widget, info: ec.Editor_Layout_Info) -> f64 {
	if w.methods.get_width != nil do return w.methods.get_width(w, info)
	return f64(info.width - info.minimap.minimap_width - info.vertical_scrollbar_width)
}

@(private = "file")
get_left :: proc(info: ec.Editor_Layout_Info) -> f64 {
	// If minimap is to the left, we move beyond it
	if info.minimap.minimap_width > 0 && info.minimap.minimap_left == 0 do return f64(info.minimap.minimap_width)
	return 0
}

@(private = "file")
do_layout :: proc(w: ^Zone_Widget, height, width: f64) {
	if w.methods.do_layout != nil do w.methods.do_layout(w, height, width)
}

@(private = "file")
on_view_zone_height :: proc(w: ^Zone_Widget, height: f64) {
	dom.style_set_px(w.dom_node, .Height, height)
	if w.container != nil {
		container_height := height - zone_widget_decorating_elements_height(w)
		dom.style_set_px(w.container, .Height, container_height)
		do_layout(w, container_height, zone_widget_get_width(w, eb.code_editor_get_layout_info(w.editor)))
		if w.is_disposed do return // the layout of a folded peek view ends it
	}
	if w.resize_sash != nil do ui.sash_layout(w.resize_sash)
}

// nil while the widget is not shown.
zone_widget_get_position :: proc(w: ^Zone_Widget) -> Maybe(ec.Position) {
	range, ok := eb.editor_decorations_collection_get_range(&w.position_marker_id, 0).?
	if !ok do return nil
	return ec.range_get_start_position(range)
}

zone_widget_has_focus :: proc(w: ^Zone_Widget) -> bool {
	return w.dom_node != nil && ui.is_ancestor(dom.active_element(w.dom_node.doc), w.dom_node)
}

zone_widget_decorating_elements_height :: proc(w: ^Zone_Widget) -> f64 {
	line_height := eb.code_editor_get_options(w.editor).line_height
	result: f64
	if w.options.show_arrow.? or_else false do result += 2 * round(line_height / 3)
	if w.options.show_frame.? or_else false do result += 2 * (w.options.frame_width.? or_else round(line_height / 9))
	return result
}

// Gets the maximum widget height in lines. nil: no limit.
zone_widget_get_maximum_height_in_lines :: proc(w: ^Zone_Widget) -> Maybe(f64) {
	if w.methods.get_maximum_height_in_lines != nil do return w.methods.get_maximum_height_in_lines(w)
	options := eb.code_editor_get_options(w.editor)
	return max(12, f64(options.layout_info.height) / options.line_height * 0.8)
}

// ---------------------------------------------------------------------------------------------------------------------
// Showing

// A position is an empty range.
zone_widget_show :: proc {
	zone_widget_show_range,
	zone_widget_show_position,
}

zone_widget_show_position :: proc(w: ^Zone_Widget, where_: ec.Position, height_in_lines: f64) {
	zone_widget_show_range(w, ec.range_from_positions(where_), height_in_lines)
}

zone_widget_show_range :: proc(w: ^Zone_Widget, where_: ec.Range, height_in_lines: f64) {
	if w.methods.show != nil do w.methods.show(w, where_, height_in_lines)
	else do zone_widget_show_base(w, where_, height_in_lines)
}

zone_widget_show_base :: proc(w: ^Zone_Widget, where_: ec.Range, height_in_lines: f64) {
	w.is_showing = true
	show_impl(w, where_, height_in_lines)
	w.is_showing = false
	if w.is_disposed do return // by a listener of the selection
	set_position_marker(w, where_)
}

@(private = "file")
set_position_marker :: proc(w: ^Zone_Widget, range: ec.Range) {
	eb.editor_decorations_collection_set(&w.position_marker_id, {{range, &ec.model_decoration_options_empty}})
}

zone_widget_update_position_and_height :: proc(w: ^Zone_Widget, position: ec.Position, height_in_lines: Maybe(f64) = nil) {
	d := w.delegate
	if d == nil do return
	d.after_line_number = position.line_number
	d.after_column = position.column
	if height, ok := height_in_lines.?; ok do d.height_in_lines = height
	layout_zone(w)
	if w.is_disposed do return
	set_position_marker(w, ec.range_from_positions(position))
	update_sash_enablement(w)
}

@(private = "file")
layout_zone :: proc(w: ^Zone_Widget) {
	eb.code_editor_change_view_zones(w.editor, w.delegate, proc(data: rawptr, accessor: eb.View_Zone_Change_Accessor) {
		accessor.layout_zone(accessor.data, (cast(^Zone_Delegate)data).id)
	})
}

zone_widget_hide :: proc(w: ^Zone_Widget) {
	if w.methods.hide != nil do w.methods.hide(w)
	else do zone_widget_hide_base(w)
}

zone_widget_hide_base :: proc(w: ^Zone_Widget) {
	remove_zone(w)
	if w.arrow != nil do eb.editor_decorations_collection_clear(&w.arrow.decorations)
	eb.editor_decorations_collection_clear(&w.position_marker_id)
	w.is_sash_resize = false
}

// Takes the zone and the overlay widget out of the editor.
@(private = "file")
remove_zone :: proc(w: ^Zone_Widget) {
	d := w.delegate
	if d == nil do return
	w.delegate = nil
	d.widget = nil
	eb.code_editor_change_view_zones(w.editor, d, proc(data: rawptr, accessor: eb.View_Zone_Change_Accessor) {
		accessor.remove_zone(accessor.data, (cast(^Zone_Delegate)data).id)
	})
	drop_overlay_widget(w, d)
	delegate_free_later(d)
}

@(private = "file")
drop_overlay_widget :: proc(w: ^Zone_Widget, d: ^Zone_Delegate) {
	if !w.has_overlay_widget do return
	w.has_overlay_widget = false
	eb.code_editor_remove_overlay_widget(w.editor, &d.overlay)
}

// The view may be in the middle of a layout that uses it.
@(private = "file")
delegate_free_later :: proc(d: ^Zone_Delegate) {
	base.set_timeout(0, d, proc(data: rawptr) {
		d := cast(^Zone_Delegate)data
		lf_release_node(&d.dom_node)
		dom.node_release(d.overlay_dom)
		lf_delete(d.id)
		lf_delete(d.overlay_id)
		free(d, lf_heap())
	})
}

@(private = "file")
delegate_create :: proc(w: ^Zone_Widget, position: ec.Position, height_in_lines: f64) -> ^Zone_Delegate {
	d := new(Zone_Delegate, lf_heap())
	d.widget = w
	d.data = d
	d.dom_node = dom.node_retain(dom.create_element(w.dom_node.doc, "div"))
	dom.style_set(d.dom_node, .Overflow, "hidden")
	d.after_line_number = position.line_number
	d.after_column = position.column
	d.height_in_lines = height_in_lines
	d.show_in_hidden_areas = w.options.show_in_hidden_areas
	d.ordinal = w.options.ordinal
	d.on_dom_node_top = proc(data: rawptr, top: f64) {
		if w := (cast(^Zone_Delegate)data).widget; w != nil do dom.style_set_px(w.dom_node, .Top, top)
	}
	d.on_computed_height = proc(data: rawptr, height: f64) {
		if w := (cast(^Zone_Delegate)data).widget; w != nil do on_view_zone_height(w, height)
	}
	d.overlay_dom = dom.node_retain(w.dom_node)
	d.overlay = {
		data         = d,
		get_id       = proc(data: rawptr) -> string {return (cast(^Zone_Delegate)data).overlay_id},
		get_dom_node = proc(data: rawptr) -> ^dom.Element {return (cast(^Zone_Delegate)data).overlay_dom},
		get_position = proc(data: rawptr) -> Maybe(eb.Overlay_Widget_Position) {return nil},
	}
	return d
}

@(private = "file")
show_impl :: proc(w: ^Zone_Widget, where_: ec.Range, wanted_height_in_lines: f64) {
	Change :: struct {
		widget:   ^Zone_Widget,
		old, new: ^Zone_Delegate,
	}
	height_in_lines := wanted_height_in_lines
	position := ec.range_get_start_position(where_)
	layout_info := eb.code_editor_get_layout_info(w.editor)
	width := zone_widget_get_width(w, layout_info)
	dom.style_set_px(w.dom_node, .Width, width)
	dom.style_set_px(w.dom_node, .Left, get_left(layout_info))
	line_height := eb.code_editor_get_options(w.editor).line_height

	// adjust height_in_lines to viewport
	if limit, ok := zone_widget_get_maximum_height_in_lines(w).?; ok do height_in_lines = min(height_in_lines, limit)

	arrow_height, frame_thickness: f64
	// Render the arrow one 1/3 of an editor line height
	if w.arrow != nil && w.options.show_arrow.? {
		arrow_height = round(line_height / 3)
		if w.arrow.height != arrow_height {
			w.arrow.height = arrow_height
			arrow_update_style(w.arrow)
		}
		arrow_show(w.arrow, position)
	}
	// Render the frame as 1/9 of an editor line height
	if w.options.show_frame.? do frame_thickness = round(line_height / 9)

	// insert zone widget (rendering) and overlay widget (lifecycle)
	change := Change{w, w.delegate, delegate_create(w, position, height_in_lines)}
	if change.old != nil do change.old.widget = nil
	eb.code_editor_change_view_zones(w.editor, &change, proc(data: rawptr, accessor: eb.View_Zone_Change_Accessor) {
		change := cast(^Change)data
		w := change.widget
		if change.old != nil {
			accessor.remove_zone(accessor.data, change.old.id)
			drop_overlay_widget(w, change.old)
		}
		dom.style_set_px(w.dom_node, .Top, -1000)
		w.delegate = change.new
		change.new.id = lf_clone(accessor.add_zone(accessor.data, change.new)) // may lay out
		if w.is_disposed do return
		change.new.overlay_id = strings.concatenate({"vs.editor.contrib.zoneWidget", change.new.id}, lf_heap())
		w.has_overlay_widget = true
		eb.code_editor_add_overlay_widget(w.editor, &change.new.overlay)
	})
	if change.old != nil do delegate_free_later(change.old)
	if w.is_disposed do return
	if w.delegate != change.new { // the editor has no model
		w.delegate = nil
		delegate_free_later(change.new)
	}
	update_sash_enablement(w)

	if w.container != nil && w.options.show_frame.? {
		frame_width := w.options.frame_width.? or_else 0
		if frame_width == 0 do frame_width = frame_thickness
		dom.style_set_px(w.container, .Border_Top_Width, frame_width)
		dom.style_set_px(w.container, .Border_Bottom_Width, frame_width)
	}

	container_height := height_in_lines * line_height - zone_widget_decorating_elements_height(w)
	if w.container != nil {
		dom.style_set_px(w.container, .Top, arrow_height)
		dom.style_set_px(w.container, .Height, container_height)
		dom.style_set(w.container, .Overflow, "hidden")
	}
	do_layout(w, container_height, width)
	if w.is_disposed do return

	if !w.options.keep_editor_selection do eb.code_editor_set_selection(w.editor, where_)
	if w.is_disposed do return

	if model := eb.code_editor_get_model(w.editor); model != nil {
		range := ec.text_model_validate_range(model, ec.range_create(where_.start_line_number, 1, where_.end_line_number + 1, 1))
		is_last_line := range.start_line_number == ec.text_model_get_line_count(model)
		if w.methods.reveal_range != nil do w.methods.reveal_range(w, range, is_last_line)
		else do zone_widget_reveal_range_base(w, range, is_last_line)
	}
}

zone_widget_reveal_range_base :: proc(w: ^Zone_Widget, range: ec.Range, is_last_line: bool) {
	if is_last_line do eb.code_editor_reveal_line_near_top(w.editor, range.end_line_number, .Smooth)
	else do eb.code_editor_reveal_range(w.editor, range, .Smooth)
}

zone_widget_set_css_class :: proc(w: ^Zone_Widget, class_name: string, class_to_replace := "") {
	if w.container == nil do return
	if class_to_replace != "" do dom.remove_class(w.container, class_to_replace)
	dom.add_class(w.container, class_name)
}

// Changes the height. `use_max` limits it to the maximum height.
zone_widget_relayout :: proc(w: ^Zone_Widget, wanted_height_in_lines: f64, use_max := false) {
	height := wanted_height_in_lines
	if limit, ok := zone_widget_get_maximum_height_in_lines(w).?; use_max && ok do height = min(limit, height)
	if w.delegate == nil || w.delegate.height_in_lines == height do return
	w.delegate.height_in_lines = height
	layout_zone(w)
	if !w.is_disposed do update_sash_enablement(w)
}

// ---------------------------------------------------------------------------------------------------------------------
// Sash

@(private = "file")
init_sash :: proc(w: ^Zone_Widget) {
	if w.resize_sash != nil do return
	w.resize_sash = ui.sash_create(w.dom_node, {
		data         = w,
		get_position = proc(data: rawptr, _: ^ui.Sash) -> f64 { // top
			w := cast(^Zone_Widget)data
			// The height is unset until the zone is shown, and the sash is laid out before that
			text := dom.style_get(w.dom_node, .Height)
			height := strconv.parse_f64(strings.trim_suffix(text, "px")) or_else 0
			return math.trunc(height) - zone_widget_decorating_elements_height(w) / 2
		},
		get_start    = proc(_: rawptr, _: ^ui.Sash) -> f64 {return 0}, // left
		get_length   = proc(data: rawptr, _: ^ui.Sash) -> f64 { // width
			info := eb.code_editor_get_layout_info((cast(^Zone_Widget)data).editor)
			return f64(info.width - info.minimap.minimap_width)
		},
	}, {orientation = .Horizontal})
	if !w.options.is_resizeable do ui.sash_set_state(w.resize_sash, .Disabled)

	base.store_add(&w.disposables, base.subscribe(&w.resize_sash.on_did_start, w, proc(data: rawptr, e: ui.Sash_Event) {
		w := cast(^Zone_Widget)data
		if w.delegate != nil do w.drag = Zone_Drag{e.start_y, w.delegate.height_in_lines.? or_else 0, get_resize_bounds(w)}
	}))
	base.store_add(&w.disposables, base.subscribe(&w.resize_sash.on_did_end, w, proc(data: rawptr, _: struct{}) {
		(cast(^Zone_Widget)data).drag = nil
	}))
	base.store_add(&w.disposables, base.subscribe(&w.resize_sash.on_did_change, w, proc(data: rawptr, e: ui.Sash_Event) {
		w := cast(^Zone_Widget)data
		drag, ok := w.drag.?
		if !ok do return
		line_delta := (e.current_y - drag.start_y) / eb.code_editor_get_options(w.editor).line_height
		new_height := drag.height_in_lines + math.trunc(line_delta)
		if new_height > drag.min_lines && new_height < drag.max_lines {
			w.is_sash_resize = true
			zone_widget_relayout(w, new_height)
		}
	}))
}

@(private = "file")
get_resize_bounds :: proc(w: ^Zone_Widget) -> Zone_Widget_Resize_Bounds {
	if w.methods.get_resize_bounds != nil do return w.methods.get_resize_bounds(w)
	return {5, 35}
}

@(private = "file")
update_sash_enablement :: proc(w: ^Zone_Widget) {
	if w.resize_sash == nil do return
	bounds := get_resize_bounds(w)
	ui.sash_set_state(w.resize_sash, .Disabled if bounds.min_lines == bounds.max_lines else .Enabled)
}

// Whether the user has chosen the height by dragging.
zone_widget_uses_resize_height :: proc(w: ^Zone_Widget) -> bool {return w.is_sash_resize}

// ---------------------------------------------------------------------------------------------------------------------
// Arrow

// Numbers are used again, because class names are never freed.
@(private = "file")
used_arrow_numbers: bit_set[0 ..< 128; u128]

@(private = "file")
arrow_create :: proc(editor: ^eb.Code_Editor) -> ^Zone_Arrow {
	a := new(Zone_Arrow, lf_heap())
	a.decorations = {editor = editor}
	a.height = -1
	for a.rule_number < 127 && (a.rule_number in used_arrow_numbers) do a.rule_number += 1
	used_arrow_numbers += {a.rule_number}
	a.rule_name = fmt.aprintf("arrow-decoration-%03d", a.rule_number, allocator = lf_heap())
	return a
}

@(private = "file")
arrow_destroy :: proc(a: ^Zone_Arrow) {
	if a == nil do return
	eb.editor_decorations_collection_clear(&a.decorations)
	eb.code_editor_decorations_collection_destroy(&a.decorations)
	arrow_remove_rules(a)
	used_arrow_numbers -= {a.rule_number}
	lf_delete(a.rule_name)
	lf_delete(a.color)
	free(a, lf_heap())
}

@(private = "file")
arrow_remove_rules :: proc(a: ^Zone_Arrow) {ui.remove_css_rules_containing_selector(a.rule_name)}

@(private = "file")
arrow_update_style :: proc(a: ^Zone_Arrow) {
	arrow_remove_rules(a)
	ui.create_css_rule(
		strings.concatenate({".monaco-editor .", a.rule_name}, context.temp_allocator),
		fmt.tprintf(
			"border-style: solid; border-color: transparent; border-bottom-color: %s; border-width: %vpx; bottom: %vpx !important; margin-left: %vpx;",
			a.color, a.height, -a.height, -a.height,
		),
	)
}

@(private = "file")
arrow_show :: proc(a: ^Zone_Arrow, position: ec.Position) {
	where_ := position
	// the arrow isn't pretty at column 1 and we need to push it out a little
	if where_.column == 1 do where_.column = 2
	options := ec.model_decoration_options_create_dynamic({
		description = "zone-widget-arrow",
		class_name  = a.rule_name,
		stickiness  = .Never_Grows_When_Typing_At_Edges,
	})
	eb.editor_decorations_collection_set(&a.decorations, {{ec.range_from_positions(where_), options}})
	ec.model_decoration_options_release(options)
}
