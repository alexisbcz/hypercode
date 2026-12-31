// Where the parts of a window are and which show. The parts are placed absolutely; the sizes follow from the state in Layout.
// Behaviour follows vscode/src/vs/workbench/browser/layout.ts (MIT), without floating parts and the grid.
package workbench

import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:gfx"
import "hc:platform"

Part :: enum u8 {
	Title_Bar,
	Activity_Bar,
	Side_Bar,
	Editor,
	Panel,
	Auxiliary_Bar,
	Status_Bar,
}

Side_Bar_Position :: enum u8 {
	Left,
	Right,
}

Panel_Position :: enum u8 {
	Bottom,
	Left,
	Right,
	Top,
}

// How far a panel at the bottom or top reaches.
Panel_Alignment :: enum u8 {
	Center, // as wide as the editors
	Left, // also below the left side bar
	Right,
	Justify,
}

TITLE_BAR_HEIGHT :: 35.0
STATUS_BAR_HEIGHT :: 24.0
CARD_GAP :: 4.0 // around and between the parts, which look like cards; not in zen mode
ACTIVITY_BAR_WIDTH :: 48.0
@(private = "file")
SIDE_MINIMUM :: 170.0
@(private = "file")
SIDE_DEFAULT :: 300.0
@(private = "file")
PANEL_MINIMUM_HEIGHT :: 77.0
@(private = "file")
PANEL_MINIMUM_WIDTH :: 300.0
@(private = "file")
EDITOR_MINIMUM :: 170.0

@(private)
Resizable_Part :: enum u8 {
	Side_Bar,
	Panel,
	Auxiliary_Bar,
}

Layout :: struct {
	w:                 ^Workbench,
	service:           platform.Layout_Service,
	width, height:     f64, // of the window
	hidden:            [Part]bool, // what the user wants
	side_width:        f64, // of the primary side bar
	auxiliary_width:   f64,
	panel_height:      f64, // at the bottom or top
	panel_width:       f64, // at the left or right
	panel_position:    Panel_Position,
	panel_alignment:   Panel_Alignment,
	panel_maximized:   bool,
	fullscreen:        bool,
	zen:               Maybe(Zen_State),
	rects:             [Part]dom.Box, // on the screen; empty when hidden
	bottom:            f64, // of the cards
	sashes:            [Resizable_Part]^base_ui.Sash,
	drag_start:        f64,
	focus:             [Part]Part_Focus,
	keys:              Layout_Keys,
	on_did_change:     base.Emitter(struct{}), // visibility, position or size of a part
	last_editor_focus: bool,
	ready:             bool,
	store:             base.Disposable_Store,
}

@(private)
Zen_State :: struct {
	hidden:           [Part]bool, // before
	went_fullscreen:  bool,
	centered:         bool, // was already centered
	line_numbers:     bool,
	do_not_disturb:   bool,
	leaving:          bool,
}

@(private)
Part_Focus :: struct {
	layout:  ^Layout,
	part:    Part,
	tracker: base_ui.Focus_Tracker,
	active:  bool,
}

@(private)
Layout_Keys :: struct {
	visible:         [Part]platform.Context_Key,
	focused:         [Part]platform.Context_Key,
	zen:             platform.Context_Key,
	centered:        platform.Context_Key,
	fullscreen:      platform.Context_Key,
	panel_position:  platform.Context_Key,
	panel_alignment: platform.Context_Key,
	panel_maximized: platform.Context_Key,
	side_position:   platform.Context_Key,
}

@(private = "file")
STATE_KEY :: "workbench.layout"
@(private = "file")
SIZES_KEY :: "workbench.layout.sizes"

// ---------------------------------------------------------------------------------------------------------------------
// Life

@(private)
layout_create :: proc(w: ^Workbench) -> ^Layout {
	l := sh_new(Layout)
	w.layout = l
	l.w = w
	size, _ := gfx.window_size(w.window)
	zoom := window_zoom_factor(w)
	l.width, l.height = f64(size.x) / zoom, f64(size.y) / zoom
	l.side_width, l.auxiliary_width, l.panel_height, l.panel_width = SIDE_DEFAULT, SIDE_DEFAULT, 0, 0
	l.hidden[.Panel], l.hidden[.Auxiliary_Bar] = true, true
	keys := w.services.context_keys
	key :: proc(keys: ^platform.Context_Key_Service, name: string, value: base.Js_Value) -> platform.Context_Key {
		return platform.context_key_service_create_key(keys, name, value)
	}
	l.keys.visible = {
		.Title_Bar = key(keys, "titleBarVisible", true), .Activity_Bar = key(keys, "activityBarVisible", true),
		.Side_Bar = key(keys, "sideBarVisible", false), .Editor = key(keys, "mainEditorAreaVisible", true), .Panel = key(keys, "panelVisible", false),
		.Auxiliary_Bar = key(keys, "auxiliaryBarVisible", false), .Status_Bar = key(keys, "statusBarVisible", true),
	}
	l.keys.focused = {
		.Title_Bar = key(keys, "titleBarFocus", false), .Activity_Bar = key(keys, "activityBarFocus", false), .Side_Bar = key(keys, "sideBarFocus", false),
		.Editor = key(keys, "editorAreaFocus", false), .Panel = key(keys, "panelFocus", false), .Auxiliary_Bar = key(keys, "auxiliaryBarFocus", false),
		.Status_Bar = key(keys, "statusBarFocused", false),
	}
	l.keys.zen, l.keys.centered, l.keys.fullscreen = key(keys, "inZenMode", false), key(keys, "isCenteredLayout", false), key(keys, "isFullscreen", false)
	l.keys.panel_position, l.keys.panel_alignment = key(keys, "panelPosition", "bottom"), key(keys, "panelAlignment", "center")
	l.keys.panel_maximized, l.keys.side_position = key(keys, "panelMaximized", false), key(keys, "sideBarPosition", "left")
	make_service(l)
	restore_state(l)
	base.store_add(&l.store, base.subscribe(&w.services.storage.on_will_save_state, l, proc(data: rawptr, _: platform.Will_Save_State_Reason) {layout_save((^Layout)(data))}))
	base.store_add(&l.store, base.subscribe(&w.services.configuration.on_did_change_configuration, l, on_configuration))
	return l
}

