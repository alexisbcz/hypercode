// Ported from vscode/src/vs/editor/contrib/find/browser/{findWidget.ts,findWidget.css,findWidgetSearchHistory.ts,replaceWidgetHistory.ts} (MIT)
//
// On top of upstream, the widget tells about searches that still run, and about patterns that were given up.
package editor_contrib

import "core:fmt"
import "core:strconv"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"
import "hc:regex"

@(private = "file")
CSS :: `
/* Find widget */
.monaco-editor .find-widget {
	position: absolute;
	z-index: 35;
	height: 34px;
	overflow: hidden;
	line-height: 19px;
	transition: transform 200ms linear;
	padding: 0 4px 0 9px;
	box-sizing: border-box;
	transform: translateY(calc(-100% - 10px)); /* shadow (10px) */
	box-shadow: var(--vscode-shadow-lg);
	color: var(--vscode-editorWidget-foreground);
	border: 1px solid var(--vscode-widget-border);
	border-radius: var(--vscode-cornerRadius-large);
	background-color: var(--vscode-editorWidget-background);
}

.monaco-reduce-motion .monaco-editor .find-widget {
	transition: transform 0ms linear;
}

.monaco-editor .find-widget textarea {
	margin: 0px;
}

.monaco-editor .find-widget.hiddenEditor {
	display: none;
}

/* Find widget when replace is toggled on */
.monaco-editor .find-widget.replaceToggled > .replace-part {
	display: flex;
}

.monaco-editor .find-widget.visible {
	transform: translateY(0);
}

/* This outline-color rule is used to override the outline color for synthetic-focus find input. */
.monaco-editor .find-widget .monaco-inputbox.synthetic-focus {
	outline: 1px solid -webkit-focus-ring-color;
	outline-offset: -1px;
	outline-color: var(--vscode-focusBorder);
}

.monaco-editor .find-widget .monaco-inputbox .input {
	background-color: transparent;
	min-height: 0;
}

.monaco-editor .find-widget .monaco-findInput .input {
	font-size: 13px;
}

.monaco-editor .find-widget > .find-part,
.monaco-editor .find-widget > .replace-part {
	margin: 3px 25px 0 17px;
	font-size: 12px;
	display: flex;
}

.monaco-editor .find-widget > .find-part .monaco-inputbox,
.monaco-editor .find-widget > .replace-part .monaco-inputbox {
	min-height: 25px;
}


.monaco-editor .find-widget > .replace-part .monaco-inputbox > .ibwrapper > .mirror {
	padding-right: 22px;
}

.monaco-editor .find-widget > .find-part .monaco-inputbox > .ibwrapper > .input,
.monaco-editor .find-widget > .find-part .monaco-inputbox > .ibwrapper > .mirror,
.monaco-editor .find-widget > .replace-part .monaco-inputbox > .ibwrapper > .input,
.monaco-editor .find-widget > .replace-part .monaco-inputbox > .ibwrapper > .mirror {
	padding-top: 2px;
	padding-bottom: 2px;
}

.monaco-editor .find-widget > .find-part .find-actions {
	height: 25px;
	display: flex;
	align-items: center;
}

.monaco-editor .find-widget > .replace-part .replace-actions {
	height: 25px;
	display: flex;
	align-items: center;
}

.monaco-editor .find-widget .monaco-findInput {
	vertical-align: middle;
	display: flex;
	flex: 1;
}

.monaco-editor .find-widget .monaco-findInput .monaco-scrollable-element {
	/* Make sure textarea inherits the width correctly */
	width: 100%;
}

.monaco-editor .find-widget .monaco-findInput .monaco-scrollable-element .scrollbar.vertical {
	/* Hide vertical scrollbar */
	opacity: 0;
}

.monaco-editor .find-widget .matchesCount {
	display: flex;
	flex: initial;
	margin: 0 0 0 3px;
	padding: 2px 0 0 2px;
	height: 25px;
	vertical-align: middle;
	box-sizing: border-box;
	text-align: center;
	line-height: 23px;
}

.monaco-editor .find-widget .button {
	width: 16px;
	height: 16px;
	padding: 3px;
	border-radius: 5px;
	display: flex;
	flex: initial;
	margin-left: 3px;
	background-position: center center;
	background-repeat: no-repeat;
	cursor: pointer;
	display: flex;
	align-items: center;
	justify-content: center;
}

/* find in selection button */
.monaco-editor .find-widget .codicon-find-selection {
	width: 22px;
	height: 22px;
	padding: 3px;
	border-radius: 5px;
}

.monaco-editor .find-widget .button.left {
	margin: 4px 0 4px 5px;
}

.monaco-editor .find-widget .button.wide {
	width: auto;
	padding: 1px 6px;
	top: -1px;
}

.monaco-editor .find-widget .button.toggle {
	position: absolute;
	top: 0;
	left: 0;
	width: 18px;
	height: -webkit-fill-available;
	border-radius: var(--vscode-cornerRadius-small);
	box-sizing: border-box;
}

.monaco-editor .find-widget .button.toggle.disabled {
	display: none;
}

.monaco-editor .find-widget .disabled {
	color: var(--vscode-disabledForeground);
	cursor: default;
}

.monaco-editor .find-widget > .replace-part {
	display: none;
}

.monaco-editor .find-widget > .replace-part > .monaco-findInput {
	position: relative;
	display: flex;
	vertical-align: middle;
	flex: auto;
	flex-grow: 0;
	flex-shrink: 0;
}

.monaco-editor .find-widget > .replace-part > .monaco-findInput > .controls {
	position: absolute;
	top: 3px;
	right: 2px;
}

/* REDUCED */
.monaco-editor .find-widget.reduced-find-widget .matchesCount {
	display: none;
}

/* NARROW (SMALLER THAN REDUCED) */
.monaco-editor .find-widget.narrow-find-widget {
	max-width: 257px !important;
}

/* COLLAPSED (SMALLER THAN NARROW) */
.monaco-editor .find-widget.collapsed-find-widget {
	max-width: 170px !important;
}

.monaco-editor .find-widget.collapsed-find-widget .button.previous,
.monaco-editor .find-widget.collapsed-find-widget .button.next,
.monaco-editor .find-widget.collapsed-find-widget .button.replace,
.monaco-editor .find-widget.collapsed-find-widget .button.replace-all,
.monaco-editor .find-widget.collapsed-find-widget > .find-part .monaco-findInput .controls {
	display: none;
}

.monaco-editor .find-widget.no-results .matchesCount {
	color: var(--vscode-errorForeground);
}

.monaco-editor .findMatch {
	animation-duration: 0s;
	animation-name: inherit !important;
	background-color: var(--vscode-editor-findMatchHighlightBackground);
}

.monaco-editor .currentFindMatch {
	background-color: var(--vscode-editor-findMatchBackground);
	border: 2px solid var(--vscode-editor-findMatchBorder);
	padding: 1px;
	box-sizing: border-box;
}

.monaco-editor .findScope {
	background-color: var(--vscode-editor-findRangeHighlightBackground);
}

.monaco-editor .find-widget .monaco-sash {
	left: 0 !important;
	background-color: var(--vscode-editorWidget-resizeBorder, var(--vscode-editorWidget-border));
}

.monaco-editor.hc-black .find-widget .button:before {
	position: relative;
	top: 1px;
	left: 2px;
}

/* Use a whole-pixel correction for the right-biased arrow glyphs. */
.monaco-editor:not(.hc-black) .find-widget .button.codicon-find-previous-match::before,
.monaco-editor:not(.hc-black) .find-widget .button.codicon-find-next-match::before {
	position: relative;
	left: -1px;
}

/* Action bars */
.monaco-editor .find-widget .button:not(.disabled):hover,
.monaco-editor .find-widget .codicon-find-selection:hover {
	background-color: var(--vscode-toolbar-hoverBackground) !important;
}

.monaco-editor.findMatch {
	background-color: var(--vscode-editor-findMatchHighlightBackground);
}

.monaco-editor.currentFindMatch {
	background-color: var(--vscode-editor-findMatchBackground);
}

.monaco-editor.findScope {
	background-color: var(--vscode-editor-findRangeHighlightBackground);
}

.monaco-editor.findMatch {
	background-color: var(--vscode-editorWidget-background);
}

/* Close button position. */
.monaco-editor .find-widget > .button.codicon-widget-close {
	position: absolute;
	top: 5px;
	right: 4px;
}
`
@(init, private = "file")
register_css :: proc "contextless" () {ui.register_widget_css("editor-contrib-find-widget", CSS)}

@(private = "file")
FIND_COLLAPSED_ICON :: base.Theme_Icon{id = "find-collapsed"}
@(private = "file")
FIND_EXPANDED_ICON :: base.Theme_Icon{id = "find-expanded"}
FIND_SELECTION_ICON :: base.Theme_Icon{id = "find-selection"}
FIND_REPLACE_ICON :: base.Theme_Icon{id = "find-replace"}
FIND_REPLACE_ALL_ICON :: base.Theme_Icon{id = "find-replace-all"}
FIND_PREVIOUS_MATCH_ICON :: base.Theme_Icon{id = "find-previous-match"}
FIND_NEXT_MATCH_ICON :: base.Theme_Icon{id = "find-next-match"}

