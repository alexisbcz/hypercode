// Ported from vscode/src/vs/platform/quickinput/browser/quickInputService.ts (MIT)
// Upstream's QuickInputService and QuickInputController in one. Each window has its own elements, made when it first shows a quick
// input, because nodes stay in their document.
package platform_ui

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"

// The callbacks are optional.
Quick_Input_Service_Options :: struct {
	data:                  rawptr,
	id_prefix:             string, // of element ids, default "quickInput_"; static
	ignore_focus_out:      proc(data: rawptr) -> bool, // whether every quick input stays open when the focus moves away
	back_keybinding_label: proc(data: rawptr) -> string,
	styles:                Maybe(Quick_Input_Styles), // default: quick_input_default_styles()
	minimum_item_height:   f64,
	// Docks every quick input to the bottom edge of its container at full width. Anchors and dragging are ignored.
	dock_to_bottom:        bool,
}

// Found with platform.services_get(services, Quick_Input_Service).
Quick_Input_Service :: struct {
	services:            ^platform.Services,
	options:             Quick_Input_Service_Options,
	styles:              Quick_Input_Styles,
	hover_delegate:      ^Workbench_Hover_Delegate,
	quick_access:        ^Quick_Access_Controller,
	commands_history:    ^Commands_History,
	back_button:         Quick_Input_Button, // for quick_input_set_buttons
	current:             ^Quick_Input, // the visible one, or nil
	key_mods:            Key_Mods,
	alignment:           base.Value_With_Change_Event(Quick_Input_Alignment), // read only
	on_show, on_hide:    base.Emitter(struct{}),

	uis:                 [dynamic]^Quick_Input_Ui, // one for each window
	ui:                  ^Quick_Input_Ui, // of the visible or last input
	ignore_focus_out:    bool, // of the visible input
	dimension:           platform.Dimension,
	title_bar_offset:    f64,
	placement:           Quick_Input_Placement,
	back_tooltip:        string, // owned
	contexts:            map[string]platform.Context_Key, // the keys are owned
	in_quick_input:      platform.Context_Key,
	type_context:        platform.Context_Key,
	end_of_input:        platform.Context_Key,
	anchor_sequencer:    base.Sequencer,
	anchor_scope:        ^Anchor_Scope,
	store:               base.Disposable_Store,
}

@(private = "file")
Anchor_Scope :: struct {
	service:   ^Quick_Input_Service,
	anchor:    base_ui.View_Anchor, // an element is retained
	position:  Quick_Input_Anchor_Position,
	operation: base.Task(struct{}),
	consumed:  bool,
}

quick_input_default_styles :: proc() -> Quick_Input_Styles {
	list := DEFAULT_LIST_STYLES
	BACKGROUND :: "var(--vscode-quickInput-background)"
	FOCUS_BACKGROUND :: "var(--vscode-quickInputList-focusBackground)"
	FOCUS_FOREGROUND :: "var(--vscode-quickInputList-focusForeground)"
	FOCUS_ICON :: "var(--vscode-quickInputList-focusIconForeground)"
	OUTLINE :: "var(--vscode-contrastActiveBorder)"
	list.list_background = BACKGROUND
	list.list_focus_background, list.list_focus_foreground = FOCUS_BACKGROUND, FOCUS_FOREGROUND
	list.list_active_selection_background, list.list_active_selection_foreground = FOCUS_BACKGROUND, FOCUS_FOREGROUND
	list.list_active_selection_icon_foreground = FOCUS_ICON
	list.list_focus_and_selection_background, list.list_focus_and_selection_foreground = FOCUS_BACKGROUND, FOCUS_FOREGROUND
	// Look like focused when inactive.
	list.list_inactive_focus_foreground, list.list_inactive_focus_background = FOCUS_FOREGROUND, FOCUS_BACKGROUND
	list.list_inactive_selection_icon_foreground = FOCUS_ICON
	list.list_inactive_selection_background, list.list_inactive_selection_foreground = FOCUS_BACKGROUND, FOCUS_FOREGROUND
	list.list_focus_outline, list.list_inactive_focus_outline = OUTLINE, OUTLINE
	return {
		quick_input_background       = BACKGROUND,
		quick_input_foreground       = "var(--vscode-quickInput-foreground)",
		quick_input_title_background = "var(--vscode-quickInputTitle-background)",
		widget_border                = "var(--vscode-widget-border)",
		picker_group_border          = "var(--vscode-pickerGroup-border)",
		picker_group_foreground      = "var(--vscode-pickerGroup-foreground)",
		input_box                    = DEFAULT_INPUT_BOX_STYLES,
		toggle                       = DEFAULT_TOGGLE_STYLES,
		count_badge                  = DEFAULT_COUNT_BADGE_STYLES,
		button                       = DEFAULT_BUTTON_STYLES,
		progress_bar                 = DEFAULT_PROGRESS_BAR_STYLES,
		keybinding_label             = DEFAULT_KEYBINDING_LABEL_STYLES,
		list                         = list,
	}
}

