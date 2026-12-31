// Ported from vscode/src/vs/platform/accessibility/browser/accessibilityService.ts (MIT)
package platform_ui

import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:gfx"
import "hc:platform"

@(private = "file")
Preference :: enum u8 {
	Auto,
	On,
	Off,
}

// Implements platform.Accessibility_Service. Read from render loops, so everything is cached.
Workbench_Accessibility_Service :: struct {
	using service:               platform.Accessibility_Service, // first field
	services:                    ^platform.Services,
	doc:                         ^dom.Document, // of the main window
	mode_enabled:                platform.Context_Key,
	support:                     platform.Accessibility_Support,
	config_support:              Preference,
	config_motion:               Preference,
	system_motion_reduced:       bool,
	config_transparency:         Preference,
	system_transparency_reduced: bool,
	link_underlines:             bool,
	on_did_change_link_underlines: base.Emitter(struct{}),
	store:                       base.Disposable_Store,
}

// Sets services.accessibility. Needs services.layout. Free with accessibility_service_destroy, before the main window's document.
accessibility_service_create :: proc(services: ^platform.Services) -> ^Workbench_Accessibility_Service {
	s := make_new(Workbench_Accessibility_Service)
	s.services = services
	s.store.items.allocator = heap()
	main := (^dom.Element)(services.layout.main_container(services.layout.data))
	s.doc = main.doc

	s.data = s
	s.always_underline_access_keys = proc(_: rawptr) -> bool {return false}
	s.is_screen_reader_optimized = proc(data: rawptr) -> bool {return screen_reader_optimized((^Workbench_Accessibility_Service)(data))}
	s.is_motion_reduced = proc(data: rawptr) -> bool {return motion_reduced((^Workbench_Accessibility_Service)(data))}
	s.is_transparency_reduced = proc(data: rawptr) -> bool {return transparency_reduced((^Workbench_Accessibility_Service)(data))}
	s.get_accessibility_support = proc(data: rawptr) -> platform.Accessibility_Support {return (^Workbench_Accessibility_Service)(data).support}
	s.set_accessibility_support = proc(data: rawptr, support: platform.Accessibility_Support) {
		s := (^Workbench_Accessibility_Service)(data)
		if s.support == support do return
		s.support = support
		screen_reader_changed(s)
	}
	s.alert = proc(_: rawptr, message: string) {base_ui.aria_alert(message)}
	s.status = proc(_: rawptr, message: string) {base_ui.aria_status(message)}

	// `editor.accessibilitySupport: auto` follows the screen reader. Without one it stays unknown: other clients of the accessibility tree
	// may be there, so editors must not call themselves inaccessible.
	s.support = .Enabled if gfx.screen_reader_is_running() else .Unknown
	gfx.screen_reader_subscribe(s, proc(data: rawptr, running: bool) {
		s := (^Workbench_Accessibility_Service)(data)
		s.set_accessibility_support(s, .Enabled if running else .Unknown)
	})

	c := services.configuration
	s.mode_enabled = platform.raw_context_key_bind_to(platform.CONTEXT_ACCESSIBILITY_MODE_ENABLED, services.context_keys)
	s.config_support = read_accessibility_support(c)
	s.config_motion = read_preference(c, "workbench.reduceMotion")
	s.config_transparency = read_preference(c, "workbench.reduceTransparency")
	s.link_underlines = platform.configuration_service_get_bool(c, "accessibility.underlineLinks")
	s.system_motion_reduced = dom.match_media(s.doc, "(prefers-reduced-motion: reduce)")
	s.system_transparency_reduced = dom.match_media(s.doc, "(prefers-reduced-transparency: reduce)")
	platform.context_key_set(s.mode_enabled, screen_reader_optimized(s))

	base.store_add(&s.store, base.subscribe(&c.on_did_change_configuration, s, on_configuration))
	base.store_add(&s.store, dom.add_listener(s.doc.window, .Media_Change, s, proc(data: rawptr, _: ^dom.Event) {
		s := (^Workbench_Accessibility_Service)(data)
		if motion := dom.match_media(s.doc, "(prefers-reduced-motion: reduce)"); motion != s.system_motion_reduced {
			s.system_motion_reduced = motion
			if s.config_motion == .Auto do motion_changed(s)
		}
		if transparency := dom.match_media(s.doc, "(prefers-reduced-transparency: reduce)"); transparency != s.system_transparency_reduced {
			s.system_transparency_reduced = transparency
			if s.config_transparency == .Auto do transparency_changed(s)
		}
	}))
	base.store_add(&s.store, base.subscribe(&services.layout.on_did_add_container, s, proc(data: rawptr, e: platform.Container_Added_Event) {
		update_motion_classes((^Workbench_Accessibility_Service)(data), (^dom.Element)(e.container))
	}))
	update_all_motion_classes(s)
	dom.toggle_class(main, "monaco-reduce-transparency", transparency_reduced(s))
	dom.toggle_class(main, "underline-links", s.link_underlines)

	services.accessibility = &s.service
	return s
}

