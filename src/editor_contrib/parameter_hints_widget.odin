// Ported from vscode/src/vs/editor/contrib/parameterHints/browser/parameterHintsWidget.ts (MIT)
package editor_contrib

import "base:runtime"
import "core:fmt"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"

@(private = "file")
next_icon, previous_icon: base.Theme_Icon

// Called by register_parameter_hints.
@(private)
parameter_hints_widget_register :: proc() {
	next_icon = platform.register_icon("parameter-hints-next", base.CODICON_CHEVRON_DOWN, "Icon for show next parameter hint.")
	previous_icon = platform.register_icon("parameter-hints-previous", base.CODICON_CHEVRON_UP, "Icon for show previous parameter hint.")
	platform.register_color("editorHoverWidget.highlightForeground", platform.LIST_HIGHLIGHT_FOREGROUND, "Foreground color of the active item in the parameter hint.")
}

Parameter_Hints_Widget :: struct {
	editor:           ^eb.Code_Editor,
	model:            ^Parameter_Hints_Model,
	element:          ^dom.Element,
	wrapper:          ^dom.Element,
	signature:        ^dom.Element,
	docs:             ^dom.Element,
	overloads:        ^dom.Element,
	scrollbar:        ^ui.Dom_Scrollable_Element,
	content_widget:   eb.Content_Widget,
	rendered:         [dynamic]^pui.Rendered_Markdown,
	visible:          bool,
	visible_timer:    base.Timer,
	announced_label:  Maybe(string), // owned
	key_visible:      platform.Context_Key,
	key_multiple:     platform.Context_Key,
	disposables:      base.Disposable_Store,
}

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

parameter_hints_widget_create :: proc(editor: ^eb.Code_Editor, model: ^Parameter_Hints_Model) -> ^Parameter_Hints_Widget {
	w := new(Parameter_Hints_Widget, heap())
	w.editor, w.model = editor, model
	w.rendered.allocator = heap()
	w.disposables.items.allocator = heap()
	w.key_visible = platform.raw_context_key_bind_to(PARAMETER_HINTS_VISIBLE, editor.context_key_service)
	w.key_multiple = platform.raw_context_key_bind_to(PARAMETER_HINTS_MULTIPLE_SIGNATURES, editor.context_key_service)

	doc := editor.dom_element.doc
	w.element = dom.node_retain(ui.emmet(doc, ".editor-widget.parameter-hints-widget"))
	w.wrapper = ui.append_emmet(w.element, ".phwrapper", {"tabindex", "-1"})
	controls := ui.append_emmet(w.wrapper, ".controls")
	button :: proc(icon: base.Theme_Icon) -> string {
		return strings.concatenate({".button", base.theme_icon_as_css_selector(icon, context.temp_allocator)}, context.temp_allocator)
	}
	previous := ui.append_emmet(controls, button(previous_icon))
	w.overloads = ui.append_emmet(controls, ".overloads")
	next := ui.append_emmet(controls, button(next_icon))
	dom.add_listener(previous, .Click, w, proc(data: rawptr, e: ^dom.Event) {
		dom.prevent_default(e)
		dom.stop_propagation(e)
		parameter_hints_widget_previous(cast(^Parameter_Hints_Widget)data)
	})
	dom.add_listener(next, .Click, w, proc(data: rawptr, e: ^dom.Event) {
		dom.prevent_default(e)
		dom.stop_propagation(e)
		parameter_hints_widget_next(cast(^Parameter_Hints_Widget)data)
	})

	body := ui.emmet(doc, ".body")
	w.scrollbar = ui.dom_scrollable_element_create(body, {always_consume_mouse_wheel = true})
	dom.append_child(w.wrapper, ui.dom_scrollable_element_get_dom_node(w.scrollbar))
	w.signature = ui.append_emmet(body, ".signature")
	w.docs = ui.append_emmet(body, ".docs")
	dom.style_set(w.element, .User_Select, "text")

	w.content_widget = {
		data = w,
		allow_editor_overflow = true,
		get_id = proc(_: rawptr) -> string {return "editor.widget.parameterHintsWidget"},
		get_dom_node = proc(data: rawptr) -> ^dom.Element {return (cast(^Parameter_Hints_Widget)data).element},
		get_position = proc(data: rawptr) -> Maybe(eb.Content_Widget_Position) {
			w := cast(^Parameter_Hints_Widget)data
			if !w.visible do return nil
			@(static, rodata) preference := [2]eb.Content_Widget_Position_Preference{.Above, .Below}
			return eb.Content_Widget_Position{position = eb.code_editor_get_position(w.editor), preference = preference[:]}
		},
	}
	eb.code_editor_add_content_widget(editor, &w.content_widget)

	base.store_add(&w.disposables, base.subscribe(&editor.on_did_change_cursor_selection, w, proc(data: rawptr, _: ec.Cursor_Selection_Changed_Event) {
		w := cast(^Parameter_Hints_Widget)data
		if w.visible do eb.code_editor_layout_content_widget(w.editor, &w.content_widget)
	}))
	update_font(w)
	base.store_add(&w.disposables, base.subscribe(&editor.on_did_change_configuration, w, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		if e.values[.Font_Info] do update_font(cast(^Parameter_Hints_Widget)data)
	}))
	base.store_add(&w.disposables, base.subscribe(&editor.on_did_layout_change, w, proc(data: rawptr, _: ec.Editor_Layout_Info) {
		update_max_height(cast(^Parameter_Hints_Widget)data)
	}))
	update_max_height(w)
	return w
}

