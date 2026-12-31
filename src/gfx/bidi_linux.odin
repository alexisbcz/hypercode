// The Unicode bidirectional algorithm for one line of left-to-right text, for text_linux.odin. Character classes come from the script and the
// general category; explicit embeddings and bracket pairs (N0) are not handled, see docs/gaps/gfx_linux.md.
#+private
package gfx

Bidi_Class :: enum u8 { L, R, AL, EN, ES, ET, AN, CS, NSM, WS, ON, BN }

@(private = "file")
script_tag :: proc "contextless" (s: string) -> hb_script_t {
	return hb_script_t(u32(s[0]) << 24 | u32(s[1]) << 16 | u32(s[2]) << 8 | u32(s[3]))
}

// General categories in the order of hb_unicode_general_category_t.
GC_CONTROL :: 0
GC_FORMAT :: 1
GC_MODIFIER_LETTER :: 6
GC_ENCLOSING_MARK :: 11
GC_SPACING_MARK :: 10
GC_NONSPACING_MARK :: 12
GC_DECIMAL_NUMBER :: 13
GC_SPACE_SEPARATOR :: 29

script_is_rtl :: proc(script: hb_script_t) -> bool {
	switch script {
	case script_tag("Hebr"), script_tag("Nkoo"), script_tag("Samr"), script_tag("Mand"), script_tag("Phnx"), script_tag("Adlm"),
	     script_tag("Rohg"), script_tag("Mend"), script_tag("Yezi"), script_tag("Hung"), script_tag("Orkh"), script_tag("Cprt"),
	     script_tag("Lydi"), script_tag("Khar"), script_tag("Avst"), script_tag("Sarb"), script_tag("Narb"), script_tag("Armi"),
	     script_tag("Arab"), script_tag("Syrc"), script_tag("Thaa"):
		return true
	}
	return false
}

bidi_class :: proc(r: rune, script: hb_script_t, category: i32) -> Bidi_Class {
	switch r {
	case '0' ..= '9', 0x6F0 ..= 0x6F9, 0xB2, 0xB3, 0xB9, 0x2070 ..= 0x2079, 0x2080 ..= 0x2089: return .EN
	case '+', '-', 0x207A, 0x207B, 0x2212: return .ES
	case '#', '$', '%', 0xA2 ..= 0xA5, 0xB0, 0xB1, 0x66A, 0x2030 ..= 0x2034, 0x20A0 ..= 0x20CF: return .ET
	case ',', '.', '/', ':', 0xA0, 0x60C, 0x202F, 0x2044: return .CS
	case 0x660 ..= 0x669, 0x66B, 0x66C, 0x600 ..= 0x605, 0x6DD: return .AN
	case 0x200E: return .L
	case 0x200F: return .R
	case 0x61C: return .AL
	case '\t', ' ', 0x2000 ..= 0x200A, 0x3000, 0x2028: return .WS
	}
	switch category {
	case GC_NONSPACING_MARK, GC_ENCLOSING_MARK: return .NSM
	case GC_CONTROL, GC_FORMAT: return .BN
	case GC_SPACE_SEPARATOR: return .WS
	}
	if script_is_rtl(script) {
		return .AL if script == script_tag("Arab") || script == script_tag("Syrc") || script == script_tag("Thaa") else .R
	}
	if category <= GC_SPACING_MARK || category == GC_DECIMAL_NUMBER do return .L
	return .ON
}

// Levels for one paragraph whose own level is 0. `classes` is overwritten.
bidi_levels :: proc(classes: []Bidi_Class, levels: []u8) {
	n := len(classes)
	original := make([]Bidi_Class, n, context.temp_allocator)
	copy(original, classes)
	previous, strong := Bidi_Class.L, Bidi_Class.L
	for &c in classes { // W1, W2, W3
		if c == .NSM || c == .BN do c = previous
		#partial switch c {
		case .L, .R: strong = c
		case .AL: strong = .AL
		case .EN: if strong == .AL do c = .AN
		}
		previous = c
		if c == .AL do c = .R
	}
	for i in 1 ..< n - 1 { // W4
		a, b := classes[i - 1], classes[i + 1]
		if classes[i] == .ES && a == .EN && b == .EN do classes[i] = .EN
		else if classes[i] == .CS && a == b && (a == .EN || a == .AN) do classes[i] = a
	}
	for i := 0; i < n; { // W5, W6
		if classes[i] != .ET {
			if classes[i] == .ES || classes[i] == .CS do classes[i] = .ON
			i += 1
			continue
		}
		end := i
		for end < n && classes[end] == .ET do end += 1
		number := i > 0 && classes[i - 1] == .EN || end < n && classes[end] == .EN
		for &c in classes[i:end] do c = .EN if number else .ON
		i = end
	}
	strong = .L
	for &c in classes { // W7
		if c == .L || c == .R do strong = c
		else if c == .EN && strong == .L do c = .L
	}
	direction :: proc(c: Bidi_Class) -> Bidi_Class { return .L if c == .L else .R } // N1: numbers count as right-to-left
	for i := 0; i < n; {
		if classes[i] != .ON && classes[i] != .WS {
			i += 1
			continue
		}
		end := i
		for end < n && (classes[end] == .ON || classes[end] == .WS) do end += 1
		before := direction(classes[i - 1]) if i > 0 else .L
		after := direction(classes[end]) if end < n else .L
		for &c in classes[i:end] do c = .R if before == .R && after == .R else .L
		i = end
	}
	for c, i in classes do levels[i] = 0 if c == .L else 1 if c == .R else 2
	#reverse for c, i in original { // L1
		if c != .WS && c != .BN do break
		levels[i] = 0
	}
}

// L2 on runs: the visual order of runs with these levels.
bidi_order :: proc(levels: []u8, order: []int) {
	highest: u8
	for level, i in levels {
		order[i] = i
		highest = max(highest, level)
	}
	for level := highest; level > 0; level -= 1 {
		for i := 0; i < len(order); {
			if levels[order[i]] < level {
				i += 1
				continue
			}
			end := i
			for end < len(order) && levels[order[end]] >= level do end += 1
			for a, b := i, end - 1; a < b; a, b = a + 1, b - 1 do order[a], order[b] = order[b], order[a]
			i = end
		}
	}
}
