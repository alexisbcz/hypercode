// Ported from vscode/src/vs/platform/quickinput/browser/quickInput.ts (MIT)
// What the user is asked: a quick pick, an input box or a widget. One at a time uses the elements of the Quick_Input_Service.
package platform_ui

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"

IN_QUICK_INPUT_CONTEXT := platform.Raw_Context_Key{key = "inQuickInput", default_value = false, description = "Whether keyboard focus is inside the quick input control"}
QUICK_INPUT_ALIGNMENT_CONTEXT := platform.Raw_Context_Key{key = "quickInputAlignment", default_value = "top", description = "The alignment of the quick input"}
QUICK_INPUT_TYPE_CONTEXT := platform.Raw_Context_Key{key = "quickInputType", description = "The type of the currently visible quick input", type = "string"}
END_OF_QUICK_INPUT_BOX_CONTEXT := platform.Raw_Context_Key{key = "cursorAtEndOfQuickInputBox", default_value = false, description = "Whether the cursor in the quick input is at the end of the input box"}

in_quick_input_context :: proc() -> ^platform.Context_Key_Expression {return platform.context_key_expr_has(IN_QUICK_INPUT_CONTEXT.key)}
end_of_quick_input_box_context :: proc() -> ^platform.Context_Key_Expression {return platform.context_key_expr_has(END_OF_QUICK_INPUT_BOX_CONTEXT.key)}

@(private = "file")
NO_PROMPT_MESSAGE :: "Press 'Enter' to confirm your input or 'Escape' to cancel"

// The common part of Quick_Pick, Input_Box and Quick_Widget. Change the fields in the first group, also while it is visible, and
// then call quick_input_update. That and quick_input_show copy the strings, so they only have to live until then.
Quick_Input :: struct {
	title:              string,
	description:        string,
	step, total_steps:  int, // "1/3" behind the title; 0 = none
	disabled:           bool,
	context_key:        string, // a boolean context key that is true while this input is visible
	busy:               bool, // shows a progress bar
	ignore_focus_out:   bool, // stays open when the focus moves away
	prompt:             string, // below the input; may have links
	validation_message: string, // instead of the prompt
	severity:           base.Severity, // of the validation message; .Ignore = no decoration
	anchor:             base_ui.View_Anchor, // where it shows; nil = at the place of the quick input. Set it before showing
	anchor_position:    Quick_Input_Anchor_Position,
	data:               rawptr, // for the owner

	service:            ^Quick_Input_Service,
	type:               Quick_Input_Type,
	visible:            bool, // read only
	on_did_trigger_button: base.Emitter(^Quick_Input_Button),
	on_will_hide:       base.Emitter(Quick_Input_Hide_Reason),
	on_did_hide:        base.Emitter(Quick_Input_Hide_Reason), // the listener may destroy the input
	on_dispose:         base.Emitter(struct{}),

	using private_state: Quick_Input_State,
}

@(private)
Quick_Input_State :: struct {
	owned:           [5]string, // title, description, context key, prompt, validation message
	buttons:         [dynamic]^Quick_Input_Button,
	buttons_updated: bool,
	message:         string, // owned; what the message element shows
	message_shown:   bool,
	severity_shown:  Maybe(base.Severity),
	visible_store:   base.Disposable_Store,
	busy_timer:      base.Timeout_Timer,
	was_busy:        bool,
	destroyed:       bool,
}

// Takes a copy of a string that the user has set since the last time.
@(private)
own_string :: proc(value, owned: ^string) {
	if raw_data(value^) == raw_data(owned^) && len(value^) == len(owned^) do return
	assign(owned, value^)
	value^ = owned^
}

@(private)
quick_input_init :: proc(q: ^Quick_Input, service: ^Quick_Input_Service, type: Quick_Input_Type) {
	q.service, q.type = service, type
	q.buttons.allocator, q.visible_store.items.allocator = heap(), heap()
}

// Hides it and frees it. The input may be any of the three types. Its listeners may call this.
quick_input_destroy :: proc(q: ^Quick_Input) {
	if q == nil || q.destroyed do return
	q.destroyed = true
	quick_input_hide(q)
	base.fire(&q.on_dispose, struct{}{})
	switch q.type {
	case .Quick_Pick: pick_deinit((^Quick_Pick)(q))
	case .Input_Box: input_box_deinit((^Input_Box)(q))
	case .Quick_Widget: release_node(&(^Quick_Widget)(q).widget_shown)
	}
	base.timeout_timer_cancel(&q.busy_timer)
	base.store_destroy(&q.visible_store)
	for s in q.owned do drop(s)
	drop(q.message)
	delete(q.buttons)
	base.emitter_destroy(&q.on_did_trigger_button)
	base.emitter_destroy(&q.on_will_hide)
	base.emitter_destroy(&q.on_did_hide)
	base.emitter_destroy(&q.on_dispose)
	free_later(q)
}

