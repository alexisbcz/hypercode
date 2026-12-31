// Ported from vscode/src/vs/editor/contrib/rename/browser/rename.ts (MIT)
package editor_contrib

import "core:fmt"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

// Asks the providers one after the other. Reference counted; the document may go away meanwhile.
@(private = "file")
Rename_Skeleton :: struct {
	refs:       int,
	model:      ^ec.Text_Model, // nil once it is disposed
	on_dispose: base.Disposable,
	position:   ec.Position,
	providers:  []^ec.Rename_Provider,
	index:      int, // the provider that accepted the location
}

@(private = "file")
skeleton_create :: proc(registry: ^ec.Language_Feature_Registry(ec.Rename_Provider), model: ^ec.Text_Model, position: ec.Position) -> ^Rename_Skeleton {
	s := new(Rename_Skeleton, lf_heap())
	s.refs, s.model, s.position = 1, model, position
	s.providers = ec.language_feature_registry_ordered(registry, model, false, lf_heap())
	s.on_dispose = base.subscribe(&model.on_will_dispose, s, proc(data: rawptr, _: struct{}) {(cast(^Rename_Skeleton)data).model = nil})
	return s
}

@(private = "file")
skeleton_release :: proc(s: ^Rename_Skeleton) {
	s.refs -= 1
	if s.refs > 0 do return
	base.dispose(&s.on_dispose)
	delete(s.providers, lf_heap())
	free(s, lf_heap())
}

@(private = "file")
Skeleton_Request :: struct($T: typeid) {
	skeleton: ^Rename_Skeleton, // a reference
	token:    base.Cancellation_Token, // retained
	index:    int,
	rejects:  [dynamic]string, // owned
	new_name: string16, // owned
	out:      ^base.Promise(T),
}

@(private = "file")
skeleton_request_create :: proc($T: typeid, s: ^Rename_Skeleton, token: base.Cancellation_Token, destroy: proc(value: T) = nil) -> ^Skeleton_Request(T) {
	r := new(Skeleton_Request(T), lf_heap())
	s.refs += 1
	r.skeleton, r.token = s, base.cancellation_token_retain(token)
	r.rejects.allocator = lf_heap()
	r.out = base.promise_create(T, destroy)
	return r
}

@(private = "file")
skeleton_request_destroy :: proc(r: ^Skeleton_Request($T)) {
	for reject in r.rejects do lf_delete(reject)
	delete(r.rejects)
	lf_delete16(r.new_name)
	base.cancellation_token_release(r.token)
	skeleton_release(r.skeleton)
	base.promise_release(r.out)
	free(r, lf_heap())
}

// The value and the promise are the caller's.
@(private = "file")
skeleton_resolve_rename_location :: proc(s: ^Rename_Skeleton, token: base.Cancellation_Token) -> ^base.Promise(ec.Rename_Location) {
	r := skeleton_request_create(ec.Rename_Location, s, token, proc(l: ec.Rename_Location) {
		lf_delete16(l.text)
		lf_delete(l.reject_reason)
	})
	out := base.promise_retain(r.out)
	resolve_next(r)
	return out
}

@(private = "file")
resolve_next :: proc(r: ^Skeleton_Request(ec.Rename_Location)) {
	s := r.skeleton
	if s.model == nil {
		base.promise_reject(r.out, base.cancellation_error())
		skeleton_request_destroy(r)
		return
	}
	for r.index < len(s.providers) {
		provider := s.providers[r.index]
		if provider.resolve_rename_location == nil do break
		p := provider.resolve_rename_location(provider.data, s.model, s.position, r.token)
		if p == nil {
			r.index += 1
			continue
		}
		base.promise_then(p, r, proc(data: rawptr, value: Maybe(ec.Rename_Location), err: base.Error) {
			r := cast(^Skeleton_Request(ec.Rename_Location))data
			if err != nil {
				base.promise_reject(r.out, err)
				skeleton_request_destroy(r)
				return
			}
			location, ok := value.?
			if ok && location.reject_reason == "" {
				r.skeleton.index = r.index
				base.promise_resolve(r.out, ec.Rename_Location{range = location.range, text = lf_clone16(location.text)})
				skeleton_request_destroy(r)
				return
			}
			if ok do append(&r.rejects, lf_clone(location.reject_reason))
			r.index += 1
			resolve_next(r)
		}, proc(data: rawptr) {skeleton_request_destroy(cast(^Skeleton_Request(ec.Rename_Location))data)})
		base.promise_release(p)
		return
	}

	// we are here when no provider prepared a location which means we can
	// just rely on the word under cursor and start with the first provider
	s.index = 0
	location := ec.Rename_Location{range = ec.range_from_positions(s.position), reject_reason = strings.join(r.rejects[:], "\n", lf_heap())}
	if word, ok := ec.text_model_get_word_at_position(s.model, s.position); ok {
		location.range = ec.range_create(s.position.line_number, word.start_column, s.position.line_number, word.end_column)
		location.text = lf_clone16(word.word)
	}
	base.promise_resolve(r.out, location)
	skeleton_request_destroy(r)
}

