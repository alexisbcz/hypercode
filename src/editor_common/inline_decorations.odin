// Ported from vscode/src/vs/editor/common/viewModel/inlineDecorations.ts (MIT)
package editor_common

import "core:mem"
import "core:strings"

Inline_Decoration_Type :: enum u8 {
	Regular                          = 0,
	Before                           = 1,
	After                            = 2,
	Regular_Affecting_Letter_Spacing = 3,
	// A decoration that covers no character, yet is rendered as an element of its own. Used for injected text that only
	// reserves horizontal space (e.g. an empty content with a `width_in_em`): there is no character to decorate, so the width
	// comes from the decoration's class instead. Unlike Before/After, this is not attached to a surrounding decoration, but the
	// injected content itself.
	Width_Only                       = 4,
}

Inline_Decoration :: struct {
	range:             Range, // in view coordinates
	inline_class_name: string, // borrowed from the decoration options
	type:              Inline_Decoration_Type,
}

// A collection of decorations in a range of lines.
View_Decorations_Collection :: struct {
	decorations:        []View_Model_Decoration, // decorations in the range of lines (ungrouped)
	inline_decorations: [][]Inline_Decoration, // grouped by each line in the range of lines
	has_variable_fonts: []bool, // for each line, whether the decorations affect the fonts
}

Inline_Model_Decorations_Computer :: struct {
	data:                  rawptr,
	// Get model decorations for a view range, allocated with `allocator`.
	get_model_decorations: proc(
		data: rawptr,
		view_range: Range,
		only_minimap_decorations, only_margin_decorations: bool,
		allocator: mem.Allocator,
	) -> []Model_Decoration,
	model:                 ^Text_Model,
	coordinates_converter: Coordinates_Converter,
	decorations_cache:     map[string]View_Model_Decoration, // the ids live in `ids`
	ids:                   mem.Dynamic_Arena,
}

// Must not move afterwards.
inline_model_decorations_computer_init :: proc(
	c: ^Inline_Model_Decorations_Computer,
	data: rawptr,
	get_model_decorations: proc(data: rawptr, view_range: Range, only_minimap, only_margin: bool, allocator: mem.Allocator) -> []Model_Decoration,
	model: ^Text_Model,
	coordinates_converter: Coordinates_Converter,
) {
	c^ = {
		data                  = data,
		get_model_decorations = get_model_decorations,
		model                 = model,
		coordinates_converter = coordinates_converter,
	}
	c.decorations_cache.allocator = context.allocator
	mem.dynamic_arena_init(&c.ids, context.allocator, context.allocator, block_size = 8192, out_band_size = 2048)
}

inline_model_decorations_computer_destroy :: proc(c: ^Inline_Model_Decorations_Computer) {
	delete(c.decorations_cache)
	mem.dynamic_arena_destroy(&c.ids)
	c^ = {}
}

// The inline decorations for a model line number, split by view line number. Allocated with `allocator`.
inline_model_decorations_computer_get_inline_decorations :: proc(
	c: ^Inline_Model_Decorations_Computer,
	model_line_number: int,
	allocator := context.allocator,
) -> [][]Inline_Decoration {
	model_range := Range{model_line_number, 1, model_line_number, text_model_get_line_max_column(c.model, model_line_number)}
	view_range := c.coordinates_converter.convert_model_range_to_view_range(c.coordinates_converter.data, model_range)
	return inline_model_decorations_computer_get_decorations(c, view_range, false, false, allocator).inline_decorations
}

// Everything in the result is allocated with `allocator`; use an arena or the temp allocator.
inline_model_decorations_computer_get_decorations :: proc(
	c: ^Inline_Model_Decorations_Computer,
	view_range: Range,
	only_minimap_decorations, only_margin_decorations: bool,
	allocator := context.allocator,
) -> View_Decorations_Collection {
	model_decorations := c.get_model_decorations(
		c.data,
		view_range,
		only_minimap_decorations,
		only_margin_decorations,
		context.temp_allocator,
	)
	return inline_model_decorations_computer_get_decorations_from_model_decorations(c, view_range, model_decorations, allocator)
}

// Like ..._get_decorations, for the model decorations of `view_range` that the caller has already read.
inline_model_decorations_computer_get_decorations_from_model_decorations :: proc(
	c: ^Inline_Model_Decorations_Computer,
	view_range: Range,
	model_decorations: []Model_Decoration,
	allocator := context.allocator,
) -> View_Decorations_Collection {
	start_line_number := view_range.start_line_number
	end_line_number := view_range.end_line_number
	line_count := max(0, end_line_number - start_line_number + 1)

	decorations := make([dynamic]View_Model_Decoration, 0, len(model_decorations), allocator)
	inline_decorations := make([][dynamic]Inline_Decoration, line_count, context.temp_allocator)
	for &list in inline_decorations do list.allocator = allocator
	has_variable_fonts := make([]bool, line_count, allocator)

	for model_decoration in model_decorations {
		if !is_model_decoration_visible(c.model, model_decoration) do continue
		options := model_decoration.options
		decoration := get_or_create_view_model_decoration(c, model_decoration)
		range := decoration.range
		append(&decorations, decoration)

		if options.inline_class_name != "" {
			type: Inline_Decoration_Type =
				options.inline_class_name_affects_letter_spacing ? .Regular_Affecting_Letter_Spacing : .Regular
			inline_decoration := Inline_Decoration{range, options.inline_class_name, type}
			for j in max(start_line_number, range.start_line_number) ..= min(end_line_number, range.end_line_number) {
				append(&inline_decorations[j - start_line_number], inline_decoration)
				if options.affects_font do has_variable_fonts[j - start_line_number] = true
			}
		}
		if options.before_content_class_name != "" &&
		   start_line_number <= range.start_line_number &&
		   range.start_line_number <= end_line_number {
			i := range.start_line_number - start_line_number
			append(&inline_decorations[i], Inline_Decoration{range_collapse_to_start(range), options.before_content_class_name, .Before})
			if options.affects_font do has_variable_fonts[i] = true
		}
		if options.after_content_class_name != "" &&
		   start_line_number <= range.end_line_number &&
		   range.end_line_number <= end_line_number {
			i := range.end_line_number - start_line_number
			append(&inline_decorations[i], Inline_Decoration{range_collapse_to_end(range), options.after_content_class_name, .After})
			if options.affects_font do has_variable_fonts[i] = true
		}
	}

	result := make([][]Inline_Decoration, line_count, allocator)
	for list, i in inline_decorations do result[i] = list[:]
	return {decorations[:], result, has_variable_fonts}
}

