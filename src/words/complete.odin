// Ported from pierre/packages/words/src/complete.wat (Apache-2.0)
#+private
package words

// Completion of unfinished inline syntax while input streams in. It edits the input copy and
// the caller analyzes the blocks again.

PLACEHOLDER :: "]( streamdown:incomplete-link)"

// Write closers at `at`, innermost first, and return the position after them.
complete_closers :: proc(c: ^Context, at: u32, delims: []Complete_Delim) -> u32 {
	p := at
	#reverse for d in delims {
		for &b in c.text[p:][:d.left] do b = d.ch
		p += d.left
	}
	return p
}

// The input position of a content offset. Rebuilt content finds it through the record's lines.
complete_input_at :: proc(c: ^Context, r, offset: u32) -> u32 {
	if !content_rebuilt(c) do return c.content_base + offset
	off := offset
	lines := rec_lines(c, r)
	for line in lines {
		size := line.end - line.beg
		if off <= size do return line.beg + off
		off -= size + 1
	}
	return lines[len(lines) - 1].end
}

// Load the content that completion may repair: the last block, or the last cell of a table
// row. False when more input cannot change it.
complete_content :: proc(c: ^Context, r: u32) -> bool {
	rec := c.recs[r]
	line := c.lines[rec.line0 + rec.n_lines - 1]
	if rec.type == .P {
		// A paragraph can continue after one line break and indentation.
		next := line_after(c, skip_space(c.text[:], line.end, c.eof))
		if skip_space(c.text[:], next, c.eof) < c.eof do return false
		block_content(c, r)
		return true
	}
	// Headings, table rows, and HTML lines end at their line break. Raw HTML that is dropped or
	// shows as text needs no repair.
	if find_line_end(c, line.end) < c.eof || (rec.type == .Html && c.config.skip_html) do return false
	if rec.type == .Heading {
		block_content(c, r)
		return true
	}
	beg := line.beg
	if rec.type == .Table {
		for p := beg; true; {
			p = find_cell_boundary(c.text[:], p, line.end)
			if p >= line.end do break
			if c.text[p] == '\\' {
				p += is_ascii_punct(c.text[p + 1]) ? 2 : 1
			} else {
				p += 1
				beg = p
			}
		}
		beg = skip_space(c.text[:], beg, line.end)
	}
	c.content_base = beg
	c.content_len = line.end - beg
	c.content_input_end = line.end
	return true
}

Complete_Bracket :: enum {
	Not_Link,
	Wait, // text for now; a label inside another bracket leaves that one unusable too
	Pending, // an unfinished destination or label: the rest is hidden
	Link,
}

// What the bracket that closes at content offset `p` is so far, and for a link its end.
complete_bracket :: proc(c: ^Context, link: Complete_Link, p, e: u32, nested: bool) -> (Complete_Bracket, u32) {
	if .Not_Link in link.flags do return .Not_Link, 0
	pending: Complete_Bracket = .After_Math in link.flags ? .Not_Link : .Pending
	s := c.text[:]
	base := c.content_base
	q := p + 1
	end := base + e
	switch q < e ? s[base + q] : 0 {
	case '(':
		no_inline: {
			t := skip_ws(s, base + q + 1, end)
			if t >= end do return pending, 0
			c.link_dest_at_end = false
			next, ok := scan_link_dest(c, t, end)
			if !ok {
				if c.link_dest_at_end do return pending, 0
				break no_inline
			}
			t = skip_ws(s, next, end)
			if t >= end do return pending, 0
			if t != next {
				if title := scan_link_title(s, t, end); title != 0 {
					t = skip_ws(s, title, end)
					if t >= end do return pending, 0
				} else if s[t] == '(' || s[t] == '"' || s[t] == '\'' {
					// An opened title has not ended yet.
					return pending, 0
				}
			}
			if s[t] == ')' do return .Link, t + 1 - base
		}
	case '[':
		// `[text][label` waits for its label the same way.
		t := base + q + 1
		if find_byte(s, t, end, ']') >= end && find_byte(s, t, end, '[') >= end do return pending, 0
	}
	// A reference, found as inline analysis finds it. A resolved one stops the brackets around
	// it from being links.
	t := q
	if next := scan_link_label(s, base + q, end); next != 0 do t = next - base
	def := t - q > 2 ? lookup_label(c, q + 1, t - 1, false) : lookup_label(c, link.at, p, false)
	if def != 0 do return .Link, t
	// A delivery can stop between a label's `]` and its `(`. Inline analysis repairs that label
	// if nothing else resolves it.
	if q >= e && link.flags & {.Image, .Footnote, .After_Math} == {} && c.content_input_end == c.eof {
		if nested do return .Wait, 0
		c.complete_closed_label_end = c.eof
		c.repair_closed_label = true
		return .Link, q
	}
	return .Not_Link, 0
}

