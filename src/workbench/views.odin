// View containers and their views: which exist, where they are, which is open. The parts that show them are in composite_part.odin.
// Behaviour follows vscode/src/vs/workbench/services/views and .../browser/parts/views (MIT).
package workbench

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"
import "hc:platform_ui"

View_Badge_Kind :: enum u8 {
	Number,
	Icon,
	Progress, // a clock
	Dot,
}

// Strings are copied.
View_Badge :: struct {
	kind:    View_Badge_Kind,
	count:   int,
	icon:    base.Theme_Icon,
	tooltip: string, // "3 pending changes"
}

// A view of this window. The feature fills `body` in View_Descriptor.create.
View :: struct {
	w:                        ^Workbench,
	descriptor:               ^View_Descriptor,
	container:                ^View_Container, // where it is now
	body:                     ^dom.Element, // for the content, .view-content; nil until the view showed
	context_keys:             ^platform.Context_Key_Service, // of the pane and its toolbar: pass it to lists and menus of the view
	title:                    string, // owned; view_set_title
	description:              string, // owned; view_set_description
	visible:                  bool, // the body is on the screen
	width, height:            f64, // of the body
	content:                  View_Content,
	on_did_change_visibility: base.Emitter(bool),
	on_did_focus:             base.Emitter(struct{}),

	// Private to views.odin and composite_part.odin
	created:                  bool,
	available:                bool, // when_ is true
	hidden:                   bool, // by the user
	order:                    f64,
	collapsed:                bool,
	size:                     f64, // the last height of the pane; 0 = never open
	empty:                    bool, // shows the welcome content
	badge:                    Maybe(View_Badge), // strings owned
	message:                  string, // owned
	pane:                     ^Pane,
	title_element:            ^dom.Element,
	description_element:      ^dom.Element,
	actions_element:          ^dom.Element,
	twisty:                   ^dom.Element,
	tool_bar:                 ^platform_ui.Menu_Workbench_Tool_Bar,
	welcome:                  ^Welcome,
	message_element:          ^dom.Element,
	progress_bar:             ^base_ui.Progress_Bar,
	progress_count:           int,
	focus_tracker:            base_ui.Focus_Tracker,
	visible_key:              platform.Context_Key,
	merged:                   bool, // no header of its own
	store:                    base.Disposable_Store,
}

View_Container :: struct {
	w:            ^Workbench,
	descriptor:   View_Container_Descriptor,
	generated:    bool, // made for views that were dragged to a new place; the id is owned
	location:     View_Container_Location,
	order:        f64,
	hidden:       bool, // by the user: no icon
	views:        [dynamic]^View, // all, in order
	badge:        Maybe(View_Badge), // strings owned; wins over those of the views
	element:      ^dom.Element, // retained; nil until it was open
	pane_view:    ^Pane_View,
	context_keys: ^platform.Context_Key_Service,
	tool_bar:     ^platform_ui.Menu_Workbench_Tool_Bar,
	last_focused: ^View,
	width, height: f64,
	store:        base.Disposable_Store,
}

Views :: struct {
	w:                            ^Workbench,
	containers:                   [dynamic]^View_Container,
	views:                        [dynamic]^View,
	parts:                        [View_Container_Location]^Composite_Part,
	active:                       [View_Container_Location]^View_Container,
	activity_bar:                 ^Composite_Bar,
	// A container opened, closed or moved in this location.
	on_did_change_container:      base.Emitter(View_Container_Location),
	on_did_change_view_visibility: base.Emitter(^View),
	focused_view:                 platform.Context_Key,
	active_keys:                  [View_Container_Location]platform.Context_Key,
	when_keys:                    base.Js_Set(string), // that views depend on
	contents_ready:               bool, // the features that views use exist; see views_create_contents
	drag_open:                    ^View_Container,
	drag_timer:                   base.Timer,
	next_generated:               int,
	restoring:                    bool,
	bars_scheduled:               base.Run_Once_Scheduler,
	store:                        base.Disposable_Store,
}

@(private)
CUSTOMIZATIONS_KEY :: "workbench.views.customizations"
@(private)
VIEWS_STATE_KEY :: "workbench.views.state"

@(private)
location_part :: proc(location: View_Container_Location) -> Part {
	switch location {
	case .Side_Bar: return .Side_Bar
	case .Panel: return .Panel
	case .Auxiliary_Bar: return .Auxiliary_Bar
	}
	return .Side_Bar
}

// ---------------------------------------------------------------------------------------------------------------------
// Life

