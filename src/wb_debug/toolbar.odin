// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/browser/{debugToolBar,debugActionViewItems,debugViewlet}.ts (MIT).
// The buttons that control the program: floating over the window, or in the title of the side bar. Also the choice of a configuration in
// that title, and the choice of a session.
package wb_debug

import "core:fmt"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"
import "hc:platform_ui"
import wb "hc:workbench"

@(private = "file")
X_KEY :: "debug.actionswidgetposition"
@(private = "file")
Y_KEY :: "debug.actionswidgety"

@(private)
Toolbar :: struct {
	d:                  ^Debug,
	element:            ^dom.Element, // retained
	grip:               ^dom.Element,
	bar:                ^platform_ui.Menu_Workbench_Tool_Bar,
	visible:            bool,
	x:                  f64, // of the middle, as a part of the width
	y:                  f64,
	dragging:           bool,
	from_x, from_y:     f64, // of the pointer
	origin_x, origin_y: f64,
	timer:              base.Timer,
	place_timer:        base.Timer,
	store:              base.Disposable_Store,
	drag:               base.Disposable_Store,
}

@(private = "file")
default_y :: proc(w: ^wb.Workbench) -> f64 {return wb.layout_part_rect(w, .Title_Bar).h if wb.layout_is_visible(w, .Title_Bar) else 0}

@(private)
toolbar_create :: proc(d: ^Debug) {
	w := d.w
	t := wb.sh_new(Toolbar)
	d.toolbar = t
	t.d = d
	t.store.items.allocator, t.drag.items.allocator = heap(), heap()
	t.x = clamp(platform.storage_service_get_number(w.services.storage, X_KEY, .Profile, 0.5), 0, 1)
	t.y = platform.storage_service_get_number(w.services.storage, Y_KEY, .Profile, -1)
	t.element = wb.sh_element(w.doc, "debug-toolbar")
	dom.set_attribute(t.element, "role", "toolbar")
	dom.set_attribute(t.element, "aria-label", "Debug Toolbar")
	t.grip = wb.sh_append(t.element, "drag-area codicon codicon-gripper")
	host := wb.sh_append(t.element, "action-bar-container")
	t.bar = platform_ui.menu_workbench_tool_bar_create(host, platform.MENU_DEBUG_TOOL_BAR, w.services, {primary_group = {is_primary = proc(_: rawptr, _: string) -> bool {return true}}})
	base.store_add(&t.store, base.subscribe(&t.bar.on_did_change_menu_items, t, proc(data: rawptr, _: ^platform_ui.Menu_Workbench_Tool_Bar) {place_soon((^Toolbar)(data))}))
	wb.sh_show(t.element, false)
	dom.append_child(w.container, t.element)

	wb.sh_listen(&t.store, t.grip, .Dblclick, t, proc(data: rawptr, e: ^dom.Event) {
		t := (^Toolbar)(data)
		dom.prevent_default(e)
		t.x, t.y = 0.5, -1
		place(t)
		remember(t)
	})
	wb.sh_listen(&t.store, t.grip, .Mouse_Down, t, proc(data: rawptr, e: ^dom.Event) {
		t := (^Toolbar)(data)
		if e.button != 0 || t.dragging do return
		dom.prevent_default(e)
		box := dom.get_bounding_client_rect(t.element)
		t.dragging = true
		t.from_x, t.from_y = e.client_x, e.client_y
		t.origin_x, t.origin_y = box.x + box.w / 2, box.y
		dom.add_class(t.grip, "dragged")
		root := t.d.w.doc.html
		wb.sh_listen(&t.drag, root, .Mouse_Move, t, proc(data: rawptr, e: ^dom.Event) {
			t := (^Toolbar)(data)
			if !t.dragging do return
			// The editors below must not select text
			dom.prevent_default(e)
			dom.stop_propagation(e)
			width := max(dom.get_bounding_client_rect(t.d.w.container).w, 1)
			t.x = clamp((t.origin_x + e.client_x - t.from_x) / width, 0, 1)
			t.y = max(t.origin_y + e.client_y - t.from_y, 0)
			place(t)
		}, true)
		wb.sh_listen(&t.drag, root, .Mouse_Up, t, proc(data: rawptr, _: ^dom.Event) {
			t := (^Toolbar)(data)
			if !t.dragging do return
			t.dragging = false
			dom.remove_class(t.grip, "dragged")
			remember(t)
			// The store has the listener that runs now
			base.set_timeout(0, to_data(t.d.handle), proc(data: rawptr) {
				if d := get_debug(to_handle(data)); d != nil && d.toolbar != nil && !d.toolbar.dragging do base.store_clear(&d.toolbar.drag)
			})
		}, true)
	})
	base.store_add(&t.store, base.subscribe(&d.on_did_change, t, proc(data: rawptr, c: Change) {
		if c.kinds & {.State, .Sessions, .Focus} != {} do update_soon((^Toolbar)(data))
	}))
	base.store_add(&t.store, base.subscribe(&w.services.configuration.on_did_change_configuration, t, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		if wb.sh_affects(e, "debug", "workbench", "window") do update_soon((^Toolbar)(data))
	}))
	base.store_add(&t.store, base.subscribe(&w.services.layout.on_did_layout_active_container, t, proc(data: rawptr, _: platform.Dimension) {place_soon((^Toolbar)(data))}))
}

