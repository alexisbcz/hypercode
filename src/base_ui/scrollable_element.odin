// Ported from vscode/src/vs/base/browser/ui/scrollbar/{scrollableElement,scrollableElementOptions}.ts and media/scrollbars.css (MIT)
package base_ui

import "core:math"
import "core:strings"
import "hc:base"
import "hc:dom"

SCROLLBARS_CSS :: `
/* Arrows */
.monaco-scrollable-element > .scrollbar > .scra {
	cursor: pointer;
	font-size: 11px !important;
}

.monaco-scrollable-element > .visible {
	opacity: 1;

	/* Background rule added for IE9 - to allow clicks on dom node */
	background:rgba(0,0,0,0);

	transition: opacity 100ms linear;
	/* In front of peek view */
	z-index: 11;
}
.monaco-scrollable-element > .invisible {
	opacity: 0;
	pointer-events: none;
}
.monaco-scrollable-element > .invisible.fade {
	transition: opacity 800ms linear;
}

.disable-animations .monaco-scrollable-element > .visible,
.disable-animations .monaco-scrollable-element > .invisible.fade {
	transition: none;
}

/* Scrollable Content Inset Shadow */
.monaco-scrollable-element > .shadow {
	position: absolute;
	display: none;
}
.monaco-scrollable-element > .shadow.top {
	display: block;
	top: 0;
	left: 3px;
	height: 3px;
	width: 100%;
	box-shadow: var(--vscode-scrollbar-shadow) 0 6px 6px -6px inset;
}
.monaco-scrollable-element > .shadow.left {
	display: block;
	top: 3px;
	left: 0;
	height: 100%;
	width: 3px;
	box-shadow: var(--vscode-scrollbar-shadow) 6px 0 6px -6px inset;
}
.monaco-scrollable-element > .shadow.top-left-corner {
	display: block;
	top: 0;
	left: 0;
	height: 3px;
	width: 3px;
}
.monaco-scrollable-element > .shadow.top.left {
	box-shadow: var(--vscode-scrollbar-shadow) 6px 0 6px -6px inset;
}

.monaco-scrollable-element > .scrollbar {
	background: var(--vscode-scrollbar-background);
}

.monaco-scrollable-element > .scrollbar > .slider {
	background: var(--vscode-scrollbarSlider-background);
}

.monaco-scrollable-element > .scrollbar > .slider:hover {
	background: var(--vscode-scrollbarSlider-hoverBackground);
}

.monaco-scrollable-element > .scrollbar > .slider.active {
	background: var(--vscode-scrollbarSlider-activeBackground);
}
`

@(init, private = "file")
register :: proc "contextless" () {register_widget_css("scrollbars", SCROLLBARS_CSS)}

// Unset values take the default in the comment.
Scrollable_Element_Creation_Options :: struct {
	lazy_render:                               bool, // no DOM changes until scrollable_element_render_now
	class_name:                                string,
	use_shadows:                               Maybe(bool), // true
	handle_mouse_wheel:                        Maybe(bool), // true
	mouse_wheel_smooth_scroll:                 Maybe(bool), // true
	inertial_scroll:                           bool,
	flip_axes:                                 bool, // vertical scrolling acts as horizontal and vice versa
	scroll_y_to_x:                             bool, // scroll horizontally when scrolling vertically
	consume_mouse_wheel_if_scrollbar_is_needed: bool,
	always_consume_mouse_wheel:                bool, // even when scrolling is no longer possible
	mouse_wheel_scroll_sensitivity:            Maybe(f64), // 1
	fast_scroll_sensitivity:                   Maybe(f64), // 5: factor while Alt is down
	scroll_predominant_axis:                   Maybe(bool), // true
	arrow_size:                                Maybe(f64), // 11
	listen_on_dom_node:                        ^dom.Element, // for the mouse; default: the scrollable element
	horizontal:                                base.Scrollbar_Visibility, // zero = Auto
	horizontal_scrollbar_size:                 Maybe(f64), // the global default size, 10
	horizontal_slider_size:                    Maybe(f64), // horizontal_scrollbar_size
	horizontal_has_arrows:                     bool,
	vertical:                                  base.Scrollbar_Visibility, // zero = Auto
	vertical_scrollbar_size:                   Maybe(f64), // the global default size, 10
	vertical_slider_size:                      Maybe(f64), // vertical_scrollbar_size
	vertical_has_arrows:                       bool,
	scroll_by_page:                            bool, // clicks in the gutter move by a page
}

