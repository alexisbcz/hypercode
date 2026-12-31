// Ported from vscode/src/vs/platform/quickinput/browser/quickInputController.ts (MIT)
// pick() and input(): ask one question and get the answer as a promise.
package platform_ui

import "core:slice"
import "core:strings"
import "hc:base"
import "hc:base_ui"

// `items` lives as long as the promise that delivers this struct.
Quick_Pick_Result :: struct {
	accepted: bool, // else the user cancelled
	items:    []^Quick_Pick_Item, // one, or all that are checked
	holder:   ^Quick_Item_Set,
}

@(private)
quick_pick_result_create :: proc(p: ^Quick_Pick, items: []^Quick_Pick_Item) -> Quick_Pick_Result {
	return {accepted = true, items = slice.clone(items, heap()), holder = quick_item_set_retain(p.set)}
}

@(private)
quick_pick_result_destroy :: proc(r: Quick_Pick_Result) {
	delete(r.items, heap())
	quick_item_set_release(r.holder)
}

// Everything is borrowed for the call, but `data` must live until the promise settles.
Quick_Pick_Options :: struct {
	title:                string,
	value:                string, // the first filter
	placeholder:          string,
	prompt:               string,
	can_pick_many:        bool,
	ignore_focus_lost:    bool,
	match_on_description: bool,
	match_on_detail:      bool,
	match_on_label:       Maybe(bool), // true
	sort_by_label:        Maybe(bool), // true
	hide_input:           bool,
	context_key:          string,
	quick_navigate:       Maybe(Quick_Navigate_Configuration), // borrowed until the promise settles
	anchor:               base_ui.View_Anchor,
	anchor_position:      Quick_Input_Anchor_Position,
	active_item:          ^base.Promise(^Quick_Pick_Item), // optional
	data:                 rawptr, // for the callbacks, which are optional
	on_key_mods:          proc(data: rawptr, key_mods: Key_Mods), // just before the promise settles
	on_did_focus:         proc(data: rawptr, item: ^Quick_Pick_Item),
	// quick_pick_remove_item(pick, e.item) takes the item away.
	on_did_trigger_item_button: proc(data: rawptr, pick: ^Quick_Pick, e: Quick_Pick_Item_Button_Event),
	on_did_trigger_separator_button: proc(data: rawptr, e: Quick_Pick_Item_Button_Event),
}

@(private = "file")
Pick_Session :: struct {
	pick:        ^Quick_Pick,
	options:     Quick_Pick_Options, // only the callbacks and active_item, which is retained
	picks:       ^base.Promise([]^Quick_Pick_Item), // retained
	result:      ^base.Promise(Quick_Pick_Result),
	active_item: ^Quick_Pick_Item,
	store:       base.Disposable_Store,
}

// Copies of items with their id, texts and `data`, owned by the promise: for quick_input_service_pick.
quick_pick_items_promise :: proc(items: []Quick_Pick_Item) -> ^base.Promise([]^Quick_Pick_Item) {
	list := make([]^Quick_Pick_Item, len(items), heap())
	for item, i in items {
		copied := make_new(Quick_Pick_Item)
		copied.type, copied.data = item.type, item.data
		copied.ignore_icons, copied.picked, copied.always_show = item.ignore_icons, item.picked, item.always_show
		copied.id = strings.clone(item.id, heap())
		copied.label = base.text_clone_utf16(item.label, heap())
		copied.description = base.text_clone_utf16(item.description, heap())
		copied.detail = base.text_clone_utf16(item.detail, heap())
		list[i] = copied
	}
	return base.promise_resolved(list, proc(list: []^Quick_Pick_Item) {
		for item in list {
			delete(item.id, heap())
			base.text_delete_utf16(item.label, heap())
			base.text_delete_utf16(item.description, heap())
			base.text_delete_utf16(item.detail, heap())
			free(item, heap())
		}
		delete(list, heap())
	})
}

