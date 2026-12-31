// Ported from pierre/packages/diffs/src/managers/InteractionManager.ts and
// src/utils/{isGutterUtilityPath,createGutterUtilityElement,areSelectionsEqual,areSelectionPointsEqual}.ts (Apache-2.0)
// Hover, clicks, line selection and the gutter utility of one file or diff. Hosts receive events through callbacks, which
// must not destroy the component that calls them: post that to the main queue instead.
package diffs

import "core:strconv"
import "core:strings"
import "hc:base"
import "hc:dom"

Interaction_Mode :: enum u8 {
	File,
	Diff,
}

Line_Hover_Highlight :: enum u8 {
	Disabled,
	Both,
	Number,
	Line,
}

// What a host can listen to. `data` goes to every callback. `event` is borrowed.
Interaction_Options :: struct {
	line_hover_highlight:                     Line_Hover_Highlight,
	enable_token_interactions_on_whitespace:  bool,
	enable_gutter_utility:                    bool,
	enable_line_selection:                    bool,
	controlled_selection:                     bool, // the host applies selections itself, with set_selected_lines

	data:                                     rawptr,
	on_gutter_utility_click:                  proc(data: rawptr, range: Selected_Line_Range),
	on_line_click:                            proc(data: rawptr, props: Line_Event_Base_Props, event: ^dom.Event),
	on_line_number_click:                     proc(data: rawptr, props: Line_Event_Base_Props, event: ^dom.Event),
	on_line_enter:                            proc(data: rawptr, props: Line_Event_Base_Props, event: ^dom.Event),
	on_line_leave:                            proc(data: rawptr, props: Line_Event_Base_Props, event: ^dom.Event),
	on_token_click:                           proc(data: rawptr, props: Token_Event_Base, event: ^dom.Event),
	on_token_enter:                           proc(data: rawptr, props: Token_Event_Base, event: ^dom.Event),
	on_token_leave:                           proc(data: rawptr, props: Token_Event_Base, event: ^dom.Event),
	on_line_selected:                         proc(data: rawptr, range: Maybe(Selected_Line_Range)),
	on_line_selection_start:                  proc(data: rawptr, range: Maybe(Selected_Line_Range)),
	on_line_selection_change:                 proc(data: rawptr, range: Maybe(Selected_Line_Range)),
	on_line_selection_end:                    proc(data: rawptr, range: Maybe(Selected_Line_Range)),
}

// The lines one expand button expands. An unchanged line of a diff has a number on each side.
Line_Expansion_Target :: struct {
	addition_line_number: Maybe(int),
	deletion_line_number: Maybe(int),
}

Merge_Conflict_Action_Target :: struct {
	resolution:     Merge_Conflict_Resolution,
	conflict_index: int,
}

// What the component adds to the host's options. `component` goes to these callbacks.
Interaction_Manager_Options :: struct {
	using base:                     Interaction_Options,
	uses_custom_gutter_utility:     bool,
	component:                      rawptr,
	on_line_expand:                 proc(component: rawptr, target: Line_Expansion_Target),
	// `expansion_line_count` nil: the configured count, INFINITE_LINES: everything.
	on_hunk_expand:                 proc(component: rawptr, hunk_index: int, direction: Expansion_Directions, expansion_line_count: Maybe(int), side: Selection_Side),
	on_merge_conflict_action_click: proc(component: rawptr, target: Merge_Conflict_Action_Target),
	// Where a line sits. nil: line number - 1 in both views.
	get_line_index:                 proc(component: rawptr, line_number: int, side: Maybe(Selection_Side)) -> (index: Line_Index, ok: bool),
}

Selection_Write_Options :: struct {
	silent:           bool, // do not call on_line_selected
	// Limits the highlight to one side's column of a split diff.
	active_line_side: Maybe(Selection_Side),
	line_number_only: bool, // highlight only the gutter number, not the line
}

Hovered_Line_Result :: struct {
	line_number: int,
	side:        Annotation_Side, // .Diff
}

@(private = "file")
Pointer_Target_Kind :: enum u8 {
	None,
	Line,
	Token,
	Expand_Line,
	Line_Info,
	Merge_Conflict_Action,
}

@(private = "file")
Pointer_Target :: struct {
	kind:             Pointer_Target_Kind,
	using line:       Line_Event_Base_Props, // .Line, .Token, .Expand_Line
	split_line_index: int, // -1 = none
	token:            Token_Event_Base, // .Token
	expansion:        Line_Expansion_Target, // .Expand_Line
	hunk_index:       int, // .Line_Info
	direction:        Expansion_Directions,
	all:              bool,
	side:             Selection_Side,
	merge_conflict:   Merge_Conflict_Action_Target, // .Merge_Conflict_Action
}

@(private = "file")
Session_Mode :: enum u8 {
	Idle,
	Selecting,
	Pending_Single_Line_Unselect,
	Gutter_Selecting,
}

@(private = "file")
Line_Render_State :: struct {
	range:            Maybe(Selected_Line_Range),
	highlight_side:   Maybe(Selection_Side),
	line_number_only: bool,
}

// The struct must not move between setup and clean_up. Initialize it with interaction_manager_init.
Interaction_Manager :: struct {
	mode:                       Interaction_Mode,
	options:                    Interaction_Manager_Options,
	pre:                        ^dom.Element, // borrowed

	hovered_line:               Line_Event_Base_Props, // its elements are retained; line_element nil = none
	hovered_token:              Token_Event_Base, // token_element retained, text owned; nil = none

	gutter_utility_line:        Maybe(Hovered_Line_Result),
	gutter_utility_container:   ^dom.Element, // retained, moves between rows
	gutter_utility_is_custom:   bool,

	interactive_lines_attr:     bool,
	interactive_numbers_attr:   bool,
	listeners:                  [4]base.Disposable, // on `pre`
	has_listeners:              bool,
	document_listeners:         [3]base.Disposable, // while a selection is dragged
	has_document_listeners:     bool,

	selected_range:             Maybe(Selected_Line_Range),
	selected_highlight_side:    Maybe(Selection_Side),
	selected_line_number_only:  bool,
	// The line of the editor's cursor, kept apart so that it and the selected lines do not overwrite each other.
	editor_active_line:         Maybe(int),
	editor_active_line_side:    Maybe(Selection_Side),
	editor_line_number_only:    bool,
	has_proposed_range:         bool, // controlled selection, while dragging
	proposed_range:             Maybe(Selected_Line_Range),
	rendered_selected_lines:    Maybe(Line_Render_State),
	rendered_editor_line:       Maybe(Line_Render_State),
	// The elements that carry each mark, retained.
	marked_selected:            [dynamic]^dom.Element,
	marked_editor_active:       [dynamic]^dom.Element,

	selection_anchor:           Maybe(Selection_Point),
	session:                    Session_Mode,
	session_pointer_id:         int,
	session_anchor:             Selection_Point, // .Gutter_Selecting
	session_current:            Selection_Point, // .Gutter_Selecting; the pending point of .Pending_Single_Line_Unselect
}

