// Ported from vscode/src/vs/editor/common/core/textChange.ts (MIT)
package editor_common

import "core:strings"
import "hc:base"

// A replaced piece of a document. Offsets are UTF-16 units: `old_position` in the text before all changes of a list,
// `new_position` in the text after them. Lists are sorted.
Text_Change :: struct {
	old_position: int,
	old_text:     string16,
	new_position: int,
	new_text:     string16,
}

text_change_old_length :: proc(c: Text_Change) -> int {return len(c.old_text)}
text_change_old_end :: proc(c: Text_Change) -> int {return c.old_position + len(c.old_text)}
text_change_new_length :: proc(c: Text_Change) -> int {return len(c.new_text)}
text_change_new_end :: proc(c: Text_Change) -> int {return c.new_position + len(c.new_text)}

text_change_clone :: proc(c: Text_Change, allocator := context.allocator) -> Text_Change {
	return {c.old_position, base.text_clone(c.old_text, allocator), c.new_position, base.text_clone(c.new_text, allocator)}
}

text_change_destroy :: proc(c: Text_Change, allocator := context.allocator) {
	base.text_delete_utf16(c.old_text, allocator)
	base.text_delete_utf16(c.new_text, allocator)
}

// For slices made by compress_consecutive_text_changes.
text_changes_destroy :: proc(changes: []Text_Change, allocator := context.allocator) {
	for c in changes do text_change_destroy(c, allocator)
	delete(changes, allocator)
}

// For logs.
text_change_to_string :: proc(c: Text_Change, allocator := context.allocator) -> string {
	write_escaped :: proc(b: ^strings.Builder, s: string16) {
		strings.write_byte(b, '"')
		text := base.utf16_to_string(s, context.temp_allocator)
		for i in 0 ..< len(text) {
			switch text[i] {
			case '\n': strings.write_string(b, "\\n")
			case '\r': strings.write_string(b, "\\r")
			case: strings.write_byte(b, text[i])
			}
		}
		strings.write_byte(b, '"')
	}
	b := strings.builder_make(allocator)
	kind := "(insert@" if len(c.old_text) == 0 else "(delete@" if len(c.new_text) == 0 else "(replace@"
	strings.write_string(&b, kind)
	strings.write_int(&b, c.old_position)
	strings.write_byte(&b, ' ')
	if len(c.old_text) > 0 do write_escaped(&b, c.old_text)
	if len(c.old_text) > 0 && len(c.new_text) > 0 do strings.write_string(&b, " with ")
	if len(c.old_text) == 0 || len(c.new_text) > 0 do write_escaped(&b, c.new_text)
	strings.write_byte(&b, ')')
	return strings.to_string(b)
}

@(private = "file")
string_size :: proc(s: string16) -> int {
	return 4 + 2 * len(s)
}

// The number of bytes that text_change_write needs.
text_change_write_size :: proc(c: Text_Change) -> int {
	return 4 + 4 + string_size(c.old_text) + string_size(c.new_text)
}

@(private = "file")
write_u32_be :: proc(b: []byte, value, offset: int) -> int {
	v := u32(value)
	b[offset], b[offset + 1], b[offset + 2], b[offset + 3] = u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v)
	return offset + 4
}

@(private = "file")
read_u32_be :: proc(b: []byte, offset: int) -> (value: int, next: int) {
	v := u32(b[offset]) << 24 | u32(b[offset + 1]) << 16 | u32(b[offset + 2]) << 8 | u32(b[offset + 3])
	return int(v), offset + 4
}

@(private = "file")
write_string :: proc(b: []byte, s: string16, offset: int) -> int {
	at := write_u32_be(b, len(s), offset)
	for u in base.text_units(s) {
		b[at], b[at + 1] = u8(u), u8(u >> 8)
		at += 2
	}
	return at
}