// The back button of the service goes to the left of the title. The buttons are borrowed until they are replaced.
quick_input_set_buttons :: proc(q: ^Quick_Input, buttons: []^Quick_Input_Button) {
	clear(&q.buttons)
	append(&q.buttons, ..buttons)
	q.buttons_updated = true
	quick_input_update(q)
}

quick_input_show :: proc(q: ^Quick_Input) {
	if q.visible do return
	if q.type == .Quick_Pick do (^Quick_Pick)(q).selection_updated = true
	if q.type == .Input_Box do (^Input_Box)(q).selection_updated = true
	if q.type == .Quick_Widget do (^Quick_Widget)(q).widget_updated = true
	quick_service_show(q.service, q)

	// What the service has reset must be rendered again.
	q.visible = true
	q.message_shown = false
	q.severity_shown = nil
	q.was_busy = false
	if len(q.buttons) > 0 do q.buttons_updated = true
	quick_input_update(q)
}

quick_input_hide :: proc(q: ^Quick_Input) {
	if q.visible do quick_input_service_hide(q.service, .Other)
}

@(private)
quick_input_did_hide :: proc(q: ^Quick_Input, reason: Quick_Input_Hide_Reason) {
	q.visible = false
	base.timeout_timer_cancel(&q.busy_timer)
	base.store_clear(&q.visible_store)
	base.fire(&q.on_did_hide, reason)
}

// Applies the fields.
quick_input_update :: proc(q: ^Quick_Input) {
	own_string(&q.title, &q.owned[0])
	own_string(&q.description, &q.owned[1])
	own_string(&q.context_key, &q.owned[2])
	own_string(&q.prompt, &q.owned[3])
	own_string(&q.validation_message, &q.owned[4])
	switch q.type {
	case .Quick_Pick: pick_update((^Quick_Pick)(q))
	case .Input_Box: input_box_update((^Input_Box)(q))
	case .Quick_Widget: quick_widget_update((^Quick_Widget)(q))
	}
}

@(private = "file")
title_text :: proc(q: ^Quick_Input) -> string { // temp
	steps := ""
	if q.step > 0 do steps = fmt.tprintf("%d/%d", q.step, q.total_steps) if q.total_steps > 0 else fmt.tprint(q.step)
	if q.title != "" && steps != "" do return fmt.tprintf("%s (%s)", q.title, steps)
	return q.title if q.title != "" else steps
}

@(private = "file")
has_title :: proc(q: ^Quick_Input) -> bool {
	if q.title != "" || q.step > 0 do return true
	for b in q.buttons do if b == &q.service.back_button || b.location == .Title do return true
	return false
}

@(private = "file")
update_base :: proc(q: ^Quick_Input, default_message: string) {
	ui := q.service.ui
	title := title_text(q)
	dom.set_text_utf8(ui.title, title if title != "" else "\u00a0")
	dom.set_text_utf8(ui.description1, q.description)
	dom.set_text_utf8(ui.description2, q.description)

	if q.busy && !q.was_busy {
		base.timeout_timer_cancel_and_set(&q.busy_timer, q, proc(data: rawptr) {
			q := (^Quick_Input)(data)
			if !q.visible do return
			base_ui.progress_bar_infinite(q.service.ui.progress_bar)
			dom.remove_attribute(q.service.ui.progress_bar.element, "aria-hidden")
		}, 800)
	} else if !q.busy && q.was_busy {
		base_ui.progress_bar_stop(ui.progress_bar)
		dom.set_attribute(ui.progress_bar.element, "aria-hidden", "true")
		base.timeout_timer_cancel(&q.busy_timer)
	}
	q.was_busy = q.busy

	if q.buttons_updated {
		q.buttons_updated = false
		quick_ui_set_buttons(ui, q.buttons[:])
	}
	q.service.ignore_focus_out = q.ignore_focus_out
	quick_ui_set_enabled(ui, !q.disabled)
	quick_service_set_context_key(q.service, q.context_key)

	message := q.validation_message if q.validation_message != "" else default_message
	if !q.message_shown || q.message != message {
		q.message_shown = true
		assign(&q.message, message)
		base.store_clear(&q.visible_store)
		render_quick_input_description(message, ui.message, q.service, quick_service_open_link, &q.visible_store)
	}
	if q.severity_shown != q.severity {
		q.severity_shown = q.severity
		type := message_type(q.severity)
		if q.severity == .Ignore {
			base_ui.find_input_clear_message(ui.filter)
			dom.style_remove(ui.message, .Color)
			dom.style_remove(ui.message, .Background_Color)
			dom.style_set_property(ui.message, "border", "")
			dom.style_remove(ui.message, .Margin_Bottom)
		} else {
			base_ui.find_input_show_message(ui.filter, {type = type})
			styles := base_ui.input_box_styles_for_type(ui.filter.input_box, type)
			set_style(ui.message, .Color, styles.foreground)
			set_style(ui.message, .Background_Color, styles.background)
			dom.style_set_property(ui.message, "border", fmt.tprintf("1px solid %s", styles.border) if styles.border != "" else "")
			dom.style_set_px(ui.message, .Margin_Bottom, -2)
		}
	}
}