@(private)
toolbar_destroy :: proc(d: ^Debug) {
	t := d.toolbar
	if t == nil do return
	d.toolbar = nil
	wb.sh_clear_timer(&t.timer)
	wb.sh_clear_timer(&t.place_timer)
	base.store_destroy(&t.drag)
	base.store_destroy(&t.store)
	platform_ui.menu_workbench_tool_bar_destroy(t.bar)
	wb.sh_release(cast(^^dom.Node)&t.element)
	free(t, heap())
}

// A step lets the program run for a moment: that alone must not make the buttons blink.
@(private = "file")
update_soon :: proc(t: ^Toolbar) {
	if t.timer != {} do return
	t.timer = base.set_timeout(20, t, proc(data: rawptr) {
		t := (^Toolbar)(data)
		t.timer = {}
		d := t.d
		visible := debug_state(d) != .Inactive && wb.sh_string(d.w, "debug.toolBarLocation", "floating") == "floating"
		if visible && len(d.sessions) > 0 {
			live := live_sessions(d)
			hidden := len(live) > 0
			for s in live do if !s.hide_toolbar do hidden = false
			if hidden do visible = false
		}
		if visible != t.visible {
			t.visible = visible
			wb.sh_show(t.element, visible)
		}
		if visible do place(t)
	})
}

@(private = "file")
place_soon :: proc(t: ^Toolbar) {
	if t.place_timer != {} do return
	t.place_timer = base.set_timeout(0, t, proc(data: rawptr) {
		t := (^Toolbar)(data)
		t.place_timer = {}
		place(t)
	})
}

@(private = "file")
place :: proc(t: ^Toolbar) {
	if !t.visible do return
	w := t.d.w
	window := dom.get_bounding_client_rect(w.container)
	box := dom.get_bounding_client_rect(t.element)
	top := default_y(w)
	y := t.y if t.y >= 0 else top
	// Over the title bar and the tabs, not over the text
	most := top + (35 if wb.sh_string(w, "workbench.editor.showTabs", "multiple") != "none" else 0)
	least_x := 70.0 if y < top else 0.0 // the buttons of the window
	dom.style_set_px(t.element, .Left, clamp(t.x * window.w - box.w / 2, least_x, max(window.w - box.w, least_x)))
	dom.style_set_px(t.element, .Top, clamp(y, 0, most))
}

@(private = "file")
remember :: proc(t: ^Toolbar) {
	s := t.d.w.services.storage
	platform.storage_service_store(s, X_KEY, t.x, .Profile, .Machine)
	if t.y < 0 do platform.storage_service_remove(s, Y_KEY, .Profile)
	else do platform.storage_service_store(s, Y_KEY, t.y, .Profile, .Machine)
}

// ---- Choices in tool bars

@(private = "file")
Choice_Item :: struct {
	using item: base_ui.Base_Action_View_Item, // first field
	d:          Handle,
	sessions:   bool, // else configurations
	play:       ^dom.Element,
	box:        ^base_ui.Select_Box,
	values:     [dynamic]Choice_Value,
	store_:     base.Disposable_Store,
	busy:       bool,
}

