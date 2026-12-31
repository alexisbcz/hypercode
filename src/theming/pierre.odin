// Ported from pierre/packages/theming/src/collections/pierre.ts (Apache-2.0)
// The built-in themes. Their VS Code JSON is embedded in the binary, see tables_data.odin.
package theming

import "hc:base"

PIERRE_COLLECTION :: "pierre"

@(private)
Pierre_Theme :: struct {
	name, display_name: string,
	color_scheme:       Color_Scheme,
	json:               string,
}

// Light themes first, then the dark ones. Free with theme_collection_destroy.
pierre_themes_create :: proc(allocator := context.allocator) -> Theme_Collection {
	themes := make([]Theme_Descriptor, len(PIERRE_THEMES), allocator)
	for &theme, i in PIERRE_THEMES do themes[i] = {
		name = theme.name,
		load = {&theme, load_pierre_theme},
		color_scheme = theme.color_scheme,
		collection = PIERRE_COLLECTION,
		display_name = theme.display_name,
	}
	return {themes}
}

@(private = "file")
load_pierre_theme :: proc(data: rawptr, name: string) -> (^Theme, base.Error) {
	return theme_parse((^Pierre_Theme)(data).json, name)
}

// A loader for a theme file on disk. `path` is borrowed and must outlive the resolver.
theme_file_loader :: proc(path: ^string) -> Theme_Loader {
	return {path, proc(data: rawptr, name: string) -> (^Theme, base.Error) {
		return theme_load_file((^string)(data)^, name)
	}}
}
