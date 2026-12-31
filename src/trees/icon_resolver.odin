// Ported from pierrecomputer/pierre/packages/trees/src/iconConfig.ts and render/iconResolver.ts (Apache-2.0)
// Which icon a row gets. The drawings come from package `icons` and from the Codicon font.
package trees

import "base:runtime"
import "core:strings"
import "hc:base"
import "hc:icons"

// An icon by name. The zero value is "no icon".
Remapped_Icon :: struct {
	// "IconFolder" (package `icons`), "lang-rust" (its file-icon theme, in its own colors), or one of the tree's built-in
	// icons: "file-tree-icon-chevron", "-file", "-dot", "-lock", "-ellipsis", which honor Icon_Config.remap.
	name:          string,
	codicon:       string, // addition: a name of the Codicon font in place of `name`; the font must be registered as "codicon"
	color:         string, // addition: a CSS color; "" = the color of the row
	width, height: f64, // 0 = default size
}

// `open` = zero uses `closed` for both states.
Folder_Icon :: struct {
	closed, open: Remapped_Icon,
}

Icon_Set :: enum u8 {
	Minimal,
	Standard,
	Complete,
	None, // custom rules only
}

// Also the value of the data-icon-name attribute, see ICON_SLOT_NAME.
Icon_Slot :: enum u8 {
	None,
	Chevron,
	File,
	Dot,
	Lock,
	Ellipsis,
	Folder,
}

ICON_SLOT_NAME := [Icon_Slot]string {
	.None     = "",
	.Chevron  = "file-tree-icon-chevron",
	.File     = "file-tree-icon-file",
	.Dot      = "file-tree-icon-dot",
	.Lock     = "file-tree-icon-lock",
	.Ellipsis = "file-tree-icon-ellipsis",
	.Folder   = "file-tree-icon-folder",
}

Icon_Rule :: struct {
	key:  string,
	icon: Remapped_Icon,
}

Folder_Icon_Rule :: struct {
	name: string,
	icon: Folder_Icon,
}

// Everything is copied. The order of precedence for files: by_path, by_file_name, by_file_name_contains, by_file_extension, the set.
Icon_Config :: struct {
	set:                   Maybe(Icon_Set), // default: Complete, or None when there are custom rules
	colored:               Maybe(bool), // colors per file type (only in the Complete set); default true
	folder:                Folder_Icon, // replaces the chevron of folders
	by_folder_name:        []Folder_Icon_Rule, // ignores case
	remap:                 [Icon_Slot]Remapped_Icon, // replaces built-in icons; `None` and `Folder` are ignored
	by_path:               []Icon_Rule, // exact path
	by_file_name:          []Icon_Rule, // "package.json"; ignores case
	by_file_extension:     []Icon_Rule, // without a leading dot: "ts", "spec.ts"
	by_file_name_contains: []Icon_Rule, // part of the file name; ignores case
}

@(private)
Icon_Drawing :: enum u8 {
	None,
	Shape,
	Codicon,
	Dot,
}

@(private)
Resolved_Icon :: struct {
	slot:          Icon_Slot, // what it stands for
	drawing:       Icon_Drawing,
	icon:          ^icons.Icon,
	file_icon:     ^icons.File_Icon, // supplies opacity, and colors when `colored`
	colored:       bool,
	codicon:       rune,
	color:         string, // borrowed
	width, height: f64,
}

@(private)
Icon_Resolver :: struct {
	set:         Icon_Set,
	colored:     bool,
	folder:      Folder_Icon,
	folders:     map[string]Folder_Icon,
	remap:       [Icon_Slot]Remapped_Icon,
	paths:       map[string]Remapped_Icon,
	names:       map[string]Remapped_Icon,
	extensions:  map[string]Remapped_Icon,
	contains:    []Icon_Rule,
	arena:       runtime.Arena, // all strings, maps and slices
}

// Replaces the configuration.
@(private)
icon_resolver_set :: proc(r: ^Icon_Resolver, config: Icon_Config, allocator: runtime.Allocator) {
	icon_resolver_destroy(r)
	r.arena.backing_allocator = allocator
	a := runtime.arena_allocator(&r.arena)

	has_rules := len(config.by_path) + len(config.by_file_name) + len(config.by_file_extension) + len(config.by_file_name_contains) > 0
	for icon in config.remap do if icon != {} do has_rules = true
	r.set = config.set.? or_else (.None if has_rules else .Complete)
	r.colored = config.colored.? or_else true
	r.folder = {copy_icon(config.folder.closed, a), copy_icon(config.folder.open, a)}
	for icon, slot in config.remap do r.remap[slot] = copy_icon(icon, a)

	r.folders.allocator, r.paths.allocator, r.names.allocator, r.extensions.allocator = a, a, a, a
	for rule in config.by_folder_name {
		r.folders[base.text_to_lower_case(rule.name, a)] = {copy_icon(rule.icon.closed, a), copy_icon(rule.icon.open, a)}
	}
	for rule in config.by_path do r.paths[strings.clone(rule.key, a)] = copy_icon(rule.icon, a)
	for rule in config.by_file_name do r.names[base.text_to_lower_case(rule.key, a)] = copy_icon(rule.icon, a)
	for rule in config.by_file_extension do r.extensions[base.text_to_lower_case(base.text_trim(rule.key), a)] = copy_icon(rule.icon, a)
	r.contains = make([]Icon_Rule, len(config.by_file_name_contains), a)
	for rule, i in config.by_file_name_contains do r.contains[i] = {base.text_to_lower_case(rule.key, a), copy_icon(rule.icon, a)}
}

