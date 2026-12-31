// Ported from vscode/src/vs/editor/common/viewLayout/lineHeights.ts (MIT)
package editor_common

import "core:math"
import "core:strings"

// Upstream uses `Infinity`.
@(private = "file")
NO_INVALID_INDEX :: max(int)

// A line with a custom height (see line_heights_manager_get_custom_line_heights).
Custom_Line_Height :: struct {
	line_number: int,
	height:      int,
}

Custom_Line_Height_Data :: struct {
	decoration_id:     string, // borrowed
	start_line_number: int,
	end_line_number:   int,
	line_height:       f64,
}

// The decoration ids are borrowed from `decorations`.
custom_line_height_data_from_decorations :: proc(
	decorations: []Model_Decoration,
	coordinates_converter: Coordinates_Converter,
	default_line_height: int,
	allocator := context.allocator,
) -> []Custom_Line_Height_Data {
	result := make([]Custom_Line_Height_Data, len(decorations), allocator)
	for d, i in decorations {
		view_range := coordinates_converter.convert_model_range_to_view_range(coordinates_converter.data, d.range, .None)
		result[i] = {
			decoration_id     = d.id,
			start_line_number = view_range.start_line_number,
			end_line_number   = view_range.end_line_number,
			line_height       = d.options.line_height * f64(default_line_height),
		}
	}
	return result
}

// Owns the id and the lists of a decoration; both lists together are upstream's two decoration id maps.
@(private = "file")
Decoration_Lines :: struct {
	id:     string,
	lines:  [dynamic]^Custom_Line,
	staged: [dynamic]^Custom_Line,
	mark:   u32,
}

Custom_Line :: struct {
	index:                  int,
	line_number:            int,
	special_height:         int,
	prefix_sum:             int,
	maximum_special_height: int,
	decoration:             ^Decoration_Lines,
	deleted:                bool,
}

@(private = "file")
Insert_Or_Change :: struct {
	decoration:        ^Decoration_Lines,
	start_line_number: int,
	end_line_number:   int,
	line_height:       f64,
}
@(private = "file")
Remove :: struct {
	decoration: ^Decoration_Lines,
}
@(private = "file")
Lines_Deleted :: struct {
	from_line_number, to_line_number: int,
}
@(private = "file")
Lines_Inserted :: struct {
	from_line_number, to_line_number: int,
}
@(private = "file")
Pending_Change :: union {
	Insert_Or_Change,
	Remove,
	Lines_Deleted,
	Lines_Inserted,
}

// Manages line heights in the editor with support for custom line heights from decorations.
//
// This maintains an ordered collection of line heights, where each line can have either the default height or a custom
// height specified by decorations. Updates are batched as pending changes, which every query commits first.
Line_Heights_Manager :: struct {
	decorations:               map[string]^Decoration_Lines, // keyed by the owned id
	ordered_custom_lines:      [dynamic]^Custom_Line,
	pending_changes:           [dynamic]Pending_Change,
	staged_inserts:            [dynamic]^Custom_Line, // only used while committing
	invalid_index:             int,
	default_line_height:       int,
	mark:                      u32,
	custom_line_heights:       [dynamic]Custom_Line_Height,
	custom_line_heights_valid: bool,
	version:                   int, // increases whenever custom_line_heights may have changed
}

// The manager must be released with line_heights_manager_destroy.
line_heights_manager_init :: proc(m: ^Line_Heights_Manager, default_line_height: int, data: []Custom_Line_Height_Data) {
	allocator := context.allocator
	m^ = {
		invalid_index       = NO_INVALID_INDEX,
		default_line_height = default_line_height,
	}
	m.decorations.allocator = allocator
	m.ordered_custom_lines.allocator = allocator
	m.pending_changes.allocator = allocator
	m.staged_inserts.allocator = allocator
	m.custom_line_heights.allocator = allocator
	for d in data {
		line_heights_manager_insert_or_change_custom_line_height(
			m,
			d.decoration_id,
			d.start_line_number,
			d.end_line_number,
			d.line_height,
		)
	}
}

line_heights_manager_destroy :: proc(m: ^Line_Heights_Manager) {
	clear_all(m)
	delete(m.decorations)
	delete(m.ordered_custom_lines)
	delete(m.pending_changes)
	delete(m.staged_inserts)
	delete(m.custom_line_heights)
	m^ = {}
}

