// Ported from vscode/src/vs/platform/hover/browser/hoverWidget.ts (MIT)
package platform_ui

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"

@(private = "file")
POINTER_SIZE :: 3.0
@(private = "file")
HOVER_BORDER_WIDTH :: 2.0
@(private = "file")
HOVER_WINDOW_EDGE_MARGIN :: 2.0

// The options of a hover without its target, copied. Shared by the hover, its setup and the last hover.
@(private)
Kept_Hover_Options :: struct {
	refs:          int,
	using options: base_ui.Hover_Options,
}

// Content that is an element passes to the copy.
@(private)
hover_options_keep :: proc(options: base_ui.Hover_Options) -> ^Kept_Hover_Options {
	context.allocator = heap()
	k := new(Kept_Hover_Options)
	k.refs = 1
	k.options = options
	k.target = {}
	id := options.id
	switch c in options.content {
	case string:
		k.content = clone(c)
		if id == "" do id = c
	case base.Markdown_String:
		k.content = base.markdown_string_clone(c, heap())
		if id == "" do id = c.value
	case ^dom.Element:
		if c != nil do dom.node_retain(c)
	}
	if k.container != nil do dom.node_retain(k.container)
	if k.position.clipping_element != nil do dom.node_retain(k.position.clipping_element)
	k.id = clone(id)
	k.actions = slice.clone(options.actions)
	for &a in k.actions {
		a.label, a.command_id, a.icon_class = clone(a.label), clone(a.command_id), clone(a.icon_class)
	}
	k.additional_classes = clone_strings(options.additional_classes)
	return k
}

@(private)
hover_options_retain :: proc(k: ^Kept_Hover_Options) -> ^Kept_Hover_Options {
	k.refs += 1
	return k
}

@(private)
hover_options_release :: proc(k: ^Kept_Hover_Options) {
	if k == nil do return
	k.refs -= 1
	if k.refs > 0 do return
	context.allocator = heap()
	switch &c in k.content {
	case string: drop(c)
	case base.Markdown_String: base.markdown_string_destroy(&c)
	case ^dom.Element: release_node(&c)
	}
	if k.container != nil do dom.node_release(k.container)
	if k.position.clipping_element != nil do dom.node_release(k.position.clipping_element)
	drop(k.id)
	for a in k.actions {
		drop(a.label)
		drop(a.command_id)
		drop(a.icon_class)
	}
	delete(k.actions)
	drop_strings(k.additional_classes)
	free(k)
}

@(private)
hover_options_is_empty :: proc(k: ^Kept_Hover_Options) -> bool {
	switch c in k.content {
	case string: return c == ""
	case base.Markdown_String: return false
	case ^dom.Element: return c == nil
	}
	return true
}

// A hover on the screen, or one that waits for its delay.
@(private)
Hover :: struct {
	id:                  u64, // for handles
	service:             ^Hover_Service,
	options:             ^Kept_Hover_Options,
	doc:                 ^dom.Document,
	target:              base_ui.Hover_Target, // the elements are retained, the slice is owned
	store:               base.Disposable_Store,
	box:                 ^base_ui.Hover_Widget,
	pointer:             ^dom.Element, // retained
	container:           ^dom.Element, // retained
	markdown:            ^Rendered_Markdown,
	actions:             [dynamic]^base_ui.Hover_Action,
	resize:              ^dom.Resize_Observer,
	intersection:        ^dom.Intersection_Observer,
	mouse_tracker:       ^Mouse_Tracker,
	lock_mouse_tracker:  ^Mouse_Tracker, // may be the same
	position:            base_ui.Hover_Position, // after falling back if it did not fit
	requested_position:  base_ui.Hover_Position, // each layout starts from it again
	alignment:           base.Anchor_Alignment,
	max_height_ratio:    f64,
	x, y:                f64,
	is_disposed:         bool,
	is_locked:           bool, // by holding Alt, or sticky: does not hide and can be hovered
	added_focus_trap:    bool,
	// The entry of the service's stack
	context_view:        ^base_ui.Context_View, // nil until it is shown
	focus_when_shown:    bool,
	last_focused:        ^dom.Element, // retained
}

