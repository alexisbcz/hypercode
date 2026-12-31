// Ported from vscode/src/vs/editor/common/viewLayout/linesLayout.ts (MIT)
package editor_common

import "core:fmt"
import "core:mem"
import "core:slice"
import "hc:base"

@(private = "file")
Layout_Whitespace :: struct {
	id:                string, // lives in Lines_Layout.ids
	after_line_number: int,
	ordinal:           int,
	height:            int,
	min_width:         int,
	prefix_sum:        int,
}

@(private = "file")
Whitespace_Change :: struct {
	id:                    string,
	new_after_line_number: int,
	new_height:            int,
}

@(private = "file")
instance_count: int

// Layouting of objects that take vertical space (by having a height) and push down other objects.
//
// These objects are basically either text (lines) or spaces between those lines (whitespaces).
// This provides commodity operations for working with lines that contain whitespace that pushes lines lower (vertically).
Lines_Layout :: struct {
	instance_id:            u8,
	last_whitespace_id:     int,
	ids:                    mem.Dynamic_Arena, // whitespace ids stay valid until the layout is destroyed
	inserts:                [dynamic]Layout_Whitespace,
	changes:                [dynamic]Whitespace_Change,
	removes:                [dynamic]string,
	whitespaces:            [dynamic]Layout_Whitespace,
	prefix_sum_valid_index: int,
	min_width:              int,
	line_count:             int,
	padding_top:            int,
	padding_bottom:         int,
	line_heights_manager:   Line_Heights_Manager,
	had_a_change:           bool,
}

// Initializes in place; the layout must not move afterwards. Release it with lines_layout_destroy.
lines_layout_init :: proc(
	l: ^Lines_Layout,
	line_count, default_line_height, padding_top, padding_bottom: int,
	custom_line_height_data: []Custom_Line_Height_Data,
) {
	allocator := context.allocator
	instance_count += 1
	l^ = {
		instance_id            = base.single_letter_hash(instance_count),
		prefix_sum_valid_index = -1,
		min_width              = -1, // marker for not being computed
		line_count             = line_count,
		padding_top            = padding_top,
		padding_bottom         = padding_bottom,
	}
	mem.dynamic_arena_init(&l.ids, allocator, allocator, block_size = 4096, out_band_size = 1024)
	l.inserts.allocator = allocator
	l.changes.allocator = allocator
	l.removes.allocator = allocator
	l.whitespaces.allocator = allocator
	line_heights_manager_init(&l.line_heights_manager, default_line_height, custom_line_height_data)
}

lines_layout_destroy :: proc(l: ^Lines_Layout) {
	line_heights_manager_destroy(&l.line_heights_manager)
	delete(l.inserts)
	delete(l.changes)
	delete(l.removes)
	delete(l.whitespaces)
	mem.dynamic_arena_destroy(&l.ids)
	l^ = {}
}

// Find the insertion index for a new value inside a sorted array of values.
// If the value is already present in the sorted array, the insertion index will be after the already existing value.
@(private = "file")
find_insertion_index :: proc(arr: []Layout_Whitespace, after_line_number, ordinal: int) -> int {
	low, high := 0, len(arr)
	for low < high {
		mid := (low + high) / 2
		before: bool
		if after_line_number == arr[mid].after_line_number do before = ordinal < arr[mid].ordinal
		else do before = after_line_number < arr[mid].after_line_number
		if before do high = mid
		else do low = mid + 1
	}
	return low
}

// Change the height of a line in pixels.
lines_layout_set_default_line_height :: proc(l: ^Lines_Layout, line_height: int) {
	l.line_heights_manager.default_line_height = line_height
}

// Changes the padding used to calculate vertical offsets.
lines_layout_set_padding :: proc(l: ^Lines_Layout, padding_top, padding_bottom: int) {
	l.padding_top = padding_top
	l.padding_bottom = padding_bottom
}

// Set the number of lines.
lines_layout_on_flushed :: proc(l: ^Lines_Layout, line_count: int, custom_line_height_data: []Custom_Line_Height_Data) {
	l.line_count = line_count
	line_heights_manager_reset(&l.line_heights_manager, custom_line_height_data)
}

