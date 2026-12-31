// Ported from vscode/src/vs/base/common/actions.ts (MIT)
package base

import "core:strings"

Action_Kind :: enum u8 {
	Action,
	Separator,
	Submenu,
}

// One struct for upstream's IAction, Action, Separator and SubmenuAction. A specialised action embeds it with `using` and finds
// itself again through container_of. Strings are owned. Read the fields freely, write them through the setters.
Action :: struct {
	kind:          Action_Kind,
	id:            string,
	label:         string,
	tooltip:       string,
	class:         string,
	enabled:       bool,
	checked:       Maybe(bool),
	alt:           ^Action, // alternative action for this item; borrowed
	actions:       []^Action, // of a submenu; the slice is owned, the actions are borrowed
	data:          rawptr,
	// Returns a promise reference, or nil when the action has finished.
	callback:      proc(data: rawptr, action: ^Action, ctx: rawptr) -> ^Promise(struct{}),
	on_did_change: Emitter(Action_Change_Event),
}

// Only the changed field is set. `checked_changed` tells an unset `checked` from an unchanged one.
Action_Change_Event :: struct {
	label:           Maybe(string),
	tooltip:         Maybe(string),
	class:           Maybe(string),
	enabled:         Maybe(bool),
	checked:         Maybe(bool),
	checked_changed: bool,
}

action_init :: proc(
	a: ^Action,
	id: string,
	label := "",
	css_class := "",
	enabled := true,
	data: rawptr = nil,
	callback: proc(data: rawptr, action: ^Action, ctx: rawptr) -> ^Promise(struct{}) = nil,
) {
	a^ = {
		id       = strings.clone(id, async_heap()),
		label    = strings.clone(label, async_heap()),
		class    = strings.clone(css_class, async_heap()),
		enabled  = enabled,
		data     = data,
		callback = callback,
	}
}

// Owned by the caller; free with action_destroy.
action_create :: proc(
	id: string,
	label := "",
	css_class := "",
	enabled := true,
	data: rawptr = nil,
	callback: proc(data: rawptr, action: ^Action, ctx: rawptr) -> ^Promise(struct{}) = nil,
) -> ^Action {
	a := new(Action, async_heap())
	action_init(a, id, label, css_class, enabled, data, callback)
	return a
}

// For an action set up with action_init.
action_deinit :: proc(a: ^Action) {
	emitter_destroy(&a.on_did_change)
	delete(a.id, async_heap())
	delete(a.label, async_heap())
	delete(a.tooltip, async_heap())
	delete(a.class, async_heap())
	delete(a.actions, async_heap())
	a^ = {}
}

// For an action from any of the _create procedures.
action_destroy :: proc(a: ^Action) {
	action_deinit(a)
	free(a, async_heap())
}

Action_Props :: struct {
	id:       string,
	label:    string,
	tooltip:  Maybe(string), // the label when nil
	enabled:  Maybe(bool), // true when nil
	checked:  Maybe(bool),
	class:    string,
	alt:      ^Action,
	data:     rawptr,
	callback: proc(data: rawptr, action: ^Action, ctx: rawptr) -> ^Promise(struct{}),
}

// Owned by the caller; free with action_destroy.
to_action :: proc(props: Action_Props) -> ^Action {
	a := action_create(props.id, props.label, props.class, props.enabled.? or_else true, props.data, props.callback)
	a.tooltip = strings.clone(props.tooltip.? or_else props.label, async_heap())
	a.checked = props.checked
	a.alt = props.alt
	return a
}

// Returns whether the string changed. The old one is freed.
@(private = "file")
replace_string :: proc(field: ^string, value: string) -> bool {
	if field^ == value do return false
	old := field^
	field^ = strings.clone(value, async_heap())
	delete(old, async_heap())
	return true
}

action_set_label :: proc(a: ^Action, value: string) {
	if replace_string(&a.label, value) do fire(&a.on_did_change, Action_Change_Event{label = a.label})
}

action_set_tooltip :: proc(a: ^Action, value: string) {
	if replace_string(&a.tooltip, value) do fire(&a.on_did_change, Action_Change_Event{tooltip = a.tooltip})
}

action_set_class :: proc(a: ^Action, value: string) {
	if replace_string(&a.class, value) do fire(&a.on_did_change, Action_Change_Event{class = a.class})
}

action_set_enabled :: proc(a: ^Action, value: bool) {
	if a.enabled == value do return
	a.enabled = value
	fire(&a.on_did_change, Action_Change_Event{enabled = value})
}

action_set_checked :: proc(a: ^Action, value: Maybe(bool)) {
	if a.checked == value do return
	a.checked = value
	fire(&a.on_did_change, Action_Change_Event{checked = value, checked_changed = true})
}

