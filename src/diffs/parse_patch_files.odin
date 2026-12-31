// Ported from pierre/packages/diffs/src/utils/{parsePatchFiles,parseQuotedDiffFileName,getSingularPatch}.ts (Apache-2.0)
// Reads patch text: one commit or many, git diffs or plain unified diffs. The text is copied once; the lines of the diffs
// point into that copy, which all files of a patch share.
package diffs

import "core:fmt"
import "core:log"
import "core:strings"
import "hc:base"

@(private = "file")
Parsed_Hunk_Header :: struct {
	addition_count: int,
	addition_start: int,
	deletion_count: int,
	deletion_start: int,
	hunk_context:   string16,
}

// What process_file knows besides the text. With both files the diff is complete, otherwise it is partial.
Process_File_Options :: struct {
	disable_line_matching: bool,
	cache_key:             string,
	is_git_diff:           Maybe(bool), // nil: from the text
	old_file:              ^File_Contents,
	new_file:              ^File_Contents,
	throw_on_error:        bool, // stop and return an error at the first invalid part
}

// Parses patch text. Free the result with parsed_patches_destroy; retain the diffs that should outlive it.
// `err` is only set with options.throw_on_error, and `patches` is then nil.
parse_patch_files :: proc(data: string16, options := Parse_Patch_Options{}, allocator := context.allocator) -> (patches: []Parsed_Patch, err: string) {
	s := storage_create()
	defer storage_release(s)
	text := base.text_clone(data, storage_allocator(s))

	out := make([dynamic]Parsed_Patch, allocator)
	start := 0
	for start <= len(text) {
		end := find_commit_boundary(text, start + 1)
		patch, patch_err := process_patch_text(s, text[start:end], options, len(out), allocator)
		if patch_err != "" {
			parsed_patches_destroy(out[:], allocator)
			return nil, patch_err
		}
		append(&out, patch)
		if end >= len(text) do break
		start = end
	}
	return out[:], ""
}

parsed_patches_destroy :: proc(patches: []Parsed_Patch, allocator := context.allocator) {
	for patch in patches do parsed_patch_destroy(patch, allocator)
	delete(patches, allocator)
}

// Parses the text of one commit.
process_patch :: proc(data: string16, options := Parse_Patch_Options{}, allocator := context.allocator) -> (patch: Parsed_Patch, err: string) {
	s := storage_create()
	defer storage_release(s)
	return process_patch_text(s, base.text_clone(data, storage_allocator(s)), options, -1, allocator)
}

parsed_patch_destroy :: proc(patch: Parsed_Patch, allocator := context.allocator) {
	base.text_delete_utf16(patch.patch_metadata, allocator)
	for file in patch.files do file_diff_release(file)
	delete(patch.files, allocator)
}

// The only file diff of a patch; an error when there are none or several. The caller owns one reference.
get_singular_patch :: proc(patch: string16, options := Parse_Patch_Options{}) -> (diff: ^File_Diff_Metadata, err: string) {
	patches, parse_err := parse_patch_files(patch, options)
	if parse_err != "" do return nil, parse_err
	defer parsed_patches_destroy(patches)
	if len(patches) != 1 do return nil, "PatchDiff: Provided patch must include only 1 patch, with 1 diff"
	if len(patches[0].files) != 1 do return nil, "FileDiff: Provided patch must contain exactly 1 file diff"
	return file_diff_retain(patches[0].files[0]), ""
}

// Parses the diff of one file. The caller owns one reference. nil without an error when the text holds no diff.
process_file :: proc(file_diff_text: string16, options := Process_File_Options{}) -> (diff: ^File_Diff_Metadata, err: string) {
	s := storage_create()
	// A complete diff takes its lines from the files, so the patch text itself need not be kept.
	is_partial := options.old_file == nil || options.new_file == nil
	text := base.text_clone(file_diff_text, storage_allocator(s)) if is_partial else file_diff_text
	data, ok, process_err := process_file_text(s, text, options)
	if process_err != "" || !ok {
		storage_release(s)
		return nil, process_err
	}
	return file_diff_create(data, s), ""
}

// ---------------------------------------------------------------------------------------------------------------------
// One commit

