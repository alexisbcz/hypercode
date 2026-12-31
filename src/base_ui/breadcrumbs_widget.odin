// Ported from vscode/src/vs/base/browser/ui/breadcrumbs/{breadcrumbsWidget.ts,breadcrumbsWidget.css} (MIT)
package base_ui

import "core:slice"
import "core:strings"
import "hc:base"
import "hc:dom"

BREADCRUMBS_WIDGET_CSS :: `
.monaco-breadcrumbs {
	user-select: none;
	-webkit-user-select: none;
	display: flex;
	flex-direction: row;
	flex-wrap: nowrap;
	justify-content: flex-start;
	outline-style: none;
}

.monaco-breadcrumbs .monaco-breadcrumb-item {
	display: flex;
	align-items: center;
	flex: 0 1 auto;
	white-space: nowrap;
	cursor: pointer;
	align-self: center;
	height: 100%;
	outline: none;
}
.monaco-breadcrumbs.disabled .monaco-breadcrumb-item {
	cursor: default;
}

.monaco-breadcrumbs .monaco-breadcrumb-item .codicon-breadcrumb-separator {
	color: inherit;
}

.monaco-breadcrumbs .monaco-breadcrumb-item:first-of-type::before {
	content: ' ';
}
`

@(init, private = "file")
register :: proc "contextless" () {register_widget_css("breadcrumbsWidget", BREADCRUMBS_WIDGET_CSS)}

// A plain value; `data` belongs to the widget once the item was passed to breadcrumbs_widget_set_items.
Breadcrumbs_Item :: struct {
	data:    rawptr,
	destroy: proc(data: rawptr), // optional
	equals:  proc(data: rawptr, other: Breadcrumbs_Item) -> bool,
	render:  proc(data: rawptr, container: ^dom.Element), // into an empty element without classes
}

// CSS colors; "" = not set.
Breadcrumbs_Widget_Styles :: struct {
	breadcrumbs_background:                     string,
	breadcrumbs_foreground:                     string,
	breadcrumbs_hover_foreground:               string,
	breadcrumbs_focus_foreground:               string,
	breadcrumbs_focus_and_selection_foreground: string,
}

Breadcrumbs_Item_Event :: struct {
	item:        Maybe(Breadcrumbs_Item), // nil when nothing is focused (selected) any more
	node:        ^dom.Element,
	payload:     rawptr, // of the caller
	mouse_event: ^Standard_Mouse_Event, // for a click
}

@(private = "file")
Pending_Layout :: struct {
	widget:    ^Breadcrumbs_Widget,
	dimension: Dimension,
	frame:     base.Disposable,
}

// On the heap. Listeners must not destroy it.
Breadcrumbs_Widget :: struct {
	dom_node:             ^dom.Element, // retained
	scrollable:           ^Scrollable_Element,
	sheet:                ^dom.Sheet,
	focus_tracker:        Focus_Tracker,
	disposables:          base.Disposable_Store,
	items:                [dynamic]Breadcrumbs_Item,
	nodes:                [dynamic]^dom.Element,
	free_nodes:           [dynamic]^dom.Element, // detached, for reuse
	separator_class:      string, // owned
	enabled:              bool,
	focused_index:        int, // -1 = none
	selected_index:       int, // -1 = none
	pending_dimension:    Pending_Layout,
	pending_scrollbar:    Pending_Layout,
	pending_reveal:       base.Disposable,
	pending_reveal_index: int,
	pending_reveal_node:  ^dom.Element,
	dimension:            Maybe(Dimension),
	on_did_select_item:   base.Emitter(Breadcrumbs_Item_Event),
	on_did_focus_item:    base.Emitter(Breadcrumbs_Item_Event),
	on_did_change_focus:  base.Emitter(bool),
}

