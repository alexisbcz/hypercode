// The choice of a formatter when a language has several, and the code actions that run when a file is saved. Formatting on save itself is
// a save participant of the workbench.
// Behaviour follows vscode/src/vs/workbench/contrib/format/browser/formatActionsMultiple.ts and
// contrib/codeEditor/browser/saveParticipants.ts (MIT).
package wb_language

import "core:fmt"
import "core:slice"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import contrib "hc:editor_contrib"
import "hc:platform"
import wb "hc:workbench"

@(private = "file")
DEFAULT_FORMATTER_SETTING :: "editor.defaultFormatter"
@(private = "file")
CODE_ACTIONS_SETTING :: "editor.codeActionsOnSave"
@(private = "file")
SAVE_FEATURE :: "language.codeActionsOnSave"

@(private)
register_format :: proc() {
	wb.register_disposable(contrib.formatting_conflicts_set_formatter_selector({select = select_formatter}))

	several := platform.context_key_expr_and(
		platform.context_key_expr_has(ec.EDITOR_CONTEXT_HAS_MULTIPLE_DOCUMENT_FORMATTING_PROVIDER.key),
		platform.context_key_expr_not("editorReadonly"),
	)
	command("editor.action.formatDocument.multiple", "Format Document With...", "", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> Value_Promise {
		format_with(w)
		return nil
	}, {when_ = several, menus = {{id = platform.MENU_EDITOR_CONTEXT, when_ = several, group = "1_modification", order = 1.31}}})
	command("hypercode.configureDefaultFormatter", "Configure Default Formatter...", "", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> Value_Promise {
		if model := active_model(w); model != nil do configure_formatter(w, model)
		return nil
	}, {when_ = platform.context_key_expr_has("editorHasDocumentFormattingProvider")})

	settings := [?]wb.Setting{{CODE_ACTIONS_SETTING, {
		type = {.Object, .Array},
		description = "Code actions that run when a file is saved, such as {\"source.organizeImports\": \"explicit\", \"source.fixAll\": \"always\"}. \"explicit\" runs them for a save by the user, \"always\" also when the window or the focus changes, \"never\" keeps them off. They do not run when a file is saved after a delay.",
		default = base.js_object_create(heap()),
		scope = .Language_Overridable,
	}}}
	wb.register_settings("editor", "Editor", 5, settings[:])
	wb.register_feature({id = SAVE_FEATURE, phase = .Ready, create = proc(_: rawptr, w: ^wb.Workbench) -> rawptr {
		store := wb.sh_new(base.Disposable_Store)
		store.items.allocator = heap()
		base.store_add(store, wb.text_files_register_save_participant(wb.editors_of(w).files, {id = "codeActionsOnSave", order = 50, participate = code_actions_on_save}))
		return store
	}, destroy = proc(instance: rawptr) {
		store := cast(^base.Disposable_Store)instance
		base.store_destroy(store)
		free(store, heap())
	}})
}

// ---- Formatters

@(private = "file")
overrides_of :: proc(model: ^ec.Text_Model) -> platform.Configuration_Overrides {
	return {resource = model.uri, override_identifier = ec.text_model_get_language_id(model)}
}

@(private = "file")
language_label :: proc(w: ^wb.Workbench, model: ^ec.Text_Model) -> string {
	id := ec.text_model_get_language_id(model)
	name := ec.language_service_get_language_name(w.editor_services.languages, id)
	return name if name != "" else id
}

// The window whose editors show the document.
@(private = "file")
window_of :: proc(model: ^ec.Text_Model) -> ^wb.Workbench {
	for w in wb.application().windows do if !w.closing && ec.model_service_get_model(w.editor_services.models, model.uri) == model do return w
	return nil
}