// `text` belongs to `s`. `patch_index` -1: not part of a list.
@(private = "file")
process_patch_text :: proc(
	s: ^Storage,
	text: string16,
	options: Parse_Patch_Options,
	patch_index: int,
	allocator := context.allocator,
) -> (
	patch: Parsed_Patch,
	err: string,
) {
	is_git_diff := is_git_diff_patch(text)
	raw_files := split_at_line_prefix(text, "diff --git") if is_git_diff else split_unified_diff_files(text)
	defer delete(raw_files)
	scope := "patch-file-raw" if options.disable_line_matching else "patch-file"

	files := make([dynamic]^File_Diff_Metadata, allocator)
	metadata: string16
	has_metadata := false
	for blob in raw_files {
		is_file := is_git_diff_patch(blob) if is_git_diff else is_unified_diff_file_header_at(blob, 0)
		if !is_file {
			if !has_metadata {
				has_metadata = true
				metadata = blob
				continue
			}
			err = "parsePatchContent: unknown file blob"
			if options.throw_on_error do break
			log.error(err)
			err = ""
			continue
		}
		cache_key: string
		if options.cache_key_prefix != "" {
			file_index := fmt.tprint(len(files))
			if patch_index < 0 {
				cache_key = compose_cache_key(scope, options.cache_key_prefix, file_index, allocator = context.temp_allocator)
			} else {
				cache_key = compose_cache_key(scope, options.cache_key_prefix, fmt.tprint(patch_index), file_index, allocator = context.temp_allocator)
			}
		}
		data, ok, file_err := process_file_text(
			s,
			blob,
			{
				disable_line_matching = options.disable_line_matching,
				cache_key = cache_key,
				is_git_diff = is_git_diff,
				throw_on_error = options.throw_on_error,
			},
		)
		if file_err != "" {
			err = file_err
			break
		}
		if ok do append(&files, file_diff_create(data, storage_retain(s)))
	}
	if err != "" {
		for file in files do file_diff_release(file)
		delete(files)
		return {}, err
	}
	return {patch_metadata = base.text_clone(metadata, allocator), files = files[:]}, ""
}

// ---------------------------------------------------------------------------------------------------------------------
// One file