@(private)
hover_set_locked :: proc(h: ^Hover, value: bool) {
	if h.is_locked == value do return
	h.is_locked = value
	dom.toggle_class(h.container, "locked", value)
}

// Takes a reference to `options`. The elements of `target` are copied.
@(private)
hover_create :: proc(service: ^Hover_Service, options: ^Kept_Hover_Options, target: base_ui.Hover_Target) -> ^Hover {
	context.allocator = heap()
	h := make_new(Hover)
	h.service = service
	h.options = hover_options_retain(options)
	h.store.items.allocator = heap()
	h.actions.allocator = heap()
	h.target = target
	h.target.target_elements = slice.clone(target.target_elements)
	for el in h.target.target_elements do dom.node_retain(el)
	h.doc = h.target.target_elements[0].doc

	o := options
	h.alignment = o.position.anchor_alignment.? or_else .Left
	compact := o.appearance.compact || o.style != .Default
	show_pointer := o.appearance.show_pointer.? or_else (o.style == .Pointer)
	h.max_height_ratio = 0.5
	if ratio, ok := o.appearance.max_height_ratio.?; ok && ratio > 0 && ratio <= 1 do h.max_height_ratio = ratio

	h.box = base_ui.hover_widget_create(h.doc, !o.appearance.skip_fade_in_animation)
	box := h.box.container_dom_node
	dom.add_class(box, "workbench-hover")
	if compact do dom.add_class(box, "compact")
	if show_pointer {
		h.pointer = dom.node_retain(base_ui.emmet(h.doc, "div.workbench-hover-pointer"))
		dom.add_class(box, "with-pointer")
	}
	for name in o.additional_classes do add_class(box, name)

	// Default to position above when the position is unspecified
	if mouse, ok := o.position.mouse.?; ok {
		h.position = .Below
		h.target.x = mouse.posx + 10
	} else {
		h.position = o.position.hover_position.? or_else .Above
	}
	h.requested_position = h.position

	// Don't allow mousedown out of the widget, otherwise preventDefault will call and text will not be selected.
	base.store_add(&h.store, dom.add_listener(box, .Mouse_Down, h, proc(_: rawptr, e: ^dom.Event) {dom.stop_propagation(e)}))
	base.store_add(&h.store, dom.add_listener(box, .Key_Down, h, proc(data: rawptr, e: ^dom.Event) {
		h := (^Hover)(data)
		event := base_ui.standard_keyboard_event(e)
		if key_is(&event, .Escape) do hover_dispose(h) // Hide hover on escape
		else if event.key_code == .Tab do add_focus_trap(h) // Element hovers can add their first actions after render, in on_did_show.
	}))
	// Hide when the window loses focus
	base.store_add(&h.store, dom.add_listener(h.doc.window, .Blur, h, proc(data: rawptr, _: ^dom.Event) {hover_dispose((^Hover)(data))}))

	row := base_ui.append_emmet(h.box.contents_dom_node, "div.hover-row.markdown-hover")
	contents := base_ui.append_emmet(row, "div.hover-contents")
	switch content in o.content {
	case string:
		dom.set_text_utf8(contents, content)
		dom.style_set(contents, .White_Space, "pre-wrap")
	case ^dom.Element:
		dom.append_child(contents, content)
		dom.add_class(contents, "html-hover-contents")
		watch_size(h, contents) // e.g. collapsible regions
	case base.Markdown_String:
		view_options: base_ui.Markdown_View_Options
		if o.link_handler != nil do view_options.link_handler = {h, proc(data: rawptr, link: string, _: ^dom.Event) {
			o := (^Hover)(data).options
			o.link_handler(o.data, link)
		}}
		h.markdown = render_markdown(service.services, h.doc, content, view_options)
		dom.append_child(contents, h.markdown.view.element)
		if has_code_block(h.markdown.view.element) do dom.add_class(contents, "code-hover-contents")
		watch_size(h, contents) // images load later
	}

	if len(o.actions) > 0 {
		status_bar := base_ui.append_emmet(box, "div.hover-row.status-bar")
		actions := base_ui.append_emmet(status_bar, "div.actions")
		for &a in o.actions {
			keys := ""
			if k := lookup_keybinding(service.services, a.command_id); k != nil do keys = resolved_keybinding_label(k^)
			run := make_new(Action_Run)
			run^ = {h, &a}
			base.store_add(&h.store, base.to_disposable(run, free_later))
			rendered := a
			rendered.data = run
			rendered.run = proc(data: rawptr, target: ^dom.Element) {
				run := (^Action_Run)(data)
				h, a := run.hover, run.action
				if a.run != nil do a.run(a.data, target)
				hover_dispose(h)
			}
			append(&h.actions, base_ui.hover_action_render(actions, rendered, keys))
		}
	}

	h.container = dom.node_retain(base_ui.emmet(h.doc, "div.workbench-hover-container"))
	if h.pointer != nil do dom.append_child(h.container, h.pointer)
	dom.append_child(h.container, box)

	// Determine whether to hide on hover
	hide_on_hover: bool
	if len(o.actions) == 0 { // With actions, require hover so they can be accessed
		if value, ok := o.persistence.hide_on_hover.?; ok {
			hide_on_hover = value
		} else {
			// When unset, will default to true when it's a string or when it's markdown that appears to have no link
			switch content in o.content {
			case string: hide_on_hover = true
			case base.Markdown_String: hide_on_hover = !strings.contains(content.value, "](") && !strings.contains(content.value, "</a>")
			case ^dom.Element:
			}
		}
	}

	// Show the hover hint if needed
	if o.appearance.show_hover_hint {
		status_bar := base_ui.append_emmet(box, "div.hover-row.status-bar")
		info := base_ui.append_emmet(status_bar, "div.info")
		dom.set_text_utf8(info, fmt.tprintf("Hold %s key to mouse over", "Option" when base.IS_MACINTOSH else "Alt"))
	}

	h.mouse_tracker = mouse_tracker_create(h, h.target.target_elements, nil if hide_on_hover else h.container)
	// Another tracker for when the hover is locked. This ensures the hover will hide on mouseout after alt has been released.
	h.lock_mouse_tracker = mouse_tracker_create(h, h.target.target_elements, h.container) if hide_on_hover else h.mouse_tracker
	return h
}

