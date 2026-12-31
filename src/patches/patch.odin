// Ported from pierrecomputer/pierre/packages/patches/src/patch.wat (Apache-2.0) and
// kpdecker/jsdiff/src/patch/create.ts (BSD-3-Clause)
package patches

import "core:strconv"

// A unified diff of one file as data, for picking, reversing and applying hunks.
Structured_Patch :: struct {
	old_file_name: Maybe(string),
	new_file_name: Maybe(string),
	old_header:    string,
	new_header:    string,
	hunks:         []Hunk,
}

Hunk :: struct {
	// 1-based first line. Also for a side without lines, where the patch text shows one less.
	old_start: int,
	old_lines: int,
	new_start: int,
	new_lines: int,
	// Lines without their "\n", each with its prefix: ' ', '+', '-', or '\' for the no-newline marker.
	lines:     []string16,
}

NO_NEWLINE :: "\\ No newline at end of file"

// Like create_two_files_patch, but returns data. Free it with structured_patch_destroy.
structured_patch :: proc(
	old_file_name, new_file_name: Maybe(string),
	old_text, new_text: string16,
	old_header := "",
	new_header := "",
	options := Create_Patch_Options{},
	allocator := context.allocator,
) -> (
	patch: Structured_Patch,
	err: Error,
) {
	context_lines := options.context_lines.? or_else DEFAULT_CONTEXT
	if context_lines < 0 do return {}, .Invalid_Context
	a, b := old_text, new_text
	normalized: []u16
	if options.strip_trailing_cr do a, b, normalized = strip_trailing_cr(a, b, context.allocator)
	defer delete(normalized)
	ws := workspace_get()
	defer workspace_release(ws)
	run(ws, a, b, .Lines, options.ignore_whitespace) or_return

	hunks := make([dynamic]Hunk, allocator)
	it := hunk_iterator(ws, context_lines)
	for span in next_hunk(&it) {
		lines := make([dynamic]string16, 0, span.old_lines + span.new_lines, allocator)
		at := hunk_lines(ws, span)
		for prefix, text in next_line(&at) {
			body := text
			ended := body[len(body) - 1] == '\n'
			if ended do body = body[:len(body) - 1]
			append(&lines, prefixed_line(prefix, body, allocator))
			if !ended do append(&lines, prefixed_line('\\', transmute([]u8)string(NO_NEWLINE[1:]), allocator))
		}
		append(&hunks, Hunk{span.old_start, span.old_lines, span.new_start, span.new_lines, lines[:]})
	}
	patch = {
		old_file_name = clone_name(old_file_name, allocator),
		new_file_name = clone_name(new_file_name, allocator),
		old_header    = clone_string(old_header, allocator),
		new_header    = clone_string(new_header, allocator),
		hunks         = hunks[:],
	}
	return
}

structured_patch_destroy :: proc(patch: Structured_Patch, allocator := context.allocator) {
	if name, ok := patch.old_file_name.?; ok do delete(name, allocator)
	if name, ok := patch.new_file_name.?; ok do delete(name, allocator)
	delete(patch.old_header, allocator)
	delete(patch.new_header, allocator)
	for hunk in patch.hunks {
		for line in hunk.lines do delete(line, allocator)
		delete(hunk.lines, allocator)
	}
	delete(patch.hunks, allocator)
}

// A new patch with only the hunks at `indices` (ascending), for example to stage one of them. The new line
// numbers are recomputed, as if the other changes did not exist. To unstage, reverse the patch first.
select_hunks :: proc(patch: Structured_Patch, indices: []int, allocator := context.allocator) -> Structured_Patch {
	r := Structured_Patch {
		old_file_name = clone_name(patch.old_file_name, allocator),
		new_file_name = clone_name(patch.new_file_name, allocator),
		old_header    = clone_string(patch.old_header, allocator),
		new_header    = clone_string(patch.new_header, allocator),
		hunks         = make([]Hunk, len(indices), allocator),
	}
	shift := 0
	for index, i in indices {
		assert(i == 0 || index > indices[i - 1], "the hunk indices must ascend")
		hunk := patch.hunks[index]
		hunk.new_start = hunk.old_start + shift
		shift += hunk.new_lines - hunk.old_lines
		lines := make([]string16, len(hunk.lines), allocator)
		for line, j in hunk.lines do lines[j] = clone16(line, allocator)
		hunk.lines = lines
		r.hunks[i] = hunk
	}
	return r
}

