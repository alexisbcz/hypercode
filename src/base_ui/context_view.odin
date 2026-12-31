// Ported from vscode/src/vs/base/browser/ui/contextview/contextview.ts (MIT)
// Shows one floating view next to an anchor. There is no browser top layer: views are placed with a fixed position at
// the end of a container (usually the body) and ordered by z-index.
package base_ui

import "core:fmt"
import "hc:base"
import "hc:dom"

Context_View_Dom_Position :: enum u8 {
	Absolute = 1,
	Fixed,
	Fixed_Shadow,
	// Upstream hosts the view inside its owner as a manual popover in the browser's top layer. Without a top layer the
	// view always takes upstream's fallback: Fixed (or Fixed_Shadow) in the fallback container.
	Popover,
	Popover_Shadow,
}

is_popover_dom_position :: proc(position: Context_View_Dom_Position) -> bool {
	return position == .Popover || position == .Popover_Shadow
}

Context_View_Render_Context :: struct {
	dom_position: Context_View_Dom_Position, // where the view is really hosted, after the popover fallback
}

Context_View_Options :: struct {
	data:                   rawptr,
	// The container to use for a popover of `owner`. Default: the body.
	get_fallback_container: proc(data: rawptr, owner: ^dom.Element) -> ^dom.Element,
}

// Where to show a view: beside an element, at a mouse event, or at a rectangle.
View_Anchor :: Context_Menu_Anchor

Context_View_Close_Animation :: struct {
	class_name:                string,
	duration:                  f64, // ms
	// All requirements must match one ancestor; a requirement is met by any of its classes.
	required_ancestor_classes: [][]string,
}

Context_View_Delegate :: struct {
	data:                  rawptr,
	get_anchor:            proc(data: rawptr) -> View_Anchor,
	// Fills the container. The result is disposed when the view was hidden.
	render:                proc(data: rawptr, container: ^dom.Element, ctx: Context_View_Render_Context) -> base.Disposable,
	focus:                 proc(data: rawptr),
	layout:                proc(data: rawptr),
	anchor_alignment:      base.Anchor_Alignment,
	anchor_position:       base.Anchor_Position,
	anchor_axis_alignment: base.Anchor_Axis_Alignment,
	can_relayout:          Maybe(bool), // default: true
	on_dom_event:          proc(data: rawptr, e: ^dom.Event, active_element: ^dom.Element),
	on_hide:               proc(data: rawptr, hide_data: rawptr),
	close_animation:       Maybe(Context_View_Close_Animation), // borrowed while the view is shown
	host_as_popover:       Host_As_Popover,
	layer:                 int, // views with higher layers are above
}

Host_As_Popover :: enum u8 {
	No,
	Yes,
	Allow_Keybindings,
}

Context_View_Provider :: struct {
	data:              rawptr,
	show_context_view: proc(data: rawptr, delegate: Context_View_Delegate, container: ^dom.Element),
	hide_context_view: proc(data: rawptr),
	layout:            proc(data: rawptr),
}

has_required_ancestor_classes :: proc(element: ^dom.Element, class_names: [][]string) -> bool {
	if len(class_names) == 0 do return true
	for candidate := element; candidate != nil; {
		all := true
		for requirement in class_names {
			any := false
			for class in requirement do if dom.has_class(candidate, class) do any = true
			if !any do all = false
		}
		if all do return true
		if parent := dom.parent_element(candidate); parent != nil {
			candidate = parent
		} else {
			root := dom.containing_shadow_root(candidate)
			candidate = dom.shadow_host(root) if root != nil else nil
		}
	}
	return false
}