@(private = "file")
select_formatter :: proc(_: rawptr, formatters: []contrib.Formatter, document: ^ec.Text_Model, mode: contrib.Formatting_Mode, kind: contrib.Formatting_Kind) -> ^base.Promise(int) {
	w := window_of(document)
	if w == nil do return base.promise_resolved(0)
	wanted := wb.sh_text(platform.configuration_service_get_value(w.services.configuration, DEFAULT_FORMATTER_SETTING, overrides_of(document)))
	if wanted != "" {
		for f, i in formatters do if f.extension_id == wanted do return base.promise_resolved(i)
		// It may start later, or not work with this language: say so instead of using another one
		if mode == .Explicit {
			platform.notification_service_warn(w.services.notification, fmt.tprintf("'%s' is configured as default formatter but it cannot format '%s' files now.", wanted, language_label(w, document)))
			return base.promise_resolved(-1)
		}
		platform.notification_service_info(w.services.notification, fmt.tprintf("The default formatter '%s' cannot format '%s'.", wanted, base_name(document.uri)))
		return base.promise_resolved(-1)
	}
	if len(formatters) == 1 do return base.promise_resolved(0)

	// More than one, and nobody has chosen
	message := fmt.tprintf("There are multiple formatters for '%s' files. One of them should be configured as default formatter.", language_label(w, document))
	if mode == .Silent {
		platform.notification_service_info(w.services.notification, message)
		return base.promise_resolved(-1)
	}
	Asking :: struct {
		out: ^base.Promise(int),
	}
	asking := wb.sh_new(Asking)
	asking.out = base.promise_create(int)
	pick_formatter(w, document, formatters, "Select a default formatter", true, asking, proc(data: rawptr, w: ^wb.Workbench, model: ^ec.Text_Model, index: int) {
		asking := cast(^Asking)data
		base.promise_resolve(asking.out, index)
		base.promise_release(asking.out)
		free(asking, heap())
	})
	return base.promise_retain(asking.out)
}

@(private = "file")
Formatter_Pick :: struct {
	window:  int,
	uri:     base.Uri, // owned
	ids:     [dynamic]string, // owned
	save:    bool, // as the default
	data:    rawptr,
	call:    proc(data: rawptr, w: ^wb.Workbench, model: ^ec.Text_Model, index: int),
}

// `call` runs once, with -1 when nothing was chosen or the document is gone; the window and the document are nil then if they are.
@(private = "file")
pick_formatter :: proc(
	w: ^wb.Workbench, model: ^ec.Text_Model, formatters: []contrib.Formatter, placeholder: string, save: bool,
	data: rawptr, call: proc(data: rawptr, w: ^wb.Workbench, model: ^ec.Text_Model, index: int),
) {
	c := wb.sh_new(Formatter_Pick)
	c^ = {window = w.id, uri = base.uri_clone(model.uri, heap()), save = save, data = data, call = call}
	c.ids.allocator = heap()
	wanted := wb.sh_text(platform.configuration_service_get_value(w.services.configuration, DEFAULT_FORMATTER_SETTING, overrides_of(model)))
	entries := make([dynamic]Pick, context.temp_allocator)
	active := 0
	for f, i in formatters {
		append(&c.ids, wb.sh_clone(f.extension_id))
		if f.extension_id == wanted do active = i
		append(&entries, Pick{label = f.display_name if f.display_name != "" else f.extension_id, description = "(default)" if f.extension_id == wanted && wanted != "" else ""})
	}
	pick(w, entries[:], placeholder, active, c, proc(data: rawptr, index: int) {
		c := cast(^Formatter_Pick)data
		defer {
			for id in c.ids do wb.sh_drop(id)
			delete(c.ids)
			base.uri_destroy(c.uri, heap())
			free(c, heap())
		}
		w := wb.application_get_window(c.window)
		model := ec.model_service_get_model(w.editor_services.models, c.uri) if w != nil && !w.closing else nil
		if model != nil && index >= 0 && c.save {
			ids := [1]string{ec.text_model_get_language_id(model)}
			p := platform.configuration_service_update_value(w.services.configuration, DEFAULT_FORMATTER_SETTING, base.js_string(c.ids[index], context.temp_allocator), {override_identifiers = ids[:]}, .User)
			defer base.promise_release(p)
			_ = base.promise_then(p, rawptr(uintptr(w.id)), proc(data: rawptr, _: struct{}, err: base.Error) {
				if w := wb.application_get_window(int(uintptr(data))); w != nil && err != nil do wb.sh_report(w, err)
			})
		}
		c.call(c.data, w, model, index if model != nil else -1)
	})
}