// Forgets everything except the default line height, then takes over `data`. Upstream creates a new manager.
line_heights_manager_reset :: proc(m: ^Line_Heights_Manager, data: []Custom_Line_Height_Data) {
	clear_all(m)
	m.version += 1
	for d in data {
		line_heights_manager_insert_or_change_custom_line_height(
			m,
			d.decoration_id,
			d.start_line_number,
			d.end_line_number,
			d.line_height,
		)
	}
}

@(private = "file")
clear_all :: proc(m: ^Line_Heights_Manager) {
	allocator := m.ordered_custom_lines.allocator
	for line in m.ordered_custom_lines do free(line, allocator)
	for line in m.staged_inserts do free(line, allocator)
	for _, d in m.decorations do free_decoration(m, d)
	clear(&m.decorations)
	clear(&m.ordered_custom_lines)
	clear(&m.staged_inserts)
	clear(&m.pending_changes)
	clear(&m.custom_line_heights)
	m.custom_line_heights_valid = false
	m.invalid_index = NO_INVALID_INDEX
}

@(private = "file")
free_decoration :: proc(m: ^Line_Heights_Manager, d: ^Decoration_Lines) {
	allocator := m.ordered_custom_lines.allocator
	delete(d.lines)
	delete(d.staged)
	delete(d.id, allocator)
	free(d, allocator)
}

@(private = "file")
intern_decoration :: proc(m: ^Line_Heights_Manager, id: string) -> ^Decoration_Lines {
	if d, ok := m.decorations[id]; ok do return d
	allocator := m.ordered_custom_lines.allocator
	d := new(Decoration_Lines, allocator)
	d.id = strings.clone(id, allocator)
	d.lines.allocator = allocator
	d.staged.allocator = allocator
	m.decorations[d.id] = d
	return d
}

line_heights_manager_remove_custom_line_height :: proc(m: ^Line_Heights_Manager, decoration_id: string) {
	// An id that is not known here has neither lines nor pending changes
	if d, ok := m.decorations[decoration_id]; ok do append(&m.pending_changes, Remove{d})
}

line_heights_manager_insert_or_change_custom_line_height :: proc(
	m: ^Line_Heights_Manager,
	decoration_id: string,
	start_line_number, end_line_number: int,
	line_height: f64,
) {
	append(
		&m.pending_changes,
		Insert_Or_Change{intern_decoration(m, decoration_id), start_line_number, end_line_number, line_height},
	)
}

line_heights_manager_height_for_line_number :: proc(m: ^Line_Heights_Manager, line_number: int) -> int {
	commit(m)
	if i := search(m, line_number); i >= 0 do return m.ordered_custom_lines[i].maximum_special_height
	return m.default_line_height
}

// The lines with a custom height, in order, each once with its height. Borrowed until the heights change; `version` tells
// whether two results are the same, where upstream compares the arrays by identity.
line_heights_manager_get_custom_line_heights :: proc(m: ^Line_Heights_Manager) -> []Custom_Line_Height {
	commit(m)
	if !m.custom_line_heights_valid {
		clear(&m.custom_line_heights)
		for line in m.ordered_custom_lines {
			n := len(m.custom_line_heights)
			if n == 0 || m.custom_line_heights[n - 1].line_number != line.line_number {
				append(&m.custom_line_heights, Custom_Line_Height{line.line_number, line.maximum_special_height})
			}
		}
		m.custom_line_heights_valid = true
	}
	return m.custom_line_heights[:]
}

line_heights_manager_get_accumulated_line_heights_including_line_number :: proc(m: ^Line_Heights_Manager, line_number: int) -> int {
	commit(m)
	i := search(m, line_number)
	if i >= 0 {
		line := m.ordered_custom_lines[i]
		return line.prefix_sum + line.maximum_special_height
	}
	if i == -1 do return m.default_line_height * line_number
	previous := m.ordered_custom_lines[-(i + 1) - 1]
	return(
		previous.prefix_sum +
		previous.maximum_special_height +
		m.default_line_height * (line_number - previous.line_number) \
	)
}

line_heights_manager_on_lines_deleted :: proc(m: ^Line_Heights_Manager, from_line_number, to_line_number: int) {
	append(&m.pending_changes, Lines_Deleted{from_line_number, to_line_number})
}

line_heights_manager_on_lines_inserted :: proc(m: ^Line_Heights_Manager, from_line_number, to_line_number: int) {
	append(&m.pending_changes, Lines_Inserted{from_line_number, to_line_number})
}

