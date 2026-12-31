// Ported from shiki/packages/primitive/src/textmate/normalize-theme.ts (MIT) and
// pierre/packages/theming/src/modules/{createTheme,normalizeThemeColors}.ts (Apache-2.0)
// Reads VS Code color themes and resolves them to plain data.
package theming

import "base:runtime"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "hc:base"

// An empty theme whose memory is its own arena. The default allocator is thread-safe, so a theme may be created by a worker
// and destroyed on the main thread. Fill it with theme_allocator, then call theme_resolve.
theme_create :: proc(allocator := context.allocator) -> ^Theme {
	t := new(Theme, allocator)
	t.allocator = allocator
	t.arena.backing_allocator = allocator
	t.arena.minimum_block_size = 128 * runtime.Kilobyte
	base.js_map_init(&t.colors, theme_allocator(t))
	t.type = .Dark
	return t
}

theme_destroy :: proc(t: ^Theme) {
	if t == nil do return
	runtime.arena_destroy(&t.arena)
	free(t, t.allocator)
}

// Memory that lives as long as the theme.
theme_allocator :: proc(t: ^Theme) -> runtime.Allocator {
	return runtime.arena_allocator(&t.arena)
}

@(private)
parse_font_styles :: proc(text: string) -> (styles: Font_Styles) {
	rest := text
	for word in strings.fields_iterator(&rest) do switch word {
	case "italic": styles += {.Italic}
	case "bold": styles += {.Bold}
	case "underline": styles += {.Underline}
	case "strikethrough": styles += {.Strikethrough}
	}
	return
}

@(private = "file")
get_string :: proc(o: ^base.Js_Object, key: string) -> (value: string, ok: bool) #optional_ok {
	value, ok = base.js_object_get(o, key).(string)
	return
}

// Appends the entries of `tokenColors` (or TextMate's `settings`).
@(private = "file")
read_token_rules :: proc(t: ^Theme, value: base.Js_Value, rules: ^[dynamic]Token_Rule) {
	list, is_list := value.(^base.Js_Array)
	if !is_list do return
	allocator := theme_allocator(t)
	for item in list.items {
		entry := item.(^base.Js_Object) or_continue
		settings := base.js_object_get(entry, "settings").(^base.Js_Object) or_continue
		rule := Token_Rule{name = get_string(entry, "name")}
		scopes := make([dynamic]string, allocator)
		#partial switch scope in base.js_object_get(entry, "scope") {
		case string:
			rest := scope
			for part in strings.split_iterator(&rest, ",") {
				if s := base.text_trim(part); s != "" do append(&scopes, s)
			}
		case ^base.Js_Array:
			for s in scope.items do if text, is_text := s.(string); is_text do append(&scopes, base.text_trim(text))
		}
		rule.scopes = scopes[:]
		rule.foreground = get_string(settings, "foreground")
		rule.background = get_string(settings, "background")
		if style, has_style := get_string(settings, "fontStyle"); has_style {
			rule.has_font_style = true
			rule.font_style = parse_font_styles(style)
		}
		append(rules, rule)
	}
}

// Reads one `semanticTokenColors` entry: a color, or {foreground, fontStyle, bold, italic, underline, strikethrough}.
@(private)
make_semantic_rule :: proc(selector: string, value: base.Js_Value, allocator: runtime.Allocator) -> (rule: Semantic_Rule, ok: bool) {
	rest := selector
	if colon := strings.last_index_byte(rest, ':'); colon >= 0 {
		rule.language = rest[colon + 1:]
		rest = rest[:colon]
	}
	parts := strings.split(rest, ".", allocator)
	rule.type = parts[0]
	rule.modifiers = parts[1:]
	if rule.type == "" do return

	#partial switch v in value {
	case string:
		rule.foreground = v
	case ^base.Js_Object:
		rule.foreground = get_string(v, "foreground")
		FLAGS :: [Font_Style]string{.Italic = "italic", .Bold = "bold", .Underline = "underline", .Strikethrough = "strikethrough"}
		for key, style in FLAGS do if on, is_bool := base.js_object_get(v, key).(bool); is_bool {
			rule.set += {style}
			if on do rule.on += {style}
		}
		if style, has_style := get_string(v, "fontStyle"); has_style {
			rule.set = ~{}
			rule.on = parse_font_styles(style)
		}
	case:
		return
	}
	return rule, true
}

