// Ported from vscode/src/vs/editor/common/model/guidesTextModelPart.ts (MIT)
package editor_common

import "base:runtime"
import "core:fmt"
import "core:slice"
import "hc:base"

Guides_Text_Model_Part :: struct {
	using part:             Text_Model_Part,
	text_model:             ^Text_Model,
	language_configuration: ^Language_Configuration_Service,
	allocator:              runtime.Allocator,
}

guides_text_model_part_create :: proc(model: ^Text_Model, language_configuration: ^Language_Configuration_Service, allocator := context.allocator) -> ^Guides_Text_Model_Part {
	g := new(Guides_Text_Model_Part, allocator)
	g^ = {text_model = model, language_configuration = language_configuration, allocator = allocator}
	return g
}

guides_text_model_part_destroy :: proc(g: ^Guides_Text_Model_Part) {
	g.is_disposed = true
	free(g, g.allocator)
}

// -1 for a line with only white space.
@(private = "file")
indent_level :: proc(g: ^Guides_Text_Model_Part, line_index: int) -> int {
	return compute_indent_level(text_model_get_line_content(g.text_model, line_index + 1), g.text_model.options.tab_size)
}

@(private = "file")
is_off_side :: proc(g: ^Guides_Text_Model_Part) -> bool {
	config := language_configuration_service_get_language_configuration(g.language_configuration, text_model_get_language_id(g.text_model))
	return config.folding_rules.off_side
}

@(private = "file")
ceil_div :: proc(a, b: int) -> int {return (a + b - 1) / b}

// The closest line with text above or below a line. index -2 = must be recomputed, -1 = there is none.
@(private = "file")
Content_Line :: struct {
	index:  int,
	indent: int,
}

@(private = "file")
content_line_above :: proc(g: ^Guides_Text_Model_Part, line_number: int) -> Content_Line {
	for i := line_number - 2; i >= 0; i -= 1 do if indent := indent_level(g, i); indent >= 0 do return {i, indent}
	return {-1, -1}
}

@(private = "file")
content_line_below :: proc(g: ^Guides_Text_Model_Part, line_number: int) -> Content_Line {
	for i in line_number ..< text_model_get_line_count(g.text_model) do if indent := indent_level(g, i); indent >= 0 do return {i, indent}
	return {-1, -1}
}

@(private = "file")
indent_level_for_whitespace_line :: proc(g: ^Guides_Text_Model_Part, off_side: bool, above, below: int) -> int {
	indent_size := g.text_model.options.indent_size
	if above == -1 || below == -1 do return 0 // At the top or bottom of the file
	if above < below do return 1 + above / indent_size // we are inside the region above
	if above == below do return ceil_div(below, indent_size) // we are in between two regions
	if off_side do return ceil_div(below, indent_size) // same level as region below
	return 1 + below / indent_size // we are inside the region that ends below
}

// The indentation guide that is highlighted for a line.
guides_text_model_part_get_active_indent_guide :: proc(g: ^Guides_Text_Model_Part, line_number, min_line_number, max_line_number: int) -> Active_Indent_Guide_Info {
	text_model_part_assert_not_disposed(g)
	line_count := text_model_get_line_count(g.text_model)
	assert(line_number >= 1 && line_number <= line_count, "Illegal value for lineNumber")
	off_side := is_off_side(g)
	indent_size := g.text_model.options.indent_size

	Side :: struct {
		above, below: Content_Line,
	}
	UNKNOWN :: Content_Line{-2, -1}
	up, down := Side{UNKNOWN, UNKNOWN}, Side{UNKNOWN, UNKNOWN}

	start_line_number, end_line_number := 0, 0
	go_up, go_down := true, true
	indent, initial_indent := 0, 0

	for distance := 0; go_up || go_down; distance += 1 {
		up_line_number := line_number - distance
		down_line_number := line_number + distance
		if distance > 1 && (up_line_number < 1 || up_line_number < min_line_number) do go_up = false
		if distance > 1 && (down_line_number > line_count || down_line_number > max_line_number) do go_down = false
		if distance > 50000 {
			// stop processing
			go_up, go_down = false, false
		}

		up_line_indent_level := -1
		if go_up && up_line_number >= 1 {
			// compute indent level going up
			if current := indent_level(g, up_line_number - 1); current >= 0 {
				// This line has content (besides whitespace)
				// Use the line's indent
				up.below = {up_line_number - 1, current}
				up_line_indent_level = ceil_div(current, indent_size)
			} else {
				if up.above.index != -1 && (up.above.index == -2 || up.above.index > up_line_number - 1) do up.above = content_line_above(g, up_line_number)
				if up.below.index == -2 do up.below = content_line_below(g, up_line_number)
				up_line_indent_level = indent_level_for_whitespace_line(g, off_side, up.above.indent, up.below.indent)
			}
		}

		down_line_indent_level := -1
		if go_down && down_line_number <= line_count {
			// compute indent level going down
			if current := indent_level(g, down_line_number - 1); current >= 0 {
				down.above = {down_line_number - 1, current}
				down_line_indent_level = ceil_div(current, indent_size)
			} else {
				if down.above.index == -2 do down.above = content_line_above(g, down_line_number)
				if down.below.index != -1 && (down.below.index == -2 || down.below.index < down_line_number - 1) do down.below = content_line_below(g, down_line_number)
				down_line_indent_level = indent_level_for_whitespace_line(g, off_side, down.above.indent, down.below.indent)
			}
		}

		if distance == 0 {
			initial_indent = up_line_indent_level
			continue
		}

		if distance == 1 {
			if down_line_number <= line_count && down_line_indent_level >= 0 && initial_indent + 1 == down_line_indent_level {
				// This is the beginning of a scope, we have special handling here, since we want the
				// child scope indent to be active, not the parent scope
				go_up = false
				start_line_number = down_line_number
				end_line_number = down_line_number
				indent = down_line_indent_level
				continue
			}
			if up_line_number >= 1 && up_line_indent_level >= 0 && up_line_indent_level - 1 == initial_indent {
				// This is the end of a scope, just like above
				go_down = false
				start_line_number = up_line_number
				end_line_number = up_line_number
				indent = up_line_indent_level
				continue
			}
			start_line_number = line_number
			end_line_number = line_number
			indent = initial_indent
			if indent == 0 do return {start_line_number, end_line_number, indent} // No need to continue
		}

		if go_up {
			if up_line_indent_level >= indent do start_line_number = up_line_number
			else do go_up = false
		}
		if go_down {
			if down_line_indent_level >= indent do end_line_number = down_line_number
			else do go_down = false
		}
	}
	return {start_line_number, end_line_number, indent}
}

