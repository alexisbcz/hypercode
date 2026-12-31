// Ported from vscode/src/vs/editor/contrib/hover/browser/markdownHoverParticipant.ts (MIT)
//
// Hovers of language servers and of decorations. Their Markdown is untrusted: it is shown only through render_markdown of platform_ui,
// which runs command links only if the Markdown says that it is trusted.
package editor_contrib

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"

HOVER_INCREASE_VERBOSITY_ICON := base.CODICON_ADD_SMALL
HOVER_DECREASE_VERBOSITY_ICON := base.CODICON_REMOVE_SMALL

// The answer of a provider, with what it takes to ask for more or fewer details.
Markdown_Hover_Source :: struct {
	hover:    ec.Hover, // borrowed from `promise`
	provider: ^ec.Hover_Provider,
	position: ec.Position,
	promise:  ^base.Promise(Maybe(ec.Hover)), // retained
}

Markdown_Hover :: struct {
	using part:   Hover_Part,
	contents:     []base.Markdown_String, // owned, or borrowed from the source
	ordinal:      int,
	source:       Maybe(Markdown_Hover_Source),
	copy_content: string, // owned; "" = the text of the hover
}

// Copies the contents. The caller owns the reference.
markdown_hover_create :: proc(owner: ^Editor_Hover_Participant, range: ec.Range, contents: []base.Markdown_String, is_before_content: bool, ordinal: int, copy_content := "") -> ^Markdown_Hover {
	h := p2_new(Markdown_Hover)
	hover_part_init(h, owner, range)
	h.is_before_content, h.ordinal = is_before_content, ordinal
	h.contents = make([]base.Markdown_String, len(contents), p2_heap())
	for content, i in contents do h.contents[i] = base.markdown_string_clone(content, p2_heap())
	h.copy_content = p2_clone(copy_content)
	h.destroy = markdown_hover_destroy
	return h
}

// Takes over the reference to source.promise.
markdown_hover_create_from_source :: proc(owner: ^Editor_Hover_Participant, range: ec.Range, is_before_content: bool, ordinal: int, source: Markdown_Hover_Source) -> ^Markdown_Hover {
	h := p2_new(Markdown_Hover)
	hover_part_init(h, owner, range)
	h.is_before_content, h.ordinal = is_before_content, ordinal
	h.contents = source.hover.contents
	h.source = source
	h.destroy = markdown_hover_destroy
	return h
}

@(private = "file")
markdown_hover_destroy :: proc(part: ^Hover_Part) {
	h := cast(^Markdown_Hover)part
	if source, ok := h.source.?; ok {
		base.promise_release(source.promise)
	} else {
		for &content in h.contents do base.markdown_string_destroy(&content)
		delete(h.contents, p2_heap())
	}
	p2_delete(h.copy_content)
	free(h, p2_heap())
}

@(private = "file")
supports_verbosity_action :: proc(source: Maybe(Markdown_Hover_Source), action: ec.Hover_Verbosity_Action) -> bool {
	s := source.? or_return
	return s.hover.can_increase_verbosity if action == .Increase else s.hover.can_decrease_verbosity
}

// ---- the participant ----

// Other participants embed it as their first field and replace procedures, see markdown_hover_participant_init.
Markdown_Hover_Participant :: struct {
	using participant: Editor_Hover_Participant,
	editor:            ^eb.Code_Editor,
	rendered:          ^Markdown_Rendered_Hover_Parts, // the last ones; nil when they are gone
}

markdown_hover_participant_init :: proc(p: ^Markdown_Hover_Participant, editor: ^eb.Code_Editor) {
	p.editor = editor
	p.kind = .Markdown
	p.hover_ordinal = 3
	p.compute_sync = compute_sync
	p.compute_async = compute_async
	p.create_loading_message = create_loading_message
	p.render_hover_parts = markdown_hover_participant_render_hover_parts
	p.get_accessible_content = proc(participant: ^Editor_Hover_Participant, part: ^Hover_Part, allocator := context.allocator) -> string {
		return get_accessible_content(cast(^Markdown_Hover_Participant)participant, part, allocator)
	}
	p.get_copy_content = proc(participant: ^Editor_Hover_Participant, part: ^Hover_Part, allocator := context.allocator) -> string {
		if h := cast(^Markdown_Hover)part; h.copy_content != "" do return strings.clone(h.copy_content, allocator)
		return get_accessible_content(cast(^Markdown_Hover_Participant)participant, part, allocator)
	}
	p.dispose = proc(participant: ^Editor_Hover_Participant) {p2_free_later(participant)}
}

