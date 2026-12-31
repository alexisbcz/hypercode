// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/browser/{callStackEditorContribution,debugEditorContribution,
// exceptionWidget}.ts (MIT).
// What a stopped program shows in an editor: the current line, the values beside the code, and the widget of an exception. The hover is in
// debug_hover.odin.
package wb_debug

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import "core:unicode"
import "hc:base"
import "hc:dap"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:editor_contrib"
import "hc:platform"
import wb "hc:workbench"

@(private)
editor_session_start :: proc(e: ^Editor_Debug) {
	base.store_add(&e.store, base.subscribe(&e.editor.on_did_change_model_content, e, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {editor_values_schedule((^Editor_Debug)(data))}))
	base.store_add(&e.store, base.subscribe(&e.editor.on_did_scroll_change, e, proc(data: rawptr, _: ec.Scroll_Event) {
		// The values are made for the lines on the screen and around it
		if eb.editor_decorations_collection_length(&(^Editor_Debug)(data).values) > 0 do editor_values_schedule((^Editor_Debug)(data))
	}))
	hover_start(e)
}

@(private)
editor_session_stop :: proc(e: ^Editor_Debug) {
	wb.sh_clear_timer(&e.values_timer)
	hover_stop(e)
	exception_widget_close(e)
}

@(private)
editor_model_changed :: proc(e: ^Editor_Debug) {
	hover_hide(e)
	exception_widget_close(e)
	editor_frames_update(e)
	editor_values_schedule(e)
}

// Whether the focused frame is in the text of this editor.
@(private)
editor_frame :: proc(e: ^Editor_Debug) -> ^Frame {
	f := focused_frame(e.d)
	model := eb.code_editor_get_model(e.editor)
	if f == nil || f.source == nil || model == nil || f.source.key != uri_key(model.uri) do return nil
	return f
}

// ---- The current line

@(private = "file")
STICKY :: ec.Tracked_Range_Stickiness.Never_Grows_When_Typing_At_Edges

@(private)
editor_frames_update :: proc(e: ^Editor_Debug) {
	d := e.d
	model := eb.code_editor_get_model(e.editor)
	hover_follow(e)
	exception_update(e)
	if model == nil do return
	key := uri_key(model.uri)
	focused := focused_frame(d)
	list := make([dynamic]ec.Model_Delta_Decoration, context.temp_allocator)
	// One mark for a line, also when several threads stand there
	seen := make([dynamic]ec.Position, context.temp_allocator)
	next: for s in d.sessions do for t in s.threads {
		if !t.stopped || len(t.frames) == 0 do continue
		top := t.frames[0]
		shown := [2]^Frame{focused if focused != nil && focused.thread == t && focused != top else nil, top}
		for f in shown {
			if f == nil || f.source == nil || f.source.key != key do continue
			line := f.range.start_line_number
			if line < 1 || line > ec.text_model_get_line_count(model) do continue
			at := ec.Position{line, max(f.range.start_column, 1)}
			if slice.contains(seen[:], at) do continue
			append(&seen, at)
			frame_marks(&list, model, f, f == top, focused != nil && focused.thread.session == s)
		}
	}
	e.busy = true
	eb.editor_decorations_collection_set(&e.frames, list[:])
	e.busy = false
	for item in list do ec.model_decoration_options_release(item.options)
}

@(private = "file")
frame_marks :: proc(list: ^[dynamic]ec.Model_Delta_Decoration, model: ^ec.Text_Model, f: ^Frame, top, session_focused: bool) {
	line, column := f.range.start_line_number, max(f.range.start_column, 1)
	at := ec.text_model_validate_range(model, {line, column, line, column + 1})
	rest := ec.Range{line, min(column, ec.text_model_get_line_max_column(model, line)), line, ec.text_model_get_line_max_column(model, line)}
	if session_focused {
		ruler := ec.Model_Decoration_Overview_Ruler_Options{color = base.Theme_Color{id = TOP_LINE if top else FOCUSED_LINE}, position = .Full}
		o := ec.Model_Decoration_Options {
			description = "top-stack-frame-margin" if top else "focused-stack-frame-margin", glyph_margin_class_name = icon_class("debug-stackframe" if top else "debug-stackframe-focused"),
			glyph_margin = ec.Model_Decoration_Glyph_Margin_Options{position = .Right}, z_index = 9999, stickiness = STICKY, overview_ruler = &ruler,
		}
		append(list, ec.Model_Delta_Decoration{at, ec.model_decoration_options_create_dynamic(o)})
	}
	whole := ec.Model_Decoration_Options {
		description = "top-stack-frame-decoration" if top else "focused-stack-frame-decoration", is_whole_line = true,
		class_name = "debug-top-stack-frame-line" if top else "debug-focused-stack-frame-line", stickiness = STICKY,
	}
	append(list, ec.Model_Delta_Decoration{rest, ec.model_decoration_options_create_dynamic(whole)})
	if top && column > 1 {
		first := ec.text_model_get_line_first_non_whitespace_column(model, line)
		before := ec.Injected_Text_Options {
			content = "\ueb8b", inline_class_name = "debug-top-stack-frame-column start-of-line" if first == 0 || column <= first else "debug-top-stack-frame-column",
			inline_class_name_affects_letter_spacing = true,
		}
		append(list, ec.Model_Delta_Decoration{rest, ec.model_decoration_options_create_dynamic({description = "top-stack-frame-inline-decoration", before = &before})})
	}
}

