// Ported from vscode/src/vs/base/browser/ui/hover/{hover,hoverDelegate,hoverDelegate2,hoverDelegateFactory}.ts (MIT)
// Interfaces between the widgets and the hover service. The service itself lives in a higher layer and registers itself with
// set_base_layer_hover_delegate and set_hover_delegate_factory; until then no hover is shown.
//
// Everything inside an options struct (strings, slices, contents) is borrowed for the duration of the call: the
// implementation copies what it keeps.
package base_ui

import "hc:base"
import "hc:dom"

Hover_Style :: enum u8 {
	Default,
	Pointer, // below the element, with a pointer above it pointing at the target
	Mouse, // at the bottom right of the cursor's location
}

// Text, Markdown or a ready element. An element passes to the hover.
Hover_Content :: union {
	string,
	base.Markdown_String,
	^dom.Element,
}

// What the hover is positioned at. With several elements the hover tries not to overlap any of them (wrapped text).
Hover_Target :: struct {
	target_elements: []^dom.Element,
	x, y:            Maybe(f64), // absolute coordinates
	data:            rawptr,
	dispose:         proc(data: rawptr), // optional; called when the hover is gone
}

Hover_Lifecycle_Options :: struct {
	group_id:              string, // a hover of the group that is shown now is replaced without delay
	reduced_delay:         bool,
	setup_keyboard_events: bool, // Space and Enter on the focused target show and focus the hover
}

Hover_Position_Options :: struct {
	hover_position:   Maybe(Hover_Position), // default: above the target
	mouse:            Maybe(Standard_Mouse_Event), // the mouse as position; wins over hover_position
	anchor_alignment: Maybe(base.Anchor_Alignment),
	force_position:   bool, // shrink the hover instead of moving it
	clipping_element: ^dom.Element, // only the part of the target visible in this element counts
}

Hover_Persistence_Options :: struct {
	hide_on_hover:    Maybe(bool), // default: false for Markdown, true for text; ignored with actions
	hide_on_key_down: Maybe(bool),
	sticky:           bool,
}

Hover_Appearance_Options :: struct {
	show_pointer:           Maybe(bool),
	compact:                bool,
	show_hover_hint:        bool,
	skip_fade_in_animation: bool,
	max_height_ratio:       Maybe(f64), // (0, 1], default 0.5
}

Hover_Action_Options :: struct {
	label:      string,
	command_id: string, // to look up the keybinding shown after the label
	icon_class: string,
	data:       rawptr,
	run:        proc(data: rawptr, target: ^dom.Element),
}

Hover_Options :: struct {
	content:            Hover_Content,
	target:             Hover_Target, // not used by the setup_* procedures
	container:          ^dom.Element,
	id:                 string,
	actions:            []Hover_Action_Options,
	additional_classes: []string,
	data:               rawptr, // for the callbacks
	link_handler:       proc(data: rawptr, url: string), // default: the opener service
	trap_focus:         bool,
	style:              Hover_Style,
	position:           Hover_Position_Options,
	persistence:        Hover_Persistence_Options,
	appearance:         Hover_Appearance_Options,
	on_did_show:        proc(data: rawptr),
	on_did_hide:        proc(data: rawptr), // only after on_did_show
}

// Fixed options, or a callback that makes them when the hover is about to show.
Hover_Options_Or_Factory :: struct {
	options: Hover_Options,
	data:    rawptr,
	create:  proc(data: rawptr) -> Hover_Options, // optional; wins over `options`
}

// IHoverWidget: a hover on the screen. nil when nothing was shown.
Shown_Hover :: struct {
	data:        rawptr,
	is_disposed: proc(data: rawptr) -> bool,
	dispose:     proc(data: rawptr),
}

// #region Managed hover

Managed_Hover_Markdown :: struct {
	markdown:                        union {
		string,
		base.Markdown_String,
	},
	data:                            rawptr,
	resolve:                         proc(data: rawptr, token: base.Cancellation_Token) -> ^base.Promise(Maybe(base.Markdown_String)), // optional; wins
	markdown_not_supported_fallback: Maybe(string),
}