interaction_manager_init :: proc(m: ^Interaction_Manager, mode: Interaction_Mode, allocator := context.allocator) {
	m^ = {mode = mode}
	m.marked_selected.allocator = allocator
	m.marked_editor_active.allocator = allocator
}

interaction_manager_destroy :: proc(m: ^Interaction_Manager) {
	interaction_manager_clean_up(m)
	delete(m.marked_selected)
	delete(m.marked_editor_active)
	m^ = {}
}

// New options take effect on the pre that is already set up.
interaction_manager_set_options :: proc(m: ^Interaction_Manager, options: Interaction_Manager_Options) {
	if m.options == options do return
	assert(options.on_gutter_utility_click == nil || !options.uses_custom_gutter_utility, "use either on_gutter_utility_click or render_gutter_utility")
	m.options = options
	if m.pre != nil do interaction_manager_setup(m, m.pre)
}

interaction_manager_clean_up :: proc(m: ^Interaction_Manager) {
	detach_pointer_listeners(m)
	if m.pre != nil {
		dom.remove_attribute(m.pre, "data-interactive-lines")
		dom.remove_attribute(m.pre, "data-interactive-line-numbers")
	}
	m.pre = nil
	remove_gutter_utility(m)
	clear_hovered_line(m)
	clear_hovered_token(m)
	detach_document_listeners(m)
	m.session = .Idle
	dequeue_render(m, run_render_selection)
	m.interactive_lines_attr, m.interactive_numbers_attr = false, false
	forget_marks(&m.marked_selected)
	forget_marks(&m.marked_editor_active)
	interaction_manager_set_selection_dirty(m)
}

// Rows keep the selection marks written on them; the component calls interaction_manager_set_selection_dirty when a render
// wrote rows that have none.
interaction_manager_setup :: proc(m: ^Interaction_Manager, pre: ^dom.Element) {
	if m.pre != pre {
		interaction_manager_clean_up(m)
		m.pre = pre
	}
	if m.options.enable_gutter_utility {
		ensure_gutter_utility(m)
	} else if m.gutter_utility_container != nil {
		remove_gutter_utility(m)
		if m.session == .Gutter_Selecting {
			m.session = .Idle
			detach_document_listeners(m)
		}
	}
	sync_pointer_listeners(m)
	update_interactive_attributes(m)
	render_selection(m)
	place_utility(m)
}

interaction_manager_set_selection_dirty :: proc(m: ^Interaction_Manager) {
	m.rendered_selected_lines = nil
	m.rendered_editor_line = nil
}

interaction_manager_is_selection_dirty :: proc(m: ^Interaction_Manager) -> bool {
	return m.rendered_selected_lines == nil || m.rendered_editor_line == nil
}

interaction_manager_set_selection :: proc(m: ^Interaction_Manager, range: Maybe(Selected_Line_Range), options := Selection_Write_Options{}) {
	range_changed := !are_selections_equal(range, m.selected_range)
	style_changed := options.active_line_side != m.selected_highlight_side || options.line_number_only != m.selected_line_number_only
	if !interaction_manager_is_selection_dirty(m) && !range_changed && !style_changed do return
	m.has_proposed_range = false
	m.selected_range = range
	m.selected_highlight_side = options.active_line_side
	m.selected_line_number_only = options.line_number_only
	render_selection(m)
	place_utility(m)
	if range_changed && !options.silent do notify_committed(m, range)
}

// Shows the editor's cursor line without touching the selected lines, callbacks or the gutter utility. nil removes it.
interaction_manager_set_editor_active_line :: proc(m: ^Interaction_Manager, line_number: Maybe(int), line_number_only := false, side: Maybe(Selection_Side) = nil) {
	if !interaction_manager_is_selection_dirty(m) && line_number == m.editor_active_line && side == m.editor_active_line_side &&
	   line_number_only == m.editor_line_number_only {
		return
	}
	m.editor_active_line = line_number
	m.editor_active_line_side = side
	m.editor_line_number_only = line_number_only
	render_selection(m)
}

interaction_manager_get_selection :: proc(m: ^Interaction_Manager) -> Maybe(Selected_Line_Range) {return m.selected_range}

// The line that shows the gutter utility, else the hovered one.
interaction_manager_get_hovered_line :: proc(m: ^Interaction_Manager) -> (line: Hovered_Line_Result, ok: bool) {
	if utility, shown := m.gutter_utility_line.?; shown do return utility, true
	if m.hovered_line.line_element == nil do return
	return {m.hovered_line.line_number, m.hovered_line.annotation_side}, true
}

are_selections_equal :: proc(a, b: Maybe(Selected_Line_Range)) -> bool {return a == b}

// The built-in utility button, or custom content in the gutter utility slot.
is_gutter_utility_path :: proc(path: []^dom.Node) -> bool {
	for n in path do if n.kind == .Element {
		if dom.has_attribute(n, "data-utility-button") || dom.has_attribute(n, "data-gutter-utility-slot") do return true
		if slot, _ := dom.get_attribute(n, "slot"); slot == "gutter-utility-slot" do return true
		if name, _ := dom.get_attribute(n, "name"); name == "gutter-utility-slot" do return true
	}
	return false
}

