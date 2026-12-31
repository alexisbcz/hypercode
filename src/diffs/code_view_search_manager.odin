// Ported from pierre/packages/diffs/src/search/CodeViewSearchManager.ts (Apache-2.0)
// Find in a Code_View: the panel, the search over all items, the painted matches, and stepping from match to match. The view
// tells it when items, options or the scroll position change.
//
// The search always covers every item. Upstream's search of one edited file, and replacing, belong to the real editor.
package diffs

import "base:runtime"
import "hc:base"
import "hc:dom"

// The text a panel opened with, selected in a code line. That match is picked first.
@(private = "file")
Opening_Selection :: struct {
	item_id:         string,
	side:            Selection_Side,
	line_number:     int,
	start_character: int,
	end_character:   int,
}

@(private)
Line_Scroll_Position :: struct {
	top, height: f64, // from the top of the item
}

@(private = "file")
Pending_Navigation :: enum u8 {
	None,
	Jump, // the first match of a new query is not known yet: select it and scroll to it when it is
	Select, // the same, but something else scrolled after the query: select without scrolling
	Reveal, // the current match is selected but was never scrolled to: the next step does that
}

@(private)
Code_View_Search_Manager :: struct {
	view:                      ^Code_View,
	panel:                     ^Search_Panel_Widget, // frees itself
	highlighter:               ^Search_Highlighter,
	scan:                      ^Code_View_Search_Scan,
	retired_scan:              ^Code_View_Search_Scan, // the panel's matches can still be those of the scan before
	has_matches:               bool,
	current:                   Maybe(Code_View_Search_Match),
	current_position:          Maybe(Line_Scroll_Position), // of the painted current match; nil while it is not rendered
	original_viewport:         Maybe(Code_View_Scroll_Anchor), // where the view was before find moved it
	match_viewport:            Maybe(Code_View_Scroll_Anchor), // where find's own scroll left it
	pending_navigation:        Pending_Navigation,
	center_navigation:         bool, // a match needed scrolling, so center all others of this query too
	pending_horizontal_reveal: bool,
	matches_dirty:             bool,
	opening_selection:         Maybe(Opening_Selection),
	theme_css:                 string, // owned
	theme_dirty:               bool,
	blurred_control:           ^dom.Element, // retained
	blurred_was_disabled:      bool,
	click_listener:            base.Disposable,
	host_blur_listener:        base.Disposable,
	panel_listeners:           [2]base.Disposable, // on the element of a custom panel
}

@(private = "file")
Manager :: Code_View_Search_Manager

@(private)
code_view_search_manager_init :: proc(m: ^Manager, view: ^Code_View) {
	m.view = view
	m.theme_dirty = true
}

@(private)
code_view_search_manager_destroy :: proc(m: ^Manager) {
	code_view_search_manager_close_in_place(m)
	drop_scans(m)
	search_highlighter_destroy(m.highlighter)
	m.highlighter = nil
	code_view_search_manager_clear_theme(m)
}

@(private)
code_view_search_manager_open :: proc(m: ^Manager, options: Code_View_Open_Search_Options) {
	cv := m.view
	if cv.root == nil do return
	if m.panel != nil {
		panel := m.panel
		if query, ok := options.query.?; ok do search_panel_widget_set_query(panel, query)
		if m.panel != panel do return
		search_panel_widget_set_mode(panel, options.mode)
		if m.panel == panel do search_panel_widget_focus(panel)
		return
	}
	query, given := options.query.?
	m.opening_selection = nil
	if !given do query = get_opening_search(m)
	if m.highlighter == nil do m.highlighter = search_highlighter_create(cv.doc, runtime.heap_allocator())
	search_options := &cv.options.search_options
	panel := search_panel_widget_create(
		{
			// Before a header, so that the panel sticks to the top of the view and not below the header.
			container_element = cv.header.element != nil ? cv.header.element : cv.container,
			render_search_panel = search_options.render_search_panel,
			theme_css = m.theme_css,
			unsafe_css = cv.options.unsafe_css,
			default_query = query,
			defaults = search_options.defaults,
			mode = options.mode,
			data = m,
			search = search,
			scroll_to_match = proc(data: rawptr, match: Code_View_Search_Match, retain_focus: bool) {
				manager := (^Manager)(data)
				manager.opening_selection = nil
				forget_viewport(manager)
				manager.pending_navigation = .None
				scroll_to_match(manager, match)
			},
			match_needs_reveal = proc(data: rawptr) -> bool {
				manager := (^Manager)(data)
				current, ok := manager.current.?
				return ok && manager.pending_navigation == .Reveal && !is_match_in_view(manager, current)
			},
			on_query_change = handle_query_change,
			on_update = update_results,
			on_state_change = proc(data: rawptr, state: Search_Panel_State) {
				o := &(^Manager)(data).view.options
				if o.on_search_state_change != nil do o.on_search_state_change(o.data, state)
			},
			on_before_navigate = proc(data: rawptr) {
				code_view_search_manager_flush_matches((^Manager)(data))
				settle_cut_off_match((^Manager)(data))
			},
			on_close = proc(data: rawptr) {code_view_search_manager_close((^Manager)(data))},
			on_panel_element_change = handle_panel_element_change,
		},
		runtime.heap_allocator(),
	)
	m.panel = panel
	// The first search waits for a frame, so a scroll right after opening can still keep the view where it is.
	if search_panel_widget_has_query(panel) do m.pending_navigation = .Jump
	search_panel_widget_mount(panel, defer_initial_search = true)
	// The state callback can close the panel while it mounts.
	if m.panel != panel do return
	host := search_panel_widget_host_element(panel)
	m.click_listener = dom.add_listener(cv.root, .Click, m, handle_match_click)
	m.host_blur_listener = dom.add_listener(host, .Focusout, m, handle_panel_blur)
	// The panel lies over the code and lets clicks beside it through.
	dom.set_attribute(host, "data-search-panel-overlay", "")
	search_panel_widget_focus(panel)
}