@(private)
views_create :: proc(w: ^Workbench) -> ^Views {
	v := sh_new(Views)
	w.views = v
	v.w = w
	v.containers.allocator, v.views.allocator = sh_heap(), sh_heap()
	base.js_set_init(&v.when_keys, sh_heap())
	keys := w.services.context_keys
	v.focused_view = platform.context_key_service_create_key(keys, "focusedView", "")
	v.active_keys = {
		.Side_Bar      = platform.context_key_service_create_key(keys, "activeViewlet", ""),
		.Panel         = platform.context_key_service_create_key(keys, "activePanel", ""),
		.Auxiliary_Bar = platform.context_key_service_create_key(keys, "activeAuxiliary", ""),
	}
	base.run_once_scheduler_init(&v.bars_scheduled, v, proc(data: rawptr) {update_bars((^Views)(data))}, 0)
	for d in get_view_container_descriptors() {
		c := container_new(v, d^)
		c.order, c.hidden = d.order, d.hide_by_default
	}
	for d in get_view_descriptors() {
		view := sh_new(View)
		view.w, view.descriptor = w, d
		view.title = sh_clone(d.name)
		view.order, view.collapsed, view.hidden = d.order, d.collapsed, d.hide_by_default
		view.available = platform.context_key_service_context_matches_rules(keys, d.when_)
		view.empty = d.create == nil
		view.visible_key = platform.context_key_service_create_key(keys, sh_intern(fmt.tprintf("view.%s.visible", d.id)), false)
		for key in platform.context_key_expression_keys(d.when_, context.temp_allocator) do base.js_set_add(&v.when_keys, key)
		append(&v.views, view)
		c := views_find_container(w, d.container_id)
		assert(c != nil, "A view without its container")
		attach(c, view)
	}
	restore_customizations(v)
	base.store_add(&v.store, platform.context_key_service_subscribe(keys, v, proc(data: rawptr, e: platform.Context_Key_Change_Event) {
		v := (^Views)(data)
		if platform.context_key_change_event_affects_some(e, &v.when_keys) do update_availability(v)
	}))
	base.store_add(&v.store, base.subscribe(&w.services.storage.on_will_save_state, v, proc(data: rawptr, _: platform.Will_Save_State_Reason) {views_save((^Views)(data))}))
	base.store_add(&v.store, base.subscribe(&w.services.keybindings.on_did_update_keybindings, v, proc(data: rawptr, _: struct{}) {views_schedule_bars((^Views)(data).w)}))
	return v
}

@(private)
views_destroy :: proc(v: ^Views) {
	if v == nil do return
	base.clear_timeout(v.drag_timer)
	base.run_once_scheduler_destroy(&v.bars_scheduled)
	base.store_destroy(&v.store)
	for &part in v.parts do composite_part_destroy(part)
	composite_bar_destroy(v.activity_bar)
	for view in v.views do view_dispose(view)
	for c in v.containers do container_free(c)
	delete(v.views)
	delete(v.containers)
	base.js_set_destroy(&v.when_keys)
	base.emitter_destroy(&v.on_did_change_container)
	base.emitter_destroy(&v.on_did_change_view_visibility)
	free(v, sh_heap())
}

@(private = "file")
container_new :: proc(v: ^Views, d: View_Container_Descriptor) -> ^View_Container {
	c := sh_new(View_Container)
	c.w, c.descriptor, c.location = v.w, d, d.location
	c.views.allocator = sh_heap()
	append(&v.containers, c)
	return c
}

@(private = "file")
container_free :: proc(c: ^View_Container) {
	container_drop_dom(c)
	if c.context_keys != nil do platform.context_key_service_destroy(c.context_keys)
	base.store_destroy(&c.store)
	badge_free(&c.badge)
	delete(c.views)
	if c.generated do sh_drop(c.descriptor.id)
	sh_free_later(c)
}

@(private = "file")
container_drop_dom :: proc(c: ^View_Container) {
	if c.tool_bar != nil do platform_ui.menu_workbench_tool_bar_destroy(c.tool_bar)
	c.tool_bar = nil
	if c.pane_view != nil do pane_view_destroy(c.pane_view)
	c.pane_view = nil
	sh_release(&c.element)
}

@(private = "file")
view_dispose :: proc(view: ^View) {
	if view.created {
		view_hide(view)
		if view.content.save_state != nil do view.content.save_state(view.content.data)
		if view.content.destroy != nil do view.content.destroy(view.content.data)
	}
	view.content = {}
	view_drop_pane(view)
	if view.context_keys != nil do platform.context_key_service_destroy(view.context_keys)
	base.store_destroy(&view.store)
	base.emitter_destroy(&view.on_did_change_visibility)
	base.emitter_destroy(&view.on_did_focus)
	badge_free(&view.badge)
	sh_drop(view.title)
	sh_drop(view.description)
	sh_drop(view.message)
	sh_free_later(view)
}

@(private = "file")
badge_free :: proc(badge: ^Maybe(View_Badge)) {
	if b, ok := badge.?; ok do sh_drop(b.tooltip)
	badge^ = nil
}

@(private = "file")
badge_set :: proc(dst: ^Maybe(View_Badge), badge: Maybe(View_Badge)) {
	copied := badge
	if b, ok := &copied.?; ok do b.tooltip = sh_clone(b.tooltip)
	badge_free(dst)
	dst^ = copied
}

// ---------------------------------------------------------------------------------------------------------------------
// Questions

views_find_container :: proc(w: ^Workbench, id: string) -> ^View_Container {
	for c in w.views.containers do if c.descriptor.id == id do return c
	return nil
}

views_get_view :: proc(w: ^Workbench, id: string) -> ^View {
	for view in w.views.views do if view.descriptor.id == id do return view
	return nil
}

// Whether the user can see its body now.
views_is_view_visible :: proc(w: ^Workbench, id: string) -> bool {
	view := views_get_view(w, id)
	return view != nil && view.visible
}

// nil: nothing is open there. The location itself may be hidden.
views_active_container :: proc(w: ^Workbench, location: View_Container_Location) -> ^View_Container {return w.views.active[location]}

views_is_container_visible :: proc(w: ^Workbench, id: string) -> bool {
	c := views_find_container(w, id)
	return c != nil && w.views.active[c.location] == c && layout_is_visible(w, location_part(c.location))
}

@(private)
view_shows :: proc(view: ^View) -> bool {return view.available && !view.hidden}

