// Ported from vscode/src/vs/editor/common/viewEvents.ts (MIT)
//
// Slices and pointers inside an event are borrowed for the duration of the call. The dispatcher copies what it queues.
package editor_common

import "hc:base"

View_Composition_Start_Event :: struct {}

View_Composition_End_Event :: struct {}

View_Configuration_Changed_Event :: struct {
	source: ^Configuration_Changed_Event,
}

View_Cursor_State_Changed_Event :: struct {
	selections:       []Selection, // in view coordinates
	model_selections: []Selection,
	reason:           Cursor_Change_Reason,
}

View_Decorations_Changed_Event :: struct {
	affects_minimap:        bool,
	affects_overview_ruler: bool,
	affects_glyph_margin:   bool,
	affects_line_number:    bool,
}

View_Flushed_Event :: struct {}

View_Focus_Changed_Event :: struct {
	is_focused: bool,
}

View_Language_Configuration_Event :: struct {}

View_Line_Mapping_Changed_Event :: struct {}

View_Lines_Changed_Event :: struct {
	from_line_number: int,
	count:            int,
}

View_Lines_Deleted_Event :: struct {
	from_line_number: int,
	to_line_number:   int, // inclusive
}

View_Lines_Inserted_Event :: struct {
	from_line_number: int,
	to_line_number:   int, // inclusive
}

Vertical_Reveal_Type :: enum u8 {
	Simple                       = 0,
	Center                       = 1,
	Center_If_Outside_Viewport   = 2,
	Top                          = 3,
	Bottom                       = 4,
	Near_Top                     = 5,
	Near_Top_If_Outside_Viewport = 6,
}

// Exactly one of `range` and `selections` is set.
View_Reveal_Range_Request_Event :: struct {
	source:            string, // borrowed from whoever asked, usually a constant
	minimal_reveal:    bool, // scroll as little as possible, without the usual surrounding lines
	range:             Maybe(Range),
	selections:        []Selection,
	vertical_type:     Vertical_Reveal_Type,
	reveal_horizontal: bool,
	scroll_type:       Scroll_Type,
}

View_Scroll_Changed_Event :: distinct Scroll_Event

View_Theme_Changed_Event :: struct {
	theme: ^Editor_Theme,
}

View_Tokens_Changed_Event :: struct {
	ranges: []Line_Number_Range,
}

View_Tokens_Colors_Changed_Event :: struct {}

View_Zones_Changed_Event :: struct {}

View_Event :: union {
	View_Composition_Start_Event,
	View_Composition_End_Event,
	View_Configuration_Changed_Event,
	View_Cursor_State_Changed_Event,
	View_Decorations_Changed_Event,
	View_Flushed_Event,
	View_Focus_Changed_Event,
	View_Language_Configuration_Event,
	View_Line_Mapping_Changed_Event,
	View_Lines_Changed_Event,
	View_Lines_Deleted_Event,
	View_Lines_Inserted_Event,
	View_Reveal_Range_Request_Event,
	View_Scroll_Changed_Event,
	View_Theme_Changed_Event,
	View_Tokens_Changed_Event,
	View_Tokens_Colors_Changed_Event,
	View_Zones_Changed_Event,
}

view_configuration_changed_event_has_changed :: proc(e: View_Configuration_Changed_Event, id: Editor_Option) -> bool {
	return configuration_changed_event_has_changed(e.source, id)
}

// nil means that everything is affected.
view_decorations_changed_event_create :: proc(source: Maybe(Model_Decorations_Changed_Event)) -> View_Decorations_Changed_Event {
	s, ok := source.?
	if !ok do return {true, true, true, true}
	return {s.affects_minimap, s.affects_overview_ruler, s.affects_glyph_margin, s.affects_line_number}
}

view_scroll_changed_event_create :: proc(source: base.Scroll_Event) -> View_Scroll_Changed_Event {
	return {
		scroll_top = source.scroll_top,
		scroll_left = source.scroll_left,
		scroll_width = source.scroll_width,
		scroll_height = source.scroll_height,
		scroll_top_changed = source.scroll_top_changed,
		scroll_left_changed = source.scroll_left_changed,
		scroll_width_changed = source.scroll_width_changed,
		scroll_height_changed = source.scroll_height_changed,
	}
}
