// Ported from vscode/src/vs/editor/contrib/colorPicker/browser/{colorPickerModel,colorPickerParticipantUtils}.ts (MIT)
package editor_contrib

import "core:strings"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

// Reference counted: requests for presentations hold it, too.
Color_Picker_Model :: struct {
	refs:                       int,
	original_color:             base.Color,
	color:                      base.Color, // read-only; see color_picker_model_set_color
	presentations:              []ec.Color_Presentation, // borrowed from `source`
	source:                     ^base.Promise([]ec.Color_Presentation), // retained
	presentation_index:         int,
	on_color_flushed:           base.Emitter(base.Color),
	on_did_change_color:        base.Emitter(base.Color),
	on_did_change_presentation: base.Emitter(struct{}),
}

color_picker_model_create :: proc(color: base.Color) -> ^Color_Picker_Model {
	m := p2_new(Color_Picker_Model)
	m.refs, m.original_color, m.color = 1, color, color
	return m
}

color_picker_model_retain :: proc(m: ^Color_Picker_Model) -> ^Color_Picker_Model {
	m.refs += 1
	return m
}

color_picker_model_release :: proc(m: ^Color_Picker_Model) {
	if m == nil do return
	m.refs -= 1
	if m.refs > 0 do return
	base.emitter_destroy(&m.on_color_flushed)
	base.emitter_destroy(&m.on_did_change_color)
	base.emitter_destroy(&m.on_did_change_presentation)
	if m.source != nil do base.promise_release(m.source)
	p2_free_later(m)
}

color_picker_model_set_color :: proc(m: ^Color_Picker_Model, color: base.Color) {
	if base.color_equals(m.color, color) do return
	m.color = color
	base.fire(&m.on_did_change_color, color)
}

// nil without presentations; borrowed until they change.
color_picker_model_presentation :: proc(m: ^Color_Picker_Model) -> ^ec.Color_Presentation {
	return &m.presentations[m.presentation_index] if m.presentation_index < len(m.presentations) else nil
}

// `source` is a settled promise, or nil for none.
@(private = "file")
set_presentations :: proc(m: ^Color_Picker_Model, source: ^base.Promise([]ec.Color_Presentation)) {
	old := m.source
	m.source, m.presentations = nil, nil
	if source != nil && source.error == nil {
		m.source = base.promise_retain(source)
		m.presentations = source.value
	}
	if old != nil do base.promise_release(old)
	if m.presentation_index > len(m.presentations) - 1 do m.presentation_index = 0
	base.fire(&m.on_did_change_presentation, struct{}{})
}

color_picker_model_select_next_presentation :: proc(m: ^Color_Picker_Model) {
	if len(m.presentations) == 0 do return
	m.presentation_index = (m.presentation_index + 1) % len(m.presentations)
	color_picker_model_flush_color(m)
	base.fire(&m.on_did_change_presentation, struct{}{})
}

@(private = "file")
guess_presentation :: proc(m: ^Color_Picker_Model, original_text: string) {
	text := strings.to_lower(original_text, context.temp_allocator)
	index := -1
	for presentation, i in m.presentations do if p2_utf8(presentation.label) == text {
		index = i
		break
	}
	if index == -1 {
		// Check which presentation has the same prefix as the original text
		prefix := text
		if open := strings.index_byte(text, '('); open >= 0 do prefix = text[:open]
		for presentation, i in m.presentations do if strings.has_prefix(strings.to_lower(p2_utf8(presentation.label), context.temp_allocator), prefix) {
			index = i
			break
		}
	}
	if index != -1 && index != m.presentation_index {
		m.presentation_index = index
		base.fire(&m.on_did_change_presentation, struct{}{})
	}
}

color_picker_model_flush_color :: proc(m: ^Color_Picker_Model) {base.fire(&m.on_color_flushed, m.color)}

// ---- colorPickerParticipantUtils ----

Base_Color :: struct {
	range:    ec.Range,
	model:    ^Color_Picker_Model,
	provider: ^ec.Document_Color_Provider,
}

@(private = "file")
Create_Color :: struct {
	color:         base.Color,
	range:         ec.Range,
	provider:      ^ec.Document_Color_Provider,
	original_text: string, // owned
	promise:       ^base.Promise([]ec.Color_Presentation),
	data:          rawptr,
	done:          proc(data: rawptr, color: Maybe(Base_Color)),
}

// `done` runs exactly once, maybe at once; it takes over the reference to the model. nil if the provider is gone.
create_color_hover :: proc(services: ^platform.Services, text_model: ^ec.Text_Model, data_: Color_Data, data: rawptr, done: proc(data: rawptr, color: Maybe(Base_Color))) {
	if !color_provider_is_valid(&p2_features(services).color_provider, text_model, data_.provider) {
		done(data, nil)
		return
	}
	c := p2_new(Create_Color)
	c.color, c.range, c.provider, c.data, c.done = color_from_information(data_.info), data_.info.range, data_.provider, data, done
	c.original_text = p2_utf8(ec.text_model_get_value_in_range(text_model, c.range, allocator = context.temp_allocator), p2_heap())
	finish :: proc(c: ^Create_Color) {
		m := color_picker_model_create(c.color)
		set_presentations(m, c.promise)
		guess_presentation(m, c.original_text)
		if c.promise != nil do base.promise_release(c.promise)
		p2_delete(c.original_text)
		c.done(c.data, Base_Color{c.range, m, c.provider})
		free(c, p2_heap())
	}
	c.promise = c.provider.provide_color_presentations(c.provider.data, text_model, data_.info, nil)
	if c.promise == nil {
		finish(c)
		return
	}
	base.promise_then(c.promise, c, proc(data: rawptr, _: []ec.Color_Presentation, err: base.Error) {
		self := cast(^Create_Color)data
		if err != nil && !base.is_cancellation_error(err) do base.on_unexpected_external_error(err)
		finish(self)
	}, proc(data: rawptr) {
		self := cast(^Create_Color)data
		base.promise_release(self.promise)
		p2_delete(self.original_text)
		self.done(self.data, nil)
		free(self, p2_heap())
	})
}

