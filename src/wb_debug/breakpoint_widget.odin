// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/browser/breakpointWidget.ts (MIT).
// The widget below a line that edits the condition, hit count or message of a breakpoint, or the breakpoint that must be hit before.
package wb_debug

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:editor_contrib"
import "hc:platform"
import "hc:platform_ui"
import wb "hc:workbench"

@(private)
Widget_Context :: enum u8 {
	Condition,
	Hit_Count,
	Log_Message,
	Trigger,
}

@(private)
Breakpoint_Widget :: struct {
	using zone:   editor_contrib.Zone_Widget, // first field
	e:            ^Editor_Debug,
	line, column: int, // column 0 = the whole line
	breakpoint:   string, // id; owned, "" = a new one
	what:         Widget_Context,
	texts:        [Widget_Context]string, // owned; what was typed
	mode:         string, // owned
	triggers:     [dynamic]string, // ids of the breakpoints in the select box; owned
	trigger:      string, // owned
	kinds:        ^base_ui.Select_Box,
	modes:        ^base_ui.Select_Box,
	others:       ^base_ui.Select_Box,
	button:       ^base_ui.Button,
	input:        ^Code_Input,
	input_box, trigger_box: ^dom.Element, // in `container`
	width:        f64,
	focus_timer:  base.Timer,
	store:        base.Disposable_Store,
	closed:       bool,
}

@(private = "file")
KINDS := [Widget_Context]base_ui.Select_Option_Item{.Condition = {text = "Expression"}, .Hit_Count = {text = "Hit Count"}, .Log_Message = {text = "Log Message"}, .Trigger = {text = "Wait for Breakpoint"}}
@(private = "file")
PLACEHOLDERS := [Widget_Context]string {
	.Condition   = "Break when expression evaluates to true. 'Enter' to accept, 'Escape' to cancel.",
	.Hit_Count   = "Break when hit count condition is met. 'Enter' to accept, 'Escape' to cancel.",
	.Log_Message = "Message to log when breakpoint is hit. Expressions within {} are interpolated. 'Enter' to accept, 'Escape' to cancel.",
	.Trigger     = "",
}

// Without `what`: that which the breakpoint has.
@(private)
breakpoint_widget_show :: proc(e: ^Editor_Debug, line, column: int, what: Maybe(Widget_Context) = nil) {
	d := e.d
	model := eb.code_editor_get_model(e.editor)
	if model == nil do return
	breakpoint_widget_close(e, false)
	b: ^Breakpoint
	for other in breakpoints_at(d, uri_key(model.uri), line) do if b == nil && other.column == column do b = other
	v := wb.sh_new(Breakpoint_Widget)
	v.e, v.line, v.column = e, line, column
	v.triggers.allocator, v.store.items.allocator = heap(), heap()
	if b != nil {
		v.breakpoint, v.mode, v.trigger = wb.sh_clone(b.id), wb.sh_clone(b.mode), wb.sh_clone(b.triggered_by)
		v.texts = {.Condition = wb.sh_clone(b.condition), .Hit_Count = wb.sh_clone(b.hit_condition), .Log_Message = wb.sh_clone(b.log_message), .Trigger = ""}
		if b.condition == "" {
			if b.hit_condition != "" do v.what = .Hit_Count
			else if b.log_message != "" do v.what = .Log_Message
			else if b.triggered_by != "" do v.what = .Trigger
		}
	}
	if chosen, ok := what.?; ok do v.what = chosen
	v.methods.fill_container = fill
	v.methods.do_layout = proc(zone: ^editor_contrib.Zone_Widget, _, width: f64) {
		v := (^Breakpoint_Widget)(zone)
		v.width = width
		input_layout(v)
	}
	v.methods.on_width = proc(zone: ^editor_contrib.Zone_Widget, width: f64) {
		v := (^Breakpoint_Widget)(zone)
		v.width = width
		input_layout(v)
	}
	v.methods.dispose = dispose
	editor_contrib.zone_widget_init(v, e.editor, {show_frame = true, show_arrow = false, frame_width = 1, is_accessible = true})
	e.widget = v
	editor_contrib.zone_widget_create(v)
	editor_contrib.zone_widget_show_position(v, {line, 1}, 2)
	put(d, .Breakpoint_Widget_Visible, true)
	fit(v)
	v.focus_timer = base.set_timeout(50, v, proc(data: rawptr) {
		v := (^Breakpoint_Widget)(data)
		v.focus_timer = {}
		focus_input(v)
	})
}

@(private)
breakpoint_widget_close :: proc(e: ^Editor_Debug, focus_editor := true) {
	if e.widget == nil do return
	editor_contrib.zone_widget_dispose(e.widget)
	if focus_editor do eb.code_editor_focus(e.editor)
}

