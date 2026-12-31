// Ported from vscode/src/vs/editor/common/textModelEvents.ts (MIT)
//
// Slices and strings inside an event are borrowed for the duration of the call. Who keeps an event clones it.
// `Model_Content_Change` is in mirror_text_model.odin, like upstream.
package editor_common

import "core:slice"
import "hc:base"

Model_Language_Changed_Event :: struct {
	old_language: string,
	new_language: string,
	source:       string,
}

Model_Language_Configuration_Changed_Event :: struct {}

Model_Content_Changed_Event :: struct {
	changes:                         []Model_Content_Change, // ordered from the end of the document to its start
	eol:                             string16, // the new end of line
	version_id:                      int,
	is_undoing:                      bool,
	is_redoing:                      bool,
	is_flush:                        bool, // all decorations were lost, the model got a new value
	is_eol_change:                   bool, // only the end of line changed
	// One per edit that is part of this event, with the number of `changes` it made.
	detailed_reasons:                []^Text_Model_Edit_Source,
	detailed_reasons_change_lengths: []int,
}

Model_Decorations_Changed_Event :: struct {
	affects_minimap:        bool,
	affects_overview_ruler: bool,
	affects_glyph_margin:   bool,
	affects_line_number:    bool,
}

// Both ends inclusive.
Line_Number_Range :: struct {
	from_line_number: int,
	to_line_number:   int,
}

Model_Tokens_Changed_Event :: struct {
	semantic_tokens_applied: bool,
	ranges:                  []Line_Number_Range,
}

Model_Options_Changed_Event :: struct {
	tab_size:             bool,
	indent_size:          bool,
	insert_spaces:        bool,
	trim_auto_whitespace: bool,
}

Raw_Content_Changed_Type :: enum u8 {
	Flush        = 1,
	Line_Changed = 2,
	Lines_Deleted = 3,
	Lines_Inserted = 4,
	EOL_Changed  = 5,
}

// The model was reset to a new value.
Model_Raw_Flush :: struct {}

Fixed_Width_Injected_Text_Range :: struct {
	start_offset: int,
	end_offset:   int,
	width_in_em:  f64,
}

// Text injected into a line. The options are borrowed from the decoration.
Line_Injected_Text :: struct {
	owner_id:    int,
	line_number: int,
	column:      int,
	options:     ^Injected_Text_Options,
	order:       int,
}

// A line has changed inside the model.
Model_Raw_Line_Changed :: struct {
	line_number:           int,
	line_number_post_edit: int,
}

Model_Line_Height_Changed :: struct {
	owner_id:               int,
	decoration_id:          string,
	line_number:            int,
	line_height_multiplier: Maybe(f64), // nil = the custom line height is gone
}

Model_Font_Changed :: struct {
	owner_id:    int,
	line_number: int,
}

Model_Raw_Lines_Deleted :: struct {
	from_line_number:              int,
	to_line_number:                int,
	last_untouched_line_post_edit: int,
}

Model_Raw_Lines_Inserted :: struct {
	from_line_number:           int,
	from_line_number_post_edit: int,
	count:                      int,
}

Model_Raw_EOL_Changed :: struct {}

Model_Raw_Change :: union {
	Model_Raw_Flush,
	Model_Raw_Line_Changed,
	Model_Raw_Lines_Deleted,
	Model_Raw_Lines_Inserted,
	Model_Raw_EOL_Changed,
}

Model_Raw_Content_Changed_Event :: struct {
	changes:             []Model_Raw_Change,
	version_id:          int,
	is_undoing:          bool,
	is_redoing:          bool,
	resulting_selection: []Selection, // nil = not known
}

Model_Injected_Text_Changed_Event :: struct {
	changes: []Model_Raw_Line_Changed,
}

Model_Line_Height_Changed_Event :: struct {
	changes: []Model_Line_Height_Changed,
}

Model_Font_Changed_Event :: struct {
	changes: []Model_Font_Changed,
}

