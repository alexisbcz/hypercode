// Ported from vscode/src/vs/editor/contrib/hover/browser/markerHoverParticipant.ts (MIT)
//
// The problems at a position, with their quick fixes. All texts come from language servers and are shown as plain text.
package editor_contrib

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

@(private)
Marker_Hover :: struct {
	using part: Hover_Part,
	marker:     platform.Marker, // owned
}

@(private = "file")
Marker_Hover_Participant :: struct {
	using participant:   Editor_Hover_Participant,
	editor:              ^eb.Code_Editor,
	// Of the problem that was shown last
	recent_key:          string, // owned; "" = none
	recent_has_actions:  bool,
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ^Editor_Hover_Participant {
	p := p2_new(Marker_Hover_Participant)
	p.editor = editor
	p.hover_ordinal = 1
	p.compute_sync = compute_sync
	p.render_hover_parts = render_hover_parts
	p.get_accessible_content = get_accessible_content
	p.dispose = proc(participant: ^Editor_Hover_Participant) {
		self := cast(^Marker_Hover_Participant)participant
		p2_delete(self.recent_key)
		self.recent_key = ""
		p2_free_later(self)
	}
	return p
}

@(private = "file")
get_severity_label :: proc(severity: platform.Marker_Severity) -> string {
	return "Hint" if severity == .Hint else platform.marker_severity_to_string(severity)
}

@(private = "file")
compute_sync :: proc(participant: ^Editor_Hover_Participant, anchor: Hover_Anchor, line_decorations: []ec.Model_Decoration, _: Hover_Start_Source, result: ^[dynamic]^Hover_Part) {
	p := cast(^Marker_Hover_Participant)participant
	model := eb.code_editor_get_model(p.editor)
	service := platform.services_get(p.editor.services, ec.Marker_Decorations_Service)
	if model == nil || service == nil || anchor.type != .Range && !anchor.supports_marker_hover || !ec.text_model_is_valid_range(model, anchor.range) do return
	line_number := anchor.range.start_line_number
	max_column := ec.text_model_get_line_max_column(model, line_number)
	for d in line_decorations {
		marker := ec.marker_decorations_service_get_marker(service, model.uri, d)
		if marker == nil do continue
		start_column := d.range.start_column if d.range.start_line_number == line_number else 1
		end_column := d.range.end_column if d.range.end_line_number == line_number else max_column
		h := p2_new(Marker_Hover)
		hover_part_init(h, p, {line_number, start_column, line_number, end_column})
		h.marker = p2_marker_clone(marker^)
		h.destroy = proc(part: ^Hover_Part) {
			self := cast(^Marker_Hover)part
			p2_marker_delete(self.marker)
			free(self, p2_heap())
		}
		append(result, h)
	}
}

@(private = "file")
get_accessible_content :: proc(_: ^Editor_Hover_Participant, part: ^Hover_Part, allocator := context.allocator) -> string {
	marker := &(^Marker_Hover)(part).marker
	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, "%s: %s", get_severity_label(marker.severity), marker.message)
	for related in marker.related_information {
		fmt.sbprintf(&b, "\n%s(%d, %d): %s", base.resources_basename(related.resource), related.start_line_number, related.start_column, related.message)
	}
	return strings.to_string(b)
}

@(private = "file")
render_hover_parts :: proc(participant: ^Editor_Hover_Participant, ctx: ^Editor_Hover_Render_Context, hover_parts: []^Hover_Part) -> Rendered_Hover_Parts {
	p := cast(^Marker_Hover_Participant)participant
	result := rendered_hover_parts_make()
	if len(hover_parts) == 0 do return result
	sorted := slice.clone(hover_parts, context.temp_allocator)
	slice.stable_sort_by(sorted, proc(a, b: ^Hover_Part) -> bool {
		return platform.marker_severity_compare((^Marker_Hover)(a).marker.severity, (^Marker_Hover)(b).marker.severity) < 0
	})
	for part in sorted {
		links := p2_new(Links)
		links.items.allocator = p2_heap()
		element := render_marker_hover(p, links, ctx.fragment, cast(^Marker_Hover)part)
		append(&result.parts, Rendered_Hover_Part{hover_part = part, hover_element = element, data = links, dispose = links_dispose})
	}
	bar := render_status_bar(p, ctx, cast(^Marker_Hover)sorted[0])
	result.data = bar
	result.dispose = status_bar_dispose
	return result
}

