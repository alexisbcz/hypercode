// One group of editors: the open inputs in the order of their tabs, the order of their use, and the panes that show them.
// Behaviour follows vscode/src/vs/workbench/{common/editor/editorGroupModel.ts,browser/parts/editor/editorGroupView.ts} (MIT).
package workbench

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"
import "hc:platform"

Open_Editor :: struct {
	group: ^Editor_Group,
	input: ^Editor_Input, // a reference
	store: base.Disposable_Store,
}

Editor_Group :: struct {
	area:          ^Editors,
	id:            int, // unique in the window
	item:          Grid_View_Item,
	element:       ^dom.Element, // .editor-group-container, retained
	tabs:          ^Editor_Tabs,
	crumbs:        ^Editor_Breadcrumbs,
	body:          ^dom.Element,
	watermark:     ^dom.Element,
	notice:        ^dom.Element, // instead of a pane: why the editor cannot open
	notice_store:  base.Disposable_Store,
	overlay:       ^dom.Element, // where a dragged editor will go
	progress:      ^base_ui.Progress_Bar,
	keys:          ^platform.Context_Key_Service,
	list:          [dynamic]^Open_Editor, // sticky ones first
	mru:           [dynamic]^Open_Editor,
	active:        ^Open_Editor,
	preview:       ^Open_Editor, // the tab that the next preview replaces
	sticky:        int, // how many are pinned to the start
	locked:        bool,
	panes:         [dynamic]^Editor_Pane, // one per descriptor, made when needed
	pane:          ^Editor_Pane, // on the screen
	pane_stores:   map[^Editor_Pane]^base.Disposable_Store,
	shown:         ^Editor_Input, // a reference: what the pane has, or will have soon
	show_id:       int,
	token:         ^base.Cancellation_Token_Source,
	width, height: f64,
	store:         base.Disposable_Store,
	closing:       bool,
}

@(private)
GROUP_MINIMUM_WIDTH :: 220.0
@(private)
GROUP_MINIMUM_HEIGHT :: 70.0

// ---------------------------------------------------------------------------------------------------------------------
// Life

@(private)
group_create :: proc(area: ^Editors, id := 0) -> ^Editor_Group {
	w := area.w
	g := sh_new(Editor_Group)
	g.area = area
	g.id = id
	if id == 0 {
		area.last_group_id += 1
		g.id = area.last_group_id
	}
	area.last_group_id = max(area.last_group_id, g.id)
	h := sh_heap()
	g.list.allocator, g.mru.allocator, g.panes.allocator, g.pane_stores.allocator = h, h, h, h
	g.store.items.allocator, g.notice_store.items.allocator = h, h
	g.element = sh_element(w.doc, "editor-group-container empty")
	dom.set_attribute(g.element, "tabindex", "-1")
	dom.set_attribute(g.element, "role", "group")
	g.keys = platform.context_key_service_create_scoped(w.services.context_keys, g.element)
	g.tabs = tabs_create(g)
	g.crumbs = editor_breadcrumbs_create(g)
	g.body = sh_append(g.element, "editor-container")
	g.watermark = sh_append(g.body, "editor-group-watermark")
	watermark_render(g)
	g.notice = sh_append(g.body, "editor-placeholder")
	dom.set_attribute(g.notice, "tabindex", "0")
	sh_show(g.notice, false)
	g.progress = base_ui.progress_bar_create(g.element)
	base_ui.progress_bar_hide(g.progress)
	g.item = {
		data           = g,
		element        = g.element,
		minimum_width  = GROUP_MINIMUM_WIDTH,
		maximum_width  = max(f64),
		minimum_height = GROUP_MINIMUM_HEIGHT,
		maximum_height = max(f64),
		layout         = proc(data: rawptr, box: Grid_Box) {group_layout(cast(^Editor_Group)data, box.width, box.height)},
	}
	sh_listen(&g.store, g.element, .Focusin, g, proc(data: rawptr, _: ^dom.Event) {
		g := cast(^Editor_Group)data
		if !g.closing do area_activate(g.area, g)
	})
	sh_listen(&g.store, g.element, .Pointer_Down, g, proc(data: rawptr, _: ^dom.Event) {
		g := cast(^Editor_Group)data
		area_activate(g.area, g)
	}, true)
	sh_listen(&g.store, g.watermark, .Dblclick, g, proc(data: rawptr, _: ^dom.Event) {
		g := cast(^Editor_Group)data
		area_activate(g.area, g)
		run_command_by_id(g.area.w, "workbench.action.files.newUntitledFile")
	})
	sh_listen(&g.store, g.watermark, .Pointer_Down, g, proc(data: rawptr, _: ^dom.Event) {dom.focus((cast(^Editor_Group)data).element, true)})
	sh_listen(&g.store, g.watermark, .Contextmenu, g, proc(data: rawptr, e: ^dom.Event) {
		g := cast(^Editor_Group)data
		dom.prevent_default(e)
		popup_menu_show(g.area.w, {menu = platform.MENU_EMPTY_EDITOR_GROUP_CONTEXT, context_keys = g.keys, anchor = base.Anchor{x = e.client_x, y = e.client_y}})
	})
	group_drop_target_init(g)
	append(&area.groups, g)
	append(&area.mru, g)
	return g
}

