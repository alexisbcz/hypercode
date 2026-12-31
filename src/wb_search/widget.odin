// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/search/browser/{searchWidget,patternInputWidget}.ts (MIT)
// The boxes above the results: query, replacement, files to include and to exclude. The view and the search editor share them.
package wb_search

import "core:strconv"
import "core:strings"
import "hc:base"
import "hc:dom"
import "hc:platform"
import pui "hc:platform_ui"
import ui "hc:base_ui"
import wb "hc:workbench"

@(private)
Search_Widget_Options :: struct {
	is_editor: bool, // no replacement; a box for context lines
}

// Everything that a search depends on. Strings are borrowed.
@(private)
Widget_State :: struct {
	query, replace, include, exclude: string,
	is_regex, match_case, whole_word, preserve_case: bool,
	only_open_editors: bool,
	ignore_exclude_settings: bool,
	context_lines: int,
	show_replace, show_details: bool,
}

@(private)
Search_Widget :: struct {
	w:              ^wb.Workbench,
	keys:           ^platform.Context_Key_Service, // borrowed
	options:        Search_Widget_Options,
	element:        ^dom.Element, // owned
	find:           ^pui.Context_Scoped_Find_Input,
	replace:        ^pui.Context_Scoped_Replace_Input,
	include, exclude: ^pui.Context_Scoped_History_Input_Box,
	context_lines:  ^ui.Input_Box, // or nil
	replace_row:    ^dom.Element,
	details:        ^dom.Element,
	toggle_replace: ^dom.Element, // buttons
	toggle_details: ^dom.Element,
	replace_all:    ^dom.Element,
	open_editors:   ^ui.Toggle,
	use_excludes:   ^ui.Toggle, // checked = the settings hide files
	show_replace, show_details: bool,
	error:          string, // owned: about the query
	path_error:     string, // owned: about the paths
	quiet:          int, // changes by the program
	typing_timer:   base.Timer,
	store:          base.Disposable_Store,
	data:           rawptr,
	on_search:      proc(data: rawptr, typing: bool), // the query or the files changed; `typing`: maybe not finished
	on_replace_changed: proc(data: rawptr),
	on_replace_all: proc(data: rawptr),
	on_cancel:      proc(data: rawptr),
	on_layout:      proc(data: rawptr), // the height changed
	// Context keys
	input_focus, find_focus, replace_focus, include_focus, exclude_focus, replace_active: platform.Context_Key,
}

@(private = "file")
Button :: struct {
	widget: ^Search_Widget,
	click:  proc(s: ^Search_Widget),
}

