// Ported from pierre/packages/words/src/{block,record,words}.wat (Apache-2.0)
#+private
package words

import "core:mem"

// Block analysis: input lines to flat records, in one pass.
//
// The open containers form a spine: level 0 is the document, levels 1 to `sp` are the entries
// of `container`, and level `sp + 1` is the open leaf when there is one.

container_at :: #force_inline proc(c: ^Context, level: int) -> ^Container {
	return &c.container[level - 1]
}

rec_new :: proc(c: ^Context, type: Block_Type, flags: Record_Flags = {}) -> u32 {
	append(&c.recs, Record{type = type, flags = flags, line0 = u32(len(c.lines))})
	return u32(len(c.recs) - 1)
}

rec_lines :: #force_inline proc(c: ^Context, r: u32) -> []Line {
	rec := &c.recs[r]
	return c.lines[rec.line0:][:rec.n_lines]
}

is_list_or_item :: #force_inline proc(t: Block_Type) -> bool {
	return t == .Ul || t == .Ol || t == .Li
}

// Append the current line to the open leaf. It has not passed the whole-run classifier, so the
// content is no longer known to be literal.
add_line :: proc(c: ^Context) {
	r := &c.recs[c.leaf_rec]
	r.flags -= {.Plain_Inline}
	line := Line{c.pos, c.line_end, 0}
	if c.ptab {
		line.pad = 4 - c.col & 3
		line.beg += 1
	}
	if c.leaf == .Table {
		cells := count_row_cells(c, line.beg, c.line_end)
		if r.data > cells do c.table_auto_cells += r.data - cells
	}
	if c.leaf == .Code && c.code_fence_ch != 0 && line.pad == 0 && r.n_lines != 0 {
		// Keep a fenced body in as few ranges as possible.
		last := &c.lines[r.line0 + r.n_lines - 1]
		if line.beg == last.end + 1 && c.text[last.end] == '\n' {
			last.end = c.line_end
			return
		}
	}
	// A leaf that lost trailing lines leaves them behind; its lines stay contiguous.
	resize(&c.lines, int(r.line0 + r.n_lines))
	append(&c.lines, line)
	r.n_lines += 1
}

add_code_lines :: proc(c: ^Context, p, end: u32) {
	c.pos = p
	c.line_end = end
	add_line(c)
}

// Add an unindented top-level fence body up to a line that may close it, and consume a
// closing line. A tab before a fence byte stops the body so ordinary scanning measures it. A
// line that ends in CR gets its own range so rendering still normalizes it.
try_code_run :: proc(c: ^Context) -> bool {
	if c.sp != 0 || c.code_fence_ch == 0 || c.code_fence_off != 0 do return false
	s := c.text[:]
	start := c.pos
	p := start
	stop := p
	line, end, close: u32
	for {
		for stop < c.eof && s[stop] != c.code_fence_ch && s[stop] != '\r' do stop += 1
		stop = min(stop, c.eof)
		line = stop
		if stop >= c.eof do break
		if s[stop] == '\r' {
			add_code_lines(c, p, stop)
			p = line_after(c, stop)
			stop = p
			if p < c.eof do continue
			return true
		}
		for line > p && s[line - 1] != '\n' do line -= 1
		end = find_line_end(c, stop)
		if c.code_fence_ch == '$' {
			close = math_fence_end(c, line, end)
			if close != 0 do break
		} else {
			q := run_end(s, line, stop, ' ')
			if q == stop {
				if stop - line <= 3 && closes_fence(c, stop, end) {
					close = 1
					break
				}
			} else if s[q] == '\t' do break
		}
		stop = end
	}
	// The body holds the lines before the stopping line or the end of the input, without the
	// last LF. It may be one empty line.
	if line > p do add_code_lines(c, p, line - u32(s[line - 1] == '\n'))
	if close != 0 {
		q := skip_space(s, line, end)
		if close > q {
			// The text before the closing `$$` of a math block.
			c.pos = q
			c.line_end = close
			add_line(c)
		}
		close_leaf(c)
		c.line_end = end
		return true
	}
	return line > p || p != start
}