// The accessor is only valid during the callback. Returns whether anything changed.
lines_layout_change_line_heights :: proc(
	l: ^Lines_Layout,
	data: rawptr,
	callback: proc(data: rawptr, accessor: ^Line_Height_Change_Accessor),
) -> bool {
	outer := l.had_a_change
	l.had_a_change = false
	accessor := Line_Height_Change_Accessor {
		data = l,
		insert_or_change_custom_line_height = proc(
			layout: rawptr,
			decoration_id: string,
			start_line_number, end_line_number: int,
			line_height: f64,
		) {
			l := (^Lines_Layout)(layout)
			l.had_a_change = true
			line_heights_manager_insert_or_change_custom_line_height(
				&l.line_heights_manager,
				decoration_id,
				start_line_number,
				end_line_number,
				line_height,
			)
		},
		remove_custom_line_height = proc(layout: rawptr, decoration_id: string) {
			l := (^Lines_Layout)(layout)
			l.had_a_change = true
			line_heights_manager_remove_custom_line_height(&l.line_heights_manager, decoration_id)
		},
	}
	callback(data, &accessor)
	had_a_change := l.had_a_change
	l.had_a_change = outer
	return had_a_change
}

// The accessor is only valid during the callback; the ids it returns stay valid until the layout is destroyed.
// Returns whether anything changed.
lines_layout_change_whitespace :: proc(
	l: ^Lines_Layout,
	data: rawptr,
	callback: proc(data: rawptr, accessor: ^Whitespace_Change_Accessor),
) -> bool {
	outer := l.had_a_change
	l.had_a_change = false
	accessor := Whitespace_Change_Accessor {
		data = l,
		insert_whitespace = proc(layout: rawptr, after_line_number, ordinal: int, height_in_px, min_width: f64) -> string {
			l := (^Lines_Layout)(layout)
			l.had_a_change = true
			l.last_whitespace_id += 1
			buf: [32]u8
			text := fmt.bprintf(buf[:], "%c%d", rune(l.instance_id), l.last_whitespace_id)
			id, _ := mem.dynamic_arena_alloc_bytes(&l.ids, len(text))
			copy(id, text)
			append(
				&l.inserts,
				Layout_Whitespace {
					id = string(id),
					after_line_number = after_line_number,
					ordinal = ordinal,
					height = int(height_in_px),
					min_width = int(min_width),
				},
			)
			return string(id)
		},
		change_one_whitespace = proc(layout: rawptr, id: string, new_after_line_number: int, new_height: f64) {
			l := (^Lines_Layout)(layout)
			l.had_a_change = true
			append(&l.changes, Whitespace_Change{id, new_after_line_number, int(new_height)})
		},
		remove_whitespace = proc(layout: rawptr, id: string) {
			l := (^Lines_Layout)(layout)
			l.had_a_change = true
			append(&l.removes, id)
		},
	}
	callback(data, &accessor)
	commit_pending_changes(l)
	had_a_change := l.had_a_change
	l.had_a_change = outer
	return had_a_change
}

@(private = "file")
commit_pending_changes :: proc(l: ^Lines_Layout) {
	total := len(l.inserts) + len(l.changes) + len(l.removes)
	if total == 0 do return
	defer {
		clear(&l.inserts)
		clear(&l.changes)
		clear(&l.removes)
	}

	if len(l.inserts) > 0 || len(l.removes) > 0 do l.min_width = -1 // marker for not being computed

	if total == 1 {
		// when only one thing happened, handle it "delicately"
		for whitespace in l.inserts do insert_whitespace(l, whitespace)
		for change in l.changes do change_one_whitespace(l, change)
		for id in l.removes {
			if index := find_whitespace_index(l, id); index != -1 do remove_whitespace(l, index)
		}
		return
	}

	// simply rebuild the entire datastructure
	to_remove := make(map[string]struct{}, len(l.removes), context.temp_allocator)
	for id in l.removes do to_remove[id] = {}
	to_change := make(map[string]Whitespace_Change, len(l.changes), context.temp_allocator)
	for change in l.changes do to_change[change.id] = change

	append(&l.whitespaces, ..l.inserts[:])
	write := 0
	for whitespace in l.whitespaces {
		if whitespace.id in to_remove do continue
		w := whitespace
		if change, ok := to_change[w.id]; ok {
			w.after_line_number = change.new_after_line_number
			w.height = change.new_height
		}
		l.whitespaces[write] = w
		write += 1
	}
	resize(&l.whitespaces, write)
	slice.stable_sort_by(l.whitespaces[:], proc(a, b: Layout_Whitespace) -> bool {
		if a.after_line_number == b.after_line_number do return a.ordinal < b.ordinal
		return a.after_line_number < b.after_line_number
	})
	l.prefix_sum_valid_index = -1
}