// Unset fields do not change.
Scrollable_Element_Change_Options :: struct {
	handle_mouse_wheel:             Maybe(bool),
	mouse_wheel_scroll_sensitivity: Maybe(f64),
	fast_scroll_sensitivity:        Maybe(f64),
	scroll_predominant_axis:        Maybe(bool),
	horizontal:                     Maybe(base.Scrollbar_Visibility),
	horizontal_scrollbar_size:      Maybe(f64),
	vertical:                       Maybe(base.Scrollbar_Visibility),
	vertical_scrollbar_size:        Maybe(f64),
	scroll_by_page:                 Maybe(bool),
}

Scrollable_Element_Resolved_Options :: struct {
	lazy_render:                               bool,
	use_shadows:                               bool,
	handle_mouse_wheel:                        bool,
	flip_axes:                                 bool,
	scroll_y_to_x:                             bool,
	consume_mouse_wheel_if_scrollbar_is_needed: bool,
	always_consume_mouse_wheel:                bool,
	mouse_wheel_scroll_sensitivity:            f64,
	fast_scroll_sensitivity:                   f64,
	scroll_predominant_axis:                   bool,
	mouse_wheel_smooth_scroll:                 bool,
	inertial_scroll:                           bool,
	arrow_size:                                f64,
	horizontal:                                base.Scrollbar_Visibility,
	horizontal_scrollbar_size:                 f64,
	horizontal_slider_size:                    f64,
	horizontal_has_arrows:                     bool,
	vertical:                                  base.Scrollbar_Visibility,
	vertical_scrollbar_size:                   f64,
	vertical_slider_size:                      f64,
	vertical_has_arrows:                       bool,
	scroll_by_page:                            bool,
}

@(private = "file")
HIDE_TIMEOUT :: 500
@(private = "file")
SCROLL_WHEEL_SENSITIVITY :: 50
@(private = "file")
SCROLL_WHEEL_SMOOTH_SCROLL_ENABLED :: true

// The default size (px) used when a scrollbar element does not pass an explicit size.
DEFAULT_SCROLLBAR_SIZE :: 10

@(private = "file")
global_default_scrollbar_size: f64 = DEFAULT_SCROLLBAR_SIZE
@(private = "file")
on_did_change_default_scrollbar_size: base.Emitter(f64)
@(private = "file")
reveal_on_scroll_disabled_count: int

// Changes all scrollable elements that were created without an explicit scrollbar size.
set_global_default_scrollbar_size :: proc(size: f64) {
	if size == global_default_scrollbar_size do return
	global_default_scrollbar_size = size
	base.fire(&on_did_change_default_scrollbar_size, size)
}

// Until the result is disposed, scrollbars are not revealed by scroll events, so that screenshots do not depend on their timing.
disable_scrollbar_reveal_on_scroll :: proc() -> base.Disposable {
	reveal_on_scroll_disabled_count += 1
	return base.to_disposable(nil, proc(data: rawptr) {reveal_on_scroll_disabled_count -= 1})
}

// ---- mouse wheel classifier ----

@(private = "file")
CLASSIFIER_CAPACITY :: 5

@(private = "file")
Mouse_Wheel_Classifier_Item :: struct {
	timestamp, delta_x, delta_y, score: f64,
}

// Guesses from the last wheel events whether the device is a mouse wheel or a touchpad.
Mouse_Wheel_Classifier :: struct {
	memory: [CLASSIFIER_CAPACITY]Mouse_Wheel_Classifier_Item,
	rear:   int,
	count:  int,
}

mouse_wheel_classifier: Mouse_Wheel_Classifier // MouseWheelClassifier.INSTANCE

mouse_wheel_classifier_is_physical_mouse_wheel :: proc(c: ^Mouse_Wheel_Classifier) -> bool {
	if c.count == 0 do return false
	// 0.5 * last + 0.25 * 2nd last + 0.125 * 3rd last + ...
	remaining, influence, score := 1.0, 0.5, 0.0
	for i in 0 ..< c.count {
		share := remaining if i == c.count - 1 else influence
		remaining -= share
		influence /= 2
		score += c.memory[(c.rear - i + CLASSIFIER_CAPACITY) % CLASSIFIER_CAPACITY].score * share
	}
	return score <= 0.5
}

