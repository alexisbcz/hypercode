// Ported from pierre/packages/theming/src/modules/{createThemeCollection,createThemeCatalog}.ts (Apache-2.0)
// Ordered, immutable lists of themes that can be loaded.
package theming

import "core:slice"
import "hc:base"

// Loads a theme. `load` can run on a worker thread: it may only read `data`, and must create the theme with
// context.allocator. A fallback loader returns nil without an error for a name it does not know.
Theme_Loader :: struct {
	data: rawptr,
	load: proc(data: rawptr, name: string) -> (^Theme, base.Error),
}

// The strings are borrowed and must outlive every collection and resolver that holds the descriptor.
Theme_Descriptor :: struct {
	name:         string,
	load:         Theme_Loader,
	color_scheme: Maybe(Color_Scheme),
	collection:   string, // "" = none
	display_name: string, // "" = none
}

Theme_Collection_Filter :: struct {
	collection:   string, // "" = any
	color_scheme: Maybe(Color_Scheme),
}

Theme_Collection :: struct {
	themes: []Theme_Descriptor, // read-only
}

// Concatenates lists of descriptors, e.g. PIERRE + collection.themes. Fails on a duplicate name. Owned by the caller.
theme_collection_create :: proc(lists: ..[]Theme_Descriptor, allocator := context.allocator) -> (collection: Theme_Collection, err: base.Error) {
	themes := make([dynamic]Theme_Descriptor, allocator)
	for list in lists do for descriptor in list {
		for seen in themes do if seen.name == descriptor.name {
			delete(themes)
			return {}, base.error_format(.Error, "Theme collection already contains theme \"%s\"", descriptor.name)
		}
		append(&themes, descriptor)
	}
	return {themes[:]}, nil
}

theme_collection_destroy :: proc(c: ^Theme_Collection, allocator := context.allocator) {
	delete(c.themes, allocator)
	c^ = {}
}

// nil if there is no such theme. Borrowed.
theme_collection_get_theme :: proc(c: ^Theme_Collection, name: string) -> ^Theme_Descriptor {
	for &descriptor in c.themes do if descriptor.name == name do return &descriptor
	return nil
}

theme_collection_has_theme :: proc(c: ^Theme_Collection, name: string) -> bool {
	return theme_collection_get_theme(c, name) != nil
}

// The slice is owned by the caller.
theme_collection_get_themes :: proc(c: ^Theme_Collection, filter := Theme_Collection_Filter{}, allocator := context.allocator) -> []Theme_Descriptor {
	out := make([dynamic]Theme_Descriptor, allocator)
	for descriptor in c.themes {
		if filter.collection != "" && descriptor.collection != filter.collection do continue
		if filter.color_scheme != nil && descriptor.color_scheme != filter.color_scheme do continue
		append(&out, descriptor)
	}
	return out[:]
}

// The slice is owned by the caller, the names are borrowed.
theme_collection_get_theme_names :: proc(c: ^Theme_Collection, filter := Theme_Collection_Filter{}, allocator := context.allocator) -> []string {
	themes := theme_collection_get_themes(c, filter, allocator)
	defer delete(themes, allocator)
	names := make([]string, len(themes), allocator)
	for descriptor, i in themes do names[i] = descriptor.name
	return names
}

// A new collection in another order; equal themes keep theirs. `compare` returns <0, 0 or >0. Owned by the caller.
theme_collection_order_by :: proc(c: ^Theme_Collection, data: rawptr, compare: proc(data: rawptr, a, b: Theme_Descriptor) -> int, allocator := context.allocator) -> Theme_Collection {
	Order :: struct {
		data:    rawptr,
		compare: proc(data: rawptr, a, b: Theme_Descriptor) -> int,
	}
	themes := slice.clone(c.themes, allocator)
	order := Order{data, compare}
	context.user_ptr = &order
	slice.stable_sort_by(themes, proc(a, b: Theme_Descriptor) -> bool {
		o := (^Order)(context.user_ptr)
		return o.compare(o.data, a, b) < 0
	})
	return {themes}
}

// A new collection with the named themes in the given order. Fails on repeated and unknown names. Owned by the caller.
theme_collection_pick :: proc(c: ^Theme_Collection, names: []string, allocator := context.allocator) -> (picked: Theme_Collection, err: base.Error) {
	themes := make([dynamic]Theme_Descriptor, 0, len(names), allocator)
	defer if err != nil do delete(themes)
	for name, i in names {
		if slice.contains(names[:i], name) {
			return {}, base.error_format(.Error, "Theme collection pick already includes theme \"%s\"", name)
		}
		descriptor := theme_collection_get_theme(c, name)
		if descriptor == nil do return {}, base.error_format(.Error, "Theme collection does not contain theme \"%s\"", name)
		append(&themes, descriptor^)
	}
	return {themes[:]}, nil
}

// Registers every theme whose name the resolver does not know yet.
theme_collection_register_into :: proc(c: ^Theme_Collection, resolver: ^Theme_Resolver) {
	for descriptor in c.themes do theme_resolver_register_theme_if_absent(resolver, descriptor.name, descriptor.load)
}

// A collection together with the themes to start with.
Theme_Catalog :: struct {
	using collection:         Theme_Collection, // borrowed
	default_light_theme_name: string,
	default_dark_theme_name:  string,
}

// Borrows `collection` and the names. Fails if a default theme is not part of the collection.
theme_catalog_create :: proc(collection: Theme_Collection, default_light_theme_name, default_dark_theme_name: string) -> (catalog: Theme_Catalog, err: base.Error) {
	catalog = {collection, default_light_theme_name, default_dark_theme_name}
	if !theme_collection_has_theme(&catalog.collection, default_light_theme_name) {
		return {}, base.error_format(.Error, "Default light theme \"%s\" is not in the catalog", default_light_theme_name)
	}
	if !theme_collection_has_theme(&catalog.collection, default_dark_theme_name) {
		return {}, base.error_format(.Error, "Default dark theme \"%s\" is not in the catalog", default_dark_theme_name)
	}
	return catalog, nil
}