@(private = "file")
insert_whitespace :: proc(l: ^Lines_Layout, whitespace: Layout_Whitespace) {
	index := find_insertion_index(l.whitespaces[:], whitespace.after_line_number, whitespace.ordinal)
	inject_at(&l.whitespaces, index, whitespace)
	l.prefix_sum_valid_index = min(l.prefix_sum_valid_index, index - 1)
}

@(private = "file")
find_whitespace_index :: proc(l: ^Lines_Layout, id: string) -> int {
	for whitespace, i in l.whitespaces do if whitespace.id == id do return i
	return -1
}

@(private = "file")
change_one_whitespace :: proc(l: ^Lines_Layout, change: Whitespace_Change) {
	index := find_whitespace_index(l, change.id)
	if index == -1 do return
	if l.whitespaces[index].height != change.new_height {
		l.whitespaces[index].height = change.new_height
		l.prefix_sum_valid_index = min(l.prefix_sum_valid_index, index - 1)
	}
	if l.whitespaces[index].after_line_number != change.new_after_line_number {
		// Since changing `after_line_number` can trigger a reordering, remove this whitespace and add it again
		whitespace := l.whitespaces[index]
		remove_whitespace(l, index)
		whitespace.after_line_number = change.new_after_line_number
		insert_whitespace(l, whitespace)
	}
}

@(private = "file")
remove_whitespace :: proc(l: ^Lines_Layout, index: int) {
	ordered_remove(&l.whitespaces, index)
	l.prefix_sum_valid_index = min(l.prefix_sum_valid_index, index - 1)
}

// Notify the layouter that lines have been deleted (a continuous zone of lines, both ends inclusive).
lines_layout_on_lines_deleted :: proc(l: ^Lines_Layout, from_line_number, to_line_number: int) {
	count := to_line_number - from_line_number + 1
	l.line_count -= count
	for &whitespace in l.whitespaces {
		after := whitespace.after_line_number
		if from_line_number <= after && after <= to_line_number {
			// The line this whitespace was after has been deleted
			//  => move whitespace to before first deleted line
			whitespace.after_line_number = from_line_number - 1
		} else if after > to_line_number {
			// The line this whitespace was after has been moved up
			//  => move whitespace up
			whitespace.after_line_number -= count
		}
	}
	line_heights_manager_on_lines_deleted(&l.line_heights_manager, from_line_number, to_line_number)
}

// Notify the layouter that lines have been inserted (a continuous zone of lines, both ends inclusive).
lines_layout_on_lines_inserted :: proc(l: ^Lines_Layout, from_line_number, to_line_number: int) {
	count := to_line_number - from_line_number + 1
	l.line_count += count
	for &whitespace in l.whitespaces {
		if from_line_number <= whitespace.after_line_number do whitespace.after_line_number += count
	}
	line_heights_manager_on_lines_inserted(&l.line_heights_manager, from_line_number, to_line_number)
}

// Get the sum of all the whitespaces.
lines_layout_get_whitespaces_total_height :: proc(l: ^Lines_Layout) -> int {
	if len(l.whitespaces) == 0 do return 0
	return lines_layout_get_whitespaces_accumulated_height(l, len(l.whitespaces) - 1)
}

// Return the sum of the heights of the whitespaces at [0..index], including the one at `index`.
lines_layout_get_whitespaces_accumulated_height :: proc(l: ^Lines_Layout, index: int) -> int {
	start_index := max(0, l.prefix_sum_valid_index + 1)
	if start_index == 0 {
		l.whitespaces[0].prefix_sum = l.whitespaces[0].height
		start_index += 1
	}
	for i in start_index ..= index {
		l.whitespaces[i].prefix_sum = l.whitespaces[i - 1].prefix_sum + l.whitespaces[i].height
	}
	l.prefix_sum_valid_index = max(l.prefix_sum_valid_index, index)
	return l.whitespaces[index].prefix_sum
}

// Get the sum of heights for all objects.
lines_layout_get_lines_total_height :: proc(l: ^Lines_Layout) -> int {
	lines_height := line_heights_manager_get_accumulated_line_heights_including_line_number(&l.line_heights_manager, l.line_count)
	return lines_height + lines_layout_get_whitespaces_total_height(l) + l.padding_top + l.padding_bottom
}

// Returns the accumulated height of whitespaces before the given line number.
lines_layout_get_whitespace_accumulated_height_before_line_number :: proc(l: ^Lines_Layout, line_number: int) -> int {
	last := find_last_whitespace_before_line_number(l, line_number)
	return last == -1 ? 0 : lines_layout_get_whitespaces_accumulated_height(l, last)
}