@(private = "file")
dispose :: proc(zone: ^editor_contrib.Zone_Widget) {
	v := (^Breakpoint_Widget)(zone)
	if v.closed do return
	v.closed = true
	v.e.widget = nil
	put(v.e.d, .Breakpoint_Widget_Visible, false)
	wb.sh_clear_timer(&v.focus_timer)
	base.store_destroy(&v.store)
	code_input_destroy(v.input)
	for box in ([?]^base_ui.Select_Box{v.kinds, v.modes, v.others}) do if box != nil do base_ui.select_box_destroy(box)
	if v.button != nil do base_ui.button_destroy(v.button)
	for text in v.texts do wb.sh_drop(text)
	for id in v.triggers do wb.sh_drop(id)
	delete(v.triggers)
	wb.sh_drop(v.breakpoint)
	wb.sh_drop(v.mode)
	wb.sh_drop(v.trigger)
	editor_contrib.zone_widget_dispose_base(v)
}

@(private = "file")
select_box :: proc(v: ^Breakpoint_Widget, parent: ^dom.Element, options: []base_ui.Select_Option_Item, selected: int, label: string) -> ^base_ui.Select_Box {
	w := v.e.d.w
	box := base_ui.select_box_create(w.doc, options, selected, platform_ui.context_view_provider(w.services), platform_ui.DEFAULT_SELECT_BOX_STYLES, {aria_label = label})
	base_ui.select_box_render(box, parent)
	return box
}

@(private = "file")
fill :: proc(zone: ^editor_contrib.Zone_Widget, container: ^dom.Element) {
	v := (^Breakpoint_Widget)(zone)
	d := v.e.d
	editor_contrib.zone_widget_set_css_class(v, "breakpoint-widget")
	kinds := KINDS
	v.kinds = select_box(v, wb.sh_append(container, "breakpoint-select-container"), slice.enumerated_array(&kinds), int(v.what), "Breakpoint Type")
	base.store_add(&v.store, base_ui.select_box_on_did_select(v.kinds, v, proc(data: rawptr, event: base_ui.Select_Data) {
		v := (^Breakpoint_Widget)(data)
		remember(v)
		v.what = Widget_Context(clamp(event.index, 0, 3))
		show_what(v)
		focus_input(v)
	}))
	modes := modes_for(d, .Source)
	if len(modes) > 1 {
		options := make([]base_ui.Select_Option_Item, len(modes) + 1, context.temp_allocator)
		options[0] = {text = "Mode", is_disabled = true}
		selected := 0
		for m, i in modes {
			options[i + 1] = {text = one_line(m.label, 200), description = clipped(m.description, 500)}
			if m.mode == v.mode do selected = i + 1
		}
		v.modes = select_box(v, wb.sh_append(container, "select-mode-container"), options, selected, "Mode")
		base.store_add(&v.store, base_ui.select_box_on_did_select(v.modes, v, proc(data: rawptr, event: base_ui.Select_Data) {
			v := (^Breakpoint_Widget)(data)
			list := modes_for(v.e.d, .Source)
			if event.index > 0 && event.index <= len(list) do wb.sh_assign(&v.mode, list[event.index - 1].mode)
		}))
	}
	v.input_box = wb.sh_append(container, "breakpoint-input-container")
	v.input = code_input_create(d, v.input_box, v.e.editor.context_key_service, "Breakpoint condition", PLACEHOLDERS[v.what], 10, v, proc(data: rawptr) {fit((^Breakpoint_Widget)(data))})
	inside := platform.context_key_service_create_key(v.input.editor.context_key_service, KEYS[.In_Breakpoint_Widget].key, false)
	platform.context_key_set(inside, true)
	if model := eb.code_editor_get_model(v.e.editor); model != nil do v.input.uri = base.uri_clone(model.uri, heap())
	v.trigger_box = wb.sh_append(container, "select-breakpoint-container")
	triggers_fill(v)
	v.button = base_ui.button_create(v.trigger_box, {styles = platform_ui.DEFAULT_BUTTON_STYLES})
	base_ui.button_set_label(v.button, "OK")
	base.store_add(&v.store, base.subscribe(&v.button.on_did_click, v, proc(data: rawptr, _: ^dom.Event) {breakpoint_widget_accept((^Breakpoint_Widget)(data).e)}))
	// The select boxes do not see the commands of an editor
	wb.sh_listen(&v.store, container, .Key_Down, v, proc(data: rawptr, event: ^dom.Event) {
		v := (^Breakpoint_Widget)(data)
		if event.key != "Escape" || event.default_prevented || eb.code_editor_has_text_focus(v.input.editor) do return
		dom.prevent_default(event)
		dom.stop_propagation(event)
		breakpoint_widget_close(v.e)
	})
	base.store_add(&v.store, base.subscribe(&d.on_did_change, v, proc(data: rawptr, c: Change) {
		v := (^Breakpoint_Widget)(data)
		if .Breakpoints not_in c.kinds do return
		if v.breakpoint != "" && breakpoint_by_id(v.e.d, v.breakpoint) == nil {
			// Later: the caller may still walk over the listeners
			base.set_timeout(0, to_data(v.e.d.handle), proc(data: rawptr) {
				d := get_debug(to_handle(data))
				if d == nil do return
				for e in d.editors do if e.widget != nil && e.widget.breakpoint != "" && breakpoint_by_id(d, e.widget.breakpoint) == nil do breakpoint_widget_close(e, false)
			})
			return
		}
		triggers_fill(v)
	}))
	show_what(v)
}

