// Ported from pierre/packages/diffs/src/utils/DiffRowCursor.ts (Apache-2.0)
// Walks the rows of a diff in the order they render, without building them:
//
//	rows := diff_row_cursor_create({diff = diff, diff_style = .Split})
//	for diff_row_cursor_next(&rows) {
//		if rows.has_addition do use(diff_row_cursor_addition_line_index(&rows))
//	}
//
// A row has a deletion line, an addition line or both: check `has_deletion` and `has_addition` before reading a side.
//
// Rows are handled a run at a time. A run is a series of rows with the same type and sides, so a row's positions are the
// run's first positions plus its place in the run. Hunks and blocks before the window are skipped whole.
package diffs

Diff_Row_Style :: enum u8 {
	Unified,
	Split,
	Both, // every row either view shows in the window
}

Diff_Row_Cursor_Options :: struct {
	diff:                        ^File_Diff_Metadata,
	diff_style:                  Diff_Row_Style,
	starting_line:               int,
	total_lines:                 Maybe(int), // nil: all
	expanded_hunks:              Expanded_Hunks, // borrowed during the walk
	collapsed_context_threshold: Maybe(int), // DEFAULT_COLLAPSED_CONTEXT_THRESHOLD
}

// The parts of a hunk, in the order their rows come.
@(private = "file")
Part :: enum u8 {
	Enter_Hunk,
	Leading_Start,
	Leading_End,
	Content,
	Change_Rest,
	Trailing,
	Done,
}

Diff_Row_Cursor :: struct {
	// The current row, valid after diff_row_cursor_next returned true
	type:                        Row_Type,
	hunk_index:                  int, // the number of hunks for lines after the last one
	hunk:                        ^Hunk, // nil after the last hunk
	has_deletion:                bool,
	has_addition:                bool,

	using options:               struct {
		diff:           ^File_Diff_Metadata,
		diff_style:     Diff_Row_Style,
		expanded_hunks: Expanded_Hunks,
		threshold:      int,
	},
	// Rows from starting_line up to window_end are yielded.
	starting_line:               int,
	window_end:                  int,
	// Rows passed so far in each view
	unified_count:               int,
	split_count:                 int,

	// The current row's place in the run, and where yielding stops
	index:                       int,
	end:                         int,
	// A second stretch of the same run; empty when first >= end
	second_first:                int,
	second_end:                  int,
	// Positions of the run's first row
	deletion_index_start:        int,
	deletion_number_start:       int,
	deletion_unified_start:      int,
	addition_index_start:        int,
	addition_number_start:       int,
	addition_unified_start:      int,
	split_start:                 int,
	// Values that only one row of the run carries, and that row's place
	first_row_collapsed_before:  int,
	collapsed_after_value:       int,
	collapsed_after_row:         int,
	deletion_no_eof_cr_row:      int,
	addition_no_eof_cr_row:      int,

	// Where the walk is
	part:                        Part,
	walk_hunk_index:             int,
	walk_hunk:                   ^Hunk,
	content_index:               int,
	pending_collapsed:           int, // hidden lines above the hunk that the next row reports
	leading_start_rows:          int,
	leading_end_rows:            int,
	leading_range_size:          int,
	trailing_rows:               int, // -1: none
	trailing_collapsed:          int,
	// Positions of the next block's first row
	unified_at:                  int,
	split_at:                    int,
	deletion_index_at:           int,
	addition_index_at:           int,
	deletion_number_at:          int,
	addition_number_at:          int,
	collapsed_after_at:          int, // the hunk's last row when hidden lines follow it, else -1
}

// `diff` and the expanded regions must not change during the walk. Nothing to free.
diff_row_cursor_create :: proc(options: Diff_Row_Cursor_Options) -> Diff_Row_Cursor {
	total := options.total_lines.? or_else INFINITE_LINES
	c := Diff_Row_Cursor {
		options             = {
			diff           = options.diff,
			diff_style     = options.diff_style,
			expanded_hunks = options.expanded_hunks,
			threshold      = options.collapsed_context_threshold.? or_else DEFAULT_COLLAPSED_CONTEXT_THRESHOLD,
		},
		starting_line       = options.starting_line,
		window_end          = options.starting_line + total,
		index               = -1,
		trailing_rows       = -1,
		collapsed_after_at  = -1,
		collapsed_after_row = -1,
	}
	if total <= 0 {
		c.part = .Done
	} else if c.starting_line > 0 {
		find_starting_hunk(&c)
	}
	return c
}