// Closes find and goes back to where the view was, unless the user moved on from the match.
@(private)
code_view_search_manager_close :: proc(m: ^Manager) {
	restore_viewport(m)
	code_view_search_manager_close_in_place(m)
}

@(private)
code_view_search_manager_close_in_place :: proc(m: ^Manager) {
	panel, cv := m.panel, m.view
	had_focus := panel != nil && search_panel_widget_has_focus(panel)
	drop_blurred_control(m)
	dequeue_render(m, restore_panel_focus)
	base.dispose(&m.click_listener)
	base.dispose(&m.host_blur_listener)
	m.panel = nil
	reset_state(m)
	if panel == nil do return
	search_panel_widget_clean_up(panel)
	for &l in m.panel_listeners do base.dispose(&l)
	if m.panel != nil do return
	if had_focus && cv.root != nil do dom.focus(cv.root, prevent_scroll = true)
	if cv.options.on_search_state_change != nil do cv.options.on_search_state_change(cv.options.data, nil)
}

@(private)
code_view_search_manager_is_open :: proc(m: ^Manager) -> bool {return m.panel != nil}

@(private)
code_view_search_manager_navigate :: proc(m: ^Manager, direction: Search_Direction) {
	code_view_search_manager_flush_matches(m)
	if m.panel != nil do search_panel_widget_navigate(m.panel, direction)
}

// Captures the search keys at the root, before anything inside it sees them.
@(private)
code_view_search_manager_handle_key_down :: proc(data: rawptr, e: ^dom.Event) {
	m := (^Manager)(data)
	if e.default_prevented || e.is_composing do return
	if e.key == "Escape" && m.panel != nil {
		dom.prevent_default(e)
		dom.stop_propagation(e)
		code_view_search_manager_close(m)
		return
	}
	shortcut := resolve_search_shortcut(e)
	#partial switch shortcut {
	case .None: return
	case .Next, .Previous:
		if m.panel == nil do return
		dom.prevent_default(e)
		dom.stop_propagation(e)
		code_view_search_manager_navigate(m, shortcut == .Next ? .Next : .Previous)
		return
	}
	options := &m.view.options.search_options
	if options.disable_shortcuts do return
	dom.prevent_default(e)
	dom.stop_propagation(e)
	custom := options.render_search_panel.call != nil
	code_view_search_manager_open(m, {mode = custom && shortcut == .Find ? .Find : .Replace})
}

@(private)
code_view_search_manager_owns_event :: proc(m: ^Manager, e: ^dom.Event) -> bool {
	return m.panel != nil && search_panel_widget_owns_event(m.panel, e)
}

// A custom panel can put its controls outside the root that captures the keys.
@(private = "file")
handle_panel_element_change :: proc(data: rawptr, element, previous: ^dom.Element) {
	m := (^Manager)(data)
	for &l in m.panel_listeners do base.dispose(&l)
	if element == nil do return
	if !dom.has_attribute(element, "tabindex") do dom.set_attribute(element, "tabindex", "-1")
	m.panel_listeners = {
		dom.add_listener(element, .Key_Down, m, code_view_search_manager_handle_key_down, {capture = true}),
		dom.add_listener(element, .Focusout, m, handle_panel_blur),
	}
}

@(private = "file")
handle_query_change :: proc(data: rawptr) {
	m := (^Manager)(data)
	m.opening_selection = nil
	if m.panel != nil && !search_panel_widget_has_query(m.panel) do restore_viewport(m)
	code_view_search_manager_invalidate_scan(m)
	set_results(m, m.has_matches, nil)
	m.pending_navigation = .None
	m.center_navigation = false
}

// The user scrolled, so find stops moving the view.
@(private)
code_view_search_manager_user_scrolled :: proc(m: ^Manager) {
	m.pending_horizontal_reveal = false
	code_view_search_manager_keep_view(m)
}

