// Ported from pierrecomputer/pierre/packages/trees/src/render/FileTreeView.tsx (Apache-2.0)
// The view of a tree: creation, layout and the render pass. Rows are in file_tree_view_rows.odin, focus and scroll synchronization
// in file_tree_view_focus.odin, input in file_tree_view_input.odin, dragging in file_tree_view_drag.odin, the context menu in
// file_tree_view_menu.odin.
//
// Changes mark the view dirty. A render pass follows at the end of the event that caused them, or in a microtask when the
// controller was changed by code. A pass computes the layout, assigns rows to recycled elements and applies focus. Scrolling
// fetches and fills only the rows that come into the window.
//
// Upstream renders in a browser whose compositor scrolls before scripts run. It keeps the sticky folders mounted in advance, lets
// the window of rows stick to the viewport and protects pressed buttons from being replaced. Here a scroll event is handled before
// the next paint, so none of that is needed.
package trees

import "base:runtime"
import "core:math"
import "core:strings"
import "core:time"
import "hc:base"
import "hc:dom"

@(private = "file")
Dirty_Flag :: enum u8 {
	Rows, // the model or the options changed: every row is filled again
	Layout, // the scroll position or the size changed
	State, // focus ring, hover, menu
}

@(private)
Sticky_Mark :: struct {
	index: int,
	top:   f64,
}

@(private)
View_Layout :: struct {
	using snapshot: Layout_Snapshot,
	origin:         f64, // difference between the logical and the native scroll position
	sticky:         []Sticky_Row, // in the arena
}

@(private)
Menu_Source :: enum u8 {
	Keyboard,
	Button,
	Right_Click,
}

@(private)
Menu_State :: struct {
	open:          bool,
	shown:         bool, // `render` and `on_open` have been called
	path:          string, // owned
	name:          string, // owned
	kind:          Node_Kind,
	source:        Menu_Source,
	token:         int, // identifies this menu
	point:         Maybe(dom.Box), // of the pointer
	restore_focus: bool,
}

@(private)
Focus_Dependencies :: struct {
	focused_index, range_start, range_end, request, revision: int,
	item_height, viewport_height, sticky_height, total_height: f64,
	is_mounted, is_renaming, search_open: bool,
}

