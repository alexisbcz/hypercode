// Ported from vscode/src/vs/editor/common/model/bracketPairsTextModelPart/colorizedBracketPairsDecorationProvider.ts (MIT)
//
// Bracket colours are decorations that are computed when somebody asks for them. The CSS rules of upstream become
// bracket_highlighting_color.
package editor_common

import "base:runtime"
import "core:fmt"
import "hc:base"

BRACKET_COLOR_LEVELS :: 30

UNEXPECTED_CLOSING_BRACKET_CLASS_NAME :: "unexpected-closing-bracket"

Colorized_Bracket_Pairs_Decoration_Provider :: struct {
	text_model:           ^Text_Model,
	colorization_options: Bracket_Pair_Colorization_Options,
	on_did_change:        base.Emitter(struct{}),
	listener:             base.Disposable,
	allocator:            runtime.Allocator,
}

// The options of the decorations and their ids live forever: there are only 31 different ones.
@(private = "file")
level_options: [BRACKET_COLOR_LEVELS + 1]^Model_Decoration_Options

colorized_bracket_pairs_decoration_provider_create :: proc(model: ^Text_Model, allocator := context.allocator) -> ^Colorized_Bracket_Pairs_Decoration_Provider {
	p := new(Colorized_Bracket_Pairs_Decoration_Provider, allocator)
	p.allocator = allocator
	p.text_model = model
	p.colorization_options = model.options.bracket_pair_colorization_options
	p.listener = base.subscribe(&model.bracket_pairs.on_did_change, p, proc(data: rawptr, _: struct{}) {
		base.fire(&(^Colorized_Bracket_Pairs_Decoration_Provider)(data).on_did_change, struct{}{})
	})
	if level_options[0] == nil {
		for &o, level in level_options {
			text: [48]u8
			name := UNEXPECTED_CLOSING_BRACKET_CLASS_NAME if level == BRACKET_COLOR_LEVELS else fmt.bprintf(text[:], "bracket-highlighting-%d", level)
			o = model_decoration_options_register({description = "BracketPairColorization", inline_class_name = name})
		}
	}
	return p
}

colorized_bracket_pairs_decoration_provider_destroy :: proc(p: ^Colorized_Bracket_Pairs_Decoration_Provider) {
	base.dispose(&p.listener)
	base.emitter_destroy(&p.on_did_change)
	free(p, p.allocator)
}

colorized_bracket_pairs_decoration_provider_handle_did_change_options :: proc(p: ^Colorized_Bracket_Pairs_Decoration_Provider, e: Model_Options_Changed_Event) {
	p.colorization_options = p.text_model.options.bracket_pair_colorization_options
}

// Appends decorations. Their `id` is empty: a computed decoration can not be looked up. Nothing for owner 0, as upstream has it
// for calls without an owner.
colorized_bracket_pairs_decoration_provider_get_decorations_in_range :: proc(
	p: ^Colorized_Bracket_Pairs_Decoration_Provider,
	range: Range,
	owner_id: int,
	filter_out_validation, only_minimap_decorations: bool,
	result: ^[dynamic]Model_Decoration,
) {
	// Bracket pair colorization decorations are not rendered in the minimap
	if only_minimap_decorations || owner_id == 0 || !p.colorization_options.enabled do return
	brackets := bracket_pairs_text_model_part_get_brackets_in_range(p.text_model.bracket_pairs, range, true)
	defer delete(brackets)
	reserve(result, len(result) + len(brackets))
	for b in brackets {
		level := BRACKET_COLOR_LEVELS
		if !b.is_invalid {
			level = b.nesting_level_of_equal_bracket_type if p.colorization_options.independent_color_pool_per_bracket_type else b.nesting_level
			level %%= BRACKET_COLOR_LEVELS
		}
		append(result, Model_Decoration{range = b.range, options = level_options[level]})
	}
}

colorized_bracket_pairs_decoration_provider_get_all_decorations :: proc(
	p: ^Colorized_Bracket_Pairs_Decoration_Provider,
	owner_id: int,
	filter_out_validation: bool,
	result: ^[dynamic]Model_Decoration,
) {
	range := Range{1, 1, text_model_get_line_count(p.text_model), 1}
	colorized_bracket_pairs_decoration_provider_get_decorations_in_range(p, range, owner_id, filter_out_validation, false, result)
}

// The theme rule for a bracket of a level: `colors` are editorBracketHighlight.foreground1 to 6 of the theme, of which missing and
// fully transparent ones are skipped. ok is false if none is left.
bracket_highlighting_color :: proc(level: int, colors: []Maybe(base.Color)) -> (color: base.Color, ok: bool) {
	usable: [6]base.Color
	count := 0
	for maybe in colors {
		c, given := maybe.?
		if !given || c.rgba.a == 0 || count == len(usable) do continue
		usable[count] = c
		count += 1
	}
	if count == 0 do return
	return usable[(level %% BRACKET_COLOR_LEVELS) % count], true
}