@(private)
icon_resolver_destroy :: proc(r: ^Icon_Resolver) {
	runtime.arena_destroy(&r.arena)
	r^ = {}
}

@(private = "file")
copy_icon :: proc(icon: Remapped_Icon, a: runtime.Allocator) -> Remapped_Icon {
	out := icon
	out.name = strings.clone(icon.name, a)
	out.codicon = strings.clone(icon.codicon, a)
	out.color = strings.clone(icon.color, a)
	return out
}

// An icon supplied by the application: a decoration, an action or a row icon. Its own size wins over that of the remapped one.
@(private)
resolve_custom_icon :: proc(r: ^Icon_Resolver, icon: Remapped_Icon) -> Resolved_Icon {
	if icon.codicon == "" do for name, slot in ICON_SLOT_NAME do if slot != .None && slot != .Folder && icon.name == name {
		out := resolve_slot(r, slot)
		if icon.width > 0 do out.width = icon.width
		if icon.height > 0 do out.height = icon.height
		if icon.color != "" do out.color = icon.color
		return out
	}
	return draw_icon(icon, .None)
}

@(private)
resolve_slot :: proc(r: ^Icon_Resolver, slot: Icon_Slot) -> Resolved_Icon {
	if icon := r.remap[slot]; icon != {} do return draw_icon(icon, slot)
	#partial switch slot {
	case .Chevron: return draw_icon({name = "IconChevron"}, slot)
	case .Dot: return {slot = slot, drawing = .Dot, width = 6, height = 6}
	case .Lock: return draw_icon({name = "IconLock"}, slot)
	case .Ellipsis: return draw_icon({name = "IconEllipsis"}, slot)
	case .File:
		file := icons.file_icon_get("file-duo")
		return {slot = slot, drawing = .Shape, icon = icons.icon_get(file.icon), file_icon = file, width = 16, height = 16}
	}
	return {slot = slot}
}

@(private)
resolve_folder_icon :: proc(r: ^Icon_Resolver, path: string, is_expanded: bool) -> Resolved_Icon {
	folder := r.folder
	if len(r.folders) > 0 {
		name := base.text_to_lower_case(get_base_name(path), context.temp_allocator)
		if rule, ok := r.folders[name]; ok do folder = rule
	}
	if folder.closed == {} && folder.open == {} do return resolve_slot(r, .Chevron)
	// A folder glyph does not get the chevron's rotation.
	return draw_icon(folder.open if is_expanded && folder.open != {} else folder.closed, .Folder)
}

@(private)
resolve_file_icon :: proc(r: ^Icon_Resolver, path: string) -> Resolved_Icon {
	if icon, ok := r.paths[path]; ok do return draw_icon(icon, .File)
	if len(r.names) + len(r.contains) + len(r.extensions) > 0 {
		name := base.text_to_lower_case(path[strings.last_index_byte(path, '/') + 1:], context.temp_allocator)
		if icon, ok := r.names[name]; ok do return draw_icon(icon, .File)
		for rule in r.contains do if strings.contains(name, rule.key) do return draw_icon(rule.icon, .File)
		// Compound extensions come first.
		for rest := name; len(r.extensions) > 0; {
			dot := strings.index_byte(rest, '.')
			if dot < 0 do break
			rest = rest[dot + 1:]
			if icon, ok := r.extensions[rest]; ok do return draw_icon(icon, .File)
		}
	}
	if r.set == .None do return resolve_slot(r, .File)
	SETS := [Icon_Set]icons.File_Icon_Set{.Minimal = .Minimal, .Standard = .Default, .Complete = .Complete, .None = .Minimal}
	file := icons.file_icon_for_path(path, "", SETS[r.set])
	// The generic icon can be replaced.
	if file.name == "file-duo" && r.remap[.File] != {} do return resolve_slot(r, .File)
	return {
		slot = .File, drawing = .Shape, icon = icons.icon_get(file.icon), file_icon = file,
		colored = r.colored && r.set == .Complete, width = 16, height = 16,
	}
}

// Unknown names draw nothing but keep their space.
@(private = "file")
draw_icon :: proc(icon: Remapped_Icon, slot: Icon_Slot) -> (out: Resolved_Icon) {
	out = {slot = slot, color = icon.color, width = icon.width if icon.width > 0 else 16, height = icon.height if icon.height > 0 else 16}
	if icon == {} do return {slot = slot}
	if icon.codicon != "" {
		if character, ok := base.codicon_font_character(icon.codicon); ok {
			out.codicon = character
			out.drawing = .Codicon
		}
		return
	}
	out.icon = icons.icon_get(strings.trim_prefix(icon.name, "#"))
	if out.icon == nil do if file := icons.file_icon_get(icon.name); file != nil {
		out.icon = icons.icon_get(file.icon)
		out.file_icon = file
		out.colored = true
	}
	if out.icon != nil do out.drawing = .Shape
	return
}
