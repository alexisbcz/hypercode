// Ported from pierre/packages/diffs/src/utils/{resolveRegion,resolveConflict,diffAcceptRejectHunk,normalizeDiffResolution}.ts (Apache-2.0)
// Accepting or rejecting a part of a diff: its lines become the same on both sides. Every procedure returns a new diff
// that shares the text of the old one; the caller owns one reference.
package diffs

import "core:fmt"
import "core:slice"
import "hc:base"

Diff_Resolution :: enum u8 {
	Deletions, // keep the old lines
	Additions, // keep the new lines
	Both, // keep the old lines, then the new ones
}

Region_Resolution_Target :: struct {
	hunk_index:          int,
	start_content_index: int, // into hunk.hunk_content
	end_content_index:   int, // inclusive
	resolution:          Diff_Resolution,
	indexes_to_delete:   []int, // blocks of the region whose lines go away
}

normalize_diff_resolution :: proc {
	normalize_accept_reject_resolution,
	normalize_conflict_resolution,
}

normalize_accept_reject_resolution :: proc(type: Diff_Accept_Reject_Hunk_Type) -> Diff_Resolution {
	switch type {
	case .Accept: return .Additions
	case .Reject: return .Deletions
	case .Both:
	}
	return .Both
}

normalize_conflict_resolution :: proc(type: Conflict_Resolver_Types) -> Diff_Resolution {
	switch type {
	case .Incoming: return .Additions
	case .Current: return .Deletions
	case .Both:
	}
	return .Both
}

// Resolves a whole hunk, or one block of it (Diff_Accept_Reject_Hunk_Config).
diff_accept_reject_hunk :: proc {
	diff_accept_reject_whole_hunk,
	diff_accept_reject_change,
}

diff_accept_reject_whole_hunk :: proc(
	diff: ^File_Diff_Metadata,
	hunk_index: int,
	type: Diff_Accept_Reject_Hunk_Type,
) -> (
	resolved: ^File_Diff_Metadata,
	err: string,
) {
	if hunk_index < 0 || hunk_index >= len(diff.hunks) do return nil, "diffAcceptRejectHunk: Invalid hunk index"
	return resolve_region(
		diff,
		{
			resolution = normalize_diff_resolution(type),
			hunk_index = hunk_index,
			end_content_index = max(0, len(diff.hunks[hunk_index].hunk_content) - 1),
		},
	)
}

diff_accept_reject_change :: proc(
	diff: ^File_Diff_Metadata,
	hunk_index: int,
	config: Diff_Accept_Reject_Hunk_Config,
) -> (
	resolved: ^File_Diff_Metadata,
	err: string,
) {
	if hunk_index < 0 || hunk_index >= len(diff.hunks) do return nil, "diffAcceptRejectHunk: Invalid hunk index"
	return resolve_region(
		diff,
		{
			resolution = normalize_diff_resolution(config.type),
			hunk_index = hunk_index,
			start_content_index = config.change_index,
			end_content_index = config.change_index,
		},
	)
}

resolve_conflict :: proc(
	diff: ^File_Diff_Metadata,
	conflict: Process_File_Conflict_Data,
	type: Conflict_Resolver_Types,
) -> (
	resolved: ^File_Diff_Metadata,
	err: string,
) {
	indexes: [2]int
	count := 0
	if base_index, has_base := conflict.base_content_index.?; has_base {
		indexes[count] = base_index
		count += 1
	}
	if conflict.end_marker_content_index != conflict.end_content_index {
		indexes[count] = conflict.end_marker_content_index
		count += 1
	}
	return resolve_region(
		diff,
		{
			resolution = normalize_diff_resolution(type),
			hunk_index = conflict.hunk_index,
			start_content_index = conflict.start_content_index,
			end_content_index = conflict.end_content_index,
			indexes_to_delete = indexes[:count],
		},
	)
}

// Where the next line goes, and the lines collected so far.
@(private = "file")
Cursor :: struct {
	deletion_lines:      [dynamic]string16,
	addition_lines:      [dynamic]string16,
	next_deletion_start: int,
	next_addition_start: int,
	// Differ from the lengths above only for partial diffs, which do not hold their collapsed lines.
	split_line_count:    int,
	unified_line_count:  int,
	failed:              bool, // a line that should exist does not
}

