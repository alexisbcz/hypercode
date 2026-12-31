// Ported from pierre/packages/diffs/src/utils/{parseMergeConflictDiffFromFile,getMergeConflictLineTypes,areMergeConflictActionsEqual}.ts (Apache-2.0)
// Reads a file with git's conflict markers (<<<<<<< ======= >>>>>>>) as a diff: the "current" lines are deletions, the
// "incoming" lines are additions, everything else, also a diff3 "base" section, is shared context. Next to the diff come
// the actions, which say where each conflict sits in the hunks, and the rows that show the markers.
//
// Context lines are buffered until it is known whether they lead, trail or join changes, because a hunk keeps only
// `max_context_lines` of them at its edges and splits when a gap is more than twice as long.
package diffs

import "core:slice"
import "core:strings"
import "hc:base"

DEFAULT_MERGE_CONFLICT_CONTEXT_LINES :: 6

Parse_Merge_Conflict_Result :: struct {
	file_diff:     ^File_Diff_Metadata,
	current_file:  ^File_Contents, // every conflict resolved to the current side
	incoming_file: ^File_Contents,
	actions:       []Maybe(Merge_Conflict_Diff_Action), // by conflict index; hosts set resolved ones to nil
	marker_rows:   []Merge_Conflict_Marker_Row,
}

// Frees the lists and drops one reference of the diff and both files.
parse_merge_conflict_result_destroy :: proc(r: Parse_Merge_Conflict_Result, allocator := context.allocator) {
	file_diff_release(r.file_diff)
	file_contents_release(r.current_file)
	file_contents_release(r.incoming_file)
	delete(r.actions, allocator)
	delete(r.marker_rows, allocator)
}

Merge_Conflict_Anchor :: struct {
	hunk_index: int,
	line_index: int, // unified row
}

get_merge_conflict_action_anchor :: proc(action: ^Merge_Conflict_Diff_Action, diff: ^File_Diff_Metadata) -> (anchor: Merge_Conflict_Anchor, ok: bool) {
	if action.hunk_index < 0 || action.hunk_index >= len(diff.hunks) do return
	return {action.hunk_index, unified_line_start_of_content(&diff.hunks[action.hunk_index], action.start_content_index)}, true
}

@(private = "file")
Stage :: enum u8 {
	Current,
	Base,
	Incoming,
}

@(private = "file")
Flush_Mode :: enum u8 {
	Before_Change,
	Leading,
	Trailing,
}

@(private = "file")
Marker :: enum u8 {
	None,
	Start,
	Base,
	Separator,
	End,
}

// A buffered context line that belongs to a conflict's base section.
@(private = "file")
Base_Line :: struct {
	offset:         int, // in the buffer
	conflict_index: int,
}

@(private = "file")
Hunk_Builder :: struct {
	active:                bool,
	addition_start:        int,
	deletion_start:        int,
	addition_count:        int,
	deletion_count:        int,
	addition_lines:        int,
	deletion_lines:        int,
	addition_line_index:   int,
	deletion_line_index:   int,
	hunk_content:          [dynamic]Hunk_Content,
	// Buffered lines are consecutive on both sides, so their starts and a count say all.
	buffer_addition_start: int,
	buffer_deletion_start: int,
	buffer_count:          int,
	base_lines:            [dynamic]Base_Line,
}

// A conflict whose end marker has not come yet.
@(private = "file")
Frame :: struct {
	conflict_index:         int,
	stage:                  Stage,
	start_line_index:       int,
	base_marker_line_index: Maybe(int),
	separator_line_index:   Maybe(int),
}

@(private = "file")
Parse_State :: struct {
	storage:            ^Storage,
	deletion_lines:     [dynamic]string16,
	addition_lines:     [dynamic]string16,
	stack:              [dynamic]Frame,
	actions:            [dynamic]Merge_Conflict_Diff_Action,
	hunks:              [dynamic]Hunk,
	split_line_count:   int,
	unified_line_count: int,
	last_hunk_end:      int,
	hunk:               Hunk_Builder,
	max_context_lines:  int,
	err:                string,
}