Managed_Hover_Element :: struct {
	data:                 rawptr,
	create:               proc(data: rawptr, token: base.Cancellation_Token) -> ^dom.Element,
	create_async:         proc(data: rawptr, token: base.Cancellation_Token) -> ^base.Promise(^dom.Element), // when `create` is nil
	content_owns_padding: bool, // the element makes the space to the edges of the hover
}

// Makes the content each time the hover is shown. It must not return another factory.
Managed_Hover_Factory :: struct {
	data:   rawptr,
	create: proc(data: rawptr) -> Managed_Hover_Content,
}

// nil: no hover.
Managed_Hover_Content :: union {
	string,
	Managed_Hover_Markdown,
	Managed_Hover_Element,
	^dom.Element,
	Managed_Hover_Factory,
}

is_managed_hover_tooltip_markdown_string :: proc(content: Managed_Hover_Content) -> bool {
	_, ok := content.(Managed_Hover_Markdown)
	return ok
}

is_managed_hover_tooltip_html_element :: proc(content: Managed_Hover_Content) -> bool {
	_, ok := content.(Managed_Hover_Element)
	return ok
}

Managed_Hover_Options :: struct {
	actions:            []Hover_Action_Options,
	additional_classes: []string,
	data:               rawptr,
	link_handler:       proc(data: rawptr, url: string),
	trap_focus:         bool,
	on_did_show:        proc(data: rawptr),
	show_hover_hint:    bool,
	anchor_alignment:   Maybe(base.Anchor_Alignment),
}

// The hover set up for one element. The zero value does nothing.
Managed_Hover :: struct {
	data:    rawptr,
	show:    proc(data: rawptr, focus: bool),
	hide:    proc(data: rawptr),
	update:  proc(data: rawptr, content: Managed_Hover_Content, options: Managed_Hover_Options),
	dispose: proc(data: rawptr),
}

managed_hover_show :: proc(h: Managed_Hover, focus := false) {if h.show != nil do h.show(h.data, focus)}
managed_hover_hide :: proc(h: Managed_Hover) {if h.hide != nil do h.hide(h.data)}
managed_hover_update :: proc(h: Managed_Hover, content: Managed_Hover_Content, options := Managed_Hover_Options{}) {
	if h.update != nil do h.update(h.data, content, options)
}
// Clears the handle, so it can be called twice.
managed_hover_dispose :: proc(h: ^Managed_Hover) {
	v := h^
	h^ = {}
	if v.dispose != nil do v.dispose(v.data)
}

// #endregion

Hover_Placement :: enum u8 {
	Element,
	Mouse,
}

Hover_Delegate_Options :: struct {
	using managed:          Managed_Hover_Options,
	content:                Hover_Content,
	target:                 Hover_Target,
	container:              ^dom.Element,
	hover_position:         Maybe(Hover_Position),
	show_pointer:           bool,
	skip_fade_in_animation: bool,
}

// IHoverDelegate and IScopedHoverDelegate: how one widget wants its hovers shown. Passed by pointer; borrowed.
Hover_Delegate :: struct {
	data:              rawptr,
	show_hover:        proc(data: rawptr, options: Hover_Delegate_Options, focus: bool) -> Maybe(Shown_Hover),
	on_did_hide_hover: proc(data: rawptr), // optional
	delay:             proc(data: rawptr, content: Managed_Hover_Content) -> f64, // ms
	placement:         Maybe(Hover_Placement),
	show_native_hover: bool,
	dispose:           proc(data: rawptr), // only of a scoped delegate; frees the delegate too
}

scoped_hover_delegate_destroy :: proc(d: ^Hover_Delegate) {
	if d != nil && d.dispose != nil do d.dispose(d.data)
}

