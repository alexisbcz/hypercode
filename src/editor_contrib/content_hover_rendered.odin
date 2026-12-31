// Ported from vscode/src/vs/editor/contrib/hover/browser/contentHoverRendered.ts (MIT)
package editor_contrib

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"

// One row of the hover: a part, or the status bar (`participant` nil).
@(private = "file")
Row :: struct {
	hover:       ^Rendered_Content_Hover,
	index:       int,
	participant: ^Editor_Hover_Participant,
	hover_part:  ^Hover_Part, // retained
	element:     ^dom.Element, // retained
	listeners:   base.Disposable_Store,
	copy_button: ^Hover_Copy_Button,
}

// `RenderedContentHover` and `RenderedContentHoverParts`. Reference counted: an update of the verbosity keeps it, dispose ends its work.
@(private)
Rendered_Content_Hover :: struct {
	refs:                         int,
	is_disposed:                  bool,
	editor:                       ^eb.Code_Editor,
	ctx:                          Editor_Hover_Context,
	fragment:                     ^dom.Node, // retained; the hover widget takes its children
	status_bar:                   ^Editor_Hover_Status_Bar,
	rows:                         [dynamic]^Row,
	rendered:                     [dynamic]Rendered_Hover_Parts,
	highlight:                    eb.Editor_Decorations_Collection,
	markdown_participant:         ^Markdown_Hover_Participant,
	color_participant:            ^Hover_Color_Picker_Participant,
	focused_hover_part_index:     int, // -1 = none

	closest_mouse_distance:       Maybe(f64),
	initial_mouse_pos_x:          Maybe(f64),
	initial_mouse_pos_y:          Maybe(f64),
	show_at_position:             ec.Position,
	show_at_secondary_position:   ec.Position,
	should_focus:                 bool,
	source:                       Hover_Start_Source,
	should_appear_before_content: bool,
}

@(private = "file")
highlight_options: ^ec.Model_Decoration_Options

@(private)
rendered_content_hover_create :: proc(editor: ^eb.Code_Editor, result: ^Content_Hover_Result, participants: []^Editor_Hover_Participant, ctx: Editor_Hover_Context) -> ^Rendered_Content_Hover {
	r := p2_new(Rendered_Content_Hover)
	r.refs = 1
	r.editor, r.ctx = editor, ctx
	r.focused_hover_part_index = -1
	r.rows.allocator, r.rendered.allocator = p2_heap(), p2_heap()
	r.fragment = dom.node_retain(dom.create_fragment(p2_doc(editor)))
	r.status_bar = editor_hover_status_bar_create(editor.services, p2_doc(editor))

	// The parts
	render_context := Editor_Hover_Render_Context{hover = ctx, fragment = r.fragment, status_bar = r.status_bar}
	for p in participants {
		own := make([dynamic]^Hover_Part, 0, len(result.hover_parts), context.temp_allocator)
		for part in result.hover_parts do if part.owner == p do append(&own, part)
		if len(own) == 0 do continue
		rendered := p.render_hover_parts(p, &render_context, own[:])
		for part in rendered.parts do append(&r.rows, row_create(r, len(r.rows), p, part.hover_part, part.hover_element))
		append(&r.rendered, rendered)
	}
	if r.status_bar.has_content {
		dom.append_child(r.fragment, r.status_bar.hover_element)
		append(&r.rows, row_create(r, len(r.rows), nil, nil, r.status_bar.hover_element))
	}
	for row in r.rows do create_listeners_for_row(row)

	// The highlighted range
	r.highlight.editor = editor
	if len(result.hover_parts) > 0 {
		range := result.hover_parts[0].range
		for part in result.hover_parts do range = ec.range_plus_range(range, part.range)
		if highlight_options == nil {
			highlight_options = ec.model_decoration_options_register({description = "content-hover-highlight", class_name = "hoverHighlight"})
		}
		eb.editor_decorations_collection_set(&r.highlight, {{range, highlight_options}})
	}

	for p in participants {
		if p.kind == .Markdown && r.markdown_participant == nil do r.markdown_participant = cast(^Markdown_Hover_Participant)p
		if p.kind == .Color_Picker && r.color_participant == nil do r.color_participant = cast(^Hover_Color_Picker_Participant)p
	}

	anchor := result.options.anchor
	r.show_at_position, r.show_at_secondary_position = compute_hover_positions(editor, anchor.range, result.hover_parts)
	for part in result.hover_parts do if part.is_before_content do r.should_appear_before_content = true
	r.initial_mouse_pos_x, r.initial_mouse_pos_y = anchor.initial_mouse_pos_x, anchor.initial_mouse_pos_y
	r.should_focus = result.options.should_focus
	r.source = result.options.source
	return r
}