@(private = "file")
Action_Run :: struct {
	hover:  ^Hover,
	action: ^base_ui.Hover_Action_Options,
}

@(private = "file")
has_code_block :: proc(root: ^dom.Element) -> bool {
	for n := root.first; n != nil; n = dom.next_node(n, root) do if n.kind == .Element && dom.atom_string(n.tag) == "pre" do return true
	return false
}

@(private = "file")
watch_size :: proc(h: ^Hover, contents: ^dom.Element) {
	h.resize = dom.resize_observer_create(h.doc, h, proc(data: rawptr, _: []dom.Resize_Entry) {
		h := (^Hover)(data)
		if h.is_disposed || h.context_view == nil do return
		base_ui.context_view_layout(h.context_view) // which calls hover_layout
	})
	dom.resize_observe(h.resize, contents)
}

@(private)
hover_dispose :: proc(h: ^Hover) {
	if h.is_disposed do return
	h.is_disposed = true
	hover_service_on_hover_disposed(h)
	if h.target.dispose != nil do h.target.dispose(h.target.data)

	base.store_destroy(&h.store)
	dom.resize_observer_destroy(h.resize)
	dom.intersection_observer_destroy(h.intersection)
	if h.lock_mouse_tracker != h.mouse_tracker do mouse_tracker_destroy(h.lock_mouse_tracker)
	mouse_tracker_destroy(h.mouse_tracker)
	// The content belongs to the options, which can be shown again.
	if content, ok := h.options.content.(^dom.Element); ok && content.parent != nil && dom.contains(h.container, content) do dom.remove(content)
	if h.markdown != nil do rendered_markdown_destroy(h.markdown)
	for a in h.actions do base_ui.hover_action_destroy(a)
	delete(h.actions)
	base_ui.hover_widget_destroy(h.box)
	release_node(&h.pointer)
	release_node(&h.container)
	for el in h.target.target_elements do dom.node_release(el)
	delete(h.target.target_elements, heap())
	if h.last_focused != nil do dom.node_release(h.last_focused)
	hover_options_release(h.options)
	free_later(h)
}