// Never resolves to nil. The caller owns the promise.
@(private = "file")
skeleton_provide_rename_edits :: proc(s: ^Rename_Skeleton, new_name: string16, token: base.Cancellation_Token) -> ^base.Promise(Maybe(ec.Rename_Edits)) {
	r := skeleton_request_create(Maybe(ec.Rename_Edits), s, token)
	r.index = s.index
	r.new_name = lf_clone16(new_name)
	out := base.promise_retain(r.out)
	provide_next(r)
	return out
}

@(private = "file")
provide_next :: proc(r: ^Skeleton_Request(Maybe(ec.Rename_Edits))) {
	s := r.skeleton
	if s.model == nil {
		base.promise_reject(r.out, base.cancellation_error())
		skeleton_request_destroy(r)
		return
	}
	for r.index < len(s.providers) {
		provider := s.providers[r.index]
		p := provider.provide_rename_edits(provider.data, s.model, s.position, r.new_name, r.token)
		if p == nil {
			append(&r.rejects, lf_clone("No result."))
			r.index += 1
			continue
		}
		Answer :: struct {
			request: ^Skeleton_Request(Maybe(ec.Rename_Edits)),
			promise: ^base.Promise(Maybe(ec.Rename_Edits)),
		}
		answer := new_clone(Answer{r, p}, lf_heap())
		base.promise_then(p, answer, proc(data: rawptr, value: Maybe(ec.Rename_Edits), err: base.Error) {
			a := cast(^Answer)data
			r, p := a.request, a.promise
			free(a, lf_heap())
			defer base.promise_release(p)
			edits, ok := value.?
			if err != nil || ok && edits.reject_reason == "" {
				base.promise_follow(r.out, p)
				skeleton_request_destroy(r)
				return
			}
			append(&r.rejects, lf_clone(edits.reject_reason if ok else "No result."))
			r.index += 1
			provide_next(r)
		}, proc(data: rawptr) {
			a := cast(^Answer)data
			skeleton_request_destroy(a.request)
			base.promise_release(a.promise)
			free(a, lf_heap())
		})
		return
	}
	rejected := rejected_edits(strings.join(r.rejects[:], "\n", context.temp_allocator))
	base.promise_follow(r.out, rejected)
	base.promise_release(rejected)
	skeleton_request_destroy(r)
}

@(private = "file")
rejected_edits :: proc(reason: string) -> ^base.Promise(Maybe(ec.Rename_Edits)) {
	return base.promise_resolved(Maybe(ec.Rename_Edits)(ec.Rename_Edits{reject_reason = lf_clone(reason)}), proc(value: Maybe(ec.Rename_Edits)) {
		if edits, ok := value.?; ok do lf_delete(edits.reject_reason)
	})
}

rename_has_provider :: proc(features: ^ec.Language_Features_Service, model: ^ec.Text_Model) -> bool {
	return len(ec.language_feature_registry_ordered(&features.rename_provider, model, false, context.temp_allocator)) > 0
}