@(private)
container_shown_views :: proc(c: ^View_Container, allocator := context.temp_allocator) -> []^View {
	out := make([dynamic]^View, allocator)
	for view in c.views do if view_shows(view) do append(&out, view)
	return out[:]
}

@(private)
container_title :: proc(c: ^View_Container) -> string {
	if c.generated && len(c.views) > 0 do return c.views[0].title
	return c.descriptor.title
}

@(private)
container_icon :: proc(c: ^View_Container) -> base.Theme_Icon {
	icon := c.descriptor.icon
	if c.generated && len(c.views) > 0 do icon = c.views[0].descriptor.icon
	return icon if icon.id != "" else base.CODICON_WINDOW
}

// The view whose title and actions go into the title of the container.
@(private)
container_merged_view :: proc(c: ^View_Container) -> ^View {
	if c == nil || !c.descriptor.merge_single_view && !c.generated do return nil
	shown := container_shown_views(c)
	return shown[0] if len(shown) == 1 else nil
}

// Its own badge, or the sum of the numbers of its views, or the first other badge.
@(private)
container_badge :: proc(c: ^View_Container) -> (badge: View_Badge, ok: bool) {
	if c.badge != nil do return c.badge.?
	for view in c.views {
		b := view.badge.? or_continue
		if !view_shows(view) do continue
		if !ok do badge, ok = b, true
		else if badge.kind == .Number && b.kind == .Number {
			badge.count += b.count
			badge.tooltip = fmt.tprintf("%s, %s", badge.tooltip, b.tooltip)
		}
	}
	return
}

// Whether the container can be opened at all.
@(private)
container_exists :: proc(c: ^View_Container) -> bool {
	if len(c.views) == 0 do return !c.descriptor.hide_if_empty && !c.generated
	if len(container_shown_views(c)) > 0 do return true
	if !c.descriptor.hide_if_empty && !c.generated do return true
	return false
}

// The containers with an icon, in order.
@(private)
views_bar_containers :: proc(w: ^Workbench, location: View_Container_Location, allocator := context.temp_allocator) -> []^View_Container {
	out := make([dynamic]^View_Container, allocator)
	for c in views_in_location(w, location, context.temp_allocator) {
		if !c.hidden || w.views.active[location] == c do append(&out, c)
	}
	return out[:]
}

@(private)
views_in_location :: proc(w: ^Workbench, location: View_Container_Location, allocator := context.temp_allocator) -> []^View_Container {
	out := make([dynamic]^View_Container, allocator)
	for c in w.views.containers do if c.location == location && container_exists(c) do append(&out, c)
	slice.stable_sort_by(out[:], proc(a, b: ^View_Container) -> bool {return a.order < b.order})
	return out[:]
}

// ---------------------------------------------------------------------------------------------------------------------
// Opening

// Shows a container, and its part. False when there is no such container or it has nothing to show.
views_open_container :: proc(w: ^Workbench, id: string, focus := false) -> bool {
	c := views_find_container(w, id)
	if c == nil || !container_exists(c) do return false
	set_active(w.views, c.location, c)
	layout_set_visible(w, location_part(c.location), true)
	if focus do views_focus_container(w, c)
	return true
}

views_close_container :: proc(w: ^Workbench, id: string) {
	c := views_find_container(w, id)
	if c != nil && w.views.active[c.location] == c do layout_set_visible(w, location_part(c.location), false)
}

// What the command of a container does: opens and focuses it; a second time goes back to the editor or closes the panel.
views_toggle_container :: proc(w: ^Workbench, id: string) {
	c := views_find_container(w, id)
	if c == nil do return
	if !views_is_container_visible(w, id) || !layout_has_focus(w, location_part(c.location)) {
		views_open_container(w, id, true)
	} else if c.location == .Panel do views_close_container(w, id)
	else do editor_area_focus(w)
}

// Shows a view, expanded. nil when it is not available. Shows views that the user has hidden again.
views_open_view :: proc(w: ^Workbench, id: string, focus := false) -> ^View {
	view := views_get_view(w, id)
	if view == nil || !view.available do return nil
	if view.hidden {
		view.hidden = false
		container_changed(view.container)
	}
	c := view.container
	view.collapsed = false
	set_active(w.views, c.location, c)
	layout_set_visible(w, location_part(c.location), true)
	if view.pane != nil do pane_set_expanded(view.pane, true)
	if focus do view_focus(view)
	return view
}

views_close_view :: proc(w: ^Workbench, id: string) {
	view := views_get_view(w, id)
	if view == nil do return
	if len(container_shown_views(view.container)) == 1 do views_close_container(w, view.container.descriptor.id)
	else if view.pane != nil do pane_set_expanded(view.pane, false)
}

@(private)
views_focus_container :: proc(w: ^Workbench, c: ^View_Container) {
	shown := container_shown_views(c)
	target: ^View
	for view in shown {
		if view.pane == nil || !view.pane.expanded && !view.merged do continue
		if target == nil || view == c.last_focused do target = view
	}
	if target != nil do view_focus(target)
	else if len(shown) > 0 && shown[0].pane != nil && shown[0].pane.header != nil do dom.focus(shown[0].pane.header)
	else if part := w.views.parts[c.location]; part != nil do dom.focus(part.element)
}

// The next or previous container of the side bar or the panel.
@(private)
views_open_sibling :: proc(w: ^Workbench, location: View_Container_Location, delta: int) {
	list := views_bar_containers(w, location)
	if len(list) == 0 do return
	at := 0
	for c, i in list do if c == w.views.active[location] do at = i
	views_open_container(w, list[(at + delta) %% len(list)].descriptor.id, true)
}

