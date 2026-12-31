// The editor groups of a window on their grid: opening to the side, closing with questions, moving editors between groups, files that
// move or change their name, and the state that comes back in the next session.
// Behaviour follows vscode/src/vs/workbench/{browser/parts/editor/editorPart.ts,services/editor/browser/editorService.ts,
// services/workingCopy/electron-browser/workingCopyBackupTracker.ts} (MIT), without auxiliary windows and modal editors.
package workbench

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import "hc:platform_ui"

@(private)
VIEW_STATE_LIMIT :: 200
@(private = "file")
STATE_KEY :: "editorpart.state"
@(private = "file")
VIEW_STATES_KEY :: "editorpart.viewStates"

@(private = "file")
View_State_Entry :: struct {
	key:   string, // owned
	state: base.Js_Value, // owned
}

Editors :: struct {
	w:              ^Workbench,
	menu_keys:      [dynamic]^platform.Context_Key_Service, // owned; of tab menus
	element:        ^dom.Element, // .part.editor
	files:          ^Text_Files,
	resolver:       ^Text_Resolver,
	bulk_edits:     ^Bulk_Edits,
	grid:           ^Grid,
	groups:         [dynamic]^Editor_Group, // in the order of creation
	mru:            [dynamic]^Editor_Group,
	active:         ^Editor_Group,
	last_group_id:  int,
	creating_keys:  ^platform.Context_Key_Service, // the scope for the pane that is being made
	view_states:    [dynamic]View_State_Entry, // the newest last
	closed:         [dynamic]Closed_Editor, // the last one last
	history:        Editor_History,
	status:         Editor_Status,
	drag:           Editor_Drag,
	closings:       [dynamic]^Closing, // waiting for an answer
	compare_with:   Maybe(base.Uri), // owned; "Select for Compare"
	show_tabs:      Maybe(string), // owned; wins over the setting
	centered:       bool,
	keep_groups:    bool, // do not remove a group that has no editors for a moment
	restoring:      bool,
	destroyed:      bool,
	width, height:  f64,
	save_timer:     base.Timer,
	dirty_timer:    base.Timer,
	store:          base.Disposable_Store,
}

// For the files of the editor area and for features that need more than w.editors offers.
editors_of :: proc(w: ^Workbench) -> ^Editors {return cast(^Editors)w.editors.data}

// For callbacks that may come after the window has gone: they keep its id. nil = gone.
@(private)
editors_in :: proc(window: int) -> ^Editors {
	w := application_get_window(window)
	if w == nil || w.editors.data == nil do return nil
	s := editors_of(w)
	return s if !s.destroyed else nil
}

// Call once at startup, before the first window opens.
register_editors :: proc() {
	register_builtin_panes()
	register_builtin_inputs()
	register_editor_settings()
	register_editor_commands()
	register_editor_area({nil, proc(_: rawptr, w: ^Workbench) -> Editor_Area {return editors_create(w)}})
	register_close_participant({id = "workbench.editors", before_close = before_close, will_close = will_close})
}

@(private = "file")
editors_create :: proc(w: ^Workbench) -> Editor_Area {
	s := sh_new(Editors)
	h := sh_heap()
	s.w = w
	s.groups.allocator, s.mru.allocator, s.view_states.allocator, s.closed.allocator, s.closings.allocator, s.store.items.allocator = h, h, h, h, h, h
	w.editors.data = s // for editors_of, already while the parts below are made
	s.element = sh_element(w.doc, "part editor")
	dom.set_attribute(s.element, "role", "main")
	folder := strings.concatenate({w.app.paths.backups, "/", workspace_id_of(w.workspace_info.target, context.temp_allocator)}, context.temp_allocator)
	s.files = text_files_create(w, folder)
	s.resolver = text_resolver_create(w, s.files)
	s.bulk_edits = bulk_edits_create(w, s.files, s.resolver)
	platform.services_set(w.services, s.files)
	register_builtin_save_participants(s.files, &s.store)
	base.store_add(&s.store, register_saved_file_provider(s.files))
	s.grid = grid_create(w.doc, "var(--vscode-surface-border, var(--vscode-editorGroup-border))")
	dom.append_child(s.element, s.grid.element)
	base.store_add(&s.store, base.subscribe(&s.grid.on_did_sash_reset, s, proc(data: rawptr, location: []int) {
		grid_distribute_at_sash((cast(^Editors)data).grid, location)
	}))
	base.store_add(&s.store, base.subscribe(&s.grid.on_did_change, s, proc(data: rawptr, _: struct{}) {
		s := cast(^Editors)data
		base.fire(&s.w.editors.on_did_change_size_limits, struct{}{})
	}))
	area := Editor_Area {
		data                 = s,
		element              = s.element,
		minimum_size         = proc(data: rawptr) -> (width, height: f64) {
			size := grid_minimum_size((cast(^Editors)data).grid)
			return size.width, size.height
		},
		layout               = proc(data: rawptr, width, height: f64) {
			s := cast(^Editors)data
			s.width, s.height = width, height
			area_layout(s)
		},
		focus                = proc(data: rawptr) {group_focus((cast(^Editors)data).active)},
		restore              = area_restore,
		save_state           = proc(data: rawptr) {area_save(cast(^Editors)data)},
		active_input         = proc(data: rawptr) -> ^Editor_Input {
			g := (cast(^Editors)data).active
			return g.active.input if g != nil && g.active != nil else nil
		},
		active_pane          = proc(data: rawptr) -> ^Editor_Pane {
			g := (cast(^Editors)data).active
			return g.pane if g != nil else nil
		},
		active_code_editor   = proc(data: rawptr) -> ^eb.Code_Editor {return group_code_editor((cast(^Editors)data).active)},
		visible_inputs       = proc(data: rawptr, allocator := context.allocator) -> []^Editor_Input {
			out := make([dynamic]^Editor_Input, allocator)
			for g in (cast(^Editors)data).groups do if g.active != nil do append(&out, g.active.input)
			return out[:]
		},
		all_inputs           = proc(data: rawptr, allocator := context.allocator) -> []^Editor_Input {
			out := make([dynamic]^Editor_Input, allocator)
			for g in (cast(^Editors)data).groups do for e in g.list do append(&out, e.input)
			return out[:]
		},
		group_count          = proc(data: rawptr) -> int {return len((cast(^Editors)data).groups)},
		open                 = area_open,
		open_input           = area_open_input,
		close_input          = proc(data: rawptr, input: ^Editor_Input) -> ^base.Promise(Editor_Close_Result) {
			s := cast(^Editors)data
			list := make([dynamic]^Open_Editor, context.temp_allocator)
			for g in s.groups do for e in g.list do if editor_input_matches(e.input, input) do append(&list, e)
			return area_close(s, list[:])
		},
		close_all            = proc(data: rawptr) -> ^base.Promise(Editor_Close_Result) {
			s := cast(^Editors)data
			list := make([dynamic]^Open_Editor, context.temp_allocator)
			for g in s.groups do append(&list, ..g.list[:])
			return area_close(s, list[:])
		},
		dirty_count          = proc(data: rawptr) -> int {
			count := 0
			for input in dirty_inputs(cast(^Editors)data) do if .Scratchpad not_in input.capabilities do count += 1
			return count
		},
		save_all             = proc(data: rawptr, include_untitled: bool) -> ^base.Promise(bool) {
			s := cast(^Editors)data
			list := make([dynamic]^Editor_Input, context.temp_allocator)
			for input in dirty_inputs(s) do if include_untitled || .Untitled not_in input.capabilities do append(&list, input)
			return save_inputs(s, list[:], {}, false)
		},
		set_show_tabs        = proc(data: rawptr, mode: Maybe(string)) {
			s := cast(^Editors)data
			if old, ok := s.show_tabs.?; ok do sh_drop(old)
			s.show_tabs = nil
			if m, ok := mode.?; ok do s.show_tabs = sh_clone(m)
			for g in s.groups {
				tabs_update(g.tabs)
				group_relayout(g)
			}
		},
		set_centered         = proc(data: rawptr, centered: bool) {
			s := cast(^Editors)data
			s.centered = centered
			area_layout(s)
			area_schedule_save(s)
		},
		is_centered          = proc(data: rawptr) -> bool {return (cast(^Editors)data).centered},
		destroy              = area_destroy,
	}
	history_init(&s.history, s)

	first := group_create(s)
	grid_add_first_view(s.grid, &first.item)
	area_activate(s, first)

	files := s.files
	base.store_add(&s.store, base.subscribe(&files.on_did_change_dirty, s, proc(data: rawptr, f: ^Text_File) {
		s := cast(^Editors)data
		area_dirty_changed(s)
		if f.dirty && s.dirty_timer == 0 do s.dirty_timer = base.set_timeout(800, s, show_hidden_dirty_files)
	}))
	base.store_add(&s.store, base.subscribe(&files.on_did_change_state, s, proc(data: rawptr, f: ^Text_File) {
		s := cast(^Editors)data
		if f.orphaned && !f.dirty && sh_bool(s.w, "workbench.editor.closeOnFileDelete") do base.set_timeout(0, s, close_deleted_files)
	}))
	base.store_add(&s.store, base.subscribe(&files.on_did_save_as, s, on_saved_as))
	base.store_add(&s.store, base.subscribe(&w.services.files.on_did_run_operation, s, on_file_operation))
	base.store_add(&s.store, base.subscribe(&w.services.configuration.on_did_change_configuration, s, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		s := cast(^Editors)data
		if !sh_affects(e, "workbench.editor", "breadcrumbs", "workbench.tips", "workbench.editorAssociations") do return
		for g in s.groups {
			tabs_configuration_changed(g.tabs)
			editor_breadcrumbs_update(g.crumbs)
			group_update_watermark(g)
			group_relayout(g)
		}
	}))
	if the_application != nil && the_application.themes != nil do base.store_add(&s.store, base.subscribe(&the_application.themes.on_did_change_icons, s, proc(data: rawptr, _: struct{}) {
		for g in (cast(^Editors)data).groups {
			tabs_update(g.tabs)
			editor_breadcrumbs_icons_changed(g.crumbs)
		}
	}))
	base.store_add(&s.store, base.subscribe(&w.services.keybindings.on_did_update_keybindings, s, proc(data: rawptr, _: struct{}) {
		for g in (cast(^Editors)data).groups do group_update_watermark(g)
	}))
	code_editors := w.editor_services.code_editors
	code_editors.active_data = s
	code_editors.active_code_editor = proc(data: rawptr) -> ^eb.Code_Editor {return group_code_editor((cast(^Editors)data).active)}
	base.store_add(&s.store, eb.code_editor_service_register_code_editor_open_handler(code_editors, {s, open_code_editor}))
	platform.opener_service_set_editor_opener(w.services.opener, {s, open_from_link})
	return area
}