@(private)
layout_destroy :: proc(l: ^Layout) {
	if l == nil do return
	for &sash in l.sashes do if sash != nil do base_ui.sash_destroy(sash)
	for part in Part do if l.focus[part].active do base_ui.focus_tracker_destroy(&l.focus[part].tracker)
	base.store_destroy(&l.store)
	base.emitter_destroy(&l.on_did_change)
	l.w.services.layout = nil
	platform.layout_service_destroy_events(&l.service)
	free(l, sh_heap())
}

// Puts the parts, which exist by now, into the window.
@(private)
layout_build :: proc(w: ^Workbench) {
	l := w.layout
	for part in Part {
		el := part_element(w, part)
		if el == nil do continue
		dom.append_child(w.container, el)
		f := &l.focus[part]
		f.layout, f.part, f.active = l, part, true
		base_ui.focus_tracker_init(&f.tracker, el)
		base.store_add(&l.store, base.subscribe(&f.tracker.on_did_focus, f, proc(data: rawptr, _: struct{}) {
			f := (^Part_Focus)(data)
			platform.context_key_set(f.layout.keys.focused[f.part], true)
			dom.add_class(part_element(f.layout.w, f.part), "focused")
		}))
		base.store_add(&l.store, base.subscribe(&f.tracker.on_did_blur, f, proc(data: rawptr, _: struct{}) {
			f := (^Part_Focus)(data)
			platform.context_key_set(f.layout.keys.focused[f.part], false)
			if el := part_element(f.layout.w, f.part); el != nil do dom.remove_class(el, "focused")
		}))
	}
	if w.editors.minimum_size != nil do base.store_add(&l.store, base.subscribe(&w.editors.on_did_change_size_limits, l, proc(data: rawptr, _: struct{}) {layout_relayout((^Layout)(data).w)}))
	make_sash(l, .Side_Bar)
	make_sash(l, .Auxiliary_Bar)
	make_sash(l, .Panel)
	l.ready = true
	update_classes(l)
	for location in View_Container_Location do views_part_visible(w, location, layout_is_visible(w, location_part(location)))
	layout_relayout(w)
}

@(private = "file")
part_element :: proc(w: ^Workbench, part: Part) -> ^dom.Element {
	switch part {
	case .Title_Bar: return w.title_bar.element if w.title_bar != nil else nil
	case .Activity_Bar: return w.activity_bar.element if w.activity_bar != nil else nil
	case .Side_Bar, .Panel, .Auxiliary_Bar:
		if w.views == nil do return nil
		p := w.views.parts[.Side_Bar if part == .Side_Bar else .Panel if part == .Panel else .Auxiliary_Bar]
		return p.element if p != nil else nil
	case .Editor: return w.editors.element
	case .Status_Bar: return w.status_bar.element if w.status_bar != nil else nil
	}
	return nil
}

// ---------------------------------------------------------------------------------------------------------------------
// The platform's interface

@(private = "file")
make_service :: proc(l: ^Layout) {
	s := &l.service
	s.data = l
	s.main_container_dimension = proc(data: rawptr) -> platform.Dimension {return {(^Layout)(data).width, (^Layout)(data).height}}
	s.active_container_dimension = s.main_container_dimension
	s.main_container = proc(data: rawptr) -> platform.Layout_Container {return (^Layout)(data).w.container}
	s.active_container = s.main_container
	s.containers = proc(data: rawptr, allocator := context.allocator) -> []platform.Layout_Container {
		out := make([]platform.Layout_Container, 1, allocator)
		out[0] = (^Layout)(data).w.container
		return out
	}
	s.get_container = proc(data: rawptr, _: rawptr) -> platform.Layout_Container {return (^Layout)(data).w.container}
	s.main_container_offset = proc(data: rawptr) -> platform.Layout_Offset_Info {
		top := (^Layout)(data).rects[.Title_Bar].h
		return {top = top, quick_pick_top = max(6, top - 29) if top > 0 else 6} // over the command centre
	}
	s.active_container_offset = s.main_container_offset
	s.focus = proc(data: rawptr) {layout_focus_part((^Layout)(data).w, .Editor)}
	l.w.services.layout = s
}

// ---------------------------------------------------------------------------------------------------------------------
// Questions

// Whether a part shows now, with zen mode, full screen and the settings taken into account.
layout_is_visible :: proc(w: ^Workbench, part: Part) -> bool {
	l := w.layout
	#partial switch part {
	case .Title_Bar:
		if l.fullscreen && !base.IS_MACINTOSH do return false
		if _, zen := l.zen.?; zen && l.fullscreen do return false
		return true
	case .Editor: return !(l.panel_maximized && !l.hidden[.Panel])
	case .Activity_Bar: return !l.hidden[.Activity_Bar]
	}
	return !l.hidden[part]
}