@(private)
set_active :: proc(v: ^Views, location: View_Container_Location, c: ^View_Container) {
	if v.active[location] == c do return
	v.active[location] = c
	platform.context_key_set(v.active_keys[location], c.descriptor.id if c != nil else "")
	if part := v.parts[location]; part != nil do composite_part_show(part, c)
	views_schedule_bars(v.w)
	base.fire(&v.on_did_change_container, location)
}

// When the active container has gone away: the default one, or the first.
@(private = "file")
default_container :: proc(w: ^Workbench, location: View_Container_Location) -> ^View_Container {
	list := views_bar_containers(w, location)
	for c in list do if c.descriptor.is_default do return c
	return list[0] if len(list) > 0 else nil
}

// The layout has shown a part: it needs something inside.
@(private)
views_part_visible :: proc(w: ^Workbench, location: View_Container_Location, visible: bool) {
	v := w.views
	if visible && v.active[location] == nil do set_active(v, location, default_container(w, location))
	if part := v.parts[location]; part != nil do composite_part_set_visible(part, visible)
	views_schedule_bars(w)
	base.fire(&v.on_did_change_container, location)
}

@(private)
views_open_on_drag :: proc(w: ^Workbench, c: ^View_Container) {
	v := w.views
	base.clear_timeout(v.drag_timer)
	v.drag_open = c
	if c == nil do return
	v.drag_timer = base.set_timeout(800, v, proc(data: rawptr) {
		v := (^Views)(data)
		if v.drag_open != nil do views_open_container(v.w, v.drag_open.descriptor.id)
		v.drag_open = nil
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// The API of a view

view_focus :: proc(view: ^View) {
	if view.pane == nil do return
	if view.created && view.body != nil && view.body.parent != nil && !view.empty {
		if view.content.focus != nil do view.content.focus(view.content.data)
		else do dom.focus(view.body)
	} else if view.welcome != nil && view.empty do welcome_focus(view.welcome)
	else if view.pane.header != nil do dom.focus(view.pane.header)
}

view_has_focus :: proc(view: ^View) -> bool {
	return view.pane != nil && dom.contains_composed(view.pane.element, dom.active_element(view.w.doc))
}

view_set_title :: proc(view: ^View, title: string) {
	if view.title == title do return
	sh_assign(&view.title, title)
	if view.title_element != nil do dom.set_text_utf8(view.title_element, title)
	if view.pane != nil do pane_set_title(view.pane, title)
	container_title_changed(view.container)
}

view_set_description :: proc(view: ^View, description: string) {
	if view.description == description do return
	sh_assign(&view.description, description)
	if view.description_element != nil do dom.set_text_utf8(view.description_element, description)
	container_title_changed(view.container)
}

// The number on the icon of the container. nil removes it.
view_set_badge :: proc(view: ^View, badge: Maybe(View_Badge)) {
	badge_set(&view.badge, badge)
	views_schedule_bars(view.w)
}

view_container_set_badge :: proc(w: ^Workbench, container_id: string, badge: Maybe(View_Badge)) {
	c := views_find_container(w, container_id)
	if c == nil do return
	badge_set(&c.badge, badge)
	views_schedule_bars(w)
}

// While a view is empty it shows its welcome content instead of the body.
view_set_empty :: proc(view: ^View, empty: bool) {
	if view.empty == empty do return
	view.empty = empty
	view_update_welcome(view)
}

// A line of text above the body, with links as in Markdown; "" removes it.
view_set_message :: proc(view: ^View, message: string) {
	if view.message == message do return
	sh_assign(&view.message, message)
	view_update_message(view)
}

// Opens the welcome content again after its commands or texts changed.
@(private)
view_update_welcome :: proc(view: ^View) {
	if view.pane == nil || view.pane.body == nil || !view.pane.body_rendered do return
	if view.empty && view.welcome == nil do view.welcome = welcome_create(view)
	shows := view.empty && view.welcome != nil && welcome_has_content(view.welcome)
	dom.toggle_class(view.pane.body, "welcome", shows)
}

// Counts: every begin needs an end.
view_progress_begin :: proc(view: ^View) {
	view.progress_count += 1
	view_update_progress(view)
}
view_progress_end :: proc(view: ^View) {
	view.progress_count = max(0, view.progress_count - 1)
	view_update_progress(view)
}

@(private)
view_update_progress :: proc(view: ^View) {
	bar := view.progress_bar
	if view.merged && view.w.views.parts[view.container.location] != nil do bar = view.w.views.parts[view.container.location].progress_bar
	if bar == nil do return
	if view.progress_count > 0 {
		base_ui.progress_bar_infinite(bar)
		base_ui.progress_bar_show(bar, 300)
	} else {
		base_ui.progress_bar_stop(bar)
		base_ui.progress_bar_hide(bar)
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Changes

@(private = "file")
attach :: proc(c: ^View_Container, view: ^View, at := -1) {
	view.container = c
	i := at
	if i < 0 {
		i = 0
		for i < len(c.views) && c.views[i].order <= view.order do i += 1
	}
	inject_at(&c.views, i, view)
}

@(private = "file")
detach :: proc(view: ^View) {
	c := view.container
	view_drop_pane(view)
	if c.last_focused == view do c.last_focused = nil
	for other, i in c.views do if other == view {
		ordered_remove(&c.views, i)
		break
	}
}

@(private = "file")
update_availability :: proc(v: ^Views) {
	changed := make([dynamic]^View_Container, context.temp_allocator)
	for view in v.views {
		available := platform.context_key_service_context_matches_rules(v.w.services.context_keys, view.descriptor.when_)
		if available == view.available do continue
		view.available = available
		if !slice.contains(changed[:], view.container) do append(&changed, view.container)
	}
	for c in changed do container_changed(c)
}

// The set of shown views changed.
@(private)
container_changed :: proc(c: ^View_Container) {
	v := c.w.views
	location := c.location
	if v.active[location] == c && !container_exists(c) {
		next := default_container(c.w, location)
		set_active(v, location, next if next != c else nil)
		if v.active[location] == nil && location != .Side_Bar do layout_set_visible(c.w, location_part(location), false)
	}
	if c.element != nil do container_sync(c)
	container_title_changed(c)
	views_schedule_bars(c.w)
}

@(private)
container_title_changed :: proc(c: ^View_Container) {
	v := c.w.views
	if part := v.parts[c.location]; part != nil && v.active[c.location] == c do composite_part_update_title(part)
	if c.generated do views_schedule_bars(c.w)
}

@(private)
views_schedule_bars :: proc(w: ^Workbench) {
	if w.views != nil && !w.closing do base.run_once_scheduler_schedule(&w.views.bars_scheduled)
}

@(private = "file")
update_bars :: proc(v: ^Views) {
	if v.activity_bar != nil do composite_bar_update(v.activity_bar)
	for part in v.parts do if part != nil && part.tabs != nil do composite_part_update_tabs(part)
}

views_set_view_hidden :: proc(w: ^Workbench, id: string, hidden: bool) {
	view := views_get_view(w, id)
	if view == nil || view.hidden == hidden || hidden && view.descriptor.cannot_hide do return
	view.hidden = hidden
	if hidden do view_hide(view)
	container_changed(view.container)
}

// The icon; the container can still be opened with its command.
@(private)
views_set_container_hidden :: proc(w: ^Workbench, c: ^View_Container, hidden: bool) {
	if c.hidden == hidden do return
	c.hidden = hidden
	if hidden && w.views.active[c.location] == c {
		next := default_container(w, c.location)
		if next == c do next = nil
		for other in views_bar_containers(w, c.location) do if next == nil && other != c do next = other
		set_active(w.views, c.location, next)
		if next == nil do layout_set_visible(w, location_part(c.location), false)
	}
	views_schedule_bars(w)
}

// Before another container, or at the end.
views_move_container :: proc(w: ^Workbench, c: ^View_Container, location: View_Container_Location, before: ^View_Container = nil) {
	v := w.views
	old := c.location
	was_active := v.active[old] == c
	if old != location && was_active {
		v.active[old] = nil
		if part := v.parts[old]; part != nil do composite_part_show(part, nil)
	}
	list := slice.clone_to_dynamic(views_in_location(w, location), context.temp_allocator)
	for other, i in list do if other == c {
		ordered_remove(&list, i)
		break
	}
	at := len(list)
	for other, i in list do if other == before do at = i
	inject_at(&list, at, c)
	for other, i in list do other.order = f64(i)
	c.location = location
	if old != location {
		container_drop_dom_and_panes(c) // the orientation or the colours may differ
		if was_active {
			next := default_container(w, old)
			set_active(v, old, next)
			if next == nil do layout_set_visible(w, location_part(old), false)
			platform.context_key_set(v.active_keys[old], next.descriptor.id if next != nil else "")
		}
		views_open_container(w, c.descriptor.id, true)
		base.fire(&v.on_did_change_container, old)
	}
	base.fire(&v.on_did_change_container, location)
	views_schedule_bars(w)
	views_save(v)
}

@(private = "file")
container_drop_dom_and_panes :: proc(c: ^View_Container) {
	for view in c.views do view_drop_pane(view)
	container_drop_dom(c)
}

views_move_view :: proc(w: ^Workbench, view: ^View, target: ^View_Container, before: ^View = nil) {
	if view.descriptor.cannot_move && view.container != target do return
	old := view.container
	detach(view)
	at := len(target.views)
	for other, i in target.views do if other == before do at = i
	attach(target, view, at)
	for other, i in target.views do other.order = f64(i)
	view.hidden = false
	if old != target {
		if old.generated && len(old.views) == 0 do remove_generated(w.views, old)
		else do container_changed(old)
	}
	container_changed(target)
	views_save(w.views)
}

// Whether all views of a container may go into another one.
@(private)
views_can_merge :: proc(from, target: ^View_Container) -> bool {
	if from == nil || from == target || len(from.views) == 0 do return false
	for view in from.views do if view.descriptor.cannot_move do return false
	return true
}

// A container that is dropped on a view: its views go there, hidden ones stay hidden.
@(private)
views_merge_container :: proc(w: ^Workbench, from, target: ^View_Container, before: ^View) {
	list := slice.clone(from.views[:], context.temp_allocator) // `from` may go with its last view
	shown := list[0]
	#reverse for view in list do if !view.hidden do shown = view
	for view in list {
		hidden := view.hidden
		views_move_view(w, view, target, before)
		if hidden do views_set_view_hidden(w, view.descriptor.id, true)
	}
	views_open_view(w, shown.descriptor.id, true)
}

// Into a container of its own.
views_move_view_to_location :: proc(w: ^Workbench, view: ^View, location: View_Container_Location, before: ^View_Container = nil) {
	if view.descriptor.cannot_move do return
	v := w.views
	if view.container.generated && len(view.container.views) == 1 {
		views_move_container(w, view.container, location, before)
		return
	}
	v.next_generated += 1
	c := container_new(v, {id = fmt.aprintf("workbench.views.generated.%d", v.next_generated, allocator = sh_heap()), location = location, hide_if_empty = true, merge_single_view = true})
	c.generated = true
	c.order = 1e9
	views_move_view(w, view, c)
	views_move_container(w, c, location, before)
	views_open_view(w, view.descriptor.id, true)
}

@(private = "file")
remove_generated :: proc(v: ^Views, c: ^View_Container) {
	if v.active[c.location] == c {
		next: ^View_Container
		for other in views_bar_containers(v.w, c.location) do if other != c && next == nil do next = other
		set_active(v, c.location, next)
		if next == nil do layout_set_visible(v.w, location_part(c.location), false)
	}
	for other, i in v.containers do if other == c {
		ordered_remove(&v.containers, i)
		break
	}
	if v.drag_open == c do v.drag_open = nil
	container_free(c)
	views_schedule_bars(v.w)
}

// Everything back to where the features put it.
views_reset_locations :: proc(w: ^Workbench) {
	v := w.views
	for view in v.views do if view.container.descriptor.id != view.descriptor.container_id {
		target := views_find_container(w, view.descriptor.container_id)
		detach(view)
		view.order = view.descriptor.order
		attach(target, view)
	}
	for i := len(v.containers) - 1; i >= 0; i -= 1 do if v.containers[i].generated do remove_generated(v, v.containers[i])
	for c in v.containers {
		for view in c.views do view.order, view.hidden = view.descriptor.order, view.descriptor.hide_by_default
		slice.stable_sort_by(c.views[:], proc(a, b: ^View) -> bool {return a.order < b.order})
		c.hidden = c.descriptor.hide_by_default
		if c.location != c.descriptor.location do views_move_container(w, c, c.descriptor.location)
		else do container_drop_dom_and_panes(c)
	}
	for c in v.containers do c.order = c.descriptor.order
	for location in View_Container_Location {
		if part := v.parts[location]; part != nil {
			composite_part_show(part, nil)
			composite_part_show(part, v.active[location])
		}
	}
	views_schedule_bars(w)
	views_save(v)
}

// ---------------------------------------------------------------------------------------------------------------------
// Drags inside of the window. Only one can run at a time.

@(private = "file")
dragged: struct {
	window:    int,
	container: ^View_Container,
	view:      ^View,
}

@(private)
drag_set_container :: proc(w: ^Workbench, c: ^View_Container) {dragged = {window = w.id, container = c}}
@(private)
drag_set_view :: proc(w: ^Workbench, view: ^View) {dragged = {window = w.id, view = view}}
@(private)
drag_clear :: proc() {dragged = {}}
@(private)
drag_container :: proc(w: ^Workbench) -> ^View_Container {return dragged.container if dragged.window == w.id else nil}
@(private)
drag_view :: proc(w: ^Workbench) -> ^View {return dragged.view if dragged.window == w.id else nil}

// ---------------------------------------------------------------------------------------------------------------------
// Persistence: where things are is shared by all folders, what is open and how large belongs to the folder.

@(private = "file")
LOCATION_NAMES := [View_Container_Location]string{.Side_Bar = "sideBar", .Panel = "panel", .Auxiliary_Bar = "auxiliaryBar"}

@(private = "file")
location_from_name :: proc(name: string) -> (View_Container_Location, bool) {
	for n, l in LOCATION_NAMES do if n == name do return l, true
	return .Side_Bar, false
}

@(private = "file")
restore_customizations :: proc(v: ^Views) {
	storage := v.w.services.storage
	root, _ := platform.storage_service_get_object(storage, CUSTOMIZATIONS_KEY, .Profile, context.temp_allocator).(^base.Js_Object)
	if root != nil {
		v.next_generated = int(sh_json_number(root, "generated"))
		if containers, ok := base.js_object_get(root, "containers").(^base.Js_Object); ok {
			cursor: base.Js_Map_Cursor
			for key, value in base.js_map_next(&containers.props, &cursor) {
				o := value.(^base.Js_Object) or_continue
				location := location_from_name(sh_text(base.js_object_get(o, "location"))) or_continue
				c := views_find_container(v.w, key)
				if c == nil {
					if !sh_json_bool(o, "generated") do continue
					c = container_new(v, {id = sh_clone(key), location = location, hide_if_empty = true, merge_single_view = true})
					c.generated = true
				}
				c.location = location
				c.order = sh_json_number(o, "order", c.order)
				c.hidden = sh_json_bool(o, "hidden", c.hidden)
			}
		}
		if views, ok := base.js_object_get(root, "views").(^base.Js_Object); ok {
			for view in v.views {
				o := base.js_object_get(views, view.descriptor.id).(^base.Js_Object) or_continue
				view.order = sh_json_number(o, "order", view.order)
				if !view.descriptor.cannot_hide do view.hidden = sh_json_bool(o, "hidden", view.hidden)
				target := views_find_container(v.w, sh_text(base.js_object_get(o, "container")))
				if target == nil do target = view.container
				detach(view)
				attach(target, view)
			}
		}
	}
	for i := len(v.containers) - 1; i >= 0; i -= 1 do if v.containers[i].generated && len(v.containers[i].views) == 0 {
		container_free(v.containers[i])
		ordered_remove(&v.containers, i)
	}
	state, _ := platform.storage_service_get_object(storage, VIEWS_STATE_KEY, .Workspace, context.temp_allocator).(^base.Js_Object)
	if state == nil do return
	for view in v.views {
		o := base.js_object_get(state, view.descriptor.id).(^base.Js_Object) or_continue
		view.collapsed = sh_json_bool(o, "collapsed", view.collapsed)
		view.size = sh_json_number(o, "size")
	}
}

// Opens the containers of the last session. The layout decides which parts show.
@(private)
views_restore :: proc(w: ^Workbench) {
	v := w.views
	state, _ := platform.storage_service_get_object(w.services.storage, VIEWS_STATE_KEY, .Workspace, context.temp_allocator).(^base.Js_Object)
	active: ^base.Js_Object
	if state != nil do active, _ = base.js_object_get(state, "active").(^base.Js_Object)
	for location in View_Container_Location {
		c: ^View_Container
		if active != nil do c = views_find_container(w, sh_text(base.js_object_get(active, LOCATION_NAMES[location])))
		if c == nil || c.location != location || !container_exists(c) do c = default_container(w, location)
		set_active(v, location, c)
	}
	update_bars(v)
}

@(private)
views_save :: proc(v: ^Views) {
	a := context.temp_allocator
	root := base.js_object_create(a)
	containers := base.js_object_create(a)
	for c in v.containers {
		o := base.js_object_create(a)
		base.js_object_set(o, "location", LOCATION_NAMES[c.location])
		base.js_object_set(o, "order", c.order)
		base.js_object_set(o, "hidden", c.hidden)
		if c.generated do base.js_object_set(o, "generated", true)
		base.js_object_set(containers, c.descriptor.id, o)
	}
	views := base.js_object_create(a)
	state := base.js_object_create(a)
	for view in v.views {
		o := base.js_object_create(a)
		base.js_object_set(o, "container", view.container.descriptor.id)
		base.js_object_set(o, "order", view.order)
		base.js_object_set(o, "hidden", view.hidden)
		base.js_object_set(views, view.descriptor.id, o)
		s := base.js_object_create(a)
		base.js_object_set(s, "collapsed", view.collapsed)
		view_remember_size(view)
		base.js_object_set(s, "size", view.size)
		base.js_object_set(state, view.descriptor.id, s)
		if view.created && view.content.save_state != nil do view.content.save_state(view.content.data)
	}
	base.js_object_set(root, "generated", f64(v.next_generated))
	base.js_object_set(root, "containers", containers)
	base.js_object_set(root, "views", views)
	active := base.js_object_create(a)
	for location in View_Container_Location do if c := v.active[location]; c != nil do base.js_object_set(active, LOCATION_NAMES[location], c.descriptor.id)
	base.js_object_set(state, "active", active)
	platform.storage_service_store(v.w.services.storage, CUSTOMIZATIONS_KEY, root, .Profile, .User)
	platform.storage_service_store(v.w.services.storage, VIEWS_STATE_KEY, state, .Workspace, .Machine)
}

// ---------------------------------------------------------------------------------------------------------------------
// Menus

@(private = "file")
Bar_Menu :: struct {
	w:         ^Workbench,
	container: ^View_Container, // may go away while the menu is open: compared by id
	id:        string,
	actions:   [dynamic]^base.Action,
	owned:     base.Disposable_Store,
	anchor:    base_ui.Context_Menu_Anchor,
}

@(private = "file")
menu_action :: proc(m: ^Bar_Menu, id, label: string, checked: Maybe(bool), enabled: bool, run: proc(data: rawptr, action: ^base.Action, ctx: rawptr) -> ^base.Promise(struct{}), into: ^[dynamic]^base.Action = nil) {
	a := base.to_action({id = id, label = label, enabled = enabled, checked = checked, data = m, callback = run})
	base.store_add(&m.owned, base.to_disposable(a, proc(data: rawptr) {base.action_destroy((^base.Action)(data))}))
	append(into if into != nil else &m.actions, a)
}

@(private = "file")
menu_separator :: proc(m: ^Bar_Menu) {
	a := base.separator_create()
	base.store_add(&m.owned, base.to_disposable(a, proc(data: rawptr) {base.action_destroy((^base.Action)(data))}))
	append(&m.actions, a)
}

@(private = "file")
menu_show :: proc(m: ^Bar_Menu) {
	platform_ui.context_menu_service_show(m.w.ui.context_menus, {delegate = {
		data = m,
		get_anchor = proc(data: rawptr) -> base_ui.Context_Menu_Anchor {return (^Bar_Menu)(data).anchor},
		get_actions = proc(data: rawptr) -> []^base.Action {return (^Bar_Menu)(data).actions[:]},
		on_hide = proc(data: rawptr, _: bool) {
			// The action still runs after the menu has gone.
			base.set_timeout(0, data, proc(data: rawptr) {
				m := (^Bar_Menu)(data)
				base.store_destroy(&m.owned)
				delete(m.actions)
				sh_drop(m.id)
				free(m, sh_heap())
			})
		},
	}})
}

// The context menu of an icon or tab (`c`), or of the free space beside them.
@(private)
views_show_bar_menu :: proc(w: ^Workbench, location: View_Container_Location, c: ^View_Container, e: ^dom.Event) {
	m := sh_new(Bar_Menu)
	m.w, m.container, m.actions.allocator = w, c, sh_heap()
	m.anchor = base_ui.standard_mouse_event(e)
	if c != nil {
		m.id = sh_clone(c.descriptor.id)
		menu_action(m, "hide", fmt.tprintf("Hide '%s'", container_title(c)), nil, true, proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			m := (^Bar_Menu)(data)
			if c := views_find_container(m.w, m.id); c != nil do views_set_container_hidden(m.w, c, true)
			return nil
		})
		move := make([dynamic]^base.Action, context.temp_allocator)
		names := [View_Container_Location]string{.Side_Bar = "Primary Side Bar", .Panel = "Panel", .Auxiliary_Bar = "Secondary Side Bar"}
		for l in View_Container_Location {
			menu_action(m, LOCATION_NAMES[l], names[l], nil, l != location, proc(data: rawptr, a: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
				m := (^Bar_Menu)(data)
				l, ok := location_from_name(a.id)
				if c := views_find_container(m.w, m.id); ok && c != nil do views_move_container(m.w, c, l)
				return nil
			}, &move)
		}
		sub := base.submenu_action_create("moveTo", "Move To", move[:])
		base.store_add(&m.owned, base.to_disposable(sub, proc(data: rawptr) {base.action_destroy((^base.Action)(data))}))
		append(&m.actions, sub)
		if c.generated || c.location != c.descriptor.location do menu_action(m, "reset", "Reset Location", nil, true, proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			m := (^Bar_Menu)(data)
			reset_container_location(m.w, m.id)
			return nil
		})
		menu_separator(m)
	}
	for other in views_in_location(w, location) {
		menu_action(m, other.descriptor.id, container_title(other), !other.hidden, true, proc(data: rawptr, a: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			m := (^Bar_Menu)(data)
			if c := views_find_container(m.w, a.id); c != nil do views_set_container_hidden(m.w, c, !c.hidden)
			return nil
		})
	}
	menu_separator(m)
	layout_item :: proc(m: ^Bar_Menu, command, label: string) {
		menu_action(m, command, label, nil, true, proc(data: rawptr, a: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			run_command_by_id((^Bar_Menu)(data).w, a.id)
			return nil
		})
	}
	switch location {
	case .Side_Bar:
		right := layout_side_bar_position(w) == .Right
		layout_item(m, "workbench.action.toggleSidebarPosition", "Move Primary Side Bar Left" if right else "Move Primary Side Bar Right")
		layout_item(m, "workbench.action.toggleActivityBarVisibility", "Hide Activity Bar" if layout_is_visible(w, .Activity_Bar) else "Show Activity Bar")
	case .Panel: layout_item(m, "workbench.action.closePanel", "Hide Panel")
	case .Auxiliary_Bar: layout_item(m, "workbench.action.closeAuxiliaryBar", "Hide Secondary Side Bar")
	}
	menu_show(m)
}

@(private = "file")
reset_container_location :: proc(w: ^Workbench, id: string) {
	c := views_find_container(w, id)
	if c == nil do return
	if !c.generated {
		views_move_container(w, c, c.descriptor.location)
		return
	}
	for len(c.views) > 0 {
		view := c.views[0]
		last := len(c.views) == 1
		target := views_find_container(w, view.descriptor.container_id)
		views_move_view(w, view, target)
		if last do return // that removed the container
	}
}

// The containers that do not fit into the bar.
@(private)
views_show_overflow_menu :: proc(w: ^Workbench, containers: []^View_Container, anchor: ^dom.Element) {
	m := sh_new(Bar_Menu)
	m.w, m.actions.allocator, m.anchor = w, sh_heap(), anchor
	for c in containers {
		label := container_title(c)
		if badge, ok := container_badge(c); ok && badge.kind == .Number && badge.count > 0 do label = fmt.tprintf("%s (%d)", label, badge.count)
		menu_action(m, c.descriptor.id, label, nil, true, proc(data: rawptr, a: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			views_open_container((^Bar_Menu)(data).w, a.id, true)
			return nil
		})
	}
	menu_show(m)
}

// Right click on the header of a view: hide it, or show others of the container.
@(private)
views_show_view_menu :: proc(view: ^View, e: ^dom.Event) {
	m := sh_new(Bar_Menu)
	m.w, m.actions.allocator = view.w, sh_heap()
	m.id = sh_clone(view.descriptor.id)
	m.anchor = base_ui.standard_mouse_event(e)
	menu_action(m, "hide", fmt.tprintf("Hide '%s'", view.title), nil, !view.descriptor.cannot_hide, proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
		m := (^Bar_Menu)(data)
		views_set_view_hidden(m.w, m.id, true)
		return nil
	})
	menu_separator(m)
	for other in view.container.views do if other.available {
		menu_action(m, other.descriptor.id, other.title, !other.hidden, !other.descriptor.cannot_hide, proc(data: rawptr, a: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			m := (^Bar_Menu)(data)
			if view := views_get_view(m.w, a.id); view != nil do views_set_view_hidden(m.w, a.id, !view.hidden)
			return nil
		})
	}
	if view.container.descriptor.id != view.descriptor.container_id {
		menu_separator(m)
		menu_action(m, "reset", "Reset Location", nil, true, proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			m := (^Bar_Menu)(data)
			view := views_get_view(m.w, m.id)
			views_move_view(m.w, view, views_find_container(m.w, view.descriptor.container_id))
			return nil
		})
	}
	menu_show(m)
}

@(private)
view_remember_size :: proc(view: ^View) {
	c := view.container
	if view.pane != nil && c.pane_view != nil && view.pane.expanded && !view.merged {
		if size := pane_view_get_size(c.pane_view, view.pane); size > DEFAULT_PANE_HEADER_SIZE do view.size = size
	}
}

@(private)
joined :: proc(parts: ..string) -> string {return strings.concatenate(parts, context.temp_allocator)}