// The unified diff text of a patch.
format_patch :: proc(patch: Structured_Patch, header_options := INCLUDE_HEADERS, allocator := context.allocator) -> string16 {
	out: [dynamic]u8
	defer delete(out)
	write_headers(&out, patch.old_file_name, patch.new_file_name, patch.old_header, patch.new_header, header_options)
	for hunk in patch.hunks {
		write_hunk_header(&out, hunk.old_start, hunk.old_lines, hunk.new_start, hunk.new_lines)
		for line in hunk.lines {
			at := len(out)
			resize(&out, at + len(line) * 3)
			resize(&out, at + encode_wtf8(out[at:], line))
			append(&out, '\n')
		}
	}
	if len(out) == 0 do append(&out, '\n')
	return decode_wtf8(out[:], allocator)
}

// ---- hunks of the current diff ----

@(private = "file")
Hunk_Span :: struct {
	old_start, old_lines, new_start, new_lines: int,
	// lines from `from_line` of component `from` up to `to_line` of component `to`. A component outside the
	// list is empty: -1 at the start of the texts, the count at the end.
	from, from_line, to, to_line:               int,
}

@(private = "file")
Hunk_Iterator :: struct {
	comps:              []u32,
	context_lines:      int,
	i, prev_lines:      int,
	old_line, new_line: int,
}

@(private = "file")
hunk_iterator :: proc(ws: ^Workspace, context_lines: int) -> Hunk_Iterator {
	return {comps = ws.comps[ws.comps_from:], context_lines = min(context_lines, 0x0fffffff), old_line = 1, new_line = 1}
}

// jsdiff's structuredPatch: a change opens a hunk with up to `context_lines` lines of the previous common run;
// a common run longer than twice that (or the last one) closes it with up to `context_lines` lines.
@(private = "file")
next_hunk :: proc(it: ^Hunk_Iterator) -> (span: Hunk_Span, ok: bool) {
	n := len(it.comps)
	open := false
	for it.i <= n {
		i := it.i
		comp := it.comps[i] if i < n else 0
		lines := comp_count(comp)
		if comp_added(comp) || comp_removed(comp) {
			if !open {
				open = true
				before := min(it.context_lines, it.prev_lines)
				span.from = i - 1
				span.from_line = it.prev_lines - before
				span.old_start = it.old_line - before
				span.new_start = it.new_line - before
			}
			if comp_added(comp) do it.new_line += lines
			else do it.old_line += lines
		} else {
			if open && !(lines <= it.context_lines * 2 && i < n - 1) {
				after := min(it.context_lines, lines)
				span.old_lines = it.old_line - span.old_start + after
				span.new_lines = it.new_line - span.new_start + after
				span.to = i
				span.to_line = after
				ok = true
			}
			it.old_line += lines
			it.new_line += lines
		}
		it.prev_lines = lines
		it.i += 1
		if ok do return
	}
	return
}

@(private = "file")
Hunk_Lines :: struct {
	ws:               ^Workspace,
	span:             Hunk_Span,
	comp, line:       int,
	old_tok, new_tok: int,
}

@(private = "file")
hunk_lines :: proc(ws: ^Workspace, span: Hunk_Span) -> Hunk_Lines {
	return {ws, span, span.from, span.from_line, span.old_start - 1, span.new_start - 1}
}

// `text` includes the "\n", except on the unterminated last line of a file.
@(private = "file")
next_line :: proc(it: ^Hunk_Lines) -> (prefix: u8, text: []u8, ok: bool) {
	comps := it.ws.comps[it.ws.comps_from:]
	for {
		comp := comps[it.comp] if it.comp >= 0 && it.comp < len(comps) else 0
		end := it.span.to_line if it.comp == it.span.to else comp_count(comp)
		if it.line < end {
			removed, added := comp_removed(comp), comp_added(comp)
			side, tok := &it.ws.new, it.new_tok
			prefix = '+' if added else ' '
			if removed do side, tok, prefix = &it.ws.old, it.old_tok, '-'
			if !added do it.old_tok += 1
			if !removed do it.new_tok += 1
			it.line += 1
			return prefix, it.ws.text[side.base + int(side.offs[tok]):side.base + int(side.offs[tok + 1])], true
		}
		if it.comp == it.span.to do return
		it.comp += 1
		it.line = 0
	}
}