// The group must be out of the grid.
@(private)
group_destroy :: proc(g: ^Editor_Group) {
	g.closing = true
	group_cancel(g)
	for len(g.list) > 0 do open_editor_free(g.list[len(g.list) - 1])
	for pane in g.panes {
		if store := g.pane_stores[pane] or_else nil; store != nil {
			base.store_destroy(store)
			free(store, sh_heap())
		}
		pane.destroy(pane)
	}
	editor_input_release(g.shown)
	tabs_destroy(g.tabs)
	editor_breadcrumbs_destroy(g.crumbs)
	base_ui.progress_bar_destroy(g.progress)
	base.store_destroy(&g.store)
	base.store_destroy(&g.notice_store)
	base.emitter_destroy(&g.item.on_did_change)
	delete(g.list)
	delete(g.mru)
	delete(g.panes)
	delete(g.pane_stores)
	for other, i in g.area.groups do if other == g {
		ordered_remove(&g.area.groups, i)
		break
	}
	for other, i in g.area.mru do if other == g {
		ordered_remove(&g.area.mru, i)
		break
	}
	sh_release(&g.element)
	platform.context_key_service_destroy(g.keys)
	sh_free_later(g)
}

@(private = "file")
group_cancel :: proc(g: ^Editor_Group) {
	g.show_id += 1
	if g.token == nil do return
	base.cancellation_token_source_cancel(g.token)
	base.cancellation_token_source_destroy(g.token)
	g.token = nil
}

@(private)
group_layout :: proc(g: ^Editor_Group, width, height: f64) {
	g.width, g.height = width, height
	dom.style_set_px(g.element, .Width, width)
	dom.style_set_px(g.element, .Height, height)
	top := tabs_layout(g.tabs, width)
	top += editor_breadcrumbs_layout(g.crumbs, width)
	body := max(0, height - top)
	dom.style_set_px(g.body, .Height, body)
	if g.pane != nil do g.pane.layout(g.pane, width, body)
	dom.toggle_class(g.watermark, "max-height-478px", body <= 478)
}

@(private)
group_relayout :: proc(g: ^Editor_Group) {if g.width > 0 && g.height > 0 do group_layout(g, g.width, g.height)}

@(private = "file")
watermark_render :: proc(g: ^Editor_Group) {
	dom.clear_children(g.watermark)
	box := sh_append(g.watermark, "watermark-container")
	sh_append(box, "letterpress")
	entries := sh_append(box, "shortcuts")
	list := sh_append(entries, "watermark-box")
	Entry :: struct {
		text, command: string,
	}
	in_folder := [?]Entry{{"Show All Commands", "workbench.action.showCommands"}, {"Go to File", "workbench.action.quickOpen"}, {"Find in Files", "workbench.action.findInFiles"}, {"Toggle Terminal", "workbench.action.terminal.toggleTerminal"}}
	empty := [?]Entry{{"Show All Commands", "workbench.action.showCommands"}, {"Open File or Folder", "workbench.action.files.openFileFolder"}, {"Open Recent", "workbench.action.openRecent"}, {"New Untitled Text File", "workbench.action.files.newUntitledFile"}}
	chosen := in_folder[:] if len(g.area.w.workspace.folders) > 0 else empty[:]
	if !sh_bool(g.area.w, "workbench.tips.enabled", true) do chosen = nil
	for entry in chosen {
		label := platform.keybinding_service_append_keybinding(g.area.w.services.keybindings, "", entry.command, allocator = context.temp_allocator)
		label = strings.trim_space(label)
		if label == "" do continue
		row := sh_append(list, "", "dl")
		dom.set_text_utf8(sh_append(row, "", "dt"), entry.text)
		dom.set_text_utf8(sh_append(sh_append(row, "", "dd"), "watermark-keybinding", "span"), strings.trim(label, "()"))
	}
}

@(private)
group_update_watermark :: proc(g: ^Editor_Group) {watermark_render(g)}

