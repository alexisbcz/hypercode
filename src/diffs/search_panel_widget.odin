// Ported from pierre/packages/diffs/src/search/{SearchPanelWidget.ts,SearchSession.ts} and the search shortcuts of
// src/editor/command.ts (Apache-2.0)
// The find and replace panel. The host runs the search and reports matches; the panel owns the query and its controls.
package diffs

import "base:runtime"
import "hc:base"
import "hc:dom"

Search_Direction :: enum u8 {
	Next,
	Previous,
}

Search_Result :: struct {
	matches:   []Code_View_Search_Match, // borrowed until the host calls search_panel_widget_update_matches again
	preferred: Maybe(Code_View_Search_Match),
	searching: bool,
}

// Replaces text in the host's document. Without it the panel only finds.
Search_Replace_Handlers :: struct {
	data:          rawptr,
	// Returns the match that follows the replaced one, if the panel should move to it.
	replace_match: proc(data: rawptr, match: Code_View_Search_Match, params: Search_Params) -> Maybe(Code_View_Search_Match),
	replace_all:   proc(data: rawptr, matches: []Code_View_Search_Match, params: Search_Params),
}

// Fields to change; nil keeps the current value. Text is copied.
Search_Panel_Patch :: struct {
	text:           Maybe(string16),
	replace_text:   Maybe(string16),
	case_sensitive: Maybe(bool),
	whole_word:     Maybe(bool),
	regex:          Maybe(bool),
	mode:           Maybe(Search_Panel_Mode),
}

// Actions and observable state for one opening of Find. A custom panel gets it from render_search_panel. Valid until the
// panel's cleanup returns.
Search_Session :: struct {
	widget:     ^Search_Panel_Widget,
	state:      Search_Panel_State, // the latest state, with its own copy of the texts
	on_changed: base.Emitter(^Search_Session), // read `state`; `==` against the last value replaces upstream's selectors
}

// A custom panel's UI.
Search_Panel_View :: struct {
	element: ^dom.Element, // the host slots it over the top of the code; owned by the widget after this
	data:    rawptr,
	update:  proc(data: rawptr, state: Search_Panel_State), // after every change; may be nil
	focus:   proc(data: rawptr), // focus the find input and select its text
	cleanup: proc(data: rawptr), // once, when the panel closes; may be nil
}

Search_Panel_Renderer :: struct {
	data: rawptr,
	call: proc(data: rawptr, search: ^Search_Session) -> Search_Panel_View, // nil: the built-in panel
}

Search_Panel_Options :: struct {
	container_element:       ^dom.Element, // the panel is inserted before it
	render_search_panel:     Search_Panel_Renderer,
	theme_css:               string,
	unsafe_css:              string,
	default_query:           string16,
	defaults:                Search_Option_Defaults,
	mode:                    Search_Panel_Mode,
	replace:                 Maybe(Search_Replace_Handlers),

	data:                    rawptr, // for the callbacks below
	search:                  proc(data: rawptr, params: Search_Params) -> Search_Result,
	scroll_to_match:         proc(data: rawptr, match: Code_View_Search_Match, retain_focus: bool),
	// The current match was made current without scrolling to it: the next step goes to it instead of the one after. May be nil.
	match_needs_reveal:      proc(data: rawptr) -> bool,
	on_query_change:         proc(data: rawptr), // the text or the matching options changed; may be nil
	// Gets every new list of matches and returns the index of the current one.
	on_update:               proc(data: rawptr, result: Search_Result, skip_navigation: bool) -> Maybe(int),
	on_state_change:         proc(data: rawptr, state: Search_Panel_State), // may be nil
	on_before_navigate:      proc(data: rawptr), // bring the matches up to date; may be nil
	on_close:                proc(data: rawptr),
	on_panel_element_change: proc(data: rawptr, element, previous: ^dom.Element), // may be nil
}

