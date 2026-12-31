// Ported from vscode/src/vs/platform/quickinput/browser/pickerQuickAccess.ts (MIT)
// A quick access provider that fills the picker with its own results whenever the user types.
package platform_ui

import "core:slice"
import "hc:base"

Trigger_Action :: enum u8 {
	No_Action,
	Close_Picker,
	Refresh_Picker, // ask for the picks again
	Remove_Item,
}

Trigger_Result :: union #no_nil {
	Trigger_Action,
	^base.Promise(Trigger_Action), // a reference for the caller
}

// The items and separators of a Picker_Quick_Access_Provider are all of this type. The callbacks are optional.
Quick_Access_Item :: struct {
	using item: Quick_Pick_Item, // first field
	// Runs the item. The picker has closed by then, unless it was accepted in the background.
	accept:     proc(item: ^Quick_Access_Item, key_mods: Key_Mods, e: Quick_Pick_Accept_Event),
	// Runs instead of `accept` when modifier keys are down, and leaves the picker open.
	attach:     proc(item: ^Quick_Access_Item, key_mods: Key_Mods, e: Quick_Pick_Accept_Event),
	// A button was clicked.
	trigger:    proc(item: ^Quick_Access_Item, button_index: int, key_mods: Key_Mods) -> Trigger_Result,
}

// The slice is copied. The items live until `drop`, or as long as the provider.
Picks :: struct {
	items:  []^Quick_Pick_Item, // each a Quick_Access_Item
	active: ^Quick_Pick_Item, // optional
	data:   rawptr,
	drop:   proc(data: rawptr, items: []^Quick_Pick_Item),
}

// Some picks at once, more later.
Fast_And_Slow_Picks :: struct {
	picks:            Picks,
	additional_picks: ^base.Promise(Picks), // a reference for the caller, who takes over the picks
	// How long to wait with `picks` for the others, in milliseconds. It reduces flicker.
	merge_delay:      Maybe(f64),
}

Picks_Answer :: union {
	Picks,
	Fast_And_Slow_Picks,
}

// nil: the picks stay as they are.
Picks_Result :: union {
	Picks,
	Fast_And_Slow_Picks,
	^base.Promise(Picks_Answer), // a reference for the caller, who takes over the picks
}

Picker_Quick_Access_Options :: struct {
	can_accept_in_background:     bool,
	no_results_pick:              proc(p: ^Picker_Quick_Access_Provider, filter: string) -> Picks, // optional
	should_skip_trim_pick_filter: bool,
}

// Embed it as the first field and pass it to picker_quick_access_provider.
Picker_Quick_Access_Provider :: struct {
	prefix:    string,
	options:   Picker_Quick_Access_Options,
	// Filters and sorts by itself. What `store` holds goes away with the next filter or when the picker closes. Check the token after
	// everything that takes time; keep it with base.cancellation_token_retain.
	get_picks: proc(p: ^Picker_Quick_Access_Provider, filter: string, store: ^base.Disposable_Store, token: base.Cancellation_Token, options: ^Quick_Access_Run_Options) -> Picks_Result,
}

// The provider for a Quick_Access_Descriptor. `dispose` gets `p`.
picker_quick_access_provider :: proc(p: ^Picker_Quick_Access_Provider, dispose: proc(data: rawptr) = nil, default_filter: proc(data: rawptr) -> Quick_Access_Default_Filter = nil) -> Quick_Access_Provider {
	return {data = p, provide = provide, dispose = dispose, default_filter = default_filter}
}

@(private = "file")
Session :: struct {
	provider: ^Picker_Quick_Access_Provider,
	picker:   ^Quick_Pick,
	token:    base.Cancellation_Token, // retained
	options:  ^Quick_Access_Run_Options,
	run:      ^Run,
	store:    base.Disposable_Store,
}

// The picks for one filter
@(private = "file")
Run :: struct {
	refs:         int, // the session and each promise that is waited for
	session:      ^Session, // nil when the run is over
	source:       ^base.Cancellation_Token_Source,
	store:        base.Disposable_Store,
	filter:       string, // owned
	fast:         ^Quick_Item_Set, // or nil
	fast_active:  ^Quick_Pick_Item,
	fast_applied: bool,
	slow_applied: bool,
	merge_timer:  base.Timeout_Timer,
}