// ---------------------------------------------------------------------------------------------------------------------
// The list

@(private = "file")
open_editor_create :: proc(g: ^Editor_Group, input: ^Editor_Input) -> ^Open_Editor {
	e := sh_new(Open_Editor)
	e.group, e.input = g, editor_input_retain(input)
	e.store.items.allocator = sh_heap()
	base.store_add(&e.store, base.subscribe(&input.on_did_change_label, e, proc(data: rawptr, _: struct{}) {
		e := cast(^Open_Editor)data
		tabs_update(e.group.tabs)
		if e.group.active == e do area_active_label_changed(e.group)
	}))
	base.store_add(&e.store, base.subscribe(&input.on_did_change_capabilities, e, proc(data: rawptr, _: struct{}) {
		e := cast(^Open_Editor)data
		tabs_update(e.group.tabs)
		if e.group.active == e do group_update_keys(e.group)
	}))
	base.store_add(&e.store, base.subscribe(&input.on_did_change_dirty, e, proc(data: rawptr, _: struct{}) {
		e := cast(^Open_Editor)data
		if editor_input_is_dirty(e.input) do group_pin(e.group, e) // an edited preview stays
		tabs_update(e.group.tabs)
		if e.group.active == e do group_update_keys(e.group)
		area_dirty_changed(e.group.area)
	}))
	return e
}

@(private = "file")
open_editor_free :: proc(e: ^Open_Editor) {
	g := e.group
	index := group_index_of(g, e)
	if index >= 0 {
		ordered_remove(&g.list, index)
		if index < g.sticky do g.sticky -= 1
	}
	for other, i in g.mru do if other == e {
		ordered_remove(&g.mru, i)
		break
	}
	if g.active == e do g.active = nil
	if g.preview == e do g.preview = nil
	base.store_destroy(&e.store)
	editor_input_release(e.input)
	sh_free_later(e)
}

// Adds an editor of the last session at the end, without showing it.
@(private)
group_append :: proc(g: ^Editor_Group, input: ^Editor_Input) -> ^Open_Editor {
	e := open_editor_create(g, input)
	append(&g.list, e)
	append(&g.mru, e)
	return e
}

group_index_of :: proc(g: ^Editor_Group, e: ^Open_Editor) -> int {
	for other, i in g.list do if other == e do return i
	return -1
}

group_find :: proc(g: ^Editor_Group, input: ^Editor_Input) -> ^Open_Editor {
	for e in g.list do if e.input == input do return e
	for e in g.list do if editor_input_matches(e.input, input) do return e
	return nil
}

group_is_sticky :: proc(g: ^Editor_Group, e: ^Open_Editor) -> bool {return group_index_of(g, e) < g.sticky}
group_is_pinned :: proc(g: ^Editor_Group, e: ^Open_Editor) -> bool {return g.preview != e}

// The editor no longer gives way to the next preview.
group_pin :: proc(g: ^Editor_Group, e: ^Open_Editor) {
	if g.preview != e do return
	g.preview = nil
	tabs_update(g.tabs)
	if g.active == e do group_update_keys(g)
	area_schedule_save(g.area)
}

group_set_sticky :: proc(g: ^Editor_Group, e: ^Open_Editor, sticky: bool) {
	if group_is_sticky(g, e) == sticky do return
	index := group_index_of(g, e)
	ordered_remove(&g.list, index)
	if sticky {
		inject_at(&g.list, g.sticky, e)
		g.sticky += 1
		group_pin(g, e)
	} else {
		g.sticky -= 1
		inject_at(&g.list, g.sticky, e)
	}
	tabs_update(g.tabs)
	if g.active == e do group_update_keys(g)
	area_schedule_save(g.area)
}

// `index` counts after the editor has been taken out.
group_move_within :: proc(g: ^Editor_Group, e: ^Open_Editor, index: int) {
	from := group_index_of(g, e)
	was_sticky := from < g.sticky
	ordered_remove(&g.list, from)
	if was_sticky do g.sticky -= 1
	to := clamp(index, 0, len(g.list))
	// Dropping among the sticky ones makes it sticky, behind them loosens it
	if to < g.sticky || (was_sticky && to == g.sticky) {
		g.sticky += 1
		if g.preview == e do g.preview = nil
	}
	inject_at(&g.list, to, e)
	tabs_update(g.tabs)
	group_update_keys(g)
	area_schedule_save(g.area)
}

@(private = "file")
touch :: proc(g: ^Editor_Group, e: ^Open_Editor) {
	for other, i in g.mru do if other == e {
		ordered_remove(&g.mru, i)
		break
	}
	inject_at(&g.mru, 0, e)
}