@(private = "file")
find_last_whitespace_before_line_number :: proc(l: ^Lines_Layout, line_number: int) -> int {
	low, high := 0, len(l.whitespaces) - 1
	for low <= high {
		mid := low + (high - low) / 2
		if l.whitespaces[mid].after_line_number < line_number {
			if mid + 1 >= len(l.whitespaces) || l.whitespaces[mid + 1].after_line_number >= line_number do return mid
			low = mid + 1
		} else {
			high = mid - 1
		}
	}
	return -1
}

// The index of the first whitespace with `after_line_number` >= `line_number` or -1 if no whitespace is found.
lines_layout_get_first_whitespace_index_after_line_number :: proc(l: ^Lines_Layout, line_number: int) -> int {
	first := find_last_whitespace_before_line_number(l, line_number) + 1
	return first < len(l.whitespaces) ? first : -1
}

// Get the vertical offset (the sum of heights for all objects above) a certain line number.
lines_layout_get_vertical_offset_for_line_number :: proc(l: ^Lines_Layout, line_number: int, include_view_zones := false) -> int {
	previous_lines_height := 0
	if line_number > 1 {
		previous_lines_height = line_heights_manager_get_accumulated_line_heights_including_line_number(
			&l.line_heights_manager,
			line_number - 1,
		)
	}
	before := line_number - (include_view_zones ? 1 : 0)
	return previous_lines_height + lines_layout_get_whitespace_accumulated_height_before_line_number(l, before) + l.padding_top
}

lines_layout_get_line_height_for_line_number :: proc(l: ^Lines_Layout, line_number: int) -> int {
	return line_heights_manager_height_for_line_number(&l.line_heights_manager, line_number)
}

// The lines with a custom height, in order. Borrowed until the heights change.
lines_layout_get_custom_line_heights :: proc(l: ^Lines_Layout) -> []Custom_Line_Height {
	return line_heights_manager_get_custom_line_heights(&l.line_heights_manager)
}

// Get the vertical offset of the bottom of a line.
lines_layout_get_vertical_offset_after_line_number :: proc(l: ^Lines_Layout, line_number: int, include_view_zones := false) -> int {
	previous_lines_height := line_heights_manager_get_accumulated_line_heights_including_line_number(
		&l.line_heights_manager,
		line_number,
	)
	before := line_number + (include_view_zones ? 1 : 0)
	return previous_lines_height + lines_layout_get_whitespace_accumulated_height_before_line_number(l, before) + l.padding_top
}

// Returns if there is any whitespace in the document.
lines_layout_has_whitespace :: proc(l: ^Lines_Layout) -> bool {return len(l.whitespaces) > 0}

// The maximum min width for all whitespaces.
lines_layout_get_whitespace_min_width :: proc(l: ^Lines_Layout) -> int {
	if l.min_width == -1 {
		min_width := 0
		for whitespace in l.whitespaces do min_width = max(min_width, whitespace.min_width)
		l.min_width = min_width
	}
	return l.min_width
}

// Check if `vertical_offset` is below all lines.
lines_layout_is_after_lines :: proc(l: ^Lines_Layout, vertical_offset: f64) -> bool {
	return vertical_offset > f64(lines_layout_get_lines_total_height(l))
}

lines_layout_is_in_top_padding :: proc(l: ^Lines_Layout, vertical_offset: f64) -> bool {
	return l.padding_top != 0 && vertical_offset < f64(l.padding_top)
}

lines_layout_is_in_bottom_padding :: proc(l: ^Lines_Layout, vertical_offset: f64) -> bool {
	return l.padding_bottom != 0 && vertical_offset >= f64(lines_layout_get_lines_total_height(l) - l.padding_bottom)
}

// Find the first line number that is at or after vertical offset `at`.
// i.e. if get_vertical_offset_for_line(line) is x and get_vertical_offset_for_line(line + 1) is y, then
// get_line_number_at_or_after_vertical_offset(i) = line, x <= i < y.
lines_layout_get_line_number_at_or_after_vertical_offset :: proc(l: ^Lines_Layout, at: f64) -> int {
	vertical_offset := int(at)
	if vertical_offset < 0 do return 1

	min_line_number, max_line_number := 1, l.line_count
	for min_line_number < max_line_number {
		mid := (min_line_number + max_line_number) / 2
		line_height := lines_layout_get_line_height_for_line_number(l, mid)
		top := lines_layout_get_vertical_offset_for_line_number(l, mid)
		if vertical_offset >= top + line_height {
			// vertical offset is after mid line number
			min_line_number = mid + 1
		} else if vertical_offset >= top {
			return mid // Hit
		} else {
			// vertical offset is before mid line number, but mid line number could still be what we're searching for
			max_line_number = mid
		}
	}
	return min(min_line_number, l.line_count)
}