// Reads one theme document into `t`. A document that is applied later wins, like VS Code does with `include`.
@(private = "file")
apply_document :: proc(t: ^Theme, root: ^base.Js_Object, token_rules: ^[dynamic]Token_Rule, semantic_rules: ^[dynamic]Semantic_Rule) {
	allocator := theme_allocator(t)
	if name, ok := get_string(root, "name"); ok do t.name = name
	if name, ok := get_string(root, "displayName"); ok do t.display_name = name
	if type, ok := get_string(root, "type"); ok do t.type = .Light if type == "light" || type == "hcLight" else .Dark
	if fg, ok := get_string(root, "fg"); ok do t.fg = fg
	if bg, ok := get_string(root, "bg"); ok do t.bg = bg
	if on, ok := base.js_object_get(root, "semanticHighlighting").(bool); ok do t.semantic_highlighting = on

	if colors, ok := base.js_object_get(root, "colors").(^base.Js_Object); ok {
		cursor: base.Js_Map_Cursor
		for id, value in base.js_map_next(&colors.props, &cursor) {
			#partial switch v in value {
			case string: base.js_map_set(&t.colors, id, v)
			case base.Js_Null: base.js_map_delete(&t.colors, id) // null resets a color to its default
			}
		}
	}
	rules := base.js_object_get(root, "settings")
	if _, is_list := rules.(^base.Js_Array); !is_list do rules = base.js_object_get(root, "tokenColors")
	read_token_rules(t, rules, token_rules)
	if semantic, ok := base.js_object_get(root, "semanticTokenColors").(^base.Js_Object); ok {
		cursor: base.Js_Map_Cursor
		for selector, value in base.js_map_next(&semantic.props, &cursor) {
			if rule, valid := make_semantic_rule(selector, value, allocator); valid do append(semantic_rules, rule)
		}
	}
}

@(private = "file")
parse_document :: proc(t: ^Theme, text: string) -> (root: ^base.Js_Object, err: base.Error) {
	errors: [dynamic]base.Json_Parse_Error
	defer delete(errors)
	value := base.json_parse_utf8(strings.trim_prefix(text, "\ufeff"), &errors, allocator = theme_allocator(t))
	object, ok := value.(^base.Js_Object)
	if len(errors) > 0 || !ok do return nil, base.error_create("Invalid color theme: a JSON object is expected")
	return object, nil
}

// Parses a VS Code theme. The text may contain comments and trailing commas; it is copied. `name` replaces the name in the
// document unless it is "". Owned by the caller.
theme_parse :: proc(text: string, name := "", allocator := context.allocator) -> (theme: ^Theme, err: base.Error) {
	t := theme_create(allocator)
	defer if err != nil do theme_destroy(t)
	root := parse_document(t, text) or_return
	token_rules := make([dynamic]Token_Rule, theme_allocator(t))
	semantic_rules := make([dynamic]Semantic_Rule, theme_allocator(t))
	apply_document(t, root, &token_rules, &semantic_rules)
	t.token_rules = token_rules[:]
	t.semantic_rules = semantic_rules[:]
	if name != "" do t.name = strings.clone(name, theme_allocator(t))
	theme_resolve(t)
	return t, nil
}

@(private = "file")
MAX_INCLUDE_DEPTH :: 16