// ---- Values beside the code

@(private = "file")
MAX_VALUES :: 100
@(private = "file")
MAX_LINE :: 500

@(private)
editor_values_schedule :: proc(e: ^Editor_Debug) {
	if e.values_timer != {} do return
	// Nothing to do in most editors
	if editor_frame(e) == nil && eb.editor_decorations_collection_length(&e.values) == 0 do return
	e.values_timer = base.set_timeout(200, e, proc(data: rawptr) {
		e := (^Editor_Debug)(data)
		e.values_timer = {}
		values_show(e)
	})
}

@(private = "file")
values_clear :: proc(e: ^Editor_Debug) {
	e.busy = true
	eb.editor_decorations_collection_clear(&e.values)
	e.busy = false
}

@(private = "file")
values_wanted :: proc(d: ^Debug) -> bool {
	switch v in platform.configuration_service_get_value(d.w.services.configuration, "debug.inlineValues") {
	case bool: return v
	case string: return v != "off"
	case base.Js_Null, f64, ^base.Js_Object, ^base.Js_Array:
	}
	return true
}

@(private = "file")
is_word :: proc(c: u16) -> bool {
	switch c {
	case '0' ..= '9', 'a' ..= 'z', 'A' ..= 'Z', '_', '$': return true
	}
	return c >= 0x80 && (c >= 0xd800 && c < 0xe000 || unicode.is_letter(rune(c)) || unicode.is_digit(rune(c)))
}

