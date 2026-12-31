// Ported from vscode/src/vs/editor/contrib/codeAction/browser/{codeActionController,codeActionMenu}.ts (MIT)
package editor_contrib

import "core:fmt"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"

CODE_ACTION_CONTROLLER_ID :: "editor.contrib.codeActionController"

@(private = "file")
DECORATION_CLASS_NAME :: "quickfix-edit-highlight"

@(private = "file")
highlight_decoration: ^ec.Model_Decoration_Options

Code_Action_Controller :: struct {
	editor:                              ^eb.Code_Editor,
	model:                               Code_Action_Model,
	on_did_change_light_bulb:            base.Emitter(struct{}), // see code_action_controller_get_light_bulb_info

	// The rest is private.
	light_bulb:                          ^Light_Bulb_Widget, // nil before the first actions
	only_light_bulb_with_empty_selection: bool,
	awaited:                             ^Code_Actions_State, // retained
	awaited_listener:                    base.Disposable,
	active:                              ^Code_Action_Set, // retained
	light_bulb_actions:                  ^Code_Action_Set, // retained; nil without a light bulb
	light_bulb_trigger:                  Code_Action_Trigger, // owned
	show_disabled:                       bool,
	menu:                                ^Code_Action_Menu, // while it shows
	store:                               base.Disposable_Store,
}

code_action_controller_get :: proc(editor: ^eb.Code_Editor) -> ^Code_Action_Controller {
	return cast(^Code_Action_Controller)eb.code_editor_get_contribution(editor, CODE_ACTION_CONTROLLER_ID)
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := p2_new(Code_Action_Controller)
	c.editor = editor
	code_action_model_init(&c.model, editor, &p2_features(editor.services).code_action_provider, editor.context_key_service)
	p2_listen(&c.store, &c.model.on_did_change_state, c, proc(data: rawptr, state: ^Code_Actions_State) {on_state(cast(^Code_Action_Controller)data, state)})
	p2_listen(&c.store, &editor.on_did_layout_change, c, proc(data: rawptr, _: ec.Editor_Layout_Info) {
		code_action_controller_hide_code_actions(cast(^Code_Action_Controller)data)
	})
	if editor.services.keybindings != nil {
		// The menu shows keybindings, which belong to the service
		p2_listen(&c.store, &editor.services.keybindings.on_did_update_keybindings, c, proc(data: rawptr, _: struct{}) {
			self := cast(^Code_Action_Controller)data
			if self.menu != nil do code_action_controller_hide_code_actions(self)
			if self.light_bulb_actions != nil do base.fire(&self.on_did_change_light_bulb, struct{}{})
		})
	}
	return {data = c, dispose = proc(data: rawptr) {
		self := cast(^Code_Action_Controller)data
		menu := self.menu
		self.menu = nil
		if menu != nil {
			menu.controller = nil
			if service := platform.services_get(self.editor.services, pui.Action_Widget_Service); service != nil do pui.action_widget_service_hide(service)
		}
		base.store_destroy(&self.store)
		stop_awaiting(self)
		code_action_model_destroy(&self.model)
		set_active(self, nil)
		code_action_set_release(self.light_bulb_actions)
		if self.light_bulb_actions != nil do code_action_trigger_destroy(self.light_bulb_trigger)
		base.emitter_destroy(&self.on_did_change_light_bulb)
		p2_free_later(self)
	}}
}

@(private = "file")
set_active :: proc(c: ^Code_Action_Controller, actions: ^Code_Action_Set) {
	old := c.active
	c.active = code_action_set_retain(actions)
	code_action_set_release(old)
}

@(private = "file")
stop_awaiting :: proc(c: ^Code_Action_Controller) {
	base.dispose(&c.awaited_listener)
	code_actions_state_release(c.awaited)
	c.awaited = nil
}

// ---- for other features ----

