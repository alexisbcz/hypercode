// Ported from pierre/packages/words/src/extlink.wat (Apache-2.0)
#+private
package words

// GFM's extended autolinks: bare `www.` and `scheme://` URLs and bare email addresses become
// links. They never fire inside a bracket, and never reach back into a construct that was
// already recognized. Positions are content offsets.

content_byte :: #force_inline proc(c: ^Context, off: u32) -> u8 {
	return c.text[c.content_base + off]
}

// The end of the link at `beg`, from `start` on: trailing punctuation, unbalanced closing
// parentheses and entity references are not part of it.
autolink_delim :: proc(c: ^Context, beg, start, end: u32) -> u32 {
	scan := start
	parens := 0
	for ; scan < end; scan += 1 {
		ch := content_byte(c, scan)
		if is_white_byte(ch) || ch == '<' do break
		if ch == ')' do parens += 1
		if ch == '(' do parens -= 1
	}
	for scan > beg {
		ch := content_byte(c, scan - 1)
		switch {
		case ch == ')':
			if parens <= 0 do return scan
			parens -= 1
			scan -= 1
		case byte_in(ch, {0x8400548600000000, 0x4000000080000000}): // ?!.,:*_~'"
			scan -= 1
		case ch == ';':
			ne := scan - 2
			for ne > beg && is_alpha(content_byte(c, ne)) do ne -= 1
			scan = ne < scan - 2 && content_byte(c, ne) == '&' ? ne : scan - 1
		case:
			return scan
		}
	}
	return scan
}

// The length of the domain name at `p`, or 0. A domain that fails for an underscore in its
// last two segments records where the second-to-last starts: a later `www.` that starts before
// it scans to the same segments and fails too.
check_domain :: proc(c: ^Context, p, end: u32, allow_short: bool) -> u32 {
	s := c.text[:]
	base := c.content_base
	seg, prev_seg := p, p
	dots, underscores, prev_underscores := 0, 0, 0
	i := p + 1
	for ; i + 1 < end; i += 1 {
		ch := s[base + i]
		if ch == '\\' && i + 2 < end {
			i += 1
			ch = s[base + i]
		}
		if ch == '_' {
			underscores += 1
		} else if ch == '.' {
			prev_seg = seg
			seg = i + 1
			prev_underscores = underscores
			underscores = 0
			dots += 1
		} else if ch < 0x80 {
			if !byte_in(ch, {0x3ff200000000000, 0x7fffffe07fffffe}) do break
		} else {
			cp, _ := utf8_at(s, base + i, base + end)
			if is_white_cp(cp) || is_punct_cp(cp) do break
		}
	}
	if prev_underscores != 0 || underscores != 0 {
		c.www_reject_before = prev_seg
		return 0
	}
	return allow_short || dots != 0 ? i - p : 0
}

// Mark the URL at `beg` with its domain at `host`. Returns its end, or 0. A bare `www.`
// domain needs a second segment and gets `http://`.
url_autolink :: proc(c: ^Context, beg, host, end: u32, www: bool) -> u32 {
	n := check_domain(c, host, end, !www)
	if n == 0 do return 0
	stop := autolink_delim(c, beg, host + n, end)
	if stop <= host + (www ? 4 : 0) do return 0
	mark_new(c, {type = .Ext_Link, beg = beg, end = stop, data = i32(www)})
	return stop
}

// `www.` at the `.`.
try_www_autolink :: proc(c: ^Context, p, end: u32) -> u32 {
	beg := p - 3
	s := c.text[:]
	at := c.content_base + beg
	if p < 3 || !has_fold_at(s, at, "www") || c.bracket_sp != 0 || beg < c.last_mark_end do return p + 1
	// Only after whitespace, `*`, `_`, `~` or `(`.
	if beg != 0 && !byte_in(s[at - 1], {0x50100003e00, 0x4000000080000000}) do return p + 1
	if beg < c.www_reject_before do return p + 1
	n := url_autolink(c, beg, beg, end, true)
	return n != 0 ? n : p + 1
}

// `scheme://` at the `:`.
try_url_autolink :: proc(c: ^Context, p, end: u32) -> u32 {
	s := c.text[:]
	base := c.content_base
	if !has_at(s, base + p, "://") || c.bracket_sp != 0 || p + 4 > end do return p + 1
	beg := p
	for beg > c.last_mark_end && is_alpha(s[base + beg - 1]) do beg -= 1
	scheme: string
	switch p - beg {
	case 4:
		scheme = "http"
	case 5:
		scheme = "https"
	case 3:
		scheme = "ftp"
	case:
		return p + 1
	}
	if !has_fold_at(s, base + beg, scheme) do return p + 1
	// The host starts with a letter, digit, or non-ASCII character that is neither space nor
	// punctuation.
	ch := s[base + p + 3]
	if ch < 0x80 {
		if !is_alnum(ch) do return p + 1
	} else {
		cp, _ := utf8_at(s, base + p + 3, base + end)
		if is_white_cp(cp) || is_punct_cp(cp) do return p + 1
	}
	n := url_autolink(c, beg, p + 3, end, false)
	return n != 0 ? n : p + 1
}

// A bare email address, or one with a `mailto:` or `xmpp:` scheme, at the `@`.
try_email_autolink :: proc(c: ^Context, p, end: u32) -> u32 {
	if c.bracket_sp != 0 do return p + 1
	s := c.text[:]
	base := c.content_base
	beg := p
	// Marks from `k` on are `_` runs that the local part absorbs. They are the newest marks and
	// still unresolved, since no bracket is open.
	k := len(c.marks)
	stop := c.last_mark_end
	for {
		if beg <= stop {
			if k == 0 do break
			m := &c.marks[k - 1]
			if m.end != beg || m.type != .Emph || m.ch != '_' do break
			beg = m.beg
			k -= 1
			stop = k > 0 ? c.marks[k - 1].end : 0
			continue
		}
		// Letters, digits, `.`, `+`, `-` and `_`.
		if !byte_in(s[base + beg - 1], {0x3ff680000000000, 0x7fffffe87fffffe}) do break
		beg -= 1
	}
	if beg == p do return p + 1
	// An explicit scheme keeps the address verbatim. Glued to a word before it, the scheme is
	// text before a bare address.
	scheme: u32
	if beg >= stop + 7 && has_fold_at(s, base + beg - 7, "mailto:") {
		scheme = 7
	} else if beg >= stop + 5 && has_fold_at(s, base + beg - 5, "xmpp:") {
		scheme = 5
	}
	if beg != scheme && is_alnum(s[base + beg - scheme - 1]) do scheme = 0
	beg -= scheme
	dots := 0
	q := p + 1
	for ; q < end; q += 1 {
		ch := s[base + q]
		if ch == '.' {
			// A dot only before an alphanumeric.
			if q + 1 >= end || !is_alnum(s[base + q + 1]) do break
			dots += 1
		} else if !byte_in(ch, {0x3ff200000000000, 0x7fffffe87fffffe}) && !(scheme == 5 && ch == '/') do break
	}
	if q - p < 3 || dots == 0 || !is_alpha(s[base + q - 1]) do return p + 1
	for m in k ..< len(c.marks) do delim_remove(c, i32(m))
	resize(&c.marks, k)
	mark_new(c, {type = .Ext_Link, beg = beg, end = q, data = scheme == 0 ? 2 : 0})
	return q
}