// Write a root heading's record without opening a leaf. Returns the next line, or 0.
root_heading :: proc(c: ^Context, start: u32) -> u32 {
	s := c.text[:]
	p := start
	for s[p] == '#' {
		p += 1
		if p - start > 6 do return 0
	}
	if p < c.eof && !is_space_byte(s[p]) && s[p] != '\n' && s[p] != '\r' do return 0
	line_end := find_line_end(c, p)
	beg := skip_space(s, p, line_end)
	end := atx_content_end(c, beg, line_end)
	r := rec_new(c, .Heading)
	c.recs[r].data = p - start
	if end > beg {
		append(&c.lines, Line{beg, end, 0})
		c.recs[r].n_lines = 1
	}
	c.leaf_rec = r
	c.leaf_blank = false
	return line_after(c, line_end)
}

// Open an unindented root fence; try_code_run then consumes its body.
root_fence :: proc(c: ^Context, p: u32) -> u32 {
	c.line_end = find_line_end(c, p)
	n := scan_open_fence(c, p)
	if n == 0 do return 0
	r := rec_new(c, .Code, {.Fenced})
	c.leaf_rec = r
	c.leaf = .Code
	c.leaf_blank = false
	c.cur_level = 1
	c.code_fence_ch = c.text[p]
	c.code_fence_n = n
	c.code_fence_off = 0
	beg := skip_space(c.text[:], p + n, c.line_end)
	c.recs[r].data = beg
	c.recs[r].aux = trim_space_back(c.text[:], c.line_end, beg)
	return line_after(c, c.line_end)
}

// A first byte that starts no block, at an empty spine, is always a paragraph. The last line
// stays separate for table conversion.
start_plain_paragraph_run :: proc(c: ^Context, start: u32) -> u32 {
	beg, end := find_plain_paragraph_run(c, start)
	r := rec_new(c, .P)
	rec := &c.recs[r]
	if c.plain_run_joined do rec.flags += {.Joined_Lines}
	if c.plain_run_literal do rec.flags += {.Plain_Inline}
	if beg > start do append(&c.lines, Line{start, beg - 1, 0})
	append(&c.lines, Line{beg, end, 0})
	rec.n_lines = beg > start ? 2 : 1
	c.leaf_rec = r
	c.leaf = .P
	c.leaf_blank = false
	return line_after(c, end)
}

// Fast path for a paragraph continuation line. Returns false when phase 2 must check for an
// interrupting block.
try_paragraph_continuation :: proc(c: ^Context) -> bool {
	if c.leaf != .P || c.blank || may_start_block(c, c.text[c.fns]) do return false
	// Lazy lines drop their indentation too.
	advance_to_fns(c)
	add_line(c)
	if c.sp == 0 && c.line_end < c.eof do append_paragraph_run(c, line_after(c, c.line_end))
	return true
}

// Compact a paragraph run into two ranges; the last line stays separate for table headers.
try_compact_paragraph_run :: proc(c: ^Context, start: u32) -> bool {
	s := c.text[:]
	if start >= c.eof || may_start_block(c, s[start]) do return false
	r := &c.recs[c.leaf_rec]
	if r.n_lines < 2 do return false
	last := &c.lines[r.line0 + r.n_lines - 1]
	prev := &c.lines[r.line0 + r.n_lines - 2]
	if start != last.end + 1 || last.beg != prev.end + 1 do return false
	if s[last.end] != '\n' || s[prev.end] != '\n' do return false
	r.flags -= {.Plain_Inline}
	p := start
	prev_end := last.end
	last_end: u32
	for {
		last_end = find_line_end(c, p)
		if last_end >= c.eof || s[last_end] != '\n' do break
		next := last_end + 1
		if next >= c.eof || may_start_block(c, s[next]) do break
		prev_end = last_end
		p = next
	}
	prev.end = prev_end
	last^ = {p, last_end, 0}
	r.flags += {.Joined_Lines}
	// The caller's line loop continues after this line.
	c.line_end = last_end
	return true
}

// Consume unindented lines that cannot interrupt the top-level paragraph.
append_paragraph_run :: proc(c: ^Context, start: u32) {
	if try_compact_paragraph_run(c, start) do return
	for p := start; p < c.eof && !may_start_block(c, c.text[p]); {
		end := find_line_end(c, p)
		c.pos = p
		c.line_end = end
		c.ptab = false
		add_line(c)
		p = line_after(c, end)
	}
}

// The list of the top container: itself, or the level below an item.
top_list :: proc(c: ^Context) -> ^Container {
	e := container_at(c, c.sp)
	return e.type == .Li ? container_at(c, c.sp - 1) : e
}