@(private)
search_widget_create :: proc(w: ^wb.Workbench, parent: ^dom.Element, keys: ^platform.Context_Key_Service, options: Search_Widget_Options, data: rawptr) -> ^Search_Widget {
	h := heap()
	s := new(Search_Widget, h)
	s.w, s.keys, s.options, s.data = w, keys, options, data
	s.store.items.allocator = h
	doc := parent.doc
	bind :: proc(s: ^Search_Widget, key: string) -> platform.Context_Key {return platform.context_key_service_create_key(s.keys, key, false)}
	s.input_focus, s.find_focus, s.replace_focus = bind(s, "inputBoxFocus"), bind(s, "searchInputBoxFocus"), bind(s, "replaceInputBoxFocus")
	s.include_focus, s.exclude_focus, s.replace_active = bind(s, "patternIncludesInputBoxFocus"), bind(s, "patternExcludesInputBoxFocus"), bind(s, "replaceActive")

	s.element = wb.sh_element(doc, "search-widgets-container")
	dom.append_child(parent, s.element)
	provider := pui.context_view_provider(w.services)
	history_hint := proc(data: rawptr) -> bool {return platform.show_history_keybinding_hint((cast(^Search_Widget)data).w.services.keybindings)}
	key_label :: proc(s: ^Search_Widget, id: string) -> string {return wb.sh_with_keybinding(s.w, "", id)}

	// Query and replacement
	main := wb.sh_append(s.element, "search-widget")
	if !options.is_editor {
		s.toggle_replace = icon_button(s, main, "toggle-replace-button", base.CODICON_CHEVRON_RIGHT, "Toggle Replace", proc(s: ^Search_Widget) {
			search_widget_set_replace_visible(s, !s.show_replace)
			if s.show_replace do ui.replace_input_focus(s.replace.input)
			else do ui.find_input_focus(s.find.input)
		})
	}
	rows := wb.sh_append(main, "search-rows")
	find_row := wb.sh_append(rows, "search-container input-box")
	s.find = pui.context_scoped_find_input_create(keys, doc, find_row, provider, {
		label = "Search: Type Search Term and press Enter to search",
		placeholder = "Search",
		append_case_sensitive_label = key_label(s, "toggleSearchCaseSensitive"),
		append_whole_words_label = key_label(s, "toggleSearchWholeWord"),
		append_regex_label = key_label(s, "toggleSearchRegex"),
		validation = {s, validate},
		flexible_height = true,
		flexible_max_height = 134.0,
		show_common_find_toggles = true,
		show_history_hint_data = s,
		show_history_hint = history_hint,
		input_box_styles = pui.DEFAULT_INPUT_BOX_STYLES,
		toggle_styles = pui.DEFAULT_TOGGLE_STYLES,
	})
	find_box := &s.find.input.input_box.input_box
	listen_focus(s, find_box.input, on_find_focus, on_find_blur)
	base.store_add(&s.store, base.subscribe(&find_box.on_did_change, s, proc(data: rawptr, _: string) {
		s := cast(^Search_Widget)data
		wb.sh_assign(&s.error, "")
		typed(s)
	}))
	base.store_add(&s.store, base.subscribe(&find_box.on_did_height_change, s, proc(data: rawptr, _: f64) {layout_changed(cast(^Search_Widget)data)}))
	base.store_add(&s.store, base.subscribe(&s.find.input.on_did_option_change, s, proc(data: rawptr, _: bool) {
		s := cast(^Search_Widget)data
		if s.quiet == 0 do submit(s, false)
	}))
	base.store_add(&s.store, base.subscribe(&s.find.input.on_key_down, s, proc(data: rawptr, e: ^ui.Standard_Keyboard_Event) {
		s := cast(^Search_Widget)data
		on_box_key(s, e.browser_event, &s.find.input.input_box.input_box, true)
	}))

	if !options.is_editor {
		s.replace_row = wb.sh_append(rows, "replace-container")
		box := wb.sh_append(s.replace_row, "replace-input input-box")
		s.replace = pui.context_scoped_replace_input_create(keys, doc, box, provider, {
			label = "Replace: Type replace term and press Enter to preview",
			placeholder = "Replace",
			append_preserve_case_label = key_label(s, "toggleSearchPreserveCase"),
			flexible_height = true,
			flexible_max_height = 134.0,
			show_history_hint_data = s,
			show_history_hint = history_hint,
			input_box_styles = pui.DEFAULT_INPUT_BOX_STYLES,
			toggle_styles = pui.DEFAULT_TOGGLE_STYLES,
		}, true)
		replace_box := &s.replace.input.input_box.input_box
		listen_focus(s, replace_box.input, on_replace_focus, on_replace_blur)
		base.store_add(&s.store, base.subscribe(&replace_box.on_did_change, s, proc(data: rawptr, _: string) {replace_changed(cast(^Search_Widget)data)}))
		base.store_add(&s.store, base.subscribe(&replace_box.on_did_height_change, s, proc(data: rawptr, _: f64) {layout_changed(cast(^Search_Widget)data)}))
		base.store_add(&s.store, base.subscribe(&s.replace.input.on_did_option_change, s, proc(data: rawptr, _: bool) {replace_changed(cast(^Search_Widget)data)}))
		base.store_add(&s.store, base.subscribe(&s.replace.input.on_key_down, s, proc(data: rawptr, e: ^ui.Standard_Keyboard_Event) {
			s := cast(^Search_Widget)data
			on_box_key(s, e.browser_event, &s.replace.input.input_box.input_box, true)
		}))
		s.replace_all = icon_button(s, s.replace_row, "replace-all-button", base.CODICON_REPLACE_ALL, wb.sh_with_keybinding(w, "Replace All", "search.action.replaceAll"), proc(s: ^Search_Widget) {
			if !dom.has_class(s.replace_all, "disabled") && s.on_replace_all != nil do s.on_replace_all(s.data)
		})
		search_widget_set_replace_all_enabled(s, false)
		wb.sh_show(s.replace_row, false)
	}

	// The files
	more := wb.sh_append(s.element, "query-details-row")
	s.toggle_details = icon_button(s, more, "more", base.CODICON_ELLIPSIS, wb.sh_with_keybinding(w, "Toggle Search Details", "workbench.action.search.toggleQueryDetails"), proc(s: ^Search_Widget) {
		search_widget_set_details_visible(s, !s.show_details)
		if s.show_details do ui.input_box_focus(&s.include.input.input_box)
		else do ui.find_input_focus(s.find.input)
	})
	s.details = wb.sh_append(s.element, "query-details")
	pattern_box :: proc(s: ^Search_Widget, provider: ui.Context_View_Provider, title, label, hint: string, focus, blur: proc(data: rawptr, _: ^dom.Event)) -> (box: ^pui.Context_Scoped_History_Input_Box, row: ^dom.Element) {
		group := wb.sh_append(s.details, "file-types")
		dom.set_text_utf8(wb.sh_append(group, "", "h4"), title)
		row = wb.sh_append(group, "pattern-row")
		holder := wb.sh_append(row, "input-box")
		box = pui.context_scoped_history_input_box_create(s.keys, holder, provider, {
			placeholder = hint, aria_label = label, tooltip = hint, show_history_hint_data = s,
			show_history_hint = proc(data: rawptr) -> bool {return platform.show_history_keybinding_hint((cast(^Search_Widget)data).w.services.keybindings)},
			input_box_styles = pui.DEFAULT_INPUT_BOX_STYLES,
		})
		listen_focus(s, box.input.input_box.input, focus, blur)
		base.store_add(&s.store, base.subscribe(&box.input.input_box.on_did_change, s, proc(data: rawptr, _: string) {
			s := cast(^Search_Widget)data
			wb.sh_assign(&s.path_error, "")
			typed(s)
		}))
		return
	}
	row: ^dom.Element
	s.include, row = pattern_box(s, provider, "files to include", "Files to Include: Type a glob or a path, separated by commas", "e.g. *.ts, src/**/include", on_include_focus, on_include_blur)
	wb.sh_listen(&s.store, s.include.input.input_box.input, .Key_Down, s, proc(data: rawptr, e: ^dom.Event) {
		s := cast(^Search_Widget)data
		on_box_key(s, e, &s.include.input.input_box, false)
	})
	s.open_editors = ui.toggle_create(doc, {styles = pui.DEFAULT_TOGGLE_STYLES, icon = base.CODICON_BOOK, title = "Search only in Open Editors"})
	dom.append_child(row, s.open_editors.dom_node)
	s.exclude, row = pattern_box(s, provider, "files to exclude", "Files to Exclude: Type a glob or a path, separated by commas", "e.g. *.ts, src/**/exclude", on_exclude_focus, on_exclude_blur)
	wb.sh_listen(&s.store, s.exclude.input.input_box.input, .Key_Down, s, proc(data: rawptr, e: ^dom.Event) {
		s := cast(^Search_Widget)data
		on_box_key(s, e, &s.exclude.input.input_box, false)
	})
	s.use_excludes = ui.toggle_create(doc, {styles = pui.DEFAULT_TOGGLE_STYLES, icon = base.CODICON_EXCLUDE, title = "Use Exclude Settings and Ignore Files", is_checked = true})
	dom.append_child(row, s.use_excludes.dom_node)
	for toggle in ([2]^ui.Toggle{s.open_editors, s.use_excludes}) do base.store_add(&s.store, base.subscribe(&toggle.on_change, s, proc(data: rawptr, _: bool) {submit(cast(^Search_Widget)data, false)}))

	if options.is_editor {
		group := wb.sh_append(s.details, "file-types context-lines")
		dom.set_text_utf8(wb.sh_append(group, "", "h4"), "context lines")
		s.context_lines = ui.input_box_create(group, provider, {type = "number", aria_label = "Context Lines", input_box_styles = pui.DEFAULT_INPUT_BOX_STYLES})
		dom.set_attribute(s.context_lines.input, "min", "0")
		base.store_add(&s.store, base.subscribe(&s.context_lines.on_did_change, s, proc(data: rawptr, _: string) {typed(cast(^Search_Widget)data)}))
	}
	wb.sh_show(s.details, false)
	return s
}