// Needs the layout, theme, context key, storage, configuration and opener services and the Hover_Service. Registers itself with the
// services. Free with quick_input_service_destroy, after all quick inputs.
quick_input_service_create :: proc(services: ^platform.Services, options := Quick_Input_Service_Options{}) -> ^Quick_Input_Service {
	assert(services.layout != nil, "The quick input needs the layout service")
	s := make_new(Quick_Input_Service)
	s.services, s.options = services, options
	if s.options.id_prefix == "" do s.options.id_prefix = "quickInput_"
	s.styles = options.styles.? or_else quick_input_default_styles()
	s.uis.allocator, s.contexts.allocator, s.store.items.allocator = heap(), heap(), heap()
	s.back_button = {icon_class = "codicon codicon-quick-input-back", tooltip = "Back"}
	s.hover_delegate = quick_input_hover_delegate_create(services)
	s.in_quick_input = platform.raw_context_key_bind_to(IN_QUICK_INPUT_CONTEXT, services.context_keys)
	s.type_context = platform.raw_context_key_bind_to(QUICK_INPUT_TYPE_CONTEXT, services.context_keys)
	s.end_of_input = platform.raw_context_key_bind_to(END_OF_QUICK_INPUT_BOX_CONTEXT, services.context_keys)
	quick_placement_init(s)

	// The modifier keys, in all windows
	track_keys :: proc(s: ^Quick_Input_Service, w: ^base_ui.Registered_Code_Window) {
		for type in ([?]dom.Event_Type{.Key_Down, .Key_Up, .Mouse_Down}) {
			base.store_add(&w.disposables, dom.add_listener(w.doc.window, type, s, proc(data: rawptr, e: ^dom.Event) {
				(^Quick_Input_Service)(data).key_mods = {e.ctrl_key || e.meta_key, e.alt_key, e.shift_key}
			}, {capture = true}))
		}
	}
	for w in base_ui.get_windows() do track_keys(s, w)
	base.store_add(&s.store, base.event_subscribe(base_ui.on_did_register_window(), s, proc(data: rawptr, w: ^base_ui.Registered_Code_Window) {
		track_keys((^Quick_Input_Service)(data), w)
	}))
	base.store_add(&s.store, base.event_subscribe(base_ui.on_will_unregister_window(), s, proc(data: rawptr, doc: ^dom.Document) {
		s := (^Quick_Input_Service)(data)
		for ui, i in s.uis do if ui.doc == doc {
			if s.ui == ui {
				quick_input_service_hide(s, .Other)
				s.ui = nil
			}
			ordered_remove(&s.uis, i)
			quick_ui_destroy(ui)
			return
		}
	}))

	layout := services.layout
	update_layout_from_host(s)
	base.store_add(&s.store, base.subscribe(&layout.on_did_layout_active_container, s, proc(data: rawptr, dimension: platform.Dimension) {
		s := (^Quick_Input_Service)(data)
		if s.current == nil || s.ui.doc == quick_active_container(s).doc do update_layout_from_host(s)
	}))
	base.store_add(&s.store, base.subscribe(&layout.on_did_change_active_container, s, proc(data: rawptr, _: struct{}) {
		s := (^Quick_Input_Service)(data)
		if s.current == nil do update_layout_from_host(s)
	}))
	platform.services_set(services, s)
	return s
}

quick_input_service_destroy :: proc(s: ^Quick_Input_Service) {
	quick_input_service_hide(s, .Other)
	platform.services_set(s.services, (^Quick_Input_Service)(nil))
	if s.quick_access != nil do quick_access_controller_destroy(s.quick_access)
	if s.commands_history != nil do commands_history_destroy(s.commands_history)
	base.store_destroy(&s.store)
	for ui in s.uis do quick_ui_destroy(ui)
	delete(s.uis)
	quick_placement_destroy(s)
	for key, bound in s.contexts {
		platform.context_key_reset(bound)
		drop(key)
	}
	delete(s.contexts)
	base.sequencer_destroy(&s.anchor_sequencer)
	drop(s.back_tooltip)
	base.value_with_change_event_destroy(&s.alignment)
	base.emitter_destroy(&s.on_show)
	base.emitter_destroy(&s.on_hide)
	base_ui.scoped_hover_delegate_destroy(s.hover_delegate)
	free_later(s)
}

// Made on first use.
quick_input_service_quick_access :: proc(s: ^Quick_Input_Service) -> ^Quick_Access_Controller {
	if s.quick_access == nil do s.quick_access = quick_access_controller_create(s)
	return s.quick_access
}

// Made on first use.
quick_input_service_commands_history :: proc(s: ^Quick_Input_Service) -> ^Commands_History {
	if s.commands_history == nil do s.commands_history = commands_history_create(s.services)
	return s.commands_history
}

@(private)
quick_active_container :: proc(s: ^Quick_Input_Service) -> ^dom.Element {
	return (^dom.Element)(s.services.layout.active_container(s.services.layout.data))
}

@(private = "file")
update_layout_from_host :: proc(s: ^Quick_Input_Service) {
	l := s.services.layout
	s.dimension = l.active_container_dimension(l.data)
	s.title_bar_offset = l.active_container_offset(l.data).quick_pick_top
	if s.ui != nil do s.ui.overlay_correction = nil
	quick_update_layout(s)
}

@(private)
quick_service_open_link :: proc(data: rawptr, href: string) {
	s := (^Quick_Input_Service)(data)
	base.promise_release(platform.opener_service_open(s.services.opener, href, {allow_commands = true, from_user_gesture = true}))
}

// #region Context keys

// Makes this the only context key of an input that is true. "" = none.
@(private)
quick_service_set_context_key :: proc(s: ^Quick_Input_Service, id: string) {
	if id == "" {
		reset_context_keys(s)
		return
	}
	key, ok := s.contexts[id]
	if ok && platform.context_key_get_bool(key) do return
	reset_context_keys(s)
	if !ok {
		name := clone(id)
		key = platform.raw_context_key_bind_to({key = name, default_value = false}, s.services.context_keys)
		s.contexts[name] = key
	}
	platform.context_key_set(key, true)
}

