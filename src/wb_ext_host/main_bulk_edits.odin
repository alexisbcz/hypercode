// Ported from vscode/src/vs/workbench/api/browser/mainThreadBulkEdits.ts (MIT)
package wb_ext_host

import "core:encoding/base64"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import x "hc:ext_host"
import "hc:platform"

@(private, rodata)
bulk_edits_methods := [?]x.Method{{"$tryApplyWorkspaceEdit", try_apply_workspace_edit}, {"$tryApplyWorkspaceEditSequence", try_apply_sequence}}

@(private = "file")
applied :: proc(r: eb.Bulk_Edit_Result) -> x.Rpc_Value {return x.rpc_json(r.is_applied)}

// `problem` is for what this editor does not have. Everything borrows from `v` or is temporary; call entries_release after use.
@(private)
edits_from_js :: proc(v: base.Js_Value) -> (edits: []ec.Workspace_Edit_Entry, problem: string) {
	list := x.js_items(v, "edits")
	out := make([dynamic]ec.Workspace_Edit_Entry, context.temp_allocator)
	for e in list {
		metadata: Maybe(ec.Workspace_Edit_Metadata)
		if m := x.js_get(e, "metadata"); m != nil do metadata = ec.Workspace_Edit_Metadata{needs_confirmation = x.js_bool(m, "needsConfirmation"), label = x.js_text(m, "label"), description = x.js_text(m, "description")}
		if x.js_get(e, "cellEdit") != nil {
			entries_release(out[:])
			return nil, "Hypercode has no notebooks, so it cannot edit their cells."
		}
		if text := x.js_get(e, "textEdit"); text != nil {
			resource := x.uri_of(x.js_get(e, "resource")) or_continue
			t := ec.Workspace_Text_Edit {
				resource          = resource,
				text_edit         = {range = range_from_js(x.js_get(text, "range")), text = utf16(x.js_text(text, "text"))},
				insert_as_snippet = x.js_bool(text, "insertAsSnippet"),
				metadata          = metadata,
			}
			if keep, ok := x.js_get(text, "keepWhitespace").(bool); ok do t.keep_whitespace = keep
			if version, ok := x.js_get(e, "versionId").(f64); ok do t.version_id = int(version)
			if eol, ok := x.js_get(text, "eol").(f64); ok do t.text_edit.eol = .CRLF if eol == 1 else .LF
			append(&out, t)
			continue
		}
		f := ec.Workspace_File_Edit{metadata = metadata}
		if uri, ok := x.uri_of(x.js_get(e, "oldResource")); ok do f.old_resource = uri
		if uri, ok := x.uri_of(x.js_get(e, "newResource")); ok do f.new_resource = uri
		if o := x.js_get(e, "options"); o != nil {
			options := ec.Workspace_File_Edit_Options {
				overwrite            = x.js_bool(o, "overwrite"),
				ignore_if_not_exists = x.js_bool(o, "ignoreIfNotExists"),
				ignore_if_exists     = x.js_bool(o, "ignoreIfExists"),
				recursive            = x.js_bool(o, "recursive"),
				copy                 = x.js_bool(o, "copy"),
				folder               = x.js_bool(o, "folder"),
				skip_trash_bin       = x.js_bool(o, "skipTrashBin"),
			}
			switch x.js_text(o, "contents", "type") {
			case "base64":
				bytes, _ := base64.decode(x.js_text(o, "contents", "value"), allocator = heap())
				options.contents = base.promise_resolved(bytes, proc(b: []byte) {delete(b, heap())})
			case "dataTransferItem":
				entries_release(out[:])
				return nil, "Files of a drop cannot be created yet."
			}
			f.options = options
		}
		append(&out, f)
	}
	return out[:], ""
}

@(private)
entries_release :: proc(edits: []ec.Workspace_Edit_Entry) {
	for e in edits do if f, ok := e.(ec.Workspace_File_Edit); ok do if o, has := f.options.?; has && o.contents != nil do base.promise_release(o.contents)
}

@(private)
bulk_edit_service :: proc(s: ^Service) -> ^eb.Bulk_Edit_Service {return platform.services_get(s.w.services, eb.Bulk_Edit_Service)}

@(private = "file")
try_apply_workspace_edit :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	service := bulk_edit_service(s)
	edits, problem := edits_from_js(x.call_json(call, 0))
	defer entries_release(edits)
	if service == nil || problem != "" {
		x.call_error(call, problem if problem != "" else "The editors are not ready.")
		return
	}
	options := eb.Bulk_Edit_Options{undo_redo_group_id = x.call_int(call, 1), respect_auto_save_config = x.call_bool(call, 2)}
	if before, ok := x.call_json(call, 3).(bool); ok do options.undo_stop_before = before
	if after, ok := x.call_json(call, 4).(bool); ok do options.undo_stop_after = after
	answer(call, service.apply(service.data, edits, options), applied)
}

@(private = "file")
try_apply_sequence :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	service := bulk_edit_service(s)
	values := x.js_items(x.call_json(call, 0))
	steps := make([]eb.Bulk_Edit_Step, len(values), context.temp_allocator)
	defer for step in steps do entries_release(step.edits)
	if service == nil || service.apply_sequence == nil {
		x.call_reply(call, x.rpc_json(false))
		return
	}
	for v, i in values {
		problem: string
		steps[i].edits, problem = edits_from_js(x.js_get(v, "edit"))
		if problem != "" {
			x.call_error(call, problem)
			return
		}
		if before, ok := x.js_get(v, "undoStopBefore").(bool); ok do steps[i].undo_stop_before = before
		if after, ok := x.js_get(v, "undoStopAfter").(bool); ok do steps[i].undo_stop_after = after
	}
	answer(call, service.apply_sequence(service.data, steps, {}), applied)
}
