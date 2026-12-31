// Ported from pierre/packages/diffs/src/utils/{createSeparator,createFileHeaderElement,createAnnotationElement,createEmptyRowBuffer,createNoNewlineElement}.ts and layout/RowCells.ts (Apache-2.0)
// Turns Row_Spec cells and File_Header values into elements. The markup is documented in row_spec.odin.
package diffs

import "core:fmt"
import "core:strconv"
import "hc:dom"

@(private = "file")
int_attr :: proc(b: ^dom.Builder, name: string, value: int) {
	buf: [32]u8
	dom.build_attr(b, name, strconv.write_int(buf[:], i64(value), 10))
}

@(private = "file")
flag :: proc(b: ^dom.Builder, name: string, on := true) {
	if on do dom.build_attr(b, name, "")
}

@(private = "file")
line_index_attr :: proc(b: ^dom.Builder, index: Line_Index) {
	if index.split < 0 {
		int_attr(b, "data-line-index", index.unified)
		return
	}
	buf: [64]u8
	dom.build_attr(b, "data-line-index", fmt.bprintf(buf[:], "%d,%d", index.unified, index.split))
}

@(private = "file")
buffer_style :: proc(b: ^dom.Builder, size: int, min_height: bool) {
	dom.build_style(b, .Grid_Row, fmt.tprintf("span %d", size))
	if min_height do dom.build_style(b, .Min_Height, fmt.tprintf("calc(%d * 1lh)", size))
}

@(private = "file")
gutter_buffer :: proc(b: ^dom.Builder, type: string, size := 1, min_height := false) {
	dom.build_open(b, "div")
	dom.build_attr(b, "data-gutter-buffer", type)
	int_attr(b, "data-buffer-size", size)
	buffer_style(b, size, min_height)
}

@(private = "file")
slot :: proc(b: ^dom.Builder, name: string) {
	dom.build_open(b, "slot")
	dom.build_attr(b, "name", name)
	dom.build_close(b)
}

@(private)
build_gutter_cell :: proc(b: ^dom.Builder, spec: ^Row_Spec) {
	switch &cell in spec.cell {
	case Line_Cell:
		dom.build_open(b, "div")
		dom.build_attr(b, "data-line-type", line_type_name(cell.gutter_line_type))
		int_attr(b, "data-column-number", cell.line_number)
		line_index_attr(b, cell.line_index_text)
		if cell.gutter_merge_conflict != .None do dom.build_attr(b, "data-merge-conflict", merge_conflict_line_type_name(cell.gutter_merge_conflict))
		dom.build_open(b, "span")
		flag(b, "data-line-number-content")
		dom.build_text_utf8(b, int_text(cell.line_number))
		dom.build_close(b)
		dom.build_close(b)
	case Annotation_Cell:
		gutter_buffer(b, "annotation")
		dom.build_close(b)
	case Separator_Cell:
		build_separator(b, &cell)
	case Buffer_Cell:
		gutter_buffer(b, "buffer", cell.size, true)
		dom.build_close(b)
	case No_Newline_Cell:
		gutter_buffer(b, "metadata", 1, true)
		dom.build_attr(b, "data-line-type", line_type_name(cell.line_type))
		dom.build_close(b)
	case Merge_Conflict_Marker_Cell:
		type := ""
		switch cell.type {
		case .Marker_Start: type = "merge-conflict-marker-start"
		case .Marker_Base: type = "merge-conflict-marker-base"
		case .Marker_Separator: type = "merge-conflict-marker-separator"
		case .Marker_End: type = "merge-conflict-marker-end"
		}
		gutter_buffer(b, type)
		dom.build_close(b)
	case Merge_Conflict_Actions_Cell:
		gutter_buffer(b, "merge-conflict-action")
		dom.build_close(b)
	}
}

@(private)
build_content_cell :: proc(b: ^dom.Builder, spec: ^Row_Spec) {
	switch &cell in spec.cell {
	case Line_Cell:
		build_line(b, &cell)
	case Annotation_Cell:
		dom.build_open(b, "div")
		dom.build_attr(b, "data-line-annotation", fmt.tprintf("%d,%d", cell.hunk_index, cell.line_index))
		dom.build_open(b, "div")
		flag(b, "data-annotation-content")
		for name in cell.annotations do slot(b, name)
		dom.build_close(b)
		dom.build_close(b)
	case Separator_Cell:
		build_separator(b, &cell)
	case Buffer_Cell:
		dom.build_open(b, "div")
		flag(b, "data-content-buffer")
		int_attr(b, "data-buffer-size", cell.size)
		buffer_style(b, cell.size, true)
		dom.build_close(b)
	case No_Newline_Cell:
		dom.build_open(b, "div")
		flag(b, "data-no-newline")
		dom.build_attr(b, "data-line-type", line_type_name(cell.line_type))
		flag(b, "data-column-content")
		dom.build_open(b, "span")
		dom.build_text_utf8(b, MESSAGE_NO_NEWLINE_AT_END_OF_FILE)
		dom.build_close(b)
		dom.build_close(b)
	case Merge_Conflict_Marker_Cell:
		dom.build_open(b, "div")
		dom.build_attr(b, "data-merge-conflict", merge_conflict_marker_row_type_name(cell.type))
		flag(b, "data-merge-conflict-marker-row")
		dom.build_text(b, cell.text)
		dom.build_close(b)
	case Merge_Conflict_Actions_Cell:
		build_merge_conflict_actions(b, &cell)
	}
}

