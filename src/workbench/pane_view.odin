// Ported from vscode/src/vs/base/browser/ui/splitview/paneview.ts (MIT)
// Left out: touch gestures. Pane bodies stay attached while collapsed for the length of the animation, as upstream.
package workbench

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"

DEFAULT_PANE_HEADER_SIZE :: 22.0
@(private = "file")
UNSET :: -1.0

// The colours of a pane, as CSS; "" = as in the style sheet.
Pane_Styles :: struct {
	drop_background, header_foreground, header_background, header_border, left_border: string,
}

Pane_Options :: struct {
	data:              rawptr,
	title:             string,
	minimum_body_size: Maybe(f64), // 120, horizontal 200
	maximum_body_size: Maybe(f64), // unlimited
	collapsed:         bool,
	orientation:       base_ui.Orientation,
	render_header:     proc(data: rawptr, pane: ^Pane, container: ^dom.Element),
	render_body:       proc(data: rawptr, pane: ^Pane, container: ^dom.Element), // when the pane opens for the first time
	layout_body:       proc(data: rawptr, pane: ^Pane, height, width: f64),
}

// A header with a collapsible body.
Pane :: struct {
	options:                       Pane_Options,
	element:                       ^dom.Element, // retained, like the header and the body
	header:                        ^dom.Element,
	body:                          ^dom.Element,
	expanded:                      bool, // read only
	orientation:                   base_ui.Orientation,
	header_visible:                bool,
	collapsible:                   bool,
	body_rendered:                 bool,
	minimum_body_size:             f64,
	maximum_body_size:             f64,
	expanded_size:                 Maybe(f64),
	orthogonal_size:               f64,
	aria_header_label:             string, // owned
	styles:                        Pane_Styles,
	animation_timer:               base.Timer,
	focus_tracker:                 base_ui.Focus_Tracker,
	on_did_change:                 base.Emitter(Maybe(f64)),
	on_did_change_expansion_state: base.Emitter(bool),
	store:                         base.Disposable_Store,
}

pane_create :: proc(doc: ^dom.Document, options: Pane_Options) -> ^Pane {
	p := sh_new(Pane)
	p.options = options
	p.expanded = !options.collapsed
	p.orientation = options.orientation
	p.header_visible, p.collapsible = true, true
	p.minimum_body_size = options.minimum_body_size.? or_else (200 if options.orientation == .Horizontal else 120)
	p.maximum_body_size = options.maximum_body_size.? or_else max(f64)
	p.aria_header_label = fmt.aprintf("%s Section", options.title, allocator = sh_heap())
	p.element = sh_element(doc, "pane")
	return p
}

pane_destroy :: proc(p: ^Pane) {
	base.clear_timeout(p.animation_timer)
	if p.header != nil do base_ui.focus_tracker_destroy(&p.focus_tracker)
	base.store_destroy(&p.store)
	base.emitter_destroy(&p.on_did_change)
	base.emitter_destroy(&p.on_did_change_expansion_state)
	sh_release(&p.body)
	sh_release(&p.header)
	sh_release(&p.element)
	sh_drop(p.aria_header_label)
	sh_free_later(p)
}

pane_render :: proc(p: ^Pane) {
	doc := p.element.doc
	dom.toggle_class(p.element, "expanded", p.expanded)
	dom.toggle_class(p.element, "horizontal", p.orientation == .Horizontal)
	dom.toggle_class(p.element, "vertical", p.orientation == .Vertical)
	p.header = sh_element(doc, "pane-header")
	dom.append_child(p.element, p.header)
	dom.set_attribute(p.header, "aria-label", p.aria_header_label)
	p.options.render_header(p.options.data, p, p.header)
	base_ui.focus_tracker_init(&p.focus_tracker, p.header)
	base.store_add(&p.store, base.subscribe(&p.focus_tracker.on_did_focus, p, proc(data: rawptr, _: struct{}) {
		dom.add_class((^Pane)(data).header, "focused")
	}))
	base.store_add(&p.store, base.subscribe(&p.focus_tracker.on_did_blur, p, proc(data: rawptr, _: struct{}) {
		dom.remove_class((^Pane)(data).header, "focused")
	}))
	update_header(p)
	base.store_add(&p.store, base_ui.add_standard_disposable_key_listener(p.header, .Key_Down, p, proc(data: rawptr, e: ^base_ui.Standard_Keyboard_Event) {
		p := (^Pane)(data)
		if e.browser_event.target != p.header do return // a button in the header
		#partial switch e.key_code {
		case .Enter, .Space: pane_set_expanded(p, !p.expanded)
		case .Left_Arrow: pane_set_expanded(p, false)
		case .Right_Arrow: pane_set_expanded(p, true)
		case: return
		}
		base_ui.event_helper_stop(e.browser_event)
	}))
	sh_listen(&p.store, p.header, .Click, p, proc(data: rawptr, e: ^dom.Event) {
		p := (^Pane)(data)
		if !e.default_prevented do pane_set_expanded(p, !p.expanded)
	})
	p.body = sh_element(doc, "pane-body")
	if p.expanded {
		dom.append_child(p.element, p.body)
		render_body_once(p)
	}
}

