// Ported from pierre/packages/theme/src/createTheme.ts and src/roles/Roles.ts (Apache-2.0)
// Builds a complete VS Code theme from a small set of colors. The tables are generated, see tables_data.odin.
package theming

import "base:runtime"
import "core:fmt"
import "core:strings"
import "hc:base"

// One color text per role: #rrggbb or color(display-p3 r g b). ROLES_LIGHT, ROLES_DARK etc. are the built-in sets.
Roles :: [Role]string

@(private)
Color_Op :: enum u8 {
	Copy,
	Alpha, // the role's color with an opacity
	Mix, // role mixed with `other`
}

@(private)
Color_Template :: struct {
	id:          string,
	op:          Color_Op,
	role, other: Role,
	light, dark: f64, // the operand, by color scheme
}

@(private)
Token_Template :: struct {
	scopes:     []string,
	role:       Maybe(Role),
	font_style: Maybe(string),
}

@(private)
Semantic_Template :: struct {
	selector: string,
	role:     Role,
}

@(private = "file")
P3_PREFIX :: "color(display-p3"

// The color with the given opacity; an alpha that a Display P3 color already has is replaced.
@(private = "file")
with_opacity :: proc(color: string, opacity: f64, allocator: runtime.Allocator) -> string {
	if strings.has_prefix(color, P3_PREFIX) {
		end := strings.index(color, " / ")
		if end < 0 do end = len(strings.trim_suffix(color, ")"))
		return fmt.aprintf("%s / %.6f)", color[:end], opacity, allocator = allocator)
	}
	return fmt.aprintf("%s%02x", color, int(js_round(opacity * 255)), allocator = allocator)
}

@(private = "file")
mix_colors :: proc(a, b: string, weight: f64, allocator: runtime.Allocator) -> string {
	rgb :: proc(color: string) -> [3]f64 {
		if p3, ok := parse_display_p3(color); ok do return {p3.r * 255, p3.g * 255, p3.b * 255}
		r, g, b := hex_to_rgb01(color)
		return {js_round(r * 255), js_round(g * 255), js_round(b * 255)}
	}
	x, y := rgb(a), rgb(b)
	v: [3]f64
	for i in 0 ..< 3 do v[i] = js_round(x[i] * (1 - weight) + y[i] * weight)
	if strings.has_prefix(a, P3_PREFIX) && strings.has_prefix(b, P3_PREFIX) {
		return fmt.aprintf("color(display-p3 %.6f %.6f %.6f)", v[0] / 255, v[1] / 255, v[2] / 255, allocator = allocator)
	}
	return fmt.aprintf("#%02x%02x%02x", int(v[0]), int(v[1]), int(v[2]), allocator = allocator)
}

// Everything is copied. Owned by the caller; free with theme_destroy.
create_theme :: proc(name, display_name: string, type: Color_Scheme, roles: Roles, allocator := context.allocator) -> ^Theme {
	t := theme_create(allocator)
	memory := theme_allocator(t)
	t.name = strings.clone(name, memory)
	t.display_name = strings.clone(display_name, memory)
	t.type = type
	colors: Roles
	for color, role in roles do colors[role] = strings.clone(color, memory)

	for &entry in COLOR_TEMPLATE {
		operand := entry.dark if type == .Dark else entry.light
		color := colors[entry.role]
		switch entry.op {
		case .Copy:
		case .Alpha: color = with_opacity(color, operand, memory)
		case .Mix: color = mix_colors(color, colors[entry.other], operand, memory)
		}
		base.js_map_set(&t.colors, entry.id, color)
	}

	t.token_rules = make([]Token_Rule, len(TOKEN_TEMPLATE), memory)
	for &entry, i in TOKEN_TEMPLATE {
		rule := &t.token_rules[i]
		rule.scopes = entry.scopes
		if role, ok := entry.role.?; ok do rule.foreground = colors[role]
		if style, ok := entry.font_style.?; ok {
			rule.has_font_style = true
			rule.font_style = parse_font_styles(style)
		}
	}

	t.semantic_rules = make([]Semantic_Rule, len(SEMANTIC_TEMPLATE), memory)
	for &entry, i in SEMANTIC_TEMPLATE {
		t.semantic_rules[i], _ = make_semantic_rule(entry.selector, colors[entry.role], memory)
	}
	theme_resolve(t)
	return t
}