layout_has_focus :: proc(w: ^Workbench, part: Part) -> bool {
	el, active := part_element(w, part), dom.active_element(w.doc)
	return el != nil && active != nil && dom.contains_composed(el, active)
}

layout_side_bar_position :: proc(w: ^Workbench) -> Side_Bar_Position {
	return .Right if sh_string(w, "workbench.sideBar.location", "left") == "right" else .Left
}
layout_panel_position :: proc(w: ^Workbench) -> Panel_Position {return w.layout.panel_position}
layout_panel_alignment :: proc(w: ^Workbench) -> Panel_Alignment {return w.layout.panel_alignment}
layout_is_panel_maximized :: proc(w: ^Workbench) -> bool {return w.layout.panel_maximized && !w.layout.hidden[.Panel]}
layout_is_zen_mode :: proc(w: ^Workbench) -> bool {return w.layout.zen != nil}
// In window coordinates; empty when hidden.
layout_part_rect :: proc(w: ^Workbench, part: Part) -> dom.Box {return w.layout.rects[part]}

// ---------------------------------------------------------------------------------------------------------------------
// Changes

layout_set_visible :: proc(w: ^Workbench, part: Part, visible: bool) {
	l := w.layout
	#partial switch part {
	case .Title_Bar: return // always there
	case .Editor:
		layout_set_panel_maximized(w, !visible)
		return
	}
	if l.hidden[part] == !visible do return
	had_focus := layout_has_focus(w, part)
	l.hidden[part] = !visible
	if part == .Panel && !visible do l.panel_maximized = false
	platform.context_key_set(l.keys.visible[part], visible)
	platform.context_key_set(l.keys.panel_maximized, layout_is_panel_maximized(w))
	if !l.ready do return
	update_classes(l)
	layout_relayout(w)
	#partial switch part {
	case .Side_Bar: views_part_visible(w, .Side_Bar, visible)
	case .Panel: views_part_visible(w, .Panel, visible)
	case .Auxiliary_Bar: views_part_visible(w, .Auxiliary_Bar, visible)
	}
	if !visible && had_focus do editor_area_focus(w)
	if _, zen := l.zen.?; !zen {
		// These two are settings, so that they are the same in all windows
		#partial switch part {
		case .Status_Bar: setting_update(w, "workbench.statusBar.visible", visible)
		case .Activity_Bar: setting_update(w, "workbench.activityBar.location", base.Js_Value(nil) if visible else base.Js_Value("hidden"))
		}
	}
}

layout_toggle :: proc(w: ^Workbench, part: Part) {layout_set_visible(w, part, !layout_is_visible(w, part))}

layout_focus_part :: proc(w: ^Workbench, part: Part) {
	layout_set_visible(w, part, true)
	switch part {
	case .Editor: editor_area_focus(w)
	case .Side_Bar: focus_container(w, .Side_Bar)
	case .Panel: focus_container(w, .Panel)
	case .Auxiliary_Bar: focus_container(w, .Auxiliary_Bar)
	case .Activity_Bar: composite_bar_focus(w.views.activity_bar)
	case .Status_Bar: status_bar_focus(w)
	case .Title_Bar: title_bar_focus(w)
	}
}

@(private = "file")
focus_container :: proc(w: ^Workbench, location: View_Container_Location) {
	if c := views_active_container(w, location); c != nil do views_focus_container(w, c)
	else do dom.focus(w.views.parts[location].element)
}

@(private)
editor_area_focus :: proc(w: ^Workbench) {
	if w.closing do return // the editors may be gone
	if w.editors.focus != nil do w.editors.focus(w.editors.data)
	else do dom.focus(w.container)
}

// F6: goes through the visible parts.
layout_focus_next_part :: proc(w: ^Workbench, delta: int) {
	order := [?]Part{.Editor, .Panel, .Auxiliary_Bar, .Status_Bar, .Activity_Bar, .Side_Bar}
	at := 0
	for part, i in order do if layout_has_focus(w, part) do at = i
	for _ in order {
		at = (at + delta) %% len(order)
		if layout_is_visible(w, order[at]) {
			layout_focus_part(w, order[at])
			return
		}
	}
}

layout_set_panel_position :: proc(w: ^Workbench, position: Panel_Position) {
	l := w.layout
	if l.panel_position == position do return
	l.panel_position = position
	update_position_keys(l)
	if !l.ready do return
	remake_panel_sash(l)
	update_classes(l)
	layout_relayout(w)
	for c in w.views.containers do if c.location == .Panel do container_update_orientation(c)
	layout_set_visible(w, .Panel, true)
}

layout_set_panel_alignment :: proc(w: ^Workbench, alignment: Panel_Alignment) {
	l := w.layout
	if l.panel_alignment == alignment do return
	l.panel_alignment = alignment
	if l.panel_position == .Left || l.panel_position == .Right do layout_set_panel_position(w, .Bottom)
	update_position_keys(l)
	layout_set_panel_maximized(w, false)
	layout_relayout(w)
}

// The panel covers the editors.
layout_set_panel_maximized :: proc(w: ^Workbench, maximized: bool) {
	l := w.layout
	if l.panel_maximized == maximized do return
	l.panel_maximized = maximized
	if maximized do layout_set_visible(w, .Panel, true)
	platform.context_key_set(l.keys.panel_maximized, layout_is_panel_maximized(w))
	platform.context_key_set(l.keys.visible[.Editor], !layout_is_panel_maximized(w))
	update_classes(l)
	layout_relayout(w)
	if maximized && layout_has_focus(w, .Editor) do layout_focus_part(w, .Panel)
}

