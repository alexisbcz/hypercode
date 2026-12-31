// Ported from vscode/src/vs/editor/contrib/parameterHints/browser/parameterHintsModel.ts (MIT)
package editor_contrib

import "base:runtime"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"

Parameter_Hints_Trigger_Context :: struct {
	trigger_kind:      ec.Signature_Help_Trigger_Kind,
	trigger_character: u16, // 0 = none
}

@(private = "file")
State :: enum u8 {
	Default,
	Active,
	Pending,
}

@(private = "file")
Result :: Maybe(ec.Signature_Help_Result)

// Lives until its promise has settled, because the result has to be disposed of.
@(private = "file")
Request :: struct {
	owner:      ^Parameter_Hints_Model, // nil when it was cancelled
	trigger_id: int,
	source:     ^base.Cancellation_Token_Source,
	promise:    ^base.Promise(Result),
}

Parameter_Hints_Model :: struct {
	editor:                ^eb.Code_Editor,
	providers:             ^ec.Language_Feature_Registry(ec.Signature_Help_Provider),
	trigger_on_type:       bool,
	state:                 State,
	hints:                 ec.Signature_Help, // while Active; while Pending the ones before, if has_hints
	has_hints:             bool,
	request:               ^Request, // while Pending
	pending_trigger:       Maybe(Parameter_Hints_Trigger_Context),
	last_result:           ^base.Promise(Result), // owns `hints`; not disposed of yet
	trigger_characters:    ec.Character_Set,
	retrigger_characters:  ec.Character_Set,
	delayer:               base.Delayer(struct{}),
	trigger_id:            int,
	disposables:           base.Disposable_Store,
	on_changed_hints:      base.Emitter(^ec.Signature_Help), // nil = nothing to show
}

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

parameter_hints_model_create :: proc(editor: ^eb.Code_Editor, providers: ^ec.Language_Feature_Registry(ec.Signature_Help_Provider), delay := 120.0) -> ^Parameter_Hints_Model {
	m := new(Parameter_Hints_Model, heap())
	m.editor = editor
	m.providers = providers
	m.disposables.items.allocator = heap()
	base.delayer_init(&m.delayer, delay)
	add :: proc(m: ^Parameter_Hints_Model, d: base.Disposable) {base.store_add(&m.disposables, d)}

	add(m, base.subscribe(eb.code_editor_on_did_blur_editor_widget(editor), m, proc(data: rawptr, _: struct{}) {parameter_hints_model_cancel(cast(^Parameter_Hints_Model)data)}))
	add(m, base.subscribe(&editor.on_did_change_configuration, m, proc(data: rawptr, _: ec.Configuration_Changed_Event) {on_configuration(cast(^Parameter_Hints_Model)data)}))
	add(m, base.subscribe(&editor.on_did_change_model, m, proc(data: rawptr, _: ec.Model_Changed_Event) {on_model_changed(cast(^Parameter_Hints_Model)data)}))
	add(m, base.subscribe(&editor.on_did_change_model_language, m, proc(data: rawptr, _: ec.Model_Language_Changed_Event) {on_model_changed(cast(^Parameter_Hints_Model)data)}))
	add(m, base.subscribe(&editor.on_did_change_cursor_selection, m, proc(data: rawptr, e: ec.Cursor_Selection_Changed_Event) {
		m := cast(^Parameter_Hints_Model)data
		if e.source == "mouse" do parameter_hints_model_cancel(m)
		else if is_triggered(m) do parameter_hints_model_trigger(m, {trigger_kind = .Content_Change})
	}))
	add(m, base.subscribe(&editor.on_did_change_model_content, m, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
		m := cast(^Parameter_Hints_Model)data
		if is_triggered(m) do parameter_hints_model_trigger(m, {trigger_kind = .Content_Change})
	}))
	add(m, base.subscribe(&providers.on_did_change, m, proc(data: rawptr, _: int) {on_model_changed(cast(^Parameter_Hints_Model)data)}))
	add(m, base.subscribe(&editor.on_did_type, m, proc(data: rawptr, text: string16) {
		m := cast(^Parameter_Hints_Model)data
		if !m.trigger_on_type || len(text) == 0 do return
		character := text[len(text) - 1]
		if ec.character_set_has(&m.trigger_characters, int(character)) || is_triggered(m) && ec.character_set_has(&m.retrigger_characters, int(character)) {
			parameter_hints_model_trigger(m, {trigger_kind = .Trigger_Character, trigger_character = character})
		}
	}))

	on_configuration(m)
	on_model_changed(m)
	return m
}