@(private = "file")
values_show :: proc(e: ^Editor_Debug) {
	d := e.d
	f := editor_frame(e)
	model := eb.code_editor_get_model(e.editor)
	if f == nil || model == nil || !values_wanted(d) {
		values_clear(e)
		return
	}
	at := ec.Position{f.range.start_line_number, max(f.range.start_column, 1)}
	scopes := frame_scopes_at(f, {at.line_number, at.column, max(f.range.end_line_number, at.line_number), max(f.range.end_column, at.column) if f.range.end_line_number == at.line_number || f.range.end_line_number == 0 else max(f.range.end_column, 1)})
	// `.Variables` comes back here when the answers are there
	if f.scopes.load == .Loading do return
	for s in scopes {
		expression_load(s)
		if s.load == .Loading do return
	}
	Line :: struct {
		names:  [dynamic]string,
		values: [dynamic]string,
	}
	lines := make(map[int]^Line, context.temp_allocator)
	count := 0
	visible := eb.code_editor_get_visible_ranges_plus_viewport_above_below(e.editor, context.temp_allocator)
	for s in scopes {
		values := make(map[string]string, context.temp_allocator)
		for v in s.children do if v.kind == .Variable && len(values) < MAX_VALUES && v.name not_in values do values[v.name] = v.value
		if len(values) == 0 do continue
		first := 1
		if r, ok := s.range.?; ok do first = r.start_line_number
		for range in visible do for n in max(range.start_line_number, first) ..= min(range.end_line_number, at.line_number, ec.text_model_get_line_count(model)) {
			if ec.text_model_get_line_length(model, n) > MAX_LINE do continue
			ec.tokenization_text_model_part_tokenize_if_cheap(model.tokenization, n)
			tokens := ec.tokenization_text_model_part_get_line_tokens(model.tokenization, n)
			units := transmute([]u16)ec.text_model_get_line_content(model, n)
			for t in 0 ..< ec.line_tokens_get_count(tokens) {
				if ec.line_tokens_get_standard_token_type(tokens, t) != .Other do continue
				from, to := ec.line_tokens_get_start_offset(tokens, t), min(ec.line_tokens_get_end_offset(tokens, t), len(units))
				for i := from; i < to; {
					if !is_word(units[i]) {
						i += 1
						continue
					}
					start := i
					for i < to && is_word(units[i]) do i += 1
					if units[start] >= '0' && units[start] <= '9' do continue
					// Not what is behind the cursor of the program
					if n == at.line_number && start + 1 >= at.column && s.range != nil do continue
					name := base.utf16_to_string(string16(units[start:i]), context.temp_allocator)
					value, known := values[name]
					if !known do continue
					l := lines[n]
					if l == nil {
						l = new(Line, context.temp_allocator)
						l.names.allocator, l.values.allocator = context.temp_allocator, context.temp_allocator
						lines[n] = l
					}
					// The narrower scope came first
					if contains_string(l.names[:], name) do continue
					append(&l.names, name)
					append(&l.values, value)
					count += 1
				}
			}
		}
		if count > 5000 do break
	}
	info := eb.code_editor_get_layout_info(e.editor)
	font := eb.code_editor_get_options(e.editor).font_info.typical_halfwidth_character_width
	limit := clamp(int(f64(info.width - 50) / max(font, 1)), 20, 1000)
	list := make([dynamic]ec.Model_Delta_Decoration, context.temp_allocator)
	space := ec.Injected_Text_Options{content = "\u00a0", cursor_stops = .None}
	spacer := ec.model_decoration_options_create_dynamic({description = "debug-inline-value-decoration-spacer", after = &space, show_if_collapsed = true})
	defer ec.model_decoration_options_release(spacer)
	for n, l in lines {
		b := strings.builder_make(context.temp_allocator)
		whole := strings.builder_make(context.temp_allocator)
		for name, i in l.names {
			if i > 0 {
				strings.write_string(&b, ", ")
				strings.write_string(&whole, ",\n")
			}
			fmt.sbprintf(&b, "%s = %s", name, clipped(l.values[i], limit * 4))
			fmt.sbprintf(&whole, "%s = %s", name, clipped(l.values[i], 4000))
		}
		units := make([dynamic]u16, context.temp_allocator)
		append(&units, ..transmute([]u16)text16(strings.to_string(b)))
		cut := len(units) > limit
		if cut {
			resize(&units, limit)
			if last := units[limit - 1]; last >= 0xd800 && last < 0xdc00 do pop(&units)
		}
		for &c in units do if c == ' ' || c == '\t' || c == '\n' || c == '\r' || (c < 0x20) do c = 0xa0
		if cut do append(&units, '.', '.', '.')
		text := ec.Injected_Text_Options{content = string16(units[:]), inline_class_name = "debug-inline-value", inline_class_name_affects_letter_spacing = true, cursor_stops = .None}
		hover := [?]base.Markdown_String{code_message(strings.to_string(whole))}
		o := ec.model_decoration_options_create_dynamic({description = "debug-inline-value-decoration", after = &text, show_if_collapsed = true, hover_message = hover[:]})
		end := ec.text_model_get_line_max_column(model, n)
		append(&list, ec.Model_Delta_Decoration{{n, end, n, end}, spacer}, ec.Model_Delta_Decoration{{n, end, n, end}, o})
	}
	// With word wrap, longer lines would move the text under the cursor
	top := 0.0
	position, keep := eb.code_editor_get_position(e.editor).?
	keep = keep && eb.code_editor_get_layout_info(e.editor).is_viewport_wrapping
	if keep {
		seen := false
		for r in eb.code_editor_get_visible_ranges(e.editor, context.temp_allocator) do if ec.range_contains_position(r, position) do seen = true
		keep = seen
	}
	if keep do top = eb.code_editor_get_top_for_position(e.editor, position.line_number, position.column)
	e.busy = true
	eb.editor_decorations_collection_set(&e.values, list[:])
	e.busy = false
	for item in list do if item.options != spacer do ec.model_decoration_options_release(item.options)
	if keep {
		now := eb.code_editor_get_top_for_position(e.editor, position.line_number, position.column)
		if now != top do eb.code_editor_set_scroll_top(e.editor, eb.code_editor_get_scroll_top(e.editor) - (top - now), .Immediate)
	}
}

