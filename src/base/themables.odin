// Ported from vscode/src/vs/base/common/themables.ts (MIT)
package base

import "core:strings"

Theme_Color :: struct {
	id: string,
}

Theme_Icon :: struct {
	id:    string, // `name` or `name~modifier`
	color: Maybe(Theme_Color),
}

Theme_Icon_Modifier :: enum u8 {
	None,
	Disabled,
	Spin,
}

// `^([A-Za-z0-9-]+)(~[A-Za-z]+)?$`
@(private = "file")
split_id :: proc(id: string) -> (name, modifier: string, ok: bool) {
	tilde := strings.index_byte(id, '~')
	name = id if tilde < 0 else id[:tilde]
	if name == "" do return
	for c in transmute([]u8)name do switch c {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-':
	case: return
	}
	if tilde >= 0 {
		modifier = id[tilde + 1:]
		if modifier == "" do return
		for c in transmute([]u8)modifier do switch c {
		case 'a' ..= 'z', 'A' ..= 'Z':
		case: return
		}
	}
	return name, modifier, true
}

@(private = "file")
class_names :: proc(icon: Theme_Icon, prefix, separator: string, allocator := context.allocator) -> string {
	name, modifier, ok := split_id(icon.id)
	if !ok do name, modifier = CODICON_ERROR.id, ""
	if modifier == "" do return strings.concatenate({prefix, "codicon", separator, "codicon-", name}, allocator)
	return strings.concatenate(
		{prefix, "codicon", separator, "codicon-", name, separator, "codicon-modifier-", modifier},
		allocator,
	)
}

// The array and its strings are owned by the caller.
theme_icon_as_class_name_array :: proc(icon: Theme_Icon, allocator := context.allocator) -> []string {
	name, modifier, ok := split_id(icon.id)
	if !ok do name, modifier = CODICON_ERROR.id, ""
	out := make([]string, 2 if modifier == "" else 3, allocator)
	out[0] = strings.clone("codicon", allocator)
	out[1] = strings.concatenate({"codicon-", name}, allocator)
	if modifier != "" do out[2] = strings.concatenate({"codicon-modifier-", modifier}, allocator)
	return out
}

theme_icon_as_class_name :: proc(icon: Theme_Icon, allocator := context.allocator) -> string {
	return class_names(icon, "", " ", allocator)
}

theme_icon_as_css_selector :: proc(icon: Theme_Icon, allocator := context.allocator) -> string {
	return class_names(icon, ".", ".", allocator)
}

// Parses `$(name)` and `$(name~modifier)`. The id borrows from `str`.
theme_icon_from_string :: proc(str: string) -> (icon: Theme_Icon, ok: bool) #optional_ok {
	if !strings.has_prefix(str, "$(") || !strings.has_suffix(str, ")") do return
	id := str[2:len(str) - 1]
	split_id(id) or_return
	return Theme_Icon{id = id}, true
}

// Replaces the modifier. Drops the color, like upstream. The id is owned by the caller.
theme_icon_modify :: proc(icon: Theme_Icon, modifier: Theme_Icon_Modifier, allocator := context.allocator) -> Theme_Icon {
	id := icon.id
	if tilde := strings.last_index_byte(id, '~'); tilde >= 0 do id = id[:tilde]
	switch modifier {
	case .None: id = strings.clone(id, allocator)
	case .Disabled: id = strings.concatenate({id, "~disabled"}, allocator)
	case .Spin: id = strings.concatenate({id, "~spin"}, allocator)
	}
	return {id = id}
}

// Borrowed from the icon.
theme_icon_get_modifier :: proc(icon: Theme_Icon) -> Maybe(string) {
	tilde := strings.last_index_byte(icon.id, '~')
	if tilde < 0 do return nil
	return icon.id[tilde + 1:]
}

theme_icon_is_equal :: proc(a, b: Theme_Icon) -> bool {
	return a == b
}

theme_icon_is_file :: proc(icon: Theme_Icon) -> bool {
	return icon.id == CODICON_FILE.id
}

theme_icon_is_folder :: proc(icon: Theme_Icon) -> bool {
	return icon.id == CODICON_FOLDER.id
}
