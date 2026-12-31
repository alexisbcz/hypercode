// Ported from pierre/packages/words/src/link.wat (Apache-2.0)
#+private
package words

import "base:intrinsics"

// Append the caseless key of `cp`.
append_fold :: proc(dst: ^[dynamic]u8, cp: u32) {
	lo, hi := 0, len(FOLD_RUNS)
	for lo < hi {
		mid := (lo + hi) >> 1
		if cp >= FOLD_RUNS[mid].lo {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo > 0 {
		run := FOLD_RUNS[lo - 1]
		if cp <= run.hi && (cp - run.lo) % run.stride == 0 {
			append_utf8(dst, u32(i32(cp) + run.delta))
			return
		}
	}
	lo, hi = 0, len(FOLD_MULTIS)
	for lo < hi {
		mid := (lo + hi) >> 1
		if FOLD_MULTIS[mid].cp < cp {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo < len(FOLD_MULTIS) && FOLD_MULTIS[lo].cp == cp {
		append(dst, FOLD_MULTIS[lo].text)
	} else {
		append_utf8(dst, cp)
	}
}

// Case fold [start, end), trim it, and collapse inner whitespace into single spaces, in
// `c.label`. A 1 byte goes first in a footnote label, which keeps most of them apart from link
// labels in the reference table. Returns the hash.
normalize_label :: proc(c: ^Context, s: []u8, start, end: u32, footnote: bool) -> u32 {
	clear(&c.label)
	if footnote do append(&c.label, 1)
	prefix := len(c.label)
	space := false
	for p := start; p < end; {
		ch := byte_at(s, p)
		if is_white_byte(ch) {
			space = true
			p += 1
			continue
		}
		if space && len(c.label) > prefix do append(&c.label, ' ')
		space = false
		if ch - 1 < 0x7f {
			append(&c.label, ch - 'A' <= 25 ? ch + 32 : ch)
			p += 1
			continue
		}
		cp: u32
		cp, p = utf8_at(s, p, end)
		append_fold(&c.label, cp)
	}
	hash := c.hash_seed
	for ch in c.label do hash = (hash ~ u32(ch)) * 16777619
	return hash
}

// A link label from `[`. Returns the position past `]`, or 0. The label holds at most 999
// characters.
scan_link_label :: proc(s: []u8, p, end: u32) -> u32 {
	if p >= end || s[p] != '[' do return 0
	q := p + 1
	for n := 0; n <= 999; n += 1 {
		if q >= end || s[q] == '[' do return 0
		if s[q] == ']' do return q + 1
		if s[q] == '\\' {
			q += 1
			if q < end && is_ascii_punct(s[q]) {
				q += 1
				n += 1
			}
		} else {
			_, q = utf8_at(s, q, end)
		}
	}
	return 0
}

// A link destination. `at_end` is set when it fails only because the input ended.
scan_link_dest :: proc(c: ^Context, p, end: u32) -> (next: u32, ok: bool) {
	if p >= end do return
	s := c.text[:]
	i := p
	if s[p] == '<' {
		// `<...>`: no line ending or unescaped `<`; `\` skips the next byte.
		for {
			i += 1
			if i >= end {
				c.link_dest_at_end = true
				return
			}
			switch s[i] {
			case '\\':
				i += 1
			case '\n', '<':
				return
			case '>':
				return i + 1, true
			}
		}
	}
	depth := 0
	scan: for i < end {
		ch := s[i]
		switch {
		case ch == '\\':
			if i + 1 < end && is_ascii_punct(s[i + 1]) do i += 1
		case ch == '(':
			depth += 1
			if depth > 32 do return
		case ch == ')':
			if depth == 0 do break scan
			depth -= 1
		case ch - 1 < 32 || ch == 127:
			if i == p do return
			break scan
		}
		i += 1
	}
	if depth != 0 {
		c.link_dest_at_end = i >= end
		return
	}
	return i, true
}

// A link title in double quotes, single quotes or parentheses. Returns its end, or 0.
scan_link_title :: proc(s: []u8, p, end: u32) -> u32 {
	if p >= end do return 0
	close := s[p]
	if close == '(' {
		close = ')'
	} else if close != '"' && close != '\'' do return 0
	for q := p + 1; q < end; q += 1 {
		if s[q] == '\\' && q + 1 < end && is_ascii_punct(s[q + 1]) {
			q += 1
			continue
		}
		if s[q] == close do return q + 1
		// The parenthesised form may not contain an unescaped `(`.
		if close == ')' && s[q] == '(' do return 0
	}
	return 0
}

// Skip spaces and tabs, at most one line ending, then spaces and tabs again.
skip_line_space :: proc(s: []u8, start, end: u32) -> u32 {
	p := skip_space(s, start, end)
	return p < end && s[p] == '\n' ? skip_space(s, p + 1, end) : p
}

// A link reference definition at `start`. The ranges are positions in the text, and `next` is
// past its line ending.
Link_Definition :: struct {
	label_beg, label_end: u32,
	dest_beg, dest_end:   u32,
	title_beg, title_end: u32,
	next:                 u32,
}

scan_link_definition :: proc(c: ^Context, start, end: u32) -> (def: Link_Definition, ok: bool) {
	s := c.text[:]
	pos := scan_link_label(s, start, end)
	if pos == 0 do return
	def.label_beg = start + 1
	def.label_end = pos - 1
	if skip_ws(s, def.label_beg, def.label_end) >= def.label_end do return
	if pos >= end || s[pos] != ':' do return
	pos = skip_line_space(s, pos + 1, end)
	q := scan_link_dest(c, pos, end) or_return
	if q == pos do return
	angle := u32(s[pos] == '<')
	def.dest_beg = pos + angle
	def.dest_end = q - angle
	// Only spaces may follow an optional title on its line; otherwise the title is dropped and
	// the destination must end the line.
	after := q
	pos = skip_line_space(s, q, end)
	if pos != q {
		if title := scan_link_title(s, pos, end); title != 0 {
			after = title
			def.title_beg = pos + 1
			def.title_end = title - 1
		}
	}
	for {
		pos = skip_space(s, after, end)
		if pos >= end || s[pos] == '\n' do break
		if after == q do return
		after = q
		def.title_beg, def.title_end = 0, 0
	}
	def.next = pos + u32(pos < end)
	return def, true
}

// Parse link reference definitions off the front of a paragraph and drop their text.
resolve_link_defs :: proc(c: ^Context, r: u32) {
	if c.recs[r].n_lines == 0 do return
	first := c.lines[c.recs[r].line0]
	if c.text[first.beg] != '[' do return
	// A label closed on the first line must be followed by `:`. Rejecting `[text](...)` here
	// avoids rebuilding the paragraph content.
	pos := scan_link_label(c.text[:], first.beg, first.end)
	if pos != 0 && (pos >= first.end || c.text[pos] != ':') do return
	length := block_content(c, r)
	base := c.content_base
	off: u32
	for {
		def, ok := scan_link_definition(c, base + off, base + length)
		if !ok do break
		pool := u32(len(c.pool))
		hash := normalize_label(c, c.text[:], def.label_beg, def.label_end, false)
		append(&c.pool, ..c.label[:])
		append(&c.pool, ..c.text[def.dest_beg:def.dest_end])
		append(&c.pool, ..c.text[def.title_beg:def.title_end])
		at := rec_new(c, .Linkdef)
		rec := &c.recs[at]
		rec.pool = pool
		rec.label_len = u32(len(c.label))
		rec.data = def.dest_end - def.dest_beg
		rec.aux = def.title_end - def.title_beg
		rec.hash = hash
		note_definition(c, at)
		off = def.next - base
	}
	if off == 0 do return
	rec := &c.recs[r]
	if skip_ws(c.text[:], base + off, base + length) >= base + length {
		// A paragraph made of nothing but definitions leaves no content.
		rec.n_lines = 0
		return
	}
	// Drop the consumed prefix and adjust the first remaining line.
	acc: u32
	for rec.n_lines != 0 {
		line := &c.lines[rec.line0]
		size := line.end - line.beg
		if off <= acc + size {
			line.beg += off - acc
			break
		}
		acc += size + 1
		rec.line0 += 1
		rec.n_lines -= 1
	}
}

// Chain definitions in source order so link_index skips other blocks.
note_definition :: proc(c: ^Context, r: u32) {
	if c.def_tail != 0 {
		c.recs[c.def_tail].def_next = r
	} else {
		c.def_head = r
	}
	c.def_tail = r
	c.def_count += 1
}

// Build the open-addressed reference table. The first definition of a label wins.
link_index :: proc(c: ^Context) {
	c.rec_end = u32(len(c.recs))
	c.fn_used = 0
	if c.def_count == 0 do return
	slots: u32 = 16
	for slots < c.def_count * 2 do slots <<= 1
	resize(&c.link_table, int(slots))
	for &slot in c.link_table do slot = 0
	for r := c.def_head; r != 0; r = c.recs[r].def_next {
		rec := &c.recs[r]
		slot := link_slot(c, c.pool[rec.pool:][:rec.label_len], rec.hash, rec.type)
		if slot^ == 0 do slot^ = r
	}
}

// The table entry for a normalized label: the one with its first definition, or the empty one
// where that would go. Footnote labels carry a 1 prefix, which a link label can also start
// with, so the type counts too.
link_slot :: proc(c: ^Context, label: []u8, hash: u32, type: Block_Type) -> ^u32 {
	mask := u32(len(c.link_table) - 1)
	i := hash * 0x9e3779b1 >> intrinsics.count_leading_zeros(mask)
	for {
		slot := &c.link_table[i]
		if slot^ == 0 do return slot
		rec := &c.recs[slot^]
		if rec.type == type && string(c.pool[rec.pool:][:rec.label_len]) == string(label) do return slot
		i = (i + 1) & mask
	}
}

// Look up the label [beg, end) of the content as a footnote or link label. Returns the record
// of its definition, or 0.
lookup_label :: proc(c: ^Context, beg, end: u32, footnote: bool) -> u32 {
	// With no definitions there is nothing to normalize the text for.
	if len(c.link_table) == 0 || beg >= end do return 0
	hash := normalize_label(c, c.text[:], c.content_base + beg, c.content_base + end, footnote)
	return link_slot(c, c.label[:], hash, footnote ? .Footnote : .Linkdef)^
}

has_definitions :: #force_inline proc(c: ^Context) -> bool {
	return len(c.link_table) != 0
}