@(private = "file")
provide :: proc(data: rawptr, picker: ^Quick_Pick, token: base.Cancellation_Token, options: ^Quick_Access_Run_Options) -> base.Disposable {
	s := make_new(Session)
	s.provider, s.picker, s.options = (^Picker_Quick_Access_Provider)(data), picker, options
	s.token = base.cancellation_token_retain(token)
	s.store.items.allocator = heap()
	picker.can_accept_in_background = s.provider.options.can_accept_in_background
	// We control the results.
	picker.match_on_label, picker.match_on_description, picker.match_on_detail, picker.sort_by_label = false, false, false, false
	base.store_add(&s.store, base.subscribe(&picker.on_did_change_value, s, proc(data: rawptr, _: string) {update_items((^Session)(data))}))
	update_items(s)
	base.store_add(&s.store, base.subscribe(&picker.on_did_accept, s, on_accept))
	base.store_add(&s.store, base.subscribe(&picker.on_did_trigger_item_button, s, on_button))
	base.store_add(&s.store, base.subscribe(&picker.on_did_trigger_separator_button, s, on_button))
	return base.to_disposable(s, proc(data: rawptr) {
		s := (^Session)(data)
		base.store_destroy(&s.store)
		end_run(s, false)
		base.cancellation_token_release(s.token)
		free_later(s)
	})
}

// #region Picks

@(private = "file")
end_run :: proc(s: ^Session, cancel: bool) {
	r := s.run
	if r == nil do return
	s.run = nil
	if cancel do base.cancellation_token_source_cancel(r.source)
	r.session = nil
	base.timeout_timer_cancel(&r.merge_timer)
	base.store_destroy(&r.store)
	base.cancellation_token_source_destroy(r.source)
	r.source = nil
	release_run(r)
}

@(private = "file")
release_run :: proc(r: ^Run) {
	r.refs -= 1
	if r.refs > 0 do return
	quick_item_set_release(r.fast)
	drop(r.filter)
	free_later(r)
}

@(private = "file")
is_over :: proc(r: ^Run) -> bool {
	return r.session == nil || base.cancellation_token_is_cancellation_requested(base.cancellation_token_source_token(r.source))
}

@(private = "file")
set_busy :: proc(s: ^Session, busy: bool) {
	if s.picker.busy == busy do return
	s.picker.busy = busy
	quick_input_update(s.picker)
}

@(private = "file")
update_items :: proc(s: ^Session) {
	end_run(s, true)
	set_busy(s, false)
	filter := s.picker.value[min(len(s.provider.prefix), len(s.picker.value)):]
	if !s.provider.options.should_skip_trim_pick_filter do filter = base.text_trim(filter)
	r := make_new(Run)
	r.refs, r.session, r.filter = 1, s, clone(filter)
	r.store.items.allocator = heap()
	r.source = base.cancellation_token_source_create(s.token)
	s.run = r

	result := s.provider.get_picks(s.provider, r.filter, &r.store, base.cancellation_token_source_token(r.source), s.options)
	switch v in result {
	case Picks: apply_all(r, v)
	case Fast_And_Slow_Picks: apply_fast_and_slow(r, v)
	case ^base.Promise(Picks_Answer):
		set_busy(s, true)
		r.refs += 1
		base.promise_then(v, r, proc(data: rawptr, answer: Picks_Answer, err: base.Error) {
			r := (^Run)(data)
			if err != nil {
				picks_failed(r, err)
			} else {
				switch a in answer {
				case Picks: apply_all(r, a)
				case Fast_And_Slow_Picks: apply_fast_and_slow(r, a)
				}
				if _, more := answer.(Fast_And_Slow_Picks); !more && !is_over(r) do set_busy(r.session, false)
			}
			release_run(r)
		}, proc(data: rawptr) {release_run((^Run)(data))})
		base.promise_release(v)
	}
}

@(private = "file")
picks_failed :: proc(r: ^Run, err: base.Error) {
	if !is_over(r) do set_busy(r.session, false)
	if !base.is_cancellation_error(err) do base.on_unexpected_error(err)
}

@(private = "file")
to_set :: proc(p: Picks) -> ^Quick_Item_Set {return quick_item_set_create(p.items, p.data, p.drop)}

@(private = "file")
apply_all :: proc(r: ^Run, picks: Picks) {
	set := to_set(picks)
	apply(r, set, picks.active, false)
	quick_item_set_release(set)
}

@(private = "file")
apply :: proc(r: ^Run, set: ^Quick_Item_Set, active: ^Quick_Pick_Item, skip_empty: bool) -> bool {
	if is_over(r) do return false
	s := r.session
	if len(set.items) == 0 {
		if skip_empty do return false
		// Without an input there would be nothing at all.
		if no_results := s.provider.options.no_results_pick; no_results != nil && (r.filter != "" || s.picker.hide_input) {
			none := to_set(no_results(s.provider, r.filter))
			quick_pick_set_item_set(s.picker, none)
			quick_item_set_release(none)
			return true
		}
	}
	picker := s.picker
	quick_pick_set_item_set(picker, set)
	if active != nil && !is_over(r) do quick_pick_set_active_items(picker, {active})
	return true
}