// A block was added directly inside the top container.
note_child_added :: proc(c: ^Context) {
	if c.sp == 0 do return
	e := container_at(c, c.sp)
	if is_list_or_item(e.type) {
		list := top_list(c)
		if .Blank_Pending in list.flags do list.flags += {.Loose}
	}
	e.children += 1
}

// A block inside the top container was finalized; `ends_blank` is the recursive "ends with a
// blank line" predicate for it.
note_child_closed :: proc(c: ^Context, ends_blank: bool) {
	if c.sp == 0 do return
	e := container_at(c, c.sp)
	if !ends_blank {
		e.flags -= {.Last_Child_Ends_Blank}
		return
	}
	e.flags += {.Last_Child_Ends_Blank}
	if is_list_or_item(e.type) do top_list(c).flags += {.Blank_Pending}
}

open_leaf :: proc(c: ^Context, type: Block_Type) {
	c.leaf_rec = rec_new(c, type)
	c.leaf = type
	c.leaf_blank = false
	note_child_added(c)
	c.cur_level = c.sp + 1
}

// Does a blank line close the open leaf? Code and HTML kinds 1 to 5 go on.
blank_ends_leaf :: proc(c: ^Context) -> bool {
	return c.leaf != .Code && (c.leaf != .Html || c.html_kind > 5)
}

close_leaf :: proc(c: ^Context) {
	if c.leaf == .None do return
	t := c.leaf
	c.leaf = .None
	r := c.leaf_rec
	// Indented code keeps interior blank lines and trailing spaces, but not trailing blank
	// lines.
	if t == .P || t == .Table || (t == .Code && c.code_fence_ch == 0) do rtrim_lines(c, r, t == .Code)
	if t == .P {
		if c.recs[r].n_lines != 0 && c.text[c.lines[c.recs[r].line0].beg] == '[' {
			resolve_link_defs(c, r)
			mark_task_item(c, r)
		}
		if c.recs[r].n_lines == 0 do c.recs[r].type = .None
	}
	note_child_closed(c, c.leaf_blank)
}

// GFM task list item: the item's first block is a paragraph that starts with `[ ]` or `[x]`
// and whitespace before more content. Drop the marker and flag the item; `- [x]` alone stays
// text.
mark_task_item :: proc(c: ^Context, r: u32) {
	n := c.recs[r].n_lines
	if n == 0 || c.sp == 0 do return
	e := container_at(c, c.sp)
	if e.type != .Li || e.children != 1 do return
	line := &c.lines[c.recs[r].line0]
	if line.beg + 3 > line.end do return
	unchecked := has_at(c.text[:], line.beg, "[ ]")
	if !unchecked && !has_at(c.text[:], line.beg, "[x]") && !has_at(c.text[:], line.beg, "[X]") do return
	// The trimmed first line may end at the marker only if more lines follow.
	if line.beg + 3 == line.end ? n < 2 : !is_space_byte(c.text[line.beg + 3]) do return
	c.recs[e.rec].flags += {.Task}
	if !unchecked do c.recs[e.rec].flags += {.Task_Done}
	line.beg += 3
}

// Close containers until one that can hold a leaf block is on top.
prepare_leaf_parent :: proc(c: ^Context) {
	for c.sp != 0 {
		t := container_at(c, c.sp).type
		if t != .Ul && t != .Ol do break
		close_container(c)
	}
}

push_container :: proc(c: ^Context, type: Block_Type, ch: u8, indent, start: u32) -> u32 {
	if c.sp >= NEST do return 0
	r := rec_new(c, type, {.Opener})
	c.recs[r].data = start
	note_child_added(c)
	c.sp += 1
	container_at(c, c.sp)^ = {
		type   = type,
		ch     = ch,
		indent = indent,
		rec    = r,
		line   = c.line_end,
	}
	c.cur_level = c.sp
	return r
}

// Close the top container. Callers ensure there is one and no open leaf.
close_container :: proc(c: ^Context) {
	e := container_at(c, c.sp)
	// Publish the list's looseness on its opening record.
	if .Loose in e.flags do c.recs[e.rec].flags += {.Loose}
	rec_new(c, e.type, {.Closer})
	c.sp -= 1
	// "Ends with a blank line" descends through lists and items to the last child.
	last := e.children != 0 && is_list_or_item(e.type)
	note_child_closed(c, (last ? Container_Flag.Last_Child_Ends_Blank : .Last_Line_Blank) in e.flags)
}

