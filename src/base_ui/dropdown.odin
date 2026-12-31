// Ported from vscode/src/vs/base/browser/ui/dropdown/dropdown.ts (MIT)
package base_ui

import "core:slice"
import "core:strings"
import "hc:base"
import "hc:dom"

@(init, private = "file")
register_dropdown_css :: proc "contextless" () {register_widget_css("dropdown", DROPDOWN_CSS)}

// Strings are copied. The callbacks get `data` and are optional.
Base_Dropdown_Options :: struct {
	label:          string,
	data:           rawptr,
	label_renderer: proc(data: rawptr, container: ^dom.Element) -> base.Disposable, // default: shows `label`
	is_enabled:     proc(data: rawptr) -> bool,
}

// An element that opens something when it is pressed. Upstream's class is also an ActionRunner, hence `runner`.
Base_Dropdown :: struct {
	using runner:             base.Action_Runner,
	element:                  ^dom.Element, // retained
	label:                    ^dom.Element,
	visible:                  bool, // read only
	on_did_change_visibility: base.Emitter(bool),
	base_options:             Base_Dropdown_Options,
	hover:                    Managed_Hover,
	label_cleanup:            base.Disposable,
	show_override:            proc(d: ^Base_Dropdown), // what a dropdown menu does instead of base_dropdown_show_base
}

// Free with base_dropdown_destroy.
base_dropdown_create :: proc(container: ^dom.Element, options: Base_Dropdown_Options) -> ^Base_Dropdown {
	d := w_new(Base_Dropdown)
	base_dropdown_init(d, container, options)
	return d
}

base_dropdown_init :: proc(d: ^Base_Dropdown, container: ^dom.Element, options: Base_Dropdown_Options) {
	context.allocator = ui_heap()
	d.base_options = options
	d.base_options.label = w_clone(options.label)
	d.element = dom.node_retain(append_emmet(container, ".monaco-dropdown"))
	d.label = append_emmet(d.element, ".dropdown-label")

	// prevent default click behaviour to trigger
	stop :: proc(_: rawptr, e: ^dom.Event) {event_helper_stop(e, true)}
	dom.add_listener(d.element, .Click, nil, stop)
	dom.add_listener(d.element, .Mouse_Down, nil, stop)
	dom.add_custom_listener(d.element, GESTURE_TAP, nil, stop)

	press :: proc(data: rawptr, e: ^dom.Event) {
		self := (^Base_Dropdown)(data)
		if !is_dropdown_enabled(self) do return
		// prevent right click trigger to allow separate context menu (https://github.com/microsoft/vscode/issues/151064)
		if e.type == .Mouse_Down && e.button != 0 do return
		if self.visible do base_dropdown_hide(self)
		else do base_dropdown_show(self)
	}
	dom.add_listener(d.label, .Mouse_Down, d, press)
	dom.add_custom_listener(d.label, GESTURE_TAP, d, press)
	dom.add_listener(d.label, .Key_Down, d, proc(data: rawptr, e: ^dom.Event) {
		event := standard_keyboard_event(e)
		if !w_key(&event, .Enter) && !w_key(&event, .Space) do return
		event_helper_stop(e, true) // https://github.com/microsoft/vscode/issues/57997
		self := (^Base_Dropdown)(data)
		if !is_dropdown_enabled(self) do return
		if self.visible do base_dropdown_hide(self)
		else do base_dropdown_show(self)
	})

	if options.label_renderer != nil do d.label_cleanup = options.label_renderer(options.data, d.label)
	else do dom.set_text_utf8(d.label, options.label)
	gesture_add_target(d.label)
}

base_dropdown_destroy :: proc(d: ^Base_Dropdown) {
	base_dropdown_deinit(d)
	w_free_later(d)
}

base_dropdown_deinit :: proc(d: ^Base_Dropdown) {
	d.visible = false
	base.emitter_destroy(&d.on_did_change_visibility)
	managed_hover_dispose(&d.hover)
	base.dispose(&d.label_cleanup)
	base.action_runner_destroy(&d.runner)
	d.label = nil
	ui_release_node(&d.element)
	w_delete(d.base_options.label)
	d.base_options.label = ""
}