// ---- pointer events ----

@(private = "file")
handle_click :: proc(data: rawptr, event: ^dom.Event) {
	m := (^Interaction_Manager)(data)
	o := m.options
	if o.on_line_expand == nil && o.on_hunk_expand == nil && o.on_line_click == nil && o.on_line_number_click == nil &&
	   o.on_merge_conflict_action_click == nil && o.on_token_click == nil {
		return
	}
	if o.on_gutter_utility_click != nil && is_gutter_utility_path(event.path) do return
	target := resolve_target(m, event.path)
	switch target.kind {
	case .None:
	case .Merge_Conflict_Action:
		if o.on_merge_conflict_action_click != nil do o.on_merge_conflict_action_click(o.component, target.merge_conflict)
	case .Expand_Line:
		if o.on_line_expand != nil do o.on_line_expand(o.component, target.expansion)
	case .Line_Info:
		if o.on_hunk_expand == nil do return
		if target.all || event.shift_key do o.on_hunk_expand(o.component, target.hunk_index, .Both, INFINITE_LINES, target.side)
		else do o.on_hunk_expand(o.component, target.hunk_index, target.direction, nil, target.side)
	case .Line, .Token:
		if target.kind == .Token && o.on_token_click != nil do o.on_token_click(o.data, target.token, event)
		if o.on_line_number_click != nil && target.number_column do o.on_line_number_click(o.data, target.line, event)
		else if o.on_line_click != nil do o.on_line_click(o.data, target.line, event)
	}
}

@(private = "file")
handle_move :: proc(data: rawptr, event: ^dom.Event) {
	m := (^Interaction_Manager)(data)
	o := m.options
	if o.line_hover_highlight == .Disabled && !o.enable_gutter_utility && o.on_line_enter == nil && o.on_line_leave == nil &&
	   o.on_token_enter == nil && o.on_token_leave == nil {
		return
	}
	// A button held outside of a selection gesture selects text. That is not hover, so hover ends until it is released. A
	// press on the gutter utility leaves it in place so that its click can still land.
	if event.buttons != 0 && m.session == .Idle {
		if !is_gutter_utility_path(event.path) do end_hover(m, event)
		return
	}
	target := resolve_target(m, event.path)
	hoverable := target.kind == .Line || target.kind == .Token || target.kind == .Expand_Line
	same_line := hoverable && m.hovered_line.line_element == target.line_element
	same_token := target.kind == .Token && m.hovered_token.token_element == target.token.token_element
	if !same_token {
		if m.hovered_token.token_element != nil {
			if o.on_token_leave != nil do o.on_token_leave(o.data, m.hovered_token, event)
			clear_hovered_token(m)
		}
		if target.kind == .Token {
			m.hovered_token = target.token
			m.hovered_token.token_text = clone_text16(target.token.token_text, m.marked_selected.allocator)
			dom.node_retain(m.hovered_token.token_element)
			if o.on_token_enter != nil do o.on_token_enter(o.data, m.hovered_token, event)
		}
	}
	if same_line do return
	if m.hovered_line.line_element != nil {
		if o.on_line_leave != nil do o.on_line_leave(o.data, m.hovered_line, event)
		clear_hovered_line(m)
	}
	if hoverable {
		set_hovered_line(m, target.line)
		place_utility(m)
		if o.on_line_enter != nil do o.on_line_enter(o.data, m.hovered_line, event)
	} else do place_utility(m)
}

@(private = "file")
handle_leave :: proc(data: rawptr, event: ^dom.Event) {end_hover((^Interaction_Manager)(data), event)}

@(private = "file")
end_hover :: proc(m: ^Interaction_Manager, event: ^dom.Event) {
	if m.hovered_line.line_element == nil && m.hovered_token.token_element == nil do return
	o := m.options
	if m.hovered_token.token_element != nil {
		if o.on_token_leave != nil do o.on_token_leave(o.data, m.hovered_token, event)
		clear_hovered_token(m)
	}
	if m.hovered_line.line_element != nil {
		if o.on_line_leave != nil do o.on_line_leave(o.data, m.hovered_line, event)
		clear_hovered_line(m)
	}
	place_utility(m)
}

@(private = "file")
detach_pointer_listeners :: proc(m: ^Interaction_Manager) {
	for &l in m.listeners do base.dispose(&l)
	m.has_listeners = false
}

@(private = "file")
sync_pointer_listeners :: proc(m: ^Interaction_Manager) {
	o := &m.options
	gutter_selection := o.on_gutter_utility_click != nil
	needed := o.line_hover_highlight != .Disabled || o.on_line_click != nil || o.on_line_number_click != nil || o.on_line_enter != nil ||
		o.on_line_leave != nil || o.on_token_click != nil || o.on_token_enter != nil || o.on_token_leave != nil || o.on_line_expand != nil ||
		o.on_hunk_expand != nil || o.on_merge_conflict_action_click != nil || o.enable_gutter_utility || o.enable_line_selection || gutter_selection
	if needed && !m.has_listeners {
		m.listeners = {
			dom.add_listener(m.pre, .Click, m, handle_click),
			dom.add_listener(m.pre, .Pointer_Down, m, handle_down),
			dom.add_listener(m.pre, .Pointer_Move, m, handle_move),
			dom.add_listener(m.pre, .Pointer_Leave, m, handle_leave),
		}
		m.has_listeners = true
	} else if !needed && m.has_listeners do detach_pointer_listeners(m)

	line_session := m.session == .Selecting || m.session == .Pending_Single_Line_Unselect
	if (!o.enable_line_selection && line_session) || (!gutter_selection && m.session == .Gutter_Selecting) {
		m.session = .Idle
		detach_document_listeners(m)
		m.selection_anchor = nil
	}
}

@(private = "file")
update_interactive_attributes :: proc(m: ^Interaction_Manager) {
	set :: proc(pre: ^dom.Element, name: string, wanted: bool, current: ^bool) {
		if wanted == current^ do return
		if wanted do dom.set_attribute(pre, name, "")
		else do dom.remove_attribute(pre, name)
		current^ = wanted
	}
	set(m.pre, "data-interactive-lines", m.options.on_line_click != nil, &m.interactive_lines_attr)
	set(m.pre, "data-interactive-line-numbers", m.options.on_line_number_click != nil || m.options.enable_line_selection, &m.interactive_numbers_attr)
}