CONTEXT_VIEW_MENU_MOTION_CLASS :: "context-view-menu-motion"
CONTEXT_VIEW_MENU_MOTION_CLOSING_CLASS :: "context-view-menu-motion-closing"
CONTEXT_VIEW_MENU_MOTION_CLOSE_ANIMATION_DURATION :: 150
CONTEXT_VIEW_CLOSE_ANIMATION_DURATION_VARIABLE :: "--vscode-context-view-close-animation-duration"
CONTEXT_VIEW_MENU_MOTION_SHADOW_VARIABLE :: "--vscode-context-view-menu-motion-shadow"
CONTEXT_VIEW_MENU_MOTION_BACKDROP_OPACITY_VARIABLE :: "--vscode-context-view-menu-motion-backdrop-opacity"
CONTEXT_VIEW_MENU_MOTION_CLOSE_START_OPACITY_VARIABLE :: "--vscode-context-view-menu-motion-close-start-opacity"
CONTEXT_VIEW_MENU_MOTION_CLOSE_START_TRANSFORM_VARIABLE :: "--vscode-context-view-menu-motion-close-start-transform"
CONTEXT_VIEW_MENU_MOTION_OPEN_DURATION_MS :: 250
CONTEXT_VIEW_MENU_MOTION_EASING :: "cubic-bezier(0.22, 1, 0.36, 1)"

CONTEXT_VIEW_MENU_MOTION_ANCESTOR_CLASSES := [][]string{{"modern-ui", "modern-ui-frosted-glass"}, {"monaco-enable-motion"}}

context_view_menu_close_animation :: proc() -> Context_View_Close_Animation {
	return {
		CONTEXT_VIEW_MENU_MOTION_CLOSING_CLASS,
		CONTEXT_VIEW_MENU_MOTION_CLOSE_ANIMATION_DURATION,
		CONTEXT_VIEW_MENU_MOTION_ANCESTOR_CLASSES,
	}
}

@(private = "file")
MOTION_PREFIX :: ".modern-ui.monaco-enable-motion .context-view." + CONTEXT_VIEW_MENU_MOTION_CLASS

@(private = "file")
MOTION_CSS :: MOTION_PREFIX + ` {
	animation: none;
	box-shadow: none;
	overflow: visible;
}
` + MOTION_PREFIX + ` > .monaco-scrollable-element {
	animation: context-view-menu-motion-open 250ms ` + CONTEXT_VIEW_MENU_MOTION_EASING + ` backwards;
	box-shadow: var(` + CONTEXT_VIEW_MENU_MOTION_SHADOW_VARIABLE + `);
	transform-origin: top left;
	will-change: opacity;
}
` + MOTION_PREFIX + `.right > .monaco-scrollable-element {
	transform-origin: top right;
}
` + MOTION_PREFIX + `.top > .monaco-scrollable-element {
	transform-origin: bottom left;
}
` + MOTION_PREFIX + `.top.right > .monaco-scrollable-element {
	transform-origin: bottom right;
}
` + MOTION_PREFIX + `.` + CONTEXT_VIEW_MENU_MOTION_CLOSING_CLASS + ` > .monaco-scrollable-element {
	animation: context-view-menu-motion-close var(` + CONTEXT_VIEW_CLOSE_ANIMATION_DURATION_VARIABLE + `) ` + CONTEXT_VIEW_MENU_MOTION_EASING + ` both;
	pointer-events: none;
}
@keyframes context-view-menu-motion-open {
	from, to {
		` + CONTEXT_VIEW_MENU_MOTION_BACKDROP_OPACITY_VARIABLE + `: 100%;
	}
	0% {
		opacity: 0;
		transform: scale(0.97);
	}
	100% {
		opacity: 1;
		transform: scale(1);
	}
}
@keyframes context-view-menu-motion-close {
	from, to {
		` + CONTEXT_VIEW_MENU_MOTION_BACKDROP_OPACITY_VARIABLE + `: 100%;
	}
	0% {
		opacity: var(` + CONTEXT_VIEW_MENU_MOTION_CLOSE_START_OPACITY_VARIABLE + `, 1);
		transform: var(` + CONTEXT_VIEW_MENU_MOTION_CLOSE_START_TRANSFORM_VARIABLE + `, scale(1));
	}
	100% {
		opacity: 0;
		transform: scale(0.99);
	}
}
`

@(init, private = "file")
register_context_view_css :: proc "contextless" () {register_widget_css("contextview", CONTEXT_VIEW_CSS)}

// contextview.css and the menu motion sheet
CONTEXT_VIEW_CSS :: `
.context-view {
	position: absolute;
}

.context-view.fixed {
	all: initial;
	font-family: inherit;
	font-size: 13px;
	position: fixed;
	color: inherit;
}
` + MOTION_CSS

