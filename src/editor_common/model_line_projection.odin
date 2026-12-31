// Ported from vscode/src/vs/editor/common/viewModel/modelLineProjection.ts (MIT)
package editor_common

import "core:mem"
import "hc:base"

// How a model line is shown: wrapped and with injected text if there is `data`, else unchanged.
// Upstream's classes ModelLineProjection, IdentityModelLineProjection and HiddenModelLineProjection in one.
Model_Line_Projection :: struct {
	data:    ^Model_Line_Projection_Data, // owned by the collection of lines
	visible: bool,
}

model_line_projection_get_view_line_count :: proc(p: Model_Line_Projection) -> int {
	if !p.visible do return 0
	return p.data == nil ? 1 : model_line_projection_data_get_output_line_count(p.data)
}

@(private = "file")
assert_visible :: #force_inline proc(p: Model_Line_Projection, loc := #caller_location) {
	assert(p.visible, "not supported for a hidden line", loc)
}

@(private = "file")
break_offset_before :: proc(data: ^Model_Line_Projection_Data, output_line_index: int) -> int {
	return output_line_index > 0 ? data.break_offsets[output_line_index - 1] : 0
}

// Owned by the caller.
model_line_projection_get_view_line_content :: proc(
	p: Model_Line_Projection,
	model: ^Text_Model,
	model_line_number, output_line_index: int,
	allocator := context.allocator,
) -> string16 {
	assert_visible(p)
	if p.data == nil do return base.text_clone(text_model_get_line_content(model, model_line_number), allocator)

	line := text_model_get_line_content(model, model_line_number)
	if p.data.injection_offsets != nil do line = apply_injections(p.data, line)
	start := break_offset_before(p.data, output_line_index)
	end := p.data.break_offsets[output_line_index]
	indent := output_line_index > 0 ? p.data.wrapped_text_indent_length : 0
	return indented(line[clamp(start, 0, len(line)):clamp(end, 0, len(line))], indent, allocator)
}

@(private = "file")
apply_injections :: proc(data: ^Model_Line_Projection_Data, line: string16) -> string16 {
	texts := make([]Line_Injected_Text, len(data.injection_offsets), context.temp_allocator)
	for offset, i in data.injection_offsets do texts[i] = {column = offset + 1, options = data.injection_options[i]}
	return line_injected_text_apply_injected_text(line, texts, context.temp_allocator)
}

@(private = "file")
indented :: proc(text: string16, indent: int, allocator: mem.Allocator) -> string16 {
	units := make([]u16, indent + len(text), allocator)
	for &unit in units[:indent] do unit = ' '
	copy(units[indent:], base.text_units(text))
	return string16(units)
}

model_line_projection_get_view_line_length :: proc(
	p: Model_Line_Projection,
	model: ^Text_Model,
	model_line_number, output_line_index: int,
) -> int {
	assert_visible(p)
	if p.data == nil do return text_model_get_line_length(model, model_line_number)
	return model_line_projection_data_get_line_length(p.data, output_line_index)
}

model_line_projection_get_view_line_min_column :: proc(
	p: Model_Line_Projection,
	model: ^Text_Model,
	model_line_number, output_line_index: int,
) -> int {
	assert_visible(p)
	if p.data == nil do return text_model_get_line_min_column(model, model_line_number)
	return model_line_projection_data_get_min_output_offset(p.data, output_line_index) + 1
}

model_line_projection_get_view_line_max_column :: proc(
	p: Model_Line_Projection,
	model: ^Text_Model,
	model_line_number, output_line_index: int,
) -> int {
	assert_visible(p)
	if p.data == nil do return text_model_get_line_max_column(model, model_line_number)
	return model_line_projection_data_get_max_output_offset(p.data, output_line_index) + 1
}

model_line_projection_get_view_line_continues_with_wrapped_line :: proc(p: Model_Line_Projection, output_line_index: int) -> bool {
	assert_visible(p)
	return p.data != nil && output_line_index + 1 < model_line_projection_get_view_line_count(p)
}

// Everything in the result is allocated with `allocator`; use an arena or the temp allocator.
model_line_projection_get_view_line_data :: proc(
	p: Model_Line_Projection,
	model: ^Text_Model,
	model_line_number, output_line_index, base_view_line_number: int,
	allocator := context.allocator,
) -> View_Line_Data {
	needed := [1]bool{true}
	result: [1]Maybe(View_Line_Data)
	model_line_projection_get_view_lines_data(
		p,
		model,
		model_line_number,
		output_line_index,
		1,
		base_view_line_number,
		0,
		needed[:],
		result[:],
		allocator,
	)
	return result[0].?
}

