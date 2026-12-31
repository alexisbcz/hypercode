// Ported from vscode/src/vs/workbench/api/browser/{mainThreadEditors,mainThreadEditor}.ts (MIT)
package wb_ext_host

import "core:fmt"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import contrib "hc:editor_contrib"
import x "hc:ext_host"
import "hc:platform"
import wb "hc:workbench"

ACTIVE_GROUP :: -1
SIDE_GROUP :: -2

@(private, rodata)
text_editors_methods := [?]x.Method {
	{"$tryShowTextDocument", try_show_text_document},
	{"$registerTextEditorDecorationType", register_decoration_type},
	{"$removeTextEditorDecorationType", remove_decoration_type},
	{"$tryShowEditor", try_show_editor},
	{"$tryHideEditor", try_hide_editor},
	{"$trySetOptions", try_set_options},
	{"$trySetDecorations", try_set_decorations},
	{"$trySetDecorationsFast", try_set_decorations_fast},
	{"$tryRevealRange", try_reveal_range},
	{"$trySetSelections", try_set_selections},
	{"$tryApplyEdits", try_apply_edits},
	{"$tryInsertSnippet", try_insert_snippet},
	{"$getDiffInformation", get_diff_information},
}

@(private = "file")
editor_arg :: proc(data: rawptr, call: ^x.Call) -> ^Text_Editor {
	t := text_editor((^Service)(data), x.call_text(call, 0))
	if t == nil do x.call_error(call, fmt.tprintf("Illegal argument: TextEditor(%s)", x.call_text(call, 0)))
	return t
}

// Upstream's columnToEditorGroup: makes the columns that are missing.
@(private)
open_in_column :: proc(w: ^wb.Workbench, uri: base.Uri, options: platform.Text_Editor_Options, position: int) -> ^base.Promise(^wb.Editor_Pane) {
	area := wb.editors_of(w)
	input := platform.Untyped_Editor_Input{resource = uri, options = options}
	if position == SIDE_GROUP do return w.editors.open(w.editors.data, input, .Side_Group)
	if position < 0 do return w.editors.open(w.editors.data, input, .Active_Group)
	groups := wb.area_groups_in_order(area)
	for position >= len(groups) && len(groups) < 9 {
		wb.area_add_group(area, groups[len(groups) - 1], wb.area_side_direction(area))
		groups = wb.area_groups_in_order(area)
	}
	target := groups[min(position, len(groups) - 1)]
	previous := area.active
	if previous != target do wb.area_activate(area, target)
	p := w.editors.open(w.editors.data, input, .Active_Group)
	if options.preserve_focus && previous != nil && previous != target do wb.area_activate(area, previous)
	return p
}

// ITextDocumentShowOptions and the options of `vscode.open`.
@(private)
show_options :: proc(v: base.Js_Value) -> (o: platform.Text_Editor_Options) {
	o.preserve_focus = x.js_bool(v, "preserveFocus")
	if pinned, ok := x.js_get(v, "pinned").(bool); ok do o.pinned = pinned
	if r := x.js_get(v, "selection"); x.js_int(r, "startLineNumber") > 0 {
		s := platform.Text_Editor_Selection{start_line_number = x.js_int(r, "startLineNumber"), start_column = x.js_int(r, "startColumn")}
		if line := x.js_int(r, "endLineNumber"); line > 0 do s.end_line_number, s.end_column = line, x.js_int(r, "endColumn")
		o.selection = s
	}
	return
}

@(private = "file")
Showing :: struct {
	window: int,
	reply:  x.Reply,
}

