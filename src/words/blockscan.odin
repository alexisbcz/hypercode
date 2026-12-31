// Ported from pierre/packages/words/src/blockscan.wat (Apache-2.0)
#+private
package words

// Scanners of block starts, over the line [c.pos, c.line_end).

// Advance `count` columns into the leading spaces and tabs, expanding tabs to the next
// multiple of four. find_first_nonspace must be current, with `count` at most `c.indent`. A
// tab that crosses the target column stays partly consumed.
advance :: proc(c: ^Context, count: u32) {
	target := c.col + count
	c.ptab = false
	if c.fns - c.pos == c.indent {
		// Without wide tabs every byte is one column.
		c.pos += count
	} else {
		column := c.col
		for column < target {
			next := column + 1
			if c.text[c.pos] == '\t' {
				next = (column | 3) + 1
				if next > target {
					c.ptab = true
					break
				}
			}
			column = next
			c.pos += 1
		}
	}
	c.col = target
}

// Move the cursor `n` bytes, none of them a tab, past the first byte that is neither space
// nor tab. find_first_nonspace must be current.
advance_to_fns :: proc(c: ^Context, n: u32 = 0) {
	c.pos = c.fns + n
	c.col = c.fns_col + n
	c.ptab = false
}

// Consume one column of an optional space or tab after a marker.
skip_marker_space :: proc(c: ^Context) {
	if c.pos >= c.line_end || !is_space_byte(c.text[c.pos]) do return
	partial := c.text[c.pos] == '\t' && c.col & 3 != 3
	if !partial do c.pos += 1
	c.col += 1
	c.ptab = partial
}

// Find the first byte from the cursor that is neither space nor tab. A new line starts past
// the memo, so advancing past it is what requires a scan.
find_first_nonspace :: proc(c: ^Context) {
	if c.fns < c.pos {
		first, first_col := c.pos, c.col
		loop: for ; first < c.line_end; first += 1 {
			switch c.text[first] {
			case ' ':
				first_col += 1
			case '\t':
				first_col = (first_col | 3) + 1
			case:
				break loop
			}
		}
		c.fns = first
		c.fns_col = first_col
	}
	c.indent = c.fns_col - c.col
	c.blank = c.fns >= c.line_end
}

// Three or more matching `-`, `_` or `*`, with spaces and tabs between and after them. A scan
// from an earlier byte than where one failed on this line fails there too, so `hr_kill` keeps
// container markers from rescanning the line.
scan_thematic_break :: proc(c: ^Context, p: u32) -> bool {
	if p >= c.line_end || p < c.hr_kill do return false
	ch := c.text[p]
	if ch != '*' && ch != '_' && ch != '-' do return false
	count := 1
	i := p + 1
	for ; i < c.line_end; i += 1 {
		if c.text[i] == ch {
			count += 1
		} else if !is_space_byte(c.text[i]) do break
	}
	if count < 3 || i < c.line_end {
		c.hr_kill = i
		return false
	}
	return true
}

// One to six `#` followed by spaces, tabs, or the end of the line. Returns the bytes to
// consume and leaves the level in the context.
scan_atx_start :: proc(c: ^Context, p: u32) -> u32 {
	i := run_end(c.text[:], p, c.line_end, '#')
	n := i - p
	if n == 0 || n > 6 do return 0
	if i < c.line_end {
		if !is_space_byte(c.text[i]) do return 0
		i = skip_space(c.text[:], i, c.line_end)
	}
	c.atx_level = n
	return i - p
}

// Remove trailing space and an optional closing hash run after a space.
atx_content_end :: proc(c: ^Context, beg, line_end: u32) -> u32 {
	end := trim_space_back(c.text[:], line_end, beg)
	hash := end
	for hash > beg && c.text[hash - 1] == '#' do hash -= 1
	if hash != end && (hash == beg || is_space_byte(c.text[hash - 1])) {
		end = trim_space_back(c.text[:], hash, beg)
	}
	return end
}

// Three or more backticks or tildes; a backtick fence may not be followed by a backtick on
// the line. With the math option, `$$` opens a math block when no `$` follows on its line and
// the block closes before a blank line or the end of the input.
scan_open_fence :: proc(c: ^Context, p: u32) -> u32 {
	if p >= c.line_end do return 0
	s := c.text[:]
	ch := s[p]
	if ch != '`' && ch != '~' {
		if ch != '$' || !c.config.math do return 0
		i := run_end(s, p, c.line_end, ch)
		if i - p != 2 || find_byte(s, i, c.line_end, '$') < c.line_end do return 0
		if !math_closes(c, c.line_end) do return 0
		return line_after(c, c.line_end) < c.eof || skip_space(s, i, c.line_end) < c.line_end ? 2 : 0
	}
	i := run_end(s, p, c.line_end, ch)
	if i - p < 3 do return 0
	if ch == '`' && find_byte(s, i, c.line_end, '`') < c.line_end do return 0
	return i - p
}

