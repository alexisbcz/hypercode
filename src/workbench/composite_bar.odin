// The icons of the activity bar and the tabs of the panel and the secondary side bar: one item per view container.
// Behaviour follows vscode/src/vs/workbench/browser/parts/compositeBar.ts (MIT).
package workbench

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"

@(private)
Composite_Bar :: struct {
	w:        ^Workbench,
	location: View_Container_Location,
	vertical: bool, // the activity bar
	icons:    bool, // icons instead of labels
	element:  ^dom.Element, // .composite-bar, retained
	list:     ^dom.Element,
	items:    [dynamic]^Composite_Item,
	more:     ^Composite_Item, // "Additional Views"
	overflow: [dynamic]^View_Container, // what does not fit, borrowed
	extent:   f64, // available width or height; 0 = not known yet
	dirty:    bool,
	store:    base.Disposable_Store,
}

@(private)
Composite_Item :: struct {
	bar:       ^Composite_Bar,
	container: ^View_Container, // nil for `more`
	element:   ^dom.Element, // li, retained
	label:     ^dom.Element,
	badge:     ^dom.Element,
	hover:     base_ui.Managed_Hover,
	store:     base.Disposable_Store,
	focused_before_click: bool,
}

// What is dragged: set as local_selection_transfer data.
@(private)
Dragged_Container :: struct {
	window: int,
	container: ^View_Container,
}
@(private)
Dragged_View :: struct {
	window: int,
	view: ^View,
}

@(private)
composite_bar_create :: proc(w: ^Workbench, parent: ^dom.Element, location: View_Container_Location, vertical, icons: bool) -> ^Composite_Bar {
	b := sh_new(Composite_Bar)
	b.w, b.location, b.vertical, b.icons = w, location, vertical, icons
	b.items.allocator, b.overflow.allocator = sh_heap(), sh_heap()
	b.element = sh_element(w.doc, "composite-bar")
	dom.append_child(parent, b.element)
	bar := sh_append(b.element, "monaco-action-bar vertical" if vertical else "monaco-action-bar")
	b.list = sh_append(bar, "actions-container", "ul")
	dom.set_attribute(b.list, "role", "tablist")
	dom.set_attribute(b.list, "aria-label", "Active View Switcher")
	dom.set_attribute(b.list, "aria-orientation", "vertical" if vertical else "horizontal")
	sh_listen(&b.store, b.list, .Key_Down, b, on_key_down)
	// Drops beside the items go to the end.
	sh_listen(&b.store, parent, .Drag_Over, b, on_bar_drag_over)
	sh_listen(&b.store, parent, .Drag_Leave, b, proc(data: rawptr, _: ^dom.Event) {show_insertion((^Composite_Bar)(data), nil, false)})
	sh_listen(&b.store, parent, .Drop, b, on_bar_drop)
	sh_listen(&b.store, parent, .Contextmenu, b, proc(data: rawptr, e: ^dom.Event) {
		b := (^Composite_Bar)(data)
		base_ui.event_helper_stop(e, true)
		views_show_bar_menu(b.w, b.location, nil, e)
	})
	return b
}

@(private)
composite_bar_destroy :: proc(b: ^Composite_Bar) {
	if b == nil do return
	for item in b.items do item_destroy(item)
	if b.more != nil do item_destroy(b.more)
	delete(b.items)
	delete(b.overflow)
	base.store_destroy(&b.store)
	sh_release(&b.element)
	sh_free_later(b)
}

@(private = "file")
item_destroy :: proc(item: ^Composite_Item) {
	base_ui.managed_hover_dispose(&item.hover)
	base.store_destroy(&item.store)
	sh_release(&item.element)
	sh_free_later(item)
}

// Renders the containers of the location again. Cheap when nothing changed, as items are reused.
@(private)
composite_bar_update :: proc(b: ^Composite_Bar) {
	wanted := views_bar_containers(b.w, b.location, context.temp_allocator)
	for i := len(b.items) - 1; i >= 0; i -= 1 {
		keep := false
		for c in wanted do if c == b.items[i].container do keep = true
		if !keep {
			item_destroy(b.items[i])
			ordered_remove(&b.items, i)
		}
	}
	for c, i in wanted {
		at := -1
		for item, j in b.items do if item.container == c do at = j
		item: ^Composite_Item
		if at < 0 {
			item = item_create(b, c)
			inject_at(&b.items, i, item)
		} else {
			item = b.items[at]
			ordered_remove(&b.items, at)
			inject_at(&b.items, i, item)
		}
		if at != i do dom.insert_before(b.list, item.element, dom.child_at(b.list, i))
		update_item(item)
	}
	composite_bar_layout(b, b.extent)
}