@(private = "file")
Choice_Value :: struct {
	kind:         enum u8 {
		None, // a line, or a title
		Entry,
		Add_Configuration,
		Session,
	},
	folder, name: string, // owned
	session:      Handle,
}

@(private = "file")
values_clear :: proc(c: ^Choice_Item) {
	for v in c.values {
		wb.sh_drop(v.folder)
		wb.sh_drop(v.name)
	}
	clear(&c.values)
}

@(private = "file")
choice_create :: proc(data: rawptr, action: ^base.Action, options: base_ui.Action_View_Item_Options, services: ^platform.Services, doc: ^dom.Document) -> ^base_ui.Base_Action_View_Item {
	d := debug_of(wb.workbench_of(services))
	if d == nil do return nil
	c := wb.sh_new(Choice_Item)
	base_ui.base_action_view_item_init(c, nil, action, options)
	c.d, c.sessions = d.handle, data != nil
	c.values.allocator, c.store_.items.allocator = heap(), heap()
	c.render = choice_render
	c.update_enabled = proc(_: ^base_ui.Base_Action_View_Item) {}
	c.focus = proc(item: ^base_ui.Base_Action_View_Item, _: bool) {
		c := (^Choice_Item)(item)
		if c.play != nil do dom.focus(c.play)
		else if c.box != nil do base_ui.select_box_focus(c.box)
	}
	c.blur = proc(item: ^base_ui.Base_Action_View_Item) {
		c := (^Choice_Item)(item)
		if c.box != nil do base_ui.select_box_blur(c.box)
	}
	c.destroy = proc(item: ^base_ui.Base_Action_View_Item) {
		c := (^Choice_Item)(item)
		base.store_destroy(&c.store_)
		if c.box != nil do base_ui.select_box_destroy(c.box)
		values_clear(c)
		delete(c.values)
		base_ui.base_action_view_item_deinit(c)
		wb.sh_free_later(c)
	}
	return c
}

@(private = "file")
choice_render :: proc(item: ^base_ui.Base_Action_View_Item, container: ^dom.Element) {
	c := (^Choice_Item)(item)
	d := get_debug(c.d)
	if d == nil do return
	dom.add_class(container, "start-debug-action-item" if !c.sessions else "focus-session-action-item")
	c.element = container
	_ = dom.node_retain(container)
	if !c.sessions {
		c.play = wb.sh_append(container, "codicon codicon-debug-start", "a")
		dom.set_attribute(c.play, "role", "button")
		dom.set_attribute(c.play, "tabindex", "0")
		label := wb.sh_with_keybinding(d.w, "Start Debugging", "workbench.action.debug.start")
		dom.set_attribute(c.play, "title", label)
		dom.set_attribute(c.play, "aria-label", label)
		wb.sh_listen(&c.store_, c.play, .Click, c, proc(data: rawptr, _: ^dom.Event) {start(get_debug((^Choice_Item)(data).d))})
		wb.sh_listen(&c.store_, c.play, .Key_Down, c, proc(data: rawptr, e: ^dom.Event) {
			if e.key != "Enter" && e.key != " " do return
			dom.prevent_default(e)
			start(get_debug((^Choice_Item)(data).d))
		})
	}
	holder := wb.sh_append(container, "configuration")
	c.box = base_ui.select_box_create(d.w.doc, nil, 0, platform_ui.context_view_provider(d.w.services), platform_ui.DEFAULT_SELECT_BOX_STYLES, {aria_label = "Debug Session" if c.sessions else "Debug Launch Configurations"})
	base_ui.select_box_render(c.box, holder)
	base.store_add(&c.store_, base_ui.select_box_on_did_select(c.box, c, proc(data: rawptr, e: base_ui.Select_Data) {
		c := (^Choice_Item)(data)
		d := get_debug(c.d)
		if d == nil || c.busy || e.index < 0 || e.index >= len(c.values) do return
		v := c.values[e.index]
		switch v.kind {
		case .None: choice_fill(c)
		case .Entry: select_configuration(d, launch_by_folder(d, v.folder), v.name)
		case .Add_Configuration:
			l := launch_by_folder(d, v.folder)
			choice_fill(c)
			if l != nil do add_configuration(d, l)
		case .Session:
			if s := get_session(v.session); s != nil do focus(d, nil, nil, s, {explicit = true})
		}
	}))
	base.store_add(&c.store_, base.subscribe(&d.on_did_change, c, proc(data: rawptr, change: Change) {
		c := (^Choice_Item)(data)
		wanted: bit_set[Change_Kind] = {.Sessions, .Focus} if c.sessions else {.Launches}
		if change.kinds & wanted != {} do choice_fill(c)
	}))
	choice_fill(c)
}