// Finalize every block the current line did not match. A matched leaf stays open unless
// `new_block` is set.
close_unmatched :: proc(c: ^Context, new_block: bool) {
	if c.closed do return
	c.closed = true
	if new_block || c.last_matched <= c.sp do close_leaf(c)
	n := min(c.last_matched, c.sp)
	for c.sp > n do close_container(c)
}

// Remove trailing blank lines and, unless `keep_space`, trailing whitespace, so a block never
// ends in a hard line break.
rtrim_lines :: proc(c: ^Context, r: u32, keep_space: bool) {
	rec := &c.recs[r]
	for rec.n_lines != 0 {
		line := &c.lines[rec.line0 + rec.n_lines - 1]
		end := trim_space_back(c.text[:], line.end, line.beg)
		if !keep_space do line.end = end
		if end > line.beg do break
		rec.n_lines -= 1
	}
}

// Does [p, end) hold enough fence bytes and then only spaces and tabs?
closes_fence :: proc(c: ^Context, p, end: u32) -> bool {
	q := run_end(c.text[:], p, end, c.code_fence_ch)
	return q - p >= c.code_fence_n && skip_space(c.text[:], q, end) >= end
}

// Match a block that continues at `cols` columns of indent, or across a blank line unless
// `no_blank`.
match_indent :: proc(c: ^Context, cols: u32, no_blank: bool) -> bool {
	if c.blank && no_blank do return false
	if c.indent >= cols {
		advance(c, cols)
		return true
	}
	if c.blank do advance_to_fns(c)
	return c.blank
}

// Phase 1: walk the spine, matching each open block's continuation. Returns true when the
// line was consumed: a closing code fence, a table row, or a repeated blank line.
match_open_blocks :: proc(c: ^Context) -> bool {
	start := c.pos
	// The last line was blank from its start and left a deep spine without an open leaf that
	// takes blank lines. Another blank line changes no state.
	if c.idle_blank {
		if skip_space(c.text[:], start, c.line_end) >= c.line_end do return true
		c.idle_blank = false
	}
	level := 1
	walk: for ; level <= c.sp; level += 1 {
		e := container_at(c, level)
		#partial switch e.type {
		case .Ul, .Ol:
			// List wrappers have no continuation marker of their own.
			continue
		case .Quote:
			find_first_nonspace(c)
			if c.indent > 3 || c.fns >= c.line_end || c.text[c.fns] != '>' do break walk
			advance_to_fns(c, 1)
			skip_marker_space(c)
		case:
			find_first_nonspace(c)
			if !match_indent(c, e.indent, e.type == .Li && e.children == 0) do break walk
		}
	}
	c.all_matched = level > c.sp
	c.last_matched = level - 1
	// Shallow walks are cheap enough to repeat.
	if c.blank && c.last_matched >= 8 {
		c.idle_blank =
			c.leaf != .Code && c.leaf != .Html && skip_space(c.text[:], start, c.line_end) >= c.line_end
	}
	// The open leaf is the deepest block in the spine.
	if !c.all_matched || c.leaf == .None do return false
	find_first_nonspace(c)
	matched, consumed := match_open_leaf(c)
	if consumed do return true
	if matched {
		c.last_matched = c.sp + 1
	} else {
		c.all_matched = false
	}
	return false
}

match_open_leaf :: proc(c: ^Context) -> (matched, consumed: bool) {
	#partial switch c.leaf {
	case .Code:
		if c.code_fence_ch == 0 do return match_indent(c, 4, false), false
		if c.code_fence_ch == '$' {
			if end := math_fence_end(c, c.fns, c.line_end); end != 0 {
				if end > c.fns {
					line_end := c.line_end
					advance_to_fns(c)
					c.line_end = end
					add_line(c)
					c.line_end = line_end
				}
				close_leaf(c)
				return true, true
			}
		} else if c.indent <= 3 && c.fns < c.line_end && c.text[c.fns] == c.code_fence_ch {
			if closes_fence(c, c.fns, c.line_end) {
				close_leaf(c)
				return true, true
			}
		}
		// Strip up to the opening fence's own indentation.
		if n := min(c.code_fence_off, c.indent); n != 0 do advance(c, n)
	case:
		if c.blank && (c.leaf != .Html || c.html_kind > 5) do return false, false
		if c.leaf == .Table {
			// Sparse rows can turn tiny input into gigabytes of output, so match cmark-gfm's
			// budget and close the table afterward.
			if c.table_auto_cells > MAX_TABLE_AUTO_CELLS do return false, false
			// A pipe starts no block, so the line is the next table row.
			if c.indent < 4 && c.text[c.fns] == '|' {
				advance_to_fns(c)
				add_line(c)
				return true, true
			}
		}
	}
	return true, false
}

