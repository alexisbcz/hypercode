// Ported from vscode/src/vs/editor/contrib/codeAction/browser/codeActionModel.ts (MIT)
package editor_contrib

import "core:slice"
import "core:strings"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

SUPPORTED_CODE_ACTIONS := platform.Raw_Context_Key{key = "supportedCodeAction", default_value = ""}

APPLY_FIX_ALL_CODE_ACTION_COMMAND_ID :: "_typescript.applyFixAllCodeAction"

// A request that runs or has ended. Reference counted; nil stands for upstream's `CodeActionsState.Empty`.
Code_Actions_State :: struct {
	refs:     int,
	trigger:  Code_Action_Trigger, // owned
	position: ec.Position,
	actions:  ^base.Promise(^Code_Action_Set), // rejects with a cancellation error when another request takes its place
}

code_actions_state_retain :: proc(s: ^Code_Actions_State) -> ^Code_Actions_State {
	if s != nil do s.refs += 1
	return s
}

code_actions_state_release :: proc(s: ^Code_Actions_State) {
	if s == nil do return
	s.refs -= 1
	if s.refs > 0 do return
	code_action_trigger_destroy(s.trigger)
	base.promise_release(s.actions)
	free(s, p2_heap())
}

Code_Action_Model :: struct {
	editor:                 ^eb.Code_Editor,
	registry:               ^ec.Language_Feature_Registry(ec.Code_Action_Provider),
	on_did_change_state:    base.Emitter(^Code_Actions_State), // nil = nothing requested

	// The rest is private.
	state:                  ^Code_Actions_State,
	delayed_state:          ^Code_Actions_State, // replaces a request of the user a little later
	delayed_timer:          base.Timeout_Timer,
	supported_code_actions: platform.Context_Key,
	current:                ^Code_Action_Set, // the last result, until somebody takes it
	store:                  base.Disposable_Store,
	has_oracle:             bool,
	oracle:                 base.Disposable_Store,
	auto_trigger_timer:     base.Timeout_Timer,
	ignore_lightbulb_off:   bool,
}

@(private = "file")
AUTO_TRIGGER_DELAY :: 250

code_action_model_init :: proc(m: ^Code_Action_Model, editor: ^eb.Code_Editor, registry: ^ec.Language_Feature_Registry(ec.Code_Action_Provider), context_keys: ^platform.Context_Key_Service) {
	m.editor, m.registry = editor, registry
	m.supported_code_actions = platform.raw_context_key_bind_to(SUPPORTED_CODE_ACTIONS, context_keys)
	p2_listen(&m.store, &editor.on_did_change_model, m, proc(data: rawptr, _: ec.Model_Changed_Event) {update(cast(^Code_Action_Model)data)})
	p2_listen(&m.store, &editor.on_did_change_model_language, m, proc(data: rawptr, _: ec.Model_Language_Changed_Event) {update(cast(^Code_Action_Model)data)})
	p2_listen(&m.store, &registry.on_did_change, m, proc(data: rawptr, _: int) {update(cast(^Code_Action_Model)data)})
	p2_listen(&m.store, &editor.on_did_change_configuration, m, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		if e.values[.Lightbulb] do update(cast(^Code_Action_Model)data)
	})
	update(m)
}

code_action_model_destroy :: proc(m: ^Code_Action_Model) {
	base.store_destroy(&m.store)
	stop_oracle(m)
	base.store_destroy(&m.oracle)
	base.timeout_timer_destroy(&m.auto_trigger_timer)
	set_state(m, nil, false)
	base.timeout_timer_destroy(&m.delayed_timer)
	set_current(m, nil)
	base.emitter_destroy(&m.on_did_change_state)
}

// Asks for actions even when the light bulb is off, for those who show them in another way.
code_action_model_set_ignore_lightbulb_off :: proc(m: ^Code_Action_Model, value: bool) {
	if m.ignore_lightbulb_off == value do return
	m.ignore_lightbulb_off = value
	if value && m.has_oracle do oracle_trigger(m, {type = .Auto, trigger_action = .Default})
}

code_action_model_trigger :: proc(m: ^Code_Action_Model, trigger: Code_Action_Trigger) {
	if m.has_oracle do oracle_trigger(m, trigger)
	set_current(m, nil)
}

// Gives the reference to the last result to the caller; false if `actions` are not the last result.
code_action_model_take_code_actions :: proc(m: ^Code_Action_Model, actions: ^Code_Action_Set) -> bool {
	if actions == nil || m.current != actions do return false
	m.current = nil
	return true
}

@(private = "file")
set_current :: proc(m: ^Code_Action_Model, set: ^Code_Action_Set) {
	old := m.current
	m.current = code_action_set_retain(set)
	code_action_set_release(old)
}