// Walks every line once. The caller owns the result: parse_merge_conflict_result_destroy.
parse_merge_conflict_diff_from_file :: proc(
	file: ^File_Contents,
	max_context_lines := DEFAULT_MERGE_CONFLICT_CONTEXT_LINES,
	allocator := context.allocator,
) -> (
	result: Parse_Merge_Conflict_Result,
	err: string,
) {
	s := Parse_State {
		storage           = storage_create(),
		max_context_lines = max(max_context_lines, 1),
	}
	defer {
		delete(s.deletion_lines)
		delete(s.addition_lines)
		delete(s.stack)
		delete(s.actions)
		delete(s.hunks)
		delete(s.hunk.hunk_content)
		delete(s.hunk.base_lines)
	}
	a := storage_allocator(s.storage)
	contents := storage_share_contents(s.storage, file)

	line_start, line_index := 0, 0
	units := base.text_units(contents)
	for unit, i in units {
		if unit != '\n' do continue
		process_line(&s, contents[line_start:i + 1], line_index)
		line_start = i + 1
		line_index += 1
	}
	if line_start < len(units) do process_line(&s, contents[line_start:], line_index)

	if s.err == "" && len(s.stack) > 0 do s.err = "parseMergeConflictDiffFromFile: unfinished merge conflict marker stack"
	if s.err == "" && s.hunk.active && len(s.hunk.hunk_content) > 0 {
		flush_buffered_context(&s, .Trailing)
		finalize_active_hunk(&s)
	}
	if s.err != "" {
		storage_release(s.storage)
		return {}, s.err
	}

	if len(s.hunks) > 0 && len(s.addition_lines) > 0 && len(s.deletion_lines) > 0 {
		collapsed_after := max(len(s.addition_lines) - s.last_hunk_end, 0)
		s.split_line_count += collapsed_after
		s.unified_line_count += collapsed_after
	}

	current_contents := base.text_join(s.deletion_lines[:], string16(""), context.allocator)
	defer base.text_delete_utf16(current_contents)
	incoming_contents := base.text_join(s.addition_lines[:], string16(""), context.allocator)
	defer base.text_delete_utf16(incoming_contents)
	result.current_file = create_resolved_file(file, ":merge-conflict-current", current_contents)
	result.incoming_file = create_resolved_file(file, ":merge-conflict-incoming", incoming_contents)

	diff := File_Diff_Metadata {
		name                     = base.text_clone(file.name, a),
		hunks                    = slice.clone(s.hunks[:], a),
		split_line_count         = s.split_line_count,
		unified_line_count       = s.unified_line_count,
		deletion_lines           = slice.clone(s.deletion_lines[:], a),
		addition_lines           = slice.clone(s.addition_lines[:], a),
		deletion_character_count = len(current_contents),
		addition_character_count = len(incoming_contents),
	}
	if len(incoming_contents) == 0 do diff.type = .Deleted
	else if len(current_contents) == 0 do diff.type = .New
	if file.cache_key != "" do diff.cache_key = strings.concatenate({file.cache_key, ":merge-conflict-diff"}, a)
	result.file_diff = file_diff_create(diff, s.storage)

	result.actions = make([]Maybe(Merge_Conflict_Diff_Action), len(s.actions), allocator)
	for action, i in s.actions do result.actions[i] = action
	result.marker_rows = build_merge_conflict_marker_rows(result.file_diff, result.actions, allocator)
	return result, ""
}

@(private = "file")
create_resolved_file :: proc(file: ^File_Contents, suffix: string, contents: string16) -> ^File_Contents {
	key := strings.concatenate({file.cache_key, suffix}, context.temp_allocator) if file.cache_key != "" else ""
	return file_contents_create(file.name, contents, file.lang, file.header, key)
}

@(private = "file")
fail :: proc(s: ^Parse_State, message: string) {
	if s.err == "" do s.err = message
}

@(private = "file")
process_line :: proc(s: ^Parse_State, line: string16, index: int) {
	if s.err != "" do return
	if len(s.stack) == 0 {
		// Outside a conflict only a start marker matters.
		if marker_type(line) == .Start do handle_start_marker(s, line, index)
		else do emit_context_line(s, line)
		return
	}
	frame := &s.stack[len(s.stack) - 1]
	switch marker_type(line) {
	case .Start: handle_start_marker(s, line, index)
	case .Base:
		frame.stage = .Base
		frame.base_marker_line_index = index
		s.actions[frame.conflict_index].marker_lines.base = line
	case .Separator:
		frame.stage = .Incoming
		frame.separator_line_index = index
		s.actions[frame.conflict_index].marker_lines.separator = line
	case .End: finalize_conflict(s, pop(&s.stack), index, line)
	case .None:
		switch frame.stage {
		case .Current: emit_change_line(s, line, frame.conflict_index, .Current)
		case .Base: emit_context_line(s, line, frame.conflict_index)
		case .Incoming: emit_change_line(s, line, frame.conflict_index, .Incoming)
		}
	}
}