@(private = "file")
build_merge_conflict_actions :: proc(b: ^dom.Builder, cell: ^Merge_Conflict_Actions_Cell) {
	dom.build_open(b, "div")
	flag(b, "data-merge-conflict-actions")
	dom.build_open(b, "div")
	flag(b, "data-merge-conflict-actions-content")
	if cell.include_default_actions {
		for resolution in Merge_Conflict_Resolution {
			if resolution != .Current {
				dom.build_open(b, "span")
				flag(b, "data-merge-conflict-action-separator")
				dom.build_text_utf8(b, "|")
				dom.build_close(b)
			}
			dom.build_open(b, "button")
			dom.build_attr(b, "type", "button")
			dom.build_attr(b, "data-merge-conflict-action", merge_conflict_resolution_name(resolution))
			int_attr(b, "data-merge-conflict-conflict-index", cell.conflict_index)
			switch resolution {
			case .Current: dom.build_text_utf8(b, MESSAGE_ACCEPT_CURRENT_CHANGE)
			case .Incoming: dom.build_text_utf8(b, MESSAGE_ACCEPT_INCOMING_CHANGE)
			case .Both: dom.build_text_utf8(b, MESSAGE_ACCEPT_BOTH)
			}
			dom.build_close(b)
		}
	}
	dom.build_open(b, "slot")
	dom.build_attr(b, "name", get_merge_conflict_action_slot_name(cell.hunk_index, cell.line_index, cell.conflict_index, context.temp_allocator))
	flag(b, "data-merge-conflict-action-slot")
	dom.build_close(b)
	dom.build_close(b)
	dom.build_close(b)
}

@(private = "file")
build_expand_button :: proc(b: ^dom.Builder, direction: Expansion_Directions) {
	dom.build_open(b, "div")
	dom.build_attr(b, "role", "button")
	flag(b, "data-expand-button")
	switch direction {
	case .Both: flag(b, "data-expand-both")
	case .Up: flag(b, "data-expand-up")
	case .Down: flag(b, "data-expand-down")
	}
	build_icon(b, direction == .Both ? "diffs-icon-expand-all" : "diffs-icon-expand", open = true)
	flag(b, "data-icon")
	dom.build_close(b)
	dom.build_close(b)
}

@(private = "file")
build_separator :: proc(b: ^dom.Builder, cell: ^Separator_Cell) {
	line_info := cell.type == .Line_Info || cell.type == .Line_Info_Basic
	text := line_info ? separator_text(cell^, context.temp_allocator) : ""
	type := cell.type
	if cell.type == .Metadata && len(cell.hunk_specs) == 0 || line_info && text == "" do type = .Simple
	dom.build_open(b, "div")
	dom.build_attr(b, "data-separator", hunk_separators_name(type))
	if cell.expandable do int_attr(b, "data-expand-index", cell.hunk_index)
	flag(b, "data-separator-first", cell.is_first_hunk)
	flag(b, "data-separator-last", cell.is_last_hunk)
	switch type {
	case .Metadata:
		dom.build_open(b, "div")
		flag(b, "data-separator-wrapper")
		dom.build_text(b, cell.hunk_specs)
		dom.build_close(b)
	case .Line_Info, .Line_Info_Basic:
		dom.build_open(b, "div")
		flag(b, "data-separator-wrapper")
		if cell.expandable {
			if !cell.chunked {
				build_expand_button(b, !cell.is_first_hunk && !cell.is_last_hunk ? .Both : cell.is_first_hunk ? .Down : .Up)
			} else {
				flag(b, "data-separator-multi-button", !cell.is_first_hunk && !cell.is_last_hunk)
				if !cell.is_first_hunk do build_expand_button(b, .Up)
				if !cell.is_last_hunk do build_expand_button(b, .Down)
			}
		}
		dom.build_open(b, "div")
		flag(b, "data-separator-content")
		dom.build_open(b, "span")
		flag(b, "data-unmodified-lines")
		dom.build_text_utf8(b, text)
		dom.build_close(b)
		dom.build_close(b)
		if cell.chunked && cell.expandable {
			dom.build_open(b, "div")
			dom.build_attr(b, "role", "button")
			flag(b, "data-expand-button")
			flag(b, "data-expand-all-button")
			dom.build_text_utf8(b, MESSAGE_EXPAND_ALL)
			dom.build_close(b)
		}
		dom.build_close(b)
	case .Custom:
		slot(b, get_hunk_separator_slot_name(cell.column, cell.hunk_index, context.temp_allocator))
	case .Simple:
	}
	dom.build_close(b)
}