code_action_controller_set_only_light_bulb_with_empty_selection :: proc(c: ^Code_Action_Controller, value: bool) {
	c.only_light_bulb_with_empty_selection = value
	if c.light_bulb != nil do c.light_bulb.only_with_empty_selection = value
}

// For those who show the light bulb in their own way: asks for actions even when the light bulb is off. Pass false when it is over.
code_action_controller_observe_light_bulb :: proc(c: ^Code_Action_Controller, observe: bool) {
	code_action_model_set_ignore_lightbulb_off(&c.model, observe)
}

// The title is allocated, the rest borrowed until the next on_did_change_light_bulb.
code_action_controller_get_light_bulb_info :: proc(c: ^Code_Action_Controller, allocator := context.allocator) -> Maybe(Light_Bulb_Info) {
	if c.light_bulb_actions == nil do return nil
	services := c.editor.services
	return compute_light_bulb_info(
		c.light_bulb_actions, &c.light_bulb_trigger, p2_keybinding_label(services, AUTO_FIX_COMMAND_ID), p2_keybinding_label(services, QUICK_FIX_COMMAND_ID),
		allocator = allocator,
	)
}

code_action_controller_show_code_actions :: proc(c: ^Code_Action_Controller, actions: ^Code_Action_Set, at: base.Anchor) {
	show_list(c, actions, at, {})
}

code_action_controller_hide_code_actions :: proc(c: ^Code_Action_Controller) {
	if service := platform.services_get(c.editor.services, pui.Action_Widget_Service); service != nil do pui.action_widget_service_hide(service)
}

code_action_controller_hide_light_bulb :: proc(c: ^Code_Action_Controller) {
	if c.light_bulb == nil do return
	light_bulb_widget_hide(c.light_bulb)
	light_bulb_widget_gutter_hide(c.light_bulb)
}

// `filter` is copied.
code_action_controller_manual_trigger_at_current_position :: proc(
	c: ^Code_Action_Controller, not_available_message: string, trigger_action: Code_Action_Trigger_Source, filter := Code_Action_Filter{}, auto_apply := Code_Action_Auto_Apply.Unspecified,
) {
	if !eb.code_editor_has_model(c.editor) do return
	if messages := message_controller_get(c.editor); messages != nil do message_controller_close_message(messages)
	code_action_model_trigger(&c.model, {
		type            = .Invoke,
		trigger_action  = trigger_action,
		filter          = filter,
		auto_apply      = auto_apply,
		trigger_context = Code_Action_Trigger_Context{not_available_message, p2_position(c.editor)},
	})
}

@(private = "file")
Applying :: struct {
	services:  ^platform.Services,
	editor:    ^eb.Code_Editor,
	retrigger: bool,
	progress:  platform.Progress_Runner,
}

code_action_controller_apply_code_action :: proc(c: ^Code_Action_Controller, item: ^Code_Action_Item, retrigger, preview: bool, reason: Apply_Code_Action_Reason) {
	services := c.editor.services
	a := p2_new(Applying)
	a^ = {services = services, editor = c.editor, retrigger = retrigger}
	if services.editor_progress != nil && services.editor_progress.show != nil {
		a.progress = services.editor_progress.show(services.editor_progress.data, nil, 500)
	}
	applying := apply_code_action(services, item, reason, preview, c.editor)
	done :: proc(applying: ^Applying) {
		if applying.retrigger && p2_editor_is_alive(applying.services, applying.editor) {
			if controller := code_action_controller_get(applying.editor); controller != nil {
				code_action_model_trigger(&controller.model, {type = .Auto, trigger_action = .Quick_Fix})
			}
		}
		if applying.progress.done != nil do applying.progress.done(applying.progress.data, applying.progress.id)
		p2_free_later(applying)
	}
	base.promise_then(applying, a, proc(data: rawptr, _: struct{}, err: base.Error) {
		if err != nil && !base.is_cancellation_error(err) do base.on_unexpected_error(err)
		done(cast(^Applying)data)
	}, proc(data: rawptr) {done(cast(^Applying)data)})
	base.promise_release(applying)
}