// The guides of brackets, one list per line, sorted by visible column. Class names are static. Free with
// lines_bracket_guides_destroy.
guides_text_model_part_get_lines_bracket_guides :: proc(
	g: ^Guides_Text_Model_Part,
	start_line_number, end_line_number: int,
	active_position: Maybe(Position),
	options: Bracket_Guide_Options,
	allocator := context.allocator,
) -> [][]Indent_Guide {
	model := g.text_model
	line_count := max(0, end_line_number - start_line_number + 1)
	guides := make([][dynamic]Indent_Guide, line_count)
	defer delete(guides)
	for &list in guides do list.allocator = allocator

	// If requested, this could be made configurable.
	INCLUDE_SINGLE_LINE_PAIRS :: true
	range := Range{start_line_number, 1, end_line_number, text_model_get_line_max_column(model, end_line_number)}
	bracket_pairs := bracket_pairs_text_model_part_get_bracket_pairs_in_range(model.bracket_pairs, range, true)
	defer delete(bracket_pairs)

	active_range: Maybe(Range)
	if active, ok := active_position.?; ok && len(bracket_pairs) > 0 {
		containing := bracket_pairs
		in_window := start_line_number <= active.line_number && active.line_number <= end_line_number
		if !in_window {
			// Does active position intersect with the view port? -> Intersect bracket pairs with activePosition
			containing = bracket_pairs_text_model_part_get_bracket_pairs_in_range(model.bracket_pairs, range_from_positions(active, active), false)
		}
		defer if !in_window do delete(containing)
		#reverse for pair in containing do if range_strict_contains_position(pair.range, active) {
			active_range = pair.range
			break
		}
	}
	independent := model.options.bracket_pair_colorization_options.independent_color_pool_per_bracket_type

	for pair in bracket_pairs {
		/*
			{
				|
			}

			{
				|
			----}

			____{
			|test
			----}

			renderHorizontalEndLineAtTheBottom:
				{
				|
				|x}
				--
			renderHorizontalEndLineAtTheBottom:
			____{
			|test
			| x }
			----
		*/
		closing_range, closed := pair.closing_bracket_range.?
		if !closed do continue
		is_active := active_range != nil && active_range.? == pair.range
		if !is_active && !options.include_inactive do continue

		level := pair.nesting_level_of_equal_bracket_type if independent else pair.nesting_level
		class_name := bracket_pair_guides_class_name(level, options.highlight_active && is_active)
		start := range_get_start_position(pair.opening_bracket_range)
		end := range_get_start_position(closing_range)
		horizontal_guides := options.horizontal_guides == .Enabled || (options.horizontal_guides == .Enabled_For_Active && is_active)

		if pair.range.start_line_number == pair.range.end_line_number {
			if INCLUDE_SINGLE_LINE_PAIRS && horizontal_guides && pair.range.start_line_number >= start_line_number && pair.range.start_line_number <= end_line_number {
				append(
					&guides[pair.range.start_line_number - start_line_number],
					indent_guide_create(-1, pair.opening_bracket_range.end_column, class_name, Indent_Guide_Horizontal_Line{false, end.column}, -1, -1),
				)
			}
			continue
		}

		end_visible_column := visible_column_from_position(g, end)
		start_visible_column := visible_column_from_position(g, start)
		guide_visible_column := min(start_visible_column, end_visible_column, pair.min_visible_column_indentation + 1)

		first_non_ws_index := base.first_non_whitespace_index(text_model_get_line_content(model, closing_range.start_line_number))
		has_text_before_closing_bracket := first_non_ws_index < closing_range.start_column - 1
		render_horizontal_end_line_at_the_bottom := has_text_before_closing_bracket

		visible_guide_start_line_number := max(start.line_number, start_line_number)
		visible_guide_end_line_number := min(end.line_number, end_line_number)
		offset := 1 if render_horizontal_end_line_at_the_bottom else 0
		for l in visible_guide_start_line_number ..< visible_guide_end_line_number + offset {
			append(
				&guides[l - start_line_number],
				indent_guide_create(
					guide_visible_column,
					-1,
					class_name,
					nil,
					start.column if l == start.line_number else -1,
					end.column if l == end.line_number else -1,
				),
			)
		}

		if horizontal_guides {
			if start.line_number >= start_line_number && start_visible_column > guide_visible_column {
				append(
					&guides[start.line_number - start_line_number],
					indent_guide_create(guide_visible_column, -1, class_name, Indent_Guide_Horizontal_Line{false, start.column}, -1, -1),
				)
			}
			if end.line_number <= end_line_number && end_visible_column > guide_visible_column {
				append(
					&guides[end.line_number - start_line_number],
					indent_guide_create(
						guide_visible_column,
						-1,
						class_name,
						Indent_Guide_Horizontal_Line{!render_horizontal_end_line_at_the_bottom, end.column},
						-1,
						-1,
					),
				)
			}
		}
	}

	result := make([][]Indent_Guide, line_count, allocator)
	for &list, i in guides {
		slice.stable_sort_by(list[:], proc(a, b: Indent_Guide) -> bool {return a.visible_column < b.visible_column})
		shrink(&list)
		result[i] = list[:]
	}
	return result
}