// Something else scrolled: a first match still to come is selected without scrolling, and one find was scrolling to is left
// for the next step.
@(private)
code_view_search_manager_keep_view :: proc(m: ^Manager) {
	target, pending := m.view.pending_scroll_target.?
	if m.pending_navigation == .Jump do m.pending_navigation = .Select
	else if pending && target.search_match do m.pending_navigation = .Reveal
}

// Items were appended. A running scan gets to them; a finished one resumes.
@(private)
code_view_search_manager_add_items :: proc(m: ^Manager, count: int) {
	if m.scan == nil do return
	was_finished := code_view_search_scan_finished(m.scan)
	code_view_search_scan_add_items(m.scan, count)
	if was_finished && !code_view_search_scan_finished(m.scan) && m.panel != nil do search_panel_widget_update_matches(m.panel, true)
}

// Call it before the item leaves the list.
@(private)
code_view_search_manager_remove_item :: proc(m: ^Manager, id: string) {
	if position, ok := item_position(m, id); ok && m.scan != nil do code_view_search_scan_remove_item(m.scan, position)
}

// Ids are those the view keeps.
@(private)
code_view_search_manager_rename_item :: proc(m: ^Manager, old_id, new_id: string) {
	if s, ok := &m.opening_selection.?; ok && s.item_id == old_id do s.item_id = new_id
	if v, ok := &m.original_viewport.?; ok && v.id == old_id do v.id = new_id
	if v, ok := &m.match_viewport.?; ok && v.id == old_id do v.id = new_id
	code_view_search_manager_invalidate_scan(m)
	code_view_search_manager_mark_matches_dirty(m)
}

@(private)
code_view_search_manager_options_changed :: proc(m: ^Manager, previous, next: ^Code_View_Options) {
	if m.panel != nil && previous.unsafe_css != next.unsafe_css do search_panel_widget_set_unsafe_css(m.panel, next.unsafe_css)
	// Whether the searched text or its order is another.
	threshold :: proc(o: ^Code_View_Options) -> int {return int(o.collapsed_context_threshold.? or_else DEFAULT_COLLAPSED_CONTEXT_THRESHOLD)}
	if previous.tokenize_max_line_length != next.tokenize_max_line_length ||
	   previous.diff_style != next.diff_style ||
	   previous.expand_unchanged != next.expand_unchanged ||
	   threshold(previous) != threshold(next) {
		code_view_search_manager_invalidate_scan(m)
		code_view_search_manager_mark_matches_dirty(m)
	}
}

@(private)
code_view_search_manager_invalidate_theme :: proc(m: ^Manager) {m.theme_dirty = true}

@(private)
code_view_search_manager_clear_theme :: proc(m: ^Manager) {
	delete(m.theme_css, runtime.heap_allocator())
	m.theme_css = ""
	m.theme_dirty = true
}

// Keeps the colors of the last render, also while find is closed: opened while another theme loads, it matches the code.
@(private)
code_view_search_manager_flush_pending_theme :: proc(m: ^Manager) {
	if !m.theme_dirty do return
	styles, base_type, ok := get_theme_styles(code_view_get_theme(m.view))
	if !ok do return
	type := m.view.options.theme_type
	if b, single := base_type.?; single do type = b == .Dark ? .Dark : .Light
	code_view_search_manager_clear_theme(m)
	m.theme_css = wrap_theme_css(styles, type, allocator = runtime.heap_allocator())
	m.theme_dirty = false
	if m.panel != nil do search_panel_widget_set_theme_css(m.panel, m.theme_css)
}

// ---------------------------------------------------------------------------------------------------------------------
// Events

// A panel can disable or remove the control that has the focus. Look where the focus went once the panel has updated.
@(private = "file")
handle_panel_blur :: proc(data: rawptr, e: ^dom.Event) {
	m := (^Manager)(data)
	if e.related_target != nil || len(e.path) == 0 || e.path[0].kind != .Element do return
	drop_blurred_control(m)
	m.blurred_control = dom.node_retain(e.path[0])
	m.blurred_was_disabled = dom.matches(m.blurred_control, ":disabled")
	queue_render(m.view.doc, m, restore_panel_focus)
}

@(private = "file")
drop_blurred_control :: proc(m: ^Manager) {
	if m.blurred_control != nil do dom.node_release(m.blurred_control)
	m.blurred_control = nil
}

@(private = "file")
restore_panel_focus :: proc(data: rawptr, _: f64) {
	m := (^Manager)(data)
	if m.blurred_control == nil do return
	lost := m.blurred_was_disabled || !dom.is_connected(m.blurred_control)
	drop_blurred_control(m)
	if lost && dom.active_element(m.view.doc) == nil && m.panel != nil do search_panel_widget_focus(m.panel)
}