@(private = "file")
reset_context_keys :: proc(s: ^Quick_Input_Service) {
	for _, key in s.contexts do if platform.context_key_get_bool(key) do platform.context_key_reset(key)
}

// #endregion

// #region Showing and hiding

@(private)
quick_service_show :: proc(s: ^Quick_Input_Service, input: ^Quick_Input) {
	scope := s.anchor_scope
	if input.type == .Quick_Pick && input.anchor == nil && scope != nil && !scope.consumed {
		scope.consumed = true
		input.anchor, input.anchor_position = scope.anchor, scope.position
	}
	for ui in s.uis do complete_close_animation(ui)

	// An anchored input shows in the window of its anchor.
	doc := quick_active_container(s).doc
	if element, ok := input.anchor.(^dom.Element); ok do doc = element.doc
	ui := get_ui(s, doc)
	if old := s.current; old != nil {
		s.current = nil
		if s.ui != ui do dom.style_set(s.ui.container, .Display, "none")
		quick_release_anchor(s)
		quick_input_did_hide(old, .Other)
	}
	s.ui, s.current = ui, input
	update_layout_from_host(s)
	quick_retain_anchor(s)

	// Only a hidden widget plays the entrance animation; one that changes its content does not.
	if dom.style_get(ui.container, .Display) == "none" do dom.remove_class(ui.container, MOTION_SETTLED_CLASS)

	quick_ui_set_enabled(ui, true)
	quick_ui_set_buttons(ui, nil)
	dom.set_text_utf8(ui.title, "")
	dom.set_text_utf8(ui.description1, "")
	dom.set_text_utf8(ui.description2, "")
	for ui.widget.first != nil do dom.remove(ui.widget.first)
	base_ui.tri_state_checkbox_set_checked(ui.check_all, .Unchecked)
	base_ui.input_box_set_placeholder(ui.filter.input_box, "")
	quick_ui_set_password(ui, false)
	base_ui.find_input_clear_message(ui.filter)
	base_ui.count_badge_set_count(ui.visible_count, 0)
	base.timeout_timer_cancel(&ui.count_timer)
	base_ui.count_badge_set_count(ui.count, 0)
	dom.clear_children(ui.message)
	base_ui.progress_bar_stop(ui.progress_bar)
	dom.set_attribute(ui.progress_bar.element, "aria-hidden", "true")
	quick_list_set_items(ui.list, nil)
	ui.list.match_on_description, ui.list.match_on_detail = false, false
	ui.list.match_on_label, ui.list.sort_by_label = true, true
	s.ignore_focus_out = false
	dom.style_remove(ui.filter.input_box.element, .Height)

	label := s.options.back_keybinding_label(s.options.data) if s.options.back_keybinding_label != nil else ""
	assign(&s.back_tooltip, fmt.tprintf("Back (%s)", label) if label != "" else "Back")
	s.back_button.tooltip = s.back_tooltip

	docked := s.options.dock_to_bottom
	dom.toggle_class(ui.container, OVERLAY_CLASS, !docked && input.anchor != nil && input.anchor_position == .Overlay)
	dom.style_remove(ui.container, .Display)
	ui.overlay_correction = nil
	quick_update_layout(s)
	quick_placement_set_enabled(s, input.anchor == nil && !docked)

	base.fire(&s.on_show, struct{}{})
	reset_context_keys(s)
	if s.current != input do return // a listener has hidden it
	base_ui.find_input_focus(ui.filter)
	platform.context_key_set(s.type_context, quick_input_type_to_string(input.type))
}

quick_input_service_is_visible :: proc(s: ^Quick_Input_Service) -> bool {return s.current != nil}

quick_input_service_hide :: proc(s: ^Quick_Input_Service, reason := Quick_Input_Hide_Reason.Other) {
	input := s.current
	if input == nil do return
	base.fire(&input.on_will_hide, reason)
	if s.current != input do return // a listener was faster
	ui := s.ui
	focus_changed := !base_ui.is_ancestor(dom.active_element_in(dom.root_node(ui.container)), ui.container)
	s.current = nil
	quick_release_anchor(s)
	reset_context_keys(s)
	base.fire(&s.on_hide, struct{}{})

	container := ui.container
	if !dom.has_class(container, OVERLAY_CLASS) &&
	   base_ui.has_parent_with_class(container, "modern-ui") &&
	   base_ui.has_parent_with_class(container, "monaco-enable-motion") {
		dom.set_attribute(container, "inert", "")
		dom.add_class(container, MOTION_CLOSING_CLASS)
		ui.is_closing = true
		// CSS can suppress motion independently of the workbench classes.
		if len(dom.get_animations(container)) > 0 {
			base.timeout_timer_cancel_and_set(&ui.close_timer, ui, proc(data: rawptr) {complete_close_animation((^Quick_Input_Ui)(data))}, CLOSE_ANIMATION_DURATION)
		} else {
			complete_close_animation(ui)
		}
	} else {
		dom.style_set(container, .Display, "none")
	}

	if !focus_changed {
		element := ui.previous_focus
		if element != nil && !dom.is_connected(element) do element = nil
		for element != nil && dom.offset_parent(element) == nil {
			parent := element.parent
			element = parent if parent != nil && parent.kind == .Element else nil
		}
		if element != nil {
			dom.focus(element)
			set_previous_focus(ui, nil)
		} else if l := s.services.layout; l.focus != nil {
			l.focus(l.data)
		}
	}
	quick_input_did_hide(input, reason)
}

@(private = "file")
complete_close_animation :: proc(ui: ^Quick_Input_Ui) {
	if !ui.is_closing do return
	ui.is_closing = false
	base.timeout_timer_cancel(&ui.close_timer)
	dom.remove_attribute(ui.container, "inert")
	dom.remove_class(ui.container, MOTION_CLOSING_CLASS)
	dom.style_set(ui.container, .Display, "none")
}

