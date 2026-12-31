// Ported from vscode/src/vs/editor/common/viewModel/minimapTokensColorTracker.ts (MIT)
package editor_common

import "base:runtime"
import "core:math"
import "hc:base"

// The token colours as the minimap draws them. One for the process: minimap_tokens_color_tracker_get.
Minimap_Tokens_Color_Tracker :: struct {
	colors:              [dynamic][4]u8, // RGBA, index with Color_Id
	background_is_light: bool,
	on_did_change:       base.Emitter(struct{}),
}

@(private = "file")
instance: ^Minimap_Tokens_Color_Tracker

minimap_tokens_color_tracker_get :: proc() -> ^Minimap_Tokens_Color_Tracker {
	if instance == nil {
		heap := runtime.heap_allocator()
		instance = new(Minimap_Tokens_Color_Tracker, heap)
		instance.colors.allocator = heap
		update_color_map(instance)
		base.subscribe(&tokenization_registry.on_did_change, instance, proc(data: rawptr, e: Tokenization_Support_Changed_Event) {
			if e.changed_color_map do update_color_map((^Minimap_Tokens_Color_Tracker)(data))
		})
	}
	return instance
}

@(private = "file")
update_color_map :: proc(t: ^Minimap_Tokens_Color_Tracker) {
	color_map := tokenization_registry_get_color_map(&tokenization_registry)
	clear(&t.colors)
	if len(color_map) <= int(COLOR_ID_DEFAULT_BACKGROUND) {
		resize(&t.colors, int(COLOR_ID_DEFAULT_BACKGROUND) + 1)
		t.background_is_light = true
		return
	}
	append(&t.colors, [4]u8{})
	for color in color_map[1:] {
		c := color.rgba
		// Use a compact data type
		append(&t.colors, [4]u8{u8(c.r), u8(c.g), u8(c.b), u8(math.floor(c.a * 255 + 0.5))})
	}
	t.background_is_light = base.color_get_relative_luminance(color_map[COLOR_ID_DEFAULT_BACKGROUND]) >= 0.5
	base.fire(&t.on_did_change, struct{}{})
}

minimap_tokens_color_tracker_get_color :: proc(t: ^Minimap_Tokens_Color_Tracker, color_id: Color_Id) -> [4]u8 {
	// background color (basically invisible)
	if color_id == .None || int(color_id) >= len(t.colors) do return t.colors[COLOR_ID_DEFAULT_BACKGROUND]
	return t.colors[color_id]
}

minimap_tokens_color_tracker_background_is_light :: proc(t: ^Minimap_Tokens_Color_Tracker) -> bool {
	return t.background_is_light
}