// Created and owned by a File_Tree.
File_Tree_View :: struct {
	allocator:               runtime.Allocator,
	refs:                    int, // the owner, running handlers and queued microtasks
	destroyed:               bool,
	controller:              ^File_Tree_Controller,
	doc:                     ^dom.Document,
	// options; everything behind pointers belongs to the File_Tree
	options:                 Render_Options,
	composition:             Composition_Options,
	item_height:             f64,
	overscan:                int,
	initial_viewport_height: f64,
	git:                     ^Git_Status_State,
	has_git:                 bool,
	icons:                   ^Icon_Resolver,
	labels:                  ^Labels,
	slots:                   ^Slot_Host,
	search_enabled:          bool,
	search_blur:             Search_Blur_Behavior,
	estimated_rows:          int, // reserved for a running path stream
	root_id, focused_row_id: string, // owned
	// elements
	shadow:                  ^dom.Node,
	root:                    ^dom.Element,
	search_container:        ^dom.Element,
	search_input:            ^dom.Element,
	scroll:                  ^dom.Element,
	overlay:                 ^dom.Element,
	overlay_content:         ^dom.Element,
	list:                    ^dom.Element, // as tall as all rows
	window:                  ^dom.Element, // as tall as the mounted rows
	group:                   ^dom.Element, // the origin of row positions
	gap:                     ^dom.Element, // "Loading…" in the reserved space of a stream
	anchor:                  ^dom.Element,
	trigger:                 ^dom.Element,
	trigger_icon:            Icon_View,
	menu_slot:               ^dom.Element,
	wash:                    ^dom.Element,
	rename_input:            ^dom.Element,
	rename_row:              ^Row_Element,
	flow, sticky:            [dynamic]^Row_Element,
	// rendering
	dirty:                   bit_set[Dirty_Flag; u8],
	is_queued:               bool, // a microtask will render
	is_rendering:            bool,
	arena:                   runtime.Arena, // rows and texts of one layout
	layout:                  View_Layout,
	has_next_layout:         bool,
	next_layout:             View_Layout,
	sticky_marks:            [dynamic]Sticky_Mark, // of the rendered layout
	origin_index:            int, // the row at the top of `group`
	space:                   Scroll_Space,
	viewport_height:         f64, // 0 = not measured
	revision:                int, // counts model changes
	// subscriptions
	subscription:            base.Disposable,
	stream_frame:            base.Disposable,
	resize:                  ^dom.Resize_Observer,
	// context menu
	menu_enabled:            bool,
	menu_right_click:        bool,
	has_menu_button:         bool,
	menu:                    Menu_State,
	next_menu_token:         int,
	outside_mouse:           base.Disposable,
	outside_key:             base.Disposable,
	hover_path:              string, // owned
	pointer_x, pointer_y:    f64,
	has_pointer:             bool,
	last_interaction:        enum u8 {
		None,
		Focus,
		Pointer,
	},
	// scrolling
	is_scrolling:            bool,
	last_scroll:             time.Tick,
	scroll_timer:            base.Timer,
	// focus, see file_tree_view_focus.odin
	active_path:             string, // owned; path of the row that has the DOM focus
	owns_focus:              bool,
	focus_out_timer:         base.Timer,
	previous_focused_path:   string, // owned
	previous_renaming_path:  string, // owned
	was_search_open:         bool,
	skip_search_focus:       bool,
	search_touched:          bool, // the user has used the search input
	fake_search_focus:       bool,
	focus_dependencies:      Focus_Dependencies,
	initial_scroll_done:     bool,
	processed_request:       int,
	restore_after_search:    bool,
	restore_offset:          f64,
	pending_sticky_focus:    string, // owned
	pending_key_focus:       string, // owned
	pending_key_offset:      Maybe(f64),
	pending_key_top:         Maybe(f64),
	// input
	pressed_path:            string, // owned
	space_path:              string, // owned
	// dragging, see file_tree_view_drag.odin
	external_target:         Maybe(Drop_Target), // strings owned
	drag_open_path:          string, // owned
	drag_open_timer:         base.Timer,
	drag_frame:              base.Disposable,
	drag_x, drag_y:          f64,
	is_drag_over:            bool,
}

@(private)
view_arena :: proc(v: ^File_Tree_View) -> runtime.Allocator {return runtime.arena_allocator(&v.arena)}

@(private)
set_path :: proc(v: ^File_Tree_View, target: ^string, value: string) -> (changed: bool) {
	if target^ == value do return false
	replace_string(target, value, v.allocator)
	return true
}

// The caller fills in the options, then calls view_mount.
@(private)
view_create :: proc(controller: ^File_Tree_Controller, doc: ^dom.Document, allocator: runtime.Allocator) -> ^File_Tree_View {
	v := new(File_Tree_View, allocator)
	v.allocator = allocator
	v.refs = 1
	v.controller = controller
	v.doc = doc
	// Large enough for the rows of a window: scrolling reuses one block.
	_ = runtime.arena_init(&v.arena, 256 * runtime.Kilobyte, allocator)
	v.flow.allocator, v.sticky.allocator, v.sticky_marks.allocator = allocator, allocator, allocator
	v.layout.window.range, v.layout.visible = EMPTY_LAYOUT_RANGE, EMPTY_LAYOUT_RANGE
	return v
}

