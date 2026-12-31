// Ported from vscode/src/vs/editor/common/core/misc/rgba.ts (MIT)
package editor_common

// The type of the minimap; components from 0 to 255.
RGBA8 :: struct {
	r, g, b, a: u8,
}

RGBA8_EMPTY :: RGBA8{}

// Clamps, then cuts off fractions.
rgba8_create :: proc(r, g, b, a: f64) -> RGBA8 {
	return {u8(clamp(r, 0, 255)), u8(clamp(g, 0, 255)), u8(clamp(b, 0, 255)), u8(clamp(a, 0, 255))}
}