// Builds a diff in `s`. For a partial diff `text` must belong to `s`.
@(private = "file")
process_file_text :: proc(s: ^Storage, text: string16, options: Process_File_Options) -> (file: File_Diff_Metadata, ok: bool, err: string) {
	a := storage_allocator(s)
	is_git_diff := options.is_git_diff.? or_else is_git_diff_patch(text)
	is_partial := options.old_file == nil || options.new_file == nil
	strict := options.throw_on_error

	parts := split_at_line_prefix(text, "@@ ")
	defer delete(parts)
	hunks: [dynamic]Hunk
	defer delete(hunks)
	contents: [dynamic]Hunk_Content
	defer delete(contents)
	addition_lines, deletion_lines: [dynamic]string16
	defer delete(addition_lines)
	defer delete(deletion_lines)

	last_hunk_end := 0
	deletion_line_index, addition_line_index := 0, 0
	for part in parts {
		first_line := part[:next_line_start(part, 0)]
		header, is_hunk := parse_hunk_header(first_line)
		// The first part is what stands before the hunks.
		if !is_hunk || !ok {
			if ok {
				if strict do return {}, false, "parsePatchContent: Invalid hunk"
				log.error("parsePatchContent: Invalid hunk")
				continue
			}
			ok = true
			file.is_partial = is_partial
			file.cache_key = base.text_clone(options.cache_key, a)
			if !is_partial {
				new_contents := storage_share_contents(s, options.new_file)
				old_contents := storage_share_contents(s, options.old_file)
				file.addition_lines = split_file_contents(new_contents, a)
				file.deletion_lines = split_file_contents(old_contents, a)
				file.addition_character_count = len(new_contents)
				file.deletion_character_count = len(old_contents)
			}
			if !parse_file_header(s, &file, part, is_git_diff, strict) do return {}, false, "parsePatchContent: invalid git diff header"
			continue
		}

		body := part[len(first_line):trim_bare_newlines_end(part)] if trim_bare_newlines_end(part) > len(first_line) else ""
		if !is_partial {
			deletion_line_index = header.deletion_start - 1
			addition_line_index = header.addition_start - 1
		}
		hunk := Hunk {
			addition_count      = header.addition_count,
			addition_start      = header.addition_start,
			deletion_count      = header.deletion_count,
			deletion_start      = header.deletion_start,
			deletion_line_index = deletion_line_index,
			addition_line_index = addition_line_index,
			hunk_context        = header.hunk_context if is_partial else base.text_clone(header.hunk_context, a),
			hunk_specs          = first_line if is_partial else base.text_clone(first_line, a),
		}
		clear(&contents)
		Last :: enum u8 {
			None,
			Context,
			Addition,
			Deletion,
		}
		last := Last.None
		parsed_additions, parsed_deletions := 0, 0

		for line_start := 0; line_start < len(body); {
			line_end := next_line_start(body, line_start)
			raw_line := body[line_start:line_end]
			line_start = line_end
			first := raw_line[0]
			if parsed_additions >= hunk.addition_count && parsed_deletions >= hunk.deletion_count && first != '\\' {
				is_body := first == '+' || first == '-' || first == ' '
				if !is_body || is_format_patch_version_separator(raw_line) do break
				if strict do return {}, false, "parsePatchContent: hunk has more lines than expected"
			}

			line := raw_line[1:]
			if len(line) == 0 do line = "\n"
			switch first {
			case '+', '-':
				is_addition := first == '+'
				if strict {
					if is_addition && parsed_additions >= hunk.addition_count do return {}, false, "parsePatchContent: hunk has too many addition lines"
					if !is_addition && parsed_deletions >= hunk.deletion_count do return {}, false, "parsePatchContent: hunk has too many deletion lines"
				}
				if len(contents) == 0 || contents[len(contents) - 1].type != .Change {
					append(&contents, Hunk_Content{type = .Change, deletion_line_index = deletion_line_index, addition_line_index = addition_line_index})
				}
				current := &contents[len(contents) - 1]
				if is_addition {
					addition_line_index += 1
					parsed_additions += 1
					current.additions += 1
					hunk.addition_lines += 1
					last = .Addition
					if is_partial do append(&addition_lines, line)
				} else {
					deletion_line_index += 1
					parsed_deletions += 1
					current.deletions += 1
					hunk.deletion_lines += 1
					last = .Deletion
					if is_partial do append(&deletion_lines, line)
				}
			case ' ':
				if strict && (parsed_deletions >= hunk.deletion_count || parsed_additions >= hunk.addition_count) {
					return {}, false, "parsePatchContent: hunk has too many context lines"
				}
				if len(contents) == 0 || contents[len(contents) - 1].type != .Context {
					append(&contents, Hunk_Content{type = .Context, deletion_line_index = deletion_line_index, addition_line_index = addition_line_index})
				}
				contents[len(contents) - 1].lines += 1
				addition_line_index += 1
				deletion_line_index += 1
				parsed_additions += 1
				parsed_deletions += 1
				last = .Context
				if is_partial {
					append(&addition_lines, line)
					append(&deletion_lines, line)
				}
			case '\\':
				// "\ No newline at end of file" belongs to the line before it.
				if len(contents) == 0 do continue
				on_additions := last == .Addition || last == .Context
				on_deletions := last == .Deletion || last == .Context
				if on_additions do hunk.no_eof_cr_additions = true
				if on_deletions do hunk.no_eof_cr_deletions = true
				if is_partial && on_additions && len(addition_lines) > 0 {
					end := &addition_lines[len(addition_lines) - 1]
					end^ = clean_last_newline(end^)
				}
				if is_partial && on_deletions && len(deletion_lines) > 0 {
					end := &deletion_lines[len(deletion_lines) - 1]
					end^ = clean_last_newline(end^)
				}
			case:
				// Generated diffs may hold stray blank lines: skip them.
				if strict do return {}, false, "parsePatchContent: invalid hunk line"
				log.error("processFile: invalid hunk line")
			}
		}

		hunk.hunk_content = make([]Hunk_Content, len(contents), a)
		copy(hunk.hunk_content, contents[:])

		if parsed_additions != hunk.addition_count || parsed_deletions != hunk.deletion_count {
			if strict do return {}, false, "parsePatchContent: hunk line count mismatch"
			log.errorf(
				"parsePatchContent: hunk line count mismatch, declared old/new %d/%d, parsed old/new %d/%d",
				hunk.deletion_count,
				hunk.addition_count,
				parsed_deletions,
				parsed_additions,
			)
			// Encode each original boundary again with the repaired count.
			addition_start := get_hunk_side_start_boundary(hunk.addition_start, hunk.addition_count) + (0 if parsed_additions == 0 else 1)
			deletion_start := get_hunk_side_start_boundary(hunk.deletion_start, hunk.deletion_count) + (0 if parsed_deletions == 0 else 1)
			// The indexes of complete diffs point into whole files, so they move with the starts.
			if !is_partial {
				addition_delta := addition_start - hunk.addition_start
				deletion_delta := deletion_start - hunk.deletion_start
				hunk.addition_line_index += addition_delta
				hunk.deletion_line_index += deletion_delta
				for &content in hunk.hunk_content {
					content.addition_line_index += addition_delta
					content.deletion_line_index += deletion_delta
				}
			}
			hunk.addition_start = addition_start
			hunk.deletion_start = deletion_start
			hunk.addition_count = parsed_additions
			hunk.deletion_count = parsed_deletions
		}

		hunk.collapsed_before = max(get_hunk_side_start_boundary(hunk.addition_start, hunk.addition_count) - last_hunk_end, 0)
		last_hunk_end = get_hunk_side_end_boundary(hunk.addition_start, hunk.addition_count)
		for content in hunk.hunk_content {
			split, unified := hunk_content_rows(content)
			hunk.split_line_count += split
			hunk.unified_line_count += unified
		}
		hunk.split_line_start = file.split_line_count + hunk.collapsed_before
		hunk.unified_line_start = file.unified_line_count + hunk.collapsed_before
		file.split_line_count += hunk.collapsed_before + hunk.split_line_count
		file.unified_line_count += hunk.collapsed_before + hunk.unified_line_count
		append(&hunks, hunk)
	}
	if !ok do return
	if strict && is_partial && !is_git_diff && len(hunks) == 0 do return {}, false, "parsePatchContent: unified file has no hunks"

	file.hunks = make([]Hunk, len(hunks), a)
	copy(file.hunks, hunks[:])
	if is_partial {
		file.addition_lines = make([]string16, len(addition_lines), a)
		copy(file.addition_lines, addition_lines[:])
		file.deletion_lines = make([]string16, len(deletion_lines), a)
		copy(file.deletion_lines, deletion_lines[:])
		for line in addition_lines do file.addition_character_count += len(line)
		for line in deletion_lines do file.deletion_character_count += len(line)
	} else if len(hunks) > 0 && len(file.addition_lines) > 0 && len(file.deletion_lines) > 0 {
		// The collapsed lines after the last hunk
		collapsed_after := max(len(file.addition_lines) - last_hunk_end, 0)
		file.split_line_count += collapsed_after
		file.unified_line_count += collapsed_after
	}

	// Without git's metadata the type follows from the names and contents.
	if !is_git_diff {
		old_is_empty := options.old_file == nil || len(options.old_file.contents) == 0
		new_is_empty := options.new_file == nil || len(options.new_file.contents) == 0
		if file.prev_name != "" && file.name != file.prev_name {
			file.type = .Rename_Changed if len(file.hunks) > 0 else .Rename_Pure
		} else if old_is_empty && !new_is_empty {
			file.type = .New
		} else if !old_is_empty && new_is_empty {
			file.type = .Deleted
		}
	}
	if file.type != .Rename_Pure && file.type != .Rename_Changed do file.prev_name = ""
	if !options.disable_line_matching do realign_change_content_by_similarity(file.hunks, file.deletion_lines, file.addition_lines, a)
	return
}

