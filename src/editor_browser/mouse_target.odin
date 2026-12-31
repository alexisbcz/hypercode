// Ported from vscode/src/vs/editor/browser/controller/mouseTarget.ts (MIT)
//
// The hit testing of upstream's DOM renderer; the test with the caret position has one implementation, dom.caret_position_from_point.
package editor_browser

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import "hc:dom"
import ec "hc:editor_common"

// ---------------------------------------------------------------------------------------------------------------------
// Debugging text

mouse_target_to_string :: proc(target: Mouse_Target, allocator := context.allocator) -> string {
	position, range := "null", "null"
	if p, ok := target.position.?; ok do position = fmt.tprintf("(%d,%d)", p.line_number, p.column)
	if r, ok := target.range.?; ok do range = ec.range_to_string(r, context.temp_allocator)
	return fmt.aprintf(
		"%s: %s - %s - %v",
		strings.to_upper(fmt.tprint(target.type), context.temp_allocator), position, range, target.detail,
		allocator = allocator,
	)
}

// For a mouse that is captured and left the editor.
mouse_target_create_outside_editor :: proc(mouse_column: int, position: ec.Position, outside_position: Mouse_Target_Outside_Position, outside_distance: f64) -> Mouse_Target {
	return {
		type = .Outside_Editor,
		position = position,
		mouse_column = mouse_column,
		range = ec.range_from_positions(position),
		detail = Mouse_Target_Outside_Data{outside_position, outside_distance},
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Where an element is, from the fingerprints of the elements around it

@(private = "file")
is_text_area :: proc(path: []Part_Fingerprint) -> bool {
	return len(path) == 2 && path[0] == .Overflow_Guard && path[1] == .Text_Area
}

@(private = "file")
is_child_of_view_lines :: proc(path: []Part_Fingerprint) -> bool {
	return len(path) >= 4 && path[0] == .Overflow_Guard && path[3] == .View_Lines
}

@(private = "file")
is_child_of :: proc(path: []Part_Fingerprint, part: Part_Fingerprint) -> bool {
	return len(path) >= 2 && path[0] == .Overflow_Guard && path[1] == part
}

@(private = "file")
is_child_of_content_widgets :: proc(path: []Part_Fingerprint) -> bool {
	return len(path) >= 4 && path[0] == .Overflow_Guard && path[3] == .Content_Widgets ||
		len(path) >= 1 && path[0] == .Overflowing_Content_Widgets
}

@(private = "file")
is_child_of_overlay_widgets :: proc(path: []Part_Fingerprint) -> bool {
	return is_child_of(path, .Overlay_Widgets) || len(path) >= 1 && path[0] == .Overflowing_Overlay_Widgets
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
Hit_Test_Context :: struct {
	view_model:                        ^ec.View_Model,
	view_layout:                       ^ec.View_Layout,
	layout_info:                       ^ec.Editor_Layout_Info,
	line_height:                       f64,
	sticky_tab_stops:                  bool,
	typical_halfwidth_character_width: f64,
	last_render_data:                  Pointer_Handler_Last_Render_Data,
	helper:                            Pointer_Handler_Helper,
}

// The zone is the target, or nothing if there is no view zone at the offset.
mouse_target_get_zone_at_coord :: proc(ctx: ^ec.View_Context, mouse_vertical_offset: f64) -> Maybe(Mouse_Target_View_Zone_Data) {
	whitespace, found := ec.view_layout_get_whitespace_at_vertical_offset(ctx.view_layout, mouse_vertical_offset)
	if !found do return nil

	zone := Mouse_Target_View_Zone_Data {
		view_zone_id      = whitespace.id,
		after_line_number = whitespace.after_line_number,
	}
	// There are more lines after this view zone
	if whitespace.after_line_number != ec.view_model_get_line_count(ctx.view_model) {
		zone.position_after = ec.Position{whitespace.after_line_number + 1, 1}
	}
	// There are more lines above this view zone
	if whitespace.after_line_number > 0 {
		zone.position_before = ec.Position{whitespace.after_line_number, ec.view_model_get_line_max_column(ctx.view_model, whitespace.after_line_number)}
	}
	before, has_before := zone.position_before.?
	after, has_after := zone.position_after.?
	if !has_after do zone.position = before
	else if !has_before do zone.position = after
	else if mouse_vertical_offset < whitespace.vertical_offset + whitespace.height / 2 do zone.position = before
	else do zone.position = after
	return zone
}

@(private = "file")
get_full_line_range_at_coord :: proc(ctx: ^Hit_Test_Context, mouse_vertical_offset: f64) -> (range: ec.Range, is_after_lines: bool) {
	if ec.view_layout_is_after_lines(ctx.view_layout, mouse_vertical_offset) {
		// Below the last line
		line_number := ec.view_model_get_line_count(ctx.view_model)
		max_column := ec.view_model_get_line_max_column(ctx.view_model, line_number)
		return {line_number, max_column, line_number, max_column}, true
	}
	line_number := ec.view_layout_get_line_number_at_vertical_offset(ctx.view_layout, mouse_vertical_offset)
	return {line_number, 1, line_number, ec.view_model_get_line_max_column(ctx.view_model, line_number)}, false
}

@(private = "file")
find_attribute :: proc(ctx: ^Hit_Test_Context, element: ^dom.Element, attribute: string) -> string {
	for n := element; n != nil && n != n.doc.body; n = dom.parent_element(n) {
		if value, ok := dom.get_attribute(n, attribute); ok do return value
		if n == ctx.helper.view_dom_node do break
	}
	return ""
}

@(private = "file")
is_rtl :: proc(ctx: ^Hit_Test_Context, line_number: int) -> bool {
	return ec.view_model_get_text_direction(ctx.view_model, line_number) == .RTL
}

@(private = "file")
Hit_Test_Result :: struct {
	is_content:    bool, // `position` and `injected_text` count
	hit_target:    ^dom.Element, // the span of the token if is_content; may be nil
	position:      ec.Position,
	injected_text: Maybe(ec.Injected_Text),
}

@(private = "file")
Hit_Test_Request :: struct {
	ctx:                             ^Hit_Test_Context,
	editor_pos:                      Editor_Page_Position,
	pos:                             Page_Coordinates,
	relative_pos:                    Coordinates_Relative_To_Editor,
	mouse_vertical_offset:           f64,
	mouse_content_horizontal_offset: f64,
	is_in_margin_area:               bool,
	mouse_column:                    int,
	target:                          ^dom.Element,
	target_path:                     []Part_Fingerprint,
	use_hit_test_target:             bool,
	hit_test_result:                 Maybe(Hit_Test_Result), // see get_hit_test_result
}

// Without an event target the target is the element of the hit test.
@(private = "file")
request_create :: proc(
	ctx: ^Hit_Test_Context,
	editor_pos: Editor_Page_Position,
	pos: Page_Coordinates,
	relative_pos: Coordinates_Relative_To_Editor,
	event_target: ^dom.Element,
) -> Hit_Test_Request {
	content_left := f64(ctx.layout_info.content_left)
	r := Hit_Test_Request {
		ctx                             = ctx,
		editor_pos                      = editor_pos,
		pos                             = pos,
		relative_pos                    = relative_pos,
		mouse_vertical_offset           = max(0, ec.view_layout_get_current_scroll_top(ctx.view_layout) + relative_pos.y),
		mouse_content_horizontal_offset = ec.view_layout_get_current_scroll_left(ctx.view_layout) + relative_pos.x - content_left,
		is_in_margin_area               = relative_pos.x < content_left && relative_pos.x >= f64(ctx.layout_info.glyph_margin_left),
	}
	r.mouse_column = max(0, get_mouse_column(r.mouse_content_horizontal_offset, ctx.typical_halfwidth_character_width))
	if event_target != nil do set_target(&r, event_target)
	else do switch_to_hit_test_target(&r)
	return r
}

@(private = "file")
set_target :: proc(r: ^Hit_Test_Request, target: ^dom.Element) {
	r.target = target
	r.target_path = nil
	if target != nil do r.target_path = part_fingerprints_collect(target, r.ctx.helper.view_dom_node, context.temp_allocator)
}

@(private = "file")
get_hit_test_result :: proc(r: ^Hit_Test_Request) -> Hit_Test_Result {
	if result, ok := r.hit_test_result.?; ok do return result
	result := do_hit_test(r)
	r.hit_test_result = result
	return result
}

@(private = "file")
switch_to_hit_test_target :: proc(r: ^Hit_Test_Request) {
	r.use_hit_test_target = true
	set_target(r, get_hit_test_result(r).hit_target)
}

@(private = "file")
request_get_mouse_column :: proc(r: ^Hit_Test_Request, position: Maybe(ec.Position)) -> int {
	vm := r.ctx.view_model
	if p, ok := position.?; ok && p.column < ec.view_model_get_line_max_column(vm, p.line_number) {
		// Most likely, the line contains foreign decorations...
		content := ec.view_model_get_line_content(vm, p.line_number, context.temp_allocator)
		return ec.cursor_columns_visible_column_from_column(content, p.column, ec.text_model_get_options(vm.model).tab_size) + 1
	}
	return r.mouse_column
}

// `fulfillX`: a target of the element of the request.
@(private = "file")
fulfill :: proc(
	r: ^Hit_Test_Request,
	type: Mouse_Target_Type,
	position: Maybe(ec.Position) = nil,
	detail: Mouse_Target_Detail = nil,
	range: Maybe(ec.Range) = nil,
) -> Mouse_Target {
	t := Mouse_Target {
		type         = type,
		element      = r.target,
		position     = position,
		mouse_column = request_get_mouse_column(r, position),
		range        = range,
		detail       = detail,
	}
	if p, ok := position.?; ok && range == nil do t.range = ec.range_from_positions(p)
	return t
}

@(private = "file")
fulfill_content_text :: proc(r: ^Hit_Test_Request, position: ec.Position, range: Maybe(ec.Range) = nil, might_be_foreign_element := false, injected_text: Maybe(ec.Injected_Text) = nil) -> Mouse_Target {
	return fulfill(r, .Content_Text, position, Mouse_Target_Content_Text_Data{might_be_foreign_element, injected_text}, range)
}

@(private = "file")
fulfill_content_empty :: proc(r: ^Hit_Test_Request, position: ec.Position, line_width: f64) -> Mouse_Target {
	return fulfill(r, .Content_Empty, position, Mouse_Target_Content_Empty_Data{false, r.mouse_content_horizontal_offset - line_width})
}

@(private = "file")
fulfill_after_lines :: proc(r: ^Hit_Test_Request, position: ec.Position) -> Mouse_Target {
	return fulfill(r, .Content_Empty, position, Mouse_Target_Content_Empty_Data{is_after_lines = true})
}

// ---------------------------------------------------------------------------------------------------------------------

// Tells what is under the mouse. A plain value.
Mouse_Target_Factory :: struct {
	ctx:    ^ec.View_Context,
	helper: Pointer_Handler_Helper,
}

mouse_target_factory_mouse_target_is_widget :: proc(f: ^Mouse_Target_Factory, e: ^Editor_Dom_Mouse_Event) -> bool {
	if e.target == nil do return false
	path := part_fingerprints_collect(e.target, f.helper.view_dom_node, context.temp_allocator)
	return is_child_of_content_widgets(path) || is_child_of_overlay_widgets(path)
}

// `target` may be nil: then it is what is at the position.
mouse_target_factory_create_mouse_target :: proc(
	f: ^Mouse_Target_Factory,
	last_render_data: Pointer_Handler_Last_Render_Data,
	editor_pos: Editor_Page_Position,
	pos: Page_Coordinates,
	relative_pos: Coordinates_Relative_To_Editor,
	target: ^dom.Element,
) -> Mouse_Target {
	options := f.ctx.configuration.options
	ctx := Hit_Test_Context {
		view_model                        = f.ctx.view_model,
		view_layout                       = f.ctx.view_layout,
		layout_info                       = &options.layout_info,
		line_height                       = f64(options.line_height),
		sticky_tab_stops                  = options.sticky_tab_stops,
		typical_halfwidth_character_width = options.font_info.typical_halfwidth_character_width,
		last_render_data                  = last_render_data,
		helper                            = f.helper,
	}
	request := request_create(&ctx, editor_pos, pos, relative_pos, target)
	result := create_mouse_target(f, &ctx, &request)

	if text, is_text := result.detail.(Mouse_Target_Content_Text_Data); is_text && ctx.sticky_tab_stops {
		if p, ok := result.position.?; ok {
			// Snap to the nearest soft tab boundary
			position := snap_to_soft_tab_boundary(p, ctx.view_model)
			range := ec.range_from_positions(position)
			if r, has_range := result.range.?; has_range do range = ec.range_plus_range(range, r)
			return fulfill(&request, .Content_Text, position, text, range)
		}
	}
	return result
}

mouse_target_factory_get_mouse_column :: proc(f: ^Mouse_Target_Factory, relative_pos: Coordinates_Relative_To_Editor) -> int {
	options := f.ctx.configuration.options
	offset := ec.view_layout_get_current_scroll_left(f.ctx.view_layout) + relative_pos.x - f64(options.layout_info.content_left)
	return get_mouse_column(offset, options.font_info.typical_halfwidth_character_width)
}

@(private = "file")
get_mouse_column :: proc(mouse_content_horizontal_offset, typical_halfwidth_character_width: f64) -> int {
	if mouse_content_horizontal_offset < 0 || typical_halfwidth_character_width <= 0 do return 1
	return int(math.floor(mouse_content_horizontal_offset / typical_halfwidth_character_width + 0.5)) + 1
}

@(private = "file")
create_mouse_target :: proc(f: ^Mouse_Target_Factory, ctx: ^Hit_Test_Context, r: ^Hit_Test_Request) -> Mouse_Target {
	if r.target == nil do return fulfill(r, .Unknown)
	path := r.target_path
	in_content_widget, in_overlay_widget := is_child_of_content_widgets(path), is_child_of_overlay_widgets(path)

	// Nodes are only inside the overflow guard or in the overflowing widgets
	if !(len(path) >= 1 && path[0] == .Overflow_Guard) && !in_content_widget && !in_overlay_widget do return fulfill(r, .Unknown)

	if in_content_widget || in_overlay_widget {
		id := find_attribute(ctx, r.target, "widgetId")
		if id == "" do return fulfill(r, .Unknown)
		return fulfill(r, .Content_Widget if in_content_widget else .Overlay_Widget, detail = Mouse_Target_Widget_Id(id))
	}
	if is_child_of(path, .Minimap) do return fulfill_scrollbar(ctx, r)
	if is_child_of(path, .Scrollable_Element) && (dom.has_class(r.target, "slider") || dom.has_class(r.target, "scrollbar")) {
		return fulfill_scrollbar(ctx, r)
	}
	if zone, ok := mouse_target_get_zone_at_coord(f.ctx, r.mouse_vertical_offset).?; ok {
		return fulfill(r, .Gutter_View_Zone if r.is_in_margin_area else .Content_View_Zone, zone.position, zone)
	}
	if r.is_in_margin_area do return hit_test_margin(ctx, r)
	if target, ok := hit_test_view_cursor(ctx, r).?; ok do return target
	if is_text_area(path) {
		if p, ok := ctx.last_render_data.last_textarea_position.?; ok do return fulfill_content_text(r, p)
		return fulfill(r, .Textarea)
	}
	if is_child_of_view_lines(path) do return hit_test_view_lines(f, ctx, r)
	if is_child_of(path, .Scrollable_Element) do return fulfill_scrollbar(ctx, r) // such as the overview ruler
	return fulfill(r, .Unknown)
}

@(private = "file")
fulfill_scrollbar :: proc(ctx: ^Hit_Test_Context, r: ^Hit_Test_Request) -> Mouse_Target {
	line_number := ec.view_layout_get_line_number_at_vertical_offset(ctx.view_layout, r.mouse_vertical_offset)
	return fulfill(r, .Scrollbar, ec.Position{line_number, ec.view_model_get_line_max_column(ctx.view_model, line_number)})
}

@(private = "file")
hit_test_view_cursor :: proc(ctx: ^Hit_Test_Context, r: ^Hit_Test_Request) -> Maybe(Mouse_Target) {
	cursors := ctx.last_render_data.last_view_cursors_render_data
	// Check if we've hit a painted cursor
	for d in cursors do if r.target == d.dom_node do return fulfill_content_text(r, d.position)
	for d in cursors {
		x := r.mouse_content_horizontal_offset
		if x < d.content_left || x > d.content_left + d.width do continue
		top := ec.view_layout_get_vertical_offset_for_line_number(ctx.view_layout, d.position.line_number)
		if top <= r.mouse_vertical_offset && r.mouse_vertical_offset <= top + d.height do return fulfill_content_text(r, d.position)
	}
	return nil
}

@(private = "file")
hit_test_margin :: proc(ctx: ^Hit_Test_Context, r: ^Hit_Test_Request) -> Mouse_Target {
	range, is_after_lines := get_full_line_range_at_coord(ctx, r.mouse_vertical_offset)
	pos := ec.range_get_start_position(range)
	offset := abs(r.relative_pos.x)
	detail := Mouse_Target_Margin_Data {
		is_after_lines     = is_after_lines,
		glyph_margin_left  = f64(ctx.layout_info.glyph_margin_left),
		glyph_margin_width = f64(ctx.layout_info.glyph_margin_width),
		line_numbers_width = f64(ctx.layout_info.line_numbers_width),
		offset_x           = offset,
	}

	offset -= detail.glyph_margin_left
	if offset <= detail.glyph_margin_width {
		// On the glyph margin
		c := ctx.view_model.coordinates_converter
		model_position := c.convert_view_position_to_model_position(c.data, pos)
		lanes, count := ec.glyph_margin_lanes_model_get_lanes_at_line(&ctx.view_model.glyph_lanes, model_position.line_number)
		if index := int(math.floor(offset / ctx.line_height)); index >= 0 && index < count do detail.glyph_margin_lane = lanes[index]
		return fulfill(r, .Gutter_Glyph_Margin, pos, detail, range)
	}
	offset -= detail.glyph_margin_width
	if offset <= detail.line_numbers_width do return fulfill(r, .Gutter_Line_Numbers, pos, detail, range)

	// On the line decorations
	if !is_after_lines && !dom.has_class(r.target, "cldr") {
		// No line decoration (see Lines_Decorations_Overlay) is under the mouse, so behave like a click on the content left of the text
		column :=
			ec.view_model_get_line_max_column(ctx.view_model, pos.line_number) if is_rtl(ctx, pos.line_number) else ec.view_model_get_line_min_column(ctx.view_model, pos.line_number)
		return fulfill(r, .Content_Empty, ec.Position{pos.line_number, column}, Mouse_Target_Content_Empty_Data{})
	}
	return fulfill(r, .Gutter_Line_Decorations, pos, detail, range)
}

@(private = "file")
hit_test_view_lines :: proc(f: ^Mouse_Target_Factory, ctx: ^Hit_Test_Context, r: ^Hit_Test_Request) -> Mouse_Target {
	vm := ctx.view_model
	if ec.view_layout_is_in_top_padding(ctx.view_layout, r.mouse_vertical_offset) do return fulfill_after_lines(r, {1, 1})

	// Below any lines and any view zones
	if ec.view_layout_is_after_lines(ctx.view_layout, r.mouse_vertical_offset) || ec.view_layout_is_in_bottom_padding(ctx.view_layout, r.mouse_vertical_offset) {
		line_count := ec.view_model_get_line_count(vm)
		return fulfill_after_lines(r, {line_count, ec.view_model_get_line_max_column(vm, line_count)})
	}

	line_number := ec.view_layout_get_line_number_at_vertical_offset(ctx.view_layout, r.mouse_vertical_offset)
	is_empty_line := ec.view_model_get_line_length(vm, line_number) == 0
	// More than 4: inside the container of the lines, so on a line. Exactly 4 is the container itself, at a sub-pixel edge of the
	// lines. An empty line has no text to hit test.
	if is_empty_line || len(r.target_path) > 4 {
		line_width := pointer_handler_helper_get_line_width(ctx.helper, line_number)
		if is_empty_line do return fulfill_content_empty(r, {line_number, 1}, line_width)

		is_beside_text := r.mouse_content_horizontal_offset >= line_width
		if is_rtl(ctx, line_number) {
			is_beside_text =
				r.mouse_content_horizontal_offset + line_width <= f64(ctx.layout_info.content_width - ctx.layout_info.vertical_scrollbar_width)
		}
		if is_beside_text do return fulfill_content_empty(r, {line_number, ec.view_model_get_line_max_column(vm, line_number)}, line_width)
	}

	// Do the hit test (if not already done)
	result := get_hit_test_result(r)
	if result.is_content do return create_mouse_target_from_hit_test_position(ctx, r, result)

	// We didn't hit content...
	if !r.use_hit_test_target && result.hit_target != nil && r.target != result.hit_target {
		// We actually hit something different... Give it one last chance by trying again with this new target
		switch_to_hit_test_target(r)
		return create_mouse_target(f, ctx, r)
	}
	return fulfill(r, .Unknown)
}

@(private = "file")
create_mouse_target_from_hit_test_position :: proc(ctx: ^Hit_Test_Context, r: ^Hit_Test_Request, result: Hit_Test_Result) -> Mouse_Target {
	pos := result.position
	line_number, column := pos.line_number, pos.column
	is_injected := result.injected_text != nil
	x := r.mouse_content_horizontal_offset

	line_width := pointer_handler_helper_get_line_width(ctx.helper, line_number)
	if x > line_width do return fulfill_content_empty(r, pos, line_width)

	visible_range, ok := pointer_handler_helper_visible_range_for_position(ctx.helper, line_number, column).?
	if !ok do return fulfill(r, .Unknown, pos)
	if abs(x - visible_range.left) < 1 do return fulfill_content_text(r, pos, nil, is_injected, result.injected_text)

	// Between which columns is the offset?
	Offset_Column :: struct {
		offset: f64,
		column: int,
	}
	points: [3]Offset_Column
	points[0] = {visible_range.left, column}
	count := 1
	if column > 1 {
		if v, has := pointer_handler_helper_visible_range_for_position(ctx.helper, line_number, column - 1).?; has {
			points[count] = {v.left, column - 1}
			count += 1
		}
	}
	if column < ec.view_model_get_line_max_column(ctx.view_model, line_number) {
		if v, has := pointer_handler_helper_visible_range_for_position(ctx.helper, line_number, column + 1).?; has {
			points[count] = {v.left, column + 1}
			count += 1
		}
	}
	slice.stable_sort_by(points[:count], proc(a, b: Offset_Column) -> bool {return a.offset < b.offset})

	rect := dom.get_bounding_client_rect(result.hit_target)
	mouse_is_over_span_node := rect.x <= r.pos.x && r.pos.x <= rect.x + rect.w

	range: Maybe(ec.Range)
	for i in 1 ..< count {
		prev, curr := points[i - 1], points[i]
		if prev.offset <= x && x <= curr.offset {
			range = ec.range_create(line_number, prev.column, line_number, curr.column)
			// The hit test can be skewed to the left, for example by a zero width joiner: take the closer one
			pos.column = prev.column if abs(prev.offset - x) < abs(curr.offset - x) else curr.column
			break
		}
	}
	return fulfill_content_text(r, pos, range, !mouse_is_over_span_node || is_injected, result.injected_text)
}

@(private = "file")
snap_to_soft_tab_boundary :: proc(position: ec.Position, vm: ^ec.View_Model) -> ec.Position {
	content := ec.view_model_get_line_content(vm, position.line_number, context.temp_allocator)
	column := ec.atomic_tab_move_operations_atomic_position(content, position.column - 1, ec.text_model_get_options(vm.model).tab_size, .Nearest)
	return position if column == -1 else {position.line_number, column + 1}
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
hit_test_at :: proc(ctx: ^Hit_Test_Context, client_x, client_y: f64) -> Hit_Test_Result {
	caret, found := dom.caret_position_from_point(ctx.helper.view_dom_node.doc, client_x, client_y)
	if !found do return {}

	// A text is expected to be the text of a token. An element is expected to be the token itself.
	span := caret.node
	offset := caret.offset
	if span.kind == .Text do span = span.parent
	else do offset = len(dom.text_content(span, context.temp_allocator))
	if span == nil do return {}

	line_span := span.parent // expected to be the container span of the view line
	line := line_span.parent if line_span != nil else nil // expected to be the div of the view line
	if line != nil && line.kind == .Element && dom.has_class(line, "view-line") {
		if position, ok := pointer_handler_helper_get_position_from_dom_info(ctx.helper, span, offset).?; ok {
			return {is_content = true, hit_target = span, position = position}
		}
	}
	return {hit_target = span if span.kind == .Element else nil}
}

@(private = "file")
do_hit_test :: proc(r: ^Hit_Test_Request) -> Hit_Test_Result {
	ctx := r.ctx
	// It is possible to click between lines, so adjust the position so that it lands in the center of a line
	line_number := ec.view_layout_get_line_number_at_vertical_offset(ctx.view_layout, r.mouse_vertical_offset)
	line_start := ec.view_layout_get_vertical_offset_for_line_number(ctx.view_layout, line_number)
	line_end := line_start + ctx.line_height

	// Renders what is pending, so that the nodes found below stay
	pointer_handler_helper_get_line_width(ctx.helper, line_number)

	result: Hit_Test_Result
	is_below_last_line := line_number == ec.view_model_get_line_count(ctx.view_model) && r.mouse_vertical_offset > line_end
	if !is_below_last_line {
		y := r.pos.y + math.floor((line_start + line_end) / 2) - r.mouse_vertical_offset
		if y <= r.editor_pos.y do y = r.editor_pos.y + 1
		if y >= r.editor_pos.y + r.editor_pos.height do y = r.editor_pos.y + r.editor_pos.height - 1
		result = hit_test_at(ctx, r.pos.x, y)
	}
	// Also try without the adjustment (for the edge cases that we are near the top or bottom)
	if !result.is_content do result = hit_test_at(ctx, r.pos.x, r.pos.y)

	if result.is_content {
		result.injected_text = ec.view_model_get_injected_text_at(ctx.view_model, result.position)
		result.position = ec.view_model_normalize_position(ctx.view_model, result.position, .None)
	}
	return result
}