@(private = "file")
classifier_push :: proc(c: ^Mouse_Wheel_Classifier, item: Mouse_Wheel_Classifier_Item) {
	if c.count > 0 do c.rear = (c.rear + 1) % CLASSIFIER_CAPACITY
	c.count = min(c.count + 1, CLASSIFIER_CAPACITY)
	c.memory[c.rear] = item
}

// The system tells touchpads and wheels apart, so real events do not need the guess.
mouse_wheel_classifier_accept_standard_wheel_event :: proc(c: ^Mouse_Wheel_Classifier, e: ^Standard_Wheel_Event) {
	if e.browser_event != nil {
		classifier_push(c, {date_now(), e.delta_x, e.delta_y, 1 if e.browser_event.precise else 0})
	} else {
		mouse_wheel_classifier_accept(c, date_now(), e.delta_x, e.delta_y)
	}
}

mouse_wheel_classifier_accept :: proc(c: ^Mouse_Wheel_Classifier, timestamp, delta_x, delta_y: f64) {
	item := Mouse_Wheel_Classifier_Item{timestamp, delta_x, delta_y, 0}
	previous: Maybe(Mouse_Wheel_Classifier_Item)
	if c.count > 0 do previous = c.memory[c.rear]
	item.score = classifier_score(item, previous)
	classifier_push(c, item)
}

// Towards 0 for a physical mouse wheel, towards 1 for a touchpad or magic mouse.
@(private = "file")
classifier_score :: proc(item: Mouse_Wheel_Classifier_Item, previous: Maybe(Mouse_Wheel_Classifier_Item)) -> f64 {
	is_almost_int :: proc(value: f64) -> bool {return abs(math.floor(value + 0.5) - value) < 0.01 + math.F64_EPSILON * 100}
	// both axes exercised => definitely not a physical mouse wheel
	if item.delta_x != 0 && item.delta_y != 0 do return 1
	score := 0.5
	// non-integer deltas => indicator that this is not a physical mouse wheel
	if !is_almost_int(item.delta_x) || !is_almost_int(item.delta_y) do score += 0.25
	// Non-accelerating scroll => indicator that this is a physical mouse wheel.
	// These can be identified by seeing whether they are the module of one another.
	if p, ok := previous.?; ok {
		x, y, px, py := abs(item.delta_x), abs(item.delta_y), abs(p.delta_x), abs(p.delta_y)
		min_x, min_y := max(min(x, px), 1), max(min(y, py), 1)
		if math.mod(max(x, px), min_x) == 0 && math.mod(max(y, py), min_y) == 0 do score -= 0.5
	}
	return clamp(score, 0, 1)
}

// ---- scrollable element ----

// AbstractScrollableElement, ScrollableElement, SmoothScrollableElement and DomScrollableElement: they differ in their create procedure.
// On the heap; destroy it with scrollable_element_destroy. Scroll listeners must not destroy it.
Scrollable_Element :: struct {
	widget:                 Widget,
	options:                Scrollable_Element_Resolved_Options, // read-only
	scrollable:             ^base.Scrollable,
	owns_scrollable:        bool,
	element:                ^dom.Element, // DomScrollableElement only: the native scroller
	vertical_scrollbar:     Scrollbar,
	horizontal_scrollbar:   Scrollbar,
	dom_node:               ^dom.Element, // retained
	left_shadow, top_shadow, top_left_shadow: ^dom.Element, // nil without shadows
	listen_on_dom_node:     ^dom.Element,
	mouse_wheel_listener:   base.Disposable,
	is_dragging:            bool,
	mouse_is_over:          bool,
	mouse_is_over_edge:     bool,
	hide_timeout:           base.Timeout_Timer,
	should_render:          bool,
	reveal_on_scroll:       bool,
	h_size_explicit, v_size_explicit: bool,
	inertial_timeout:       base.Timeout_Timer,
	inertial_speed:         [2]f64,
	on_scroll:              base.Emitter(base.Scroll_Event), // after rendering
	on_will_scroll:         base.Emitter(base.Scroll_Event),
}

