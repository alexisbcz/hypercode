// Ported from vscode/src/vs/platform/accessibility/common/accessibility.ts (MIT)
package platform

import "hc:base"

Accessibility_Support :: enum u8 {
	Unknown,
	Disabled, // no screen reader
	Enabled,
}

// Implemented by the application.
Accessibility_Service :: struct {
	data:                                rawptr,
	on_did_change_screen_reader_optimized: base.Emitter(struct{}),
	on_did_change_reduced_motion:        base.Emitter(struct{}),
	on_did_change_reduced_transparency:  base.Emitter(struct{}),
	always_underline_access_keys:        proc(data: rawptr) -> bool,
	is_screen_reader_optimized:          proc(data: rawptr) -> bool,
	is_motion_reduced:                   proc(data: rawptr) -> bool,
	is_transparency_reduced:             proc(data: rawptr) -> bool,
	get_accessibility_support:           proc(data: rawptr) -> Accessibility_Support,
	set_accessibility_support:           proc(data: rawptr, support: Accessibility_Support),
	alert:                               proc(data: rawptr, message: string),
	status:                              proc(data: rawptr, message: string),
}

// Destroys the emitters; for the implementer.
accessibility_service_destroy_events :: proc(s: ^Accessibility_Service) {
	base.emitter_destroy(&s.on_did_change_screen_reader_optimized)
	base.emitter_destroy(&s.on_did_change_reduced_motion)
	base.emitter_destroy(&s.on_did_change_reduced_transparency)
}

Accessibility_Information :: struct {
	label: string,
	role:  string, // "" when absent
}

ACCESSIBLE_VIEW_SHOWN_STORAGE_PREFIX :: "ACCESSIBLE_VIEW_SHOWN_"

// Set by the accessibility service.
CONTEXT_ACCESSIBILITY_MODE_ENABLED := Raw_Context_Key{key = "accessibilityModeEnabled", default_value = false}