parameter_hints_model_destroy :: proc(m: ^Parameter_Hints_Model) {
	parameter_hints_model_cancel(m, true)
	base.store_destroy(&m.disposables)
	base.delayer_destroy(&m.delayer)
	set_last_result(m, nil)
	ec.character_set_destroy(&m.trigger_characters)
	ec.character_set_destroy(&m.retrigger_characters)
	base.emitter_destroy(&m.on_changed_hints)
	free(m, heap())
}

@(private = "file")
set_last_result :: proc(m: ^Parameter_Hints_Model, promise: ^base.Promise(Result)) {
	old := m.last_result
	m.last_result = base.promise_retain(promise) if promise != nil else nil
	if old == nil do return
	if result, ok := old.value.?; ok do ec.result_dispose(result.disposer)
	base.promise_release(old)
}

@(private = "file")
set_state :: proc(m: ^Parameter_Hints_Model, state: State) {
	r := m.request
	m.request = nil
	m.state = state
	if r == nil do return
	r.owner = nil
	base.cancellation_token_source_cancel(r.source)
}

parameter_hints_model_cancel :: proc(m: ^Parameter_Hints_Model, silent := false) {
	set_state(m, .Default)
	m.has_hints = false
	base.delayer_cancel(&m.delayer)
	if !silent do base.fire(&m.on_changed_hints, (^ec.Signature_Help)(nil))
}

parameter_hints_model_trigger :: proc(m: ^Parameter_Hints_Model, trigger: Parameter_Hints_Trigger_Context, delay: Maybe(f64) = nil) {
	model := eb.code_editor_get_model(m.editor)
	if model == nil || !ec.language_feature_registry_has(m.providers, model) do return
	m.trigger_id += 1
	// Content changes are ignored when there is another trigger; otherwise the last one counts.
	if m.pending_trigger == nil || trigger.trigger_kind != .Content_Change do m.pending_trigger = trigger
	base.delayer_run(&m.delayer, m, proc(data: rawptr) {do_trigger(cast(^Parameter_Hints_Model)data)}, delay)
}

parameter_hints_model_next :: proc(m: ^Parameter_Hints_Model) {
	if m.state != .Active do return
	length := len(m.hints.signatures)
	active := m.hints.active_signature
	last := active % length == length - 1
	cycle := eb.code_editor_get_options(m.editor).parameter_hints.cycle

	// If there is only one signature, or we're on last signature of list
	if (length < 2 || last) && !cycle {
		parameter_hints_model_cancel(m)
		return
	}
	update_active_signature(m, 0 if last && cycle else active + 1)
}

parameter_hints_model_previous :: proc(m: ^Parameter_Hints_Model) {
	if m.state != .Active do return
	length := len(m.hints.signatures)
	active := m.hints.active_signature
	first := active == 0
	cycle := eb.code_editor_get_options(m.editor).parameter_hints.cycle

	// If there is only one signature, or we're on first signature of list
	if (length < 2 || first) && !cycle {
		parameter_hints_model_cancel(m)
		return
	}
	update_active_signature(m, length - 1 if first && cycle else active - 1)
}

@(private = "file")
update_active_signature :: proc(m: ^Parameter_Hints_Model, active_signature: int) {
	m.hints.active_signature = active_signature
	base.fire(&m.on_changed_hints, &m.hints)
}