// IHoverDelegate2: the part of the hover service that widgets use. Every procedure is optional.
Hover_Delegate2 :: struct {
	data:                         rawptr,
	show_instant_hover:           proc(data: rawptr, options: Hover_Options, focus: bool) -> Maybe(Shown_Hover),
	show_delayed_hover:           proc(data: rawptr, options: Hover_Options, group_id: string) -> Maybe(Shown_Hover),
	setup_delayed_hover:          proc(data: rawptr, target: ^dom.Element, options: Hover_Options_Or_Factory, lifecycle: Hover_Lifecycle_Options) -> base.Disposable,
	setup_delayed_hover_at_mouse: proc(data: rawptr, target: ^dom.Element, options: Hover_Options_Or_Factory, lifecycle: Hover_Lifecycle_Options) -> base.Disposable,
	hide_hover:                   proc(data: rawptr, force: bool),
	show_and_focus_last_hover:    proc(data: rawptr),
	setup_managed_hover:          proc(data: rawptr, delegate: ^Hover_Delegate, target: ^dom.Element, content: Managed_Hover_Content, options: Managed_Hover_Options) -> Managed_Hover,
	show_managed_hover:           proc(data: rawptr, target: ^dom.Element),
}

@(private = "file")
base_hover_delegate: Hover_Delegate2

// Sets the hover service for the widgets of this package.
set_base_layer_hover_delegate :: proc(delegate: Hover_Delegate2) {base_hover_delegate = delegate}
get_base_layer_hover_delegate :: proc() -> Hover_Delegate2 {return base_hover_delegate}

// Shortcuts that do nothing without a hover service.
@(private)
w_setup_managed_hover :: proc(delegate: ^Hover_Delegate, target: ^dom.Element, content: Managed_Hover_Content, options := Managed_Hover_Options{}) -> Managed_Hover {
	d := base_hover_delegate
	if d.setup_managed_hover == nil do return {}
	return d.setup_managed_hover(d.data, delegate, target, content, options)
}

@(private)
w_setup_delayed_hover :: proc(target: ^dom.Element, options: Hover_Options, lifecycle := Hover_Lifecycle_Options{}) -> base.Disposable {
	d := base_hover_delegate
	if d.setup_delayed_hover == nil do return {}
	return d.setup_delayed_hover(d.data, target, {options = options}, lifecycle)
}

Hover_Delegate_Factory :: struct {
	data:   rawptr,
	create: proc(data: rawptr, placement: Hover_Placement, enable_instant_hover: bool) -> ^Hover_Delegate,
}

@(private = "file")
hover_delegate_factory: Hover_Delegate_Factory
@(private = "file")
default_hover_delegates: [Hover_Placement]^Hover_Delegate
@(private = "file")
null_hover_delegate := Hover_Delegate {
	show_hover = proc(data: rawptr, options: Hover_Delegate_Options, focus: bool) -> Maybe(Shown_Hover) {return nil},
	delay = proc(data: rawptr, content: Managed_Hover_Content) -> f64 {return -1},
}

set_hover_delegate_factory :: proc(factory: Hover_Delegate_Factory) {hover_delegate_factory = factory}

@(private = "file")
make_hover_delegate :: proc(placement: Hover_Placement, instant: bool) -> ^Hover_Delegate {
	if hover_delegate_factory.create == nil do return &null_hover_delegate
	return hover_delegate_factory.create(hover_delegate_factory.data, placement, instant)
}

// Made once, lives until the end. Unlike upstream, asking before a factory was set does not fix the null delegate forever.
get_default_hover_delegate :: proc(placement: Hover_Placement) -> ^Hover_Delegate {
	if default_hover_delegates[placement] == nil {
		if hover_delegate_factory.create == nil do return &null_hover_delegate
		default_hover_delegates[placement] = make_hover_delegate(placement, false)
	}
	return default_hover_delegates[placement]
}

// Shows the next hovers of its owner without delay. Free it with scoped_hover_delegate_destroy.
create_instant_hover_delegate :: proc() -> ^Hover_Delegate {
	return make_hover_delegate(.Element, true)
}