// Reads a theme file and the files it names with `include`, which are relative to it. Owned by the caller.
theme_load_file :: proc(path: string, name := "", allocator := context.allocator) -> (theme: ^Theme, err: base.Error) {
	load :: proc(t: ^Theme, path: string, token_rules: ^[dynamic]Token_Rule, semantic_rules: ^[dynamic]Semantic_Rule, depth: int) -> base.Error {
		if depth > MAX_INCLUDE_DEPTH do return base.error_format(.Error, "Color theme \"%s\" includes itself", path)
		data, read_error := os.read_entire_file(path, theme_allocator(t))
		if read_error != nil do return base.error_format(.Error, "Cannot read color theme \"%s\": %v", path, read_error)
		root := parse_document(t, string(data)) or_return
		if include, has_include := get_string(root, "include"); has_include {
			full := include if filepath.is_abs(include) else strings.concatenate({filepath.dir(path), "/", include}, theme_allocator(t))
			load(t, full, token_rules, semantic_rules, depth + 1) or_return
		}
		apply_document(t, root, token_rules, semantic_rules)
		return nil
	}
	t := theme_create(allocator)
	defer if err != nil do theme_destroy(t)
	token_rules := make([dynamic]Token_Rule, theme_allocator(t))
	semantic_rules := make([dynamic]Semantic_Rule, theme_allocator(t))
	load(t, path, &token_rules, &semantic_rules, 0) or_return
	t.token_rules = token_rules[:]
	t.semantic_rules = semantic_rules[:]
	if name != "" do t.name = strings.clone(name, theme_allocator(t))
	theme_resolve(t)
	return t, nil
}

// Finds the base colors: `fg`/`bg`, then the first rule without name and scope, then the editor colors, then VS Code's.
@(private = "file")
resolve_base_colors :: proc(t: ^Theme) {
	if t.fg != "" && t.bg != "" do return
	for rule in t.token_rules do if rule.name == "" && len(rule.scopes) == 0 {
		if rule.foreground != "" do t.fg = rule.foreground
		if rule.background != "" do t.bg = rule.background
		break
	}
	if t.fg == "" do t.fg = base.js_map_get(&t.colors, "editor.foreground") or_else ""
	if t.bg == "" do t.bg = base.js_map_get(&t.colors, "editor.background") or_else ""
	if t.fg == "" do t.fg = "#333333" if t.type == .Light else "#bbbbbb"
	if t.bg == "" do t.bg = "#fffffe" if t.type == .Light else "#1e1e1e"
}

// Applies the standard fallback chains to `colors` and repairs what no consumer can use, so that everybody reads one
// resolved set of ids:
// - surfaces: editor, side bar, input, section header and selected row, via side bar -> editor -> base color;
// - git status: gitDecoration.* -> terminal.ansi* -> editorGutter.*;
// - focus ring: the first visible color of list.focusOutline and focusBorder, else no color;
// - list.hoverBackground is dropped if it equals the side bar or would erase the row text.
// The choice between list.activeSelectionBackground and list.focusBackground is left to the consumer. Idempotent; part of
// theme_resolve.
normalize_theme_colors :: proc(t: ^Theme) {
	get :: proc(t: ^Theme, id: string) -> (string, bool) #optional_ok {return base.js_map_get(&t.colors, id)}
	fill :: proc(t: ^Theme, id: string, value: string) {
		if value != "" do base.js_map_set(&t.colors, id, value)
	}
	first_color :: proc(t: ^Theme, ids: ..string) -> string {
		for id in ids do if c := get(t, id); c != "" do return c
		return ""
	}

	// Everything is read before the first write.
	editor_background := get(t, "editor.background") or_else t.bg
	editor_foreground := get(t, "editor.foreground") or_else t.fg
	sidebar_background := get(t, "sideBar.background") or_else editor_background
	sidebar_foreground := get(t, "sideBar.foreground") or_else editor_foreground
	input_background := get(t, "input.background") or_else sidebar_background
	header_foreground := get(t, "sideBarSectionHeader.foreground") or_else sidebar_foreground
	selection_foreground := get(t, "list.activeSelectionForeground") or_else sidebar_foreground
	focus_outline, has_outline := get(t, "list.focusOutline")
	focus_border, has_border := get(t, "focusBorder")
	hover, has_hover := get(t, "list.hoverBackground")

	fill(t, "editor.background", editor_background)
	fill(t, "editor.foreground", editor_foreground)
	fill(t, "sideBar.background", sidebar_background)
	fill(t, "sideBar.foreground", sidebar_foreground)
	fill(t, "input.background", input_background)
	fill(t, "sideBarSectionHeader.foreground", header_foreground)
	fill(t, "list.activeSelectionForeground", selection_foreground)
	fill(t, "gitDecoration.addedResourceForeground", first_color(t, "gitDecoration.addedResourceForeground", "terminal.ansiGreen", "editorGutter.addedBackground"))
	fill(t, "gitDecoration.modifiedResourceForeground", first_color(t, "gitDecoration.modifiedResourceForeground", "terminal.ansiBlue", "editorGutter.modifiedBackground"))
	fill(t, "gitDecoration.deletedResourceForeground", first_color(t, "gitDecoration.deletedResourceForeground", "terminal.ansiRed", "editorGutter.deletedBackground"))

	if has_outline && !is_fully_transparent(focus_outline) {
		// Already the resolved value.
	} else if has_border && !is_fully_transparent(focus_border) {
		base.js_map_set(&t.colors, "list.focusOutline", focus_border)
	} else {
		base.js_map_delete(&t.colors, "list.focusOutline")
	}

	if has_hover {
		same := sidebar_background != "" && base.equals_ignore_case(hover, sidebar_background)
		if same || hover_would_erase_text(hover, sidebar_background, sidebar_foreground) {
			base.js_map_delete(&t.colors, "list.hoverBackground")
		}
	}
}