// The breakpoints that this one can wait for.
@(private = "file")
triggers_fill :: proc(v: ^Breakpoint_Widget) {
	d := v.e.d
	for id in v.triggers do wb.sh_drop(id)
	clear(&v.triggers)
	options := make([dynamic]base_ui.Select_Option_Item, context.temp_allocator)
	append(&options, base_ui.Select_Option_Item{text = "None"})
	selected := 0
	for b in d.breakpoints do if b.kind == .Source && b.id != v.breakpoint && b.log_message == "" && !b.temporary {
		append(&v.triggers, wb.sh_clone(b.id))
		append(&options, base_ui.Select_Option_Item{text = fmt.tprintf("%s: %d", relative_label(d.w, b.uri), b.line), description = one_line(strings.trim_space(text_of_line(d, b.uri, b.line)), 200)})
		if b.id == v.trigger do selected = len(options) - 1
	}
	if selected == 0 && v.breakpoint == "" && v.trigger == "" && len(v.triggers) > 0 {
		selected = 1
		wb.sh_assign(&v.trigger, v.triggers[0])
	}
	if v.others != nil {
		base_ui.select_box_set_options(v.others, options[:], selected)
		return
	}
	v.others = select_box(v, wb.sh_append(v.trigger_box, "select-box-container"), options[:], selected, "Select breakpoint")
	base.store_add(&v.store, base_ui.select_box_on_did_select(v.others, v, proc(data: rawptr, event: base_ui.Select_Data) {
		v := (^Breakpoint_Widget)(data)
		wb.sh_assign(&v.trigger, v.triggers[event.index - 1] if event.index > 0 && event.index <= len(v.triggers) else "")
	}))
}

@(private = "file")
remember :: proc(v: ^Breakpoint_Widget) {
	if v.what != .Trigger do wb.sh_assign(&v.texts[v.what], code_input_text(v.input))
}

@(private = "file")
show_what :: proc(v: ^Breakpoint_Widget) {
	wb.sh_show(v.input_box, v.what != .Trigger)
	wb.sh_show(v.trigger_box, v.what == .Trigger)
	if v.what == .Trigger do return
	// A message is text, the others are of the language of the program
	model := eb.code_editor_get_model(v.e.editor)
	language := ec.text_model_get_language_id(model) if model != nil && v.what != .Log_Message else "plaintext"
	ec.text_model_set_language(v.input.model, language)
	code_input_set_placeholder(v.input, PLACEHOLDERS[v.what])
	code_input_set_text(v.input, v.texts[v.what])
	v.input.completes = v.what != .Hit_Count
}

@(private = "file")
focus_input :: proc(v: ^Breakpoint_Widget) {
	if v.what != .Trigger do code_input_focus(v.input)
	else if v.others != nil do base_ui.select_box_focus(v.others)
}

@(private = "file")
input_layout :: proc(v: ^Breakpoint_Widget) -> f64 {
	if v.input == nil do return 0
	side := 110.0 + (120.0 if v.modes != nil else 0.0)
	return code_input_layout(v.input, max(v.width - side - 20, 50))
}

// As many lines as the text has, and one more.
@(private = "file")
fit :: proc(v: ^Breakpoint_Widget) {
	if v.closed || v.input == nil || v.width <= 0 do return
	line := eb.code_editor_get_options(v.e.editor).line_height
	editor_contrib.zone_widget_relayout(v, math.ceil(input_layout(v) / max(line, 1)) + 1)
}

@(private)
breakpoint_widget_accept :: proc(e: ^Editor_Debug) {
	v := e.widget
	if v == nil do return
	d := e.d
	remember(v)
	model := eb.code_editor_get_model(e.editor)
	b := breakpoint_by_id(d, v.breakpoint)
	data := Breakpoint_Data{line = v.line, column = v.column}
	mode_label := ""
	for m in modes_for(d, .Source) do if m.mode == v.mode do mode_label = m.label
	data.mode, data.mode_label = strings.clone(v.mode, context.temp_allocator), mode_label
	if v.what == .Trigger {
		data.triggered_by = strings.clone(v.trigger, context.temp_allocator)
		if b != nil do data.condition, data.hit_condition, data.log_message = strings.clone(b.condition, context.temp_allocator), strings.clone(b.hit_condition, context.temp_allocator), strings.clone(b.log_message, context.temp_allocator)
	} else {
		data.condition = strings.clone(strings.trim_space(v.texts[.Condition]), context.temp_allocator)
		data.hit_condition = strings.clone(strings.trim_space(v.texts[.Hit_Count]), context.temp_allocator)
		data.log_message = strings.clone(v.texts[.Log_Message], context.temp_allocator)
	}
	breakpoint_widget_close(e)
	if b != nil {
		// The text may have moved below the widget
		data.line, data.column = b.line, b.column
		breakpoint_update(d, b, data)
	} else if model != nil do breakpoint_add(d, model.uri, data)
}