@(private = "file")
create_loading_message :: proc(p: ^Editor_Hover_Participant, anchor: Hover_Anchor) -> ^Hover_Part {
	return markdown_hover_create(p, anchor.range, {{value = "Loading..."}}, false, 2000)
}

// The part and the borrowed messages of the long lines have a trusted link to our own command.
@(private = "file")
compute_sync :: proc(participant: ^Editor_Hover_Participant, anchor: Hover_Anchor, line_decorations: []ec.Model_Decoration, source: Hover_Start_Source, result: ^[dynamic]^Hover_Part) {
	p := cast(^Markdown_Hover_Participant)participant
	model := eb.code_editor_get_model(p.editor)
	if model == nil || anchor.type != .Range do return

	line_number := anchor.range.start_line_number
	max_column := ec.text_model_get_line_max_column(model, line_number)
	line_length := ec.text_model_get_line_length(model, line_number)
	language_id := ec.text_model_get_language_id_at_position(model, line_number, anchor.range.start_column)
	options := eb.code_editor_get_options(p.editor)
	index := 1000

	stop_rendering_line_after := options.stop_rendering_line_after
	max_tokenization_line_length := platform.configuration_service_get_number(p.editor.services.configuration, "editor.maxTokenizationLineLength", -1, {override_identifier = language_id})
	LINK :: " [Don't Show Again](command:" + HIDE_LONG_LINE_WARNING_HOVER_ACTION_ID + ")"
	warning := ""
	if stop_rendering_line_after >= 0 && line_length > stop_rendering_line_after && anchor.range.start_column >= stop_rendering_line_after {
		warning = "Rendering paused for long line for performance reasons. This can be configured via `editor.stopRenderingLineAfter`." + LINK
	} else if max_tokenization_line_length >= 0 && f64(line_length) >= max_tokenization_line_length {
		warning = "Tokenization is skipped for long lines for performance reasons. This can be configured via `editor.maxTokenizationLineLength`." + LINK
	}
	if warning != "" && options.hover.show_long_line_warning {
		append(result, markdown_hover_create(p, anchor.range, {{value = warning, is_trusted = true}}, false, index))
		index += 1
	}

	is_before_content := false
	for d in line_decorations {
		start_column := d.range.start_column if d.range.start_line_number == line_number else 1
		end_column := d.range.end_column if d.range.end_line_number == line_number else max_column
		if base.is_empty_markdown_string(d.options.hover_message) do continue
		if d.options.before_content_class_name != "" do is_before_content = true
		range := ec.range_create(line_number, start_column, line_number, end_column)
		append(result, markdown_hover_create(p, range, d.options.hover_message, is_before_content, index, p2_utf8(d.options.hover_message_copy_content)))
		index += 1
	}
}

@(private = "file")
Async_Request :: struct {
	participant: ^Markdown_Hover_Participant,
	anchor:      Hover_Anchor,
	stream:      ^Hover_Stream,
}

@(private = "file")
compute_async :: proc(participant: ^Editor_Hover_Participant, anchor: Hover_Anchor, line_decorations: []ec.Model_Decoration, source: Hover_Start_Source, token: base.Cancellation_Token, stream: ^Hover_Stream) {
	p := cast(^Markdown_Hover_Participant)participant
	model := eb.code_editor_get_model(p.editor)
	features := p2_features(p.editor.services)
	if model == nil || anchor.type != .Range || features == nil || !ec.language_feature_registry_has(&features.hover_provider, model) {
		hover_stream_done(stream)
		return
	}
	markdown_hover_participant_get_hovers(p, &features.hover_provider, model, anchor, token, stream)
}

