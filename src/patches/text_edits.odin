// Minimal text edits for formatters and external changes. Written for Hypercode; replaces the diff that Monaco's
// editor worker runs in computeMoreMinimalEdits.
package patches

// Replaces `length` UTF-16 units at `offset` of the old text with `text`, a part of the new text.
Text_Edit :: struct {
	offset: int,
	length: int,
	text:   string16,
}

Text_Edit_Options :: struct {
	// Line changes above this edit distance become one edit. 0 means 4000.
	max_line_edits: int,
	// A changed block is refined by word, then by character, while the edit distance stays within this.
	// 0 means 400. A block above it becomes one edit.
	max_inner_edits: int,
}

// Edits that turn `old_text` into `new_text`: ascending, not overlapping, all offsets in the old text. An edit
// never splits a surrogate pair or a "\r\n". The caller owns the slice; the texts are parts of `new_text`.
minimal_text_edits :: proc(
	old_text, new_text: string16,
	options := Text_Edit_Options{},
	allocator := context.allocator,
) -> (
	edits: []Text_Edit,
	err: Error,
) {
	max_lines := options.max_line_edits if options.max_line_edits > 0 else 4000
	max_inner := options.max_inner_edits if options.max_inner_edits > 0 else 400

	lines := diff_blocks(old_text, new_text, .Lines, max_lines) or_return
	defer delete(lines)
	out := make([dynamic]Text_Edit, allocator)
	for line in lines {
		words, words_err := diff_blocks(old_text[line.old_start:line.old_end], new_text[line.new_start:line.new_end], .Words, max_inner)
		defer delete(words)
		if words_err != .None {
			delete(out)
			return nil, words_err
		}
		for word in words {
			block := shift_block(word, line.old_start, line.new_start)
			chars, chars_err := diff_blocks(old_text[block.old_start:block.old_end], new_text[block.new_start:block.new_end], .Chars, max_inner)
			defer delete(chars)
			if chars_err != .None {
				delete(out)
				return nil, chars_err
			}
			for char in chars {
				b := keep_line_endings(old_text, new_text, shift_block(char, block.old_start, block.new_start))
				if n := len(out); n > 0 && out[n - 1].offset + out[n - 1].length >= b.old_start {
					// touches the edit before: join them (`text` is always a part of new_text)
					last := &out[n - 1]
					from := offset_in(new_text, last.text)
					last.length = max(last.offset + last.length, b.old_end) - last.offset
					last.text = new_text[from:max(from + len(last.text), b.new_end)]
				} else {
					append(&out, Text_Edit{b.old_start, b.old_end - b.old_start, new_text[b.new_start:b.new_end]})
				}
			}
		}
	}
	return out[:], .None
}

// A changed range on both sides, in UTF-16 units.
@(private = "file")
Block :: struct {
	old_start, old_end, new_start, new_end: int,
}

@(private = "file")
shift_block :: proc(b: Block, old_by, new_by: int) -> Block {
	return {b.old_start + old_by, b.old_end + old_by, b.new_start + new_by, b.new_end + new_by}
}

@(private = "file")
offset_in :: proc(text, part: string16) -> int {
	return int(uintptr(raw_data(transmute([]u16)part)) - uintptr(raw_data(transmute([]u16)text))) / 2
}

// The changed blocks between two texts. One block with everything when max_edits is exceeded.
@(private = "file")
diff_blocks :: proc(old_text, new_text: string16, tokens: Tokens, max_edits: int) -> (blocks: []Block, err: Error) {
	if old_text == new_text do return
	out: [dynamic]Block
	if len(old_text) == 0 || len(new_text) == 0 {
		append(&out, Block{0, len(old_text), 0, len(new_text)})
		return out[:], .None
	}
	defer if err != .None do delete(out)
	ws := workspace_get()
	defer workspace_release(ws)
	workspace_load(ws, old_text, new_text) or_return
	tokenize(ws, &ws.old, tokens) or_return
	tokenize(ws, &ws.new, tokens) or_return
	if tokens != .Chars {
		intern_init(ws, ws.old.count + ws.new.count) or_return
		intern_all(ws, &ws.old, false) or_return
		intern_all(ws, &ws.new, false) or_return
	}
	last, found := myers(ws, ws.old.ids[:ws.old.count], ws.new.ids[:ws.new.count], max_edits) or_return
	if !found {
		append(&out, Block{0, len(old_text), 0, len(new_text)})
		return out[:], .None
	}
	build_comps(ws, last) or_return
	old_tok, new_tok, old_at, new_at: int
	open := false
	for comp in ws.comps[ws.comps_from:] {
		n := comp_count(comp)
		added, removed := comp_added(comp), comp_removed(comp)
		if !added && !removed {
			units := utf16_units(ws, &ws.old, old_tok, n, ws.old.ascii || ws.new.ascii)
			old_tok += n
			new_tok += n
			old_at += units
			new_at += units
			open = false
			continue
		}
		if !open {
			append(&out, Block{old_at, old_at, new_at, new_at})
			open = true
		}
		if added {
			new_at += utf16_units(ws, &ws.new, new_tok, n, ws.new.ascii)
			new_tok += n
		} else {
			old_at += utf16_units(ws, &ws.old, old_tok, n, ws.old.ascii)
			old_tok += n
		}
		out[len(out) - 1].old_end = old_at
		out[len(out) - 1].new_end = new_at
	}
	return out[:], .None
}

// Grows a block that starts or ends inside a "\r\n" of either text. The unit next to a block is the same in both.
@(private = "file")
keep_line_endings :: proc(old_text, new_text: string16, block: Block) -> Block {
	inside :: proc(s: string16, at: int) -> bool {
		return at > 0 && at < len(s) && s[at - 1] == '\r' && s[at] == '\n'
	}
	b := block
	if b.old_start > 0 && b.new_start > 0 && (inside(old_text, b.old_start) || inside(new_text, b.new_start)) {
		b.old_start -= 1
		b.new_start -= 1
	}
	if b.old_end < len(old_text) && b.new_end < len(new_text) && (inside(old_text, b.old_end) || inside(new_text, b.new_end)) {
		b.old_end += 1
		b.new_end += 1
	}
	return b
}