Smooth_Scrollable_Element :: Scrollable_Element
Dom_Scrollable_Element :: Scrollable_Element

@(private = "file")
resolve_options :: proc(o: Scrollable_Element_Creation_Options) -> Scrollable_Element_Resolved_Options {
	visibility :: proc(v: base.Scrollbar_Visibility) -> base.Scrollbar_Visibility {
		return .Auto if v == base.Scrollbar_Visibility(0) else v
	}
	r := Scrollable_Element_Resolved_Options {
		lazy_render                                = o.lazy_render,
		use_shadows                                = o.use_shadows.? or_else true,
		handle_mouse_wheel                         = o.handle_mouse_wheel.? or_else true,
		flip_axes                                  = o.flip_axes,
		consume_mouse_wheel_if_scrollbar_is_needed = o.consume_mouse_wheel_if_scrollbar_is_needed,
		always_consume_mouse_wheel                 = o.always_consume_mouse_wheel,
		scroll_y_to_x                              = o.scroll_y_to_x,
		mouse_wheel_scroll_sensitivity             = o.mouse_wheel_scroll_sensitivity.? or_else 1,
		fast_scroll_sensitivity                    = o.fast_scroll_sensitivity.? or_else 5,
		scroll_predominant_axis                    = o.scroll_predominant_axis.? or_else true,
		mouse_wheel_smooth_scroll                  = o.mouse_wheel_smooth_scroll.? or_else true,
		inertial_scroll                            = o.inertial_scroll,
		arrow_size                                 = o.arrow_size.? or_else 11,
		horizontal                                 = visibility(o.horizontal),
		horizontal_scrollbar_size                  = o.horizontal_scrollbar_size.? or_else global_default_scrollbar_size,
		horizontal_has_arrows                      = o.horizontal_has_arrows,
		vertical                                   = visibility(o.vertical),
		vertical_scrollbar_size                    = o.vertical_scrollbar_size.? or_else global_default_scrollbar_size,
		vertical_has_arrows                        = o.vertical_has_arrows,
		scroll_by_page                             = o.scroll_by_page,
	}
	r.horizontal_slider_size = o.horizontal_slider_size.? or_else r.horizontal_scrollbar_size
	r.vertical_slider_size = o.vertical_slider_size.? or_else r.vertical_scrollbar_size
	return r
}

@(private = "file")
create :: proc(element: ^dom.Element, o: Scrollable_Element_Creation_Options, scrollable: ^base.Scrollable, owns_scrollable: bool) -> ^Scrollable_Element {
	context.allocator = ui_heap()
	doc := element.doc
	s := new(Scrollable_Element)
	dom.style_set(element, .Overflow, "hidden")
	s.options = resolve_options(o)
	s.scrollable, s.owns_scrollable = scrollable, owns_scrollable
	s.should_render, s.reveal_on_scroll = true, true

	widget_register(&s.widget, base.subscribe(&scrollable.on_scroll, s, proc(data: rawptr, e: base.Scroll_Event) {
		self := cast(^Scrollable_Element)data
		base.fire(&self.on_will_scroll, e)
		on_did_scroll(self, e)
		base.fire(&self.on_scroll, e)
	}))

	scrollbar_init(&s.vertical_scrollbar, doc, true, scrollable, &s.options, s)
	scrollbar_init(&s.horizontal_scrollbar, doc, false, scrollable, &s.options, s)

	s.dom_node = dom.node_retain(dom.create_element(doc, "div"))
	scrollable_element_update_class_name(s, o.class_name)
	dom.set_attribute(s.dom_node, "role", "presentation")
	dom.style_set(s.dom_node, .Position, "relative")
	dom.style_set(s.dom_node, .Overflow, "hidden")
	dom.append_children(s.dom_node, element, s.horizontal_scrollbar.dom_node, s.vertical_scrollbar.dom_node)
	if s.options.use_shadows {
		s.left_shadow = append_emmet(s.dom_node, ".shadow")
		s.top_shadow = append_emmet(s.dom_node, ".shadow")
		s.top_left_shadow = append_emmet(s.dom_node, ".shadow")
	}

	s.listen_on_dom_node = o.listen_on_dom_node if o.listen_on_dom_node != nil else s.dom_node
	set_listening_to_mouse_wheel(s, s.options.handle_mouse_wheel)
	widget_register(&s.widget, dom.add_listener(s.listen_on_dom_node, .Mouse_Over, s, proc(data: rawptr, _: ^dom.Event) {
		self := cast(^Scrollable_Element)data
		self.mouse_is_over = true
		reveal(self)
	}))
	widget_register(&s.widget, dom.add_listener(s.listen_on_dom_node, .Mouse_Leave, s, proc(data: rawptr, _: ^dom.Event) {
		self := cast(^Scrollable_Element)data
		self.mouse_is_over = false
		hide(self)
	}))

	// Only axes whose size was not explicitly provided follow the global default.
	s.h_size_explicit, s.v_size_explicit = o.horizontal_scrollbar_size != nil, o.vertical_scrollbar_size != nil
	if !s.h_size_explicit || !s.v_size_explicit {
		widget_register(&s.widget, base.subscribe(&on_did_change_default_scrollbar_size, s, proc(data: rawptr, size: f64) {
			self := cast(^Scrollable_Element)data
			change: Scrollable_Element_Change_Options
			if !self.h_size_explicit do change.horizontal_scrollbar_size = size
			if !self.v_size_explicit do change.vertical_scrollbar_size = size
			scrollable_element_update_options(self, change)
		}))
	}
	return s
}