// What would be renamed; a `reject_reason` says why nothing can be. The caller owns the promise, like for the next two.
rename_prepare :: proc(features: ^ec.Language_Features_Service, model: ^ec.Text_Model, position: ec.Position, token: base.Cancellation_Token = nil) -> ^base.Promise(ec.Rename_Location) {
	s := skeleton_create(&features.rename_provider, model, position)
	defer skeleton_release(s)
	return skeleton_resolve_rename_location(s, token)
}

// The edits without asking for the location first.
rename_raw :: proc(features: ^ec.Language_Features_Service, model: ^ec.Text_Model, position: ec.Position, new_name: string16, token: base.Cancellation_Token = nil) -> ^base.Promise(Maybe(ec.Rename_Edits)) {
	s := skeleton_create(&features.rename_provider, model, position)
	defer skeleton_release(s)
	return skeleton_provide_rename_edits(s, new_name, token)
}

// The edits; does not apply them.
rename :: proc(features: ^ec.Language_Features_Service, model: ^ec.Text_Model, position: ec.Position, new_name: string16) -> ^base.Promise(Maybe(ec.Rename_Edits)) {
	Request :: struct {
		skeleton: ^Rename_Skeleton,
		new_name: string16,
		out:      ^base.Promise(Maybe(ec.Rename_Edits)),
	}
	r := new(Request, lf_heap())
	r^ = {skeleton_create(&features.rename_provider, model, position), lf_clone16(new_name), base.promise_create(Maybe(ec.Rename_Edits))}
	out := base.promise_retain(r.out)
	drop :: proc(data: rawptr) {
		r := cast(^Request)data
		skeleton_release(r.skeleton)
		lf_delete16(r.new_name)
		base.promise_release(r.out)
		free(r, lf_heap())
	}
	location := skeleton_resolve_rename_location(r.skeleton, nil)
	base.promise_then(location, r, proc(data: rawptr, location: ec.Rename_Location, err: base.Error) {
		r := cast(^Request)data
		defer drop(r)
		if err != nil {
			base.promise_reject(r.out, err)
			return
		}
		edits := rejected_edits(location.reject_reason) if location.reject_reason != "" else skeleton_provide_rename_edits(r.skeleton, r.new_name, nil)
		base.promise_follow(r.out, edits)
		base.promise_release(edits)
	}, drop)
	base.promise_release(location)
	return out
}

// ---  register actions and commands

RENAME_CONTROLLER_ID :: "editor.contrib.renameController"

Rename_Controller :: struct {
	editor:      ^eb.Code_Editor,
	services:    ^platform.Services,
	refs:        int, // the editor and pending work
	is_disposed: bool,
	widget:      ^Rename_Widget,
	cts:         ^base.Cancellation_Token_Source, // of the last run
}

rename_controller_get :: proc(editor: ^eb.Code_Editor) -> ^Rename_Controller {
	return cast(^Rename_Controller)eb.code_editor_get_contribution(editor, RENAME_CONTROLLER_ID)
}

// `ObservableCodeEditor.isRenameInputVisible`
rename_controller_is_input_visible :: proc(editor: ^eb.Code_Editor) -> bool {
	c := rename_controller_get(editor)
	return c != nil && c.widget.visible
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := new(Rename_Controller, lf_heap())
	c.editor, c.services, c.refs = editor, editor.services, 1
	c.cts = base.cancellation_token_source_create()
	c.widget = rename_widget_create(editor, {"acceptRenameInput", "acceptRenameInputWithPreview"})
	return {data = c, dispose = proc(data: rawptr) {
		c := cast(^Rename_Controller)data
		c.is_disposed = true
		rename_widget_destroy(c.widget)
		c.widget = nil
		base.cancellation_token_source_destroy(c.cts, true)
		c.cts = nil
		controller_release(c)
	}}
}

@(private = "file")
controller_release :: proc(c: ^Rename_Controller) {
	c.refs -= 1
	if c.refs == 0 do free(c, lf_heap())
}

@(private = "file")
Names_Provider :: struct {
	provider:           ^ec.New_Symbol_Names_Provider,
	supports_automatic: bool,
}