@(private = "file")
SHADOW_ROOT_CSS :: `
:host {
	all: initial; /* 1st rule so subsequent properties are reset. */
}

.codicon[class*='codicon-'] {
	font: normal normal normal 16px/1 codicon;
	display: inline-block;
	text-decoration: none;
	text-align: center;
	user-select: none;
}

:host {
	font-family: -apple-system, BlinkMacSystemFont, "Segoe WPC", "Segoe UI", "HelveticaNeue-Light", system-ui, "Ubuntu", "Droid Sans", sans-serif;
}
`

// How far to move a view on one axis so that it starts on a whole device pixel. The view rounds the edge that faces its
// anchor to the nearest device pixel: the end when the view is before the anchor or lines up with the anchor's end,
// otherwise the start. When the view was laid out to end at the anchor's edge, its end is painted at that edge's device
// pixel, so it neither covers the anchor nor leaves a gap. If that would move the view out of the viewport, a view that
// lines up with its anchor rounds the other way, and a view beside its anchor stays unaligned.
@(private = "file")
view_alignment_offset :: proc(
	start, size, anchor_start, anchor_size, rendered_start, rendered_size, viewport_size, device_pixel_ratio: f64,
) -> f64 {
	EPSILON :: 0.01
	before := start + size <= anchor_start + EPSILON
	beside := before || start + EPSILON >= anchor_start + anchor_size
	ends_with_anchor := abs(start + size - (anchor_start + anchor_size)) <= EPSILON && abs(start - anchor_start) > EPSILON
	roundings := [3]Device_Pixel_Rounding{.Nearest_End if before || (!beside && ends_with_anchor) else .Nearest, .Start, .End}
	count := 1 if beside else 3
	anchor_edge := anchor_start if before else anchor_start + anchor_size
	anchor_end: Maybe(f64)
	if abs(start + size - anchor_edge) <= EPSILON do anchor_end = anchor_edge - start + rendered_start
	for rounding in roundings[:count] {
		offset := get_device_pixel_alignment_offset(rendered_start, device_pixel_ratio, rounding, rendered_size, anchor_end)
		// Allows for floating-point error when a move lands exactly on the viewport's edge
		if (offset >= 0 || rendered_start + offset >= -0.001) &&
		   (offset <= 0 || rendered_start + rendered_size + offset <= viewport_size + 0.001) {
			return offset
		}
	}
	return 0
}

// Moves a laid-out position so that the border box starts on whole device pixels, without covering the window controls
// when the view at `position` does not.
align_view_to_device_pixels :: proc(
	position: Window_Controls_Overlay_Position,
	layout_size, rendered_size: base.Layout_Size,
	anchor, viewport: base.Layout_Rect,
	device_pixel_ratio: f64,
	titlebar_area_rect: Maybe(Window_Controls_Overlay_Titlebar_Rect),
) -> Window_Controls_Overlay_Position {
	aligned := Window_Controls_Overlay_Position {
		top = position.top + view_alignment_offset(
			position.top, layout_size.height, anchor.top, anchor.height,
			position.top - viewport.top, rendered_size.height, viewport.height, device_pixel_ratio,
		),
		left = position.left + view_alignment_offset(
			position.left, layout_size.width, anchor.left, anchor.width,
			position.left - viewport.left, rendered_size.width, viewport.width, device_pixel_ratio,
		),
	}
	_, covers := avoid_window_controls_overlay(titlebar_area_rect, viewport, rendered_size, position)
	if covers do return aligned
	candidates := [?]Window_Controls_Overlay_Position{aligned, {position.top, aligned.left}, {aligned.top, position.left}}
	for candidate in candidates {
		_, moved := avoid_window_controls_overlay(titlebar_area_rect, viewport, rendered_size, candidate)
		if !moved do return candidate
	}
	return position
}