Search_Panel_Widget :: struct {
	options:            Search_Panel_Options,
	doc:                ^dom.Document,
	host:               ^dom.Element, // retained
	panel:              ^dom.Element, // in the shadow root
	controls:           ^dom.Element, // what a custom panel registered; retained
	theme_style:        ^dom.Element,
	unsafe_style:       ^dom.Element,
	session:            Search_Session,
	params:             Search_Params, // owned
	requested_mode:     Search_Panel_Mode,
	matches:            []Code_View_Search_Match, // borrowed from the host
	current_index:      Maybe(int),
	searching:          bool,
	matches_updated:    bool,
	mounted:            bool,
	has_view:           bool,
	view:               Search_Panel_View,
	default_panel:      Default_Panel,
	publish_count:      int,
	closed:             bool,
	allocator:          runtime.Allocator,
}

@(private = "file")
Default_Panel :: struct {
	grid, input, input_box, count:                      ^dom.Element,
	replace_input, replace_box, replace_actions:        ^dom.Element,
	replace_button, replace_all_button, replace_toggle: ^dom.Element,
	previous, next, navigation:                         ^dom.Element,
	case_sensitive, whole_word, regex:                  ^dom.Element,
	shows_spinner:                                      bool,
}

// Creates the panel without showing it: search_panel_widget_mount. Texts in `options` are copied. The widget frees itself
// after search_panel_widget_clean_up or _close.
search_panel_widget_create :: proc(options: Search_Panel_Options, allocator := context.allocator) -> ^Search_Panel_Widget {
	w := new(Search_Panel_Widget, allocator)
	w.allocator = allocator
	w.options = options
	w.doc = options.container_element.doc
	w.requested_mode = options.mode
	w.params = search_params_clone({
		text           = options.default_query,
		case_sensitive = options.defaults.case_sensitive,
		whole_word     = options.defaults.whole_word,
		regex          = options.defaults.regex,
	}, allocator)
	w.options.default_query = ""
	// A query the panel opens with is searching until its first results arrive.
	w.searching = len(w.params.text) > 0
	w.session.widget = w
	w.session.state = read_state(w)
	w.session.state.params = search_params_clone(w.params, allocator)

	w.host = create_div(w.doc, "data-search-panel")
	dom.node_retain(w.host)
	shadow := dom.attach_shadow(w.host)
	add_style(shadow, #load("search_panel_widget.css", string))
	w.theme_style = add_style(shadow, options.theme_css)
	dom.set_attribute(w.theme_style, THEME_CSS_ATTRIBUTE, "")
	search_panel_widget_set_unsafe_css(w, options.unsafe_css)
	return w
}

@(private = "file")
add_style :: proc(root: ^dom.Node, css: string) -> ^dom.Element {
	style := dom.append_child(root, dom.create_element(root.doc, "style"))
	dom.set_text_utf8(style, css)
	return style
}

// Inserts the panel and reports its initial state. Separate from _create so that the host holds the panel before any
// callback can close it.
search_panel_widget_mount :: proc(w: ^Search_Panel_Widget, defer_initial_search := false) {
	if w.mounted || w.closed do return
	w.mounted = true
	shadow := dom.shadow_root(w.host)
	w.panel = dom.append_child(shadow, create_div(w.doc, "data-search-panel"))
	if renderer := w.options.render_search_panel; renderer.call != nil {
		view := renderer.call(renderer.data, &w.session)
		if w.closed {
			dom.destroy(view.element)
			if view.cleanup != nil do view.cleanup(view.data)
			return
		}
		w.view, w.has_view = view, true
		slot := dom.append_child(w.panel, dom.create_element(w.doc, "slot"))
		dom.set_attribute(slot, "name", "search-panel")
		dom.set_attribute(view.element, "slot", "search-panel")
		dom.append_child(w.host, view.element)
	} else {
		create_default_panel(w)
		w.has_view = true
	}
	dom.insert_before(w.options.container_element.parent, w.host, w.options.container_element)
	report(w)
	if w.closed do return
	focus_view(w)
	if w.closed do return
	if defer_initial_search do queue_render(w.doc, w, run_initialize_matches)
	else do initialize_matches(w)
}

search_panel_widget_host_element :: proc(w: ^Search_Panel_Widget) -> ^dom.Element {return w.host}

search_panel_widget_bounds :: proc(w: ^Search_Panel_Widget) -> dom.Box {
	element := panel_element(w)
	return dom.get_bounding_client_rect(element != nil ? element : w.host)
}

search_panel_widget_owns_event :: proc(w: ^Search_Panel_Widget, event: ^dom.Event) -> bool {
	for n in event.path do if n == w.host || (w.controls != nil && n == w.controls) do return true
	return false
}

search_panel_widget_set_theme_css :: proc(w: ^Search_Panel_Widget, css: string) {
	dom.set_text_utf8(w.theme_style, css)
}

search_panel_widget_set_unsafe_css :: proc(w: ^Search_Panel_Widget, css: string) {
	if css == "" {
		if w.unsafe_style != nil do dom.destroy(w.unsafe_style)
		w.unsafe_style = nil
		return
	}
	if w.unsafe_style == nil {
		w.unsafe_style = dom.create_element(w.doc, "style")
		dom.set_attribute(w.unsafe_style, UNSAFE_CSS_ATTRIBUTE, "")
		dom.insert_after(w.theme_style, w.unsafe_style)
	}
	dom.set_text_utf8(w.unsafe_style, wrap_unsafe_css(css, context.temp_allocator))
}

search_panel_widget_has_query :: proc(w: ^Search_Panel_Widget) -> bool {return len(w.params.text) > 0}
search_panel_widget_has_replace_handlers :: proc(w: ^Search_Panel_Widget) -> bool {return w.options.replace != nil}

// Gives the panel focus back without selecting its text.
search_panel_widget_focus :: proc(w: ^Search_Panel_Widget) {
	if !w.has_view do return
	if w.options.render_search_panel.call == nil do dom.focus(w.default_panel.input)
	else if !search_panel_widget_has_focus(w) do focus_view(w)
}

search_panel_widget_has_focus :: proc(w: ^Search_Panel_Widget) -> bool {
	element := panel_element(w)
	if element == nil do return false
	active := dom.active_element(w.doc)
	return active != nil && dom.contains_composed(element, active)
}

search_panel_widget_navigate :: proc(w: ^Search_Panel_Widget, direction: Search_Direction) {
	initialize_matches(w)
	if !w.closed do find_next_match(w, direction == .Previous, true)
}

search_panel_widget_set_query :: proc(w: ^Search_Panel_Widget, text: string16) {
	if text != w.params.text do search_session_set_state(&w.session, {text = text})
}

// Runs the search again and shows its result.
search_panel_widget_update_matches :: proc(w: ^Search_Panel_Widget, skip_navigation := false) {
	if w.closed || (w.options.render_search_panel.call != nil && !w.has_view) do return
	w.matches_updated = true
	result: Search_Result
	if len(w.params.text) > 0 do result = w.options.search(w.options.data, w.params)
	w.matches = result.matches
	w.searching = result.searching
	current := w.options.on_update(w.options.data, result, skip_navigation)
	if w.closed do return
	w.current_index = len(w.matches) > 0 ? current : nil
	publish(w)
}

search_panel_widget_set_mode :: proc(w: ^Search_Panel_Widget, mode: Search_Panel_Mode) {
	w.requested_mode = mode
	publish(w)
	if !w.closed do focus_view(w)
}

// `pending`: the target changed and its matches are not known yet.
search_panel_widget_set_replace_handlers :: proc(w: ^Search_Panel_Widget, handlers: Maybe(Search_Replace_Handlers), pending := false) {
	w.options.replace = handlers
	if pending {
		w.matches = nil
		w.current_index = nil
		w.searching = true
	}
	publish(w)
}

// Closes the panel as its close button does: the host hears about it while the panel is still in the page.
search_panel_widget_close :: proc(w: ^Search_Panel_Widget) {
	if w.closed do return
	w.options.on_close(w.options.data)
	search_panel_widget_clean_up(w)
}

// Removes the panel without calling on_close, for a host that clears its own state. Frees the widget once the current
// events are over.
search_panel_widget_clean_up :: proc(w: ^Search_Panel_Widget) {
	if w.closed do return
	search_session_set_panel_element(&w.session, nil)
	w.closed = true
	base.emitter_destroy(&w.session.on_changed)
	view := w.view
	had_view := w.has_view
	w.view, w.has_view = {}, false
	dequeue_render(w, run_initialize_matches)
	dom.remove(w.host)
	if had_view && view.cleanup != nil do view.cleanup(view.data)
	base.main_queue_post(w, proc(data: rawptr) {
		w := (^Search_Panel_Widget)(data)
		dom.node_release(w.host)
		search_params_destroy(&w.params, w.allocator)
		search_params_destroy(&w.session.state.params, w.allocator)
		free(w, w.allocator)
	})
}

// ---- the session: what a panel can do ----

// Updates the query, options, replace text or mode. Changing the query or an option searches again.
search_session_set_state :: proc(s: ^Search_Session, patch: Search_Panel_Patch) {
	w := s.widget
	if w.closed do return
	p := &w.params
	query_changed := false
	if text, ok := patch.text.?; ok && text != p.text {
		next := clone_text16(text, w.allocator)
		delete(transmute([]u16)p.text, w.allocator)
		p.text, query_changed = next, true
	}
	if text, ok := patch.replace_text.?; ok && text != p.replace_text {
		next := clone_text16(text, w.allocator)
		delete(transmute([]u16)p.replace_text, w.allocator)
		p.replace_text = next
	}
	if v, ok := patch.case_sensitive.?; ok && v != p.case_sensitive do p.case_sensitive, query_changed = v, true
	if v, ok := patch.whole_word.?; ok && v != p.whole_word do p.whole_word, query_changed = v, true
	if v, ok := patch.regex.?; ok && v != p.regex do p.regex, query_changed = v, true
	w.requested_mode = patch.mode.? or_else w.requested_mode
	// A renderer may set preferences before it returns its view.
	if w.options.render_search_panel.call != nil && !w.has_view {
		w.searching = len(p.text) > 0
		publish(w)
		return
	}
	if query_changed {
		if w.options.on_query_change != nil do w.options.on_query_change(w.options.data)
		search_panel_widget_update_matches(w)
	} else if patch.text != nil && !w.matches_updated do search_panel_widget_update_matches(w)
	else do publish(w)
}

// Selects the next or previous match, wrapping around.
search_session_navigate :: proc(s: ^Search_Session, direction: Search_Direction) {search_panel_widget_navigate(s.widget, direction)}

// Replaces the current match (or the next one) and moves past it.
search_session_replace :: proc(s: ^Search_Session) {
	w := s.widget
	handlers, ok := w.options.replace.?
	if w.closed || w.searching || !ok || len(w.params.text) == 0 || len(w.matches) == 0 do return
	current := w.matches[w.current_index.? or_else 0]
	if w.current_index == nil {
		find_next_match(w, false, true)
		// A listener can close Find or change what is searched.
		if w.closed || w.searching || w.options.replace != handlers do return
		at, has_current := w.current_index.?
		if !has_current || !code_view_search_matches_equal(w.matches[at], current) do return
	}
	next := handlers.replace_match(handlers.data, current, w.params)
	if w.closed do return
	if match, has_next := next.?; has_next do w.options.scroll_to_match(w.options.data, match, true)
	w.current_index = nil
	search_panel_widget_update_matches(w)
}

search_session_replace_all :: proc(s: ^Search_Session) {
	w := s.widget
	handlers, ok := w.options.replace.?
	if w.closed || w.searching || !ok || len(w.params.text) == 0 || len(w.matches) == 0 do return
	handlers.replace_all(handlers.data, w.matches, w.params)
	w.current_index = nil
	search_panel_widget_update_matches(w)
}

search_session_close :: proc(s: ^Search_Session) {search_panel_widget_close(s.widget)}

// Registers the element that wraps the controls of a custom panel that is not inside its view's element, so that focus is
// managed for it too. nil unregisters it.
search_session_set_panel_element :: proc(s: ^Search_Session, element: ^dom.Element) {
	w := s.widget
	previous := w.controls
	if previous == element || w.closed do return
	if element != nil do dom.node_retain(element)
	w.controls = element
	if w.options.on_panel_element_change != nil do w.options.on_panel_element_change(w.options.data, element, previous)
	if previous != nil do dom.node_release(previous)
}

// ---- keyboard shortcuts ----

Search_Shortcut :: enum u8 {
	None,
	Find,
	Replace,
	Next,
	Previous,
}

// cmd+f, cmd+opt+f, cmd+g and shift+cmd+g. A dead key for the physical F or G counts too.
resolve_search_shortcut :: proc(event: ^dom.Event) -> Search_Shortcut {
	if !event.meta_key || event.ctrl_key do return .None
	if !event.shift_key && (event.key == "f" || event.key == "F" || event.code == "KeyF") do return event.alt_key ? .Replace : .Find
	return resolve_find_again_shortcut(event)
}

resolve_find_again_shortcut :: proc(event: ^dom.Event) -> Search_Shortcut {
	if event.alt_key || !event.meta_key || event.ctrl_key do return .None
	if event.key == "g" || event.key == "G" || event.code == "KeyG" do return event.shift_key ? .Previous : .Next
	return .None
}

// ---- state ----

@(private = "file")
panel_element :: proc(w: ^Search_Panel_Widget) -> ^dom.Element {
	if w.controls != nil do return w.controls
	if w.options.render_search_panel.call != nil do return w.view.element
	return w.default_panel.grid
}

@(private = "file")
focus_view :: proc(w: ^Search_Panel_Widget) {
	if !w.has_view do return
	if w.options.render_search_panel.call == nil {
		dom.focus(w.default_panel.input)
		dom.control_select_all(w.default_panel.input)
	} else if w.view.focus != nil do w.view.focus(w.view.data)
}

@(private = "file")
read_state :: proc(w: ^Search_Panel_Widget) -> (state: Search_Panel_State) {
	state.params = w.params
	state.can_replace = w.options.replace != nil
	state.mode = state.can_replace ? w.requested_mode : .Find
	state.match_count = len(w.matches)
	state.searching = w.searching
	state.current_match_index = w.current_index
	return
}

@(private = "file")
publish :: proc(w: ^Search_Panel_Widget) {
	if w.closed do return
	next, current := read_state(w), &w.session.state
	if search_params_equal(next.params, current.params) && next.mode == current.mode && next.can_replace == current.can_replace &&
	   next.match_count == current.match_count && next.searching == current.searching && next.current_match_index == current.current_match_index {
		return
	}
	old := current.params
	next.params = search_params_clone(next.params, w.allocator)
	current^ = next
	search_params_destroy(&old, w.allocator)
	w.publish_count += 1
	count := w.publish_count
	base.fire(&w.session.on_changed, &w.session)
	// A listener may already have delivered a newer state.
	if !w.closed && w.publish_count == count do report(w)
}

@(private = "file")
report :: proc(w: ^Search_Panel_Widget) {
	count := w.publish_count
	if w.has_view {
		if w.options.render_search_panel.call == nil do update_default_panel(w)
		else if w.view.update != nil do w.view.update(w.view.data, w.session.state)
	}
	if w.closed || w.publish_count != count do return
	if w.options.on_state_change != nil do w.options.on_state_change(w.options.data, w.session.state)
}

@(private = "file")
run_initialize_matches :: proc(data: rawptr, time: f64) {initialize_matches((^Search_Panel_Widget)(data))}

// An input or a mount callback may already have run the first search.
@(private = "file")
initialize_matches :: proc(w: ^Search_Panel_Widget) {
	if !w.matches_updated && !w.closed do search_panel_widget_update_matches(w)
}

@(private = "file")
find_next_match :: proc(w: ^Search_Panel_Widget, previous := false, retain_focus := false) {
	if w.closed do return
	if w.options.on_before_navigate != nil do w.options.on_before_navigate(w.options.data)
	// The host reports to its own callbacks while it catches up, and one of them may close the panel.
	if w.closed do return
	count := len(w.matches)
	if count == 0 {
		w.current_index = nil
		publish(w)
		return
	}
	next := previous ? count - 1 : 0
	if current, ok := w.current_index.?; ok {
		if w.options.match_needs_reveal != nil && w.options.match_needs_reveal(w.options.data) do next = current
		else do next = (current + (previous ? -1 : 1) + count) % count
	}
	w.current_index = next
	w.options.scroll_to_match(w.options.data, w.matches[next], retain_focus)
	publish(w)
}

// ---- the built-in panel ----

@(private = "file")
create_default_panel :: proc(w: ^Search_Panel_Widget) {
	p := &w.default_panel
	b := dom.build_begin(w.doc)
	open :: proc(b: ^dom.Builder, tag: string, attributes: ..string) -> ^dom.Element {
		el := dom.build_open(b, tag)
		for name in attributes do dom.build_attr(b, name, "")
		return el
	}
	button :: proc(b: ^dom.Builder, w: ^Search_Panel_Widget, icon, label: string, click: proc(data: rawptr, e: ^dom.Event), size := 16, attribute := "") -> ^dom.Element {
		el := open(b, "button", "data-search-icon")
		dom.build_attr(b, "type", "button")
		if attribute != "" do dom.build_attr(b, attribute, "")
		dom.build_attr(b, "title", label)
		dom.build_attr(b, "aria-label", label)
		build_icon(b, icon, size, size, open = true)
		dom.build_attr(b, "aria-hidden", "true")
		dom.build_close(b)
		dom.build_close(b)
		dom.add_listener(el, .Click, w, click)
		return el
	}
	text_input :: proc(b: ^dom.Builder, attribute, placeholder: string) -> ^dom.Element {
		el := open(b, "input", attribute)
		dom.build_attr(b, "type", "text")
		dom.build_attr(b, "placeholder", placeholder)
		dom.build_close(b)
		return el
	}

	open(&b, "div", "data-editor-widget")
	p.grid = open(&b, "div", "data-search-grid")
	// The style sheet places the cells, so the order here only decides the tab order.
	p.replace_toggle = button(&b, w, "diffs-editor-icon-chevron", MESSAGE_TOGGLE_REPLACE, proc(data: rawptr, e: ^dom.Event) {
		w := (^Search_Panel_Widget)(data)
		if w.session.state.mode == .Replace {
			apply_mode(w, .Find)
		} else {
			apply_mode(w, .Replace)
			if !w.closed do dom.focus(w.default_panel.replace_input)
		}
	}, attribute = "data-replace-toggle")

	p.input_box = open(&b, "div", "data-input-box", "data-find")
	p.input = text_input(&b, "data-search", MESSAGE_SEARCH_PLACEHOLDER)
	p.count = open(&b, "div", "data-matches")
	dom.build_close(&b)
	dom.build_close(&b)

	p.replace_box = open(&b, "div", "data-input-box", "data-replace", "data-replace-cell")
	p.replace_input = text_input(&b, "data-replace", MESSAGE_REPLACE_PLACEHOLDER)
	dom.build_close(&b)

	p.replace_actions = open(&b, "div", "data-replace-actions", "data-replace-cell")
	p.replace_button = button(&b, w, "diffs-editor-icon-replace", MESSAGE_REPLACE_MATCH, proc(data: rawptr, e: ^dom.Event) {
		search_session_replace(&(^Search_Panel_Widget)(data).session)
	})
	p.replace_all_button = button(&b, w, "diffs-editor-icon-replace-all", MESSAGE_REPLACE_ALL_MATCHES, proc(data: rawptr, e: ^dom.Event) {
		search_session_replace_all(&(^Search_Panel_Widget)(data).session)
	})
	dom.build_close(&b)

	open(&b, "div", "data-search-toggles")
	p.case_sensitive = button(&b, w, "diffs-editor-icon-case", MESSAGE_MATCH_CASE, proc(data: rawptr, e: ^dom.Event) {
		s := &(^Search_Panel_Widget)(data).session
		search_session_set_state(s, {case_sensitive = !s.state.case_sensitive})
	}, 14)
	p.whole_word = button(&b, w, "diffs-editor-icon-whole-word", MESSAGE_WHOLE_WORD, proc(data: rawptr, e: ^dom.Event) {
		s := &(^Search_Panel_Widget)(data).session
		search_session_set_state(s, {whole_word = !s.state.whole_word})
	}, 14)
	p.regex = button(&b, w, "diffs-editor-icon-regex", MESSAGE_REGULAR_EXPRESSION, proc(data: rawptr, e: ^dom.Event) {
		s := &(^Search_Panel_Widget)(data).session
		search_session_set_state(s, {regex = !s.state.regex})
	}, 14)
	dom.build_close(&b)

	p.navigation = open(&b, "div", "data-search-nav")
	p.previous = button(&b, w, "diffs-editor-icon-arrow-up", MESSAGE_PREVIOUS_MATCH, proc(data: rawptr, e: ^dom.Event) {
		find_next_match((^Search_Panel_Widget)(data), true)
	})
	p.next = button(&b, w, "diffs-editor-icon-arrow-down", MESSAGE_NEXT_MATCH, proc(data: rawptr, e: ^dom.Event) {
		find_next_match((^Search_Panel_Widget)(data))
	})
	dom.build_close(&b)
	button(&b, w, "diffs-editor-icon-close", MESSAGE_CLOSE_SEARCH, proc(data: rawptr, e: ^dom.Event) {
		search_panel_widget_close((^Search_Panel_Widget)(data))
	}, attribute = "data-search-close")
	dom.build_close(&b)
	dom.build_close(&b)
	dom.build_append_to(&b, w.panel)

	dom.add_listener(p.input, .Input, w, proc(data: rawptr, e: ^dom.Event) {
		w := (^Search_Panel_Widget)(data)
		search_session_set_state(&w.session, {text = dom.control_value(w.default_panel.input)})
	})
	dom.add_listener(p.replace_input, .Input, w, proc(data: rawptr, e: ^dom.Event) {
		w := (^Search_Panel_Widget)(data)
		search_session_set_state(&w.session, {replace_text = dom.control_value(w.default_panel.replace_input)})
	})
	dom.add_listener(p.input, .Key_Down, w, proc(data: rawptr, e: ^dom.Event) {
		w := (^Search_Panel_Widget)(data)
		if e.is_composing do return
		shortcut := resolve_search_shortcut(e)
		if e.key == "Escape" {
			dom.prevent_default(e)
			search_panel_widget_close(w)
		} else if e.key == "Enter" {
			dom.prevent_default(e)
			find_next_match(w, e.shift_key, true)
		} else if shortcut == .Next || shortcut == .Previous {
			dom.prevent_default(e)
			find_next_match(w, shortcut == .Previous, true)
		} else if shortcut != .None {
			dom.prevent_default(e)
			apply_mode(w, shortcut == .Find ? .Find : .Replace)
		}
	})
	dom.add_listener(p.replace_input, .Key_Down, w, proc(data: rawptr, e: ^dom.Event) {
		w := (^Search_Panel_Widget)(data)
		if e.is_composing do return
		again := resolve_find_again_shortcut(e)
		if e.key == "Escape" {
			dom.prevent_default(e)
			search_panel_widget_close(w)
		} else if e.key == "Enter" {
			dom.prevent_default(e)
			search_session_replace(&w.session)
		} else if again != .None {
			dom.prevent_default(e)
			find_next_match(w, again == .Previous, true)
		}
	})
}

@(private = "file")
apply_mode :: proc(w: ^Search_Panel_Widget, mode: Search_Panel_Mode) {
	search_session_set_state(&w.session, {mode = mode})
	if !w.closed do focus_view(w)
}

@(private = "file")
update_default_panel :: proc(w: ^Search_Panel_Widget) {
	p, state := &w.default_panel, w.session.state
	if state.match_count == 0 && state.searching {
		// A spinner that already shows is kept: a new one would start turning from the beginning.
		if !p.shows_spinner {
			p.shows_spinner = true
			dom.set_attribute(p.count, "data-searching", "")
			dom.set_attribute(p.count, "aria-label", MESSAGE_SEARCHING)
			b := dom.build_begin(w.doc)
			build_icon(&b, "diffs-editor-icon-loader", open = true)
			dom.build_attr(&b, "aria-hidden", "true")
			dom.build_close(&b)
			dom.build_replace_children(&b, p.count)
		}
	} else {
		if p.shows_spinner {
			p.shows_spinner = false
			dom.remove_attribute(p.count, "data-searching")
			dom.remove_attribute(p.count, "aria-label")
		}
		text := string(MESSAGE_NO_SEARCH_RESULTS)
		if state.match_count > 0 {
			if at, ok := state.current_match_index.?; ok do text = message_search_result_position(at + 1, state.match_count, context.temp_allocator)
			else do text = message_search_result_count(state.match_count, context.temp_allocator)
		}
		dom.set_text_utf8(p.count, text)
	}
	dom.toggle_attribute(p.count, "data-no-matches", state.match_count == 0 && !state.searching)

	if dom.control_value(p.input) != state.text do dom.control_set_value(p.input, state.text)
	if dom.control_value(p.replace_input) != state.replace_text do dom.control_set_value(p.replace_input, state.replace_text)
	dom.set_attribute(p.case_sensitive, "aria-pressed", state.case_sensitive ? "true" : "false")
	dom.set_attribute(p.whole_word, "aria-pressed", state.whole_word ? "true" : "false")
	dom.set_attribute(p.regex, "aria-pressed", state.regex ? "true" : "false")

	// Move focus before hiding or disabling the control that has it, so that the user can keep typing.
	replacing, no_navigation := state.mode == .Replace, state.match_count == 0
	count := w.publish_count
	if (no_navigation && dom.matches(p.navigation, ":focus-within")) || (!state.can_replace && dom.matches(p.replace_toggle, ":focus")) ||
	   (!replacing && (dom.matches(p.replace_box, ":focus-within") || dom.matches(p.replace_actions, ":focus-within"))) {
		dom.focus(p.input, prevent_scroll = true)
	} else if state.searching && dom.matches(p.replace_actions, ":focus-within") do dom.focus(p.replace_input, prevent_scroll = true)
	// A focus listener can publish a newer state.
	if w.closed || w.publish_count != count do return
	dom.toggle_attribute(p.replace_button, "disabled", state.searching)
	dom.toggle_attribute(p.replace_all_button, "disabled", state.searching)
	dom.toggle_attribute(p.previous, "disabled", no_navigation)
	dom.toggle_attribute(p.next, "disabled", no_navigation)
	dom.set_attribute(p.grid, "data-mode", replacing ? "replace" : "find")
	dom.toggle_attribute(p.grid, "data-can-replace", state.can_replace)
	dom.toggle_attribute(p.replace_toggle, "hidden", !state.can_replace)
	dom.set_attribute(p.replace_toggle, "aria-expanded", replacing ? "true" : "false")
}