// The syntax left open at the end of the content.
Complete_State :: struct {
	depth: int, // open delimiter runs
	links: int, // open brackets
	cut:   u32, // content offset where the shown text ends
	tick:  u32, // length of an open code span's run
	dirty: u32, // where a run ends that pairs only while it cannot open
	join:  u32, // where a run ends that is the first half of a closer
}

// Scan the content as the parser does: skip code spans, raw HTML, link destinations, and bare
// URLs, and pair closers with a bounded stack of open delimiter runs (flanking, nearest
// opener, rule of three). False when nothing may be repaired.
complete_scan :: proc(c: ^Context, type: Block_Type, first_item_block: bool) -> (st: Complete_State, ok: bool) {
	s := c.text[:]
	base := c.content_base
	e := c.content_len
	st.cut = e
	// The start of a task marker stays hidden until the item shows what it is.
	if first_item_block && e <= 3 && type == .P && s[base] == '[' {
		ch := s[base + 1]
		if e == 1 || ((ch == ' ' || ch | 32 == 'x') && (e == 2 || s[base + 2] == ']')) {
			st.cut = 0
			return st, true
		}
	}
	math := false // open math: what follows is never repaired
	extra := 0 // brackets past the limit are only counted
	escaped: u32 // the end of the last escape
	p: u32
	for {
		for p < e && !byte_in(s[base + p], {0x1400441000000000, 0x40000001b8000000}) do p += 1
		if p >= e do return st, true
		ch := s[base + p]
		if ch == '<' {
			q, t := base + p, base + e
			c.tag_at_end = false
			n := scan_autolink_uri(s, q, t)
			if n == 0 do n = scan_autolink_email(s, q, t)
			if n == 0 do n = scan_html_any(c, q, t)
			if n != 0 {
				p = n - base
				continue
			}
			// An unfinished tag on the last line is dropped with what follows it. A `<` right
			// after a word is more likely a comparison or a generic type.
			if c.tag_at_end && !math && (p == 0 || !is_alnum(s[q - 1])) && find_byte(s, q, t, '\n') >= t {
				st.cut = p
				return st, true
			}
			p += 1
			continue
		}
		// Raw HTML keeps everything but an unfinished tag.
		if type == .Html {
			p += 1
			continue
		}
		switch ch {
		case '\\':
			p += p + 1 < e && is_ascii_punct(s[base + p + 1]) ? 2 : 1
			// An escaped `!` before a `[` starts no image.
			escaped = p
			continue
		case ':':
			clear(&c.marks)
			c.bracket_sp = st.links + extra
			if len(c.config.inline_islands) != 0 {
				next, pending := scan_directive(c, p, e, false)
				if pending do return st, false
				if next > p + 1 {
					p = next
					continue
				}
			}
			p = try_url_autolink(c, p, e)
			continue
		case '.':
			clear(&c.marks)
			c.bracket_sp = st.links + extra
			p = try_www_autolink(c, p, e)
			continue
		case '[':
			if st.links < len(c.complete_links) {
				link := Complete_Link {
					at    = p + 1,
					depth = u32(st.depth),
				}
				if math do link.flags += {.After_Math}
				if p != escaped && s[base + p - 1] == '!' do link.flags += {.Image}
				if s[base + p + 1] == '^' do link.flags += {.Footnote}
				c.complete_links[st.links] = link
				st.links += 1
			} else {
				extra += 1
			}
			p += 1
			continue
		case ']':
			if extra > 0 {
				extra -= 1
				p += 1
				continue
			}
			if st.links == 0 {
				p += 1
				continue
			}
			link := c.complete_links[st.links - 1]
			kind, end := complete_bracket(c, link, p, e, st.links > 1)
			switch kind {
			case .Not_Link:
				st.links -= 1
				p += 1
			case .Wait:
				st.links = 0
				p += 1
			case .Pending:
				st.cut = p
				return st, true
			case .Link:
				// Emphasis opened in a link's text cannot close outside it.
				st.depth = min(st.depth, int(link.depth))
				st.links -= 1
				p = end
				// A link cannot hold a link, so brackets below this one stop being links.
				if .Image not_in link.flags {
					for &below in c.complete_links[:st.links] {
						if .Image not_in below.flags do below.flags += {.Not_Link}
					}
				}
			}
			continue
		}
		// [p, q) is the run of `ch` bytes.
		q := run_end(s, base + p, base + e, ch) - base
		n := q - p
		if ch == '$' {
			// Math is skipped whole. An opener the content ends in can still become math, unless
			// it is a lone `$` before a digit, likely a price. For now the parser reads it as
			// text, so the scan goes on to pair what follows.
			if c.config.math {
				clear(&c.marks)
				q = handle_dollar(c, p, e)
				if c.math_at_end && !(n == 1 && is_digit(s[base + q])) do math = true
			}
			p = q
			continue
		}
		if ch == '`' {
			if t := scan_to_closing_backticks(c, q, e, n); t != 0 {
				p = t
				continue
			}
			// Without a closing run the rest is code and gets closing ticks. A run over 255 never
			// pairs, closing ticks would join a tick that ends the content, and after open math
			// nothing is repaired: then the run is text.
			if n <= 255 && !math {
				if s[trim_space_back(s, base + e, base + q) - 1] != '`' {
					st.tick = n
					return st, true
				}
			}
			p = q
			continue
		}
		flags, inside, cjk := delim_flags(c, p, q, e, ch)
		if ch == '~' {
			// Three or more tildes are text.
			if n > 2 {
				p = q
				continue
			}
		} else if ch == '_' && inside do flags = {}
		left := n // delimiters of the run that are not used yet
		if .Can_Close in flags {
			left = complete_close_run(c, &st, ch, n, q, e, .Can_Open in flags)
		}
		if .Can_Open in flags && left != 0 {
			// Past the limit the stack would no longer follow the parser.
			if st.depth >= len(c.complete_delims) do return st, false
			// Not repaired: runs inside a word, often arithmetic; runs over three; a lone `~`,
			// usually "about"; what a closer left; and runs after open math.
			no_closer := (inside && !cjk) || n > 3 || math || left != n || (ch == '~' && n == 1)
			c.complete_delims[st.depth] = {
				ch        = ch,
				can_close = .Can_Close in flags,
				no_closer = no_closer,
				mod3      = n % 3,
				left      = left,
				at        = q,
			}
			// The closer of a `~~` below a tilde run that stays open would meet that run first
			// and pair with nothing.
			if no_closer && ch == '~' {
				for &below in c.complete_delims[:st.depth] do if below.ch == '~' do below.no_closer = true
			}
			st.depth += 1
		}
		p = q
	}
}