get_anchor_rect :: proc(anchor: View_Anchor) -> base.Layout_Rect {
	switch a in anchor {
	case ^dom.Element:
		p := get_dom_node_page_position(a)
		return {top = p.top, left = p.left, width = p.width, height = p.height}
	case base.Anchor:
		width, height := a.width.? or_else 0, a.height.? or_else 0
		return {top = a.y, left = a.x, width = width if width != 0 else 1, height = height if height != 0 else 2}
	case Standard_Mouse_Event:
		// The mouse location is treated like a small block, so that the view is not exactly under the mouse, where it
		// could trigger an action.
		return {top = a.posy, left = a.posx, width = 2, height = 2}
	}
	return {width = 1, height = 2}
}

// The context view that contains the focus, also when it is hosted in a shadow root.
get_focused_context_view :: proc(doc: ^dom.Document) -> ^dom.Element {
	active := dom.active_element(doc)
	return find_parent_with_class(active, "context-view") if active != nil else nil
}

is_context_view_focused :: proc(doc: ^dom.Document) -> bool {
	return get_focused_context_view(doc) != nil
}

@(private = "file")
Hiding :: struct {
	timer:      base.Timer,
	to_dispose: base.Disposable,
	class_name: string,
}

Context_View :: struct {
	doc:                      ^dom.Document,
	container:                ^dom.Element, // borrowed
	view:                     ^dom.Element, // retained
	use_fixed_position:       bool,
	use_shadow_dom:           bool,
	visible:                  bool,
	delegate:                 Context_View_Delegate,
	to_dispose_on_clean:      base.Disposable,
	to_dispose_on_set_container: base.Disposable_Store,
	hiding:                   Maybe(Hiding),
	shadow_root_host_element: ^dom.Element, // retained
	dom_position:             Context_View_Dom_Position,
	options:                  Context_View_Options,
	show_count:               int,
}

// Destroy the result with context_view_destroy, before the document. `container` must outlive it or be replaced.
context_view_create :: proc(container: ^dom.Element, dom_position: Context_View_Dom_Position, options := Context_View_Options{}) -> ^Context_View {
	v := w_new(Context_View)
	v.doc = container.doc
	v.options = options
	v.dom_position = .Absolute
	v.view = dom.node_retain(emmet(v.doc, ".context-view"))
	dom_hide(v.view)
	context_view_set_container(v, container, dom_position)
	return v
}

context_view_destroy :: proc(v: ^Context_View) {
	context_view_hide(v, nil, true)
	complete_hide_animation(v)
	context_view_set_container(v, nil, .Absolute)
	ui_release_node(&v.view)
	w_free_later(v)
}

@(private = "file")
uses_shadow :: proc(position: Context_View_Dom_Position) -> bool {
	return position == .Fixed_Shadow || position == .Popover_Shadow
}

context_view_set_container :: proc(v: ^Context_View, container: ^dom.Element, dom_position: Context_View_Dom_Position) {
	previous := v.dom_position
	use_shadow := uses_shadow(dom_position)
	unchanged := container == v.container && v.use_shadow_dom == use_shadow && is_popover_dom_position(previous) == is_popover_dom_position(dom_position)

	v.dom_position = dom_position
	v.use_fixed_position = dom_position != .Absolute
	v.use_shadow_dom = use_shadow
	if unchanged do return

	if v.container != nil {
		base.store_clear(&v.to_dispose_on_set_container)
		if v.view.parent != nil do dom.remove(v.view)
		ui_release_node(&v.shadow_root_host_element)
		v.container = nil
	}
	if container == nil do return
	v.container = container

	// A popover is attached when it is shown, see show_popover.
	is_popover := is_popover_dom_position(dom_position)
	if use_shadow && !is_popover {
		host := dom.node_retain(append_emmet(container, ".shadow-root-host"))
		v.shadow_root_host_element = host
		dom.style_set(host, .Position, "fixed")
		dom.style_set_px(host, .Top, 0)
		dom.style_set_px(host, .Left, 0)
		dom.style_set_px(host, .Width, 0)
		dom.style_set_px(host, .Height, 0)
		root := dom.attach_shadow(host)
		style := dom.create_element(v.doc, "style")
		dom.set_text_utf8(style, SHADOW_ROOT_CSS)
		dom.append_children(root, style, v.view, dom.create_element(v.doc, "slot"))
	} else if !is_popover {
		dom.append_child(container, v.view)
	}

	for type in ([?]dom.Event_Type{.Click, .Key_Down, .Focus, .Blur}) {
		base.store_add(&v.to_dispose_on_set_container, dom.add_listener(container, type, v, proc(data: rawptr, e: ^dom.Event) {
			handle_dom_event((^Context_View)(data), e, false)
		}))
	}
	base.store_add(&v.to_dispose_on_set_container, dom.add_listener(container, .Click, v, proc(data: rawptr, e: ^dom.Event) {
		handle_dom_event((^Context_View)(data), e, true)
	}, {capture = true}))
}