@(private = "file")
Link :: struct {
	participant: ^Marker_Hover_Participant,
	hover:       ^Marker_Hover, // retained
	related:     int, // -1: the documentation of the code
}

// What the rendered problem owns
@(private = "file")
Links :: struct {
	items: [dynamic]^Link,
	store: base.Disposable_Store,
}

@(private = "file")
links_dispose :: proc(data: rawptr) {
	links := cast(^Links)data
	base.store_destroy(&links.store)
	for link in links.items {
		hover_part_release(link.hover)
		p2_free_later(link)
	}
	delete(links.items)
	p2_free_later(links)
}

@(private = "file")
add_link_listener :: proc(p: ^Marker_Hover_Participant, links: ^Links, element: ^dom.Element, h: ^Marker_Hover, related: int) {
	link := p2_new(Link)
	link^ = {p, h, related}
	hover_part_retain(h)
	append(&links.items, link)
	p2_dom_listen(&links.store, element, .Click, link, proc(data: rawptr, e: ^dom.Event) {
		self := cast(^Link)data
		dom.stop_propagation(e)
		dom.prevent_default(e)
		services, marker := self.participant.editor.services, &self.hover.marker
		if self.related == -1 {
			if target, ok := marker.code.target.?; ok do p2_open(services, target)
			return
		}
		info := marker.related_information[self.related]
		at := ec.Range{info.start_line_number, info.start_column, info.start_line_number, info.start_column}
		p2_open(services, info.resource, at, true)
	})
}

@(private = "file")
render_marker_hover :: proc(p: ^Marker_Hover_Participant, links: ^Links, fragment: ^dom.Node, h: ^Marker_Hover) -> ^dom.Element {
	marker := &h.marker
	row := ui.append_emmet(fragment, "div.hover-row")
	container := ui.append_emmet(row, "div.marker.hover-contents")
	eb.code_editor_apply_font_info(p.editor, container)
	icon := ui.append_emmet(container, "span.marker-severity", {"role", "img"}, {"aria-label", get_severity_label(marker.severity)})
	for class in strings.fields(ui.severity_icon_class_name(platform.marker_severity_to_severity(marker.severity)), context.temp_allocator) do dom.add_class(icon, class)

	message := ui.append_emmet(container, "div.marker-message")
	text := ui.append_emmet(message, "span")
	dom.style_set(text, .White_Space, "pre-wrap")
	dom.set_text_utf8(text, marker.message)

	code := marker.code.value
	if marker.source != "" || code != "" || marker.code.target != nil {
		details := ui.append_emmet(message, "span")
		dom.style_set(details, .Opacity, "0.6")
		dom.style_set_px(details, .Padding_Left, 6)
		if target, ok := marker.code.target.?; ok {
			// The code has a link
			if marker.source != "" do dom.set_text_utf8(ui.append_emmet(details, "span"), marker.source)
			link := ui.append_emmet(details, "a.code-link", {"href", base.uri_to_string(target, true, context.temp_allocator)})
			add_link_listener(p, links, link, h, -1)
			dom.set_text_utf8(ui.append_emmet(link, "span"), code)
		} else {
			switch {
			case marker.source != "" && code != "": dom.set_text_utf8(details, fmt.tprintf("%s(%s)", marker.source, code))
			case marker.source != "": dom.set_text_utf8(details, marker.source)
			case: dom.set_text_utf8(details, fmt.tprintf("(%s)", code))
			}
		}
	}
	for related, i in marker.related_information {
		information := ui.append_emmet(message, "div")
		dom.style_set_px(information, .Margin_Top, 8)
		link := ui.append_emmet(information, "a")
		dom.set_text_utf8(link, fmt.tprintf("%s(%d, %d): ", base.resources_basename(related.resource), related.start_line_number, related.start_column))
		dom.style_set(link, .Cursor, "pointer")
		add_link_listener(p, links, link, h, i)
		related_message := ui.append_emmet(information, "span")
		dom.set_text_utf8(related_message, related.message)
		eb.code_editor_apply_font_info(p.editor, related_message)
	}
	return row
}

