// Ported from vscode/src/vs/editor/common/tokenizationRegistry.ts (MIT)
//
// Upstream finds the tokenizer of a language here. Package `highlights` knows all its languages by itself, so what is left is the
// colour map and the event that tells models and views about new colours.
package editor_common

import "base:runtime"
import "hc:base"

Tokenization_Support_Changed_Event :: struct {
	changed_languages: []string, // borrowed for the duration of the call
	changed_color_map: bool, // then all languages changed
}

// The zero value is ready to use. Main thread only.
Tokenization_Registry :: struct {
	on_did_change: base.Emitter(Tokenization_Support_Changed_Event),
	color_map:     []base.Color, // owned; index with Color_Id
}

tokenization_registry: Tokenization_Registry

tokenization_registry_handle_change :: proc(r: ^Tokenization_Registry, language_ids: []string) {
	base.fire(&r.on_did_change, Tokenization_Support_Changed_Event{changed_languages = language_ids})
}

// Copies the map.
tokenization_registry_set_color_map :: proc(r: ^Tokenization_Registry, color_map: []base.Color) {
	heap := runtime.heap_allocator()
	copied := make([]base.Color, len(color_map), heap)
	copy(copied, color_map)
	delete(r.color_map, heap)
	r.color_map = copied
	base.fire(&r.on_did_change, Tokenization_Support_Changed_Event{changed_color_map = true})
}

// Borrowed until the next set_color_map. nil before the first.
tokenization_registry_get_color_map :: proc(r: ^Tokenization_Registry) -> []base.Color {return r.color_map}

tokenization_registry_get_default_background :: proc(r: ^Tokenization_Registry) -> Maybe(base.Color) {
	if len(r.color_map) > int(COLOR_ID_DEFAULT_BACKGROUND) do return r.color_map[COLOR_ID_DEFAULT_BACKGROUND]
	return nil
}