@(private = "file")
message_type :: proc(s: base.Severity) -> base_ui.Input_Message_Type {
	#partial switch s {
	case .Info: return .Info
	case .Warning: return .Warning
	}
	return .Error
}

@(private = "file")
update_input :: proc(ui: ^Quick_Input_Ui, value, placeholder, aria_label: string, selection: Maybe(base_ui.Input_Range), selection_updated: ^bool) {
	box := ui.filter.input_box
	if base_ui.find_input_get_value(ui.filter) != value do base_ui.find_input_set_value(ui.filter, value)
	if selection_updated^ {
		selection_updated^ = false
		base_ui.input_box_select(box, selection)
	}
	if box.placeholder != placeholder do base_ui.input_box_set_placeholder(box, placeholder)
	label := aria_label if aria_label != "" else "input"
	if dom.get_attribute(box.input, "aria-label") != label do dom.set_attribute(box.input, "aria-label", label)
}

// #region Quick pick

Quick_Pick_Accept_Event :: struct {
	in_background: bool, // the pick should stay open
}

// A list of items to choose from. See Quick_Input for how to change it. Make one with quick_pick_create.
Quick_Pick :: struct {
	using input:             Quick_Input, // first field
	placeholder:             string,
	aria_label:              string,
	can_select_many:         bool, // with check boxes
	can_accept_in_background: bool,
	match_on_description:    bool,
	match_on_detail:         bool,
	match_on_label:          bool, // true
	match_mode:              Quick_Pick_Match_Mode,
	sort_by_label:           bool, // true: by the match while there is a filter
	keep_scroll_position:    bool, // when the items change
	item_activation:         Item_Activation, // for the next items
	quick_navigate:          Maybe(Quick_Navigate_Configuration), // borrowed
	hide_input:              bool,
	hide_count_badge:        bool,
	hide_check_all:          bool,
	ok:                      Quick_Input_Ok_Button,
	ok_label:                string, // default: "OK"
	custom_button:           bool,
	custom_label:            string,
	custom_hover:            string,
	custom_button_secondary: bool,
	filter_data:             rawptr,
	filter_value:            proc(data: rawptr, value: string) -> string, // what to filter by; optional

	// Read only
	value:                   string,
	active_items:            [dynamic]^Quick_Pick_Item, // with the focus; at most one
	selected_items:          [dynamic]^Quick_Pick_Item, // the checked ones, or the accepted one

	on_did_change_value:     base.Emitter(string),
	on_will_accept:          base.Emitter(^bool), // set it to true to veto
	on_did_accept:           base.Emitter(Quick_Pick_Accept_Event),
	on_did_custom:           base.Emitter(struct{}),
	on_did_change_active:    base.Emitter([]^Quick_Pick_Item),
	on_did_change_selection: base.Emitter([]^Quick_Pick_Item),
	on_did_trigger_item_button: base.Emitter(Quick_Pick_Item_Button_Event),
	on_did_trigger_separator_button: base.Emitter(Quick_Pick_Item_Button_Event),

	pick_owned:              [5]string,
	set:                     ^Quick_Item_Set,
	items_updated:           bool,
	many_applied:            bool,
	active_updated, active_to_confirm:     bool,
	selected_updated, selected_to_confirm: bool,
	selection:               Maybe(base_ui.Input_Range),
	selection_updated:       bool,
	buffer_focus:            bool,
	buffered_focus:          Maybe([]^Quick_Pick_Item), // temp
}