// ---- selecting ----

@(private = "file")
handle_down :: proc(data: rawptr, event: ^dom.Event) {
	m := (^Interaction_Manager)(data)
	if event.button != 0 || m.pre == nil || m.session != .Idle do return
	if m.options.on_gutter_utility_click != nil && is_gutter_utility_path(event.path) do start_gutter_selection(m, event)
	else do start_line_selection(m, event)
}

@(private = "file")
begin_session :: proc(m: ^Interaction_Manager, mode: Session_Mode, event: ^dom.Event) {
	m.session = mode
	m.session_pointer_id = event.pointer_id
	if m.has_document_listeners do return
	root := m.pre.doc.root
	m.document_listeners = {
		dom.add_listener(root, .Pointer_Move, m, handle_document_move),
		dom.add_listener(root, .Pointer_Up, m, handle_document_up),
		dom.add_listener(root, .Pointer_Cancel, m, handle_document_cancel),
	}
	m.has_document_listeners = true
}

@(private = "file")
start_line_selection :: proc(m: ^Interaction_Manager, event: ^dom.Event) {
	if !m.options.enable_line_selection do return
	target, found := line_target_from_path(m, event.path, true)
	if !found || !target.number_column || target.split_line_index < 0 do return
	// Not default-prevented on purpose: that would also stop the focus change of a focusable host. The gutter is not
	// selectable, so no text selection starts there.
	line_number, side := target.line_number, target_side(m, target)
	if selected, has_selection := m.selected_range.?; event.shift_key && has_selection {
		start, end := selection_rows(m, selected)
		if start < 0 || end < 0 do return
		use_start := start <= end ? target.split_line_index >= start : target.split_line_index <= end
		if use_start do m.selection_anchor = Selection_Point{selected.start, selected.side}
		else do m.selection_anchor = Selection_Point{selected.end, selected.end_side != nil ? selected.end_side : selected.side}
		update_selection(m, line_number, side, false)
		notify_start(m)
		begin_session(m, .Selecting, event)
		return
	}
	if selected, ok := m.selected_range.?; ok && selected.start == line_number && selected.end == line_number {
		m.selection_anchor = Selection_Point{line_number, side}
		m.session_current = {line_number, side}
		begin_session(m, .Pending_Single_Line_Unselect, event)
		return
	}
	if m.options.controlled_selection do m.has_proposed_range, m.proposed_range = true, nil
	else do m.selected_range = nil
	place_utility(m)
	m.selection_anchor = Selection_Point{line_number, side}
	update_selection(m, line_number, side, false)
	notify_start(m)
	begin_session(m, .Selecting, event)
}

@(private = "file")
start_gutter_selection :: proc(m: ^Interaction_Manager, event: ^dom.Event) {
	// The utility stands for the whole selection when there is one: the drag starts at its visual top and extends from its
	// visual bottom, whichever way the range was created.
	anchor, point, ok := current_selection_ends(m)
	if !ok {
		target := line_target_from_path(m, event.path, false) or_else {}
		if target.kind != .Line do return
		point = {target.line_number, target_side(m, target)}
		anchor = point
	}
	dom.prevent_default(event)
	dom.stop_propagation(event)
	m.session_anchor, m.session_current = anchor, point
	begin_session(m, .Gutter_Selecting, event)
	m.selection_anchor = anchor
	update_selection(m, point.line_number, point.side, false)
	notify_start(m)
}

@(private = "file")
handle_document_move :: proc(data: rawptr, event: ^dom.Event) {
	m := (^Interaction_Manager)(data)
	if m.session == .Idle || event.pointer_id != m.session_pointer_id do return
	dom.prevent_default(event)
	target, found := line_target_at_pointer(m, event)
	if !found do return
	point := Selection_Point{target.line_number, target_side(m, target)}
	switch m.session {
	case .Idle:
	case .Gutter_Selecting:
		m.session_current = point
		update_selection(m, point.line_number, point.side)
	case .Selecting:
		if target.split_line_index >= 0 && m.selection_anchor != nil do update_selection(m, point.line_number, point.side)
	case .Pending_Single_Line_Unselect:
		if target.split_line_index < 0 || m.selection_anchor == nil || m.session_current == point do return
		update_selection(m, point.line_number, point.side, false)
		notify_start(m)
		notify_change(m)
		m.session = .Selecting
	}
}

@(private = "file")
handle_document_up :: proc(data: rawptr, event: ^dom.Event) {
	m := (^Interaction_Manager)(data)
	if m.session == .Idle || event.pointer_id != m.session_pointer_id do return
	dom.prevent_default(event)
	switch m.session {
	case .Idle:
	case .Gutter_Selecting:
		if target, found := line_target_at_pointer(m, event); found {
			m.session_current = {target.line_number, target_side(m, target)}
			update_selection(m, m.session_current.line_number, m.session_current.side)
		}
		// Taken before the callbacks, which may replace the selection.
		completed := selection_between(m.session_anchor, m.session_current)
		if m.options.on_gutter_utility_click != nil do m.options.on_gutter_utility_click(m.options.data, completed)
		m.selection_anchor = nil
		if m.options.on_line_selection_end != nil do m.options.on_line_selection_end(m.options.data, completed)
		notify_committed(m, completed)
		m.has_proposed_range = false
		m.session = .Idle
		detach_document_listeners(m)
	case .Pending_Single_Line_Unselect, .Selecting:
		if m.session == .Pending_Single_Line_Unselect do update_selection(m, nil, nil, false)
		m.selection_anchor = nil
		m.session = .Idle
		detach_document_listeners(m)
		if m.options.on_line_selection_end != nil do m.options.on_line_selection_end(m.options.data, current_selection(m))
		notify_committed(m, current_selection(m))
		m.has_proposed_range = false
	}
}

