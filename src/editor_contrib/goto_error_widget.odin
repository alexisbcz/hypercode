// Ported from vscode/src/vs/editor/contrib/gotoError/browser/gotoErrorWidget.ts (MIT)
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
import "hc:platform"
import pui "hc:platform_ui"

MARKER_NAVIGATION_TITLE_MENU :: platform.Menu_Id("gotoErrorTitleMenu")

EDITOR_MARKER_NAVIGATION_ERROR :: "editorMarkerNavigationError.background"
EDITOR_MARKER_NAVIGATION_ERROR_HEADER :: "editorMarkerNavigationError.headerBackground"
EDITOR_MARKER_NAVIGATION_WARNING :: "editorMarkerNavigationWarning.background"
EDITOR_MARKER_NAVIGATION_WARNING_HEADER :: "editorMarkerNavigationWarning.headerBackground"
EDITOR_MARKER_NAVIGATION_INFO :: "editorMarkerNavigationInfo.background"
EDITOR_MARKER_NAVIGATION_INFO_HEADER :: "editorMarkerNavigationInfo.headerBackground"
EDITOR_MARKER_NAVIGATION_BACKGROUND :: "editorMarkerNavigation.background"

// ---- the message ----

@(private = "file")
Message_Widget :: struct {
	editor:              ^eb.Code_Editor,
	lines:               int,
	longest_line_length: int, // in UTF-16 units
	message_block:       ^dom.Element,
	related_block:       ^dom.Element,
	scrollable:          ^ui.Scrollable_Element,
	dom_node:            ^dom.Element,
	marker:              platform.Marker, // a copy
	has_marker:          bool,
}

@(private = "file")
message_widget_init :: proc(m: ^Message_Widget, parent: ^dom.Element, owner: ^Marker_Navigation_Widget) {
	m.editor = owner.editor
	doc := parent.doc
	m.dom_node = ui.emmet(doc, ".descriptioncontainer")
	m.message_block = ui.append_emmet(m.dom_node, ".message", {"aria-live", "assertive"}, {"role", "alert"})
	m.related_block = ui.append_emmet(m.dom_node, "div")
	p2_dom_listen(&owner.disposables, m.related_block, .Click, owner, proc(data: rawptr, e: ^dom.Event) {
		w := cast(^Marker_Navigation_Widget)data
		dom.prevent_default(e)
		target := dom.closest(e.target, "[data-related]")
		if target == nil do return
		text, _ := dom.get_attribute(target, "data-related")
		index, ok := strconv.parse_int(text)
		if ok && index < len(w.message.marker.related_information) do base.fire(&w.on_did_select_related_information, w.message.marker.related_information[index])
	})
	m.scrollable = ui.scrollable_element_create(m.dom_node, {
		horizontal                = .Auto,
		vertical                  = .Auto,
		use_shadows               = false,
		horizontal_scrollbar_size = 6,
		vertical_scrollbar_size   = 6,
	})
	dom.append_child(parent, ui.scrollable_element_get_dom_node(m.scrollable))
	base.subscribe(&m.scrollable.on_scroll, m, proc(data: rawptr, e: base.Scroll_Event) {
		self := cast(^Message_Widget)data
		dom.style_set_px(self.dom_node, .Left, -e.scroll_left)
		dom.style_set_px(self.dom_node, .Top, -e.scroll_top)
	})
	base.store_add(&owner.disposables, base.to_disposable(m.scrollable, proc(data: rawptr) {ui.scrollable_element_destroy(cast(^ui.Scrollable_Element)data)}))
}