// A click on a painted match makes it the current one, without scrolling to it.
@(private = "file")
handle_match_click :: proc(data: rawptr, e: ^dom.Event) {
	m := (^Manager)(data)
	if m.scan == nil || m.highlighter == nil || code_view_search_manager_owns_event(m, e) do return
	row: ^dom.Element
	for n in e.path {
		if n.kind != .Element do continue
		if is_tag(n, "button") do return
		if dom.matches(n, "[data-line][data-line-type]") {
			row = n
			break
		}
	}
	if row == nil || !dom.selection_is_collapsed(m.view.doc) do return
	ctx := rendered_item_of(m, row)
	if ctx == nil do return
	start, found := search_highlighter_match_start_at_point(m.highlighter, row, e.client_x, e.client_y)
	if !found do return
	line_number := search_row_line_number(row)
	match, matched := code_view_search_scan_first_match_at_or_after(m.scan, ctx.index, line_number, start, search_row_side(row))
	if !matched || match.line_number != line_number || match.start_character != start || optional_code_view_search_matches_equal(match, m.current) do return

	dequeue_render(m, reveal_current_match)
	forget_viewport(m)
	m.pending_navigation = .None
	m.pending_horizontal_reveal = false
	m.opening_selection = nil
	set_results(m, m.has_matches, match)
	m.matches_dirty = true
	code_view_search_manager_flush_matches(m)
}

// The item on screen whose code has this node.
@(private = "file")
rendered_item_of :: proc(m: ^Manager, node: ^dom.Node) -> ^Code_View_Context_Item {
	cv := m.view
	s := &cv.render_state
	if s.first_index < 0 do return nil
	for i in s.first_index ..= min(s.last_index, len(cv.items) - 1) {
		ctx := cv.items[i]
		if ctx.element == nil do continue
		if root := dom.shadow_root(ctx.element); root != nil && dom.contains(root, node) do return ctx
	}
	return nil
}

// The selected text, when all of it is in one code line of an item on screen.
@(private = "file")
get_opening_search :: proc(m: ^Manager) -> string16 {
	doc := m.view.doc
	if dom.selection_is_collapsed(doc) do return ""
	range := dom.selection_range(doc)
	line := code_line_of(range.start.node)
	if line == nil || line != code_line_of(range.end.node) do return ""
	ctx := rendered_item_of(m, line)
	if ctx == nil do return ""
	text := dom.range_text(range, context.temp_allocator)
	units := transmute([]u16)text
	if len(units) == 0 do return ""
	for u in units do if u == '\n' do return ""
	// Counted over all spans of the line, as the search does.
	prefix := range
	prefix.start = {line, 0}
	prefix.end = range.start
	start := len(transmute([]u16)dom.range_text(prefix, context.temp_allocator))
	m.opening_selection = Opening_Selection{ctx.item.id, search_row_side(line), search_row_line_number(line), start, start + len(units)}
	return text
}

@(private = "file")
code_line_of :: proc(node: ^dom.Node) -> ^dom.Element {
	if node == nil do return nil
	el := node.kind == .Element ? node : dom.parent_element(node)
	return el == nil ? nil : dom.closest(el, "[data-line]")
}

@(private = "file")
reset_state :: proc(m: ^Manager) {
	dequeue_render(m, run_flush_matches)
	dequeue_render(m, reveal_current_match)
	if m.highlighter != nil do search_highlighter_clear(m.highlighter)
	forget_viewport(m)
	m.opening_selection = nil
	m.has_matches = false
	code_view_search_manager_invalidate_scan(m)
	m.pending_navigation = .None
	m.current = nil
	m.center_navigation = false
	m.matches_dirty = false
	m.pending_horizontal_reveal = false
	m.current_position = nil
}

// ---------------------------------------------------------------------------------------------------------------------
// The place to go back to

// Remembers where the view is, unless find's own jump put it there.
@(private = "file")
remember_viewport :: proc(m: ^Manager) {
	if m.original_viewport != nil && is_at_match_viewport(m) do return
	m.original_viewport = code_view_capture_scroll_anchor(m.view)
	m.match_viewport = nil
}

@(private = "file")
forget_viewport :: proc(m: ^Manager) {
	m.original_viewport = nil
	m.match_viewport = nil
}

@(private = "file")
record_match_viewport :: proc(m: ^Manager) {
	if m.original_viewport != nil do m.match_viewport = code_view_capture_scroll_anchor(m.view)
}

// Find is scrolling to a match, or the view is still where that ended.
@(private = "file")
is_at_match_viewport :: proc(m: ^Manager) -> bool {
	if target, ok := m.view.pending_scroll_target.?; ok && target.search_match do return true
	anchor, ok := m.match_viewport.?
	return ok && code_view_is_at_scroll_anchor(m.view, anchor)
}

@(private = "file")
restore_viewport :: proc(m: ^Manager) {
	original, ok := m.original_viewport.?
	should_return := is_at_match_viewport(m)
	forget_viewport(m)
	if ok && should_return do code_view_scroll_to_anchor(m.view, original, m.view.options.search_options.scroll_behavior)
}