@(private = "file")
handle_document_cancel :: proc(data: rawptr, event: ^dom.Event) {
	m := (^Interaction_Manager)(data)
	if m.session == .Idle || event.pointer_id != m.session_pointer_id do return
	m.selection_anchor = nil
	m.has_proposed_range = false
	m.session = .Idle
	detach_document_listeners(m)
}

@(private = "file")
detach_document_listeners :: proc(m: ^Interaction_Manager) {
	for &l in m.document_listeners do base.dispose(&l)
	m.has_document_listeners = false
}

@(private = "file")
current_selection :: proc(m: ^Interaction_Manager) -> Maybe(Selected_Line_Range) {
	return m.has_proposed_range ? m.proposed_range : m.selected_range
}

@(private = "file")
selection_between :: proc(a, b: Selection_Point) -> Selected_Line_Range {
	return {start = a.line_number, end = b.line_number, side = a.side, end_side = a.side != b.side ? b.side : nil}
}

@(private = "file")
update_selection :: proc(m: ^Interaction_Manager, line: Maybe(int), side: Maybe(Selection_Side), emit_change := true) {
	next: Maybe(Selected_Line_Range)
	if current, has_line := line.?; has_line {
		anchor := m.selection_anchor.? or_else {current, side}
		if anchor.side == nil do anchor.side = side
		next = selection_between(anchor, {current, side})
	}
	if are_selections_equal(current_selection(m), next) do return
	m.selected_highlight_side = nil
	m.selected_line_number_only = false
	if m.options.controlled_selection {
		m.has_proposed_range, m.proposed_range = true, next
	} else {
		m.selected_range = next
		if m.pre != nil do queue_render(m.pre.doc, m, run_render_selection)
	}
	place_utility(m)
	if emit_change do notify_change(m)
}

@(private = "file")
notify_committed :: proc(m: ^Interaction_Manager, range: Maybe(Selected_Line_Range)) {
	if m.options.on_line_selected != nil do m.options.on_line_selected(m.options.data, range)
}

@(private = "file")
notify_start :: proc(m: ^Interaction_Manager) {
	if m.options.on_line_selection_start != nil do m.options.on_line_selection_start(m.options.data, current_selection(m))
}

@(private = "file")
notify_change :: proc(m: ^Interaction_Manager) {
	if m.options.on_line_selection_change != nil do m.options.on_line_selection_change(m.options.data, current_selection(m))
}

// ---- hover ----

@(private = "file")
clear_hovered_line :: proc(m: ^Interaction_Manager) {
	line, number := m.hovered_line.line_element, m.hovered_line.number_element
	if line == nil do return
	dom.remove_attribute(line, "data-hovered")
	dom.remove_attribute(number, "data-hovered")
	dom.node_release(line)
	dom.node_release(number)
	m.hovered_line = {}
}

@(private = "file")
set_hovered_line :: proc(m: ^Interaction_Manager, line: Line_Event_Base_Props) {
	clear_hovered_line(m)
	m.hovered_line = line
	dom.node_retain(line.line_element)
	dom.node_retain(line.number_element)
	highlight := m.options.line_hover_highlight
	if highlight == .Both || highlight == .Line do dom.set_attribute(line.line_element, "data-hovered", "")
	if highlight == .Both || highlight == .Number do dom.set_attribute(line.number_element, "data-hovered", "")
}

@(private = "file")
clear_hovered_token :: proc(m: ^Interaction_Manager) {
	if m.hovered_token.token_element == nil do return
	dom.node_release(m.hovered_token.token_element)
	delete(transmute([]u16)m.hovered_token.token_text, m.marked_selected.allocator)
	m.hovered_token = {}
}

// ---- gutter utility ----

@(private = "file")
ensure_gutter_utility :: proc(m: ^Interaction_Manager) {
	custom := m.options.uses_custom_gutter_utility
	if m.gutter_utility_container == nil {
		m.gutter_utility_container = create_div(m.pre.doc, "data-gutter-utility-slot")
		dom.node_retain(m.gutter_utility_container)
	} else if m.gutter_utility_is_custom == custom do return
	m.gutter_utility_is_custom = custom
	b := dom.build_begin(m.pre.doc)
	if custom {
		dom.build_open(&b, "slot")
		dom.build_attr(&b, "name", "gutter-utility-slot")
	} else {
		dom.build_open(&b, "button")
		dom.build_attr(&b, "data-utility-button", "")
		dom.build_attr(&b, "type", "button")
		build_icon(&b, "diffs-icon-plus", open = true)
		dom.build_attr(&b, "data-icon", "")
		dom.build_close(&b)
	}
	dom.build_close(&b)
	dom.build_replace_children(&b, m.gutter_utility_container)
}

@(private = "file")
remove_gutter_utility :: proc(m: ^Interaction_Manager) {
	if m.gutter_utility_container != nil {
		dom.remove(m.gutter_utility_container)
		dom.node_release(m.gutter_utility_container)
	}
	m.gutter_utility_container = nil
	m.gutter_utility_line = nil
}

// The utility follows the selection first, which is more stable than hover.
@(private = "file")
place_utility :: proc(m: ^Interaction_Manager) {
	if _, bottom, ok := current_selection_ends(m); ok {
		if target, found := target_for_point(m, bottom); found do show_utility(m, target.line)
		else do hide_utility(m)
	} else if m.hovered_line.line_element != nil do show_utility(m, m.hovered_line)
	else do hide_utility(m)
}

@(private = "file")
show_utility :: proc(m: ^Interaction_Manager, line: Line_Event_Base_Props) {
	container := m.gutter_utility_container
	if container == nil do return
	m.gutter_utility_line = Hovered_Line_Result{line.line_number, line.annotation_side}
	dom.style_remove(container, .Visibility)
	if container.parent != line.number_element do dom.append_child(line.number_element, container)
}

@(private = "file")
hide_utility :: proc(m: ^Interaction_Manager) {
	if m.gutter_utility_container != nil do dom.style_set(m.gutter_utility_container, .Visibility, "hidden")
	m.gutter_utility_line = nil
}