@(private)
view_mount :: proc(v: ^File_Tree_View, shadow: ^dom.Node, wrapper: ^dom.Element, id: string) {
	doc := v.doc
	v.shadow = shadow
	v.root_id = strings.concatenate({id, "__tree"}, v.allocator)
	v.focused_row_id = strings.concatenate({id, "__focused-item"}, v.allocator)
	div :: proc(parent: ^dom.Element, name: string, value := "true") -> ^dom.Element {
		el := dom.append_child(parent, dom.create_element(parent.doc, "div"))
		dom.set_attribute(el, name, value)
		return el
	}
	v.root = div(wrapper, "data-file-tree-virtualized-root")
	dom.set_id(v.root, v.root_id)
	dom.set_attribute(v.root, "role", "tree")
	set_or_remove_attribute(v.root, "aria-label", v.options.aria_label)
	dom.set_attribute(v.root, "tabindex", "-1")
	dom.set_aria_bool(v.root, "aria-multiselectable", !v.options.single_selection)
	dom.style_set(v.root, .Outline, "none")
	TRUNCATION := [Flattened_Truncation]string{.Per_Segment = "", .Keep_Last = "keep-last", .End = "end"}
	set_or_remove_attribute(v.root, "data-flattened-truncation", TRUNCATION[v.options.flattened_segments_truncation])

	header := dom.append_child(v.root, dom.create_element(doc, "slot"))
	dom.set_attribute(header, "name", HEADER_SLOT_NAME)
	dom.set_attribute(header, "data-type", "header-slot")

	if v.search_enabled {
		v.search_container = div(v.root, "data-file-tree-search-container", "")
		v.search_input = dom.append_child(v.search_container, dom.create_element(doc, "input"))
		dom.set_attribute(v.search_input, "data-file-tree-search-input", "")
		dom.set_attribute(v.search_input, "aria-controls", v.root_id)
		// A retained initial query filters the tree without taking the focus.
		v.skip_search_focus = v.search_blur == .Retain && v.controller.search_open
	}

	v.scroll = div(v.root, "data-file-tree-virtualized-scroll")
	v.space.element = v.scroll
	v.overlay = div(v.scroll, "data-file-tree-sticky-overlay")
	dom.set_attribute(v.overlay, "aria-hidden", "true")
	dom.set_attribute(v.overlay, "hidden", "")
	v.overlay_content = div(v.overlay, "data-file-tree-sticky-overlay-content")
	v.list = div(v.scroll, "data-file-tree-virtualized-list")
	v.window = div(v.list, "data-file-tree-virtualized-window")
	v.group = div(v.window, "data-file-tree-virtualized-rows")

	v.anchor = div(v.root, "data-type", "context-menu-anchor")
	v.trigger = dom.append_child(v.anchor, dom.create_element(doc, "button"))
	dom.set_attribute(v.trigger, "data-type", "context-menu-trigger")
	dom.set_attribute(v.trigger, "aria-haspopup", "menu")
	dom.set_attribute(v.trigger, "tabindex", "-1")
	v.menu_slot = dom.append_child(v.anchor, dom.create_element(doc, "slot"))
	dom.set_attribute(v.menu_slot, "name", CONTEXT_MENU_SLOT_NAME)
	v.wash = div(v.root, "data-type", "context-menu-wash")
	dom.set_attribute(v.wash, "aria-hidden", "true")
	dom.set_attribute(v.wash, "hidden", "")

	view_listen(v)
	resize := dom.resize_observer_create(doc, v, proc(data: rawptr, entries: []dom.Resize_Entry) {
		self := cast(^File_Tree_View)data
		if !view_enter(self) do return
		defer view_leave(self)
		height := entries[len(entries) - 1].border_height
		if height <= 0 do return
		self.viewport_height = height
		apply_initial_scroll(self)
		self.dirty += {.Layout}
	})
	dom.resize_observe(resize, v.scroll, true)
	v.resize = resize
	v.subscription = file_tree_controller_subscribe(v.controller, v, proc(data: rawptr, stream_page: bool) {
		self := cast(^File_Tree_View)data
		if !stream_page {
			view_invalidate(self)
			return
		}
		// Pages of a stream share one update per frame. Scrolling, focus or an edit may come first and take it over.
		if self.stream_frame == {} do self.stream_frame = dom.request_animation_frame(self.doc, self, proc(data: rawptr, _: f64) {
			self := cast(^File_Tree_View)data
			self.stream_frame = {}
			if !view_enter(self) do return
			self.dirty += {.Rows}
			view_leave(self)
		})
	})
	view_options_changed(v)
}

// Stops all callbacks and frees the elements. The struct lives until running handlers have returned.
@(private)
view_destroy :: proc(v: ^File_Tree_View) {
	if v == nil || v.destroyed do return
	view_menu_dismiss(v)
	v.destroyed = true
	base.dispose(&v.subscription)
	base.dispose(&v.stream_frame)
	base.dispose(&v.drag_frame)
	base.dispose(&v.outside_mouse)
	base.dispose(&v.outside_key)
	for timer in ([?]^base.Timer{&v.scroll_timer, &v.focus_out_timer, &v.drag_open_timer}) {
		if timer^ != 0 do base.clear_timeout(timer^)
		timer^ = 0
	}
	dom.resize_observer_destroy(auto_cast v.resize)
	if v.rename_input != nil && v.rename_input.parent == nil do dom.destroy(v.rename_input)
	dom.destroy(v.root)
	view_unref(v)
}