Internal_Model_Content_Change_Event :: struct {
	raw_content_changed_event: Model_Raw_Content_Changed_Event,
	content_changed_event:     Model_Content_Changed_Event,
}

// `InternalModelContentChangeEvent | ModelInjectedTextChangedEvent`
Content_Or_Injected_Text_Changed_Event :: union {
	Internal_Model_Content_Change_Event,
	Model_Injected_Text_Changed_Event,
}

@(private = "file")
occupies_horizontal_space :: proc(options: ^Injected_Text_Options) -> bool {
	return len(options.content) > 0 || (options.width_in_em.? or_else 0) > 0
}

// `injected_texts` must be sorted by column. Owned by the caller, always a new string.
line_injected_text_apply_injected_text :: proc(line_text: string16, injected_texts: []Line_Injected_Text, allocator := context.allocator) -> string16 {
	size := len(line_text)
	for t in injected_texts do size += len(t.options.content)
	out := make([dynamic]u16, 0, size, allocator)
	last := 0
	for t in injected_texts {
		at := clamp(t.column - 1, 0, len(line_text))
		// substring() swaps its arguments if they are in the wrong order.
		append(&out, ..base.text_units(line_text[min(last, at):max(last, at)]))
		last = at
		append(&out, ..base.text_units(t.options.content))
	}
	append(&out, ..base.text_units(line_text[last:]))
	return string16(out[:])
}

// Sorted by line, column and order. The slice is owned by the caller, the options stay with the decorations.
line_injected_text_from_decorations :: proc(decorations: []Model_Decoration, allocator := context.allocator) -> []Line_Injected_Text {
	result := make([dynamic]Line_Injected_Text, 0, len(decorations), allocator)
	for d in decorations {
		if before := d.options.before; before != nil && occupies_horizontal_space(before) {
			append(&result, Line_Injected_Text{d.owner_id, d.range.start_line_number, d.range.start_column, before, 0})
		}
		if after := d.options.after; after != nil && occupies_horizontal_space(after) {
			append(&result, Line_Injected_Text{d.owner_id, d.range.end_line_number, d.range.end_column, after, 1})
		}
	}
	slice.stable_sort_by(result[:], proc(a, b: Line_Injected_Text) -> bool {
		if a.line_number != b.line_number do return a.line_number < b.line_number
		if a.column != b.column do return a.column < b.column
		return a.order < b.order
	})
	return result[:]
}

// Offsets are in the line with injected text applied. Owned by the caller.
line_injected_text_get_fixed_width_injected_text_ranges :: proc(injected_texts: []Line_Injected_Text, allocator := context.allocator) -> []Fixed_Width_Injected_Text_Range {
	result := make([dynamic]Fixed_Width_Injected_Text_Range, allocator)
	injected_text_length := 0
	for t in injected_texts {
		length := len(t.options.content)
		start := t.column - 1 + injected_text_length
		if width, ok := t.options.width_in_em.?; ok do append(&result, Fixed_Width_Injected_Text_Range{start, start + length, width})
		injected_text_length += length
	}
	return result[:]
}

model_raw_lines_inserted_to_line_number :: proc "contextless" (c: Model_Raw_Lines_Inserted) -> int {
	return c.from_line_number + c.count - 1
}

model_raw_lines_inserted_to_line_number_post_edit :: proc "contextless" (c: Model_Raw_Lines_Inserted) -> int {
	return c.from_line_number_post_edit + c.count - 1
}

model_raw_change_type :: proc(change: Model_Raw_Change) -> Raw_Content_Changed_Type {
	switch _ in change {
	case Model_Raw_Flush: return .Flush
	case Model_Raw_Line_Changed: return .Line_Changed
	case Model_Raw_Lines_Deleted: return .Lines_Deleted
	case Model_Raw_Lines_Inserted: return .Lines_Inserted
	case Model_Raw_EOL_Changed: return .EOL_Changed
	}
	unreachable()
}