breadcrumbs_widget_create :: proc(
	container: ^dom.Element,
	horizontal_scrollbar_size: f64,
	horizontal_scrollbar_visibility: base.Scrollbar_Visibility,
	separator_icon: base.Theme_Icon,
	styles: Breadcrumbs_Widget_Styles,
) -> ^Breadcrumbs_Widget {
	context.allocator = ui_heap()
	w := new(Breadcrumbs_Widget)
	w.disposables.items.allocator = ui_heap()
	w.items.allocator, w.nodes.allocator, w.free_nodes.allocator = ui_heap(), ui_heap(), ui_heap()
	w.enabled, w.focused_index, w.selected_index = true, -1, -1
	w.pending_dimension.widget, w.pending_scrollbar.widget = w, w
	w.separator_class = base.theme_icon_as_class_name(separator_icon, ui_heap())
	w.dom_node = dom.node_retain(emmet(container.doc, ".monaco-breadcrumbs", {"tabindex", "0"}, {"role", "list"}))
	w.scrollable = dom_scrollable_element_create(w.dom_node, {
		vertical                  = .Hidden,
		horizontal                = horizontal_scrollbar_visibility,
		horizontal_scrollbar_size = horizontal_scrollbar_size,
		use_shadows               = false,
		scroll_y_to_x             = true,
	})
	base.store_add(&w.disposables, add_standard_disposable_mouse_listener(w.dom_node, .Click, w, proc(data: rawptr, e: ^Standard_Mouse_Event) {
		on_click(cast(^Breadcrumbs_Widget)data, e)
	}))
	dom.append_child(container, w.scrollable.dom_node)
	w.sheet = create_style_sheet(container)
	style(w, styles)

	focus_tracker_init(&w.focus_tracker, w.dom_node)
	base.store_add(&w.disposables, base.subscribe(&w.focus_tracker.on_did_blur, w, proc(data: rawptr, _: struct{}) {
		base.fire(&(cast(^Breadcrumbs_Widget)data).on_did_change_focus, false)
	}))
	base.store_add(&w.disposables, base.subscribe(&w.focus_tracker.on_did_focus, w, proc(data: rawptr, _: struct{}) {
		base.fire(&(cast(^Breadcrumbs_Widget)data).on_did_change_focus, true)
	}))
	return w
}

breadcrumbs_widget_destroy :: proc(w: ^Breadcrumbs_Widget) {
	base.store_destroy(&w.disposables)
	focus_tracker_destroy(&w.focus_tracker)
	base.dispose(&w.pending_dimension.frame)
	base.dispose(&w.pending_scrollbar.frame)
	base.dispose(&w.pending_reveal)
	base.emitter_destroy(&w.on_did_select_item)
	base.emitter_destroy(&w.on_did_focus_item)
	base.emitter_destroy(&w.on_did_change_focus)
	destroy_style_sheet(w.sheet)
	for item in w.items do item_destroy(item)
	delete(w.items)
	for node in w.free_nodes do dom.destroy(node)
	delete(w.free_nodes)
	delete(w.nodes)
	delete(w.separator_class, ui_heap())
	scrollable_element_destroy(w.scrollable)
	ui_release_node(cast(^^dom.Node)&w.dom_node)
	free(w, ui_heap())
}

@(private = "file")
item_destroy :: proc(item: Breadcrumbs_Item) {if item.destroy != nil do item.destroy(item.data)}

@(private = "file")
style :: proc(w: ^Breadcrumbs_Widget, s: Breadcrumbs_Widget_Styles) {
	b := strings.builder_make(context.temp_allocator)
	rule :: proc(b: ^strings.Builder, selector, property, value: string) {
		if value == "" do return
		for part in ([7]string{selector, " { ", property, ": ", value, "}", "\n"}) do strings.write_string(b, part)
	}
	rule(&b, ".monaco-breadcrumbs", "background-color", s.breadcrumbs_background)
	rule(&b, ".monaco-breadcrumbs .monaco-breadcrumb-item", "color", s.breadcrumbs_foreground)
	rule(&b, ".monaco-breadcrumbs .monaco-breadcrumb-item.focused", "color", s.breadcrumbs_focus_foreground)
	rule(&b, ".monaco-breadcrumbs .monaco-breadcrumb-item.focused.selected", "color", s.breadcrumbs_focus_and_selection_foreground)
	rule(&b, ".monaco-breadcrumbs:not(.disabled) .monaco-breadcrumb-item:hover:not(.focused):not(.selected)", "color", s.breadcrumbs_hover_foreground)
	dom.sheet_set_text(w.sheet, strings.to_string(b))
}

breadcrumbs_widget_set_horizontal_scrollbar_size :: proc(w: ^Breadcrumbs_Widget, size: f64) {
	scrollable_element_update_options(w.scrollable, {horizontal_scrollbar_size = size})
}
breadcrumbs_widget_set_horizontal_scrollbar_visibility :: proc(w: ^Breadcrumbs_Widget, visibility: base.Scrollbar_Visibility) {
	scrollable_element_update_options(w.scrollable, {horizontal = visibility})
}

// ---- layout ----

// In the next frames. `dimension` nil: only the scroll bar.
breadcrumbs_widget_layout :: proc(w: ^Breadcrumbs_Widget, dimension: Maybe(Dimension) = nil) {
	d, ok := dimension.?
	if !ok {
		base.dispose(&w.pending_scrollbar.frame)
		update_scrollbar(&w.pending_scrollbar)
		return
	}
	if old, has_old := w.dimension.?; has_old && old == d do return
	base.dispose(&w.pending_dimension.frame)
	w.pending_dimension.dimension = d
	w.pending_dimension.frame = dom_modify(w.dom_node.doc, &w.pending_dimension, proc(data: rawptr) {
		p := cast(^Pending_Layout)data
		p.frame = {}
		p.widget.dimension = p.dimension
		dom_size(p.widget.dom_node, p.dimension.width, p.dimension.height)
		update_scrollbar(p)
	})
}