@(private = "file")
is_dropdown_enabled :: proc(d: ^Base_Dropdown) -> bool {
	return d.base_options.is_enabled == nil || d.base_options.is_enabled(d.base_options.data)
}

base_dropdown_set_tooltip :: proc(d: ^Base_Dropdown, tooltip: string) {
	if d.label == nil do return
	if d.hover.update != nil do managed_hover_update(d.hover, tooltip)
	else if tooltip != "" do d.hover = w_setup_managed_hover(get_default_hover_delegate(.Mouse), d.label, tooltip)
}

base_dropdown_show :: proc(d: ^Base_Dropdown) {
	if d.show_override != nil do d.show_override(d)
	else do base_dropdown_show_base(d)
}

base_dropdown_show_base :: proc(d: ^Base_Dropdown) {
	if d.visible || !is_dropdown_enabled(d) do return
	d.visible = true
	base.fire(&d.on_did_change_visibility, true)
}

base_dropdown_hide :: proc(d: ^Base_Dropdown) {
	if !d.visible do return
	d.visible = false
	base.fire(&d.on_did_change_visibility, false)
}

// ---------------------------------------------------------------------------------------------------------------------

Dropdown_Menu_Options :: struct {
	using base_options:    Base_Dropdown_Options,
	context_menu_provider: Context_Menu_Provider,
	actions:               Actions_Or_Provider, // the slice and the actions are borrowed
	menu_class_name:       string, // copied
	close_animation:       Maybe(Context_View_Close_Animation), // default: context_view_menu_close_animation
	get_anchor:            proc(data: rawptr) -> ^dom.Element, // default, also for nil: the dropdown
	get_anchor_alignment:  proc(data: rawptr) -> base.Anchor_Alignment, // default: the alignment in menu_options
	menu_as_child:         bool, // scope down for #99448
	menu_as_popover:       Host_As_Popover,
}

// Opens a context menu.
Dropdown_Menu :: struct {
	using dropdown: Base_Dropdown, // first field
	options:        Dropdown_Menu_Options,
	menu_options:   Maybe(Menu_Options), // borrowed; may be changed at any time
	sessions:       Menu_Sessions,
}

// Free with dropdown_menu_destroy.
dropdown_menu_create :: proc(container: ^dom.Element, options: Dropdown_Menu_Options) -> ^Dropdown_Menu {
	d := w_new(Dropdown_Menu)
	d.options = options
	d.options.menu_class_name = w_clone(options.menu_class_name)
	base_dropdown_init(d, container, options.base_options)
	d.options.label = d.base_options.label
	d.show_override = proc(d: ^Base_Dropdown) {dropdown_menu_show((^Dropdown_Menu)(d))}
	return d
}

dropdown_menu_destroy :: proc(d: ^Dropdown_Menu) {
	menu_sessions_orphan(&d.sessions)
	w_delete(d.options.menu_class_name)
	d.options.menu_class_name = ""
	base_dropdown_deinit(d)
	w_free_later(d)
}