@(private = "file")
message_widget_update :: proc(m: ^Message_Widget, services: ^platform.Services, new_marker: platform.Marker) {
	old, had_marker := m.marker, m.has_marker
	m.marker, m.has_marker = p2_marker_clone(new_marker), true
	if had_marker do p2_marker_delete(old)
	marker := &m.marker
	code := marker.code.value
	target, has_target := marker.code.target.?
	options := eb.code_editor_get_options(m.editor)

	details_length := len(p2_utf16(marker.source)) + len("()") + len(p2_utf16(code))
	text, _ := strings.replace_all(marker.message, "\r\n", "\n", context.temp_allocator)
	text, _ = strings.replace_all(text, "\r", "\n", context.temp_allocator)
	lines := strings.split(text, "\n", context.temp_allocator)
	m.lines = len(lines)
	m.longest_line_length = 0
	for line in lines do m.longest_line_length = max(m.longest_line_length, len(p2_utf16(line)) + details_length)

	dom.clear_children(m.message_block)
	label := get_aria_label(m)
	dom.set_attribute(m.message_block, "aria-label", label)
	ui.aria_status(label)
	eb.code_editor_apply_font_info(m.editor, m.message_block)
	last := m.message_block
	for line in lines {
		last = ui.append_emmet(m.message_block, "div")
		dom.set_text_utf8(last, line)
		if line == "" do dom.style_set_px(last, .Height, f64(options.font_info.line_height))
	}
	if marker.source != "" || code != "" {
		details := ui.append_emmet(last, "span.details")
		if marker.source != "" do dom.set_text_utf8(ui.append_emmet(details, "span.source"), marker.source)
		if code != "" && !has_target {
			dom.set_text_utf8(ui.append_emmet(details, "span.code"), fmt.tprintf("(%s)", code))
		} else if has_target {
			link := ui.append_emmet(details, "a.code-link", {"href", base.uri_to_string(target, allocator = context.temp_allocator)})
			dom.add_listener(link, .Click, m, proc(data: rawptr, e: ^dom.Event) {
				self := cast(^Message_Widget)data
				dom.prevent_default(e)
				dom.stop_propagation(e)
				if uri, ok := self.marker.code.target.?; ok do p2_open(self.editor.services, uri)
			})
			dom.set_text_utf8(ui.append_emmet(link, "span"), code)
		}
	}

	dom.clear_children(m.related_block)
	eb.code_editor_apply_font_info(m.editor, m.related_block)
	if len(marker.related_information) > 0 {
		container := ui.append_emmet(m.related_block, "div")
		dom.style_set_px(container, .Padding_Top, math.floor(f64(options.line_height) * 0.66))
		m.lines += 1
		for related, i in marker.related_information {
			row := ui.append_emmet(container, "div")
			name := platform.label_service_get_uri_basename_label(services.labels, related.resource, context.temp_allocator)
			link := ui.append_emmet(row, "a.filename", {"title", platform.label_service_get_uri_label(services.labels, related.resource, allocator = context.temp_allocator)}, {"data-related", fmt.tprint(i)})
			dom.set_text_utf8(link, fmt.tprintf("%s(%d, %d): ", name, related.start_line_number, related.start_column))
			dom.set_text_utf8(ui.append_emmet(row, "span"), related.message)
			m.lines += 1
		}
	}
	font := options.font_info
	ui.scrollable_element_set_scroll_dimensions(m.scrollable, {
		scroll_width  = math.ceil(f64(font.typical_fullwidth_character_width) * f64(m.longest_line_length) * 0.75),
		scroll_height = f64(font.line_height) * f64(m.lines),
	})
}

@(private = "file")
message_widget_layout :: proc(m: ^Message_Widget, height, width: f64) {
	node := ui.scrollable_element_get_dom_node(m.scrollable)
	dom.style_set_px(node, .Height, height)
	dom.style_set_px(node, .Width, width)
	ui.scrollable_element_set_scroll_dimensions(m.scrollable, {width = width, height = height})
}

@(private = "file")
get_aria_label :: proc(m: ^Message_Widget) -> string {
	marker := &m.marker
	severity := ""
	switch marker.severity {
	case .Error: severity = "Error"
	case .Warning: severity = "Warning"
	case .Info: severity = "Info"
	case .Hint: severity = "Hint"
	}
	label := fmt.tprintf("%s: %s at %d:%d. ", severity, marker.message, marker.start_line_number, marker.start_column)
	model := eb.code_editor_get_model(m.editor)
	if model != nil && marker.start_line_number >= 1 && marker.start_line_number <= ec.text_model_get_line_count(model) {
		label = fmt.tprintf("%s, %s", p2_utf8(ec.text_model_get_line_content(model, marker.start_line_number)), label)
	}
	return label
}

// ---- the widget ----

@(private)
Marker_Navigation_Widget :: struct {
	using peek:                        Peek_View_Widget,
	on_did_select_related_information: base.Emitter(platform.Related_Information), // borrowed during the event
	parent_container:                  ^dom.Element,
	message_container:                 ^dom.Element,
	icon:                              ^dom.Element,
	message:                           Message_Widget,
	severity:                          platform.Marker_Severity,
	background_color:                  Maybe(base.Color),
	height_in_pixel:                   f64,
	menu_groups:                       []platform.Menu_Action_Group,
	menu_actions:                      pui.Primary_And_Secondary_Actions,
}