@(private = "file")
read_string :: proc(b: []byte, offset: int, allocator := context.allocator) -> (s: string16, next: int) {
	length, at := read_u32_be(b, offset)
	units := make([]u16, length, allocator)
	for &u in units {
		u = u16(b[at]) | u16(b[at + 1]) << 8
		at += 2
	}
	return string16(units), at
}

// Returns the offset behind the change.
text_change_write :: proc(c: Text_Change, b: []byte, offset: int) -> int {
	at := write_u32_be(b, c.old_position, offset)
	at = write_u32_be(b, c.new_position, at)
	at = write_string(b, c.old_text, at)
	return write_string(b, c.new_text, at)
}

// Appends a change that owns its texts and returns the offset behind it.
text_change_read :: proc(b: []byte, offset: int, dest: ^[dynamic]Text_Change, allocator := context.allocator) -> int {
	c: Text_Change
	at := offset
	c.old_position, at = read_u32_be(b, at)
	c.new_position, at = read_u32_be(b, at)
	c.old_text, at = read_string(b, at, allocator)
	c.new_text, at = read_string(b, at, allocator)
	append(dest, c)
	return at
}

// The changes that have the effect of `prev_edits` followed by `curr_edits`. The result and its texts are owned by the caller.
compress_consecutive_text_changes :: proc(prev_edits, curr_edits: []Text_Change, allocator := context.allocator) -> []Text_Change {
	changes := curr_edits
	if len(prev_edits) > 0 do changes = compress(prev_edits, curr_edits)
	result := make([]Text_Change, len(changes), allocator)
	for c, i in changes do result[i] = text_change_clone(c, allocator)
	return result
}

// Works with slices of the inputs and temporary memory.
@(private = "file")
Compressor :: struct {
	prev_edits:        []Text_Change,
	curr_edits:        []Text_Change,
	result:            [dynamic]Text_Change,
	prev_delta_offset: int,
	curr_delta_offset: int,
}

@(private = "file")
compress :: proc(prev_edits, curr_edits: []Text_Change) -> []Text_Change {
	c := Compressor {
		prev_edits = prev_edits,
		curr_edits = curr_edits,
		result     = make([dynamic]Text_Change, 0, len(prev_edits) + len(curr_edits), context.temp_allocator),
	}
	prev_index, curr_index := 0, 0
	prev_edit, has_prev := get(prev_edits, prev_index)
	curr_edit, has_curr := get(curr_edits, curr_index)

	for prev_index < len(prev_edits) || curr_index < len(curr_edits) {
		if !has_prev {
			accept_curr(&c, curr_edit)
			curr_index += 1
			curr_edit, has_curr = get(curr_edits, curr_index)
			continue
		}
		if !has_curr {
			accept_prev(&c, prev_edit)
			prev_index += 1
			prev_edit, has_prev = get(prev_edits, prev_index)
			continue
		}
		if text_change_old_end(curr_edit) <= prev_edit.new_position {
			accept_curr(&c, curr_edit)
			curr_index += 1
			curr_edit, has_curr = get(curr_edits, curr_index)
			continue
		}
		if text_change_new_end(prev_edit) <= curr_edit.old_position {
			accept_prev(&c, prev_edit)
			prev_index += 1
			prev_edit, has_prev = get(prev_edits, prev_index)
			continue
		}
		if curr_edit.old_position < prev_edit.new_position {
			e1, e2 := split_curr(curr_edit, prev_edit.new_position - curr_edit.old_position)
			accept_curr(&c, e1)
			curr_edit = e2
			continue
		}
		if prev_edit.new_position < curr_edit.old_position {
			e1, e2 := split_prev(prev_edit, curr_edit.old_position - prev_edit.new_position)
			accept_prev(&c, e1)
			prev_edit = e2
			continue
		}

		// Both start at the same place.
		merge_prev, merge_curr: Text_Change
		if text_change_old_end(curr_edit) == text_change_new_end(prev_edit) {
			merge_prev, merge_curr = prev_edit, curr_edit
			prev_index += 1
			prev_edit, has_prev = get(prev_edits, prev_index)
			curr_index += 1
			curr_edit, has_curr = get(curr_edits, curr_index)
		} else if text_change_old_end(curr_edit) < text_change_new_end(prev_edit) {
			e1, e2 := split_prev(prev_edit, len(curr_edit.old_text))
			merge_prev, merge_curr = e1, curr_edit
			prev_edit = e2
			curr_index += 1
			curr_edit, has_curr = get(curr_edits, curr_index)
		} else {
			e1, e2 := split_curr(curr_edit, len(prev_edit.new_text))
			merge_prev, merge_curr = prev_edit, e1
			prev_index += 1
			prev_edit, has_prev = get(prev_edits, prev_index)
			curr_edit = e2
		}
		append(&c.result, Text_Change{merge_prev.old_position, merge_prev.old_text, merge_curr.new_position, merge_curr.new_text})
		c.prev_delta_offset += len(merge_prev.new_text) - len(merge_prev.old_text)
		c.curr_delta_offset += len(merge_curr.new_text) - len(merge_curr.old_text)
	}
	return remove_no_ops(merge(c.result[:]))
}