// Shows nothing yet. Free with quick_input_destroy.
quick_pick_create :: proc(service: ^Quick_Input_Service) -> ^Quick_Pick {
	p := make_new(Quick_Pick)
	quick_input_init(p, service, .Quick_Pick)
	p.match_on_label, p.sort_by_label, p.selection_updated = true, true, true
	p.active_items.allocator, p.selected_items.allocator = heap(), heap()
	return p
}

@(private = "file")
pick_deinit :: proc(p: ^Quick_Pick) {
	if p.set != nil {
		// Items without a `drop` may go away now, so the list cannot show them until its closing animation ends.
		if p.set.drop == nil do for ui in p.service.uis do if ui.list.set == p.set do quick_list_set_items(ui.list, nil)
		quick_item_set_release(p.set)
	}
	drop(p.value)
	for s in p.pick_owned do drop(s)
	delete(p.active_items)
	delete(p.selected_items)
	base.emitter_destroy(&p.on_did_change_value)
	base.emitter_destroy(&p.on_will_accept)
	base.emitter_destroy(&p.on_did_accept)
	base.emitter_destroy(&p.on_did_custom)
	base.emitter_destroy(&p.on_did_change_active)
	base.emitter_destroy(&p.on_did_change_selection)
	base.emitter_destroy(&p.on_did_trigger_item_button)
	base.emitter_destroy(&p.on_did_trigger_separator_button)
}

// Items and separators. The slice is copied; the items are borrowed. With `drop` they must live until it is called with the copy of
// the slice, some time after they were replaced or the pick was destroyed. Without it they must live until quick_input_destroy,
// also those that were replaced before.
quick_pick_set_items :: proc(p: ^Quick_Pick, items: []^Quick_Pick_Item, data: rawptr = nil, drop: proc(data: rawptr, items: []^Quick_Pick_Item) = nil) {
	set := quick_item_set_create(items, data, drop)
	quick_pick_set_item_set(p, set)
	quick_item_set_release(set)
}

// Keeps a reference to the set.
@(private)
quick_pick_set_item_set :: proc(p: ^Quick_Pick, set: ^Quick_Item_Set) {
	old := p.set
	p.set = quick_item_set_retain(set)
	p.items_updated = true
	if old != nil do clear_gone_items(p)
	quick_input_update(p)
	quick_item_set_release(old)
}

// The active and selected items may only point to items of the pick.
@(private = "file")
clear_gone_items :: proc(p: ^Quick_Pick) {
	prune :: proc(list: ^[dynamic]^Quick_Pick_Item, set: ^Quick_Item_Set) {
		#reverse for item, i in list do if !slice.contains(set.items, item) do ordered_remove(list, i)
	}
	prune(&p.active_items, p.set)
	prune(&p.selected_items, p.set)
}

quick_pick_items :: proc(p: ^Quick_Pick) -> []^Quick_Pick_Item {return p.set.items if p.set != nil else nil}

// Takes one item away and keeps the rest as it is.
quick_pick_remove_item :: proc(p: ^Quick_Pick, item: ^Quick_Pick_Item) {
	index, found := slice.linear_search(quick_pick_items(p), item)
	if !found do return
	items := slice.to_dynamic(p.set.items, context.temp_allocator)
	ordered_remove(&items, index)
	active := slice.clone(p.active_items[:], context.temp_allocator)

	Kept :: struct {set: ^Quick_Item_Set}
	kept := make_new(Kept)
	kept.set = quick_item_set_retain(p.set) // the items of the old set stay with it
	keep := p.keep_scroll_position
	p.keep_scroll_position = true
	quick_pick_set_items(p, items[:], kept, proc(data: rawptr, _: []^Quick_Pick_Item) {
		kept := (^Kept)(data)
		quick_item_set_release(kept.set)
		free(kept, heap())
	})
	remaining := make([dynamic]^Quick_Pick_Item, context.temp_allocator)
	for a in active do if a != item do append(&remaining, a)
	quick_pick_set_active_items(p, remaining[:])
	p.keep_scroll_position = keep
}

quick_pick_set_active_items :: proc(p: ^Quick_Pick, items: []^Quick_Pick_Item) {
	set_picks(&p.active_items, items)
	p.active_to_confirm, p.active_updated = true, true
	quick_input_update(p)
}