// End it with zone_widget_dispose.
@(private)
marker_navigation_widget_create :: proc(editor: ^eb.Code_Editor) -> ^Marker_Navigation_Widget {
	w := p2_new(Marker_Navigation_Widget)
	w.severity = .Warning
	w.background_color = base.COLOR_WHITE
	w.methods.dispose = proc(zone: ^Zone_Widget) {
		self := cast(^Marker_Navigation_Widget)zone
		base.emitter_destroy(&self.on_did_select_related_information)
		peek_view_widget_dispose_base(self)
		pui.primary_and_secondary_actions_destroy(&self.menu_actions)
		platform.menu_action_groups_destroy(self.menu_groups)
		self.menu_groups = nil
		if self.message.has_marker do p2_marker_delete(self.message.marker)
		self.message.has_marker = false
	}
	w.methods.apply_styles = proc(zone: ^Zone_Widget) {
		self := cast(^Marker_Navigation_Widget)zone
		if self.parent_container != nil {
			if color, ok := self.background_color.?; ok do dom.style_set(self.parent_container, .Background_Color, base.color_css_format(color, context.temp_allocator))
			else do dom.style_remove(self.parent_container, .Background_Color)
		}
		peek_view_widget_apply_styles_base(self)
	}
	w.methods.on_width = proc(zone: ^Zone_Widget, width: f64) {
		self := cast(^Marker_Navigation_Widget)zone
		message_widget_layout(&self.message, self.height_in_pixel, width)
	}
	w.peek_methods = {
		fill_head = fill_head,
		fill_title_icon = proc(peek: ^Peek_View_Widget, container: ^dom.Element) {(^Marker_Navigation_Widget)(peek).icon = ui.append_emmet(container, "div")},
		fill_body = fill_body,
		do_layout_body = proc(peek: ^Peek_View_Widget, height, width: f64) {
			self := cast(^Marker_Navigation_Widget)peek
			peek_view_widget_do_layout_body_base(self, height, width)
			self.height_in_pixel = height
			message_widget_layout(&self.message, height, width)
			dom.style_set_px(self.message_container, .Height, height)
		},
	}
	peek_view_widget_init(w, editor.services, editor, {zone_options = {show_arrow = true, show_frame = true, is_accessible = true, frame_width = 1}})
	apply_theme(w)
	p2_listen(&w.disposables, &editor.services.theme.on_did_color_theme_change, w, proc(data: rawptr, _: ^platform.Color_Theme) {
		apply_theme(cast(^Marker_Navigation_Widget)data)
	})
	zone_widget_create(w)
	return w
}

@(private = "file")
apply_theme :: proc(w: ^Marker_Navigation_Widget) {
	theme := platform.theme_service_get_color_theme(w.editor.services.theme)
	w.background_color = platform.color_theme_get_color(theme, EDITOR_MARKER_NAVIGATION_BACKGROUND)
	color_id, header_id: string = EDITOR_MARKER_NAVIGATION_ERROR, EDITOR_MARKER_NAVIGATION_ERROR_HEADER
	#partial switch w.severity {
	case .Warning: color_id, header_id = EDITOR_MARKER_NAVIGATION_WARNING, EDITOR_MARKER_NAVIGATION_WARNING_HEADER
	case .Info: color_id, header_id = EDITOR_MARKER_NAVIGATION_INFO, EDITOR_MARKER_NAVIGATION_INFO_HEADER
	}
	color :: proc(theme: ^platform.Color_Theme, id: string) -> Zone_Widget_Color {
		if value, ok := platform.color_theme_get_color(theme, id).?; ok do return value
		return nil
	}
	frame := color(theme, color_id)
	styles := Peek_View_Styles {
		zone_styles             = {frame_color = frame, arrow_color = frame},
		header_background_color = color(theme, header_id),
		primary_heading_color   = color(theme, PEEK_VIEW_TITLE_FOREGROUND),
		secondary_heading_color = color(theme, PEEK_VIEW_TITLE_INFO_FOREGROUND),
	}
	// Themes with a high contrast have none
	if styles.header_background_color == nil do styles.header_background_color = "transparent"
	peek_view_widget_style(w, styles)
}

@(private = "file")
fill_head :: proc(peek: ^Peek_View_Widget, container: ^dom.Element) {
	w := cast(^Marker_Navigation_Widget)peek
	peek_view_widget_fill_head_base(w, container)
	base.subscribe(&w.action_bar.on_will_run, w, proc(data: rawptr, _: base.Run_Event) {eb.code_editor_focus((^Marker_Navigation_Widget)(data).editor)})
	if w.services.menus == nil do return
	w.menu_groups = platform.menu_service_get_menu_actions(w.services.menus, MARKER_NAVIGATION_TITLE_MENU, w.editor.context_key_service)
	w.menu_actions = pui.get_flat_action_bar_actions(w.menu_groups)
	ui.action_bar_push(w.action_bar, w.menu_actions.primary[:], {label = false, icon = true}, 0)
}