@(private)
write_hunks :: proc(ws: ^Workspace, context_lines: int, out: ^[dynamic]u8) {
	it := hunk_iterator(ws, context_lines)
	for span in next_hunk(&it) {
		write_hunk_header(out, span.old_start, span.old_lines, span.new_start, span.new_lines)
		at := hunk_lines(ws, span)
		for prefix, text in next_line(&at) {
			append(out, prefix)
			append(out, ..text)
			if text[len(text) - 1] != '\n' do append(out, "\n" + NO_NEWLINE + "\n")
		}
	}
}

@(private = "file")
write_hunk_header :: proc(out: ^[dynamic]u8, old_start, old_lines, new_start, new_lines: int) {
	// unified diff quirk: a side without lines reports a start one lower
	range :: proc(out: ^[dynamic]u8, start, lines: int) {
		buf: [32]u8
		append(out, strconv.write_int(buf[:], i64(start - 1 if lines == 0 else start), 10))
		append(out, ',')
		append(out, strconv.write_int(buf[:], i64(lines), 10))
	}
	append(out, "@@ -")
	range(out, old_start, old_lines)
	append(out, " +")
	range(out, new_start, new_lines)
	append(out, " @@\n")
}

// ---- headers ----

@(private)
write_headers :: proc(out: ^[dynamic]u8, old_file_name, new_file_name: Maybe(string), old_header, new_header: string, options: Header_Options) {
	old_name, has_old := old_file_name.?
	new_name, has_new := new_file_name.?
	if options.include_index && has_old && has_new && old_name == new_name {
		append(out, "Index: ")
		append(out, old_name) // not quoted, like diff@9.0.0
		append(out, '\n')
	}
	if options.include_underline {
		append(out, "===================================================================\n")
	}
	if options.include_file_headers && has_old && has_new {
		file_line :: proc(out: ^[dynamic]u8, prefix, name, header: string) {
			append(out, prefix)
			write_quoted_name(out, name)
			if header != "" {
				append(out, '\t')
				append(out, header)
			}
			append(out, '\n')
		}
		file_line(out, "--- ", old_name, old_header)
		file_line(out, "+++ ", new_name, new_header)
	}
}

// Quotes a file name like Git, only if it has a non-printable character, a quote or a backslash.
@(private = "file")
write_quoted_name :: proc(out: ^[dynamic]u8, name: string) {
	start := len(out)
	raw := true
	append(out, '"')
	for i := 0; i < len(name); i += 1 {
		b := name[i]
		switch b {
		case 0x07 ..= 0x0d:
			escapes := "abtnvfr"
			append(out, '\\', escapes[b - 7])
		case '"', '\\':
			append(out, '\\', b)
		case 0x20 ..= 0x7e:
			append(out, b)
			continue
		case:
			if b == 0xed && i + 2 < len(name) && name[i + 1] >= 0xa0 {
				append(out, "\\357\\277\\275") // a lone surrogate, quoted as U+FFFD
				i += 2
			} else {
				append(out, '\\', '0' + b >> 6, '0' + (b >> 3) & 7, '0' + b & 7)
			}
		}
		raw = false
	}
	if raw {
		resize(out, start)
		append(out, name)
	} else {
		append(out, '"')
	}
}

// ---- small helpers ----

@(private)
clone16 :: proc(s: string16, allocator := context.allocator) -> string16 {
	if len(s) == 0 do return ""
	buf := make([]u16, len(s), allocator)
	copy(buf, s)
	return string16(buf)
}

@(private)
clone_string :: proc(s: string, allocator := context.allocator) -> string {
	if len(s) == 0 do return ""
	buf := make([]u8, len(s), allocator)
	copy(buf, s)
	return string(buf)
}

@(private)
clone_name :: proc(name: Maybe(string), allocator := context.allocator) -> Maybe(string) {
	if s, ok := name.?; ok do return clone_string(s, allocator)
	return nil
}

@(private = "file")
prefixed_line :: proc(prefix: u8, body: []u8, allocator := context.allocator) -> string16 {
	buf := make([]u8, len(body) + 1)
	defer delete(buf)
	buf[0] = prefix
	copy(buf[1:], body)
	return decode_wtf8(buf, allocator)
}
