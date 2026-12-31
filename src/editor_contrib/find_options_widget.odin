// Ported from vscode/src/vs/editor/contrib/find/browser/{findOptionsWidget.ts,findOptionsWidget.css} (MIT)
package editor_contrib

import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import "hc:platform"
import pui "hc:platform_ui"

@(private = "file")
CSS :: `
.monaco-editor .findOptionsWidget {
	background-color: var(--vscode-editorWidget-background);
	color: var(--vscode-editorWidget-foreground);
	box-shadow: var(--vscode-shadow-lg);
	border: 2px solid var(--vscode-contrastBorder);
}
`
@(init, private = "file")
register_css :: proc "contextless" () {ui.register_widget_css("editor-contrib-find-options", CSS)}

// Shows the search options for two seconds when they change while the find widget is closed. Must not move.
@(private)
Find_Options_Widget :: struct {
	editor:         ^eb.Code_Editor,
	state:          ^Find_Replace_State,
	overlay:        eb.Overlay_Widget,
	dom_node:       ^dom.Element, // retained
	case_sensitive: ^ui.Toggle,
	whole_words:    ^ui.Toggle,
	regex:          ^ui.Toggle,
	hide_soon:      base.Run_Once_Scheduler,
	is_visible:     bool,
	store:          base.Disposable_Store,
}

@(private)
find_options_widget_create :: proc(editor: ^eb.Code_Editor, state: ^Find_Replace_State) -> ^Find_Options_Widget {
	w := new(Find_Options_Widget, editing_heap())
	w.editor, w.state = editor, state
	w.store.items.allocator = editing_heap()
	base.run_once_scheduler_init(&w.hide_soon, w, proc(data: rawptr) {
		w := cast(^Find_Options_Widget)data
		w.is_visible = false
		dom.style_set(w.dom_node, .Display, "none")
	}, 2000)

	doc := editor.dom_element.doc
	w.dom_node = dom.node_retain(dom.create_element(doc, "div"))
	dom.set_class_name(w.dom_node, "findOptionsWidget")
	dom.style_set(w.dom_node, .Display, "none")
	dom.style_set_px(w.dom_node, .Top, 10)
	dom.style_set(w.dom_node, .Z_Index, "12")
	dom.set_attribute(w.dom_node, "role", "presentation")
	dom.set_attribute(w.dom_node, "aria-hidden", "true")

	options_for :: proc(editor: ^eb.Code_Editor, id: string, is_checked: bool) -> ui.Find_Input_Toggle_Options {
		return {
			styles                  = pui.DEFAULT_TOGGLE_STYLES,
			append_title            = platform.keybinding_service_append_keybinding(editor.services.keybindings, "", id, allocator = context.temp_allocator),
			is_checked              = is_checked,
			hover_lifecycle_options = {group_id = "find-options-widget"},
		}
	}
	w.case_sensitive = ui.case_sensitive_toggle_create(doc, options_for(editor, FIND_TOGGLE_CASE_SENSITIVE_ID, state.match_case))
	base.store_add(&w.store, base.subscribe(&w.case_sensitive.on_change, w, proc(data: rawptr, _: bool) {
		w := cast(^Find_Options_Widget)data
		find_state_change(w.state, {match_case = w.case_sensitive.checked}, false)
	}))
	w.whole_words = ui.whole_words_toggle_create(doc, options_for(editor, FIND_TOGGLE_WHOLE_WORD_ID, state.whole_word))
	base.store_add(&w.store, base.subscribe(&w.whole_words.on_change, w, proc(data: rawptr, _: bool) {
		w := cast(^Find_Options_Widget)data
		find_state_change(w.state, {whole_word = w.whole_words.checked}, false)
	}))
	w.regex = ui.regex_toggle_create(doc, options_for(editor, FIND_TOGGLE_REGEX_ID, state.is_regex))
	base.store_add(&w.store, base.subscribe(&w.regex.on_change, w, proc(data: rawptr, _: bool) {
		w := cast(^Find_Options_Widget)data
		find_state_change(w.state, {is_regex = w.regex.checked}, false)
	}))
	dom.append_children(w.dom_node, w.case_sensitive.dom_node, w.whole_words.dom_node, w.regex.dom_node)

	w.overlay = {
		data = w,
		get_id = proc(_: rawptr) -> string {return "editor.contrib.findOptionsWidget"},
		get_dom_node = proc(data: rawptr) -> ^dom.Element {return (cast(^Find_Options_Widget)data).dom_node},
		get_position = proc(_: rawptr) -> Maybe(eb.Overlay_Widget_Position) {
			return eb.Overlay_Widget_Position{preference = .Top_Right_Corner}
		},
	}
	eb.code_editor_add_overlay_widget(editor, &w.overlay)

	base.store_add(&w.store, base.subscribe(&state.on_find_replace_state_change, w, proc(data: rawptr, e: Find_Replace_State_Changed_Event) {
		w := cast(^Find_Options_Widget)data
		if .Is_Regex in e.changed do ui.toggle_set_checked(w.regex, w.state.is_regex)
		if .Whole_Word in e.changed do ui.toggle_set_checked(w.whole_words, w.state.whole_word)
		if .Match_Case in e.changed do ui.toggle_set_checked(w.case_sensitive, w.state.match_case)
		if !w.state.is_revealed && e.changed & {.Is_Regex, .Whole_Word, .Match_Case} != {} do find_options_widget_highlight_find_options(w)
	}))
	base.store_add(&w.store, dom.add_listener(w.dom_node, .Mouse_Leave, w, proc(data: rawptr, _: ^dom.Event) {
		base.run_once_scheduler_schedule(&(cast(^Find_Options_Widget)data).hide_soon)
	}))
	base.store_add(&w.store, dom.add_listener(w.dom_node, .Mouse_Over, w, proc(data: rawptr, _: ^dom.Event) {
		base.run_once_scheduler_cancel(&(cast(^Find_Options_Widget)data).hide_soon)
	}))
	return w
}

@(private)
find_options_widget_destroy :: proc(w: ^Find_Options_Widget) {
	eb.code_editor_remove_overlay_widget(w.editor, &w.overlay)
	base.store_destroy(&w.store)
	base.run_once_scheduler_destroy(&w.hide_soon)
	ui.toggle_destroy(w.case_sensitive)
	ui.toggle_destroy(w.whole_words)
	ui.toggle_destroy(w.regex)
	dom.remove(w.dom_node)
	dom.node_release(w.dom_node)
	free(w, editing_heap())
}

// Reveals the options for a moment.
@(private)
find_options_widget_highlight_find_options :: proc(w: ^Find_Options_Widget) {
	if !w.is_visible {
		w.is_visible = true
		dom.style_set(w.dom_node, .Display, "block")
	}
	base.run_once_scheduler_schedule(&w.hide_soon)
}