@(private)
view_unref :: proc(v: ^File_Tree_View) {
	v.refs -= 1
	if v.refs > 0 do return
	for r in v.flow do row_element_destroy(v, r)
	for r in v.sticky do row_element_destroy(v, r)
	delete(v.flow)
	delete(v.sticky)
	delete(v.sticky_marks)
	set_external_target(v, nil)
	strings_owned := [?]string {
		v.root_id, v.focused_row_id, v.menu.path, v.menu.name, v.hover_path, v.active_path, v.previous_focused_path,
		v.previous_renaming_path, v.pending_sticky_focus, v.pending_key_focus, v.pressed_path, v.space_path, v.drag_open_path,
	}
	for s in strings_owned do delete(s, v.allocator)
	runtime.arena_destroy(&v.arena)
	free(v, v.allocator)
}

// Every event handler runs between these two: the view stays alive, and changes are on screen when the handler returns.
@(private)
view_enter :: proc(v: ^File_Tree_View) -> bool {
	if v.destroyed do return false
	v.refs += 1
	return true
}

@(private)
view_leave :: proc(v: ^File_Tree_View) {
	view_flush(v)
	view_unref(v)
}

// The model changed: renders at the end of the current event, or soon.
@(private)
view_invalidate :: proc(v: ^File_Tree_View) {
	v.dirty += {.Rows}
	if v.is_queued || v.is_rendering do return
	v.is_queued = true
	v.refs += 1
	base.queue_microtask(v, proc(data: rawptr) {
		self := cast(^File_Tree_View)data
		self.is_queued = false
		view_leave(self)
	})
}

@(private)
view_flush :: proc(v: ^File_Tree_View) {
	if v.is_rendering do return
	v.is_rendering = true
	defer v.is_rendering = false
	// Applying focus and scroll requests can require another pass.
	for _ in 0 ..< 10 {
		if v.destroyed || v.dirty == {} do return
		dirty := v.dirty
		v.dirty = {}
		view_render(v, dirty)
	}
	// Something changes with every pass, e.g. a row hook that edits the tree. Go on in the next frame.
	if v.dirty != {} && v.stream_frame == {} do v.stream_frame = dom.request_animation_frame(v.doc, v, proc(data: rawptr, _: f64) {
		self := cast(^File_Tree_View)data
		self.stream_frame = {}
		if view_enter(self) do view_leave(self)
	})
}

// Options, composition, labels or icons changed.
@(private)
view_options_changed :: proc(v: ^File_Tree_View) {
	menu := &v.composition.context_menu
	v.menu_enabled = menu.enabled.? or_else (menu.render != nil || menu.on_open != nil || menu.on_close != nil)
	mode := menu.trigger_mode.? or_else .Right_Click
	v.menu_right_click = v.menu_enabled && mode != .Button
	v.has_menu_button = v.menu_enabled && mode != .Right_Click
	if !v.has_menu_button do v.has_pointer = false
	if !v.menu_enabled do view_close_menu(v, false)

	MODE := [Context_Menu_Trigger_Mode]string{.Right_Click = "right-click", .Button = "button", .Both = "both"}
	VISIBILITY := [Context_Menu_Button_Visibility]string{.When_Needed = "when-needed", .Always = "always"}
	set_or_remove_attribute(v.root, "data-file-tree-context-menu-trigger-mode", MODE[mode] if v.menu_enabled else "")
	set_or_remove_attribute(v.root, "data-file-tree-context-menu-button-visibility", VISIBILITY[menu.button_visibility] if v.has_menu_button else "")
	set_or_remove_attribute(v.root, "data-file-tree-has-context-menu-action-lane", "true" if v.has_menu_button else "")
	set_or_remove_attribute(v.root, "data-file-tree-has-git-lane", "true" if v.has_git else "")
	dom.set_attribute(v.trigger, "aria-label", v.labels.context_menu_trigger)
	icon_view_update(&v.trigger_icon, v.trigger, resolve_slot(v.icons, .Ellipsis))
	if v.search_input != nil {
		dom.set_attribute(v.search_input, "placeholder", v.labels.search_placeholder)
		dom.set_attribute(v.search_input, "aria-label", v.labels.search_aria_label)
	}
	view_invalidate(v)
}