// Starts are "the next line to consume", 1-based. The lists keep their memory.
@(private = "file")
begin_hunk :: proc(h: ^Hunk_Builder, addition_start, deletion_start: int) {
	contents, base_lines := h.hunk_content, h.base_lines
	clear(&contents)
	clear(&base_lines)
	h^ = {
		active                = true,
		addition_start        = addition_start,
		deletion_start        = deletion_start,
		addition_line_index   = max(addition_start - 1, 0),
		deletion_line_index   = max(deletion_start - 1, 0),
		buffer_addition_start = max(addition_start - 1, 0),
		buffer_deletion_start = max(deletion_start - 1, 0),
		hunk_content          = contents,
		base_lines            = base_lines,
	}
}

@(private = "file")
ensure_active_hunk :: proc(s: ^Parse_State) {
	if !s.hunk.active do begin_hunk(&s.hunk, len(s.addition_lines) + 1, len(s.deletion_lines) + 1)
}

// Ties a conflict to a block of the current hunk and widens the range of blocks it covers.
@(private = "file")
assign_conflict_content :: proc(s: ^Parse_State, conflict_index: int, role: Stage, content_index: int) {
	action := &s.actions[conflict_index]
	hunk_index := len(s.hunks)
	if action.hunk_index < 0 {
		action.hunk_index = hunk_index
	} else if action.hunk_index != hunk_index {
		fail(s, "parseMergeConflictDiffFromFile: a conflict spans multiple hunks and cannot be anchored")
		return
	}
	if action.start_content_index < 0 do action.start_content_index = content_index
	action.end_content_index = content_index
	action.end_marker_content_index = content_index
	switch role {
	case .Current: if action.current_content_index == nil do action.current_content_index = content_index
	case .Base: if action.base_content_index == nil do action.base_content_index = content_index
	case .Incoming: action.incoming_content_index = content_index
	}
}

// Moves the buffered context lines into the hunk, as many as the mode keeps.
@(private = "file")
flush_buffered_context :: proc(s: ^Parse_State, mode: Flush_Mode) {
	h := &s.hunk
	count := h.buffer_count
	addition_start, deletion_start := h.buffer_addition_start, h.buffer_deletion_start
	skipped := 0
	if count > s.max_context_lines {
		switch mode {
		case .Leading:
			skipped = count - s.max_context_lines
			addition_start += skipped
			deletion_start += skipped
			count = s.max_context_lines
			h.addition_start += skipped
			h.deletion_start += skipped
			h.addition_line_index += skipped
			h.deletion_line_index += skipped
		case .Trailing: count = s.max_context_lines
		case .Before_Change:
		}
	}
	if count > 0 {
		last := len(h.hunk_content) - 1
		if last >= 0 && h.hunk_content[last].type == .Context {
			h.hunk_content[last].lines += count
		} else {
			append(&h.hunk_content, Hunk_Content{type = .Context, lines = count, addition_line_index = addition_start, deletion_line_index = deletion_start})
			last += 1
		}
		h.addition_count += count
		h.deletion_count += count
		for line in h.base_lines {
			if line.offset >= skipped && line.offset < skipped + count do assign_conflict_content(s, line.conflict_index, .Base, last)
		}
	}
	h.buffer_count = 0
	clear(&h.base_lines)
}

@(private = "file")
finalize_active_hunk :: proc(s: ^Parse_State) {
	h := &s.hunk
	h.active = false
	if len(h.hunk_content) == 0 do return
	a := storage_allocator(s.storage)

	split, unified := 0, 0
	for content in h.hunk_content {
		split_rows, unified_rows := hunk_content_rows(content)
		split += split_rows
		unified += unified_rows
	}
	// A side without lines names the line before the hunk, as in a unified diff's header.
	addition_start := h.addition_start - 1 if h.addition_count == 0 else h.addition_start
	deletion_start := h.deletion_start - 1 if h.deletion_count == 0 else h.deletion_start
	collapsed_before := max(get_hunk_side_start_boundary(addition_start, h.addition_count) - s.last_hunk_end, 0)
	specs := format_hunk_specs(deletion_start, h.deletion_count, addition_start, h.addition_count, "\n", context.temp_allocator)
	append(
		&s.hunks,
		Hunk {
			collapsed_before = collapsed_before,
			addition_start = addition_start,
			addition_count = h.addition_count,
			addition_lines = h.addition_lines,
			addition_line_index = h.addition_line_index,
			deletion_start = deletion_start,
			deletion_count = h.deletion_count,
			deletion_lines = h.deletion_lines,
			deletion_line_index = h.deletion_line_index,
			hunk_content = slice.clone(h.hunk_content[:], a),
			hunk_specs = base.string_to_utf16(specs, a),
			split_line_start = s.split_line_count + collapsed_before,
			split_line_count = split,
			unified_line_start = s.unified_line_count + collapsed_before,
			unified_line_count = unified,
		},
	)
	s.split_line_count += collapsed_before + split
	s.unified_line_count += collapsed_before + unified
	s.last_hunk_end = get_hunk_side_end_boundary(addition_start, h.addition_count)
}

