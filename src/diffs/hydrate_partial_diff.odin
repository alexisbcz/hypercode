// Ported from pierre/packages/diffs/src/utils/hydratePartialDiff.ts (Apache-2.0)
// Gives a diff that came from a patch the complete files, so its collapsed context can be opened. The hunks stay as they are.
package diffs

import "core:strings"
import "hc:base"

// Replaces the fields of `diff` in place; main thread only. Snapshots taken before keep the old fields. `options` are the
// options the patch was parsed with, so derived cache keys tell the line-matching modes apart. "" on success; on an error
// nothing changed.
hydrate_partial_diff :: proc(diff: ^File_Diff_Metadata, files: File_Diff_Loaded_Files, options := Parse_Diff_Options{}) -> (err: string) {
	if !diff.is_partial do return "hydratePartialDiff: fileDiff must be partial"
	old_file, new_file := files.old_file, files.new_file
	switch diff.type {
	case .Change, .Rename_Changed:
		if old_file == nil do return "hydratePartialDiff: the diff requires oldFile"
		if new_file == nil do return "hydratePartialDiff: the diff requires newFile"
	case .Rename_Pure:
		if new_file == nil do return "hydratePartialDiff: the diff requires newFile"
		if old_file != nil do return "hydratePartialDiff: the diff requires oldFile to be null"
	case .New, .Deleted: return "hydratePartialDiff: new and deleted diffs cannot be hydrated from loaded files"
	}

	s := storage_create()
	storage_add_dependency(s, diff.storage) // the names and hunk headers stay there
	a := storage_allocator(s)
	new_contents := storage_share_contents(s, new_file)
	addition_lines := split_file_contents(new_contents, a)
	diff.addition_lines = addition_lines
	diff.addition_character_count = len(new_contents)
	if old_file != nil {
		old_contents := storage_share_contents(s, old_file)
		diff.deletion_lines = split_file_contents(old_contents, a)
		diff.deletion_character_count = len(old_contents)
		diff.hunks, diff.split_line_count, diff.unified_line_count = hydrate_hunks(diff.hunks, len(addition_lines), a)
	} else {
		diff.deletion_lines = addition_lines
		diff.deletion_character_count = len(new_contents)
	}
	diff.is_partial = false

	switch {
	case diff.cache_key != "": diff.cache_key = strings.concatenate({diff.cache_key, ":hydrated"}, a)
	case old_file == nil: diff.cache_key = base.text_clone(new_file.cache_key, a)
	case old_file.cache_key != "" && new_file.cache_key != "":
		scope := "hydrated-files-raw" if options.disable_line_matching else "hydrated-files"
		diff.cache_key = compose_cache_key(scope, old_file.cache_key, new_file.cache_key, allocator = a)
	}
	previous := diff.storage
	diff.storage = s
	storage_release(previous)
	return ""
}

// The hydrated diff as a new object; `diff` stays partial. The caller owns one reference.
hydrate_partial_diff_clone :: proc(
	diff: ^File_Diff_Metadata,
	files: File_Diff_Loaded_Files,
	options := Parse_Diff_Options{},
) -> (
	hydrated: ^File_Diff_Metadata,
	err: string,
) {
	hydrated = file_diff_snapshot(diff)
	err = hydrate_partial_diff(hydrated, files, options)
	if err == "" do return
	file_diff_release(hydrated)
	return nil, err
}

@(private = "file")
hydrate_hunks :: proc(hunks: []Hunk, total_addition_lines: int, allocator := context.allocator) -> (out: []Hunk, split_line_count, unified_line_count: int) {
	out = clone_hunks(hunks, allocator)
	last_end := 0
	for &hunk in out {
		hunk.addition_line_index = max(hunk.addition_start - 1, 0)
		hunk.deletion_line_index = max(hunk.deletion_start - 1, 0)
		addition_index, deletion_index := hunk.addition_line_index, hunk.deletion_line_index
		hunk.addition_lines, hunk.deletion_lines = 0, 0
		hunk.split_line_count, hunk.unified_line_count = 0, 0
		for &content in hunk.hunk_content {
			content.addition_line_index = addition_index
			content.deletion_line_index = deletion_index
			if content.type == .Context {
				addition_index += content.lines
				deletion_index += content.lines
			} else {
				addition_index += content.additions
				deletion_index += content.deletions
				hunk.addition_lines += content.additions
				hunk.deletion_lines += content.deletions
			}
			split_rows, unified_rows := hunk_content_rows(content)
			hunk.split_line_count += split_rows
			hunk.unified_line_count += unified_rows
		}
		hunk.collapsed_before = max(get_hunk_side_start_boundary(hunk.addition_start, hunk.addition_count) - last_end, 0)
		hunk.split_line_start = split_line_count + hunk.collapsed_before
		hunk.unified_line_start = unified_line_count + hunk.collapsed_before
		split_line_count += hunk.collapsed_before + hunk.split_line_count
		unified_line_count += hunk.collapsed_before + hunk.unified_line_count
		last_end = get_hunk_side_end_boundary(hunk.addition_start, hunk.addition_count)
	}
	if len(out) > 0 {
		collapsed_after := max(total_addition_lines - last_end, 0)
		split_line_count += collapsed_after
		unified_line_count += collapsed_after
	}
	return
}