// ---------------------------------------------------------------------------------------------------------------------
// Opening

@(private = "file")
position_for_new :: proc(g: ^Editor_Group) -> int {
	active := group_index_of(g, g.active) if g.active != nil else -1
	index: int
	switch sh_string(g.area.w, "workbench.editor.openPositioning", "right") {
	case "first": index = 0
	case "last": index = len(g.list)
	case "left": index = max(active, 0)
	case: index = active + 1
	}
	return max(index, g.sticky)
}

// Adds the input, unless the group has it, and shows it. The promise resolves with the pane; nil when it opened in the background
// or could not be shown.
group_open :: proc(g: ^Editor_Group, input: ^Editor_Input, options := platform.Text_Editor_Options{}) -> ^base.Promise(^Editor_Pane) {
	w := g.area.w
	e := group_find(g, input)
	preview_enabled := sh_bool(w, "workbench.editor.enablePreview", true) && tabs_visible_mode(w) != "none"
	pinned := options.sticky || !preview_enabled || editor_input_is_dirty(input) || (options.pinned.? or_else (options.index != nil))
	if e == nil {
		index := options.index.? or_else position_for_new(g)
		index = clamp(index, 0, g.sticky) if options.sticky else clamp(index, g.sticky, len(g.list))
		replaced := g.preview if !pinned else nil
		e = open_editor_create(g, input)
		inject_at(&g.list, index, e)
		if options.sticky do g.sticky += 1
		if g.active != nil && len(g.mru) > 0 && options.inactive do inject_at(&g.mru, 1, e)
		else do inject_at(&g.mru, 0, e)
		if !pinned do g.preview = e
		if replaced != nil {
			closed_editors_push(g, replaced)
			input_closed := editor_input_retain(replaced.input)
			open_editor_free(replaced) // the pane keeps its input until the new one is ready
			base.fire(&w.editors.on_did_close_editor, input_closed)
			editor_input_release(input_closed)
		}
		limit_open_editors(g, e)
	} else {
		if pinned do group_pin(g, e)
		if options.sticky do group_set_sticky(g, e, true)
		if index, ok := options.index.?; ok && index != group_index_of(g, e) do group_move_within(g, e, index)
	}
	area_schedule_save(g.area)
	if options.inactive && g.active != nil {
		tabs_update(g.tabs)
		group_update_keys(g)
		return base.promise_resolved((^Editor_Pane)(nil))
	}
	return group_show(g, e, options)
}

// The setting workbench.editor.limit: closes the clean editor that was not used for the longest time.
@(private = "file")
limit_open_editors :: proc(g: ^Editor_Group, keep: ^Open_Editor) {
	w := g.area.w
	if !sh_bool(w, "workbench.editor.limit.enabled") do return
	limit := max(1, int(sh_number(w, "workbench.editor.limit.value", 10)))
	exclude_dirty := sh_bool(w, "workbench.editor.limit.excludeDirty")
	count := len(g.list)
	if exclude_dirty do for e in g.list do if editor_input_is_dirty(e.input) do count -= 1
	for i := len(g.mru) - 1; i >= 0 && count > limit; i -= 1 {
		e := g.mru[i]
		if e == keep || e == g.active || group_is_sticky(g, e) || editor_input_is_dirty(e.input) do continue
		group_remove(g, e)
		count -= 1
	}
}

@(private = "file")
Showing :: struct {
	group:         ^Editor_Group, // valid while the token is not cancelled
	pane:          ^Editor_Pane,
	input:         ^Editor_Input, // a reference
	token:         base.Cancellation_Token,
	promise:       ^base.Promise(^Editor_Pane),
	focus:         bool,
	focus_before:  ^dom.Element, // retained
	has_selection: bool,
	ignore_error:  bool,
	progress:      base.Timer,
}