@(private = "file")
update_scrollbar :: proc(p: ^Pending_Layout) {
	p.frame = dom_measure(p.widget.dom_node.doc, p, proc(data: rawptr) {
		first := cast(^Pending_Layout)data
		// double RAF
		first.frame = dom_measure(first.widget.dom_node.doc, first, proc(data: rawptr) {
			second := cast(^Pending_Layout)data
			second.frame = {}
			scrollable := second.widget.scrollable
			scrollable_element_set_reveal_on_scroll(scrollable, false)
			dom_scrollable_element_scan_dom_node(scrollable)
			scrollable_element_set_reveal_on_scroll(scrollable, true)
		})
	})
}

breadcrumbs_widget_set_enabled :: proc(w: ^Breadcrumbs_Widget, value: bool) {
	w.enabled = value
	dom.toggle_class(w.dom_node, "disabled", !value)
}

// ---- focus and selection ----

breadcrumbs_widget_dom_focus :: proc(w: ^Breadcrumbs_Widget) {
	index := w.focused_index if w.focused_index >= 0 else len(w.items) - 1
	if index >= 0 && index < len(w.items) do focus_item(w, index, nil, nil)
	else do dom.focus(w.dom_node)
}

breadcrumbs_widget_is_dom_focused :: proc(w: ^Breadcrumbs_Widget) -> bool {return is_ancestor_of_active_element(w.dom_node)}

breadcrumbs_widget_get_focused :: proc(w: ^Breadcrumbs_Widget) -> Maybe(Breadcrumbs_Item) {return item_at(w, w.focused_index)}
breadcrumbs_widget_get_selection :: proc(w: ^Breadcrumbs_Widget) -> Maybe(Breadcrumbs_Item) {return item_at(w, w.selected_index)}

@(private = "file")
item_at :: proc(w: ^Breadcrumbs_Widget, index: int) -> Maybe(Breadcrumbs_Item) {
	if index < 0 || index >= len(w.items) do return nil
	return w.items[index]
}

// Items are the same when their `data` is.
@(private = "file")
index_of :: proc(w: ^Breadcrumbs_Widget, item: Maybe(Breadcrumbs_Item)) -> int {
	wanted, ok := item.?
	if ok do for v, i in w.items do if v.data == wanted.data do return i
	return -1
}

breadcrumbs_widget_set_focused :: proc(w: ^Breadcrumbs_Widget, item: Maybe(Breadcrumbs_Item), payload: rawptr = nil) {
	focus_item(w, index_of(w, item), payload, nil)
}
breadcrumbs_widget_focus_prev :: proc(w: ^Breadcrumbs_Widget, payload: rawptr = nil) {
	if w.focused_index > 0 do focus_item(w, w.focused_index - 1, payload, nil)
}
breadcrumbs_widget_focus_next :: proc(w: ^Breadcrumbs_Widget, payload: rawptr = nil) {
	if w.focused_index + 1 < len(w.nodes) do focus_item(w, w.focused_index + 1, payload, nil)
}
breadcrumbs_widget_set_selection :: proc(w: ^Breadcrumbs_Widget, item: Maybe(Breadcrumbs_Item), payload: rawptr = nil) {
	select_item(w, index_of(w, item), payload, nil)
}

@(private = "file")
focus_item :: proc(w: ^Breadcrumbs_Widget, index: int, payload: rawptr, mouse_event: ^Standard_Mouse_Event) {
	w.focused_index = -1
	for node, i in w.nodes {
		if i != index {
			dom.remove_class(node, "focused")
		} else {
			w.focused_index = i
			dom.add_class(node, "focused")
			dom.focus(node)
		}
	}
	reveal(w, w.focused_index, true)
	base.fire(&w.on_did_focus_item, item_event(w, w.focused_index, payload, mouse_event))
}

@(private = "file")
select_item :: proc(w: ^Breadcrumbs_Widget, index: int, payload: rawptr, mouse_event: ^Standard_Mouse_Event) {
	w.selected_index = -1
	for node, i in w.nodes {
		dom.toggle_class(node, "selected", i == index)
		if i == index do w.selected_index = i
	}
	base.fire(&w.on_did_select_item, item_event(w, w.selected_index, payload, mouse_event))
}

@(private = "file")
item_event :: proc(w: ^Breadcrumbs_Widget, index: int, payload: rawptr, mouse_event: ^Standard_Mouse_Event) -> Breadcrumbs_Item_Event {
	return {item_at(w, index), w.nodes[index] if index >= 0 && index < len(w.nodes) else nil, payload, mouse_event}
}

