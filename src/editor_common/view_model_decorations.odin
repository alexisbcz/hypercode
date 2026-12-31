// Ported from vscode/src/vs/editor/common/viewModel/viewModelDecorations.ts (MIT)
package editor_common

import "core:mem"

// The decorations of a view model. Results that are "cached" live until the next change of the decorations, the line mapping
// or the viewport.
View_Model_Decorations :: struct {
	editor_id:                   int,
	model:                       ^Text_Model,
	configuration:               ^Editor_Configuration,
	lines:                       View_Model_Lines, // borrowed
	inline_decorations_computer: Inline_Model_Decorations_Computer,
	cached_collection:           Maybe(View_Decorations_Collection),
	cached_view_range:           Range, // valid if cached_collection is set
	cached_arena:                mem.Dynamic_Arena, // backing store of cached_collection
	wider:                       Wider_Range_Model_Decorations,
}

// The model decorations of a model range, from which those of the model ranges inside it are read without querying the model.
// Like the decorations of the last viewport, these are not refreshed when the model moves its tracked ranges, which it does
// without notifying, and which render nothing.
@(private = "file")
Wider_Range_Model_Decorations :: struct {
	valid:                   bool,
	version_id:              int,
	model_range:             Range,
	model_decorations:       []Model_Decoration, // owned
	filter_out_validation:   bool,
	filter_font_decorations: bool,
}

// Must not move afterwards.
view_model_decorations_init :: proc(
	d: ^View_Model_Decorations,
	editor_id: int,
	model: ^Text_Model,
	configuration: ^Editor_Configuration,
	lines: View_Model_Lines,
	coordinates_converter: Coordinates_Converter,
) {
	d^ = {
		editor_id     = editor_id,
		model         = model,
		configuration = configuration,
		lines         = lines,
	}
	mem.dynamic_arena_init(&d.cached_arena, context.allocator, context.allocator, block_size = 32768, out_band_size = 16384)
	inline_model_decorations_computer_init(
		&d.inline_decorations_computer,
		d,
		proc(data: rawptr, view_range: Range, only_minimap, only_margin: bool, allocator: mem.Allocator) -> []Model_Decoration {
			self := (^View_Model_Decorations)(data)
			options := self.configuration.options
			return view_model_lines_get_decorations_in_range(
				self.lines,
				view_range,
				self.editor_id,
				filter_validation_decorations(options),
				filter_font_decorations(options),
				only_minimap,
				only_margin,
				allocator,
			)
		},
		model,
		coordinates_converter,
	)
}

view_model_decorations_destroy :: proc(d: ^View_Model_Decorations) {
	inline_model_decorations_computer_destroy(&d.inline_decorations_computer)
	clear_cached(d)
	mem.dynamic_arena_destroy(&d.cached_arena)
	d^ = {}
}

@(private = "file")
clear_wider :: proc(d: ^View_Model_Decorations) {
	delete(d.wider.model_decorations)
	d.wider = {}
}

@(private = "file")
clear_cached :: proc(d: ^View_Model_Decorations) {
	if d.cached_collection != nil {
		d.cached_collection = nil
		mem.dynamic_arena_reset(&d.cached_arena)
	}
	clear_wider(d)
}

view_model_decorations_reset :: proc(d: ^View_Model_Decorations) {
	inline_model_decorations_computer_reset(&d.inline_decorations_computer)
	clear_cached(d)
}

view_model_decorations_on_model_decorations_changed :: proc(d: ^View_Model_Decorations) {view_model_decorations_reset(d)}
view_model_decorations_on_line_mapping_changed :: proc(d: ^View_Model_Decorations) {view_model_decorations_reset(d)}

// Allocated with `allocator`.
view_model_decorations_get_minimap_decorations_in_range :: proc(
	d: ^View_Model_Decorations,
	range: Range,
	allocator := context.allocator,
) -> []View_Model_Decoration {
	collection := inline_model_decorations_computer_get_decorations(
		&d.inline_decorations_computer,
		range,
		true,
		false,
		context.temp_allocator,
	)
	result := make([]View_Model_Decoration, len(collection.decorations), allocator)
	copy(result, collection.decorations)
	return result
}

// Cached.
view_model_decorations_get_decorations_viewport_data :: proc(d: ^View_Model_Decorations, view_range: Range) -> View_Decorations_Collection {
	if cached, ok := d.cached_collection.?; ok && d.cached_view_range == view_range do return cached
	model_decorations, ok := model_decorations_from_wider_range(d, view_range)

	d.cached_collection = nil
	mem.dynamic_arena_reset(&d.cached_arena)
	allocator := mem.dynamic_arena_allocator(&d.cached_arena)
	collection: View_Decorations_Collection
	if ok {
		collection = inline_model_decorations_computer_get_decorations_from_model_decorations(
			&d.inline_decorations_computer,
			view_range,
			model_decorations,
			allocator,
		)
	} else {
		collection = inline_model_decorations_computer_get_decorations(
			&d.inline_decorations_computer,
			view_range,
			false,
			false,
			allocator,
		)
	}
	d.cached_collection = collection
	d.cached_view_range = view_range
	return collection
}