// The first quick pick that `operation` shows gets this anchor, unless it has one. Operations with anchors run one after the other.
quick_input_service_with_anchor :: proc(
	s: ^Quick_Input_Service,
	anchor: base_ui.View_Anchor,
	position: Quick_Input_Anchor_Position,
	operation: base.Task(struct{}),
) -> ^base.Promise(struct{}) {
	scope := make_new(Anchor_Scope)
	scope^ = {service = s, anchor = anchor, position = position, operation = operation}
	if element, ok := anchor.(^dom.Element); ok do dom.node_retain(element)
	return base.sequencer_queue(&s.anchor_sequencer, base.Task(struct{}){scope, proc(data: rawptr) -> ^base.Promise(struct{}) {
		scope := (^Anchor_Scope)(data)
		end :: proc(data: rawptr) {
			scope := (^Anchor_Scope)(data)
			if scope.service.anchor_scope == scope do scope.service.anchor_scope = nil
			if element, ok := scope.anchor.(^dom.Element); ok do dom.node_release(element)
			free(scope, heap())
		}
		scope.service.anchor_scope = scope
		p := scope.operation.call(scope.operation.data)
		base.promise_finally(p, scope, end, end)
		return p
	}})
}

// #endregion

// #region Commands

quick_input_service_focus :: proc(s: ^Quick_Input_Service) {
	if s.current == nil do return
	if s.ui.enabled do base_ui.find_input_focus(s.ui.filter)
	else do base_ui.list_dom_focus(s.ui.list.list.list)
}

// Checks or unchecks the active item.
quick_input_service_toggle :: proc(s: ^Quick_Input_Service) {
	if p := current_pick(s); p != nil && p.can_select_many do quick_list_toggle_checkbox(s.ui.list)
}

quick_input_service_toggle_hover :: proc(s: ^Quick_Input_Service) {
	if current_pick(s) != nil do quick_list_toggle_hover(s.ui.list)
}

quick_input_service_navigate :: proc(s: ^Quick_Input_Service, next: bool, quick_navigate: Maybe(Quick_Navigate_Configuration) = nil) {
	p := current_pick(s)
	if p == nil do return
	quick_list_focus(s.ui.list, .Next if next else .Previous)
	if quick_navigate != nil do p.quick_navigate = quick_navigate
}

@(private = "file")
current_pick :: proc(s: ^Quick_Input_Service) -> ^Quick_Pick {
	return (^Quick_Pick)(s.current) if s.current != nil && s.current.type == .Quick_Pick else nil
}

quick_input_service_accept :: proc(s: ^Quick_Input_Service, key_mods := Key_Mods{}) {
	// This did not come from the mouse or the keyboard in the list.
	s.key_mods = key_mods
	quick_input_on_accept(s)
}

quick_input_service_back :: proc(s: ^Quick_Input_Service) {
	if s.current == nil do return
	for b in s.current.buttons do if b == &s.back_button {
		base.fire(&s.current.on_did_trigger_button, b)
		return
	}
}

// #endregion

// #region The elements

@(private)
MOTION_CLOSING_CLASS :: "quick-input-widget-closing"
@(private)
MOTION_SETTLED_CLASS :: "quick-input-widget-motion-settled"
@(private)
OVERLAY_CLASS :: "quick-input-widget-overlay"
@(private = "file")
CLOSE_ANIMATION_DURATION :: 150

@(private)
Quick_Ui_Part :: enum u8 {
	Title,
	Description,
	Check_All,
	Input_Box,
	Check_Boxes,
	Visible_Count,
	Count,
	Message,
	List,
	Ok,
	Custom_Button,
	Progress_Bar,
}
@(private)
Quick_Ui_Parts :: bit_set[Quick_Ui_Part]

@(private)
Quick_Button_Place :: enum u8 {
	Left,
	Right,
	Inline,
	Input,
}

@(private)
Quick_Input_Ui :: struct {
	service:                 ^Quick_Input_Service,
	doc:                     ^dom.Document,
	container:               ^dom.Element,
	title_bar:               ^dom.Element,
	title:                   ^dom.Element,
	header:                  ^dom.Element,
	description1:            ^dom.Element, // below the header
	description2:            ^dom.Element, // in the header, without an input box
	widget:                  ^dom.Element,
	tool_bars:               [Quick_Button_Place]^base_ui.Tool_Bar, // .Input: nil, the actions are in the input box
	buttons:                 [Quick_Button_Place]Quick_Button_Actions,
	toggles:                 base_ui.Action_View_Item_Provider,
	check_all:               ^base_ui.Tri_State_Checkbox,
	input_container:         ^dom.Element,
	filter_container:        ^dom.Element,
	filter:                  ^base_ui.Find_Input,
	list_focus_mode:         bool,
	visible_count_container: ^dom.Element,
	visible_count:           ^base_ui.Count_Badge,
	count_container:         ^dom.Element,
	count:                   ^base_ui.Count_Badge,
	ok_container:            ^dom.Element,
	ok:                      ^base_ui.Button,
	custom_button_container: ^dom.Element,
	custom_button:           ^base_ui.Button,
	message:                 ^dom.Element,
	progress_bar:            ^base_ui.Progress_Bar,
	list:                    ^Quick_Input_List,
	style_sheet:             ^dom.Sheet,
	focus_tracker:           base_ui.Focus_Tracker,
	store:                   base.Disposable_Store,
	enabled:                 bool,

	previous_focus:          ^dom.Element, // retained
	leave_timer:             base.Timeout_Timer,
	count_timer:             base.Timeout_Timer,
	checked_count:           int,
	is_closing:              bool,
	close_timer:             base.Timeout_Timer,
	overlay_correction:      Maybe(Quick_Overlay_Correction),
	resize_sashes:           [2]^base_ui.Sash,
	resize_start:            [2]f64,
}