// Ends the hover and gives up the reference of rendered_content_hover_create.
@(private)
rendered_content_hover_dispose :: proc(r: ^Rendered_Content_Hover) {
	if r == nil || r.is_disposed do return
	r.is_disposed = true
	eb.editor_decorations_collection_clear(&r.highlight)
	eb.code_editor_decorations_collection_destroy(&r.highlight)
	for row in r.rows do row_release_listeners(row)
	for &rendered in r.rendered do rendered_hover_parts_dispose(&rendered)
	editor_hover_status_bar_destroy(r.status_bar)
	for row in r.rows {
		hover_part_release(row.hover_part)
		dom.node_release(row.element)
		p2_free_later(row)
	}
	clear(&r.rows)
	clear(&r.rendered)
	dom.node_release(r.fragment)
	r.fragment = nil
	release(r)
}

@(private = "file")
release :: proc(r: ^Rendered_Content_Hover) {
	r.refs -= 1
	if r.refs > 0 do return
	delete(r.rows)
	delete(r.rendered)
	p2_free_later(r)
}

@(private = "file")
row_create :: proc(r: ^Rendered_Content_Hover, index: int, participant: ^Editor_Hover_Participant, part: ^Hover_Part, element: ^dom.Element) -> ^Row {
	row := p2_new(Row)
	row^ = {hover = r, index = index, participant = participant, hover_part = part, element = dom.node_retain(element)}
	if part != nil do hover_part_retain(part)
	return row
}

@(private = "file")
create_listeners_for_row :: proc(row: ^Row) {
	p2_set_tab_index(row.element, "0")
	p2_dom_listen(&row.listeners, row.element, .Focusin, row, proc(data: rawptr, e: ^dom.Event) {
		self := cast(^Row)data
		dom.stop_propagation(e)
		self.hover.focused_hover_part_index = self.index
	})
	p2_dom_listen(&row.listeners, row.element, .Focusout, row, proc(data: rawptr, e: ^dom.Event) {
		dom.stop_propagation(e)
		(^Row)(data).hover.focused_hover_part_index = -1
	})
	if row.participant == nil || row.participant.kind == .Color_Picker || row.participant.hide_copy_button do return
	row.copy_button = hover_copy_button_create(row.hover.editor.services, row.element, row, proc(data: rawptr) -> string {
		self := cast(^Row)data
		p := self.participant
		if p.get_copy_content != nil do return p.get_copy_content(p, self.hover_part, context.temp_allocator)
		return p.get_accessible_content(p, self.hover_part, context.temp_allocator)
	})
}

@(private = "file")
row_release_listeners :: proc(row: ^Row) {
	base.store_destroy(&row.listeners)
	row.listeners = {}
	if row.copy_button != nil do hover_copy_button_destroy(row.copy_button)
	row.copy_button = nil
}

@(private)
rendered_content_hover_has_children :: proc(r: ^Rendered_Content_Hover) -> bool {return len(r.rows) > 0}

@(private)
rendered_content_hover_focus_part :: proc(r: ^Rendered_Content_Hover, index: int) {
	if index >= 0 && index < len(r.rows) do dom.focus(r.rows[index].element)
}

@(private)
rendered_content_hover_get_accessible_content :: proc(r: ^Rendered_Content_Hover, allocator := context.allocator) -> string {
	parts := make([]string, len(r.rows), context.temp_allocator)
	for &part, i in parts do part = rendered_content_hover_get_accessible_content_at(r, i, context.temp_allocator)
	return strings.join(parts, "\n\n", allocator)
}

@(private)
rendered_content_hover_get_accessible_content_at :: proc(r: ^Rendered_Content_Hover, index: int, allocator := context.allocator) -> string {
	if index < 0 || index >= len(r.rows) do return strings.clone("", allocator)
	row := r.rows[index]
	if row.participant != nil do return row.participant.get_accessible_content(row.participant, row.hover_part, allocator)
	b := strings.builder_make(allocator)
	strings.write_string(&b, "This is a hover status bar.")
	for action in r.status_bar.actions {
		if action.action_keybinding_label != "" {
			fmt.sbprintf(&b, "\nIt has an action with label %s and keybinding %s.", action.action_label, action.action_keybinding_label)
		} else {
			fmt.sbprintf(&b, "\nIt has an action with label %s.", action.action_label)
		}
	}
	return strings.to_string(b)
}

@(private)
rendered_content_hover_is_color_picker_visible :: proc(r: ^Rendered_Content_Hover) -> bool {
	return r.color_participant != nil && hover_color_picker_participant_is_visible(r.color_participant)
}

@(private)
rendered_content_hover_get_color_picker_range :: proc(r: ^Rendered_Content_Hover) -> Maybe(ec.Range) {
	return hover_color_picker_participant_get_range(r.color_participant) if r.color_participant != nil else nil
}