@(private)
search_widget_destroy :: proc(s: ^Search_Widget) {
	if s == nil do return
	base.clear_timeout(s.typing_timer)
	base.store_destroy(&s.store)
	pui.context_scoped_find_input_destroy(s.find)
	if s.replace != nil do pui.context_scoped_replace_input_destroy(s.replace)
	pui.context_scoped_history_input_box_destroy(s.include)
	pui.context_scoped_history_input_box_destroy(s.exclude)
	if s.context_lines != nil do ui.input_box_destroy(s.context_lines)
	ui.toggle_destroy(s.open_editors)
	ui.toggle_destroy(s.use_excludes)
	delete(s.error, heap())
	delete(s.path_error, heap())
	node := cast(^dom.Node)s.element
	wb.sh_release(&node)
	wb.sh_free_later(s)
}

@(private = "file")
icon_button :: proc(s: ^Search_Widget, parent: ^dom.Element, class: string, icon: base.Theme_Icon, label: string, click: proc(s: ^Search_Widget)) -> ^dom.Element {
	el := wb.sh_append(parent, class)
	dom.add_class(el, "search-button")
	dom.add_class(el, base.theme_icon_as_class_name(icon, context.temp_allocator))
	dom.set_attribute(el, "role", "button")
	dom.set_attribute(el, "tabindex", "0")
	dom.set_attribute(el, "title", label)
	dom.set_attribute(el, "aria-label", label)
	b := new_clone(Button{s, click}, heap())
	wb.sh_listen(&s.store, el, .Click, b, proc(data: rawptr, e: ^dom.Event) {
		b := cast(^Button)data
		dom.prevent_default(e)
		b.click(b.widget)
	})
	wb.sh_listen(&s.store, el, .Key_Down, b, proc(data: rawptr, e: ^dom.Event) {
		b := cast(^Button)data
		if e.key != "Enter" && e.key != " " do return
		dom.prevent_default(e)
		dom.stop_propagation(e)
		b.click(b.widget)
	})
	base.store_add(&s.store, base.to_disposable(b, proc(data: rawptr) {free(data, heap())}))
	return el
}