// Close open delimiter runs with the `n` delimiters that end at `q`, as the parser does: take
// the nearest opener of this character that the rule of three allows, then the ones below it
// while the run lasts. Returns the delimiters left.
complete_close_run :: proc(c: ^Context, st: ^Complete_State, ch: u8, n, q, e: u32, can_open: bool) -> u32 {
	left := n
	lowest := st.depth
	for t := st.depth - 1; t >= 0; t -= 1 {
		top := &c.complete_delims[t]
		if top.ch != ch do continue
		// The rule of three rejects these lengths when the closer can open or the opener can
		// close. A run that pairs at such lengths must stay unable to open.
		third := n % 3 != 0 && (top.mod3 + n) % 3 == 0
		if third && (can_open || top.can_close) do continue
		if third do st.dirty = q
		// Openers above a match are dead.
		lowest = t
		st.depth = t
		if top.left > left {
			// The opener outlasts the run. When one delimiter of a pair ends the content and
			// closed nothing else, it may be the first half of the closer: the opener stays
			// whole. Elsewhere tildes pair only at equal lengths, and both runs are done.
			keep := true
			if top.mod3 == 2 {
				if q >= e && left == n {
					st.join = q
					left = 0
				} else if ch == '~' do keep = false
			}
			top.left -= left
			if keep do st.depth = t + 1
			left = 0
			break
		}
		// A tilde run pairs once.
		left = ch == '~' ? 0 : left - top.left
		if left == 0 do break
	}
	// Emphasis opened before a bracket can close inside it. A link's text cannot do that, and if
	// an unfinished image is dropped, the closer goes with it and the opener is open again.
	#reverse for &link in c.complete_links[:st.links] {
		if int(link.depth) <= lowest do break
		link.depth = min(link.depth, u32(st.depth))
		link.flags += {.Lost_Opener}
	}
	return left
}