@(private = "file")
add_focus_trap :: proc(h: ^Hover) {
	if !h.options.trap_focus || h.added_focus_trap do return
	// Add a hover tab loop if the hover has at least one element with a valid tabIndex
	if find_last_focusable_child(h.box.container_dom_node) == nil do return
	h.added_focus_trap = true
	before := dom.prepend_child(h.container, base_ui.emmet(h.doc, "div"))
	after := base_ui.append_emmet(h.container, "div")
	set_tab_index(before, 0)
	set_tab_index(after, 0)
	base.store_add(&h.store, dom.add_listener(after, .Focus, h, proc(data: rawptr, e: ^dom.Event) {
		dom.focus((^Hover)(data).box.container_dom_node)
		dom.prevent_default(e)
	}))
	base.store_add(&h.store, dom.add_listener(before, .Focus, h, proc(data: rawptr, e: ^dom.Event) {
		box := (^Hover)(data).box.container_dom_node
		last := find_last_focusable_child(box)
		dom.focus(last if last != nil else box)
		dom.prevent_default(e)
	}))
}

@(private = "file")
find_last_focusable_child :: proc(root: ^dom.Node) -> ^dom.Element {
	for n := root.last; n != nil; n = n.prev {
		if n.kind == .Element && dom.tab_index(n) >= 0 do return n
		if found := find_last_focusable_child(n); found != nil do return found
	}
	return nil
}

// Goes into the context view.
@(private)
hover_render :: proc(h: ^Hover, container: ^dom.Element) {
	h.mouse_tracker.can_suppress_mouse_out = true
	h.lock_mouse_tracker.can_suppress_mouse_out = true
	dom.append_child(container, h.container)
	s := h.service.services
	if active := dom.active_element(h.doc); active != nil && dom.contains(h.container, active) {
		keys := ""
		if k := lookup_keybinding(s, "editor.action.accessibleView"); k != nil do keys = resolved_keybinding_aria_label(k^)
		wanted := platform.configuration_service_get_bool(s.configuration, "accessibility.verbosity.hover") && is_screen_reader_optimized(s)
		if hint := base_ui.get_hover_accessible_view_hint(wanted, keys, context.temp_allocator); hint != "" do base_ui.aria_status(hint)
	}
	hover_layout(h)
	add_focus_trap(h)
}

@(private = "file")
Target_Rect :: struct {
	left, right, top, bottom, width, height: f64,
	center_x, center_y:                      f64,
}