// The gap since the last change is too long: ends the hunk with the first buffered lines, starts the next one with the last
// ones, and collapses what is between.
@(private = "file")
split_hunk_with_buffered_context :: proc(s: ^Parse_State) {
	h := &s.hunk
	count := h.buffer_count
	tail := count - s.max_context_lines
	next_addition, next_deletion := h.buffer_addition_start + tail, h.buffer_deletion_start + tail
	tail_lines := make([dynamic]Base_Line, context.temp_allocator)
	for line in h.base_lines do if line.offset >= tail do append(&tail_lines, Base_Line{line.offset - tail, line.conflict_index})

	flush_buffered_context(s, .Trailing)
	omitted := count - s.max_context_lines * 2
	addition_start := h.addition_start + h.addition_count + omitted
	deletion_start := h.deletion_start + h.deletion_count + omitted
	finalize_active_hunk(s)

	begin_hunk(h, addition_start, deletion_start)
	h.buffer_addition_start = next_addition
	h.buffer_deletion_start = next_deletion
	h.buffer_count = s.max_context_lines
	append(&h.base_lines, ..tail_lines[:])
}

// `base_conflict_index` >= 0: the line is in the base section of that conflict.
@(private = "file")
emit_context_line :: proc(s: ^Parse_State, line: string16, base_conflict_index := -1) {
	ensure_active_hunk(s)
	h := &s.hunk
	if h.buffer_count == 0 {
		h.buffer_addition_start = len(s.addition_lines)
		h.buffer_deletion_start = len(s.deletion_lines)
	}
	append(&s.addition_lines, line)
	append(&s.deletion_lines, line)
	if base_conflict_index >= 0 do append(&h.base_lines, Base_Line{h.buffer_count, base_conflict_index})
	h.buffer_count += 1
}

// `role` .Current adds a deletion, .Incoming an addition.
@(private = "file")
emit_change_line :: proc(s: ^Parse_State, line: string16, conflict_index: int, role: Stage) {
	ensure_active_hunk(s)
	h := &s.hunk
	if len(h.hunk_content) > 0 && h.buffer_count > s.max_context_lines * 2 do split_hunk_with_buffered_context(s)
	flush_buffered_context(s, .Leading if len(h.hunk_content) == 0 else .Before_Change)

	last := len(h.hunk_content) - 1
	if last < 0 || h.hunk_content[last].type != .Change {
		append(&h.hunk_content, Hunk_Content{type = .Change, addition_line_index = len(s.addition_lines), deletion_line_index = len(s.deletion_lines)})
		last += 1
	}
	if role == .Incoming {
		append(&s.addition_lines, line)
		h.hunk_content[last].additions += 1
		h.addition_count += 1
		h.addition_lines += 1
	} else {
		append(&s.deletion_lines, line)
		h.hunk_content[last].deletions += 1
		h.deletion_count += 1
		h.deletion_lines += 1
	}
	assign_conflict_content(s, conflict_index, role, last)
}

@(private = "file")
handle_start_marker :: proc(s: ^Parse_State, line: string16, line_index: int) {
	conflict_index := len(s.actions)
	append(&s.stack, Frame{conflict_index = conflict_index, start_line_index = line_index})
	append(
		&s.actions,
		Merge_Conflict_Diff_Action {
			data = {hunk_index = -1, start_content_index = -1, end_content_index = -1, end_marker_content_index = -1},
			conflict_index = conflict_index,
			marker_lines = {start = line},
		},
	)
}