// Focus ---------------------------------------------------------------------------------------------------------------

@(private = "file")
listen_focus :: proc(s: ^Search_Widget, el: ^dom.Element, focus, blur: proc(data: rawptr, _: ^dom.Event)) {
	wb.sh_listen(&s.store, el, .Focus, s, focus)
	wb.sh_listen(&s.store, el, .Blur, s, blur)
}

@(private = "file")
set_focus :: proc(s: ^Search_Widget, key: platform.Context_Key, focused: bool) {
	platform.context_key_set(s.input_focus, focused)
	platform.context_key_set(key, focused)
}
@(private = "file")
on_find_focus :: proc(data: rawptr, _: ^dom.Event) {
	s := cast(^Search_Widget)data
	set_focus(s, s.find_focus, true)
	// Another application may have set it
	if !s.options.is_editor && wb.sh_bool(s.w, "search.globalFindClipboard", false) {
		text := base.utf16_to_string(platform.clipboard_service_read_find_text(s.w.services.clipboard, context.temp_allocator), context.temp_allocator)
		if text != "" && text != ui.find_input_get_value(s.find.input) {
			ui.find_input_set_value(s.find.input, text)
			ui.find_input_select(s.find.input)
		}
	}
}
@(private = "file")
on_find_blur :: proc(data: rawptr, _: ^dom.Event) {set_focus(cast(^Search_Widget)data, (cast(^Search_Widget)data).find_focus, false)}
@(private = "file")
on_replace_focus :: proc(data: rawptr, _: ^dom.Event) {set_focus(cast(^Search_Widget)data, (cast(^Search_Widget)data).replace_focus, true)}
@(private = "file")
on_replace_blur :: proc(data: rawptr, _: ^dom.Event) {set_focus(cast(^Search_Widget)data, (cast(^Search_Widget)data).replace_focus, false)}
@(private = "file")
on_include_focus :: proc(data: rawptr, _: ^dom.Event) {set_focus(cast(^Search_Widget)data, (cast(^Search_Widget)data).include_focus, true)}
@(private = "file")
on_include_blur :: proc(data: rawptr, _: ^dom.Event) {set_focus(cast(^Search_Widget)data, (cast(^Search_Widget)data).include_focus, false)}
@(private = "file")
on_exclude_focus :: proc(data: rawptr, _: ^dom.Event) {set_focus(cast(^Search_Widget)data, (cast(^Search_Widget)data).exclude_focus, true)}
@(private = "file")
on_exclude_blur :: proc(data: rawptr, _: ^dom.Event) {set_focus(cast(^Search_Widget)data, (cast(^Search_Widget)data).exclude_focus, false)}