@(private)
hover_layout :: proc(h: ^Hover) {
	if h.is_disposed do return
	// Cancel any pending mouseout timers since the hover is being repositioned. The mouse may end up back inside the hover after
	// the layout.
	mouse_tracker_suppress_pending_mouse_out(h.mouse_tracker)
	mouse_tracker_suppress_pending_mouse_out(h.lock_mouse_tracker)

	box := h.box.container_dom_node
	// Re-evaluate the fallback from the requested position on every layout, since the content size may have changed
	h.position = h.requested_position
	dom.remove_class(box, "right-aligned")
	// Measure the full content when choosing the side, not the maximum height of a previous layout
	dom.style_remove(box, .Max_Height)
	dom.style_remove(h.box.contents_dom_node, .Max_Height)
	dom.style_remove(box, .Max_Width)

	bounds := dom.get_bounding_client_rect(h.target.target_elements[0])
	r := Target_Rect{left = bounds.x, right = bounds.x + bounds.w, top = bounds.y, bottom = bounds.y + bounds.h}
	if clipping := h.options.position.clipping_element; clipping != nil {
		c := dom.get_bounding_client_rect(clipping)
		top, right := max(r.top, c.y), min(r.right, c.x + c.w)
		bottom, left := min(r.bottom, c.y + c.h), max(r.left, c.x)
		// Keep the whole target when none of it is visible
		if left <= right && top <= bottom do r.top, r.right, r.bottom, r.left = top, right, bottom, left
	}
	r.width, r.height = r.right - r.left, r.bottom - r.top
	r.center_x, r.center_y = r.left + r.width / 2, r.top + r.height / 2

	// These calls adjust the position depending on spacing.
	adjust_horizontal_position(h, r)
	adjust_vertical_position(h, r)
	// This call limits the maximum height of the hover.
	adjust_max_height(h, r)

	// Offset the hover position if there is a pointer so it aligns with the target element
	dom.style_remove(h.container, .Padding_Top)
	dom.style_remove(h.container, .Padding_Right)
	dom.style_remove(h.container, .Padding_Bottom)
	dom.style_remove(h.container, .Padding_Left)
	dom.style_remove(h.container, .Margin_Top)
	dom.style_remove(h.container, .Margin_Right)
	dom.style_remove(h.container, .Margin_Bottom)
	dom.style_remove(h.container, .Margin_Left)
	if h.pointer != nil {
		switch h.position {
		case .Right:
			r.left += POINTER_SIZE
			r.right += POINTER_SIZE
			dom.style_set_px(h.container, .Padding_Left, POINTER_SIZE)
			dom.style_set_px(h.container, .Margin_Left, -POINTER_SIZE)
		case .Left:
			r.left -= POINTER_SIZE
			r.right -= POINTER_SIZE
			dom.style_set_px(h.container, .Padding_Right, POINTER_SIZE)
			dom.style_set_px(h.container, .Margin_Right, -POINTER_SIZE)
		case .Below:
			r.top += POINTER_SIZE
			r.bottom += POINTER_SIZE
			dom.style_set_px(h.container, .Padding_Top, POINTER_SIZE)
			dom.style_set_px(h.container, .Margin_Top, -POINTER_SIZE)
		case .Above:
			r.top -= POINTER_SIZE
			r.bottom -= POINTER_SIZE
			dom.style_set_px(h.container, .Padding_Bottom, POINTER_SIZE)
			dom.style_set_px(h.container, .Margin_Bottom, -POINTER_SIZE)
		}
		r.center_x, r.center_y = r.left + r.width / 2, r.top + r.height / 2
	}

	compute_x(h, r)
	compute_y(h, r)
	if h.pointer != nil {
		dom.remove_class(h.pointer, "top", "left", "right", "bottom")
		// The offset along the previous axis would override the new side's CSS position
		dom.style_remove(h.pointer, .Top)
		dom.style_remove(h.pointer, .Left)
		set_pointer_position(h, r)
	}
	base_ui.hover_widget_on_contents_changed(h.box)
}

@(private = "file")
compute_x :: proc(h: ^Hover, t: Target_Rect) {
	box := h.box.container_dom_node
	hover_width := dom.client_width(box) + HOVER_BORDER_WIDTH
	if x, ok := h.target.x.?; ok {
		h.x = x
	} else if h.position == .Right {
		h.x = t.right
	} else if h.position == .Left {
		h.x = t.left - hover_width
	} else {
		switch {
		case h.alignment == .Right: h.x = t.right - hover_width
		case h.pointer != nil: h.x = t.center_x - dom.client_width(box) / 2
		case: h.x = t.left
		}
		// Hover is going beyond window towards right end
		if h.x + hover_width >= h.doc.width {
			dom.add_class(box, "right-aligned")
			h.x = max(h.doc.width - hover_width - HOVER_WINDOW_EDGE_MARGIN, 0)
		}
	}
	// Hover is going beyond window towards left end
	if h.x < 0 do h.x = t.left + HOVER_WINDOW_EDGE_MARGIN
}

@(private = "file")
compute_y :: proc(h: ^Hover, t: Target_Rect) {
	box := h.box.container_dom_node
	if y, ok := h.target.y.?; ok {
		h.y = y
	} else if h.position == .Above {
		h.y = t.top
	} else if h.position == .Below {
		h.y = t.bottom - 2
	} else {
		h.y = t.center_y + dom.client_height(box) / 2 if h.pointer != nil else t.bottom
		// Keep side hovers within the window so the context view does not need to move them away from the position the pointer was
		// computed for
		if !h.options.position.force_position {
			hover_height := dom.client_height(box) + HOVER_BORDER_WIDTH
			h.y = max(min(h.y, h.doc.height - HOVER_WINDOW_EDGE_MARGIN), hover_height + HOVER_WINDOW_EDGE_MARGIN)
		}
	}
	// Hover on bottom is going beyond window
	if h.y > h.doc.height do h.y = t.bottom
}