// Scrolling asks for the decorations of a different viewport on every frame. So when only the viewport moved since the last
// query, this reads the model decorations of a range one viewport height beyond each side of it, and answers the next viewports
// inside that range from them, without querying the model again.
// Returns the model decorations of `view_range` (scratch), or ok = false to read them from the model for exactly `view_range`:
// after decorations or the line mapping changed (typing), so that changes don't pay for the wider range.
@(private = "file")
model_decorations_from_wider_range :: proc(d: ^View_Model_Decorations, view_range: Range) -> (result: []Model_Decoration, ok: bool) {
	model_range := view_model_lines_get_decorations_model_range(d.lines, view_range) or_return
	options := d.configuration.options
	filter_out_validation := filter_validation_decorations(options)
	filter_fonts := filter_font_decorations(options)
	if wider_covers(d, model_range, filter_out_validation, filter_fonts) do return wider_get_decorations_in_range(d, model_range)

	// Something changed since the last query, or the viewport jumped by more than its height.
	if d.cached_collection == nil do return
	previous := d.cached_view_range
	if view_range.start_line_number > previous.end_line_number || view_range.end_line_number < previous.start_line_number do return

	viewport_line_count := view_range.end_line_number - view_range.start_line_number + 1
	start_line_number := max(1, view_range.start_line_number - viewport_line_count)
	end_line_number := min(view_model_lines_get_view_line_count(d.lines), view_range.end_line_number + viewport_line_count)
	wider_view_range := range_create(
		start_line_number,
		view_model_lines_get_view_line_min_column(d.lines, start_line_number),
		end_line_number,
		view_model_lines_get_view_line_max_column(d.lines, end_line_number),
	)
	wider_model_range, wider_ok := view_model_lines_get_decorations_model_range(d.lines, wider_view_range)
	clear_wider(d)
	if !wider_ok || !range_contains_range(wider_model_range, model_range) do return
	d.wider = {
		valid                   = true,
		version_id              = text_model_get_version_id(d.model),
		model_range             = wider_model_range,
		filter_out_validation   = filter_out_validation,
		filter_font_decorations = filter_fonts,
		model_decorations       = view_model_lines_get_decorations_in_range(
			d.lines,
			wider_view_range,
			d.editor_id,
			filter_out_validation,
			filter_fonts,
			false,
			false,
			context.allocator,
		),
	}
	return wider_get_decorations_in_range(d, model_range)
}

// Allocated with `allocator`; use an arena or the temp allocator.
view_model_decorations_get_decorations_on_line :: proc(
	d: ^View_Model_Decorations,
	line_number: int,
	only_minimap_decorations := false,
	only_margin_decorations := false,
	allocator := context.allocator,
) -> View_Decorations_Collection {
	range := Range {
		line_number,
		view_model_lines_get_view_line_min_column(d.lines, line_number),
		line_number,
		view_model_lines_get_view_line_max_column(d.lines, line_number),
	}
	return inline_model_decorations_computer_get_decorations(
		&d.inline_decorations_computer,
		range,
		only_minimap_decorations,
		only_margin_decorations,
		allocator,
	)
}

// Whether these can tell the decorations of `model_range`: the model's text did not change since they were read (edits notify
// decoration changes only after the content change), they were read with the same filters, and `model_range` is inside the range
// they were read for.
@(private = "file")
wider_covers :: proc(d: ^View_Model_Decorations, model_range: Range, filter_out_validation, filter_fonts: bool) -> bool {
	w := &d.wider
	return(
		w.valid &&
		text_model_get_version_id(d.model) == w.version_id &&
		filter_out_validation == w.filter_out_validation &&
		filter_fonts == w.filter_font_decorations &&
		range_contains_range(w.model_range, model_range) \
	)
}

// The decorations that the model returns for `model_range`, which must be covered, in the same order: those that intersect or
// touch it. Scratch memory. ok = false when the model's sources of decorations could disagree on it.
@(private = "file")
wider_get_decorations_in_range :: proc(d: ^View_Model_Decorations, r: Range) -> ([]Model_Decoration, bool) {
	ends_inside_line := r.end_column < text_model_get_line_max_column(d.model, r.end_line_number)
	result := make([dynamic]Model_Decoration, 0, len(d.wider.model_decorations), context.temp_allocator)
	start, end := range_get_start_position(r), range_get_end_position(r)
	for decoration in d.wider.model_decorations {
		decoration_start := range_get_start_position(decoration.range)
		decoration_end := range_get_end_position(decoration.range)
		if position_is_before(end, decoration_start) || position_is_before(decoration_end, start) do continue
		// Bracket pair colorization stops at the first node that reaches the end of the range, so it may leave out a bracket that
		// starts exactly there (at a wrapped line's end).
		if ends_inside_line && decoration_start == end do return nil, false
		// Font token decorations leave out those that end exactly at the start of the range.
		if decoration_end == start && decoration_start != decoration_end do return nil, false
		append(&result, decoration)
	}
	return result[:], true
}