// Makes the editor the active one of its group.
group_show :: proc(g: ^Editor_Group, e: ^Open_Editor, options := platform.Text_Editor_Options{}) -> ^base.Promise(^Editor_Pane) {
	w := g.area.w
	opts := options
	focus := !options.preserve_focus && !options.inactive
	changed := g.active != e
	g.active = e
	touch(g, e)
	switch options.activation {
	case .Default: if focus do area_activate(g.area, g)
	case .Activate: area_activate(g.area, g)
	case .Restore, .Preserve:
	}
	if options.activation != .Preserve && !options.inactive && grid_has_maximized_view(g.area.grid) && !grid_is_view_maximized(g.area.grid, &g.item) do grid_exit_maximized(g.area.grid)
	dom.toggle_class(g.element, "empty", false)
	tabs_update(g.tabs)
	if g.shown == e.input && g.pane != nil && g.token == nil && !options.force_reload && !dom.has_class(g.element, "has-notice") {
		// The pane shows it already
		if options.selection != nil && g.pane.set_options != nil do g.pane.set_options(g.pane, &opts)
		if focus do group_focus(g)
		group_update_keys(g)
		if changed do area_active_changed(g)
		return base.promise_resolved(g.pane)
	}
	group_save_view_state(g)
	group_cancel(g)
	descriptor := get_editor_pane_descriptor(e.input.type_id)
	if descriptor == nil {
		show_notice(g, "", fmt.tprintf("There is no editor for '%s'.", e.input.get_name(e.input, context.temp_allocator)))
		area_active_changed(g)
		return base.promise_resolved((^Editor_Pane)(nil))
	}
	editor_input_release(g.shown)
	g.shown = editor_input_retain(e.input)
	pane := pane_for(g, descriptor)
	g.token = base.cancellation_token_source_create()
	s := sh_new(Showing)
	s^ = {
		group = g, pane = pane, input = editor_input_retain(e.input), focus = focus, has_selection = options.selection != nil, ignore_error = options.ignore_error,
		token = base.cancellation_token_retain(base.cancellation_token_source_token(g.token)), promise = base.promise_create(^Editor_Pane),
	}
	if before := dom.active_element(w.doc); before != nil do s.focus_before = dom.node_retain(before)
	result := base.promise_retain(s.promise)
	s.progress = base.set_timeout(800, s, proc(data: rawptr) {
		s := cast(^Showing)data
		s.progress = 0
		if !base.cancellation_token_is_cancellation_requested(s.token) {
			base_ui.progress_bar_infinite(s.group.progress)
			base_ui.progress_bar_show(s.group.progress)
		}
	})
	if pane != g.pane {
		// Do not leave the old text on the screen when the new editor is of another kind
		hide_pane(g)
		g.pane = pane
		sh_show(pane.element, true)
		if pane.set_visible != nil do pane.set_visible(pane, true)
		group_relayout(g)
	}
	p := pane.set_input(pane, e.input, &opts, s.token)
	defer base.promise_release(p)
	_ = base.promise_then(p, s, proc(data: rawptr, _: struct{}, err: base.Error) {show_finished(cast(^Showing)data, err)}, proc(data: rawptr) {
		show_finished(cast(^Showing)data, base.cancellation_error())
	})
	group_update_keys(g)
	area_active_changed(g)
	return result
}

@(private = "file")
show_finished :: proc(s: ^Showing, err: base.Error) {
	shown: ^Editor_Pane
	base.clear_timeout(s.progress)
	if !base.cancellation_token_is_cancellation_requested(s.token) {
		g := s.group
		w := g.area.w
		base_ui.progress_bar_stop(g.progress)
		base_ui.progress_bar_hide(g.progress)
		base.cancellation_token_source_destroy(g.token)
		g.token = nil
		current := dom.active_element(w.doc)
		focus := s.focus && (current == nil || current == s.focus_before || dom.contains_composed(g.element, current))
		if err == nil {
			clear_notice(g)
			shown = s.pane
			group_relayout(g)
			if !s.has_selection do restore_view_state(g)
			if focus do group_focus(g)
			group_update_keys(g)
			area_pane_ready(g)
		} else if !base.is_cancellation_error(err) {
			info := err.? or_else {}
			if s.ignore_error {
				if e := group_find(g, s.input); e != nil do group_remove(g, e)
			} else {
				show_notice(g, info.code, info.message)
				if focus do dom.focus(g.notice, true)
			}
		}
	}
	base.promise_resolve(s.promise, shown)
	base.promise_release(s.promise)
	base.cancellation_token_release(s.token)
	editor_input_release(s.input)
	if s.focus_before != nil do dom.node_release(s.focus_before)
	free(s, sh_heap())
}

@(private = "file")
pane_for :: proc(g: ^Editor_Group, descriptor: ^Editor_Pane_Descriptor) -> ^Editor_Pane {
	for pane in g.panes do if pane.descriptor == descriptor do return pane
	g.area.creating_keys = g.keys
	pane := descriptor.create(descriptor.data, g.area.w)
	g.area.creating_keys = nil
	pane.descriptor = descriptor
	append(&g.panes, pane)
	dom.append_child(g.body, pane.element)
	sh_show(pane.element, false)
	store := sh_new(base.Disposable_Store)
	store.items.allocator = sh_heap()
	g.pane_stores[pane] = store
	base.store_add(store, base.subscribe(&pane.on_did_change_selection, g, proc(data: rawptr, _: struct{}) {
		g := cast(^Editor_Group)data
		if g.token == nil do area_selection_changed(g)
	}))
	base.store_add(store, base.subscribe(&pane.on_did_change_control, g, proc(data: rawptr, _: struct{}) {area_pane_ready(cast(^Editor_Group)data)}))
	base.store_add(store, base.subscribe(&pane.on_did_focus, g, proc(data: rawptr, _: struct{}) {
		g := cast(^Editor_Group)data
		if !g.closing do area_activate(g.area, g)
	}))
	return pane
}

