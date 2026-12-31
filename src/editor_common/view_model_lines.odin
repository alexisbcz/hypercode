// Ported from vscode/src/vs/editor/common/viewModel/viewModelLines.ts (MIT)
package editor_common

import "base:runtime"
import "core:slice"
import "hc:base"

// `IViewModelLines`: how the lines of the model map to the lines of the view. The procedures view_model_lines_* work with both.
View_Model_Lines :: union {
	^View_Model_Lines_From_Projected_Model,
	View_Model_Lines_From_Model_As_Is,
}

// Every model line is one view line.
View_Model_Lines_From_Model_As_Is :: struct {
	model: ^Text_Model,
}

// Model lines can be wrapped, hidden and have injected text.
View_Model_Lines_From_Projected_Model :: struct {
	editor_id:                              int,
	model:                                  ^Text_Model,
	valid_model_version_id:                 int,
	dom_line_breaks_computer_factory:       Line_Breaks_Computer_Factory,
	monospace_line_breaks_computer_factory: Line_Breaks_Computer_Factory,
	font_info:                              Font_Info, // strings are borrowed from the configuration
	tab_size:                               int,
	wrapping_column:                        int,
	wrapping_indent:                        Wrapping_Indent,
	word_break:                             Word_Break,
	wrapping_strategy:                      Wrapping_Strategy,
	wrap_on_escaped_line_feeds:             bool,
	use_two_cell_fullwidth_characters:      bool,
	model_line_projections:                 [dynamic]Model_Line_Projection,
	// Reflects the sum of the line counts of all projected model lines.
	projected_model_line_line_counts:       Constant_Time_Prefix_Sum_Computer,
	hidden_areas_decoration_ids:            []string, // the slice is owned, the ids are borrowed from the model
}

// The view events that follow from a changed model line. nil = nothing of that kind.
Model_Line_Changed_Result :: struct {
	line_mapping_changed: bool,
	changed:              Maybe(View_Lines_Changed_Event),
	inserted:             Maybe(View_Lines_Inserted_Event),
	deleted:              Maybe(View_Lines_Deleted_Event),
}

// Release it with view_model_lines_destroy. Factories, model and font strings are borrowed.
view_model_lines_from_projected_model_create :: proc(
	editor_id: int,
	model: ^Text_Model,
	dom_line_breaks_computer_factory, monospace_line_breaks_computer_factory: Line_Breaks_Computer_Factory,
	font_info: Font_Info,
	tab_size: int,
	wrapping_strategy: Wrapping_Strategy,
	wrapping_column: int,
	wrapping_indent: Wrapping_Indent,
	word_break: Word_Break,
	wrap_on_escaped_line_feeds, use_two_cell_fullwidth_characters: bool,
) -> ^View_Model_Lines_From_Projected_Model {
	l := new(View_Model_Lines_From_Projected_Model)
	l^ = {
		editor_id                              = editor_id,
		model                                  = model,
		valid_model_version_id                 = -1,
		dom_line_breaks_computer_factory       = dom_line_breaks_computer_factory,
		monospace_line_breaks_computer_factory = monospace_line_breaks_computer_factory,
		font_info                              = font_info,
		tab_size                               = tab_size,
		wrapping_strategy                      = wrapping_strategy,
		wrapping_column                        = wrapping_column,
		wrapping_indent                        = wrapping_indent,
		word_break                             = word_break,
		wrap_on_escaped_line_feeds             = wrap_on_escaped_line_feeds,
		use_two_cell_fullwidth_characters      = use_two_cell_fullwidth_characters,
	}
	l.model_line_projections.allocator = context.allocator
	construct_lines(l, true, false)
	return l
}

view_model_lines_destroy :: proc(lines: View_Model_Lines) {
	l, ok := lines.(^View_Model_Lines_From_Projected_Model)
	if !ok do return
	replace_hidden_areas_decorations(l, nil)
	delete(l.hidden_areas_decoration_ids)
	for p in l.model_line_projections do if p.data != nil do model_line_projection_data_destroy(p.data)
	delete(l.model_line_projections)
	constant_time_prefix_sum_computer_destroy(&l.projected_model_line_line_counts)
	free(l)
}

// ---------------------------------------------------------------------------------------------------------------------
// Lines from a projected model

@(private = "file")
replace_hidden_areas_decorations :: proc(l: ^View_Model_Lines_From_Projected_Model, decorations: []Model_Delta_Decoration) {
	old := l.hidden_areas_decoration_ids
	if len(old) == 0 && len(decorations) == 0 do return
	l.hidden_areas_decoration_ids = text_model_delta_decorations(l.model, old, decorations)
	delete(old)
}

// Scratch memory, sorted by start.
@(private = "file")
sorted_hidden_areas :: proc(l: ^View_Model_Lines_From_Projected_Model) -> []Range {
	areas := view_model_lines_get_hidden_areas(l, context.temp_allocator)
	slice.stable_sort_by(areas, proc(a, b: Range) -> bool {return range_compare_ranges_using_starts(a, b) < 0})
	return areas
}