@(private = "file")
try_show_text_document :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	uri, ok := x.uri_of(x.call_json(call, 0))
	if !ok {
		x.call_error(call, "Invalid uri")
		return
	}
	o := x.call_json(call, 1)
	position := int(x.js_get(o, "position").(f64) or_else ACTIVE_GROUP)
	p := open_in_column(s.w, uri, show_options(o), position)
	defer base.promise_release(p)
	waiting := wb.sh_new(Showing)
	waiting^ = {s.w.id, x.call_defer(call)}
	_ = wb.sh_then(p, waiting, proc(data: rawptr, pane: ^wb.Editor_Pane, err: base.Error) {
		waiting := (^Showing)(data)
		s := service_in(waiting.window)
		if err != nil {
			x.reply_failure(waiting.reply, err)
			return
		}
		if s == nil || pane == nil || pane.get_code_editor == nil do return
		if t := text_editor_of(s, pane.get_code_editor(pane)); t != nil do x.reply_value(waiting.reply, x.rpc_json(t.id))
	}, proc(data: rawptr) {
		x.reply_value((^Showing)(data).reply, {})
		free(data, heap())
	})
}

@(private = "file")
try_show_editor :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	t := text_editor(s, x.call_text(call, 0))
	if t == nil do return
	answer(call, open_in_column(s.w, t.model.uri, {}, int(x.call_json(call, 1).(f64) or_else ACTIVE_GROUP)))
}

@(private = "file")
try_hide_editor :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	t := text_editor(s, x.call_text(call, 0))
	if t == nil do return
	for g in wb.area_groups_in_order(wb.editors_of(s.w)) {
		if g.active == nil || g.pane == nil || g.pane.get_code_editor == nil || g.pane.get_code_editor(g.pane) != t.editor do continue
		answer(call, s.w.editors.close_input(s.w.editors.data, g.active.input))
		return
	}
}

@(private = "file")
try_set_options :: proc(data: rawptr, call: ^x.Call) {
	t := editor_arg(data, call)
	if t == nil do return
	o := x.call_json(call, 1)
	set_indentation(t, o)
	options: ec.Editor_Options
	any_option := false
	if v, ok := x.js_get(o, "cursorStyle").(f64); ok {
		names := [?]string{"line", "line", "block", "underline", "line-thin", "block-outline", "underline-thin"}
		options.values[.Cursor_Style] = names[clamp(int(v), 0, len(names) - 1)]
		any_option = true
	}
	if v, ok := x.js_get(o, "lineNumbers").(f64); ok {
		names := [?]string{"off", "on", "relative", "interval"}
		options.values[.Line_Numbers] = names[int(v)] if v >= 0 && int(v) < len(names) else "off"
		any_option = true
	}
	if any_option do eb.code_editor_update_options(t.editor, &options)
}

@(private = "file")
set_indentation :: proc(t: ^Text_Editor, o: base.Js_Value) {
	tab_size, insert_spaces, indent_size := x.js_get(o, "tabSize"), x.js_get(o, "insertSpaces"), x.js_get(o, "indentSize")
	spaces, has_spaces := insert_spaces.(bool)
	tab, has_tab := tab_size.(f64)
	auto :: proc(v: base.Js_Value) -> bool {text, ok := v.(string); return ok && text == "auto"}
	if auto(tab_size) || auto(insert_spaces) {
		creation := ec.model_service_get_creation_options(t.s.w.editor_services.models, ec.text_model_get_language_id(t.model), t.model.uri, false)
		ec.text_model_detect_indentation(t.model, spaces if has_spaces else creation.insert_spaces, int(tab) if has_tab else creation.tab_size)
		return
	}
	update: ec.Text_Model_Update_Options
	if has_spaces do update.insert_spaces = spaces
	if has_tab do update.tab_size = int(tab)
	#partial switch v in indent_size {
	case f64: update.indent_size = int(v)
	case string: update.indent_size = ec.INDENT_SIZE_TAB_SIZE
	}
	ec.text_model_update_options(t.model, update)
}

@(private = "file")
try_reveal_range :: proc(data: rawptr, call: ^x.Call) {
	t := editor_arg(data, call)
	if t == nil do return
	r := range_from_js(x.call_json(call, 1))
	switch x.call_int(call, 2) {
	case 1: eb.code_editor_reveal_range_in_center(t.editor, r)
	case 2: eb.code_editor_reveal_range_in_center_if_outside_viewport(t.editor, r)
	case 3: eb.code_editor_reveal_range_at_top(t.editor, r)
	case: eb.code_editor_reveal_range(t.editor, r)
	}
}

