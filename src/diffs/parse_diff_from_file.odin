// Ported from pierre/packages/diffs/src/utils/{parseDiffFromFile,getDiffFileInput}.ts (Apache-2.0)
package diffs

import "core:strings"
import "hc:patches"

@(private = "file")
MISSING_FILE_NAME :: "/dev/null"

// The diff of two versions of a file. nil stands for a side that does not exist; not both may be nil. The caller owns one
// reference. When both files have a cache key, the diff gets one derived from them. Can run on any thread, see base.job_run.
parse_diff_from_file :: proc(
	old_file, new_file: ^File_Contents,
	options := Parse_Diff_Options{},
	throw_on_error := false,
) -> (
	diff: ^File_Diff_Metadata,
	err: string,
) {
	if old_file == nil && new_file == nil do return nil, "parseDiffFromFile: You must pass oldFile, newFile, or both"
	missing := File_Contents{name = MISSING_FILE_NAME}
	old_side := old_file if old_file != nil else &missing
	new_side := new_file if new_file != nil else &missing

	patch, patch_err := patches.create_two_files_patch(
		old_side.name,
		new_side.name,
		old_side.contents,
		new_side.contents,
		old_side.header,
		new_side.header,
		options.patch,
	)
	if patch_err != .None do return nil, "parseDiffFromFile: the files could not be compared"
	defer delete(transmute([]u16)patch)

	cache_key: string
	if old_side.cache_key != "" && new_side.cache_key != "" {
		cache_key = compose_cache_key("diff-raw" if options.disable_line_matching else "diff", old_side.cache_key, new_side.cache_key)
	}
	defer delete(cache_key)

	diff, err = process_file(
		patch,
		{
			cache_key = cache_key,
			old_file = old_side,
			new_file = new_side,
			disable_line_matching = options.disable_line_matching,
			throw_on_error = throw_on_error,
		},
	)
	if err != "" do return nil, err
	if diff == nil do return nil, "parseDiffFromFile: invalid diff"

	if old_file == nil {
		diff.type = .New
		diff.prev_name = ""
	} else if new_file == nil {
		diff.type = .Deleted
		diff.prev_name = ""
	}
	// The language of the new file, or of the old one when that is all there is, overrides the one from the name.
	language := new_file.lang if new_file != nil else old_file.lang
	if language != "" do diff.lang = strings.clone(language, storage_allocator(diff.storage))
	return diff, ""
}