@(private = "file")
item_create :: proc(b: ^Composite_Bar, c: ^View_Container) -> ^Composite_Item {
	item := sh_new(Composite_Item)
	item.bar, item.container = b, c
	item.element = sh_element(b.w.doc, "action-item", "li")
	dom.set_attribute(item.element, "role", "tab" if c != nil else "button")
	dom.set_attribute(item.element, "tabindex", "0")
	dom.set_attribute(item.element, "draggable", "true" if c != nil else "false")
	if b.icons do dom.add_class(item.element, "icon")
	item.label = sh_append(item.element, "action-label", "a")
	item.badge = sh_append(item.element, "badge")
	dom.set_attribute(item.badge, "aria-hidden", "true")
	sh_append(item.badge, "badge-content")
	sh_show(item.badge, false)
	sh_append(item.element, "active-item-indicator")
	sh_listen(&item.store, item.element, .Mouse_Down, item, proc(data: rawptr, e: ^dom.Event) {
		item := (^Composite_Item)(data)
		if e.button == 0 do dom.add_class(item.element, "clicked")
	})
	sh_listen(&item.store, item.element, .Blur, item, proc(data: rawptr, _: ^dom.Event) {
		dom.remove_class((^Composite_Item)(data).element, "clicked")
	})
	sh_listen(&item.store, item.element, .Click, item, proc(data: rawptr, e: ^dom.Event) {
		base_ui.event_helper_stop(e, true)
		activate((^Composite_Item)(data))
	})
	if c == nil do return item
	sh_listen(&item.store, item.element, .Contextmenu, item, proc(data: rawptr, e: ^dom.Event) {
		item := (^Composite_Item)(data)
		base_ui.event_helper_stop(e, true)
		views_show_bar_menu(item.bar.w, item.bar.location, item.container, e)
	})
	sh_listen(&item.store, item.element, .Drag_Start, item, proc(data: rawptr, e: ^dom.Event) {
		item := (^Composite_Item)(data)
		if e.transfer == nil do return
		e.transfer.effect_allowed = {.Move}
		base_ui.apply_drag_image(e, container_title(item.container))
		drag_set_container(item.bar.w, item.container)
		dom.stop_propagation(e)
	})
	sh_listen(&item.store, item.element, .Drag_End, item, proc(data: rawptr, _: ^dom.Event) {
		show_insertion((^Composite_Item)(data).bar, nil, false)
		drag_clear()
	})
	// Holding a drag over an icon opens its container.
	sh_listen(&item.store, item.element, .Drag_Enter, item, proc(data: rawptr, _: ^dom.Event) {
		item := (^Composite_Item)(data)
		if drag_container(item.bar.w) == nil do views_open_on_drag(item.bar.w, item.container)
	})
	sh_listen(&item.store, item.element, .Drag_Leave, item, proc(data: rawptr, _: ^dom.Event) {
		views_open_on_drag((^Composite_Item)(data).bar.w, nil)
	})
	sh_listen(&item.store, item.element, .Drag_Over, item, proc(data: rawptr, e: ^dom.Event) {
		item := (^Composite_Item)(data)
		if !accepts_drag(item.bar) do return
		base_ui.event_helper_stop(e, true)
		if e.transfer != nil do e.transfer.drop_effect = .Move
		show_insertion(item.bar, item, drops_after(item, e))
	})
	sh_listen(&item.store, item.element, .Drop, item, proc(data: rawptr, e: ^dom.Event) {
		item := (^Composite_Item)(data)
		b := item.bar
		if !accepts_drag(b) do return
		base_ui.event_helper_stop(e, true)
		before := item.container
		if drops_after(item, e) {
			before = nil
			for other, i in b.items do if other == item && i + 1 < len(b.items) do before = b.items[i + 1].container
		}
		drop(b, before)
	})
	return item
}