// With check boxes: the checked items.
quick_pick_set_selected_items :: proc(p: ^Quick_Pick, items: []^Quick_Pick_Item) {
	set_picks(&p.selected_items, items)
	p.selected_to_confirm, p.selected_updated = true, true
	quick_input_update(p)
}

@(private = "file")
set_picks :: proc(list: ^[dynamic]^Quick_Pick_Item, items: []^Quick_Pick_Item) {
	copied := slice.clone(items, context.temp_allocator) // it may be a part of the list
	clear(list)
	append(list, ..copied)
}

quick_pick_set_value :: proc(p: ^Quick_Pick, value: string) {pick_set_value(p, value, false)}

@(private = "file")
pick_set_value :: proc(p: ^Quick_Pick, value: string, from_ui: bool) {
	if p.value == value do return
	assign(&p.value, value)
	if !from_ui do quick_input_update(p)
	if p.visible && quick_list_filter(p.service.ui.list, filter_text(p, p.value)) do select_first(p)
	base.fire(&p.on_did_change_value, p.value)
}

@(private = "file")
filter_text :: proc(p: ^Quick_Pick, value: string) -> string {
	return p.filter_value(p.filter_data, value) if p.filter_value != nil else value
}

// UTF-16 offsets; nil selects all.
quick_pick_set_value_selection :: proc(p: ^Quick_Pick, selection: Maybe(base_ui.Input_Range)) {
	p.selection, p.selection_updated = selection, true
	quick_input_update(p)
}

quick_input_value_selection :: proc(q: ^Quick_Input) -> base_ui.Input_Range {
	return base_ui.input_box_get_selection(q.service.ui.filter.input_box) if q.visible else {}
}

// The modifier keys that were down when the user accepted. None during quick navigation, where they are always down.
quick_pick_key_mods :: proc(p: ^Quick_Pick) -> Key_Mods {
	return {} if p.quick_navigate != nil else p.service.key_mods
}

quick_pick_input_has_focus :: proc(p: ^Quick_Pick) -> bool {
	return p.visible && base_ui.input_box_has_focus(p.service.ui.filter.input_box)
}

quick_pick_focus_on_input :: proc(p: ^Quick_Pick) {if p.visible do base_ui.find_input_focus(p.service.ui.filter)}

quick_pick_focus :: proc(p: ^Quick_Pick, focus: Quick_Pick_Focus) {
	if !p.visible do return
	quick_list_focus(p.service.ui.list, focus)
	// To allow things like space to check/uncheck items
	if p.can_select_many do base_ui.list_dom_focus(p.service.ui.list.list.list)
}

quick_pick_accept :: proc(p: ^Quick_Pick, in_background := false) {
	if in_background && !p.can_accept_in_background do return
	if len(p.active_items) > 0 && !p.can_select_many do select_active(p)
	handle_accept(p, in_background)
}

@(private = "file")
select_active :: proc(p: ^Quick_Pick) {
	set_picks(&p.selected_items, p.active_items[:1])
	p.selected_to_confirm = false
	base.fire(&p.on_did_change_selection, p.selected_items[:])
}

@(private = "file")
handle_accept :: proc(p: ^Quick_Pick, in_background: bool) {
	if p.destroyed do return // by a listener of the selection
	veto := false
	base.fire(&p.on_will_accept, &veto)
	if !veto do base.fire(&p.on_did_accept, Quick_Pick_Accept_Event{in_background})
}

@(private = "file")
select_first :: proc(p: ^Quick_Pick) {
	if !p.can_select_many do quick_list_focus(p.service.ui.list, .First)
}

