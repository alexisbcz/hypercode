// Ported from vscode/src/vs/editor/common/model/mirrorTextModel.ts (MIT)
package editor_common

import "hc:base"

Model_Content_Change :: struct {
	range:        Range, // the old range that was replaced
	range_offset: int, // offset of the range before the change
	range_length: int, // length of the range before the change
	text:         string16, // the new text
}

// A plain copy of a model's lines, kept up to date with its events. The zero value is empty.
Mirror_Text_Model :: struct {
	uri:               base.Uri, // borrowed
	lines:             [dynamic]string16, // owned
	eol:               string16, // static
	version_id:        int,
	line_starts:       Prefix_Sum_Computer,
	has_line_starts:   bool,
	cached_text_value: string16,
	has_cached_text:   bool,
}

@(private = "file")
static_eol :: proc(eol: string16) -> string16 {return "\r\n" if len(eol) == 2 else "\n"}

// Copies the lines. uri must outlive the mirror.
mirror_text_model_init :: proc(m: ^Mirror_Text_Model, uri: base.Uri, lines: []string16, eol: string16, version_id: int) {
	m^ = {
		uri = uri,
		eol = static_eol(eol),
		version_id = version_id,
	}
	reserve(&m.lines, len(lines))
	for line in lines do append(&m.lines, base.text_clone(line))
}

mirror_text_model_destroy :: proc(m: ^Mirror_Text_Model) {
	for line in m.lines do base.text_delete_utf16(line)
	delete(m.lines)
	forget_line_starts(m)
	forget_text(m)
	m^ = {}
}

mirror_text_model_version :: proc(m: ^Mirror_Text_Model) -> int {return m.version_id}

// Borrowed until the next event.
mirror_text_model_get_text :: proc(m: ^Mirror_Text_Model) -> string16 {
	if !m.has_cached_text {
		m.cached_text_value = base.text_join(m.lines[:], m.eol)
		m.has_cached_text = true
	}
	return m.cached_text_value
}

@(private = "file")
forget_text :: proc(m: ^Mirror_Text_Model) {
	if m.has_cached_text do base.text_delete_utf16(m.cached_text_value)
	m.cached_text_value = ""
	m.has_cached_text = false
}

@(private = "file")
forget_line_starts :: proc(m: ^Mirror_Text_Model) {
	prefix_sum_computer_destroy(&m.line_starts)
	m.has_line_starts = false
}

// Flush and end-of-line events of Text_Model carry no text (see text_model.odin): make a new mirror for a flush.
mirror_text_model_on_events :: proc(m: ^Mirror_Text_Model, e: Model_Content_Changed_Event) {
	if e.eol != "" && e.eol != m.eol {
		m.eol = static_eol(e.eol)
		forget_line_starts(m)
	}
	if !e.is_eol_change {
		// Update my lines
		for change in e.changes {
			accept_delete_range(m, change.range)
			accept_insert_text(m, {change.range.start_line_number, change.range.start_column}, change.text)
		}
	}
	m.version_id = e.version_id
	forget_text(m)
}

mirror_text_model_ensure_line_starts :: proc(m: ^Mirror_Text_Model) {
	if m.has_line_starts do return
	values := make([]u32, len(m.lines))
	defer delete(values)
	for line, i in m.lines do values[i] = u32(len(line) + len(m.eol))
	prefix_sum_computer_init(&m.line_starts, values)
	m.has_line_starts = true
}

// All changes to a line's text go through this method. Takes ownership of new_value.
@(private = "file")
set_line_text :: proc(m: ^Mirror_Text_Model, line_index: int, new_value: string16) {
	base.text_delete_utf16(m.lines[line_index])
	m.lines[line_index] = new_value
	// update prefix sum
	if m.has_line_starts do prefix_sum_computer_set_value(&m.line_starts, line_index, u32(len(new_value) + len(m.eol)))
}

@(private = "file")
accept_delete_range :: proc(m: ^Mirror_Text_Model, range: Range) {
	first := m.lines[range.start_line_number - 1]
	if range.start_line_number == range.end_line_number {
		if range.start_column == range.end_column do return // Nothing to delete
		// Delete text on the affected line
		text := base.text_concat_utf16(context.allocator, first[:range.start_column - 1], first[range.end_column - 1:])
		set_line_text(m, range.start_line_number - 1, text)
		return
	}
	// Take remaining text on last line and append it to remaining text on first line
	last := m.lines[range.end_line_number - 1]
	text := base.text_concat_utf16(context.allocator, first[:range.start_column - 1], last[range.end_column - 1:])
	set_line_text(m, range.start_line_number - 1, text)
	// Delete middle lines
	for line in m.lines[range.start_line_number:range.end_line_number] do base.text_delete_utf16(line)
	remove_range(&m.lines, range.start_line_number, range.end_line_number)
	if m.has_line_starts {
		prefix_sum_computer_remove_values(&m.line_starts, range.start_line_number, range.end_line_number - range.start_line_number)
	}
}

@(private = "file")
accept_insert_text :: proc(m: ^Mirror_Text_Model, position: Position, insert_text: string16) {
	if len(insert_text) == 0 do return // Nothing to insert
	insert_lines := base.split_lines(insert_text)
	defer delete(insert_lines)
	line := m.lines[position.line_number - 1]
	head, tail := line[:position.column - 1], line[position.column - 1:]
	if len(insert_lines) == 1 {
		// Inserting text on one line
		set_line_text(m, position.line_number - 1, base.text_concat_utf16(context.allocator, head, insert_lines[0], tail))
		return
	}
	// Append overflowing text from first line to the end of text to insert
	added := make([]string16, len(insert_lines) - 1)
	defer delete(added)
	new_lengths := make([]u32, len(added))
	defer delete(new_lengths)
	for &a, i in added {
		a = base.text_concat_utf16(context.allocator, insert_lines[i + 1], tail if i == len(added) - 1 else "")
		new_lengths[i] = u32(len(a) + len(m.eol))
	}
	// Delete overflowing text from first line and insert text on first line
	set_line_text(m, position.line_number - 1, base.text_concat_utf16(context.allocator, head, insert_lines[0]))
	// Insert new lines & store lengths
	inject_at(&m.lines, position.line_number, ..added)
	if m.has_line_starts do prefix_sum_computer_insert_values(&m.line_starts, position.line_number, new_lengths)
}