@(private = "file")
construct_lines :: proc(l: ^View_Model_Lines_From_Projected_Model, reset_hidden_areas, reuse_previous_line_breaks: bool) {
	if reset_hidden_areas do replace_hidden_areas_decorations(l, nil)

	line_count := text_model_get_line_count(l.model)
	computer := view_model_lines_create_line_breaks_computer(l)
	for i in 0 ..< line_count {
		previous: ^Model_Line_Projection_Data
		if reuse_previous_line_breaks && i < len(l.model_line_projections) do previous = l.model_line_projections[i].data
		computer.add_request(computer.data, i + 1, previous)
	}
	line_breaks := computer.finalize(computer.data)
	defer delete(line_breaks)

	for p, i in l.model_line_projections {
		if p.data == nil do continue
		if i < len(line_breaks) && line_breaks[i] == p.data do continue // reused
		model_line_projection_data_destroy(p.data)
	}

	values := make([]u32, line_count)
	defer delete(values)
	resize(&l.model_line_projections, line_count)
	hidden_areas := sorted_hidden_areas(l)
	area := 0
	for i in 0 ..< line_count {
		line_number := i + 1
		for area < len(hidden_areas) && hidden_areas[area].end_line_number < line_number do area += 1
		is_hidden := area < len(hidden_areas) && hidden_areas[area].start_line_number <= line_number
		line := Model_Line_Projection{line_breaks[i], !is_hidden}
		values[i] = u32(model_line_projection_get_view_line_count(line))
		l.model_line_projections[i] = line
	}

	l.valid_model_version_id = text_model_get_version_id(l.model)
	constant_time_prefix_sum_computer_destroy(&l.projected_model_line_line_counts)
	constant_time_prefix_sum_computer_init(&l.projected_model_line_line_counts, values)
	ensure_at_least_one_visible_line(l)
}

@(private = "file")
ensure_at_least_one_visible_line :: proc(l: ^View_Model_Lines_From_Projected_Model) {
	if view_model_lines_get_view_line_count(l) != 0 || len(l.model_line_projections) == 0 do return
	set_line_visible(l, 0, true)
}

@(private = "file")
set_line_visible :: proc(l: ^View_Model_Lines_From_Projected_Model, index: int, visible: bool) {
	p := &l.model_line_projections[index]
	if p.visible == visible do return
	p.visible = visible
	count := u32(model_line_projection_get_view_line_count(p^))
	constant_time_prefix_sum_computer_set_value(&l.projected_model_line_line_counts, index, count)
}

// The number of view lines before the model line with this index.
@(private = "file")
view_lines_before :: #force_inline proc(l: ^View_Model_Lines_From_Projected_Model, model_line_index: int) -> int {
	return constant_time_prefix_sum_computer_get_prefix_sum(&l.projected_model_line_line_counts, model_line_index)
}

@(private = "file")
to_valid_view_line_number :: proc(l: ^View_Model_Lines_From_Projected_Model, view_line_number: int) -> int {
	return max(1, min(view_line_number, view_model_lines_get_view_line_count(l)))
}

// Represents a view line.
@(private = "file")
View_Line_Info :: struct {
	model_line_number:           int,
	model_line_wrapped_line_idx: int,
}

@(private = "file")
get_view_line_info :: proc(l: ^View_Model_Lines_From_Projected_Model, view_line_number: int) -> (View_Line_Info, Model_Line_Projection) {
	r := constant_time_prefix_sum_computer_get_index_of(
		&l.projected_model_line_line_counts,
		to_valid_view_line_number(l, view_line_number) - 1,
	)
	return {r.index + 1, r.remainder}, l.model_line_projections[r.index]
}

@(private = "file")
min_column_of_view_line :: proc(l: ^View_Model_Lines_From_Projected_Model, info: View_Line_Info) -> int {
	line := l.model_line_projections[info.model_line_number - 1]
	return model_line_projection_get_view_line_min_column(line, l.model, info.model_line_number, info.model_line_wrapped_line_idx)
}

@(private = "file")
max_column_of_view_line :: proc(l: ^View_Model_Lines_From_Projected_Model, info: View_Line_Info) -> int {
	line := l.model_line_projections[info.model_line_number - 1]
	return model_line_projection_get_view_line_max_column(line, l.model, info.model_line_number, info.model_line_wrapped_line_idx)
}

@(private = "file")
convert_view_position_to_model_position :: proc(l: ^View_Model_Lines_From_Projected_Model, view_line_number, view_column: int) -> Position {
	info, line := get_view_line_info(l, view_line_number)
	column := model_line_projection_get_model_column_of_view_position(line, info.model_line_wrapped_line_idx, view_column)
	return text_model_validate_position(l.model, {info.model_line_number, column})
}

@(private = "file")
convert_model_position_to_view_position :: proc(
	l: ^View_Model_Lines_From_Projected_Model,
	model_line_number, model_column: int,
	affinity := Position_Affinity.None,
	allow_zero_line_number := false,
	below_hidden_ranges := false,
) -> Position {
	valid := text_model_validate_position(l.model, {model_line_number, model_column})
	lines := l.model_line_projections[:]
	line_index := valid.line_number - 1
	if below_hidden_ranges {
		for line_index < len(lines) && !lines[line_index].visible do line_index += 1
		// Upstream reads past the end here if the last lines are hidden; use the last visible line then
		if line_index >= len(lines) do return convert_model_position_to_view_position(l, model_line_number, model_column, affinity, allow_zero_line_number)
	} else {
		for line_index > 0 && !lines[line_index].visible do line_index -= 1
	}
	// Could not reach a real line
	if line_index == 0 && !lines[0].visible do return {allow_zero_line_number ? 0 : 1, 1}

	column := valid.column
	if line_index != valid.line_number - 1 {
		column = below_hidden_ranges ? 1 : text_model_get_line_max_column(l.model, line_index + 1)
	}
	return model_line_projection_get_view_position_of_model_position(
		lines[line_index],
		1 + view_lines_before(l, line_index),
		column,
		affinity,
	)
}

@(private = "file")
convert_model_range_to_view_range :: proc(l: ^View_Model_Lines_From_Projected_Model, r: Range, affinity: Position_Affinity) -> Range {
	if range_is_empty(r) {
		return range_from_positions(convert_model_position_to_view_position(l, r.start_line_number, r.start_column, affinity))
	}
	start := convert_model_position_to_view_position(l, r.start_line_number, r.start_column, .Right)
	end := convert_model_position_to_view_position(l, r.end_line_number, r.end_column, .Left)
	return range_from_positions(start, end)
}