layout_set_centered :: proc(w: ^Workbench, centered: bool) {
	if w.editors.set_centered == nil do return
	w.editors.set_centered(w.editors.data, centered)
	platform.context_key_set(w.layout.keys.centered, centered)
}

// `delta` in points, for the resize commands: makes the focused part, or the editors, larger or smaller.
layout_resize_focused :: proc(w: ^Workbench, delta_width, delta_height: f64) {
	l := w.layout
	horizontal_panel := l.panel_position == .Bottom || l.panel_position == .Top
	switch {
	case layout_has_focus(w, .Side_Bar): l.side_width += delta_width
	case layout_has_focus(w, .Auxiliary_Bar): l.auxiliary_width += delta_width
	case layout_has_focus(w, .Panel):
		if horizontal_panel do l.panel_height += delta_height
		else do l.panel_width += delta_width
	case: // the editors: from their neighbours
		if delta_width != 0 {
			if layout_is_visible(w, .Side_Bar) do l.side_width -= delta_width
			else if layout_is_visible(w, .Auxiliary_Bar) do l.auxiliary_width -= delta_width
		}
		if delta_height != 0 && horizontal_panel do l.panel_height -= delta_height
	}
	l.side_width, l.auxiliary_width = max(l.side_width, SIDE_MINIMUM), max(l.auxiliary_width, SIDE_MINIMUM)
	l.panel_height, l.panel_width = max(l.panel_height, PANEL_MINIMUM_HEIGHT), max(l.panel_width, PANEL_MINIMUM_WIDTH)
	layout_relayout(w)
}

@(private)
layout_set_fullscreen :: proc(w: ^Workbench, fullscreen: bool) {
	l := w.layout
	if l.fullscreen == fullscreen do return
	l.fullscreen = fullscreen
	platform.context_key_set(l.keys.fullscreen, fullscreen)
	base_ui.set_fullscreen(fullscreen, w.doc)
	// Zen mode ends with the full screen that it started
	if zen, ok := l.zen.?; ok && !fullscreen && zen.went_fullscreen do layout_set_zen_mode(w, false)
	platform.context_key_set(l.keys.visible[.Title_Bar], layout_is_visible(w, .Title_Bar))
	update_classes(l)
	layout_relayout(w)
}

// Only the editors. Settings zenMode.* decide about the rest.
layout_set_zen_mode :: proc(w: ^Workbench, on: bool, restore := false) {
	l := w.layout
	if (l.zen != nil) == on do return
	if on {
		z := Zen_State{hidden = l.hidden}
		l.zen = z // from now on layout_set_visible leaves the settings alone
		if sh_bool(w, "zenMode.fullScreen", true) && !l.fullscreen && !restore {
			z.went_fullscreen = true
			gfx.window_set_fullscreen(w.window, true)
		}
		for part in ([?]Part{.Side_Bar, .Panel, .Auxiliary_Bar}) do layout_set_visible(w, part, false)
		if sh_bool(w, "zenMode.hideActivityBar", true) do layout_set_visible(w, .Activity_Bar, false)
		if sh_bool(w, "zenMode.hideStatusBar", true) do layout_set_visible(w, .Status_Bar, false)
		if w.editors.is_centered != nil do z.centered = w.editors.is_centered(w.editors.data)
		if sh_bool(w, "zenMode.centerLayout", true) do layout_set_centered(w, true)
		if w.editors.set_show_tabs != nil do w.editors.set_show_tabs(w.editors.data, sh_string(w, "zenMode.showTabs", "multiple"))
		if sh_bool(w, "zenMode.hideLineNumbers", true) {
			z.line_numbers = true
			setting_update(w, "editor.lineNumbers", "off", .Memory)
		}
		if sh_bool(w, "zenMode.silentNotifications", true) && !notifications_do_not_disturb(w) {
			z.do_not_disturb = true
			notifications_set_do_not_disturb(w, true)
		}
		l.zen = z
		editor_area_focus(w)
	} else {
		z := l.zen.?
		for part in Part do if part != .Title_Bar && part != .Editor do layout_set_visible(w, part, !z.hidden[part])
		if !z.centered do layout_set_centered(w, false)
		if w.editors.set_show_tabs != nil do w.editors.set_show_tabs(w.editors.data, nil)
		if z.line_numbers do setting_update(w, "editor.lineNumbers", nil, .Memory)
		if z.do_not_disturb do notifications_set_do_not_disturb(w, false)
		l.zen = nil
		if z.went_fullscreen && l.fullscreen do gfx.window_set_fullscreen(w.window, false)
	}
	platform.context_key_set(l.keys.zen, on)
	platform.context_key_set(l.keys.visible[.Title_Bar], layout_is_visible(w, .Title_Bar))
	update_classes(l)
	layout_relayout(w)
}

// Writes a setting; failures become notifications.
setting_update :: proc(w: ^Workbench, key: string, value: base.Js_Value, target := platform.Configuration_Target.User) {
	p := platform.configuration_service_update_value(w.services.configuration, key, value, {}, target)
	defer base.promise_release(p)
	Context :: struct {window: int}
	c := sh_new(Context)
	c.window = w.id
	_ = sh_then(p, c, proc(data: rawptr, _: struct{}, err: base.Error) {
		if w := application_get_window((^Context)(data).window); w != nil do sh_report(w, err)
	}, proc(data: rawptr) {free(data, sh_heap())})
}