@(private = "file")
try_set_selections :: proc(data: rawptr, call: ^x.Call) {
	t := editor_arg(data, call)
	if t == nil do return
	values := x.js_items(x.call_json(call, 1))
	if len(values) == 0 do return
	list := make([]ec.Selection, len(values), context.temp_allocator)
	for v, i in values {
		list[i] = ec.selection_create(x.js_int(v, "selectionStartLineNumber"), x.js_int(v, "selectionStartColumn"), x.js_int(v, "positionLineNumber"), x.js_int(v, "positionColumn"))
	}
	eb.code_editor_set_selections(t.editor, list)
}

@(private = "file")
try_apply_edits :: proc(data: rawptr, call: ^x.Call) {
	t := editor_arg(data, call)
	if t == nil do return
	options := x.call_json(call, 3)
	if ec.text_model_get_version_id(t.model) != x.call_int(call, 1) || eb.code_editor_get_model(t.editor) != t.model {
		x.call_reply(call, x.rpc_json(false))
		return
	}
	if v, ok := x.js_get(options, "setEndOfLine").(f64); ok do ec.text_model_push_eol(t.model, .CRLF if v == 1 else .LF)
	values := x.js_items(x.call_json(call, 2))
	edits := make([]ec.Identified_Single_Edit_Operation, len(values), context.temp_allocator)
	for v, i in values {
		edits[i].range = range_from_js(x.js_get(v, "range"))
		edits[i].text = utf16(x.js_text(v, "text"))
		edits[i].force_move_markers = x.js_bool(v, "forceMoveMarkers")
	}
	if x.js_bool(options, "undoStopBefore") do eb.code_editor_push_undo_stop(t.editor)
	eb.code_editor_execute_edits(t.editor, "MainThreadTextEditor", edits)
	if x.js_bool(options, "undoStopAfter") do eb.code_editor_push_undo_stop(t.editor)
	x.call_reply(call, x.rpc_json(true))
}

@(private = "file")
try_insert_snippet :: proc(data: rawptr, call: ^x.Call) {
	t := editor_arg(data, call)
	if t == nil do return
	controller := contrib.snippet_controller2_get(t.editor)
	options := x.call_json(call, 4)
	if controller == nil || ec.text_model_get_version_id(t.model) != x.call_int(call, 1) || eb.code_editor_get_model(t.editor) != t.model {
		x.call_reply(call, x.rpc_json(false))
		return
	}
	template := utf16(x.call_text(call, 2))
	ranges := x.js_items(x.call_json(call, 3))
	edits := make([]contrib.Snippet_Edit, len(ranges), context.temp_allocator)
	for r, i in ranges do edits[i] = {range = range_from_js(r), template = template}
	eb.code_editor_focus(t.editor)
	o := contrib.SNIPPET_INSERT_DEFAULT_OPTIONS
	o.adjust_whitespace = !x.js_bool(options, "keepWhitespace")
	o.undo_stop_before, o.undo_stop_after = x.js_bool(options, "undoStopBefore"), x.js_bool(options, "undoStopAfter")
	contrib.snippet_controller2_apply(controller, edits, o)
	x.call_reply(call, x.rpc_json(true))
}

// `TextEditor.diffInformation` is proposed API: the host needs to hear that there is none.
@(private)
diff_information :: proc(s: ^Service, id: string) {notify(s, .Ext_Editors, "$acceptEditorDiffInformation", id)}

@(private = "file")
get_diff_information :: proc(data: rawptr, call: ^x.Call) {x.call_reply(call, x.rpc_json(x.js_array()))}

// ---------------------------------------------------------------------------------------------------------------------
// Decorations

@(private = "file")
type_key :: proc(s: ^Service, key: string) -> string {return fmt.tprintf("extHost%d-%d-%s", s.w.id, s.documents.stamp, key)}