// Layout ---------------------------------------------------------------------------------------------------------------

@(private)
view_viewport_height :: proc(v: ^File_Tree_View) -> f64 {
	return v.viewport_height if v.viewport_height > 0 else v.initial_viewport_height
}

@(private)
get_scroll_top :: proc(v: ^File_Tree_View) -> f64 {return scroll_space_top(&v.space)}

// The folders pinned at a scroll position. One that has been pushed out is left out.
@(private)
get_sticky_rows :: proc(v: ^File_Tree_View, scroll_top: f64, allocator: runtime.Allocator) -> []Sticky_Row {
	count := v.controller.visible_count
	if !v.options.sticky_folders || count == 0 || scroll_top >= f64(count) * v.item_height do return nil
	candidates := get_sticky_row_candidates(v.controller, scroll_top, v.item_height, allocator)
	out := make([dynamic]Sticky_Row, 0, len(candidates), allocator)
	for candidate, slot in candidates {
		top := get_sticky_row_top(slot, candidate.subtree_end_index, count, scroll_top, v.item_height)
		if top + v.item_height > 0 do append(&out, Sticky_Row{candidate.row, top})
	}
	return out[:]
}

// Invalidates the texts and rows of the previous layout.
@(private = "file")
compute_view_layout :: proc(v: ^File_Tree_View) -> (out: View_Layout) {
	runtime.arena_free_all(&v.arena)
	c := v.controller
	count := max(c.visible_count, 0 if c.search_value != "" else v.estimated_rows)
	height := f64(count) * v.item_height
	viewport := view_viewport_height(v)
	dom.style_set_px(v.list, .Height, min(height, MAX_SPACER_HEIGHT))
	scroll_space_sync(&v.space, height, viewport)
	// Collapsing can leave the scroll position below the last row.
	max_top := max(0, height - viewport)
	scroll_top := min(get_scroll_top(v), max_top)
	out.origin = v.space.origin if v.space.active else 0
	out.sticky = get_sticky_rows(v, scroll_top, view_arena(v))
	out.snapshot = compute_layout(
		{
			item_height = v.item_height, overscan = v.overscan, scroll_top = scroll_top, viewport_height = viewport,
			sticky_height = get_sticky_height(out.sticky, v.item_height), total_row_count = count,
		},
	)
	return
}

// Native scrolling moves the window between row boundaries. Nothing else has to change until a row enters or leaves, or a pinned
// folder moves.
@(private = "file")
has_same_scroll_layout :: proc(v: ^File_Tree_View, next: ^View_Layout) -> bool {
	previous := &v.layout
	if previous.origin != next.origin || previous.window.range != next.window.range || previous.visible != next.visible do return false
	if len(v.sticky_marks) != len(next.sticky) do return false
	for entry, i in next.sticky do if v.sticky_marks[i] != {entry.row.index, entry.top} do return false
	return true
}

@(private)
view_scrolled :: proc(v: ^File_Tree_View) {
	if v.is_rendering || v.dirty != {} {
		v.has_next_layout = false // computed for an older position
		v.dirty += {.Layout}
		return
	}
	next := compute_view_layout(v)
	if has_same_scroll_layout(v, &next) {
		v.layout.physical.scroll_top = next.physical.scroll_top
		return
	}
	v.next_layout, v.has_next_layout = next, true
	v.dirty += {.Layout}
}

// The render pass ------------------------------------------------------------------------------------------------------