// `_getMarkdownHovers`. Ends the stream's turn when all providers have answered.
@(private)
markdown_hover_participant_get_hovers :: proc(
	p: ^Markdown_Hover_Participant, registry: ^ec.Language_Feature_Registry(ec.Hover_Provider), model: ^ec.Text_Model, anchor: Hover_Anchor,
	token: base.Cancellation_Token, stream: ^Hover_Stream,
) {
	r := p2_new(Async_Request)
	r^ = {p, anchor, stream}
	get_hover_provider_results(registry, model, ec.range_get_start_position(anchor.range), token, false, r, proc(data: rawptr, result: Hover_Provider_Result) {
		self := cast(^Async_Request)data
		if self.stream.is_canceled || base.is_empty_markdown_string(result.hover.contents) {
			base.promise_release(result.promise)
			return
		}
		range := result.hover.range.? or_else self.anchor.range
		source := Markdown_Hover_Source{result.hover, result.provider, ec.range_get_start_position(self.anchor.range), result.promise}
		hover_stream_emit(self.stream, markdown_hover_create_from_source(self.participant, range, false, result.ordinal, source))
	}, proc(data: rawptr) {
		self := cast(^Async_Request)data
		hover_stream_done(self.stream)
		p2_free_later(self)
	})
}

// ---- rendering ----

@(private)
Markdown_Rendered_Hover_Parts :: struct {
	refs:        int, // the hover, and the running requests
	is_disposed: bool,
	participant: ^Markdown_Hover_Participant,
	parts:       [dynamic]^Rendered_Markdown_Hover_Part,
	ongoing:     [dynamic]Ongoing_Operation,
}

@(private = "file")
Ongoing_Operation :: struct {
	provider:        ^ec.Hover_Provider,
	verbosity_delta: int,
	token_source:    ^base.Cancellation_Token_Source,
}

@(private)
Rendered_Markdown_Hover_Part :: struct {
	hover_part:    ^Markdown_Hover, // retained
	hover_element: ^dom.Element, // retained
	views:         [dynamic]^pui.Rendered_Markdown,
	hovers:        [dynamic]ui.Managed_Hover,
	delegates:     [dynamic]^pui.Workbench_Hover_Delegate,
	store:         base.Disposable_Store,
}

@(private)
markdown_hover_participant_render_hover_parts :: proc(participant: ^Editor_Hover_Participant, ctx: ^Editor_Hover_Render_Context, hover_parts: []^Hover_Part) -> Rendered_Hover_Parts {
	p := cast(^Markdown_Hover_Participant)participant
	m := p2_new(Markdown_Rendered_Hover_Parts)
	m.refs, m.participant = 1, p
	m.parts.allocator, m.ongoing.allocator = p2_heap(), p2_heap()

	// Keeps the parts stable, since they might come in out of order
	sorted := slice.clone(hover_parts, context.temp_allocator)
	slice.stable_sort_by(sorted, proc(a, b: ^Hover_Part) -> bool {return (^Markdown_Hover)(a).ordinal < (^Markdown_Hover)(b).ordinal})
	result := rendered_hover_parts_make()
	for part in sorted {
		rendered := render_hover_part(p.editor, cast(^Markdown_Hover)part, true)
		dom.append_child(ctx.fragment, rendered.hover_element)
		append(&m.parts, rendered)
		append(&result.parts, Rendered_Hover_Part{hover_part = part, hover_element = rendered.hover_element})
	}
	p.rendered = m
	result.data = m
	result.dispose = proc(data: rawptr) {
		self := cast(^Markdown_Rendered_Hover_Parts)data
		self.is_disposed = true
		if self.participant.rendered == self do self.participant.rendered = nil
		for rendered in self.parts do rendered_part_destroy(rendered)
		clear(&self.parts)
		// The requests destroy their token sources when they return
		for operation in self.ongoing do base.cancellation_token_source_cancel(operation.token_source)
		rendered_parts_release(self)
	}
	return result
}