@(private = "file")
formatters_of :: proc(w: ^wb.Workbench, model: ^ec.Text_Model) -> []contrib.Formatter {
	return contrib.get_real_and_synthetic_document_formatters_ordered(w.editor_services.language_features, model, context.temp_allocator)
}

@(private = "file")
configure_formatter :: proc(w: ^wb.Workbench, model: ^ec.Text_Model) {
	formatters := formatters_of(w, model)
	if len(formatters) == 0 do return
	pick_formatter(w, model, formatters, "Select a default formatter", true, nil, proc(_: rawptr, _: ^wb.Workbench, _: ^ec.Text_Model, _: int) {})
}

@(private = "file")
format_with :: proc(w: ^wb.Workbench) {
	model := active_model(w)
	if model == nil do return
	formatters := formatters_of(w, model)
	if len(formatters) == 0 do return
	entries := slice.clone(formatters, context.temp_allocator)
	pick_formatter(w, model, entries, "Select a formatter", false, nil, proc(_: rawptr, w: ^wb.Workbench, model: ^ec.Text_Model, index: int) {
		if index < 0 do return
		formatters := formatters_of(w, model)
		if index >= len(formatters) do return // they changed while the list was open
		editor: ^eb.Code_Editor
		if w.editors.active_code_editor != nil do editor = w.editors.active_code_editor(w.editors.data)
		if code_editor_model(editor) != model do return
		p := contrib.format_document_with_provider(formatters[index], {editor = editor}, .Explicit, nil)
		defer base.promise_release(p)
		_ = base.promise_then(p, rawptr(uintptr(w.id)), proc(data: rawptr, _: bool, err: base.Error) {
			if w := wb.application_get_window(int(uintptr(data))); w != nil && err != nil do wb.sh_report(w, err)
		})
	})
}

// ---- Code actions on save

@(private = "file")
On_Save :: struct {
	w:        ^wb.Workbench,
	file:     ^wb.Text_File, // a reference
	kinds:    [dynamic]string, // owned; what still has to run, in order
	excludes: [dynamic]string, // owned
	at:       int,
	set:      ^contrib.Code_Action_Set, // a reference: the actions of kinds[at]
	action:   int,
	cancel:   ^base.Cancellation_Token_Source,
	out:      ^base.Promise(struct{}),
}

