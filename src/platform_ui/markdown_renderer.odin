// Ported from vscode/src/vs/platform/markdown/browser/markdownRenderer.ts (MIT)
package platform_ui

import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"

// Shows Markdown the standard way: links go to the opener service, code is colored by the highlighter that a higher layer sets.
// Found with platform.services_get(services, Markdown_Renderer_Service).
Markdown_Renderer_Service :: struct {
	services:       ^platform.Services,
	// As in base_ui.Markdown_View_Options
	highlight_data: rawptr,
	highlight:      proc(data: rawptr, block: base_ui.Markdown_Code_Block, allocator := context.temp_allocator) -> []base_ui.Markdown_Code_Token,
}

// Registers itself with the services.
markdown_renderer_service_create :: proc(services: ^platform.Services) -> ^Markdown_Renderer_Service {
	s := make_new(Markdown_Renderer_Service)
	s.services = services
	platform.services_set(services, s)
	return s
}

markdown_renderer_service_destroy :: proc(s: ^Markdown_Renderer_Service) {
	if platform.services_get(s.services, Markdown_Renderer_Service) == s do platform.services_set(s.services, (^Markdown_Renderer_Service)(nil))
	free_later(s)
}

// A rendered Markdown string. Append `view.element`.
Rendered_Markdown :: struct {
	view:       ^base_ui.Markdown_View,
	services:   ^platform.Services,
	is_trusted: base.Markdown_Trust, // commands are owned
}

// Works without a Markdown_Renderer_Service too, then code has no colors. Without a link handler in the options links open with the
// opener service. Free with rendered_markdown_destroy.
render_markdown :: proc(services: ^platform.Services, doc: ^dom.Document, markdown: base.Markdown_String, options := base_ui.Markdown_View_Options{}) -> ^Rendered_Markdown {
	r := make_new(Rendered_Markdown)
	r.services = services
	r.is_trusted = markdown.is_trusted
	if t, ok := markdown.is_trusted.(base.Markdown_String_Trusted_Options); ok do r.is_trusted = base.Markdown_String_Trusted_Options{clone_strings(t.enabled_commands)}
	o := options
	if o.link_handler.callback == nil do o.link_handler = {r, proc(data: rawptr, link: string, event: ^dom.Event) {
		r := (^Rendered_Markdown)(data)
		to_side, in_modal := get_markdown_link_open_options(event, r.services)
		base.promise_release(open_link_from_markdown(r.services, link, r.is_trusted, open_to_side = to_side, open_in_modal = in_modal))
	}}
	if s := platform.services_get(services, Markdown_Renderer_Service); s != nil && o.highlight == nil {
		o.highlight_data, o.highlight = s.highlight_data, s.highlight
	}
	r.view = base_ui.render_markdown(doc, markdown, o)
	dom.add_class(r.view.element, "rendered-markdown")
	return r
}

rendered_markdown_destroy :: proc(r: ^Rendered_Markdown) {
	base_ui.markdown_view_destroy(r.view)
	if t, ok := r.is_trusted.(base.Markdown_String_Trusted_Options); ok do drop_strings(t.enabled_commands)
	free_later(r)
}

get_markdown_link_open_options :: proc(event: ^dom.Event, services: ^platform.Services) -> (open_to_side, open_in_modal: bool) {
	if event == nil do return
	is_mouse := event.type != .Key_Down && event.type != .Key_Up
	if is_mouse && event.button == 1 && platform.configuration_service_get_bool(services.configuration, platform.OPEN_LINKS_IN_MODAL_ON_MIDDLE_CLICK_SETTING) {
		return false, true
	}
	return event.alt_key, false
}

// Resolves to whether something opened the link; never rejected. The reference belongs to the caller.
open_link_from_markdown :: proc(
	services: ^platform.Services, link: string, is_trusted: base.Markdown_Trust, skip_validation := false, open_to_side := false, open_in_modal := false,
) -> ^base.Promise(bool) {
	options := platform.Open_Options {
		from_user_gesture         = true,
		allow_contributed_openers = true,
		skip_validation           = skip_validation,
		open_to_side              = open_to_side,
		open_in_modal             = open_in_modal,
	}
	switch t in is_trusted {
	case bool: options.allow_commands = t
	case base.Markdown_String_Trusted_Options: options.allow_commands = t.enabled_commands
	}
	opened := platform.opener_service_open(services.opener, link, options)
	result := base.promise_create(bool)
	base.promise_then(opened, base.promise_retain(result), proc(data: rawptr, value: bool, err: base.Error) {
		result := (^base.Promise(bool))(data)
		if err != nil do base.on_unexpected_error(err)
		base.promise_resolve(result, value && err == nil)
		base.promise_release(result)
	}, proc(data: rawptr) {
		result := (^base.Promise(bool))(data)
		base.promise_resolve(result, false)
		base.promise_release(result)
	})
	base.promise_release(opened)
	return result
}
