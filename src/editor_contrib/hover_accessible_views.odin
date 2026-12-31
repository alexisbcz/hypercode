// Ported from vscode/src/vs/editor/contrib/hover/browser/hoverAccessibleViews.ts (MIT)
package editor_contrib

import "core:strings"
import "hc:base"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"

@(private = "file")
Provider :: struct {
	controller:            ^Content_Hover_Controller,
	editor:                ^eb.Code_Editor,
	is_help:               bool,
	focused_index:         int,
	on_did_change_content: base.Emitter(struct{}),
	contents_listener:     base.Disposable,
	actions:               [2]^base.Action,
	language:              string, // owned
	content:               string, // owned; the last text
}

@(private = "file")
provide_content_at :: proc(p: ^Provider, index: int, include_verbosity_actions: bool) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	if index != -1 {
		if include_verbosity_actions {
			if content_hover_controller_supports_verbosity_action(p.controller, index, .Increase) {
				append(&parts, "- The focused hover part verbosity level can be increased with the Increase Hover Verbosity command<keybinding:" + INCREASE_HOVER_VERBOSITY_ACTION_ID + ">.")
			}
			if content_hover_controller_supports_verbosity_action(p.controller, index, .Decrease) {
				append(&parts, "- The focused hover part verbosity level can be decreased with the Decrease Hover Verbosity command<keybinding:" + DECREASE_HOVER_VERBOSITY_ACTION_ID + ">.")
			}
		}
		append(&parts, content_hover_controller_get_accessible_widget_content_at(p.controller, index, context.temp_allocator))
	} else {
		append(&parts, content_hover_controller_get_accessible_widget_content(p.controller, context.temp_allocator))
	}
	p2_assign(&p.content, strings.join(parts[:], "\n", context.temp_allocator))
	return p.content
}

@(private = "file")
provider_create :: proc(data: rawptr, services: ^platform.Services) -> (result: pui.Accessible_Content_Provider, ok: bool) {
	editors := platform.services_get(services, eb.Code_Editor_Service)
	if editors == nil do return
	editor := eb.code_editor_service_get_active_code_editor(editors)
	if editor == nil do editor = eb.code_editor_service_get_focused_code_editor(editors)
	if editor == nil do return
	controller := content_hover_controller_get(editor)
	if controller == nil do return

	p := p2_new(Provider)
	p.controller, p.editor, p.is_help, p.focused_index = controller, editor, data != nil, -1
	result = {
		data                  = p,
		id                    = pui.ACCESSIBLE_VIEW_HOVER,
		verbosity_setting_key = "accessibility.verbosity.hover",
		options               = {type = .Help if p.is_help else .View},
		on_did_change_content = &p.on_did_change_content,
		provide_content       = proc(data: rawptr) -> string {
			self := cast(^Provider)data
			return provide_content_at(self, self.focused_index, self.is_help)
		},
		on_open               = proc(data: rawptr) -> base.Disposable {
			self := cast(^Provider)data
			self.controller.should_keep_open_on_editor_mouse_move_or_leave = true
			self.focused_index = content_hover_controller_focused_hover_part_index(self.controller)
			update_actions(self)
			return base.subscribe(&self.controller.on_hover_contents_changed, self, proc(data: rawptr, _: struct{}) {
				self := cast(^Provider)data
				update_actions(self)
				base.fire(&self.on_did_change_content, struct{}{})
			})
		},
		on_close              = proc(data: rawptr) {
			self := cast(^Provider)data
			if self.focused_index == -1 do content_hover_controller_focus(self.controller)
			else do content_hover_controller_focus_hover_part(self.controller, self.focused_index)
			self.focused_index = -1
			self.controller.should_keep_open_on_editor_mouse_move_or_leave = false
		},
		dispose               = proc(data: rawptr) {
			self := cast(^Provider)data
			base.emitter_destroy(&self.on_did_change_content)
			for action in self.actions do if action != nil do base.action_destroy(action)
			p2_delete(self.language)
			p2_delete(self.content)
			p2_free_later(self)
		},
	}
	if !p.is_help {
		p.focused_index = content_hover_controller_focused_hover_part_index(controller)
		for verbosity in ec.Hover_Verbosity_Action {
			increase := verbosity == .Increase
			p.actions[0 if increase else 1] = base.action_create(
				INCREASE_HOVER_VERBOSITY_ACCESSIBLE_ACTION_ID if increase else DECREASE_HOVER_VERBOSITY_ACCESSIBLE_ACTION_ID,
				label_for_hover_verbosity_action(services, verbosity),
				base.theme_icon_as_class_name(base.CODICON_ADD if increase else base.CODICON_REMOVE, context.temp_allocator),
				content_hover_controller_supports_verbosity_action(controller, p.focused_index, verbosity),
				p,
				proc(data: rawptr, action: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
					self := cast(^Provider)data
					// Without giving the focus to the hover
					content_hover_controller_update_verbosity_level(self.controller, .Increase if action == self.actions[0] else .Decrease, self.focused_index)
					return nil
				},
			)
		}
		result.actions = p.actions[:]
		if model := eb.code_editor_get_model(editor); model != nil do p.language = p2_clone(ec.text_model_get_language_id(model))
		result.options.language = p.language
		result.options.custom_help = proc(data: rawptr) -> string {
			self := cast(^Provider)data
			return provide_content_at(self, self.focused_index, true)
		}
	}
	return result, true
}