@(private = "file")
own_scrollable :: proc(doc: ^dom.Document, force_integer_values: bool) -> ^base.Scrollable {
	scrollable := new(base.Scrollable, ui_heap())
	base.scrollable_init(scrollable, {force_integer_values = force_integer_values, data = doc, schedule_at_next_animation_frame = scrollable_frame_scheduler})
	return scrollable
}

// `element` moves into the new node (scrollable_element_get_dom_node), which the caller puts into the document.
scrollable_element_create :: proc(element: ^dom.Element, options: Scrollable_Element_Creation_Options) -> ^Scrollable_Element {
	o := options
	o.mouse_wheel_smooth_scroll = false
	return create(element, o, own_scrollable(element.doc, true), true)
}

// `scrollable` is borrowed and must outlive the result.
smooth_scrollable_element_create :: proc(element: ^dom.Element, options: Scrollable_Element_Creation_Options, scrollable: ^base.Scrollable) -> ^Scrollable_Element {
	return create(element, options, scrollable, false)
}

// Scrolls the native scroll position of `element`. Call dom_scrollable_element_scan_dom_node when its size or content changes.
dom_scrollable_element_create :: proc(element: ^dom.Element, options: Scrollable_Element_Creation_Options) -> ^Scrollable_Element {
	o := options
	o.mouse_wheel_smooth_scroll = false
	s := create(element, o, own_scrollable(element.doc, false), true)
	s.element = element
	widget_register(&s.widget, base.subscribe(&s.on_scroll, s, proc(data: rawptr, e: base.Scroll_Event) {
		self := cast(^Scrollable_Element)data
		if e.scroll_top_changed do dom.set_scroll_top(self.element, e.scroll_top)
		if e.scroll_left_changed do dom.set_scroll_left(self.element, e.scroll_left)
	}))
	dom_scrollable_element_scan_dom_node(s)
	return s
}

dom_scrollable_element_scan_dom_node :: proc(s: ^Scrollable_Element) {
	e := s.element
	scrollable_element_set_scroll_dimensions(s, {dom.client_width(e), dom.scroll_width(e), dom.client_height(e), dom.scroll_height(e)})
	scrollable_element_set_scroll_position(s, {dom.scroll_left(e), dom.scroll_top(e)})
}

// Detaches the node. It is freed with its content, unless they are retained.
scrollable_element_destroy :: proc(s: ^Scrollable_Element) {
	base.dispose(&s.mouse_wheel_listener)
	base.timeout_timer_destroy(&s.inertial_timeout)
	base.timeout_timer_destroy(&s.hide_timeout)
	widget_destroy(&s.widget)
	scrollbar_destroy(&s.vertical_scrollbar)
	scrollbar_destroy(&s.horizontal_scrollbar)
	base.emitter_destroy(&s.on_scroll)
	base.emitter_destroy(&s.on_will_scroll)
	if s.owns_scrollable {
		base.scrollable_destroy(s.scrollable)
		free(s.scrollable, ui_heap())
	}
	ui_release_node(cast(^^dom.Node)&s.dom_node)
	free(s, ui_heap())
}