// Takes over the reference to `state`.
@(private = "file")
set_state :: proc(m: ^Code_Action_Model, state: ^Code_Actions_State, notify := true) {
	// Upstream lets a delayed state replace a newer one
	delayed := m.delayed_state
	m.delayed_state = nil
	base.timeout_timer_cancel(&m.delayed_timer)
	if delayed != nil && delayed != state {
		base.promise_cancel(delayed.actions)
		code_actions_state_release(delayed)
	}
	if m.state == nil && state == nil do return
	// Cancel old request
	old := m.state
	if old != nil do base.promise_cancel(old.actions)
	m.state = state
	if notify {
		code_actions_state_retain(state)
		base.fire(&m.on_did_change_state, state)
		code_actions_state_release(state)
	}
	code_actions_state_release(old)
}

// ---- when to ask ----

@(private = "file")
stop_oracle :: proc(m: ^Code_Action_Model) {
	m.has_oracle = false
	base.store_clear(&m.oracle)
	base.timeout_timer_cancel(&m.auto_trigger_timer)
}

@(private = "file")
update :: proc(m: ^Code_Action_Model) {
	stop_oracle(m)
	set_state(m, nil)
	set_current(m, nil)

	model := eb.code_editor_get_model(m.editor)
	if model == nil || !ec.language_feature_registry_has(m.registry, model) || eb.code_editor_get_options(m.editor).read_only {
		platform.context_key_reset(m.supported_code_actions)
		return
	}
	kinds := make([dynamic]string, context.temp_allocator)
	for provider in ec.language_feature_registry_all(m.registry, model, context.temp_allocator) do append(&kinds, ..provider.provided_code_action_kinds)
	platform.context_key_set(m.supported_code_actions, strings.join(kinds[:], " ", context.temp_allocator))

	m.has_oracle = true
	if m.editor.services.markers != nil {
		base.store_add(&m.oracle, platform.marker_service_on_marker_changed(m.editor.services.markers, m, proc(data: rawptr, resources: []base.Uri) {
			self := cast(^Code_Action_Model)data
			text_model := eb.code_editor_get_model(self.editor)
			if text_model == nil do return
			for resource in resources do if base.resources_is_equal(resource, text_model.uri) {
				try_auto_trigger(self)
				return
			}
		}))
	}
	p2_listen(&m.oracle, &m.editor.on_did_change_cursor_position, m, proc(data: rawptr, _: ec.Cursor_Position_Changed_Event) {
		try_auto_trigger(cast(^Code_Action_Model)data)
	})
	oracle_trigger(m, {type = .Auto, trigger_action = .Default})
}

@(private = "file")
try_auto_trigger :: proc(m: ^Code_Action_Model) {
	base.timeout_timer_cancel_and_set(&m.auto_trigger_timer, m, proc(data: rawptr) {
		self := cast(^Code_Action_Model)data
		if self.has_oracle do oracle_trigger(self, {type = .Auto, trigger_action = .Default})
	}, AUTO_TRIGGER_DELAY)
}

@(private = "file")
get_selection_unless_white_space_enclosed :: proc(m: ^Code_Action_Model, trigger: Code_Action_Trigger) -> Maybe(ec.Selection) {
	model := eb.code_editor_get_model(m.editor)
	selection, ok := eb.code_editor_get_selection(m.editor).?
	if model == nil || !ok do return nil
	if trigger.type == .Invoke do return selection
	switch eb.code_editor_get_options(m.editor).lightbulb.enabled {
	case .Off: return selection if m.ignore_lightbulb_off else nil
	case .On: return selection
	case .On_Code:
	}
	if !ec.range_is_empty(selection) do return selection
	position := ec.selection_get_position(selection)
	line := ec.text_model_get_line_content(model, position.line_number)
	column := position.column
	switch {
	case len(line) == 0: return nil // empty line
	case column == 1: // look only right
		if p2_is_white_space(u16(line[0])) do return nil
	case column >= len(line) + 1: // look only left
		if p2_is_white_space(u16(line[len(line) - 1])) do return nil
	case: // look left and right
		if p2_is_white_space(u16(line[column - 2])) && p2_is_white_space(u16(line[column - 1])) do return nil
	}
	return selection
}

