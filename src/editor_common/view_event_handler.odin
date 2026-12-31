// Ported from vscode/src/vs/editor/common/viewEventHandler.ts (MIT)
package editor_common

// The part of the view that receives view events and remembers whether it must render. A view part embeds it, fills in `data` and
// the callbacks it needs; a nil callback ignores its event. Callbacks return true to ask for a render.
View_Event_Handler :: struct {
	data:                              rawptr,
	needs_render:                      bool,
	// If set, it receives the events instead of the callbacks, like an override of `handleEvents`. It may call
	// view_event_handler_dispatch.
	handle_events:                     proc(data: rawptr, events: []View_Event),
	on_composition_start:              proc(data: rawptr, e: View_Composition_Start_Event) -> bool,
	on_composition_end:                proc(data: rawptr, e: View_Composition_End_Event) -> bool,
	on_configuration_changed:          proc(data: rawptr, e: View_Configuration_Changed_Event) -> bool,
	on_cursor_state_changed:           proc(data: rawptr, e: View_Cursor_State_Changed_Event) -> bool,
	on_decorations_changed:            proc(data: rawptr, e: View_Decorations_Changed_Event) -> bool,
	on_flushed:                        proc(data: rawptr, e: View_Flushed_Event) -> bool,
	on_focus_changed:                  proc(data: rawptr, e: View_Focus_Changed_Event) -> bool,
	on_language_configuration_changed: proc(data: rawptr, e: View_Language_Configuration_Event) -> bool,
	on_line_mapping_changed:           proc(data: rawptr, e: View_Line_Mapping_Changed_Event) -> bool,
	on_lines_changed:                  proc(data: rawptr, e: View_Lines_Changed_Event) -> bool,
	on_lines_deleted:                  proc(data: rawptr, e: View_Lines_Deleted_Event) -> bool,
	on_lines_inserted:                 proc(data: rawptr, e: View_Lines_Inserted_Event) -> bool,
	on_reveal_range_request:           proc(data: rawptr, e: View_Reveal_Range_Request_Event) -> bool,
	on_scroll_changed:                 proc(data: rawptr, e: View_Scroll_Changed_Event) -> bool,
	on_theme_changed:                  proc(data: rawptr, e: View_Theme_Changed_Event) -> bool,
	on_tokens_changed:                 proc(data: rawptr, e: View_Tokens_Changed_Event) -> bool,
	on_tokens_colors_changed:          proc(data: rawptr, e: View_Tokens_Colors_Changed_Event) -> bool,
	on_zones_changed:                  proc(data: rawptr, e: View_Zones_Changed_Event) -> bool,
}

// Sets `data` and asks for the first render. Set the callbacks afterwards.
view_event_handler_init :: proc(h: ^View_Event_Handler, data: rawptr) {
	h^ = {data = data, needs_render = true}
}

view_event_handler_should_render :: proc(h: ^View_Event_Handler) -> bool {return h.needs_render}

// Both `forceShouldRender` and `setShouldRender`.
view_event_handler_set_should_render :: proc(h: ^View_Event_Handler) {h.needs_render = true}

view_event_handler_on_did_render :: proc(h: ^View_Event_Handler) {h.needs_render = false}

view_event_handler_handle_events :: proc(h: ^View_Event_Handler, events: []View_Event) {
	if h.handle_events != nil do h.handle_events(h.data, events)
	else do view_event_handler_dispatch(h, events)
}

// `ViewEventHandler.handleEvents`: calls one callback per event.
view_event_handler_dispatch :: proc(h: ^View_Event_Handler, events: []View_Event) {
	call :: proc(data: rawptr, callback: proc(data: rawptr, e: $T) -> bool, e: T) -> bool {
		return callback != nil && callback(data, e)
	}
	should_render := false
	for event in events {
		r := false
		switch e in event {
		case View_Composition_Start_Event: r = call(h.data, h.on_composition_start, e)
		case View_Composition_End_Event: r = call(h.data, h.on_composition_end, e)
		case View_Configuration_Changed_Event: r = call(h.data, h.on_configuration_changed, e)
		case View_Cursor_State_Changed_Event: r = call(h.data, h.on_cursor_state_changed, e)
		case View_Decorations_Changed_Event: r = call(h.data, h.on_decorations_changed, e)
		case View_Flushed_Event: r = call(h.data, h.on_flushed, e)
		case View_Focus_Changed_Event: r = call(h.data, h.on_focus_changed, e)
		case View_Language_Configuration_Event: r = call(h.data, h.on_language_configuration_changed, e)
		case View_Line_Mapping_Changed_Event: r = call(h.data, h.on_line_mapping_changed, e)
		case View_Lines_Changed_Event: r = call(h.data, h.on_lines_changed, e)
		case View_Lines_Deleted_Event: r = call(h.data, h.on_lines_deleted, e)
		case View_Lines_Inserted_Event: r = call(h.data, h.on_lines_inserted, e)
		case View_Reveal_Range_Request_Event: r = call(h.data, h.on_reveal_range_request, e)
		case View_Scroll_Changed_Event: r = call(h.data, h.on_scroll_changed, e)
		case View_Theme_Changed_Event: r = call(h.data, h.on_theme_changed, e)
		case View_Tokens_Changed_Event: r = call(h.data, h.on_tokens_changed, e)
		case View_Tokens_Colors_Changed_Event: r = call(h.data, h.on_tokens_colors_changed, e)
		case View_Zones_Changed_Event: r = call(h.data, h.on_zones_changed, e)
		}
		if r do should_render = true
	}
	if should_render do h.needs_render = true
}