@(private = "file")
validate_view_position :: proc(l: ^View_Model_Lines_From_Projected_Model, view: Position, expected: Position) -> Position {
	view_line_number := to_valid_view_line_number(l, view.line_number)
	info, line := get_view_line_info(l, view_line_number)
	column := view.column
	column = max(column, min_column_of_view_line(l, info))
	column = min(column, max_column_of_view_line(l, info))
	model_column := model_line_projection_get_model_column_of_view_position(line, info.model_line_wrapped_line_idx, column)
	if text_model_validate_position(l.model, {info.model_line_number, model_column}) == expected do return {view_line_number, column}
	return convert_model_position_to_view_position(l, expected.line_number, expected.column)
}

@(private = "file")
get_view_line_number_of_model_position :: proc(l: ^View_Model_Lines_From_Projected_Model, model_line_number, model_column: int) -> int {
	line_index := model_line_number - 1
	column := model_column
	if !l.model_line_projections[line_index].visible {
		for line_index > 0 && !l.model_line_projections[line_index].visible do line_index -= 1
		if line_index == 0 && !l.model_line_projections[0].visible do return 1 // Could not reach a real line
		column = text_model_get_line_max_column(l.model, line_index + 1)
	}
	return model_line_projection_get_view_line_number_of_model_position(
		l.model_line_projections[line_index],
		1 + view_lines_before(l, line_index),
		column,
	)
}

// The converter is valid while the lines live.
view_model_lines_create_coordinates_converter :: proc(lines: View_Model_Lines) -> Coordinates_Converter {
	Lines :: View_Model_Lines_From_Projected_Model
	l: ^Lines
	switch v in lines {
	case ^View_Model_Lines_From_Projected_Model: l = v
	case View_Model_Lines_From_Model_As_Is: return identity_coordinates_converter(v.model)
	}
	return {
		data = l,
		convert_view_position_to_model_position = proc(data: rawptr, view_position: Position) -> Position {
			return convert_view_position_to_model_position((^Lines)(data), view_position.line_number, view_position.column)
		},
		convert_view_range_to_model_range = proc(data: rawptr, view_range: Range) -> Range {
			l := (^Lines)(data)
			start := convert_view_position_to_model_position(l, view_range.start_line_number, view_range.start_column)
			end := convert_view_position_to_model_position(l, view_range.end_line_number, view_range.end_column)
			return range_from_positions(start, end)
		},
		validate_view_position = proc(data: rawptr, view_position, expected_model_position: Position) -> Position {
			return validate_view_position((^Lines)(data), view_position, expected_model_position)
		},
		validate_view_range = proc(data: rawptr, view_range, expected_model_range: Range) -> Range {
			l := (^Lines)(data)
			start := validate_view_position(l, range_get_start_position(view_range), range_get_start_position(expected_model_range))
			end := validate_view_position(l, range_get_end_position(view_range), range_get_end_position(expected_model_range))
			return range_from_positions(start, end)
		},
		convert_model_position_to_view_position = proc(
			data: rawptr,
			model_position: Position,
			affinity: Position_Affinity,
			allow_zero_line_number, below_hidden_ranges: bool,
		) -> Position {
			return convert_model_position_to_view_position(
				(^Lines)(data),
				model_position.line_number,
				model_position.column,
				affinity,
				allow_zero_line_number,
				below_hidden_ranges,
			)
		},
		convert_model_range_to_view_range = proc(data: rawptr, model_range: Range, affinity: Position_Affinity) -> Range {
			return convert_model_range_to_view_range((^Lines)(data), model_range, affinity)
		},
		model_position_is_visible = proc(data: rawptr, model_position: Position) -> bool {
			l := (^Lines)(data)
			index := model_position.line_number - 1
			return index >= 0 && index < len(l.model_line_projections) && l.model_line_projections[index].visible
		},
		get_model_line_view_line_count = proc(data: rawptr, model_line_number: int) -> int {
			l := (^Lines)(data)
			if model_line_number < 1 || model_line_number > len(l.model_line_projections) do return 1 // invalid arguments
			return model_line_projection_get_view_line_count(l.model_line_projections[model_line_number - 1])
		},
		get_view_line_number_of_model_position = proc(data: rawptr, model_line_number, model_column: int) -> int {
			return get_view_line_number_of_model_position((^Lines)(data), model_line_number, model_column)
		},
	}
}

// The slice is owned by the caller.
view_model_lines_get_hidden_areas :: proc(lines: View_Model_Lines, allocator := context.allocator) -> []Range {
	l, ok := lines.(^View_Model_Lines_From_Projected_Model)
	if !ok do return nil
	result := make([]Range, len(l.hidden_areas_decoration_ids), allocator)
	for id, i in l.hidden_areas_decoration_ids {
		range, _ := text_model_get_decoration_range(l.model, id)
		result[i] = range
	}
	return result
}

// Returns whether anything changed.
view_model_lines_set_hidden_areas :: proc(lines: View_Model_Lines, ranges: []Range) -> bool {
	l, ok := lines.(^View_Model_Lines_From_Projected_Model)
	if !ok do return false
	new_ranges := normalize_line_ranges(l.model, ranges)

	// This checks if there really was a change
	if slice.equal(new_ranges, sorted_hidden_areas(l)) do return false

	new_decorations := make([]Model_Delta_Decoration, len(new_ranges), context.temp_allocator)
	for r, i in new_ranges do new_decorations[i] = {r, &model_decoration_options_empty}
	replace_hidden_areas_decorations(l, new_decorations)

	area := 0
	has_visible_line := false
	for i in 0 ..< len(l.model_line_projections) {
		line_number := i + 1
		for area < len(new_ranges) && new_ranges[area].end_line_number < line_number do area += 1
		is_hidden := area < len(new_ranges) && new_ranges[area].start_line_number <= line_number
		if !is_hidden do has_visible_line = true
		set_line_visible(l, i, !is_hidden)
	}

	// Cannot have everything be hidden => reveal everything!
	if !has_visible_line do view_model_lines_set_hidden_areas(l, nil)
	return true
}