// ---- verbosity ----

@(private = "file")
Verbosity_Update :: struct {
	hover:  ^Rendered_Content_Hover, // retained
	action: ec.Hover_Verbosity_Action,
	index:  int,
	next:   int,
	end:    int,
	focus:  bool,
}

@(private = "file")
first_markdown_row :: proc(r: ^Rendered_Content_Hover) -> int {
	for row, i in r.rows do if row.participant != nil && row.participant == &r.markdown_participant.participant do return i
	return -1
}

// Which Markdown hover a row is; -1 if it is none.
@(private = "file")
markdown_index :: proc(r: ^Rendered_Content_Hover, index: int) -> int {
	if r.markdown_participant == nil || index < 0 || index >= len(r.rows) do return -1
	if r.rows[index].participant != &r.markdown_participant.participant do return -1
	return index - first_markdown_row(r)
}

@(private)
rendered_content_hover_supports_verbosity :: proc(r: ^Rendered_Content_Hover, index: int, action: ec.Hover_Verbosity_Action) -> bool {
	i := markdown_index(r, index)
	return i >= 0 && markdown_hover_participant_supports_verbosity(r.markdown_participant, i, action)
}

// Asks the providers for more or fewer details, for the row `index` or for all rows (-1).
@(private)
rendered_content_hover_update_verbosity :: proc(r: ^Rendered_Content_Hover, action: ec.Hover_Verbosity_Action, index: int, focus: bool) {
	if r.markdown_participant == nil do return
	u := p2_new(Verbosity_Update)
	r.refs += 1
	u^ = {hover = r, action = action, index = index, focus = focus, next = index, end = index + 1}
	if index < 0 {
		u.next, u.end = 0, 0
		if first := first_markdown_row(r); first >= 0 {
			u.next = first
			for row, i in r.rows do if row.participant == &r.markdown_participant.participant do u.end = i + 1
		}
	}
	verbosity_update_step(u)
}

@(private = "file")
verbosity_update_step :: proc(u: ^Verbosity_Update) {
	r := u.hover
	for !r.is_disposed && u.next < u.end {
		i := markdown_index(r, u.next)
		if i < 0 {
			u.next += 1
			continue
		}
		markdown_hover_participant_update_verbosity(r.markdown_participant, u.action, i, u, proc(data: rawptr, part: ^Hover_Part, element: ^dom.Element) {
			self := cast(^Verbosity_Update)data
			hover := self.hover
			if part != nil && !hover.is_disposed {
				row := hover.rows[self.next]
				row_release_listeners(row)
				old_part, old_element := row.hover_part, row.element
				row.hover_part, row.element = hover_part_retain(part), dom.node_retain(element)
				hover_part_release(old_part)
				dom.node_release(old_element)
				create_listeners_for_row(row)
			}
			self.next += 1
			verbosity_update_step(self)
		})
		return
	}
	if !r.is_disposed {
		if u.focus {
			if u.index >= 0 do rendered_content_hover_focus_part(r, u.index)
			else do r.ctx.focus(r.ctx.data)
		}
		r.ctx.on_contents_changed(r.ctx.data)
	}
	release(r)
	p2_free_later(u)
}

// ---- positions ----

// Where to show a hover with these parts: the preferred position and the leftmost one on the same line.
compute_hover_positions :: proc(editor: ^eb.Code_Editor, anchor_range: ec.Range, hover_parts: []^Hover_Part) -> (show_at, show_at_secondary: ec.Position) {
	start_column_boundary := 1
	if view_model := eb.code_editor_get_view_model(editor); view_model != nil {
		// Ensure the range is on the current view line
		converter := view_model.coordinates_converter
		view_range := converter.convert_model_range_to_view_range(converter.data, anchor_range)
		min_column := ec.view_model_get_line_min_column(view_model, view_range.start_line_number)
		start_column_boundary = converter.convert_view_position_to_model_position(converter.data, {view_range.start_line_number, min_column}).column
	}

	// The anchor range is always on a single line
	line_number := anchor_range.start_line_number
	secondary_column := anchor_range.start_column
	force_show_at_range: Maybe(ec.Range)
	for part in hover_parts {
		if part.range.start_line_number == line_number && part.range.end_line_number == line_number {
			// This message has a range that is completely sitting on the line of the anchor
			secondary_column = max(min(secondary_column, part.range.start_column), start_column_boundary)
		}
		if part.force_show_at_range do force_show_at_range = part.range
	}
	if range, ok := force_show_at_range.?; ok {
		position := ec.range_get_start_position(range)
		return position, position
	}
	return ec.range_get_start_position(anchor_range), {line_number, secondary_column}
}
