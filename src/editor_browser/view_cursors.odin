// Ported from vscode/src/vs/editor/browser/viewParts/viewCursors/viewCursors.ts (MIT)
package editor_browser

import "base:runtime"
import "core:fmt"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"
import "hc:platform"

@(private = "file")
CSS :: `
.monaco-editor .cursors-layer {
	position: absolute;
	top: 0;
}

.monaco-editor .cursors-layer > .cursor {
	position: absolute;
	overflow: hidden;
	box-sizing: border-box;
}

.monaco-editor .lines-content.cursor-rounded-style > .cursors-layer:is(.cursor-line-style, .cursor-line-thin-style) > .cursor {
	border-radius: 9999px;
}

/* -- smooth-caret-animation -- */
.monaco-editor .cursors-layer.cursor-smooth-caret-animation > .cursor {
	transition: all 80ms;
}

/* -- block-outline-style -- */
.monaco-editor .cursors-layer.cursor-block-outline-style > .cursor {
	background: transparent !important;
	border-style: solid;
	border-width: 1px;
}

/* -- underline-style -- */
.monaco-editor .cursors-layer.cursor-underline-style > .cursor {
	border-bottom-width: 2px;
	border-bottom-style: solid;
	background: transparent !important;
}

/* -- underline-thin-style -- */
.monaco-editor .cursors-layer.cursor-underline-thin-style > .cursor {
	border-bottom-width: 1px;
	border-bottom-style: solid;
	background: transparent !important;
}

@keyframes monaco-cursor-smooth {
	0%,
	20% {
		opacity: 1;
	}
	60%,
	100% {
		opacity: 0;
	}
}

@keyframes monaco-cursor-phase {
	0%,
	20% {
		opacity: 1;
	}
	90%,
	100% {
		opacity: 0;
	}
}

@keyframes monaco-cursor-expand {
	0%,
	20% {
		transform: scaleY(1);
	}
	80%,
	100% {
		transform: scaleY(0);
	}
}

.cursor-smooth {
	animation: monaco-cursor-smooth 0.5s ease-in-out 0s 20 alternate;
}

.cursor-phase {
	animation: monaco-cursor-phase 0.5s ease-in-out 0s 20 alternate;
}

.cursor-expand > .cursor {
	animation: monaco-cursor-expand 0.5s ease-in-out 0s 20 alternate;
}
`

@(private = "file")
BLINK_INTERVAL :: 500
// After 10 seconds without a cursor change the cursor stays on. Each blink draws a frame, and while frames keep coming the
// graphics driver holds on to over 100 MB that it frees after about a second of rest.
@(private = "file")
BLINK_LIMIT :: 20

// Renders the primary cursor and the secondary ones. The view owns it: end it with view_part_destroy.
View_Cursors :: struct {
	using part:                  View_Part,
	dom_node:                    ^dom.Element,
	read_only:                   bool,
	cursor_blinking:             ec.Text_Editor_Cursor_Blinking_Style,
	cursor_style:                ec.Text_Editor_Cursor_Style,
	smooth_caret_animation:      ec.Cursor_Smooth_Caret_Animation,
	selection_is_empty:          bool,
	is_visible:                  bool,
	blinking_enabled:            bool,
	editor_has_focus:            bool,
	start_cursor_blink_animation: base.Timeout_Timer,
	cursor_flat_blink_interval:  base.Interval_Timer,
	blink_count:                 int,
	primary_cursor:              ^View_Cursor,
	secondary_cursors:           [dynamic]^View_Cursor,
	last_render_data:            [dynamic]View_Cursor_Render_Data,
}