// Runs even when disabled, like upstream; Action_Runner checks. The caller releases the promise.
action_run :: proc(a: ^Action, ctx: rawptr = nil) -> ^Promise(struct{}) {
	if a.callback != nil do if p := a.callback(a.data, a, ctx); p != nil do return p
	return promise_resolved(struct{}{})
}

get_action_for_alt_mode :: proc(action: ^Action, alt_key: bool, shift_key := false) -> ^Action {
	use_alternative := alt_key || (ODIN_OS != .Darwin && shift_key)
	return action.alt if use_alternative && action.enabled && action.alt != nil && action.alt.enabled else action
}

// ---------------------------------------------------------------------------------------------------------------------

// The pointers are borrowed for the duration of the call.
Run_Event :: struct {
	action: ^Action,
	error:  Error,
}

// The zero value is ready to use. Must not move while an action runs.
Action_Runner :: struct {
	on_will_run: Emitter(Run_Event),
	on_did_run:  Emitter(Run_Event),
	data:        rawptr,
	// Overrides how an action is run; optional. Returns a promise reference.
	run_action:  proc(data: rawptr, action: ^Action, ctx: rawptr) -> ^Promise(struct{}),
	running:     Disposable_Store,
}

// Fires on_will_run, runs the action and fires on_did_run from a later microtask. The action must outlive its run.
action_runner_run :: proc(r: ^Action_Runner, action: ^Action, ctx: rawptr = nil) {
	Run :: struct {
		runner: ^Action_Runner,
		action: ^Action,
		handle: Disposable,
	}
	if !action.enabled do return
	fire(&r.on_will_run, Run_Event{action = action})
	p := r.run_action(r.data, action, ctx) if r.run_action != nil else action_run(action, ctx)
	run := new(Run, async_heap())
	run^ = {runner = r, action = action}
	run.handle = promise_then(p, run, proc(data: rawptr, _: struct{}, err: Error) {
		self := cast(^Run)data
		done := self^
		free(self, async_heap())
		store_delete_and_leak(&done.runner.running, done.handle)
		fire(&done.runner.on_did_run, Run_Event{done.action, err})
	}, proc(data: rawptr) {free(data, async_heap())})
	store_add(&r.running, run.handle)
	promise_release(p)
}

// Running actions go on, but on_did_run no longer fires.
action_runner_destroy :: proc(r: ^Action_Runner) {
	store_destroy(&r.running)
	emitter_destroy(&r.on_will_run)
	emitter_destroy(&r.on_did_run)
}

// ---------------------------------------------------------------------------------------------------------------------

SEPARATOR_ID :: "vs.actions.separator"

// `label` is an optional header above the actions that follow. Owned by the caller; free with action_destroy.
separator_create :: proc(label := "") -> ^Action {
	a := action_create(SEPARATOR_ID, label, "separator", false)
	a.kind = .Separator
	return a
}

// Joins all non-empty lists with separators. The array is owned by the caller, the new separators by `store`.
separator_join :: proc(store: ^Disposable_Store, action_lists: ..[]^Action, allocator := context.allocator) -> [dynamic]^Action {
	out := make([dynamic]^Action, allocator)
	for list in action_lists {
		if len(list) == 0 do continue
		if len(out) > 0 {
			separator := separator_create()
			store_add(store, to_disposable(separator, proc(data: rawptr) {action_destroy(cast(^Action)data)}))
			append(&out, separator)
		}
		append(&out, ..list)
	}
	return out
}

// Removes leading, trailing and consecutive duplicate separators in place. The removed ones are not destroyed.
separator_clean :: proc(actions: ^[dynamic]^Action) {
	for len(actions) > 0 && actions[0].id == SEPARATOR_ID do ordered_remove(actions, 0)
	for len(actions) > 0 && actions[len(actions) - 1].id == SEPARATOR_ID do pop(actions)
	for i := len(actions) - 2; i >= 0; i -= 1 {
		if actions[i].id == SEPARATOR_ID && actions[i + 1].id == SEPARATOR_ID do ordered_remove(actions, i + 1)
	}
}

// Copies the slice, not the actions. Owned by the caller; free with action_destroy.
submenu_action_create :: proc(id, label: string, actions: []^Action, css_class := "", checked: Maybe(bool) = nil) -> ^Action {
	a := action_create(id, label, css_class)
	a.kind = .Submenu
	a.actions = make([]^Action, len(actions), async_heap())
	copy(a.actions, actions)
	a.checked = checked
	return a
}

EMPTY_SUBMENU_ACTION_ID :: "vs.actions.empty"

// Owned by the caller; free with action_destroy.
empty_submenu_action_create :: proc() -> ^Action {
	return action_create(EMPTY_SUBMENU_ACTION_ID, "(empty)", enabled = false)
}