@(private = "file")
render_body_once :: proc(p: ^Pane) {
	if p.body_rendered do return
	p.body_rendered = true
	p.options.render_body(p.options.data, p, p.body)
}

@(private = "file")
header_size :: proc(p: ^Pane) -> f64 {return DEFAULT_PANE_HEADER_SIZE if p.header_visible else 0}

pane_minimum_size :: proc(p: ^Pane) -> f64 {
	return header_size(p) + (p.minimum_body_size if !p.header_visible || p.expanded else 0)
}

pane_maximum_size :: proc(p: ^Pane) -> f64 {
	return header_size(p) + (p.maximum_body_size if !p.header_visible || p.expanded else 0)
}

pane_set_body_limits :: proc(p: ^Pane, minimum, maximum: f64) {
	p.minimum_body_size, p.maximum_body_size = minimum, maximum
	base.fire(&p.on_did_change, Maybe(f64)(nil))
}

// Returns whether something changed.
pane_set_expanded :: proc(p: ^Pane, expanded: bool) -> bool {
	if !expanded && !p.collapsible || p.expanded == expanded do return false
	dom.toggle_class(p.element, "expanded", expanded)
	p.expanded = expanded
	if p.header != nil {
		update_header(p)
		base.clear_timeout(p.animation_timer)
		p.animation_timer = 0
		if expanded {
			dom.append_child(p.element, p.body)
			render_body_once(p)
		} else {
			p.animation_timer = base.set_timeout(200, p, proc(data: rawptr) {
				p := (^Pane)(data)
				p.animation_timer = 0
				if p.body.parent != nil do dom.remove(p.body)
			})
		}
	}
	base.fire(&p.on_did_change_expansion_state, expanded)
	base.fire(&p.on_did_change, p.expanded_size if expanded else nil)
	return true
}

pane_set_header_visible :: proc(p: ^Pane, visible: bool) {
	if p.header_visible == visible do return
	p.header_visible = visible
	update_header(p)
	base.fire(&p.on_did_change, Maybe(f64)(nil))
}

pane_set_collapsible :: proc(p: ^Pane, collapsible: bool) {
	if p.collapsible == collapsible do return
	p.collapsible = collapsible
	update_header(p)
}

pane_set_orientation :: proc(p: ^Pane, orientation: base_ui.Orientation) {
	if p.orientation == orientation do return
	p.orientation = orientation
	dom.toggle_class(p.element, "horizontal", orientation == .Horizontal)
	dom.toggle_class(p.element, "vertical", orientation == .Vertical)
	update_header(p)
}

pane_set_title :: proc(p: ^Pane, title: string) {
	sh_drop(p.aria_header_label)
	p.aria_header_label = fmt.aprintf("%s Section", title, allocator = sh_heap())
	if p.header != nil do dom.set_attribute(p.header, "aria-label", p.aria_header_label)
}

pane_style :: proc(p: ^Pane, styles: Pane_Styles) {
	p.styles = styles
	update_header(p)
}

pane_layout :: proc(p: ^Pane, size: f64) {
	if !p.expanded && p.header_visible do return
	hs := header_size(p)
	width := p.orthogonal_size if p.orientation == .Vertical else size
	height := size - hs if p.orientation == .Vertical else p.orthogonal_size - hs
	dom.toggle_class(p.body, "wide", width >= 600)
	p.options.layout_body(p.options.data, p, max(0, height), width)
	p.expanded_size = size
}