// One run from the location to the edits.
@(private = "file")
Rename_Run :: struct {
	c:         ^Rename_Controller, // a reference
	skeleton:  ^Rename_Skeleton, // a reference
	parent:    base.Cancellation_Token, // of the run, retained
	position:  ec.Position,
	cts:       ^Editor_State_Cancellation_Token_Source, // nil when it is not needed any more
	token:     base.Cancellation_Token, // retained: of the second part
	location:  ec.Rename_Location, // owned
	names:     []Names_Provider,
	pending:   int, // questions to the providers of names
	new_name:  string16, // owned
	preview:   bool,
	out:       ^base.Promise(struct{}),
}

@(private = "file")
run_finish :: proc(data: rawptr) {
	r := cast(^Rename_Run)data
	if r.cts != nil do editor_state_cancellation_token_source_destroy(r.cts)
	if r.token != nil do base.cancellation_token_release(r.token)
	base.cancellation_token_release(r.parent)
	lf_delete16(r.location.text)
	lf_delete16(r.new_name)
	delete(r.names, lf_heap())
	skeleton_release(r.skeleton)
	base.promise_resolve(r.out, struct{}{})
	base.promise_release(r.out)
	controller_release(r.c)
	free(r, lf_heap())
}

@(private = "file")
show_message :: proc(c: ^Rename_Controller, message: string, position: ec.Position) {
	if m := message_controller_get(c.editor); m != nil do message_controller_show_message(m, message, position)
}

// Asks for a name and renames the symbol at the cursor. The caller owns the promise, which never fails.
rename_controller_run :: proc(c: ^Rename_Controller) -> ^base.Promise(struct{}) {
	// set up cancellation token to prevent reentrant rename, this
	// is the parent to the resolve- and rename-tokens
	base.cancellation_token_source_destroy(c.cts, true)
	c.cts = base.cancellation_token_source_create()

	model := eb.code_editor_get_model(c.editor)
	position, has_position := eb.code_editor_get_position(c.editor).?
	if model == nil || !has_position || !rename_has_provider(lf_features(c.services), model) do return lf_done()

	r := new(Rename_Run, lf_heap())
	r.c, r.position = c, position
	c.refs += 1
	r.skeleton = skeleton_create(&lf_features(c.services).rename_provider, model, position)
	r.parent = base.cancellation_token_retain(base.cancellation_token_source_token(c.cts))
	r.out = base.promise_create(struct{})
	out := base.promise_retain(r.out)

	// part 1 - resolve rename location
	r.cts = editor_state_cancellation_token_source_create(c.editor, {.Position, .Value}, nil, r.parent)
	location := skeleton_resolve_rename_location(r.skeleton, editor_state_cancellation_token_source_token(r.cts))
	lf_show_while(c.services, location)
	base.promise_then(location, r, on_location, run_finish)
	base.promise_release(location)
	return out
}

@(private = "file")
on_location :: proc(data: rawptr, location: ec.Rename_Location, err: base.Error) {
	r := cast(^Rename_Run)data
	waits := false
	defer if !waits do run_finish(r)
	c := r.c
	cancelled := base.cancellation_token_is_cancellation_requested(editor_state_cancellation_token_source_token(r.cts))
	editor_state_cancellation_token_source_destroy(r.cts)
	r.cts = nil
	if c.is_disposed do return
	if info, failed := err.?; failed {
		if !base.is_cancellation_error(err) {
			show_message(c, info.message if info.message != "" else "An unknown error occurred while resolving rename location", r.position)
		}
		return
	}
	if location.reject_reason != "" {
		show_message(c, location.reject_reason, r.position)
		return
	}
	if cancelled do return
	model := eb.code_editor_get_model(c.editor)
	if model == nil do return

	// part 2 - do rename at location
	r.location = {range = location.range, text = lf_clone16(location.text)}
	r.cts = editor_state_cancellation_token_source_create(c.editor, {.Position, .Value}, location.range, r.parent)
	r.token = base.cancellation_token_retain(editor_state_cancellation_token_source_token(r.cts))

	providers := ec.language_feature_registry_all(&lf_features(c.services).new_symbol_names_provider, model, context.temp_allocator)
	r.names = make([]Names_Provider, len(providers), lf_heap())
	waits = true
	r.pending = 1
	for provider, i in providers {
		r.names[i].provider = provider
		supports := provider.supports_automatic_new_symbol_names_trigger_kind
		if supports == nil do continue
		Question :: struct {
			run:   ^Rename_Run,
			index: int,
		}
		r.pending += 1
		done :: proc(data: rawptr) {
			q := cast(^Question)data
			r := q.run
			free(q, lf_heap())
			ask_for_name(r)
		}
		base.promise_then(supports, new_clone(Question{r, i}, lf_heap()), proc(data: rawptr, value: bool, err: base.Error) {
			q := cast(^Question)data
			q.run.names[q.index].supports_automatic = err == nil && value
			done(q)
		}, done)
	}
	ask_for_name(r)
}