@(private = "file")
area_destroy :: proc(data: rawptr) {
	s := cast(^Editors)data
	s.destroyed = true
	w := s.w
	base.clear_timeout(s.save_timer)
	base.clear_timeout(s.dirty_timer)
	w.editor_services.code_editors.active_code_editor = nil
	platform.opener_service_set_editor_opener(w.services.opener, {})
	if len(s.menu_keys) > 0 do platform_ui.context_view_service_hide(w.ui.context_views)
	for keys in s.menu_keys do platform.context_key_service_destroy(keys)
	delete(s.menu_keys)
	editor_status_destroy(&s.status)
	base.store_destroy(&s.store)
	grid_destroy(s.grid) // does not own the views
	s.active = nil
	for len(s.groups) > 0 do group_destroy(s.groups[len(s.groups) - 1])
	history_destroy(&s.history)
	for c in s.closed do closed_editor_free(c)
	delete(s.closed)
	for v in s.view_states {
		sh_drop(v.key)
		base.js_value_destroy(v.state, sh_heap())
	}
	delete(s.view_states)
	delete(s.closings)
	delete(s.groups)
	delete(s.mru)
	if uri, ok := s.compare_with.?; ok do base.uri_destroy(uri, sh_heap())
	if mode, ok := s.show_tabs.?; ok do sh_drop(mode)
	drag_clear_editor(&s.drag)
	bulk_edits_destroy(s.bulk_edits)
	text_resolver_destroy(s.resolver)
	platform.services_set(w.services, (^Text_Files)(nil))
	text_files_destroy(s.files)
	sh_release(&s.element)
	sh_free_later(s)
}

@(private = "file")
CENTERED_WIDTH :: 1000.0

@(private)
area_layout :: proc(s: ^Editors) {
	if s.width <= 0 || s.height <= 0 do return
	width, left := s.width, 0.0
	if s.centered && (len(s.groups) == 1 || !sh_bool(s.w, "workbench.editor.centeredLayoutAutoResize", true)) && s.width > CENTERED_WIDTH {
		width = CENTERED_WIDTH if !sh_bool(s.w, "workbench.editor.centeredLayoutFixedWidth") else min(s.width, 900)
		left = (s.width - width) / 2
	}
	dom.style_set_px(s.grid.element, .Margin_Left, left)
	grid_layout(s.grid, width, s.height)
}

// ---------------------------------------------------------------------------------------------------------------------
// Groups

@(private)
area_has_group :: proc(s: ^Editors, g: ^Editor_Group) -> bool {return slice.contains(s.groups[:], g)}

@(private)
area_group_by_id :: proc(s: ^Editors, id: int) -> ^Editor_Group {
	for g in s.groups do if g.id == id do return g
	return nil
}

// As on the screen: from the left to the right, then from the top to the bottom. In the temp allocator.
area_groups_in_order :: proc(s: ^Editors) -> []^Editor_Group {
	views := grid_views(s.grid)
	out := make([]^Editor_Group, len(views), context.temp_allocator)
	for v, i in views do out[i] = cast(^Editor_Group)v.data
	return out
}

area_activate :: proc(s: ^Editors, g: ^Editor_Group) {
	if s.active == g || g.closing do return
	old := s.active
	s.active = g
	for other, i in s.mru do if other == g {
		ordered_remove(&s.mru, i)
		break
	}
	inject_at(&s.mru, 0, g)
	for other in s.groups {
		dom.toggle_class(other.element, "active", other == g)
		dom.toggle_class(other.element, "inactive", other != g)
	}
	if old != nil do tabs_update(old.tabs)
	tabs_update(g.tabs)
	group_update_keys(g)
	if old != nil do area_active_changed(g)
	area_schedule_save(s)
}

area_add_group :: proc(s: ^Editors, reference: ^Editor_Group, direction: Grid_Direction, activate := false) -> ^Editor_Group {
	if grid_has_maximized_view(s.grid) do grid_exit_maximized(s.grid)
	g := group_create(s)
	sizing: Grid_Sizing
	switch sh_string(s.w, "workbench.editor.splitSizing", "auto") {
	case "split": sizing = Grid_Sizing_Split{}
	case "distribute": sizing = Grid_Sizing_Distribute{}
	case: sizing = Grid_Sizing_Auto{}
	}
	grid_add_view(s.grid, &g.item, sizing, &reference.item, direction)
	dom.add_class(g.element, "inactive")
	groups_changed(s)
	if activate do area_activate(s, g)
	return g
}

