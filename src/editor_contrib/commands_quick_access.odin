// Ported from vscode/src/vs/editor/contrib/quickAccess/browser/commandsQuickAccess.ts (MIT)
package editor_contrib

import "core:strings"
import "hc:base"
import eb "hc:editor_browser"
import pui "hc:platform_ui"

// The base of a command palette that has the actions of an editor. Embed it as the first field, call
// pui.commands_quick_access_provider_init and set `get_command_picks`, which may use
// editor_commands_quick_access_get_code_editor_picks.
Editor_Commands_Quick_Access :: struct {
	using commands:                 pui.Commands_Quick_Access_Provider, // first field
	get_active_text_editor_control: proc(p: ^Editor_Commands_Quick_Access) -> ^eb.Code_Editor, // may return nil
}

// The supported actions of the active editor. Everything is allocated with `allocator`, an arena by preference: `drop` of the
// pui.Picks frees it.
editor_commands_quick_access_get_code_editor_picks :: proc(p: ^Editor_Commands_Quick_Access, allocator := context.allocator) -> []^pui.Quick_Pick_Item {
	editor := p.get_active_text_editor_control(p)
	if editor == nil do return nil
	actions := eb.code_editor_get_supported_actions(editor, context.temp_allocator)
	picks := make([]^pui.Quick_Pick_Item, len(actions), allocator)
	for action, i in actions {
		pick := new(pui.Command_Quick_Pick, allocator)
		label := base.strip_icons(action.label, context.temp_allocator)
		pick.command_id = strings.clone(action.id, allocator)
		pick.command_alias = strings.clone(action.alias, allocator)
		pick.label = base.string_to_utf16(label if label != "" else action.id, allocator)
		if action.metadata != nil && action.metadata.description != "" {
			description := strings.clone(action.metadata.description, allocator)
			pick.command_description = {value = description, original = description}
		}
		picks[i] = pick
	}
	return picks
}