@(private = "file")
ask_for_name :: proc(r: ^Rename_Run) {
	r.pending -= 1
	if r.pending > 0 do return
	c := r.c
	model := eb.code_editor_get_model(c.editor) if !c.is_disposed else nil
	if model == nil || base.cancellation_token_is_cancellation_requested(r.token) {
		run_finish(r)
		return
	}
	bulk_edits := platform.services_get(c.services, eb.Bulk_Edit_Service)
	supports_preview := false
	if bulk_edits != nil && bulk_edits.has_preview_handler(bulk_edits.data) {
		if settings := platform.services_get(c.services, ec.Text_Resource_Configuration_Service); settings != nil {
			supports_preview, _ = ec.text_resource_configuration_service_get_value(settings, model.uri, "editor.rename.enablePreview").(bool)
		} else {
			supports_preview = platform.configuration_service_get_bool(c.services.configuration, "editor.rename.enablePreview")
		}
	}
	source: Maybe(Rename_Candidates_Source)
	if len(r.names) > 0 do source = Rename_Candidates_Source{r, request_names}

	input := rename_widget_get_input(c.widget, r.location.range, r.location.text, supports_preview, source, r.token)
	base.promise_then(input, r, on_input, run_finish)
	base.promise_release(input)
}

@(private = "file")
request_names :: proc(data: rawptr, trigger_kind: ec.New_Symbol_Name_Trigger_Kind, token: base.Cancellation_Token) -> []^base.Promise([]ec.New_Symbol_Name) {
	r := cast(^Rename_Run)data
	result := make([dynamic]^base.Promise([]ec.New_Symbol_Name), context.temp_allocator)
	model := eb.code_editor_get_model(r.c.editor)
	if model == nil do return nil
	for n in r.names {
		if trigger_kind == .Automatic && !n.supports_automatic do continue
		p := n.provider.provide_new_symbol_names(n.provider.data, model, r.location.range, trigger_kind, token)
		if p != nil do append(&result, p)
	}
	return result[:]
}

@(private = "file")
on_input :: proc(data: rawptr, input: Rename_Widget_Result, err: base.Error) {
	r := cast(^Rename_Run)data
	c := r.c
	// From here on, moving the cursor does not cancel the rename.
	editor_state_cancellation_token_source_destroy(r.cts)
	r.cts = nil
	if c.is_disposed || err != nil || !input.accepted {
		// no result, only hint to focus the editor or not
		if !c.is_disposed && err == nil && input.focus_editor do eb.code_editor_focus(c.editor)
		run_finish(r)
		return
	}
	eb.code_editor_focus(c.editor)
	r.new_name = lf_clone16(input.new_name)
	r.preview = input.wants_preview

	edits := skeleton_provide_rename_edits(r.skeleton, r.new_name, r.token)
	raced := base.race_cancellation(edits, r.token)
	base.promise_release(edits)
	lf_show_while(c.services, r.out)
	base.promise_then(raced, r, on_edits, run_finish)
	base.promise_release(raced)
}

