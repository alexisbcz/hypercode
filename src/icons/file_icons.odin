// Ported from pierre-vscode-icons/scripts/build-icon-theme.mjs (Apache-2.0)
// The file-icon theme: which icon and colors a file or folder gets.
package icons

import "base:runtime"
import "core:slice"
import "core:strings"

// Upstream's three themes. Each set contains the previous one; only Complete is colored.
File_Icon_Set :: enum u8 {
	Minimal,
	Default,
	Complete,
}

// 0xrrggbb per color scheme.
Icon_Color :: struct {
	light, dark: u32,
}

File_Icon :: struct {
	name:      string, // in the theme; several can share one drawing
	icon:      string, // for icon_get
	opacity:   f32, // of the whole icon
	has_color: bool, // false: FILE_ICON_FILL
	fg, bg:    Icon_Color, // `bg` colors the paths of the Background layer, `fg` all others
}

@(private)
File_Icon_Match :: struct {
	key:   string,
	icons: [3]u8, // by File_Icon_Set
}

@(private = "file")
NONE :: 255

@(private = "file")
find_match :: proc(table: []File_Icon_Match, key: string, set: File_Icon_Set) -> ^File_Icon {
	i, ok := slice.binary_search_by(table, key, proc(m: File_Icon_Match, key: string) -> slice.Ordering {return slice.cmp(m.key, key)})
	if !ok || table[i].icons[int(set)] == NONE do return nil
	return &FILE_ICONS[table[i].icons[int(set)]]
}

// nil if there is no such theme entry, e.g. "folder-duo".
file_icon_get :: proc(name: string) -> ^File_Icon {
	i, ok := slice.binary_search_by(FILE_ICONS[:], name, proc(icon: File_Icon, name: string) -> slice.Ordering {return slice.cmp(icon.name, name)})
	return &FILE_ICONS[i] if ok else nil
}

// The icon for a file. Like in VS Code, the comparison ignores case and the order is: whole name, extensions from the longest
// ("spec.ts") to the shortest ("ts"), language, default. A name that is itself listed as an extension ("LICENSE") matches too,
// as in upstream's Zed themes. Only the part of `path` after the last slash counts. Never nil.
file_icon_for_path :: proc(path: string, language := "", set := File_Icon_Set.Complete) -> ^File_Icon {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	name := strings.to_lower(path[strings.last_index_byte(path, '/') + 1:], context.temp_allocator)
	if icon := find_match(FILE_NAMES[:], name, set); icon != nil do return icon
	rest := name
	for {
		dot := strings.index_byte(rest, '.')
		if dot < 0 do break
		rest = rest[dot + 1:]
		if icon := find_match(FILE_EXTENSIONS[:], rest, set); icon != nil do return icon
	}
	if icon := find_match(FILE_EXTENSIONS[:], name, set); icon != nil do return icon
	if icon := file_icon_for_language(language, set); icon != nil do return icon
	return file_icon_get("file-duo")
}

// The icon for a VS Code language id, for documents without a telling name. nil if the set has none.
file_icon_for_language :: proc(language: string, set := File_Icon_Set.Complete) -> ^File_Icon {
	if language == "" do return nil
	extension := language // most ids are extensions: css, html, json, go, swift, vue
	switch language {
	case "typescript": extension = "ts"
	case "typescriptreact": extension = "tsx"
	case "javascript": extension = "js"
	case "javascriptreact": extension = "jsx"
	case "python": extension = "py"
	case "rust": extension = "rs"
	case "ruby": extension = "rb"
	case "csharp": extension = "cs"
	case "objective-c": extension = "m"
	case "objective-cpp": extension = "mm"
	case "kotlin": extension = "kt"
	case "elixir": extension = "ex"
	case "shellscript", "shell": extension = "sh"
	case "plaintext": extension = "txt"
	case "stylus": extension = "styl"
	case "restructuredtext": extension = "rst"
	case "jsonl": extension = "json"
	case "dockerfile", "dockercompose": return find_match(FILE_NAMES[:], "dockerfile", set)
	case "git-commit", "git-rebase", "ignore": return find_match(FILE_NAMES[:], ".gitignore", set)
	}
	return find_match(FILE_EXTENSIONS[:], extension, set)
}

// The themes do not distinguish folder names. Never nil.
folder_icon :: proc(expanded: bool) -> ^File_Icon {
	return file_icon_get("folder-open-duo" if expanded else "folder-duo")
}

// The Minimal set shows links as ordinary files. Never nil.
symlink_icon :: proc(set := File_Icon_Set.Complete) -> ^File_Icon {
	return file_icon_get("file-duo" if set == .Minimal else "file-symlink-duo")
}

// Straight-alpha sRGB in 0..1, the format of gfx.Color, for one path of an icon. The opacities of the icon and of the path are
// included. Pass `colored` = false for the Minimal and Default sets.
file_icon_path_color :: proc(icon: ^File_Icon, path: Icon_Path, dark: bool, colored := true) -> [4]f32 {
	pair := FILE_ICON_FILL
	if colored && icon.has_color do pair = icon.bg if path.layer == .Background else icon.fg
	rgb := pair.dark if dark else pair.light
	return {f32(rgb >> 16 & 255) / 255, f32(rgb >> 8 & 255) / 255, f32(rgb & 255) / 255, icon.opacity * path.opacity}
}