@(private = "file")
update_item :: proc(item: ^Composite_Item) {
	b, c := item.bar, item.container
	title := container_title(c)
	if b.icons {
		icon := container_icon(c)
		dom.set_class_name(item.label, strings.concatenate({"action-label ", base.theme_icon_as_class_name(icon, context.temp_allocator)}, context.temp_allocator))
		dom.set_text_utf8(item.label, "")
	} else {
		dom.set_class_name(item.label, "action-label")
		dom.set_text_utf8(item.label, title)
	}
	active := views_active_container(b.w, b.location) == c
	shown := active && layout_is_visible(b.w, location_part(b.location))
	dom.toggle_class(item.element, "checked", shown)
	dom.set_attribute(item.element, "aria-selected", "true" if shown else "false")
	dom.set_attribute(item.element, "aria-expanded", "true" if shown else "false")
	badge, has_badge := container_badge(c)
	label := title
	sh_show(item.badge, has_badge)
	dom.toggle_class(item.element, "has-badge", has_badge)
	if has_badge {
		content := dom.first_element(item.badge)
		dom.set_class_name(content, "badge-content")
		dom.set_text_utf8(content, "")
		switch badge.kind {
		case .Number:
			text := fmt.tprint(badge.count)
			if badge.count > 999 do text = fmt.tprintf("%dk", badge.count / 1000)
			else if badge.count > 99 && b.vertical do text = "99+"
			dom.set_text_utf8(content, text)
			if badge.count == 0 do sh_show(item.badge, false)
		case .Icon:
			dom.add_class(content, base.theme_icon_as_class_name(badge.icon, context.temp_allocator))
		case .Progress:
			dom.add_class(content, base.theme_icon_as_class_name(base.CODICON_CLOCK, context.temp_allocator))
		case .Dot:
			dom.add_class(content, "dot")
		}
		if badge.tooltip != "" do label = fmt.tprintf("%s - %s", title, badge.tooltip)
	}
	open := c.descriptor.open_command.? or_else View_Open_Command{}
	command := open.id if open.id != "" else c.descriptor.id
	hover := sh_with_keybinding(b.w, label, command)
	dom.set_attribute(item.element, "aria-label", hover)
	set_hover(item, hover)
}

@(private = "file")
set_hover :: proc(item: ^Composite_Item, text: string) {
	if item.hover.data == nil {
		delegate := base_ui.get_default_hover_delegate(.Mouse if !item.bar.vertical else .Element)
		item.hover = base_ui.get_base_layer_hover_delegate().setup_managed_hover(base_ui.get_base_layer_hover_delegate().data, delegate, item.element, text, {})
	} else do base_ui.managed_hover_update(item.hover, text)
}

@(private = "file")
activate :: proc(item: ^Composite_Item) {
	b := item.bar
	if item.container == nil {
		views_show_overflow_menu(b.w, b.overflow[:], item.element)
		return
	}
	part := location_part(b.location)
	if views_active_container(b.w, b.location) == item.container && layout_is_visible(b.w, part) {
		if b.vertical && sh_string(b.w, "workbench.activityBar.iconClickBehavior", "toggle") == "toggle" {
			layout_set_visible(b.w, part, false)
			return
		}
		views_focus_container(b.w, item.container)
		return
	}
	views_open_container(b.w, item.container.descriptor.id, true)
}

// Hides the last items behind a "..." when they do not fit into `extent`.
@(private)
composite_bar_layout :: proc(b: ^Composite_Bar, extent: f64) {
	b.extent = extent
	clear(&b.overflow)
	for item in b.items do sh_show(item.element, true)
	if b.more != nil && b.more.element.parent != nil do dom.remove(b.more.element)
	if extent <= 0 || len(b.items) == 0 do return
	size :: proc(b: ^Composite_Bar, el: ^dom.Element) -> f64 {
		rect := dom.get_bounding_client_rect(el)
		m := dom.used_margin(el)
		return rect.h + m[0] + m[2] if b.vertical else rect.w + m[1] + m[3]
	}
	sizes := make([]f64, len(b.items), context.temp_allocator)
	total: f64
	for item, i in b.items {
		sizes[i] = size(b, item.element)
		total += sizes[i]
	}
	if total <= extent do return
	if b.more == nil {
		b.more = item_create(b, nil)
		dom.set_class_name(b.more.label, strings.concatenate({"action-label ", base.theme_icon_as_class_name(base.CODICON_MORE, context.temp_allocator)}, context.temp_allocator))
		set_hover(b.more, "Additional Views")
		dom.set_attribute(b.more.element, "aria-label", "Additional Views")
	}
	dom.append_child(b.list, b.more.element)
	total += size(b, b.more.element)
	active := views_active_container(b.w, b.location)
	#reverse for item, i in b.items {
		if total <= extent do break
		if item.container == active && len(b.items) > 1 do continue // always reachable at a glance
		sh_show(item.element, false)
		inject_at(&b.overflow, 0, item.container)
		total -= sizes[i]
	}
}