// The editors of the group must have been closed or moved.
area_remove_group :: proc(s: ^Editors, g: ^Editor_Group) {
	if len(s.groups) < 2 || !area_has_group(s, g) do return
	had_focus := group_has_focus(g)
	g.closing = true
	if s.active == g {
		s.active = nil
		next := s.mru[1] if s.mru[0] == g else s.mru[0]
		area_activate(s, next)
		if had_focus do group_focus(next)
	}
	grid_remove_view(s.grid, &g.item, Grid_Sizing_Distribute{} if sh_string(s.w, "workbench.editor.splitSizing", "auto") != "split" else nil)
	group_destroy(g)
	groups_changed(s)
	area_active_changed(s.active)
}

@(private = "file")
groups_changed :: proc(s: ^Editors) {
	keys := s.w.services.context_keys
	dom.toggle_class(s.element, "several-groups", len(s.groups) > 1)
	set_context(keys, "multipleEditorGroups", len(s.groups) > 1)
	set_context(keys, "editorPartMultipleEditorGroups", len(s.groups) > 1)
	area_layout(s)
	base.fire(&s.w.editors.on_did_change_size_limits, struct{}{})
	area_schedule_save(s)
}

area_side_direction :: proc(s: ^Editors) -> Grid_Direction {
	return .Down if sh_string(s.w, "workbench.editor.openSideBySideDirection", "right") == "down" else .Right
}

// The next group in the preferred direction, made if there is none.
area_side_group :: proc(s: ^Editors) -> ^Editor_Group {
	direction := area_side_direction(s)
	neighbors := grid_neighbors(s.grid, &s.active.item, direction)
	if len(neighbors) > 0 {
		for g in s.mru do for n in neighbors do if n.data == g && !g.locked do return g
	}
	return area_add_group(s, s.active, direction)
}

area_neighbor :: proc(s: ^Editors, g: ^Editor_Group, direction: Grid_Direction) -> ^Editor_Group {
	neighbors := grid_neighbors(s.grid, &g.item, direction)
	for other in s.mru do for n in neighbors do if n.data == other do return other
	return nil
}

// Shows the editor in another group as well, or moves it there.
area_transfer :: proc(s: ^Editors, e: ^Open_Editor, target: ^Editor_Group, copy: bool, index: Maybe(int) = nil, focus := true) {
	source := e.group
	if source == target {
		if i, ok := index.?; ok do group_move_within(source, e, i)
		return
	}
	input := editor_input_retain(e.input)
	defer editor_input_release(input)
	if source.active == e {
		group_save_view_state(source)
		if state := area_view_state(s, source, input); state != nil do area_store_view_state(s, target, input, base.js_value_clone(state, sh_heap()))
	}
	shown := input
	if copy && input.copy != nil do shown = input.copy(input)
	else do editor_input_retain(input)
	defer editor_input_release(shown)
	sticky := group_is_sticky(source, e) && !copy
	pinned := group_is_pinned(source, e)
	base.promise_release(group_open(target, shown, {pinned = pinned, sticky = sticky, index = index, preserve_focus = !focus}))
	if !copy && group_index_of(source, e) >= 0 do group_remove(source, e, false)
}

// Moves all editors into the other group and removes this one.
area_merge :: proc(s: ^Editors, source, target: ^Editor_Group) {
	if source == target do return
	s.keep_groups = true
	list := slice.clone(source.list[:], context.temp_allocator)
	active := source.active
	for e in list {
		if group_find(target, e.input) != nil {
			if e != active do group_remove(source, e, false)
			continue
		}
		base.promise_release(group_open(target, e.input, {pinned = group_is_pinned(source, e), sticky = group_is_sticky(source, e), inactive = e != active, preserve_focus = true}))
	}
	if active != nil do if e := group_find(target, active.input); e != nil do base.promise_release(group_show(target, e, {preserve_focus = true}))
	s.keep_groups = false
	area_remove_group(s, source)
}

@(private)
group_code_editor :: proc(g: ^Editor_Group) -> ^eb.Code_Editor {
	if g == nil || g.pane == nil || g.active == nil || g.pane.get_code_editor == nil || dom.has_class(g.element, "has-notice") do return nil
	return g.pane.get_code_editor(g.pane)
}

// ---------------------------------------------------------------------------------------------------------------------
// Events from the groups

@(private)
area_active_changed :: proc(g: ^Editor_Group) {
	s := g.area
	if s.destroyed || g.closing do return
	editor_breadcrumbs_update(g.crumbs)
	for other, i in area_groups_in_order(s) {
		if other.active == nil do dom.set_attribute(other.element, "aria-label", fmt.tprintf("Editor Group %d (empty)", i + 1))
		else do dom.remove_attribute(other.element, "aria-label")
	}
	base.fire(&s.w.editors.on_did_visible_editors_change, struct{}{})
	if g != s.active do return
	set_context(s.w.services.context_keys, "editorIsOpen", g.active != nil)
	set_context(s.w.services.context_keys, "activeEditorGroupIndex", f64(max(0, index_in(area_groups_in_order(s), g)) + 1))
	editor_status_update(s)
	base.fire(&s.w.editors.on_did_active_editor_change, struct{}{})
}

@(private = "file")
index_in :: proc(groups: []^Editor_Group, g: ^Editor_Group) -> int {
	for other, i in groups do if other == g do return i
	return -1
}

// The pane shows its input now.
@(private)
area_pane_ready :: proc(g: ^Editor_Group) {
	s := g.area
	if s.destroyed || g.closing do return
	editor_breadcrumbs_update(g.crumbs)
	base.fire(&s.w.editors.on_did_visible_editors_change, struct{}{})
	if g != s.active do return
	editor_status_update(s)
	history_editor_shown(&s.history, g)
	base.fire(&s.w.editors.on_did_active_editor_change, struct{}{})
}

@(private)
area_selection_changed :: proc(g: ^Editor_Group) {
	if g != g.area.active do return
	history_selection_changed(&g.area.history, g)
}

@(private)
area_active_label_changed :: proc(g: ^Editor_Group) {
	editor_breadcrumbs_update(g.crumbs)
	if g == g.area.active do editor_status_update(g.area)
}

@(private)
area_dirty_changed :: proc(s: ^Editors) {
	if !s.destroyed do base.fire(&s.w.editors.on_did_change_dirty, struct{}{})
}

// ---- view states ----

@(private = "file")
view_state_key :: proc(g: ^Editor_Group, input: ^Editor_Input) -> string {
	uri, ok := input.resource.?
	if !ok do return ""
	return fmt.tprintf("%d|%s|%s", g.id, input.type_id, base.uri_to_string(uri, false, context.temp_allocator))
}

// Takes over the state.
@(private)
area_store_view_state :: proc(s: ^Editors, g: ^Editor_Group, input: ^Editor_Input, state: base.Js_Value) {
	key := view_state_key(g, input)
	if key == "" || state == nil {
		base.js_value_destroy(state, sh_heap())
		return
	}
	for v, i in s.view_states do if v.key == key {
		entry := v
		base.js_value_destroy(entry.state, sh_heap())
		entry.state = state
		ordered_remove(&s.view_states, i)
		append(&s.view_states, entry)
		return
	}
	append(&s.view_states, View_State_Entry{sh_clone(key), state})
	if len(s.view_states) > VIEW_STATE_LIMIT {
		sh_drop(s.view_states[0].key)
		base.js_value_destroy(s.view_states[0].state, sh_heap())
		ordered_remove(&s.view_states, 0)
	}
}