@(private = "file")
on_edits :: proc(data: rawptr, value: Maybe(ec.Rename_Edits), err: base.Error) {
	r := cast(^Rename_Run)data
	defer run_finish(r)
	c := r.c
	if err != nil {
		if c.services.notification != nil do platform.notification_service_error(c.services.notification, "Rename failed to compute edits")
		base.on_unexpected_error(err)
		return
	}
	edits, ok := value.?
	if !ok || c.is_disposed do return
	selection, has_model := eb.code_editor_get_selection(c.editor).?
	if !has_model do return
	if edits.reject_reason != "" {
		if c.services.notification != nil do platform.notification_service_info(c.services.notification, edits.reject_reason)
		return
	}

	// collapse selection to active end
	eb.code_editor_set_selection(c.editor, ec.range_from_positions(ec.selection_get_position(selection)))

	bulk_edits := platform.services_get(c.services, eb.Bulk_Edit_Service)
	if bulk_edits == nil {
		if c.services.notification != nil do platform.notification_service_error(c.services.notification, "Rename failed to apply edits")
		return
	}
	old_name, new_name := lf_utf8(r.location.text), lf_utf8(r.new_name)
	applied := bulk_edits.apply(bulk_edits.data, edits.edits, {
		editor                   = c.editor,
		show_preview             = r.preview,
		label                    = fmt.tprintf("Renaming '%s' to '%s'", old_name, new_name),
		code                     = "undoredo.rename",
		quotable_label           = fmt.tprintf("Renaming %s to %s", old_name, new_name),
		respect_auto_save_config = true,
		reason                   = ec.edit_sources_rename(),
	})
	if applied == nil do return
	Applied :: struct {
		services: ^platform.Services,
		names:    string, // "'old' to 'new'"
	}
	a := new_clone(Applied{c.services, lf_clone(fmt.tprintf("'%s' to '%s'", old_name, new_name))}, lf_heap())
	drop :: proc(data: rawptr) {
		a := cast(^Applied)data
		lf_delete(a.names)
		free(a, lf_heap())
	}
	base.promise_then(applied, a, proc(data: rawptr, result: eb.Bulk_Edit_Result, err: base.Error) {
		a := cast(^Applied)data
		defer drop(a)
		if err != nil {
			if a.services.notification != nil do platform.notification_service_error(a.services.notification, "Rename failed to apply edits")
			base.on_unexpected_error(err)
		} else if result.aria_summary != "" {
			ui.aria_alert(fmt.tprintf("Successfully renamed %s. Summary: %s", a.names, result.aria_summary))
		}
	}, drop)
	base.promise_release(applied)
}

// ---- action implementation

// Arguments [uri, position] open that file first.
@(private = "file")
run_rename_action :: proc(_: rawptr, services: ^platform.Services, editor: ^eb.Code_Editor, args: base.Js_Value) -> ^base.Promise(struct{}) {
	if list, is_list := args.(^base.Js_Array); is_list && len(list.items) >= 2 {
		uri, has_uri := lf_uri_from_js(list.items[0])
		line, has_line := lf_arg_number(list.items[1], "lineNumber")
		column, has_column := lf_arg_number(list.items[1], "column")
		if has_uri && has_line && has_column {
			opened := lf_open_code_editor(services, uri, nil, eb.code_editor_service_get_active_code_editor(platform.services_get(services, eb.Code_Editor_Service)))
			drop :: proc(data: rawptr) {free(data, lf_heap())}
			base.promise_then(opened, new_clone(ec.Position{line, column}, lf_heap()), proc(data: rawptr, editor: ^eb.Code_Editor, err: base.Error) {
				defer drop(data)
				if err != nil do base.on_unexpected_error(err)
				if err != nil || editor == nil do return
				eb.code_editor_set_position(editor, (cast(^ec.Position)data)^)
				if c := rename_controller_get(editor); c != nil do base.promise_release(rename_controller_run(c))
			}, drop)
			base.promise_release(opened)
			return lf_done()
		}
	}
	c := rename_controller_get(editor)
	return rename_controller_run(c) if c != nil else lf_done()
}

@(private = "file")
js_metadata :: proc(o: ^base.Js_Object, metadata: Maybe(ec.Workspace_Edit_Metadata)) {
	m, ok := metadata.?
	if !ok do return
	data := lf_js_object()
	base.js_object_set(data, "needsConfirmation", m.needs_confirmation)
	base.js_object_set(data, "label", base.js_string(m.label))
	if m.description != "" do base.js_object_set(data, "description", base.js_string(m.description))
	base.js_object_set(o, "metadata", data)
}