@(private = "file")
hide_pane :: proc(g: ^Editor_Group) {
	pane := g.pane
	if pane == nil do return
	g.pane = nil
	if pane.clear_input != nil do pane.clear_input(pane)
	if pane.set_visible != nil do pane.set_visible(pane, false)
	sh_show(pane.element, false)
}

group_focus :: proc(g: ^Editor_Group) {
	switch {
	case dom.has_class(g.element, "has-notice"): dom.focus(g.notice, true)
	case g.pane != nil && g.active != nil:
		if g.pane.focus != nil do g.pane.focus(g.pane)
		else do dom.focus(g.pane.element, true)
	case: dom.focus(g.element, true)
	}
}

// ---- why an editor cannot open ----

@(private = "file")
clear_notice :: proc(g: ^Editor_Group) {
	base.store_clear(&g.notice_store)
	dom.clear_children(g.notice)
	sh_show(g.notice, false)
	dom.remove_class(g.element, "has-notice")
	if g.pane != nil do sh_show(g.pane.element, true)
}

@(private = "file")
show_notice :: proc(g: ^Editor_Group, code, message: string) {
	clear_notice(g)
	if g.pane != nil {
		if g.pane.clear_input != nil do g.pane.clear_input(g.pane)
		sh_show(g.pane.element, false)
	}
	dom.add_class(g.element, "has-notice")
	sh_show(g.notice, true)
	icon := base.Theme_Icon{id = "error"}
	text := message
	Action :: struct {
		label: string,
		run:   proc(g: ^Editor_Group),
	}
	actions := make([dynamic]Action, context.temp_allocator)
	retry :: proc(g: ^Editor_Group) {group_reopen(g)}
	switch code {
	case "Binary":
		icon.id = "warning"
		text = "The file is not displayed in the text editor because it is either binary or uses an unsupported text encoding."
		append(&actions, Action{"Open Anyway", proc(g: ^Editor_Group) {
			if f := text_file_of_input(g.active.input); f != nil do f.accept_binary = true
			group_reopen(g)
		}})
	case "Too_Large":
		icon.id = "warning"
		text = "The file is not displayed in the text editor because it is very large. Opening it may take much memory."
		append(&actions, Action{"Open Anyway", proc(g: ^Editor_Group) {
			if f := text_file_of_input(g.active.input); f != nil do f.accept_large = true
			group_reopen(g)
		}}, Action{"Configure Limit", proc(g: ^Editor_Group) {
			run_command_by_id(g.area.w, "workbench.action.openSettings", "workbench.editorLargeFileConfirmation")
		}})
	case "Not_Found":
		text = "The editor could not be opened because the file was not found."
		if f := text_file_of_input(g.active.input); f != nil && f.kind == .File && g.active.input.type_id == TEXT_FILE_INPUT {
			append(&actions, Action{"Create File", create_missing_file})
		}
	case "Is_Directory": text = "The file is not displayed in the text editor because it is a directory."
	case:
		if text == "" do text = "The editor could not be opened due to an unexpected error."
		append(&actions, Action{"Try Again", retry})
	}
	box := sh_append(g.notice, "editor-placeholder-container")
	sh_icon(sh_append(box, "editor-placeholder-icon-container"), icon)
	dom.set_text_utf8(sh_append(sh_append(box, "editor-placeholder-label-container"), "", "span"), text)
	dom.set_attribute(g.notice, "aria-label", text)
	if len(actions) == 0 do return
	buttons := sh_append(box, "editor-placeholder-buttons-container")
	Button :: struct {
		group: ^Editor_Group,
		run:   proc(g: ^Editor_Group),
	}
	for action, i in actions {
		el := sh_append(buttons, "monaco-button monaco-text-button" if i == 0 else "monaco-button monaco-text-button secondary", "button")
		dom.set_text_utf8(el, action.label)
		b := new_clone(Button{g, action.run}, sh_heap())
		base.store_add(&g.notice_store, dom.add_listener(el, .Click, b, proc(data: rawptr, _: ^dom.Event) {
			b := (cast(^Button)data)^
			if b.group.active != nil do b.run(b.group)
		}))
		base.store_add(&g.notice_store, base.Disposable{b, 0, proc(data: rawptr, _: u64) {sh_free_later(data)}})
	}
}