// Shows the pick at once and the items when `picks` has resolved. A rejection of `picks` is passed on. The items must live as long as the
// promise that delivers them, or, when that promise owns nothing, until the result is delivered.
quick_input_service_pick :: proc(
	s: ^Quick_Input_Service,
	picks: ^base.Promise([]^Quick_Pick_Item),
	options := Quick_Pick_Options{},
	token: base.Cancellation_Token = nil,
) -> ^base.Promise(Quick_Pick_Result) {
	if base.cancellation_token_is_cancellation_requested(token) do return base.promise_resolved(Quick_Pick_Result{})
	o := options
	p := quick_pick_create(s)
	session := make_new(Pick_Session)
	session.pick, session.options = p, o
	session.picks = base.promise_retain(picks)
	if o.active_item != nil do base.promise_retain(o.active_item)
	session.result = base.promise_create(Quick_Pick_Result, quick_pick_result_destroy)
	session.store.items.allocator = heap()

	base.subscribe(&p.on_did_accept, session, proc(data: rawptr, _: Quick_Pick_Accept_Event) {
		session := (^Pick_Session)(data)
		p := session.pick
		if p.can_select_many do finish_pick(session, p.selected_items[:])
		else if len(p.active_items) > 0 do finish_pick(session, p.active_items[:1])
	})
	base.subscribe(&p.on_did_change_active, session, proc(data: rawptr, items: []^Quick_Pick_Item) {
		o := &(^Pick_Session)(data).options
		if len(items) > 0 && o.on_did_focus != nil do o.on_did_focus(o.data, items[0])
	})
	base.subscribe(&p.on_did_change_selection, session, proc(data: rawptr, items: []^Quick_Pick_Item) {
		session := (^Pick_Session)(data)
		if !session.pick.can_select_many && len(items) > 0 do finish_pick(session, items[:1])
	})
	base.subscribe(&p.on_did_trigger_item_button, session, proc(data: rawptr, e: Quick_Pick_Item_Button_Event) {
		session := (^Pick_Session)(data)
		if session.options.on_did_trigger_item_button != nil do session.options.on_did_trigger_item_button(session.options.data, session.pick, e)
	})
	base.subscribe(&p.on_did_trigger_separator_button, session, proc(data: rawptr, e: Quick_Pick_Item_Button_Event) {
		o := &(^Pick_Session)(data).options
		if o.on_did_trigger_separator_button != nil do o.on_did_trigger_separator_button(o.data, e)
	})
	base.subscribe(&p.on_did_change_value, session, proc(data: rawptr, value: string) {
		session := (^Pick_Session)(data)
		active := session.pick.active_items[:]
		if session.active_item == nil || value != "" || len(active) == 1 && active[0] == session.active_item do return
		if slice.contains(quick_pick_items(session.pick), session.active_item) do quick_pick_set_active_items(session.pick, {session.active_item})
	})
	base.store_add(&session.store, base.cancellation_token_on_cancellation_requested(token, session, proc(data: rawptr, _: struct{}) {
		quick_input_hide((^Pick_Session)(data).pick)
	}))
	base.subscribe(&p.on_did_hide, session, proc(data: rawptr, _: Quick_Input_Hide_Reason) {
		session := (^Pick_Session)(data)
		settle_pick(session, {})
		base.store_destroy(&session.store)
		quick_input_destroy(session.pick)
		base.promise_release(session.picks)
		if session.options.active_item != nil do base.promise_release(session.options.active_item)
		base.promise_release(session.result)
		free_later(session)
	})

	p.title, p.placeholder, p.prompt, p.context_key = o.title, o.placeholder, o.prompt, o.context_key
	p.can_select_many, p.ignore_focus_out = o.can_pick_many, o.ignore_focus_lost
	p.match_on_description, p.match_on_detail = o.match_on_description, o.match_on_detail
	p.match_on_label, p.sort_by_label = o.match_on_label.? or_else true, o.sort_by_label.? or_else true
	p.quick_navigate, p.hide_input = o.quick_navigate, o.hide_input
	p.anchor, p.anchor_position = o.anchor, o.anchor_position
	p.busy = true
	quick_pick_set_value(p, o.value)

	base.store_add(&session.store, base.promise_then(picks, session, proc(data: rawptr, items: []^Quick_Pick_Item, err: base.Error) {
		session := (^Pick_Session)(data)
		if err != nil {
			base.promise_reject(session.result, err)
			quick_input_hide(session.pick)
			return
		}
		if session.options.active_item == nil {
			show_picks(session)
			return
		}
		base.store_add(&session.store, base.promise_then(session.options.active_item, session, proc(data: rawptr, item: ^Quick_Pick_Item, _: base.Error) {
			session := (^Pick_Session)(data)
			session.active_item = item
			show_picks(session)
		}))
	}))
	result := base.promise_retain(session.result)
	quick_input_show(p)
	return result
}

@(private = "file")
show_picks :: proc(session: ^Pick_Session) {
	p := session.pick
	p.busy = false
	items := session.picks.value
	if session.picks.destroy_value == nil do quick_pick_set_items(p, items) // gone from the list as soon as the pick is
	else do quick_pick_set_items(p, items, base.promise_retain(session.picks), proc(data: rawptr, _: []^Quick_Pick_Item) {
		base.promise_release((^base.Promise([]^Quick_Pick_Item))(data))
	})
	if p.can_select_many {
		picked := make([dynamic]^Quick_Pick_Item, context.temp_allocator)
		for item in items do if item.type != .Separator && item.picked do append(&picked, item)
		quick_pick_set_selected_items(p, picked[:])
	}
	if session.active_item != nil do quick_pick_set_active_items(p, {session.active_item})
}

@(private = "file")
settle_pick :: proc(session: ^Pick_Session, result: Quick_Pick_Result) {
	if base.promise_is_settled(session.result) do return
	o := &session.options
	if o.on_key_mods != nil do o.on_key_mods(o.data, quick_pick_key_mods(session.pick))
	base.promise_resolve(session.result, result)
}

@(private = "file")
finish_pick :: proc(session: ^Pick_Session, items: []^Quick_Pick_Item) {
	if !base.promise_is_settled(session.result) do settle_pick(session, quick_pick_result_create(session.pick, items))
	quick_input_hide(session.pick)
}

