// Ported from vscode/src/vs/editor/contrib/colorPicker/browser/hoverColorPicker/{hoverColorPickerParticipant,hoverColorPickerContribution}.ts (MIT)
package editor_contrib

import "core:strings"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"

@(private = "file")
Color_Hover :: struct {
	using part: Hover_Part,
	model:      ^Color_Picker_Model, // retained
	provider:   ^ec.Document_Color_Provider,
}

Hover_Color_Picker_Participant :: struct {
	using participant: Editor_Hover_Participant,
	editor:            ^eb.Code_Editor,
	picker:            ^Rendered_Color, // borrowed; the visible one
}

// Reference counted: a change of the document that is under way holds it, too.
@(private = "file")
Rendered_Color :: struct {
	refs:              int,
	participant:       ^Hover_Color_Picker_Participant, // nil once disposed
	editor:            ^eb.Code_Editor,
	ctx:               Editor_Hover_Render_Context,
	text_model:        ^ec.Text_Model,
	color:             Base_Color, // the model is retained
	range:             ec.Range, // follows the changes
	widget:            ^Color_Picker_Widget,
	store:             base.Disposable_Store,
	updated_by_picker: bool,
}

hover_color_picker_participant_is_visible :: proc(p: ^Hover_Color_Picker_Participant) -> bool {return p.picker != nil}

hover_color_picker_participant_get_range :: proc(p: ^Hover_Color_Picker_Participant) -> Maybe(ec.Range) {
	return p.picker.range if p.picker != nil else nil
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ^Editor_Hover_Participant {
	p := p2_new(Hover_Color_Picker_Participant)
	p.editor = editor
	p.kind, p.hover_ordinal = .Color_Picker, 2
	p.compute_sync = proc(_: ^Editor_Hover_Participant, _: Hover_Anchor, _: []ec.Model_Decoration, _: Hover_Start_Source, _: ^[dynamic]^Hover_Part) {}
	p.compute_async = compute_async
	p.render_hover_parts = render_hover_parts
	p.get_accessible_content = proc(_: ^Editor_Hover_Participant, _: ^Hover_Part, allocator := context.allocator) -> string {
		return strings.clone("There is a color picker here.", allocator)
	}
	layout :: proc(participant: ^Editor_Hover_Participant) {
		self := cast(^Hover_Color_Picker_Participant)participant
		if self.picker != nil do color_picker_widget_layout(self.picker.widget)
	}
	p.handle_resize = layout
	p.handle_contents_changed = layout
	p.handle_hide = proc(participant: ^Editor_Hover_Participant) {(^Hover_Color_Picker_Participant)(participant).picker = nil}
	p.dispose = proc(participant: ^Editor_Hover_Participant) {p2_free_later(participant)}
	return p
}

@(private = "file")
is_valid_request :: proc(p: ^Hover_Color_Picker_Participant, source: Hover_Start_Source) -> bool {
	activated_on := eb.code_editor_get_options(p.editor).color_decorators_activated_on
	switch source {
	case .Mouse: return activated_on != .Click
	case .Click: return activated_on != .Hover
	case .Keyboard: return true
	}
	return false
}

@(private = "file")
Compute :: struct {
	participant: ^Hover_Color_Picker_Participant,
	stream:      ^Hover_Stream,
}

@(private = "file")
compute_async :: proc(participant: ^Editor_Hover_Participant, _: Hover_Anchor, line_decorations: []ec.Model_Decoration, source: Hover_Start_Source, _: base.Cancellation_Token, stream: ^Hover_Stream) {
	p := cast(^Hover_Color_Picker_Participant)participant
	model, detector := eb.code_editor_get_model(p.editor), color_detector_get(p.editor)
	if model != nil && detector != nil && is_valid_request(p, source) {
		for d in line_decorations {
			if !color_detector_is_color_decoration(detector, d) do continue
			data := color_detector_get_color_data(detector, ec.range_get_start_position(d.range)).? or_continue
			c := p2_new(Compute)
			c^ = {p, stream}
			create_color_hover(p.editor.services, model, data, c, proc(data: rawptr, color: Maybe(Base_Color)) {
				self := cast(^Compute)data
				if found, ok := color.?; ok {
					// The participant may be gone with the hover
					if self.stream.is_canceled do color_picker_model_release(found.model)
					else do hover_stream_emit(self.stream, color_hover_create(self.participant, found))
				}
				hover_stream_done(self.stream)
				free(self, p2_heap())
			})
			return
		}
	}
	hover_stream_done(stream)
}

// Takes over the reference to the model.
@(private = "file")
color_hover_create :: proc(p: ^Hover_Color_Picker_Participant, color: Base_Color) -> ^Color_Hover {
	h := p2_new(Color_Hover)
	hover_part_init(h, p, color.range)
	h.force_show_at_range = true
	h.model, h.provider = color.model, color.provider
	h.destroy = proc(part: ^Hover_Part) {
		self := cast(^Color_Hover)part
		color_picker_model_release(self.model)
		free(self, p2_heap())
	}
	return h
}

@(private = "file")
rendered_release :: proc(r: ^Rendered_Color) {
	r.refs -= 1
	if r.refs > 0 do return
	color_picker_model_release(r.color.model)
	p2_free_later(r)
}

@(private = "file")
render_hover_parts :: proc(participant: ^Editor_Hover_Participant, ctx: ^Editor_Hover_Render_Context, hover_parts: []^Hover_Part) -> Rendered_Hover_Parts {
	p := cast(^Hover_Color_Picker_Participant)participant
	result := rendered_hover_parts_make()
	text_model := eb.code_editor_get_model(p.editor)
	if len(hover_parts) == 0 || text_model == nil do return result
	options := eb.code_editor_get_options(p.editor)
	ctx.set_minimum_dimensions(ctx.data, {302, f64(options.line_height) + 8})

	h := cast(^Color_Hover)hover_parts[0]
	r := p2_new(Rendered_Color)
	r.refs, r.participant, r.editor, r.ctx, r.text_model, r.range = 1, p, p.editor, ctx^, text_model, h.range
	r.color = {h.range, color_picker_model_retain(h.model), h.provider}
	r.widget = color_picker_widget_create(ctx.fragment, h.model, options.pixel_ratio, p.editor.services.theme, .Hover)
	// A hover update renders a replacement before disposing the old one
	p.picker = r

	p2_listen(&r.store, &h.model.on_color_flushed, r, proc(data: rawptr, color: base.Color) {
		self := cast(^Rendered_Color)data
		self.refs += 1
		update_color_presentations(self.editor, self.text_model, self.color, color, self.range, {
			apply  = true,
			data   = self,
			before = proc(data: rawptr) {(^Rendered_Color)(data).updated_by_picker = true},
			done   = proc(data: rawptr, range: Maybe(ec.Range)) {
				rendered := cast(^Rendered_Color)data
				// The edits can move the color
				if new_range, ok := range.?; ok do rendered.range = new_range
				rendered_release(rendered)
			},
		})
	})
	p2_listen(&r.store, &h.model.on_did_change_color, r, proc(data: rawptr, color: base.Color) {
		self := cast(^Rendered_Color)data
		update_color_presentations(self.editor, self.text_model, self.color, color, self.range)
	})
	p2_listen(&r.store, &p.editor.on_did_change_model_content, r, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
		self := cast(^Rendered_Color)data
		if self.updated_by_picker {
			self.updated_by_picker = false
			return
		}
		editor := self.editor
		self.ctx.hide(self.ctx.data)
		eb.code_editor_focus(editor)
	})
	append(&result.parts, Rendered_Hover_Part {
		hover_part    = h,
		hover_element = r.widget.node,
		data          = r,
		dispose       = proc(data: rawptr) {
			self := cast(^Rendered_Color)data
			if self.participant.picker == self do self.participant.picker = nil
			self.participant = nil
			base.store_destroy(&self.store)
			color_picker_widget_destroy(self.widget)
			self.widget = nil
			rendered_release(self)
		},
	})
	return result
}

