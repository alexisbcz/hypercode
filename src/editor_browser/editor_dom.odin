// Ported from vscode/src/vs/editor/browser/editorDom.ts (MIT)
//
// A window never scrolls as a whole, so page coordinates are client coordinates (`event.pageX`, `event.clientX`).
package editor_browser

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"

// Relative to the window.
Page_Coordinates :: struct {
	x, y: f64,
}

// Where the editor is in the window.
Editor_Page_Position :: struct {
	x, y, width, height: f64,
}

// Relative to the top left of the editor, without its transforms: safe to combine with other editor metrics. Can be negative.
Coordinates_Relative_To_Editor :: struct {
	x, y: f64,
}

create_editor_page_position :: proc(editor_view_dom_node: ^dom.Element) -> Editor_Page_Position {
	p := base_ui.get_dom_node_page_position(editor_view_dom_node)
	return {p.left, p.top, p.width, p.height}
}

// The bounding rectangle has the size after transforms, offset_width and offset_height the size before: this detects a scale.
create_coordinates_relative_to_editor :: proc(
	editor_view_dom_node: ^dom.Element,
	editor_page_position: Editor_Page_Position,
	pos: Page_Coordinates,
) -> Coordinates_Relative_To_Editor {
	w, h := dom.offset_width(editor_view_dom_node), dom.offset_height(editor_view_dom_node)
	scale_x := editor_page_position.width / w if w > 0 && editor_page_position.width > 0 else 1
	scale_y := editor_page_position.height / h if h > 0 && editor_page_position.height > 0 else 1
	return {(pos.x - editor_page_position.x) / scale_x, (pos.y - editor_page_position.y) / scale_y}
}

// The class `EditorMouseEvent`. A plain value. `browser_event` and `target` are borrowed for the duration of the callback: see
// editor_dom_mouse_event_keep.
Editor_Dom_Mouse_Event :: struct {
	using standard:          base_ui.Standard_Mouse_Event,
	// With pointer capture, `target` does not have to be what is under the mouse.
	is_from_pointer_capture: bool,
	pos:                     Page_Coordinates,
	editor_view_dom_node:    ^dom.Element,
	editor_pos_cache:        Maybe(Editor_Page_Position),
	relative_pos_cache:      Maybe(Coordinates_Relative_To_Editor),
}

editor_dom_mouse_event_create :: proc(e: ^dom.Event, is_from_pointer_capture: bool, editor_view_dom_node: ^dom.Element) -> Editor_Dom_Mouse_Event {
	standard := base_ui.standard_mouse_event(e)
	return {
		standard = standard,
		is_from_pointer_capture = is_from_pointer_capture,
		pos = {standard.posx, standard.posy},
		editor_view_dom_node = editor_view_dom_node,
	}
}

// `editorPos`, measured once.
editor_dom_mouse_event_get_editor_pos :: proc(e: ^Editor_Dom_Mouse_Event) -> Editor_Page_Position {
	if p, ok := e.editor_pos_cache.?; ok do return p
	p := create_editor_page_position(e.editor_view_dom_node)
	e.editor_pos_cache = p
	return p
}

// `relativePos`, measured once. Prefer it: it takes the transforms of the editor into account.
editor_dom_mouse_event_get_relative_pos :: proc(e: ^Editor_Dom_Mouse_Event) -> Coordinates_Relative_To_Editor {
	if p, ok := e.relative_pos_cache.?; ok do return p
	p := create_coordinates_relative_to_editor(e.editor_view_dom_node, editor_dom_mouse_event_get_editor_pos(e), e.pos)
	e.relative_pos_cache = p
	return p
}

// A copy that may outlive the callback: it has no browser event and holds its target. End it with editor_dom_mouse_event_release.
editor_dom_mouse_event_keep :: proc(e: ^Editor_Dom_Mouse_Event) -> Editor_Dom_Mouse_Event {
	kept := e^
	kept.browser_event = nil
	if kept.target != nil do dom.node_retain(kept.target)
	return kept
}

editor_dom_mouse_event_release :: proc(e: ^Editor_Dom_Mouse_Event) {
	if e.target != nil do dom.node_release(e.target)
	e^ = {}
}

@(private = "file")
Mouse_Listener :: struct {
	editor_view_dom_node: ^dom.Element,
	data:                 rawptr,
	callback:             proc(data: rawptr, e: ^Editor_Dom_Mouse_Event),
	listener:             base.Disposable,
}