@(private = "file")
view_render :: proc(v: ^File_Tree_View, dirty: bit_set[Dirty_Flag; u8]) {
	full := .Rows in dirty
	if full {
		// This takes over a pending page of a stream.
		base.dispose(&v.stream_frame)
		v.revision += 1
		if v.menu.open && !has_item(v, v.menu.path) do view_close_menu(v)
	}
	if full || .Layout in dirty {
		v.layout = v.next_layout if v.has_next_layout && !full else compute_view_layout(v)
		v.has_next_layout = false
		render_sticky_rows(v, full)
		render_flow_rows(v, full)
		render_gap(v)
	} else do runtime.arena_free_all(&v.arena)
	v.layout.sticky = nil
	if v.destroyed do return
	render_state(v)
	render_search(v)
	view_apply_focus(v)
	if v.destroyed do return
	view_menu_update(v)
}

@(private)
has_item :: proc(v: ^File_Tree_View, path: string) -> bool {
	_, ok := file_tree_controller_get_item(v.controller, path, context.temp_allocator)
	return ok
}

@(private = "file")
render_sticky_rows :: proc(v: ^File_Tree_View, full: bool) {
	rows := v.layout.sticky
	dom.toggle_attribute(v.overlay, "hidden", len(rows) == 0)
	if len(rows) > 0 do dom.style_set_px(v.overlay_content, .Height, v.layout.sticky_height)
	for len(v.sticky) < len(rows) {
		r := row_element_create(v, .Sticky)
		append(&v.sticky, r)
		dom.append_child(v.overlay_content, r.el)
	}
	clear(&v.sticky_marks)
	for r, i in v.sticky {
		if i >= len(rows) {
			hide_row(r)
			continue
		}
		row := &rows[i].row
		if full || !r.mounted || r.index != row.index do row_element_update(v, r, row)
		show_row(r)
		dom.style_set_px(r.el, .Top, rows[i].top)
		// An outer folder covers the inner one that it pushes out.
		dom.style_set_number(r.el, .Z_Index, f64(len(rows) - i))
		append(&v.sticky_marks, Sticky_Mark{row.index, rows[i].top})
		mark_neighbor(r.el, "data-item-selected-above", row.is_selected && i > 0 && rows[i - 1].row.is_selected)
		mark_neighbor(r.el, "data-item-selected-below", row.is_selected && i + 1 < len(rows) && rows[i + 1].row.is_selected)
	}
}

// Selected rows that touch have no rounded corners between them.
@(private = "file")
mark_neighbor :: proc(el: ^dom.Element, name: string, value: bool) {dom.toggle_attribute(el, name, value)}

@(private = "file")
hide_row :: proc(r: ^Row_Element) {
	if !r.mounted do return
	r.mounted = false
	dom.set_attribute(r.el, "hidden", "")
}

@(private = "file")
show_row :: proc(r: ^Row_Element) {
	if r.mounted do return
	r.mounted = true
	dom.remove_attribute(r.el, "hidden")
}

@(private = "file")
Needed_Row :: struct {
	index:  int,
	parked: bool,
	row:    ^Visible_Row, // nil when the element already shows it
	r:      ^Row_Element,
}

