// Ported from pierrecomputer/pierre/packages/trees/src/model/density.ts and virtualization.ts (Apache-2.0)
package trees

Density_Keyword :: enum u8 {
	Default,
	Compact,
	Relaxed,
}

// A preset, or a spacing factor. The zero value is the default preset.
Density :: union #no_nil {
	Density_Keyword,
	f64,
}

Density_Preset :: struct {
	item_height: f64,
	factor:      f64,
}

DENSITY_PRESETS := [Density_Keyword]Density_Preset {
	.Default = {30, 1},
	.Compact = {24, 0.8},
	.Relaxed = {36, 1.2},
}

DEFAULT_ITEM_HEIGHT :: 30.0
DEFAULT_OVERSCAN :: 10
DEFAULT_VIEWPORT_HEIGHT :: 420.0

// An explicit item height always wins for the row size; a numeric density keeps the default row height.
resolve_density :: proc(density: Density, explicit_item_height: Maybe(f64) = nil) -> Density_Preset {
	preset: Density_Preset
	switch d in density {
	case f64: preset = {DEFAULT_ITEM_HEIGHT, d}
	case Density_Keyword: preset = DENSITY_PRESETS[d]
	}
	preset.item_height = explicit_item_height.? or_else preset.item_height
	return preset
}