// The lines before the first hunk: names, modes, object ids. false when `strict` and a git header is invalid.
@(private = "file")
parse_file_header :: proc(s: ^Storage, file: ^File_Diff_Metadata, text: string16, is_git_diff, strict: bool) -> bool {
	a := storage_allocator(s)
	for line_start := 0; line_start < len(text); {
		line_end := next_line_start(text, line_start)
		line := base.utf16_to_string(text[line_start:line_end], context.temp_allocator)
		line_start = line_end

		if strings.has_prefix(line, "diff --git") {
			prev_token, name_token, matched := match_git_header_names(base.text_trim(line))
			if !matched {
				if strict do return false
				log.errorf("parsePatchContent: invalid git diff header %s", line)
				continue
			}
			prev_name := decode_diff_file_name(prev_token, true)
			name := decode_diff_file_name(name_token, true)
			file.name = strings.clone(name, a)
			if prev_name != name do file.prev_name = strings.clone(prev_name, a)
			continue
		}

		if raw, is_old, matched := match_file_name_header(line); matched {
			name := decode_diff_file_name(raw, is_git_diff)
			if name == "/dev/null" do continue
			file.name = strings.clone(name, a)
			if is_old do file.prev_name = file.name
			continue
		}
		if !is_git_diff do continue

		if rest, has := cut_prefix(line, "new mode "); has do file.mode = strings.clone(base.text_trim(rest), a)
		if rest, has := cut_prefix(line, "old mode "); has do file.prev_mode = strings.clone(base.text_trim(rest), a)
		if rest, has := cut_prefix(line, "new file mode"); has {
			file.type = .New
			file.mode = strings.clone(base.text_trim(rest), a)
		}
		if rest, has := cut_prefix(line, "deleted file mode"); has {
			file.type = .Deleted
			file.mode = strings.clone(base.text_trim(rest), a)
		}
		if strings.has_prefix(line, "similarity index") {
			file.type = .Rename_Pure if strings.has_prefix(line, "similarity index 100%") else .Rename_Changed
		}
		if rest, has := cut_prefix(line, "index "); has {
			if prev_id, new_id, mode, matched := match_index_line(base.text_trim_end(rest)); matched {
				file.prev_object_id = strings.clone(prev_id, a)
				file.new_object_id = strings.clone(new_id, a)
				if mode != "" do file.mode = strings.clone(mode, a)
			}
		}
		// Pure renames and copies have no --- and +++ lines. These paths have no a/ and b/ prefixes.
		for prefix in ([2]string{"rename from ", "copy from "}) {
			if rest, has := cut_prefix(line, prefix); has do file.prev_name = strings.clone(decode_diff_file_name(rest, false), a)
		}
		for prefix in ([2]string{"rename to ", "copy to "}) {
			if rest, has := cut_prefix(line, prefix); has do file.name = strings.clone(decode_diff_file_name(rest, false), a)
		}
	}
	return true
}

