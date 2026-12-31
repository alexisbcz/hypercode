// Ported from pierrecomputer/pierre/packages/patches/lib/core.ts (Apache-2.0)
// The only diff library of Hypercode: one Myers engine over integer token ids. Results of the ported
// procedures match diff@9.0.0 (jsdiff). Texts and results are UTF-16; inside, the engine works on WTF-8
// bytes like upstream. All procedures are thread-safe: every thread has its own workspace.
package patches

// One entry of a diff result.
Change :: struct {
	value:   string16, // the tokens of this change joined
	count:   int, // number of tokens
	added:   bool, // only in the new text
	removed: bool, // only in the old text
}

Diff_Lines_Options :: struct {
	// Compare lines without leading and trailing whitespace. A common line keeps the new text.
	ignore_whitespace: bool,
	// Remove the "\r" of each "\r\n" before the diff.
	strip_trailing_cr: bool,
}

Header_Options :: struct {
	include_index:        bool,
	include_underline:    bool,
	include_file_headers: bool,
}

INCLUDE_HEADERS :: Header_Options{true, true, true}
FILE_HEADERS_ONLY :: Header_Options{false, false, true}
OMIT_HEADERS :: Header_Options{}

DEFAULT_CONTEXT :: 4

Create_Patch_Options :: struct {
	using lines:    Diff_Lines_Options,
	// Unchanged lines around each change. nil means 4, max(int) the whole file.
	context_lines:  Maybe(int),
	header_options: Maybe(Header_Options), // nil writes every header line
}

// Diffs by Unicode code point. The caller owns the result; its values are parts of `old_text` and `new_text`.
diff_chars :: proc(old_text, new_text: string16, allocator := context.allocator) -> (changes: []Change, err: Error) {
	return diff_tokens(old_text, new_text, .Chars, false, allocator)
}

// Diffs by word, run of spaces, newline and other character. Ownership as in diff_chars.
diff_words_with_space :: proc(old_text, new_text: string16, allocator := context.allocator) -> (changes: []Change, err: Error) {
	return diff_tokens(old_text, new_text, .Words, false, allocator)
}

// Diffs by line. A line's "\n" or "\r\n" belongs to its token. The values are parts of the inputs, or, with
// strip_trailing_cr, of `normalized`. The caller owns `changes` and `normalized` (nil without the option).
diff_lines :: proc(
	old_text, new_text: string16,
	options := Diff_Lines_Options{},
	allocator := context.allocator,
) -> (
	changes: []Change,
	normalized: []u16,
	err: Error,
) {
	a, b := old_text, new_text
	if options.strip_trailing_cr do a, b, normalized = strip_trailing_cr(a, b, allocator)
	changes, err = diff_tokens(a, b, .Lines, options.ignore_whitespace, allocator)
	if err != .None {
		delete(normalized, allocator)
		normalized = nil
	}
	return
}

// A unified diff of one file: create_two_files_patch with one name on both sides.
create_patch :: proc(
	file_name: string,
	old_text, new_text: string16,
	old_header := "",
	new_header := "",
	options := Create_Patch_Options{},
	allocator := context.allocator,
) -> (
	patch: string16,
	err: Error,
) {
	return create_two_files_patch(file_name, file_name, old_text, new_text, old_header, new_header, options, allocator)
}

// A unified diff of two files. File names are optional; an empty header is left out. The caller owns the patch.
create_two_files_patch :: proc(
	old_file_name, new_file_name: Maybe(string),
	old_text, new_text: string16,
	old_header := "",
	new_header := "",
	options := Create_Patch_Options{},
	allocator := context.allocator,
) -> (
	patch: string16,
	err: Error,
) {
	context_lines := options.context_lines.? or_else DEFAULT_CONTEXT
	if context_lines < 0 do return "", .Invalid_Context
	a, b := old_text, new_text
	normalized: []u16
	if options.strip_trailing_cr do a, b, normalized = strip_trailing_cr(a, b, context.allocator)
	defer delete(normalized)
	ws := workspace_get()
	defer workspace_release(ws)
	run(ws, a, b, .Lines, options.ignore_whitespace) or_return
	out: [dynamic]u8
	defer delete(out)
	reserve(&out, 4096)
	write_headers(&out, old_file_name, new_file_name, old_header, new_header, options.header_options.? or_else INCLUDE_HEADERS)
	write_hunks(ws, context_lines, &out)
	if len(out) == 0 do append(&out, '\n')
	return decode_wtf8(out[:], allocator), .None
}

// ---- internals ----

// Tokenizes, diffs and leaves the result in Workspace.comps.
@(private)
run :: proc(ws: ^Workspace, old_text, new_text: string16, tokens: Tokens, trim: bool) -> Error {
	workspace_load(ws, old_text, new_text) or_return
	tokenize(ws, &ws.old, tokens) or_return
	tokenize(ws, &ws.new, tokens) or_return
	if tokens != .Chars {
		intern_init(ws, ws.old.count + ws.new.count) or_return
		intern_all(ws, &ws.old, trim) or_return
		intern_all(ws, &ws.new, trim) or_return
	}
	last, _ := myers(ws, ws.old.ids[:ws.old.count], ws.new.ids[:ws.new.count]) or_return
	return build_comps(ws, last)
}

@(private = "file")
diff_tokens :: proc(old_text, new_text: string16, tokens: Tokens, trim: bool, allocator := context.allocator) -> (changes: []Change, err: Error) {
	ws := workspace_get()
	defer workspace_release(ws)
	run(ws, old_text, new_text, tokens, trim) or_return
	comps := ws.comps[ws.comps_from:]
	changes = make([]Change, len(comps), allocator)
	old_tok, new_tok, old_at, new_at: int // tokens and UTF-16 units before this change
	for comp, i in comps {
		n := comp_count(comp)
		added, removed := comp_added(comp), comp_removed(comp)
		same := !added && !removed && !trim // equal bytes on both sides
		old_end, new_end := old_at, new_at
		if !added {
			old_end += utf16_units(ws, &ws.old, old_tok, n, ws.old.ascii || (same && ws.new.ascii))
			old_tok += n
		}
		if !removed {
			new_end += old_end - old_at if same else utf16_units(ws, &ws.new, new_tok, n, ws.new.ascii)
			new_tok += n
		}
		changes[i] = {old_text[old_at:old_end] if removed else new_text[new_at:new_end], n, added, removed}
		old_at, new_at = old_end, new_end
	}
	return
}

// Both texts with "\n" for each "\r\n", in one buffer.
@(private)
strip_trailing_cr :: proc(a, b: string16, allocator := context.allocator) -> (string16, string16, []u16) {
	strip :: proc(s: string16, out: []u16) -> int {
		n := 0
		for i in 0 ..< len(s) {
			if s[i] == '\r' && i + 1 < len(s) && s[i + 1] == '\n' do continue
			out[n] = s[i]
			n += 1
		}
		return n
	}
	buffer := make([]u16, len(a) + len(b), allocator)
	n := strip(a, buffer)
	m := strip(b, buffer[n:])
	return string16(buffer[:n]), string16(buffer[n:n + m]), buffer
}