// Complete a streaming input after block analysis. Only the last block is scanned. When
// unsure a closer would pair, this writes none: an unpaired closer shows as text the user did
// not type. Returns whether the input changed. `first_item_block`: the last block is the first
// one of a list item, where `[x]` marks a task.
complete :: proc(c: ^Context, first_item_block: bool) -> bool {
	r := c.leaf_rec
	if r == 0 do return false
	rec := c.recs[r]
	// A paragraph proved literal holds no syntax to repair.
	if rec.n_lines == 0 || rec.type == .Code || .Plain_Inline in rec.flags do return false
	if !complete_content(c, r) || c.content_len == 0 do return false
	inline_reset(c)
	st, ok := complete_scan(c, rec.type, first_item_block)
	if !ok do return false
	s := c.text[:]
	base := c.content_base
	depth := st.depth
	delims := c.complete_delims[:]

	// An unfinished image is dropped with what opened in its text. Below it, an open bracket
	// that can still be a link keeps its text and gets a placeholder destination in place of a
	// partial one.
	open: u32
	kept := 0 // the runs whose closers stay outside the pending link's text
	#reverse for link in c.complete_links[:st.links] {
		if .Image in link.flags && .After_Math not_in link.flags {
			st.cut = link.at - 2
			// The stack lost an opener to a closer in the image: it no longer follows the parser,
			// so nothing gets closers.
			if .Lost_Opener in link.flags do depth = 0
			st.tick = 0
			continue
		}
		if link.flags & {.Not_Link, .Footnote, .After_Math} == {} {
			open = link.at
			// A closer in this bracket's text took an opener before it, which a link's text cannot
			// do: what the text opened is not known.
			if .Lost_Opener in link.flags do depth = int(link.depth)
			// After `][` the placeholder's `]` could end the label of a reference, and its
			// destination would show as text.
			if open > 1 && s[base + open - 2] == ']' do open = 0
			if open != 0 do kept = int(link.depth)
		}
		break
	}

	// Closers go before trailing whitespace, so streamed spaces do not toggle formatting. They
	// cannot follow an unescaped `\`, which would escape them: a `\` that ends a word is
	// replaced; one before or after whitespace stays after the closers.
	backslash: u32
	close_at, at: u32
	last: u8 // the byte before the closers
	glue := false // after punctuation a longer run may be able to open too
	place: for {
		close_at = st.cut
		trim: for {
			for close_at > 0 {
				cp := utf8_before(s, base + close_at, base)
				if !is_white_cp(cp) do break
				close_at -= cp < 0x80 ? 1 : cp < 0x800 ? 2 : 3
			}
			// Inside an unfinished code span a `\` is code.
			if st.tick != 0 do break
			q := close_at
			for q > 0 && s[base + q - 1] == '\\' do q -= 1
			backslash = (close_at - q) & 1
			if backslash == 0 do break
			// A `\` that ends a bare URL is no escape, and closers before or after it would change
			// where the URL ends. Wait for more bytes.
			if close_at == c.last_mark_end do return false
			skip := close_at < st.cut
			if !skip {
				if close_at - q == 1 do skip = is_white_cp(utf8_before(s, base + q, base))
				// A placeholder right after it would be escaped, so it goes.
				if skip && open != 0 do st.cut = q
			}
			if !skip do break
			close_at -= 1
		}
		at = close_at - backslash
		// Openers at or after the cut went with it.
		for depth > 0 && delims[depth - 1].at > st.cut do depth -= 1
		kept = min(kept, depth)
		last = s[base + at - 1]
		glue = false
		// Closers join the run [q, at) of delimiters typed before them. In an unfinished code span
		// they are code.
		if st.tick != 0 || at == 0 || (last != '*' && last != '_' && last != '~') do break
		q := at - 1
		for q > 0 && s[base + q - 1] == last do q -= 1
		before: u32 = q == 0 ? ' ' : utf8_before(s, base + q, base)
		glue = is_punct_cp(before)
		opener := depth > 0 && at == delims[depth - 1].at
		// A run after whitespace cannot close, and neither can an opener: closers glued to it
		// would turn the text literal. When openers below it get closers, the run waits for the
		// bytes that decide what it is. Else an opener only loses its own closers. A lone `~` is
		// text that closers can follow.
		if opener || (is_white_cp(before) && !(last == '~' && at - q == 1)) {
			t := opener ? depth - 1 : depth
			for t > kept && delims[t - 1].no_closer do t -= 1
			if t > kept {
				st.cut = q
				continue place
			}
			if opener && depth > kept do depth -= 1
		}
		break
	}
	// A closing tick run would join a run that ends the content. The scan stopped at the opening
	// run, so a pending link may have syntax after it that was never read.
	if st.tick != 0 && last == '`' {
		st.tick = 0
		open = 0
		kept = 0
	}
	join := st.join != 0 && st.join == at
	before_closers: u8 = st.tick != 0 ? '`' : last
	depth = complete_drop_closers(c, depth, kept, Complete_Edge{
		open     = open != 0,
		followed = open != 0 || (close_at < st.cut && s[base + close_at] == '\\'),
		join     = join,
		glue     = glue,
		last     = before_closers,
	})
	closers := st.tick
	for d in delims[kept:depth] do closers += d.left
	// The delimiters typed before the closers paired at lengths the rule of three allows only to
	// a run that cannot open. After punctuation, closers or a placeholder right after the run
	// let it open: wait.
	if st.dirty == at && !join && glue && (closers != 0 || open != 0) do return false
	if closers == 0 && open == 0 && st.cut >= c.content_len do return false
	// After `[label]:` a paragraph still waits for a link destination, and closers would be one.
	if last == ':' && rec.type == .P && scan_link_label(s, base, base + at) == base + at - 1 do return false

	from := complete_input_at(c, r, close_at)
	// A heading's closing `#` run is not content and the closers replace it.
	to := c.eof
	if st.cut < c.content_len {
		to = complete_input_at(c, r, st.cut)
	} else if rec.type == .Heading {
		to = c.lines[rec.line0 + rec.n_lines - 1].end
	}
	// A placeholder or a tick after the space of a bare list marker would give that item content,
	// and an item with content ends the paragraph.
	if (open != 0 || st.tick != 0) && rec.type == .P {
		line := rec.line0 + rec.n_lines - 1
		for c.lines[line].beg > from do line -= 1
		c.line_end = from
		q := c.lines[line].beg
		if q + parse_list_marker(c, q, false) >= from do to = from
	}
	complete_write(c, st.tick, closers, backslash, from, to, open != 0, kept, depth, rec.type)
	return true
}

