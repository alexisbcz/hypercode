// Ported from vscode/src/vs/editor/common/editorAction.ts (MIT)
package editor_common

import "hc:base"
import "hc:platform"

// `IEditorAction` and `InternalEditorAction`. The strings are borrowed.
Editor_Action :: struct {
	id:                  string,
	label:               string,
	alias:               string,
	metadata:            ^platform.Command_Metadata, // may be nil
	precondition:        ^platform.Context_Key_Expression, // nil = always supported
	data:                rawptr,
	run:                 proc(data: rawptr, args: base.Js_Value) -> ^base.Promise(struct{}),
	context_key_service: ^platform.Context_Key_Service,
}

editor_action_is_supported :: proc(a: ^Editor_Action) -> bool {
	return platform.context_key_service_context_matches_rules(a.context_key_service, a.precondition)
}

// Does nothing if the action is not supported. The caller owns the promise.
editor_action_run :: proc(a: ^Editor_Action, args: base.Js_Value = nil) -> ^base.Promise(struct{}) {
	if !editor_action_is_supported(a) do return base.promise_resolved(struct{}{})
	return a.run(a.data, args)
}
