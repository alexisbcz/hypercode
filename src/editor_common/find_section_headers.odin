// Ported from vscode/src/vs/editor/common/services/findSectionHeaders.ts (MIT)
package editor_common

import "hc:base"
import "hc:regex"

Find_Section_Header_Options :: struct {
	region_marker:                ^regex.Program, // `foldingRules.markers.start` without g and y; nil: no region headers
	mark_section_header_regex:    ^regex.Program, // see section_header_mark_regex_compile; nil: no mark headers
	// The tokens that open and close a block comment in the model's language, like `<!--` and `-->`. When a mark section header
	// is inside a block comment that closes at the end of the header, the closing token is not part of the label.
	block_comment_start_token:    string16,
	block_comment_end_token:      string16,
}

Section_Header :: struct {
	range:                 Range, // of the header text
	text:                  string16,
	has_separator_line:    bool,
	should_be_in_comments: bool, // omit it before rendering if it is not in a comment
}

@(private = "file")
CHUNK_SIZE :: 100
@(private = "file")
MAX_SECTION_LINES :: 5

// The setting `editor.minimap.markSectionHeaderRegex`. nil if it is blank, invalid, or could match an empty text forever.
// Main thread; free with regex.program_destroy.
section_header_mark_regex_compile :: proc(source: string16, allocator := context.allocator) -> ^regex.Program {
	if len(base.text_trim(source)) == 0 do return nil
	flags := regex.Flags{.Global, .Multiline}
	if is_multiline_regex_source(source) do flags += {.Dot_All}
	program, err := regex.compile(source, flags, allocator)
	if err.kind != .None do return nil
	matcher: regex.Matcher
	regex.matcher_init(&matcher, context.allocator)
	defer regex.matcher_destroy(&matcher)
	if regex.reg_exp_leads_to_endless_loop(program, &matcher) {
		regex.program_destroy(program)
		return nil
	}
	return program
}

// Runs in a job, see editor_worker.odin. Free with section_headers_destroy.
find_section_headers :: proc(model: ^Worker_Text_Model, options: Find_Section_Header_Options, job: ^base.Job = nil, allocator := context.allocator) -> []Section_Header {
	headers := make([dynamic]Section_Header, allocator)
	matcher: regex.Matcher
	regex.matcher_init(&matcher, context.allocator)
	defer regex.matcher_destroy(&matcher)
	if job != nil do matcher.cancel = &job.cancelled
	if options.region_marker != nil do collect_region_headers(&headers, model, options, &matcher, allocator)
	if options.mark_section_header_regex != nil do collect_mark_headers(&headers, model, options, &matcher, allocator)
	return headers[:]
}

section_headers_destroy :: proc(headers: []Section_Header, allocator := context.allocator) {
	for h in headers do base.text_delete_utf16(h.text, allocator)
	delete(headers, allocator)
}

@(private = "file")
collect_region_headers :: proc(
	headers: ^[dynamic]Section_Header,
	model: ^Worker_Text_Model,
	options: Find_Section_Header_Options,
	matcher: ^regex.Matcher,
	allocator := context.allocator,
) {
	for line_number in 1 ..= worker_text_model_get_line_count(model) {
		line := worker_text_model_get_line_content(model, line_number)
		match, status := regex.exec(matcher, options.region_marker, regex.input(line))
		if status == .Cancelled do return
		if status != .Match do continue
		// The label is the marker's `label` group if it has one, e.g. in `<!-- #region Label -->`,
		// otherwise the text after the marker, e.g. in `// #region Label`
		label, _ := regex.match_named(options.region_marker, match, "label")
		if label.start < 0 do label = {match.captures[0].end, len(line)}
		if label.end <= label.start do continue

		text := base.text_trim(line[label.start:label.end])
		has_separator_line := base.text_starts_with(text, "-")
		for len(text) > 0 && text[0] == '-' do text = text[1:]
		for len(text) > 0 && text[len(text) - 1] == '-' do text = text[:len(text) - 1]
		if len(text) == 0 && !has_separator_line do continue
		append(headers, Section_Header {
			range = {line_number, label.start + 1, line_number, label.end + 1},
			text = base.text_clone(text, allocator),
			has_separator_line = has_separator_line,
		})
	}
}