Complete_Edge :: struct {
	open:     bool, // a placeholder separates the closers on its two sides
	followed: bool, // punctuation follows the inner closers
	join:     bool, // the delimiters before the closers are the first half of one
	glue:     bool,
	last:     u8,
}

// Zero the closers of openers that cannot get them, last closer first, and drop such openers
// from the top of the stack.
//
// When punctuation follows a closer run (another run, the placeholder's `]`, or a kept `\`) it
// may also open. Then the rule of three rejects run length L for opener length n when
// L % 3 != 0 and (L + n) % 3 == 0. Delimiters typed just before the closers add an unknown
// length, which the rule may reject too unless they are the first half of a closer. Two `~~`
// closers in a row are text.
complete_drop_closers :: proc(c: ^Context, count, kept: int, edge: Complete_Edge) -> int {
	delims := c.complete_delims[:]
	run: u8 // the character of the current closer run
	length: u32
	rejects: u32 // a bit per n % 3 the rule applies to
	followed := false
	for t in 0 ..< count {
		if t == kept {
			run = 0
			followed = edge.followed
		}
		top := &delims[t]
		drop := top.no_closer
		if !drop {
			same := top.ch == run
			after := followed || (run != 0 && !same)
			total := top.left + (same ? length : 0)
			bits := same ? rejects : 0
			if after || top.can_close do bits |= 1 << top.mod3
			drop =
				(same && top.ch == '~') ||
				((top.can_close || (after && edge.glue)) && top.ch == edge.last && !edge.join) ||
				bits >> (3 - total % 3) & 1 != 0
			if !drop {
				followed = after
				length = total
				rejects = bits
				run = top.ch
			}
		}
		if drop do top.left = 0
	}
	// Leave an opener that gets closers on top of the pending link's text.
	depth := count
	for depth > kept && delims[depth - 1].left == 0 do depth -= 1
	// Tildes typed right before a `~~` closer join its run. When they are its first half, one more
	// tilde finishes it, as one more delimiter does for any other pair. Else the closer would be
	// a run that closes nothing.
	if depth > kept {
		top := &delims[depth - 1]
		if top.ch == edge.last && (edge.join || edge.last == '~') do top.left = u32(edge.join)
	}
	return depth
}