inline_model_decorations_computer_reset :: proc(c: ^Inline_Model_Decorations_Computer) {
	if len(c.decorations_cache) == 0 do return
	clear(&c.decorations_cache)
	mem.dynamic_arena_reset(&c.ids)
}

inline_model_decorations_computer_on_model_decorations_changed :: proc(c: ^Inline_Model_Decorations_Computer) {
	inline_model_decorations_computer_reset(c)
}

inline_model_decorations_computer_on_line_mapping_changed :: proc(c: ^Inline_Model_Decorations_Computer) {
	inline_model_decorations_computer_reset(c)
}

@(private = "file")
get_or_create_view_model_decoration :: proc(c: ^Inline_Model_Decorations_Computer, d: Model_Decoration) -> View_Model_Decoration {
	if cached, ok := c.decorations_cache[d.id]; ok do return cached
	converter := c.coordinates_converter
	view_range: Range
	if d.options.is_whole_line {
		start := converter.convert_model_position_to_view_position(
			converter.data,
			{d.range.start_line_number, 1},
			.Left,
			false,
			true,
		)
		max_column := text_model_get_line_max_column(c.model, d.range.end_line_number)
		end := converter.convert_model_position_to_view_position(
			converter.data,
			{d.range.end_line_number, max_column},
			.Right,
			false,
			false,
		)
		view_range = range_from_positions(start, end)
	} else {
		// For backwards compatibility reasons, we want injected text before any decoration.
		// Thus, move decorations to the right.
		view_range = converter.convert_model_range_to_view_range(converter.data, d.range, .Right)
	}
	result := View_Model_Decoration{view_range, d.options}
	id := strings.clone(d.id, mem.dynamic_arena_allocator(&c.ids))
	c.decorations_cache[id] = result
	return result
}

// Upstream's InjectedTextInlineDecorationsComputer: the inline decorations of the injected texts of a model line, one list for
// each of its view lines. `base_view_line_number` is the view line number of the first one. nil without injected text.
// Allocated with `allocator`; use an arena or the temp allocator.
injected_text_inline_decorations_compute :: proc(
	projection: ^Model_Line_Projection_Data,
	base_view_line_number: int,
	allocator := context.allocator,
) -> [][]Inline_Decoration {
	injection_offsets := projection.injection_offsets
	if injection_offsets == nil do return nil
	break_offsets := projection.break_offsets
	result := make([][]Inline_Decoration, len(break_offsets), allocator)
	total_length_before := 0
	current := 0

	for break_offset, output_line_index in break_offsets {
		list: [dynamic]Inline_Decoration
		list.allocator = allocator
		line_start := output_line_index > 0 ? break_offsets[output_line_index - 1] : 0
		line_end := break_offset
		is_last_output_line := output_line_index == len(break_offsets) - 1

		for current < len(injection_offsets) {
			options := projection.injection_options[current]
			length := len(options.content)
			text_start := injection_offsets[current] + total_length_before
			text_end := text_start + length
			is_width_only := length == 0 && options.width_in_em != nil
			is_at_internal_wrap_boundary := text_start == line_end && !is_last_output_line

			// Injected text only starts in later wrapped lines.
			if text_start > line_end || (is_width_only && is_at_internal_wrap_boundary) do break

			is_in_line := line_start < text_end
			if is_width_only do is_in_line = line_start <= text_start && (text_start < line_end || is_last_output_line)
			// Injected text ends after or in this line (but also starts in or before this line).
			if is_in_line && options.inline_class_name != "" {
				offset := output_line_index > 0 ? projection.wrapped_text_indent_length : 0
				start := offset + max(text_start - line_start, 0)
				end := offset + min(text_end - line_start, line_end - line_start)
				if start != end || is_width_only {
					line_number := base_view_line_number + output_line_index
					type := Inline_Decoration_Type.Regular
					if is_width_only do type = .Width_Only
					else if options.inline_class_name_affects_letter_spacing do type = .Regular_Affecting_Letter_Spacing
					append(
						&list,
						Inline_Decoration{range_create(line_number, start + 1, line_number, end + 1), options.inline_class_name, type},
					)
				}
			}
			if text_end > line_end do break // injected text breaks into next line, process it again
			total_length_before += length
			current += 1
		}
		result[output_line_index] = list[:]
	}
	return result
}