// Resolves the blocks of one region, copies the rest, and moves all positions behind it.
resolve_region :: proc(diff: ^File_Diff_Metadata, target: Region_Resolution_Target) -> (resolved: ^File_Diff_Metadata, err: string) {
	if target.hunk_index < 0 || target.hunk_index >= len(diff.hunks) do return nil, "resolveRegion: Invalid hunk index"
	target_hunk := &diff.hunks[target.hunk_index]
	if target.start_content_index < 0 ||
	   target.end_content_index >= len(target_hunk.hunk_content) ||
	   target.start_content_index > target.end_content_index {
		return nil, "resolveRegion: Invalid content range"
	}

	c := Cursor {
		next_deletion_start = 1,
		next_addition_start = 1,
	}
	reserve(&c.deletion_lines, len(diff.deletion_lines))
	reserve(&c.addition_lines, len(diff.addition_lines))
	defer delete(c.deletion_lines)
	defer delete(c.addition_lines)

	s := storage_create()
	storage_add_dependency(s, diff.storage)
	a := storage_allocator(s)
	out := diff^
	out.hunks = make([]Hunk, len(diff.hunks), a)
	updates_eof := target.hunk_index == len(diff.hunks) - 1 && target.end_content_index == len(target_hunk.hunk_content) - 1

	for &hunk, index in diff.hunks {
		if hunk.collapsed_before > 0 {
			if !diff.is_partial {
				push_paired_lines(
					&c,
					diff,
					get_hunk_side_start_boundary(hunk.deletion_start, hunk.deletion_count) - hunk.collapsed_before,
					get_hunk_side_start_boundary(hunk.addition_start, hunk.addition_count) - hunk.collapsed_before,
					hunk.collapsed_before,
				)
			}
			c.next_addition_start += hunk.collapsed_before
			c.next_deletion_start += hunk.collapsed_before
			c.split_line_count += hunk.collapsed_before
			c.unified_line_count += hunk.collapsed_before
		}

		new_hunk := &out.hunks[index]
		new_hunk^ = hunk
		new_hunk.hunk_content = make([]Hunk_Content, len(hunk.hunk_content), a)
		new_hunk.addition_start = c.next_addition_start
		new_hunk.deletion_start = c.next_deletion_start
		new_hunk.addition_line_index = len(c.addition_lines)
		new_hunk.deletion_line_index = len(c.deletion_lines)
		new_hunk.addition_count = 0
		new_hunk.deletion_count = 0
		new_hunk.addition_lines = 0
		new_hunk.deletion_lines = 0
		new_hunk.split_line_start = c.split_line_count
		new_hunk.unified_line_start = c.unified_line_count
		new_hunk.split_line_count = 0
		new_hunk.unified_line_count = 0

		for content, content_index in hunk.hunk_content {
			is_target := index == target.hunk_index && content_index >= target.start_content_index && content_index <= target.end_content_index
			new_content := content
			new_content.addition_line_index = len(c.addition_lines)
			new_content.deletion_line_index = len(c.deletion_lines)
			switch {
			case is_target && slice.contains(target.indexes_to_delete, content_index):
				// An empty block keeps the indexes of the others.
				new_content.type = .Context
				new_content.lines, new_content.deletions, new_content.additions = 0, 0, 0
			case content.type == .Context:
				push_same_lines(&c, diff.addition_lines, content.addition_line_index, content.lines)
			case is_target:
				new_content.type = .Context
				new_content.lines, new_content.deletions, new_content.additions = 0, 0, 0
				if target.resolution != .Additions {
					push_same_lines(&c, diff.deletion_lines, content.deletion_line_index, content.deletions)
					new_content.lines += content.deletions
				}
				if target.resolution != .Deletions {
					push_same_lines(&c, diff.addition_lines, content.addition_line_index, content.additions)
					new_content.lines += content.additions
				}
			case:
				push_lines(&c, &c.deletion_lines, diff.deletion_lines, content.deletion_line_index, content.deletions)
				push_lines(&c, &c.addition_lines, diff.addition_lines, content.addition_line_index, content.additions)
			}
			new_hunk.hunk_content[content_index] = new_content

			deletions, additions := new_content.deletions, new_content.additions
			if new_content.type == .Context {
				deletions, additions = new_content.lines, new_content.lines
			} else {
				new_hunk.deletion_lines += deletions
				new_hunk.addition_lines += additions
			}
			split_rows, unified_rows := hunk_content_rows(new_content)
			new_hunk.deletion_count += deletions
			new_hunk.addition_count += additions
			new_hunk.split_line_count += split_rows
			new_hunk.unified_line_count += unified_rows
			c.next_deletion_start += deletions
			c.next_addition_start += additions
			c.split_line_count += split_rows
			c.unified_line_count += unified_rows
		}

		if index == target.hunk_index && updates_eof {
			no_eof_cr := hunk.no_eof_cr_deletions if target.resolution == .Deletions else hunk.no_eof_cr_additions
			new_hunk.no_eof_cr_additions = no_eof_cr
			new_hunk.no_eof_cr_deletions = no_eof_cr
		}
		if new_hunk.addition_count == 0 {
			new_hunk.addition_start -= 1
			if !diff.is_partial do new_hunk.addition_line_index -= 1
		}
		if new_hunk.deletion_count == 0 {
			new_hunk.deletion_start -= 1
			if !diff.is_partial do new_hunk.deletion_line_index -= 1
		}
	}

	if !diff.is_partial {
		last := &diff.hunks[len(diff.hunks) - 1]
		deletion_end := get_hunk_side_end_boundary(last.deletion_start, last.deletion_count)
		addition_end := get_hunk_side_end_boundary(last.addition_start, last.addition_count)
		trailing := min(len(diff.deletion_lines) - deletion_end, len(diff.addition_lines) - addition_end)
		if trailing > 0 {
			push_paired_lines(&c, diff, deletion_end, addition_end, trailing)
			c.split_line_count += trailing
			c.unified_line_count += trailing
		}
	}
	if c.failed {
		storage_release(s)
		return nil, "resolveRegion: the diff refers to a line that does not exist"
	}

	out.split_line_count = c.split_line_count
	out.unified_line_count = c.unified_line_count
	out.deletion_lines = slice.clone(c.deletion_lines[:], a)
	out.addition_lines = slice.clone(c.addition_lines[:], a)
	out.deletion_character_count = 0
	out.addition_character_count = 0
	for line in out.deletion_lines do out.deletion_character_count += len(line)
	for line in out.addition_lines do out.addition_character_count += len(line)
	if diff.cache_key != "" {
		INITIALS := [Diff_Resolution]string {
			.Deletions = "d",
			.Additions = "a",
			.Both      = "b",
		}
		key := fmt.tprintf(
			"%s:%s-%d:%d-%d",
			diff.cache_key,
			INITIALS[target.resolution],
			target.hunk_index,
			target.start_content_index,
			target.end_content_index,
		)
		out.cache_key = base.text_clone(key, a)
	}
	return file_diff_create(out, s), ""
}

@(private = "file")
push_lines :: proc(c: ^Cursor, to: ^[dynamic]string16, lines: []string16, start, count: int) {
	if start < 0 || start + count > len(lines) {
		c.failed = true
		return
	}
	append(to, ..lines[start:start + count])
}

// The same lines on both sides.
@(private = "file")
push_same_lines :: proc(c: ^Cursor, lines: []string16, start, count: int) {
	push_lines(c, &c.deletion_lines, lines, start, count)
	push_lines(c, &c.addition_lines, lines, start, count)
}

@(private = "file")
push_paired_lines :: proc(c: ^Cursor, diff: ^File_Diff_Metadata, deletion_start, addition_start, count: int) {
	push_lines(c, &c.deletion_lines, diff.deletion_lines, deletion_start, count)
	push_lines(c, &c.addition_lines, diff.addition_lines, addition_start, count)
}