// ---- results ----

@(private = "file")
on_state :: proc(c: ^Code_Action_Controller, state: ^Code_Actions_State) {
	stop_awaiting(c)
	if state == nil {
		code_action_controller_hide_light_bulb(c)
		set_light_bulb(c, nil, {})
		return
	}
	c.awaited = code_actions_state_retain(state)
	c.awaited_listener = base.promise_then(state.actions, c, proc(data: rawptr, actions: ^Code_Action_Set, err: base.Error) {
		self := cast(^Code_Action_Controller)data
		self.awaited_listener = {}
		awaited := self.awaited
		self.awaited = nil
		defer code_actions_state_release(awaited)
		if err != nil {
			if !base.is_cancellation_error(err) do base.on_unexpected_error(err)
			return
		}
		if !code_action_model_take_code_actions(&self.model, actions) do return
		on_actions(self, awaited, actions)
		code_action_set_release(actions)
	})
}

@(private = "file")
set_light_bulb :: proc(c: ^Code_Action_Controller, actions: ^Code_Action_Set, trigger: Code_Action_Trigger) {
	next := actions if actions != nil && len(actions.valid_actions) > 0 else nil
	if next == nil && c.light_bulb_actions == nil do return
	old, old_trigger := c.light_bulb_actions, c.light_bulb_trigger
	c.light_bulb_actions, c.light_bulb_trigger = code_action_set_retain(next), {}
	if next != nil do c.light_bulb_trigger = code_action_trigger_clone(trigger)
	base.fire(&c.on_did_change_light_bulb, struct{}{})
	if old != nil {
		code_action_set_release(old)
		code_action_trigger_destroy(old_trigger)
	}
}

@(private = "file")
on_actions :: proc(c: ^Code_Action_Controller, state: ^Code_Actions_State, actions: ^Code_Action_Set) {
	selection, has_selection := eb.code_editor_get_selection(c.editor).?
	if !has_selection || selection.start_line_number != state.position.line_number do return

	if c.light_bulb == nil {
		c.light_bulb = light_bulb_widget_get(c.editor)
		if c.light_bulb != nil {
			c.light_bulb.only_with_empty_selection = c.only_light_bulb_with_empty_selection
			base.subscribe(&c.light_bulb.on_click, c, on_light_bulb_click)
		}
	}
	trigger := state.trigger
	if c.light_bulb != nil do light_bulb_widget_update(c.light_bulb, actions, trigger, state.position)
	set_light_bulb(c, actions, trigger)

	service := platform.services_get(c.editor.services, pui.Action_Widget_Service)
	if trigger.type != .Invoke {
		// Triggered by itself. A menu that shows is not updated.
		if service == nil || !pui.action_widget_service_is_visible(service) do set_active(c, actions)
		return
	}
	include_disabled_actions := trigger.filter.include != nil
	trigger_context, has_context := trigger.trigger_context.?
	messages := message_controller_get(c.editor)
	if include_disabled_actions { // triggered for specific scope
		if action := get_valid_action_to_apply(trigger, actions); action != nil {
			code_action_controller_hide_light_bulb(c)
			code_action_controller_apply_code_action(c, action, false, false, .From_Code_Actions)
			return
		}
		// Check to see if there is an action that we would have applied were it not invalid
		if has_context {
			if invalid := get_invalid_action_that_would_have_been_applied(trigger, actions); invalid != nil {
				if messages != nil do message_controller_show_message(messages, invalid.action.disabled, trigger_context.position)
				return
			}
		}
	}
	if has_context && (len(actions.all_actions) == 0 || !include_disabled_actions && len(actions.valid_actions) == 0) {
		if messages != nil do message_controller_show_message(messages, trigger_context.not_available_message, trigger_context.position)
		set_active(c, actions)
		return
	}
	set_active(c, actions)
	show_list(c, actions, to_coords(c, state.position), {include_disabled_actions = include_disabled_actions})
}

