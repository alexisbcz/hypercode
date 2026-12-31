// Ported from vscode/src/vs/editor/contrib/inlayHints/browser/inlayHintsHover.ts (MIT)
package editor_contrib

import "core:fmt"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

// The hover of a part of a hint.
@(private = "file")
Inlay_Hints_Hover :: struct {
	using markdown: Markdown_Hover_Participant,
	// Anchors only borrow their hint, and are used after the mouse event: this keeps the last ones alive.
	suggested:      [16]^Inlay_Hint_Item,
	next_suggested: int,
}

@(private)
inlay_hints_hover_create :: proc(editor: ^eb.Code_Editor) -> ^Editor_Hover_Participant {
	p := p2_new(Inlay_Hints_Hover)
	markdown_hover_participant_init(p, editor)
	p.kind = .Other
	p.hover_ordinal = 6
	p.suggest_hover_anchor = suggest_hover_anchor
	p.compute_sync = proc(_: ^Editor_Hover_Participant, _: Hover_Anchor, _: []ec.Model_Decoration, _: Hover_Start_Source, _: ^[dynamic]^Hover_Part) {}
	p.compute_async = compute_async
	p.dispose = proc(participant: ^Editor_Hover_Participant) {
		self := cast(^Inlay_Hints_Hover)participant
		for item in self.suggested do inlay_hint_item_release(item)
		p2_free_later(self)
	}
	return p
}

@(private = "file")
suggest_hover_anchor :: proc(participant: ^Editor_Hover_Participant, e: ^eb.Editor_Mouse_Event) -> Maybe(Hover_Anchor) {
	p := cast(^Inlay_Hints_Hover)participant
	part, ok := inlay_hint_label_part_of_target(e.target)
	if !ok || inlay_hints_controller_get(p.editor) == nil do return nil
	is_kept := false
	for item in p.suggested do if item == part.item do is_kept = true
	if !is_kept {
		slot := &p.suggested[p.next_suggested]
		p.next_suggested = (p.next_suggested + 1) % len(p.suggested)
		inlay_hint_item_release(slot^)
		slot^ = inlay_hint_item_retain(part.item)
	}
	return Hover_Anchor {
		type                  = .Foreign_Element,
		priority              = 10,
		owner                 = p,
		range                 = part.item.anchor.range,
		initial_mouse_pos_x   = e.event.posx,
		initial_mouse_pos_y   = e.event.posy,
		supports_marker_hover = true,
		element               = part.item,
		element_index         = part.index,
	}
}

@(private = "file")
Computation :: struct {
	participant: ^Inlay_Hints_Hover, // valid as long as the stream is not cancelled
	services:    ^platform.Services,
	item:        ^Inlay_Hint_Item, // retained
	index:       int,
	stream:      ^Hover_Stream,
	reference:   ^base.Promise(^ec.Resolved_Text_Editor_Model), // the document of the location
}

@(private = "file")
computation_end :: proc(data: rawptr) {
	c := cast(^Computation)data
	hover_stream_done(c.stream)
	base.promise_release(c.reference)
	inlay_hint_item_release(c.item)
	p2_free_later(c)
}

@(private = "file")
compute_async :: proc(
	participant: ^Editor_Hover_Participant, anchor: Hover_Anchor, _: []ec.Model_Decoration, _: Hover_Start_Source, token: base.Cancellation_Token, stream: ^Hover_Stream,
) {
	p := cast(^Inlay_Hints_Hover)participant
	item: ^Inlay_Hint_Item
	if anchor.type == .Foreign_Element && anchor.owner == participant do for kept in p.suggested {
		if kept != nil && rawptr(kept) == anchor.element do item = kept
	}
	if item == nil {
		hover_stream_done(stream)
		return
	}
	c := p2_new(Computation)
	c^ = {p, p.editor.services, inlay_hint_item_retain(item), anchor.element_index, stream, nil}
	resolving := inlay_hint_item_resolve(c.services, item, token)
	base.promise_then(resolving, c, proc(data: rawptr, _: struct{}, _: base.Error) {emit_parts(cast(^Computation)data)}, computation_end)
	base.promise_release(resolving)
}