@(private)
composite_bar_focus :: proc(b: ^Composite_Bar) {
	active := views_active_container(b.w, b.location)
	for item in b.items do if item.container == active {
		dom.focus(item.element)
		return
	}
	if len(b.items) > 0 do dom.focus(b.items[0].element)
}

@(private = "file")
on_key_down :: proc(data: rawptr, e: ^dom.Event) {
	b := (^Composite_Bar)(data)
	k := base_ui.standard_keyboard_event(e)
	focused := dom.active_element(b.w.doc)
	list := make([dynamic]^Composite_Item, context.temp_allocator)
	at := -1
	add :: proc(list: ^[dynamic]^Composite_Item, item: ^Composite_Item) {
		if item.element.parent != nil && dom.style_get(item.element, .Display) != "none" do append(list, item)
	}
	for item in b.items do add(&list, item)
	if b.more != nil do add(&list, b.more)
	for item, i in list do if item.element == focused do at = i
	if at < 0 do return
	next, previous := base.Key_Code.Right_Arrow, base.Key_Code.Left_Arrow
	if b.vertical do next, previous = .Down_Arrow, .Up_Arrow
	#partial switch k.key_code {
	case next: dom.focus(list[(at + 1) %% len(list)].element)
	case previous: dom.focus(list[(at - 1) %% len(list)].element)
	case .Home: dom.focus(list[0].element)
	case .End: dom.focus(list[len(list) - 1].element)
	case .Enter, .Space: activate(list[at])
	case: return
	}
	base_ui.event_helper_stop(e, true)
}

// ---------------------------------------------------------------------------------------------------------------------
// Drag and drop

@(private = "file")
drops_after :: proc(item: ^Composite_Item, e: ^dom.Event) -> bool {
	r := dom.get_bounding_client_rect(item.element)
	return e.client_y > r.y + r.h / 2 if item.bar.vertical else e.client_x > r.x + r.w / 2
}

@(private = "file")
accepts_drag :: proc(b: ^Composite_Bar) -> bool {
	return drag_container(b.w) != nil || drag_view(b.w) != nil
}

@(private = "file")
show_insertion :: proc(b: ^Composite_Bar, target: ^Composite_Item, after: bool) {
	for item in b.items {
		dom.toggle_class(item.element, "drop-before", item == target && !after)
		dom.toggle_class(item.element, "drop-after", item == target && after)
	}
}

@(private = "file")
on_bar_drag_over :: proc(data: rawptr, e: ^dom.Event) {
	b := (^Composite_Bar)(data)
	if !accepts_drag(b) do return
	base_ui.event_helper_stop(e)
	if e.transfer != nil do e.transfer.drop_effect = .Move
	if len(b.items) > 0 do show_insertion(b, b.items[len(b.items) - 1], true)
}

@(private = "file")
on_bar_drop :: proc(data: rawptr, e: ^dom.Event) {
	b := (^Composite_Bar)(data)
	if !accepts_drag(b) do return
	base_ui.event_helper_stop(e, true)
	drop(b, nil)
}

@(private = "file")
drop :: proc(b: ^Composite_Bar, before: ^View_Container) {
	show_insertion(b, nil, false)
	w := b.w
	location := b.location
	container, view := drag_container(w), drag_view(w)
	drag_clear()
	if container != nil {
		if container != before do views_move_container(w, container, location, before)
	} else if view != nil do views_move_view_to_location(w, view, location, before)
}