@(private = "file")
oracle_trigger :: proc(m: ^Code_Action_Model, trigger: Code_Action_Trigger) {
	selection, ok := get_selection_unless_white_space_enclosed(m, trigger).?
	if !ok {
		set_state(m, nil)
		return
	}
	state := p2_new(Code_Actions_State)
	state.refs = 1
	state.trigger = code_action_trigger_clone(trigger)
	state.position = ec.range_get_start_position(selection)

	compute := p2_new(Compute)
	compute.owner = m
	compute.model = eb.code_editor_get_model(m.editor)
	compute.selection = selection
	compute.state = code_actions_state_retain(state)
	state.actions = base.create_cancelable_promise(^Code_Action_Set, compute, compute_start)

	if trigger.type == .Invoke {
		if progress := m.editor.services.editor_progress; progress != nil && progress.show_while != nil {
			base.promise_release(progress.show_while(progress.data, state.actions, 250))
		}
	}
	// Do not replace a request of the user by an automatic one right away
	if m.state != nil && m.state.trigger.type == .Invoke && trigger.type == .Auto {
		if m.delayed_state != nil {
			base.promise_cancel(m.delayed_state.actions)
			code_actions_state_release(m.delayed_state)
		}
		m.delayed_state = state
		base.timeout_timer_cancel_and_set(&m.delayed_timer, m, proc(data: rawptr) {
			self := cast(^Code_Action_Model)data
			set_state(self, self.delayed_state)
		}, 500)
		return
	}
	set_state(m, state)
}

// ---- computing ----

// The model exists as long as `token` is not canceled.
@(private = "file")
Compute :: struct {
	owner:     ^Code_Action_Model,
	model:     ^ec.Text_Model,
	selection: ec.Selection,
	state:     ^Code_Actions_State, // retained
	token:     base.Cancellation_Token,
	out:       ^base.Promise(^Code_Action_Set),
	request:   ^base.Promise(^Code_Action_Set),
	// Looking for quick fixes at the other markers of the line
	first:     ^Code_Action_Set, // retained
	sets:      [dynamic]^Code_Action_Set, // retained, `first` included
	markers:   []platform.Marker,
	index:     int,
	distance:  int,
	valid:     [dynamic]^Code_Action_Item,
	all:       [dynamic]^Code_Action_Item,
	column:    int, // of the marker that is asked about
}

@(private = "file")
compute_start :: proc(data: rawptr, token: base.Cancellation_Token) -> ^base.Promise(^Code_Action_Set) {
	c := cast(^Compute)data
	c.token = token
	c.out = base.promise_create(^Code_Action_Set, code_action_set_release)
	c.sets.allocator, c.valid.allocator, c.all.allocator = p2_heap(), p2_heap(), p2_heap()
	c.distance = max(int)
	out := base.promise_retain(c.out)
	request(c, c.selection, c.state.trigger, on_first_answer)
	return out
}

@(private = "file")
request :: proc(c: ^Compute, selection: ec.Selection, trigger: Code_Action_Trigger, then: proc(c: ^Compute, set: ^Code_Action_Set)) {
	c.request = get_code_actions(c.owner.registry, c.model, selection, trigger, c.token)
	Answer :: struct {
		c:    ^Compute,
		then: proc(c: ^Compute, set: ^Code_Action_Set),
	}
	answer := p2_new(Answer)
	answer^ = {c, then}
	base.promise_then(c.request, answer, proc(data: rawptr, set: ^Code_Action_Set, err: base.Error) {
		self := cast(^Answer)data
		compute, call := self.c, self.then
		free(self, p2_heap())
		request_promise := compute.request
		compute.request = nil
		switch {
		case base.cancellation_token_is_cancellation_requested(compute.token):
			finish(compute, nil, base.cancellation_error())
		case err != nil: finish(compute, nil, err)
		case: call(compute, set)
		}
		base.promise_release(request_promise)
	}, proc(data: rawptr) {
		self := cast(^Answer)data
		compute := self.c
		free(self, p2_heap())
		finish(compute, nil, base.cancellation_error())
	})
}

// Borrows `set`.
@(private = "file")
finish :: proc(c: ^Compute, set: ^Code_Action_Set, err: base.Error = nil) {
	if err != nil {
		base.promise_reject(c.out, err)
	} else {
		set_current(c.owner, set)
		base.promise_resolve(c.out, code_action_set_retain(set))
	}
	base.promise_release(c.out)
	code_actions_state_release(c.state)
	for other in c.sets do code_action_set_release(other)
	delete(c.sets)
	delete(c.valid)
	delete(c.all)
	p2_markers_delete(c.markers)
	p2_free_later(c)
}

@(private = "file")
wants_nearby_quick_fixes :: proc(c: ^Compute) -> bool {
	trigger := c.state.trigger
	include, has_include := trigger.filter.include.?
	if trigger.type != .Invoke || trigger.trigger_action != .Quick_Fix && !(has_include && base.hierarchical_kind_contains(include, CODE_ACTION_KIND_QUICK_FIX)) do return false
	configuration := c.owner.editor.services.configuration
	return configuration == nil || platform.configuration_service_get_bool(configuration, "editor.codeActionWidget.includeNearbyQuickFixes", true, {resource = c.model.uri})
}

