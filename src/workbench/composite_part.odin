// The primary and secondary side bar and the panel: a title with tabs and actions above the open view container, whose views are
// collapsible panes. Behaviour follows vscode/src/vs/workbench/browser/parts/{compositePart,paneCompositePart,views/viewPane}.ts (MIT).
package workbench

import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"
import "hc:platform_ui"

COMPOSITE_TITLE_HEIGHT :: 35.0

@(private)
Composite_Part :: struct {
	w:             ^Workbench,
	location:      View_Container_Location,
	element:       ^dom.Element, // .part, retained; the layout inserts it
	title:         ^dom.Element,
	label:         ^dom.Element, // side bar only
	tabs_element:  ^dom.Element,
	tabs:          ^Composite_Bar, // panel and secondary side bar
	actions:       ^dom.Element,
	view_actions:  ^dom.Element,
	global:        ^platform_ui.Menu_Workbench_Tool_Bar,
	content:       ^dom.Element,
	placeholder:   ^dom.Element,
	progress_bar:  ^base_ui.Progress_Bar, // of a merged view, or of the part
	shown:         ^View_Container,
	tool_bar:      ^platform_ui.Menu_Workbench_Tool_Bar, // of the merged view
	tool_bar_view: ^View,
	visible:       bool,
	width, height: f64,
	store:         base.Disposable_Store,
}

@(private)
composite_part_create :: proc(w: ^Workbench, location: View_Container_Location) -> ^Composite_Part {
	p := sh_new(Composite_Part)
	p.w, p.location = w, location
	classes := [View_Container_Location]string{.Side_Bar = "part sidebar", .Panel = "part basepanel panel", .Auxiliary_Bar = "part basepanel auxiliarybar"}
	labels := [View_Container_Location]string{.Side_Bar = "Primary Side Bar", .Panel = "Panel", .Auxiliary_Bar = "Secondary Side Bar"}
	menus := [View_Container_Location]platform.Menu_Id{.Side_Bar = platform.MENU_SIDEBAR_TITLE, .Panel = platform.MENU_PANEL_TITLE, .Auxiliary_Bar = platform.MENU_AUXILIARY_BAR_TITLE}
	p.element = sh_element(w.doc, classes[location])
	dom.set_attribute(p.element, "role", "complementary")
	dom.set_attribute(p.element, "aria-label", labels[location])
	dom.set_attribute(p.element, "tabindex", "-1")
	p.title = sh_append(p.element, "composite title")
	if location == .Side_Bar {
		p.label = sh_append(sh_append(p.title, "title-label"), "", "h2")
	} else {
		p.tabs_element = sh_append(p.title, "composite-bar-container")
		p.tabs = composite_bar_create(w, p.tabs_element, location, false, location == .Auxiliary_Bar)
	}
	p.actions = sh_append(p.title, "title-actions")
	p.view_actions = sh_append(p.title, "title-actions view-actions")
	global := sh_append(p.title, "global-actions")
	p.global = platform_ui.menu_workbench_tool_bar_create(global, menus[location], w.services)
	p.content = sh_append(p.element, "content")
	p.progress_bar = base_ui.progress_bar_create(p.content, platform_ui.DEFAULT_PROGRESS_BAR_STYLES)
	base_ui.progress_bar_hide(p.progress_bar)
	p.placeholder = sh_append(p.content, "empty-pane-message-area")
	dom.set_text_utf8(sh_append(p.placeholder, "empty-pane-message"), "Drag a view here to display.")
	sh_show(p.placeholder, false)
	if location == .Side_Bar {
		sh_listen(&p.store, p.title, .Contextmenu, p, proc(data: rawptr, e: ^dom.Event) {
			p := (^Composite_Part)(data)
			base_ui.event_helper_stop(e, true)
			if view := container_merged_view(p.shown); view != nil do views_show_view_menu(view, e)
			else do views_show_bar_menu(p.w, p.location, p.shown, e)
		})
	}
	// A view or container that is dropped on an empty part moves there.
	sh_listen(&p.store, p.content, .Drag_Over, p, proc(data: rawptr, e: ^dom.Event) {
		p := (^Composite_Part)(data)
		if p.shown != nil || drag_view(p.w) == nil && drag_container(p.w) == nil do return
		base_ui.event_helper_stop(e)
		dom.add_class(p.content, "drop-target")
	})
	sh_listen(&p.store, p.content, .Drag_Leave, p, proc(data: rawptr, _: ^dom.Event) {dom.remove_class((^Composite_Part)(data).content, "drop-target")})
	sh_listen(&p.store, p.content, .Drop, p, proc(data: rawptr, e: ^dom.Event) {
		p := (^Composite_Part)(data)
		dom.remove_class(p.content, "drop-target")
		view, c := drag_view(p.w), drag_container(p.w)
		if p.shown != nil || view == nil && c == nil do return
		base_ui.event_helper_stop(e, true)
		drag_clear()
		if c != nil do views_move_container(p.w, c, p.location)
		else do views_move_view_to_location(p.w, view, p.location)
	})
	return p
}

