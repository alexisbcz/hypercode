// Ported from vscode/src/vs/editor/common/viewLayout/lineDecorations.ts (MIT)
package editor_common

import "base:runtime"
import "core:slice"
import "core:strings"
import "hc:base"

Line_Decoration :: struct {
	start_column: int,
	end_column:   int,
	class_name:   string, // borrowed
	type:         Inline_Decoration_Type,
}

line_decoration_equals_arr :: proc(a, b: []Line_Decoration) -> bool {
	return slice.equal(a, b)
}

// The class names are borrowed from `arr`.
line_decoration_extract_wrapped :: proc(
	arr: []Line_Decoration,
	start_offset, end_offset: int,
	allocator := context.allocator,
) -> []Line_Decoration {
	if len(arr) == 0 do return nil
	start_column := start_offset + 1
	end_column := end_offset + 1
	line_length := end_offset - start_offset
	r := make([dynamic]Line_Decoration, 0, len(arr), allocator)
	for dec in arr {
		if dec.end_column <= start_column || dec.start_column >= end_column do continue
		append(
			&r,
			Line_Decoration {
				max(1, dec.start_column - start_column + 1),
				min(line_length + 1, dec.end_column - start_column + 1),
				dec.class_name,
				dec.type,
			},
		)
	}
	return r[:]
}

// The class names are borrowed from `line_decorations`.
line_decoration_filter :: proc(
	line_decorations: []Inline_Decoration,
	line_number, min_line_column, max_line_column: int,
	allocator := context.allocator,
) -> []Line_Decoration {
	if len(line_decorations) == 0 do return nil
	result := make([dynamic]Line_Decoration, 0, len(line_decorations), allocator)
	for d in line_decorations {
		range := d.range
		// Ignore decorations that sit outside this line
		if range.end_line_number < line_number || range.start_line_number > line_number do continue
		// Ignore empty range decorations
		is_empty := range.start_line_number == range.end_line_number && range.start_column == range.end_column
		if is_empty && (d.type == .Regular || d.type == .Regular_Affecting_Letter_Spacing) do continue

		start_column := range.start_line_number == line_number ? range.start_column : min_line_column
		end_column := range.end_line_number == line_number ? range.end_column : max_line_column
		append(&result, Line_Decoration{start_column, end_column, d.inline_class_name, d.type})
	}
	return result[:]
}

// Width_Only, Before, After, Regular, Regular_Affecting_Letter_Spacing.
// Width only decorations come from injected text, which renders before any other decoration.
@(private = "file", rodata)
TYPE_ORDER := [Inline_Decoration_Type]int {
	.Regular                          = 3,
	.Before                           = 1,
	.After                            = 2,
	.Regular_Affecting_Letter_Spacing = 4,
	.Width_Only                       = 0,
}

line_decoration_compare :: proc(a, b: Line_Decoration) -> int {
	if a.start_column != b.start_column do return a.start_column - b.start_column
	if a.end_column != b.end_column do return a.end_column - b.end_column
	if c := TYPE_ORDER[a.type] - TYPE_ORDER[b.type]; c != 0 do return c
	if a.class_name != b.class_name do return base.text_less(a.class_name, b.class_name) ? -1 : 1
	return 0
}

line_decoration_sort :: proc(decorations: []Line_Decoration) {
	slice.stable_sort_by(decorations, proc(a, b: Line_Decoration) -> bool {return line_decoration_compare(a, b) < 0})
}

Decoration_Segment :: struct {
	start_offset: int,
	end_offset:   int, // inclusive
	class_name:   string,
	metadata:     Line_Part_Metadata,
}

@(private = "file")
Stack_Entry :: struct {
	stop_offset: int,
	class_name:  string,
	metadata:    Line_Part_Metadata,
}

@(private = "file")
stack_segment :: proc(stack: []Stack_Entry, start_offset, end_offset: int, allocator: runtime.Allocator) -> Decoration_Segment {
	segment := Decoration_Segment{start_offset, end_offset, stack[0].class_name, stack[0].metadata}
	if len(stack) == 1 do return segment
	size := len(stack) - 1
	for entry in stack do size += len(entry.class_name)
	b := strings.builder_make(0, size, allocator)
	for entry, i in stack {
		if i > 0 do strings.write_byte(&b, ' ')
		strings.write_string(&b, entry.class_name)
		segment.metadata += entry.metadata
	}
	segment.class_name = strings.to_string(b)
	return segment
}

@(private = "file")
stack_consume_lower_than :: proc(
	stack: ^[dynamic]Stack_Entry,
	max_stop_offset, next_start: int,
	result: ^[dynamic]Decoration_Segment,
	allocator: runtime.Allocator,
) -> int {
	next_start_offset := next_start
	for len(stack) > 0 && stack[0].stop_offset < max_stop_offset {
		// Take all equal stopping offsets
		i := 0
		for i + 1 < len(stack) && stack[i].stop_offset == stack[i + 1].stop_offset do i += 1

		// Basically we are consuming the first i + 1 elements of the stack
		stop_offset := stack[i].stop_offset
		append(result, stack_segment(stack[:], next_start_offset, stop_offset, allocator))
		next_start_offset = stop_offset + 1
		remove_range(stack, 0, i + 1)
	}
	if len(stack) > 0 && next_start_offset < max_stop_offset {
		append(result, stack_segment(stack[:], next_start_offset, max_stop_offset - 1, allocator))
		next_start_offset = max_stop_offset
	}
	return next_start_offset
}

@(private = "file")
stack_insert :: proc(stack: ^[dynamic]Stack_Entry, entry: Stack_Entry) {
	if len(stack) == 0 || stack[len(stack) - 1].stop_offset <= entry.stop_offset {
		append(stack, entry)
		return
	}
	for existing, i in stack {
		if existing.stop_offset >= entry.stop_offset {
			inject_at(stack, i, entry)
			return
		}
	}
}

// Normalize line decorations. Overlapping decorations will generate multiple segments.
// `line_decorations` must be sorted. A class name is borrowed from its decoration, or allocated when several are joined;
// use a scratch allocator (the default) unless the segments have to outlive the decorations.
line_decorations_normalizer_normalize :: proc(
	line_content: string16,
	line_decorations: []Line_Decoration,
	allocator := context.temp_allocator,
) -> []Decoration_Segment {
	if len(line_decorations) == 0 do return nil
	result := make([dynamic]Decoration_Segment, 0, len(line_decorations) * 2, allocator)
	stack := make([dynamic]Stack_Entry, 0, 8, context.temp_allocator)
	next_start_offset := 0

	for d in line_decorations {
		start_column := d.start_column
		end_column := d.end_column
		metadata: Line_Part_Metadata
		#partial switch d.type {
		case .Before: metadata = {.Pseudo_Before}
		case .After: metadata = {.Pseudo_After}
		}

		// If the position would end up in the middle of a high-low surrogate pair, we move it to before the pair
		if start_column > 1 && base.is_high_surrogate(base.text_char_code_at(line_content, start_column - 2)) do start_column -= 1
		if end_column > 1 && base.is_high_surrogate(base.text_char_code_at(line_content, end_column - 2)) do end_column -= 1

		current_start_offset := start_column - 1
		current_end_offset := end_column - 2

		next_start_offset = stack_consume_lower_than(&stack, current_start_offset, next_start_offset, &result, allocator)
		if len(stack) == 0 do next_start_offset = current_start_offset
		stack_insert(&stack, {current_end_offset, d.class_name, metadata})
	}

	stack_consume_lower_than(&stack, base.MAX_SAFE_SMALL_INTEGER, next_start_offset, &result, allocator)
	return result[:]
}