model_raw_content_changed_event_contains_event :: proc(e: Model_Raw_Content_Changed_Event, type: Raw_Content_Changed_Type) -> bool {
	for change in e.changes do if model_raw_change_type(change) == type do return true
	return false
}

@(private = "file")
line_height_affects_range :: proc(e: Model_Line_Height_Changed_Event, range: Range) -> bool {
	for c in e.changes do if c.line_number >= range.start_line_number && c.line_number <= range.end_line_number do return true
	return false
}

@(private = "file")
line_height_affects_position :: proc(e: Model_Line_Height_Changed_Event, position: Position) -> bool {
	for c in e.changes do if c.line_number == position.line_number do return true
	return false
}

model_line_height_changed_event_affects :: proc {
	line_height_affects_range,
	line_height_affects_position,
}

@(private = "file")
concat :: proc(a, b: []$T, allocator := context.allocator) -> []T {
	out := make([]T, len(a) + len(b), allocator)
	copy(out, a)
	copy(out[len(a):], b)
	return out
}

// Joins two events. The four slices are new and owned by the caller; texts and strings still belong to `a` and `b`.
// Free the slices with internal_model_content_change_event_delete_slices. Like upstream, `resulting_selection` is lost.
internal_model_content_change_event_merge :: proc(a, b: Internal_Model_Content_Change_Event, allocator := context.allocator) -> Internal_Model_Content_Change_Event {
	ra, rb := a.raw_content_changed_event, b.raw_content_changed_event
	ca, cb := a.content_changed_event, b.content_changed_event
	return {
		raw_content_changed_event = {
			changes = concat(ra.changes, rb.changes, allocator),
			version_id = rb.version_id,
			is_undoing = ra.is_undoing || rb.is_undoing,
			is_redoing = ra.is_redoing || rb.is_redoing,
		},
		content_changed_event = {
			changes = concat(ca.changes, cb.changes, allocator),
			eol = cb.eol,
			version_id = cb.version_id,
			is_undoing = ca.is_undoing || cb.is_undoing,
			is_redoing = ca.is_redoing || cb.is_redoing,
			is_flush = ca.is_flush || cb.is_flush,
			is_eol_change = ca.is_eol_change && cb.is_eol_change, // both must be true, listeners skip such edits
			detailed_reasons = concat(ca.detailed_reasons, cb.detailed_reasons, allocator),
			detailed_reasons_change_lengths = concat(ca.detailed_reasons_change_lengths, cb.detailed_reasons_change_lengths, allocator),
		},
	}
}

internal_model_content_change_event_delete_slices :: proc(e: Internal_Model_Content_Change_Event, allocator := context.allocator) {
	delete(e.raw_content_changed_event.changes, allocator)
	delete(e.content_changed_event.changes, allocator)
	delete(e.content_changed_event.detailed_reasons, allocator)
	delete(e.content_changed_event.detailed_reasons_change_lengths, allocator)
}

// A deep copy; free it with model_content_changed_event_destroy.
model_content_changed_event_clone :: proc(e: Model_Content_Changed_Event, allocator := context.allocator) -> Model_Content_Changed_Event {
	out := e
	out.changes = slice.clone(e.changes, allocator)
	for &c in out.changes do c.text = base.text_clone(c.text, allocator)
	out.eol = base.text_clone(e.eol, allocator)
	out.detailed_reasons = slice.clone(e.detailed_reasons, allocator)
	out.detailed_reasons_change_lengths = slice.clone(e.detailed_reasons_change_lengths, allocator)
	return out
}

model_content_changed_event_destroy :: proc(e: Model_Content_Changed_Event, allocator := context.allocator) {
	for c in e.changes do base.text_delete_utf16(c.text, allocator)
	delete(e.changes, allocator)
	base.text_delete_utf16(e.eol, allocator)
	delete(e.detailed_reasons, allocator)
	delete(e.detailed_reasons_change_lengths, allocator)
}