// Overlapping unsorted ranges become non overlapping sorted ranges. This only considers line information! Columns are ignored.
// Scratch memory.
@(private = "file")
normalize_line_ranges :: proc(model: ^Text_Model, ranges: []Range) -> []Range {
	if len(ranges) == 0 do return nil
	sorted := make([]Range, len(ranges), context.temp_allocator)
	for r, i in ranges do sorted[i] = text_model_validate_range(model, r)
	slice.stable_sort_by(sorted, proc(a, b: Range) -> bool {return range_compare_ranges_using_starts(a, b) < 0})

	count := 0
	current := Range{sorted[0].start_line_number, 1, sorted[0].end_line_number, 1}
	for range in sorted[1:] {
		if range.start_line_number > current.end_line_number + 1 {
			sorted[count] = current
			count += 1
			current = {range.start_line_number, 1, range.end_line_number, 1}
		} else {
			current.end_line_number = max(current.end_line_number, range.end_line_number)
		}
	}
	sorted[count] = current
	return sorted[:count + 1]
}

// Returns whether anything changed.
view_model_lines_set_tab_size :: proc(lines: View_Model_Lines, new_tab_size: int) -> bool {
	l, ok := lines.(^View_Model_Lines_From_Projected_Model)
	if !ok || l.tab_size == new_tab_size do return false
	l.tab_size = new_tab_size
	construct_lines(l, false, false)
	return true
}

// Returns whether anything changed.
view_model_lines_set_wrapping_settings :: proc(
	lines: View_Model_Lines,
	font_info: Font_Info,
	wrapping_strategy: Wrapping_Strategy,
	wrapping_column: int,
	wrapping_indent: Wrapping_Indent,
	word_break: Word_Break,
	use_two_cell_fullwidth_characters: bool,
) -> bool {
	l, ok := lines.(^View_Model_Lines_From_Projected_Model)
	if !ok do return false
	new_font_info := font_info
	others_are_equal :=
		font_info_equals(&l.font_info, &new_font_info) &&
		l.wrapping_strategy == wrapping_strategy &&
		l.wrapping_indent == wrapping_indent &&
		l.word_break == word_break &&
		l.use_two_cell_fullwidth_characters == use_two_cell_fullwidth_characters
	l.font_info = font_info // equal or not: the strings must come from the current configuration
	if others_are_equal && l.wrapping_column == wrapping_column do return false

	l.wrapping_strategy = wrapping_strategy
	l.wrapping_column = wrapping_column
	l.wrapping_indent = wrapping_indent
	l.word_break = word_break
	l.use_two_cell_fullwidth_characters = use_two_cell_fullwidth_characters
	// If only the wrapping column changed, the previous breaks are a good start
	construct_lines(l, false, others_are_equal)
	return true
}

// Without `line_context`, the computer reads the current model. The computer is released by its `finalize`.
view_model_lines_create_line_breaks_computer :: proc(
	lines: View_Model_Lines,
	line_context: Maybe(Line_Breaks_Computer_Context) = nil,
) -> Line_Breaks_Computer {
	l: ^View_Model_Lines_From_Projected_Model
	switch v in lines {
	case ^View_Model_Lines_From_Projected_Model:
		l = v
	case View_Model_Lines_From_Model_As_Is:
		return no_line_breaks_computer_create()
	}
	factory := l.wrapping_strategy == .Advanced ? l.dom_line_breaks_computer_factory : l.monospace_line_breaks_computer_factory
	from_model := Line_Breaks_Computer_Context {
		data = l,
		get_line_content = proc(data: rawptr, line_number: int) -> string16 {
			return text_model_get_line_content((^View_Model_Lines_From_Projected_Model)(data).model, line_number)
		},
		get_line_injected_text = proc(data: rawptr, line_number: int) -> []Line_Injected_Text {
			self := (^View_Model_Lines_From_Projected_Model)(data)
			return text_model_get_line_injected_text(self.model, line_number, self.editor_id, context.temp_allocator)
		},
	}
	return factory.create_line_breaks_computer(
		factory.data,
		line_context.? or_else from_model,
		l.font_info,
		l.tab_size,
		l.wrapping_column,
		l.wrapping_indent,
		l.word_break,
		l.wrap_on_escaped_line_feeds,
		l.use_two_cell_fullwidth_characters,
	)
}

// Finds no breaks.
@(private = "file")
No_Line_Breaks_Computer :: struct {
	count:     int,
	allocator: runtime.Allocator,
}

@(private = "file")
no_line_breaks_computer_create :: proc() -> Line_Breaks_Computer {
	c := new(No_Line_Breaks_Computer)
	c.allocator = context.allocator
	return {
		data = c,
		add_request = proc(data: rawptr, _: int, _: ^Model_Line_Projection_Data) {(^No_Line_Breaks_Computer)(data).count += 1},
		finalize = proc(data: rawptr, allocator := context.allocator) -> []^Model_Line_Projection_Data {
			c := (^No_Line_Breaks_Computer)(data)
			result := make([]^Model_Line_Projection_Data, c.count, allocator)
			free(c, c.allocator)
			return result
		},
	}
}

view_model_lines_on_model_flushed :: proc(lines: View_Model_Lines) {
	if l, ok := lines.(^View_Model_Lines_From_Projected_Model); ok do construct_lines(l, true, false)
}

// Here and below we check for version_id in case the lines were reconstructed in the meantime.
// We don't want to apply stale change events on top of a newer read model state.
@(private = "file")
is_stale :: proc(l: ^View_Model_Lines_From_Projected_Model, version_id: Maybe(int)) -> bool {
	id, ok := version_id.?
	return ok && id <= l.valid_model_version_id
}