// Shows the active editor again, for example after it could not be opened.
group_reopen :: proc(g: ^Editor_Group) {
	if g.active != nil do base.promise_release(group_show(g, g.active, {force_reload = true}))
}

@(private = "file")
create_missing_file :: proc(g: ^Editor_Group) {
	f := text_file_of_input(g.active.input)
	if f == nil do return
	Create :: struct {window, group: int}
	c := new_clone(Create{g.area.w.id, g.id}, sh_heap())
	p := platform.file_service_create_file(g.area.w.services.files, f.resource, nil, false)
	defer base.promise_release(p)
	_ = sh_then(p, c, proc(data: rawptr, _: platform.File_Stat, err: base.Error) {
		c := cast(^Create)data
		s := editors_in(c.window)
		if s == nil do return
		if err != nil do sh_report(s.w, err)
		else if g := area_group_by_id(s, c.group); g != nil do group_reopen(g)
	}, proc(data: rawptr) {free(data, sh_heap())})
}

// ---- view states ----

@(private)
group_save_view_state :: proc(g: ^Editor_Group) {
	if g.pane == nil || g.shown == nil || g.token != nil || g.pane.get_view_state == nil || dom.has_class(g.element, "has-notice") do return
	area_store_view_state(g.area, g, g.shown, g.pane.get_view_state(g.pane))
}

@(private = "file")
restore_view_state :: proc(g: ^Editor_Group) {
	if g.pane.restore_view_state == nil do return
	if state := area_view_state(g.area, g, g.shown); state != nil do g.pane.restore_view_state(g.pane, state)
}

// ---------------------------------------------------------------------------------------------------------------------
// Closing

// Closes without questions; dirty text must have been saved or reverted, or is open somewhere else.
group_remove :: proc(g: ^Editor_Group, e: ^Open_Editor, remember := true) {
	area := g.area
	if g.active == e do group_save_view_state(g)
	if remember do closed_editors_push(g, e)
	next: ^Open_Editor
	was_active := g.active == e
	if was_active && len(g.list) > 1 {
		if sh_bool(area.w, "workbench.editor.focusRecentEditorAfterClose", true) || len(g.mru) < 2 {
			next = g.mru[1] if g.mru[0] == e else g.mru[0]
		} else {
			i := group_index_of(g, e)
			next = g.list[i + 1] if i + 1 < len(g.list) else g.list[i - 1]
		}
	}
	input := editor_input_retain(e.input)
	defer editor_input_release(input)
	had_focus := group_has_focus(g)
	open_editor_free(e)
	if next != nil {
		base.promise_release(group_show(g, next, {preserve_focus = !had_focus, activation = .Preserve}))
	} else if was_active {
		group_cancel(g)
		base_ui.progress_bar_hide(g.progress)
		clear_notice(g)
		hide_pane(g)
		editor_input_release(g.shown)
		g.shown = nil
		dom.add_class(g.element, "empty")
		tabs_update(g.tabs)
		group_update_keys(g)
		area_active_changed(g)
		if had_focus do dom.focus(g.element, true)
	} else {
		tabs_update(g.tabs)
		group_update_keys(g)
	}
	base.fire(&area.w.editors.on_did_close_editor, input)
	area_dirty_changed(area)
	area_schedule_save(area)
	if len(g.list) == 0 && len(area.groups) > 1 && !area.keep_groups && sh_bool(area.w, "workbench.editor.closeEmptyGroups", true) do area_remove_group(area, g)
}

group_has_focus :: proc(g: ^Editor_Group) -> bool {
	active := dom.active_element(g.area.w.doc)
	return active != nil && dom.contains_composed(g.element, active)
}

// Puts another input in the place of an editor, for example after saving under a new name.
@(private)
group_replace :: proc(g: ^Editor_Group, e: ^Open_Editor, input: ^Editor_Input) {
	if e.input == input do return
	area_input_replaced(g, e.input, input)
	if other := group_find(g, input); other != nil && other != e {
		was_active := g.active == e
		group_remove(g, e, false)
		if was_active && area_has_group(g.area, g) do base.promise_release(group_show(g, other, {preserve_focus = true}))
		return
	}
	g.area.keep_groups = true
	defer g.area.keep_groups = false
	index, sticky, pinned, active := group_index_of(g, e), group_is_sticky(g, e), g.preview != e, g.active == e
	had_focus := group_has_focus(g)
	if active {
		// Same place in the text as before
		group_save_view_state(g)
		if state := area_view_state(g.area, g, e.input); state != nil do area_store_view_state(g.area, g, input, base.js_value_clone(state, sh_heap()))
	}
	base.promise_release(group_open(g, input, {index = index, pinned = pinned, sticky = sticky, inactive = !active, preserve_focus = !had_focus, activation = .Preserve}))
	if group_index_of(g, e) >= 0 do group_remove(g, e, false)
}