parameter_hints_widget_destroy :: proc(w: ^Parameter_Hints_Widget) {
	base.clear_timeout(w.visible_timer)
	base.store_destroy(&w.disposables)
	clear_rendered(w)
	delete(w.rendered)
	eb.code_editor_remove_content_widget(w.editor, &w.content_widget)
	ui.dom_scrollable_element_destroy(w.scrollbar)
	dom.node_release(w.element)
	if label, ok := w.announced_label.?; ok do delete(label, heap())
	free(w, heap())
}

@(private = "file")
update_font :: proc(w: ^Parameter_Hints_Widget) {
	font_info := &eb.code_editor_get_options(w.editor).font_info
	dom.style_set_px(w.element, .Font_Size, font_info.font_size)
	dom.style_set(w.element, .Line_Height, fmt.tprintf("%v", f64(font_info.line_height) / font_info.font_size))
	dom.style_set_property(w.element, "--vscode-parameterHintsWidget-editorFontFamily", font_info.font_family)
	dom.style_set_property(w.element, "--vscode-parameterHintsWidget-editorFontFamilyDefault", ec.EDITOR_FONT_DEFAULT_FAMILY)
}

@(private = "file")
update_max_height :: proc(w: ^Parameter_Hints_Widget) {
	height := max(f64(eb.code_editor_get_layout_info(w.editor).height) / 4, 250)
	dom.style_set_px(w.element, .Max_Height, height)
	dom.style_set_px(w.wrapper, .Max_Height, height)
}

@(private = "file")
clear_rendered :: proc(w: ^Parameter_Hints_Widget) {
	for r in w.rendered do pui.rendered_markdown_destroy(r)
	clear(&w.rendered)
}

parameter_hints_widget_show :: proc(w: ^Parameter_Hints_Widget) {
	if w.visible do return
	platform.context_key_set(w.key_visible, true)
	w.visible = true
	base.clear_timeout(w.visible_timer)
	w.visible_timer = base.set_timeout(100, w, proc(data: rawptr) {
		w := cast(^Parameter_Hints_Widget)data
		w.visible_timer = 0
		dom.add_class(w.element, "visible")
	})
	eb.code_editor_layout_content_widget(w.editor, &w.content_widget)
}

parameter_hints_widget_hide :: proc(w: ^Parameter_Hints_Widget) {
	// The elements of the rendered Markdown go with it.
	dom.clear_children(w.docs)
	clear_rendered(w)
	if !w.visible do return
	platform.context_key_reset(w.key_visible)
	w.visible = false
	if label, ok := w.announced_label.?; ok do delete(label, heap())
	w.announced_label = nil
	base.clear_timeout(w.visible_timer)
	w.visible_timer = 0
	dom.remove_class(w.element, "visible")
	eb.code_editor_layout_content_widget(w.editor, &w.content_widget)
}

@(private = "file")
render_markdown_docs :: proc(w: ^Parameter_Hints_Widget, markdown: base.Markdown_String) -> ^dom.Element {
	rendered := pui.render_markdown(w.editor.services, w.element.doc, markdown, suggest_markdown_options(w.editor))
	append(&w.rendered, rendered)
	dom.add_class(rendered.view.element, "markdown-docs")
	return rendered.view.element
}