@(private = "file")
update_header :: proc(p: ^Pane) {
	h := p.header
	if h == nil do return
	expanded := !p.header_visible || p.expanded
	if p.collapsible {
		dom.set_attribute(h, "tabindex", "0")
		dom.set_attribute(h, "role", "button")
	} else {
		dom.remove_attribute(h, "tabindex")
		dom.remove_attribute(h, "role")
	}
	dom.toggle_class(h, "hidden", !p.header_visible)
	dom.toggle_class(h, "expanded", expanded)
	dom.toggle_class(h, "not-collapsible", !p.collapsible)
	dom.set_attribute(h, "aria-expanded", "true" if expanded else "false")
	dom.style_set(h, .Color, p.styles.header_foreground if p.collapsible else "")
	dom.style_set(h, .Background_Color, p.styles.header_background if p.collapsible else "transparent")
	line :: proc(color: string) -> string {return strings.concatenate({"1px solid ", color}, context.temp_allocator)}
	dom.style_set_property(h, "--pane-header-border", line(p.styles.header_border) if p.styles.header_border != "" else "none")
	dom.style_set_property(p.element, "border-left", line(p.styles.left_border) if p.styles.left_border != "" && p.orientation == .Horizontal else "")
}

// ---------------------------------------------------------------------------------------------------------------------

// Who may drag what. `extern` handles drags that do not come from this pane view.
Pane_Dnd :: struct {
	data:     rawptr,
	can_drag: proc(data: rawptr, pane: ^Pane) -> bool, // optional: yes
	// Fills the transfer; the pane view only sets the label.
	on_start: proc(data: rawptr, pane: ^Pane, transfer: ^dom.Data_Transfer),
	on_end:   proc(data: rawptr, pane: ^Pane),
	// Whether something from outside, such as a view of another container, can be dropped on the pane.
	can_drop: proc(data: rawptr, over: ^Pane) -> bool,
	on_drop:  proc(data: rawptr, over: ^Pane),
}

Pane_Drop_Event :: struct {
	from, to: ^Pane,
}

@(private = "file")
Pane_Item :: struct {
	view:         ^Pane_View,
	pane:         ^Pane,
	counter:      int, // of nested drag enter events
	store:        base.Disposable_Store,
}

Pane_View :: struct {
	element:          ^dom.Element, // retained
	orientation:      base_ui.Orientation,
	dnd:              Maybe(Pane_Dnd),
	split:            ^base_ui.Split_View,
	items:            [dynamic]^Pane_Item,
	dragged:          ^Pane,
	orthogonal_size:  f64,
	size:             f64,
	animation_timer:  base.Timer,
	pane_to_reveal:   ^Pane,
	on_did_drop:      base.Emitter(Pane_Drop_Event),
	on_did_sash_change: base.Emitter(struct{}),
	split_store:      base.Disposable_Store,
	store:            base.Disposable_Store,
}

pane_view_create :: proc(container: ^dom.Element, orientation := base_ui.Orientation.Vertical, dnd: Maybe(Pane_Dnd) = nil) -> ^Pane_View {
	v := sh_new(Pane_View)
	v.items.allocator = sh_heap()
	v.orientation, v.dnd = orientation, dnd
	v.element = sh_element(container.doc, "monaco-pane-view")
	dom.append_child(container, v.element)
	make_split(v)
	base.store_add(&v.store, base_ui.add_standard_disposable_key_listener(v.element, .Key_Down, v, proc(data: rawptr, e: ^base_ui.Standard_Keyboard_Event) {
		v := (^Pane_View)(data)
		if e.browser_event.target == nil || !dom.has_class(e.browser_event.target, "pane-header") do return
		#partial switch e.key_code {
		case .Up_Arrow: focus_sibling(v, -1)
		case .Down_Arrow: focus_sibling(v, 1)
		case: return
		}
		base_ui.event_helper_stop(e.browser_event)
	}))
	return v
}

// The panes are detached, not destroyed.
pane_view_destroy :: proc(v: ^Pane_View) {
	base.clear_timeout(v.animation_timer)
	for item in v.items do free_item(item)
	delete(v.items)
	base.store_destroy(&v.store)
	base.store_destroy(&v.split_store)
	base_ui.split_view_destroy(v.split)
	base.emitter_destroy(&v.on_did_drop)
	base.emitter_destroy(&v.on_did_sash_change)
	sh_release(&v.element)
	sh_free_later(v)
}

@(private = "file")
free_item :: proc(item: ^Pane_Item) {
	base.store_destroy(&item.store)
	sh_free_later(item)
}