// `EditorMouseEventFactory` and `EditorPointerEventFactory`: one procedure for all of their events. `type` is one of the mouse and
// pointer events. End it with the result, before the target is destroyed or after.
editor_mouse_event_listen :: proc(
	editor_view_dom_node, target: ^dom.Node,
	type: dom.Event_Type,
	data: rawptr,
	callback: proc(data: rawptr, e: ^Editor_Dom_Mouse_Event),
	options := dom.Listener_Options{},
) -> base.Disposable {
	l := new(Mouse_Listener)
	l.editor_view_dom_node, l.data, l.callback = editor_view_dom_node, data, callback
	l.listener = dom.add_listener(target, type, l, proc(data: rawptr, e: ^dom.Event) {
		l := cast(^Mouse_Listener)data
		event := editor_dom_mouse_event_create(e, false, l.editor_view_dom_node)
		l.callback(l.data, &event)
	}, options)
	return base.to_disposable(l, proc(data: rawptr) {
		l := cast(^Mouse_Listener)data
		base.dispose(&l.listener)
		free(l)
	})
}

// ---------------------------------------------------------------------------------------------------------------------

// Must not move while it is monitoring.
Global_Editor_Pointer_Move_Monitor :: struct {
	editor_view_dom_node:  ^dom.Element,
	monitor:               base_ui.Global_Pointer_Move_Monitor,
	keydown_listener:      base.Disposable,
	data:                  rawptr,
	pointer_move_callback: proc(data: rawptr, e: ^Editor_Dom_Mouse_Event),
	on_stop_callback:      proc(data: rawptr, browser_event: ^dom.Event),
}

global_editor_pointer_move_monitor_init :: proc(m: ^Global_Editor_Pointer_Move_Monitor, editor_view_dom_node: ^dom.Element) {
	m^ = {editor_view_dom_node = editor_view_dom_node}
}

global_editor_pointer_move_monitor_destroy :: proc(m: ^Global_Editor_Pointer_Move_Monitor) {
	base.dispose(&m.keydown_listener)
	base_ui.global_pointer_move_monitor_destroy(&m.monitor)
}

// `on_stop_callback` gets the pointer or keyboard event that ended the operation, or nil.
global_editor_pointer_move_monitor_start_monitoring :: proc(
	m: ^Global_Editor_Pointer_Move_Monitor,
	initial_element: ^dom.Element,
	initial_buttons: int,
	data: rawptr,
	pointer_move_callback: proc(data: rawptr, e: ^Editor_Dom_Mouse_Event),
	on_stop_callback: proc(data: rawptr, browser_event: ^dom.Event),
) {
	base.dispose(&m.keydown_listener)
	m.data, m.pointer_move_callback, m.on_stop_callback = data, pointer_move_callback, on_stop_callback

	// Any key except for the modifiers cancels the monitoring.
	m.keydown_listener = dom.add_listener(initial_element.doc.root, .Key_Down, m, proc(data: rawptr, e: ^dom.Event) {
		m := cast(^Global_Editor_Pointer_Move_Monitor)data
		event := base_ui.standard_keyboard_event(e)
		if base.is_modifier_key(event.key_code) do return
		base_ui.global_pointer_move_monitor_stop_monitoring(&m.monitor, true, e)
	}, {capture = true})

	base_ui.global_pointer_move_monitor_start_monitoring(
		&m.monitor,
		initial_element,
		initial_buttons,
		m,
		proc(data: rawptr, e: ^dom.Event) {
			m := cast(^Global_Editor_Pointer_Move_Monitor)data
			event := editor_dom_mouse_event_create(e, true, m.editor_view_dom_node)
			m.pointer_move_callback(m.data, &event)
		},
		proc(data: rawptr, e: ^dom.Event) {
			m := cast(^Global_Editor_Pointer_Move_Monitor)data
			base.dispose(&m.keydown_listener)
			m.on_stop_callback(m.data, e)
		},
	)
}

global_editor_pointer_move_monitor_stop_monitoring :: proc(m: ^Global_Editor_Pointer_Move_Monitor, e: ^dom.Event = nil) {
	base_ui.global_pointer_move_monitor_stop_monitoring(&m.monitor, true, e)
}

// ---------------------------------------------------------------------------------------------------------------------

// CSS text or a theme colour; nil = not set.
Css_Property_Value :: union {
	string,
	base.Theme_Color,
}

Css_Properties :: struct {
	border, border_color, border_radius:                    Css_Property_Value,
	font_style, font_weight, font_size, font_family:        Css_Property_Value,
	unicode_bidi, text_decoration, color, background_color: Css_Property_Value,
	opacity, vertical_align, cursor, margin, padding:       Css_Property_Value,
	width, height, display:                                 Css_Property_Value,
}