@(private = "file")
get_invalid_action_that_would_have_been_applied :: proc(trigger: Code_Action_Trigger, actions: ^Code_Action_Set) -> ^Code_Action_Item {
	if trigger.auto_apply == .First && len(actions.valid_actions) == 0 || trigger.auto_apply == .If_Single && len(actions.all_actions) == 1 {
		for item in actions.all_actions do if item.action.disabled != "" do return item
	}
	return nil
}

@(private = "file")
get_valid_action_to_apply :: proc(trigger: Code_Action_Trigger, actions: ^Code_Action_Set) -> ^Code_Action_Item {
	if len(actions.valid_actions) == 0 do return nil
	if trigger.auto_apply == .First || trigger.auto_apply == .If_Single && len(actions.valid_actions) == 1 do return actions.valid_actions[0]
	return nil
}

@(private = "file")
on_light_bulb_click :: proc(data: rawptr, e: Light_Bulb_Click_Event) {
	c := cast(^Code_Action_Controller)data
	if e.actions.all_ai_fixes && len(e.actions.valid_actions) == 1 {
		item := e.actions.valid_actions[0]
		if command, ok := item.action.command.?; ok && command.id == "inlineChat.start" && len(command.arguments) > 0 {
			if options, is_object := command.arguments[0].(^base.Js_Object); is_object && options != nil do base.js_object_set(options, "autoSend", false)
		}
		code_action_controller_apply_code_action(c, item, false, false, .From_AI_Lightbulb)
		return
	}
	show_list(c, e.actions, {x = e.x, y = e.y}, {from_lightbulb = true})
}

// ---- menu ----

@(private = "file")
Show_Options :: struct {
	include_disabled_actions, from_lightbulb: bool,
}

@(private)
Code_Action_Menu :: struct {
	refs:        int, // of the items and the delegate
	controller:  ^Code_Action_Controller, // nil when it is gone
	editor:      ^eb.Code_Editor,
	actions:     ^Code_Action_Set, // retained
	at:          base.Anchor,
	options:     Show_Options,
	decorations: eb.Editor_Decorations_Collection,
	items:       []pui.Action_List_Item, // owned
	bar_actions: [dynamic]^base.Action, // owned
}

@(private = "file")
Action_Group :: struct {
	kind:  base.Hierarchical_Kind,
	group: pui.Action_List_Group,
}

@(private = "file")
menu_release :: proc(m: ^Code_Action_Menu) {
	m.refs -= 1
	if m.refs > 0 do return
	if m.controller != nil && m.controller.menu == m do m.controller.menu = nil
	if m.controller != nil do eb.code_editor_decorations_collection_destroy(&m.decorations)
	code_action_set_release(m.actions)
	delete(m.items, p2_heap())
	for action in m.bar_actions do base.action_destroy(action)
	delete(m.bar_actions)
	p2_free_later(m)
}