view_model_lines_on_model_lines_deleted :: proc(
	lines: View_Model_Lines,
	version_id: Maybe(int),
	from_line_number, to_line_number: int,
) -> Maybe(View_Lines_Deleted_Event) {
	l, ok := lines.(^View_Model_Lines_From_Projected_Model)
	if !ok do return View_Lines_Deleted_Event{from_line_number, to_line_number}
	if version_id == nil || is_stale(l, version_id) do return nil

	output_from := view_lines_before(l, from_line_number - 1) + 1
	output_to := view_lines_before(l, to_line_number)
	for p in l.model_line_projections[from_line_number - 1:to_line_number] {
		if p.data != nil do model_line_projection_data_destroy(p.data)
	}
	remove_range(&l.model_line_projections, from_line_number - 1, to_line_number)
	constant_time_prefix_sum_computer_remove_values(
		&l.projected_model_line_line_counts,
		from_line_number - 1,
		to_line_number - from_line_number + 1,
	)
	return View_Lines_Deleted_Event{output_from, output_to}
}

// Takes over the entries of `line_breaks`, but not the slice.
view_model_lines_on_model_lines_inserted :: proc(
	lines: View_Model_Lines,
	version_id: Maybe(int),
	from_line_number, to_line_number: int,
	line_breaks: []^Model_Line_Projection_Data,
) -> Maybe(View_Lines_Inserted_Event) {
	l, ok := lines.(^View_Model_Lines_From_Projected_Model)
	if !ok do return View_Lines_Inserted_Event{from_line_number, to_line_number}
	if version_id == nil || is_stale(l, version_id) {
		for data in line_breaks do if data != nil do model_line_projection_data_destroy(data)
		return nil
	}

	// cannot use get_hidden_areas because those decorations have already seen the effect of this model change
	is_in_hidden_area := from_line_number > 2 && !l.model_line_projections[from_line_number - 2].visible
	output_from := view_lines_before(l, from_line_number - 1) + 1

	total := 0
	insert_lines := make([]Model_Line_Projection, len(line_breaks), context.temp_allocator)
	insert_values := make([]u32, len(line_breaks), context.temp_allocator)
	for data, i in line_breaks {
		insert_lines[i] = {data, !is_in_hidden_area}
		count := model_line_projection_get_view_line_count(insert_lines[i])
		insert_values[i] = u32(count)
		total += count
	}
	inject_at(&l.model_line_projections, from_line_number - 1, ..insert_lines)
	constant_time_prefix_sum_computer_insert_values(&l.projected_model_line_line_counts, from_line_number - 1, insert_values)
	return View_Lines_Inserted_Event{output_from, output_from + total - 1}
}

// Takes over `line_break_data`.
view_model_lines_on_model_line_changed :: proc(
	lines: View_Model_Lines,
	version_id: Maybe(int),
	line_number: int,
	line_break_data: ^Model_Line_Projection_Data,
) -> (
	result: Model_Line_Changed_Result,
) {
	l, ok := lines.(^View_Model_Lines_From_Projected_Model)
	if !ok {
		result.changed = View_Lines_Changed_Event{line_number, 1}
		return
	}
	line := &l.model_line_projections[line_number - 1]
	if is_stale(l, version_id) {
		if line_break_data != nil && line_break_data != line.data do model_line_projection_data_destroy(line_break_data)
		return
	}

	old_count := model_line_projection_get_view_line_count(line^)
	if line.data != nil && line.data != line_break_data do model_line_projection_data_destroy(line.data)
	line.data = line_break_data
	new_count := model_line_projection_get_view_line_count(line^)

	change_from := view_lines_before(l, line_number - 1) + 1
	common := min(old_count, new_count)
	if common > 0 do result.changed = View_Lines_Changed_Event{change_from, common}
	if old_count > new_count {
		result.deleted = View_Lines_Deleted_Event{change_from + common, change_from + old_count - 1}
		result.line_mapping_changed = true
	} else if old_count < new_count {
		result.inserted = View_Lines_Inserted_Event{change_from + common, change_from + new_count - 1}
		result.line_mapping_changed = true
	}
	constant_time_prefix_sum_computer_set_value(&l.projected_model_line_line_counts, line_number - 1, u32(new_count))
	return
}

view_model_lines_accept_version_id :: proc(lines: View_Model_Lines, version_id: int) {
	l, ok := lines.(^View_Model_Lines_From_Projected_Model)
	if !ok do return
	l.valid_model_version_id = version_id
	ensure_at_least_one_visible_line(l)
}

view_model_lines_get_view_line_count :: proc(lines: View_Model_Lines) -> int {
	switch l in lines {
	case ^View_Model_Lines_From_Projected_Model:
		return constant_time_prefix_sum_computer_get_total_sum(&l.projected_model_line_line_counts)
	case View_Model_Lines_From_Model_As_Is:
		return text_model_get_line_count(l.model)
	}
	return 0
}

view_model_lines_get_active_indent_guide :: proc(
	lines: View_Model_Lines,
	view_line_number, min_line_number, max_line_number: int,
) -> Active_Indent_Guide_Info {
	l, ok := lines.(^View_Model_Lines_From_Projected_Model)
	if !ok do return {view_line_number, view_line_number, 0}

	model_line :: proc(l: ^View_Model_Lines_From_Projected_Model, view_line_number: int) -> int {
		info, _ := get_view_line_info(l, view_line_number)
		return convert_view_position_to_model_position(l, view_line_number, min_column_of_view_line(l, info)).line_number
	}
	result := guides_text_model_part_get_active_indent_guide(
		l.model.guides,
		model_line(l, view_line_number),
		model_line(l, min_line_number),
		model_line(l, max_line_number),
	)
	start := convert_model_position_to_view_position(l, result.start_line_number, 1)
	end := convert_model_position_to_view_position(
		l,
		result.end_line_number,
		text_model_get_line_max_column(l.model, result.end_line_number),
	)
	return {start.line_number, end.line_number, result.indent}
}

