// Ported from vscode/src/vs/workbench/services/actions/common/menusExtensionPoint.ts (MIT)
// "contributes.commands" and "contributes.menus" of the enabled extensions. The commands exist before the extension runs; the first use
// activates it. Settings, keybindings, languages, themes and snippets belong to wb_extensions.
package wb_ext_host

import "base:runtime"
import "core:mem/virtual"
import "core:strconv"
import "core:strings"
import "hc:base"
import x "hc:ext_host"
import "hc:platform"
import wb "hc:workbench"

@(private = "file")
registered: base.Disposable_Store

@(private = "file")
Menu_Place :: struct {
	name: string,
	id:   platform.Menu_Id,
}

// Places that exist in the editor. The rest is in docs/gaps/wb_ext_host.md.
@(private = "file", rodata)
PLACES := [?]Menu_Place {
	{"commandPalette", platform.MENU_COMMAND_PALETTE},
	{"editor/context", platform.MENU_EDITOR_CONTEXT},
	{"editor/title", platform.MENU_EDITOR_TITLE},
	{"editor/title/run", platform.MENU_EDITOR_TITLE_RUN},
	{"editor/title/context", platform.MENU_EDITOR_TITLE_CONTEXT},
	{"explorer/context", platform.MENU_EXPLORER_CONTEXT},
	{"view/title", platform.MENU_VIEW_TITLE},
	{"scm/title", platform.MENU_SCM_TITLE},
	{"scm/resourceState/context", platform.MENU_SCM_RESOURCE_CONTEXT},
	{"scm/resourceFolder/context", platform.MENU_SCM_RESOURCE_FOLDER_CONTEXT},
	{"scm/resourceGroup/context", platform.MENU_SCM_RESOURCE_GROUP_CONTEXT},
}

@(private)
contributed_commands :: proc(manifest: base.Js_Value) -> []base.Js_Value {
	v := x.js_get(manifest, "contributes", "commands")
	if _, single := v.(^base.Js_Object); single do return x.js_items(x.js_array(v))
	return x.js_items(v)
}

// Texts of menu items are borrowed by the registry and by menus that are open, so what a list of extensions needed stays until the end.
@(private = "file")
texts :: proc() -> runtime.Allocator {
	@(static) arena: virtual.Arena
	return virtual.arena_allocator(&arena)
}

@(private = "file")
title_of :: proc(v: base.Js_Value) -> string {
	if t, ok := v.(string); ok do return t
	return x.js_text(v, "value")
}

@(private = "file")
expression :: proc(v: base.Js_Value, key: string) -> ^platform.Context_Key_Expression {
	text := x.js_text(v, key)
	return platform.context_key_expr_deserialize(strings.clone(text, texts())) if text != "" else nil
}

@(private)
contributions_update :: proc() {
	registered.items.allocator = heap()
	base.store_clear(&registered)
	actions := make(map[string]platform.Command_Action, context.temp_allocator)
	extensions := make([dynamic]^x.Extension, context.temp_allocator)
	defer for e in extensions do x.extension_destroy(e)
	for f in folders do if e, _ := x.extension_read(f); e != nil do append(&extensions, e)

	for e in extensions do if e.has_code do for c in contributed_commands(e.manifest) {
		id := x.js_text(c, "command")
		title := title_of(x.js_get(c, "title"))
		if id == "" || title == "" || id in actions do continue
		if _, exists := platform.commands_registry_get_command(id); exists && platform.menu_registry_get_command(id).id != "" do continue // the editor has it
		action := platform.Command_Action {
			id           = strings.clone(id, texts()),
			title        = platform.command_title(strings.clone(title, texts())),
			category     = {value = strings.clone(title_of(x.js_get(c, "category")), texts())},
			precondition = expression(c, "enablement"),
		}
		if short := title_of(x.js_get(c, "shortTitle")); short != "" do action.short_title = platform.command_title(strings.clone(short, texts()))
		if icon := x.js_text(c, "icon"); strings.has_prefix(icon, "$(") && strings.has_suffix(icon, ")") do action.icon = base.Theme_Icon{id = strings.clone(icon[2:len(icon) - 1], texts())}
		actions[action.id] = action
		base.store_add(&registered, extension_command_register(action.id))
		base.store_add(&registered, platform.menu_registry_add_command(action))
	}

	in_palette := make(map[string]bool, context.temp_allocator)
	for e in extensions do for place in PLACES {
		for item in x.js_items(e.manifest, "contributes", "menus", place.name) {
			action, known := actions[x.js_text(item, "command")]
			if !known {
				// Items may also show a command of the editor
				action = platform.menu_registry_get_command(x.js_text(item, "command"))
				if action.id == "" do continue
			}
			m := platform.Menu_Item{command = action, when_ = expression(item, "when")}
			if alt, has_alt := actions[x.js_text(item, "alt")]; has_alt do m.alt = alt
			group := x.js_text(item, "group")
			if at := strings.last_index_byte(group, '@'); at > 0 {
				m.order = strconv.parse_f64(group[at + 1:]) or_else 0
				group = group[:at]
			}
			m.group = strings.clone(group, texts())
			if place.name == "commandPalette" do in_palette[action.id] = true
			base.store_add(&registered, platform.menu_registry_append_menu_item(place.id, m))
		}
	}
	for id, action in actions do if id not_in in_palette {
		base.store_add(&registered, platform.menu_registry_append_menu_item(platform.MENU_COMMAND_PALETTE, platform.Menu_Item{command = action}))
	}
}
