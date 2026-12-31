// Ported from pierre/packages/diffs/src/utils/{createSeparator,createFileHeaderElement,getIconForType}.ts (Apache-2.0)
// What separators and file headers show. The DOM layer builds the elements, as documented in row_spec.odin.
package diffs

import "base:runtime"

// Which expand buttons a line-info separator has, in order.
separator_buttons :: proc(cell: Separator_Cell) -> (buttons: [2]Expansion_Directions, count: int) {
	if !cell.expandable do return
	if !cell.chunked {
		buttons[0] = .Both
		if cell.is_first_hunk do buttons[0] = .Down
		else if cell.is_last_hunk do buttons[0] = .Up
		return buttons, 1
	}
	if !cell.is_first_hunk {
		buttons[count] = .Up
		count += 1
	}
	if !cell.is_last_hunk {
		buttons[count] = .Down
		count += 1
	}
	return
}

// The text of a line-info separator. The caller owns it.
separator_text :: proc(cell: Separator_Cell, allocator: runtime.Allocator) -> string {
	if !cell.line_count_known {
		text := make([]u8, len(MESSAGE_UNKNOWN_UNMODIFIED_LINES), allocator)
		copy(text, MESSAGE_UNKNOWN_UNMODIFIED_LINES)
		return string(text)
	}
	return message_unmodified_lines(cell.collapsed_lines, allocator)
}

create_file_header :: proc {
	create_header_for_file,
	create_header_for_diff,
}

// The strings are borrowed from `file`.
create_header_for_file :: proc(file: ^File_Contents, mode: File_Header_Render_Mode, sticky: bool) -> File_Header {
	return {mode = mode, sticky = sticky, icon = .File, name = file.name}
}

// The strings are borrowed from `diff`.
create_header_for_diff :: proc(diff: ^File_Diff_Metadata, mode: File_Header_Render_Mode, sticky: bool) -> File_Header {
	h := File_Header {
		mode        = mode,
		sticky      = sticky,
		is_diff     = true,
		change_type = diff.type,
		name        = diff.name,
		prev_name   = diff.prev_name,
	}
	switch diff.type {
	case .Change: h.icon = .Change
	case .New: h.icon = .New
	case .Deleted: h.icon = .Deleted
	case .Rename_Pure: h.icon = .Rename_Pure
	case .Rename_Changed: h.icon = .Rename_Changed
	}
	if diff.type != .New || diff.addition_character_count > 0 {
		for hunk in diff.hunks {
			h.additions += hunk.addition_lines
			h.deletions += hunk.deletion_lines
		}
		h.show_deletions = h.deletions > 0 || h.additions == 0
		h.show_additions = h.additions > 0 || h.deletions == 0
	}
	return h
}