@(private = "file")
get_ui :: proc(s: ^Quick_Input_Service, doc: ^dom.Document) -> ^Quick_Input_Ui {
	for ui in s.uis do if ui.doc == doc do return ui
	ui := ui_create(s, get_layout_container(s.services, doc))
	append(&s.uis, ui)
	return ui
}

@(private = "file")
set_previous_focus :: proc(ui: ^Quick_Input_Ui, element: ^dom.Element) {
	old := ui.previous_focus
	ui.previous_focus = dom.node_retain(element) if element != nil else nil
	if old != nil do dom.node_release(old)
}

@(private = "file")
ui_create :: proc(s: ^Quick_Input_Service, parent: ^dom.Element) -> ^Quick_Input_Ui {
	ui := make_new(Quick_Input_Ui)
	ui.service, ui.doc, ui.enabled = s, parent.doc, true
	ui.store.items.allocator = heap()
	delegate := &s.hover_delegate.delegate
	container := base_ui.append_emmet(parent, "div.quick-input-widget.show-file-icons")
	ui.container = container
	set_tab_index(container, -1)
	dom.style_set(container, .Display, "none")
	ui.style_sheet = base_ui.create_style_sheet(container, styles_to_css(&s.styles))
	set_style(container, .Background_Color, s.styles.quick_input_background)
	set_style(container, .Color, s.styles.quick_input_foreground)
	if s.styles.widget_border != "" do dom.style_set_property(container, "border", fmt.tprintf("1px solid %s", s.styles.widget_border))
	dom.add_listener(container, .Animation_End, ui, proc(data: rawptr, e: ^dom.Event) {
		ui := (^Quick_Input_Ui)(data)
		if e.target != ui.container do return
		if e.animation_name == dom.atom("quick-input-widget-open") do quick_ui_settle_open_animation(ui)
		else do complete_close_animation(ui)
	})
	dom.add_listener(container, .Animation_Cancel, ui, proc(data: rawptr, e: ^dom.Event) {
		ui := (^Quick_Input_Ui)(data)
		if e.target == ui.container && e.animation_name == dom.atom("quick-input-widget-close") do complete_close_animation(ui)
	})

	menus := context_menu_provider(s.services)
	ui.toggles = base_ui.create_toggle_action_view_item_provider(ui.doc, s.styles.toggle)
	for &b in ui.buttons do quick_button_actions_init(&b, ui, proc(data: rawptr, button: ^Quick_Input_Button) {
		s := (^Quick_Input_Ui)(data).service
		if s.current != nil do base.fire(&s.current.on_did_trigger_button, button)
	})
	tool_bar :: proc(ui: ^Quick_Input_Ui, parent: ^dom.Element, menus: base_ui.Context_Menu_Provider, class: string) -> ^base_ui.Tool_Bar {
		t := base_ui.tool_bar_create(parent, menus, {
			hover_delegate = &ui.service.hover_delegate.delegate,
			action_view_item_provider = ui.toggles,
			icon = true,
			render_dropdown_as_popover = .Yes,
		})
		dom.add_class(base_ui.tool_bar_get_element(t), class)
		return t
	}

	ui.title_bar = base_ui.append_emmet(container, "div.quick-input-titlebar")
	set_style(ui.title_bar, .Background_Color, s.styles.quick_input_title_background)
	ui.tool_bars[.Left] = tool_bar(ui, ui.title_bar, menus, "quick-input-left-action-bar")
	ui.title = base_ui.append_emmet(ui.title_bar, "div.quick-input-title")
	ui.tool_bars[.Right] = tool_bar(ui, ui.title_bar, menus, "quick-input-right-action-bar")

	header := base_ui.append_emmet(container, "div.quick-input-header")
	ui.header = header
	checkbox_styles := DEFAULT_CHECKBOX_STYLES
	checkbox_styles.size = 15
	ui.check_all = base_ui.tri_state_checkbox_create(ui.doc, "Toggle all checkboxes", .Unchecked, checkbox_styles)
	dom.append_child(header, ui.check_all.dom_node)
	base.subscribe(&ui.check_all.on_change, ui, proc(data: rawptr, _: bool) {
		ui := (^Quick_Input_Ui)(data)
		quick_list_set_all_visible_checked(ui.list, ui.check_all.state == .Checked)
	})
	base.store_add(&ui.store, dom.add_listener(ui.check_all.dom_node, .Click, ui, proc(data: rawptr, e: ^dom.Event) {
		// Avoid the click that Space makes.
		if e.client_x != 0 || e.client_y != 0 do base_ui.find_input_focus((^Quick_Input_Ui)(data).filter)
	}))

	ui.description2 = base_ui.append_emmet(header, "div.quick-input-description")
	ui.input_container = base_ui.append_emmet(header, "div.quick-input-and-message")
	ui.filter_container = base_ui.append_emmet(ui.input_container, "div.quick-input-filter")
	message_id := strings.concatenate({s.options.id_prefix, "message"}, context.temp_allocator)
	list_id := strings.concatenate({s.options.id_prefix, "list"}, context.temp_allocator)
	ui.filter = base_ui.find_input_create(ui.doc, base_ui.append_emmet(ui.filter_container, "div.quick-input-box"), nil, {
		input_box_styles = s.styles.input_box,
		toggle_styles = s.styles.toggle,
		action_view_item_provider = ui.toggles,
		hide_hover_on_value_change = true,
	})
	input := ui.filter.input_box.input
	dom.set_attribute(input, "aria-describedby", message_id)
	dom.set_attribute(input, "aria-controls", list_id)

	ui.visible_count_container = base_ui.append_emmet(ui.filter_container, "div.quick-input-visible-count", {"aria-live", "polite"}, {"aria-atomic", "true"})
	ui.visible_count = base_ui.count_badge_create(ui.visible_count_container, {count_format = "{0} Results"}, s.styles.count_badge)
	ui.count_container = base_ui.append_emmet(ui.filter_container, "div.quick-input-count", {"aria-live", "polite"})
	ui.count = base_ui.count_badge_create(ui.count_container, {count_format = "{0} Selected"}, s.styles.count_badge)
	ui.tool_bars[.Inline] = tool_bar(ui, header, menus, "quick-input-inline-action-bar")

	ui.ok_container = base_ui.append_emmet(header, "div.quick-input-action")
	ui.ok = base_ui.button_create(ui.ok_container, {styles = s.styles.button})
	base_ui.button_set_label(ui.ok, "OK")
	base.subscribe(&ui.ok.on_did_click, ui, proc(data: rawptr, _: ^dom.Event) {quick_input_on_accept((^Quick_Input_Ui)(data).service)})
	ui.custom_button_container = base_ui.append_emmet(header, "div.quick-input-action")
	ui.custom_button = base_ui.button_create(ui.custom_button_container, {styles = s.styles.button, support_icons = true})
	base_ui.button_set_label(ui.custom_button, "Custom")
	base.subscribe(&ui.custom_button.on_did_click, ui, proc(data: rawptr, _: ^dom.Event) {quick_pick_on_custom((^Quick_Input_Ui)(data).service)})

	ui.message = base_ui.append_emmet(ui.input_container, "div.quick-input-message")
	dom.set_id(ui.message, message_id)
	ui.progress_bar = base_ui.progress_bar_create(container, s.styles.progress_bar)
	dom.add_class(ui.progress_bar.element, "quick-input-progress")
	ui.widget = base_ui.append_emmet(container, "div.quick-input-html-widget")
	set_tab_index(ui.widget, -1)
	ui.description1 = base_ui.append_emmet(container, "div.quick-input-description")

	ui.list = quick_input_list_create(s.services, container, list_id, &s.styles, delegate, s, quick_service_open_link, s.options.minimum_item_height, nil)
	connect_list(ui)
	connect_focus(ui)
	quick_placement_connect(ui)
	return ui
}