// Replaces the color at `range` with the presentation, or inserts it at `insertion_ranges`. Returns where the color is now.
@(private = "file")
update_editor_model :: proc(editor: ^eb.Code_Editor, range: ec.Range, m: ^Color_Picker_Model, insertion_ranges: []ec.Range) -> ec.Range {
	presentation := color_picker_model_presentation(m)
	if presentation == nil do return range
	edits := make([dynamic]ec.Identified_Single_Edit_Operation, context.temp_allocator)
	operation :: proc(range: ec.Range, text: string16) -> ec.Identified_Single_Edit_Operation {return {operation = {range = range, text = text}}}
	edit := presentation.text_edit.? or_else ec.Languages_Text_Edit{range = range, text = presentation.label}
	for additional in presentation.additional_text_edits do append(&edits, operation(additional.range, additional.text))
	text_model := eb.code_editor_get_model(editor)
	tracked := ec.text_model_set_tracked_range(text_model, "", edit.range, .Grows_Only_When_Typing_After)
	if len(insertion_ranges) > 0 {
		for insertion in insertion_ranges do append(&edits, operation(insertion, edit.text))
	} else {
		append(&edits, operation(edit.range, edit.text))
	}
	eb.code_editor_execute_edits(editor, "colorpicker", edits[:])
	eb.code_editor_push_undo_stop(editor)
	if eb.code_editor_get_model(editor) != text_model do return edit.range
	result := ec.text_model_get_tracked_range(text_model, tracked).? or_else edit.range
	ec.text_model_set_tracked_range(text_model, tracked, nil, .Grows_Only_When_Typing_After)
	return result
}

Color_Update_Options :: struct {
	apply:            bool, // write the color into the document
	insertion_ranges: []ec.Range, // instead of `range`; copied
	data:             rawptr,
	before:           proc(data: rawptr), // just before the document changes; optional
	done:             proc(data: rawptr, range: Maybe(ec.Range)), // runs exactly once; nil if nothing was applied; optional
}

@(private = "file")
Color_Update :: struct {
	using options: Color_Update_Options,
	services:      ^platform.Services,
	editor:        ^eb.Code_Editor,
	text_model:    ^ec.Text_Model,
	model:         ^Color_Picker_Model, // retained
	range:         ec.Range,
	promise:       ^base.Promise([]ec.Color_Presentation),
}

// Asks for the presentations of `color`, gives them to the model, and with `apply` changes the document.
update_color_presentations :: proc(editor: ^eb.Code_Editor, text_model: ^ec.Text_Model, target: Base_Color, color: base.Color, range: ec.Range, options := Color_Update_Options{}) {
	if eb.code_editor_get_model(editor) != text_model || !color_provider_is_valid(&p2_features(editor.services).color_provider, text_model, target.provider) {
		if options.done != nil do options.done(options.data, nil)
		return
	}
	u := p2_new(Color_Update)
	u.options = options
	u.insertion_ranges = make([]ec.Range, len(options.insertion_ranges), p2_heap())
	copy(u.insertion_ranges, options.insertion_ranges)
	u.services, u.editor, u.text_model, u.range = editor.services, editor, text_model, range
	u.model = color_picker_model_retain(target.model)
	finish :: proc(u: ^Color_Update, set: bool) {
		result: Maybe(ec.Range)
		if set {
			set_presentations(u.model, u.promise)
			if u.apply && p2_editor_is_alive(u.services, u.editor) && eb.code_editor_get_model(u.editor) == u.text_model {
				if u.before != nil do u.before(u.data)
				result = update_editor_model(u.editor, u.range, u.model, u.insertion_ranges)
			}
		}
		if u.done != nil do u.done(u.data, result)
		if u.promise != nil do base.promise_release(u.promise)
		color_picker_model_release(u.model)
		delete(u.insertion_ranges, p2_heap())
		p2_free_later(u)
	}
	u.promise = target.provider.provide_color_presentations(target.provider.data, text_model, color_to_information(color, range), nil)
	if u.promise == nil {
		finish(u, true)
		return
	}
	base.promise_then(u.promise, u, proc(data: rawptr, _: []ec.Color_Presentation, err: base.Error) {
		if err != nil && !base.is_cancellation_error(err) do base.on_unexpected_external_error(err)
		finish(cast(^Color_Update)data, err == nil)
	}, proc(data: rawptr) {finish(cast(^Color_Update)data, false)})
}