@(private = "file")
start :: proc(d: ^Debug) {
	if d != nil do wb.run_command_by_id(d.w, "workbench.action.debug.start")
}

@(private = "file")
choice_fill :: proc(c: ^Choice_Item) {
	d := get_debug(c.d)
	if d == nil || c.box == nil do return
	values_clear(c)
	options := make([dynamic]base_ui.Select_Option_Item, context.temp_allocator)
	selected := 0
	if c.sessions {
		focused := focused_session(d)
		// A child that is not shown stands for its parent
		if focused != nil && !wb.sh_bool(d.w, "debug.showSubSessionsInToolBar") {
			for {
				up := get_session(focused.parent)
				if up == nil do break
				focused = up
			}
		}
		for s in sessions_shown(d) {
			if s == focused do selected = len(options)
			append(&options, base_ui.Select_Option_Item{text = one_line(session_label(s), 100)})
			append(&c.values, Choice_Value{kind = .Session, session = s.handle})
		}
	} else {
		launch := selected_launch(d)
		several := len(d.launches) > 1 && len(d.w.workspace.folders) > 1
		group, has_group := "", false
		for e in all_entries(d) {
			if has_group && e.group != group {
				append(&options, base_ui.Select_Option_Item{text = SEPARATOR, is_disabled = true})
				append(&c.values, Choice_Value{})
			}
			group, has_group = e.group, true
			if e.launch == launch && e.name == d.selected_name do selected = len(options)
			text := one_line(e.name, 100)
			if folder := launch_folder(e.launch); several && folder != nil do text = fmt.tprintf("%s (%s)", text, folder.name)
			append(&options, base_ui.Select_Option_Item{text = text})
			append(&c.values, Choice_Value{kind = .Entry, folder = wb.sh_clone(e.launch.folder), name = wb.sh_clone(e.name)})
		}
		if len(options) == 0 {
			append(&options, base_ui.Select_Option_Item{text = "No Configurations"})
			append(&c.values, Choice_Value{})
		}
		append(&options, base_ui.Select_Option_Item{text = SEPARATOR, is_disabled = true})
		append(&c.values, Choice_Value{})
		for l in d.launches do if l.folder != "" || len(d.launches) == 1 {
			folder := launch_folder(l)
			append(&options, base_ui.Select_Option_Item{text = fmt.tprintf("Add Config (%s)...", folder.name) if several && folder != nil else "Add Configuration..."})
			append(&c.values, Choice_Value{kind = .Add_Configuration, folder = wb.sh_clone(l.folder)})
		}
	}
	c.busy = true
	base_ui.select_box_set_options(c.box, options[:], selected)
	c.busy = false
	if c.sessions && c.element != nil do wb.sh_show(c.element, len(options) > 1)
}

@(private = "file")
SEPARATOR :: "─────────"

// The own items of the tool bars of a window.
@(private)
toolbar_items_register :: proc(d: ^Debug) {
	service := d.w.ui.action_view_items
	configurations := platform_ui.Action_View_Item_Factory{nil, choice_create}
	sessions := platform_ui.Action_View_Item_Factory{rawptr(uintptr(1)), choice_create}
	base.store_add(&d.store, platform_ui.action_view_item_service_register(service, platform.MENU_VIEW_CONTAINER_TITLE, "workbench.action.debug.start", configurations))
	base.store_add(&d.store, platform_ui.action_view_item_service_register(service, platform.MENU_DEBUG_TOOL_BAR, FOCUS_SESSION, sessions))
	base.store_add(&d.store, platform_ui.action_view_item_service_register(service, platform.MENU_VIEW_CONTAINER_TITLE, FOCUS_SESSION, sessions))
}