// `doc` is the document of the editor; nil: the active one.
view_cursors_create :: proc(ctx: ^ec.View_Context, doc: ^dom.Document = nil) -> ^View_Cursors {
	doc := doc if doc != nil else ui.get_active_document()
	v := new(View_Cursors)
	view_part_init(&v.part, v, ctx)
	read_options(v)
	v.selection_is_empty = true
	v.secondary_cursors.allocator = context.allocator
	v.last_render_data.allocator = context.allocator
	v.primary_cursor = view_cursor_create(ctx, doc, .Single)
	v.dom_node = dom.create_element(doc, "div")
	dom.set_attribute(v.dom_node, "role", "presentation")
	dom.set_attribute(v.dom_node, "aria-hidden", "true")
	dom.append_child(v.dom_node, v.primary_cursor.dom_node)
	update_blinking(v)

	v.on_configuration_changed = on_configuration_changed
	v.on_cursor_state_changed = on_cursor_state_changed
	// true for inline decorations that can end up relayouting text
	v.on_decorations_changed = proc(data: rawptr, e: ec.View_Decorations_Changed_Event) -> bool {return true}
	v.on_flushed = proc(data: rawptr, e: ec.View_Flushed_Event) -> bool {return true}
	v.on_focus_changed = proc(data: rawptr, e: ec.View_Focus_Changed_Event) -> bool {
		v := cast(^View_Cursors)data
		v.editor_has_focus = e.is_focused
		update_blinking(v)
		return false
	}
	v.on_lines_changed = proc(data: rawptr, e: ec.View_Lines_Changed_Event) -> bool {return true}
	v.on_lines_deleted = proc(data: rawptr, e: ec.View_Lines_Deleted_Event) -> bool {return true}
	v.on_lines_inserted = proc(data: rawptr, e: ec.View_Lines_Inserted_Event) -> bool {return true}
	v.on_scroll_changed = proc(data: rawptr, e: ec.View_Scroll_Changed_Event) -> bool {return true}
	v.on_tokens_changed = on_tokens_changed
	v.on_zones_changed = proc(data: rawptr, e: ec.View_Zones_Changed_Event) -> bool {return true}

	v.prepare_render = proc(data: rawptr, ctx: ^Rendering_Context) {
		v := cast(^View_Cursors)data
		view_cursor_prepare_render(v.primary_cursor, ctx)
		for c in v.secondary_cursors do view_cursor_prepare_render(c, ctx)
	}
	v.render = proc(data: rawptr, ctx: ^Restricted_Rendering_Context) {
		v := cast(^View_Cursors)data
		clear(&v.last_render_data)
		if r, ok := view_cursor_render(v.primary_cursor).?; ok do append(&v.last_render_data, r)
		for c in v.secondary_cursors do if r, ok := view_cursor_render(c).?; ok do append(&v.last_render_data, r)
	}
	v.destroy = proc(data: rawptr) {
		v := cast(^View_Cursors)data
		base.timeout_timer_destroy(&v.start_cursor_blink_animation)
		base.interval_timer_destroy(&v.cursor_flat_blink_interval)
		view_cursor_destroy(v.primary_cursor)
		for c in v.secondary_cursors do view_cursor_destroy(c)
		delete(v.secondary_cursors)
		delete(v.last_render_data)
		dom.destroy(v.dom_node)
		free(v)
	}
	return v
}

view_cursors_get_dom_node :: proc(v: ^View_Cursors) -> ^dom.Element {return v.dom_node}

// Borrowed until the next frame.
view_cursors_get_last_render_data :: proc(v: ^View_Cursors) -> []View_Cursor_Render_Data {return v.last_render_data[:]}

@(private = "file")
read_options :: proc(v: ^View_Cursors) {
	options := v.ctx.configuration.options
	v.read_only = options.read_only
	v.cursor_blinking = options.cursor_blinking
	v.cursor_style = options.effective_cursor_style
	v.smooth_caret_animation = options.cursor_smooth_caret_animation
}

