// Ported from monaco-editor/monaco-lsp-client/src/adapters/languageFeatures/LspCodeActionFeature.ts (MIT)
// and CodeActionAdapter of vscode/src/vs/workbench/api/common/extHostLanguageFeatures.ts (MIT)
package editor_lsp

import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:lsp"
import "hc:platform"

@(private = "file")
MAX_CONTEXT_DIAGNOSTICS :: 1000

@(private = "file")
Code_Action_Data :: struct {
	query:  ^Query,
	action: ^lsp.Code_Action,
}

@(private)
register_code_actions :: proc(f: ^Features) {
	base.store_add(&f.store, lsp.capabilities_registry_register_handler(f.client.capabilities, lsp.CAPABILITY_TEXT_DOCUMENT_CODE_ACTION, true, f, proc(data: rawptr, options: ^lsp.Code_Action_Registration_Options) -> base.Disposable {
		self := cast(^Features)data
		r := registration_create(self, options.document_selector, options.resolve_provider.? or_else false)
		allocator := registration_allocator(r)
		kinds := options.code_action_kinds.? or_else nil
		names := make([]string, len(kinds), allocator)
		for kind, i in kinds do names[i] = strings.clone(string(kind), allocator)
		enroll(r, &self.features.code_action_provider, ec.Code_Action_Provider {
			data = r,
			display_name = strings.clone(self.client.options.name, allocator),
			extension_id = strings.clone(self.client.options.name, allocator),
			provide_code_actions = provide_code_actions,
			resolve_code_action = resolve_code_action if r.resolves else nil,
			provided_code_action_kinds = names if len(names) > 0 else nil,
		})
		return registration_disposable(r)
	}))
}

@(private = "file")
provide_code_actions :: proc(data: rawptr, model: ^ec.Text_Model, selection: ec.Selection, action_context: ec.Code_Action_Context, token: base.Cancellation_Token) -> ^base.Promise(Maybe(ec.Code_Action_List)) {
	q := query_begin(data, model, token)
	if q == nil do return nil
	range := lsp.document_translate_range(query_document(q), range_to_text(selection.range))
	how := lsp.Code_Action_Context {
		diagnostics = client_diagnostics_in_range(query_features(q).diagnostics, q.resource, range, MAX_CONTEXT_DIAGNOSTICS, q.allocator),
		trigger_kind = .Automatic if action_context.trigger == .Auto else .Invoked,
	}
	if action_context.only != "" {
		only := make([]lsp.Code_Action_Kind, 1, q.allocator)
		only[0] = lsp.Code_Action_Kind(strings.clone(action_context.only, q.allocator))
		how.only = only
	}
	params := lsp.Code_Action_Params{text_document = {q.uri}, range = range, context_ = how}
	return query_send(q, lsp.TEXT_DOCUMENT_CODE_ACTION, params, Maybe(ec.Code_Action_List), proc(q: ^Query, answer: Maybe([]lsp.Command_Or_Code_Action)) -> Maybe(ec.Code_Action_List) {
		list, ok := answer.?
		if !ok || len(list) == 0 do return nil
		actions := make([dynamic]ec.Code_Action, q.allocator)
		for &item in list do switch &v in item {
		case lsp.Command:
			if v.command == CSS_APPLY_CODE_ACTION {
				if action, is_edit := css_code_action(q, &v); is_edit do append(&actions, action)
				continue
			}
			// A forbidden command leaves nothing to run.
			command := resolve_command(q.registration.features, v, q.allocator)
			if command != nil do append(&actions, ec.Code_Action{title = v.title, command = command})
		case lsp.Code_Action:
			action := code_action_from_lsp(q, &v)
			action.data = new_clone(Code_Action_Data{q, &v}, q.allocator)
			append(&actions, action)
		}
		return ec.Code_Action_List{actions = actions[:]}
	})
}

// The CSS server answers with a command that VS Code's extension carries out: replace text of one document.
@(private = "file")
CSS_APPLY_CODE_ACTION :: "_css.applyCodeAction"

@(private = "file")
css_code_action :: proc(q: ^Query, command: ^lsp.Command) -> (out: ec.Code_Action, ok: bool) {
	arguments := command.arguments.? or_return
	if len(arguments) < 3 do return
	uri := arguments[0].(string) or_return
	edits: []lsp.Text_Edit
	d := lsp.Decoder{allocator = q.allocator}
	if !lsp.text_edit_array_from_js(&d, arguments[2], &edits) do return
	changes := make([]lsp.Map_Entry([]lsp.Text_Edit), 1, q.allocator)
	changes[0] = {uri, edits}
	out = {title = command.title, kind = "quickfix"}
	set_edit(q, &out, {changes = changes})
	return out, out.disabled == ""
}

@(private = "file")
code_action_from_lsp :: proc(q: ^Query, action: ^lsp.Code_Action) -> (out: ec.Code_Action) {
	out.title = action.title
	out.kind = string(action.kind.? or_else "")
	out.is_preferred = action.is_preferred.? or_else false
	if disabled, ok := action.disabled.?; ok do out.disabled = disabled.reason if disabled.reason != "" else "Not available"
	out.command = resolve_command(q.registration.features, action.command, q.allocator)
	if edit, ok := action.edit.?; ok do set_edit(q, &out, edit)
	diagnostics := action.diagnostics.? or_else nil
	if len(diagnostics) > 0 {
		out.diagnostics = make([]platform.Marker_Data, len(diagnostics), q.allocator)
		for &diagnostic, i in diagnostics do out.diagnostics[i] = marker_from_diagnostic(q, q.resource, &diagnostic, q.allocator)
	}
	return
}

@(private = "file")
set_edit :: proc(q: ^Query, out: ^ec.Code_Action, edit: lsp.Workspace_Edit) {
	entries, ok := workspace_edit_from_lsp(q, edit)
	if !ok {
		out.disabled = MALFORMED_EDIT
		out.command = nil
		return
	}
	out.edit = new_clone(ec.Workspace_Edit{entries}, q.allocator)
}

@(private = "file")
resolve_code_action :: proc(data: rawptr, action: ^ec.Code_Action, token: base.Cancellation_Token) -> ^base.Promise(Maybe(ec.Code_Action)) {
	original := cast(^Code_Action_Data)action.data
	if original == nil do return nil
	q := query_begin_resolve(original.query, token)
	if q == nil do return nil
	// The edit belongs to the text that the action was computed for.
	q.version = original.query.version
	q.state = new_clone(action^, q.allocator)
	return query_send(q, lsp.CODE_ACTION_RESOLVE, original.action^, Maybe(ec.Code_Action), proc(q: ^Query, answer: lsp.Code_Action) -> Maybe(ec.Code_Action) {
		out := (cast(^ec.Code_Action)q.state)^
		if edit, ok := answer.edit.?; ok do set_edit(q, &out, edit)
		if answer.command != nil do out.command = resolve_command(q.registration.features, answer.command, q.allocator)
		return out
	})
}