@(private = "file")
cut_prefix :: proc(s, prefix: string) -> (rest: string, ok: bool) {
	if !strings.has_prefix(s, prefix) do return "", false
	return s[len(prefix):], true
}

// /^diff --git ("a\/(?:[^"\\]|\\.)*"|a\/.+?) ("b\/(?:[^"\\]|\\.)*"|b\/.+?)$/
@(private = "file")
match_git_header_names :: proc(line: string) -> (prev, name: string, ok: bool) {
	rest := cut_prefix(line, "diff --git ") or_return
	is_second :: proc(s: string) -> bool {
		if strings.has_prefix(s, `"b/`) do return quoted_token_end(s) == len(s)
		return len(s) >= 3 && strings.has_prefix(s, "b/")
	}
	if strings.has_prefix(rest, `"a/`) {
		end := quoted_token_end(rest)
		if end < 0 || end >= len(rest) || rest[end] != ' ' || !is_second(rest[end + 1:]) do return
		return rest[:end], rest[end + 1:], true
	}
	if !strings.has_prefix(rest, "a/") do return
	for i in 3 ..< len(rest) {
		if rest[i] == ' ' && is_second(rest[i + 1:]) do return rest[:i], rest[i + 1:], true
	}
	return
}

// Where the token that starts with a quote ends, after its closing quote. -1 when it is not closed.
@(private = "file")
quoted_token_end :: proc(s: string) -> int {
	for i := 1; i < len(s); i += 1 {
		switch s[i] {
		case '\\': i += 1
		case '"': return i + 1
		}
	}
	return -1
}

// /^(---|\+\+\+)\s+([^\t\r\n]+)/
@(private = "file")
match_file_name_header :: proc(line: string) -> (name: string, is_old, ok: bool) {
	is_old = strings.has_prefix(line, "---")
	if !is_old && !strings.has_prefix(line, "+++") do return
	rest := base.text_trim_start(line[3:])
	if len(rest) == len(line) - 3 || len(rest) == 0 do return
	end := strings.index_any(rest, "\t\r\n")
	return rest[:end] if end >= 0 else rest, is_old, true
}

// /^index ([0-9a-f]+)\.\.([0-9a-f]+)(?: (\d+))?$/i, without "index "
@(private = "file")
match_index_line :: proc(rest: string) -> (prev_id, new_id, mode: string, ok: bool) {
	hex_end :: proc(s: string) -> int {
		for i in 0 ..< len(s) {
			switch s[i] {
			case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F':
			case: return i
			}
		}
		return len(s)
	}
	n := hex_end(rest)
	if n == 0 || !strings.has_prefix(rest[n:], "..") do return
	tail := rest[n + 2:]
	m := hex_end(tail)
	if m == 0 do return
	prev_id, new_id = rest[:n], tail[:m]
	tail = tail[m:]
	if tail == "" do return prev_id, new_id, "", true
	if tail[0] != ' ' || len(tail) < 2 do return
	for i in 1 ..< len(tail) do if tail[i] < '0' || tail[i] > '9' do return
	return prev_id, new_id, tail[1:], true
}