// A list of view lines that have a contiguous span in the model.
@(private = "file")
View_Line_Group :: struct {
	start_line_number: int,
	end_line_number:   int,
	view_lines:        [dynamic]View_Line_Info,
}

// Scratch memory. Only the line numbers of upstream's model ranges are used.
@(private = "file")
view_line_infos_grouped_by_model_ranges :: proc(
	l: ^View_Model_Lines_From_Projected_Model,
	view_start_line_number, view_end_line_number: int,
) -> []View_Line_Group {
	start, _ := get_view_line_info(l, view_start_line_number)
	end, _ := get_view_line_info(l, view_end_line_number)
	result := make([dynamic]View_Line_Group, context.temp_allocator)
	group: Maybe(View_Line_Group)
	for model_line in start.model_line_number ..= end.model_line_number {
		line := l.model_line_projections[model_line - 1]
		if !line.visible {
			if g, ok := group.?; ok {
				g.end_line_number = model_line - 1
				append(&result, g)
				group = nil
			}
			continue
		}
		if group == nil {
			new_group := View_Line_Group{start_line_number = model_line}
			new_group.view_lines.allocator = context.temp_allocator
			group = new_group
		}
		start_offset := model_line == start.model_line_number ? start.model_line_wrapped_line_idx : 0
		end_offset :=
			model_line == end.model_line_number \
			? end.model_line_wrapped_line_idx + 1 \
			: model_line_projection_get_view_line_count(line)
		g := &group.?
		for i in start_offset ..< end_offset do append(&g.view_lines, View_Line_Info{model_line, i})
	}
	if g, ok := group.?; ok {
		g.end_line_number = end.model_line_number
		append(&result, g)
	}
	return result[:]
}

// One list for every view line. Everything is allocated with `allocator`; class names are borrowed.
view_model_lines_get_view_lines_bracket_guides :: proc(
	lines: View_Model_Lines,
	view_start_line_number, view_end_line_number: int,
	active_view_position: Maybe(Position),
	options: Bracket_Guide_Options,
	allocator := context.allocator,
) -> [][]Indent_Guide {
	l, ok := lines.(^View_Model_Lines_From_Projected_Model)
	if !ok do return make([][]Indent_Guide, max(0, view_end_line_number - view_start_line_number + 1), allocator)

	model_active_position: Maybe(Position)
	if p, has_active := active_view_position.?; has_active {
		model_active_position = convert_view_position_to_model_position(l, p.line_number, p.column)
	}
	result := make([dynamic][]Indent_Guide, 0, max(0, view_end_line_number - view_start_line_number + 1), allocator)
	for group in view_line_infos_grouped_by_model_ranges(l, view_start_line_number, view_end_line_number) {
		per_model_line := guides_text_model_part_get_lines_bracket_guides(
			l.model.guides,
			group.start_line_number,
			group.end_line_number,
			model_active_position,
			options,
			context.temp_allocator,
		)
		for info in group.view_lines {
			guides := per_model_line[info.model_line_number - group.start_line_number]
			converted := make([dynamic]Indent_Guide, 0, len(guides), allocator)
			for g in guides {
				if guide, visible := bracket_guide_of_view_line(l, info, g); visible do append(&converted, guide)
			}
			append(&result, converted[:])
		}
	}
	return result[:]
}

// visible_columns stay as they are (this is a bug upstream), model columns must be converted to view model columns.
@(private = "file")
bracket_guide_of_view_line :: proc(
	l: ^View_Model_Lines_From_Projected_Model,
	info: View_Line_Info,
	g: Indent_Guide,
) -> (
	guide: Indent_Guide,
	visible: bool,
) {
	line := l.model_line_projections[info.model_line_number - 1]
	wrapped_index := info.model_line_wrapped_line_idx
	if g.for_wrapped_lines_after_column != -1 {
		p := model_line_projection_get_view_position_of_model_position(line, 0, g.for_wrapped_lines_after_column)
		if p.line_number >= wrapped_index do return
	}
	if g.for_wrapped_lines_before_or_at_column != -1 {
		p := model_line_projection_get_view_position_of_model_position(line, 0, g.for_wrapped_lines_before_or_at_column)
		if p.line_number < wrapped_index do return
	}
	horizontal_line, has_horizontal_line := g.horizontal_line.?
	if !has_horizontal_line do return g, true

	column := -1
	if g.column != -1 {
		p := model_line_projection_get_view_position_of_model_position(line, 0, g.column)
		if p.line_number == wrapped_index do column = p.column
		else if p.line_number < wrapped_index do column = min_column_of_view_line(l, info)
		else do return
	}

	end_column: int
	p := model_line_projection_get_view_position_of_model_position(line, 0, horizontal_line.end_column)
	if p.line_number == wrapped_index {
		end_column = convert_model_position_to_view_position(l, info.model_line_number, horizontal_line.end_column).column
	} else if p.line_number < wrapped_index {
		return
	} else {
		// Don't repeat horizontal lines that use visible_column for unrelated lines.
		if g.visible_column != -1 do return
		end_column = max_column_of_view_line(l, info)
	}
	return indent_guide_create(
			g.visible_column,
			column,
			g.class_name,
			Indent_Guide_Horizontal_Line{horizontal_line.top, end_column},
			-1,
			-1,
		),
		true
}

@(private = "file")
Indent_Guide_Repeat_Option :: enum u8 {
	Block_None,
	Block_Subsequent,
	Block_All,
}