@(private)
quick_ui_destroy :: proc(ui: ^Quick_Input_Ui) {
	base.timeout_timer_cancel(&ui.leave_timer)
	base.timeout_timer_cancel(&ui.count_timer)
	base.timeout_timer_cancel(&ui.close_timer)
	base.store_destroy(&ui.store)
	base_ui.focus_tracker_destroy(&ui.focus_tracker)
	set_previous_focus(ui, nil)
	for sash in ui.resize_sashes do base_ui.sash_destroy(sash)
	quick_input_list_destroy(ui.list)
	base_ui.progress_bar_destroy(ui.progress_bar)
	base_ui.button_destroy(ui.ok)
	base_ui.button_destroy(ui.custom_button)
	base_ui.count_badge_destroy(ui.count)
	base_ui.count_badge_destroy(ui.visible_count)
	base_ui.find_input_destroy(ui.filter)
	base_ui.tri_state_checkbox_destroy(ui.check_all)
	for t in ui.tool_bars do if t != nil do base_ui.tool_bar_destroy(t)
	for &b in ui.buttons do quick_button_actions_destroy(&b)
	base_ui.toggle_action_view_item_provider_destroy(ui.toggles)
	for ui.widget.first != nil do dom.remove(ui.widget.first)
	base_ui.destroy_style_sheet(ui.style_sheet)
	dom.destroy(ui.container)
	free_later(ui)
}

@(private = "file")
styles_to_css :: proc(s: ^Quick_Input_Styles) -> string { // temp
	b := strings.builder_make(context.temp_allocator)
	if s.picker_group_border != "" do fmt.sbprintf(&b, ".quick-input-list .quick-input-list-entry {{ border-top-color: %s; }}\n", s.picker_group_border)
	if s.picker_group_foreground != "" {
		fmt.sbprintf(&b, ".quick-input-list .quick-input-list-separator {{ color: %s; }}\n", s.picker_group_foreground)
		strings.write_string(&b, ".quick-input-list .quick-input-list-separator-as-item { color: var(--vscode-descriptionForeground); }\n")
	}
	k := &s.keybinding_label
	strings.write_string(&b, ".quick-input-list .monaco-keybinding > .monaco-keybinding-key {\n")
	if k.keybinding_label_background != "" do fmt.sbprintf(&b, "background-color: %s;\n", k.keybinding_label_background)
	// Before the bottom color, which overrides it
	if k.keybinding_label_border != "" do fmt.sbprintf(&b, "border-color: %s;\n", k.keybinding_label_border)
	if k.keybinding_label_bottom_border != "" do fmt.sbprintf(&b, "border-bottom-color: %s;\n", k.keybinding_label_bottom_border)
	if k.keybinding_label_shadow != "" do fmt.sbprintf(&b, "box-shadow: inset 0 -1px 0 %s;\n", k.keybinding_label_shadow)
	if k.keybinding_label_foreground != "" do fmt.sbprintf(&b, "color: %s;\n", k.keybinding_label_foreground)
	strings.write_string(&b, "}\n")
	return strings.to_string(b)
}