@(private = "file")
commit :: proc(m: ^Line_Heights_Manager) {
	if len(m.pending_changes) == 0 do return
	m.custom_line_heights_valid = false
	m.version += 1

	if len(m.decorations) == 0 {
		// Without custom heights, inserted and deleted lines change nothing
		clear(&m.pending_changes)
		return
	}

	for pending in m.pending_changes {
		switch change in pending {
		case Remove:
			do_remove(m, change.decoration)
		case Insert_Or_Change:
			do_insert_or_change(m, change)
		case Lines_Deleted:
			flush_staged(m)
			do_lines_deleted(m, change.from_line_number, change.to_line_number)
		case Lines_Inserted:
			flush_staged(m)
			do_lines_inserted(m, change.from_line_number, change.to_line_number)
		}
	}
	clear(&m.pending_changes)
	flush_staged(m)

	// Forget the decorations that have no lines anymore
	unused := make([dynamic]^Decoration_Lines, 0, 8, context.temp_allocator)
	for _, d in m.decorations do if len(d.lines) == 0 do append(&unused, d)
	for d in unused {
		delete_key(&m.decorations, d.id)
		free_decoration(m, d)
	}
}

@(private = "file")
do_remove :: proc(m: ^Line_Heights_Manager, d: ^Decoration_Lines) {
	for line in d.lines {
		line.deleted = true
		m.invalid_index = min(m.invalid_index, line.index)
	}
	clear(&d.lines)
	for line in d.staged do line.deleted = true
	clear(&d.staged)
}

@(private = "file")
do_insert_or_change :: proc(m: ^Line_Heights_Manager, change: Insert_Or_Change) {
	do_remove(m, change.decoration)
	height := int(math.floor(change.line_height + 0.5)) // Math.round
	for line_number in change.start_line_number ..= change.end_line_number {
		line := new(Custom_Line, m.ordered_custom_lines.allocator)
		line^ = {
			index                  = -1,
			line_number            = line_number,
			special_height         = height,
			maximum_special_height = height,
			decoration             = change.decoration,
		}
		append(&m.staged_inserts, line)
		append(&change.decoration.staged, line)
	}
}

@(private = "file")
flush_staged :: proc(m: ^Line_Heights_Manager) {
	if len(m.staged_inserts) == 0 && m.invalid_index == NO_INVALID_INDEX do return
	allocator := m.ordered_custom_lines.allocator
	for line in m.staged_inserts {
		if line.deleted {
			free(line, allocator)
			continue
		}
		candidate := search(m, line.line_number)
		index := candidate >= 0 ? candidate : -(candidate + 1)
		inject_at(&m.ordered_custom_lines, index, line)
		m.invalid_index = min(m.invalid_index, index)
	}
	clear(&m.staged_inserts)
	for _, d in m.decorations do clear(&d.staged)
	if m.invalid_index == NO_INVALID_INDEX do return

	for _, d in m.decorations do clear(&d.lines)
	for line in m.ordered_custom_lines[:m.invalid_index] do append(&line.decoration.lines, line)

	write := m.invalid_index
	previous: ^Custom_Line = m.invalid_index > 0 ? m.ordered_custom_lines[m.invalid_index - 1] : nil
	for i in m.invalid_index ..< len(m.ordered_custom_lines) {
		line := m.ordered_custom_lines[i]
		if line.deleted {
			free(line, allocator)
			continue
		}
		line.index = write
		if previous != nil && previous.line_number == line.line_number {
			line.maximum_special_height = previous.maximum_special_height
			line.prefix_sum = previous.prefix_sum
		} else {
			maximum := line.special_height
			for next in m.ordered_custom_lines[i + 1:] {
				if next.deleted do continue
				if next.line_number != line.line_number do break
				maximum = max(maximum, next.special_height)
			}
			line.maximum_special_height = maximum
			if previous != nil {
				line.prefix_sum =
					previous.prefix_sum +
					previous.maximum_special_height +
					m.default_line_height * (line.line_number - previous.line_number - 1)
			} else {
				line.prefix_sum = m.default_line_height * (line.line_number - 1)
			}
		}
		previous = line
		m.ordered_custom_lines[write] = line
		write += 1
		append(&line.decoration.lines, line)
	}
	resize(&m.ordered_custom_lines, write)
	m.invalid_index = NO_INVALID_INDEX
}