@(private = "file")
on_configuration :: proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
	l := (^Layout)(data)
	if sh_affects(e, "workbench.statusBar.visible", "workbench.activityBar.location") && l.zen == nil do apply_visibility_settings(l)
	if sh_affects(e, "workbench.sideBar.location") {
		update_position_keys(l)
		if l.ready {
			update_classes(l)
			layout_relayout(l.w)
			views_schedule_bars(l.w)
		}
	}
	if sh_affects(e, "workbench.shadows") && l.ready do update_classes(l)
}

@(private = "file")
apply_visibility_settings :: proc(l: ^Layout) {
	layout_set_visible(l.w, .Status_Bar, sh_bool(l.w, "workbench.statusBar.visible", true))
	layout_set_visible(l.w, .Activity_Bar, sh_string(l.w, "workbench.activityBar.location", "default") != "hidden")
}

@(private = "file")
POSITION_NAMES := [Panel_Position]string{.Bottom = "bottom", .Left = "left", .Right = "right", .Top = "top"}
@(private = "file")
ALIGNMENT_NAMES := [Panel_Alignment]string{.Center = "center", .Left = "left", .Right = "right", .Justify = "justify"}

@(private = "file")
update_position_keys :: proc(l: ^Layout) {
	platform.context_key_set(l.keys.panel_position, POSITION_NAMES[l.panel_position])
	platform.context_key_set(l.keys.panel_alignment, ALIGNMENT_NAMES[l.panel_alignment])
	platform.context_key_set(l.keys.side_position, "right" if layout_side_bar_position(l.w) == .Right else "left")
}

@(private = "file")
update_classes :: proc(l: ^Layout) {
	w, c := l.w, l.w.container
	dom.toggle_class(c, "nosidebar", l.hidden[.Side_Bar])
	dom.toggle_class(c, "nopanel", l.hidden[.Panel])
	dom.toggle_class(c, "noactivitybar", !layout_is_visible(w, .Activity_Bar))
	dom.toggle_class(c, "noauxiliarybar", l.hidden[.Auxiliary_Bar])
	dom.toggle_class(c, "nostatusbar", l.hidden[.Status_Bar])
	dom.toggle_class(c, "nomaineditorarea", !layout_is_visible(w, .Editor))
	dom.toggle_class(c, "fullscreen", l.fullscreen)
	dom.toggle_class(c, "zen-mode", l.zen != nil)
	dom.toggle_class(c, "no-shadows", !sh_bool(w, "workbench.shadows", true))
	right := layout_side_bar_position(w) == .Right
	dom.toggle_class(c, "activitybar-right", right)
	sides := [?]struct {
		part:  Part,
		right: bool,
	}{{.Side_Bar, right}, {.Activity_Bar, right}, {.Auxiliary_Bar, !right}}
	for s in sides do if el := part_element(w, s.part); el != nil {
		dom.toggle_class(el, "left", !s.right)
		dom.toggle_class(el, "right", s.right)
	}
	if el := part_element(w, .Panel); el != nil do for name, position in POSITION_NAMES do dom.toggle_class(el, name, position == l.panel_position)
}

// ---------------------------------------------------------------------------------------------------------------------
// Geometry

// The window has another size, in CSS pixels of its zoom level.
@(private)
layout_resize :: proc(w: ^Workbench, width, height: f64) {
	w.layout.width, w.layout.height = width, height
	layout_relayout(w)
}

layout_relayout :: proc(w: ^Workbench) {
	l := w.layout
	if l == nil || !l.ready || w.closing do return
	compute(l)
	for part in Part {
		el := part_element(w, part)
		if el == nil do continue
		r := card(l, part)
		shows := r.w > 0 && r.h > 0
		sh_show(el, shows)
		if !shows do continue
		dom.style_set_px(el, .Left, r.x)
		dom.style_set_px(el, .Top, r.y)
		dom.style_set_px(el, .Width, r.w)
		dom.style_set_px(el, .Height, r.h)
	}
	border := 0.0 if l.zen != nil else 1.0
	if l.rects[.Title_Bar].h > 0 do title_bar_layout(w, l.rects[.Title_Bar].w)
	if l.rects[.Activity_Bar].w > 0 do activity_bar_layout(w, max(0, l.rects[.Activity_Bar].h - 2 * border))
	for location in View_Container_Location {
		r := card(l, location_part(location))
		if r.w <= 0 || w.views.parts[location] == nil do continue
		composite_part_layout(w.views.parts[location], max(0, r.w - 2 * border), max(0, r.h - 2 * border))
	}
	if r := card(l, .Editor); w.editors.layout != nil && r.w > 2 && r.h > 2 do w.editors.layout(w.editors.data, r.w - 2 * border, r.h - 2 * border)
	for sash, part in l.sashes do if sash != nil {
		update_sash_state(l, part)
		base_ui.sash_layout(sash)
	}
	size := platform.Dimension{l.width, l.height}
	base.fire(&l.service.on_did_layout_main_container, size)
	base.fire(&l.service.on_did_layout_container, platform.Container_Layout_Event{w.container, size})
	base.fire(&l.service.on_did_layout_active_container, size)
	base.fire(&l.on_did_change, struct{}{})
}

// Where the part is drawn: its area without the gap to the next one, which is always on the right or at the bottom.
@(private = "file")
card :: proc(l: ^Layout, part: Part) -> dom.Box {
	r := l.rects[part]
	if part == .Title_Bar || part == .Status_Bar || part == .Activity_Bar || l.zen != nil || r.w <= 0 || r.h <= 0 do return r
	activity := l.rects[.Activity_Bar]
	if activity.w > 0 && part != .Side_Bar && abs(r.x - activity.x - activity.w) < 0.5 {
		r.x += CARD_GAP
		r.w -= CARD_GAP
	}
	// The side bar and the activity bar are one card
	if r.x + r.w < l.width - CARD_GAP - 0.5 && !(part == .Side_Bar && activity.w > 0 && abs(activity.x - r.x - r.w) < 0.5) do r.w -= CARD_GAP
	if r.y + r.h < l.bottom - 0.5 do r.h -= CARD_GAP
	return {r.x, r.y, max(0, r.w), max(0, r.h)}
}