@(private = "file")
update_actions :: proc(p: ^Provider) {
	if p.actions[0] != nil do base.action_set_enabled(p.actions[0], content_hover_controller_supports_verbosity_action(p.controller, p.focused_index, .Increase))
	if p.actions[1] != nil do base.action_set_enabled(p.actions[1], content_hover_controller_supports_verbosity_action(p.controller, p.focused_index, .Decrease))
}

// The hover that is shown in the context view
@(private = "file")
context_view_provider_create :: proc(_: rawptr, services: ^platform.Services) -> (result: pui.Accessible_Content_Provider, ok: bool) {
	Context_View_Text :: struct {
		services: ^platform.Services,
		text:     string, // owned
	}
	views := platform.services_get(services, pui.Context_View_Service)
	if views == nil || views.view == nil do return
	element := views.view.view
	// The accessible view shows itself in the context view, too
	if element == nil || dom.has_class(element, "accessible-view-container") do return
	text := p2_utf8(dom.text_content(element, context.temp_allocator), p2_heap())
	if text == "" do return
	p := p2_new(Context_View_Text)
	p^ = {services, text}
	return {
			data = p,
			id = pui.ACCESSIBLE_VIEW_HOVER,
			options = {language = "typescript", type = .View, untrusted_content = true},
			verbosity_setting_key = "accessibility.verbosity.hover",
			provide_content = proc(data: rawptr) -> string {return (^Context_View_Text)(data).text},
			on_close = proc(data: rawptr) {
				if hovers := platform.services_get((^Context_View_Text)(data).services, pui.Hover_Service); hovers != nil do pui.hover_service_show_and_focus_last_hover(hovers)
			},
			dispose = proc(data: rawptr) {
				self := cast(^Context_View_Text)data
				p2_delete(self.text)
				p2_free_later(self)
			},
		}, true
}

@(private)
register_hover_accessible_views :: proc() {
	@(static) help: int
	_ = pui.register_accessible_view({type = .View, priority = 95, name = "hover", get_provider = provider_create, when_ = platform.raw_context_key_expr(ec.EDITOR_CONTEXT_HOVER_FOCUSED)})
	_ = pui.register_accessible_view({
		data = &help, type = .Help, priority = 100, name = "hover", get_provider = provider_create, when_ = platform.raw_context_key_expr(ec.EDITOR_CONTEXT_HOVER_VISIBLE),
	})
	_ = pui.register_accessible_view({type = .View, priority = 90, name = "extension-hover", get_provider = context_view_provider_create})
}
