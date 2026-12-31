// Ported from pierre/packages/diffs/src/utils/{getHunkSideBoundaries,getTotalLineCountFromHunks,getLineIndexForDiff}.ts (Apache-2.0)
package diffs

// How many lines of a side come before a hunk. `count` 0 is a hunk that touches nothing on that side: its header names the
// line before it.
get_hunk_side_start_boundary :: proc(start, count: int) -> int {
	return start - (0 if count == 0 else 1)
}

get_hunk_side_end_boundary :: proc(start, count: int) -> int {
	return get_hunk_side_start_boundary(start, count) + count
}

// Number of the last line the hunks reach on either side.
get_total_line_count_from_hunks :: proc(hunks: []Hunk) -> int {
	if len(hunks) == 0 do return 0
	last := &hunks[len(hunks) - 1]
	return max(
		get_hunk_side_end_boundary(last.addition_start, last.addition_count),
		get_hunk_side_end_boundary(last.deletion_start, last.deletion_count),
	)
}

// Rows a content block takes in each view.
hunk_content_rows :: proc(content: Hunk_Content) -> (split, unified: int) {
	if content.type == .Context do return content.lines, content.lines
	return max(content.additions, content.deletions), content.additions + content.deletions
}

// The row a line sits on in a fully expanded diff.
get_line_index_for_diff :: proc(diff: ^File_Diff_Metadata, line_number: int, side: Selection_Side) -> (index: Line_Index, ok: bool) {
	if diff == nil do return
	for &hunk, hunk_index in diff.hunks {
		start := hunk.deletion_start if side == .Deletions else hunk.addition_start
		count := hunk.deletion_count if side == .Deletions else hunk.addition_count
		current := get_hunk_side_start_boundary(start, count) + 1
		split, unified := hunk.split_line_start, hunk.unified_line_start

		// Before this hunk, in the lines between the hunks
		if line_number < current {
			difference := current - line_number
			return {unified = max(unified - difference, 0), split = max(split - difference, 0)}, true
		}
		if line_number >= current + count {
			if hunk_index < len(diff.hunks) - 1 do continue
			difference := line_number - (current + count)
			return {unified = unified + hunk.unified_line_count + difference, split = split + hunk.split_line_count + difference}, true
		}
		for content in hunk.hunk_content {
			side_count := content.lines
			if content.type == .Change do side_count = content.deletions if side == .Deletions else content.additions
			if line_number < current + side_count {
				difference := line_number - current
				before := content.deletions if content.type == .Change && side == .Additions else 0
				return {unified = unified + before + difference, split = split + difference}, true
			}
			split_rows, unified_rows := hunk_content_rows(content)
			current += side_count
			split += split_rows
			unified += unified_rows
		}
		return
	}
	return
}
