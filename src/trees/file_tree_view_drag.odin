// Ported from pierrecomputer/pierre/packages/trees/src/render/FileTreeView.tsx (Apache-2.0)
// Drag and drop: rows as sources and targets, closed folders that open under the pointer, and scrolling at the edges.
package trees

import "core:fmt"
import "core:math"
import "core:strings"
import "hc:base"
import "hc:dom"

@(private = "file")
EDGE_SCROLL_THRESHOLD :: 40.0
@(private = "file")
EDGE_SCROLL_MAX_SPEED :: 18.0 // pixels per frame

@(private)
view_listen_drag :: proc(v: ^File_Tree_View) {
	dom.add_listener(v.root, .Drag_Start, v, on_drag_start)
	dom.add_listener(v.root, .Drag_Over, v, on_drag_over)
	dom.add_listener(v.root, .Drag_Leave, v, on_drag_leave)
	dom.add_listener(v.root, .Drop, v, on_drop)
	dom.add_listener(v.root, .Drag_End, v, proc(data: rawptr, e: ^dom.Event) {
		v := cast(^File_Tree_View)data
		if !view_enter(v) do return
		defer view_leave(v)
		stop_drag_over(v)
		file_tree_controller_cancel_drag(v.controller)
	})
}

// Where the dragged items would go now. Zero when there is no target.
@(private)
view_drop_target :: proc(v: ^File_Tree_View) -> Drop_Target {
	if session, ok := file_tree_controller_get_drag_session(v.controller); ok && session.has_target do return session.target
	return v.external_target.? or_else {}
}

@(private)
set_external_target :: proc(v: ^File_Tree_View, target: Maybe(Drop_Target)) {
	old, had := v.external_target.?
	next, has := target.?
	if drop_targets_equal(old, had, next, has) do return
	v.external_target = Drop_Target {
		next.kind,
		strings.clone(next.directory_path, v.allocator),
		strings.clone(next.flattened_segment_path, v.allocator),
		strings.clone(next.hovered_path, v.allocator),
	} if has else nil
	delete(old.directory_path, v.allocator)
	delete(old.flattened_segment_path, v.allocator)
	delete(old.hovered_path, v.allocator)
	v.dirty += {.Rows}
}

@(private = "file")
on_drag_start :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^File_Tree_View)data
	r := row_from_node(v, e.target)
	if r == nil || !view_enter(v) do return
	defer view_leave(v)
	c := v.controller
	stop_drag_over(v)
	path := clone_temp(row_element_path(r))
	if !file_tree_controller_start_drag(c, path) {
		dom.prevent_default(e)
		return
	}
	session, _ := file_tree_controller_get_drag_session(c)
	t := e.transfer
	t.effect_allowed = {.Move}
	dom.transfer_set_data(t, "text/plain", path)
	label := get_base_name(path)
	if row, ok := fetch_row(v, path); ok do label = get_row_name(v, row)
	if len(session.dragged_paths) > 1 do label = fmt.tprint(len(session.dragged_paths))
	dom.transfer_set_drag_label(t, base.string_to_utf16(label, context.temp_allocator))
	config := c.options.drag_and_drop.? or_else {}
	if config.on_drag_start != nil do config.on_drag_start(config.data, t, session.dragged_paths)
}

// A flattened row has a target for each of its directories. Files stand for their directory, the space below the rows for the
// root. The strings belong to the row.
@(private = "file")
resolve_drop_target :: proc(v: ^File_Tree_View, node: ^dom.Node) -> (target: Drop_Target, ok: bool) {
	if node == nil do return
	r := row_from_node(v, node)
	if r == nil {
		if !dom.contains(v.scroll, node) do return
		return {kind = .Root}, true
	}
	path := row_element_path(r)
	if r.flat_root != nil && !dom.has_attribute(r.flat_root, "hidden") do for s in r.segments {
		if dom.has_attribute(s.el, "hidden") || !dom.contains(s.el, node) || s.path_length > len(path) do continue
		directory := path[:s.path_length]
		if is_directory_path(directory) do return {.Directory, directory, directory, path}, true
	}
	if r.kind == .Directory do return {.Directory, path, "", path}, true
	parent := get_parent_path(path)
	if parent == "" do return {.Root, "", "", path}, true
	return {.Directory, parent, "", path}, true
}

// Finds the target below a node and tells the controller, or the hooks for drags from elsewhere. Returns whether a drop is
// possible.
@(private = "file")
update_drop_target :: proc(v: ^File_Tree_View, node: ^dom.Node, transfer: ^dom.Data_Transfer) -> bool {
	c := v.controller
	target, ok := resolve_drop_target(v, node)
	if _, is_own := file_tree_controller_get_drag_session(c); is_own {
		file_tree_controller_set_drag_target(c, target if ok else nil)
		if v.destroyed do return false
		session, _ := file_tree_controller_get_drag_session(c)
		schedule_open(v, session.target, session.has_target)
		return session.has_target
	}
	config := c.options.drag_and_drop.? or_else {}
	if transfer != nil do ok = ok && config.can_drop_external != nil && config.can_drop_external(config.data, transfer, target)
	if v.destroyed do return false
	set_external_target(v, target if ok else nil)
	schedule_open(v, target, ok)
	return ok
}