@(private = "file")
on_configuration_changed :: proc(data: rawptr, e: ec.View_Configuration_Changed_Event) -> bool {
	v := cast(^View_Cursors)data
	if ec.view_configuration_changed_event_has_changed(e, .Cursor_Shape) {
		only_shape := true
		for id in ec.Editor_Option do if id != .Cursor_Shape && ec.view_configuration_changed_event_has_changed(e, id) {
			only_shape = false
			break
		}
		if only_shape do return false
	}
	read_options(v)
	update_blinking(v)
	view_cursor_on_configuration_changed(v.primary_cursor)
	for c in v.secondary_cursors do view_cursor_on_configuration_changed(c)
	return true
}

@(private = "file")
on_cursor_state_changed :: proc(data: rawptr, e: ec.View_Cursor_State_Changed_Event) -> bool {
	v := cast(^View_Cursors)data
	secondary := e.selections[1:]
	pause_animation :=
		len(v.secondary_cursors) != len(secondary) || v.smooth_caret_animation == .Explicit && e.reason != .Explicit
	view_cursor_set_plurality(v.primary_cursor, .Multi_Primary if len(secondary) > 0 else .Single)
	view_cursor_on_cursor_position_changed(v.primary_cursor, ec.selection_get_position(e.selections[0]), pause_animation)
	update_blinking(v)

	for len(v.secondary_cursors) < len(secondary) {
		c := view_cursor_create(v.ctx, v.dom_node.doc, .Multi_Secondary)
		dom.insert_after(v.primary_cursor.dom_node, c.dom_node)
		append(&v.secondary_cursors, c)
	}
	if surplus := len(v.secondary_cursors) - len(secondary); surplus > 0 {
		// The render data of the last frame points to their nodes.
		#reverse for r, i in v.last_render_data {
			for c in v.secondary_cursors[:surplus] do if c.dom_node == r.dom_node {
				ordered_remove(&v.last_render_data, i)
				break
			}
		}
		for c in v.secondary_cursors[:surplus] do view_cursor_destroy(c)
		remove_range(&v.secondary_cursors, 0, surplus)
	}
	for s, i in secondary {
		view_cursor_on_cursor_position_changed(v.secondary_cursors[i], ec.selection_get_position(s), pause_animation)
	}

	selection_is_empty := ec.range_is_empty(e.selections[0].range)
	if v.selection_is_empty != selection_is_empty {
		v.selection_is_empty = selection_is_empty
		update_dom_class_name(v)
	}
	return true
}

@(private = "file")
on_tokens_changed :: proc(data: rawptr, e: ec.View_Tokens_Changed_Event) -> bool {
	should_render :: proc(position: ec.Position, ranges: []ec.Line_Number_Range) -> bool {
		for r in ranges do if r.from_line_number <= position.line_number && position.line_number <= r.to_line_number do return true
		return false
	}
	v := cast(^View_Cursors)data
	if should_render(v.primary_cursor.position, e.ranges) do return true
	for c in v.secondary_cursors do if should_render(c.position, e.ranges) do return true
	return false
}

// ---- blinking logic

@(private = "file")
get_cursor_blinking :: proc(v: ^View_Cursors) -> ec.Text_Editor_Cursor_Blinking_Style {
	if !v.editor_has_focus do return .Hidden
	if v.read_only do return .Solid
	return v.cursor_blinking
}

@(private = "file")
update_blinking :: proc(v: ^View_Cursors) {
	base.timeout_timer_cancel(&v.start_cursor_blink_animation)
	base.interval_timer_cancel(&v.cursor_flat_blink_interval)

	blinking_style := get_cursor_blinking(v)
	set_visible(v, blinking_style != .Hidden)
	v.blinking_enabled = false
	v.blink_count = 0
	update_dom_class_name(v)

	#partial switch blinking_style {
	case .Hidden, .Solid: // no animations
	case .Blink:
		// Flat blinking is two states: no need for frames between them.
		base.interval_timer_cancel_and_set(&v.cursor_flat_blink_interval, v, proc(data: rawptr) {
			v := cast(^View_Cursors)data
			set_visible(v, !v.is_visible)
			v.blink_count += 1
			if v.blink_count >= BLINK_LIMIT && v.is_visible do base.interval_timer_cancel(&v.cursor_flat_blink_interval)
		}, BLINK_INTERVAL)
	case:
		base.timeout_timer_set_if_not_set(&v.start_cursor_blink_animation, v, proc(data: rawptr) {
			v := cast(^View_Cursors)data
			v.blinking_enabled = true
			update_dom_class_name(v)
		}, BLINK_INTERVAL)
	}
}

