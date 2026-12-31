// Ported from vscode/src/vs/editor/contrib/hover/browser/{hoverTypes,contentHoverTypes}.ts (MIT)
//
// The parts of a content hover and the participants that make them. A participant embeds `using participant: Editor_Hover_Participant`
// as the FIRST field of a struct on the heap and is registered with register_hover_participant; a part embeds `using part: Hover_Part`
// as the FIRST field. Procedures get the embedded struct, which is also the pointer to yours.
//
// Upstream's async iterable is a Hover_Stream here: compute_async emits parts now or later and says once that it is done.
package editor_contrib

import "core:slice"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"

// ---- parts ----

// Reference counted, because results, filtered results and rendered hovers share them.
Hover_Part :: struct {
	owner:                     ^Editor_Hover_Participant, // the creator
	refs:                      int, // the creator holds the first; see hover_part_init
	range:                     ec.Range, // where the part applies
	force_show_at_range:       bool, // render the hover at this range, even with several parts
	is_before_content:         bool, // appears before the content
	is_valid_for_hover_anchor: proc(part: ^Hover_Part, anchor: Hover_Anchor) -> bool, // nil: hover_part_contains_anchor
	destroy:                   proc(part: ^Hover_Part), // frees the whole struct; nil: free on the heap
}

hover_part_init :: proc(part: ^Hover_Part, owner: ^Editor_Hover_Participant, range: ec.Range) {
	part.owner, part.range, part.refs = owner, range, 1
}

hover_part_retain :: proc(part: ^Hover_Part) -> ^Hover_Part {
	part.refs += 1
	return part
}

hover_part_release :: proc(part: ^Hover_Part) {
	if part == nil do return
	part.refs -= 1
	if part.refs > 0 do return
	if part.destroy != nil do part.destroy(part)
	else do free(part, p2_heap())
}

// The usual answer to is_valid_for_hover_anchor.
hover_part_contains_anchor :: proc(part: ^Hover_Part, anchor: Hover_Anchor) -> bool {
	return anchor.type == .Range && part.range.start_column <= anchor.range.start_column && part.range.end_column >= anchor.range.end_column
}

hover_part_is_valid_for_hover_anchor :: proc(part: ^Hover_Part, anchor: Hover_Anchor) -> bool {
	if part.is_valid_for_hover_anchor != nil do return part.is_valid_for_hover_anchor(part, anchor)
	return hover_part_contains_anchor(part, anchor)
}

// ---- anchors ----

Hover_Anchor_Type :: enum u8 {
	Range,
	Foreign_Element,
}

Hover_Anchor :: struct {
	type:                  Hover_Anchor_Type,
	priority:              int,
	owner:                 ^Editor_Hover_Participant, // only for Foreign_Element
	range:                 ec.Range,
	initial_mouse_pos_x:   Maybe(f64),
	initial_mouse_pos_y:   Maybe(f64),
	supports_marker_hover: bool, // only for Foreign_Element
	element:               rawptr, // what the owner wants to know about a Foreign_Element; nobody else looks at it
	element_index:         int,
}

hover_anchor_equals :: proc(a, b: Hover_Anchor) -> bool {
	if a.type != b.type do return false
	return ec.range_equals_range(a.range, b.range) if a.type == .Range else a.owner == b.owner
}

hover_anchor_can_adopt_visible_hover :: proc(a, last_anchor: Hover_Anchor, show_at_position: ec.Position) -> bool {
	if a.type != last_anchor.type do return false
	return show_at_position.line_number == a.range.start_line_number if a.type == .Range else a.owner == last_anchor.owner
}

// ---- rendering ----

// Valid as long as the rendered parts.
Editor_Hover_Context :: struct {
	data:                   rawptr,
	on_contents_changed:    proc(data: rawptr), // the rendered contents changed: the hover lays itself out again
	set_minimum_dimensions: proc(data: rawptr, dimensions: ui.Dimension),
	hide:                   proc(data: rawptr),
	focus:                  proc(data: rawptr),
}