// ---- Exceptions

@(private)
Exception_Widget :: struct {
	using zone: editor_contrib.Zone_Widget, // first field
	e:          ^Editor_Debug,
	frame:      Handle,
	folder:     string, // uri of the workspace folder, for links; owned
	id, description, stack: string, // owned
	store:      base.Disposable_Store,
	timer:      base.Timer,
	closed:     bool,
}

// Asks the adapter about the exception that stopped a thread, once.
@(private = "file")
exception_load :: proc(t: ^Thread) {
	if t.exception != nil do return
	info := wb.sh_new(Exception_Info)
	info.description = wb.sh_clone(clipped(t.details.text, 20_000))
	t.exception = info
	if !t.session.caps.supports_exception_info_request do return
	Wait :: struct {
		t:      Handle,
		serial: int,
	}
	wait := wb.sh_new(Wait)
	wait^ = {t.handle, t.details.serial}
	info.loading = true
	ask(t.session, dap.EXCEPTION_INFO, dap.Exception_Info_Arguments{thread_id = t.id}, wait, proc(data: rawptr, body: ^dap.Exception_Info_Response_Body, err: base.Error) {
		wait := (^Wait)(data)^
		free(data, heap())
		t := get_thread(wait.t)
		if t == nil || t.exception == nil || t.details.serial != wait.serial do return
		info := t.exception
		info.loading = false
		if err == nil {
			wb.sh_assign(&info.id, clipped(body.exception_id, 1000))
			wb.sh_assign(&info.description, clipped(body.description, 20_000))
			if details, ok := body.details.?; ok {
				wb.sh_assign(&info.stack, clipped(details.stack_trace, 50_000))
				wb.sh_assign(&info.type_name, clipped(details.type_name, 1000))
				if info.description == "" do wb.sh_assign(&info.description, clipped(details.message, 20_000))
			}
		}
		for e in t.session.d.editors do exception_update(e)
	})
}

@(private = "file")
exception_update :: proc(e: ^Editor_Debug) {
	f := editor_frame(e)
	thrown: ^Frame
	if f != nil && f.thread.stopped && f.thread.details.reason == "exception" {
		// The first frame that the user knows is the one that threw
		for other in f.thread.frames do if frame_source_available(other) && !frame_is_deemphasized(other) {
			thrown = other
			break
		}
	}
	if thrown == nil || thrown != f || e.exception_closed == f.handle {
		exception_widget_close(e)
		return
	}
	exception_load(f.thread)
	if f.thread.exception.loading do return
	if e.exception != nil && e.exception.frame == f.handle do return
	exception_widget_close(e)
	exception_widget_show(e, f)
}

@(private)
exception_widget_close :: proc(e: ^Editor_Debug, by_user := false) {
	if e.exception == nil do return
	if by_user do e.exception_closed = e.exception.frame
	focused := editor_contrib.zone_widget_has_focus(e.exception)
	editor_contrib.zone_widget_dispose(e.exception)
	if by_user || focused do eb.code_editor_focus(e.editor)
}

@(private = "file")
exception_widget_show :: proc(e: ^Editor_Debug, f: ^Frame) {
	v := wb.sh_new(Exception_Widget)
	info := f.thread.exception
	v.e, v.frame = e, f.handle
	v.folder = wb.sh_clone(f.thread.session.folder)
	v.id, v.description, v.stack = wb.sh_clone(info.id), wb.sh_clone(info.description), wb.sh_clone(info.stack)
	v.store.items.allocator = heap()
	v.methods.fill_container = exception_fill
	v.methods.do_layout = proc(zone: ^editor_contrib.Zone_Widget, _, _: f64) {}
	v.methods.dispose = exception_dispose
	color: editor_contrib.Zone_Widget_Color = "var(--vscode-debugExceptionWidget-border)"
	editor_contrib.zone_widget_init(v, e.editor, {show_frame = true, show_arrow = true, frame_width = 1, is_accessible = true, class_name = "exception-widget-container", frame_color = color, arrow_color = color})
	e.exception = v
	editor_contrib.zone_widget_create(v)
	line := clamp(f.range.start_line_number, 1, ec.text_model_get_line_count(eb.code_editor_get_model(e.editor)))
	editor_contrib.zone_widget_show_position(v, {line, max(f.range.start_column, 1)}, 3)
	base.store_add(&v.store, base.subscribe(&e.editor.on_did_layout_change, v, proc(data: rawptr, _: ec.Editor_Layout_Info) {exception_fit_later((^Exception_Widget)(data))}))
	put(e.d, .Exception_Widget_Visible, true)
	exception_fit_later(v)
	dom.announce(e.d.w.doc, one_line(exception_title(v), 500))
}