// Upstream's fallback without the Popover API: a fixed position in the fallback container.
@(private = "file")
show_popover :: proc(v: ^Context_View) {
	owner := v.container
	if owner == nil do return
	fallback: ^dom.Element
	if v.options.get_fallback_container != nil do fallback = v.options.get_fallback_container(v.options.data, owner)
	if fallback == nil do fallback = v.doc.body
	context_view_set_container(v, fallback, .Fixed_Shadow if v.dom_position == .Popover_Shadow else .Fixed)
}

// `delegate` is copied; what it points to must stay valid until the view was hidden.
context_view_show :: proc(v: ^Context_View, delegate: Context_View_Delegate) {
	v.show_count += 1
	show_count := v.show_count
	complete_hide_animation(v)
	if v.visible do context_view_hide(v, nil, true)
	if is_popover_dom_position(v.dom_position) do show_popover(v)

	// Show static box
	dom.clear_children(v.view)
	dom.set_class_name(v.view, "context-view monaco-component")
	dom.style_set_px(v.view, .Top, 0)
	dom.style_set_px(v.view, .Left, 0)
	z_index := f64(2575 + delegate.layer)
	dom.style_set_number(v.view, .Z_Index, z_index)
	if v.shadow_root_host_element != nil do dom.style_set_number(v.shadow_root_host_element, .Z_Index, z_index)
	dom.style_set(v.view, .Position, "fixed" if v.use_fixed_position else "absolute")
	dom_show(v.view)

	// Render content
	v.to_dispose_on_clean = delegate.render(delegate.data, v.view, {v.dom_position})

	// Set active delegate
	v.delegate = delegate
	v.visible = true

	do_layout(v)

	// Layout may have hidden the view or shown another one
	if !v.visible || v.show_count != show_count do return
	if delegate.focus != nil do delegate.focus(delegate.data)
}

context_view_get_view_element :: proc(v: ^Context_View) -> ^dom.Element {return v.view}

// The position the view is hosted at, after any popover fallback.
context_view_get_effective_dom_position :: proc(v: ^Context_View) -> Context_View_Dom_Position {return v.dom_position}

context_view_layout :: proc(v: ^Context_View) {
	if !v.visible do return
	if can, set := v.delegate.can_relayout.?; set && !can {
		context_view_hide(v)
		return
	}
	if v.delegate.layout != nil do v.delegate.layout(v.delegate.data)
	do_layout(v)
}

@(private = "file")
do_layout :: proc(v: ^Context_View) {
	// The delegate's layout may have hidden the view
	if !v.visible do return

	anchor := get_anchor_rect(v.delegate.get_anchor(v.delegate.data))
	viewport := base.Layout_Rect{width = v.doc.width, height = v.doc.height}
	dom.toggle_class(v.view, "fixed", v.use_fixed_position)
	dom.style_set_px(v.view, .Top, 0)
	dom.style_set_px(v.view, .Left, 0)
	origin := get_dom_node_page_position(v.view)
	view := base.Layout_Size{get_total_width(v.view), get_total_height(v.view)}
	result := base.layout2d(viewport, view, anchor, {v.delegate.anchor_alignment, v.delegate.anchor_position, v.delegate.anchor_axis_alignment})
	titlebar_area_rect := get_visible_wco_titlebar_area_rect(v.doc)
	adjusted, moved := avoid_window_controls_overlay(titlebar_area_rect, viewport, view, {result.top, result.left})

	dom.remove_class(v.view, "top", "bottom", "left", "right")
	if !moved {
		dom.add_class(v.view, "bottom" if result.anchor_position == .Below else "top")
		dom.add_class(v.view, "left" if result.anchor_alignment == .Left else "right")
	} else {
		dom.add_class(v.view, "bottom" if adjusted.top >= anchor.top + anchor.height else "top")
		dom.add_class(v.view, "left" if adjusted.left >= anchor.left else "right")
	}

	aligned := align_view_to_device_pixels(adjusted, view, {origin.width, origin.height}, anchor, viewport, v.doc.scale, titlebar_area_rect)
	dom.style_set_px(v.view, .Top, aligned.top - origin.top)
	dom.style_set_px(v.view, .Left, aligned.left - origin.left)
	dom.style_set(v.view, .Width, "initial")
}