smooth_scrollable_element_destroy :: scrollable_element_destroy
dom_scrollable_element_destroy :: scrollable_element_destroy
smooth_scrollable_element_get_dom_node :: scrollable_element_get_dom_node
dom_scrollable_element_get_dom_node :: scrollable_element_get_dom_node

// The generated node around the element. Borrowed until the scrollable element is destroyed.
scrollable_element_get_dom_node :: proc(s: ^Scrollable_Element) -> ^dom.Element {return s.dom_node}

Overview_Ruler_Layout_Info :: struct {
	parent, insert_before: ^dom.Element,
}
scrollable_element_get_overview_ruler_layout_info :: proc(s: ^Scrollable_Element) -> Overview_Ruler_Layout_Info {
	return {s.dom_node, s.vertical_scrollbar.dom_node}
}

// Clicking somewhere else and having the scrollbar react.
scrollable_element_delegate_vertical_scrollbar_pointer_down :: proc(s: ^Scrollable_Element, e: ^dom.Event) {
	scrollbar_delegate_pointer_down(&s.vertical_scrollbar, e)
}

scrollable_element_get_scroll_dimensions :: proc(s: ^Scrollable_Element) -> base.Scroll_Dimensions {
	return base.scrollable_get_scroll_dimensions(s.scrollable)
}
scrollable_element_set_scroll_dimensions :: proc(s: ^Scrollable_Element, dimensions: base.New_Scroll_Dimensions) {
	base.scrollable_set_scroll_dimensions(s.scrollable, dimensions, false)
}

scrollable_element_get_scroll_position :: proc(s: ^Scrollable_Element) -> base.Scroll_Position {
	return base.scrollable_get_current_scroll_position(s.scrollable)
}
// `reuse_animation` scrolls smoothly and continues a running animation; for smooth scrollable elements.
scrollable_element_set_scroll_position :: proc(s: ^Scrollable_Element, update: base.New_Scroll_Position, reuse_animation := false) {
	if reuse_animation do base.scrollable_set_scroll_position_smooth(s.scrollable, update, true)
	else do base.scrollable_set_scroll_position_now(s.scrollable, update)
}

scrollable_element_update_class_name :: proc(s: ^Scrollable_Element, new_class_name: string) {
	// Defaults are different on Macs
	mac := " mac" if base.IS_MACINTOSH else ""
	dom.set_class_name(s.dom_node, strings.concatenate({"monaco-scrollable-element ", new_class_name, mac}, context.temp_allocator))
}

scrollable_element_update_options :: proc(s: ^Scrollable_Element, n: Scrollable_Element_Change_Options) {
	o := &s.options
	if v, ok := n.handle_mouse_wheel.?; ok {
		o.handle_mouse_wheel = v
		set_listening_to_mouse_wheel(s, v)
	}
	o.mouse_wheel_scroll_sensitivity = n.mouse_wheel_scroll_sensitivity.? or_else o.mouse_wheel_scroll_sensitivity
	o.fast_scroll_sensitivity = n.fast_scroll_sensitivity.? or_else o.fast_scroll_sensitivity
	o.scroll_predominant_axis = n.scroll_predominant_axis.? or_else o.scroll_predominant_axis
	o.horizontal = n.horizontal.? or_else o.horizontal
	o.vertical = n.vertical.? or_else o.vertical
	o.horizontal_scrollbar_size = n.horizontal_scrollbar_size.? or_else o.horizontal_scrollbar_size
	o.vertical_scrollbar_size = n.vertical_scrollbar_size.? or_else o.vertical_scrollbar_size
	o.scroll_by_page = n.scroll_by_page.? or_else o.scroll_by_page
	scrollbar_update_options(&s.horizontal_scrollbar, o)
	scrollbar_update_options(&s.vertical_scrollbar, o)
	if !o.lazy_render do render(s)
}

scrollable_element_set_reveal_on_scroll :: proc(s: ^Scrollable_Element, value: bool) {s.reveal_on_scroll = value}