@(private)
search_widget_focus :: proc(s: ^Search_Widget, select := true) {
	ui.find_input_focus(s.find.input)
	if select do ui.find_input_select(s.find.input)
}

@(private = "file")
boxes_of :: proc(s: ^Search_Widget) -> []^ui.Input_Box {
	out := make([dynamic]^ui.Input_Box, context.temp_allocator)
	append(&out, &s.find.input.input_box.input_box)
	if s.show_replace do append(&out, &s.replace.input.input_box.input_box)
	if s.show_details {
		append(&out, &s.include.input.input_box, &s.exclude.input.input_box)
		if s.context_lines != nil do append(&out, s.context_lines)
	}
	return out[:]
}

// false: there is no box in that direction.
@(private)
search_widget_focus_neighbour :: proc(s: ^Search_Widget, forward: bool) -> bool {
	boxes := boxes_of(s)
	for box, i in boxes do if ui.input_box_has_focus(box) {
		next := i + (1 if forward else -1)
		if next < 0 || next >= len(boxes) do return false
		ui.input_box_focus(boxes[next])
		ui.input_box_select(boxes[next])
		return true
	}
	return false
}

@(private)
search_widget_focus_last :: proc(s: ^Search_Widget) {
	boxes := boxes_of(s)
	ui.input_box_focus(boxes[len(boxes) - 1])
}

// Changes -------------------------------------------------------------------------------------------------------------

@(private = "file")
validate :: proc(data: rawptr, _: string) -> Maybe(ui.Input_Message) {
	s := cast(^Search_Widget)data
	if s.error == "" do return nil
	return ui.Input_Message{content = s.error, type = .Error}
}

// Shows what is wrong with the query; "" takes the message away. `about_paths`: it is about the files to include or exclude.
@(private)
search_widget_set_error :: proc(s: ^Search_Widget, message: string, about_paths := false) {
	wb.sh_assign(&s.error, "" if about_paths else message)
	ui.find_input_validate(s.find.input)
	had_path_error := s.path_error != ""
	wb.sh_assign(&s.path_error, message if about_paths else "")
	if s.path_error != "" {
		if !s.show_details do search_widget_set_details_visible(s, true)
		ui.input_box_show_message(&s.include.input.input_box, {content = s.path_error, type = .Error})
	} else if had_path_error {
		ui.input_box_hide_message(&s.include.input.input_box)
	}
}

@(private = "file")
layout_changed :: proc(s: ^Search_Widget) {
	if s.on_layout != nil do s.on_layout(s.data)
}

@(private = "file")
typed :: proc(s: ^Search_Widget) {
	if s.quiet > 0 || !wb.sh_bool(s.w, "search.searchOnType", true) do return
	base.clear_timeout(s.typing_timer)
	delay := wb.sh_number(s.w, "search.searchOnTypeDebouncePeriod", 300)
	// A single letter finds nearly everything: wait for more
	if len(ui.find_input_get_value(s.find.input)) == 1 do delay *= 2
	s.typing_timer = base.set_timeout(clamp(delay, 0, 10000), s, proc(data: rawptr) {
		s := cast(^Search_Widget)data
		s.typing_timer = 0
		if s.on_search != nil do s.on_search(s.data, true)
	})
}

