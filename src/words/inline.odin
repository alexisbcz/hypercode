// Ported from pierre/packages/words/src/inline.wat (Apache-2.0)
#+private
package words

// Inline analysis records every construct of one content buffer as a mark, in input order, so
// rendering is one merge walk of text and marks. Emphasis is resolved afterwards over the
// delimiter marks, as in the spec appendix. Positions are content offsets.

mark_new :: proc(c: ^Context, mark: Mark) -> i32 {
	append(&c.marks, mark)
	c.last_mark_end = mark.end
	return i32(len(c.marks) - 1)
}

delim_remove :: proc(c: ^Context, i: i32) {
	m := &c.marks[i]
	if .In_List not_in m.flags do return
	m.flags -= {.In_List}
	if m.prev >= 0 {
		c.marks[m.prev].next = m.next
	} else {
		c.delim_head = m.next
	}
	if m.next >= 0 {
		c.marks[m.next].prev = m.prev
	} else {
		c.delim_tail = m.prev
	}
}

// Reset the state of a leaf. Completion scans with the same handlers.
inline_reset :: proc(c: ^Context) {
	c.literal_needs_escape = false
	clear(&c.marks)
	clear(&c.tags)
	c.delim_head = -1
	c.delim_tail = -1
	c.bracket_sp = 0
	c.bracket_lo = 0
	c.scanned_backticks = false
	c.tick_top = 0
	c.html_no_close = 0
	c.www_reject_before = 0
	c.last_mark_end = 0
}

inline_scan :: proc(c: ^Context) {
	inline_reset(c)
	end := c.content_len
	base := c.content_base
	// Syntax and the bytes that HTML escapes: NUL, `"` and `>` are literal text, but text gaps
	// then need escaping. Once they do, stop finding those three.
	set := Byte_Set{0x5400444600000401, 0x40000001b8000001}
	if c.config.math do set.lo |= 1 << '$'
	p: u32
	for {
		#no_bounds_check for p < end && !byte_in(c.text[base + p], set) do p += 1
		if p >= end do break
		switch ch := c.text[base + p]; ch {
		case '\\':
			p = handle_backslash(c, p, end)
		case '`':
			p = handle_backticks(c, p, end)
		case '[':
			p = push_bracket(c, p, false)
		case ']':
			p = handle_close_bracket(c, p, end)
		case '@':
			p = try_email_autolink(c, p, end)
		case '.':
			p = try_www_autolink(c, p, end)
		case '\n':
			p = handle_newline(c, p, end)
		case '$':
			p = handle_dollar(c, p, end)
		case ':':
			if has_at(c.text[:], base + p, "://") {
				p = try_url_autolink(c, p, end)
			} else if len(c.config.inline_islands) != 0 {
				p, _ = scan_directive(c, p, end, true)
			} else {
				p += 1
			}
		case 0, '"', '>':
			c.literal_needs_escape = true
			set.lo &~= 1 << 0 | 1 << '"' | 1 << '>'
			p += 1
		case '&':
			p = handle_entity(c, p, end)
		case '<':
			p = handle_pointy(c, p, end)
		case '!':
			p = p + 1 < end && c.text[base + p + 1] == '[' ? push_bracket(c, p, true) : p + 1
		case:
			p = handle_delim(c, p, end)
		}
	}
	// Most leaves hold no delimiter run.
	if c.delim_head >= 0 do process_emphasis(c, 0, -1)
}

handle_backslash :: proc(c: ^Context, p, end: u32) -> u32 {
	if p + 1 < end {
		ch := content_byte(c, p + 1)
		if is_ascii_punct(ch) || ch == '\n' {
			mark_new(c, {type = ch == '\n' ? .Hard_Break : .Escape, beg = p, end = p + 2})
			return p + 2
		}
	}
	return p + 1
}

