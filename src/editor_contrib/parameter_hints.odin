// Ported from vscode/src/vs/editor/contrib/parameterHints/browser/parameterHints.ts (MIT)
package editor_contrib

import "base:runtime"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

PARAMETER_HINTS_CONTROLLER_ID :: "editor.controller.parameterHints"

Parameter_Hints_Controller :: struct {
	editor:   ^eb.Code_Editor,
	model:    ^Parameter_Hints_Model,
	widget:   ^Parameter_Hints_Widget, // created when hints are shown for the first time
	listener: base.Disposable,
}

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

parameter_hints_controller_get :: proc(editor: ^eb.Code_Editor) -> ^Parameter_Hints_Controller {
	return cast(^Parameter_Hints_Controller)eb.code_editor_get_contribution(editor, PARAMETER_HINTS_CONTROLLER_ID)
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := new(Parameter_Hints_Controller, heap())
	c.editor = editor
	c.model = parameter_hints_model_create(editor, &platform.services_get(editor.services, ec.Language_Features_Service).signature_help_provider)
	c.listener = base.subscribe(&c.model.on_changed_hints, c, proc(data: rawptr, hints: ^ec.Signature_Help) {
		c := cast(^Parameter_Hints_Controller)data
		if hints != nil {
			if c.widget == nil do c.widget = parameter_hints_widget_create(c.editor, c.model)
			parameter_hints_widget_show(c.widget)
			parameter_hints_widget_render(c.widget, hints)
		} else if c.widget != nil {
			parameter_hints_widget_hide(c.widget)
		}
	})
	return {data = c, dispose = proc(data: rawptr) {
		c := cast(^Parameter_Hints_Controller)data
		base.dispose(&c.listener)
		if c.widget != nil do parameter_hints_widget_destroy(c.widget)
		parameter_hints_model_destroy(c.model)
		free(c, heap())
	}}
}

parameter_hints_controller_cancel :: proc(c: ^Parameter_Hints_Controller) {parameter_hints_model_cancel(c.model)}
parameter_hints_controller_previous :: proc(c: ^Parameter_Hints_Controller) {if c.widget != nil do parameter_hints_widget_previous(c.widget)}
parameter_hints_controller_next :: proc(c: ^Parameter_Hints_Controller) {if c.widget != nil do parameter_hints_widget_next(c.widget)}
parameter_hints_controller_trigger :: proc(c: ^Parameter_Hints_Controller, trigger: Parameter_Hints_Trigger_Context) {
	parameter_hints_model_trigger(c.model, trigger, 0)
}

register_parameter_hints :: proc() {
	platform.register_raw_context_keys(&PARAMETER_HINTS_VISIBLE, &PARAMETER_HINTS_MULTIPLE_SIGNATURES)
	parameter_hints_widget_register()
	provide_signature_help_register_command()
	eb.register_editor_contribution(PARAMETER_HINTS_CONTROLLER_ID, create, .Before_First_Interaction)

	WEIGHT :: int(platform.Keybinding_Weight.Editor_Contrib)
	expr :: platform.raw_context_key_expr
	key :: proc(k: base.Key_Code) -> u32 {return u32(k)}
	shift, alt, win_ctrl: u32 = base.KEY_MOD_SHIFT, base.KEY_MOD_ALT, base.KEY_MOD_WIN_CTRL

	eb.register_editor_action({
		id           = "editor.action.triggerParameterHints",
		label        = "Trigger Parameter Hints",
		precondition = expr(ec.EDITOR_CONTEXT_HAS_SIGNATURE_HELP_PROVIDER),
		kb_opts      = {{kb_expr = expr(ec.EDITOR_CONTEXT_TEXT_FOCUS), primary = base.KEY_MOD_CTRL_CMD | shift | key(.Space), weight = WEIGHT}},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		if c := parameter_hints_controller_get(editor); c != nil do parameter_hints_controller_trigger(c, {trigger_kind = .Invoke})
		return nil
	})

	register :: proc(id: string, precondition: ^platform.Context_Key_Expression, keys: platform.Keybindings, handler: proc(c: ^Parameter_Hints_Controller)) {
		eb.register_editor_command({
			id           = id,
			precondition = precondition,
			kb_opts      = {{keys = keys, kb_expr = platform.raw_context_key_expr(ec.EDITOR_CONTEXT_FOCUS), weight = WEIGHT + 75}},
		}, rawptr(handler), proc(data: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
			if c := parameter_hints_controller_get(editor); c != nil do (cast(proc(c: ^Parameter_Hints_Controller))data)(c)
			return nil
		})
	}
	register("closeParameterHints", expr(PARAMETER_HINTS_VISIBLE), {primary = key(.Escape), secondary = {shift | key(.Escape)}}, parameter_hints_controller_cancel)
	several := platform.context_key_expr_and(expr(PARAMETER_HINTS_VISIBLE), expr(PARAMETER_HINTS_MULTIPLE_SIGNATURES))
	register("showPrevParameterHint", several, {
		primary   = key(.Up_Arrow),
		secondary = {alt | key(.Up_Arrow)},
		mac       = platform.Platform_Keys{primary = key(.Up_Arrow), secondary = {alt | key(.Up_Arrow), win_ctrl | key(.Key_P)}},
	}, parameter_hints_controller_previous)
	register("showNextParameterHint", several, {
		primary   = key(.Down_Arrow),
		secondary = {alt | key(.Down_Arrow)},
		mac       = platform.Platform_Keys{primary = key(.Down_Arrow), secondary = {alt | key(.Down_Arrow), win_ctrl | key(.Key_N)}},
	}, parameter_hints_controller_next)
}