@(private = "file")
apply_fast_and_slow :: proc(r: ^Run, v: Fast_And_Slow_Picks) {
	r.fast, r.fast_active = to_set(v.picks), v.picks.active
	if delay, ok := v.merge_delay.?; ok && !is_over(r) {
		base.timeout_timer_cancel_and_set(&r.merge_timer, r, proc(data: rawptr) {
			r := (^Run)(data)
			if !is_over(r) && !r.slow_applied do r.fast_applied = apply(r, r.fast, r.fast_active, true)
		}, delay)
	} else {
		r.fast_applied = apply(r, r.fast, r.fast_active, true) // an empty list would only flicker
	}
	if !is_over(r) do set_busy(r.session, true)
	r.refs += 1
	base.promise_then(v.additional_picks, r, proc(data: rawptr, picks: Picks, err: base.Error) {
		r := (^Run)(data)
		if err != nil do picks_failed(r, err)
		else do apply_slow(r, picks)
		r.slow_applied = true
		release_run(r)
	}, proc(data: rawptr) {release_run((^Run)(data))})
	base.promise_release(v.additional_picks)
}

@(private = "file")
apply_slow :: proc(r: ^Run, picks: Picks) {
	Both :: struct {
		fast, slow: ^Quick_Item_Set,
	}
	slow := to_set(picks)
	defer quick_item_set_release(slow)
	if is_over(r) do return
	if len(slow.items) > 0 || !r.fast_applied {
		active := r.fast_active if r.fast_active != nil else picks.active
		// Keep the item that the user may have moved to in the meantime.
		if active == nil && len(r.session.picker.active_items) > 0 {
			candidate := r.session.picker.active_items[0]
			if slice.contains(r.fast.items, candidate) do active = candidate
		}
		both := make_new(Both)
		both.fast, both.slow = quick_item_set_retain(r.fast), quick_item_set_retain(slow)
		all := slice.concatenate([][]^Quick_Pick_Item{r.fast.items, slow.items}, context.temp_allocator)
		set := quick_item_set_create(all, both, proc(data: rawptr, _: []^Quick_Pick_Item) {
			both := (^Both)(data)
			quick_item_set_release(both.fast)
			quick_item_set_release(both.slow)
			free(both, heap())
		})
		apply(r, set, active, false)
		quick_item_set_release(set)
	}
	if !is_over(r) do set_busy(r.session, false)
}

// #endregion

@(private = "file")
on_accept :: proc(data: rawptr, e: Quick_Pick_Accept_Event) {
	s := (^Session)(data)
	p := s.picker
	if o := s.options; o.handle_accept != nil {
		item := p.active_items[0] if len(p.active_items) > 0 else nil
		if !e.in_background do quick_input_hide(p)
		o.handle_accept(o.data, item, e.in_background)
		return
	}
	if len(p.selected_items) == 0 do return
	// The items outlive the picker until the next turn.
	item := (^Quick_Access_Item)(p.selected_items[0])
	key_mods := quick_pick_key_mods(p)
	if item.accept == nil do return
	if item.attach != nil && is_key_modified(key_mods) {
		item.attach(item, key_mods, e)
		return
	}
	if !e.in_background do quick_input_hide(p)
	item.accept(item, key_mods, e)
}

@(private = "file")
Pending_Trigger :: struct {
	session: ^Session,
	item:    ^Quick_Pick_Item,
}

@(private = "file")
on_button :: proc(data: rawptr, e: Quick_Pick_Item_Button_Event) {
	s := (^Session)(data)
	item := (^Quick_Access_Item)(e.item)
	if item.trigger == nil do return
	index, found := slice.linear_search(item.buttons, e.button)
	if !found do return
	switch result in item.trigger(item, index, quick_pick_key_mods(s.picker)) {
	case Trigger_Action: run_trigger_action(s, item, result)
	case ^base.Promise(Trigger_Action):
		pending := make_new(Pending_Trigger)
		pending^ = {s, item}
		base.store_add(&s.store, base.promise_then(result, pending, proc(data: rawptr, action: Trigger_Action, err: base.Error) {
			pending := (^Pending_Trigger)(data)^
			free(data, heap())
			if err == nil do run_trigger_action(pending.session, pending.item, action)
			else if !base.is_cancellation_error(err) do base.on_unexpected_error(err)
		}, proc(data: rawptr) {free(data, heap())}))
		base.promise_release(result)
	}
}

@(private = "file")
run_trigger_action :: proc(s: ^Session, item: ^Quick_Pick_Item, action: Trigger_Action) {
	if base.cancellation_token_is_cancellation_requested(s.token) do return
	switch action {
	case .No_Action:
	case .Close_Picker: quick_input_hide(s.picker)
	case .Refresh_Picker: update_items(s)
	case .Remove_Item: quick_pick_remove_item(s.picker, item)
	}
}