@(private = "file")
do_trigger :: proc(m: ^Parameter_Hints_Model) {
	is_retrigger := m.state != .Default
	has_hints := m.has_hints
	parameter_hints_model_cancel(m, true)

	trigger, ok := m.pending_trigger.?
	if !ok do return
	m.pending_trigger = nil

	model := eb.code_editor_get_model(m.editor)
	position, has_position := eb.code_editor_get_position(m.editor).?
	if model == nil || !has_position do return

	help_context := ec.Signature_Help_Context {
		trigger_kind          = trigger.trigger_kind,
		is_retrigger          = is_retrigger,
		active_signature_help = &m.hints if has_hints else nil,
	}
	character := [1]u16{trigger.trigger_character}
	if trigger.trigger_character != 0 do help_context.trigger_character = transmute(string16)character[:]

	r := new(Request, heap())
	r.owner = m
	r.trigger_id = m.trigger_id
	r.source = base.cancellation_token_source_create()
	m.state = .Pending
	m.has_hints = has_hints
	m.request = r
	r.promise = provide_signature_help(m.providers, model, position, help_context, base.cancellation_token_source_token(r.source))
	base.promise_then(r.promise, r, on_result, proc(data: rawptr) {free_request(cast(^Request)data)})
}

@(private = "file")
free_request :: proc(r: ^Request) {
	if r.owner != nil && r.owner.request == r do r.owner.request = nil
	base.cancellation_token_source_destroy(r.source)
	base.promise_release(r.promise)
	free(r, heap())
}

@(private = "file")
on_result :: proc(data: rawptr, value: Result, err: base.Error) {
	r := cast(^Request)data
	defer free_request(r)
	m := r.owner
	result, ok := value.?
	// Check that we are still resolving the correct signature help
	is_current := m != nil && r.trigger_id == m.trigger_id
	r.owner = nil
	if m != nil do m.request = nil
	if err != nil {
		if is_current {
			m.state = .Default
			m.has_hints = false
		}
		base.on_unexpected_error(err)
		return
	}
	if !is_current {
		if ok do ec.result_dispose(result.disposer)
		return
	}
	if !ok || len(result.value.signatures) == 0 {
		if ok do ec.result_dispose(result.disposer)
		parameter_hints_model_cancel(m)
		set_last_result(m, nil)
		return
	}
	m.state = .Active
	m.hints = result.value
	m.has_hints = true
	set_last_result(m, r.promise)
	base.fire(&m.on_changed_hints, &m.hints)
}

@(private = "file")
is_triggered :: proc(m: ^Parameter_Hints_Model) -> bool {
	return m.state != .Default || base.delayer_is_triggered(&m.delayer)
}

@(private = "file")
on_model_changed :: proc(m: ^Parameter_Hints_Model) {
	parameter_hints_model_cancel(m)
	ec.character_set_clear(&m.trigger_characters)
	ec.character_set_clear(&m.retrigger_characters)

	model := eb.code_editor_get_model(m.editor)
	if model == nil do return
	for support in ec.language_feature_registry_ordered(m.providers, model, allocator = context.temp_allocator) {
		for text in support.signature_help_trigger_characters do if len(text) > 0 {
			ec.character_set_add(&m.trigger_characters, int(text[0]))
			// All trigger characters are also considered retrigger characters
			ec.character_set_add(&m.retrigger_characters, int(text[0]))
		}
		for text in support.signature_help_retrigger_characters do if len(text) > 0 do ec.character_set_add(&m.retrigger_characters, int(text[0]))
	}
}

@(private = "file")
on_configuration :: proc(m: ^Parameter_Hints_Model) {
	m.trigger_on_type = eb.code_editor_get_options(m.editor).parameter_hints.enabled
	if !m.trigger_on_type do parameter_hints_model_cancel(m)
}