@(private = "file")
create_menu_items :: proc(m: ^Code_Action_Menu, actions: []^Code_Action_Item) -> []^pui.Action_List_Item {
	WRENCH := base.CODICON_WRENCH
	groups := [?]Action_Group {
		{CODE_ACTION_KIND_QUICK_FIX, {title = "Quick Fix"}},
		{CODE_ACTION_KIND_REFACTOR_EXTRACT, {title = "Extract", icon = WRENCH}},
		{CODE_ACTION_KIND_REFACTOR_INLINE, {title = "Inline", icon = WRENCH}},
		{CODE_ACTION_KIND_REFACTOR_REWRITE, {title = "Rewrite", icon = WRENCH}},
		{CODE_ACTION_KIND_REFACTOR_MOVE, {title = "Move", icon = WRENCH}},
		{CODE_ACTION_KIND_SURROUND_WITH, {title = "Surround With", icon = base.CODICON_SURROUND_WITH}},
		{CODE_ACTION_KIND_SOURCE, {title = "Source Action", icon = base.CODICON_SYMBOL_FILE}},
		{base.HIERARCHICAL_KIND_EMPTY, {title = "More Actions..."}},
	}
	services := m.editor.services
	model := eb.code_editor_get_model(m.editor)
	show_headers := services.configuration == nil || model == nil ||
		platform.configuration_service_get_bool(services.configuration, "editor.codeActionWidget.showHeaders", true, {resource = model.uri})

	items := make([dynamic]pui.Action_List_Item, 0, len(actions) + len(groups), p2_heap())
	if !show_headers {
		for item in actions do append(&items, pui.Action_List_Item{
			kind        = .Action,
			item        = item,
			group       = groups[len(groups) - 1].group,
			disabled    = item.action.disabled != "",
			label       = item.action.disabled if item.action.disabled != "" else item.action.title,
			can_preview = item.action.edit != nil && len(item.action.edit.edits) > 0,
		})
	} else {
		group_of :: proc(groups: []Action_Group, item: ^Code_Action_Item) -> int {
			kind := base.Hierarchical_Kind{item.action.kind} if item.action.kind != "" else base.HIERARCHICAL_KIND_NONE
			for group, i in groups do if base.hierarchical_kind_contains(group.kind, kind) do return i
			return len(groups) - 1
		}
		for entry, i in groups {
			has_header := false
			for item in actions {
				if group_of(groups[:], item) != i do continue
				if !has_header do append(&items, pui.Action_List_Item{kind = .Header, group = entry.group})
				has_header = true
				group := entry.group
				if item.action.is_ai do group.icon = base.CODICON_SPARKLE
				append(&items, pui.Action_List_Item{
					kind       = .Action,
					item       = item,
					group      = group,
					label      = item.action.title,
					disabled   = item.action.disabled != "",
					keybinding = code_action_resolve_keybinding(services.keybindings, &item.action),
				})
			}
		}
	}
	m.items = items[:]
	result := make([]^pui.Action_List_Item, len(m.items), context.temp_allocator)
	for &item, i in m.items do result[i] = &item
	return result
}

@(private = "file")
show_list :: proc(c: ^Code_Action_Controller, actions: ^Code_Action_Set, at: base.Anchor, options: Show_Options) {
	service := platform.services_get(c.editor.services, pui.Action_Widget_Service)
	editor_node := eb.code_editor_get_dom_node(c.editor)
	if service == nil || editor_node == nil do return
	to_show := actions.all_actions if options.include_disabled_actions && (c.show_disabled || len(actions.valid_actions) == 0) else actions.valid_actions
	if len(to_show) == 0 do return

	m := p2_new(Code_Action_Menu)
	m.refs = 2
	m.controller, m.editor, m.actions, m.at, m.options = c, c.editor, code_action_set_retain(actions), at, options
	m.decorations.editor = c.editor
	m.bar_actions.allocator = p2_heap()
	add_bar_actions(m)
	items := create_menu_items(m, to_show)
	pui.action_widget_service_show(service, "codeActionWidget", true, {items = items, data = m, drop = proc(data: rawptr, _: []^pui.Action_List_Item) {
		menu_release(cast(^Code_Action_Menu)data)
	}}, {
		data = m,
		on_select = on_select,
		on_hide = proc(data: rawptr, _: bool) {
			menu := cast(^Code_Action_Menu)data
			if menu.controller == nil do return
			eb.editor_decorations_collection_clear(&menu.decorations)
			eb.code_editor_focus(menu.editor)
		},
		on_hover = on_hover,
		on_focus = on_focus,
		dispose = proc(data: rawptr) {menu_release(cast(^Code_Action_Menu)data)},
	}, at, editor_node, m.bar_actions[:])
	c.menu = m
}