@(private = "file")
connect_list :: proc(ui: ^Quick_Input_Ui) {
	l := ui.list
	// The hover is positioned in the window, so the widget must not be a containing block when it is measured.
	base.subscribe(&l.on_will_show_item_hover, ui, proc(data: rawptr, _: struct{}) {quick_ui_settle_open_animation((^Quick_Input_Ui)(data))})
	base.subscribe(&l.on_did_change_focus, ui, proc(data: rawptr, items: []^Quick_Pick_Item) {
		ui := (^Quick_Input_Ui)(data)
		if base_ui.input_box_has_focus(ui.filter.input_box) do set_active_descendant(ui, quick_list_active_descendant(ui.list))
		if ui.service.ui == ui do quick_pick_on_focus(ui.service, items)
	})
	base.subscribe(&l.on_did_change_selection, ui, proc(data: rawptr, e: Quick_List_Selection_Event) {
		if ui := (^Quick_Input_Ui)(data); ui.service.ui == ui do quick_pick_on_selection(ui.service, e)
	})
	base.subscribe(&l.on_changed_all_visible_checked, ui, proc(data: rawptr, checked: bool) {
		base_ui.tri_state_checkbox_set_checked((^Quick_Input_Ui)(data).check_all, .Checked if checked else .Unchecked)
	})
	base.subscribe(&l.on_changed_visible_count, ui, proc(data: rawptr, count: int) {
		base_ui.count_badge_set_count((^Quick_Input_Ui)(data).visible_count, count)
	})
	base.subscribe(&l.on_changed_checked_count, ui, proc(data: rawptr, count: int) {
		// Later, or a screen reader does not read the final count.
		ui := (^Quick_Input_Ui)(data)
		ui.checked_count = count
		base.timeout_timer_cancel_and_set(&ui.count_timer, ui, proc(data: rawptr) {
			ui := (^Quick_Input_Ui)(data)
			base_ui.count_badge_set_count(ui.count, ui.checked_count)
		}, 0)
	})
	base.subscribe(&l.on_changed_checked_elements, ui, proc(data: rawptr, items: []^Quick_Pick_Item) {
		if ui := (^Quick_Input_Ui)(data); ui.service.ui == ui do quick_pick_on_checked(ui.service, items)
	})
	base.subscribe(&l.on_button_triggered, ui, proc(data: rawptr, e: Quick_Pick_Item_Button_Event) {
		quick_pick_on_button((^Quick_Input_Ui)(data).service, e, false)
	})
	base.subscribe(&l.on_separator_button_triggered, ui, proc(data: rawptr, e: Quick_Pick_Item_Button_Event) {
		quick_pick_on_button((^Quick_Input_Ui)(data).service, e, true)
	})
	base.subscribe(&l.on_leave, ui, proc(data: rawptr, _: struct{}) {
		// Later, so that the input does not react to the same key.
		ui := (^Quick_Input_Ui)(data)
		base.timeout_timer_cancel_and_set(&ui.leave_timer, ui, proc(data: rawptr) {
			ui := (^Quick_Input_Ui)(data)
			if ui.service.current == nil || ui.service.ui != ui do return
			base_ui.find_input_focus(ui.filter)
			if p := current_pick(ui.service); p != nil && p.can_select_many do quick_list_clear_focus(ui.list)
		}, 0)
	})
	base.store_add(&ui.store, dom.add_listener(ui.container, .Key_Up, ui, proc(data: rawptr, e: ^dom.Event) {
		if ui := (^Quick_Input_Ui)(data); ui.service.ui == ui do quick_pick_on_key_up(ui.service, e)
	}))
}

// Tells screen readers about the active item while the focus is in the input. "" = none.
@(private = "file")
set_active_descendant :: proc(ui: ^Quick_Input_Ui, id: string) {
	input := ui.filter.input_box.input
	set_attr(input, "aria-activedescendant", id)
	// Without a change, setting them again makes a screen reader repeat itself.
	if ui.list_focus_mode == (id != "") do return
	ui.list_focus_mode = id != ""
	set_attr(input, "aria-haspopup", "listbox" if ui.list_focus_mode else "")
	set_attr(input, "aria-autocomplete", "list" if ui.list_focus_mode else "")
}

@(private = "file")
update_end_of_input :: proc(ui: ^Quick_Input_Ui) {
	s := ui.service
	value := base_ui.input_box_is_selection_at_end(ui.filter.input_box)
	if platform.context_key_get_bool(s.end_of_input) != value do platform.context_key_set(s.end_of_input, value)
}

