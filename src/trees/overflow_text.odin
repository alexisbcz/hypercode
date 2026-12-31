// Ported from pierrecomputer/pierre/packages/trees/src/components/OverflowText.tsx (Apache-2.0)
// Text that is shortened at its end, its start or in the middle. The split is computed once per text; CSS does the rest when the
// width changes, see `data-truncate-*` in styles.odin.
package trees

import "core:math"
import "hc:base"
import "hc:dom"

Truncate_Priority :: enum u8 {
	End, // the second part stays
	Start, // the first part stays
	Equal,
}

Truncate_Split_Mode :: enum u8 {
	Center,
	Extension, // before a file extension, else near the end
	Leaf_Path, // after the last slash
	Index, // `offset` units from the start
	First, // the same, but only for an offset inside of the text
	Last, // `offset` units from the end
}

Truncate_Options :: struct {
	split:          Truncate_Split_Mode,
	offset:         int,
	priority:       Truncate_Priority,
	minimum_length: Maybe(int), // shorter texts are not split; default 12
}

@(private = "file")
is_space :: proc(text: string16, index: int) -> bool {
	return index >= 0 && index < len(text) && base.text_is_white_space(u32(text[index]))
}

// Whitespace should stay inside of a part, so that no gap appears next to the ellipsis.
@(private = "file")
avoid_whitespace_boundary :: proc(text: string16, center: int) -> int {
	on_boundary :: proc(text: string16, index: int) -> bool {return is_space(text, index - 1) || is_space(text, index)}
	if !on_boundary(text, center) do return center
	for offset in 1 ..< len(text) {
		if before := center - offset; before > 0 && !on_boundary(text, before) do return before
		if after := center + offset; after < len(text) && !on_boundary(text, after) do return after
	}
	return center
}

// Separate boxes cannot shape a character together, so grapheme clusters stay whole.
@(private = "file")
split_at :: proc(text: string16, position: int) -> (first, last: string16) {
	index := clamp(position, 0, len(text))
	for unit in base.text_units(text) do if unit >= 0x80 {
		it := base.grapheme_iterator_create(text)
		at := 0
		for !base.grapheme_iterator_eol(&it) {
			next := at + base.grapheme_iterator_next_grapheme_length(&it)
			if next > index {
				index = at
				break
			}
			if next == at do break
			at = next
		}
		break
	}
	return text[:index], text[index:]
}

@(private = "file")
split_center :: proc(text: string16) -> (first, last: string16) {
	return split_at(text, avoid_whitespace_boundary(text, (len(text) + 1) / 2))
}

@(private = "file")
has_right_to_left :: proc(text: string16) -> bool {
	for c in base.text_units(text) do switch c {
	case 0x0590 ..= 0x08ff, 0xfb1d ..= 0xfdff, 0xfe70 ..= 0xfeff: return true
	}
	return false
}

// Keeps a recognizable end even without an extension, but half of a very long name must not crowd out its beginning.
@(private = "file")
split_extension :: proc(text: string16, priority: Truncate_Priority) -> (first, last: string16) {
	if len(text) < 4 do return text, ""
	dot := base.text_last_index_of(text, string16("."))
	length := len(text) - dot - 1
	if dot > 0 && length > 0 && length <= 10 && priority != .Start {
		if has_right_to_left(text[dot + 1:]) do return text, ""
		return split_at(text, dot + 1)
	}
	// Two boxes would reverse the halves of right-to-left text and break its letter forms.
	if has_right_to_left(text) do return text, ""
	center := (len(text) + 1) / 2
	index := min(center, 5) if priority == .Start else max(center, len(text) - 5)
	nearby := avoid_whitespace_boundary(text, index)
	return split_at(text, nearby if math.abs(nearby - index) <= 2 else index)
}

@(private = "file")
split_leaf_path :: proc(text: string16) -> (first, last: string16) {
	if len(text) < 4 do return text, ""
	leaf := base.text_last_index_of(text, string16("/")) + 1
	return split_at(text, leaf if leaf >= 1 && len(text) - leaf <= 25 else (len(text) + 1) / 2)
}

// The two parts for a middle truncation; one is empty when the text is not split.
split_text :: proc(text: string16, options: Truncate_Options) -> (first, last: string16) {
	if len(text) < (options.minimum_length.? or_else 12) do return text, ""
	inside := options.offset > 0 && options.offset < len(text)
	switch options.split {
	case .Center: return split_center(text)
	case .Extension: return split_extension(text, options.priority)
	case .Leaf_Path: return split_leaf_path(text)
	case .Index: return split_at(text, options.offset)
	case .First: if inside do return split_at(text, options.offset)
	case .Last: if inside do return split_at(text, len(text) - options.offset)
	}
	return split_center(text)
}

// The retained elements of one truncated text. `root` belongs to its parent.
Overflow_Text :: struct {
	root:        ^dom.Element,
	single:      ^dom.Element, // text that is not split
	pair:        ^dom.Element,
	first, last: ^dom.Element, // inside of `pair`
}

// `root` is detached: insert it.
overflow_text_create :: proc(doc: ^dom.Document) -> (t: Overflow_Text) {
	t.root = dom.create_element(doc, "span")
	t.single = dom.append_child(t.root, dom.create_element(doc, "span"))
	dom.set_attribute(t.single, "data-truncate-content", "")
	return
}

overflow_text_set :: proc(t: ^Overflow_Text, text: string16, options: Truncate_Options) {
	PRIORITY := [Truncate_Priority]string{.End = "end", .Start = "start", .Equal = "equal"}
	dom.set_attribute(t.root, "data-truncate-container", "fruncate" if options.priority == .End else "truncate")
	first, last := split_text(text, options)
	split := len(first) > 0 && len(last) > 0
	dom.toggle_attribute(t.single, "hidden", split)
	if t.pair != nil do dom.toggle_attribute(t.pair, "hidden", !split)
	if !split {
		dom.set_text(t.single, text)
		return
	}
	if t.pair == nil {
		doc := t.root.doc
		t.pair = dom.append_child(t.root, dom.create_element(doc, "span"))
		t.first = dom.append_child(t.pair, dom.create_element(doc, "span"))
		dom.set_attribute(t.first, "data-truncate-container", "truncate")
		end := dom.append_child(t.pair, dom.create_element(doc, "span"))
		dom.set_attribute(end, "data-truncate-container", "fruncate")
		t.last = dom.append_child(end, dom.create_element(doc, "span"))
		dom.set_attribute(t.last, "data-truncate-content", "")
	}
	preferred := len(last if options.priority == .End else first)
	dom.set_attribute(t.pair, "data-truncate-priority", PRIORITY[options.priority])
	dom.set_attribute(t.pair, "data-truncate-size", "short" if preferred <= 3 else "medium" if preferred <= 5 else "long")
	dom.set_text(t.first, first)
	dom.set_text(t.last, last)
}