handle_newline :: proc(c: ^Context, p, end: u32) -> u32 {
	s := c.text[:]
	at := c.content_base + p
	// A plain soft break needs no mark unless a side needs trimming or a bracket is open,
	// because alt text turns newlines into spaces.
	if c.bracket_sp == 0 && p != 0 && !is_space_byte(s[at - 1]) && !is_space_byte(s[at + 1]) do return p + 1
	// Leading spaces of the next line are never content.
	q := skip_space(s, at + 1, c.content_base + end) - c.content_base
	hard := p >= 2 && s[at - 1] == ' ' && s[at - 2] == ' '
	mark_new(c, {type = hard ? .Hard_Break : .Soft_Break, beg = p, end = q})
	return q
}

handle_entity :: proc(c: ^Context, p, end: u32) -> u32 {
	n, value := entity_match(c.text[:], c.content_base + p, c.content_base + end)
	if n == 0 {
		c.literal_needs_escape = true
		return p + 1
	}
	mark_new(c, {type = .Entity, beg = p, end = p + n, data = value})
	return p + n
}

handle_pointy :: proc(c: ^Context, p, end: u32) -> u32 {
	base := c.content_base
	mark := Mark{type = .Autolink, beg = p}
	n := scan_autolink_uri(c.text[:], base + p, base + end)
	if n == 0 {
		n = scan_autolink_email(c.text[:], base + p, base + end)
		mark.data = 1
	}
	if n == 0 {
		n = scan_html_any(c, base + p, base + end)
		mark.type = .Raw_Html
		mark.data = 0
	}
	if n == 0 {
		c.literal_needs_escape = true
		return p + 1
	}
	mark.end = n - base
	mark_new(c, mark)
	return mark.end
}

handle_backticks :: proc(c: ^Context, p, end: u32) -> u32 {
	base := c.content_base
	q := run_end(c.text[:], base + p, base + end, '`') - base
	close := scan_to_closing_backticks(c, q, end, q - p)
	if close == 0 do return q
	mark_new(c, {type = .Code, beg = p, end = close, data = i32(q)})
	return close
}

// The position just past a run of exactly `n` backticks, or 0. Runs longer than 255 never
// pair. The memo holds, per run length, the start of the latest such run in this leaf; entries
// above `tick_top` are stale. Scans cover later ranges, so stores only raise entries. After a
// scan reaches the end, a lookup whose entry starts before `start` fails without scanning.
scan_to_closing_backticks :: proc(c: ^Context, start, end, n: u32) -> u32 {
	if n > 255 do return 0
	if c.scanned_backticks && (n > c.tick_top || c.tick_memo[n] <= start) do return 0
	s := c.text[:]
	base := c.content_base
	for p := start; true; {
		p = find_byte(s, base + p, base + end, '`') - base
		if p >= end do break
		q := run_end(s, base + p, base + end, '`') - base
		ticks := q - p
		if ticks <= 255 && !c.scanned_backticks {
			for ticks > c.tick_top {
				c.tick_top += 1
				c.tick_memo[c.tick_top] = 0
			}
			c.tick_memo[ticks] = p
		}
		if ticks == n do return q
		p = q
	}
	c.scanned_backticks = true
	return 0
}

// Math between `$` or `$$` runs. Like a code span, its content is literal, and backslash
// escapes inside are TeX's. A single `$` follows Pandoc: it opens only before a non-space,
// and the next `$` either closes it, after a non-space and before a non-digit, or leaves it as
// text, so prices stay text. `math_at_end` says that the content ended before a `$` could
// close the run.
handle_dollar :: proc(c: ^Context, p, end: u32) -> u32 {
	c.math_at_end = false
	s := c.text[:]
	base := c.content_base
	q := run_end(s, base + p, base + end, '$') - base
	n := q - p
	if n > 2 || q >= end do return q
	if n == 1 {
		cp, _ := utf8_at(s, base + q, base + end)
		if is_white_cp(cp) do return q
	}
	i := q
	for {
		if i >= end {
			c.math_at_end = true
			return q
		}
		ch := s[base + i]
		i += 1
		if ch == '\\' {
			i += 1
			continue
		}
		if ch != '$' do continue
		// `i` is past a `$`.
		next: u8 = i < end ? s[base + i] : 0
		if n == 2 {
			if next != '$' do continue
		} else if is_digit(next) || is_white_cp(utf8_before(s, base + i - 1, base + q)) do return q
		i += n - 1
		mark_new(c, {type = .Math, ch = u8(n), beg = p, end = i, data = i32(q)})
		return i
	}
}