@(private = "file")
finalize_conflict :: proc(s: ^Parse_State, frame: Frame, end_line_index: int, end_marker_line: string16) {
	if frame.separator_line_index == nil {
		fail(s, "parseMergeConflictDiffFromFile: a conflict is missing a separator marker")
		return
	}
	action := &s.actions[frame.conflict_index]
	action.marker_lines.end = end_marker_line
	action.conflict = merge_conflict_region(frame, frame.conflict_index, end_line_index)

	// An empty side has no block of its own and uses the other side's.
	fallback := action.current_content_index if action.current_content_index != nil else action.incoming_content_index
	if action.current_content_index == nil do action.current_content_index = fallback
	if action.incoming_content_index == nil do action.incoming_content_index = fallback
	if index, ok := fallback.?; ok {
		if action.start_content_index < 0 do action.start_content_index = index
		if action.end_content_index < 0 do action.end_content_index = index
		if action.end_marker_content_index < 0 do action.end_marker_content_index = index
	}
	if action.hunk_index < 0 || action.start_content_index < 0 || action.end_content_index < 0 || action.end_marker_content_index < 0 {
		fail(s, "parseMergeConflictDiffFromFile: failed to anchor a merge conflict")
	}
}

@(private = "file")
merge_conflict_region :: proc(frame: Frame, conflict_index, end_line_index: int) -> Merge_Conflict_Region {
	separator := frame.separator_line_index.? or_else frame.start_line_index
	region := Merge_Conflict_Region {
		conflict_index         = conflict_index,
		start_line_index       = frame.start_line_index,
		start_line_number      = frame.start_line_index + 1,
		separator_line_index   = separator,
		separator_line_number  = separator + 1,
		end_line_index         = end_line_index,
		end_line_number        = end_line_index + 1,
		base_marker_line_index = frame.base_marker_line_index,
	}
	if base_index, ok := frame.base_marker_line_index.?; ok do region.base_marker_line_number = base_index + 1
	return region
}

// 7 or more of the marker's character, then nothing or white space and a label. A separator has no label.
@(private = "file")
marker_type :: proc(line: string16) -> Marker #no_bounds_check {
	if len(line) < 7 do return .None
	code := line[0]
	if code != '<' && code != '>' && code != '=' && code != '|' do return .None
	end := len(line)
	if line[end - 1] == '\n' do end -= 1
	if end > 0 && line[end - 1] == '\r' do end -= 1
	length := 0
	for length < end && line[length] == code do length += 1
	if length < 7 do return .None
	if code == '=' do return .Separator if length == end else .None
	if length != end && line[length] != ' ' && (line[length] < '\t' || line[length] > '\r') do return .None
	switch code {
	case '<': return .Start
	case '>': return .End
	}
	return .Base
}

// ---------------------------------------------------------------------------------------------------------------------
// Marker rows

@(private = "file")
unified_line_start_of_content :: proc(hunk: ^Hunk, content_index: int) -> int {
	line_index := hunk.unified_line_start
	for content in hunk.hunk_content[:clamp(content_index, 0, len(hunk.hunk_content))] {
		_, rows := hunk_content_rows(content)
		line_index += rows
	}
	return line_index
}

@(private = "file")
content_at :: proc(hunk: ^Hunk, index: Maybe(int)) -> (content: Hunk_Content, ok: bool) {
	i := index.? or_return
	if i < 0 || i >= len(hunk.hunk_content) do return
	return hunk.hunk_content[i], true
}