Editor_Hover_Render_Context :: struct {
	using hover: Editor_Hover_Context,
	fragment:    ^dom.Node, // append the elements here
	status_bar:  ^Editor_Hover_Status_Bar, // lives as long as the rendered parts
}

Rendered_Hover_Part :: struct {
	hover_part:    ^Hover_Part, // borrowed
	hover_element: ^dom.Element, // in the hover
	data:          rawptr,
	dispose:       proc(data: rawptr), // may be nil
}

// `parts` is allocated on the heap (runtime.heap_allocator()). `dispose` runs after the parts were disposed; may be nil.
Rendered_Hover_Parts :: struct {
	parts:   [dynamic]Rendered_Hover_Part,
	data:    rawptr,
	dispose: proc(data: rawptr),
}

rendered_hover_parts_make :: proc() -> (r: Rendered_Hover_Parts) {
	r.parts.allocator = p2_heap()
	return
}

rendered_hover_parts_dispose :: proc(r: ^Rendered_Hover_Parts) {
	v := r^
	r^ = {}
	for part in v.parts do if part.dispose != nil do part.dispose(part.data)
	delete(v.parts)
	if v.dispose != nil do v.dispose(v.data)
}

// ---- participants ----

Hover_Participant_Kind :: enum u8 {
	Other,
	Markdown, // Markdown_Hover_Participant itself, not the participants built on it
	Color_Picker,
}

Editor_Hover_Participant :: struct {
	kind:                    Hover_Participant_Kind,
	hover_ordinal:           int,
	hide_copy_button:        bool,
	compute_sync:            proc(p: ^Editor_Hover_Participant, anchor: Hover_Anchor, line_decorations: []ec.Model_Decoration, source: Hover_Start_Source, result: ^[dynamic]^Hover_Part), // appends parts with one reference each
	render_hover_parts:      proc(p: ^Editor_Hover_Participant, ctx: ^Editor_Hover_Render_Context, hover_parts: []^Hover_Part) -> Rendered_Hover_Parts, // `ctx` is borrowed for the call; copy it
	get_accessible_content:  proc(p: ^Editor_Hover_Participant, hover_part: ^Hover_Part, allocator := context.allocator) -> string,
	dispose:                 proc(p: ^Editor_Hover_Participant), // frees the whole struct

	// The rest may be nil.
	suggest_hover_anchor:    proc(p: ^Editor_Hover_Participant, mouse_event: ^eb.Editor_Mouse_Event) -> Maybe(Hover_Anchor),
	compute_async:           proc(p: ^Editor_Hover_Participant, anchor: Hover_Anchor, line_decorations: []ec.Model_Decoration, source: Hover_Start_Source, token: base.Cancellation_Token, stream: ^Hover_Stream), // must call hover_stream_done exactly once, also when canceled
	create_loading_message:  proc(p: ^Editor_Hover_Participant, anchor: Hover_Anchor) -> ^Hover_Part,
	get_copy_content:        proc(p: ^Editor_Hover_Participant, hover_part: ^Hover_Part, allocator := context.allocator) -> string,
	handle_resize:           proc(p: ^Editor_Hover_Participant),
	handle_hide:             proc(p: ^Editor_Hover_Participant),
	handle_contents_changed: proc(p: ^Editor_Hover_Participant),
}

Hover_Participant_Constructor :: proc(editor: ^eb.Code_Editor) -> ^Editor_Hover_Participant

@(private = "file")
participant_constructors: [dynamic]Hover_Participant_Constructor

// `HoverParticipantRegistry.register`: every content hover widget creates its own participants.
register_hover_participant :: proc(create: Hover_Participant_Constructor) {
	if participant_constructors.allocator.procedure == nil do participant_constructors.allocator = p2_heap()
	append(&participant_constructors, create)
}