// Moves to the next row. false when there are no more.
diff_row_cursor_next :: proc(c: ^Diff_Row_Cursor) -> bool {
	if c.index + 1 < c.end {
		c.index += 1
		return true
	}
	return next_run(c)
}

diff_row_cursor_deletion_line_index :: proc(c: ^Diff_Row_Cursor) -> int {
	assert(c.has_deletion)
	return c.deletion_index_start + c.index
}

diff_row_cursor_deletion_line_number :: proc(c: ^Diff_Row_Cursor) -> int {
	assert(c.has_deletion)
	return c.deletion_number_start + c.index
}

diff_row_cursor_deletion_unified_line_index :: proc(c: ^Diff_Row_Cursor) -> int {
	assert(c.has_deletion)
	return c.deletion_unified_start + c.index
}

diff_row_cursor_deletion_no_eof_cr :: proc(c: ^Diff_Row_Cursor) -> bool {
	assert(c.has_deletion)
	return c.index == c.deletion_no_eof_cr_row
}

diff_row_cursor_addition_line_index :: proc(c: ^Diff_Row_Cursor) -> int {
	assert(c.has_addition)
	return c.addition_index_start + c.index
}

diff_row_cursor_addition_line_number :: proc(c: ^Diff_Row_Cursor) -> int {
	assert(c.has_addition)
	return c.addition_number_start + c.index
}

diff_row_cursor_addition_unified_line_index :: proc(c: ^Diff_Row_Cursor) -> int {
	assert(c.has_addition)
	return c.addition_unified_start + c.index
}

diff_row_cursor_addition_no_eof_cr :: proc(c: ^Diff_Row_Cursor) -> bool {
	assert(c.has_addition)
	return c.index == c.addition_no_eof_cr_row
}

// The row's position in the unified view, by its addition when it has one.
diff_row_cursor_unified_line_index :: proc(c: ^Diff_Row_Cursor) -> int {
	return (c.addition_unified_start if c.has_addition else c.deletion_unified_start) + c.index
}

diff_row_cursor_split_line_index :: proc(c: ^Diff_Row_Cursor) -> int {
	return c.split_start + c.index
}

// Hidden lines right above this row.
diff_row_cursor_collapsed_before :: proc(c: ^Diff_Row_Cursor) -> int {
	return c.first_row_collapsed_before if c.index == 0 else 0
}