@(private = "file")
make_split :: proc(v: ^Pane_View) {
	v.split = base_ui.split_view_create(v.element, {orientation = v.orientation})
	base.store_add(&v.split_store, base.subscribe(&v.split.on_did_sash_change, v, proc(data: rawptr, _: int) {
		base.fire(&(^Pane_View)(data).on_did_sash_change, struct{}{})
	}))
}

@(private = "file")
split_item :: proc(p: ^Pane) -> base_ui.Split_View_View {
	return {
		data = p,
		element = p.element,
		get_minimum_size = proc(data: rawptr) -> f64 {return pane_minimum_size((^Pane)(data))},
		get_maximum_size = proc(data: rawptr) -> f64 {return pane_maximum_size((^Pane)(data))},
		on_did_change = &p.on_did_change,
		layout = proc(data: rawptr, size, _: f64, _: rawptr) {pane_layout((^Pane)(data), size)},
	}
}

pane_view_add :: proc(v: ^Pane_View, pane: ^Pane, size: f64, index: Maybe(int) = nil) {
	at := index.? or_else len(v.items)
	item := sh_new(Pane_Item)
	item.view, item.pane = v, pane
	inject_at(&v.items, at, item)
	base.store_add(&item.store, base.subscribe(&pane.on_did_change_expansion_state, item, proc(data: rawptr, expanded: bool) {
		item := (^Pane_Item)(data)
		if expanded do item.view.pane_to_reveal = item.pane
		else if item.view.pane_to_reveal == item.pane do item.view.pane_to_reveal = nil
		setup_animation(item.view)
	}))
	pane_set_orientation(pane, v.orientation)
	pane.orthogonal_size = v.orthogonal_size
	base_ui.split_view_add_view(v.split, split_item(pane), size, at)
	if v.dnd != nil do setup_drag(item)
}

pane_view_remove :: proc(v: ^Pane_View, pane: ^Pane) {
	i := pane_view_index(v, pane)
	if i < 0 do return
	base_ui.split_view_remove_view(v.split, i, base_ui.Sizing(base_ui.Sizing_Distribute{}) if pane.expanded else nil)
	item := v.items[i]
	ordered_remove(&v.items, i)
	free_item(item)
	if v.pane_to_reveal == pane do v.pane_to_reveal = nil
	if v.dragged == pane do v.dragged = nil
}

pane_view_index :: proc(v: ^Pane_View, pane: ^Pane) -> int {
	for item, i in v.items do if item.pane == pane do return i
	return -1
}

pane_view_move :: proc(v: ^Pane_View, from, to: ^Pane) {
	a, b := pane_view_index(v, from), pane_view_index(v, to)
	if a < 0 || b < 0 do return
	item := v.items[a]
	ordered_remove(&v.items, a)
	inject_at(&v.items, b, item)
	base_ui.split_view_move_view(v.split, a, b)
}

pane_view_resize :: proc(v: ^Pane_View, pane: ^Pane, size: f64) {
	if i := pane_view_index(v, pane); i >= 0 do base_ui.split_view_resize_view(v.split, i, size)
}

pane_view_get_size :: proc(v: ^Pane_View, pane: ^Pane) -> f64 {
	i := pane_view_index(v, pane)
	return base_ui.split_view_get_view_size(v.split, i) if i >= 0 else -1
}

pane_view_layout :: proc(v: ^Pane_View, height, width: f64) {
	v.orthogonal_size = width if v.orientation == .Vertical else height
	v.size = width if v.orientation == .Horizontal else height
	for item in v.items do item.pane.orthogonal_size = v.orthogonal_size
	base_ui.split_view_layout(v.split, v.size)
}

pane_view_flip_orientation :: proc(v: ^Pane_View, height, width: f64) {
	sizes := make([]f64, len(v.items), context.temp_allocator)
	for item, i in v.items do sizes[i] = pane_view_get_size(v, item.pane)
	v.orientation = .Horizontal if v.orientation == .Vertical else .Vertical
	base.store_clear(&v.split_store)
	base_ui.split_view_remove_all_views(v.split)
	base_ui.split_view_destroy(v.split)
	make_split(v)
	new_size := width if v.orientation == .Horizontal else height
	for item, i in v.items {
		item.pane.orthogonal_size = width if v.orientation == .Vertical else height
		pane_set_orientation(item.pane, v.orientation)
		base_ui.split_view_add_view(v.split, split_item(item.pane), 0.0 if v.size == 0 else new_size * sizes[i] / v.size, i)
	}
	pane_view_layout(v, height, width)
}