// ---- status bar ----

@(private = "file")
Marker_Status_Bar :: struct {
	participant:  ^Marker_Hover_Participant,
	ctx:          Editor_Hover_Render_Context,
	hover:        ^Marker_Hover, // retained
	menu_groups:  []platform.Menu_Action_Group,
	menu_actions: [dynamic]^base.Action,
	menu_items:   [dynamic]^Menu_Item, // owned
	placeholder:  ^dom.Element,
	timer:        base.Timer,
	request:      ^base.Promise(^Code_Action_Set),
	listener:     base.Disposable,
	actions:      ^Code_Action_Set, // retained
	ai_action:    ^Code_Action_Item,
}

@(private = "file")
Menu_Item :: struct {
	bar:    ^Marker_Status_Bar,
	action: ^base.Action,
}

@(private = "file")
status_bar_dispose :: proc(data: rawptr) {
	b := cast(^Marker_Status_Bar)data
	base.clear_timeout(b.timer)
	base.dispose(&b.listener)
	if b.request != nil {
		base.promise_cancel(b.request)
		base.promise_release(b.request)
		b.request = nil
	}
	code_action_set_release(b.actions)
	b.actions = nil
	platform.menu_action_groups_destroy(b.menu_groups)
	delete(b.menu_actions)
	for item in b.menu_items do p2_free_later(item)
	delete(b.menu_items)
	hover_part_release(b.hover)
	p2_free_later(b)
}

@(private = "file")
render_status_bar :: proc(p: ^Marker_Hover_Participant, ctx: ^Editor_Hover_Render_Context, h: ^Marker_Hover) -> ^Marker_Status_Bar {
	b := p2_new(Marker_Status_Bar)
	b.participant, b.ctx, b.hover = p, ctx^, h
	hover_part_retain(h)
	b.menu_actions.allocator, b.menu_items.allocator = p2_heap(), p2_heap()
	services := p.editor.services

	if h.marker.severity != .Hint && marker_controller_get(p.editor) != nil {
		editor_hover_status_bar_add_action(ctx.status_bar, {label = "View Problem", command_id = NEXT_MARKER_ACTION_ID, data = b, run = proc(data: rawptr, _: ^dom.Element) {
			self := cast(^Marker_Status_Bar)data
			editor := self.participant.editor
			// Hiding ends the hover and everything here
			marker := p2_marker_clone(self.hover.marker)
			self.ctx.hide(self.ctx.data)
			if controller := marker_controller_get(editor); controller != nil do marker_controller_show_at_marker(controller, marker.data)
			p2_marker_delete(marker)
			eb.code_editor_focus(editor)
		}})
	}

	// Actions from the menu
	if services.menus != nil {
		b.menu_groups = platform.menu_service_get_menu_actions(services.menus, platform.MENU_MARKER_HOVER_STATUS_BAR, p.editor.context_key_service)
		for group in b.menu_groups do for action in group.actions do if platform.menu_item_action_of(action) != nil && action.enabled do append(&b.menu_actions, action)
	}

	if eb.code_editor_get_options(p.editor).read_only {
		render_menu_actions(b)
		return b
	}
	b.placeholder = editor_hover_status_bar_append(ctx.status_bar, ui.emmet(ctx.status_bar.hover_element.doc, "div"))
	key := platform.marker_data_make_key(h.marker.data, context.temp_allocator)
	is_recent := p.recent_key == key
	if p.recent_key != "" && !is_recent do p2_assign(&p.recent_key, "")
	// Have some content in here to avoid flickering
	dom.set_text_utf8(b.placeholder, "No quick fixes available" if is_recent && !p.recent_has_actions && len(b.menu_actions) == 0 else "\u00a0")
	if !(is_recent && !p.recent_has_actions) {
		b.timer = base.set_timeout(200, b, proc(data: rawptr) {
			self := cast(^Marker_Status_Bar)data
			self.timer = {}
			dom.set_text_utf8(self.placeholder, "Checking for quick fixes...")
		})
	}

	b.request = base.create_cancelable_promise(^Code_Action_Set, b, proc(data: rawptr, token: base.Cancellation_Token) -> ^base.Promise(^Code_Action_Set) {
		self := cast(^Marker_Status_Bar)data
		editor := self.participant.editor
		selection := ec.selection_from_range(p2_marker_range(self.hover.marker.data), .LTR)
		trigger := Code_Action_Trigger{type = .Invoke, filter = {include = CODE_ACTION_KIND_QUICK_FIX}, trigger_action = .Quick_Fix_Hover}
		return get_code_actions(&p2_features(editor.services).code_action_provider, eb.code_editor_get_model(editor), selection, trigger, token)
	})
	b.listener = base.promise_then(b.request, b, on_code_actions)
	return b
}