@(private = "file")
code_actions_on_save :: proc(_: rawptr, w: ^wb.Workbench, file: ^wb.Text_File, reason: wb.Editor_Save_Reason) -> ^base.Promise(struct{}) {
	if reason == .Auto || file.model == nil do return nil
	setting := platform.configuration_service_get_value(w.services.configuration, CODE_ACTIONS_SETTING, overrides_of(file.model))
	kinds := make([dynamic]string, context.temp_allocator)
	excludes := make([dynamic]string, context.temp_allocator)
	wanted := make([dynamic]string, context.temp_allocator) // of the kinds that run for this reason
	#partial switch s in setting {
	case ^base.Js_Array:
		if reason != .Explicit do return nil
		for item in s.items do if kind := wb.sh_text(item); kind != "" {
			append(&kinds, kind)
			append(&wanted, kind)
		}
	case ^base.Js_Object:
		cursor: base.Js_Map_Cursor
		for kind, value in base.js_map_next(&s.props, &cursor) {
			when_, on := "", false
			#partial switch v in value {
			case bool: when_ = "explicit" if v else "never"
			case string: when_ = v
			}
			switch when_ {
			case "always": on = true
			case "explicit": on = reason == .Explicit
			case "never":
				append(&excludes, kind)
				continue
			case: continue
			}
			append(&kinds, kind)
			if on do append(&wanted, kind)
		}
		// Fixes first: they can make an import unused
		slice.stable_sort_by(wanted[:], proc(a, b: string) -> bool {
			fix := contrib.CODE_ACTION_KIND_SOURCE_FIX_ALL
			return base.hierarchical_kind_contains(fix, {a}) && !base.hierarchical_kind_contains(fix, {b})
		})
	}
	s := wb.sh_new(On_Save)
	s.kinds.allocator, s.excludes.allocator = heap(), heap()
	outer: for kind in wanted {
		// "source" includes "source.fixAll"
		for other in kinds do if other != kind && base.hierarchical_kind_contains({other}, {kind}) do continue outer
		append(&s.kinds, wb.sh_clone(kind))
	}
	if len(s.kinds) == 0 {
		delete(s.kinds)
		free(s, heap())
		return nil
	}
	for kind in excludes do append(&s.excludes, wb.sh_clone(kind))
	s.w, s.file, s.out = w, wb.text_file_retain(file), base.promise_create(struct{})
	s.cancel = base.cancellation_token_source_create()
	out := base.promise_retain(s.out)
	ask_actions(s)
	return out
}

@(private = "file")
on_save_end :: proc(s: ^On_Save) {
	if s.set != nil do contrib.code_action_set_release(s.set)
	base.cancellation_token_source_destroy(s.cancel)
	wb.text_file_release(s.file)
	for kind in s.kinds do wb.sh_drop(kind)
	for kind in s.excludes do wb.sh_drop(kind)
	delete(s.kinds)
	delete(s.excludes)
	base.promise_resolve(s.out, struct{}{})
	base.promise_release(s.out)
	free(s, heap())
}

@(private = "file")
ask_actions :: proc(s: ^On_Save) {
	if s.at >= len(s.kinds) || s.file.model == nil || s.w.closing {
		on_save_end(s)
		return
	}
	excludes := make([]base.Hierarchical_Kind, len(s.excludes), context.temp_allocator)
	for kind, i in s.excludes do excludes[i] = {kind}
	r := ec.text_model_get_full_model_range(s.file.model)
	trigger := contrib.Code_Action_Trigger {
		type = .Auto, trigger_action = .On_Save,
		filter = {include = base.Hierarchical_Kind{s.kinds[s.at]}, excludes = excludes, include_source_actions = true},
	}
	selection := ec.selection_create(r.start_line_number, r.start_column, r.end_line_number, r.end_column)
	p := contrib.get_code_actions(&s.w.editor_services.language_features.code_action_provider, s.file.model, selection, trigger, base.cancellation_token_source_token(s.cancel))
	defer base.promise_release(p)
	_ = wb.sh_then(p, s, proc(data: rawptr, set: ^contrib.Code_Action_Set, err: base.Error) {
		s := cast(^On_Save)data
		if err == nil && set != nil do s.set = contrib.code_action_set_retain(set)
		s.action = 0
		run_actions(s)
	})
}

// One after the other. An action that fails does not stop the others.
@(private = "file")
run_actions :: proc(s: ^On_Save) {
	if s.set == nil || s.action >= len(s.set.valid_actions) {
		if s.set != nil do contrib.code_action_set_release(s.set)
		s.set = nil
		s.at += 1
		ask_actions(s)
		return
	}
	item := s.set.valid_actions[s.action]
	s.action += 1
	p := contrib.apply_code_action(s.w.services, item, .On_Save, token = base.cancellation_token_source_token(s.cancel))
	defer base.promise_release(p)
	_ = wb.sh_then(p, s, proc(data: rawptr, _: struct{}, _: base.Error) {run_actions(cast(^On_Save)data)})
}