@(private = "file")
pick_update :: proc(p: ^Quick_Pick) {
	own_string(&p.placeholder, &p.pick_owned[0])
	own_string(&p.aria_label, &p.pick_owned[1])
	own_string(&p.ok_label, &p.pick_owned[2])
	own_string(&p.custom_label, &p.pick_owned[3])
	own_string(&p.custom_hover, &p.pick_owned[4])
	many_changed := p.can_select_many != p.many_applied
	if !p.visible do return
	if many_changed {
		p.many_applied = p.can_select_many
		if !p.items_updated do p.active_updated, p.selected_updated = true, true
	}
	ui := p.service.ui
	list := ui.list.list.list
	scroll_top := base_ui.list_get_scroll_top(list)

	visible := Quick_Ui_Parts{.Visible_Count, .List}
	if has_title(p) do visible += {.Title}
	if p.description != "" do visible += {.Description}
	if p.can_select_many {
		visible += {.Check_Boxes}
		if !p.hide_check_all do visible += {.Check_All}
		if !p.hide_count_badge do visible += {.Count}
	}
	if !p.hide_input do visible += {.Input_Box}
	if !p.hide_input || p.description != "" do visible += {.Progress_Bar}
	if p.ok == .Shown || p.ok == .Default && p.can_select_many do visible += {.Ok}
	if p.validation_message != "" || p.prompt != "" do visible += {.Message}
	if p.custom_button do visible += {.Custom_Button}
	quick_ui_set_visible_parts(ui, visible)
	update_base(p, p.prompt)

	aria_label := p.aria_label
	if aria_label == "" {
		if .Input_Box in visible do aria_label = p.placeholder
		if p.title != "" do aria_label = fmt.tprintf("%s - %s", aria_label, p.title) if aria_label != "" else p.title
		if aria_label == "" && .Input_Box in visible do aria_label = "Type to narrow down results."
	}
	update_input(ui, p.value, p.placeholder, aria_label, p.selection, &p.selection_updated)
	if list.aria_label != aria_label do base_ui.list_set_aria_label(list, aria_label)

	l := ui.list
	l.match_on_description, l.match_on_detail, l.match_on_label = p.match_on_description, p.match_on_detail, p.match_on_label
	l.match_mode, l.sort_by_label = p.match_mode, p.sort_by_label
	if p.items_updated || many_changed {
		items_updated := p.items_updated
		p.items_updated = false
		p.buffer_focus = true
		quick_list_set_items(l, p.set)
		// The list needs a focused item, so that space can check it.
		l.should_loop = !p.can_select_many
		quick_list_filter(l, filter_text(p, p.value))
		if items_updated {
			activation := p.item_activation
			p.item_activation = .First // only valid once
			switch activation {
			case .None:
			case .Second: quick_list_focus(l, .Second)
			case .Last: quick_list_focus(l, .Last)
			case .First: select_first(p)
			}
		}
		p.buffer_focus = false
		if focused, ok := p.buffered_focus.?; ok {
			p.buffered_focus = nil
			active_changed(p, focused)
			if !p.visible do return // a listener has hidden it
		}
	}
	if p.active_updated {
		p.active_updated = false
		quick_list_set_focused_items(l, slice.clone(p.active_items[:], context.temp_allocator))
		p.active_to_confirm = false
	}
	if p.selected_updated {
		p.selected_updated = false
		items := slice.clone(p.selected_items[:], context.temp_allocator)
		if p.can_select_many do quick_list_set_checked_items(l, items)
		else do quick_list_set_selected_items(l, items)
		p.selected_to_confirm = false
	}
	if !p.visible do return
	base_ui.button_set_label(ui.ok, p.ok_label if p.ok_label != "" else "OK")
	base_ui.button_set_label(ui.custom_button, p.custom_label)
	base_ui.button_set_title(ui.custom_button, p.custom_hover)
	base_ui.button_set_secondary(ui.custom_button, p.custom_button_secondary)
	if p.hide_input {
		// The list gets the keys then.
		base_ui.list_dom_focus(list)
		if p.can_select_many do quick_list_focus(l, .First)
	}
	if p.keep_scroll_position do base_ui.list_set_scroll_top(list, scroll_top)
}

// Events of the list and the elements around it, while the pick is visible.

@(private = "file")
visible_pick :: proc(s: ^Quick_Input_Service) -> ^Quick_Pick {
	return (^Quick_Pick)(s.current) if s.current != nil && s.current.visible && s.current.type == .Quick_Pick else nil
}

@(private)
quick_pick_on_focus :: proc(s: ^Quick_Input_Service, items: []^Quick_Pick_Item) {
	p := visible_pick(s)
	if p == nil do return
	if p.buffer_focus do p.buffered_focus = items // only the last one counts
	else do active_changed(p, items)
}

@(private = "file")
active_changed :: proc(p: ^Quick_Pick, items: []^Quick_Pick_Item) {
	if p.active_updated do return // expect another event
	if !p.active_to_confirm && slice.equal(items, p.active_items[:]) do return
	set_picks(&p.active_items, items)
	p.active_to_confirm = false
	base.fire(&p.on_did_change_active, p.active_items[:])
}