@(private = "file")
render_menu_actions :: proc(b: ^Marker_Status_Bar) {
	for action in b.menu_actions {
		item := p2_new(Menu_Item)
		item^ = {b, action}
		append(&b.menu_items, item)
		editor_hover_status_bar_add_action(b.ctx.status_bar, {label = action.label, command_id = action.id, icon_class = action.class, data = item, run = proc(data: rawptr, _: ^dom.Element) {
			self := cast(^Menu_Item)data
			bar := self.bar
			editor := bar.participant.editor
			range := bar.hover.range
			// The action goes away with the hover
			command_id := strings.clone(self.action.id, context.temp_allocator)
			bar.ctx.hide(bar.ctx.data)
			eb.code_editor_set_selection(editor, range)
			platform.command_service_run(editor.services.commands, command_id)
		}})
	}
}

@(private = "file")
on_code_actions :: proc(data: rawptr, actions: ^Code_Action_Set, err: base.Error) {
	b := cast(^Marker_Status_Bar)data
	p := b.participant
	b.listener = {}
	if err != nil {
		if !base.is_cancellation_error(err) do base.on_unexpected_error(err)
		return
	}
	base.clear_timeout(b.timer)
	b.timer = {}
	p2_assign(&p.recent_key, platform.marker_data_make_key(b.hover.marker.data, context.temp_allocator))
	p.recent_has_actions = len(actions.valid_actions) > 0
	if !p.recent_has_actions {
		if len(b.menu_actions) == 0 do dom.set_text_utf8(b.placeholder, "No quick fixes available")
		else do dom.style_set(b.placeholder, .Display, "none")
		render_menu_actions(b)
		return
	}
	dom.style_set(b.placeholder, .Display, "none")
	b.actions = code_action_set_retain(actions)

	editor_hover_status_bar_add_action(b.ctx.status_bar, {label = "Quick Fix...", command_id = QUICK_FIX_COMMAND_ID, data = b, run = proc(data: rawptr, target: ^dom.Element) {
		self := cast(^Marker_Status_Bar)data
		controller := code_action_controller_get(self.participant.editor)
		if controller == nil do return
		r := ui.get_dom_node_page_position(target)
		code_action_controller_show_code_actions(controller, self.actions, {x = r.left, y = r.top, width = r.width, height = r.height})
	}})

	for item in actions.valid_actions do if item.action.is_ai {
		b.ai_action = item
		break
	}
	if b.ai_action != nil {
		command, _ := b.ai_action.action.command.?
		editor_hover_status_bar_add_action(b.ctx.status_bar, {
			label      = b.ai_action.action.title,
			command_id = command.id,
			icon_class = base.theme_icon_as_class_name(base.CODICON_SPARKLE, context.temp_allocator),
			data       = b,
			run        = proc(data: rawptr, _: ^dom.Element) {
				self := cast(^Marker_Status_Bar)data
				if controller := code_action_controller_get(self.participant.editor); controller != nil {
					code_action_controller_apply_code_action(controller, self.ai_action, false, false, .From_Problems_Hover)
				}
			},
		})
	} else {
		// Actions of the menu only without an AI action, to avoid duplicate entries
		render_menu_actions(b)
	}
	// The hover is larger now
	b.ctx.on_contents_changed(b.ctx.data)
}

@(private)
register_marker_hover_participant :: proc() {register_hover_participant(create)}