@(private)
composite_part_destroy :: proc(p: ^Composite_Part) {
	if p == nil do return
	composite_part_show(p, nil)
	platform_ui.menu_workbench_tool_bar_destroy(p.global)
	base_ui.progress_bar_destroy(p.progress_bar)
	composite_bar_destroy(p.tabs)
	base.store_destroy(&p.store)
	sh_release(&p.element)
	p.w.views.parts[p.location] = nil
	sh_free_later(p)
}

@(private)
composite_part_layout :: proc(p: ^Composite_Part, width, height: f64) {
	p.width, p.height = width, height
	composite_part_update_tabs(p, false)
	if p.shown != nil do container_layout(p.shown, width, max(0, height - COMPOSITE_TITLE_HEIGHT))
}

@(private)
composite_part_update_tabs :: proc(p: ^Composite_Part, render := true) {
	if p.tabs == nil do return
	if render do composite_bar_update(p.tabs)
	if p.width <= 0 do return
	taken := base_ui.get_total_width(p.global.container) + 8
	taken += dom.get_bounding_client_rect(p.actions).w + dom.get_bounding_client_rect(p.view_actions).w
	composite_bar_layout(p.tabs, max(60, p.width - taken))
}

@(private)
composite_part_show :: proc(p: ^Composite_Part, c: ^View_Container) {
	if p.shown == c do return
	if old := p.shown; old != nil {
		for view in old.views {
			view_remember_size(view)
			view_hide(view)
		}
		if old.element != nil && old.element.parent == p.content do dom.remove(old.element)
	}
	drop_title_tool_bar(p)
	p.shown = c
	sh_show(p.placeholder, c == nil)
	if c != nil {
		container_render(c)
		dom.append_child(p.content, c.element)
		container_layout(c, p.width, max(0, p.height - COMPOSITE_TITLE_HEIGHT))
		if p.visible do container_set_visible(c, true)
	}
	composite_part_update_title(p)
}

@(private)
composite_part_set_visible :: proc(p: ^Composite_Part, visible: bool) {
	if p.visible == visible do return
	p.visible = visible
	if p.shown != nil do container_set_visible(p.shown, visible)
}

@(private = "file")
drop_title_tool_bar :: proc(p: ^Composite_Part) {
	if p.tool_bar != nil do platform_ui.menu_workbench_tool_bar_destroy(p.tool_bar)
	p.tool_bar, p.tool_bar_view = nil, nil
}