// Ranges keep the drag direction, so row indexes decide which end is on top.
@(private = "file")
current_selection_ends :: proc(m: ^Interaction_Manager) -> (top, bottom: Selection_Point, ok: bool) {
	range := current_selection(m).? or_return
	start, end := selection_rows(m, range)
	if start < 0 || end < 0 do return
	top = {range.start, range.side}
	bottom = {range.end, range.end_side != nil ? range.end_side : range.side}
	if start > end do top, bottom = bottom, top
	return top, bottom, true
}

// The rows of both ends in the active view, -1 when a line has none.
@(private = "file")
selection_rows :: proc(m: ^Interaction_Manager, range: Selected_Line_Range) -> (start, end: int) {
	split := is_split(m)
	row :: proc(m: ^Interaction_Manager, line: int, side: Maybe(Selection_Side), split: bool) -> int {
		index, ok := line_index(m, line, side)
		return ok ? (split ? index.split : index.unified) : -1
	}
	return row(m, range.start, range.side, split), row(m, range.end, range.end_side != nil ? range.end_side : range.side, split)
}

@(private = "file")
line_index :: proc(m: ^Interaction_Manager, line_number: int, side: Maybe(Selection_Side)) -> (index: Line_Index, ok: bool) {
	if m.options.get_line_index != nil do return m.options.get_line_index(m.options.component, line_number, side)
	return {line_number - 1, line_number - 1}, true
}

// The gutter row on screen that shows a point.
@(private = "file")
target_for_point :: proc(m: ^Interaction_Manager, point: Selection_Point) -> (target: Pointer_Target, ok: bool) {
	if m.pre == nil do return
	index := line_index(m, point.line_number, point.side) or_return
	index_text := m.mode == .Diff ? strings.concatenate({int_text(index.unified), ",", int_text(index.split)}, context.temp_allocator) : int_text(index.unified)
	number_text := int_text(point.line_number)
	for code := dom.first_element(m.pre); code != nil; code = dom.next_element(code) {
		gutter := dom.first_element(code)
		if gutter == nil do continue
		for row := dom.first_element(gutter); row != nil; row = dom.next_element(row) {
			if number, _ := dom.get_attribute(row, "data-column-number"); number != number_text do continue
			if text, _ := dom.get_attribute(row, "data-line-index"); text != index_text do continue
			target = resolve_target(m, element_path(row))
			if target.kind != .Line do continue
			if side, has_side := point.side.?; has_side && m.mode == .Diff && target.annotation_side != side do continue
			return target, true
		}
	}
	return {}, false
}

// ---- hit testing ----

@(private = "file")
target_side :: proc(m: ^Interaction_Manager, target: Pointer_Target) -> Maybe(Selection_Side) {
	if m.mode == .Diff do return target.annotation_side
	return nil
}

// The row currently under the pointer. Rows outside of this component are ignored, so the last selected row stays.
@(private = "file")
line_target_at_pointer :: proc(m: ^Interaction_Manager, event: ^dom.Event) -> (target: Pointer_Target, ok: bool) {
	if m.pre == nil do return
	element := dom.element_from_point(m.pre.doc, event.client_x, event.client_y)
	if element == nil || !dom.contains_composed(m.pre, element) && !is_slotted_below(m.pre, element) do return
	return line_target_from_element(m, element, true)
}

@(private = "file")
is_slotted_below :: proc(pre, element: ^dom.Element) -> bool {
	slotted := dom.closest(element, `[slot^="annotation-"]`)
	if slotted == nil do return false
	slot := dom.assigned_slot(slotted)
	return slot != nil && dom.contains(pre, slot)
}

@(private = "file")
line_target_from_path :: proc(m: ^Interaction_Manager, path: []^dom.Node, exclude_utility: bool) -> (target: Pointer_Target, ok: bool) {
	if exclude_utility && is_gutter_utility_path(path) do return
	for n in path do if n.kind == .Element do return line_target_from_element(m, n, exclude_utility)
	return
}

@(private = "file")
line_target_from_element :: proc(m: ^Interaction_Manager, element: ^dom.Element, exclude_utility: bool) -> (target: Pointer_Target, ok: bool) {
	if exclude_utility && is_gutter_utility_path(element_path(element)) do return
	// Selection works on rows: tokens, annotations and line number text stand for their row.
	row := closest_selectable_row(element)
	if row == nil do row = row_from_annotation_slot(m, element)
	if row == nil do return
	target = resolve_target(m, element_path(row))
	return target, target.kind == .Line
}

@(private = "file")
element_path :: proc(element: ^dom.Node) -> []^dom.Node {
	path := make([dynamic]^dom.Node, 0, 16, context.temp_allocator)
	for n := element; n != nil; n = n.parent do append(&path, n)
	return path[:]
}

@(private = "file")
is_line_row :: proc(row: ^dom.Element) -> bool {
	return row != nil && (dom.has_attribute(row, "data-line") || dom.has_attribute(row, "data-column-number"))
}

@(private = "file")
closest_selectable_row :: proc(element: ^dom.Element) -> ^dom.Element {
	if row := dom.closest(element, "[data-line], [data-column-number]"); row != nil do return row
	annotation := dom.closest(element, `[data-line-annotation], [data-gutter-buffer="annotation"]`)
	if annotation == nil do return nil
	previous := dom.previous_element(annotation)
	return is_line_row(previous) ? previous : nil
}

// The code row above the annotation an element is slotted into.
@(private = "file")
row_from_annotation_slot :: proc(m: ^Interaction_Manager, element: ^dom.Element) -> ^dom.Element {
	slotted := dom.closest(element, `[slot^="annotation-"]`)
	slot := slotted != nil ? dom.assigned_slot(slotted) : nil
	if slot == nil && is_tag(element, "slot") do slot = element
	if slot != nil {
		if row := dom.closest(slot, "[data-line-annotation]"); row != nil {
			if previous := dom.previous_element(row); is_line_row(previous) do return previous
		}
	}
	name, found := "", false
	if slotted != nil do name, found = dom.get_attribute(slotted, "slot")
	else do name, found = dom.get_attribute(element, "name")
	if !found || !strings.has_prefix(name, "annotation-") do return nil
	name = name[len("annotation-"):]
	point: Selection_Point
	if strings.has_prefix(name, "additions-") do point.side, name = .Additions, name[len("additions-"):]
	else if strings.has_prefix(name, "deletions-") do point.side, name = .Deletions, name[len("deletions-"):]
	line, ok := strconv.parse_int(name, 10)
	if !ok || line <= 0 do return nil
	point.line_number = line
	target := target_for_point(m, point) or_else {}
	return target.line_element
}