// Two bits of flanking per pair of neighbour classes, for a run between a character of class
// `before` and one of class `after`.
flanking :: proc(before, after: u32) -> bit_set[Mark_Flag;u8] {
	return transmute(bit_set[Mark_Flag;u8])u8(u32(0x52d2b) >> ((before << 2 | after) << 1) & 3)
}

handle_delim :: proc(c: ^Context, p, end: u32) -> u32 {
	s := c.text[:]
	base := c.content_base
	ch := s[base + p]
	q := run_end(s, base + p, base + end, ch) - base
	n := q - p
	// Only runs of one or two tildes are strikethrough delimiters.
	if ch == '~' && n > 2 do return q
	flags, inside, _ := delim_flags(c, p, q, end, ch)
	if ch == '_' && inside do return q
	if flags == {} do return q
	i := mark_new(
		c,
		{
			type = .Emph,
			flags = flags + {.In_List},
			ch = ch,
			beg = p,
			end = q,
			rem = n,
			prev = c.delim_tail,
			next = -1,
		},
	)
	if c.delim_tail >= 0 {
		c.marks[c.delim_tail].next = i
	} else {
		c.delim_head = i
	}
	c.delim_tail = i
	return q
}

// Whether the delimiter run [p, q) of `ch` can open and close. The ends of the content count
// as whitespace. `inside` says that it is between two characters that are neither space nor
// punctuation, where `_` can do neither. `cjk` says that the cjk option applies to it.
delim_flags :: proc(
	c: ^Context,
	p, q, end: u32,
	ch: u8,
) -> (
	flags: bit_set[Mark_Flag;u8],
	inside: bool,
	cjk: bool,
) {
	s := c.text[:]
	base := c.content_base
	before: u32 = p == 0 ? ' ' : utf8_before(s, base + p, base)
	after: u32 = ' '
	if q < end do after, _ = utf8_at(s, base + q, base + end)
	if c.config.cjk do before, cjk = cjk_prev(s, base + p, base, before, after, ch)
	k, j := cp_class(before), cp_class(after)
	flags = flanking(k, j)
	// Between two other characters, a CJK neighbour makes the run both flanking.
	if cjk && k != 2 && j != 2 do flags = {.Can_Open, .Can_Close}
	return flags, k == 0 && j == 0, cjk
}

process_emphasis :: proc(c: ^Context, bottom: u32, delim_bottom: i32) {
	closer := delim_bottom >= 0 ? c.marks[delim_bottom].next : c.delim_head
	// Nothing to resolve when every delimiter precedes the bottom.
	if closer < 0 do return
	// Opener bottoms are indexed by the run character, whether the closer can open, and its
	// length modulo 3.
	for &b in c.opener_bottom do b = bottom
	for closer >= 0 {
		cm := &c.marks[closer]
		if .Can_Close not_in cm.flags {
			closer = cm.next
			continue
		}
		closer_len := cm.end - cm.beg
		idx := u32(cm.ch & 0x60) >> 2 | u32(.Can_Open in cm.flags) << 2 | closer_len % 3
		opener := cm.prev
		for opener >= 0 {
			om := &c.marks[opener]
			if om.beg < c.opener_bottom[idx] {
				opener = -1
				break
			}
			if .Can_Open in om.flags && om.ch == cm.ch {
				// The rule of three.
				both := .Can_Open in cm.flags || .Can_Close in om.flags
				if !both || closer_len % 3 == 0 || (om.end - om.beg + closer_len) % 3 != 0 do break
			}
			opener = om.prev
		}
		if opener >= 0 {
			closer = insert_emph(c, opener, closer)
			continue
		}
		old := closer
		closer = cm.next
		c.opener_bottom[idx] = cm.beg
		if .Can_Open not_in cm.flags do delim_remove(c, old)
	}
	// Drop every delimiter at or above the bottom.
	for c.delim_tail >= 0 && c.marks[c.delim_tail].beg >= bottom do delim_remove(c, c.delim_tail)
}