@(private)
composite_part_update_title :: proc(p: ^Composite_Part) {
	c := p.shown
	merged := container_merged_view(c)
	if p.label != nil {
		text := container_title(c) if c != nil else ""
		if merged != nil && merged.title != text && !c.generated do text = joined(text, ": ", merged.title)
		if merged != nil && merged.description != "" do text = joined(text, " ", merged.description)
		dom.set_text_utf8(p.label, text)
	}
	if merged != p.tool_bar_view || c == nil {
		drop_title_tool_bar(p)
		if merged != nil && merged.context_keys != nil {
			p.tool_bar = platform_ui.menu_workbench_tool_bar_create(p.view_actions, platform.MENU_VIEW_TITLE, p.w.services, {workbench = {context_keys = merged.context_keys}})
			p.tool_bar_view = merged
		}
	}
	for x in p.w.views.containers do if x.location == p.location && x.tool_bar != nil && x != c {
		platform_ui.menu_workbench_tool_bar_destroy(x.tool_bar)
		x.tool_bar = nil
	}
	if c != nil && c.tool_bar == nil && c.context_keys != nil {
		c.tool_bar = platform_ui.menu_workbench_tool_bar_create(p.actions, platform.MENU_VIEW_CONTAINER_TITLE, p.w.services, {workbench = {context_keys = c.context_keys}})
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Containers

// Creates the element and the panes of a container that shows for the first time in this place.
@(private = "file")
container_render :: proc(c: ^View_Container) {
	w := c.w
	if c.context_keys == nil {
		c.context_keys = platform.context_key_service_create_scoped(w.services.context_keys)
		platform.context_key_service_create_key(c.context_keys, "viewContainer", c.descriptor.id)
	}
	if c.element != nil do return
	c.element = sh_element(w.doc, "composite viewlet")
	dom.set_id(c.element, c.descriptor.id)
	orientation := base_ui.Orientation.Vertical
	if c.location == .Panel && !panel_is_vertical(w) do orientation = .Horizontal
	c.pane_view = pane_view_create(c.element, orientation, Pane_Dnd{
		data     = c,
		can_drag = proc(data: rawptr, pane: ^Pane) -> bool {return !(^View)(pane.options.data).descriptor.cannot_move},
		on_start = proc(data: rawptr, pane: ^Pane, _: ^dom.Data_Transfer) {drag_set_view((^View_Container)(data).w, (^View)(pane.options.data))},
		on_end   = proc(data: rawptr, _: ^Pane) {drag_clear()},
		can_drop = proc(data: rawptr, _: ^Pane) -> bool {
			c := (^View_Container)(data)
			if view := drag_view(c.w); view != nil do return view.container == c || !view.descriptor.cannot_move
			return views_can_merge(drag_container(c.w), c)
		},
		on_drop  = proc(data: rawptr, over: ^Pane) {
			c := (^View_Container)(data)
			view, from := drag_view(c.w), drag_container(c.w)
			drag_clear()
			if view != nil do views_move_view(c.w, view, c, (^View)(over.options.data))
			else if views_can_merge(from, c) do views_merge_container(c.w, from, c, (^View)(over.options.data))
		},
	})
	base.store_add(&c.store, base.subscribe(&c.pane_view.on_did_drop, c, proc(data: rawptr, e: Pane_Drop_Event) {
		c := (^View_Container)(data)
		from, to := (^View)(e.from.options.data), (^View)(e.to.options.data)
		drag_clear()
		a, b := index_of(c, from), index_of(c, to)
		if a < 0 || b < 0 do return
		ordered_remove(&c.views, a)
		inject_at(&c.views, b, from)
		for view, i in c.views do view.order = f64(i)
		pane_view_move(c.pane_view, e.from, e.to)
		views_save(c.w.views)
	}))
	container_sync(c)
}

@(private = "file")
index_of :: proc(c: ^View_Container, view: ^View) -> int {
	for v, i in c.views do if v == view do return i
	return -1
}

// The panel at the left or right stacks its views.
@(private = "file")
panel_is_vertical :: proc(w: ^Workbench) -> bool {
	position := layout_panel_position(w)
	return position == .Left || position == .Right
}

@(private)
container_update_orientation :: proc(c: ^View_Container) {
	if c.pane_view == nil do return
	wanted := base_ui.Orientation.Vertical if c.location != .Panel || panel_is_vertical(c.w) else .Horizontal
	if c.pane_view.orientation != wanted do pane_view_flip_orientation(c.pane_view, c.height, c.width)
}

// Makes the panes match the views that should show.
@(private)
container_sync :: proc(c: ^View_Container) {
	pv := c.pane_view
	if pv == nil do return
	merged := container_merged_view(c)
	for view in c.views do if view.pane != nil && !view_shows(view) do view_drop_pane(view)
	at := 0
	fresh := make([dynamic]^View, context.temp_allocator)
	for view in c.views do if view_shows(view) {
		if view.pane == nil {
			view_make_pane(view)
			size := view.size
			if size <= 0 do size = view.descriptor.weight * 10
			if view.collapsed do size = DEFAULT_PANE_HEADER_SIZE
			pane_view_add(pv, view.pane, size, at)
			append(&fresh, view)
		} else if i := pane_view_index(pv, view.pane); i != at && i >= 0 {
			pane_view_move(pv, view.pane, pv.items[at].pane)
		}
		view_set_merged(view, view == merged)
		at += 1
	}
	dom.toggle_class(c.element, "merged-header", merged != nil)
	if c.width > 0 && c.height > 0 {
		pane_view_layout(pv, c.height, c.width)
		// Sizes by weight, for views without a remembered size
		weights: f64
		for view in fresh do if !view.collapsed && view.size <= 0 do weights += view.descriptor.weight
		if weights > 0 {
			used: f64
			for item in pv.items {
				view := (^View)(item.pane.options.data)
				if view.collapsed do used += DEFAULT_PANE_HEADER_SIZE
				else if view.size > 0 do used += view.size
			}
			room := max(0, pv.size - used)
			for view in fresh do if !view.collapsed && view.size <= 0 do pane_view_resize(pv, view.pane, room * view.descriptor.weight / weights)
		}
	}
	if part := c.w.views.parts[c.location]; part != nil && part.shown == c && part.visible do container_set_visible(c, true)
}

@(private)
container_layout :: proc(c: ^View_Container, width, height: f64) {
	first := c.width <= 0 || c.height <= 0
	c.width, c.height = width, height
	if c.element == nil do return
	dom.style_set_px(c.element, .Width, width)
	dom.style_set_px(c.element, .Height, height)
	if first && width > 0 && height > 0 {
		// Restores the sizes now that they fit
		pane_view_layout(c.pane_view, height, width)
		for view in c.views do if view.pane != nil && !view.collapsed && view.size > 0 do pane_view_resize(c.pane_view, view.pane, view.size)
	} else do pane_view_layout(c.pane_view, height, width)
}

@(private = "file")
container_set_visible :: proc(c: ^View_Container, visible: bool) {
	for view in c.views {
		if visible && view.pane != nil && (view.pane.expanded || view.merged) do view_show(view)
		else do view_hide(view)
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Views

@(private = "file")
view_show :: proc(view: ^View) {
	if view.visible do return
	view.visible = true
	platform.context_key_set(view.visible_key, true)
	if view.created && view.content.set_visible != nil do view.content.set_visible(view.content.data, true)
	base.fire(&view.on_did_change_visibility, true)
	base.fire(&view.w.views.on_did_change_view_visibility, view)
}

@(private)
view_hide :: proc(view: ^View) {
	if !view.visible do return
	view.visible = false
	platform.context_key_set(view.visible_key, false)
	if view.created && view.content.set_visible != nil do view.content.set_visible(view.content.data, false)
	base.fire(&view.on_did_change_visibility, false)
	base.fire(&view.w.views.on_did_change_view_visibility, view)
}

@(private = "file")
view_make_pane :: proc(view: ^View) {
	d := view.descriptor
	view.pane = pane_create(view.w.doc, {
		data              = view,
		title             = view.title,
		minimum_body_size = d.minimum_body_size,
		maximum_body_size = d.maximum_body_size,
		collapsed         = view.collapsed,
		orientation       = view.container.pane_view.orientation,
		render_header     = render_header,
		render_body       = render_body,
		layout_body       = layout_body,
	})
	pane := view.pane
	dom.set_id(pane.element, d.id)
	if view.context_keys == nil {
		view.context_keys = platform.context_key_service_create_scoped(view.w.services.context_keys, pane.element)
		platform.context_key_service_create_key(view.context_keys, "view", d.id)
	} else do dom.set_attribute(pane.element, platform.KEYBINDING_CONTEXT_ATTR, sh_int(view.context_keys.context_id))
	pane_render(pane)
	style_pane(view)
	base_ui.focus_tracker_init(&view.focus_tracker, pane.element)
	base.store_add(&pane.store, base.subscribe(&view.focus_tracker.on_did_focus, view, proc(data: rawptr, _: struct{}) {
		view := (^View)(data)
		view.container.last_focused = view
		platform.context_key_set(view.w.views.focused_view, view.descriptor.id)
		base.fire(&view.on_did_focus, struct{}{})
	}))
	base.store_add(&pane.store, base.subscribe(&view.focus_tracker.on_did_blur, view, proc(data: rawptr, _: struct{}) {
		view := (^View)(data)
		key := view.w.views.focused_view
		if sh_text(platform.context_key_get(key)) == view.descriptor.id do platform.context_key_reset(key)
	}))
	base.store_add(&pane.store, base.subscribe(&pane.on_did_change_expansion_state, view, proc(data: rawptr, expanded: bool) {
		view := (^View)(data)
		if !expanded do view_remember_size(view)
		view.collapsed = !expanded
		update_twisty(view)
		part := view.w.views.parts[view.container.location]
		if expanded && part != nil && part.shown == view.container && part.visible do view_show(view)
		else if !expanded do view_hide(view)
		if expanded do view_update_welcome(view)
	}))
}

// Removes the pane but keeps the content of the view, for another container or place.
@(private)
view_drop_pane :: proc(view: ^View) {
	pane := view.pane
	if pane == nil do return
	view_remember_size(view)
	view_hide(view)
	if part := view.w.views.parts[view.container.location]; part != nil && part.tool_bar_view == view do drop_title_tool_bar(part)
	if view.container.pane_view != nil do pane_view_remove(view.container.pane_view, pane)
	base_ui.focus_tracker_destroy(&view.focus_tracker)
	if view.tool_bar != nil do platform_ui.menu_workbench_tool_bar_destroy(view.tool_bar)
	if view.progress_bar != nil do base_ui.progress_bar_destroy(view.progress_bar)
	if view.welcome != nil do welcome_destroy(view.welcome)
	view.tool_bar, view.progress_bar, view.welcome, view.pane = nil, nil, nil, nil
	view.title_element, view.description_element, view.actions_element, view.twisty, view.message_element = nil, nil, nil, nil, nil
	view.merged = false
	if view.body != nil && view.body.parent != nil do dom.remove(view.body)
	pane_destroy(pane)
	if view.w.closing || view.body == nil do return
}

@(private = "file")
render_header :: proc(data: rawptr, pane: ^Pane, header: ^dom.Element) {
	view := (^View)(data)
	twisty := sh_append(header, "twisty-container")
	view.twisty = sh_icon(twisty, base.CODICON_CHEVRON_DOWN)
	icon := view.descriptor.icon if view.descriptor.icon.id != "" else container_icon(view.container)
	dom.add_class(sh_icon(header, icon), "icon")
	view.title_element = sh_append(header, "title", "h3")
	dom.set_text_utf8(view.title_element, view.title)
	view.description_element = sh_append(header, "description", "span")
	dom.set_text_utf8(view.description_element, view.description)
	view.actions_element = sh_append(header, "actions")
	view.tool_bar = platform_ui.menu_workbench_tool_bar_create(view.actions_element, platform.MENU_VIEW_TITLE, view.w.services, {workbench = {context_keys = view.context_keys}})
	stop :: proc(_: rawptr, e: ^dom.Event) {dom.prevent_default(e)} // clicks on buttons do not collapse the pane
	sh_listen(&pane.store, view.actions_element, .Click, nil, stop)
	sh_listen(&pane.store, header, .Contextmenu, view, proc(data: rawptr, e: ^dom.Event) {
		base_ui.event_helper_stop(e, true)
		views_show_view_menu((^View)(data), e)
	})
	view.progress_bar = base_ui.progress_bar_create(pane.element, platform_ui.DEFAULT_PROGRESS_BAR_STYLES)
	base_ui.progress_bar_hide(view.progress_bar)
	update_twisty(view)
}

@(private = "file")
update_twisty :: proc(view: ^View) {
	if view.twisty == nil do return
	icon := base.CODICON_CHEVRON_DOWN if view.pane.expanded else base.CODICON_CHEVRON_RIGHT
	dom.set_class_name(view.twisty, base.theme_icon_as_class_name(icon, context.temp_allocator))
}

@(private = "file")
style_pane :: proc(view: ^View) {
	in_panel := view.container.location == .Panel
	pane_style(view.pane, {
		drop_background   = "var(--vscode-panel-dropBackground, rgba(128, 128, 128, 0.5))" if in_panel else "var(--vscode-sideBar-dropBackground, rgba(128, 128, 128, 0.5))",
		header_foreground = "var(--vscode-panelSectionHeader-foreground)" if in_panel else "var(--vscode-sideBarSectionHeader-foreground)",
		header_background = "var(--vscode-panelSectionHeader-background)" if in_panel else "var(--vscode-sideBarSectionHeader-background)",
		header_border     = "var(--vscode-panelSectionHeader-border, transparent)" if in_panel else "var(--vscode-sideBarSectionHeader-border, transparent)",
		left_border       = "var(--vscode-panelSection-border, transparent)" if in_panel else "",
	})
}

@(private = "file")
render_body :: proc(data: rawptr, pane: ^Pane, body: ^dom.Element) {
	view := (^View)(data)
	view_update_message(view)
	if view.body == nil {
		view.body = sh_element(view.w.doc, "view-content")
		dom.set_attribute(view.body, "tabindex", "-1")
	}
	dom.append_child(body, view.body)
	if view.w.views.contents_ready do view_create_content(view)
	view_update_welcome(view)
}

@(private = "file")
view_create_content :: proc(view: ^View) {
	if view.created do return
	view.created = true
	if view.descriptor.create != nil do view.content = view.descriptor.create(view.descriptor.data, view.w, view)
	if view.visible && view.content.set_visible != nil do view.content.set_visible(view.content.data, true)
}

// The parts open before the features of phase `.Ready` start, but views need theirs: views that are open already get their content here.
@(private)
views_create_contents :: proc(w: ^Workbench) {
	w.views.contents_ready = true
	for i := 0; i < len(w.views.views); i += 1 {
		view := w.views.views[i]
		if view.body == nil || view.created do continue
		view_create_content(view)
		if view.height > 0 && view.content.layout != nil do view.content.layout(view.content.data, view.width, view.height)
		view_update_welcome(view)
	}
}

// The other end of views_create_contents: the contents may use their features to the last moment, so they go first. Their state is saved already.
@(private)
views_destroy_contents :: proc(w: ^Workbench) {
	w.views.contents_ready = false
	for view in w.views.views do if view.created {
		view_hide(view)
		content := view.content
		view.content, view.created = {}, false
		if content.destroy != nil do content.destroy(content.data)
	}
}

@(private)
view_update_message :: proc(view: ^View) {
	pane := view.pane
	if pane == nil || pane.body == nil do return
	if view.message == "" {
		if view.message_element != nil {
			dom.remove(view.message_element)
			dom.destroy(view.message_element)
			view.message_element = nil
		}
	} else {
		if view.message_element == nil {
			view.message_element = dom.create_element(view.w.doc, "div")
			dom.set_class_name(view.message_element, "view-message")
			dom.insert_before(pane.body, view.message_element, pane.body.first)
		}
		dom.clear_children(view.message_element)
		render_linked_text(view.w, view.message_element, view.message)
	}
	if view.height > 0 do layout_body(view, pane, base_ui.get_client_area(pane.body).height, view.width)
}

@(private = "file")
layout_body :: proc(data: rawptr, pane: ^Pane, height, width: f64) {
	view := (^View)(data)
	h := height
	if view.message_element != nil do h = max(0, h - base_ui.get_total_height(view.message_element))
	view.width, view.height = width, h
	if view.body == nil do return
	dom.style_set_px(view.body, .Height, h)
	dom.style_set_px(view.body, .Width, width)
	if view.created && view.content.layout != nil do view.content.layout(view.content.data, width, h)
	if view.welcome != nil do dom.toggle_class(view.welcome.element, "wide", width > 640)
}

@(private = "file")
view_set_merged :: proc(view: ^View, merged: bool) {
	if view.merged == merged do return
	view.merged = merged
	dom.toggle_class(view.pane.element, "merged-header", merged)
	pane_set_header_visible(view.pane, !merged)
	if merged && !view.pane.expanded {
		pane_set_expanded(view.pane, true)
	}
	view_update_progress(view)
}

// ---------------------------------------------------------------------------------------------------------------------
// Text with links, and welcome content

@(private = "file")
Text_Link :: struct {
	w:    ^Workbench,
	href: string, // owned
}

// Appends text whose links are written "[label](command:id)". Commands and URLs both work: only for texts of the program.
render_linked_text :: proc(w: ^Workbench, parent: ^dom.Element, text: string) {
	for node in base.parse_linked_text(text, context.temp_allocator) {
		if node.href == "" {
			base_ui.render_label_with_icons(parent, base.string_to_utf16(node.label, context.temp_allocator))
			continue
		}
		a := sh_append(parent, "monaco-link", "a")
		dom.set_text_utf8(a, node.label)
		dom.set_attribute(a, "tabindex", "0")
		dom.set_attribute(a, "role", "button" if strings.has_prefix(node.href, "command:") else "link")
		if node.title != "" do dom.set_attribute(a, "title", node.title)
		// Ends with the element: the document owns the listener, the link lives in the window's store.
		link := sh_new(Text_Link)
		link.w, link.href = w, sh_clone(node.href)
		dom.set_data(a, "link", link)
		base.store_add(&w.store, base.to_disposable(link, proc(data: rawptr) {
			link := (^Text_Link)(data)
			sh_drop(link.href)
			free(link, sh_heap())
		}))
		_ = dom.add_listener(a, .Click, link, proc(data: rawptr, e: ^dom.Event) {
			base_ui.event_helper_stop(e, true)
			open_link((^Text_Link)(data).w, (^Text_Link)(data).href)
		})
		_ = dom.add_listener(a, .Key_Down, link, proc(data: rawptr, e: ^dom.Event) {
			if e.key != "Enter" && e.key != " " do return
			base_ui.event_helper_stop(e, true)
			open_link((^Text_Link)(data).w, (^Text_Link)(data).href)
		})
	}
}

// A link of the program itself: commands are allowed.
open_link :: proc(w: ^Workbench, href: string) {
	base.promise_release(platform.opener_service_open(w.services.opener, href, {allow_commands = true, from_user_gesture = true}))
}

@(private)
Welcome :: struct {
	view:    ^View,
	element: ^dom.Element, // retained
	buttons: [dynamic]^Welcome_Button,
	items:   int,
	keys:    base.Js_Set(string),
	store:   base.Disposable_Store,
}

@(private = "file")
Welcome_Button :: struct {
	w:      ^Workbench,
	button: ^base_ui.Button,
	href:   string, // owned
	when_:  ^platform.Context_Key_Expression, // precondition of the command
	listener: base.Disposable,
}

@(private)
welcome_create :: proc(view: ^View) -> ^Welcome {
	h := sh_new(Welcome)
	h.view = view
	h.buttons.allocator = sh_heap()
	base.js_set_init(&h.keys, sh_heap())
	h.element = sh_element(view.w.doc, "welcome-view")
	dom.append_child(view.pane.body, h.element)
	for c in registry().welcome do if c.view_id == view.descriptor.id {
		for key in platform.context_key_expression_keys(c.when_, context.temp_allocator) do base.js_set_add(&h.keys, key)
	}
	base.store_add(&h.store, platform.context_key_service_subscribe(view.w.services.context_keys, h, proc(data: rawptr, e: platform.Context_Key_Change_Event) {
		h := (^Welcome)(data)
		if platform.context_key_change_event_affects_some(e, &h.keys) {
			welcome_render(h)
			view_update_welcome(h.view)
		}
	}))
	welcome_render(h)
	return h
}

@(private = "file")
welcome_destroy :: proc(h: ^Welcome) {
	base.store_destroy(&h.store)
	clear_welcome(h)
	delete(h.buttons)
	base.js_set_destroy(&h.keys)
	sh_release(&h.element)
	sh_free_later(h)
}

@(private = "file")
clear_welcome :: proc(h: ^Welcome) {
	for b in h.buttons {
		base.dispose(&b.listener)
		base_ui.button_destroy(b.button)
		sh_drop(b.href)
		sh_free_later(b)
	}
	clear(&h.buttons)
	dom.clear_children(h.element)
}

@(private)
welcome_has_content :: proc(h: ^Welcome) -> bool {return h.items > 0}

@(private)
welcome_focus :: proc(h: ^Welcome) {
	if len(h.buttons) > 0 do base_ui.button_focus(h.buttons[0].button)
	else if h.view.pane.header != nil do dom.focus(h.view.pane.header)
}

@(private = "file")
welcome_render :: proc(h: ^Welcome) {
	w := h.view.w
	clear_welcome(h)
	h.items = 0
	list := make([dynamic]View_Welcome_Content, context.temp_allocator)
	has_specific := false
	for c in registry().welcome do if c.view_id == h.view.descriptor.id {
		if !platform.context_key_service_context_matches_rules(w.services.context_keys, c.when_) do continue
		if c.when_ != nil do has_specific = true
		at := len(list)
		for at > 0 && list[at - 1].order > c.order do at -= 1
		inject_at(&list, at, c)
	}
	for c in list {
		if c.when_ == nil && has_specific do continue // the default gives way
		h.items += 1
		content := sh_append(h.element, "welcome-view-content")
		rest := c.content
		for raw in strings.split_lines_iterator(&rest) {
			line := strings.trim_space(raw)
			if line == "" do continue
			nodes := base.parse_linked_text(line, context.temp_allocator)
			if len(nodes) == 1 && nodes[0].href != "" {
				b := sh_new(Welcome_Button)
				b.w, b.href = w, sh_clone(nodes[0].href)
				box := sh_append(content, "button-container")
				b.button = base_ui.button_create(box, {styles = platform_ui.DEFAULT_BUTTON_STYLES, support_icons = true, title = nodes[0].title})
				base_ui.button_set_label(b.button, nodes[0].label)
				b.listener = base.subscribe(&b.button.on_did_click, b, proc(data: rawptr, _: ^dom.Event) {
					b := (^Welcome_Button)(data)
					open_link(b.w, b.href)
				})
				if id, ok := command_of_link(b.href); ok {
					if command, known := platform.menu_registry_get_command(id); known && command.precondition != nil {
						b.when_ = command.precondition
						base_ui.button_set_enabled(b.button, platform.context_key_service_context_matches_rules(w.services.context_keys, b.when_))
						for key in platform.context_key_expression_keys(b.when_, context.temp_allocator) do base.js_set_add(&h.keys, key)
					}
				}
				append(&h.buttons, b)
			} else do render_linked_text(w, sh_append(content, "", "p"), line)
		}
	}
}

@(private = "file")
command_of_link :: proc(href: string) -> (id: string, ok: bool) {
	if !strings.has_prefix(href, "command:") do return
	id = href[len("command:"):]
	if q := strings.index_byte(id, '?'); q >= 0 do id = id[:q]
	return id, true
}
