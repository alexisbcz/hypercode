// Ported from vscode/src/vs/editor/browser/controller/editContext/screenReaderUtils.ts (MIT)
//
// Also has `IScreenReaderContent` of native/screenReaderUtils.ts.
package editor_browser

import "core:fmt"
import "core:strings"
import "core:time"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

// The text for screen readers inside the node of the edit context. All callbacks are required and get `data`.
Screen_Reader_Content :: struct {
	data:                         rawptr,
	dispose:                      proc(data: rawptr),
	on_will_cut:                  proc(data: rawptr), // before cutting
	on_will_paste:                proc(data: rawptr), // before pasting
	on_focus_change:              proc(data: rawptr, focused: bool),
	on_configuration_changed:     proc(data: rawptr, options: ^ec.Computed_Editor_Options),
	// Updates the content, and the selection in it if needed. The selection is in view coordinates.
	update_screen_reader_content: proc(data: rawptr, primary_selection: ec.Selection),
	update_scroll_top:            proc(data: rawptr, primary_selection: ec.Selection),
}

Simple_Screen_Reader_Content_State :: struct {
	value:                          string16,
	selection_start:                int, // the offset where the selection starts inside `value`
	selection_end:                  int, // the offset where the selection ends inside `value`
	selection:                      ec.Selection, // the editor range in view coordinates that matches the selection inside `value`
	start_position_within_editor:   ec.Position, // the position of the start of `value` in the editor
	// The visible line count (wrapped, not necessarily matching \n characters) for the text in `value` before `selection_start`.
	newline_count_before_selection: int,
}

@(private = "file")
get_page_of_line :: proc(line_number, lines_per_page: int) -> int {return (line_number - 1) / lines_per_page}

@(private = "file")
get_range_for_page :: proc(page, lines_per_page: int) -> ec.Range {
	offset := page * lines_per_page
	return ec.range_create(offset + 1, 1, offset + lines_per_page + 1, 1)
}

// `SimplePagedScreenReaderStrategy.fromEditorSelection`. `value` belongs to the caller.
simple_paged_screen_reader_strategy_from_editor_selection :: proc(
	model: ec.Screen_Reader_Simple_Model,
	selection: ec.Selection,
	lines_per_page: int,
	trim_long_text: bool,
	allocator := context.allocator,
) -> Simple_Screen_Reader_Content_State {
	// Cut text to avoid stalling the entire UI
	LIMIT_CHARS :: 500
	ELLIPSIS := [1]u16{0x2026}
	ellipsis := string16(ELLIPSIS[:])
	temp := context.temp_allocator

	selection_start_page := get_page_of_line(selection.start_line_number, lines_per_page)
	selection_start_page_range := get_range_for_page(selection_start_page, lines_per_page)
	selection_end_page := get_page_of_line(selection.end_line_number, lines_per_page)
	selection_end_page_range := get_range_for_page(selection_end_page, lines_per_page)

	pretext_range := ec.range_intersect_ranges(selection_start_page_range, ec.range_create(1, 1, selection.start_line_number, selection.start_column))
	if trim_long_text && model.get_value_length_in_range(model.data, pretext_range, .LF) > LIMIT_CHARS {
		end := ec.range_get_end_position(pretext_range)
		pretext_range = ec.range_from_positions(model.modify_position(model.data, end, -LIMIT_CHARS), end)
	}
	pretext := model.get_value_in_range(model.data, pretext_range, .LF, temp)

	last_line := model.get_line_count(model.data)
	last_line_max_column := model.get_line_max_column(model.data, last_line)
	posttext_range := ec.range_intersect_ranges(
		selection_end_page_range,
		ec.range_create(selection.end_line_number, selection.end_column, last_line, last_line_max_column),
	)
	if trim_long_text && model.get_value_length_in_range(model.data, posttext_range, .LF) > LIMIT_CHARS {
		start := ec.range_get_start_position(posttext_range)
		posttext_range = ec.range_from_positions(start, model.modify_position(model.data, start, LIMIT_CHARS))
	}
	posttext := model.get_value_in_range(model.data, posttext_range, .LF, temp)

	text: string16
	if selection_start_page == selection_end_page || selection_start_page + 1 == selection_end_page {
		// take full selection
		text = model.get_value_in_range(model.data, selection.range, .LF, temp)
	} else {
		selection_range1 := ec.range_intersect_ranges(selection_start_page_range, selection.range)
		selection_range2 := ec.range_intersect_ranges(selection_end_page_range, selection.range)
		text = base.text_concat_utf16(
			temp,
			model.get_value_in_range(model.data, selection_range1, .LF, temp),
			ellipsis,
			model.get_value_in_range(model.data, selection_range2, .LF, temp),
		)
	}
	if trim_long_text && len(text) > 2 * LIMIT_CHARS {
		text = base.text_concat_utf16(temp, text[:LIMIT_CHARS], ellipsis, text[len(text) - LIMIT_CHARS:])
	}

	selection_start := len(pretext)
	selection_end := len(pretext) + len(text)
	if ec.selection_get_direction(selection) == .RTL do selection_start, selection_end = selection_end, selection_start
	return {
		value = base.text_concat_utf16(allocator, pretext, text, posttext),
		selection = selection,
		selection_start = selection_start,
		selection_end = selection_end,
		start_position_within_editor = ec.range_get_start_position(pretext_range),
		newline_count_before_selection = pretext_range.end_line_number - pretext_range.start_line_number,
	}
}