// Get all the lines and their relative vertical offsets that are positioned between two vertical offsets.
// `relative_vertical_offset` of the result is allocated with `allocator`.
lines_layout_get_lines_viewport_data :: proc(
	l: ^Lines_Layout,
	from, to: f64,
	allocator := context.allocator,
) -> Partial_View_Lines_Viewport_Data {
	vertical_offset1 := int(from)
	vertical_offset2 := int(to)
	default_line_height := l.line_heights_manager.default_line_height

	// Find first line number
	// We don't live in a perfect world, so the line number might start before or after vertical_offset1
	start_line_number := lines_layout_get_line_number_at_or_after_vertical_offset(l, from)
	start_line_number_vertical_offset := lines_layout_get_vertical_offset_for_line_number(l, start_line_number)
	end_line_number := l.line_count

	// Also keep track of what whitespace we've got
	whitespace_index := lines_layout_get_first_whitespace_index_after_line_number(l, start_line_number)
	if whitespace_index == -1 do whitespace_index = len(l.whitespaces)

	current_vertical_offset := start_line_number_vertical_offset
	current_line_relative_offset := current_vertical_offset

	// Every 500k pixels bring numbers down
	STEP_SIZE :: 500000
	big_numbers_delta := 0
	if start_line_number_vertical_offset >= STEP_SIZE {
		// Compute a delta that guarantees that lines are positioned at `line_height` increments
		big_numbers_delta = start_line_number_vertical_offset / STEP_SIZE * STEP_SIZE
		if default_line_height > 0 do big_numbers_delta = big_numbers_delta / default_line_height * default_line_height
		current_line_relative_offset -= big_numbers_delta
	}

	expected_lines := 16
	if default_line_height > 0 do expected_lines = clamp((vertical_offset2 - vertical_offset1) / default_line_height + 2, 1, 1024)
	lines_offsets := make([dynamic]f64, 0, expected_lines, allocator)

	vertical_center := f64(vertical_offset1) + f64(vertical_offset2 - vertical_offset1) / 2
	centered_line_number := -1

	// Figure out how far the lines go
	for line_number in start_line_number ..= l.line_count {
		line_height := lines_layout_get_line_height_for_line_number(l, line_number)
		if centered_line_number == -1 {
			top := f64(current_vertical_offset)
			bottom := f64(current_vertical_offset + line_height)
			if (top <= vertical_center && vertical_center < bottom) || top > vertical_center do centered_line_number = line_number
		}

		// Count current line height in the vertical offsets
		current_vertical_offset += line_height
		append(&lines_offsets, f64(current_line_relative_offset))

		// Next line starts immediately after this one
		current_line_relative_offset += line_height
		for whitespace_index < len(l.whitespaces) && l.whitespaces[whitespace_index].after_line_number == line_number {
			// Push down next line with the height of the current whitespace
			current_line_relative_offset += l.whitespaces[whitespace_index].height
			current_vertical_offset += l.whitespaces[whitespace_index].height
			whitespace_index += 1
		}

		if current_vertical_offset >= vertical_offset2 {
			// We have covered the entire viewport area, time to stop
			end_line_number = line_number
			break
		}
	}

	if centered_line_number == -1 do centered_line_number = end_line_number

	end_line_number_vertical_offset := lines_layout_get_vertical_offset_for_line_number(l, end_line_number)
	completely_visible_start := start_line_number
	completely_visible_end := end_line_number
	if completely_visible_start < completely_visible_end && start_line_number_vertical_offset < vertical_offset1 {
		completely_visible_start += 1
	}
	if completely_visible_start < completely_visible_end {
		end_line_height := lines_layout_get_line_height_for_line_number(l, end_line_number)
		if end_line_number_vertical_offset + end_line_height > vertical_offset2 do completely_visible_end -= 1
	}

	return {
		big_numbers_delta = f64(big_numbers_delta),
		start_line_number = start_line_number,
		end_line_number = end_line_number,
		relative_vertical_offset = lines_offsets[:],
		centered_line_number = centered_line_number,
		completely_visible_start_line_number = completely_visible_start,
		completely_visible_end_line_number = completely_visible_end,
		line_height = f64(default_line_height),
	}
}