// ---------------------------------------------------------------------------------------------------------------------
// Context keys, in the scope of the group and, for the active one, of the window

@(private)
group_update_keys :: proc(g: ^Editor_Group) {
	apply_editor_keys(g, g.keys, g.active)
	if g.area.active == g do apply_editor_keys(g, g.area.w.services.context_keys, g.active)
}

@(private)
set_context :: proc(keys: ^platform.Context_Key_Service, key: string, value: base.Js_Value) {
	platform.context_key_set({service = keys, key = key}, value)
}

// `e` may be nil.
@(private)
apply_editor_keys :: proc(g: ^Editor_Group, keys: ^platform.Context_Key_Service, e: ^Open_Editor) {
	set :: set_context
	platform.context_key_service_begin_buffer_change_events(keys)
	defer platform.context_key_service_end_buffer_change_events(keys)
	index := group_index_of(g, e) if e != nil else -1
	set(keys, "groupEditorsCount", f64(len(g.list)))
	set(keys, "activeEditorGroupEmpty", len(g.list) == 0)
	set(keys, "activeEditorGroupLocked", g.locked)
	set(keys, "activeEditorIsPinned", index >= 0 && index < g.sticky)
	set(keys, "activeEditorIsNotPreview", e != nil && g.preview != e)
	set(keys, "activeEditorIsFirstInGroup", index == 0)
	set(keys, "activeEditorIsLastInGroup", index >= 0 && index == len(g.list) - 1)
	set(keys, "activeEditorIsDirty", e != nil && editor_input_is_dirty(e.input))
	set(keys, "activeEditorIsReadonly", e != nil && .Readonly in e.input.capabilities)
	set(keys, "activeEditorCanRevert", e != nil && e.input.revert != nil && .Untitled not_in e.input.capabilities)
	set(keys, "activeEditorCanSplitInGroup", e != nil && .Can_Split_In_Group in e.input.capabilities)
	set(keys, "textCompareEditorVisible", e != nil && e.input.type_id == DIFF_INPUT)
	set(keys, "textCompareEditorActive", e != nil && e.input.type_id == DIFF_INPUT)
	id := ""
	if e != nil do if d := get_editor_pane_descriptor(e.input.type_id); d != nil do id = d.id
	set(keys, "activeEditor", base.js_string(id, context.temp_allocator))
	count := 0
	resource: base.Uri
	if e != nil do if uri, ok := e.input.resource.?; ok {
		resource = uri
		count = len(editors_for_resource(g.area.w, uri))
	}
	set(keys, "activeEditorCanToggle", count > 1)
	set_resource_keys(g.area.w, keys, resource)
}

// The keys "resourceScheme", "resourceFilename" and so on, also for menus of features that act on a file.
set_resource_keys :: proc(w: ^Workbench, keys: ^platform.Context_Key_Service, resource: base.Uri) {
	text :: proc(keys: ^platform.Context_Key_Service, key, value: string) {
		if value == "" do set_context(keys, key, nil)
		else do set_context(keys, key, base.js_string(value, context.temp_allocator))
	}
	name := base.resources_basename(resource)
	text(keys, "resource", base.uri_to_string(resource, false, context.temp_allocator) if resource.scheme != "" else "")
	text(keys, "resourceScheme", resource.scheme)
	text(keys, "resourceFilename", name)
	text(keys, "resourceExtname", name[max(strings.last_index_byte(name, '.'), 0):] if strings.contains(name, ".") else "")
	text(keys, "resourcePath", base.uri_fs_path(resource, context.temp_allocator) if resource.scheme != "" else "")
	text(keys, "resourceDirname", base.uri_fs_path(base.resources_dirname(resource, context.temp_allocator), context.temp_allocator) if resource.scheme != "" else "")
	language := ""
	if resource.scheme != "" do language = ec.detect_language_id(w.editor_services.models, w.editor_services.languages, resource)
	text(keys, "resourceLangId", language)
	set_context(keys, "resourceSet", resource.scheme != "")
	set_context(keys, "isFileSystemResource", resource.scheme == base.SCHEMAS_FILE)
}
