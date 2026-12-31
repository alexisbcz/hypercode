// Ported from vscode/src/vs/editor/contrib/codeAction/browser/codeActionCommands.ts (MIT)
package editor_contrib

import "core:fmt"
import "core:strings"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

// /(\s|^)kind\b/
@(private = "file")
supports :: proc(kind: base.Hierarchical_Kind) -> ^platform.Context_Key_Expression {
	pattern, _ := strings.replace_all(kind.value, ".", `\.`, context.temp_allocator)
	return platform.context_key_expr_regex(SUPPORTED_CODE_ACTIONS.key, strings.concatenate({`(\s|^)`, pattern, `\b`}, context.temp_allocator))
}

@(private = "file")
trigger :: proc(editor: ^eb.Code_Editor, not_available_message: string, source: Code_Action_Trigger_Source, filter := Code_Action_Filter{}, auto_apply := Code_Action_Auto_Apply.Unspecified) {
	if controller := code_action_controller_get(editor); controller != nil {
		code_action_controller_manual_trigger_at_current_position(controller, not_available_message, source, filter, auto_apply)
	}
}

// "No preferred refactorings for 'x' available"
@(private = "file")
none_message :: proc(what: string, args: Code_Action_Command_Args, user_args: base.Js_Value) -> string {
	preferred := "preferred " if args.preferred else ""
	if o, is_object := user_args.(^base.Js_Object); is_object && o != nil {
		if kind, is_string := base.js_object_get(o, "kind").(string); is_string do return fmt.tprintf("No %s%s for '%s' available", preferred, what, kind)
	}
	return fmt.tprintf("No %s%s available", preferred, what)
}

@(private = "file")
ARGUMENTS_SCHEMA :: `{
	"type": "object",
	"properties": {
		"kind": { "type": "string", "description": "Kind of the code action to run." },
		"apply": {
			"type": "string",
			"description": "Controls when the returned actions are applied.",
			"default": "ifSingle",
			"enum": ["first", "ifSingle", "never"],
			"enumDescriptions": [
				"Always apply the first returned code action.",
				"Apply the first returned code action if it is the only one.",
				"Do not apply the returned code actions."
			]
		},
		"preferred": {
			"type": "boolean",
			"default": false,
			"description": "Controls if only preferred code actions should be returned."
		}
	}
}`