@(private = "file")
fill_body :: proc(peek: ^Peek_View_Widget, container: ^dom.Element) {
	w := cast(^Marker_Navigation_Widget)peek
	w.parent_container = container
	dom.add_class(container, "marker-widget")
	p2_set_tab_index(container, "0")
	dom.set_attribute(container, "role", "tooltip")
	w.message_container = ui.append_emmet(container, "div")
	message_widget_init(&w.message, w.message_container, w)
}

@(private = "file")
compute_required_height :: proc(w: ^Marker_Navigation_Widget) -> f64 {return f64(3 + min(17, w.message.lines))}

@(private)
marker_navigation_widget_show_at_marker :: proc(w: ^Marker_Navigation_Widget, at: Marker_Coordinate) {
	// Title and message
	marker := p2_marker_clone(at.marker^)
	defer p2_marker_delete(marker)
	dom.remove_class(w.message_container, "stale")
	message_widget_update(&w.message, w.services, marker)

	// The color of the frame, only applied when it shows
	w.severity = marker.severity
	apply_theme(w)

	range := p2_marker_range(marker.data)
	position := ec.range_get_start_position(range)
	if cursor, ok := eb.code_editor_get_position(w.editor).?; ok && ec.range_contains_position(range, cursor) do position = cursor
	zone_widget_show_position(w, position, compute_required_height(w))
	if w.is_disposed do return

	if model := eb.code_editor_get_model(w.editor); model != nil {
		detail := fmt.tprintf("%d of %d problems" if at.total > 1 else "%d of %d problem", at.index, at.total)
		peek_view_widget_set_title(w, base.resources_basename(model.uri), detail)
	}
	dom.set_class_name(w.icon, strings.concatenate({"codicon ", ui.severity_icon_class_name(platform.marker_severity_to_severity(w.severity))}, context.temp_allocator))
	eb.code_editor_reveal_position_in_center_if_outside_viewport(w.editor, position)
	eb.code_editor_focus(w.editor)
}

@(private)
marker_navigation_widget_update_marker :: proc(w: ^Marker_Navigation_Widget, marker: platform.Marker) {
	dom.remove_class(w.message_container, "stale")
	message_widget_update(&w.message, w.services, marker)
}

@(private)
marker_navigation_widget_show_stale :: proc(w: ^Marker_Navigation_Widget) {
	dom.add_class(w.message_container, "stale")
	zone_widget_relayout(w, compute_required_height(w))
}

@(private)
register_marker_navigation_colors :: proc() {
	transparent :: platform.color_value_transparent
	border :: platform.CONTRAST_BORDER
	error := platform.color_value_one_of(platform.EDITOR_ERROR_FOREGROUND, platform.EDITOR_ERROR_BORDER)
	warning := platform.color_value_one_of(platform.EDITOR_WARNING_FOREGROUND, platform.EDITOR_WARNING_BORDER)
	info := platform.color_value_one_of(platform.EDITOR_INFO_FOREGROUND, platform.EDITOR_INFO_BORDER)
	color :: proc(id: string, dark_and_light, hc_dark, hc_light: platform.Color_Value, description: string) {
		platform.register_color(id, platform.Color_Defaults{.Dark = dark_and_light, .Light = dark_and_light, .High_Contrast_Dark = hc_dark, .High_Contrast_Light = hc_light}, description)
	}
	color(EDITOR_MARKER_NAVIGATION_ERROR, error, border, border, "Editor marker navigation widget error color.")
	color(EDITOR_MARKER_NAVIGATION_ERROR_HEADER, transparent(EDITOR_MARKER_NAVIGATION_ERROR, 0.1), nil, nil, "Editor marker navigation widget error heading background.")
	color(EDITOR_MARKER_NAVIGATION_WARNING, warning, border, border, "Editor marker navigation widget warning color.")
	color(
		EDITOR_MARKER_NAVIGATION_WARNING_HEADER, transparent(EDITOR_MARKER_NAVIGATION_WARNING, 0.1), "#0C141F", transparent(EDITOR_MARKER_NAVIGATION_WARNING, 0.2),
		"Editor marker navigation widget warning heading background.",
	)
	color(EDITOR_MARKER_NAVIGATION_INFO, info, border, border, "Editor marker navigation widget info color.")
	color(EDITOR_MARKER_NAVIGATION_INFO_HEADER, transparent(EDITOR_MARKER_NAVIGATION_INFO, 0.1), nil, nil, "Editor marker navigation widget info heading background.")
	platform.register_color(EDITOR_MARKER_NAVIGATION_BACKGROUND, platform.EDITOR_BACKGROUND, "Editor marker navigation widget background.")
}