parameter_hints_widget_render :: proc(w: ^Parameter_Hints_Widget, hints: ^ec.Signature_Help) {
	dom.clear_children(w.signature)
	dom.clear_children(w.docs)
	clear_rendered(w)

	multiple := len(hints.signatures) > 1
	dom.toggle_class(w.element, "multiple", multiple)
	platform.context_key_set(w.key_multiple, multiple)
	if hints.active_signature < 0 || hints.active_signature >= len(hints.signatures) do return
	signature := &hints.signatures[hints.active_signature]

	code := ui.append_emmet(w.signature, ".code")
	active_index := signature.active_parameter.? or_else hints.active_parameter
	active: ^ec.Parameter_Information
	if active_index >= 0 && active_index < len(signature.parameters) do active = &signature.parameters[active_index]

	if len(signature.parameters) == 0 {
		dom.set_text(ui.append_emmet(code, "span"), signature.label)
	} else {
		start, end := parameter_label_offsets(signature.label, active)
		dom.set_text(ui.append_emmet(code, "span"), signature.label[:start])
		dom.set_text(ui.append_emmet(code, "span.parameter.active"), signature.label[start:end])
		dom.set_text(ui.append_emmet(code, "span"), signature.label[end:])
	}

	if active != nil && suggest_has_documentation(active.documentation) {
		documentation := ui.append_emmet(ui.append_emmet(w.docs, "p"), "span.documentation")
		switch d in active.documentation {
		case string: dom.set_text_utf8(documentation, d)
		case base.Markdown_String: dom.append_child(documentation, render_markdown_docs(w, d))
		}
	}
	switch d in signature.documentation {
	case string: dom.set_text_utf8(ui.append_emmet(w.docs, "p"), d)
	case base.Markdown_String: dom.append_child(w.docs, render_markdown_docs(w, d))
	}

	has_docs := active != nil && documentation_text(active.documentation) != "" || documentation_text(signature.documentation) != ""
	dom.toggle_class(w.signature, "has-docs", has_docs)
	dom.toggle_class(w.docs, "empty", !has_docs)

	digits := len(fmt.tprint(len(hints.signatures)))
	dom.set_text_utf8(w.overloads, fmt.tprintf("%0*d/%d", digits, hints.active_signature + 1, len(hints.signatures)))

	if active != nil {
		start, end := 0, 0
		label: string16
		switch l in active.label {
		case string16: label = l
		case [2]int:
			start, end = parameter_label_offsets(signature.label, active)
			label = signature.label[start:end]
		}
		announce := base.utf16_to_string(label, context.temp_allocator)
		if text := documentation_text(active.documentation); text != "" do announce = fmt.tprintf("%s, %s", announce, text)
		if text := documentation_text(signature.documentation); text != "" do announce = fmt.tprintf("%s, %s", announce, text)

		// This is called on every user type while parameter hints are visible. We do not want to spam the user with same announcements, so
		// we only announce if the current parameter changed.
		if previous, ok := w.announced_label.?; !ok || previous != announce {
			ui.aria_alert(fmt.tprintf("%s, hint", announce))
			if ok do delete(previous, heap())
			w.announced_label = strings.clone(announce, heap())
		}
	}

	eb.code_editor_layout_content_widget(w.editor, &w.content_widget)
	ui.dom_scrollable_element_scan_dom_node(w.scrollbar)
}

@(private = "file")
documentation_text :: proc(documentation: ec.Documentation) -> string {
	switch d in documentation {
	case string: return d
	case base.Markdown_String: return d.value
	}
	return ""
}

// Where the parameter is in the label of the signature: 0, 0 if it is not found.
@(private = "file")
parameter_label_offsets :: proc(signature: string16, parameter: ^ec.Parameter_Information) -> (start, end: int) {
	if parameter == nil do return
	label: string16
	switch l in parameter.label {
	case [2]int:
		start = clamp(l[0], 0, len(signature))
		return start, clamp(l[1], start, len(signature))
	case string16: label = l
	}
	if len(label) == 0 do return

	// /(\W|^)label(?=\W|$)/
	is_word :: proc(c: u16) -> bool {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_': return true
		}
		return false
	}
	matches :: proc(signature, label: string16, at: int) -> bool {
		if at + len(label) > len(signature) || signature[at:at + len(label)] != label do return false
		if at > 0 && is_word(signature[at - 1]) do return false
		return at + len(label) == len(signature) || !is_word(signature[at + len(label)])
	}
	if matches(signature, label, 1) do return 1, 1 + len(label) // the character before is tried before the start of the text
	for at in 0 ..= len(signature) - len(label) do if matches(signature, label, at) do return at, at + len(label)
	return
}

parameter_hints_widget_next :: proc(w: ^Parameter_Hints_Widget) {
	eb.code_editor_focus(w.editor)
	parameter_hints_model_next(w.model)
}

parameter_hints_widget_previous :: proc(w: ^Parameter_Hints_Widget) {
	eb.code_editor_focus(w.editor)
	parameter_hints_model_previous(w.model)
}