// The state in this group or, with the setting workbench.editor.sharedViewState, the newest in any. Borrowed.
@(private)
area_view_state :: proc(s: ^Editors, g: ^Editor_Group, input: ^Editor_Input) -> base.Js_Value {
	key := view_state_key(g, input)
	if key == "" do return nil
	shared := sh_bool(s.w, "workbench.editor.sharedViewState")
	tail := key[strings.index_byte(key, '|'):]
	#reverse for v in s.view_states do if v.key == key || (shared && strings.has_suffix(v.key, tail)) do return v.state
	return nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Opening

@(private = "file")
area_open :: proc(data: rawptr, untyped: platform.Untyped_Editor_Input, target: Open_Editor_Target) -> ^base.Promise(^Editor_Pane) {
	s := cast(^Editors)data
	input := input_for_untyped(s.w, untyped)
	if input == nil {
		label := base.uri_to_string(untyped.resource.? or_else {}, true, context.temp_allocator)
		sh_report(s.w, base.error_format(.Error, "Unable to open '%s'", label, allocator = context.temp_allocator))
		return base.promise_resolved((^Editor_Pane)(nil))
	}
	defer editor_input_release(input)
	return area_open_input(s, input, untyped.options, target)
}

@(private = "file")
area_open_input :: proc(data: rawptr, input: ^Editor_Input, options: platform.Text_Editor_Options, target: Open_Editor_Target) -> ^base.Promise(^Editor_Pane) {
	s := cast(^Editors)data
	group := s.active
	if target == .Side_Group {
		if .Singleton in input.capabilities do for g in s.groups do if group_find(g, input) != nil do return group_open(g, input, options)
		return group_open(area_side_group(s), input, options)
	}
	reveal_opened := options.reveal_if_opened || .Singleton in input.capabilities || sh_bool(s.w, "workbench.editor.revealIfOpen")
	if group_find(group, input) == nil && (reveal_opened || options.reveal_if_visible) {
		for g in s.mru do if g.active != nil && editor_input_matches(g.active.input, input) do return group_open(g, input, options)
		if reveal_opened do for g in s.mru do if group_find(g, input) != nil do return group_open(g, input, options)
	}
	if group.locked && group_find(group, input) == nil {
		found: ^Editor_Group
		for g in s.mru do if !g.locked {
			found = g
			break
		}
		group = found if found != nil else area_add_group(s, group, area_side_direction(s))
	}
	return group_open(group, input, options)
}

// For go to definition, references and the like.
@(private = "file")
open_code_editor :: proc(data: rawptr, input: eb.Text_Resource_Editor_Input, source: ^eb.Code_Editor, side_by_side, modal: bool) -> ^base.Promise(^eb.Code_Editor) {
	s := cast(^Editors)data
	if !text_files_can_open(s.files, input.resource) do return nil
	p := area_open(s, {resource = input.resource, options = input.options^ if input.options != nil else {}}, .Side_Group if side_by_side else .Active_Group)
	defer base.promise_release(p)
	result := base.promise_create(^eb.Code_Editor)
	_ = base.promise_then(p, base.promise_retain(result), proc(data: rawptr, pane: ^Editor_Pane, err: base.Error) {
		r := cast(^base.Promise(^eb.Code_Editor))data
		editor: ^eb.Code_Editor
		if pane != nil && pane.get_code_editor != nil do editor = pane.get_code_editor(pane)
		base.promise_resolve(r, editor)
		base.promise_release(r)
	}, proc(data: rawptr) {base.promise_release(cast(^base.Promise(^eb.Code_Editor))data)})
	return result
}

// Links to files, with a line and column in the fragment: "file:///a/b.odin#L10,4".
@(private = "file")
open_from_link :: proc(data: rawptr, target: platform.Open_Target, options: platform.Open_Options) -> ^base.Promise(bool) {
	s := cast(^Editors)data
	uri: base.Uri
	switch t in target {
	case base.Uri: uri = t
	case string:
		ok: bool
		uri, ok = base.uri_parse(t, allocator = context.temp_allocator)
		if !ok do return base.promise_resolved(false)
	}
	if !text_files_can_open(s.files, uri) do return base.promise_resolved(false)
	opts: platform.Text_Editor_Options
	if options.editor_options != nil do opts = options.editor_options^
	selection, rest := platform.extract_selection(uri)
	uri = rest
	if opts.selection == nil do opts.selection = selection
	if options.from_user_gesture do opts.source = .User
	p := area_open(s, {resource = uri, options = opts}, .Side_Group if options.open_to_side else .Active_Group)
	defer base.promise_release(p)
	result := base.promise_create(bool)
	_ = base.promise_then(p, base.promise_retain(result), proc(data: rawptr, _: ^Editor_Pane, err: base.Error) {
		r := cast(^base.Promise(bool))data
		base.promise_resolve(r, err == nil)
		base.promise_release(r)
	}, proc(data: rawptr) {base.promise_release(cast(^base.Promise(bool))data)})
	return result
}

// ---------------------------------------------------------------------------------------------------------------------
// Dirty editors

// Each dirty input once. In the temp allocator.
@(private)
dirty_inputs :: proc(s: ^Editors) -> []^Editor_Input {
	out := make([dynamic]^Editor_Input, context.temp_allocator)
	for g in s.groups do outer: for e in g.list {
		if !editor_input_is_dirty(e.input) do continue
		f := text_file_of_input(e.input)
		for other, i in out {
			if other == e.input || editor_input_matches(other, e.input) do continue outer
			if f != nil && text_file_of_input(other) == f {
				if e.input.type_id == TEXT_FILE_INPUT do out[i] = e.input // rather than a diff of the same file
				continue outer
			}
		}
		append(&out, e.input)
	}
	return out[:]
}

// A changed document must be visible somewhere: bulk edits and backups change files without an editor.
@(private = "file")
show_hidden_dirty_files :: proc(data: rawptr) {
	s := cast(^Editors)data
	s.dirty_timer = 0
	if s.restoring {
		s.dirty_timer = base.set_timeout(800, s, show_hidden_dirty_files)
		return
	}
	hidden := make([dynamic]^Text_File, context.temp_allocator)
	for f in s.files.list do if f.dirty && !is_file_open(s, f) do append(&hidden, f)
	for f in hidden {
		input := file_input_create(s.w, f.resource)
		base.promise_release(group_open(s.active, input, {pinned = true, inactive = true, preserve_focus = true}))
		editor_input_release(input)
	}
}

@(private = "file")
is_file_open :: proc(s: ^Editors, f: ^Text_File) -> bool {
	for g in s.groups do for e in g.list do if text_file_of_input(e.input) == f do return true
	return false
}

@(private = "file")
close_deleted_files :: proc(data: rawptr) {
	s := cast(^Editors)data
	if s.destroyed do return
	list := make([dynamic]^Open_Editor, context.temp_allocator)
	for g in s.groups do for e in g.list do if f := text_file_of_input(e.input); f != nil && f.orphaned && !f.dirty do append(&list, e)
	for e in list do group_remove(e.group, e)
}

// ---- saving several ----

@(private = "file")
Save_Many :: struct {
	window:  int,
	inputs:  []^Editor_Input, // references
	next:    int,
	options: Editor_Save_Options,
	as:      bool,
	ok:      bool,
	promise: ^base.Promise(bool),
}

// One after the other, because each may ask for a name. Resolves with false when one failed or was cancelled.
@(private)
save_inputs :: proc(s: ^Editors, inputs: []^Editor_Input, options: Editor_Save_Options, as: bool) -> ^base.Promise(bool) {
	m := sh_new(Save_Many)
	m^ = {window = s.w.id, inputs = slice.clone(inputs, sh_heap()), options = options, as = as, ok = true, promise = base.promise_create(bool)}
	for i in m.inputs do editor_input_retain(i)
	result := base.promise_retain(m.promise)
	save_many_next(m)
	return result
}

@(private = "file")
save_many_next :: proc(m: ^Save_Many) {
	for m.next < len(m.inputs) {
		s := editors_in(m.window)
		if s == nil { // what was not saved is in the backups
			m.ok = false
			break
		}
		input := m.inputs[m.next]
		m.next += 1
		save := input.save_as if m.as else input.save
		if save == nil do continue
		if m.as || .Untitled in input.capabilities {
			// The user should see what the dialog is about
			outer: for g in s.groups do for e in g.list do if e.input == input && g.active != e {
				base.promise_release(group_show(g, e))
				break outer
			}
		}
		p := save(input, m.options)
		defer base.promise_release(p)
		_ = base.promise_then(p, m, proc(data: rawptr, shown: ^Editor_Input, err: base.Error) {
			m := cast(^Save_Many)data
			if s := editors_in(m.window); s != nil && err != nil do sh_report(s.w, err)
			if err != nil || shown == nil do m.ok = false
			save_many_next(m)
		}, proc(data: rawptr) {
			m := cast(^Save_Many)data
			m.ok = false
			save_many_next(m)
		})
		return
	}
	for i in m.inputs do editor_input_release(i)
	delete(m.inputs, sh_heap())
	base.promise_resolve(m.promise, m.ok)
	base.promise_release(m.promise)
	free(m, sh_heap())
}

@(private = "file")
Revert_Many :: struct {
	inputs:  []^Editor_Input, // references
	next:    int,
	promise: ^base.Promise(struct{}),
}

// For editors that close without saving. What cannot be read from the disk forgets its changes at least.
@(private = "file")
revert_inputs :: proc(inputs: []^Editor_Input) -> ^base.Promise(struct{}) {
	next :: proc(m: ^Revert_Many) {
		for m.next < len(m.inputs) {
			input := m.inputs[m.next]
			if input.revert == nil || !editor_input_is_dirty(input) {
				m.next += 1
				continue
			}
			p := input.revert(input, {})
			defer base.promise_release(p)
			_ = base.promise_then(p, m, proc(data: rawptr, _: struct{}, _: base.Error) {
				m := cast(^Revert_Many)data
				i := m.inputs[m.next]
				if editor_input_is_dirty(i) do base.promise_release(i.revert(i, {soft = true}))
				m.next += 1
				next(m)
			}, proc(data: rawptr) {
				m := cast(^Revert_Many)data
				m.next += 1
				next(m)
			})
			return
		}
		for i in m.inputs do editor_input_release(i)
		delete(m.inputs, sh_heap())
		base.promise_resolve(m.promise, struct{}{})
		base.promise_release(m.promise)
		free(m, sh_heap())
	}
	m := sh_new(Revert_Many)
	m.inputs, m.promise = slice.clone(inputs, sh_heap()), base.promise_create(struct{})
	for i in m.inputs do editor_input_retain(i)
	result := base.promise_retain(m.promise)
	next(m)
	return result
}

// ---- confirming ----

@(private = "file")
Confirm :: struct {
	window:  int,
	inputs:  []^Editor_Input, // references: those that would lose changes
	promise: ^base.Promise(bool),
	asked:   bool,
}

// Save, throw away or cancel. Resolves with true when nothing of the inputs would be lost by closing them, or the user agreed.
@(private)
confirm_dirty :: proc(s: ^Editors, inputs: []^Editor_Input) -> ^base.Promise(bool) {
	if len(inputs) == 0 do return base.promise_resolved(true)
	c := sh_new(Confirm)
	c^ = {window = s.w.id, inputs = slice.clone(inputs, sh_heap()), promise = base.promise_create(bool)}
	for i in c.inputs do editor_input_retain(i)
	result := base.promise_retain(c.promise)
	// With auto save the user does not expect a question
	automatic := true
	for i in c.inputs {
		f := text_file_of_input(i)
		if f == nil || auto_save_mode(f) == .Off || f.in_conflict || f.in_error || f.orphaned || (f.has_invalid_bytes && !f.allow_invalid) do automatic = false
	}
	if automatic do confirm_save(c)
	else do confirm_ask(c)
	return result
}

@(private = "file")
confirm_end :: proc(c: ^Confirm, ok: bool) {
	base.promise_resolve(c.promise, ok)
	base.promise_release(c.promise)
	for i in c.inputs do editor_input_release(i)
	delete(c.inputs, sh_heap())
	free(c, sh_heap())
}

@(private = "file")
confirm_save :: proc(c: ^Confirm) {
	s := editors_in(c.window)
	if s == nil {
		confirm_end(c, false)
		return
	}
	p := save_inputs(s, c.inputs, {reason = .Explicit if c.asked else .Auto}, false)
	defer base.promise_release(p)
	_ = base.promise_then(p, c, proc(data: rawptr, ok: bool, _: base.Error) {
		c := cast(^Confirm)data
		if !ok && !c.asked {
			confirm_ask(c)
			return
		}
		// Typing goes on while a save runs: closing now would lose it
		clean := ok
		for i in c.inputs do if editor_input_is_dirty(i) && .Untitled not_in i.capabilities do clean = false
		confirm_end(c, clean)
	}, proc(data: rawptr) {confirm_end(cast(^Confirm)data, false)})
}

@(private = "file")
confirm_ask :: proc(c: ^Confirm) {
	c.asked = true
	s := editors_in(c.window)
	if s == nil || s.w.services.file_dialog == nil {
		confirm_end(c, false)
		return
	}
	dialog := s.w.services.file_dialog
	names := make([]string, len(c.inputs), context.temp_allocator)
	for i, k in c.inputs do names[k] = i.get_name(i, context.temp_allocator)
	p := dialog.show_save_confirm(dialog.data, names)
	defer base.promise_release(p)
	_ = base.promise_then(p, c, proc(data: rawptr, answer: platform.Confirm_Result, err: base.Error) {
		c := cast(^Confirm)data
		if err != nil {
			confirm_end(c, false)
			return
		}
		switch answer {
		case .Save: confirm_save(c)
		case .Dont_Save:
			p := revert_inputs(c.inputs)
			defer base.promise_release(p)
			_ = base.promise_then(p, c, proc(data: rawptr, _: struct{}, _: base.Error) {confirm_end(cast(^Confirm)data, true)}, proc(data: rawptr) {confirm_end(cast(^Confirm)data, false)})
		case .Cancel: confirm_end(c, false)
		}
	}, proc(data: rawptr) {confirm_end(cast(^Confirm)data, false)})
}

@(private)
Close_Target :: struct {
	group: int,
	input: ^Editor_Input, // a reference
}

@(private)
Closing :: struct {
	window:  int,
	targets: []Close_Target,
	promise: ^base.Promise(Editor_Close_Result),
}

// Closes the editors after asking each input's own question and about those whose changes would be lost.
area_close :: proc(s: ^Editors, editors: []^Open_Editor) -> ^base.Promise(Editor_Close_Result) {
	own_question := false
	for e in editors do if e.input.confirm_close != nil do own_question = true
	if !own_question do return area_close_asked(s, editors)
	c := sh_new(Close_Questions)
	c.window, c.promise = s.w.id, base.promise_create(Editor_Close_Result)
	c.targets = make([]Close_Target, len(editors), sh_heap())
	for e, i in editors do c.targets[i] = {e.group.id, editor_input_retain(e.input)}
	result := base.promise_retain(c.promise)
	close_questions_next(c)
	return result
}

@(private = "file")
Close_Questions :: struct {
	window:  int,
	targets: []Close_Target,
	next:    int, // the target to ask
	promise: ^base.Promise(Editor_Close_Result),
}

@(private = "file")
close_questions_end :: proc(c: ^Close_Questions, result: Editor_Close_Result) {
	base.promise_resolve(c.promise, result)
	base.promise_release(c.promise)
	for t in c.targets do editor_input_release(t.input)
	delete(c.targets, sh_heap())
	free(c, sh_heap())
}

// One question at a time. The groups may change while a question is open, so the editors are looked up again at the end.
@(private = "file")
close_questions_next :: proc(c: ^Close_Questions) {
	s := editors_in(c.window)
	if s == nil {
		close_questions_end(c, .Cancelled)
		return
	}
	for c.next < len(c.targets) {
		input := c.targets[c.next].input
		c.next += 1
		if input.confirm_close == nil do continue
		p := input.confirm_close(input)
		if p == nil do continue
		defer base.promise_release(p)
		_ = base.promise_then(p, c, proc(data: rawptr, ok: bool, err: base.Error) {
			c := cast(^Close_Questions)data
			if err != nil || !ok do close_questions_end(c, .Cancelled)
			else do close_questions_next(c)
		}, proc(data: rawptr) {close_questions_end(cast(^Close_Questions)data, .Cancelled)})
		return
	}
	editors := make([dynamic]^Open_Editor, context.temp_allocator)
	for t in c.targets {
		g := area_group_by_id(s, t.group)
		if g == nil do continue
		for e in g.list do if e.input == t.input {
			append(&editors, e)
			break
		}
	}
	p := area_close_asked(s, editors[:])
	defer base.promise_release(p)
	_ = base.promise_then(p, c, proc(data: rawptr, result: Editor_Close_Result, err: base.Error) {
		close_questions_end(cast(^Close_Questions)data, result if err == nil else .Cancelled)
	}, proc(data: rawptr) {close_questions_end(cast(^Close_Questions)data, .Cancelled)})
}

@(private = "file")
area_close_asked :: proc(s: ^Editors, editors: []^Open_Editor) -> ^base.Promise(Editor_Close_Result) {
	if len(editors) == 0 do return base.promise_resolved(Editor_Close_Result.Closed)
	lost := make([dynamic]^Editor_Input, context.temp_allocator)
	outer: for e in editors {
		if .Scratchpad in e.input.capabilities do continue
		if e.input.needs_close_confirmation != nil {
			if !e.input.needs_close_confirmation(e.input) do continue
		} else if !editor_input_is_dirty(e.input) {
			continue
		}
		f := text_file_of_input(e.input)
		same :: proc(a, b: ^Editor_Input, f: ^Text_File) -> bool {
			return editor_input_matches(a, b) || (f != nil && text_file_of_input(b) == f)
		}
		for other in lost do if same(e.input, other, f) do continue outer
		// Another editor keeps the changes
		for g in s.groups do for other in g.list do if same(e.input, other.input, f) && !slice.contains(editors, other) do continue outer
		append(&lost, e.input)
	}
	if len(lost) == 0 {
		for e in slice.clone(editors, context.temp_allocator) do group_remove(e.group, e)
		return base.promise_resolved(Editor_Close_Result.Closed)
	}
	c := sh_new(Closing)
	c.window, c.promise = s.w.id, base.promise_create(Editor_Close_Result)
	c.targets = make([]Close_Target, len(editors), sh_heap())
	for e, i in editors do c.targets[i] = {e.group.id, editor_input_retain(e.input)}
	append(&s.closings, c)
	result := base.promise_retain(c.promise)
	// The user should see what the question is about
	for e in editors do if e.input == lost[0] && e.group.active != e {
		base.promise_release(group_show(e.group, e))
		break
	}
	p := confirm_dirty(s, lost[:])
	defer base.promise_release(p)
	end :: proc(c: ^Closing, ok: bool) {
		s := editors_in(c.window)
		if s != nil do for other, i in s.closings do if other == c {
			unordered_remove(&s.closings, i)
			break
		}
		if ok && s != nil do for t in c.targets {
			g := area_group_by_id(s, t.group)
			if g == nil do continue
			for e in g.list do if e.input == t.input {
				group_remove(g, e)
				break
			}
		}
		base.promise_resolve(c.promise, Editor_Close_Result.Closed if ok else .Cancelled)
		base.promise_release(c.promise)
		for t in c.targets do editor_input_release(t.input)
		delete(c.targets, sh_heap())
		free(c, sh_heap())
	}
	_ = base.promise_then(p, c, proc(data: rawptr, ok: bool, _: base.Error) {end(cast(^Closing)data, ok)}, proc(data: rawptr) {end(cast(^Closing)data, false)})
	return result
}

// An untitled document that was saved on closing has a file in its place now, which closes as well.
@(private)
area_input_replaced :: proc(g: ^Editor_Group, old, new: ^Editor_Input) {
	for c in g.area.closings do for &t in c.targets do if t.group == g.id && t.input == old {
		t.input = editor_input_retain(new)
		editor_input_release(old)
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Files that get another name

@(private = "file")
on_saved_as :: proc(data: rawptr, uris: [2]base.Uri) {
	s := cast(^Editors)data
	old := text_files_get(s.files, uris[0])
	if old == nil do return
	list := make([dynamic]^Open_Editor, context.temp_allocator)
	for g in s.groups do for e in g.list do if e.input.type_id == TEXT_FILE_INPUT && text_file_of_input(e.input) == old do append(&list, e)
	for e in list {
		input := file_input_create(s.w, uris[1])
		if old.language_is_explicit && old.model != nil do text_file_set_initial_language(text_file_of_input(input), ec.text_model_get_language_id(old.model))
		group_replace(e.group, e, input)
		editor_input_release(input)
	}
}

@(private = "file")
Moved_File :: struct {
	window:   int,
	old, new: ^Text_File, // references
}

@(private = "file")
on_file_operation :: proc(data: rawptr, e: platform.File_Operation_Event) {
	s := cast(^Editors)data
	if e.operation != .Move || e.target == nil do return
	identity := s.w.services.uri_identity.ext_uri
	target :: proc(identity: base.Ext_Uri, uri: base.Uri, e: platform.File_Operation_Event) -> (base.Uri, bool) {
		if base.ext_uri_is_equal(identity, uri, e.resource) do return e.target.resource, true
		if !base.ext_uri_is_equal_or_parent(identity, uri, e.resource) do return {}, false
		rest := strings.trim_prefix(uri.path[min(len(uri.path), len(e.resource.path)):], "/")
		return base.resources_join_path(e.target.resource, rest, allocator = context.temp_allocator), true
	}
	end :: proc(m: ^Moved_File) {
		text_file_release(m.old)
		text_file_release(m.new)
		free(m, sh_heap())
	}
	images := make([dynamic]^Open_Editor, context.temp_allocator)
	for g in s.groups do for o in g.list do if o.input.type_id == IMAGE_INPUT do append(&images, o)
	for o in images do if uri, ok := target(identity, (cast(^Image_Input)o.input).uri, e); ok {
		input := image_input_create(s.w, uri)
		group_replace(o.group, o, input)
		editor_input_release(input)
	}
	files := slice.clone(s.files.list[:], context.temp_allocator)
	for f in files {
		if f.kind != .File || (!f.dirty && !is_file_open(s, f)) do continue
		uri, ok := target(identity, f.resource, e)
		if !ok do continue
		m := sh_new(Moved_File)
		m^ = {s.w.id, text_file_retain(f), text_file_acquire(s.files, uri)}
		if m.new == m.old { // only the case changed
			text_file_release(m.new)
			text_file_release(m.old)
			free(m, sh_heap())
			continue
		}
		if f.language_is_explicit && f.model != nil do text_file_set_initial_language(m.new, ec.text_model_get_language_id(f.model))
		p := text_file_resolve(m.new, {force_reload = m.new.model != nil && !m.new.dirty, accept_binary = f.accept_binary, accept_large = true})
		defer base.promise_release(p)
		// The old document stays until the new one is there, so that no change can get lost
		_ = base.promise_then(p, m, proc(data: rawptr, _: ^Text_File, err: base.Error) {
			m := cast(^Moved_File)data
			s := editors_in(m.window)
			defer end(m)
			if s == nil || (err != nil && m.old.dirty) do return
			if m.old.dirty && m.old.model != nil {
				text := ec.text_model_get_value(m.old.model, allocator = context.temp_allocator)
				ec.model_service_update_model(s.w.editor_services.models, m.new.model, text)
				if !m.new.dirty && ec.text_model_get_value_length(m.new.model) != ec.text_model_get_value_length(m.old.model) do return
				if m.old.encoding != m.old.saved_encoding do text_file_set_encoding(m.new, m.old.encoding)
			}
			list := make([dynamic]^Open_Editor, context.temp_allocator)
			for g in s.groups do for o in g.list do if o.input.type_id == TEXT_FILE_INPUT && text_file_of_input(o.input) == m.old do append(&list, o)
			for o in list {
				input := file_input_create(s.w, m.new.resource)
				group_replace(o.group, o, input)
				editor_input_release(input)
			}
			text_file_soft_revert(m.old)
		}, proc(data: rawptr) {end(cast(^Moved_File)data)})
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// The end of the window. See text_files.odin for the backups.

@(private = "file")
hot_exit_keeps :: proc(w: ^Workbench, reason: Close_Reason) -> bool {
	mode := sh_string(w, "files.hotExit", "onExit")
	if mode != "off" && workbench_keeps_workspace(w) do return true // the next window restores the backups
	switch mode {
	case "off": return false
	case "onExitAndWindowClose": return reason == .Quit || len(w.workspace.folders) > 0
	}
	return reason == .Quit
}

@(private = "file")
before_close :: proc(w: ^Workbench, reason: Close_Reason) -> ^base.Promise(bool) {
	s := editors_of(w)
	if s == nil || (len(dirty_inputs(s)) == 0 && text_files_dirty_count(s.files) == 0) do return nil
	Before :: struct {
		window:  int,
		promise: ^base.Promise(bool),
	}
	b := sh_new(Before)
	b.window, b.promise = s.w.id, base.promise_create(bool)
	result := base.promise_retain(b.promise)
	end :: proc(b: ^Before, keep_open: bool) {
		base.promise_resolve(b.promise, keep_open)
		base.promise_release(b.promise)
		free(b, sh_heap())
	}
	ask :: proc(b: ^Before, only_other: bool) {
		s := editors_in(b.window)
		if s == nil {
			end(b, true)
			return
		}
		list := make([dynamic]^Editor_Input, context.temp_allocator)
		for i in dirty_inputs(s) do if .Scratchpad not_in i.capabilities && !(only_other && text_file_of_input(i) != nil) do append(&list, i)
		// Documents without an editor count as well
		hidden := make([dynamic]^Editor_Input, context.temp_allocator)
		if !only_other do for f in s.files.list do if f.dirty && !is_file_open(s, f) {
			input := file_input_create(s.w, f.resource)
			append(&hidden, input)
			append(&list, input)
		}
		p := confirm_dirty(s, list[:])
		for i in hidden do editor_input_release(i)
		defer base.promise_release(p)
		_ = base.promise_then(p, b, proc(data: rawptr, ok: bool, _: base.Error) {end(cast(^Before)data, !ok)}, proc(data: rawptr) {end(cast(^Before)data, true)})
	}
	if !hot_exit_keeps(w, reason) {
		ask(b, false)
		return result
	}
	p := text_files_backup_all(s.files)
	defer base.promise_release(p)
	_ = base.promise_then(p, b, proc(data: rawptr, ok: bool, _: base.Error) {
		b := cast(^Before)data
		ask(b, ok) // text is safe now; anything else, or a failed backup, needs an answer
	}, proc(data: rawptr) {end(cast(^Before)data, true)})
	return result
}

@(private = "file")
will_close :: proc(w: ^Workbench, reason: Close_Reason) -> ^base.Promise(struct{}) {
	s := editors_of(w)
	if s == nil do return nil
	area_save(s)
	// Whatever is still dirty was typed after the question, or is kept on purpose: both go to the backups
	p := text_files_backup_all(s.files)
	defer base.promise_release(p)
	result := base.promise_create(struct{})
	_ = base.promise_then(p, base.promise_retain(result), proc(data: rawptr, _: bool, _: base.Error) {
		r := cast(^base.Promise(struct{}))data
		base.promise_resolve(r, struct{}{})
		base.promise_release(r)
	}, proc(data: rawptr) {base.promise_release(cast(^base.Promise(struct{}))data)})
	return result
}

// ---------------------------------------------------------------------------------------------------------------------
// The state of the last session

@(private)
area_schedule_save :: proc(s: ^Editors) {
	if s.save_timer != 0 || s.destroyed || s.restoring do return
	s.save_timer = base.set_timeout(1000, s, proc(data: rawptr) {
		s := cast(^Editors)data
		s.save_timer = 0
		area_save(s)
	})
}

@(private = "file")
area_save :: proc(s: ^Editors) {
	if s.restoring || s.destroyed do return
	a := context.temp_allocator
	for g in s.groups do group_save_view_state(g)
	node :: proc(s: ^Editors, d: Grid_Descriptor) -> base.Js_Value {
		a := context.temp_allocator
		o := base.js_object_create(a)
		base.js_object_set(o, "size", d.size)
		if d.view == nil {
			list := base.js_array_create(a)
			for child in d.children do append(&list.items, node(s, child))
			base.js_object_set(o, "children", list)
			return o
		}
		g := cast(^Editor_Group)d.view.data
		base.js_object_set(o, "id", f64(g.id))
		if g.locked do base.js_object_set(o, "locked", true)
		editors := base.js_array_create(a)
		positions := make([]int, len(g.list), a) // in the saved list; -1 = cannot be saved
		sticky := 0
		for e, i in g.list {
			positions[i] = -1
			serializer := get_editor_serializer(e.input.type_id)
			if serializer == nil do continue
			text, ok := serializer.serialize(serializer.data, s.w, e.input, a)
			if !ok do continue
			positions[i] = len(editors.items)
			if i < g.sticky do sticky += 1
			entry := base.js_object_create(a)
			base.js_object_set(entry, "type", base.js_string(e.input.type_id, a))
			base.js_object_set(entry, "value", base.js_string(text, a))
			append(&editors.items, entry)
		}
		base.js_object_set(o, "editors", editors)
		base.js_object_set(o, "sticky", f64(sticky))
		mru := base.js_array_create(a)
		for e in g.mru do if p := positions[group_index_of(g, e)]; p >= 0 do append(&mru.items, f64(p))
		base.js_object_set(o, "mru", mru)
		if g.preview != nil do if p := positions[group_index_of(g, g.preview)]; p >= 0 do base.js_object_set(o, "preview", f64(p))
		return o
	}
	state := base.js_object_create(a)
	base.js_object_set(state, "root", node(s, grid_describe(s.grid)))
	base.js_object_set(state, "vertical", grid_orientation(s.grid) == .Vertical)
	base.js_object_set(state, "width", s.width)
	base.js_object_set(state, "height", s.height)
	if s.centered do base.js_object_set(state, "centered", true)
	mru := base.js_array_create(a)
	for g in s.mru do append(&mru.items, f64(g.id))
	base.js_object_set(state, "mru", mru)
	storage := s.w.services.storage
	platform.storage_service_store(storage, STATE_KEY, state, .Workspace, .Machine)
	views := base.js_array_create(a)
	for v in s.view_states {
		entry := base.js_object_create(a)
		base.js_object_set(entry, "key", base.js_string(v.key, a))
		base.js_object_set(entry, "state", v.state)
		append(&views.items, entry)
	}
	platform.storage_service_store(storage, VIEW_STATES_KEY, views, .Workspace, .Machine)
	history_save(&s.history)
}

@(private = "file")
Restore :: struct {
	window:  int,
	pending: int,
	promise: ^base.Promise(struct{}),
}

@(private = "file")
restore_step :: proc(r: ^Restore) {
	r.pending -= 1
	if r.pending > 0 do return
	if s := editors_in(r.window); s != nil do s.restoring = false
	base.promise_resolve(r.promise, struct{}{})
	base.promise_release(r.promise)
	free(r, sh_heap())
}

@(private = "file")
area_restore :: proc(data: rawptr) -> ^base.Promise(struct{}) {
	s := cast(^Editors)data
	w := s.w
	editor_status_create(s)
	r := sh_new(Restore)
	r.window, r.pending, r.promise = s.w.id, 1, base.promise_create(struct{})
	result := base.promise_retain(r.promise)
	s.restoring = true
	backups := text_files_load_backups(s.files, context.temp_allocator)
	storage := w.services.storage
	if views, ok := platform.storage_service_get_object(storage, VIEW_STATES_KEY, .Workspace, context.temp_allocator).(^base.Js_Array); ok {
		for item in views.items {
			o := item.(^base.Js_Object) or_continue
			key := sh_text(base.js_object_get(o, "key"))
			if key != "" do append(&s.view_states, View_State_Entry{sh_clone(key), base.js_value_clone(base.js_object_get(o, "state"), sh_heap())})
		}
	}
	if state, ok := platform.storage_service_get_object(storage, STATE_KEY, .Workspace, context.temp_allocator).(^base.Js_Object); ok && sh_bool(w, "workbench.editor.restoreEditors", true) {
		restore_groups(s, state)
	}
	history_restore(&s.history)
	show :: proc(r: ^Restore, g: ^Editor_Group, e: ^Open_Editor) {
		r.pending += 1
		p := group_show(g, e, {preserve_focus = true, activation = .Preserve})
		defer base.promise_release(p)
		_ = base.promise_then(p, r, proc(data: rawptr, _: ^Editor_Pane, _: base.Error) {restore_step(cast(^Restore)data)}, proc(data: rawptr) {restore_step(cast(^Restore)data)})
	}
	for g in slice.clone(s.groups[:], context.temp_allocator) do if len(g.mru) > 0 do show(r, g, g.mru[0])

	// Unsaved text of the last session. Documents without an editor get one when they turn out to be dirty.
	for uri in backups {
		f := text_file_acquire(s.files, uri)
		r.pending += 1
		p := text_file_resolve(f)
		defer base.promise_release(p)
		_ = base.promise_then(p, r, proc(data: rawptr, f: ^Text_File, err: base.Error) {
			r := cast(^Restore)data
			if s := editors_in(r.window); s != nil && err != nil do sh_report(s.w, err)
			restore_step(r)
		}, proc(data: rawptr) {restore_step(cast(^Restore)data)})
		text_file_release(f)
	}
	restore_step(r)
	return result
}

@(private = "file")
restore_groups :: proc(s: ^Editors, state: ^base.Js_Object) {
	root, ok := base.js_object_get(state, "root").(^base.Js_Object)
	if !ok do return
	build :: proc(s: ^Editors, o: ^base.Js_Object, depth: int) -> (d: Grid_Descriptor, ok: bool) {
		d.size = max(0, sh_json_number(o, "size"))
		if list, is_branch := base.js_object_get(o, "children").(^base.Js_Array); is_branch {
			if depth > 16 do return
			children := make([dynamic]Grid_Descriptor, context.temp_allocator)
			for item in list.items {
				child := item.(^base.Js_Object) or_continue
				if c, built := build(s, child, depth + 1); built do append(&children, c)
			}
			d.children = children[:]
			return d, len(children) > 0
		}
		id := int(sh_json_number(o, "id"))
		if id <= 0 || area_group_by_id(s, id) != nil do return
		g := group_create(s, id)
		dom.add_class(g.element, "inactive")
		g.locked = sh_json_bool(o, "locked")
		group_restore_list(g, o)
		d.view = &g.item
		return d, true
	}
	first := s.groups[0]
	first.id = max(int) // out of the way: the saved groups keep their ids
	d, built := build(s, root, 0)
	if !built {
		first.id = 1
		return
	}
	s.keep_groups = true
	if d.view != nil {
		single := make([]Grid_Descriptor, 1, context.temp_allocator)
		single[0] = d
		d = {children = single, size = d.size}
	}
	s.active = nil
	grid_clear(s.grid)
	group_destroy(first)
	vertical := sh_json_bool(state, "vertical")
	width, height := sh_json_number(state, "width"), sh_json_number(state, "height")
	if s.width > 0 && s.height > 0 && (width <= 0 || height <= 0) do width, height = s.width, s.height
	grid_build(s.grid, d, .Vertical if vertical else .Horizontal, max(width, 1), max(height, 1))
	s.keep_groups = false

	// Groups that cannot bring back any of their editors are not needed
	for g in slice.clone(s.groups[:], context.temp_allocator) do if len(g.list) == 0 && len(s.groups) > 1 && sh_bool(s.w, "workbench.editor.closeEmptyGroups", true) {
		grid_remove_view(s.grid, &g.item)
		group_destroy(g)
	}
	if mru, has := base.js_object_get(state, "mru").(^base.Js_Array); has {
		#reverse for item in mru.items do if g := area_group_by_id(s, int(item.(f64) or_else 0)); g != nil do area_activate(s, g)
	}
	if s.active == nil do area_activate(s, s.groups[0])
	s.centered = sh_json_bool(state, "centered")
	groups_changed(s)
}

@(private = "file")
group_restore_list :: proc(g: ^Editor_Group, o: ^base.Js_Object) {
	list, ok := base.js_object_get(o, "editors").(^base.Js_Array)
	if !ok do return
	sticky := int(sh_json_number(o, "sticky"))
	positions := make([]^Open_Editor, len(list.items), context.temp_allocator)
	for item, i in list.items {
		entry := item.(^base.Js_Object) or_continue
		serializer := get_editor_serializer(sh_text(base.js_object_get(entry, "type")))
		if serializer == nil do continue
		input := serializer.deserialize(serializer.data, g.area.w, sh_text(base.js_object_get(entry, "value")))
		if input == nil do continue
		if group_find(g, input) == nil {
			positions[i] = group_append(g, input)
			if i < sticky do g.sticky += 1
		}
		editor_input_release(input)
	}
	if mru, has := base.js_object_get(o, "mru").(^base.Js_Array); has {
		#reverse for item in mru.items {
			p := int(item.(f64) or_else -1)
			if p < 0 || p >= len(positions) || positions[p] == nil do continue
			for e, k in g.mru do if e == positions[p] {
				ordered_remove(&g.mru, k)
				inject_at(&g.mru, 0, e)
				break
			}
		}
	}
	if preview := int(sh_json_number(o, "preview", -1)); preview >= 0 && preview < len(positions) do g.preview = positions[preview]
	dom.toggle_class(g.element, "empty", len(g.list) == 0)
	tabs_update(g.tabs)
}

// ---------------------------------------------------------------------------------------------------------------------
// Arrangements

// Puts the groups into rows (`vertical`) or columns; the numbers say how many groups each of them has. Makes the missing groups and
// merges those that are too many into the last one.
@(private)
area_arrange :: proc(s: ^Editors, vertical: bool, counts: []int) {
	total := 0
	for c in counts do total += c
	groups := area_groups_in_order(s)
	had_focus := group_has_focus(s.active)
	#reverse for g, i in groups do if i >= total do area_merge(s, g, groups[total - 1])
	for len(s.groups) < total do area_add_group(s, area_groups_in_order(s)[len(s.groups) - 1], .Right)
	groups = area_groups_in_order(s)
	assert(len(groups) == total)
	a := context.temp_allocator
	root := Grid_Descriptor{children = make([]Grid_Descriptor, len(counts), a)}
	next := 0
	for count, i in counts {
		leaves := make([]Grid_Descriptor, count, a)
		for &leaf in leaves {
			leaf.view = &groups[next].item
			next += 1
		}
		root.children[i] = leaves[0] if count == 1 else Grid_Descriptor{children = leaves}
	}
	grid_clear(s.grid)
	grid_build(s.grid, root, .Vertical if vertical else .Horizontal, max(s.width, 1), max(s.height, 1))
	if had_focus do group_focus(s.active)
	groups_changed(s)
}