@(private = "file")
on_first_answer :: proc(c: ^Compute, set: ^Code_Action_Set) {
	if !wants_nearby_quick_fixes(c) || c.owner.editor.services.markers == nil {
		finish(c, set)
		return
	}
	c.first = set
	append(&c.sets, code_action_set_retain(set))
	append(&c.valid, ..set.valid_actions)
	append(&c.all, ..set.all_actions)
	c.markers = p2_markers_clone(platform.marker_service_read(c.owner.editor.services.markers, {resource = c.model.uri}, context.temp_allocator))

	// If AI code actions are the only thing found, continue to search for diagnostics in the line
	for item in set.valid_actions do if code_action_kind_is_quick_fix(&item.action) && !item.action.is_ai {
		add_diagnostics_to_fix_all(c, set)
		finish_combined(c)
		return
	}
	if len(c.markers) == 0 {
		// Upstream asks the providers a second time here, for the same actions
		finish(c, set)
		return
	}
	ask_next_marker(c)
}

// The next marker on the line of the cursor
@(private = "file")
ask_next_marker :: proc(c: ^Compute) {
	position := ec.selection_get_position(c.selection)
	for c.index < len(c.markers) {
		marker := &c.markers[c.index]
		c.index += 1
		if marker.end_line_number != position.line_number && marker.start_line_number != position.line_number do continue
		at := ec.Position{marker.end_line_number, marker.end_column}
		c.column = marker.end_column
		trigger := c.state.trigger
		include, has_include := trigger.filter.include.?
		trigger.filter = {include = include if has_include else CODE_ACTION_KIND_QUICK_FIX}
		message := ""
		if ctx, ok := trigger.trigger_context.?; ok do message = ctx.not_available_message
		trigger.trigger_context = Code_Action_Trigger_Context{message, at}
		request(c, ec.selection_from_positions(at), trigger, on_marker_answer)
		return
	}
	// Only the first of several actions with the same title
	unique := make([dynamic]^Code_Action_Item, 0, len(c.valid), p2_heap())
	actions: for item in c.valid {
		for other in unique do if other.action.title == item.action.title do continue actions
		append(&unique, item)
	}
	delete(c.valid)
	c.valid = unique
	slice.stable_sort_by(c.valid[:], proc(a, b: ^Code_Action_Item) -> bool {
		if a.action.is_preferred != b.action.is_preferred do return a.action.is_preferred
		return !a.action.is_ai && b.action.is_ai
	})
	finish_combined(c)
}

@(private = "file")
on_marker_answer :: proc(c: ^Compute, set: ^Code_Action_Set) {
	append(&c.sets, code_action_set_retain(set))
	distance := abs(ec.selection_get_position(c.selection).column - c.column)
	if len(set.valid_actions) > 0 {
		add_diagnostics_to_fix_all(c, set)
		if len(c.first.all_actions) == 0 do append(&c.all, ..set.all_actions)
		// Only quick fixes were asked for, so there is no need to filter again
		if distance < c.distance do inject_at(&c.valid, 0, ..set.valid_actions)
		else do append(&c.valid, ..set.valid_actions)
	}
	c.distance = distance
	ask_next_marker(c)
}

@(private = "file")
add_diagnostics_to_fix_all :: proc(c: ^Compute, set: ^Code_Action_Set) {
	is_fix_all :: proc(action: ^ec.Code_Action) -> bool {
		command, ok := action.command.?
		if !ok do return false
		for argument in command.arguments do if text, is_text := argument.(string); is_text && strings.contains(text, APPLY_FIX_ALL_CODE_ACTION_COMMAND_ID) do return true
		return false
	}
	for item in set.valid_actions do if is_fix_all(&item.action) {
		diagnostics := make([dynamic]platform.Marker_Data, p2_heap())
		for marker in c.markers do if len(marker.related_information) > 0 do append(&diagnostics, platform.marker_data_clone(marker.data, p2_heap()))
		shrink(&diagnostics)
		append(&item.set.diagnostics, diagnostics[:])
		item.action.diagnostics = diagnostics[:]
	}
}

@(private = "file")
finish_combined :: proc(c: ^Compute) {
	s := code_action_set_create_empty(c.owner.registry)
	s.valid_actions = slice.clone(c.valid[:], p2_heap())
	s.all_actions = slice.clone(c.all[:], p2_heap())
	s.documentation = make([]ec.Command, len(c.first.documentation), p2_heap())
	for command, i in c.first.documentation do s.documentation[i] = ec.command_clone(command, p2_heap())
	s.has_auto_fix, s.has_ai_fix, s.all_ai_fixes = c.first.has_auto_fix, c.first.has_ai_fix, c.first.all_ai_fixes
	for other in c.sets do append(&s.sets, code_action_set_retain(other))
	finish(c, s)
	code_action_set_release(s)
}