@(private = "file")
get :: proc(edits: []Text_Change, index: int) -> (edit: Text_Change, ok: bool) {
	if index >= len(edits) do return
	return edits[index], true
}

@(private = "file")
accept_curr :: proc(c: ^Compressor, e: Text_Change) {
	append(&c.result, Text_Change{e.old_position - c.prev_delta_offset, e.old_text, e.new_position, e.new_text})
	c.curr_delta_offset += len(e.new_text) - len(e.old_text)
}

@(private = "file")
accept_prev :: proc(c: ^Compressor, e: Text_Change) {
	append(&c.result, Text_Change{e.old_position, e.old_text, e.new_position + c.curr_delta_offset, e.new_text})
	c.prev_delta_offset += len(e.new_text) - len(e.old_text)
}

@(private = "file")
split_prev :: proc(e: Text_Change, offset: int) -> (Text_Change, Text_Change) {
	return {e.old_position, e.old_text, e.new_position, e.new_text[:offset]}, {text_change_old_end(e), "", e.new_position + offset, e.new_text[offset:]}
}

@(private = "file")
split_curr :: proc(e: Text_Change, offset: int) -> (Text_Change, Text_Change) {
	return {e.old_position, e.old_text[:offset], e.new_position, e.new_text}, {e.old_position + offset, e.old_text[offset:], text_change_new_end(e), ""}
}

// Joins runs of touching changes. Each run is joined once, so that many small changes stay linear.
@(private = "file")
merge :: proc(edits: []Text_Change) -> []Text_Change {
	if len(edits) == 0 do return edits
	result := make([dynamic]Text_Change, 0, len(edits), context.temp_allocator)
	for i := 0; i < len(edits); {
		j := i + 1
		for j < len(edits) && text_change_old_end(edits[j - 1]) == edits[j].old_position do j += 1
		first := edits[i]
		if j > i + 1 {
			old_length, new_length := 0, 0
			for e in edits[i:j] {
				old_length += len(e.old_text)
				new_length += len(e.new_text)
			}
			old_text := make([dynamic]u16, 0, old_length, context.temp_allocator)
			new_text := make([dynamic]u16, 0, new_length, context.temp_allocator)
			for e in edits[i:j] {
				append(&old_text, ..base.text_units(e.old_text))
				append(&new_text, ..base.text_units(e.new_text))
			}
			first.old_text = string16(old_text[:])
			first.new_text = string16(new_text[:])
		}
		append(&result, first)
		i = j
	}
	return result[:]
}

@(private = "file")
remove_no_ops :: proc(edits: []Text_Change) -> []Text_Change {
	n := 0
	result := make([]Text_Change, len(edits), context.temp_allocator)
	for e in edits {
		if e.old_text == e.new_text do continue
		result[n] = e
		n += 1
	}
	return result[:n]
}