// `hide_data` is passed to the delegate's on_hide.
context_view_hide :: proc(v: ^Context_View, hide_data: rawptr = nil, skip_animation := false) {
	if v.hiding != nil {
		if skip_animation do complete_hide_animation(v)
		return
	}
	if !v.visible do return
	delegate := v.delegate
	v.delegate = {}
	v.visible = false

	to_dispose := v.to_dispose_on_clean
	v.to_dispose_on_clean = {}
	if delegate.on_hide != nil do delegate.on_hide(delegate.data, hide_data)

	animation, animated := delegate.close_animation.?
	if !skip_animation && animated && animation.duration > 0 && has_required_ancestor_classes(v.view, animation.required_ancestor_classes) {
		dom.style_set_property(v.view, CONTEXT_VIEW_CLOSE_ANIMATION_DURATION_VARIABLE, fmt.tprintf("%vms", animation.duration))
		prepare_menu_close_animation(v)
		dom.set_attribute(v.view, "inert", "")
		dom.add_class(v.view, animation.class_name)
		v.hiding = Hiding {
			timer = base.set_timeout(animation.duration, v, proc(data: rawptr) {complete_hide_animation((^Context_View)(data))}),
			to_dispose = to_dispose,
			class_name = animation.class_name,
		}
		return
	}

	dom_hide(v.view)
	base.dispose(&to_dispose)
}

@(private = "file")
complete_hide_animation :: proc(v: ^Context_View) {
	hiding, ok := v.hiding.?
	if !ok do return
	v.hiding = nil
	base.clear_timeout(hiding.timer)
	dom.remove_class(v.view, hiding.class_name)
	dom.style_remove_property(v.view, CONTEXT_VIEW_CLOSE_ANIMATION_DURATION_VARIABLE)
	dom.style_remove_property(v.view, CONTEXT_VIEW_MENU_MOTION_CLOSE_START_OPACITY_VARIABLE)
	dom.style_remove_property(v.view, CONTEXT_VIEW_MENU_MOTION_CLOSE_START_TRANSFORM_VARIABLE)
	dom_hide(v.view)
	dom.remove_attribute(v.view, "inert")
	base.dispose(&hiding.to_dispose)
}

@(private = "file")
prepare_menu_close_animation :: proc(v: ^Context_View) {
	if !dom.has_class(v.view, CONTEXT_VIEW_MENU_MOTION_CLASS) do return
	for child := dom.first_element(v.view); child != nil; child = dom.next_element(child) {
		if !dom.has_class(child, "monaco-scrollable-element") do continue
		dom.style_set_property(v.view, CONTEXT_VIEW_MENU_MOTION_CLOSE_START_OPACITY_VARIABLE, dom.computed_value(child, "opacity"))
		dom.style_set_property(v.view, CONTEXT_VIEW_MENU_MOTION_CLOSE_START_TRANSFORM_VARIABLE, dom.computed_value(child, "transform"))
		return
	}
}

@(private = "file")
handle_dom_event :: proc(v: ^Context_View, e: ^dom.Event, on_capture: bool) {
	if !v.visible do return
	if v.delegate.on_dom_event != nil {
		v.delegate.on_dom_event(v.delegate.data, e, dom.active_element(v.doc))
	} else if on_capture && !dom.contains(v.container, e.target) {
		context_view_hide(v)
	}
}