scrollable_element_delegate_scroll_from_mouse_wheel_event :: proc(s: ^Scrollable_Element, e: ^dom.Event) {
	event := standard_wheel_event(e)
	scrollable_element_on_mouse_wheel(s, &event)
}

@(private = "file")
periodic_sync :: proc(data: rawptr) {
	s := cast(^Scrollable_Element)data
	if s.inertial_speed == {} do return
	position := base.scrollable_get_current_scroll_position(s.scrollable)
	speed := s.inertial_speed
	base.scrollable_set_scroll_position_now(s.scrollable, {position.scroll_left - speed.x * 100, position.scroll_top - speed.y * 100})
	s.inertial_speed *= 0.9
	for &v in s.inertial_speed do if abs(v) < 0.01 do v = 0
	if s.inertial_speed != {} do base.timeout_timer_cancel_and_set(&s.inertial_timeout, s, periodic_sync, 1000.0 / 60)
}

// ---- mouse wheel scrolling ----

@(private = "file")
set_listening_to_mouse_wheel :: proc(s: ^Scrollable_Element, should_listen: bool) {
	if (s.mouse_wheel_listener.dispose != nil) == should_listen do return
	base.dispose(&s.mouse_wheel_listener)
	if should_listen do s.mouse_wheel_listener = dom.add_listener(s.listen_on_dom_node, .Wheel, s, proc(data: rawptr, e: ^dom.Event) {
		scrollable_element_delegate_scroll_from_mouse_wheel_event(cast(^Scrollable_Element)data, e)
	})
}

@(private)
scrollable_element_on_mouse_wheel :: proc(s: ^Scrollable_Element, e: ^Standard_Wheel_Event) {
	if e.browser_event != nil && e.browser_event.default_prevented do return
	o := &s.options
	if SCROLL_WHEEL_SMOOTH_SCROLL_ENABLED do mouse_wheel_classifier_accept_standard_wheel_event(&mouse_wheel_classifier, e)
	did_scroll := false

	if e.delta_y != 0 || e.delta_x != 0 {
		delta_y, delta_x := e.delta_y * o.mouse_wheel_scroll_sensitivity, e.delta_x * o.mouse_wheel_scroll_sensitivity
		if o.scroll_predominant_axis {
			switch {
			case o.scroll_y_to_x && delta_x + delta_y == 0:
				// When configured to map Y to X and X and Y are competing with identical values into opposite
				// directions, we cannot make a decision
				delta_x, delta_y = 0, 0
			case abs(delta_y) >= abs(delta_x): delta_x = 0
			case: delta_y = 0
			}
		}
		if o.flip_axes do delta_y, delta_x = delta_x, delta_y

		// Convert vertical scrolling to horizontal if shift is held, this is handled at a higher level on Mac
		shift_convert := !base.IS_MACINTOSH && e.browser_event != nil && e.browser_event.shift_key
		if (o.scroll_y_to_x || shift_convert) && delta_x == 0 do delta_x, delta_y = delta_y, 0

		if e.browser_event != nil && e.browser_event.alt_key {
			delta_x *= o.fast_scroll_sensitivity
			delta_y *= o.fast_scroll_sensitivity
		}

		future := base.scrollable_get_future_scroll_position(s.scrollable)
		// Here we convert values such as -0.3 to -1 or 0.3 to 1, otherwise low speed scrolling will never scroll
		away_from_zero :: proc(delta: f64) -> f64 {return math.floor(delta) if delta < 0 else math.ceil(delta)}
		wanted: base.New_Scroll_Position
		if delta_y != 0 do wanted.scroll_top = future.scroll_top - away_from_zero(SCROLL_WHEEL_SENSITIVITY * delta_y)
		if delta_x != 0 do wanted.scroll_left = future.scroll_left - away_from_zero(SCROLL_WHEEL_SENSITIVITY * delta_x)

		// Check that we are scrolling towards a location which is valid
		desired := base.scrollable_validate_scroll_position(s.scrollable, wanted)
		is_physical := mouse_wheel_classifier_is_physical_mouse_wheel(&mouse_wheel_classifier)

		if o.inertial_scroll && (delta_x != 0 || delta_y != 0) && !is_physical {
			start_periodic := s.inertial_speed == {} // only if it's not running
			speed :: proc(delta: f64) -> f64 {return (-1.0 if delta < 0 else 1.0) * math.pow(abs(delta), 1.02)}
			s.inertial_speed = {speed(delta_x), speed(delta_y)}
			if start_periodic do periodic_sync(s)
		}

		if future != desired {
			target := base.New_Scroll_Position{desired.scroll_left, desired.scroll_top}
			if SCROLL_WHEEL_SMOOTH_SCROLL_ENABLED && o.mouse_wheel_smooth_scroll && is_physical {
				base.scrollable_set_scroll_position_smooth(s.scrollable, target)
			} else {
				base.scrollable_set_scroll_position_now(s.scrollable, target)
			}
			did_scroll = true
		}
	}

	needed := scrollbar_is_needed(&s.vertical_scrollbar) || scrollbar_is_needed(&s.horizontal_scrollbar)
	if did_scroll || o.always_consume_mouse_wheel || o.consume_mouse_wheel_if_scrollbar_is_needed && needed {
		standard_wheel_event_prevent_default(e)
		standard_wheel_event_stop_propagation(e)
	}
}