@(private = "file")
rendered_parts_release :: proc(m: ^Markdown_Rendered_Hover_Parts) {
	m.refs -= 1
	if m.refs > 0 do return
	delete(m.parts)
	delete(m.ongoing)
	p2_free_later(m)
}

@(private = "file")
rendered_part_destroy :: proc(r: ^Rendered_Markdown_Hover_Part) {
	base.store_destroy(&r.store)
	for &hover in r.hovers do ui.managed_hover_dispose(&hover)
	for delegate in r.delegates do ui.scoped_hover_delegate_destroy(delegate)
	for view in r.views do pui.rendered_markdown_destroy(view)
	delete(r.hovers)
	delete(r.delegates)
	delete(r.views)
	hover_part_release(r.hover_part)
	dom.node_release(r.hover_element)
	p2_free_later(r)
}

@(private = "file")
render_hover_part :: proc(editor: ^eb.Code_Editor, part: ^Markdown_Hover, with_actions: bool) -> ^Rendered_Markdown_Hover_Part {
	r := p2_new(Rendered_Markdown_Hover_Part)
	r.views.allocator, r.hovers.allocator, r.delegates.allocator = p2_heap(), p2_heap(), p2_heap()
	hover_part_retain(part)
	r.hover_part = part
	doc := p2_doc(editor)
	r.hover_element = dom.node_retain(ui.emmet(doc, ".hover-row"))
	row_contents := ui.append_emmet(r.hover_element, ".hover-row-contents")
	for content in part.contents {
		if base.is_empty_markdown_string(content) do continue
		contents := ui.append_emmet(ui.append_emmet(row_contents, ".markdown-hover"), ".hover-contents")
		view := pui.render_markdown(editor.services, doc, content)
		append(&r.views, view)
		dom.append_child(contents, view.view.element)
		code := dom.get_elements_by_class(contents, "code")
		if len(code) > 0 do dom.add_class(contents, "code-hover-contents")
		for node in code do eb.code_editor_apply_font_info(editor, node)
	}

	can_increase, can_decrease := supports_verbosity_action(part.source, .Increase), supports_verbosity_action(part.source, .Decrease)
	if !with_actions || !can_increase && !can_decrease do return r
	actions := ui.emmet(doc, ".verbosity-actions")
	dom.prepend_child(r.hover_element, actions)
	inner := ui.append_emmet(actions, ".verbosity-actions-inner")
	render_expansion_action(editor.services, r, inner, .Increase, can_increase)
	render_expansion_action(editor.services, r, inner, .Decrease, can_decrease)
	return r
}

@(private = "file")
render_expansion_action :: proc(services: ^platform.Services, r: ^Rendered_Markdown_Hover_Part, container: ^dom.Element, action: ec.Hover_Verbosity_Action, enabled: bool) {
	el := ui.render_icon(container.doc, HOVER_INCREASE_VERBOSITY_ICON if action == .Increase else HOVER_DECREASE_VERBOSITY_ICON)
	dom.append_child(container, el)
	p2_set_tab_index(el, "0")
	if hovers := platform.services_get(services, pui.Hover_Service); hovers != nil {
		delegate := pui.workbench_hover_delegate_create(services, .Mouse, {data = container, override = proc(data: rawptr, options: ^ui.Hover_Options, focus: bool) {
			targets := make([]^dom.Element, 1, context.temp_allocator)
			targets[0] = cast(^dom.Element)data
			options.target = {target_elements = targets}
			options.position.hover_position = .Left
		}})
		append(&r.delegates, delegate)
		append(&r.hovers, pui.hover_service_setup_managed_hover(hovers, delegate, el, label_for_hover_verbosity_action(services, action)))
	}
	if !enabled {
		dom.add_class(el, "disabled")
		return
	}
	dom.add_class(el, "enabled")
	run :: proc(data: rawptr, id: string) {
		focus := base.js_object_create(context.temp_allocator)
		base.js_object_set(focus, "focus", true)
		platform.command_service_run((^platform.Services)(data).commands, id, base.Js_Value(focus))
	}
	call := proc(data: rawptr, _: ^dom.Element) {run(data, INCREASE_HOVER_VERBOSITY_ACTION_ID)}
	if action == .Decrease do call = proc(data: rawptr, _: ^dom.Element) {run(data, DECREASE_HOVER_VERBOSITY_ACTION_ID)}
	base.store_add(&r.store, ui.click_action(el, services, call))
	base.store_add(&r.store, ui.key_down_action(el, services, call, {.Enter, .Space}))
}