@(private)
quick_pick_on_selection :: proc(s: ^Quick_Input_Service, e: Quick_List_Selection_Event) {
	p := visible_pick(s)
	if p == nil || p.selected_updated do return // or expect another event
	if p.can_select_many {
		not_pickable := false
		for item in e.items do if item.not_pickable do not_pickable = true
		if !not_pickable {
			if len(e.items) > 0 do quick_list_set_selected_items(s.ui.list, nil)
			return
		}
	}
	if !p.selected_to_confirm && slice.equal(e.items, p.selected_items[:]) do return
	set_picks(&p.selected_items, e.items)
	p.selected_to_confirm = false
	base.fire(&p.on_did_change_selection, p.selected_items[:])
	if len(e.items) > 0 do handle_accept(p, e.browser_event != nil && e.browser_event.button == 1) // the middle button
}

@(private)
quick_pick_on_checked :: proc(s: ^Quick_Input_Service, items: []^Quick_Pick_Item) {
	p := visible_pick(s)
	if p == nil || !p.can_select_many || p.selected_updated do return
	if !p.selected_to_confirm && slice.equal(items, p.selected_items[:]) do return
	set_picks(&p.selected_items, items)
	p.selected_to_confirm = false
	base.fire(&p.on_did_change_selection, p.selected_items[:])
}

@(private)
quick_pick_on_button :: proc(s: ^Quick_Input_Service, e: Quick_Pick_Item_Button_Event, of_separator: bool) {
	p := visible_pick(s)
	if p != nil do base.fire(&p.on_did_trigger_separator_button if of_separator else &p.on_did_trigger_item_button, e)
}

@(private)
quick_input_on_value :: proc(s: ^Quick_Input_Service, value: string) {
	if s.current == nil || !s.current.visible do return
	#partial switch s.current.type {
	case .Quick_Pick: pick_set_value((^Quick_Pick)(s.current), value, true)
	case .Input_Box:
		b := (^Input_Box)(s.current)
		if b.value == value do return
		assign(&b.value, value)
		base.fire(&b.on_did_change_value, b.value)
	}
}

@(private)
quick_input_on_accept :: proc(s: ^Quick_Input_Service) {
	if s.current == nil || !s.current.visible do return
	#partial switch s.current.type {
	case .Quick_Pick:
		p := (^Quick_Pick)(s.current)
		if p.can_select_many {
			// Without a checked item there may never have been an event about the selection.
			if len(quick_list_checked_items(s.ui.list)) == 0 {
				clear(&p.selected_items)
				p.selected_to_confirm = false
				base.fire(&p.on_did_change_selection, nil)
			}
		} else if len(p.active_items) > 0 {
			select_active(p)
		}
		handle_accept(p, false)
	case .Input_Box: base.fire(&(^Input_Box)(s.current).on_did_accept, struct{}{})
	}
}

@(private)
quick_pick_on_custom :: proc(s: ^Quick_Input_Service) {
	if p := visible_pick(s); p != nil do base.fire(&p.on_did_custom, struct{}{})
}

// Accepts the active item when a modifier key of the keybinding that opened the pick is let go.
@(private)
quick_pick_on_key_up :: proc(s: ^Quick_Input_Service, e: ^dom.Event) {
	p := visible_pick(s)
	if p == nil || p.can_select_many do return
	quick_navigate, ok := p.quick_navigate.?
	if !ok do return
	k := base_ui.standard_keyboard_event(e)
	for binding in quick_navigate.keybindings {
		chords := binding.get_chords(binding.data, context.temp_allocator)
		if len(chords) != 1 do continue
		chord := chords[0]
		released := false
		#partial switch k.key_code {
		// Shift navigates back while another modifier key is down.
		case .Shift: released = chord.shift_key && !k.ctrl_key && !k.alt_key && !k.meta_key
		case .Alt: released = chord.alt_key
		case .Ctrl: released = chord.ctrl_key
		case .Meta: released = chord.meta_key
		}
		if !released do continue
		// Only valid once, also if the pick stays open because there was no active item
		p.quick_navigate = nil
		if len(p.active_items) > 0 {
			select_active(p)
			handle_accept(p, false)
		}
		return
	}
}

// #endregion

// #region Input box

// Asks for a text. See Quick_Input for how to change it. Make one with input_box_create.
Input_Box :: struct {
	using input:         Quick_Input, // first field
	placeholder:         string,
	aria_label:          string,
	password:            bool,

	value:               string, // read only
	on_did_change_value: base.Emitter(string), // by the user
	on_did_accept:       base.Emitter(struct{}),

	box_owned:           [2]string,
	selection:           Maybe(base_ui.Input_Range),
	selection_updated:   bool,
}