@(private = "file")
submit :: proc(s: ^Search_Widget, with_history: bool) {
	base.clear_timeout(s.typing_timer)
	s.typing_timer = 0
	if with_history do search_widget_remember(s)
	if s.on_search != nil do s.on_search(s.data, false)
}

@(private = "file")
replace_changed :: proc(s: ^Search_Widget) {
	if s.quiet == 0 && s.on_replace_changed != nil do s.on_replace_changed(s.data)
}

@(private = "file")
on_box_key :: proc(s: ^Search_Widget, e: ^dom.Event, box: ^ui.Input_Box, has_lines: bool) {
	if e.is_composing do return
	switch e.key {
	case "Enter":
		if has_lines && (e.shift_key || e.ctrl_key) && !e.meta_key && !e.alt_key {
			ui.input_box_insert_at_cursor(box, "\n")
		} else if !e.meta_key && !e.alt_key {
			submit(s, true)
		} else do return
		dom.prevent_default(e)
	case "Escape":
		if s.on_cancel != nil do s.on_cancel(s.data) // others may use the key as well
	}
}

@(private)
search_widget_remember :: proc(s: ^Search_Widget) {
	ui.find_input_on_search_submit(s.find.input)
	if s.replace != nil do ui.replace_input_on_search_submit(s.replace.input)
	ui.history_input_box_add_to_history(s.include.input)
	ui.history_input_box_add_to_history(s.exclude.input)
}

@(private)
search_widget_set_replace_visible :: proc(s: ^Search_Widget, visible: bool) {
	if s.replace == nil || s.show_replace == visible do return
	s.show_replace = visible
	wb.sh_show(s.replace_row, visible)
	platform.context_key_set(s.replace_active, visible)
	dom.set_attribute(s.toggle_replace, "aria-expanded", "true" if visible else "false")
	dom.toggle_class(s.toggle_replace, "codicon-chevron-down", visible)
	dom.toggle_class(s.toggle_replace, "codicon-chevron-right", !visible)
	if visible do ui.input_box_layout(&s.replace.input.input_box.input_box)
	replace_changed(s)
	layout_changed(s)
}

@(private)
search_widget_set_details_visible :: proc(s: ^Search_Widget, visible: bool) {
	if s.show_details == visible do return
	s.show_details = visible
	wb.sh_show(s.details, visible)
	dom.set_attribute(s.toggle_details, "aria-expanded", "true" if visible else "false")
	layout_changed(s)
}

@(private)
search_widget_set_replace_all_enabled :: proc(s: ^Search_Widget, enabled: bool) {
	if s.replace_all == nil do return
	dom.toggle_class(s.replace_all, "disabled", !enabled)
	dom.set_attribute(s.replace_all, "aria-disabled", "false" if enabled else "true")
}

// Borrows from the temp allocator.
@(private)
search_widget_state :: proc(s: ^Search_Widget) -> (out: Widget_State) {
	copied :: proc(text: string) -> string {return strings.clone(text, context.temp_allocator)}
	find := s.find.input
	out.query = copied(ui.find_input_get_value(find))
	out.is_regex, out.match_case, out.whole_word = ui.find_input_get_regex(find), ui.find_input_get_case_sensitive(find), ui.find_input_get_whole_words(find)
	if s.replace != nil {
		out.replace = copied(ui.replace_input_get_value(s.replace.input))
		out.preserve_case = ui.replace_input_get_preserve_case(s.replace.input)
	}
	out.include = copied(strings.trim_space(ui.input_box_value(&s.include.input.input_box)))
	out.exclude = copied(strings.trim_space(ui.input_box_value(&s.exclude.input.input_box)))
	out.only_open_editors, out.ignore_exclude_settings = s.open_editors.checked, !s.use_excludes.checked
	if s.context_lines != nil do out.context_lines = clamp(strconv.parse_int(strings.trim_space(ui.input_box_value(s.context_lines)), 10) or_else 0, 0, 1000)
	out.show_replace, out.show_details = s.show_replace, s.show_details
	return
}