// Replace [start, stop) and what follows it with its text, the closers and the placeholder.
complete_write :: proc(
	c: ^Context,
	tick, closers, replaced, start, stop: u32,
	open: bool,
	kept, depth: int,
	type: Block_Type,
) {
	from, to := start, stop
	// Only closers written right after a `\` turn it into an escape. Before whitespace it stays as
	// text, and before a line break it is a hard break.
	backslash := closers == 0 && (!open || from < to) ? 0 : replaced
	// Ticks stay on the last line: after a line break they could start a fence.
	if tick != 0 {
		for from < to && c.text[from] != '\n' && c.text[from] != '\r' do from += 1
	}
	outer: u32
	for d in c.complete_delims[:kept] do outer += d.left
	resize(&c.text, max(len(c.text), int(to + closers + outer) + len(PLACEHOLDER) + SLACK))
	tail := from - backslash
	copy(c.text[tail + closers:], c.text[from:to])
	to = to - backslash + closers
	for &b in c.text[tail:][:tick] do b = '`'
	complete_closers(c, tail + tick, c.complete_delims[kept:depth])
	if open {
		// The writer shows no URL for this destination. The space keeps the line from becoming a
		// link reference definition: a bare destination that ends in `(` is never valid.
		c.has_placeholder = true
		c.complete_placeholder = to + 3
		copy(c.text[to:], PLACEHOLDER)
		to = complete_closers(c, to + u32(len(PLACEHOLDER)), c.complete_delims[:kept])
	}
	if c.config.math && type == .P {
		// A `$$` line opens a math block unless a blank line comes before the end of the input,
		// and the scan for it reads raw lines, also those of later blocks. Text after the trailing
		// blank lines, or a cut that drops them, could open one, so end the input with a blank
		// line. A last line of spaces is blank already. After a line break, or with no input
		// left, a space makes one: a second line break would end a blank line, which is a safe
		// append boundary.
		q := trim_space_back(c.text[:], to, INPUT)
		if q == INPUT || c.text[q - 1] == '\n' || c.text[q - 1] == '\r' {
			if q == to {
				c.text[to] = ' '
				to += 1
			}
		} else {
			c.text[to] = '\n'
			c.text[to + 1] = ' '
			to += 2
		}
	}
	c.eof = to
}