// ---- marks on rows ----

@(private = "file")
run_render_selection :: proc(data: rawptr, time: f64) {render_selection((^Interaction_Manager)(data))}

@(private = "file")
forget_marks :: proc(marks: ^[dynamic]^dom.Element) {
	for el in marks do dom.node_release(el)
	clear(marks)
}

@(private = "file")
clear_marks :: proc(attribute: string, marks: ^[dynamic]^dom.Element) {
	for el in marks do dom.remove_attribute(el, attribute)
	forget_marks(marks)
}

@(private = "file")
mark :: proc(el: ^dom.Element, attribute, value: string, marks: ^[dynamic]^dom.Element) {
	dom.set_attribute(el, attribute, value)
	dom.node_retain(el)
	append(marks, el)
}

@(private = "file")
render_selection :: proc(m: ^Interaction_Manager) {
	dequeue_render(m, run_render_selection)
	if m.pre == nil do return
	selected := Line_Render_State{m.selected_range, m.selected_highlight_side, m.selected_line_number_only}
	editor := Line_Render_State{nil, m.editor_active_line_side, m.editor_line_number_only}
	if line, ok := m.editor_active_line.?; ok do editor.range = Selected_Line_Range{start = line, end = line, side = m.editor_active_line_side}
	selected_changed := m.rendered_selected_lines != selected
	editor_changed := m.rendered_editor_line != editor
	if !selected_changed && !editor_changed do return
	// A changed state stays dirty until its rows are marked, so that the same write tries again after a failure.
	if selected_changed do m.rendered_selected_lines = nil
	if editor_changed do m.rendered_editor_line = nil

	first, last, editor_row := -1, -1, -1
	if range, ok := selected.range.?; ok && selected_changed {
		start, end := selection_rows(m, range)
		// The lines do not exist (yet): keep what is shown.
		if start < 0 || end < 0 do return
		first, last = min(start, end), max(start, end)
	}
	if range, ok := editor.range.?; ok && editor_changed {
		editor_row, _ = selection_rows(m, range)
		if editor_row < 0 do return
	}
	if selected_changed do clear_marks("data-selected-line", &m.marked_selected)
	if editor_changed do clear_marks("data-editor-active-line", &m.marked_editor_active)

	split := is_split(m)
	single := first == last
	selected_complete, editor_complete := selected.range == nil, editor.range == nil
	for code := dom.first_element(m.pre); code != nil; code = dom.next_element(code) {
		side: Maybe(Selection_Side)
		if dom.has_attribute(code, "data-deletions") do side = .Deletions
		else if dom.has_attribute(code, "data-additions") do side = .Additions
		show_selected := first >= 0 && (selected.highlight_side == nil || side == nil || selected.highlight_side == side)
		show_editor := editor_row >= 0 && (editor.highlight_side == nil || side == nil || editor.highlight_side == side)
		if !show_selected && !show_editor do continue
		gutter := dom.first_element(code)
		content := gutter != nil ? dom.next_element(gutter) : nil
		if content == nil || content.child_count != gutter.child_count do continue
		if show_selected do selected_complete = true
		if show_editor do editor_complete = true
		final_row := max(show_selected ? last : -1, show_editor ? editor_row : -1)
		number_cell := dom.first_element(gutter)
		for cell := dom.first_element(content); cell != nil && number_cell != nil; cell, number_cell = dom.next_element(cell), dom.next_element(number_cell) {
			row := parse_line_index(cell, split)
			if row < 0 do continue
			if row > final_row do break
			if show_selected && row >= first && row <= last {
				value := single ? "single" : row == first ? "first" : row == last ? "last" : ""
				mark(number_cell, "data-selected-line", value, &m.marked_selected)
				if !selected.line_number_only {
					mark(cell, "data-selected-line", value, &m.marked_selected)
					next, next_number := dom.next_element(cell), dom.next_element(number_cell)
					// An annotation or the merge conflict buttons below a line belong to its selection.
					if next != nil && next_number != nil && (dom.has_attribute(next, "data-line-annotation") || dom.has_attribute(next, "data-merge-conflict-actions")) {
						if single {
							value = "last"
							dom.set_attribute(cell, "data-selected-line", "first")
						} else if row == first do value = ""
						else if row == last do dom.set_attribute(cell, "data-selected-line", "")
						mark(next, "data-selected-line", value, &m.marked_selected)
						mark(next_number, "data-selected-line", value, &m.marked_selected)
					}
				}
			}
			if show_editor && row == editor_row {
				mark(number_cell, "data-editor-active-line", "", &m.marked_editor_active)
				if !editor.line_number_only do mark(cell, "data-editor-active-line", "", &m.marked_editor_active)
			}
		}
	}
	if selected_changed && selected_complete do m.rendered_selected_lines = selected
	if editor_changed && editor_complete do m.rendered_editor_line = editor
}

// ---- what is under the pointer ----

@(private = "file")
is_split :: proc(m: ^Interaction_Manager) -> bool {
	if m.pre == nil do return false
	type, _ := dom.get_attribute(m.pre, "data-diff-type")
	return type == "split"
}

// The row index of the active view, -1 for a row without one.
@(private = "file")
parse_line_index :: proc(el: ^dom.Element, split: bool) -> int {
	text, found := dom.get_attribute(el, "data-line-index")
	if !found do return -1
	comma := strings.index_byte(text, ',')
	part := text
	if split {
		if comma < 0 do return -1
		part = text[comma + 1:]
	} else if comma >= 0 do part = text[:comma]
	value, ok := strconv.parse_int(part, 10)
	return ok ? value : -1
}