// The spine depth once the containers this line left unmatched close.
spine_depth :: proc(c: ^Context) -> int {
	return c.closed ? c.sp : min(c.sp, c.last_matched)
}

// Phase 2: try the block starts, in the order the spec requires.
open_new_blocks :: proc(c: ^Context) {
	maybe_lazy := c.leaf == .P
	parent: Block_Type
	switch {
	case c.last_matched == 0:
		parent = .None
	case c.last_matched > c.sp:
		parent = c.leaf
	case:
		parent = container_at(c, c.last_matched).type
	}
	for parent != .Code && parent != .Html {
		find_first_nonspace(c)
		// Indented code; an indented line starts nothing else.
		if c.indent >= 4 {
			if maybe_lazy || c.blank do return
			close_unmatched(c, true)
			advance(c, 4)
			prepare_leaf_parent(c)
			open_leaf(c, .Code)
			c.code_fence_ch = 0
			return
		}
		ch := c.text[c.fns]
		switch ch {
		case '>':
			// Past the nesting limit a container start stays text, so every line treats it
			// alike.
			if spine_depth(c) >= NEST do return
			close_unmatched(c, true)
			advance_to_fns(c, 1)
			skip_marker_space(c)
			prepare_leaf_parent(c)
			push_container(c, .Quote, 0, 0, 0)
			parent = .Quote
			maybe_lazy = false
			continue
		case '#':
			if open_atx_heading(c) do return
		case '`', '~', '$':
			if open_fence(c) do return
		case '<':
			kind := scan_html_start(c, c.fns, parent != .P && !maybe_lazy)
			if kind != 0 {
				close_unmatched(c, true)
				prepare_leaf_parent(c)
				open_leaf(c, .Html)
				c.html_kind = kind
				return
			}
		}
		if (ch == '=' || ch == '-') && parent == .P && close_setext_heading(c, ch) do return
		if ch == '-' || ch == '_' || ch == '*' || ch == '=' {
			if scan_thematic_break(c, c.fns) {
				close_unmatched(c, true)
				prepare_leaf_parent(c)
				rec_new(c, .Hr)
				note_child_added(c)
				c.pos = c.line_end
				c.cur_level = c.sp
				c.skip_line = true
				return
			}
		}
		if ch == '[' && open_footnote(c) {
			parent = .Footnote
			maybe_lazy = false
			continue
		}
		if (ch >= '*' && ch <= '9' || ch == '[') && open_list_item(c, parent == .P) {
			parent = .Li
			maybe_lazy = false
			continue
		}
		// GFM tables come after the core block starts, as in cmark-gfm, so `- | -` is a list
		// item.
		if parent == .P && c.leaf == .P do open_table(c)
		return
	}
}

// The block is this line, so it never stays open.
open_atx_heading :: proc(c: ^Context) -> bool {
	n := scan_atx_start(c, c.fns)
	if n == 0 do return false
	close_unmatched(c, true)
	// A tab in the marker's trailing space leaves the column short, but nothing reads it on a
	// heading line.
	advance_to_fns(c, n)
	prepare_leaf_parent(c)
	beg := c.pos
	end := atx_content_end(c, beg, c.line_end)
	open_leaf(c, .Heading)
	c.recs[c.leaf_rec].data = c.atx_level
	// Nothing reads the true line end after a block start took the line.
	c.line_end = end
	if end > beg do add_line(c)
	close_leaf(c)
	c.pos = end
	c.cur_level = c.sp
	c.skip_line = true
	return true
}