@(private = "file")
register_decoration_type :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	key := type_key(s, x.call_text(call, 1))
	if key in s.documents.decorations do return
	o := x.call_json(call, 2)
	options: ec.Decoration_Render_Options
	options.theme = theme_options(o)
	options.is_whole_line = x.js_bool(o, "isWholeLine")
	options.range_behavior = ec.Tracked_Range_Stickiness(clamp(x.js_int(o, "rangeBehavior"), 0, 3))
	switch lane := x.js_int(o, "overviewRulerLane"); lane {
	case 1, 2, 4, 7: options.overview_ruler_lane = ec.Overview_Ruler_Lane(lane)
	}
	light, dark: ec.Theme_Decoration_Render_Options
	if v := x.js_get(o, "light"); v != nil {
		light = theme_options(v)
		options.light = &light
	}
	if v := x.js_get(o, "dark"); v != nil {
		dark = theme_options(v)
		options.dark = &dark
	}
	eb.code_editor_service_acquire_decoration_type(s.w.editor_services.code_editors, fmt.tprintf("exthost-api-%s", x.js_text(x.call_json(call, 0), "value")), key, options)
	s.documents.decorations[wb.sh_clone(key)] = true
}

@(private = "file")
remove_decoration_type :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	key, found := delete_key(&s.documents.decorations, type_key(s, x.call_text(call, 0)))
	if !found do return
	eb.code_editor_service_remove_decoration_type(s.w.editor_services.code_editors, key)
	delete(key, heap())
}

@(private)
decorations_clear :: proc(s: ^Service) {
	for key in s.documents.decorations do eb.code_editor_service_remove_decoration_type(s.w.editor_services.code_editors, key)
	clear_keys(&s.documents.decorations)
}

// Borrows from `v`, like everything here; the service copies.
@(private = "file")
color :: proc(v: base.Js_Value, key: string) -> ec.Decoration_Color {
	c := x.js_get(v, key)
	if text, ok := c.(string); ok do return text
	if id := x.js_text(c, "id"); id != "" do return base.Theme_Color{id = id}
	return nil
}

@(private = "file")
theme_options :: proc(v: base.Js_Value) -> (o: ec.Theme_Decoration_Render_Options) {
	o.background_color = color(v, "backgroundColor")
	o.outline, o.outline_color, o.outline_style, o.outline_width = x.js_text(v, "outline"), color(v, "outlineColor"), x.js_text(v, "outlineStyle"), x.js_text(v, "outlineWidth")
	o.border, o.border_color, o.border_radius = x.js_text(v, "border"), color(v, "borderColor"), x.js_text(v, "borderRadius")
	o.border_spacing, o.border_style, o.border_width = x.js_text(v, "borderSpacing"), x.js_text(v, "borderStyle"), x.js_text(v, "borderWidth")
	o.font_style, o.font_weight = x.js_text(v, "fontStyle"), x.js_text(v, "fontWeight")
	o.font_family, o.font_size = x.js_text(v, "fontFamily"), x.js_text(v, "fontSize")
	o.line_height = x.js_get(v, "lineHeight").(f64) or_else 0
	o.text_decoration, o.cursor, o.color = x.js_text(v, "textDecoration"), x.js_text(v, "cursor"), color(v, "color")
	o.opacity, o.letter_spacing = x.js_text(v, "opacity"), x.js_text(v, "letterSpacing")
	if uri, ok := x.uri_of(x.js_get(v, "gutterIconPath")); ok do o.gutter_icon_path = uri
	o.gutter_icon_size, o.overview_ruler_color = x.js_text(v, "gutterIconSize"), color(v, "overviewRulerColor")
	o.before, o.after = content_options(x.js_get(v, "before")), content_options(x.js_get(v, "after"))
	o.before_injected_text, o.after_injected_text = content_options(x.js_get(v, "beforeInjectedText")), content_options(x.js_get(v, "afterInjectedText"))
	return
}