@(private = "file")
setup_animation :: proc(v: ^Pane_View) {
	base.clear_timeout(v.animation_timer)
	dom.add_class(v.element, "animated")
	v.animation_timer = base.set_timeout(200, v, proc(data: rawptr) {
		v := (^Pane_View)(data)
		v.animation_timer = 0
		dom.remove_class(v.element, "animated")
		// Reveal only once the size transition has ended, as the scroll position is clamped to the animated size
		pane := v.pane_to_reveal
		v.pane_to_reveal = nil
		if pane == nil do return
		active := dom.active_element(v.element.doc)
		if active != nil && dom.contains(v.element, active) && !dom.contains(pane.element, active) do return
		if i := pane_view_index(v, pane); i >= 0 do base_ui.split_view_reveal_view(v.split, i)
	})
}

@(private = "file")
focus_sibling :: proc(v: ^Pane_View, delta: int) {
	active := dom.active_element(v.element.doc)
	at := -1
	visible := make([dynamic]^Pane, context.temp_allocator)
	for item in v.items do if item.pane.header_visible {
		if item.pane.header == active do at = len(visible)
		append(&visible, item.pane)
	}
	if at >= 0 do dom.focus(visible[clamp(at + delta, 0, len(visible) - 1)].header)
}

@(private = "file")
setup_drag :: proc(item: ^Pane_Item) {
	pane := item.pane
	dom.set_attribute(pane.header, "draggable", "true")
	sh_listen(&item.store, pane.header, .Drag_Start, item, proc(data: rawptr, e: ^dom.Event) {
		item := (^Pane_Item)(data)
		dnd := item.view.dnd.?
		if e.transfer == nil || dnd.can_drag != nil && !dnd.can_drag(dnd.data, item.pane) {
			dom.prevent_default(e)
			dom.stop_propagation(e)
			return
		}
		e.transfer.effect_allowed = {.Move}
		base_ui.apply_drag_image(e, item.pane.options.title)
		if dnd.on_start != nil do dnd.on_start(dnd.data, item.pane, e.transfer)
		item.view.dragged = item.pane
	})
	sh_listen(&item.store, pane.header, .Drag_End, item, proc(data: rawptr, _: ^dom.Event) {
		item := (^Pane_Item)(data)
		dnd := item.view.dnd.?
		item.view.dragged = nil
		for other in item.view.items {
			other.counter = 0
			show_drop(other)
		}
		if dnd.on_end != nil do dnd.on_end(dnd.data, item.pane)
	})
	sh_listen(&item.store, pane.element, .Drag_Enter, item, proc(data: rawptr, _: ^dom.Event) {
		item := (^Pane_Item)(data)
		if !can_drop(item) do return
		item.counter += 1
		show_drop(item)
	})
	sh_listen(&item.store, pane.element, .Drag_Over, item, proc(data: rawptr, e: ^dom.Event) {
		if !can_drop((^Pane_Item)(data)) do return
		dom.prevent_default(e)
		if e.transfer != nil do e.transfer.drop_effect = .Move
	})
	sh_listen(&item.store, pane.element, .Drag_Leave, item, proc(data: rawptr, _: ^dom.Event) {
		item := (^Pane_Item)(data)
		if !can_drop(item) do return
		item.counter = max(0, item.counter - 1)
		show_drop(item)
	})
	sh_listen(&item.store, pane.element, .Drop, item, proc(data: rawptr, e: ^dom.Event) {
		item := (^Pane_Item)(data)
		if !can_drop(item) do return
		base_ui.event_helper_stop(e, true)
		item.counter = 0
		show_drop(item)
		v := item.view
		from := v.dragged
		v.dragged = nil
		if from != nil do base.fire(&v.on_did_drop, Pane_Drop_Event{from, item.pane})
		else if dnd := v.dnd.?; dnd.on_drop != nil do dnd.on_drop(dnd.data, item.pane)
	})
}

@(private = "file")
can_drop :: proc(item: ^Pane_Item) -> bool {
	if item.view.dragged != nil do return item.view.dragged != item.pane
	dnd := item.view.dnd.?
	return dnd.can_drop != nil && dnd.can_drop(dnd.data, item.pane)
}

@(private = "file")
show_drop :: proc(item: ^Pane_Item) {
	color := item.pane.styles.drop_background
	if color == "" do color = "rgba(128, 128, 128, 0.5)"
	dom.style_set(item.pane.element, .Background_Color, color if item.counter > 0 else "")
}