// In the temporary allocator.
label_for_hover_verbosity_action :: proc(services: ^platform.Services, action: ec.Hover_Verbosity_Action) -> string {
	if action == .Increase {
		return platform.keybinding_service_append_keybinding(services.keybindings, "Increase Hover Verbosity", INCREASE_HOVER_VERBOSITY_ACTION_ID, allocator = context.temp_allocator)
	}
	return platform.keybinding_service_append_keybinding(services.keybindings, "Decrease Hover Verbosity", DECREASE_HOVER_VERBOSITY_ACTION_ID, allocator = context.temp_allocator)
}

// Runs of blanks become one space, line breaks stay.
@(private = "file")
get_accessible_content :: proc(p: ^Markdown_Hover_Participant, part: ^Hover_Part, allocator: runtime.Allocator) -> string {
	if p.rendered != nil do for r in p.rendered.parts do if &r.hover_part.part == part {
		b := strings.builder_make(allocator)
		in_blanks := false
		for c in p2_inner_text(r.hover_element) {
			is_blank := c != '\n' && c != '\r' && base.text_is_white_space(u32(c))
			if is_blank && !in_blanks do strings.write_byte(&b, ' ')
			if !is_blank do strings.write_rune(&b, c)
			in_blanks = is_blank
		}
		return strings.to_string(b)
	}
	return strings.clone("", allocator)
}

// ---- verbosity ----

@(private)
markdown_hover_participant_supports_verbosity :: proc(p: ^Markdown_Hover_Participant, index: int, action: ec.Hover_Verbosity_Action) -> bool {
	if p.rendered == nil || index < 0 || index >= len(p.rendered.parts) do return false
	return supports_verbosity_action(p.rendered.parts[index].hover_part.source, action)
}

@(private = "file")
Verbosity_Request :: struct {
	rendered:       ^Markdown_Rendered_Hover_Parts, // retained
	index:          int,
	hover_part:     ^Markdown_Hover, // retained: the previous hover
	previous_hover: ec.Hover,
	token_source:   ^base.Cancellation_Token_Source,
	promise:        ^base.Promise(Maybe(ec.Hover)),
	data:           rawptr,
	done:           proc(data: rawptr, part: ^Hover_Part, element: ^dom.Element),
}

// Asks the provider of the hover `index` again. `done` is called exactly once, now or later: with the new part and its element (both
// borrowed), or with nil if nothing changed.
@(private)
markdown_hover_participant_update_verbosity :: proc(
	p: ^Markdown_Hover_Participant, action: ec.Hover_Verbosity_Action, index: int, data: rawptr, done: proc(data: rawptr, part: ^Hover_Part, element: ^dom.Element),
) {
	model := eb.code_editor_get_model(p.editor)
	if model == nil || !markdown_hover_participant_supports_verbosity(p, index, action) {
		done(data, nil, nil)
		return
	}
	m := p.rendered
	part := m.parts[index].hover_part
	source := part.source.?

	delta := 1 if action == .Increase else -1
	#reverse for operation, i in m.ongoing do if operation.provider == source.provider {
		// The request that runs is replaced; its callback destroys the token source
		delta += operation.verbosity_delta
		ordered_remove(&m.ongoing, i)
		base.cancellation_token_source_cancel(operation.token_source)
	}
	r := p2_new(Verbosity_Request)
	m.refs += 1
	hover_part_retain(part)
	r^ = {rendered = m, index = index, hover_part = part, previous_hover = source.hover, token_source = base.cancellation_token_source_create(), data = data, done = done}
	append(&m.ongoing, Ongoing_Operation{source.provider, delta, r.token_source})
	r.promise = source.provider.provide_hover(
		source.provider.data, model, source.position, base.cancellation_token_source_token(r.token_source),
		{verbosity_request = ec.Hover_Verbosity_Request{delta, &r.previous_hover}},
	)
	if r.promise == nil {
		verbosity_request_finish(r, nil, nil)
		return
	}
	base.promise_then(r.promise, r, proc(data: rawptr, value: Maybe(ec.Hover), err: base.Error) {
		verbosity_request_finish(cast(^Verbosity_Request)data, value, err)
	}, proc(data: rawptr) {
		verbosity_request_finish(cast(^Verbosity_Request)data, nil, nil)
	})
}