@(private = "file")
content_options :: proc(v: base.Js_Value) -> ^ec.Content_Decoration_Render_Options {
	if v == nil do return nil
	o := new(ec.Content_Decoration_Render_Options, context.temp_allocator)
	if text, ok := x.js_get(v, "contentText").(string); ok do o.content_text = text
	if uri, ok := x.uri_of(x.js_get(v, "contentIconPath")); ok do o.content_icon_path = uri
	o.border, o.border_color, o.border_radius = x.js_text(v, "border"), color(v, "borderColor"), x.js_text(v, "borderRadius")
	o.font_style, o.font_weight, o.font_size, o.font_family = x.js_text(v, "fontStyle"), x.js_text(v, "fontWeight"), x.js_text(v, "fontSize"), x.js_text(v, "fontFamily")
	o.text_decoration, o.color, o.background_color = x.js_text(v, "textDecoration"), color(v, "color"), color(v, "backgroundColor")
	o.opacity, o.vertical_align = x.js_text(v, "opacity"), x.js_text(v, "verticalAlign")
	o.margin, o.padding, o.width, o.height = x.js_text(v, "margin"), x.js_text(v, "padding"), x.js_text(v, "width"), x.js_text(v, "height")
	o.affects_letter_spacing = x.js_bool(v, "affectsLetterSpacing")
	return o
}

@(private = "file")
instance_options :: proc(v: base.Js_Value) -> ^ec.Theme_Decoration_Instance_Render_Options {
	if v == nil do return nil
	o := new(ec.Theme_Decoration_Instance_Render_Options, context.temp_allocator)
	o^ = {content_options(x.js_get(v, "before")), content_options(x.js_get(v, "after"))}
	return o
}

@(private = "file")
hover_message :: proc(v: base.Js_Value) -> []base.Markdown_String {
	list := x.js_items(v)
	if v != nil && list == nil do list = x.js_items(x.js_array(v))
	out := make([dynamic]base.Markdown_String, context.temp_allocator)
	for item in list {
		if text, is_text := item.(string); is_text do append(&out, base.Markdown_String{value = text})
		else if m, ok := markdown_from_js(item); ok do append(&out, m)
	}
	return out[:]
}

@(private = "file")
try_set_decorations :: proc(data: rawptr, call: ^x.Call) {
	t := editor_arg(data, call)
	if t == nil do return
	key := type_key(t.s, x.call_text(call, 1))
	if key not_in t.s.documents.decorations do return
	values := x.js_items(x.call_json(call, 2))
	list := make([]ec.Decoration_Options, len(values), context.temp_allocator)
	for v, i in values {
		list[i] = {range = range_from_js(x.js_get(v, "range")), hover_message = hover_message(x.js_get(v, "hoverMessage"))}
		if o := x.js_get(v, "renderOptions"); o != nil {
			r := new(ec.Decoration_Instance_Render_Options, context.temp_allocator)
			r.theme = instance_options(o)^
			r.light, r.dark = instance_options(x.js_get(o, "light")), instance_options(x.js_get(o, "dark"))
			list[i].render_options = r
		}
	}
	eb.code_editor_set_decorations_by_type(t.editor, "exthost-api", key, list)
}

@(private = "file")
try_set_decorations_fast :: proc(data: rawptr, call: ^x.Call) {
	t := editor_arg(data, call)
	if t == nil do return
	key := type_key(t.s, x.call_text(call, 1))
	if key not_in t.s.documents.decorations do return
	n := x.js_items(x.call_json(call, 2))
	list := make([]ec.Range, len(n) / 4, context.temp_allocator)
	for &r, i in list do r = {int(n[4 * i].(f64) or_else 1), int(n[4 * i + 1].(f64) or_else 1), int(n[4 * i + 2].(f64) or_else 1), int(n[4 * i + 3].(f64) or_else 1)}
	eb.code_editor_set_decorations_by_type_fast(t.editor, key, list)
}