// Fills `result[global_start_index:]` for `line_count` view lines of the model line, starting at `output_line_index`.
// Everything is allocated with `allocator`; use an arena or the temp allocator.
model_line_projection_get_view_lines_data :: proc(
	p: Model_Line_Projection,
	model: ^Text_Model,
	model_line_number, output_line_index, line_count, base_view_line_number, global_start_index: int,
	needed: []bool,
	result: []Maybe(View_Line_Data),
	allocator := context.allocator,
) {
	assert_visible(p)
	any_needed := false
	count := p.data == nil ? 1 : line_count
	for i in global_start_index ..< global_start_index + count {
		result[i] = nil
		if i < len(needed) && needed[i] do any_needed = true
	}
	if !any_needed do return

	if p.data == nil {
		result[global_start_index] = view_line_data_of_model_line(model, model_line_number, allocator)
		return
	}

	inline_decorations := injected_text_inline_decorations_compute(p.data, base_view_line_number, allocator)
	line_tokens := tokenization_text_model_part_get_line_tokens(model.tokenization, model_line_number)
	line_with_injections := get_line_tokens_with_injections(
		line_tokens,
		p.data.injection_options,
		p.data.injection_offsets,
		allocator,
	)
	for i in 0 ..< count {
		global_index := global_start_index + i
		if global_index >= len(needed) || !needed[global_index] do continue
		output_index := output_line_index + i
		indent := output_index > 0 ? p.data.wrapped_text_indent_length : 0
		tokens := line_tokens_slice_and_inflate(
			line_with_injections,
			break_offset_before(p.data, output_index),
			p.data.break_offsets[output_index],
			indent,
		)
		content := indented(view_line_tokens_get_line_content(tokens), indent, allocator)
		start_visible_column := 0
		if output_index > 0 && output_index - 1 < len(p.data.break_offsets_visible_column) {
			start_visible_column = int(p.data.break_offsets_visible_column[output_index - 1])
		}
		result[global_index] = View_Line_Data {
			content                     = content,
			continues_with_wrapped_line = model_line_projection_get_view_line_continues_with_wrapped_line(p, output_index),
			min_column                  = model_line_projection_data_get_min_output_offset(p.data, output_index) + 1,
			max_column                  = len(content) + 1,
			start_visible_column        = start_visible_column,
			tokens                      = tokens,
			inline_decorations          = inline_decorations != nil ? inline_decorations[output_index] : nil,
		}
	}
}

// The view line of a model line that is shown unchanged. Everything is allocated with `allocator`.
view_line_data_of_model_line :: proc(model: ^Text_Model, model_line_number: int, allocator := context.allocator) -> View_Line_Data {
	line_tokens := tokenization_text_model_part_get_line_tokens(model.tokenization, model_line_number)
	// The tokens of the model are only borrowed
	tokens := line_tokens_clone(line_tokens, allocator)
	content := line_tokens_get_line_content(tokens)
	return {
		content = content,
		min_column = 1,
		max_column = len(content) + 1,
		tokens = line_tokens_inflate(tokens),
	}
}

model_line_projection_get_model_column_of_view_position :: proc(p: Model_Line_Projection, output_line_index, output_column: int) -> int {
	assert_visible(p)
	if p.data == nil do return output_column
	return model_line_projection_data_translate_to_input_offset(p.data, output_line_index, output_column - 1) + 1
}

model_line_projection_get_view_position_of_model_position :: proc(
	p: Model_Line_Projection,
	delta_line_number, input_column: int,
	affinity := Position_Affinity.None,
) -> Position {
	assert_visible(p)
	if p.data == nil do return {delta_line_number, input_column}
	r := model_line_projection_data_translate_to_output_position(p.data, input_column - 1, affinity)
	return output_position_to_position(r, delta_line_number)
}

model_line_projection_get_view_line_number_of_model_position :: proc(
	p: Model_Line_Projection,
	delta_line_number, input_column: int,
) -> int {
	assert_visible(p)
	if p.data == nil do return delta_line_number
	r := model_line_projection_data_translate_to_output_position(p.data, input_column - 1)
	return delta_line_number + r.output_line_index
}

model_line_projection_normalize_position :: proc(
	p: Model_Line_Projection,
	output_line_index: int,
	output_position: Position,
	affinity: Position_Affinity,
) -> Position {
	if p.data == nil {
		assert_visible(p)
		return output_position
	}
	base_view_line_number := output_position.line_number - output_line_index
	r := model_line_projection_data_normalize_output_position(p.data, output_line_index, output_position.column - 1, affinity)
	return output_position_to_position(r, base_view_line_number)
}

model_line_projection_get_injected_text_at :: proc(
	p: Model_Line_Projection,
	output_line_index, output_column: int,
) -> Maybe(Injected_Text) {
	if p.data == nil {
		assert_visible(p)
		return nil
	}
	return model_line_projection_data_get_injected_text(p.data, output_line_index, output_column - 1)
}