// Add the opening and closing tags of an emphasis match.
tag_pair :: proc(c: ^Context, opener, closer: i32, kind: Tag_Kind) {
	om := &c.marks[opener]
	append(&c.tags, Tag{kind, om.open_head})
	om.open_head = u32(len(c.tags))
	cm := &c.marks[closer]
	close_tag := u32(len(c.tags)) + 1
	head := close_tag
	if cm.close_tail != 0 {
		tail := &c.tags[cm.close_tail - 1]
		head = tail.next
		tail.next = close_tag
	}
	append(&c.tags, Tag{kind, head})
	cm.close_tail = close_tag
}

insert_emph :: proc(c: ^Context, opener, closer: i32) -> i32 {
	om := &c.marks[opener]
	cm := &c.marks[closer]
	use: u32 = om.rem >= 2 && cm.rem >= 2 ? 2 : 1
	kind: Tag_Kind = use == 1 ? .Em : .Strong
	// Strikethrough consumes both runs at once, and only when they match; either way both
	// delimiters are done.
	tilde := cm.ch == '~'
	if tilde {
		use = om.rem == cm.rem ? om.rem : 0
		kind = .Del
	}
	om.rem -= use
	cm.rem -= use
	if use != 0 do tag_pair(c, opener, closer, kind)
	// Delimiters between the pair can never match anything now.
	for i := om.next; i >= 0 && i != closer; {
		next := c.marks[i].next
		delim_remove(c, i)
		i = next
	}
	next := cm.next
	if tilde || om.rem == 0 do delim_remove(c, opener)
	if tilde || cm.rem == 0 {
		delim_remove(c, closer)
		return next
	}
	return closer
}

// The bracket stack is a ring of the newest 256 open brackets. Brackets below `bracket_lo`
// were dropped when it was full and stay literal text.
bracket_at :: #force_inline proc(c: ^Context, i: int) -> ^Bracket {
	return &c.brackets[i & 255]
}

push_bracket :: proc(c: ^Context, p: u32, image: bool) -> u32 {
	end := p + (image ? 2 : 1)
	i := mark_new(c, {type = .Bracket, flags = image ? {.Image} : {}, beg = p, end = end})
	if c.bracket_sp - c.bracket_lo == 256 do c.bracket_lo += 1
	if c.bracket_sp != 0 do bracket_at(c, c.bracket_sp - 1).nested = true
	bracket_at(c, c.bracket_sp)^ = {
		mark   = u32(i),
		delim  = c.delim_tail,
		image  = image,
		active = true,
	}
	c.bracket_sp += 1
	return end
}

// The end of a directive name at `p`: a letter, then letters, digits, `-` and `_`.
dir_name_end :: proc(s: []u8, p, end: u32) -> u32 {
	if p >= end || !is_alpha(s[p]) do return p
	q := p + 1
	for q < end && (is_alnum(s[q]) || s[q] == '-' || s[q] == '_') do q += 1
	return q
}