accessibility_service_destroy :: proc(s: ^Workbench_Accessibility_Service) {
	if s == nil do return
	if s.services.accessibility == &s.service do s.services.accessibility = nil
	gfx.screen_reader_unsubscribe(s)
	base.store_destroy(&s.store)
	base.emitter_destroy(&s.on_did_change_link_underlines)
	platform.accessibility_service_destroy_events(&s.service)
	free_later(s)
}

@(private = "file")
screen_reader_optimized :: proc(s: ^Workbench_Accessibility_Service) -> bool {
	return s.config_support == .On || (s.config_support == .Auto && s.support == .Enabled)
}

@(private = "file")
motion_reduced :: proc(s: ^Workbench_Accessibility_Service) -> bool {
	return s.config_motion == .On || (s.config_motion == .Auto && s.system_motion_reduced)
}

@(private = "file")
transparency_reduced :: proc(s: ^Workbench_Accessibility_Service) -> bool {
	return s.config_transparency == .On || (s.config_transparency == .Auto && s.system_transparency_reduced)
}

@(private = "file")
to_preference :: proc(value: string) -> Preference {
	switch value {
	case "on": return .On
	case "off": return .Off
	}
	return .Auto
}

// A setting that nobody registered counts as "auto".
@(private = "file")
read_preference :: proc(c: ^platform.Configuration_Service, key: string) -> Preference {
	return to_preference(platform.configuration_service_get_string(c, key, "auto"))
}

// By scope, because this global service must not depend on how the setting resolves for some resource.
@(private = "file")
read_accessibility_support :: proc(c: ^platform.Configuration_Service) -> Preference {
	inspected := platform.configuration_service_inspect(c, "editor.accessibilitySupport")
	for target in ([?]platform.Configuration_Target{.Memory, .Workspace_Folder, .Workspace, .User, .Application, .Default}) {
		if value, ok := platform.get_config_value_in_target(inspected, target).(string); ok do return to_preference(value)
	}
	return .Auto
}

@(private = "file")
on_configuration :: proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
	s := (^Workbench_Accessibility_Service)(data)
	c := s.services.configuration
	if platform.configuration_change_event_affects_configuration(e, "editor.accessibilitySupport") {
		s.config_support = read_accessibility_support(c)
		screen_reader_changed(s)
	}
	if platform.configuration_change_event_affects_configuration(e, "workbench.reduceMotion") {
		s.config_motion = read_preference(c, "workbench.reduceMotion")
		motion_changed(s)
	}
	if platform.configuration_change_event_affects_configuration(e, "workbench.reduceTransparency") {
		s.config_transparency = read_preference(c, "workbench.reduceTransparency")
		transparency_changed(s)
	}
	if platform.configuration_change_event_affects_configuration(e, "accessibility.underlineLinks") {
		s.link_underlines = platform.configuration_service_get_bool(c, "accessibility.underlineLinks")
		dom.toggle_class(main_container(s), "underline-links", s.link_underlines)
		base.fire(&s.on_did_change_link_underlines, struct{}{})
	}
}

@(private = "file")
main_container :: proc(s: ^Workbench_Accessibility_Service) -> ^dom.Element {
	return (^dom.Element)(s.services.layout.main_container(s.services.layout.data))
}

@(private = "file")
screen_reader_changed :: proc(s: ^Workbench_Accessibility_Service) {
	platform.context_key_set(s.mode_enabled, screen_reader_optimized(s))
	base.fire(&s.on_did_change_screen_reader_optimized, struct{}{})
}

@(private = "file")
motion_changed :: proc(s: ^Workbench_Accessibility_Service) {
	update_all_motion_classes(s)
	base.fire(&s.on_did_change_reduced_motion, struct{}{})
}

@(private = "file")
transparency_changed :: proc(s: ^Workbench_Accessibility_Service) {
	dom.toggle_class(main_container(s), "monaco-reduce-transparency", transparency_reduced(s))
	base.fire(&s.on_did_change_reduced_transparency, struct{}{})
}

@(private = "file")
update_all_motion_classes :: proc(s: ^Workbench_Accessibility_Service) {
	for container in s.services.layout.containers(s.services.layout.data, context.temp_allocator) {
		update_motion_classes(s, (^dom.Element)(container))
	}
}

@(private = "file")
update_motion_classes :: proc(s: ^Workbench_Accessibility_Service, container: ^dom.Element) {
	reduce := motion_reduced(s)
	dom.toggle_class(container, "monaco-reduce-motion", reduce)
	dom.toggle_class(container, "monaco-enable-motion", !reduce)
}