open_fence :: proc(c: ^Context) -> bool {
	n := scan_open_fence(c, c.fns)
	if n == 0 do return false
	close_unmatched(c, true)
	offset := c.indent
	advance_to_fns(c, n)
	prepare_leaf_parent(c)
	open_leaf(c, .Code)
	r := &c.recs[c.leaf_rec]
	r.flags += {.Fenced}
	c.code_fence_ch = c.text[c.fns]
	c.code_fence_n = n
	c.code_fence_off = offset
	beg := skip_space(c.text[:], c.pos, c.line_end)
	r.data = beg
	if c.code_fence_ch == '$' {
		// A math block has no info string; text after its fence is its first line.
		r.flags += {.Math}
		r.aux = beg
		if beg < c.line_end {
			c.pos = beg
			add_line(c)
		}
	} else {
		r.aux = trim_space_back(c.text[:], c.line_end, beg)
	}
	c.pos = c.line_end
	c.skip_line = true
	return true
}

// Turn the open paragraph into a heading at a setext underline.
close_setext_heading :: proc(c: ^Context, ch: u8) -> bool {
	i := run_end(c.text[:], c.fns, c.line_end, ch)
	if skip_space(c.text[:], i, c.line_end) < c.line_end do return false
	r := c.leaf_rec
	rtrim_lines(c, r, false)
	resolve_link_defs(c, r)
	if c.recs[r].n_lines == 0 {
		close_leaf(c)
		return false
	}
	c.recs[r].type = .Heading
	c.recs[r].data = ch == '=' ? 1 : 2
	c.leaf = .None
	note_child_closed(c, false)
	c.pos = c.line_end
	c.skip_line = true
	return true
}

open_footnote :: proc(c: ^Context) -> bool {
	n := scan_footnote_def(c, c.fns)
	if n == 0 || spine_depth(c) >= NEST do return false
	close_unmatched(c, true)
	advance_to_fns(c, n)
	skip_marker_space(c)
	prepare_leaf_parent(c)
	r := push_container(c, .Footnote, 0, 4, 0)
	note_definition(c, r)
	pool := u32(len(c.pool))
	hash := normalize_label(c, c.text[:], c.fns + 2, c.fns + n - 2, true)
	append(&c.pool, ..c.label[:])
	rec := &c.recs[r]
	rec.pool = pool
	rec.label_len = u32(len(c.label))
	rec.hash = hash
	append(&c.fn_order, 0)
	return true
}

open_list_item :: proc(c: ^Context, interrupts: bool) -> bool {
	n := parse_list_marker(c, c.fns, interrupts)
	if n == 0 do return false
	type: Block_Type = c.lm_ordered ? .Ol : .Ul
	// Reuse the enclosing list when the markers are of the same type. A new list needs a level
	// for itself as well as the item.
	depth := spine_depth(c)
	same := false
	if depth != 0 {
		list := container_at(c, depth)
		same = list.type == type && list.ch == c.lm_char
	}
	if depth + (same ? 1 : 2) > NEST do return false
	close_unmatched(c, true)
	offset := c.indent
	advance_to_fns(c, n)
	// One to four columns of space after the marker belong to it, unless the line ends there;
	// otherwise the marker takes one.
	find_first_nonspace(c)
	padding := n + c.indent
	if c.blank || c.indent - 1 >= 4 {
		padding = n + 1
		skip_marker_space(c)
	} else {
		advance_to_fns(c)
	}
	if !same {
		prepare_leaf_parent(c)
		push_container(c, type, c.lm_char, 0, c.lm_start)
	}
	push_container(c, .Li, c.lm_char, offset + padding, 0)
	return true
}

open_table :: proc(c: ^Context) {
	cols := scan_table_delim_row(c, c.fns)
	if cols == 0 do return
	r := &c.recs[c.leaf_rec]
	if r.n_lines == 0 do return
	line := c.lines[r.line0 + r.n_lines - 1]
	line.end = trim_space_back(c.text[:], line.end, line.beg)
	if count_row_cells(c, line.beg, line.end) != cols do return
	// The header leaves the paragraph, which closes with what remains.
	r.n_lines -= 1
	close_leaf(c)
	open_leaf(c, .Table)
	c.table_auto_cells = 0
	r = &c.recs[c.leaf_rec]
	r.data = cols
	r.pool = u32(len(c.pool))
	append(&c.pool, ..transmute([]u8)c.columns[:cols])
	append(&c.lines, line)
	r.n_lines = 1
	c.pos = c.line_end
	c.skip_line = true
}