// ---------------------------------------------------------------------------------------------------------------------
// Going to a match

// Whether the match's line is in the viewport, below the sticky header.
@(private = "file")
is_match_in_view :: proc(m: ^Manager, match: Code_View_Search_Match) -> bool {
	cv := m.view
	ctx := code_view_get_item(cv, match.item_id)
	if ctx == nil do return false
	// The header stands for a collapsed file, the separator for a line in collapsed context.
	top, height := ctx.top, ctx.height
	if !ctx.item.collapsed {
		ok: bool
		top, height, ok = code_view_scroll_target_rect(cv, {kind = .Line, id = match.item_id, line_number = match.line_number, side = match.side})
		if !ok do return false
	}
	top += code_view_item_top_offset(cv)
	bottom := top + height
	scroll_top := code_view_get_scroll_top(cv)
	visible_top := scroll_top + code_view_sticky_header_offset(cv)
	visible_bottom := scroll_top + code_view_get_height(cv)
	return top >= visible_top && bottom <= visible_bottom || top <= visible_top && bottom >= visible_bottom
}

@(private = "file")
scroll_to_match :: proc(m: ^Manager, match: Code_View_Search_Match) {
	cv := m.view
	m.pending_horizontal_reveal = true
	m.current = match
	code_view_render(cv)
	if ctx := code_view_get_item(cv, match.item_id); ctx != nil && is_match_hidden(ctx, match) {
		reveal_match(m, ctx, match)
	} else {
		paint_ranges(m)
		box, measured := measure_current(m)
		visible := measured ? is_box_visible(m, box) : is_match_in_view(m, match)
		if visible && !m.center_navigation {
			code_view_clear_pending_scroll(cv)
			record_match_viewport(m)
			return
		}
	}
	m.center_navigation = true
	// Centered in what the sticky header and the panel leave free.
	target := Pending_Scroll_Target {
		kind         = .Line,
		id           = match.item_id,
		line_number  = match.line_number,
		side         = match.side,
		align        = .Center,
		offset       = -top_inset(m) / 2,
		behavior     = cv.options.search_options.scroll_behavior,
		search_match = true,
	}
	code_view_request_scroll(cv, target, {m, proc(data: rawptr, _: Scroll_Request_Result) {record_match_viewport((^Manager)(data))}})
}

@(private = "file")
is_match_hidden :: proc(ctx: ^Code_View_Context_Item, match: Code_View_Search_Match) -> bool {
	return ctx.item.collapsed || ctx.diff != nil && file_diff_view_is_line_in_collapsed_context(&ctx.diff.view, match.line_number, match.side.? or_else .Additions)
}

// Opens what hides a match: its collapsed file and the collapsed context around its line.
@(private = "file")
reveal_match :: proc(m: ^Manager, ctx: ^Code_View_Context_Item, match: Code_View_Search_Match) {
	cv := m.view
	id := ctx.item.id
	if ctx.item.collapsed {
		// The callback gets the old item too, which the update releases.
		previous := ctx.item
		previous.file = file_contents_retain(previous.file)
		previous.file_diff = file_diff_retain(previous.file_diff)
		previous.file_annotations = make([]Line_Annotation, len(ctx.item.file_annotations), context.temp_allocator)
		previous.diff_annotations = make([]Diff_Line_Annotation, len(ctx.item.diff_annotations), context.temp_allocator)
		copy(previous.file_annotations, ctx.item.file_annotations)
		copy(previous.diff_annotations, ctx.item.diff_annotations)
		opened := previous
		opened.collapsed = false
		opened.version = (previous.version.? or_else 0) + 1
		code_view_update_item(cv, opened)
		if cv.options.on_item_collapsed_change != nil do cv.options.on_item_collapsed_change(cv.options.data, previous, opened)
		file_contents_release(previous.file)
		file_diff_release(previous.file_diff)
		// The callback may have changed the list.
		if code_view_get_item(cv, id) != ctx do return
	}
	side := match.side.? or_else .Additions
	if ctx.diff != nil && file_diff_view_is_line_in_collapsed_context(&ctx.diff.view, match.line_number, side) do file_diff_view_reveal_line(&ctx.diff.view, match.line_number, side)
}

// Where the top of the root's content box is on screen.
@(private = "file")
viewport_top :: proc(root: ^dom.Element) -> f64 {return dom.get_bounding_client_rect(root).y + dom.client_top(root)}

// How far down the sticky header or the panel reaches, whichever is lower.
@(private = "file")
top_inset :: proc(m: ^Manager) -> f64 {
	inset := code_view_sticky_header_offset(m.view)
	if m.view.root == nil || m.panel == nil do return inset
	bounds := search_panel_widget_bounds(m.panel)
	return max(inset, bounds.y + bounds.h - viewport_top(m.view.root))
}