dropdown_menu_show :: proc(d: ^Dropdown_Menu) {
	if !is_dropdown_enabled(d) do return
	base_dropdown_show_base(d)
	if d.element == nil do return // a listener destroyed the dropdown

	// Resolved after showing, so that visibility listeners can still provide the actions
	actions := resolve_actions(d.options.actions)
	provider := d.options.context_menu_provider
	if len(actions) == 0 || provider.show_context_menu == nil {
		// Context menu services neither show an empty menu nor call on_hide for it
		base_dropdown_hide(d)
		return
	}
	dom.add_class(d.element, "active")

	o := d.menu_options.? or_else {}
	delegate := Context_Menu_Delegate {
		data                  = menu_session_begin(&d.sessions, d, actions),
		get_anchor            = proc(data: rawptr) -> Context_Menu_Anchor {
			self := owner_of(data)
			if self == nil do return nil
			if self.options.get_anchor != nil {
				if anchor := self.options.get_anchor(self.options.data); anchor != nil do return anchor
			}
			return self.element
		},
		get_actions           = proc(data: rawptr) -> []^base.Action {return (^Menu_Session)(data).actions},
		get_actions_context   = proc(data: rawptr, _: Maybe(Context_Menu_Event)) -> rawptr {return owner_menu_options(data).ctx},
		get_action_view_item  = proc(data: rawptr, action: ^base.Action, options: ^Action_View_Item_Options) -> ^Base_Action_View_Item {
			p := owner_menu_options(data).action_view_item_provider
			return p.create(p.data, action, options^) if p.create != nil else nil
		},
		get_menu_class_name   = proc(data: rawptr) -> string {
			self := owner_of(data)
			return menu_class_name(self) if self != nil else CONTEXT_VIEW_MENU_MOTION_CLASS
		},
		on_hide               = proc(data: rawptr, _: bool) {
			s := (^Menu_Session)(data)
			if self := owner_of(s); self != nil {
				base_dropdown_hide(self)
				if self.element != nil do dom.remove_class(self.element, "active")
			}
			menu_session_end(s)
		},
		action_runner         = o.action_runner,
		anchor_alignment      = o.anchor_alignment,
		dom_for_shadow_root   = d.element if d.options.menu_as_child || d.options.menu_as_popover != .No else nil,
		close_animation       = d.options.close_animation,
		host_as_popover       = d.options.menu_as_popover,
	}
	if o.get_key_binding != nil do delegate.get_key_binding = proc(data: rawptr, action: ^base.Action) -> ^base.Resolved_Keybinding {
		options := owner_menu_options(data)
		return options.get_key_binding(options.data, action) if options.get_key_binding != nil else nil
	}
	if d.options.get_anchor_alignment != nil do delegate.anchor_alignment = d.options.get_anchor_alignment(d.options.data)
	provider.show_context_menu(provider.data, delegate)
}

// nil when the dropdown is gone.
@(private = "file")
owner_of :: proc(data: rawptr) -> ^Dropdown_Menu {return (^Dropdown_Menu)((^Menu_Session)(data).owner)}

@(private = "file")
owner_menu_options :: proc(data: rawptr) -> Menu_Options {
	self := owner_of(data)
	return self.menu_options.? or_else {} if self != nil else {}
}

@(private = "file")
menu_class_name :: proc(d: ^Dropdown_Menu) -> string {
	names := make([dynamic]string, context.temp_allocator)
	append(&names, ..strings.fields(d.options.menu_class_name, context.temp_allocator))
	if !slice.contains(names[:], CONTEXT_VIEW_MENU_MOTION_CLASS) do append(&names, CONTEXT_VIEW_MENU_MOTION_CLASS)
	return strings.join(names[:], " ", context.temp_allocator)
}

DROPDOWN_CSS :: `
.monaco-dropdown {
	height: 100%;
	padding: 0;
}

.monaco-dropdown > .dropdown-label {
	cursor: pointer;
	height: 100%;
	display: flex;
	align-items: center;
	justify-content: center;
}

.monaco-dropdown > .dropdown-label > .action-label.disabled {
	cursor: default;
}

.monaco-dropdown .dropdown-menu {
	border-radius: var(--vscode-cornerRadius-large);
	box-shadow: var(--vscode-shadow-lg);
}

.monaco-dropdown-with-primary {
	display: flex !important;
	flex-direction: row;
	border-radius: 5px;
}

.monaco-dropdown-with-primary > .action-container > .action-label {
	margin-right: 0;
}

.monaco-dropdown-with-primary > .dropdown-action-container > .monaco-dropdown > .dropdown-label .codicon[class*='codicon-'] {
	font-size: 12px;
	padding-left: 0px;
	padding-right: 0px;
	line-height: 16px;
	margin-left: -3px;
}

.monaco-dropdown-with-primary > .dropdown-action-container > .monaco-dropdown > .dropdown-label > .action-label {
	display: block;
	background-size: 16px;
	background-position: center center;
	background-repeat: no-repeat;
}
`