// Does not start a search.
@(private)
search_widget_set_state :: proc(s: ^Search_Widget, state: Widget_State) {
	s.quiet += 1
	find := s.find.input
	set_box :: proc(b: ^ui.Input_Box, value: string) {
		if ui.input_box_value(b) != value do ui.input_box_set_value(b, value)
	}
	set_box(&find.input_box.input_box, state.query)
	ui.find_input_set_regex(find, state.is_regex)
	ui.find_input_set_case_sensitive(find, state.match_case)
	ui.find_input_set_whole_words(find, state.whole_word)
	if s.replace != nil {
		set_box(&s.replace.input.input_box.input_box, state.replace)
		ui.replace_input_set_preserve_case(s.replace.input, state.preserve_case)
	}
	set_box(&s.include.input.input_box, state.include)
	set_box(&s.exclude.input.input_box, state.exclude)
	ui.toggle_set_checked(s.open_editors, state.only_open_editors)
	ui.toggle_set_checked(s.use_excludes, !state.ignore_exclude_settings)
	if s.context_lines != nil do set_box(s.context_lines, wb.sh_int(state.context_lines))
	search_widget_set_replace_visible(s, state.show_replace)
	search_widget_set_details_visible(s, state.show_details)
	s.quiet -= 1
	replace_changed(s)
}

@(private)
search_widget_request :: proc(s: ^Search_Widget) -> (r: Search_Request) {
	state := search_widget_state(s)
	r.text, r.is_regex, r.match_case, r.whole_word = state.query, state.is_regex, state.match_case, state.whole_word
	r.include, r.exclude = state.include, state.exclude
	r.only_open_editors, r.ignore_exclude_settings = state.only_open_editors, state.ignore_exclude_settings
	r.context_lines = state.context_lines if s.options.is_editor else -1
	return
}

@(private)
search_widget_layout :: proc(s: ^Search_Widget) {
	ui.input_box_layout(&s.find.input.input_box.input_box)
	if s.show_replace do ui.input_box_layout(&s.replace.input.input_box.input_box)
}

// History -------------------------------------------------------------------------------------------------------------

@(private = "file")
HISTORY_KEY :: "workbench.search.history"

@(private)
search_widget_load_history :: proc(s: ^Search_Widget) {
	t := context.temp_allocator
	stored, ok := platform.storage_service_get_object(s.w.services.storage, HISTORY_KEY, .Workspace, t).(^base.Js_Object)
	if !ok || stored == nil do return
	load :: proc(stored: ^base.Js_Object, key: string, box: ^ui.History_Input_Box) {
		array, is_array := base.js_object_get(stored, key).(^base.Js_Array)
		if !is_array || array == nil do return
		texts := make([dynamic]string, context.temp_allocator)
		for item in array.items do if text, is_text := item.(string); is_text do append(&texts, text)
		if len(texts) > 0 do ui.history_input_box_prepend_history(box, texts[:])
	}
	load(stored, "search", s.find.input.input_box)
	if s.replace != nil do load(stored, "replace", s.replace.input.input_box)
	load(stored, "include", s.include.input)
	load(stored, "exclude", s.exclude.input)
}

@(private)
search_widget_save_history :: proc(s: ^Search_Widget) {
	t := context.temp_allocator
	out := base.js_object_create(t)
	save :: proc(out: ^base.Js_Object, key: string, box: ^ui.History_Input_Box) {
		array := base.js_array_create(context.temp_allocator)
		for text in ui.history_input_box_get_history(box) do append(&array.items, base.Js_Value(text))
		base.js_object_set(out, key, array)
	}
	save(out, "search", s.find.input.input_box)
	if s.replace != nil do save(out, "replace", s.replace.input.input_box)
	save(out, "include", s.include.input)
	save(out, "exclude", s.exclude.input)
	platform.storage_service_store(s.w.services.storage, HISTORY_KEY, out, .Workspace, .User)
}

@(private)
search_widget_clear_history :: proc(s: ^Search_Widget) {
	ui.history_input_box_clear_history(s.find.input.input_box)
	if s.replace != nil do ui.history_input_box_clear_history(s.replace.input.input_box)
	ui.history_input_box_clear_history(s.include.input)
	ui.history_input_box_clear_history(s.exclude.input)
	platform.storage_service_store(s.w.services.storage, HISTORY_KEY, nil, .Workspace, .User)
}