// Decodes a quoted name and removes git's a/ or b/. The result is temporary.
@(private = "file")
decode_diff_file_name :: proc(value: string, strip_git_prefix: bool) -> string {
	name := base.text_trim(value)
	if strings.has_prefix(name, `"`) {
		if decoded, _, ok := parse_quoted_diff_file_name(name, context.temp_allocator); ok do name = decoded
	}
	if strip_git_prefix && (strings.has_prefix(name, "a/") || strings.has_prefix(name, "b/")) do return name[2:]
	return name
}

// Reads one file name in Git's quotes. `raw_length` is where the token ends. Octal escapes are UTF-8 bytes.
parse_quoted_diff_file_name :: proc(input: string, allocator := context.allocator) -> (file_name: string, raw_length: int, ok: bool) {
	if len(input) == 0 || input[0] != '"' do return
	b := strings.builder_make(context.temp_allocator)
	for i := 1; i < len(input); {
		c := input[i]
		if c == '"' {
			valid := strings.to_valid_utf8(strings.to_string(b), "\uFFFD", context.temp_allocator)
			return strings.clone(valid, allocator), i + 1, true
		}
		if c != '\\' {
			strings.write_byte(&b, c)
			i += 1
			continue
		}
		if i + 1 >= len(input) do return
		escaped: u8
		switch input[i + 1] {
		case '"': escaped = '"'
		case '\\': escaped = '\\'
		case 'a': escaped = 0x07
		case 'b': escaped = 0x08
		case 't': escaped = '\t'
		case 'n': escaped = '\n'
		case 'v': escaped = 0x0b
		case 'f': escaped = 0x0c
		case 'r': escaped = '\r'
		}
		if escaped != 0 {
			strings.write_byte(&b, escaped)
			i += 2
			continue
		}
		// Exactly three octal digits, at most \377
		if i + 3 >= len(input) do return
		d0, d1, d2 := int(input[i + 1]) - '0', int(input[i + 2]) - '0', int(input[i + 3]) - '0'
		if d0 < 0 || d0 > 3 || d1 < 0 || d1 > 7 || d2 < 0 || d2 > 7 do return
		strings.write_byte(&b, u8(d0 * 64 + d1 * 8 + d2))
		i += 4
	}
	return
}

// ---------------------------------------------------------------------------------------------------------------------
// Splitting text

// Start of the next line at or after `from` that begins like a format-patch commit: "From <hex> <more>". len(text) if none.
@(private = "file")
find_commit_boundary :: proc(text: string16, from: int) -> int {
	at := max(from - 1, 0)
	for {
		found := base.text_index_of(text, string16("\nFrom "), at)
		if found < 0 do return len(text)
		at = found + 1
		i := at + 5
		hex_start := i
		for i < len(text) && (text[i] >= '0' && text[i] <= '9' || text[i] >= 'a' && text[i] <= 'f') do i += 1
		if i > hex_start && i + 1 < len(text) && text[i] == ' ' && text[i + 1] != '\n' && text[i + 1] != '\r' do return at
	}
}

@(private = "file")
is_git_diff_patch :: proc(data: string16) -> bool {
	return base.text_starts_with(data, string16("diff --git")) || base.text_includes(data, string16("\ndiff --git"))
}

// Cuts before each line that starts with `prefix`. Text without such a line is one part.
@(private = "file")
split_at_line_prefix :: proc(contents: string16, prefix: string) -> []string16 {
	needle := make([]u16, len(prefix) + 1, context.temp_allocator)
	needle[0] = '\n'
	for i in 0 ..< len(prefix) do needle[i + 1] = u16(prefix[i])
	parts: [dynamic]string16
	start := 0
	for from := 0; true; {
		found := base.text_index_of(contents, string16(needle), from)
		if found < 0 do break
		append(&parts, contents[start:found + 1])
		start = found + 1
		from = start
	}
	append(&parts, contents[start:])
	return parts[:]
}