@(private = "file", rodata)
CSS_PROPERTY_NAMES := [?]string {
	"border", "border-color", "border-radius",
	"font-style", "font-weight", "font-size", "font-family",
	"unicode-bidi", "text-decoration", "color", "background-color",
	"opacity", "vertical-align", "cursor", "margin", "padding",
	"width", "height", "display",
}

#assert(size_of(Css_Properties) == len(CSS_PROPERTY_NAMES) * size_of(Css_Property_Value))

@(private = "file")
Ref_Counted_Css_Rule :: struct {
	owner:           ^Dynamic_Css_Rules,
	key:             string,
	class_name:      string,
	sheet:           ^dom.Sheet,
	reference_count: int,
}

// Makes CSS rules bound to a class name and shares equal ones. Unused rules stay for a second, so that they can be used again.
Dynamic_Css_Rules :: struct {
	container:       ^dom.Element,
	instance_id:     int,
	counter:         int,
	rules:           map[string]^Ref_Counted_Css_Rule,
	garbage_collect: base.Run_Once_Scheduler,
}

@(private = "file")
dynamic_css_rules_id_pool: int

// `container_dom_node` is the container of the editor. Do not move the struct.
dynamic_css_rules_init :: proc(r: ^Dynamic_Css_Rules, container_dom_node: ^dom.Element) {
	dynamic_css_rules_id_pool += 1
	r^ = {container = container_dom_node, instance_id = dynamic_css_rules_id_pool}
	r.rules = make(map[string]^Ref_Counted_Css_Rule)
	base.run_once_scheduler_init(&r.garbage_collect, r, proc(data: rawptr) {
		r := cast(^Dynamic_Css_Rules)data
		unused := make([dynamic]^Ref_Counted_Css_Rule, context.temp_allocator)
		for _, rule in r.rules do if rule.reference_count <= 0 do append(&unused, rule)
		for rule in unused do rule_destroy(rule)
	}, 1000)
}

// Dispose all references first.
dynamic_css_rules_destroy :: proc(r: ^Dynamic_Css_Rules) {
	base.run_once_scheduler_destroy(&r.garbage_collect)
	all := make([dynamic]^Ref_Counted_Css_Rule, context.temp_allocator)
	for _, rule in r.rules do append(&all, rule)
	for rule in all do rule_destroy(rule)
	delete(r.rules)
	r.rules = nil
}

@(private = "file")
rule_destroy :: proc(rule: ^Ref_Counted_Css_Rule) {
	delete_key(&rule.owner.rules, rule.key)
	base_ui.destroy_style_sheet(rule.sheet)
	delete(rule.key)
	delete(rule.class_name)
	free(rule)
}

// `class_name` is borrowed until `reference` is disposed.
Class_Name_Reference :: struct {
	class_name: string,
	reference:  base.Disposable,
}

dynamic_css_rules_create_class_name_ref :: proc(r: ^Dynamic_Css_Rules, options: Css_Properties) -> Class_Name_Reference {
	options := options
	declarations := strings.builder_make(context.temp_allocator)
	for value, i in transmute([len(CSS_PROPERTY_NAMES)]Css_Property_Value)options {
		switch v in value {
		case string: fmt.sbprintf(&declarations, "\n\t%s: %s;", CSS_PROPERTY_NAMES[i], v)
		case base.Theme_Color:
			fmt.sbprintf(&declarations, "\n\t%s: %s;", CSS_PROPERTY_NAMES[i], platform.as_css_variable(v.id, context.temp_allocator))
		}
	}
	key := strings.to_string(declarations)
	rule := r.rules[key]
	if rule == nil {
		rule = new(Ref_Counted_Css_Rule)
		rule.owner = r
		rule.key = strings.clone(key)
		rule.class_name = fmt.aprintf("dyn-rule-%d-%d", r.instance_id, r.counter)
		r.counter += 1
		container := r.container if base_ui.is_in_shadow_dom(r.container) else nil
		rule.sheet = base_ui.create_style_sheet(container, fmt.tprintf(".%s {{%s\n}}", rule.class_name, key))
		r.rules[rule.key] = rule
	}
	rule.reference_count += 1
	return {rule.class_name, base.to_disposable(rule, proc(data: rawptr) {
		rule := cast(^Ref_Counted_Css_Rule)data
		rule.reference_count -= 1
		base.run_once_scheduler_schedule(&rule.owner.garbage_collect)
	})}
}