@(private = "file")
adjust_horizontal_position :: proc(h: ^Hover, t: Target_Rect) {
	// Do not adjust horizontal hover position if x coordinate is provided
	if h.target.x != nil do return
	box := h.box.container_dom_node
	if h.alignment == .Right && (h.position == .Above || h.position == .Below) {
		available := t.right - HOVER_WINDOW_EDGE_MARGIN - HOVER_BORDER_WIDTH
		if dom.client_width(box) > available do dom.style_set_px(box, .Max_Width, max(available, 0))
		return
	}

	pointer_offset: f64 = POINTER_SIZE if h.pointer != nil else 0
	// When force position is enabled, restrict max width
	if h.options.position.force_position {
		padding := pointer_offset + HOVER_BORDER_WIDTH
		if h.position == .Right do dom.style_set_px(box, .Max_Width, h.doc.width - t.right - padding)
		else if h.position == .Left do dom.style_set_px(box, .Max_Width, t.left - padding)
		return
	}

	needed := dom.client_width(box) + pointer_offset
	if h.position == .Right {
		// Hover on the right is going beyond window: flip when there's enough room on the left
		if h.doc.width - t.right < needed do h.position = .Left if t.left >= needed else .Below
	} else if h.position == .Left {
		if t.left < needed do h.position = .Right if h.doc.width - t.right >= needed else .Below
		// Only applies while the hover is still on the left, so the fallback chosen above is not overridden
		if h.position == .Left && t.left - needed <= 0 do h.position = .Right
	}
}

@(private = "file")
adjust_vertical_position :: proc(h: ^Hover, t: Target_Rect) {
	if h.target.y != nil || h.options.position.force_position do return
	box := h.box.container_dom_node
	pointer_offset: f64 = POINTER_SIZE if h.pointer != nil else 0
	// Compare against the height the hover will have once its maximum height is applied
	max_height := h.doc.height * h.max_height_ratio
	if h.position == .Above {
		if t.top - min(dom.client_height(box), max_height) - pointer_offset < 0 do h.position = .Below
	} else if h.position == .Below {
		if t.bottom + min(dom.offset_height(box), max_height) + pointer_offset > h.doc.height do h.position = .Above
	}
}

@(private = "file")
adjust_max_height :: proc(h: ^Hover, t: Target_Rect) {
	max_height := h.doc.height * h.max_height_ratio
	// When force position is enabled, restrict max height
	if h.options.position.force_position {
		padding: f64 = (POINTER_SIZE if h.pointer != nil else 0) + HOVER_BORDER_WIDTH
		if h.position == .Above do max_height = min(max_height, t.top - padding)
		else if h.position == .Below do max_height = min(max_height, h.doc.height - t.bottom - padding)
	}

	box, contents := h.box.container_dom_node, h.box.contents_dom_node
	dom.style_remove(box, .Max_Height)
	outside := dom.offset_height(box) - dom.offset_height(contents)
	dom.style_set_px(box, .Max_Height, max_height)
	dom.style_set_px(contents, .Max_Height, max(0, max_height - outside))
	if dom.client_height(contents) < dom.scroll_height(contents) {
		// Add padding for a vertical scrollbar
		dom.style_set_px(contents, .Padding_Right, h.box.scrollbar.options.vertical_scrollbar_size)
	}
}