@(private = "file")
collect_mark_headers :: proc(
	headers: ^[dynamic]Section_Header,
	model: ^Worker_Text_Model,
	options: Find_Section_Header_Options,
	matcher: ^regex.Matcher,
	allocator := context.allocator,
) {
	first := len(headers)
	end_line_number := worker_text_model_get_line_count(model)
	chunk: [dynamic]u16
	defer delete(chunk)

	// Overlapping chunks for better performance
	for start_line := 1; start_line <= end_line_number; start_line += CHUNK_SIZE - MAX_SECTION_LINES {
		clear(&chunk)
		for i in start_line ..= min(start_line + CHUNK_SIZE - 1, end_line_number) {
			if i > start_line do append(&chunk, '\n')
			append(&chunk, ..base.text_units(worker_text_model_get_line_content(model, i)))
		}
		text := string16(chunk[:])
		r := regex.Regex{program = options.mark_section_header_regex, matcher = matcher}
		scanned, line_number, line_start := 0, start_line, 0
		for {
			match, status := regex.regex_exec(&r, regex.input(text))
			if status == .Cancelled do return
			if status != .Match do break
			whole := match.captures[0]
			for ; scanned < whole.start; scanned += 1 do if text[scanned] == '\n' {
				line_number += 1
				line_start = scanned + 1
			}
			height, last_line_start := 1, line_start
			for i in whole.start ..< whole.end do if text[i] == '\n' {
				height += 1
				last_line_start = i + 1
			}
			range := Range{line_number, whole.start - line_start + 1, line_number + height - 1, whole.end - last_line_start + 1}

			label_at, _ := regex.match_named(r.program, match, "label")
			separator_at, _ := regex.match_named(r.program, match, "separator")
			label, separator: string16
			if label_at.start >= 0 do label = text[label_at.start:label_at.end]
			if separator_at.start >= 0 do separator = text[separator_at.start:separator_at.end]

			if len(options.block_comment_start_token) > 0 && len(options.block_comment_end_token) > 0 {
				// The comment context is determined right before the captured text, because a custom regex may consume the
				// comment start token itself, e.g. `^<!--\s*MARK:\s*(?<label>.*)$`
				captures_start := whole.end
				if separator_at.start >= 0 do captures_start = min(captures_start, separator_at.start)
				if label_at.start >= 0 do captures_start = min(captures_start, label_at.start)
				captures_line_start := 0
				for i := captures_start - 1; i >= 0; i -= 1 do if text[i] == '\n' {
					captures_line_start = i + 1
					break
				}
				if is_inside_block_comment(text[captures_line_start:captures_start], options.block_comment_start_token, options.block_comment_end_token) {
					contiguous := separator_at.start >= 0 && label_at.start >= 0 && separator_at.end == label_at.start
					label, separator = strip_block_comment_end(label, separator, options.block_comment_end_token, contiguous)
				}
			}
			// Chunks overlap: only if the previous one is not on the same line
			if (len(label) > 0 || len(separator) > 0) &&
			   (len(headers) == first || headers[len(headers) - 1].range.end_line_number < range.start_line_number) {
				append(headers, Section_Header {
					range = range,
					text = base.text_clone(label, allocator),
					has_separator_line = len(separator) > 0,
					should_be_in_comments = true,
				})
			}
			r.last_index = whole.end
			if whole.end == whole.start do r.last_index += 1 // upstream would find the same empty match again, forever
		}
	}
}

// Whether the text before the header on its line leaves a block comment open, e.g. `<!-- ` in `<!-- MARK: Section -->`, but not
// `// ` in `// MARK: Regex /foo.*\/`. The tokens are matched in order, so identical start and end tokens like `"""` work.
@(private = "file")
is_inside_block_comment :: proc(line_prefix, start_token, end_token: string16) -> bool {
	is_open := false
	for offset := 0; offset < len(line_prefix); {
		token := end_token if is_open else start_token
		index := base.text_index_of(line_prefix, token, offset)
		if index == -1 do break
		is_open = !is_open
		offset = index + len(token)
	}
	return is_open
}

// Removes the token that closes the enclosing block comment from the end of a mark section header.
@(private = "file")
strip_block_comment_end :: proc(label, separator, end_token: string16, captures_are_contiguous: bool) -> (new_label, new_separator: string16) {
	trimmed := base.text_trim_end(label)
	if base.text_ends_with(trimmed, end_token) {
		return base.text_trim_end(trimmed[:len(trimmed) - len(end_token)]), separator
	}
	if captures_are_contiguous && len(trimmed) < len(end_token) && len(separator) + len(trimmed) >= len(end_token) {
		// The token was split across the separator and the label, e.g. `<!-- MARK: -->`
		head := len(end_token) - len(trimmed)
		if base.text_ends_with(end_token, trimmed) && base.text_ends_with(separator, end_token[:head]) {
			remaining := separator[:len(separator) - head]
			return "", remaining if len(base.text_trim(remaining)) > 0 else ""
		}
	}
	return label, separator
}