@(private)
code_view_search_manager_measure_current_match :: proc(m: ^Manager) {measure_current(m)}

// Records where the painted current match is in its item, for the scroll to aim at. Returns its box on screen.
@(private = "file")
measure_current :: proc(m: ^Manager) -> (box: dom.Box, ok: bool) {
	m.current_position = nil
	cv := m.view
	current := m.current.? or_return
	ctx := code_view_get_item(cv, current.item_id)
	if cv.root == nil || ctx == nil || m.panel == nil || m.highlighter == nil do return
	// Without a box for the panel nothing has a layout.
	bounds := search_panel_widget_bounds(m.panel)
	if bounds.w == 0 || bounds.h == 0 || !m.highlighter.has_current_range do return
	box = dom.get_range_bounding_rect(m.highlighter.current_range)
	m.current_position = Line_Scroll_Position {
		top    = box.y - viewport_top(cv.root) + dom.scroll_top(cv.root) + cv.scroll_page_offset - code_view_item_top_offset(cv) - ctx.top,
		height = box.h,
	}
	return box, true
}

// In the viewport, below the sticky header and not under the panel.
@(private = "file")
is_box_visible :: proc(m: ^Manager, box: dom.Box) -> bool {
	root := m.view.root
	if root == nil || m.panel == nil do return false
	top := viewport_top(root)
	if box.y < top + code_view_sticky_header_offset(m.view) || box.y + box.h > top + dom.client_height(root) do return false
	p := search_panel_widget_bounds(m.panel)
	return !(box.y < p.y + p.h && box.y + box.h > p.y && box.x < p.x + p.w && box.x + box.w > p.x)
}

// ---------------------------------------------------------------------------------------------------------------------
// Results

// Has the panel read the matches again in the next render, and holds the background search until then.
@(private)
code_view_search_manager_mark_matches_dirty :: proc(m: ^Manager) {
	dequeue_background_task(m, advance_scan)
	if m.panel == nil do return
	refresh := search_panel_widget_has_query(m.panel)
	if refresh do m.matches_dirty = true
	search_panel_widget_set_replace_handlers(m.panel, nil, refresh)
	if refresh do code_view_render(m.view)
}

// Before each step: when the current match stands for the cut-off part of a line, finishes searching its item. If the line
// was just expanded, the step then starts from the real match.
@(private = "file")
settle_cut_off_match :: proc(m: ^Manager) {
	current, ok := m.current.?
	if !ok || !current.cut_off || m.scan == nil do return
	position, found := item_position(m, current.item_id)
	if !found do return
	for code_view_search_scan_is_item_pending(m.scan, position) && !code_view_search_scan_finished(m.scan) {
		if code_view_search_scan_advance(m.scan, BACKGROUND_TASK_BUDGET_MS, position) do m.matches_dirty = true
	}
	code_view_search_manager_flush_matches(m)
}

@(private)
code_view_search_manager_flush_matches :: proc(m: ^Manager) {
	dequeue_render(m, run_flush_matches)
	if !m.matches_dirty do return
	m.matches_dirty = false
	if m.panel != nil do search_panel_widget_update_matches(m.panel, true)
}

@(private = "file")
run_flush_matches :: proc(data: rawptr, _: f64) {code_view_search_manager_flush_matches((^Manager)(data))}

@(private = "file")
set_results :: proc(m: ^Manager, has_matches: bool, current: Maybe(Code_View_Search_Match)) {
	changed := !optional_code_view_search_matches_equal(m.current, current)
	m.has_matches = has_matches
	m.current = current
	if current == nil do m.pending_horizontal_reveal = false
	if changed {
		m.current_position = nil
		code_view_render(m.view)
	} else if !has_matches && m.highlighter != nil {
		// Nothing renders for an empty list, so the old marks go here.
		search_highlighter_clear(m.highlighter)
	}
}

// Takes each new list from the panel, goes to a match when a new query asks for it, and returns the current match's index.
@(private = "file")
update_results :: proc(data: rawptr, result: Search_Result, skip_navigation: bool) -> Maybe(int) {
	m := (^Manager)(data)
	current, has_current := m.current.?
	// A refresh goes on with what the last query left to do.
	pending := skip_navigation || m.pending_navigation == .Select ? m.pending_navigation : .Jump
	jump: Code_View_Search_Match
	has_jump := false
	if pending == .Jump || pending == .Select {
		if m.scan != nil do jump, has_jump = get_starting_match(m)
		switch {
		case has_jump: m.pending_navigation = pending == .Select ? .Reveal : .None
		case result.searching: m.pending_navigation = pending
		case: m.pending_navigation = .None
		}
	}

	target, has_target := has_jump ? jump : current, has_jump || has_current
	position, positioned := 0, false
	if has_target do position, positioned = item_position(m, target.item_id)
	index: Maybe(int)
	next: Maybe(Code_View_Search_Match)
	if positioned && m.scan != nil {
		if at, found := code_view_search_scan_match_index(m.scan, position, target); found {
			index = at
			if at < len(result.matches) do next = result.matches[at]
		}
	}
	item_pending := !has_jump && positioned && m.scan != nil && code_view_search_scan_is_item_pending(m.scan, position)
	set_results(m, len(result.matches) > 0, item_pending ? m.current : next)
	if has_jump && pending == .Jump {
		remember_viewport(m)
		scroll_to_match(m, jump)
	} else if found, ok := next.?; ok && has_current && current.cut_off && !found.cut_off {
		// The cut-off part shows now. Go to where the match really is, once its row is rendered.
		queue_render(m.view.doc, m, reveal_current_match)
	}
	return index
}

