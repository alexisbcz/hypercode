// Ported from vscode/src/vs/editor/contrib/codeAction/browser/codeActionKeybindingResolver.ts (MIT)
package editor_contrib

import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

// The keybinding that runs actions like this one; borrowed until the keybindings change.
code_action_resolve_keybinding :: proc(service: ^platform.Keybinding_Service, action: ^ec.Code_Action) -> Maybe(base.Resolved_Keybinding) {
	if service == nil || action.kind == "" do return nil
	kind := base.Hierarchical_Kind{action.kind}
	best: ^platform.Resolved_Keybinding_Item
	best_kind: base.Hierarchical_Kind
	#reverse for item in platform.keybinding_service_get_keybindings(service) {
		if item.resolved_keybinding == nil do continue
		args: Code_Action_Command_Args
		// Special case the commands which come built-in and don't use arguments
		switch item.command {
		case ORGANIZE_IMPORTS_COMMAND_ID: args.kind = CODE_ACTION_KIND_SOURCE_ORGANIZE_IMPORTS
		case FIX_ALL_COMMAND_ID: args.kind = CODE_ACTION_KIND_SOURCE_FIX_ALL
		case REFACTOR_COMMAND_ID, CODE_ACTION_COMMAND_ID, SOURCE_ACTION_COMMAND_ID:
			args = code_action_command_args_from_user(item.command_args, base.HIERARCHICAL_KIND_NONE, .Never)
		case: continue
		}
		if !base.hierarchical_kind_contains(args.kind, kind) || args.preferred && !action.is_preferred do continue
		// Select the more specific binding
		if best == nil || base.hierarchical_kind_contains(best_kind, args.kind) do best, best_kind = item, args.kind
	}
	return best.resolved_keybinding if best != nil else nil
}