// The indent of every view line. Owned by the caller.
view_model_lines_get_view_lines_indent_guides :: proc(
	lines: View_Model_Lines,
	view_start_line_number, view_end_line_number: int,
	allocator := context.allocator,
) -> []int {
	l, ok := lines.(^View_Model_Lines_From_Projected_Model)
	if !ok do return make([]int, max(0, view_end_line_number - view_start_line_number + 1), allocator)

	start_line := to_valid_view_line_number(l, view_start_line_number)
	end_line := to_valid_view_line_number(l, view_end_line_number)
	view_line_count := max(0, end_line - start_line + 1)
	view_indents := make([]int, view_line_count, allocator)
	model_start := convert_view_position_to_model_position(l, start_line, view_model_lines_get_view_line_min_column(l, start_line))
	model_end := convert_view_position_to_model_position(l, end_line, view_model_lines_get_view_line_max_column(l, end_line))

	curr_index := 0
	for from := model_start.line_number; from <= model_end.line_number; from += 1 {
		if !l.model_line_projections[from - 1].visible do continue
		// Ask for as many visible lines as possible at once
		to := from
		for to < model_end.line_number && l.model_line_projections[to].visible do to += 1
		indents := guides_text_model_part_get_lines_indent_guides(l.model.guides, from, to, context.temp_allocator)

		for indent, i in indents {
			model_line := from + i
			line := l.model_line_projections[model_line - 1]
			start_column := model_line == model_start.line_number ? model_start.column : 1
			start_index := model_line_projection_get_view_line_number_of_model_position(line, 0, start_column)
			end_index := model_line_projection_get_view_line_number_of_model_position(
				line,
				0,
				text_model_get_line_max_column(l.model, model_line),
			)
			count := end_index - start_index + 1
			option := Indent_Guide_Repeat_Option.Block_None
			if count > 1 && model_line_projection_get_view_line_min_column(line, l.model, model_line, end_index) == 1 {
				// wrapped lines should block indent guides
				option = start_index == 0 ? .Block_Subsequent : .Block_All
			}
			count = min(view_line_count - curr_index, count)
			for j in 0 ..< count {
				blocked := option == .Block_All || (option == .Block_Subsequent && j >= 1)
				view_indents[curr_index] = blocked ? 0 : indent
				curr_index += 1
			}
		}
		from = to
	}
	return view_indents
}

// Owned by the caller.
view_model_lines_get_view_line_content :: proc(lines: View_Model_Lines, view_line_number: int, allocator := context.allocator) -> string16 {
	switch l in lines {
	case ^View_Model_Lines_From_Projected_Model:
		info, line := get_view_line_info(l, view_line_number)
		return model_line_projection_get_view_line_content(
			line,
			l.model,
			info.model_line_number,
			info.model_line_wrapped_line_idx,
			allocator,
		)
	case View_Model_Lines_From_Model_As_Is:
		return base.text_clone(text_model_get_line_content(l.model, view_line_number), allocator)
	}
	return ""
}

view_model_lines_get_view_line_length :: proc(lines: View_Model_Lines, view_line_number: int) -> int {
	switch l in lines {
	case ^View_Model_Lines_From_Projected_Model:
		info, line := get_view_line_info(l, view_line_number)
		return model_line_projection_get_view_line_length(line, l.model, info.model_line_number, info.model_line_wrapped_line_idx)
	case View_Model_Lines_From_Model_As_Is:
		return text_model_get_line_length(l.model, view_line_number)
	}
	return 0
}

view_model_lines_get_view_line_min_column :: proc(lines: View_Model_Lines, view_line_number: int) -> int {
	switch l in lines {
	case ^View_Model_Lines_From_Projected_Model:
		info, _ := get_view_line_info(l, view_line_number)
		return min_column_of_view_line(l, info)
	case View_Model_Lines_From_Model_As_Is:
		return text_model_get_line_min_column(l.model, view_line_number)
	}
	return 1
}

view_model_lines_get_view_line_max_column :: proc(lines: View_Model_Lines, view_line_number: int) -> int {
	switch l in lines {
	case ^View_Model_Lines_From_Projected_Model:
		info, _ := get_view_line_info(l, view_line_number)
		return max_column_of_view_line(l, info)
	case View_Model_Lines_From_Model_As_Is:
		return text_model_get_line_max_column(l.model, view_line_number)
	}
	return 1
}

view_model_lines_get_view_line_continues_with_wrapped_line :: proc(lines: View_Model_Lines, view_line_number: int) -> bool {
	l, ok := lines.(^View_Model_Lines_From_Projected_Model)
	if !ok do return false
	info, line := get_view_line_info(l, view_line_number)
	return model_line_projection_get_view_line_continues_with_wrapped_line(line, info.model_line_wrapped_line_idx)
}

// Everything in the result is allocated with `allocator`; use an arena or the temp allocator.
view_model_lines_get_view_line_data :: proc(lines: View_Model_Lines, view_line_number: int, allocator := context.allocator) -> View_Line_Data {
	switch l in lines {
	case ^View_Model_Lines_From_Projected_Model:
		info, line := get_view_line_info(l, view_line_number)
		return model_line_projection_get_view_line_data(
			line,
			l.model,
			info.model_line_number,
			info.model_line_wrapped_line_idx,
			view_lines_before(l, info.model_line_number - 1) + 1,
			allocator,
		)
	case View_Model_Lines_From_Model_As_Is:
		return view_line_data_of_model_line(l.model, view_line_number, allocator)
	}
	return {}
}