@(private = "file")
on_select :: proc(data: rawptr, item: rawptr, preview: bool) {
	m := cast(^Code_Action_Menu)data
	c := m.controller
	if c == nil || item == nil do return
	eb.editor_decorations_collection_clear(&m.decorations)
	code_action_controller_apply_code_action(c, cast(^Code_Action_Item)item, true, preview, .From_AI_Lightbulb if m.options.from_lightbulb else .From_Code_Actions)
	code_action_controller_hide_code_actions(c)
}

@(private = "file")
on_hover :: proc(data: rawptr, item: rawptr, token: base.Cancellation_Token) -> ^base.Promise(Maybe(bool)) {
	if item == nil || base.cancellation_token_is_cancellation_requested(token) do return nil
	action := &(^Code_Action_Item)(item).action
	can_preview := action.edit != nil && len(action.edit.edits) > 0
	if action.kind != "" {
		kinds := [?]base.Hierarchical_Kind {
			CODE_ACTION_KIND_REFACTOR_EXTRACT, CODE_ACTION_KIND_REFACTOR_INLINE, CODE_ACTION_KIND_REFACTOR_REWRITE, CODE_ACTION_KIND_REFACTOR_MOVE, CODE_ACTION_KIND_SOURCE,
		}
		for kind in kinds do if base.hierarchical_kind_contains(kind, {action.kind}) do can_preview = true
	}
	return base.promise_resolved(Maybe(bool)(can_preview))
}

@(private = "file")
on_focus :: proc(data: rawptr, item: rawptr) {
	m := cast(^Code_Action_Menu)data
	if m.controller == nil do return
	if item == nil {
		eb.editor_decorations_collection_clear(&m.decorations)
		return
	}
	action := &(^Code_Action_Item)(item).action
	decorations := make([dynamic]ec.Model_Delta_Decoration, context.temp_allocator)
	if len(action.ranges) > 0 && len(action.diagnostics) <= 1 {
		for range in action.ranges do append(&decorations, ec.Model_Delta_Decoration{range = range, options = highlight_decoration})
	} else {
		// `fix all` has several diagnostics
		for diagnostic in action.diagnostics do append(&decorations, ec.Model_Delta_Decoration{range = p2_marker_range(diagnostic), options = highlight_decoration})
	}
	if len(decorations) == 0 do eb.editor_decorations_collection_clear(&m.decorations)
	else do eb.editor_decorations_collection_set(&m.decorations, decorations[:])

	if len(action.ranges) == 0 && len(action.diagnostics) > 0 {
		diagnostic := action.diagnostics[0]
		model := eb.code_editor_get_model(m.editor)
		if model != nil && diagnostic.start_line_number > 0 && diagnostic.start_column > 0 {
			word, _ := ec.text_model_get_word_at_position(model, {diagnostic.start_line_number, diagnostic.start_column})
			ui.aria_status(fmt.tprintf("Context: %s at line %d and column %d.", p2_utf8(word.word), diagnostic.start_line_number, diagnostic.start_column))
		}
	}
}

@(private = "file")
to_coords :: proc(c: ^Code_Action_Controller, position: ec.Position) -> base.Anchor {
	if !eb.code_editor_has_model(c.editor) do return {}
	eb.code_editor_reveal_position(c.editor, position, .Immediate)
	eb.code_editor_render(c.editor)
	// Translate to absolute editor position
	cursor, _ := eb.code_editor_get_scrolled_visible_position(c.editor, position).?
	r := ui.get_dom_node_page_position(eb.code_editor_get_dom_node(c.editor))
	return {x = r.left + f64(cursor.left), y = r.top + f64(cursor.top) + f64(cursor.height)}
}