// A workspace edit for other parts of the application, in the current allocator.
@(private = "file")
js_rename_edits :: proc(value: Maybe(ec.Rename_Edits)) -> base.Js_Value {
	edits, ok := value.?
	if !ok do return nil
	list := base.js_array_create()
	for entry in edits.edits {
		o := lf_js_object()
		switch e in entry {
		case ec.Workspace_Text_Edit:
			text_edit := lf_js_object()
			base.js_object_set(text_edit, "range", lf_js_range(e.text_edit.range))
			base.js_object_set(text_edit, "text", base.js_string(lf_utf8(e.text_edit.text)))
			if e.insert_as_snippet do base.js_object_set(text_edit, "insertAsSnippet", true)
			if keep, has := e.keep_whitespace.?; has do base.js_object_set(text_edit, "keepWhitespace", keep)
			base.js_object_set(o, "resource", lf_js_uri(e.resource))
			base.js_object_set(o, "textEdit", text_edit)
			if id, has := e.version_id.?; has do base.js_object_set(o, "versionId", f64(id))
			js_metadata(o, e.metadata)
		case ec.Workspace_File_Edit:
			if uri, has := e.old_resource.?; has do base.js_object_set(o, "oldResource", lf_js_uri(uri))
			if uri, has := e.new_resource.?; has do base.js_object_set(o, "newResource", lf_js_uri(uri))
			if options, has := e.options.?; has {
				data := lf_js_object()
				base.js_object_set(data, "overwrite", options.overwrite)
				base.js_object_set(data, "ignoreIfNotExists", options.ignore_if_not_exists)
				base.js_object_set(data, "ignoreIfExists", options.ignore_if_exists)
				base.js_object_set(data, "recursive", options.recursive)
				base.js_object_set(data, "copy", options.copy)
				base.js_object_set(data, "folder", options.folder)
				base.js_object_set(data, "skipTrashBin", options.skip_trash_bin)
				if size, limited := options.max_size.?; limited do base.js_object_set(data, "maxSize", f64(size))
				base.js_object_set(o, "options", data)
			}
			js_metadata(o, e.metadata)
		case ec.Custom_Edit:
			base.js_object_set(o, "resource", lf_js_uri(e.resource))
			js_metadata(o, e.metadata)
		}
		append(&list.items, base.Js_Value(o))
	}
	result := lf_js_object()
	base.js_object_set(result, "edits", list)
	if edits.reject_reason != "" do base.js_object_set(result, "rejectReason", base.js_string(edits.reject_reason))
	return result
}