@(private = "file")
do_lines_deleted :: proc(m: ^Line_Heights_Manager, from_line_number, to_line_number: int) {
	lines := m.ordered_custom_lines[:]
	count := len(lines)
	delete_count := to_line_number - from_line_number + 1

	start := search(m, from_line_number)
	if start >= 0 {
		for start > 0 && lines[start - 1].line_number == from_line_number do start -= 1
	} else {
		start = start == -(count + 1) && start != -1 ? count - 1 : -(start + 1)
	}
	end := search(m, to_line_number)
	if end >= 0 {
		for end + 1 < count && lines[end + 1].line_number == to_line_number do end += 1
	} else {
		end = end == -(count + 1) && end != -1 ? count - 1 : -(end + 1)
	}

	covers_single_line :=
		end == start &&
		start < count &&
		lines[start].line_number >= from_line_number &&
		lines[start].line_number <= to_line_number
	if end <= start && !covers_single_line {
		total_height_deleted := delete_count * m.default_line_height
		for i in end ..< count {
			line := lines[i]
			if line.line_number > to_line_number {
				line.line_number -= delete_count
				line.prefix_sum -= total_height_deleted
			}
		}
		return
	}

	maximum := 0
	for i in start ..= end do maximum = max(maximum, lines[i].maximum_special_height)
	prefix_sum := 0
	if start > 0 {
		previous := lines[start - 1]
		prefix_sum =
			previous.prefix_sum +
			previous.maximum_special_height +
			m.default_line_height * (from_line_number - previous.line_number - 1)
	} else {
		prefix_sum = from_line_number > 0 ? (from_line_number - 1) * m.default_line_height : 0
	}
	first_deleted := lines[start]
	last_deleted := lines[end]
	height_of_first_line_after := m.default_line_height
	if end + 1 < count && lines[end + 1].line_number == to_line_number + 1 {
		height_of_first_line_after = lines[end + 1].maximum_special_height
	}
	total_height_deleted :=
		last_deleted.prefix_sum +
		last_deleted.maximum_special_height -
		first_deleted.prefix_sum +
		m.default_line_height * (to_line_number - last_deleted.line_number) +
		m.default_line_height * (first_deleted.line_number - from_line_number) +
		height_of_first_line_after -
		maximum

	for _, d in m.decorations do clear(&d.lines)
	m.mark += 1 // the decorations with this mark have been seen
	write := 0
	for line, i in lines {
		seen := line.decoration.mark == m.mark
		line.decoration.mark = m.mark
		if i >= start && i <= end {
			if seen {
				free(line, m.ordered_custom_lines.allocator)
				continue
			}
			line.line_number = from_line_number
			line.prefix_sum = prefix_sum
			line.maximum_special_height = maximum
		} else if i > end {
			line.line_number -= delete_count
			line.prefix_sum -= total_height_deleted
		}
		line.index = write
		m.ordered_custom_lines[write] = line
		write += 1
		append(&line.decoration.lines, line)
	}
	resize(&m.ordered_custom_lines, write)
}

@(private = "file")
do_lines_inserted :: proc(m: ^Line_Heights_Manager, from_line_number, to_line_number: int) {
	lines := m.ordered_custom_lines[:]
	insert_count := to_line_number - from_line_number + 1
	start := search(m, from_line_number)
	if start >= 0 {
		for start > 0 && lines[start - 1].line_number == from_line_number do start -= 1
	} else {
		start = -(start + 1)
	}

	// The decorations that cover both the line before and the line after the insertion have a gap now
	m.mark += 1
	for i := start - 1; i >= 0 && lines[i].line_number == from_line_number - 1; i -= 1 do lines[i].decoration.mark = m.mark
	with_gaps := make([dynamic]^Decoration_Lines, 0, 4, context.temp_allocator)
	for i := start; i < len(lines) && lines[i].line_number == from_line_number; i += 1 {
		d := lines[i].decoration
		if d.mark != m.mark do continue
		d.mark = 0
		append(&with_gaps, d)
	}

	prefix_sum_to_add := insert_count * m.default_line_height
	for line in lines[start:] {
		line.line_number += insert_count
		line.prefix_sum += prefix_sum_to_add
	}

	for d in with_gaps {
		change := Insert_Or_Change{d, from_line_number, from_line_number, 0}
		for line in d.lines {
			change.start_line_number = min(change.start_line_number, line.line_number)
			change.end_line_number = max(change.end_line_number, line.line_number)
			change.line_height = max(change.line_height, f64(line.special_height))
		}
		do_insert_or_change(m, change)
	}
}

@(private = "file")
search :: proc(m: ^Line_Heights_Manager, line_number: int) -> int {
	low, high := 0, len(m.ordered_custom_lines) - 1
	for low <= high {
		mid := (low + high) / 2
		found := m.ordered_custom_lines[mid].line_number
		if found < line_number do low = mid + 1
		else if found > line_number do high = mid - 1
		else do return mid
	}
	return -(low + 1)
}