// Assigns the rows of the window to elements. Rows that stay keep their element, so that focus, hover and pressed state survive.
@(private = "file")
render_flow_rows :: proc(v: ^File_Tree_View, full: bool) {
	a := view_arena(v)
	c := v.controller
	range := v.layout.window.range
	start, end := range.start_index, min(range.end_index, c.visible_count - 1)
	if start < 0 do end = -1
	needed := make([dynamic]Needed_Row, 0, max(0, end - start + 1) + 1, a)
	is_pinned :: proc(v: ^File_Tree_View, index: int) -> bool {
		for mark in v.sticky_marks do if mark.index == index do return true
		return false
	}
	focused_mounted := false
	for index in max(start, 0) ..= end {
		if is_pinned(v, index) do continue // its copy is above
		append(&needed, Needed_Row{index = index})
		focused_mounted ||= index == c.focused_index
	}
	// The focused row keeps the DOM focus while it is outside of the window.
	keep_focused := v.active_path == c.focused_path || v.restore_after_search || c.renaming_path == c.focused_path
	if c.focused_index >= 0 && !focused_mounted && c.focused_path != "" && keep_focused {
		append(&needed, Needed_Row{index = c.focused_index, parked = true})
	}

	for r in v.flow do r.claimed = false
	if full {
		// Indices may have changed: match by path.
		rows := file_tree_controller_get_visible_rows(c, max(start, 0), end, a) if end >= start && start >= 0 else nil
		for &n in needed {
			if n.parked {
				single := file_tree_controller_get_visible_rows(c, n.index, n.index, a)
				if len(single) > 0 do n.row = &single[0]
			} else if n.index - start < len(rows) do n.row = &rows[n.index - start]
			if n.row == nil do continue
			path := get_row_path(n.row)
			for r in v.flow do if r.mounted && !r.claimed && row_element_path(r) == path {
				n.r = r
				r.claimed = true
				break
			}
		}
	} else {
		for &n in needed do for r in v.flow do if r.mounted && !r.claimed && r.index == n.index {
			n.r = r
			r.claimed = true
			break
		}
		// Fetch only what comes in, in runs.
		for i := 0; i < len(needed); i += 1 {
			if needed[i].r != nil do continue
			j := i
			for j + 1 < len(needed) && needed[j + 1].r == nil && needed[j + 1].index == needed[j].index + 1 do j += 1
			rows := file_tree_controller_get_visible_rows(c, needed[i].index, needed[j].index, a)
			for k in i ..= j do if k - i < len(rows) do needed[k].row = &rows[k - i]
			i = j
		}
	}

	free := 0
	for &n in needed do if n.r == nil && n.row != nil {
		for free < len(v.flow) && v.flow[free].claimed do free += 1
		if free == len(v.flow) {
			r := row_element_create(v, .Flow)
			append(&v.flow, r)
			dom.append_child(v.group, r.el)
		}
		n.r = v.flow[free]
		n.r.claimed = true
	}
	for r in v.flow do if !r.claimed do hide_row(r)

	// Rows are placed relative to a fixed origin, so that those that stay do not move inside of the window. The origin follows
	// in large steps, which keeps the coordinates small.
	if full || math.abs(start - v.origin_index) > 256 do v.origin_index = max(start, 0)
	window := &v.layout.window
	dom.style_set_px(v.window, .Top, window.offset_top - v.layout.origin)
	dom.style_set_px(v.window, .Height, window.height)
	group_top := f64(v.origin_index - max(start, 0)) * v.item_height
	dom.style_set_px(v.group, .Top, group_top)
	for &n in needed {
		if n.r == nil do continue
		if n.row != nil do row_element_update(v, n.r, n.row)
		top := f64(n.index - v.origin_index) * v.item_height
		if n.parked && start >= 0 {
			if n.index < start do top = -v.item_height - group_top
			else if n.index > end do top = window.height - group_top
		}
		dom.style_set_px(n.r.el, .Top, top)
		if n.r.parked != n.parked {
			n.r.parked = n.parked
			set_or_remove_attribute(n.r.el, "data-item-parked", "true" if n.parked else "")
		}
		show_row(n.r)
		if full || n.row != nil {
			selected := n.row.is_selected
			mark_neighbor(n.r.el, "data-item-selected-above", selected && !n.parked && is_selected_at(v, n.index - 1))
			mark_neighbor(n.r.el, "data-item-selected-below", selected && !n.parked && is_selected_at(v, n.index + 1))
		}
	}
}

@(private = "file")
is_selected_at :: proc(v: ^File_Tree_View, index: int) -> bool {
	if index < 0 || index >= v.controller.visible_count do return false
	rows := file_tree_controller_get_visible_rows(v.controller, index, index, view_arena(v))
	return len(rows) > 0 && rows[0].is_selected
}

// Centered in the visible part of the space that is reserved for the rest of a stream.
@(private = "file")
render_gap :: proc(v: ^File_Tree_View) {
	visible := v.layout.visible
	first := max(v.controller.visible_count, visible.start_index)
	show_gap := v.estimated_rows > 0 && visible.end_index >= first
	if show_gap && v.gap == nil {
		v.gap = dom.append_child(v.window, dom.create_element(v.doc, "div"))
		dom.set_attribute(v.gap, "data-file-tree-stream-gap", "")
		dom.set_attribute(v.gap, "role", "status")
	}
	if v.gap == nil do return
	dom.toggle_attribute(v.gap, "hidden", !show_gap)
	if !show_gap do return
	dom.set_text_utf8(v.gap, v.labels.folder_loading)
	dom.style_set_px(v.gap, .Top, (f64(first + visible.end_index) / 2 - f64(v.layout.window.start_index)) * v.item_height)
}