breadcrumbs_widget_reveal :: proc(w: ^Breadcrumbs_Widget, item: Breadcrumbs_Item) {
	if index := index_of(w, item); index >= 0 do reveal(w, index, false)
}
breadcrumbs_widget_reveal_last :: proc(w: ^Breadcrumbs_Widget) {reveal(w, len(w.items) - 1, false)}

@(private = "file")
reveal :: proc(w: ^Breadcrumbs_Widget, index: int, minimal: bool) {
	base.dispose(&w.pending_reveal)
	if index < 0 || index >= len(w.nodes) do return
	if minimal {
		reveal_node(w, w.nodes[index], true)
		return
	}
	w.pending_reveal_index, w.pending_reveal_node = index, w.nodes[index]
	w.pending_reveal = dom_measure(w.dom_node.doc, w, proc(data: rawptr) {
		self := cast(^Breadcrumbs_Widget)data
		self.pending_reveal = {}
		i := self.pending_reveal_index
		if i < len(self.nodes) && self.nodes[i] == self.pending_reveal_node do reveal_node(self, self.pending_reveal_node, false)
	})
}

@(private = "file")
reveal_node :: proc(w: ^Breadcrumbs_Widget, node: ^dom.Element, minimal: bool) {
	width := scrollable_element_get_scroll_dimensions(w.scrollable).width
	scroll_left := scrollable_element_get_scroll_position(w.scrollable).scroll_left
	left := dom.offset_left(node)
	if minimal && f64(left) <= f64(scroll_left + width) && f64(left) >= f64(scroll_left) do return
	scrollable_element_set_reveal_on_scroll(w.scrollable, false)
	scrollable_element_set_scroll_position(w.scrollable, {scroll_left = left})
	scrollable_element_set_reveal_on_scroll(w.scrollable, true)
}

// ---- items ----

// Borrowed until the next change.
breadcrumbs_widget_get_items :: proc(w: ^Breadcrumbs_Widget) -> []Breadcrumbs_Item {return w.items[:]}

// Takes the items over, not the slice. All must be new: those equal to the ones in place are destroyed at once.
breadcrumbs_widget_set_items :: proc(w: ^Breadcrumbs_Widget, items: []Breadcrumbs_Item) {
	prefix := 0
	for prefix < len(items) && prefix < len(w.items) && w.items[prefix].equals(w.items[prefix].data, items[prefix]) do prefix += 1
	removed := slice.clone(w.items[prefix:], context.temp_allocator)
	resize(&w.items, prefix)
	append(&w.items, ..items[prefix:])
	for item in removed do item_destroy(item) // before render, which destroys the elements they drew into
	render(w, prefix)
	for item in items[:prefix] do item_destroy(item)
	focus_item(w, -1, nil, nil)
}

@(private = "file")
render :: proc(w: ^Breadcrumbs_Widget, start: int) {
	i := start
	did_change := false
	for ; i < len(w.items) && i < len(w.nodes); i += 1 {
		render_item(w, w.items[i], w.nodes[i])
		did_change = true
	}
	// case a: more nodes -> remove them
	for i < len(w.nodes) {
		free_node := pop(&w.nodes)
		append(&w.free_nodes, free_node)
		dom.remove(free_node)
		did_change = true
	}
	// case b: more items -> render them
	for ; i < len(w.items); i += 1 {
		node := pop(&w.free_nodes) if len(w.free_nodes) > 0 else dom.create_element(w.dom_node.doc, "div")
		render_item(w, w.items[i], node)
		dom.append_child(w.dom_node, node)
		append(&w.nodes, node)
		did_change = true
	}
	if did_change do breadcrumbs_widget_layout(w)
}

@(private = "file")
render_item :: proc(w: ^Breadcrumbs_Widget, item: Breadcrumbs_Item, container: ^dom.Element) {
	dom.clear_children(container)
	dom.set_class_name(container, "")
	item.render(item.data, container)
	dom.set_attribute(container, "tabindex", "-1")
	dom.set_attribute(container, "role", "listitem")
	dom.add_class(container, "monaco-breadcrumb-item")
	dom.set_class_name(append_emmet(container, "div"), w.separator_class)
}

@(private = "file")
on_click :: proc(w: ^Breadcrumbs_Widget, e: ^Standard_Mouse_Event) {
	if !w.enabled do return
	for el: ^dom.Node = e.target; el != nil; el = el.parent {
		if index, found := slice.linear_search(w.nodes[:], el); found {
			focus_item(w, index, nil, e)
			select_item(w, index, nil, e)
			break
		}
	}
}