@(private = "file")
on_drag_over :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^File_Tree_View)data
	if !file_tree_controller_is_drag_and_drop_enabled(v.controller) || e.default_prevented || !view_enter(v) do return
	defer view_leave(v)
	_, is_own := file_tree_controller_get_drag_session(v.controller)
	if is_own do e.transfer.drop_effect = .Move
	possible := update_drop_target(v, e.target, e.transfer)
	if v.destroyed do return
	if possible || is_own {
		// The edges scroll also while the pointer is over an item that cannot be a target.
		v.is_drag_over = true
		v.drag_x, v.drag_y = e.client_x, e.client_y
		if v.drag_frame == {} do v.drag_frame = dom.request_animation_frame(v.doc, v, run_edge_scroll)
	}
	if possible do dom.prevent_default(e)
}

@(private = "file")
on_drag_leave :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^File_Tree_View)data
	if e.related_target != nil && dom.contains(v.root, e.related_target) || !view_enter(v) do return
	defer view_leave(v)
	stop_drag_over(v)
	file_tree_controller_set_drag_target(v.controller, nil)
}

@(private = "file")
on_drop :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^File_Tree_View)data
	c := v.controller
	if !file_tree_controller_is_drag_and_drop_enabled(c) || e.default_prevented || !view_enter(v) do return
	defer view_leave(v)
	possible := update_drop_target(v, e.target, e.transfer)
	if v.destroyed do return
	if _, is_own := file_tree_controller_get_drag_session(c); is_own {
		dom.prevent_default(e)
		stop_drag_over(v)
		file_tree_controller_complete_drag(c)
		return
	}
	if !possible do return
	dom.prevent_default(e)
	target := v.external_target.? or_else {}
	target.directory_path = clone_temp(target.directory_path)
	target.flattened_segment_path = clone_temp(target.flattened_segment_path)
	target.hovered_path = clone_temp(target.hovered_path)
	stop_drag_over(v)
	config := c.options.drag_and_drop.? or_else {}
	if config.on_drop_external != nil do config.on_drop_external(config.data, e.transfer, target, e.transfer.drop_effect == .Copy)
}

@(private = "file")
stop_drag_over :: proc(v: ^File_Tree_View) {
	v.is_drag_over = false
	base.dispose(&v.drag_frame)
	clear_open(v)
	set_external_target(v, nil)
}

@(private = "file")
clear_open :: proc(v: ^File_Tree_View) {
	if v.drag_open_timer != 0 do base.clear_timeout(v.drag_open_timer)
	v.drag_open_timer = 0
	set_path(v, &v.drag_open_path, "")
}

// A closed folder opens when the pointer rests on it.
@(private = "file")
schedule_open :: proc(v: ^File_Tree_View, target: Drop_Target, has_target: bool) {
	config := v.controller.options.drag_and_drop.? or_else {}
	delay := config.open_on_drop_delay.? or_else DEFAULT_OPEN_ON_DROP_DELAY
	path := target.directory_path
	can_open := has_target && target.kind == .Directory && path != "" && delay > 0
	if can_open {
		item, ok := file_tree_controller_get_item(v.controller, path, context.temp_allocator)
		can_open = ok && item.is_directory && !item_is_expanded(item)
	}
	if !can_open {
		clear_open(v)
		return
	}
	if v.drag_open_path == path do return
	clear_open(v)
	set_path(v, &v.drag_open_path, path)
	v.drag_open_timer = base.set_timeout(delay, v, proc(data: rawptr) {
		v := cast(^File_Tree_View)data
		v.drag_open_timer = 0
		if !view_enter(v) do return
		defer view_leave(v)
		if target := view_drop_target(v); target.kind != .Directory || target.directory_path != v.drag_open_path do return
		if item, ok := file_tree_controller_get_item(v.controller, v.drag_open_path, context.temp_allocator); ok do item_expand(item)
	})
}

@(private = "file")
get_edge_scroll_delta :: proc(y: f64, box: dom.Box) -> f64 {
	speed :: proc(distance: f64) -> f64 {
		return math.ceil((EDGE_SCROLL_THRESHOLD - max(0, distance)) / EDGE_SCROLL_THRESHOLD * EDGE_SCROLL_MAX_SPEED)
	}
	if distance := y - box.y; distance < EDGE_SCROLL_THRESHOLD do return -speed(distance)
	if distance := box.y + box.h - y; distance < EDGE_SCROLL_THRESHOLD do return speed(distance)
	return 0
}

@(private = "file")
run_edge_scroll :: proc(data: rawptr, _: f64) {
	v := cast(^File_Tree_View)data
	v.drag_frame = {}
	if !v.is_drag_over || !view_enter(v) do return
	defer view_leave(v)
	delta := get_edge_scroll_delta(v.drag_y, dom.get_bounding_client_rect(v.scroll))
	if delta == 0 do return
	top := dom.scroll_top(v.scroll)
	dom.set_scroll_top(v.scroll, top + delta)
	if dom.scroll_top(v.scroll) == top do return
	v.dirty += {.Layout}
	view_flush(v)
	// Other rows are under the pointer now.
	update_drop_target(v, dom.element_from_point(v.doc, v.drag_x, v.drag_y), nil)
	if !v.destroyed && v.drag_frame == {} do v.drag_frame = dom.request_animation_frame(v.doc, v, run_edge_scroll)
}