// ---------------------------------------------------------------------------------------------------------------------

// Borrowed from its promise.
Quick_Input_Validation :: struct {
	content:  string, // "" = valid
	severity: base.Severity, // only .Error keeps the user from accepting
}

// Everything is borrowed for the call, but `data` must live until the promise settles.
Quick_Input_Options :: struct {
	title:             string,
	value:             string,
	value_selection:   Maybe(base_ui.Input_Range), // default: all
	placeholder:       string,
	prompt:            string,
	password:          bool,
	ignore_focus_lost: bool,
	anchor:            base_ui.View_Anchor,
	anchor_position:   Quick_Input_Anchor_Position,
	data:              rawptr,
	// Called when the user pauses and before accepting. Returns a promise reference; optional.
	validate:          proc(data: rawptr, value: string) -> ^base.Promise(Quick_Input_Validation),
}

@(private = "file")
Input_Session :: struct {
	box:        ^Input_Box,
	data:       rawptr,
	validate:   proc(data: rawptr, value: string) -> ^base.Promise(Quick_Input_Validation),
	result:     ^base.Promise(Maybe(string)),
	validation: ^base.Promise(Quick_Input_Validation), // for `value`
	value:      string, // owned
	debounce:   base.Timeout_Timer,
	store:      base.Disposable_Store,
}

@(private = "file")
Input_Check :: struct {
	session: ^Input_Session,
	value:   string, // owned
	accept:  bool,
}

// Resolves to the text, or nil if the user cancelled.
quick_input_service_input :: proc(s: ^Quick_Input_Service, options := Quick_Input_Options{}, token: base.Cancellation_Token = nil) -> ^base.Promise(Maybe(string)) {
	if base.cancellation_token_is_cancellation_requested(token) do return base.promise_resolved(Maybe(string)(nil))
	o := options
	b := input_box_create(s)
	session := make_new(Input_Session)
	session.box, session.data, session.validate = b, o.data, o.validate
	session.store.items.allocator = heap()
	session.result = base.promise_create(Maybe(string), proc(value: Maybe(string)) {drop(value.? or_else "")})
	start_validation(session, o.value)

	base.subscribe(&b.on_did_change_value, session, proc(data: rawptr, _: string) {
		session := (^Input_Session)(data)
		base.timeout_timer_cancel_and_set(&session.debounce, session, proc(data: rawptr) {
			session := (^Input_Session)(data)
			check_input(session, false)
		}, 100)
	})
	base.subscribe(&b.on_did_accept, session, proc(data: rawptr, _: struct{}) {check_input((^Input_Session)(data), true)})
	base.store_add(&session.store, base.cancellation_token_on_cancellation_requested(token, session, proc(data: rawptr, _: struct{}) {
		quick_input_hide((^Input_Session)(data).box)
	}))
	base.subscribe(&b.on_did_hide, session, proc(data: rawptr, _: Quick_Input_Hide_Reason) {
		session := (^Input_Session)(data)
		base.promise_resolve(session.result, Maybe(string)(nil)) // unless the user has accepted
		base.timeout_timer_cancel(&session.debounce)
		base.store_destroy(&session.store)
		quick_input_destroy(session.box)
		base.promise_release(session.validation)
		base.promise_release(session.result)
		drop(session.value)
		free_later(session)
	})

	b.title, b.prompt, b.placeholder = o.title, o.prompt, o.placeholder
	b.password, b.ignore_focus_out = o.password, o.ignore_focus_lost
	b.anchor, b.anchor_position = o.anchor, o.anchor_position
	b.selection = o.value_selection
	input_box_set_value(b, o.value)
	result := base.promise_retain(session.result)
	quick_input_show(b)
	return result
}

@(private = "file")
start_validation :: proc(session: ^Input_Session, value: string) {
	if session.validation != nil do base.promise_release(session.validation)
	assign(&session.value, value)
	session.validation = session.validate(session.data, session.value) if session.validate != nil else nil
	if session.validation == nil do session.validation = base.promise_resolved(Quick_Input_Validation{})
}

@(private = "file")
check_input :: proc(session: ^Input_Session, accept: bool) {
	if session.box.value != session.value do start_validation(session, session.box.value)
	check := make_new(Input_Check)
	check^ = {session, clone(session.value), accept}
	end :: proc(data: rawptr) {
		check := (^Input_Check)(data)
		drop(check.value)
		free(check, heap())
	}
	base.store_add(&session.store, base.promise_then(session.validation, check, proc(data: rawptr, result: Quick_Input_Validation, err: base.Error) {
		check := (^Input_Check)(data)
		defer end(check)
		if err != nil do return
		session := check.session
		invalid := result.content != "" && result.severity == .Error
		if check.accept && !invalid {
			base.promise_resolve(session.result, Maybe(string)(clone(check.value)))
			quick_input_hide(session.box)
		} else if check.value == session.value {
			session.box.validation_message = result.content
			session.box.severity = result.severity if result.content != "" else .Ignore
			quick_input_update(session.box)
		}
	}, end))
}