lines_bracket_guides_destroy :: proc(guides: [][]Indent_Guide, allocator := context.allocator) {
	for list in guides do delete(list, allocator)
	delete(guides, allocator)
}

@(private = "file")
visible_column_from_position :: proc(g: ^Guides_Text_Model_Part, position: Position) -> int {
	line := text_model_get_line_content(g.text_model, position.line_number)
	return cursor_columns_visible_column_from_column(line, position.column, g.text_model.options.tab_size) + 1
}

// The number of indentation guides of each line. Owned by the caller.
guides_text_model_part_get_lines_indent_guides :: proc(g: ^Guides_Text_Model_Part, start_line_number, end_line_number: int, allocator := context.allocator) -> []int {
	text_model_part_assert_not_disposed(g)
	line_count := text_model_get_line_count(g.text_model)
	assert(start_line_number >= 1 && start_line_number <= line_count, "Illegal value for startLineNumber")
	assert(end_line_number >= 1 && end_line_number <= line_count, "Illegal value for endLineNumber")
	off_side := is_off_side(g)
	indent_size := g.text_model.options.indent_size
	result := make([]int, max(0, end_line_number - start_line_number + 1), allocator)
	above, below := Content_Line{-2, -1}, Content_Line{-2, -1}
	for line_number in start_line_number ..= end_line_number {
		index := line_number - start_line_number
		if current := indent_level(g, line_number - 1); current >= 0 {
			// This line has content (besides whitespace)
			// Use the line's indent
			above = {line_number - 1, current}
			result[index] = ceil_div(current, indent_size)
			continue
		}
		if above.index == -2 do above = content_line_above(g, line_number)
		if below.index != -1 && (below.index == -2 || below.index < line_number - 1) do below = content_line_below(g, line_number)
		result[index] = indent_level_for_whitespace_line(g, off_side, above.indent, below.indent)
	}
	return result
}

BRACKET_PAIR_GUIDES_ACTIVE_CLASS_NAME :: "indent-active"

// Written once per level, live forever.
@(private = "file")
guide_class_names: [BRACKET_COLOR_LEVELS][2]string

// `bracket-indent-guide lvl-<level>`, with ` indent-active` for the active guide. Static.
bracket_pair_guides_class_name :: proc(level: int, active := false) -> string {
	l := level %% BRACKET_COLOR_LEVELS
	name := &guide_class_names[l][1 if active else 0]
	if name^ == "" {
		name^ = fmt.aprintf(
			"bracket-indent-guide lvl-%d%s",
			l,
			" " + BRACKET_PAIR_GUIDES_ACTIVE_CLASS_NAME if active else "",
			allocator = runtime.heap_allocator(),
		)
	}
	return name^
}