@(private = "file")
add_bar_actions :: proc(m: ^Code_Action_Menu) {
	if m.options.from_lightbulb do return
	for command in m.actions.documentation {
		action := base.action_create(command.id, command.title, "", true, m, proc(data: rawptr, action: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			menu := cast(^Code_Action_Menu)data
			if menu.controller == nil do return nil
			for bar_action, i in menu.bar_actions do if bar_action == action {
				base.promise_release(p2_execute_command(menu.editor.services, menu.actions.documentation[i]))
				break
			}
			return nil
		})
		base.action_set_tooltip(action, command.tooltip)
		append(&m.bar_actions, action)
	}
	if m.options.include_disabled_actions && len(m.actions.valid_actions) > 0 && len(m.actions.all_actions) != len(m.actions.valid_actions) {
		is_shown := m.controller.show_disabled
		append(&m.bar_actions, base.action_create(
			"hideMoreActions" if is_shown else "showMoreActions", "Hide Disabled" if is_shown else "Show Disabled", "", true, m,
			proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
				menu := cast(^Code_Action_Menu)data
				controller := menu.controller
				if controller == nil do return nil
				controller.show_disabled = !controller.show_disabled
				actions, at, options := code_action_set_retain(menu.actions), menu.at, menu.options
				show_list(controller, actions, at, options)
				code_action_set_release(actions)
				return nil
			},
		))
	}
}

// ---- registration ----

@(private = "file")
add_theme_rules :: proc(_: rawptr, theme: ^platform.Color_Theme, collector: platform.Css_Style_Collector) {
	css :: proc(theme: ^platform.Color_Theme, id: string) -> (text: string, ok: bool) {
		color := platform.color_theme_get_color(theme, id).? or_return
		return base.color_css_format(color, context.temp_allocator), true
	}
	if color, ok := css(theme, platform.EDITOR_FIND_MATCH_HIGHLIGHT); ok {
		collector.add_rule(collector.data, fmt.tprintf(".monaco-editor .%s {{ background-color: %s; }}", DECORATION_CLASS_NAME, color))
	}
	if color, ok := css(theme, platform.EDITOR_FIND_MATCH_HIGHLIGHT_FOREGROUND); ok {
		collector.add_rule(collector.data, fmt.tprintf(".monaco-editor .%s-inline {{ color: %s; }}", DECORATION_CLASS_NAME, color))
	}
	if color, ok := css(theme, platform.EDITOR_FIND_MATCH_HIGHLIGHT_BORDER); ok {
		style := "dotted" if platform.is_high_contrast(theme.type) else "solid"
		collector.add_rule(collector.data, fmt.tprintf(".monaco-editor .%s {{ border: 1px %s %s; box-sizing: border-box; }}", DECORATION_CLASS_NAME, style, color))
	}
}

@(private)
register_code_action :: proc() {
	platform.register_raw_context_keys(&SUPPORTED_CODE_ACTIONS)
	highlight_decoration = ec.model_decoration_options_register({
		description       = "quickfix-highlight",
		class_name        = DECORATION_CLASS_NAME,
		inline_class_name = DECORATION_CLASS_NAME + "-inline",
	})
	eb.register_editor_contribution(CODE_ACTION_CONTROLLER_ID, create, .Eventually)
	register_light_bulb_widget()
	register_code_action_commands()
	register_code_action_provider_command()
	_ = platform.register_theming_participant(nil, add_theme_rules)
	p2_register_settings(`{ "type": "object", "properties": {
		"editor.codeActionWidget.showHeaders": {
			"type": "boolean",
			"description": "Enable/disable showing group headers in the Code Action menu.",
			"default": true
		},
		"editor.codeActionWidget.includeNearbyQuickFixes": {
			"type": "boolean",
			"description": "Enable/disable showing nearest Quick Fix within a line when not currently on a diagnostic.",
			"default": true
		},
		"editor.codeActions.triggerOnFocusChange": {
			"type": "boolean",
			"markdownDescription": "Enable triggering ` + "`#editor.codeActionsOnSave#`" + ` when ` + "`#files.autoSave#`" + ` is set to ` + "`afterDelay`" + `. Code Actions must be set to ` + "`always`" + ` to be triggered for window and focus changes.",
			"default": false
		}
	} }`)
}