@(private = "file")
set_pointer_position :: proc(h: ^Hover, t: Target_Rect) {
	box := h.box.container_dom_node
	switch h.position {
	case .Left, .Right:
		dom.add_class(h.pointer, "right" if h.position == .Left else "left")
		hover_height := dom.client_height(box)
		// If hover is taller than target, then show the pointer at the center of target
		if hover_height > t.height do dom.style_set_px(h.pointer, .Top, t.center_y - (h.y - hover_height) - POINTER_SIZE)
		// Otherwise show the pointer at the center of hover, unrounded so it stays centred
		else do dom.style_set_px(h.pointer, .Top, hover_height / 2 - POINTER_SIZE)
	case .Above, .Below:
		dom.add_class(h.pointer, "bottom" if h.position == .Above else "top")
		// Position pointer at the center of the hover, unrounded so it stays centred
		left := dom.client_width(box) / 2 - POINTER_SIZE
		// If pointer goes beyond target then position it at the center of the target
		if x := h.x + left; x < t.left || x > t.right do left = t.center_x - h.x - POINTER_SIZE
		dom.style_set_px(h.pointer, .Left, left)
	}
}

// #region Mouse tracker

// Disposes an unlocked hover some time after the mouse left all elements, so that it can move into the hover.
@(private)
Mouse_Tracker :: struct {
	hover:                            ^Hover,
	elements:                         [dynamic]^dom.Element, // borrowed
	store:                            base.Disposable_Store,
	timer:                            base.Timeout_Timer,
	is_mouse_in:                      bool,
	// Mouseouts that start before the tracked elements are shown cannot be caused by them being resized or repositioned.
	can_suppress_mouse_out:           bool,
	is_pending_mouse_out_suppressible: bool,
	suppress_next_mouse_out:          bool,
}

@(private = "file")
mouse_tracker_create :: proc(h: ^Hover, elements: []^dom.Element, last: ^dom.Element) -> ^Mouse_Tracker {
	t := make_new(Mouse_Tracker)
	t.hover = h
	t.is_mouse_in = true
	t.elements.allocator = heap()
	t.store.items.allocator = heap()
	for el in elements do mouse_tracker_add_element(t, el)
	if last != nil do mouse_tracker_add_element(t, last)
	return t
}

@(private = "file")
mouse_tracker_destroy :: proc(t: ^Mouse_Tracker) {
	base.store_destroy(&t.store)
	base.timeout_timer_destroy(&t.timer)
	delete(t.elements)
	free_later(t)
}

// Mouse events on this element count as being inside the tracked area, until it is destroyed or removed.
@(private)
mouse_tracker_add_element :: proc(t: ^Mouse_Tracker, el: ^dom.Element) {
	if slice.contains(t.elements[:], el) do return
	append(&t.elements, el)
	base.store_add(&t.store, dom.add_listener(el, .Mouse_Over, t, proc(data: rawptr, _: ^dom.Event) {
		t := (^Mouse_Tracker)(data)
		t.is_mouse_in = true
		t.suppress_next_mouse_out = false
		base.timeout_timer_cancel(&t.timer)
	}))
	base.store_add(&t.store, dom.add_listener(el, .Mouse_Leave, t, proc(data: rawptr, _: ^dom.Event) {
		t := (^Mouse_Tracker)(data)
		t.is_mouse_in = false
		t.is_pending_mouse_out_suppressible = t.can_suppress_mouse_out
		// Evaluate whether the mouse is still outside asynchronously such that other mouse targets have the opportunity to first
		// their mouse in event.
		base.timeout_timer_cancel_and_set(&t.timer, t, proc(data: rawptr) {
			t := (^Mouse_Tracker)(data)
			if !t.is_mouse_in && !t.suppress_next_mouse_out && !t.hover.is_locked do hover_dispose(t.hover)
		}, 200)
	}))
}

// The nested hover `el` belongs to is going away.
@(private)
mouse_tracker_remove_element :: proc(t: ^Mouse_Tracker, el: ^dom.Element) {
	if i, ok := slice.linear_search(t.elements[:], el); ok do ordered_remove(&t.elements, i)
}

// Avoids spurious dismissals caused by an element shrinking away from the cursor. Ends when the mouse next enters an element.
@(private = "file")
mouse_tracker_suppress_pending_mouse_out :: proc(t: ^Mouse_Tracker) {
	if !t.is_mouse_in && t.is_pending_mouse_out_suppressible do t.suppress_next_mouse_out = true
}

// #endregion