@(private)
register_code_action_commands :: proc() {
	writable := ec.editor_context_writable()
	can_run := platform.context_key_expr_and(writable, platform.raw_context_key_expr(ec.EDITOR_CONTEXT_HAS_CODE_ACTIONS_PROVIDER))
	text_input_focus := platform.raw_context_key_expr(ec.EDITOR_CONTEXT_TEXT_INPUT_FOCUS)
	key :: proc(modifiers: u32, code: base.Key_Code) -> u32 {return modifiers | u32(code)}

	_ = eb.register_editor_action2({
		id           = QUICK_FIX_COMMAND_ID,
		title        = platform.command_title("Quick Fix..."),
		precondition = can_run,
		icon         = base.CODICON_LIGHT_BULB,
		f1           = true,
		keybinding   = {{when_ = text_input_focus, primary = key(base.KEY_MOD_CTRL_CMD, .Period), weight = P2_WEIGHT}},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: []any) -> ^base.Promise(base.Js_Value) {
		trigger(editor, "No code actions available", .Quick_Fix)
		return nil
	})

	eb.register_editor_command({id = CODE_ACTION_COMMAND_ID, precondition = can_run, metadata = p2_metadata("Trigger a code action", ARGUMENTS_SCHEMA)}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, user_args: base.Js_Value) -> ^base.Promise(struct{}) {
		args := code_action_command_args_from_user(user_args, base.HIERARCHICAL_KIND_EMPTY, .If_Single)
		trigger(editor, none_message("code actions", args, user_args), .Default, {
			include                        = args.kind,
			include_source_actions         = true,
			only_include_preferred_actions = args.preferred,
		}, args.apply)
		return nil
	})

	eb.register_editor_action({
		id                = REFACTOR_COMMAND_ID,
		label             = "Refactor...",
		precondition      = can_run,
		metadata          = p2_metadata("Refactor...", ARGUMENTS_SCHEMA),
		kb_opts           = {{
			kb_expr = text_input_focus,
			primary = key(base.KEY_MOD_CTRL_CMD | base.KEY_MOD_SHIFT, .Key_R),
			mac     = platform.Platform_Keys{primary = key(base.KEY_MOD_WIN_CTRL | base.KEY_MOD_SHIFT, .Key_R)},
			weight  = P2_WEIGHT,
		}},
		context_menu_opts = {{group = "1_modification", order = 2, when_ = platform.context_key_expr_and(writable, supports(CODE_ACTION_KIND_REFACTOR))}},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, user_args: base.Js_Value) -> ^base.Promise(struct{}) {
		args := code_action_command_args_from_user(user_args, CODE_ACTION_KIND_REFACTOR, .Never)
		trigger(editor, none_message("refactorings", args, user_args), .Refactor, {
			include                        = args.kind if base.hierarchical_kind_contains(CODE_ACTION_KIND_REFACTOR, args.kind) else base.HIERARCHICAL_KIND_NONE,
			only_include_preferred_actions = args.preferred,
		}, args.apply)
		return nil
	})

	eb.register_editor_action({
		id                = SOURCE_ACTION_COMMAND_ID,
		label             = "Source Action...",
		precondition      = can_run,
		metadata          = p2_metadata("Source Action...", ARGUMENTS_SCHEMA),
		context_menu_opts = {{group = "1_modification", order = 2.1, when_ = platform.context_key_expr_and(writable, supports(CODE_ACTION_KIND_SOURCE))}},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, user_args: base.Js_Value) -> ^base.Promise(struct{}) {
		args := code_action_command_args_from_user(user_args, CODE_ACTION_KIND_SOURCE, .Never)
		trigger(editor, none_message("source actions", args, user_args), .Source_Action, {
			include                        = args.kind if base.hierarchical_kind_contains(CODE_ACTION_KIND_SOURCE, args.kind) else base.HIERARCHICAL_KIND_NONE,
			include_source_actions         = true,
			only_include_preferred_actions = args.preferred,
		}, args.apply)
		return nil
	})

	eb.register_editor_action({
		id           = ORGANIZE_IMPORTS_COMMAND_ID,
		label        = "Organize Imports",
		precondition = platform.context_key_expr_and(writable, supports(CODE_ACTION_KIND_SOURCE_ORGANIZE_IMPORTS)),
		metadata     = p2_metadata("Organize imports in the current file. Also called 'Optimize Imports' by some tools"),
		kb_opts      = {{kb_expr = text_input_focus, primary = key(base.KEY_MOD_SHIFT | base.KEY_MOD_ALT, .Key_O), weight = P2_WEIGHT}},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		trigger(editor, "No organize imports action available", .Organize_Imports, {include = CODE_ACTION_KIND_SOURCE_ORGANIZE_IMPORTS, include_source_actions = true}, .If_Single)
		return nil
	})

	eb.register_editor_action({
		id           = FIX_ALL_COMMAND_ID,
		label        = "Fix All",
		precondition = platform.context_key_expr_and(writable, supports(CODE_ACTION_KIND_SOURCE_FIX_ALL)),
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		trigger(editor, "No fix all action available", .Fix_All, {include = CODE_ACTION_KIND_SOURCE_FIX_ALL, include_source_actions = true}, .If_Single)
		return nil
	})

	eb.register_editor_action({
		id           = AUTO_FIX_COMMAND_ID,
		label        = "Auto Fix...",
		precondition = platform.context_key_expr_and(writable, supports(CODE_ACTION_KIND_QUICK_FIX)),
		kb_opts      = {{
			kb_expr = text_input_focus,
			primary = key(base.KEY_MOD_ALT | base.KEY_MOD_SHIFT, .Period),
			mac     = platform.Platform_Keys{primary = key(base.KEY_MOD_CTRL_CMD | base.KEY_MOD_ALT, .Period)},
			weight  = P2_WEIGHT,
		}},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		trigger(editor, "No auto fixes available", .Auto_Fix, {include = CODE_ACTION_KIND_QUICK_FIX, only_include_preferred_actions = true}, .If_Single)
		return nil
	})
}