@(private = "file")
connect_focus :: proc(ui: ^Quick_Input_Ui) {
	base.subscribe(&ui.filter.input_box.on_did_change, ui, proc(data: rawptr, value: string) {
		if ui := (^Quick_Input_Ui)(data); ui.service.ui == ui do quick_input_on_value(ui.service, value)
	})
	base.subscribe(&ui.filter.on_key_down, ui, proc(data: rawptr, e: ^base_ui.Standard_Keyboard_Event) {
		ui := (^Quick_Input_Ui)(data)
		update_end_of_input(ui)
		// Lets screen readers read the text of the input when it is edited. A modifier key alone silences some of them.
		if !base.is_modifier_key(e.key_code) do set_active_descendant(ui, "")
	})
	base.store_add(&ui.store, dom.add_listener(ui.container, .Focus, ui, proc(data: rawptr, e: ^dom.Event) {
		ui := (^Quick_Input_Ui)(data)
		from := e.related_target
		if base_ui.is_ancestor(from, ui.input_container) do update_end_of_input(ui)
		if base_ui.is_ancestor(from, ui.container) do return
		platform.context_key_set(ui.service.in_quick_input, true)
		set_previous_focus(ui, from if from != nil && from.kind == .Element else nil)
	}, {capture = true}))
	base.store_add(&ui.store, dom.add_listener(ui.container, .Focus, ui, proc(data: rawptr, _: ^dom.Event) {
		base_ui.find_input_focus((^Quick_Input_Ui)(data).filter)
	}))
	base_ui.focus_tracker_init(&ui.focus_tracker, ui.container)
	base.subscribe(&ui.focus_tracker.on_did_blur, ui, proc(data: rawptr, _: struct{}) {
		ui := (^Quick_Input_Ui)(data)
		s := ui.service
		ignore := s.ignore_focus_out || s.options.ignore_focus_out != nil && s.options.ignore_focus_out(s.options.data)
		if s.ui == ui && !ignore do quick_input_service_hide(s, .Blur)
		platform.context_key_set(s.in_quick_input, false)
		platform.context_key_set(s.end_of_input, false)
		set_previous_focus(ui, nil)
	})
}

// Ends the entrance animation of the widget early, so that it is no containing block for hovers.
@(private)
quick_ui_settle_open_animation :: proc(ui: ^Quick_Input_Ui) {dom.add_class(ui.container, MOTION_SETTLED_CLASS)}

@(private)
quick_ui_set_password :: proc(ui: ^Quick_Input_Ui, password: bool) {
	type := "password" if password else "text"
	if dom.get_attribute(ui.filter.input_box.input, "type") != type do dom.set_attribute(ui.filter.input_box.input, "type", type)
}

@(private)
quick_ui_set_buttons :: proc(ui: ^Quick_Input_Ui, buttons: []^Quick_Input_Button) {
	places: [Quick_Button_Place][dynamic]^Quick_Input_Button
	for &p in places do p.allocator = context.temp_allocator
	for b in buttons {
		place := Quick_Button_Place.Right
		if b == &ui.service.back_button do place = .Left
		else if b.location == .Inline do place = .Inline
		else if b.location == .Input do place = .Input
		append(&places[place], b)
	}
	IDS :: [Quick_Button_Place]string{.Left = "left-button", .Right = "right-button", .Inline = "inline-button", .Input = "id"}
	ids := IDS
	for place in Quick_Button_Place {
		actions := &ui.buttons[place]
		if len(places[place]) == 0 && len(actions.all) == 0 do continue
		if place == .Input do base_ui.find_input_set_actions(ui.filter, nil)
		else do base_ui.tool_bar_set_actions(ui.tool_bars[place], nil)
		quick_button_actions_clear(actions)
		quick_button_actions_set(actions, places[place][:], ids[place])
		if place != .Input {
			base_ui.tool_bar_set_actions(ui.tool_bars[place], actions.primary[:], actions.secondary[:])
		} else if len(actions.all) > 0 {
			all := make([]^base.Action, len(actions.all), context.temp_allocator)
			for a, i in actions.all do all[i] = &a.action
			base_ui.find_input_set_actions(ui.filter, all)
		}
	}
	// The count is to the left of the buttons in the input, which are about 22px wide.
	dom.style_set_px(ui.count_container, .Right, f64(4 + 22 * len(places[.Input])))
}

@(private)
quick_ui_set_visible_parts :: proc(ui: ^Quick_Input_Ui, parts: Quick_Ui_Parts) {
	show :: proc(el: ^dom.Element, visible: bool) {
		if visible do dom.style_remove(el, .Display)
		else do dom.style_set(el, .Display, "none")
	}
	below := .Input_Box in parts || .Check_All in parts
	show(ui.title_bar, .Title in parts)
	show(ui.title, .Title in parts)
	show(ui.description1, .Description in parts && below)
	show(ui.description2, .Description in parts && !below)
	show(ui.check_all.dom_node, .Check_All in parts)
	show(ui.input_container, .Input_Box in parts)
	show(ui.filter_container, .Input_Box in parts)
	show(ui.visible_count_container, .Visible_Count in parts)
	show(ui.count_container, .Count in parts)
	show(ui.ok_container, .Ok in parts)
	show(ui.custom_button_container, .Custom_Button in parts)
	show(ui.message, .Message in parts)
	show(ui.progress_bar.element, .Progress_Bar in parts)
	show(ui.list.container, .List in parts)
	dom.toggle_class(ui.container, "show-checkboxes", .Check_Boxes in parts)
	dom.toggle_class(ui.container, "hidden-input", .Input_Box not_in parts && .Description not_in parts)
	ui.overlay_correction = nil
	quick_update_layout(ui.service)
}

@(private)
quick_ui_set_enabled :: proc(ui: ^Quick_Input_Ui, enabled: bool) {
	if ui.enabled == enabled do return
	ui.enabled = enabled
	for place in ([?]Quick_Button_Place{.Left, .Right}) do for a in ui.buttons[place].all do base.action_set_enabled(a, enabled)
	if enabled do base_ui.base_checkbox_enable(ui.check_all)
	else do base_ui.base_checkbox_disable(ui.check_all)
	// The input is still needed to move through the list, but the list and the OK button do nothing.
	dom.toggle_attribute(ui.filter.input_box.input, "readonly", !enabled)
	base_ui.button_set_enabled(ui.ok, enabled)
	set_style(base_ui.list_get_html_element(ui.list.list.list), .Pointer_Events, "" if enabled else "none")
}

// #endregion