@(private = "file")
verbosity_request_finish :: proc(r: ^Verbosity_Request, value: Maybe(ec.Hover), err: base.Error) {
	m := r.rendered
	if err != nil do base.on_unexpected_external_error(err)
	for operation, i in m.ongoing do if operation.token_source == r.token_source {
		ordered_remove(&m.ongoing, i)
		break
	}
	new_part: ^Hover_Part
	element: ^dom.Element
	if hover, ok := value.?; ok && !m.is_disposed && r.index < len(m.parts) {
		old, old_source := r.hover_part, r.hover_part.source.?
		source := Markdown_Hover_Source{hover, old_source.provider, old_source.position, base.promise_retain(r.promise)}
		part := markdown_hover_create_from_source(old.owner, old.range, old.is_before_content, old.ordinal, source)

		// The element of the hover stays, its children are replaced
		current := m.parts[r.index]
		rendered := render_hover_part(m.participant.editor, part, true)
		hover_part_release(part)
		children := make([dynamic]^dom.Node, context.temp_allocator)
		for el := dom.first_element(rendered.hover_element); el != nil; el = dom.next_element(el) do append(&children, el)
		dom.replace_children(current.hover_element, ..children[:])
		dom.node_release(rendered.hover_element)
		rendered.hover_element = dom.node_retain(current.hover_element)
		rendered_part_destroy(current)
		m.parts[r.index] = rendered
		new_part, element = part, rendered.hover_element
	}
	r.done(r.data, new_part, element)
	hover_part_release(r.hover_part)
	if r.promise != nil do base.promise_release(r.promise)
	base.cancellation_token_source_destroy(r.token_source)
	rendered_parts_release(m)
	p2_free_later(r)
}

// Renders Markdown hovers of another participant, without actions for the verbosity.
render_markdown_hovers :: proc(ctx: ^Editor_Hover_Render_Context, hovers: []^Hover_Part, editor: ^eb.Code_Editor) -> Rendered_Hover_Parts {
	sorted := slice.clone(hovers, context.temp_allocator)
	slice.stable_sort_by(sorted, proc(a, b: ^Hover_Part) -> bool {return (^Markdown_Hover)(a).ordinal < (^Markdown_Hover)(b).ordinal})
	result := rendered_hover_parts_make()
	for part in sorted {
		rendered := render_hover_part(editor, cast(^Markdown_Hover)part, false)
		dom.append_child(ctx.fragment, rendered.hover_element)
		append(&result.parts, Rendered_Hover_Part{part, rendered.hover_element, rendered, proc(data: rawptr) {rendered_part_destroy(cast(^Rendered_Markdown_Hover_Part)data)}})
	}
	return result
}

@(private)
register_markdown_hover_participant :: proc() {
	HOVER_INCREASE_VERBOSITY_ICON = platform.register_icon("hover-increase-verbosity", base.CODICON_ADD_SMALL, "Icon for increasing hover verbosity.")
	HOVER_DECREASE_VERBOSITY_ICON = platform.register_icon("hover-decrease-verbosity", base.CODICON_REMOVE_SMALL, "Icon for decreasing hover verbosity.")
	register_hover_participant(proc(editor: ^eb.Code_Editor) -> ^Editor_Hover_Participant {
		p := p2_new(Markdown_Hover_Participant)
		markdown_hover_participant_init(p, editor)
		return p
	})
}