@(private = "file")
build_name :: proc(b: ^dom.Builder, attribute, name: string) {
	dom.build_open(b, "div")
	flag(b, attribute)
	dom.build_open(b, "bdi")
	dom.build_text_utf8(b, name)
	dom.build_close(b)
	dom.build_close(b)
}

// Builds the header element. It belongs to the caller until it is inserted.
@(private)
create_file_header_element :: proc(doc: ^dom.Document, header: File_Header) -> ^dom.Element {
	builder := dom.build_begin(doc)
	b := &builder
	dom.build_open(b, "div")
	dom.build_attr(b, "data-diffs-header", header.mode == .Custom ? "custom" : "default")
	if header.is_diff do dom.build_attr(b, "data-change-type", change_type_name(header.change_type))
	flag(b, "data-sticky", header.sticky)
	if header.mode == .Custom {
		slot(b, CUSTOM_HEADER_SLOT_ID)
	} else {
		dom.build_open(b, "div")
		flag(b, "data-header-content")
		slot(b, HEADER_PREFIX_SLOT_ID)
		icon := ""
		switch header.icon {
		case .File: icon = "diffs-icon-file-code"
		case .Change: icon = "diffs-icon-symbol-modified"
		case .New: icon = "diffs-icon-symbol-added"
		case .Deleted: icon = "diffs-icon-symbol-deleted"
		case .Rename_Pure, .Rename_Changed: icon = "diffs-icon-symbol-moved"
		}
		build_icon(b, icon, open = true)
		dom.build_attr(b, "data-change-icon", header.is_diff ? change_type_name(header.change_type) : "file")
		dom.build_close(b)
		if header.prev_name != "" {
			build_name(b, "data-prev-name", header.prev_name)
			build_icon(b, "diffs-icon-arrow-right-short", open = true)
			flag(b, "data-rename-icon")
			dom.build_close(b)
		}
		build_name(b, "data-title", header.name)
		slot(b, HEADER_FILENAME_SUFFIX_SLOT_ID)
		dom.build_close(b)

		dom.build_open(b, "div")
		flag(b, "data-metadata")
		if header.show_deletions {
			dom.build_open(b, "span")
			flag(b, "data-deletions-count")
			dom.build_text_utf8(b, fmt.tprintf("-%s", format_number(header.deletions, context.temp_allocator)))
			dom.build_close(b)
		}
		if header.show_additions {
			dom.build_open(b, "span")
			flag(b, "data-additions-count")
			dom.build_text_utf8(b, fmt.tprintf("+%s", format_number(header.additions, context.temp_allocator)))
			dom.build_close(b)
		}
		slot(b, HEADER_METADATA_SLOT_ID)
		dom.build_close(b)
	}
	dom.build_close(b)
	fragment := dom.build_finish(b)
	el := dom.remove(fragment.first)
	dom.destroy(fragment)
	return el
}

@(private = "file")
build_line :: proc(b: ^dom.Builder, cell: ^Line_Cell) {
	dom.build_open(b, "div")
	int_attr(b, "data-line", cell.line_number)
	if cell.alt_line_number > 0 do int_attr(b, "data-alt-line", cell.alt_line_number)
	dom.build_attr(b, "data-line-type", line_type_name(cell.line_type))
	line_index_attr(b, cell.line_index_text)
	if cell.merge_conflict != .None do dom.build_attr(b, "data-merge-conflict", merge_conflict_line_type_name(cell.merge_conflict))
	cursor := row_text_begin(cell)
	empty := true
	for piece in row_text_next(&cursor) {
		empty = false
		if piece.mark_start {
			dom.build_open(b, "span")
			flag(b, "data-diff-span")
		}
		if piece.type == .None do dom.build_text(b, piece.text)
		else do dom.build_span(b, token_class_name(piece.type), piece.text)
		if piece.mark_end do dom.build_close(b)
	}
	if empty {
		dom.build_open(b, "br")
		dom.build_close(b)
	}
	if cell.cut_length >= 0 {
		dom.build_open(b, "button")
		dom.build_attr(b, "type", "button")
		flag(b, "data-expand-line")
		addition, deletion := cell.line_number, cell.alt_line_number
		if cell.side == .Deletions do addition, deletion = deletion, addition
		if addition > 0 do int_attr(b, "data-addition-line-number", addition)
		if deletion > 0 do int_attr(b, "data-deletion-line-number", deletion)
		dom.build_attr(b, "aria-label", MESSAGE_EXPAND_LINE)
		build_icon(b, "diffs-icon-ellipsis")
		dom.build_close(b)
	}
	dom.build_close(b)
}