@(private = "file")
render_state :: proc(v: ^File_Tree_View) {
	c := v.controller
	ring := v.menu.path if v.menu.open else c.focused_path if c.search_open || v.active_path == c.focused_path else ""
	hover := v.menu.path if v.menu.open else v.hover_path
	target := view_drop_target(v)
	dom.toggle_attribute(v.scroll, "data-file-tree-drop-root", target.kind == .Root)
	// The indent guide of the folder that contains the focused row is highlighted.
	guide, guide_depth := "", -1
	if c.focused_index >= 0 {
		rows := file_tree_controller_get_visible_rows(c, c.focused_index, c.focused_index, view_arena(v))
		if len(rows) > 0 && len(rows[0].ancestor_paths) > 0 {
			guide_depth = len(rows[0].ancestor_paths) - 1
			guide = rows[0].ancestor_paths[guide_depth]
		}
	}
	for r in v.flow do if r.mounted do row_element_update_state(v, r, ring, hover, guide, guide_depth)
	for r in v.sticky do if r.mounted do row_element_update_state(v, r, ring, hover, guide, guide_depth)
}

@(private = "file")
render_search :: proc(v: ^File_Tree_View) {
	if v.search_input == nil do return
	c := v.controller
	dom.set_aria_bool(v.search_container, "data-open", c.search_open)
	// The controller keeps a normalized query; the user's text stays as typed.
	typed := base.utf16_to_string(dom.control_value(v.search_input), context.temp_allocator)
	if normalize_search_query(typed, context.temp_allocator) != c.search_value || !c.search_open {
		sync_input_value(v.search_input, c.search_value)
	}
	set_or_remove_attribute(v.search_input, "data-file-tree-search-input-fake-focus", "true" if v.fake_search_focus else "")
	set_or_remove_attribute(v.search_input, "aria-activedescendant", v.focused_row_id if c.search_open && c.focused_path != "" else "")
}

// Rows by element ------------------------------------------------------------------------------------------------------

// The row around a node of this tree, or nil.
@(private)
row_from_node :: proc(v: ^File_Tree_View, node: ^dom.Node) -> ^Row_Element {
	for n := node; n != nil && n != v.root; n = n.parent {
		if n.parent == v.group || n.parent == v.overlay_content do return cast(^Row_Element)n.user_data
	}
	return nil
}

// The element the user sees for a path: a sticky copy, or the row unless it is parked.
@(private)
get_anchor_row :: proc(v: ^File_Tree_View, path: string) -> ^Row_Element {
	if path == "" do return nil
	for r in v.sticky do if r.mounted && row_element_path(r) == path do return r
	r := get_flow_row(v, path)
	return r if r != nil && !r.parked else nil
}

@(private)
get_flow_row :: proc(v: ^File_Tree_View, path: string) -> ^Row_Element {
	if path == "" do return nil
	for r in v.flow do if r.mounted && row_element_path(r) == path do return r
	return nil
}

@(private)
is_sticky_path :: proc(v: ^File_Tree_View, path: string) -> bool {
	if path != "" do for r in v.sticky do if r.mounted && row_element_path(r) == path do return true
	return false
}

// The current row that an element shows, for hooks and menus. Temp allocator.
@(private)
fetch_row :: proc(v: ^File_Tree_View, path: string) -> (row: ^Visible_Row, ok: bool) {
	index := visible_index_of(v.controller, path)
	if index < 0 do return
	rows := file_tree_controller_get_visible_rows(v.controller, index, index, context.temp_allocator)
	if len(rows) == 0 || get_row_path(&rows[0]) != path do return
	return &rows[0], true
}

// Path of the row that contains a node, e.g. the target of an event, or "". Borrowed until the tree renders again.
file_tree_view_path_of :: proc(v: ^File_Tree_View, node: ^dom.Node) -> string {
	r := row_from_node(v, node)
	return row_element_path(r) if r != nil else ""
}

// The element that shows a row now, or nil. It will show other rows later.
file_tree_view_row_element :: proc(v: ^File_Tree_View, path: string) -> ^dom.Element {
	r := get_anchor_row(v, path)
	return r.el if r != nil else nil
}