// Looks up the keys that the label of an inaccessible editor mentions. Without it, or before it is set, the label mentions none.
// Borrowed; the application sets it once.
screen_reader_keybinding_service: ^platform.Keybinding_Service

// In the temp allocator, or borrowed from the options.
aria_label_for_screen_reader_content :: proc(options: ^ec.Computed_Editor_Options, keybinding_service: ^platform.Keybinding_Service) -> string {
	if options.accessibility_support != .Disabled do return options.aria_label
	label_of :: proc(s: ^platform.Keybinding_Service, command_id: string) -> string {
		if s == nil do return ""
		keybinding, found := platform.keybinding_service_lookup_keybinding(s, command_id).?
		if !found do return ""
		return keybinding.get_aria_label(keybinding.data, context.temp_allocator).? or_else ""
	}
	EDITOR_NOT_ACCESSIBLE_MESSAGE :: "The editor is not accessible at this time."
	if label := label_of(keybinding_service, "editor.action.toggleScreenReaderAccessibilityMode"); label != "" {
		return fmt.tprintf("%s To enable screen reader optimized mode, use %s", EDITOR_NOT_ACCESSIBLE_MESSAGE, label)
	}
	if label := label_of(keybinding_service, "workbench.action.showCommands"); label != "" {
		return strings.concatenate({EDITOR_NOT_ACCESSIBLE_MESSAGE, " To enable screen reader optimized mode, open the quick pick with ", label, " and run the command Toggle Screen Reader Accessibility Mode, which is currently not triggerable via keyboard."}, context.temp_allocator)
	}
	if label := label_of(keybinding_service, "workbench.action.openGlobalKeybindings"); label != "" {
		return strings.concatenate({EDITOR_NOT_ACCESSIBLE_MESSAGE, " Please assign a keybinding for the command Toggle Screen Reader Accessibility Mode by accessing the keybindings editor with ", label, " and run it."}, context.temp_allocator)
	}
	return EDITOR_NOT_ACCESSIBLE_MESSAGE
}

// Date.now()
@(private)
screen_reader_now :: proc() -> f64 {return f64(time.to_unix_nanoseconds(time.now()) / 1_000_000)}

newlinecount :: proc(text: string16) -> int {
	result := 0
	for c in base.text_units(text) do if c == '\n' do result += 1
	return result
}