@(private)
register_rename :: proc() {
	register_rename_widget()
	eb.register_editor_contribution(RENAME_CONTROLLER_ID, create, .Lazy)

	WEIGHT :: int(platform.Keybinding_Weight.Editor_Contrib)
	eb.register_editor_action({
		id                = "editor.action.rename",
		label             = "Rename Symbol",
		precondition      = platform.context_key_expr_and(ec.editor_context_writable(), platform.raw_context_key_expr(ec.EDITOR_CONTEXT_HAS_RENAME_PROVIDER)),
		kb_opts           = {{primary = u32(base.Key_Code.F2), kb_expr = platform.raw_context_key_expr(ec.EDITOR_CONTEXT_TEXT_FOCUS), weight = WEIGHT}},
		context_menu_opts = {{group = "1_modification", order = 1.1}},
	}, nil, run_rename_action)

	visible := platform.raw_context_key_expr(CONTEXT_RENAME_INPUT_VISIBLE)
	focus := platform.raw_context_key_expr(ec.EDITOR_CONTEXT_FOCUS)
	eb.register_editor_command({
		id = "acceptRenameInput", precondition = visible,
		kb_opts = {{primary = u32(base.Key_Code.Enter), kb_expr = focus, weight = WEIGHT + 99}},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		if c := rename_controller_get(editor); c != nil do rename_widget_accept_input(c.widget, false)
		return nil
	})
	eb.register_editor_command({
		id = "acceptRenameInputWithPreview",
		precondition = platform.context_key_expr_and(visible, platform.context_key_expr_has("config.editor.rename.enablePreview")),
		kb_opts = {{primary = base.KEY_MOD_CTRL_CMD | u32(base.Key_Code.Enter), kb_expr = focus, weight = WEIGHT + 99}},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		if c := rename_controller_get(editor); c != nil do rename_widget_accept_input(c.widget, true)
		return nil
	})
	eb.register_editor_command({
		id = "cancelRenameInput", precondition = visible,
		kb_opts = {{primary = u32(base.Key_Code.Escape), secondary = {base.KEY_MOD_SHIFT | u32(base.Key_Code.Escape)}, kb_expr = focus, weight = WEIGHT + 99}},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		if c := rename_controller_get(editor); c != nil do rename_widget_cancel_input(c.widget, true)
		return nil
	})

	controller_of_focused_editor :: proc(services: ^platform.Services) -> ^Rename_Controller {
		editors := platform.services_get(services, eb.Code_Editor_Service)
		editor := eb.code_editor_service_get_focused_code_editor(editors) if editors != nil else nil
		return rename_controller_get(editor) if editor != nil else nil
	}
	_ = platform.register_action2({
		command = {id = "focusNextRenameSuggestion", title = platform.command_title("Focus Next Rename Suggestion"), precondition = visible},
		keybinding = {{primary = u32(base.Key_Code.Down_Arrow), weight = WEIGHT + 99}},
		run = proc(_: rawptr, services: ^platform.Services, _: []any) -> ^base.Promise(base.Js_Value) {
			if c := controller_of_focused_editor(services); c != nil do rename_widget_focus_next_suggestion(c.widget)
			return nil
		},
	})
	_ = platform.register_action2({
		command = {id = "focusPreviousRenameSuggestion", title = platform.command_title("Focus Previous Rename Suggestion"), precondition = visible},
		keybinding = {{primary = u32(base.Key_Code.Up_Arrow), weight = WEIGHT + 99}},
		run = proc(_: rawptr, services: ^platform.Services, _: []any) -> ^base.Promise(base.Js_Value) {
			if c := controller_of_focused_editor(services); c != nil do rename_widget_focus_previous_suggestion(c.widget)
			return nil
		},
	})

	// ---- api bridge command
	eb.register_model_and_position_command("_executeDocumentRenameProvider", proc(services: ^platform.Services, model: ^ec.Text_Model, position: ec.Position, args: []base.Js_Value) -> ^base.Promise(base.Js_Value) {
		if len(args) == 0 do return lf_command_error("Unexpected type")
		new_name, ok := args[0].(string)
		if !ok do return lf_command_error("Unexpected type")
		return lf_command_map(rename(lf_features(services), model, position, lf_utf16(new_name)), js_rename_edits)
	})
	eb.register_model_and_position_command("_executePrepareRename", proc(services: ^platform.Services, model: ^ec.Text_Model, position: ec.Position, _: []base.Js_Value) -> ^base.Promise(base.Js_Value) {
		location := rename_prepare(lf_features(services), model, position)
		accepted := base.promise_map(location, nil, proc(_: rawptr, l: ec.Rename_Location) -> (ec.Rename_Location, base.Error) {
			return l, base.error_clone(base.error_create(l.reject_reason)) if l.reject_reason != "" else nil
		})
		base.promise_release(location)
		return lf_command_map(accepted, proc(l: ec.Rename_Location) -> base.Js_Value {
			o := lf_js_object()
			base.js_object_set(o, "range", lf_js_range(l.range))
			base.js_object_set(o, "text", base.js_string(lf_utf8(l.text)))
			return o
		})
	})

	n := platform.configuration_node_create(ec.EDITOR_CONFIGURATION_ID, ec.EDITOR_CONFIGURATION_TITLE, ec.EDITOR_CONFIGURATION_ORDER, ec.EDITOR_CONFIGURATION_SCOPE)
	platform.configuration_node_add_property(n, "editor.rename.enablePreview", {
		scope       = .Language_Overridable,
		type        = {.Boolean},
		default     = true,
		description = "Enable/disable the ability to preview changes before renaming",
	})
	platform.configuration_registry_register_configuration(platform.get_configuration_registry(), n)
}