@(private = "file")
update_dom_class_name :: proc(v: ^View_Cursors) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "cursors-layer")
	if !v.selection_is_empty do strings.write_string(&b, " has-selection")
	switch v.cursor_style {
	case .Line: strings.write_string(&b, " cursor-line-style")
	case .Block: strings.write_string(&b, " cursor-block-style")
	case .Underline: strings.write_string(&b, " cursor-underline-style")
	case .Line_Thin: strings.write_string(&b, " cursor-line-thin-style")
	case .Block_Outline: strings.write_string(&b, " cursor-block-outline-style")
	case .Underline_Thin: strings.write_string(&b, " cursor-underline-thin-style")
	case: strings.write_string(&b, " cursor-line-style")
	}
	blinking := get_cursor_blinking(v) if v.blinking_enabled else ec.Text_Editor_Cursor_Blinking_Style.Solid
	switch blinking {
	case .Blink: strings.write_string(&b, " cursor-blink")
	case .Smooth: strings.write_string(&b, " cursor-smooth")
	case .Phase: strings.write_string(&b, " cursor-phase")
	case .Expand: strings.write_string(&b, " cursor-expand")
	case .Solid, .Hidden: strings.write_string(&b, " cursor-solid")
	}
	if v.smooth_caret_animation != .Off do strings.write_string(&b, " cursor-smooth-caret-animation")
	dom.set_class_name(v.dom_node, strings.to_string(b))
}

@(private = "file")
set_visible :: proc(v: ^View_Cursors, visible: bool) {
	apply := view_cursor_show if visible else view_cursor_hide
	apply(v.primary_cursor)
	for c in v.secondary_cursors do apply(c)
	v.is_visible = visible
}

@(init, private = "file")
register :: proc "contextless" () {
	ui.register_widget_css("editor-view-cursors", CSS)
	context = runtime.default_context()
	platform.register_theming_participant(nil, proc(_: rawptr, theme: ^platform.Color_Theme, collector: platform.Css_Style_Collector) {
		Cursor_Theme :: struct {
			class, foreground, background: string,
		}
		cursor_themes := [?]Cursor_Theme {
			{".cursor", ec.EDITOR_CURSOR_FOREGROUND, ec.EDITOR_CURSOR_BACKGROUND},
			{".cursor-primary", ec.EDITOR_MULTI_CURSOR_PRIMARY_FOREGROUND, ec.EDITOR_MULTI_CURSOR_PRIMARY_BACKGROUND},
			{".cursor-secondary", ec.EDITOR_MULTI_CURSOR_SECONDARY_FOREGROUND, ec.EDITOR_MULTI_CURSOR_SECONDARY_BACKGROUND},
		}
		for t in cursor_themes {
			caret_color, ok := platform.color_theme_get_color(theme, t.foreground).?
			if !ok do continue
			background_color := platform.color_theme_get_color(theme, t.background).? or_else base.color_opposite(caret_color)
			caret := base.color_to_string(caret_color, context.temp_allocator)
			background := base.color_to_string(background_color, context.temp_allocator)
			collector.add_rule(
				collector.data,
				fmt.tprintf(
					".monaco-editor .cursors-layer %s {{ background-color: %s; border-color: %s; color: %s; }}",
					t.class, caret, caret, background,
				),
			)
			if platform.is_high_contrast(theme.type) {
				collector.add_rule(
					collector.data,
					fmt.tprintf(
						".monaco-editor .cursors-layer.has-selection %s {{ border-left: 1px solid %s; border-right: 1px solid %s; }}",
						t.class, background, background,
					),
				)
			}
		}
	})
}