@(private = "file")
line_type_from_element :: proc(el: ^dom.Element) -> (type: Line_Types, ok: bool) {
	text := dom.get_attribute(el, "data-line-type") or_return
	for candidate in Line_Types do if line_type_name(candidate) == text do return candidate, true
	return
}

// `path` goes outward from the innermost node.
@(private = "file")
resolve_target :: proc(m: ^Interaction_Manager, path: []^dom.Node) -> (target: Pointer_Target) {
	code, line, number, token: ^dom.Element
	line_type: Line_Types
	has_line_type, number_column, has_expand, has_line_expansion, has_conflict: bool
	index_text: string
	has_index_text := false
	line_number := -1
	target.hunk_index = -1
	wants_tokens := m.options.on_token_click != nil || m.options.on_token_enter != nil || m.options.on_token_leave != nil

	for el in path {
		if el.kind != .Element do continue
		if !has_conflict {
			if resolution, found := dom.get_attribute(el, "data-merge-conflict-action"); found {
				index := int_attribute(el, "data-merge-conflict-conflict-index")
				for candidate in Merge_Conflict_Resolution do if index >= 0 && merge_conflict_resolution_name(candidate) == resolution {
					target.merge_conflict = {candidate, index}
					has_conflict = true
				}
			}
		}
		// Upstream marks tokens with data-char. Here a token is a span with only text in a line of code.
		if wants_tokens && token == nil && is_tag(el, "span") && el.first != nil && el.first == el.last && el.first.kind == .Text do token = el
		if number == nil {
			if text, found := dom.get_attribute(el, "data-column-number"); found {
				number = el
				line_number = strconv.parse_int(text, 10) or_else -1
				number_column = true
				line_type, has_line_type = line_type_from_element(el)
				index_text, has_index_text = dom.get_attribute(el, "data-line-index")
				continue
			}
		}
		if line == nil {
			if text, found := dom.get_attribute(el, "data-line"); found {
				line = el
				line_number = strconv.parse_int(text, 10) or_else -1
				line_type, has_line_type = line_type_from_element(el)
				index_text, has_index_text = dom.get_attribute(el, "data-line-index")
				continue
			}
		}
		if dom.has_attribute(el, "data-expand-line") {
			if addition := int_attribute(el, "data-addition-line-number"); addition >= 0 do target.expansion.addition_line_number = addition
			if deletion := int_attribute(el, "data-deletion-line-number"); deletion >= 0 do target.expansion.deletion_line_number = deletion
			has_line_expansion = true
			continue
		}
		if !has_expand && (dom.has_attribute(el, "data-expand-button") || dom.has_attribute(el, "data-unmodified-lines")) {
			target.direction = dom.has_attribute(el, "data-expand-up") ? .Up : dom.has_attribute(el, "data-expand-down") ? .Down : .Both
			target.all = dom.has_attribute(el, "data-expand-all-button")
			has_expand = true
			continue
		}
		if has_expand && dom.has_attribute(el, "data-expand-index") {
			target.hunk_index = int_attribute(el, "data-expand-index", target.hunk_index)
			continue
		}
		if dom.has_attribute(el, "data-code") {
			code = el
			break
		}
	}

	if has_conflict {
		target.kind = .Merge_Conflict_Action
		return
	}
	if has_expand && target.hunk_index >= 0 {
		target.kind = .Line_Info
		target.side = code != nil && dom.has_attribute(code, "data-additions") ? .Additions : .Deletions
		return
	}
	if code == nil || !has_line_type || line_number < 0 do return {}
	if line == nil && has_index_text do line = find_partner(code, index_text, false)
	if number == nil && has_index_text do number = find_partner(code, index_text, true)
	if line == nil || number == nil do return {}

	target.is_diff = m.mode == .Diff
	target.line_type = line_type
	target.line_element, target.number_element = line, number
	target.line_number, target.number_column = line_number, number_column
	target.split_line_index = parse_line_index(line, is_split(m))
	if m.mode == .Diff {
		#partial switch line_type {
		case .Change_Deletion: target.annotation_side = .Deletions
		case .Change_Addition: target.annotation_side = .Additions
		case: target.annotation_side = dom.has_attribute(code, "data-deletions") ? .Deletions : .Additions
		}
	}
	target.kind = .Line
	if has_line_expansion {
		target.kind = .Expand_Line
	} else if token != nil && !number_column && dom.contains(line, token) {
		text := string16(token.first.text)
		if m.options.enable_token_interactions_on_whitespace || !is_blank(text) {
			start := text_offset_in(line, token.first)
			target.kind = .Token
			target.token = {
				is_diff         = m.mode == .Diff,
				line_number     = line_number,
				line_char_start = start,
				line_char_end   = start + len(text),
				token_text      = text,
				token_element   = token,
				side            = target.annotation_side,
			}
		}
	}
	return
}

@(private = "file")
is_blank :: proc(text: string16) -> bool {
	for u in transmute([]u16)text do if u > 32 && u != 0xa0 do return false
	return true
}

// UTF-16 units of text in `line` before `node`.
@(private = "file")
text_offset_in :: proc(line, node: ^dom.Node) -> (offset: int) {
	for n := node; n != line; n = n.parent {
		for before := n.prev; before != nil; before = before.prev do offset += text_length(before)
	}
	return
}

@(private = "file")
text_length :: proc(n: ^dom.Node) -> (length: int) {
	if n.kind == .Text do return len(n.text)
	for child := n.first; child != nil; child = child.next do length += text_length(child)
	return
}

// The other half of a row in a column.
@(private = "file")
find_partner :: proc(code: ^dom.Element, index_text: string, in_gutter: bool) -> ^dom.Element {
	column := dom.first_element(code)
	if column != nil && !in_gutter do column = dom.next_element(column)
	if column == nil do return nil
	for row := dom.first_element(column); row != nil; row = dom.next_element(row) {
		if !dom.has_attribute(row, in_gutter ? "data-column-number" : "data-line") do continue
		if text, _ := dom.get_attribute(row, "data-line-index"); text == index_text do return row
	}
	return nil
}