// Consume one registered `:name[label]{attributes}` on this line. Completion and the inline
// parser both skip its payload as an opaque span. A closed label at the live end waits one
// byte for optional attributes. The mark's data is the label end, 0 when the directive is
// text, or minus the label start while it is pending. Without `mark` a pending one returns
// `pending`, because repair must not append synthetic punctuation to it.
scan_directive :: proc(c: ^Context, start, end: u32, mark: bool) -> (next: u32, pending: bool) {
	s := c.text[:]
	base := c.content_base
	name := base + start + 1
	limit := base + end
	p := dir_name_end(s, name, limit)
	if p >= limit || s[p] != '[' || (start != 0 && s[name - 2] == ':') do return start + 1, false
	listed := false
	for island in c.config.inline_islands do listed |= island == string(s[name:p])
	if p == name || !listed do return start + 1, false
	depth := 1
	p += 1
	label_start := p - base
	label: u32
	quote: u8
	closed := false
	for p < limit {
		ch := s[p]
		if ch == '\n' do break
		p += 1
		if ch == '\\' {
			if p < limit && is_ascii_punct(s[p]) do p += 1
			continue
		}
		if depth != 0 {
			if ch == '[' do depth += 1
			if ch == ']' {
				depth -= 1
				if depth == 0 {
					label = p - base
					if p >= limit || s[p] != '{' do break
					p += 1
				}
			}
			continue
		}
		if quote != 0 {
			if quote == ch do quote = 0
		} else if ch == '}' {
			closed = true
			break
		} else if ch == '"' || ch == '\'' do quote = ch
	}
	data := i32(label)
	if !closed {
		// A trimmed space settles a closed label, but an open attribute value or label can
		// still receive more text after that space.
		if label != p - base do data = 0
		if p == limit && .Active in c.config.format {
			at := data != 0 ? c.content_input_end : skip_space(s, c.content_input_end, c.eof)
			if at == c.eof {
				if !mark do return start, true
				data = -i32(label_start)
			}
		}
	}
	if mark do mark_new(c, {type = .Directive, beg = start, end = p - base, data = data})
	return p - base, false
}

handle_close_bracket :: proc(c: ^Context, p, end: u32) -> u32 {
	initial := p + 1
	if c.bracket_sp == 0 do return initial
	if c.bracket_sp == c.bracket_lo {
		c.bracket_lo = c.bracket_sp - 1
		c.bracket_sp -= 1
		return initial
	}
	b := bracket_at(c, c.bracket_sp - 1)^
	if !b.active {
		c.bracket_sp -= 1
		return initial
	}
	bottom := c.marks[b.mark].end
	next, resolved, is_link := resolve_bracket(c, b, bottom, p, end)
	if !resolved {
		c.bracket_sp -= 1
		return initial
	}
	process_emphasis(c, bottom, b.delim)
	c.bracket_sp -= 1
	// A link may not contain another link: every bracket still open below this one can no
	// longer become one. Those below an inactive `[` already are.
	if is_link && !b.image {
		for n := c.bracket_sp - 1; n >= c.bracket_lo; n -= 1 {
			e := bracket_at(c, n)
			if e.image do continue
			if !e.active do break
			e.active = false
		}
	}
	return next
}

// Turn the bracket `b`, whose content is [bottom, p), into a link, an image or a footnote
// reference.
resolve_bracket :: proc(
	c: ^Context,
	b: Bracket,
	bottom, p, end: u32,
) -> (
	next: u32,
	resolved: bool,
	is_link: bool,
) {
	s := c.text[:]
	base := c.content_base
	initial := p + 1
	// `[^label]` is a GFM footnote reference when the label is defined, even before `(`.
	// `![^label]` is an image first, and else `!` and a reference. A label that holds a bracket
	// matches no definition.
	note: u32
	if s[base + bottom] == '^' && !b.nested do note = lookup_label(c, bottom + 1, p, true)
	if note != 0 && !b.image do return make_footnote_ref(c, b, bottom, initial, note)
	link := Mark {
		type  = .Link_Close,
		flags = b.image ? {.Image} : {},
		beg   = p,
	}
	if scan_inline_link(c, &link, initial, end) {
		make_link(c, b, link)
		return link.end, true, true
	}
	// A reference link or image. A missing or empty label uses the link text instead, unless
	// the text contains another bracket.
	link.end = initial
	if t := scan_link_label(s, base + initial, base + end); t != 0 do link.end = t - base
	raw_beg := initial + 1
	raw_end := link.end - 1
	if raw_beg >= raw_end {
		raw_beg = bottom
		raw_end = b.nested ? bottom : p
	}
	link.def = lookup_label(c, raw_beg, raw_end, false)
	if link.def == 0 {
		// After real references fail, repair only the original document's trailing label;
		// rebuilt nested content keeps its source end.
		if b.image {
			if note != 0 do return make_footnote_ref(c, b, bottom, initial, note)
			return
		}
		if !c.repair_closed_label ||
		   c.content_input_end != c.eof ||
		   initial != c.content_len - (c.eof - c.complete_closed_label_end) {
			return
		}
		link.end = initial
		link.flags += {.Pending}
	}
	make_link(c, b, link)
	return link.end, true, true
}