get_hover_participants :: proc() -> []Hover_Participant_Constructor {return participant_constructors[:]}

// ---- streams ----

// Collects what the participants compute asynchronously. It outlives a cancellation, until every participant is done.
Hover_Stream :: struct {
	pending:      int, // participants that are not done, plus the starter
	is_canceled:  bool, // nobody listens any more
	token_source: ^base.Cancellation_Token_Source,
	data:         rawptr,
	on_item:      proc(data: rawptr, part: ^Hover_Part), // takes over the reference
	on_done:      proc(data: rawptr),
}

hover_stream_create :: proc(data: rawptr, on_item: proc(data: rawptr, part: ^Hover_Part), on_done: proc(data: rawptr)) -> ^Hover_Stream {
	s := p2_new(Hover_Stream)
	s^ = {pending = 1, token_source = base.cancellation_token_source_create(), data = data, on_item = on_item, on_done = on_done}
	return s
}

// Takes over the reference of `part`. Parts that come after the cancellation are dropped.
hover_stream_emit :: proc(s: ^Hover_Stream, part: ^Hover_Part) {
	if part == nil do return
	if s.is_canceled do hover_part_release(part)
	else do s.on_item(s.data, part)
}

hover_stream_done :: proc(s: ^Hover_Stream) {
	s.pending -= 1
	if s.pending > 0 do return
	if !s.is_canceled do s.on_done(s.data)
	base.cancellation_token_source_destroy(s.token_source)
	p2_free_later(s)
}

// Afterwards the pointer belongs to the participants that still run.
hover_stream_cancel :: proc(s: ^Hover_Stream) {
	s.is_canceled = true
	base.cancellation_token_source_cancel(s.token_source)
}

// ---- results ----

Content_Hover_Computer_Options :: struct {
	should_focus:                   bool,
	anchor:                         Hover_Anchor,
	source:                         Hover_Start_Source,
	insist_on_keeping_hover_visible: bool,
}

// Reference counted.
Content_Hover_Result :: struct {
	refs:        int,
	hover_parts: []^Hover_Part, // retained
	is_complete: bool,
	options:     Content_Hover_Computer_Options,
	original:    ^Content_Hover_Result, // retained; the result this one was filtered from
}

// Retains the parts.
content_hover_result_create :: proc(hover_parts: []^Hover_Part, is_complete: bool, options: Content_Hover_Computer_Options) -> ^Content_Hover_Result {
	r := p2_new(Content_Hover_Result)
	r^ = {refs = 1, hover_parts = slice.clone(hover_parts, p2_heap()), is_complete = is_complete, options = options}
	for part in r.hover_parts do hover_part_retain(part)
	return r
}

content_hover_result_retain :: proc(r: ^Content_Hover_Result) -> ^Content_Hover_Result {
	if r != nil do r.refs += 1
	return r
}

content_hover_result_release :: proc(r: ^Content_Hover_Result) {
	if r == nil do return
	r.refs -= 1
	if r.refs > 0 do return
	for part in r.hover_parts do hover_part_release(part)
	delete(r.hover_parts, p2_heap())
	content_hover_result_release(r.original)
	free(r, p2_heap())
}

// The parts that also apply to the new anchor. The caller owns the reference of the result.
content_hover_result_filter :: proc(r: ^Content_Hover_Result, anchor: Hover_Anchor) -> ^Content_Hover_Result {
	if r.original != nil do return content_hover_result_filter(r.original, anchor)
	filtered := make([dynamic]^Hover_Part, 0, len(r.hover_parts), context.temp_allocator)
	for part in r.hover_parts do if hover_part_is_valid_for_hover_anchor(part, anchor) do append(&filtered, part)
	if len(filtered) == len(r.hover_parts) do return content_hover_result_retain(r)
	result := content_hover_result_create(filtered[:], r.is_complete, r.options)
	result.original = content_hover_result_retain(r)
	return result
}