@(private = "file")
on_did_scroll :: proc(s: ^Scrollable_Element, e: base.Scroll_Event) {
	if scrollbar_on_did_scroll(&s.horizontal_scrollbar, e) do s.should_render = true
	if scrollbar_on_did_scroll(&s.vertical_scrollbar, e) do s.should_render = true
	if s.options.use_shadows do s.should_render = true
	if s.reveal_on_scroll && reveal_on_scroll_disabled_count == 0 do reveal(s)
	if !s.options.lazy_render do render(s)
}

// Changes the DOM now. Only with the option `lazy_render`.
scrollable_element_render_now :: proc(s: ^Scrollable_Element) {
	assert(s.options.lazy_render, "Please use `lazy_render` together with `render_now`!")
	render(s)
}

@(private = "file")
render :: proc(s: ^Scrollable_Element) {
	if !s.should_render do return
	s.should_render = false
	scrollbar_render(&s.horizontal_scrollbar)
	scrollbar_render(&s.vertical_scrollbar)
	if !s.options.use_shadows do return
	position := base.scrollable_get_current_scroll_position(s.scrollable)
	top, left := position.scroll_top > 0, position.scroll_left > 0
	dom.set_class_name(s.left_shadow, "shadow left" if left else "shadow")
	dom.set_class_name(s.top_shadow, "shadow top" if top else "shadow")
	corner := "shadow"
	switch {
	case top && left: corner = "shadow top-left-corner top left"
	case top: corner = "shadow top-left-corner top"
	case left: corner = "shadow top-left-corner left"
	}
	dom.set_class_name(s.top_left_shadow, corner)
}

// ---- fade in / fade out ----

@(private)
scrollable_element_on_drag_start :: proc(s: ^Scrollable_Element) {
	s.is_dragging = true
	reveal(s)
}
@(private)
scrollable_element_on_drag_end :: proc(s: ^Scrollable_Element) {
	s.is_dragging = false
	hide(s)
}
@(private)
scrollable_element_on_edge_hover :: proc(s: ^Scrollable_Element, hovered: bool) {
	s.mouse_is_over_edge = hovered
	if hovered do reveal(s)
	else do hide(s)
}

@(private = "file")
keep_visible :: proc(s: ^Scrollable_Element) -> bool {return s.mouse_is_over || s.mouse_is_over_edge || s.is_dragging}

@(private = "file")
reveal :: proc(s: ^Scrollable_Element) {
	scrollbar_begin_reveal(&s.vertical_scrollbar)
	scrollbar_begin_reveal(&s.horizontal_scrollbar)
	if keep_visible(s) do return
	base.timeout_timer_cancel_and_set(&s.hide_timeout, s, proc(data: rawptr) {hide(cast(^Scrollable_Element)data)}, HIDE_TIMEOUT)
}

@(private = "file")
hide :: proc(s: ^Scrollable_Element) {
	if keep_visible(s) do return
	scrollbar_begin_hide(&s.vertical_scrollbar)
	scrollbar_begin_hide(&s.horizontal_scrollbar)
}