lines_layout_get_vertical_offset_for_whitespace_index :: proc(l: ^Lines_Layout, whitespace_index: int) -> int {
	after_line_number := l.whitespaces[whitespace_index].after_line_number
	previous_lines_height := 0
	if after_line_number >= 1 {
		previous_lines_height = line_heights_manager_get_accumulated_line_heights_including_line_number(
			&l.line_heights_manager,
			after_line_number,
		)
	}
	previous_whitespaces_height := 0
	if whitespace_index > 0 do previous_whitespaces_height = lines_layout_get_whitespaces_accumulated_height(l, whitespace_index - 1)
	return previous_lines_height + previous_whitespaces_height + l.padding_top
}

lines_layout_get_whitespace_index_at_or_after_vertical_offset :: proc(l: ^Lines_Layout, at: f64) -> int {
	vertical_offset := int(at)
	min_index, max_index := 0, len(l.whitespaces) - 1
	if max_index < 0 do return -1

	// Special case: nothing to be found
	if vertical_offset >= lines_layout_get_vertical_offset_for_whitespace_index(l, max_index) + l.whitespaces[max_index].height {
		return -1
	}

	for min_index < max_index {
		mid := (min_index + max_index) / 2
		top := lines_layout_get_vertical_offset_for_whitespace_index(l, mid)
		if vertical_offset >= top + l.whitespaces[mid].height {
			// vertical offset is after whitespace
			min_index = mid + 1
		} else if vertical_offset >= top {
			return mid // Hit
		} else {
			// vertical offset is before whitespace, but mid might still be what we're searching for
			max_index = mid
		}
	}
	return min_index
}

@(private = "file")
whitespace_viewport_data :: proc(l: ^Lines_Layout, index, top: int) -> View_Whitespace_Viewport_Data {
	w := l.whitespaces[index]
	return {id = w.id, after_line_number = w.after_line_number, vertical_offset = f64(top), height = f64(w.height)}
}

// Get exactly the whitespace that is layouted at `vertical_offset`. The id is borrowed until the layout is destroyed.
lines_layout_get_whitespace_at_vertical_offset :: proc(
	l: ^Lines_Layout,
	vertical_offset: f64,
) -> (
	result: View_Whitespace_Viewport_Data,
	ok: bool,
) {
	index := lines_layout_get_whitespace_index_at_or_after_vertical_offset(l, vertical_offset)
	if index < 0 do return
	top := lines_layout_get_vertical_offset_for_whitespace_index(l, index)
	if top > int(vertical_offset) do return
	return whitespace_viewport_data(l, index, top), true
}

// Get a list of whitespaces that are positioned between two vertical offsets.
lines_layout_get_whitespace_viewport_data :: proc(
	l: ^Lines_Layout,
	from, to: f64,
	allocator := context.allocator,
) -> []View_Whitespace_Viewport_Data {
	start_index := lines_layout_get_whitespace_index_at_or_after_vertical_offset(l, from)
	if start_index < 0 do return nil
	result := make([dynamic]View_Whitespace_Viewport_Data, 0, 4, allocator)
	for i in start_index ..< len(l.whitespaces) {
		top := lines_layout_get_vertical_offset_for_whitespace_index(l, i)
		if top >= int(to) do break
		append(&result, whitespace_viewport_data(l, i, top))
	}
	return result[:]
}

// Get all whitespaces. The ids are borrowed until the layout is destroyed.
lines_layout_get_whitespaces :: proc(l: ^Lines_Layout, allocator := context.allocator) -> []Editor_Whitespace {
	result := make([]Editor_Whitespace, len(l.whitespaces), allocator)
	for w, i in l.whitespaces do result[i] = {id = w.id, after_line_number = w.after_line_number, height = f64(w.height)}
	return result
}

lines_layout_get_whitespaces_count :: proc(l: ^Lines_Layout) -> int {return len(l.whitespaces)}

lines_layout_get_id_for_whitespace_index :: proc(l: ^Lines_Layout, index: int) -> string {return l.whitespaces[index].id}

lines_layout_get_after_line_number_for_whitespace_index :: proc(l: ^Lines_Layout, index: int) -> int {
	return l.whitespaces[index].after_line_number
}

lines_layout_get_height_for_whitespace_index :: proc(l: ^Lines_Layout, index: int) -> int {return l.whitespaces[index].height}