// Computes everything that is derived from the theme's text: base colors, fallback chains, parsed colors, token styles and
// terminal colors. theme_parse, theme_load_file and create_theme already do it; call it again after changing a theme.
theme_resolve :: proc(t: ^Theme) {
	resolve_base_colors(t)
	normalize_theme_colors(t)
	if t.resolved_colors.allocator.procedure == nil do t.resolved_colors.allocator = theme_allocator(t)
	clear(&t.resolved_colors)
	cursor: base.Js_Map_Cursor
	for id, text in base.js_map_next(&t.colors, &cursor) {
		if color, ok := parse_color(text); ok do t.resolved_colors[id] = color
	}
	resolve_token_styles(t)
	for id, i in ANSI_COLOR_IDS do t.ansi[i] = t.resolved_colors[id] or_else parse_color(ANSI_DEFAULTS[i])
}

// The color of a VS Code color id, e.g. "list.hoverBackground". Not ok when the theme has no such color: the defaults of
// VS Code's color registry are not part of a theme.
theme_get_color :: proc(t: ^Theme, id: string) -> (color: Color, ok: bool) #optional_ok {
	color, ok = t.resolved_colors[id]
	return
}

@(rodata)
ANSI_COLOR_IDS := [16]string {
	"terminal.ansiBlack", "terminal.ansiRed", "terminal.ansiGreen", "terminal.ansiYellow",
	"terminal.ansiBlue", "terminal.ansiMagenta", "terminal.ansiCyan", "terminal.ansiWhite",
	"terminal.ansiBrightBlack", "terminal.ansiBrightRed", "terminal.ansiBrightGreen", "terminal.ansiBrightYellow",
	"terminal.ansiBrightBlue", "terminal.ansiBrightMagenta", "terminal.ansiBrightCyan", "terminal.ansiBrightWhite",
}

// VS Code's terminal colors, for themes that have none (pierre/packages/highlights/lib/theme.ts).
@(private = "file", rodata)
ANSI_DEFAULTS := [16]string {
	"#000000", "#cd3131", "#0dbc79", "#e5e510", "#2472c8", "#bc3fbc", "#11a8cd", "#e5e5e5",
	"#666666", "#f14c4c", "#23d18b", "#f5f543", "#3b8eea", "#d670d6", "#29b8db", "#ffffff",
}

// Rounds a theme font weight to a weight from 100 to 900, or 0 if it is unset or out of range.
theme_font_weight :: proc(weight: f64) -> int {
	return int(math.floor(weight / 100 + 0.5)) * 100 if weight >= 100 && weight <= 900 else 0
}