FIND_NO_RESULTS :: "No results"

@(private = "file")
INITIAL_WIDTH :: 419
@(private = "file")
MARGIN_TOP :: 4
@(private = "file")
INPUT_AREA_HEIGHT :: 33 // The height of the widget without the replace input.

// The width of the label of all find widgets.
@(private = "file")
max_matches_count_width: f64 = 69

// Icons and the colours that need a rule of their own. Called once, by register_find.
@(private)
find_widget_register :: proc() {
	platform.register_icon(FIND_COLLAPSED_ICON.id, base.CODICON_CHEVRON_RIGHT, "Icon to indicate that the editor find widget is collapsed.")
	platform.register_icon(FIND_EXPANDED_ICON.id, base.CODICON_CHEVRON_DOWN, "Icon to indicate that the editor find widget is expanded.")
	platform.register_icon(FIND_SELECTION_ICON.id, base.CODICON_SELECTION, "Icon for 'Find in Selection' in the editor find widget.")
	platform.register_icon(FIND_REPLACE_ICON.id, base.CODICON_REPLACE, "Icon for 'Replace' in the editor find widget.")
	platform.register_icon(FIND_REPLACE_ALL_ICON.id, base.CODICON_REPLACE_ALL, "Icon for 'Replace All' in the editor find widget.")
	platform.register_icon(FIND_PREVIOUS_MATCH_ICON.id, base.CODICON_ARROW_UP, "Icon for 'Find Previous' in the editor find widget.")
	platform.register_icon(FIND_NEXT_MATCH_ICON.id, base.CODICON_ARROW_DOWN, "Icon for 'Find Next' in the editor find widget.")
	platform.register_theming_participant(nil, proc(_: rawptr, theme: ^platform.Color_Theme, collector: platform.Css_Style_Collector) {
		add :: proc(theme: ^platform.Color_Theme, collector: platform.Css_Style_Collector, color: platform.Color_Identifier, before, after: string) {
			value, ok := platform.color_theme_get_color(theme, color).?
			if !ok do return
			collector.add_rule(collector.data, strings.concatenate({before, base.color_to_string(value, context.temp_allocator), after}, context.temp_allocator))
		}
		is_high_contrast := platform.is_high_contrast(theme.type)
		add(theme, collector, platform.EDITOR_FIND_MATCH_HIGHLIGHT_BORDER, ".monaco-editor .findMatch { border: 1px dotted " if is_high_contrast else ".monaco-editor .findMatch { border: 1px solid ", "; box-sizing: border-box; }")
		add(theme, collector, platform.EDITOR_FIND_RANGE_HIGHLIGHT_BORDER, ".monaco-editor .findScope { border: 1px dashed " if is_high_contrast else ".monaco-editor .findScope { border: 1px solid ", "; }")
		add(theme, collector, platform.CONTRAST_BORDER, ".monaco-editor .find-widget { border: 1px solid ", "; }")
		add(theme, collector, platform.EDITOR_FIND_MATCH_HIGHLIGHT_FOREGROUND, ".monaco-editor .findMatchInline { color: ", "; }")
		add(theme, collector, platform.EDITOR_FIND_MATCH_FOREGROUND, ".monaco-editor .currentFindMatchInline { color: ", "; }")
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// The history of searches and of replacements, in the storage of the workspace. Shared by all editors; lives until the end.

@(private = "file")
Stored_History :: struct {
	storage:       ^platform.Storage_Service, // nil before the first use
	key:           string, // static
	values:        base.Js_Set(string), // owned
	on_did_change: base.Emitter([]string),
}

@(private = "file")
search_history := Stored_History{key = "workbench.find.history"}
@(private = "file")
replace_history := Stored_History{key = "workbench.replace.history"}

@(private = "file")
history_get_or_create :: proc(h: ^Stored_History, storage: ^platform.Storage_Service) -> Maybe(base.History) {
	if storage == nil do return nil
	if h.storage == nil do base.js_set_init(&h.values, editing_heap())
	h.storage = storage
	history_load(h)
	return base.History {
		data = h,
		delete = proc(data: rawptr, t: string) -> bool {
			h := cast(^Stored_History)data
			result := history_remove(h, t)
			history_save(h)
			return result
		},
		add = proc(data: rawptr, t: string) {
			h := cast(^Stored_History)data
			if !base.js_set_has(&h.values, t) do base.js_set_add(&h.values, strings.clone(t, editing_heap()))
			history_save(h)
		},
		has = proc(data: rawptr, t: string) -> bool {return base.js_set_has(&(cast(^Stored_History)data).values, t)},
		clear = proc(data: rawptr) {
			h := cast(^Stored_History)data
			history_clear(h)
			history_save(h)
		},
		elements = proc(data: rawptr) -> []string {
			h := cast(^Stored_History)data
			history_load(h) // fetch latest from storage
			return base.js_set_items(&h.values, context.temp_allocator)
		},
		replace = proc(data: rawptr, t: []string) {
			h := cast(^Stored_History)data
			history_set(h, t)
			history_save(h)
		},
		on_did_change = base.emitter_event(&h.on_did_change),
	}
}

@(private = "file")
history_remove :: proc(h: ^Stored_History, t: string) -> bool {
	for key in base.js_set_items(&h.values, context.temp_allocator) do if key == t {
		base.js_set_delete(&h.values, t)
		delete(key, editing_heap())
		return true
	}
	return false
}

@(private = "file")
history_clear :: proc(h: ^Stored_History) {
	keys := base.js_set_items(&h.values, context.temp_allocator)
	base.js_set_clear(&h.values)
	for key in keys do delete(key, editing_heap())
}

// `values` may be strings of the set itself.
@(private = "file")
history_set :: proc(h: ^Stored_History, values: []string) {
	copies := make([]string, len(values), context.temp_allocator)
	for value, i in values do copies[i] = strings.clone(value, editing_heap())
	history_clear(h)
	for copy in copies {
		if base.js_set_has(&h.values, copy) do delete(copy, editing_heap())
		else do base.js_set_add(&h.values, copy)
	}
}

@(private = "file")
history_load :: proc(h: ^Stored_History) {
	stored := platform.storage_service_get_object(h.storage, h.key, .Workspace, context.temp_allocator)
	values := make([dynamic]string, context.temp_allocator)
	if array, ok := stored.(^base.Js_Array); ok {
		for item in array.items do if text, is_text := item.(string); is_text do append(&values, text)
	}
	history_set(h, values[:])
}

@(private = "file")
history_save :: proc(h: ^Stored_History) {
	elements := base.js_set_items(&h.values, context.temp_allocator)
	array := base.Js_Array {
		items = make([dynamic]base.Js_Value, 0, len(elements), context.temp_allocator),
	}
	for &element in elements {
		element = strings.clone(element, context.temp_allocator) // a listener may load again
		append(&array.items, element)
	}
	platform.storage_service_store(h.storage, h.key, &array, .Workspace, .User)
	base.fire(&h.on_did_change, elements)
}

// ---------------------------------------------------------------------------------------------------------------------

// A `<div>` that looks and works like a button. The label is copied, `class_name` too. Must not move.
@(private = "file")
Simple_Button :: struct {
	using widget: ui.Widget,
	dom_node:     ^dom.Element, // retained
	data:         rawptr,
	on_trigger:   proc(data: rawptr),
	on_key_down:  proc(data: rawptr, e: ^ui.Standard_Keyboard_Event), // may be nil
}

@(private = "file")
button_init :: proc(b: ^Simple_Button, doc: ^dom.Document, label, class_name: string, data: rawptr, on_trigger: proc(data: rawptr), on_key_down: proc(data: rawptr, e: ^ui.Standard_Keyboard_Event) = nil) {
	b.data, b.on_trigger, b.on_key_down = data, on_trigger, on_key_down
	b.dom_node = dom.node_retain(dom.create_element(doc, "div"))
	dom.set_attribute(b.dom_node, "tabindex", "0")
	dom.set_class_name(b.dom_node, strings.concatenate({"button ", class_name}, context.temp_allocator))
	dom.set_attribute(b.dom_node, "role", "button")
	dom.set_attribute(b.dom_node, "aria-label", label)
	if hover := ui.get_base_layer_hover_delegate(); hover.setup_delayed_hover != nil {
		ui.widget_register(&b.widget, hover.setup_delayed_hover(hover.data, b.dom_node, {options = {content = label, style = .Pointer}}, {group_id = "find-widget"}))
	}
	ui.widget_onclick(&b.widget, b.dom_node, b, proc(data: rawptr, e: ^ui.Standard_Mouse_Event) {
		b := cast(^Simple_Button)data
		b.on_trigger(b.data)
		dom.prevent_default(e.browser_event)
	})
	ui.widget_onkeydown(&b.widget, b.dom_node, b, proc(data: rawptr, e: ^ui.Standard_Keyboard_Event) {
		b := cast(^Simple_Button)data
		if is_key(e, .Space) || is_key(e, .Enter) {
			b.on_trigger(b.data)
			dom.prevent_default(e.browser_event)
			return
		}
		if b.on_key_down != nil do b.on_key_down(b.data, e)
	})
}

@(private = "file")
button_destroy :: proc(b: ^Simple_Button) {
	ui.widget_destroy(&b.widget)
	dom.remove(b.dom_node)
	dom.node_release(b.dom_node)
}

@(private = "file")
button_is_enabled :: proc(b: ^Simple_Button) -> bool {return dom.get_attribute(b.dom_node, "tabindex") == "0"}

@(private = "file")
button_set_enabled :: proc(b: ^Simple_Button, enabled: bool) {
	dom.toggle_class(b.dom_node, "disabled", !enabled)
	dom.set_attribute(b.dom_node, "aria-disabled", "false" if enabled else "true")
	dom.set_attribute(b.dom_node, "tabindex", "0" if enabled else "-1")
}

@(private = "file")
button_set_expanded :: proc(b: ^Simple_Button, expanded: bool) {
	dom.set_attribute(b.dom_node, "aria-expanded", "true" if expanded else "false")
	new_icon, old_icon := FIND_COLLAPSED_ICON, FIND_EXPANDED_ICON
	if expanded do new_icon, old_icon = old_icon, new_icon
	dom.remove_class(b.dom_node, ..base.theme_icon_as_class_name_array(old_icon, context.temp_allocator))
	dom.add_class(b.dom_node, ..base.theme_icon_as_class_name_array(new_icon, context.temp_allocator))
}

@(private = "file")
is_key :: proc(e: ^ui.Standard_Keyboard_Event, code: base.Key_Code, mods := bit_set[Editing_Mod]{}) -> bool {
	return ui.standard_keyboard_event_equals(e, editing_key(mods, code))
}

// ---------------------------------------------------------------------------------------------------------------------

// `controller` of the callbacks: what upstream calls IFindController.
@(private)
Find_Widget_Delegate :: struct {
	data:                   rawptr,
	replace:                proc(data: rawptr),
	replace_all:            proc(data: rawptr),
	get_global_buffer_term: proc(data: rawptr) -> string16, // temp
}

// Sits in the top right corner of the editor. Must not move.
@(private)
Find_Widget :: struct {
	editor:                       ^eb.Code_Editor,
	delegate:                     Find_Widget_Delegate,
	state:                        ^Find_Replace_State,
	overlay:                      eb.Overlay_Widget,
	store:                        base.Disposable_Store,

	dom_node:                     ^dom.Element, // retained
	matches_count:                ^dom.Element, // inside dom_node, as all below
	find_input_scope:             ^pui.Context_Scoped_Find_Input,
	replace_input_scope:          ^pui.Context_Scoped_Replace_Input,
	find_input:                   ^ui.Find_Input,
	replace_input:                ^ui.Replace_Input,
	toggle_replace_button:        Simple_Button,
	previous_button:              Simple_Button,
	next_button:                  Simple_Button,
	toggle_selection_find:        ^ui.Toggle,
	close_button:                 Simple_Button,
	replace_button:               Simple_Button,
	replace_all_button:           Simple_Button,

	cached_height:                Maybe(f64),
	is_visible:                   bool,
	is_replace_visible:           bool,
	ignore_change_event:          bool,
	accessibility_hint_announced: bool,
	label_reset_timeout:          base.Timer,
	last_focused_input_was_replace: bool,
	last_focused_element:         ^dom.Element, // retained
	find_focus_tracker:           ui.Focus_Tracker,
	replace_focus_tracker:        ui.Focus_Tracker,
	widget_focus_tracker:         ui.Focus_Tracker,
	find_input_focused:           platform.Context_Key,
	replace_input_focused:        platform.Context_Key,
	find_widget_focused:          platform.Context_Key,

	view_zone:                    eb.View_Zone, // see has_view_zone; its node is retained
	has_view_zone:                bool,
	view_zone_id:                 string, // borrowed; "" = not in the editor
	layout_view_zone_timer:       base.Timer,

	sash:                         ^ui.Sash,
	resized:                      bool,
	sash_original_width:          f64,
	update_history_delayer:       base.Delayer(struct{}),
	reveal_timer, validate_timer: base.Timer,
}

@(private)
find_widget_create :: proc(editor: ^eb.Code_Editor, delegate: Find_Widget_Delegate, state: ^Find_Replace_State) -> ^Find_Widget {
	w := new(Find_Widget, editing_heap())
	w.editor, w.delegate, w.state = editor, delegate, state
	w.store.items.allocator = editing_heap()
	base.delayer_init(&w.update_history_delayer, 500)
	base.store_add(&w.store, base.subscribe(&state.on_find_replace_state_change, w, on_state_changed))
	build_dom_node(w)
	update_buttons(w)
	try_update_widget_width(w)
	ui.input_box_layout(w.find_input.input_box)

	base.store_add(&w.store, base.subscribe(&editor.on_did_change_configuration, w, on_configuration_changed))
	update_accessibility_support(w)
	base.store_add(&w.store, base.subscribe(&editor.on_did_change_cursor_selection, w, proc(data: rawptr, _: ec.Cursor_Selection_Changed_Event) {
		w := cast(^Find_Widget)data
		if w.is_visible do update_toggle_selection_find_button(w)
	}))
	base.store_add(&w.store, base.subscribe(eb.code_editor_on_did_focus_editor_widget(editor), w, proc(data: rawptr, _: struct{}) {
		w := cast(^Find_Widget)data
		if !w.is_visible do return
		term := w.delegate.get_global_buffer_term(w.delegate.data)
		if term != "" && term != w.state.search_string {
			find_state_change(w.state, {search_string = term}, false)
			ui.find_input_select(w.find_input)
		}
	}))

	keys := editor.context_key_service
	w.find_input_focused = platform.raw_context_key_bind_to(CONTEXT_FIND_INPUT_FOCUSED, keys)
	ui.focus_tracker_init(&w.find_focus_tracker, w.find_input.input_box.input)
	base.subscribe(&w.find_focus_tracker.on_did_focus, w, proc(data: rawptr, _: struct{}) {
		w := cast(^Find_Widget)data
		platform.context_key_set(w.find_input_focused, true)
		w.last_focused_input_was_replace = false
		update_search_scope(w)
	})
	base.subscribe(&w.find_focus_tracker.on_did_blur, w, proc(data: rawptr, _: struct{}) {
		platform.context_key_set((cast(^Find_Widget)data).find_input_focused, false)
	})
	w.replace_input_focused = platform.raw_context_key_bind_to(CONTEXT_REPLACE_INPUT_FOCUSED, keys)
	ui.focus_tracker_init(&w.replace_focus_tracker, w.replace_input.input_box.input)
	base.subscribe(&w.replace_focus_tracker.on_did_focus, w, proc(data: rawptr, _: struct{}) {
		w := cast(^Find_Widget)data
		platform.context_key_set(w.replace_input_focused, true)
		w.last_focused_input_was_replace = true
		update_search_scope(w)
	})
	base.subscribe(&w.replace_focus_tracker.on_did_blur, w, proc(data: rawptr, _: struct{}) {
		platform.context_key_set((cast(^Find_Widget)data).replace_input_focused, false)
	})
	// Track focus on the entire Find widget for accessibility help
	w.find_widget_focused = platform.raw_context_key_bind_to(CONTEXT_FIND_WIDGET_FOCUSED, keys)
	ui.focus_tracker_init(&w.widget_focus_tracker, w.dom_node)
	base.subscribe(&w.widget_focus_tracker.on_did_focus, w, proc(data: rawptr, _: struct{}) {
		platform.context_key_set((cast(^Find_Widget)data).find_widget_focused, true)
	})
	base.subscribe(&w.widget_focus_tracker.on_did_blur, w, proc(data: rawptr, _: struct{}) {
		platform.context_key_set((cast(^Find_Widget)data).find_widget_focused, false)
	})
	base.store_add(&w.store, dom.add_listener(w.dom_node, .Focusin, w, proc(data: rawptr, e: ^dom.Event) {
		w := cast(^Find_Widget)data
		if e.target == nil || e.target.kind != .Element do return
		dom.node_retain(e.target)
		if w.last_focused_element != nil do dom.node_release(w.last_focused_element)
		w.last_focused_element = e.target
	}))

	w.overlay = {
		data = w,
		get_id = proc(_: rawptr) -> string {return "editor.contrib.findWidget"},
		get_dom_node = proc(data: rawptr) -> ^dom.Element {return (cast(^Find_Widget)data).dom_node},
		get_position = proc(data: rawptr) -> Maybe(eb.Overlay_Widget_Position) {
			if !(cast(^Find_Widget)data).is_visible do return nil
			return eb.Overlay_Widget_Position{preference = .Top_Right_Corner}
		},
	}
	eb.code_editor_add_overlay_widget(editor, &w.overlay)
	if eb.code_editor_get_options(editor).find.add_extra_space_on_top do make_view_zone(w)

	base.store_add(&w.store, base.subscribe(&editor.on_did_change_model, w, proc(data: rawptr, _: ec.Model_Changed_Event) {
		(cast(^Find_Widget)data).view_zone_id = "" // all zones went away with the model
	}))
	base.store_add(&w.store, base.subscribe(&editor.on_did_scroll_change, w, proc(data: rawptr, e: ec.Scroll_Event) {
		w := cast(^Find_Widget)data
		if e.scroll_top_changed {
			layout_view_zone(w)
			return
		}
		// for other scroll changes, layout the viewzone in next tick to avoid ruining current rendering.
		if w.layout_view_zone_timer != 0 do return
		w.layout_view_zone_timer = base.set_timeout(0, w, proc(data: rawptr) {
			w := cast(^Find_Widget)data
			w.layout_view_zone_timer = 0
			layout_view_zone(w)
		})
	}))
	return w
}

@(private)
find_widget_destroy :: proc(w: ^Find_Widget) {
	base.store_destroy(&w.store)
	base.delayer_destroy(&w.update_history_delayer)
	for timer in ([?]base.Timer{w.reveal_timer, w.validate_timer, w.label_reset_timeout, w.layout_view_zone_timer}) do base.clear_timeout(timer)
	remove_view_zone(w)
	drop_view_zone(w)
	eb.code_editor_remove_overlay_widget(w.editor, &w.overlay)
	ui.focus_tracker_destroy(&w.find_focus_tracker)
	ui.focus_tracker_destroy(&w.replace_focus_tracker)
	ui.focus_tracker_destroy(&w.widget_focus_tracker)
	if w.last_focused_element != nil do dom.node_release(w.last_focused_element)
	ui.sash_destroy(w.sash)
	pui.context_scoped_find_input_destroy(w.find_input_scope)
	pui.context_scoped_replace_input_destroy(w.replace_input_scope)
	ui.toggle_destroy(w.toggle_selection_find)
	for button in ([?]^Simple_Button{&w.toggle_replace_button, &w.previous_button, &w.next_button, &w.close_button, &w.replace_button, &w.replace_all_button}) {
		button_destroy(button)
	}
	dom.remove(w.dom_node)
	dom.node_release(w.dom_node)
	free(w, editing_heap())
}

@(private = "file")
options_of :: proc(w: ^Find_Widget) -> ^ec.Editor_Find_Options {return &eb.code_editor_get_options(w.editor).find}

@(private = "file")
on_configuration_changed :: proc(data: rawptr, e: ec.Configuration_Changed_Event) {
	w := cast(^Find_Widget)data
	if e.values[.Read_Only] {
		// Hide replace part if editor becomes read only
		if eb.code_editor_get_options(w.editor).read_only do find_state_change(w.state, {is_replace_revealed = false}, false)
		update_buttons(w)
	}
	if e.values[.Layout_Info] do try_update_widget_width(w)
	if e.values[.Accessibility_Support] do update_accessibility_support(w)
	if e.values[.Find] {
		find_state_change(w.state, {loop = options_of(w).loop}, false)
		add_extra_space_on_top := options_of(w).add_extra_space_on_top
		if add_extra_space_on_top && !w.has_view_zone {
			make_view_zone(w)
			show_view_zone(w)
		}
		if !add_extra_space_on_top && w.has_view_zone do remove_view_zone(w)
	}
}

// Focuses the element of the widget that had the focus last, or else the find or replace input.
@(private)
find_widget_focus_last_element :: proc(w: ^Find_Widget) {
	if !w.is_visible do return
	if last := w.last_focused_element; last != nil && dom.contains(w.dom_node, last) && dom.is_connected(last) {
		dom.focus(last)
	} else if w.last_focused_input_was_replace {
		find_widget_focus_replace_input(w)
	} else {
		find_widget_focus_find_input(w)
	}
}

@(private)
find_widget_focus_find_input :: proc(w: ^Find_Widget) {
	ui.find_input_select(w.find_input)
	ui.find_input_focus(w.find_input)
}

@(private)
find_widget_focus_replace_input :: proc(w: ^Find_Widget) {
	ui.replace_input_select(w.replace_input)
	ui.replace_input_focus(w.replace_input)
}

@(private)
find_widget_highlight_find_options :: proc(w: ^Find_Widget) {ui.find_input_highlight_find_options(w.find_input)}

// ----- React to state changes

@(private = "file")
on_state_changed :: proc(data: rawptr, e: Find_Replace_State_Changed_Event) {
	w := cast(^Find_Widget)data
	s := w.state
	if .Search_String in e.changed {
		w.ignore_change_event = true
		ui.find_input_set_value(w.find_input, base.utf16_to_string(s.search_string, context.temp_allocator))
		w.ignore_change_event = false
		update_buttons(w)
	}
	if .Replace_String in e.changed do ui.replace_input_set_value(w.replace_input, base.utf16_to_string(s.replace_string, context.temp_allocator))
	if .Is_Revealed in e.changed {
		if s.is_revealed do reveal(w)
		else do hide(w, true)
	}
	if .Is_Replace_Revealed in e.changed {
		if s.is_replace_revealed {
			if !eb.code_editor_get_options(w.editor).read_only && !w.is_replace_visible {
				w.is_replace_visible = true
				ui.replace_input_set_width(w.replace_input, ui.get_total_width(w.find_input.dom_node))
				update_buttons(w)
				ui.input_box_layout(w.replace_input.input_box)
			}
		} else if w.is_replace_visible {
			w.is_replace_visible = false
			update_buttons(w)
		}
	}
	if e.changed & {.Is_Revealed, .Is_Replace_Revealed} != {} && (s.is_revealed || s.is_replace_revealed) {
		if try_update_height(w) do show_view_zone(w)
	}
	if .Is_Regex in e.changed do ui.find_input_set_regex(w.find_input, s.is_regex)
	if .Whole_Word in e.changed do ui.find_input_set_whole_words(w.find_input, s.whole_word)
	if .Match_Case in e.changed do ui.find_input_set_case_sensitive(w.find_input, s.match_case)
	if .Preserve_Case in e.changed do ui.replace_input_set_preserve_case(w.replace_input, s.preserve_case)
	if .Search_Scope in e.changed {
		ui.toggle_set_checked(w.toggle_selection_find, s.search_scope != nil)
		update_toggle_selection_find_button(w)
	}
	if e.changed & {.Search_String, .Matches_Count, .Matches_Position, .Is_Searching, .Problem} != {} {
		show_red_outline := len(s.search_string) > 0 && s.matches_count == 0 && !s.is_searching
		dom.toggle_class(w.dom_node, "no-results", show_red_outline)
		update_matches_count(w)
		update_buttons(w)
	}
	if .Problem in e.changed do ui.find_input_validate(w.find_input)
	if e.changed & {.Search_String, .Current_Match} != {} do layout_view_zone(w)
	if e.update_history {
		base.delayer_run(&w.update_history_delayer, w, proc(data: rawptr) {
			w := cast(^Find_Widget)data
			if len(w.state.search_string) > 0 do ui.history_input_box_add_to_history(w.find_input.input_box)
			if len(w.state.replace_string) > 0 do ui.history_input_box_add_to_history(w.replace_input.input_box)
		})
	}
	if .Loop in e.changed do update_buttons(w)
}

// What went wrong with the last search; "" = nothing.
@(private = "file")
problem_message :: proc(problem: Find_Problem) -> string {
	switch problem {
	case .None:
	case .Budget_Exceeded: return "The search was stopped: this regular expression takes too long on this file. Try a simpler one."
	case .Out_Of_Memory: return "The search was stopped: there is not enough memory for it."
	}
	return ""
}

@(private = "file")
update_matches_count :: proc(w: ^Find_Widget) {
	s := w.state
	dom.style_set_px(w.matches_count, .Min_Width, max_matches_count_width)
	is_limited := s.matches_count >= FIND_MATCHES_LIMIT
	title := problem_message(s.problem)
	if title == "" && is_limited {
		title = fmt.tprintf("Only the first %d results are highlighted, but all find operations work on the entire text.", FIND_MATCHES_LIMIT)
	}
	dom.set_attribute(w.matches_count, "title", title)

	label: string
	switch {
	case s.problem != .None: label = "Search stopped"
	case s.matches_count > 0:
		position := fmt.tprint(s.matches_position) if s.matches_position != 0 else "?"
		label = fmt.tprintf("%s of %d%s", position, s.matches_count, "+" if is_limited else "")
	case s.is_searching: label = "Searching..."
	case: label = FIND_NO_RESULTS
	}
	dom.set_text_utf8(w.matches_count, label)
	if s.problem != .None do ui.aria_alert(title)
	else if s.matches_count > 0 || !s.is_searching do ui.aria_alert(aria_label_of(w, label))
	max_matches_count_width = max(max_matches_count_width, dom.client_width(w.matches_count))
}

@(private = "file")
aria_label_of :: proc(w: ^Find_Widget, label: string) -> string {
	text := base.utf16_to_string(w.state.search_string, context.temp_allocator)
	if label == FIND_NO_RESULTS {
		return fmt.tprintf("%s found", label) if text == "" else fmt.tprintf("%s found for '%s'", label, text)
	}
	match, ok := w.state.current_match.?
	if !ok do return fmt.tprintf("%s found for '%s'", label, text)
	result := fmt.tprintf("%s found for '%s', at %d:%d", label, text, match.start_line_number, match.start_column)
	model := eb.code_editor_get_model(w.editor)
	if model != nil && match.start_line_number >= 1 && match.start_line_number <= ec.text_model_get_line_count(model) {
		line := ec.text_model_get_line_content(model, match.start_line_number)
		result = fmt.tprintf("%s, %s", base.utf16_to_string(line, context.temp_allocator), result)
	}
	return result
}

// If 'selection find' is ON we should not disable the button (its function is to cancel 'selection find').
// If 'selection find' is OFF we enable the button only if there is a selection.
@(private = "file")
update_toggle_selection_find_button :: proc(w: ^Find_Widget) {
	selection, ok := eb.code_editor_get_selection(w.editor).?
	is_selection := ok && !ec.range_is_empty(selection.range)
	if w.is_visible && (w.toggle_selection_find.checked || is_selection) do ui.toggle_enable(w.toggle_selection_find)
	else do ui.toggle_disable(w.toggle_selection_find)
}

@(private = "file")
update_buttons :: proc(w: ^Find_Widget) {
	ui.find_input_set_enabled(w.find_input, w.is_visible)
	ui.replace_input_set_enabled(w.replace_input, w.is_visible && w.is_replace_visible)
	update_toggle_selection_find_button(w)
	button_set_enabled(&w.close_button, w.is_visible)

	has_text := len(w.state.search_string) > 0
	has_matches := w.is_visible && has_text && w.state.matches_count > 0
	button_set_enabled(&w.previous_button, has_matches && find_state_can_navigate_back(w.state))
	button_set_enabled(&w.next_button, has_matches && find_state_can_navigate_forward(w.state))
	button_set_enabled(&w.replace_button, w.is_visible && w.is_replace_visible && has_text)
	button_set_enabled(&w.replace_all_button, w.is_visible && w.is_replace_visible && has_text)

	dom.toggle_class(w.dom_node, "replaceToggled", w.is_replace_visible)
	button_set_expanded(&w.toggle_replace_button, w.is_replace_visible)
	button_set_enabled(&w.toggle_replace_button, w.is_visible && !eb.code_editor_get_options(w.editor).read_only)
}

@(private = "file")
clear_reveal_timers :: proc(w: ^Find_Widget) {
	base.clear_timeout(w.reveal_timer)
	base.clear_timeout(w.validate_timer)
	w.reveal_timer, w.validate_timer = 0, 0
}

@(private = "file")
reveal :: proc(w: ^Find_Widget) {
	clear_reveal_timers(w)
	if w.is_visible do return
	w.is_visible = true
	selection, has_selection := eb.code_editor_get_selection(w.editor).?
	switch options_of(w).auto_find_in_selection {
	case .Always: ui.toggle_set_checked(w.toggle_selection_find, true)
	case .Never: ui.toggle_set_checked(w.toggle_selection_find, false)
	case .Multiline: ui.toggle_set_checked(w.toggle_selection_find, has_selection && selection.start_line_number != selection.end_line_number)
	}
	try_update_widget_width(w)
	update_buttons(w)

	w.reveal_timer = base.set_timeout(0, w, proc(data: rawptr) {
		w := cast(^Find_Widget)data
		w.reveal_timer = 0
		dom.add_class(w.dom_node, "visible")
		dom.set_attribute(w.dom_node, "aria-hidden", "false")
		update_find_input_aria_label(w)
	})
	// validate query again as it's being dismissed when we hide the find widget.
	w.validate_timer = base.set_timeout(200, w, proc(data: rawptr) {
		w := cast(^Find_Widget)data
		w.validate_timer = 0
		ui.find_input_validate(w.find_input)
	})
	eb.code_editor_layout_overlay_widget(w.editor, &w.overlay)

	adjust_editor_scroll_top := true
	editor_node := eb.code_editor_get_dom_node(w.editor)
	if options_of(w).seed_search_string_from_selection != .Never && has_selection && editor_node != nil {
		editor_left := ui.get_dom_node_page_position(editor_node).left
		start := eb.code_editor_get_scrolled_visible_position(w.editor, ec.range_get_start_position(selection.range)).? or_else {}
		if w.has_view_zone && start.top < w.view_zone.height_in_px.? {
			if selection.end_line_number > selection.start_line_number do adjust_editor_scroll_top = false
			widget_left, _ := ui.get_top_left_offset(w.dom_node)
			if editor_left + start.left > widget_left do adjust_editor_scroll_top = false
			end := eb.code_editor_get_scrolled_visible_position(w.editor, ec.range_get_end_position(selection.range)).? or_else {}
			if editor_left + end.left > widget_left do adjust_editor_scroll_top = false
		}
	}
	show_view_zone(w, adjust_editor_scroll_top)
}

@(private = "file")
hide :: proc(w: ^Find_Widget, focus_the_editor: bool) {
	clear_reveal_timers(w)
	if !w.is_visible do return
	w.is_visible = false
	w.accessibility_hint_announced = false
	update_buttons(w)
	dom.remove_class(w.dom_node, "visible")
	dom.set_attribute(w.dom_node, "aria-hidden", "true")
	ui.find_input_clear_message(w.find_input)
	if focus_the_editor do eb.code_editor_focus(w.editor)
	eb.code_editor_layout_overlay_widget(w.editor, &w.overlay)
	remove_view_zone(w)
}

// ----- The space above the first line

@(private = "file")
make_view_zone :: proc(w: ^Find_Widget) {
	node := dom.create_element(w.dom_node.doc, "div")
	dom.set_class_name(node, "dock-find-viewzone")
	// Before the first line: then users can scroll beyond the first line.
	w.view_zone = {
		after_line_number = 0,
		height_in_px      = f64(MARGIN_TOP + INPUT_AREA_HEIGHT),
		dom_node          = dom.node_retain(node),
	}
	w.has_view_zone = true
}

@(private = "file")
drop_view_zone :: proc(w: ^Find_Widget) {
	if !w.has_view_zone do return
	w.has_view_zone = false
	dom.remove(w.view_zone.dom_node)
	dom.node_release(w.view_zone.dom_node)
	w.view_zone = {}
}

@(private = "file")
view_zone_height :: proc(w: ^Find_Widget) -> f64 {
	return max(0, MARGIN_TOP + widget_height(w) - f64(eb.code_editor_get_options(w.editor).padding.top))
}

@(private = "file")
Zone_Change :: struct {
	w:               ^Find_Widget,
	height:          f64,
	previous_height: f64,
	scroll_top:      Maybe(f64),
	adjust_scroll:   bool,
}

@(private = "file")
layout_view_zone :: proc(w: ^Find_Widget, target_scroll_top := 0.0) {
	if !options_of(w).add_extra_space_on_top {
		remove_view_zone(w)
		return
	}
	if !w.is_visible || w.view_zone_id != "" || !w.has_view_zone do return
	height := view_zone_height(w)
	if height == 0 do return
	change := Zone_Change{w = w, height = height}
	if target_scroll_top != 0 do change.scroll_top = target_scroll_top
	eb.code_editor_change_view_zones(w.editor, &change, proc(data: rawptr, accessor: eb.View_Zone_Change_Accessor) {
		change := cast(^Zone_Change)data
		w := change.w
		w.view_zone.height_in_px = change.height
		w.view_zone_id = accessor.add_zone(accessor.data, &w.view_zone)
		// scroll top adjust to make sure the editor doesn't scroll when adding viewzone at the beginning.
		eb.code_editor_set_scroll_top(w.editor, change.scroll_top.? or_else eb.code_editor_get_scroll_top(w.editor) + change.height)
	})
}

@(private = "file")
show_view_zone :: proc(w: ^Find_Widget, adjust_scroll := true) {
	if !w.is_visible || !options_of(w).add_extra_space_on_top do return
	if !w.has_view_zone do make_view_zone(w)
	change := Zone_Change {
		w               = w,
		height          = view_zone_height(w),
		previous_height = 0 if w.view_zone_id == "" else w.view_zone.height_in_px.?,
		adjust_scroll   = adjust_scroll,
	}
	if change.height == change.previous_height do return
	eb.code_editor_change_view_zones(w.editor, &change, proc(data: rawptr, accessor: eb.View_Zone_Change_Accessor) {
		change := cast(^Zone_Change)data
		w := change.w
		w.view_zone.height_in_px = change.height
		if w.view_zone_id == "" do w.view_zone_id = accessor.add_zone(accessor.data, &w.view_zone)
		else do accessor.layout_zone(accessor.data, w.view_zone_id)
		if change.adjust_scroll {
			eb.code_editor_set_scroll_top(w.editor, eb.code_editor_get_scroll_top(w.editor) + change.height - change.previous_height)
		}
	})
}

@(private = "file")
remove_view_zone :: proc(w: ^Find_Widget) {
	if w.view_zone_id == "" do return
	eb.code_editor_change_view_zones(w.editor, w, proc(data: rawptr, accessor: eb.View_Zone_Change_Accessor) {
		w := cast(^Find_Widget)data
		accessor.remove_zone(accessor.data, w.view_zone_id)
		w.view_zone_id = ""
		eb.code_editor_set_scroll_top(w.editor, eb.code_editor_get_scroll_top(w.editor) - w.view_zone.height_in_px.?)
	})
	w.view_zone_id = ""
	drop_view_zone(w)
}

// ----- Size

@(private = "file")
try_update_widget_width :: proc(w: ^Find_Widget) {
	if !w.is_visible || !dom.is_connected(w.dom_node) do return
	layout_info := eb.code_editor_get_layout_info(w.editor)
	if layout_info.content_width <= 0 {
		// for example, diff view original editor
		dom.add_class(w.dom_node, "hiddenEditor")
		return
	}
	dom.remove_class(w.dom_node, "hiddenEditor")

	editor_width, minimap_width := f64(layout_info.width), f64(layout_info.minimap.minimap_width)
	if w.resized && ui.get_total_width(w.dom_node) > INITIAL_WIDTH {
		// as the widget is resized by users, we may need to change the max width of the widget as the editor width changes.
		dom.style_set_px(w.dom_node, .Max_Width, editor_width - 28 - minimap_width - 15)
		ui.replace_input_set_width(w.replace_input, ui.get_total_width(w.find_input.dom_node))
		return
	}
	needed := INITIAL_WIDTH + 28 + minimap_width
	reduced := needed >= editor_width
	narrow := needed - max_matches_count_width >= editor_width
	collapsed := needed - max_matches_count_width >= editor_width + 50
	dom.toggle_class(w.dom_node, "collapsed-find-widget", collapsed)
	dom.toggle_class(w.dom_node, "narrow-find-widget", narrow)
	dom.toggle_class(w.dom_node, "reduced-find-widget", reduced)
	if !narrow && !collapsed {
		// the minimal left offset of findwidget is 15px.
		dom.style_set_px(w.dom_node, .Max_Width, editor_width - 28 - minimap_width - 15)
	}
	ui.find_input_layout(w.find_input, {collapsed_find_widget = collapsed, narrow_find_widget = narrow, reduced_find_widget = reduced})
	if w.resized {
		width := dom.client_width(w.find_input.input_box.element)
		if width > 0 do ui.replace_input_set_width(w.replace_input, width)
	} else if w.is_replace_visible {
		ui.replace_input_set_width(w.replace_input, ui.get_total_width(w.find_input.dom_node))
	}
}

@(private = "file")
widget_height :: proc(w: ^Find_Widget) -> f64 {
	BORDER :: 2 // of an input box
	height := 4 + ui.input_box_height(w.find_input.input_box) + BORDER // with the margin at the top
	if w.is_replace_visible do height += 4 + ui.input_box_height(w.replace_input.input_box) + BORDER
	return height + 4
}

@(private = "file")
try_update_height :: proc(w: ^Find_Widget) -> bool {
	height := widget_height(w)
	if cached, ok := w.cached_height.?; ok && cached == height do return false
	w.cached_height = height
	dom.style_set_px(w.dom_node, .Height, height)
	return true
}

// ----- Input

// The selections as search scopes: a selection that ends before the first character of a line ends in the line above. In temp.
@(private)
find_scope_selections :: proc(editor: ^eb.Code_Editor) -> []ec.Range {
	model := eb.code_editor_get_model(editor)
	if model == nil do return nil
	scopes := make([dynamic]ec.Range, context.temp_allocator)
	for selection in eb.code_editor_get_selections(editor, context.temp_allocator) {
		range := selection.range
		if range.end_column == 1 && range.end_line_number > range.start_line_number {
			range.end_line_number -= 1
			range.end_column = ec.text_model_get_line_max_column(model, range.end_line_number)
		}
		if !ec.range_is_empty(range) do append(&scopes, range)
	}
	return scopes[:]
}

// Upstream computes a list without single-line selections and the current match, and then ignores it: the scope is the selections.
@(private = "file")
update_search_scope :: proc(w: ^Find_Widget) {
	if !editing_has_model(w.editor) || !w.toggle_selection_find.checked do return
	selections := eb.code_editor_get_selections(w.editor, context.temp_allocator)
	if len(selections) == 0 do return
	scopes := make([]ec.Range, len(selections), context.temp_allocator)
	for selection, i in selections do scopes[i] = selection.range
	find_state_change(w.state, {search_scope = scopes}, true)
}

// Ctrl+Enter, Ctrl/Cmd+Down and the arrow keys in a text of several lines. False: the key is for somebody else.
@(private = "file")
handle_common_input_key :: proc(w: ^Find_Widget, e: ^ui.Standard_Keyboard_Event, box: ^ui.History_Input_Box) -> bool {
	ctrl: bit_set[Editing_Mod] = {.Win_Ctrl} when ODIN_OS == .Darwin else {.Ctrl_Cmd}
	if is_key(e, .Enter, ctrl) {
		event := platform.Keyboard_Event {
			modifiers     = {e.ctrl_key, e.shift_key, e.alt_key, e.meta_key},
			alt_graph_key = e.alt_graph_key,
			key_code      = e.key_code,
			code          = e.code,
		}
		if !platform.keybinding_service_dispatch_event(w.editor.services.keybindings, event, e.target) do ui.input_box_insert_at_cursor(box, "\n")
		dom.prevent_default(e.browser_event)
		return true
	}
	if is_key(e, .Down_Arrow, {.Ctrl_Cmd}) {
		eb.code_editor_focus(w.editor)
		dom.prevent_default(e.browser_event)
		return true
	}
	if is_key(e, .Up_Arrow) || is_key(e, .Down_Arrow) {
		text := dom.control_value(box.input)
		is_multiline := false
		for unit in transmute([]u16)text do is_multiline ||= unit == '\n'
		start, end, _ := dom.control_selection(box.input)
		if is_multiline && (is_key(e, .Up_Arrow) && start > 0 || is_key(e, .Down_Arrow) && end < len(text)) do dom.stop_propagation(e.browser_event)
		return true
	}
	return false
}

@(private = "file")
on_find_input_key_down :: proc(w: ^Find_Widget, e: ^ui.Standard_Keyboard_Event) {
	if handle_common_input_key(w, e, w.find_input.input_box) do return
	if is_key(e, .Tab) {
		if w.is_replace_visible do ui.replace_input_focus(w.replace_input)
		else do ui.find_input_focus_on_case_sensitive(w.find_input)
		dom.prevent_default(e.browser_event)
	}
}

@(private = "file")
on_replace_input_key_down :: proc(w: ^Find_Widget, e: ^ui.Standard_Keyboard_Event) {
	if handle_common_input_key(w, e, w.replace_input.input_box) do return
	if is_key(e, .Tab) {
		ui.find_input_focus_on_case_sensitive(w.find_input)
		dom.prevent_default(e.browser_event)
	} else if is_key(e, .Tab, {.Shift}) {
		ui.find_input_focus(w.find_input)
		dom.prevent_default(e.browser_event)
	}
}

// ----- Initialization

// The search text of the input. In temp.
@(private = "file")
input_text :: proc(w: ^Find_Widget) -> string16 {return dom.control_value(w.find_input.input_box.input)}

@(private = "file")
validate_find_input :: proc(data: rawptr, value: string) -> Maybe(ui.Input_Message) {
	w := cast(^Find_Widget)data
	if message := problem_message(w.state.problem); message != "" do return ui.Input_Message{content = message, type = .Warning}
	if value == "" || w.find_input == nil || !ui.find_input_get_regex(w.find_input) do return nil
	// use `g` and `u` which are also used by the TextModel search
	program, err := regex.compile(value, {.Global, .Unicode}, context.temp_allocator)
	if err.kind == .None {
		regex.program_destroy(program)
		return nil
	}
	return ui.Input_Message{content = fmt.tprintf("Invalid regular expression: /%s/gu: %s", value, regex.error_message(err.kind)), type = .Error}
}

@(private = "file")
run_action :: proc(w: ^Find_Widget, id: string) {
	action := eb.code_editor_get_action(w.editor, id)
	if action != nil do base.promise_release(ec.editor_action_run(action))
}

@(private = "file")
build_dom_node :: proc(w: ^Find_Widget) {
	services := w.editor.services
	doc := w.editor.dom_element.doc
	label_for :: proc(w: ^Find_Widget, label, id: string) -> string {
		return platform.keybinding_service_append_keybinding(w.editor.services.keybindings, label, id, allocator = context.temp_allocator)
	}
	icon_class :: proc(icon: base.Theme_Icon) -> string {return base.theme_icon_as_class_name(icon, context.temp_allocator)}
	show_history_hint := proc(data: rawptr) -> bool {
		return platform.show_history_keybinding_hint((cast(^Find_Widget)data).editor.services.keybindings)
	}
	provider := pui.context_view_provider(services)

	// Find input
	w.find_input_scope = pui.context_scoped_find_input_create(w.editor.context_key_service, doc, nil, provider, {
		label                       = "Find",
		placeholder                 = "Find",
		append_case_sensitive_label = label_for(w, "", FIND_TOGGLE_CASE_SENSITIVE_ID),
		append_whole_words_label    = label_for(w, "", FIND_TOGGLE_WHOLE_WORD_ID),
		append_regex_label          = label_for(w, "", FIND_TOGGLE_REGEX_ID),
		validation                  = {w, validate_find_input},
		flexible_height             = true,
		flexible_width              = true,
		flexible_max_height         = 118.0,
		show_common_find_toggles    = true,
		show_history_hint_data      = w,
		show_history_hint           = show_history_hint,
		input_box_styles            = pui.DEFAULT_INPUT_BOX_STYLES,
		toggle_styles               = pui.DEFAULT_TOGGLE_STYLES,
		history                     = history_get_or_create(&search_history, services.storage) if options_of(w).history == .Workspace else nil,
	})
	w.find_input = w.find_input_scope.input
	ui.find_input_set_regex(w.find_input, w.state.is_regex)
	ui.find_input_set_case_sensitive(w.find_input, w.state.match_case)
	ui.find_input_set_whole_words(w.find_input, w.state.whole_word)
	base.store_add(&w.store, base.subscribe(&w.find_input.on_key_down, w, proc(data: rawptr, e: ^ui.Standard_Keyboard_Event) {
		w := cast(^Find_Widget)data
		if is_key(e, .Enter) && !options_of(w).find_on_type do find_state_change(w.state, {search_string = input_text(w)}, true)
		on_find_input_key_down(w, e)
	}))
	base.store_add(&w.store, base.subscribe(&w.find_input.input_box.on_did_change, w, proc(data: rawptr, _: string) {
		w := cast(^Find_Widget)data
		if w.ignore_change_event || !options_of(w).find_on_type do return
		find_state_change(w.state, {search_string = input_text(w)}, true)
	}))
	base.store_add(&w.store, base.subscribe(&w.find_input.on_did_option_change, w, proc(data: rawptr, _: bool) {
		w := cast(^Find_Widget)data
		find_state_change(w.state, {
			is_regex   = ui.find_input_get_regex(w.find_input),
			whole_word = ui.find_input_get_whole_words(w.find_input),
			match_case = ui.find_input_get_case_sensitive(w.find_input),
		}, true)
	}))
	base.store_add(&w.store, base.subscribe(&w.find_input.on_case_sensitive_key_down, w, proc(data: rawptr, e: ^ui.Standard_Keyboard_Event) {
		w := cast(^Find_Widget)data
		if !is_key(e, .Tab, {.Shift}) || !w.is_replace_visible do return
		ui.replace_input_focus(w.replace_input)
		dom.prevent_default(e.browser_event)
	}))
	base.store_add(&w.store, base.subscribe(&w.find_input.on_regex_key_down, w, proc(data: rawptr, e: ^ui.Standard_Keyboard_Event) {
		w := cast(^Find_Widget)data
		if !is_key(e, .Tab) || !w.is_replace_visible do return
		ui.replace_input_focus_on_preserve(w.replace_input)
		dom.prevent_default(e.browser_event)
	}))
	base.store_add(&w.store, base.subscribe(&w.find_input.input_box.on_did_height_change, w, proc(data: rawptr, _: f64) {
		w := cast(^Find_Widget)data
		if try_update_height(w) do show_view_zone(w)
	}))
	when ODIN_OS == .Linux {
		// on linux, middle key does pasting.
		base.store_add(&w.store, base.subscribe(&w.find_input.on_mouse_down, w, proc(_: rawptr, e: ^ui.Standard_Mouse_Event) {
			if e.middle_button do dom.stop_propagation(e.browser_event)
		}))
	}

	w.matches_count = dom.create_element(doc, "div")
	dom.set_class_name(w.matches_count, "matchesCount")
	update_matches_count(w)

	button_init(&w.previous_button, doc, label_for(w, "Previous Match", FIND_PREVIOUS_MATCH_ID), icon_class(FIND_PREVIOUS_MATCH_ICON), w, proc(data: rawptr) {
		run_action(cast(^Find_Widget)data, FIND_PREVIOUS_MATCH_ID)
	})
	button_init(&w.next_button, doc, label_for(w, "Next Match", FIND_NEXT_MATCH_ID), icon_class(FIND_NEXT_MATCH_ICON), w, proc(data: rawptr) {
		run_action(cast(^Find_Widget)data, FIND_NEXT_MATCH_ID)
	})

	find_part := dom.create_element(doc, "div")
	dom.set_class_name(find_part, "find-part")
	dom.append_child(find_part, w.find_input.dom_node)
	actions_container := dom.create_element(doc, "div")
	dom.set_class_name(actions_container, "find-actions")
	dom.append_child(find_part, actions_container)
	dom.append_children(actions_container, w.matches_count, w.previous_button.dom_node, w.next_button.dom_node)

	// Toggle selection button
	w.toggle_selection_find = ui.toggle_create(doc, {
		styles                  = pui.DEFAULT_TOGGLE_STYLES,
		icon                    = FIND_SELECTION_ICON,
		title                   = label_for(w, "Find in Selection", FIND_TOGGLE_SEARCH_SCOPE_ID),
		hover_lifecycle_options = {group_id = "find-widget"},
	})
	base.store_add(&w.store, base.subscribe(&w.toggle_selection_find.on_change, w, proc(data: rawptr, _: bool) {
		w := cast(^Find_Widget)data
		if !w.toggle_selection_find.checked {
			find_state_change(w.state, {search_scope = ([]ec.Range)(nil)}, true)
		} else if scopes := find_scope_selections(w.editor); len(scopes) > 0 {
			find_state_change(w.state, {search_scope = scopes}, true)
		}
	}))
	dom.append_child(actions_container, w.toggle_selection_find.dom_node)

	// Close button
	button_init(&w.close_button, doc, label_for(w, "Close", FIND_CLOSE_WIDGET_ID), icon_class(platform.WIDGET_CLOSE), w, proc(data: rawptr) {
		find_state_change((cast(^Find_Widget)data).state, {is_revealed = false, search_scope = ([]ec.Range)(nil)}, false)
	}, proc(data: rawptr, e: ^ui.Standard_Keyboard_Event) {
		w := cast(^Find_Widget)data
		if !is_key(e, .Tab) || !w.is_replace_visible do return
		if button_is_enabled(&w.replace_button) do dom.focus(w.replace_button.dom_node)
		else do eb.code_editor_focus(w.editor)
		dom.prevent_default(e.browser_event)
	})

	// Replace input
	w.replace_input_scope = pui.context_scoped_replace_input_create(w.editor.context_key_service, doc, nil, nil, {
		label                      = "Replace",
		placeholder                = "Replace",
		append_preserve_case_label = label_for(w, "", FIND_TOGGLE_PRESERVE_CASE_ID),
		history                    = history_get_or_create(&replace_history, services.storage) if options_of(w).replace_history == .Workspace else nil,
		flexible_height            = true,
		flexible_width             = true,
		flexible_max_height        = 118.0,
		show_history_hint_data     = w,
		show_history_hint          = show_history_hint,
		input_box_styles           = pui.DEFAULT_INPUT_BOX_STYLES,
		toggle_styles              = pui.DEFAULT_TOGGLE_STYLES,
		hover_lifecycle_options    = {group_id = "find-widget"},
	}, true)
	w.replace_input = w.replace_input_scope.input
	ui.replace_input_set_preserve_case(w.replace_input, w.state.preserve_case)
	base.store_add(&w.store, base.subscribe(&w.replace_input.on_key_down, w, proc(data: rawptr, e: ^ui.Standard_Keyboard_Event) {
		on_replace_input_key_down(cast(^Find_Widget)data, e)
	}))
	base.store_add(&w.store, base.subscribe(&w.replace_input.input_box.on_did_change, w, proc(data: rawptr, _: string) {
		w := cast(^Find_Widget)data
		find_state_change(w.state, {replace_string = dom.control_value(w.replace_input.input_box.input)}, false)
	}))
	base.store_add(&w.store, base.subscribe(&w.replace_input.input_box.on_did_height_change, w, proc(data: rawptr, _: f64) {
		w := cast(^Find_Widget)data
		if w.is_replace_visible && try_update_height(w) do show_view_zone(w)
	}))
	base.store_add(&w.store, base.subscribe(&w.replace_input.on_did_option_change, w, proc(data: rawptr, _: bool) {
		w := cast(^Find_Widget)data
		find_state_change(w.state, {preserve_case = ui.replace_input_get_preserve_case(w.replace_input)}, true)
	}))
	base.store_add(&w.store, base.subscribe(&w.replace_input.on_preserve_case_key_down, w, proc(data: rawptr, e: ^ui.Standard_Keyboard_Event) {
		w := cast(^Find_Widget)data
		if !is_key(e, .Tab) do return
		if button_is_enabled(&w.previous_button) do dom.focus(w.previous_button.dom_node)
		else if button_is_enabled(&w.next_button) do dom.focus(w.next_button.dom_node)
		else if ui.toggle_is_enabled(w.toggle_selection_find) do ui.toggle_focus(w.toggle_selection_find)
		else if button_is_enabled(&w.close_button) do dom.focus(w.close_button.dom_node)
		dom.prevent_default(e.browser_event)
	}))

	button_init(&w.replace_button, doc, label_for(w, "Replace", FIND_REPLACE_ONE_ID), icon_class(FIND_REPLACE_ICON), w, proc(data: rawptr) {
		w := cast(^Find_Widget)data
		w.delegate.replace(w.delegate.data)
	}, proc(data: rawptr, e: ^ui.Standard_Keyboard_Event) {
		w := cast(^Find_Widget)data
		if !is_key(e, .Tab, {.Shift}) do return
		dom.focus(w.close_button.dom_node)
		dom.prevent_default(e.browser_event)
	})
	button_init(&w.replace_all_button, doc, label_for(w, "Replace All", FIND_REPLACE_ALL_ID), icon_class(FIND_REPLACE_ALL_ICON), w, proc(data: rawptr) {
		w := cast(^Find_Widget)data
		w.delegate.replace_all(w.delegate.data)
	})

	replace_part := dom.create_element(doc, "div")
	dom.set_class_name(replace_part, "replace-part")
	dom.append_child(replace_part, w.replace_input.dom_node)
	replace_actions := dom.create_element(doc, "div")
	dom.set_class_name(replace_actions, "replace-actions")
	dom.append_child(replace_part, replace_actions)
	dom.append_children(replace_actions, w.replace_button.dom_node, w.replace_all_button.dom_node)

	// Toggle replace button
	button_init(&w.toggle_replace_button, doc, "Toggle Replace", "codicon toggle left", w, proc(data: rawptr) {
		w := cast(^Find_Widget)data
		find_state_change(w.state, {is_replace_revealed = !w.is_replace_visible}, false)
		if w.is_replace_visible {
			ui.replace_input_set_width(w.replace_input, ui.get_total_width(w.find_input.dom_node))
			ui.input_box_layout(w.replace_input.input_box)
		}
		show_view_zone(w)
	})
	button_set_expanded(&w.toggle_replace_button, w.is_replace_visible)

	// Widget
	w.dom_node = dom.node_retain(dom.create_element(doc, "div"))
	dom.set_class_name(w.dom_node, "editor-widget find-widget")
	dom.style_set_px(w.dom_node, .Margin_Top, MARGIN_TOP)
	dom.set_attribute(w.dom_node, "aria-hidden", "true")
	dom.set_attribute(w.dom_node, "aria-label", "Find / Replace")
	dom.set_attribute(w.dom_node, "role", "dialog")
	dom.style_set_px(w.dom_node, .Width, INITIAL_WIDTH)
	dom.append_children(w.dom_node, w.toggle_replace_button.dom_node, find_part, w.close_button.dom_node, replace_part)

	w.sash = ui.sash_create(w.dom_node, {data = w, get_position = proc(_: rawptr, _: ^ui.Sash) -> f64 {return 0}}, {orientation = .Vertical, size = 2.0})
	w.sash_original_width = INITIAL_WIDTH
	base.store_add(&w.store, base.subscribe(&w.sash.on_did_start, w, proc(data: rawptr, _: ui.Sash_Event) {
		w := cast(^Find_Widget)data
		w.sash_original_width = ui.get_total_width(w.dom_node)
	}))
	base.store_add(&w.store, base.subscribe(&w.sash.on_did_change, w, proc(data: rawptr, e: ui.Sash_Event) {
		w := cast(^Find_Widget)data
		w.resized = true
		width := w.sash_original_width + e.start_x - e.current_x
		if width < INITIAL_WIDTH do return // narrow down the find widget should be handled by CSS.
		max_width, _, _ := strconv.parse_f64_prefix(dom.computed_value(w.dom_node, "max-width"))
		if width > max_width do return
		set_widget_width(w, width)
		try_update_height(w)
	}))
	base.store_add(&w.store, base.subscribe(&w.sash.on_did_reset, w, proc(data: rawptr, _: struct{}) {
		// users double click on the sash
		w := cast(^Find_Widget)data
		current_width := ui.get_total_width(w.dom_node)
		// The editor is narrow and the width of the find widget is controlled fully by CSS.
		if current_width < INITIAL_WIDTH do return
		width := f64(INITIAL_WIDTH)
		if !w.resized || current_width == INITIAL_WIDTH {
			// 1. never resized before, double click should maximizes it
			// 2. users resized it already but its width is the same as default
			layout_info := eb.code_editor_get_layout_info(w.editor)
			width = f64(layout_info.width - 28 - layout_info.minimap.minimap_width - 15)
			w.resized = true
		}
		set_widget_width(w, width)
	}))
}

@(private = "file")
set_widget_width :: proc(w: ^Find_Widget, width: f64) {
	dom.style_set_px(w.dom_node, .Width, width)
	if w.is_replace_visible do ui.replace_input_set_width(w.replace_input, ui.get_total_width(w.find_input.dom_node))
	ui.input_box_layout(w.find_input.input_box)
}

@(private = "file")
update_accessibility_support :: proc(w: ^Find_Widget) {
	ui.find_input_set_focus_input_on_option_click(w.find_input, eb.code_editor_get_options(w.editor).accessibility_support != .Enabled)
	update_find_input_aria_label(w)
}

@(private = "file")
update_find_input_aria_label :: proc(w: ^Find_Widget) {
	find_label, replace_label := "Find", "Replace"
	services := w.editor.services
	if !w.accessibility_hint_announced &&
	   platform.configuration_service_get_bool(services.configuration, "accessibility.verbosity.find") &&
	   services.accessibility != nil && services.accessibility.is_screen_reader_optimized(services.accessibility.data) {
		keybinding := platform.keybinding_service_lookup_keybinding(services.keybindings, "editor.action.accessibilityHelp").? or_else {}
		if keybinding.get_aria_label != nil {
			if label, ok := keybinding.get_aria_label(keybinding.data, context.temp_allocator).?; ok && label != "" {
				find_label = fmt.tprintf("%s, Press %s for accessibility help", find_label, label)
				replace_label = fmt.tprintf("%s, Press %s for accessibility help", replace_label, label)
			}
		}
		w.accessibility_hint_announced = true
		// Schedule reset to plain labels after initial announcement
		base.clear_timeout(w.label_reset_timeout)
		w.label_reset_timeout = base.set_timeout(1000, w, proc(data: rawptr) {
			w := cast(^Find_Widget)data
			w.label_reset_timeout = 0
			if !w.is_visible do return
			ui.input_box_set_aria_label(w.find_input.input_box, "Find")
			ui.input_box_set_aria_label(w.replace_input.input_box, "Replace")
		})
	}
	ui.input_box_set_aria_label(w.find_input.input_box, find_label)
	ui.input_box_set_aria_label(w.replace_input.input_box, replace_label)
}

// ----- View state

// {widgetViewZoneVisible: boolean, scrollTop: number}
@(private)
find_widget_get_view_state :: proc(w: ^Find_Widget, allocator := context.allocator) -> base.Js_Value {
	scroll_top := eb.code_editor_get_scroll_top(w.editor)
	state := base.js_object_create(allocator)
	base.js_object_set(state, "widgetViewZoneVisible", w.has_view_zone && w.view_zone_id != "" && w.view_zone.height_in_px.? > scroll_top)
	base.js_object_set(state, "scrollTop", scroll_top)
	return state
}

@(private)
find_widget_set_view_state :: proc(w: ^Find_Widget, state: base.Js_Value) {
	object, ok := state.(^base.Js_Object)
	if !ok do return
	visible, _ := base.js_object_get(object, "widgetViewZoneVisible").(bool)
	scroll_top, _ := base.js_object_get(object, "scrollTop").(f64)
	if visible do layout_view_zone(w, scroll_top) // we should add the view zone
}