// nil for the lines that are not needed. Everything is allocated with `allocator`; use an arena or the temp allocator.
view_model_lines_get_view_lines_data :: proc(
	lines: View_Model_Lines,
	view_start_line_number, view_end_line_number: int,
	needed: []bool,
	allocator := context.allocator,
) -> []Maybe(View_Line_Data) {
	line_count := view_model_lines_get_view_line_count(lines)
	start_line := clamp(view_start_line_number, 1, line_count)
	end_line := clamp(view_end_line_number, 1, line_count)
	result := make([]Maybe(View_Line_Data), max(0, end_line - start_line + 1), allocator)

	l, ok := lines.(^View_Model_Lines_From_Projected_Model)
	if !ok {
		model := lines.(View_Model_Lines_From_Model_As_Is).model
		for &data, i in result {
			if i < len(needed) && needed[i] do data = view_line_data_of_model_line(model, start_line + i, allocator)
		}
		return result
	}

	start := constant_time_prefix_sum_computer_get_index_of(&l.projected_model_line_line_counts, start_line - 1)
	view_line_number := start_line
	for index := start.index; index < len(l.model_line_projections) && view_line_number <= end_line; index += 1 {
		line := l.model_line_projections[index]
		if !line.visible do continue
		from := index == start.index ? start.remainder : 0
		count := min(model_line_projection_get_view_line_count(line) - from, end_line - view_line_number + 1)
		model_line_projection_get_view_lines_data(
			line,
			l.model,
			index + 1,
			from,
			count,
			view_lines_before(l, index) + 1,
			view_line_number - start_line,
			needed,
			result,
			allocator,
		)
		view_line_number += count
	}
	return result
}

// The model range from which view_model_lines_get_decorations_in_range reads the decorations of the view range `range`,
// or ok = false if it reads them from several model ranges (when `range` contains hidden lines).
view_model_lines_get_decorations_model_range :: proc(lines: View_Model_Lines, range: Range) -> (model_range: Range, ok: bool) {
	l, is_projected := lines.(^View_Model_Lines_From_Projected_Model)
	if !is_projected do return range, true
	start := convert_view_position_to_model_position(l, range.start_line_number, range.start_column)
	end := convert_view_position_to_model_position(l, range.end_line_number, range.end_column)
	if end.line_number - start.line_number > range.end_line_number - range.start_line_number do return
	// most likely there are no hidden lines => fast path
	// fetch decorations from column 1 to cover the case of wrapped lines that have whole line decorations at column 1
	return range_create(start.line_number, 1, end.line_number, end.column), true
}

// The slice is owned by the caller, its contents are borrowed from the model.
view_model_lines_get_decorations_in_range :: proc(
	lines: View_Model_Lines,
	range: Range,
	owner_id: int,
	filter_out_validation, filter_font_decorations, only_minimap_decorations, only_margin_decorations: bool,
	allocator := context.allocator,
) -> []Model_Decoration {
	model: ^Text_Model
	switch l in lines {
	case ^View_Model_Lines_From_Projected_Model: model = l.model
	case View_Model_Lines_From_Model_As_Is: model = l.model
	}
	if model_range, ok := view_model_lines_get_decorations_model_range(lines, range); ok {
		return text_model_get_decorations_in_range(
			model,
			model_range,
			owner_id,
			filter_out_validation,
			filter_font_decorations,
			only_minimap_decorations,
			only_margin_decorations,
			allocator,
		)
	}

	l := lines.(^View_Model_Lines_From_Projected_Model)
	start := convert_view_position_to_model_position(l, range.start_line_number, range.start_column)
	end := convert_view_position_to_model_position(l, range.end_line_number, range.end_column)
	result := make([dynamic]Model_Decoration, allocator)
	for from := start.line_number; from <= end.line_number; from += 1 {
		if !l.model_line_projections[from - 1].visible do continue
		to := from
		for to < end.line_number && l.model_line_projections[to].visible do to += 1
		request := Range {
			from,
			from == start.line_number ? start.column : 1,
			to,
			to == end.line_number ? end.column : text_model_get_line_max_column(model, to),
		}
		// Like upstream, this does not pass on `only_margin_decorations`
		found := text_model_get_decorations_in_range(
			model,
			request,
			owner_id,
			filter_out_validation,
			filter_font_decorations,
			only_minimap_decorations,
			false,
			context.temp_allocator,
		)
		append(&result, ..found)
		from = to
	}

	slice.stable_sort_by(result[:], proc(a, b: Model_Decoration) -> bool {
		if c := range_compare_ranges_using_starts(a.range, b.range); c != 0 do return c < 0
		return base.text_less(a.id, b.id)
	})

	// Eliminate duplicate decorations that might have intersected our visible ranges multiple times
	count := 0
	for d, i in result {
		if i > 0 && count > 0 && result[count - 1].id == d.id do continue
		result[count] = d
		count += 1
	}
	resize(&result, count)
	return result[:]
}

view_model_lines_get_injected_text_at :: proc(lines: View_Model_Lines, position: Position) -> Maybe(Injected_Text) {
	l, ok := lines.(^View_Model_Lines_From_Projected_Model)
	if !ok do return nil // Identity lines collection does not support injected text.
	info, line := get_view_line_info(l, position.line_number)
	return model_line_projection_get_injected_text_at(line, info.model_line_wrapped_line_idx, position.column)
}

view_model_lines_normalize_position :: proc(lines: View_Model_Lines, position: Position, affinity: Position_Affinity) -> Position {
	switch l in lines {
	case ^View_Model_Lines_From_Projected_Model:
		info, line := get_view_line_info(l, position.line_number)
		return model_line_projection_normalize_position(line, info.model_line_wrapped_line_idx, position, affinity)
	case View_Model_Lines_From_Model_As_Is:
		return text_model_normalize_position(l.model, position, affinity)
	}
	return position
}

// Gets the column at which indentation stops at a given line.
view_model_lines_get_line_indent_column :: proc(lines: View_Model_Lines, line_number: int) -> int {
	switch l in lines {
	case ^View_Model_Lines_From_Projected_Model:
		info, _ := get_view_line_info(l, line_number)
		if info.model_line_wrapped_line_idx == 0 do return text_model_get_line_indent_column(l.model, info.model_line_number)
		// Wrapped lines have no indentation. We deliberately don't handle the case that indentation is wrapped to avoid two view
		// lines reporting indentation for the very same model line.
		return 0
	case View_Model_Lines_From_Model_As_Is:
		return text_model_get_line_indent_column(l.model, line_number)
	}
	return 0
}