@(private = "file")
compute :: proc(l: ^Layout) {
	w := l.w
	l.rects = {}
	top, bottom: f64
	if layout_is_visible(w, .Title_Bar) {
		top = title_bar_height(w)
		l.rects[.Title_Bar] = {0, 0, l.width, top}
	}
	if layout_is_visible(w, .Status_Bar) {
		bottom = STATUS_BAR_HEIGHT
		l.rects[.Status_Bar] = {0, l.height - bottom, l.width, bottom}
	}
	gap := 0.0 if l.zen != nil else CARD_GAP
	area := dom.Box{gap, top, max(0, l.width - 2 * gap), max(0, l.height - top - bottom - gap)}
	if top == 0 do area.y, area.h = gap, max(0, area.h - gap)
	l.bottom = area.y + area.h
	right := layout_side_bar_position(w) == .Right

	// The activity bar has the full height
	if layout_is_visible(w, .Activity_Bar) {
		x := area.x + area.w - ACTIVITY_BAR_WIDTH if right else area.x
		l.rects[.Activity_Bar] = {x, area.y, ACTIVITY_BAR_WIDTH, area.h}
		area.w = max(0, area.w - ACTIVITY_BAR_WIDTH)
		if !right do area.x += ACTIVITY_BAR_WIDTH
	}

	minimum_w, minimum_h := EDITOR_MINIMUM, 70.0 // with a border and the gap
	if w.editors.minimum_size != nil {
		mw, mh := w.editors.minimum_size(w.editors.data)
		minimum_w, minimum_h = max(mw, 100) + gap + 2, max(mh, 70) + gap + 2
	}
	side := l.side_width if layout_is_visible(w, .Side_Bar) else 0
	aux := l.auxiliary_width if layout_is_visible(w, .Auxiliary_Bar) else 0
	panel_shows := layout_is_visible(w, .Panel)
	vertical := l.panel_position == .Left || l.panel_position == .Right // the panel is a column
	column := 0.0
	if panel_shows && vertical {
		if l.panel_width <= 0 do l.panel_width = max(PANEL_MINIMUM_WIDTH, area.w / 3)
		column = max(l.panel_width, PANEL_MINIMUM_WIDTH)
	}
	if side > 0 do side = max(side, SIDE_MINIMUM)
	if aux > 0 do aux = max(aux, SIDE_MINIMUM)
	// What does not fit goes away from the panel, then the secondary and the primary side bar
	shrink :: proc(size: ^f64, minimum: f64, excess: ^f64) {
		if size^ <= 0 || excess^ <= 0 do return
		take := min(excess^, max(0, size^ - minimum))
		size^ -= take
		excess^ -= take
	}
	excess := side + aux + column + minimum_w - area.w
	shrink(&column, PANEL_MINIMUM_WIDTH, &excess)
	shrink(&aux, SIDE_MINIMUM, &excess)
	shrink(&side, SIDE_MINIMUM, &excess)

	left_w, right_w := aux if right else side, side if right else aux
	center := dom.Box{area.x + left_w, area.y, max(0, area.w - left_w - right_w), area.h}
	left_h, right_h := area.h, area.h
	left_y, right_y := area.y, area.y
	if panel_shows {
		maximized := l.panel_maximized
		if vertical {
			if maximized do l.rects[.Panel] = center
			else if l.panel_position == .Left {
				l.rects[.Panel] = {center.x, center.y, column, center.h}
				center.x += column
				center.w = max(0, center.w - column)
			} else {
				center.w = max(0, center.w - column)
				l.rects[.Panel] = {center.x + center.w, center.y, column, center.h}
			}
		} else {
			if l.panel_height <= 0 do l.panel_height = max(PANEL_MINIMUM_HEIGHT, area.h / 3)
			height := clamp(l.panel_height, PANEL_MINIMUM_HEIGHT, max(PANEL_MINIMUM_HEIGHT, area.h - minimum_h))
			if maximized do height = area.h
			at_top := l.panel_position == .Top
			x, width := center.x, center.w
			alignment := l.panel_alignment
			// A maximized panel would push the side bars away
			if !maximized && (alignment == .Left || alignment == .Justify) {
				x -= left_w
				width += left_w
				left_h -= height
				if at_top do left_y += height
			}
			if !maximized && (alignment == .Right || alignment == .Justify) {
				width += right_w
				right_h -= height
				if at_top do right_y += height
			}
			l.rects[.Panel] = {x, area.y if at_top else area.y + area.h - height, width, height}
			center.h = max(0, center.h - height)
			if at_top do center.y += height
		}
	}
	if layout_is_visible(w, .Editor) do l.rects[.Editor] = center
	left_part, right_part := Part.Side_Bar, Part.Auxiliary_Bar
	if right do left_part, right_part = right_part, left_part
	if left_w > 0 do l.rects[left_part] = {area.x, left_y, left_w, left_h}
	if right_w > 0 do l.rects[right_part] = {area.x + area.w - right_w, right_y, right_w, right_h}
}

// ---------------------------------------------------------------------------------------------------------------------
// Sashes. One stays at the edge of the window for a hidden part, to drag it out again.