// Phases 2 and 3 for a line that phase 1 did not consume.
add_block_line :: proc(c: ^Context) {
	c.cur_level = c.last_matched
	open_new_blocks(c)
	add_text_to_container(c)
}

// Phase 3: attach the rest of the line to the deepest open block.
add_text_to_container :: proc(c: ^Context) {
	find_first_nonspace(c)
	// Track which blocks end with a blank line, which decides list looseness.
	level := c.cur_level
	for &e in c.container[:min(level, c.sp)] do e.flags -= {.Last_Line_Blank}
	// A consumed heading, break, table row or fence is not a blank line.
	if c.blank && !c.skip_line {
		if level > c.sp {
			c.leaf_blank = c.leaf != .Code || c.code_fence_ch == 0
		} else {
			// The last child of the current container ends with a blank line: an unmatched
			// container, the open leaf, or a closed block.
			if level < c.sp {
				c.container[level].flags += {.Last_Line_Blank}
			} else if c.leaf != .None do c.leaf_blank = true
			// Then the current container itself, unless it is a quote or an item on its
			// opening line.
			if level != 0 {
				e := container_at(c, level)
				if c.leaf == .None && level == c.sp && e.children != 0 do note_child_closed(c, true)
				if e.type != .Quote && (e.type != .Li || e.children != 0 || e.line != c.line_end) {
					e.flags += {.Last_Line_Blank}
				}
			}
		}
	} else if level > c.sp do c.leaf_blank = false
	if c.skip_line do return
	// A lazy continuation line joins the open paragraph.
	lazy :=
		c.leaf == .P && c.last_matched <= c.sp && c.cur_level == c.last_matched && !c.blank && !c.closed
	if !lazy {
		close_unmatched(c, false)
		if c.leaf == .Code || c.leaf == .Html {
			// These keep every line as it is.
			html := c.leaf == .Html
			add_line(c)
			if html && scan_html_block_end(c, c.html_kind, c.fns) do close_leaf(c)
			return
		}
		if c.blank do return
		if c.leaf == .None {
			prepare_leaf_parent(c)
			open_leaf(c, .P)
		}
	}
	advance_to_fns(c)
	add_line(c)
}

// Consume the line at `start`, whose end is `end`. The end may move past more lines.
analyze_line :: proc(c: ^Context, start, end: u32) {
	c.line_end = end
	c.pos = start
	c.col = 0
	c.ptab = false
	c.all_matched = true
	c.last_matched = 0
	c.closed = false
	c.skip_line = false
	if c.leaf == .Code && try_code_run(c) do return
	if c.sp == 0 {
		find_first_nonspace(c)
		if c.blank {
			if blank_ends_leaf(c) {
				close_leaf(c)
				return
			}
		} else {
			// At document depth phase 1 only confirms an open paragraph.
			if c.leaf == .P {
				c.last_matched = 1
				if !try_paragraph_continuation(c) do add_block_line(c)
				return
			}
			if c.leaf == .None {
				add_block_line(c)
				return
			}
		}
	}
	// Nested paragraphs match container prefixes first, then ordinary text, lazy continuation
	// too, skips the scan for block starts.
	if match_open_blocks(c) do return
	if c.sp != 0 && c.leaf == .P && try_paragraph_continuation(c) do return
	add_block_line(c)
}