// Where the marker lines show in the unified view. The caller owns the list.
build_merge_conflict_marker_rows :: proc(
	diff: ^File_Diff_Metadata,
	actions: []Maybe(Merge_Conflict_Diff_Action),
	allocator := context.allocator,
) -> []Merge_Conflict_Marker_Row {
	rows := make([dynamic]Merge_Conflict_Marker_Row, allocator)
	push :: proc(
		rows: ^[dynamic]Merge_Conflict_Marker_Row,
		action: ^Merge_Conflict_Diff_Action,
		type: Merge_Conflict_Marker_Row_Type,
		content_index: int,
		text: string16,
		line_index: int,
	) {
		append(
			rows,
			Merge_Conflict_Marker_Row {
				type = type,
				hunk_index = action.hunk_index,
				content_index = content_index,
				conflict_index = action.conflict_index,
				line_text = text,
				line_index = line_index,
			},
		)
	}
	line_end :: proc(hunk: ^Hunk, content_index: int) -> int {
		start := unified_line_start_of_content(hunk, content_index)
		return max(start, unified_line_start_of_content(hunk, content_index + 1) - 1)
	}

	for maybe_action in actions {
		action := maybe_action.? or_continue
		if action.hunk_index < 0 || action.hunk_index >= len(diff.hunks) do continue
		hunk := &diff.hunks[action.hunk_index]
		action_line_index := unified_line_start_of_content(hunk, action.start_content_index)
		push(&rows, &action, .Marker_Start, action.start_content_index, action.marker_lines.start, action_line_index)

		current := content_at(hunk, action.current_content_index) or_continue
		current_start := unified_line_start_of_content(hunk, action.current_content_index.?)
		if base_index, has_base := action.base_content_index.?; has_base {
			incoming := content_at(hunk, action.incoming_content_index) or_continue
			base_line := action.marker_lines.base.? or_continue
			base_content := content_at(hunk, base_index) or_continue
			if current.type != .Change || base_content.type != .Context || incoming.type != .Change do continue
			push(&rows, &action, .Marker_Base, base_index, base_line, current_start + current.deletions)
			incoming_start := unified_line_start_of_content(hunk, action.incoming_content_index.?)
			push(&rows, &action, .Marker_Separator, base_index, action.marker_lines.separator, incoming_start)
		} else {
			if current.type != .Change do continue
			separator_line := current_start + current.deletions if current.deletions > 0 else action_line_index
			push(&rows, &action, .Marker_Separator, action.current_content_index.?, action.marker_lines.separator, separator_line)
		}
		end_index := action.end_marker_content_index
		push(&rows, &action, .Marker_End, end_index, action.marker_lines.end, line_end(hunk, end_index))
	}
	return rows[:]
}

are_merge_conflict_actions_equal :: proc(a, b: Merge_Conflict_Diff_Action) -> bool {
	return a.data == b.data && a.conflict_index == b.conflict_index && a.conflict == b.conflict
}

// ---------------------------------------------------------------------------------------------------------------------
// Line types of a plain file view

// What each line is to the conflicts of a file, and the complete conflicts. The caller owns both lists.
get_merge_conflict_parse_result :: proc(
	lines: []string16,
	allocator := context.allocator,
) -> (
	line_types: []Merge_Conflict_Line_Type,
	regions: []Merge_Conflict_Region,
) {
	line_types = make([]Merge_Conflict_Line_Type, len(lines), allocator)
	found := make([dynamic]Merge_Conflict_Region, allocator)
	stack: [dynamic]Frame
	defer delete(stack)
	for line, index in lines {
		marker := marker_type(line)
		if marker == .Start {
			append(&stack, Frame{start_line_index = index})
			line_types[index] = .Marker_Start
			continue
		}
		if len(stack) == 0 do continue
		frame := &stack[len(stack) - 1]
		switch marker {
		case .Base:
			frame.stage = .Base
			frame.base_marker_line_index = index
			line_types[index] = .Marker_Base
		case .Separator:
			frame.stage = .Incoming
			frame.separator_line_index = index
			line_types[index] = .Marker_Separator
		case .End:
			completed := pop(&stack)
			line_types[index] = .Marker_End
			if completed.separator_line_index != nil do append(&found, merge_conflict_region(completed, len(found), index))
		case .Start, .None:
			switch frame.stage {
			case .Current: line_types[index] = .Current
			case .Base: line_types[index] = .Base
			case .Incoming: line_types[index] = .Incoming
			}
		}
	}
	return line_types, found[:]
}

// The line above the conflict, where its buttons go.
get_merge_conflict_action_line_number :: proc(conflict: Merge_Conflict_Region) -> int {
	return max(1, conflict.start_line_number - 1)
}

// "" for .None
merge_conflict_line_type_name :: proc(type: Merge_Conflict_Line_Type) -> string {
	switch type {
	case .None: return ""
	case .Marker_Start: return "marker-start"
	case .Marker_Base: return "marker-base"
	case .Marker_Separator: return "marker-separator"
	case .Marker_End: return "marker-end"
	case .Current: return "current"
	case .Base: return "base"
	case .Incoming: return "incoming"
	}
	return ""
}

merge_conflict_marker_row_type_name :: proc(type: Merge_Conflict_Marker_Row_Type) -> string {
	switch type {
	case .Marker_Start: return "marker-start"
	case .Marker_Base: return "marker-base"
	case .Marker_Separator: return "marker-separator"
	case .Marker_End: return "marker-end"
	}
	return ""
}