@(private = "file")
exception_dispose :: proc(zone: ^editor_contrib.Zone_Widget) {
	v := (^Exception_Widget)(zone)
	if v.closed do return
	v.closed = true
	v.e.exception = nil
	put(v.e.d, .Exception_Widget_Visible, false)
	wb.sh_clear_timer(&v.timer)
	base.store_destroy(&v.store)
	for s in ([?]string{v.id, v.description, v.stack, v.folder}) do wb.sh_drop(s)
	editor_contrib.zone_widget_dispose_base(v)
}

@(private = "file")
exception_fit_later :: proc(v: ^Exception_Widget) {
	wb.sh_clear_timer(&v.timer)
	v.timer = base.set_timeout(50, v, proc(data: rawptr) {
		v := (^Exception_Widget)(data)
		v.timer = {}
		if v.container == nil do return
		// As high as its text
		dom.style_set(v.container, .Height, "auto")
		line := max(eb.code_editor_get_options(v.e.editor).line_height, 1)
		editor_contrib.zone_widget_relayout(v, math.ceil((dom.get_bounding_client_rect(v.container).h + math.round(line / 3)) / line))
	})
}

@(private = "file")
exception_title :: proc(v: ^Exception_Widget) -> string {
	return fmt.tprintf("Exception has occurred: %s", v.id) if v.id != "" else "Exception has occurred."
}

@(private = "file")
exception_fill :: proc(zone: ^editor_contrib.Zone_Widget, container: ^dom.Element) {
	v := (^Exception_Widget)(zone)
	editor_contrib.zone_widget_set_css_class(v, "exception-widget")
	font := eb.code_editor_get_options(v.e.editor).font_info
	dom.style_set_px(container, .Font_Size, font.font_size)
	dom.style_set_px(container, .Line_Height, f64(font.line_height))
	dom.set_attribute(container, "tabindex", "0")
	title := wb.sh_append(container, "title")
	wb.sh_icon(title, {id = "error"})
	dom.set_text_utf8(wb.sh_append(title, "label"), one_line(exception_title(v), 1000))
	buttons := wb.sh_append(title, "actions")
	button :: proc(v: ^Exception_Widget, parent: ^dom.Element, icon, label: string, call: proc(data: rawptr, event: ^dom.Event)) {
		el := wb.sh_append(parent, fmt.tprintf("exception-action %s", icon_class(icon)), "a")
		dom.set_attribute(el, "role", "button")
		dom.set_attribute(el, "tabindex", "0")
		dom.set_attribute(el, "aria-label", label)
		dom.set_attribute(el, "title", label)
		wb.sh_listen(&v.store, el, .Click, v, call)
	}
	button(v, buttons, "copy", "Copy", proc(data: rawptr, _: ^dom.Event) {
		v := (^Exception_Widget)(data)
		parts := make([dynamic]string, context.temp_allocator)
		append(&parts, exception_title(v))
		if v.description != "" do append(&parts, v.description)
		if v.stack != "" do append(&parts, v.stack)
		copy_text(v.e.d.w, strings.join(parts[:], "\n", context.temp_allocator))
	})
	button(v, buttons, "close", "Close", proc(data: rawptr, _: ^dom.Event) {
		v := (^Exception_Widget)(data)
		base.set_timeout(0, to_data(v.frame), proc(data: rawptr) {
			f := get_frame(to_handle(data))
			if f == nil do return
			for e in f.thread.session.d.editors do if e.exception != nil && e.exception.frame == f.handle do exception_widget_close(e, true)
		})
	})
	if v.description != "" do dom.set_text_utf8(wb.sh_append(container, "description"), v.description)
	if v.stack != "" {
		stack := wb.sh_append(container, "stack-trace")
		links_append(stack, v.stack)
		wb.sh_listen(&v.store, stack, .Click, v, proc(data: rawptr, event: ^dom.Event) {
			v := (^Exception_Widget)(data)
			w := v.e.d.w
			folder: ^platform.Workspace_Folder
			for f in w.workspace.folders do if uri_key(f.uri) == v.folder do folder = f
			link_clicked(w, folder, event)
		})
	}
}