// Hidden lines right below this row, only after the last hunk.
diff_row_cursor_collapsed_after :: proc(c: ^Diff_Row_Cursor) -> int {
	return c.collapsed_after_value if c.index == c.collapsed_after_row else 0
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
leading_region :: proc(c: ^Diff_Row_Cursor, hunk: ^Hunk, hunk_index: int) -> Expanded_Region_Result {
	return get_expanded_region(c.diff.is_partial, hunk.collapsed_before, c.expanded_hunks, hunk_index, c.threshold)
}

@(private = "file")
trailing_region :: proc(c: ^Diff_Row_Cursor) -> (region: Expanded_Region_Result, ok: bool) {
	return get_trailing_expanded_region(c.diff, len(c.diff.hunks) - 1, c.expanded_hunks, c.threshold)
}

// Skips the hunks that end before the window starts.
@(private = "file")
find_starting_hunk :: proc(c: ^Diff_Row_Cursor) {
	hunk_index := 0
	for &hunk in c.diff.hunks {
		leading := leading_region(c, &hunk, hunk_index)
		context_rows := leading.from_start + leading.from_end
		if hunk_index == len(c.diff.hunks) - 1 {
			trailing, _ := trailing_region(c)
			context_rows += trailing.from_start + trailing.from_end
		}
		unified_rows := context_rows + hunk.unified_line_count
		split_rows := context_rows + hunk.split_line_count
		after := c.split_count + split_rows if c.diff_style == .Split else c.unified_count + unified_rows
		if after > c.starting_line do break
		c.unified_count += unified_rows
		c.split_count += split_rows
		hunk_index += 1
	}
	c.walk_hunk_index = hunk_index
}

// Narrows a run of `count` rows to the window and puts the cursor on the first row left. false when none is left.
// The starts say how many rows come before the run in each view. A run with a line on both sides of a change sits in two
// places of the unified view; `unified_addition_start` is where its additions sit, -1 for other runs.
@(private = "file")
clip_run :: proc(c: ^Diff_Row_Cursor, count, unified_start, split_start: int, unified_addition_start := -1) -> bool {
	if c.starting_line == 0 && c.window_end >= INFINITE_LINES {
		c.index = 0
		c.end = count
		return count > 0
	}
	if c.diff_style != .Both {
		start := unified_start if c.diff_style == .Unified else split_start
		c.index = max(0, c.starting_line - start)
		c.end = min(count, c.window_end - start)
		return c.index < c.end
	}

	// The two views count rows differently, so .Both can yield two separate parts of one run. Along the run, the rows the
	// unified view shows come at or before those of the split view, and the rows it shows for the additions before both.
	first, end := max(0, c.starting_line - unified_start), min(count, c.window_end - unified_start)
	split_first, split_end := max(0, c.starting_line - split_start), min(count, c.window_end - split_start)
	second_first, second_end := 0, 0
	if split_first < split_end {
		if first >= end {
			first, end = split_first, split_end
		} else if split_first <= end {
			end = max(end, split_end)
		} else {
			second_first, second_end = split_first, split_end
		}
	}
	if unified_addition_start >= 0 {
		addition_first := max(0, c.starting_line - unified_addition_start)
		addition_end := min(count, c.window_end - unified_addition_start)
		if addition_first < addition_end {
			if first >= end {
				first, end = addition_first, addition_end
			} else if addition_end >= first {
				first = addition_first
			} else {
				second_first, second_end = first, end
				first, end = addition_first, addition_end
			}
		}
	}
	if first >= end do return false
	c.index = first
	c.end = end
	if second_first < second_end do c.second_first, c.second_end = second_first, second_end
	return true
}

@(private = "file")
is_past_window :: proc(c: ^Diff_Row_Cursor) -> bool {
	switch c.diff_style {
	case .Unified: return c.unified_count >= c.window_end
	case .Split: return c.split_count >= c.window_end
	case .Both: return c.unified_count >= c.window_end && c.split_count >= c.window_end
	}
	return true
}

// Moves to the rest of the current run, or to the next run with rows in the window. false when the walk is over.
@(private = "file")
next_run :: proc(c: ^Diff_Row_Cursor) -> bool {
	if c.second_first < c.second_end {
		c.index, c.end = c.second_first, c.second_end
		c.second_first, c.second_end = 0, 0
		return true
	}
	for {
		if c.part == .Done || is_past_window(c) {
			c.part = .Done
			return false
		}
		switch c.part {
		case .Enter_Hunk:
			if c.walk_hunk_index >= len(c.diff.hunks) {
				c.part = .Done
				return false
			}
			enter_hunk(c, &c.diff.hunks[c.walk_hunk_index])
			c.part = .Leading_Start
		case .Leading_Start:
			c.part = .Leading_End
			if c.leading_start_rows > 0 && start_expanded_run(c, c.leading_start_rows, c.leading_range_size, 0) do return true
		case .Leading_End:
			c.part = .Content
			if c.leading_end_rows > 0 && start_expanded_run(c, c.leading_end_rows, c.leading_end_rows, take_pending_collapsed(c)) do return true
			if c.starting_line > 0 do skip_blocks_before_window(c)
		case .Content:
			contents := c.walk_hunk.hunk_content
			if c.content_index >= len(contents) {
				c.part = .Trailing
				continue
			}
			content := contents[c.content_index]
			is_last := c.content_index == len(contents) - 1
			if content.type == .Context {
				c.content_index += 1
				if start_context_run(c, content.lines, is_last) do return true
				continue
			}
			c.part = .Change_Rest
			if start_change_run(c, content, is_last, false) do return true
		case .Change_Rest:
			content := c.walk_hunk.hunk_content[c.content_index]
			is_last := c.content_index == len(c.walk_hunk.hunk_content) - 1
			c.part = .Content
			c.content_index += 1
			started := start_change_run(c, content, is_last, true)
			advance_past(c, content)
			if started do return true
		case .Trailing:
			c.walk_hunk_index += 1
			c.part = .Enter_Hunk
			if c.trailing_rows > 0 && start_trailing_run(c) do return true
		case .Done:
		}
	}
}

// Moves the positions behind a block.
@(private = "file")
advance_past :: proc(c: ^Diff_Row_Cursor, content: Hunk_Content) {
	split_rows, unified_rows := hunk_content_rows(content)
	deletions, additions := content.deletions, content.additions
	if content.type == .Context do deletions, additions = content.lines, content.lines
	c.unified_count += unified_rows
	c.split_count += split_rows
	c.unified_at += unified_rows
	c.split_at += split_rows
	c.deletion_index_at += deletions
	c.addition_index_at += additions
	c.deletion_number_at += deletions
	c.addition_number_at += additions
}

@(private = "file")
skip_blocks_before_window :: proc(c: ^Diff_Row_Cursor) {
	before := c.unified_count
	for c.content_index < len(c.walk_hunk.hunk_content) {
		content := c.walk_hunk.hunk_content[c.content_index]
		split_rows, unified_rows := hunk_content_rows(content)
		block_end := c.split_count + split_rows if c.diff_style == .Split else c.unified_count + unified_rows
		if block_end > c.starting_line do break
		advance_past(c, content)
		c.content_index += 1
	}
	if c.unified_count > before do c.pending_collapsed = 0
}

@(private = "file")
enter_hunk :: proc(c: ^Diff_Row_Cursor, hunk: ^Hunk) {
	diff := c.diff
	deletion_boundary := get_hunk_side_start_boundary(hunk.deletion_start, hunk.deletion_count)
	addition_boundary := get_hunk_side_start_boundary(hunk.addition_start, hunk.addition_count)
	leading := leading_region(c, hunk, c.walk_hunk_index)
	trailing: Expanded_Region_Result
	has_trailing := false
	if c.walk_hunk_index == len(diff.hunks) - 1 do trailing, has_trailing = trailing_region(c)
	c.walk_hunk = hunk
	c.content_index = 0
	c.leading_start_rows = leading.from_start
	c.leading_end_rows = leading.from_end
	c.leading_range_size = leading.range_size
	c.pending_collapsed = leading.collapsed_lines
	c.trailing_rows = trailing.from_start + trailing.from_end if has_trailing else -1
	c.trailing_collapsed = trailing.collapsed_lines
	c.unified_at = hunk.unified_line_start
	c.split_at = hunk.split_line_start
	c.deletion_index_at = deletion_boundary if !diff.is_partial && hunk.deletion_count == 0 else hunk.deletion_line_index
	c.addition_index_at = addition_boundary if !diff.is_partial && hunk.addition_count == 0 else hunk.addition_line_index
	c.deletion_number_at = deletion_boundary + 1
	c.addition_number_at = addition_boundary + 1
	// With hidden lines after the last hunk and none of them shown, the hunk's last row reports them.
	c.collapsed_after_at = -1
	if has_trailing && trailing.collapsed_lines > 0 && c.trailing_rows == 0 {
		if c.diff_style == .Unified {
			c.collapsed_after_at = hunk.unified_line_start + hunk.unified_line_count - 1
		} else {
			c.collapsed_after_at = hunk.split_line_start + hunk.split_line_count - 1
		}
	}
}

// Hands the hidden lines above the hunk to the run whose first row reports them. Later runs get none.
@(private = "file")
take_pending_collapsed :: proc(c: ^Diff_Row_Cursor) -> int {
	pending := c.pending_collapsed
	c.pending_collapsed = 0
	return pending
}

// Starts a run of paired lines `offset` rows after the walk's positions.
@(private = "file")
start_paired_run :: proc(c: ^Diff_Row_Cursor, type: Row_Type, offset: int) {
	c.type = type
	c.hunk_index = c.walk_hunk_index
	c.hunk = c.walk_hunk
	c.has_deletion = true
	c.has_addition = true
	c.deletion_index_start = c.deletion_index_at + offset
	c.deletion_number_start = c.deletion_number_at + offset
	c.deletion_unified_start = c.unified_at + offset
	c.addition_index_start = c.addition_index_at + offset
	c.addition_number_start = c.addition_number_at + offset
	c.addition_unified_start = c.unified_at + offset
	c.split_start = c.split_at + offset
	c.first_row_collapsed_before = 0
	c.collapsed_after_row = -1
	c.deletion_no_eof_cr_row = -1
	c.addition_no_eof_cr_row = -1
}

// Unchanged lines shown above the hunk. `back` is how many lines above the hunk the run begins.
@(private = "file")
start_expanded_run :: proc(c: ^Diff_Row_Cursor, count, back, collapsed_before: int) -> bool {
	start_paired_run(c, .Context_Expanded, -back)
	c.first_row_collapsed_before = collapsed_before
	unified_count, split_count := c.unified_count, c.split_count
	c.unified_count += count
	c.split_count += count
	return clip_run(c, count, unified_count, split_count)
}

// A block of unchanged lines inside the hunk.
@(private = "file")
start_context_run :: proc(c: ^Diff_Row_Cursor, lines: int, is_last: bool) -> bool {
	if lines <= 0 do return false
	start_paired_run(c, .Context, 0)
	c.first_row_collapsed_before = take_pending_collapsed(c)
	set_collapsed_after_row(c, c.unified_at if c.diff_style == .Unified else c.split_at)
	if is_last && c.walk_hunk.no_eof_cr_deletions do c.deletion_no_eof_cr_row = lines - 1
	if is_last && c.walk_hunk.no_eof_cr_additions do c.addition_no_eof_cr_row = lines - 1
	unified_count, split_count := c.unified_count, c.split_count
	advance_past(c, {type = .Context, lines = lines})
	return clip_run(c, lines, unified_count, split_count)
}

// One of a change block's two runs. In .Unified the first is the deletions and the rest the additions. Otherwise the first
// is the rows with a line on both sides, and the rest the rows where only the longer side has one.
@(private = "file")
start_change_run :: proc(c: ^Diff_Row_Cursor, content: Hunk_Content, is_last, rest: bool) -> bool {
	deletions, additions := content.deletions, content.additions
	unified := c.diff_style == .Unified
	paired := min(deletions, additions)
	skipped, count: int // rows of the block before this run, and in it
	if unified {
		skipped, count = 0, deletions
		if rest do skipped, count = deletions, additions
	} else {
		skipped, count = 0, paired
		if rest do skipped, count = paired, max(deletions, additions) - paired
	}
	if count <= 0 do return false
	hunk := c.walk_hunk
	c.type = .Change
	c.hunk_index = c.walk_hunk_index
	c.hunk = hunk
	c.has_deletion = !rest if unified else !rest || deletions > additions
	c.has_addition = rest if unified else !rest || additions > deletions
	// A unified run starts at the first line of its side; one-sided split rows start after the paired lines.
	side_offset := 0 if unified else skipped
	c.deletion_index_start = c.deletion_index_at + side_offset
	c.deletion_number_start = c.deletion_number_at + side_offset
	c.deletion_unified_start = c.unified_at + side_offset
	c.addition_index_start = c.addition_index_at + side_offset
	c.addition_number_start = c.addition_number_at + side_offset
	c.addition_unified_start = c.unified_at + deletions + side_offset
	c.split_start = c.split_at + side_offset
	c.first_row_collapsed_before = take_pending_collapsed(c)
	set_collapsed_after_row(c, (c.unified_at if unified else c.split_at) + skipped)
	// Only the row that ends the block can carry a "no newline" marker.
	ends_block := unified || rest || deletions == additions
	c.deletion_no_eof_cr_row = count - 1 if is_last && c.has_deletion && ends_block && hunk.no_eof_cr_deletions else -1
	c.addition_no_eof_cr_row = count - 1 if is_last && c.has_addition && ends_block && hunk.no_eof_cr_additions else -1

	unified_deletion_start := c.unified_count + skipped
	unified_addition_start := c.unified_count + deletions + side_offset
	return clip_run(
		c,
		count,
		unified_deletion_start if c.has_deletion else unified_addition_start,
		c.split_count + skipped,
		unified_addition_start if c.has_deletion && c.has_addition else -1,
	)
}

// Unchanged lines shown below the last hunk.
@(private = "file")
start_trailing_run :: proc(c: ^Diff_Row_Cursor) -> bool {
	count := c.trailing_rows
	start_paired_run(c, .Context_Expanded, 0)
	c.hunk_index = len(c.diff.hunks)
	c.hunk = nil
	c.collapsed_after_value = c.trailing_collapsed
	c.collapsed_after_row = count - 1
	unified_count, split_count := c.unified_count, c.split_count
	c.unified_count += count
	c.split_count += count
	return clip_run(c, count, unified_count, split_count)
}

// Finds the row of a run that reports the lines hidden after the last hunk. `run_start` is where its first row sits.
@(private = "file")
set_collapsed_after_row :: proc(c: ^Diff_Row_Cursor, run_start: int) {
	c.collapsed_after_row = -1
	if c.collapsed_after_at == -1 do return
	c.collapsed_after_value = c.trailing_collapsed
	c.collapsed_after_row = c.collapsed_after_at - run_start
}