// ---- contribution ----

@(private = "file")
Hover_Color_Picker_Contribution :: struct {
	editor: ^eb.Code_Editor,
	store:  base.Disposable_Store,
}

@(private = "file")
create_contribution :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := p2_new(Hover_Color_Picker_Contribution)
	c.editor = editor
	p2_listen(&c.store, &editor.on_mouse_down, c, proc(data: rawptr, e: eb.Editor_Mouse_Event) {
		self := cast(^Hover_Color_Picker_Contribution)data
		if eb.code_editor_get_options(self.editor).color_decorators_activated_on == .Hover || !is_on_color_decorator(e.target) do return
		hover := content_hover_controller_get(self.editor)
		target, ok := e.target.range.?
		if hover == nil || content_hover_controller_is_color_picker_visible(hover) || !ok do return
		range := ec.range_create(target.start_line_number, target.start_column + 1, target.end_line_number, target.end_column + 1)
		content_hover_controller_show_content_hover(hover, range, .Immediate, .Click, false)
	})
	return {data = c, dispose = proc(data: rawptr) {
		self := cast(^Hover_Color_Picker_Contribution)data
		base.store_destroy(&self.store)
		p2_free_later(self)
	}}
}

@(private)
register_color_picker :: proc() {
	register_standalone_color_picker()
	eb.register_editor_contribution("editor.contrib.colorContribution", create_contribution, .Before_First_Interaction)
	register_color_detector()
	register_hover_participant(create)
	register_color_commands()
}