make_link :: proc(c: ^Context, b: Bracket, link: Mark) {
	n := mark_new(c, link)
	c.marks[b.mark].type = .Link_Open
	c.marks[b.mark].data = n
}

// The bracket mark becomes the reference. It starts at the `[`, so the `!` of an image opener
// is text. Enclosing brackets stay active.
make_footnote_ref :: proc(
	c: ^Context,
	b: Bracket,
	bottom, end, note: u32,
) -> (
	next: u32,
	resolved: bool,
	is_link: bool,
) {
	m := &c.marks[b.mark]
	m.type = .Footnote
	m.beg = bottom - 1
	m.end = end
	m.data = i32(note)
	return end, true, false
}

// `(destination "title")` at content offset `at`.
scan_inline_link :: proc(c: ^Context, link: ^Mark, at, end: u32) -> bool {
	s := c.text[:]
	base := c.content_base
	stop := base + end
	t := base + at
	if t >= stop || s[t] != '(' do return false
	t = skip_ws(s, t + 1, stop)
	n, ok := scan_link_dest(c, t, stop)
	if !ok do return false
	angle := u32(s[t] == '<')
	url_beg, url_end := t + angle - base, n - angle - base
	t = skip_ws(s, n, stop)
	title_beg, title_end: u32
	has_title := false
	if t != n {
		if title := scan_link_title(s, t, stop); title != 0 {
			has_title = true
			title_beg = t + 1 - base
			title_end = title - 1 - base
			t = skip_ws(s, title, stop)
		}
	}
	if t >= stop || s[t] != ')' do return false
	link.url_beg = url_beg
	link.url_end = url_end
	if has_title {
		link.flags += {.Has_Title}
		link.title_beg = title_beg
		link.title_end = title_end
	}
	link.end = t + 1 - base
	return true
}

// `<scheme:...>` at `p`. Returns the position just past `>`, or 0.
scan_autolink_uri :: proc(s: []u8, p, end: u32) -> u32 {
	// A scheme of 2 to 32 letters, digits, `+`, `.` or `-`, starting with a letter.
	q := p + 1
	for q < end && q - p <= 33 {
		ch := s[q]
		if !is_alnum(ch) && ch != '.' && ch != '+' && ch != '-' do break
		q += 1
	}
	if q - p - 3 > 30 || !is_alpha(s[p + 1]) || q >= end || s[q] != ':' do return 0
	for q += 1; q < end; q += 1 {
		ch := s[q]
		// No ASCII controls, space or `<`; NUL stands for U+FFFD.
		if ch - 1 < 32 || ch == '<' || ch == 127 do return 0
		if ch == '>' do return q + 1
	}
	return 0
}

// `<user@host>` at `p`. Returns the position just past `>`, or 0.
scan_autolink_email :: proc(s: []u8, p, end: u32) -> u32 {
	q := p + 1
	// One or more letters, digits or ``.!#$%&'*+/=?^_`{|}~-``.
	for ; q < end && s[q] != '@'; q += 1 {
		if !byte_in(s[q], {0xa3ffecfa00000000, 0x7fffffffc7fffffe}) do return 0
	}
	if q >= end || q == p + 1 do return 0
	// One or more dot-separated labels of alphanumerics and hyphens.
	for {
		q += 1
		if q >= end || !is_alnum(s[q]) do return 0
		seg := q
		for q - seg <= 63 {
			if q >= end do return 0
			if !is_alnum(s[q]) && s[q] != '-' do break
			q += 1
		}
		// The byte that stopped the label, or its 64th one.
		ch := q - seg > 63 ? s[q - 1] : s[q]
		if s[q - 1] == '-' do return 0
		if ch == '>' do return q + 1
		if ch != '.' do return 0
	}
}