// Cuts plain unified diffs before each "---"/"+++" pair that is not inside a hunk.
@(private = "file")
split_unified_diff_files :: proc(contents: string16) -> []string16 {
	parts: [dynamic]string16
	part_start, line_start := 0, 0
	remaining_deletions, remaining_additions := 0, 0
	has_opened_file := false
	for line_start < len(contents) {
		next := next_line_start(contents, line_start)
		if remaining_deletions <= 0 && remaining_additions <= 0 {
			if is_unified_diff_file_header_at(contents, line_start) {
				if line_start > part_start do append(&parts, contents[part_start:line_start])
				part_start = line_start
				has_opened_file = true
				line_start = next_line_start(contents, next)
				continue
			}
			if has_opened_file && base.text_starts_with(contents, string16("@@ -"), line_start) {
				if header, ok := parse_hunk_header(contents[line_start:next]); ok {
					remaining_deletions = header.deletion_count
					remaining_additions = header.addition_count
				}
			}
			line_start = next
			continue
		}
		switch contents[line_start] {
		case ' ':
			remaining_deletions = max(remaining_deletions - 1, 0)
			remaining_additions = max(remaining_additions - 1, 0)
		case '-': remaining_deletions = max(remaining_deletions - 1, 0)
		case '+': remaining_additions = max(remaining_additions - 1, 0)
		}
		line_start = next
	}
	append(&parts, contents[part_start:])
	return parts[:]
}

@(private = "file")
is_unified_diff_file_header_at :: proc(contents: string16, line_start: int) -> bool {
	is_header_line :: proc(contents: string16, start: int, prefix: string16) -> bool {
		if !base.text_starts_with(contents, prefix, start) do return false
		at := start + len(prefix)
		if at >= len(contents) || contents[at] != ' ' && contents[at] != '\t' do return false
		for i in at + 1 ..< len(contents) {
			switch contents[i] {
			case '\n', '\r': return false
			case ' ', '\t':
			case: return true
			}
		}
		return false
	}
	return is_header_line(contents, line_start, "---") && is_header_line(contents, next_line_start(contents, line_start), "+++")
}

@(private = "file")
next_line_start :: proc(contents: string16, line_start: int) -> int #no_bounds_check {
	units := base.text_units(contents)
	for i in line_start ..< len(units) do if units[i] == '\n' do return i + 1
	return len(units)
}

// Where `text` ends without the empty lines at its end (format-patch writes them between commits).
@(private = "file")
trim_bare_newlines_end :: proc(text: string16) -> int {
	end := len(text)
	for end > 0 {
		start := end
		if text[start - 1] == '\n' do start -= 1
		if start > 0 && text[start - 1] == '\r' do start -= 1
		if start == end || start > 0 && text[start - 1] != '\n' do return end
		end = start
	}
	return end
}

// The "-- " line format-patch writes before git's version.
@(private = "file")
is_format_patch_version_separator :: proc(line: string16) -> bool {
	if !base.text_starts_with(line, string16("--")) do return false
	for unit in base.text_units(line)[2:] do if unit != ' ' && unit != '\t' && unit != '\n' && unit != '\r' do return false
	return true
}

// "@@ -1,5 +1,7 @@ context"
@(private = "file")
parse_hunk_header :: proc(line: string16) -> (header: Parsed_Hunk_Header, ok: bool) {
	read_integer :: proc(line: string16, i: ^int) -> (value: int, ok: bool) {
		start := i^
		for i^ < len(line) && line[i^] >= '0' && line[i^] <= '9' {
			value = value * 10 + int(line[i^] - '0')
			i^ += 1
		}
		return value, i^ > start
	}
	read_range :: proc(line: string16, i: ^int) -> (start, count: int, ok: bool) {
		start = read_integer(line, i) or_return
		count = 1
		if i^ < len(line) && line[i^] == ',' {
			i^ += 1
			count = read_integer(line, i) or_return
		}
		return start, count, true
	}
	if !base.text_starts_with(line, string16("@@ -")) do return
	i := 4
	header.deletion_start, header.deletion_count = read_range(line, &i) or_return
	if !base.text_starts_with(line, string16(" +"), i) do return
	i += 2
	header.addition_start, header.addition_count = read_range(line, &i) or_return
	if !base.text_starts_with(line, string16(" @@"), i) do return
	i += 3
	if i < len(line) && line[i] == ' ' do header.hunk_context = clean_last_newline(line[i + 1:])
	return header, true
}