// Analyze the blocks of the input [INPUT, c.eof). Returns the input length before the last
// safe append boundary, and with completion whether the last block is the first one in a list
// item.
analyze :: proc(c: ^Context) -> (safe_end: u32, first_item_block: bool) {
	clear(&c.recs)
	append(&c.recs, Record{})
	clear(&c.lines)
	clear(&c.pool)
	clear(&c.link_table)
	clear(&c.fn_order)
	clear(&c.meta)
	c.has_meta = false
	c.boundary_rec = 0
	c.math_to = 0
	c.scratch_base = (c.eof + SLACK + 15) &~ 15
	resize(&c.text, int(c.scratch_base))
	mem.zero_slice(c.text[c.eof:])
	c.src = INPUT
	// A UTF-8 byte order mark is not content.
	if has_at(c.text[:], INPUT, "\xef\xbb\xbf") do c.src = INPUT + 3
	if c.config.frontmatter do parse_frontmatter(c)
	c.sp = 0
	c.leaf = .None
	c.leaf_rec = 0
	c.plain_run_literal = false
	c.def_head = 0
	c.def_tail = 0
	c.def_count = 0
	c.hr_kill = 0
	// Each later line starts past the first-nonspace memo of the line before.
	c.fns = 0
	c.idle_blank = false
	start := c.src
	for start < c.eof {
		boundary := false
		if c.sp == 0 {
			ch := c.text[start]
			if ch == '\n' && blank_ends_leaf(c) {
				// A document-level empty line closes ordinary leaves at once.
				close_leaf(c)
				start += 1
				boundary = true
			} else if c.leaf == .None {
				next: u32
				if ch == '#' {
					next = root_heading(c, start)
				} else if ch == '`' || ch == '~' {
					next = root_fence(c, start)
				} else if !may_start_block(c, ch) {
					next = start_plain_paragraph_run(c, start)
				}
				if next != 0 {
					start = next
					continue
				}
			}
		}
		if !boundary {
			end := find_line_end(c, start)
			analyze_line(c, start, end)
			end = c.line_end >= end ? c.line_end : end
			// Freeze only newline-terminated blank lines at document depth; the closures at the
			// end of the input and open lists or code stay mutable. Inline repair touches only
			// the last block, so it cannot cross this boundary. `blank` also holds after a
			// thematic break or heading, so check the line itself.
			boundary =
				c.blank &&
				c.sp == 0 &&
				c.leaf == .None &&
				end < c.eof &&
				skip_space(c.text[:], start, end) >= end
			start = line_after(c, end)
			if !boundary do continue
		}
		// A blank line at document depth is a safe append boundary. An allowed HTML element can
		// stay open across it, so with a list the renderer decides, at an empty record.
		safe_end = start - INPUT
		if c.config.allowed != nil {
			marker := rec_new(c, .None, {.Boundary}) // first: it may move the records
			c.recs[marker].data = safe_end
		} else {
			c.boundary_rec = u32(len(c.recs))
		}
	}
	// The code leaf left open at the end, so nested and footnote code shows as incomplete.
	c.incomplete_code_rec = 0
	if c.leaf == .Code && c.code_fence_ch != 0 {
		c.incomplete_code_rec = c.leaf_rec
		// While input is incomplete, skip a code fence whose opening line has no line ending:
		// its info string can still grow. Math fences still show.
		last := c.text[c.eof - 1]
		if c.config.incomplete &&
		   c.code_fence_ch != '$' &&
		   c.recs[c.leaf_rec].n_lines == 0 &&
		   last != '\n' &&
		   last != '\r' {
			c.recs[c.leaf_rec].type = .None
			c.incomplete_code_rec = 0
		}
	}
	close_leaf(c)
	if c.sp != 0 {
		e := container_at(c, c.sp)
		first_item_block = e.type == .Li && e.children == 1
	}
	for c.sp != 0 do close_container(c)
	link_index(c)
	return
}

// Collect the content of a block, without tab padding, in the content range. It aliases the
// input when the lines are joined by LF; otherwise it is rebuilt in the scratch.
block_content :: proc(c: ^Context, r: u32) -> u32 {
	lines := rec_lines(c, r)
	alias := len(lines) != 0
	total := 0
	for line, i in lines {
		total += int(line.end - line.beg) + 1
		if i > 0 && (line.beg != lines[i - 1].end + 1 || c.text[lines[i - 1].end] != '\n') do alias = false
	}
	c.content_input_end = len(lines) == 0 ? 0 : lines[len(lines) - 1].end
	if alias {
		c.content_base = lines[0].beg
		c.content_len = c.content_input_end - c.content_base
		return c.content_len
	}
	resize(&c.text, max(len(c.text), int(c.scratch_base) + total + SLACK))
	at := c.scratch_base
	for line, i in lines {
		if i > 0 {
			c.text[at] = '\n'
			at += 1
		}
		at += u32(copy(c.text[at:], c.text[line.beg:line.end]))
	}
	mem.zero_slice(c.text[at:][:SLACK])
	c.content_base = c.scratch_base
	c.content_len = at - c.scratch_base
	return c.content_len
}

content_rebuilt :: #force_inline proc(c: ^Context) -> bool {
	return c.content_base >= c.scratch_base
}