// Shows nothing yet. Free with quick_input_destroy.
input_box_create :: proc(service: ^Quick_Input_Service) -> ^Input_Box {
	b := make_new(Input_Box)
	quick_input_init(b, service, .Input_Box)
	b.selection_updated = true
	return b
}

@(private = "file")
input_box_deinit :: proc(b: ^Input_Box) {
	drop(b.value)
	for s in b.box_owned do drop(s)
	base.emitter_destroy(&b.on_did_change_value)
	base.emitter_destroy(&b.on_did_accept)
}

input_box_set_value :: proc(b: ^Input_Box, value: string) {
	assign(&b.value, value)
	quick_input_update(b)
}

// UTF-16 offsets; nil selects all.
input_box_set_value_selection :: proc(b: ^Input_Box, selection: Maybe(base_ui.Input_Range)) {
	b.selection, b.selection_updated = selection, true
	quick_input_update(b)
}

input_box_accept :: proc(b: ^Input_Box) {base.fire(&b.on_did_accept, struct{}{})}

@(private = "file")
input_box_update :: proc(b: ^Input_Box) {
	own_string(&b.placeholder, &b.box_owned[0])
	own_string(&b.aria_label, &b.box_owned[1])
	if !b.visible do return
	ui := b.service.ui
	visible := Quick_Ui_Parts{.Input_Box, .Message, .Progress_Bar}
	if has_title(b) do visible += {.Title}
	if b.description != "" || b.step > 0 do visible += {.Description}
	quick_ui_set_visible_parts(ui, visible)
	update_base(b, fmt.tprintf("%s (Press 'Enter' to confirm or 'Escape' to cancel)", b.prompt) if b.prompt != "" else NO_PROMPT_MESSAGE)

	aria_label := b.aria_label
	if aria_label == "" {
		aria_label = b.placeholder
		if b.title != "" do aria_label = fmt.tprintf("%s - %s", b.placeholder, b.title) if b.placeholder != "" else b.title
	}
	update_input(ui, b.value, b.placeholder, aria_label, b.selection, &b.selection_updated)
	quick_ui_set_password(ui, b.password)
}

// #endregion

// Shows an element of the user. Make one with quick_widget_create.
Quick_Widget :: struct {
	using input:    Quick_Input, // first field
	widget_shown:   ^dom.Element, // retained
	widget_updated: bool,
}

// Shows nothing yet. Free with quick_input_destroy.
quick_widget_create :: proc(service: ^Quick_Input_Service) -> ^Quick_Widget {
	w := make_new(Quick_Widget)
	quick_input_init(w, service, .Quick_Widget)
	return w
}

// The element belongs to the document of the active window. It is kept until it is replaced or the input is destroyed; use
// dom.node_retain to keep it longer.
quick_widget_set_widget :: proc(w: ^Quick_Widget, widget: ^dom.Element) {
	if w.widget_shown == widget do return
	old := w.widget_shown
	w.widget_shown = dom.node_retain(widget) if widget != nil else nil
	w.widget_updated = true
	release_node(&old)
	quick_input_update(w)
}

@(private = "file")
quick_widget_update :: proc(w: ^Quick_Widget) {
	if !w.visible do return
	ui := w.service.ui
	visible: Quick_Ui_Parts
	if has_title(w) do visible += {.Title}
	if w.description != "" || w.step > 0 do visible += {.Description}
	quick_ui_set_visible_parts(ui, visible)
	if w.widget_updated {
		w.widget_updated = false
		if w.widget_shown != nil do dom.append_child(ui.widget, w.widget_shown)
	}
	update_base(w, NO_PROMPT_MESSAGE)
}

// The hover delegate of the quick input.
@(private)
quick_input_hover_delegate_create :: proc(services: ^platform.Services) -> ^Workbench_Hover_Delegate {
	return workbench_hover_delegate_create(services, .Mouse, {override = proc(_: rawptr, options: ^base_ui.Hover_Options, _: bool) {
		text: string
		switch c in options.content {
		case string: text = c
		case base.Markdown_String: text = c.value
		case ^dom.Element: text = utf8(dom.text_content(c, context.temp_allocator))
		}
		options.persistence = {hide_on_key_down = false}
		// Only show the hover hint if the content is of a decent size
		options.appearance = {show_hover_hint = strings.contains(text, "\n"), skip_fade_in_animation = true, show_pointer = options.appearance.show_pointer}
	}})
}