@(private = "file")
emit :: proc(c: ^Computation, content: base.Markdown_String, ordinal: int) {
	hover_stream_emit(c.stream, markdown_hover_create(c.participant, c.item.anchor.range, {content}, false, ordinal))
}

@(private = "file")
emit_text :: proc(c: ^Computation, text: string, ordinal: int) {
	m: base.Markdown_String
	base.markdown_string_init(&m, allocator = context.temp_allocator)
	base.markdown_string_append_text(&m, text)
	emit(c, m, ordinal)
}

@(private = "file")
emit_tooltip :: proc(c: ^Computation, tooltip: ec.Documentation, ordinal: int) {
	switch t in tooltip {
	case string: if t != "" do emit_text(c, t, ordinal)
	case base.Markdown_String: emit(c, t, ordinal)
	}
}

@(private = "file")
emit_parts :: proc(c: ^Computation) {
	if c.stream.is_canceled {
		computation_end(c)
		return
	}
	hint := c.item.hint
	part := inlay_hint_item_get_part(c.item, c.index)

	// (1) Inlay tooltip
	emit_tooltip(c, hint.tooltip, 0)
	// (1.2) Inlay double click gesture
	if len(hint.text_edits) > 0 do emit_text(c, "Double-click to insert", 10001)
	// (2) Inlay label part tooltip
	emit_tooltip(c, part.tooltip, 1)

	// (2.2) Inlay label part help hover
	location, has_location := part.location.?
	command, has_command := part.command.?
	keys: string
	if eb.code_editor_get_options(c.participant.editor).multi_cursor_modifier == .Alt_Key do keys = "cmd + click" when base.IS_MACINTOSH else "ctrl + click"
	else do keys = "option + click" when base.IS_MACINTOSH else "alt + click"
	if has_location {
		emit_text(c, fmt.tprintf("Go to Definition (%s), right click for more" if has_command else "Go to Definition (%s)", keys), 10000)
	} else if has_command {
		// Trusted for this command only. Its title comes from the language server, so it is escaped.
		commands := [1]string{command.id}
		m: base.Markdown_String
		base.markdown_string_init(&m, options = {is_trusted = base.Markdown_String_Trusted_Options{commands[:]}}, allocator = context.temp_allocator)
		base.markdown_string_append_link(&m, base.create_command_uri(command.id, ..command.arguments, allocator = context.temp_allocator), "Execute Command", command.title)
		base.markdown_string_append_markdown(&m, fmt.tprintf(" (%s)", keys))
		emit(c, m, 10000)
	}

	// (3) Inlay label part location tooltip
	documents := platform.services_get(c.services, ec.Text_Model_Service)
	if !has_location || documents == nil {
		computation_end(c)
		return
	}
	c.reference = documents.create_model_reference(documents.data, location.uri)
	base.promise_then(c.reference, c, proc(data: rawptr, document: ^ec.Resolved_Text_Editor_Model, err: base.Error) {
		self := cast(^Computation)data
		if err != nil do base.on_unexpected_error(err)
		location, has_location := inlay_hint_item_get_part(self.item, self.index).location.?
		features := p2_features(self.services)
		if err != nil || self.stream.is_canceled || !has_location || document == nil || document.text_editor_model == nil || features == nil {
			computation_end(self)
			return
		}
		position := ec.range_get_start_position(location.range)
		get_hover_provider_results(&features.hover_provider, document.text_editor_model, position, base.cancellation_token_source_token(self.stream.token_source), false, self, proc(data: rawptr, result: Hover_Provider_Result) {
			c := cast(^Computation)data
			if !c.stream.is_canceled && !base.is_empty_markdown_string(result.hover.contents) {
				hover_stream_emit(c.stream, markdown_hover_create(c.participant, c.item.anchor.range, result.hover.contents, false, 2 + result.ordinal))
			}
			base.promise_release(result.promise)
		}, computation_end)
	}, computation_end)
}