// The position of the `$$` that ends the line [p, line_end), or 0. Such a line closes an open
// math block, and the text before the `$$` is its last line. An odd run of backslashes before
// it makes the first `$` TeX's `\$`.
math_fence_end :: proc(c: ^Context, p, line_end: u32) -> u32 {
	end := trim_space_back(c.text[:], line_end, p) - 2
	if end < p || !has_at(c.text[:], end, "$$") do return 0
	q := end
	for q > p && c.text[q - 1] == '\\' do q -= 1
	return (end - q) & 1 != 0 ? 0 : end
}

// Whether the math block opened on the line that ends at `line_end` closes on a later line
// before a blank line, or reaches the end of the input and stays open while streaming. As in
// TeX, display math holds no blank line, so a stray `$$` line stays text. Later lines must
// continue the opener's containers. An opener before the line that stopped a failed scan
// finds no closer either, so `math_to` keeps that line and each line is scanned once.
math_closes :: proc(c: ^Context, line_end: u32) -> bool {
	if line_end < c.math_to do return false
	depth := spine_depth(c)
	s := c.text[:]
	p := line_end
	scan: for {
		p = line_after(c, p)
		if p >= c.eof do return true
		end := find_line_end(c, p)
		// Match the containers. `pcol` is the column where byte `q` starts and `col` the column
		// consumed, which is past it inside a partly used tab.
		q := p
		pcol, col: u32
		level := 0
		for {
			f, fcol := q, pcol
			spaces: for ; f < end; f += 1 {
				switch s[f] {
				case '\t':
					fcol = (fcol | 3) + 1
				case ' ':
					fcol += 1
				case:
					break spaces
				}
			}
			if f >= end do break scan
			if level == depth {
				if math_fence_end(c, f, end) != 0 do return true
				break
			}
			level += 1
			e := &c.container[level - 1]
			#partial switch e.type {
			case .Quote:
				if fcol - col > 3 || s[f] != '>' do break scan
				q = f + 1
				pcol = fcol + 1
				col = pcol
				if q < end && is_space_byte(s[q]) {
					col += 1
					if s[q] == ' ' || col & 3 == 0 {
						q += 1
						pcol = col
					}
				}
			case .Ul, .Ol:
			case:
				// Items and footnotes need their content indent.
				want := col + e.indent
				if fcol < want do break scan
				for {
					next := s[q] == '\t' ? (pcol | 3) + 1 : pcol + 1
					if next > want do break
					q += 1
					pcol = next
				}
				col = want
			}
		}
		p = end
	}
	c.math_to = p
	return false
}

// A bullet or ordered list marker. Returns its width in bytes and leaves its kind in the
// context. A marker that interrupts a paragraph needs content and, when ordered, number 1.
parse_list_marker :: proc(c: ^Context, p: u32, interrupts: bool) -> u32 {
	s := c.text[:]
	end := c.line_end
	ch := s[p]
	q := p + 1
	start: u32 = 1
	ordered := false
	if ch != '*' && ch != '+' && ch != '-' {
		// One to nine digits, then `.` or `)`.
		q = p
		start = 0
		for q < end && q - p < 9 && is_digit(s[q]) {
			start = start * 10 + u32(s[q] - '0')
			q += 1
		}
		if q == p || q >= end || (interrupts && start != 1) do return 0
		ch = s[q]
		if ch != '.' && ch != ')' do return 0
		q += 1
		ordered = true
	}
	if q < end && !is_space_byte(s[q]) do return 0
	if interrupts && skip_space(s, q, end) >= end do return 0
	c.lm_ordered = ordered
	c.lm_char = ch
	c.lm_start = start
	return q - p
}

// A GFM footnote definition, `[^label]:` with at most 999 label characters. Returns the
// bytes to consume.
scan_footnote_def :: proc(c: ^Context, p: u32) -> u32 {
	s := c.text[:]
	if p + 4 > c.line_end || !has_at(s, p, "[^") do return 0
	q := p + 2
	n := 0
	for {
		if q >= c.line_end || n > 999 do return 0
		ch := s[q]
		if ch == '[' do return 0
		if ch == ']' do break
		if is_white_byte(ch) do return 0
		n += 1
		if ch >= 0x80 {
			_, q = utf8_at(s, q, c.line_end)
			continue
		}
		q += ch == '\\' ? 2 : 1
	}
	if q == p + 2 || s[q + 1] != ':' do return 0
	return q + 2 - p
}