@(private = "file")
Sash_Data :: struct {
	layout: ^Layout,
	part:   Resizable_Part,
	hidden_at_start: bool,
}

@(private = "file")
part_of :: proc(part: Resizable_Part) -> Part {
	return .Side_Bar if part == .Side_Bar else .Panel if part == .Panel else .Auxiliary_Bar
}

// Whether the part grows when the sash moves right or down.
@(private = "file")
grows_forward :: proc(l: ^Layout, part: Resizable_Part) -> bool {
	switch part {
	case .Side_Bar: return layout_side_bar_position(l.w) == .Left
	case .Auxiliary_Bar: return layout_side_bar_position(l.w) == .Right
	case .Panel: return l.panel_position == .Left || l.panel_position == .Top
	}
	return true
}

@(private = "file")
is_column :: proc(l: ^Layout, part: Resizable_Part) -> bool {
	return part != .Panel || l.panel_position == .Left || l.panel_position == .Right
}

@(private = "file")
size_of_part :: proc(l: ^Layout, part: Resizable_Part) -> ^f64 {
	switch part {
	case .Side_Bar: return &l.side_width
	case .Auxiliary_Bar: return &l.auxiliary_width
	case .Panel: return &l.panel_width if is_column(l, part) else &l.panel_height
	}
	return nil
}

@(private = "file")
remake_panel_sash :: proc(l: ^Layout) {
	base_ui.sash_destroy(l.sashes[.Panel])
	make_sash(l, .Panel)
}

@(private = "file")
make_sash :: proc(l: ^Layout, part: Resizable_Part) {
	d := sh_new(Sash_Data)
	d.layout, d.part = l, part
	base.store_add(&l.store, base.to_disposable(d, proc(data: rawptr) {free(data, sh_heap())}))
	sash := base_ui.sash_create(l.w.container, {
		data = d,
		get_position = proc(data: rawptr, _: ^base_ui.Sash) -> f64 {
			d := (^Sash_Data)(data)
			return sash_position(d.layout, d.part)
		},
		get_start = proc(data: rawptr, _: ^base_ui.Sash) -> f64 {
			d := (^Sash_Data)(data)
			r := sash_span(d.layout, d.part)
			return r.y if is_column(d.layout, d.part) else r.x
		},
		get_length = proc(data: rawptr, _: ^base_ui.Sash) -> f64 {
			d := (^Sash_Data)(data)
			r := sash_span(d.layout, d.part)
			return r.h if is_column(d.layout, d.part) else r.w
		},
	}, {orientation = .Vertical if is_column(l, part) else .Horizontal})
	l.sashes[part] = sash
	base.store_add(&sash.disposables, base.subscribe(&sash.on_did_start, d, proc(data: rawptr, _: base_ui.Sash_Event) {
		d := (^Sash_Data)(data)
		l := d.layout
		d.hidden_at_start = !layout_is_visible(l.w, part_of(d.part))
		r := l.rects[part_of(d.part)]
		l.drag_start = 0 if d.hidden_at_start else r.w if is_column(l, d.part) else r.h
	}))
	base.store_add(&sash.disposables, base.subscribe(&sash.on_did_change, d, on_drag))
	base.store_add(&sash.disposables, base.subscribe(&sash.on_did_reset, d, proc(data: rawptr, _: struct{}) {
		d := (^Sash_Data)(data)
		l := d.layout
		size_of_part(l, d.part)^ = SIDE_DEFAULT if d.part != .Panel else 0
		layout_relayout(l.w)
	}))
	base.store_add(&sash.disposables, base.subscribe(&sash.on_did_end, d, proc(data: rawptr, _: struct{}) {layout_save((^Sash_Data)(data).layout)}))
}

@(private = "file")
on_drag :: proc(data: rawptr, e: base_ui.Sash_Event) {
	d := (^Sash_Data)(data)
	l, part := d.layout, part_of(d.part)
	delta := e.current_x - e.start_x if is_column(l, d.part) else e.current_y - e.start_y
	if !grows_forward(l, d.part) do delta = -delta
	wanted := l.drag_start + delta
	minimum := SIDE_MINIMUM if d.part != .Panel else PANEL_MINIMUM_WIDTH if is_column(l, d.part) else PANEL_MINIMUM_HEIGHT
	if wanted < minimum / 2 {
		layout_set_visible(l.w, part, false)
		return
	}
	if d.part == .Panel && l.panel_maximized do layout_set_panel_maximized(l.w, false)
	size_of_part(l, d.part)^ = max(minimum, wanted)
	if !layout_is_visible(l.w, part) do layout_set_visible(l.w, part, true)
	else do layout_relayout(l.w)
	// Do not remember more than fits
	r := l.rects[part]
	size_of_part(l, d.part)^ = max(minimum, r.w if is_column(l, d.part) else r.h)
}

@(private = "file")
sash_position :: proc(l: ^Layout, part: Resizable_Part) -> f64 {
	r := l.rects[part_of(part)]
	span := sash_span(l, part)
	if is_column(l, part) {
		if r.w <= 0 do return span.x if grows_forward(l, part) else span.x + span.w
		return (r.x + r.w if grows_forward(l, part) else r.x) - CARD_GAP / 2
	}
	if r.h <= 0 do return span.y if grows_forward(l, part) else span.y + span.h
	return (r.y + r.h if grows_forward(l, part) else r.y) - CARD_GAP / 2
}