@(private = "file")
reveal_current_match :: proc(data: rawptr, _: f64) {
	m := (^Manager)(data)
	if current, ok := m.current.?; ok {
		remember_viewport(m)
		scroll_to_match(m, current)
	}
}

// Paints the matches of a frame, then scrolls the code sideways to the current one if a step asked for it.
@(private)
code_view_search_manager_paint_highlights :: proc(m: ^Manager) {
	if m.highlighter == nil do return
	paint_ranges(m)
	search_highlighter_flush(m.view.doc)
	if m.pending_horizontal_reveal do m.pending_horizontal_reveal = !m.highlighter.has_current_range || !reveal_horizontally(m.highlighter.current_range)
}

// Rendering replaces text nodes, so the ranges are made again each time.
@(private = "file")
paint_ranges :: proc(m: ^Manager) {
	if m.highlighter == nil do return
	search_highlighter_clear(m.highlighter)
	s := &m.view.render_state
	if !m.has_matches || m.scan == nil || s.first_index < 0 do return
	Paint :: struct {
		m:        ^Manager,
		position: int,
		matches:  []Code_View_Search_Match,
	}
	for index in s.first_index ..= min(s.last_index, len(m.view.items) - 1) {
		el := m.view.items[index].element
		if el == nil || dom.shadow_root(el) == nil do continue
		paint := Paint{m, index, code_view_search_scan_item_matches(m.scan, index)}
		if len(paint.matches) == 0 do continue
		search_highlighter_paint(m.highlighter, dom.shadow_root(el), &paint, proc(data: rawptr, line_number: int, side: Selection_Side) -> []Search_Highlight_Range {
			p := (^Paint)(data)
			span, ok := code_view_search_scan_line_matches(p.m.scan, p.position, line_number, side)
			if !ok do return nil
			ranges := make([]Search_Highlight_Range, span.end_index - span.start_index, context.temp_allocator)
			for match, i in p.matches[span.start_index:span.end_index] {
				ranges[i] = {match.start_character, match.end_character, optional_code_view_search_matches_equal(match, p.m.current)}
			}
			return ranges
		})
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// The scan. Positions are indexes in the view's list.

@(private = "file")
item_position :: proc(m: ^Manager, id: string) -> (position: int, ok: bool) {
	ctx := code_view_get_item(m.view, id)
	if ctx == nil do return
	return ctx.index, true
}

@(private = "file")
get_search_item :: proc(data: rawptr, position: int) -> Code_View_Search_Item {
	cv := (^Manager)(data).view
	ctx := cv.items[position]
	cuts := ctx.diff != nil ? virtualized_file_diff_get_line_cuts_for_search(ctx.diff) : virtualized_file_get_line_cuts_for_search(ctx.file)
	return {
		type = ctx.item.type,
		item_id = ctx.item.id,
		file = ctx.item.file,
		file_diff = ctx.item.file_diff,
		diff_style = cv.options.diff_style,
		cut_length = cuts.cut_length,
		expanded_lines = cuts.expanded_lines,
	}
}

// Drops the search and its background work.
@(private)
code_view_search_manager_invalidate_scan :: proc(m: ^Manager) {
	dequeue_background_task(m, advance_scan)
	if m.scan == nil do return
	code_view_search_scan_destroy(m.retired_scan)
	m.retired_scan, m.scan = m.scan, nil
	// Without a panel nobody reads the old matches.
	if m.panel == nil do drop_scans(m)
}

@(private = "file")
drop_scans :: proc(m: ^Manager) {
	code_view_search_scan_destroy(m.scan)
	code_view_search_scan_destroy(m.retired_scan)
	m.scan, m.retired_scan = nil, nil
}

// Searches an item again after its text changed.
@(private)
code_view_search_manager_rescan_item :: proc(m: ^Manager, id: string) {
	if position, ok := item_position(m, id); ok && m.scan != nil do code_view_search_scan_rescan_item(m.scan, position)
	code_view_search_manager_mark_matches_dirty(m)
}

@(private = "file")
has_pending_rendered_items :: proc(m: ^Manager) -> bool {
	return code_view_search_scan_has_pending_items(m.scan, m.view.render_state.first_index, m.view.render_state.last_index + 1)
}

// Searches for one slice, from the first item on screen.
@(private = "file")
run_slice :: proc(m: ^Manager) -> bool {
	return code_view_search_scan_advance(m.scan, BACKGROUND_TASK_BUDGET_MS, max(m.view.render_state.first_index, 0))
}

@(private = "file")
advance_scan :: proc(data: rawptr) {
	m := (^Manager)(data)
	assert(m.scan != nil, "Code_View search: the queued scan is missing")
	rendered_pending := has_pending_rendered_items(m)
	changed := run_slice(m)
	if !code_view_search_scan_finished(m.scan) do queue_background_task(m, advance_scan)
	if !changed do return
	m.matches_dirty = true
	// Only matches on screen need a render.
	if rendered_pending do code_view_render(m.view)
	else do queue_render(m.view.doc, m, run_flush_matches)
}

// The matches found so far. Starts with the items on screen, and searches one slice at once when one of them is waiting, so
// that its marks are not late.
@(private = "file")
search :: proc(data: rawptr, params: Search_Params) -> Search_Result {
	m := (^Manager)(data)
	if m.scan == nil {
		m.scan = code_view_search_scan_create(params, len(m.view.items), {m, get_search_item}, MAX_SEARCH_MATCHES, max(0, m.view.render_state.first_index), runtime.heap_allocator())
		run_slice(m)
		code_view_render(m.view)
	} else if has_pending_rendered_items(m) {
		run_slice(m)
	}
	searching := !code_view_search_scan_finished(m.scan)
	if searching do queue_background_task(m, advance_scan)
	return {matches = code_view_search_scan_matches(m.scan), searching = searching}
}

// The match of the selected text, or the first one at or below the top of the viewport, or the first of all. Not found as
// long as an item that could have an earlier one is not searched.
@(private = "file")
get_starting_match :: proc(m: ^Manager) -> (match: Code_View_Search_Match, ok: bool) {
	cv, scan := m.view, m.scan
	if selected, opening := m.opening_selection.?; opening {
		position, exists := item_position(m, selected.item_id)
		if exists && code_view_search_scan_is_item_pending(scan, position) do return
		m.opening_selection = nil
		if exists {
			match, ok = code_view_search_scan_first_match_at_or_after(scan, position, selected.line_number, selected.start_character, selected.side)
			if ok && match.line_number == selected.line_number && match.start_character == selected.start_character && match.end_character == selected.end_character do return
		}
	}
	anchor, anchored := code_view_get_scroll_anchor(cv, code_view_get_scroll_top(cv))
	anchor_item := anchored ? code_view_get_item(cv, anchor.id) : nil
	position := anchor_item != nil ? anchor_item.index : 0
	first := code_view_search_scan_first_entry_at_or_after(scan, position)
	if first == nil do return wrapped_match(scan)
	if code_view_search_scan_has_pending_items(scan, position, first.position + 1) do return {}, false
	if anchor.type != .Line || anchor_item == nil || first.matches[0].item_id != anchor.id do return first.matches[0], true

	if found := find_match_at_anchor(cv, anchor_item, first.matches[:], anchor); found < len(first.matches) do return first.matches[found], true
	next := code_view_search_scan_first_entry_at_or_after(scan, first.position + 1)
	if next == nil do return wrapped_match(scan)
	if code_view_search_scan_has_pending_items(scan, first.position + 1, next.position + 1) do return {}, false
	return next.matches[0], true
}

@(private = "file")
wrapped_match :: proc(scan: ^Code_View_Search_Scan) -> (match: Code_View_Search_Match, ok: bool) {
	if !code_view_search_scan_finished(scan) do return
	first := code_view_search_scan_first_entry_at_or_after(scan, 0)
	if first == nil do return
	return first.matches[0], true
}

// The index of an item's first match at or after the line at the top of the viewport. Matches are in the order of the rows.
@(private = "file")
find_match_at_anchor :: proc(cv: ^Code_View, ctx: ^Code_View_Context_Item, matches: []Code_View_Search_Match, anchor: Code_View_Scroll_Anchor) -> int {
	row_of :: proc(cv: ^Code_View, ctx: ^Code_View_Context_Item, line_number: int, side: Maybe(Selection_Side)) -> int {
		if ctx.item.file_diff == nil do return line_number
		index, ok := get_line_index_for_diff(ctx.item.file_diff, line_number, side.? or_else .Additions)
		assert(ok, "Code_View search: a row is missing")
		return cv.options.diff_style == .Unified ? index.unified : index.split
	}
	anchor_row := row_of(cv, ctx, anchor.line_number, anchor.side)
	start, end := 0, len(matches)
	for start < end {
		middle := (start + end) / 2
		if row_of(cv, ctx, matches[middle].line_number, matches[middle].side) < anchor_row do start = middle + 1
		else do end = middle
	}
	return start
}