// The HTML block type, 1 to 7, that starts at `p`, or 0. Type 7 may not interrupt a
// paragraph, so it needs `allow7`.
scan_html_start :: proc(c: ^Context, p: u32, allow7: bool) -> int {
	s := c.text[:]
	end := c.line_end
	if p + 1 >= end || s[p] != '<' do return 0
	if p + 4 <= end && has_at(s, p, "<!--") do return 2
	if s[p + 1] == '?' do return 3
	if p + 9 <= end && has_at(s, p, "<![CDATA[") do return 5
	if s[p + 1] == '!' do return p + 2 < end && is_alpha(s[p + 2]) ? 4 : 0
	if scan_type1(c, p + 1, end) do return 1
	// An optional `/`, then a known block tag name.
	q := p + 1
	if s[q] == '/' do q += 1
	n := scan_tag_name(c, q, end)
	if n != 0 && word_lookup(BLOCK_TAGS[:], s, q, n) {
		q += n
		if q >= end || is_white_byte(s[q]) || s[q] == '>' || has_at(s, q, "/>") do return 6
	}
	// A complete tag alone on the line.
	if !allow7 do return 0
	q = s[p + 1] == '/' ? scan_close_tag(c, p + 2, end) : scan_open_tag(c, p + 1, end)
	return q == 0 || skip_space(s, q, end) < end ? 0 : 7
}

// `pre`, `script`, `style` or `textarea` followed by whitespace, `>` or the end of the line.
scan_type1 :: proc(c: ^Context, p, end: u32) -> bool {
	n := scan_tag_name(c, p, end)
	if n == 0 || !is_raw_tag(c, p, n) do return false
	q := p + n
	return q >= end || is_white_byte(c.text[q]) || c.text[q] == '>'
}

is_raw_tag :: proc(c: ^Context, p, n: u32) -> bool {
	switch n {
	case 3:
		return has_fold_at(c.text[:], p, "pre")
	case 5:
		return has_fold_at(c.text[:], p, "style")
	case 6:
		return has_fold_at(c.text[:], p, "script")
	case 8:
		return has_fold_at(c.text[:], p, "textarea")
	}
	return false
}

// Does the line from `start` meet the end condition of an HTML block of `kind`? Kinds 6 and 7
// end at a blank line instead.
scan_html_block_end :: proc(c: ^Context, kind: int, start: u32) -> bool {
	s := c.text[:]
	end := c.line_end
	seq: string
	switch kind {
	case 1:
		for p := start;; p += 1 {
			p = find_byte(s, p, end, '<')
			if p + 2 >= end do return false
			if s[p + 1] != '/' do continue
			q := p + 2
			n := scan_tag_name(c, q, end)
			if n != 0 && q + n < end && s[q + n] == '>' && is_raw_tag(c, q, n) do return true
		}
	case 2:
		seq = "-->"
	case 3:
		seq = "?>"
	case 4:
		seq = ">"
	case 5:
		seq = "]]>"
	case:
		return false
	}
	for p := start;; p += 1 {
		p = find_byte(s, p, end, seq[0])
		if p + u32(len(seq)) > end do return false
		if has_at(s, p, seq) do return true
	}
}

// A GFM table delimiter row of at most 512 columns. Returns the column count and leaves the
// alignments in the context.
scan_table_delim_row :: proc(c: ^Context, start: u32) -> u32 {
	s := c.text[:]
	end := c.line_end
	p := skip_space(s, start, end)
	if p >= end do return 0
	if s[p] == '|' do p += 1
	cols: u32
	for {
		p = skip_space(s, p, end)
		left, right := false, false
		if p < end && s[p] == ':' {
			left = true
			p += 1
		}
		q := p
		p = run_end(s, p, end, '-')
		if p == q do return 0
		if p < end && s[p] == ':' {
			right = true
			p += 1
		}
		p = skip_space(s, p, end)
		if cols >= 512 do return 0
		c.columns[cols] = left && right ? .Center : left ? .Left : right ? .Right : .None
		cols += 1
		if p >= end do break
		if s[p] != '|' do return 0
		p += 1
		if skip_space(s, p, end) >= end do break
	}
	return cols
}

// The number of cells the line [beg, end) parses into, or 0 when it is not a table row.
count_row_cells :: proc(c: ^Context, beg, end: u32) -> u32 {
	p := beg
	if p < end && c.text[p] == '|' do p = skip_space(c.text[:], p + 1, end)
	n: u32
	for p < end {
		start := p
		p = cell_end(c, p, end)
		if p >= end {
			if p > start do n += 1
			break
		}
		n += 1
		p = skip_space(c.text[:], p + 1, end)
	}
	return n
}

// The unescaped `|` that ends the table cell at `start`, or `end`.
cell_end :: proc(c: ^Context, start, end: u32, unescape_pipe: ^bool = nil) -> u32 {
	s := c.text[:]
	p := start
	for {
		p = find_cell_boundary(s, p, end)
		if p >= end do return end
		if s[p] == '|' do return p
		if p + 1 < end && is_ascii_punct(s[p + 1]) {
			if s[p + 1] == '|' && unescape_pipe != nil do unescape_pipe^ = true
			p += 2
		} else {
			p += 1
		}
	}
}