// The part itself, or the area beside its edge while it is hidden.
@(private = "file")
sash_span :: proc(l: ^Layout, part: Resizable_Part) -> dom.Box {
	r := l.rects[part_of(part)]
	if r.w > 0 && r.h > 0 do return r
	center := l.rects[.Editor]
	if center.w <= 0 do center = l.rects[.Panel]
	if part != .Panel {
		// up to the neighbour that is there
		neighbour := Part.Editor
		c := l.rects[neighbour]
		if c.w <= 0 do c = l.rects[.Panel]
		return c
	}
	return center
}

@(private = "file")
update_sash_state :: proc(l: ^Layout, part: Resizable_Part) {
	state := base_ui.Sash_State.Enabled
	if !layout_is_visible(l.w, part_of(part)) do state = .At_Minimum if grows_forward(l, part) else .At_Maximum
	if l.zen != nil || part == .Panel && layout_is_panel_maximized(l.w) do state = .Disabled
	if l.sashes[part].state != state do base_ui.sash_set_state(l.sashes[part], state)
}

// ---------------------------------------------------------------------------------------------------------------------
// Persistence: what shows belongs to the folder; the sizes are also the start for folders that are new.

@(private = "file")
restore_state :: proc(l: ^Layout) {
	storage := l.w.services.storage
	read_sizes :: proc(l: ^Layout, o: ^base.Js_Object) {
		l.side_width = max(SIDE_MINIMUM, sh_json_number(o, "sideBarWidth", l.side_width))
		l.auxiliary_width = max(SIDE_MINIMUM, sh_json_number(o, "auxiliaryBarWidth", l.auxiliary_width))
		l.panel_height = sh_json_number(o, "panelHeight", l.panel_height)
		l.panel_width = sh_json_number(o, "panelWidth", l.panel_width)
		name := sh_text(base.js_object_get(o, "panelPosition"))
		for n, p in POSITION_NAMES do if n == name do l.panel_position = p
		name = sh_text(base.js_object_get(o, "panelAlignment"))
		for n, a in ALIGNMENT_NAMES do if n == name do l.panel_alignment = a
	}
	if o, ok := platform.storage_service_get_object(storage, SIZES_KEY, .Profile, context.temp_allocator).(^base.Js_Object); ok do read_sizes(l, o)
	else {
		// The first start: the setting decides
		name := sh_string(l.w, "workbench.panel.defaultLocation", "bottom")
		for n, p in POSITION_NAMES do if n == name do l.panel_position = p
	}
	// An empty window has nothing to show in the side bar, except on the first start
	empty := len(l.w.workspace.folders) == 0
	l.hidden[.Side_Bar] = empty
	if o, ok := platform.storage_service_get_object(storage, STATE_KEY, .Workspace, context.temp_allocator).(^base.Js_Object); ok {
		read_sizes(l, o)
		l.hidden[.Side_Bar] = sh_json_bool(o, "sideBarHidden", empty)
		l.hidden[.Panel] = sh_json_bool(o, "panelHidden", true)
		l.hidden[.Auxiliary_Bar] = sh_json_bool(o, "auxiliaryBarHidden", true)
		l.panel_maximized = sh_json_bool(o, "panelMaximized")
	}
	l.hidden[.Status_Bar] = !sh_bool(l.w, "workbench.statusBar.visible", true)
	l.hidden[.Activity_Bar] = sh_string(l.w, "workbench.activityBar.location", "default") == "hidden"
	for part in Part do platform.context_key_set(l.keys.visible[part], layout_is_visible(l.w, part))
	platform.context_key_set(l.keys.panel_maximized, layout_is_panel_maximized(l.w))
	update_position_keys(l)
}

// After the first frame: zen mode and centered editors of the last session.
@(private)
layout_restore_modes :: proc(w: ^Workbench) {
	o, ok := platform.storage_service_get_object(w.services.storage, STATE_KEY, .Workspace, context.temp_allocator).(^base.Js_Object)
	if !ok do return
	if sh_json_bool(o, "centered") do layout_set_centered(w, true)
	if sh_json_bool(o, "zenMode") && sh_bool(w, "zenMode.restore", true) do layout_set_zen_mode(w, true, true)
}

@(private)
layout_save :: proc(l: ^Layout) {
	if !l.ready do return
	a := context.temp_allocator
	sizes := base.js_object_create(a)
	state := base.js_object_create(a)
	for o in ([?]^base.Js_Object{sizes, state}) {
		base.js_object_set(o, "sideBarWidth", l.side_width)
		base.js_object_set(o, "auxiliaryBarWidth", l.auxiliary_width)
		base.js_object_set(o, "panelHeight", l.panel_height)
		base.js_object_set(o, "panelWidth", l.panel_width)
		base.js_object_set(o, "panelPosition", POSITION_NAMES[l.panel_position])
		base.js_object_set(o, "panelAlignment", ALIGNMENT_NAMES[l.panel_alignment])
	}
	hidden := l.hidden
	centered := l.w.editors.is_centered != nil && l.w.editors.is_centered(l.w.editors.data)
	if z, zen := l.zen.?; zen do hidden, centered = z.hidden, z.centered
	base.js_object_set(state, "sideBarHidden", hidden[.Side_Bar])
	base.js_object_set(state, "panelHidden", hidden[.Panel])
	base.js_object_set(state, "auxiliaryBarHidden", hidden[.Auxiliary_Bar])
	base.js_object_set(state, "panelMaximized", l.panel_maximized)
	base.js_object_set(state, "zenMode", l.zen != nil)
	base.js_object_set(state, "centered", centered)
	platform.storage_service_store(l.w.services.storage, SIZES_KEY, sizes, .Profile, .Machine)
	platform.storage_service_store(l.w.services.storage, STATE_KEY, state, .Workspace, .Machine)
}
