// Ported from vscode/src/vs/editor/contrib/parameterHints/browser/provideSignatureHelp.ts (MIT)
package editor_contrib

import "base:runtime"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

PARAMETER_HINTS_VISIBLE := platform.Raw_Context_Key{key = "parameterHintsVisible", default_value = false}
PARAMETER_HINTS_MULTIPLE_SIGNATURES := platform.Raw_Context_Key{key = "parameterHintsMultipleSignatures", default_value = false}

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

@(private = "file")
Result :: Maybe(ec.Signature_Help_Result)

// The first answer of the providers. The caller disposes of the result, also when it does not need it any more. The context is borrowed
// until the promise settles, and longer after a cancellation: `active_signature_help` is only for the providers' first moment.
provide_signature_help :: proc(
	registry: ^ec.Language_Feature_Registry(ec.Signature_Help_Provider),
	model: ^ec.Text_Model,
	position: ec.Position,
	help_context: ec.Signature_Help_Context,
	token: base.Cancellation_Token,
) -> ^base.Promise(Maybe(ec.Signature_Help_Result)) {
	Ask :: struct {
		position:     ec.Position,
		help_context: ec.Signature_Help_Context,
		character:    [2]u16,
	}
	a := new(Ask, heap())
	a.position = position
	a.help_context = help_context
	n := copy(a.character[:], transmute([]u16)help_context.trigger_character)
	a.help_context.trigger_character = transmute(string16)a.character[:n]
	return ask_providers_in_order(registry, model, token, a, proc(data: rawptr, provider: ^ec.Signature_Help_Provider, model: ^ec.Text_Model, token: base.Cancellation_Token) -> ^base.Promise(Maybe(ec.Signature_Help_Result)) {
		a := cast(^Ask)data
		return provider.provide_signature_help(provider.data, model, a.position, token, a.help_context)
	}, proc(value: Maybe(ec.Signature_Help_Result)) -> bool {return value != nil}, proc(data: rawptr) {
		free(data, heap())
	}, proc(value: Maybe(ec.Signature_Help_Result)) {
		if result, ok := value.?; ok do ec.result_dispose(result.disposer)
	})
}

@(private = "file")
help_to_js :: proc(help: ec.Signature_Help, allocator: runtime.Allocator) -> base.Js_Value {
	text :: proc(s: string16, allocator: runtime.Allocator) -> base.Js_Value {return base.js_string(base.utf16_to_string(s, context.temp_allocator), allocator)}
	signatures := base.js_array_create(allocator)
	for signature in help.signatures {
		parameters := base.js_array_create(allocator)
		for parameter in signature.parameters {
			p := base.js_object_create(allocator)
			switch label in parameter.label {
			case string16: base.js_object_set(p, "label", text(label, allocator))
			case [2]int:
				offsets := base.js_array_create(allocator)
				append(&offsets.items, f64(label[0]), f64(label[1]))
				base.js_object_set(p, "label", offsets)
			}
			if parameter.documentation != nil do base.js_object_set(p, "documentation", suggest_documentation_to_js(parameter.documentation, allocator))
			append(&parameters.items, p)
		}
		s := base.js_object_create(allocator)
		base.js_object_set(s, "label", text(signature.label, allocator))
		if signature.documentation != nil do base.js_object_set(s, "documentation", suggest_documentation_to_js(signature.documentation, allocator))
		base.js_object_set(s, "parameters", parameters)
		if active, ok := signature.active_parameter.?; ok do base.js_object_set(s, "activeParameter", f64(active))
		append(&signatures.items, s)
	}
	o := base.js_object_create(allocator)
	base.js_object_set(o, "signatures", signatures)
	base.js_object_set(o, "activeSignature", f64(help.active_signature))
	base.js_object_set(o, "activeParameter", f64(help.active_parameter))
	return o
}

// `_executeSignatureHelpProvider`. Called by register_parameter_hints.
@(private)
provide_signature_help_register_command :: proc() {
	_ = eb.register_model_and_position_command("_executeSignatureHelpProvider", proc(services: ^platform.Services, model: ^ec.Text_Model, position: ec.Position, args: []base.Js_Value) -> ^base.Promise(base.Js_Value) {
		features := platform.services_get(services, ec.Language_Features_Service)
		if features == nil do return base.promise_rejected(base.Js_Value, base.error_create("There are no language features"))
		help_context := ec.Signature_Help_Context{trigger_kind = .Invoke}
		if len(args) > 0 do if character, ok := args[0].(string); ok do help_context.trigger_character = base.string_to_utf16(character, context.temp_allocator)

		Execute :: struct {
			help: ^base.Promise(Result),
			out:  ^base.Promise(base.Js_Value),
		}
		finish :: proc(x: ^Execute) {
			base.promise_release(x.help)
			base.promise_release(x.out)
			free(x, heap())
		}
		x := new(Execute, heap())
		x.out = platform.command_result_create()
		x.help = provide_signature_help(&features.signature_help_provider, model, position, help_context, nil)
		out := base.promise_retain(x.out)
		base.promise_then(x.help, x, proc(data: rawptr, value: Result, err: base.Error) {
			x := cast(^Execute)data
			if err != nil {
				base.promise_reject(x.out, err)
			} else if result, ok := value.?; ok {
				base.promise_resolve(x.out, help_to_js(result.value, platform.command_result_allocator()))
				ec.result_dispose(result.disposer)
			} else {
				base.promise_resolve(x.out, nil)
			}
			finish(x)
		}, proc(data: rawptr) {finish(cast(^Execute)data)})
		return out
	})
}
