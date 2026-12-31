// Ported from vscode/src/vs/base/browser/ui/list/listWidget.ts (MIT)
// List_View with focus, selection, keyboard and mouse handling, type navigation and accessibility.
package base_ui

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:dom"

// ---- traits: focus, selection and anchor ----

@(private = "file")
Rendered_Container :: struct {
	container: ^dom.Element,
	index:     int,
}

@(private)
List_Trait :: struct {
	name:              string, // class of the rows with this trait
	set_aria_selected: bool,
	indexes:           []int, // in the order they were set; owned
	sorted_indexes:    []int, // owned
	rendered:          [dynamic]Rendered_Container,
}

@(private = "file")
trait_contains :: proc(t: ^List_Trait, index: int) -> bool {
	_, found := slice.binary_search(t.sorted_indexes, index)
	return found
}

@(private = "file")
trait_render_index :: proc(t: ^List_Trait, index: int, container: ^dom.Element) {
	contains := trait_contains(t, index)
	dom.toggle_class(container, t.name, contains)
	if t.set_aria_selected do dom.set_attribute(container, "aria-selected", "true" if contains else "false")
}

@(private = "file")
trait_render_element :: proc(t: ^List_Trait, index: int, container: ^dom.Element) {
	found := false
	for &r in t.rendered do if r.container == container {
		r.index = index
		found = true
		break
	}
	if !found do append(&t.rendered, Rendered_Container{container, index})
	trait_render_index(t, index, container)
}

@(private = "file")
trait_dispose_template :: proc(t: ^List_Trait, container: ^dom.Element) {
	for r, i in t.rendered do if r.container == container {
		ordered_remove(&t.rendered, i)
		return
	}
}

// Takes copies in the heap of this package.
@(private = "file")
trait_set :: proc(l: ^List, t: ^List_Trait, indexes, sorted: []int, e: ^dom.Event) {
	old_indexes, old_sorted := t.indexes, t.sorted_indexes
	t.indexes, t.sorted_indexes = slice.clone(indexes, ui_heap()), slice.clone(sorted, ui_heap())
	for r in t.rendered {
		_, had := slice.binary_search(old_sorted, r.index)
		if had || trait_contains(t, r.index) do trait_render_index(t, r.index, r.container)
	}
	delete(old_indexes, ui_heap())
	delete(old_sorted, ui_heap())
	trait_changed(l, t, e)
}

// `with_trait` tells which of the new elements have the trait; nil = none.
@(private = "file")
trait_splice :: proc(l: ^List, t: ^List_Trait, start, delete_count, insert_count: int, with_trait: []bool) {
	diff, end := insert_count - delete_count, start + delete_count
	sorted := make([dynamic]int, 0, len(t.sorted_indexes) + 8, context.temp_allocator)
	for i in t.sorted_indexes do if i < start do append(&sorted, i)
	for has, j in with_trait do if has do append(&sorted, start + j)
	for i in t.sorted_indexes do if i >= end do append(&sorted, i + diff)
	kept := 0
	for r in t.rendered {
		if r.index >= start && r.index < end do continue
		t.rendered[kept] = {r.container, r.index if r.index < start else r.index + diff}
		kept += 1
	}
	resize(&t.rendered, kept)
	trait_set(l, t, sorted[:], sorted[:], nil)
}

@(private = "file")
trait_destroy :: proc(t: ^List_Trait) {
	delete(t.indexes, ui_heap())
	delete(t.sorted_indexes, ui_heap())
	delete(t.rendered)
}

// ---- helpers for event handlers ----

@(private = "file")
is_descendant_of_class :: proc(e: ^dom.Node, class_name: string) -> bool {
	for n := e; n != nil && n.kind == .Element; n = n.parent {
		if dom.has_class(n, class_name) do return true
		if dom.has_class(n, "monaco-list") do return false
	}
	return false
}
is_monaco_editor :: proc(e: ^dom.Element) -> bool {return is_descendant_of_class(e, "monaco-editor")}
is_monaco_custom_toggle :: proc(e: ^dom.Element) -> bool {return is_descendant_of_class(e, "monaco-custom-toggle")}
is_action_item :: proc(e: ^dom.Element) -> bool {return is_descendant_of_class(e, "action-item")}
is_monaco_twistie :: proc(e: ^dom.Element) -> bool {return is_descendant_of_class(e, "monaco-tl-twistie")}
is_sticky_scroll_element :: proc(e: ^dom.Element) -> bool {return is_descendant_of_class(e, "monaco-tree-sticky-row")}
is_sticky_scroll_container :: proc(e: ^dom.Element) -> bool {return dom.has_class(e, "monaco-tree-sticky-container")}
is_button :: proc(e: ^dom.Element) -> bool {
	for n := e; n != nil && n.kind == .Element; n = n.parent {
		tag := dom.atom_string(n.tag)
		if tag == "a" && dom.has_class(n, "monaco-button") || tag == "div" && dom.has_class(n, "monaco-button-dropdown") do return true
		if dom.has_class(n, "monaco-list") do return false
	}
	return false
}

// Text nodes are not elements: use the element around them.
@(private = "file")
target_element :: proc(e: ^dom.Event) -> ^dom.Element {
	return e.target.parent if e.target != nil && e.target.kind == .Text else e.target
}
@(private = "file")
in_editable :: proc(e: ^dom.Event) -> bool {
	t := target_element(e)
	return t != nil && t.kind == .Element && is_editable_element(t)
}
@(private = "file")
in_editable_or_editor :: proc(e: ^dom.Event) -> bool {return in_editable(e) || is_monaco_editor(target_element(e))}

is_selection_single_change_event :: proc(e: List_Mouse_Event) -> bool {
	return e.browser_event.meta_key when base.IS_MACINTOSH else e.browser_event.ctrl_key
}
is_selection_range_change_event :: proc(e: List_Mouse_Event) -> bool {return e.browser_event.shift_key}

// IMultipleSelectionController: which clicks change the selection instead of replacing it.
List_Multiple_Selection_Controller :: struct {
	data:                             rawptr,
	is_selection_single_change_event: proc(data: rawptr, e: List_Mouse_Event) -> bool,
	is_selection_range_change_event:  proc(data: rawptr, e: List_Mouse_Event) -> bool,
}

DEFAULT_LIST_MULTIPLE_SELECTION_CONTROLLER :: List_Multiple_Selection_Controller {
	is_selection_single_change_event = proc(_: rawptr, e: List_Mouse_Event) -> bool {return is_selection_single_change_event(e)},
	is_selection_range_change_event = proc(_: rawptr, e: List_Mouse_Event) -> bool {return is_selection_range_change_event(e)},
}

// The elements around `value` in the sorted slice that follow each other without a gap.
@(private = "file")
contiguous_range_containing :: proc(sorted: []int, value: int) -> []int {
	index, found := slice.binary_search(sorted, value)
	if !found do return nil
	first, last := index, index
	for first > 0 && sorted[first - 1] == value - (index - first + 1) do first -= 1
	for last + 1 < len(sorted) && sorted[last + 1] == value + (last + 1 - index) do last += 1
	return sorted[first:last + 1]
}

// Of two sorted slices: the union (`disjunction` upstream), or the elements of `one` that are not in `other`. Temp allocator.
@(private = "file")
sorted_union :: proc(one, other: []int) -> []int {
	result := make([dynamic]int, 0, len(one) + len(other), context.temp_allocator)
	i, j := 0, 0
	for i < len(one) || j < len(other) {
		switch {
		case j >= len(other) || i < len(one) && one[i] < other[j]:
			append(&result, one[i])
			i += 1
		case i >= len(one) || other[j] < one[i]:
			append(&result, other[j])
			j += 1
		case:
			append(&result, one[i])
			i += 1
			j += 1
		}
	}
	return result[:]
}
@(private = "file")
sorted_difference :: proc(one, other: []int) -> []int {
	result := make([dynamic]int, 0, len(one), context.temp_allocator)
	for v in one do if _, found := slice.binary_search(other, v); !found do append(&result, v)
	return result[:]
}

@(private = "file")
span_indexes :: proc(start, end: int) -> []int {
	result := make([]int, max(end - start, 0), context.temp_allocator)
	for &v, i in result do v = start + i
	return result
}

// ---- options ----

Type_Navigation_Mode :: enum u8 {
	Automatic,
	Trigger, // only after list_trigger_type_navigation
}

// Replaces `string | IObservable<string> | null`: with an event the label follows the value.
List_Aria_Label :: union {
	string, // borrowed or temp; "" = none
	^base.Value_With_Change_Event(string),
}

// get_aria_label and get_widget_aria_label are required, the rest is optional.
List_Accessibility_Provider :: struct {
	using view:                      List_View_Accessibility_Provider, // has `data`
	get_aria_label:                  proc(data: rawptr, element: rawptr) -> List_Aria_Label,
	get_widget_aria_label:           proc(data: rawptr) -> List_Aria_Label,
	get_widget_role:                 proc(data: rawptr) -> string,
	get_aria_level:                  proc(data: rawptr, element: rawptr) -> Maybe(int),
	on_did_change_active_descendant: ^base.Emitter(struct{}),
	get_active_descendant_id:        proc(data: rawptr, element: rawptr) -> string, // "" = the row
}

// Which keys type navigation takes. `data` goes to both; nil procedures take the default.
List_Keyboard_Navigation_Delegate :: struct {
	data:                             rawptr,
	might_produce_printable_character: proc(data: rawptr, e: ^Standard_Keyboard_Event) -> bool,
	event_filter:                     proc(data: rawptr, e: ^Standard_Keyboard_Event) -> bool,
}

default_might_produce_printable_character :: proc(_: rawptr, e: ^Standard_Keyboard_Event) -> bool {
	if e.ctrl_key || e.meta_key || e.alt_key do return false
	#partial switch e.key_code {
	case .Key_A ..= .Key_Z, .Digit0 ..= .Digit9, .Numpad0 ..= .Numpad9, .Semicolon ..= .Quote: return true
	}
	return false
}

List_Options_Update :: struct {
	using view:                 List_View_Options_Update,
	type_navigation_enabled:    Maybe(bool), // unset: on, but only prefixes match
	type_navigation_mode:       Maybe(Type_Navigation_Mode), // Automatic
	multiple_selection_support: Maybe(bool), // true
}

// Of `view`, the fields `dnd` (without get_drag_elements), sizes, scrolling and the rest are passed on to List_View. `accessibility`
// inside `view` is ignored: use `accessibility_provider`.
List_Options :: struct {
	using view:                         List_View_Options,
	type_navigation_enabled:            Maybe(bool),
	type_navigation_mode:               Maybe(Type_Navigation_Mode),
	multiple_selection_support:         Maybe(bool),
	identity_provider:                  Maybe(List_Identity_Provider),
	keyboard_navigation_label_provider: Maybe(List_Keyboard_Navigation_Label_Provider),
	keyboard_navigation_delegate:       List_Keyboard_Navigation_Delegate,
	keyboard_support:                   Maybe(bool), // true
	multiple_selection_controller:      Maybe(List_Multiple_Selection_Controller),
	accessibility_provider:             Maybe(List_Accessibility_Provider),
	style_data:                         rawptr,
	style_controller:                   proc(data: rawptr, suffix: string, styles: List_Styles), // default: a stylesheet of the list
}

// For the focus_* procedures: which elements can get the focus. The zero value takes all.
List_Filter :: struct {
	data: rawptr,
	call: proc(data: rawptr, element: rawptr) -> bool,
}

// ---- the list ----

@(private = "file")
Pipeline :: struct {
	list:     ^List,
	renderer: List_Renderer,
}

@(private = "file")
Pipeline_Template :: struct {
	container:     ^dom.Element,
	data:          rawptr,
	label:         ^base.Value_With_Change_Event(string),
	label_changes: base.Disposable,
}

@(private = "file")
Pending_Event :: struct {
	trait:   ^List_Trait,
	indexes: []int, // temp
	event:   ^dom.Event,
}

@(private = "file")
Page_Request :: struct {
	list:            ^List,
	timer:           base.Timer,
	next:            bool,
	clear_count:     int,
	filter:          List_Filter,
	padding_data:    rawptr,
	get_padding_top: proc(data: rawptr) -> f64,
}

// On the heap; fields are read-only for users. The mouse and scroll events are those of `view`. Callbacks must not destroy the list.
// Slices from list_get_focus and list_get_selection are borrowed until the next change.
List :: struct {
	user:                         string, // names the list in error messages
	view:                         ^List_View,
	options:                      List_Options,
	pipelines:                    []Pipeline,
	focus, selection, anchor:     List_Trait,
	explicit_focus_clear_count:   int,
	clearing_focus_for_page_scroll: bool,
	page_requests:                [dynamic]^Page_Request,
	buffering:                    int,
	pending_events:               [dynamic]Pending_Event,
	sheet:                        ^dom.Sheet, // nil with a style controller
	aria_label:                   string, // owned
	multiple_selection_controller: Maybe(List_Multiple_Selection_Controller), // nil = no multiple selection
	mouse_support:                bool,
	did_just_press_context_menu_key: bool,
	// type navigation
	type_navigation_enabled:      bool,
	type_triggered:               bool,
	typing:                       bool, // the first character was typed
	type_searching:               bool, // TypeNavigationControllerState.Typing
	typed:                        strings.Builder,
	type_clear_timer:             base.Timeout_Timer,
	type_previously_focused:      int,
	disposables:                  base.Disposable_Store,
	on_did_change_focus:          base.Emitter(List_Event),
	on_did_change_selection:      base.Emitter(List_Event),
	on_context_menu:              base.Emitter(List_Context_Menu_Event), // from the mouse or the keyboard
	on_pointer:                   base.Emitter(List_Mouse_Event), // a click that changed the focus
	on_did_focus:                 base.Emitter(struct{}),
	on_did_blur:                  base.Emitter(struct{}),
	on_did_dispose:               base.Emitter(struct{}),
}

@(private = "file")
list_error :: proc(l: ^List, message: string, value: int) -> ! {
	fmt.panicf("ListError [%s] %s: %d", l.user, message, value)
}

// If the list goes into a shadow tree, `container` must already be there. `user` is copied; providers and renderers by value.
list_create :: proc(user: string, container: ^dom.Element, virtual_delegate: List_Virtual_Delegate, renderers: []List_Renderer, options := List_Options{}) -> ^List {
	context.allocator = ui_heap()
	l := new(List)
	l.user = strings.clone(user)
	l.options = options
	l.disposables.items.allocator = ui_heap()
	l.page_requests.allocator, l.pending_events.allocator = ui_heap(), ui_heap()
	l.typed = strings.builder_make()
	l.type_previously_focused = -1

	role := "list"
	provider, accessible := options.accessibility_provider.?
	if accessible && provider.get_widget_role != nil do role = provider.get_widget_role(provider.data)
	l.focus.name, l.selection.name, l.anchor.name = "focused", "selected", "anchor"
	l.selection.set_aria_selected = role != "listbox"
	for t in ([?]^List_Trait{&l.focus, &l.selection, &l.anchor}) do t.rendered.allocator = ui_heap()

	l.pipelines = make([]Pipeline, len(renderers))
	pipeline_renderers := make([]List_Renderer, len(renderers), context.temp_allocator)
	for r, i in renderers {
		l.pipelines[i] = {l, r}
		pipeline_renderers[i] = {&l.pipelines[i], r.template_id, pipeline_render_template, pipeline_render_element, pipeline_dispose_element, pipeline_dispose_template}
	}

	view_options := options.view
	view_options.accessibility = provider.view if accessible else {}
	view_options.get_drag_elements_data = l
	view_options.get_drag_elements = proc(data: rawptr, element: rawptr) -> []rawptr {
		selection := list_get_selected_elements(cast(^List)data)
		if slice.contains(selection, element) do return selection
		one := make([]rawptr, 1, context.temp_allocator)
		one[0] = element
		return one
	}
	l.view = list_view_create(container, virtual_delegate, pipeline_renderers, view_options)
	root := l.view.dom_node
	dom.set_attribute(root, "role", role)
	if options.style_controller == nil do l.sheet = create_style_sheet(root)

	add :: proc(l: ^List, d: base.Disposable) {base.store_add(&l.disposables, d)}
	add(l, dom.add_listener(root, .Key_Down, l, on_key_down))
	add(l, dom.add_listener(root, .Key_Up, l, on_key_up))
	add(l, dom.add_listener(root, .Focus, l, proc(data: rawptr, _: ^dom.Event) {
		base.fire(&(cast(^List)data).on_did_focus, struct{}{})
	}, {capture = true}))
	add(l, dom.add_listener(root, .Blur, l, proc(data: rawptr, _: ^dom.Event) {
		base.fire(&(cast(^List)data).on_did_blur, struct{}{})
	}, {capture = true}))
	if accessible && provider.on_did_change_active_descendant != nil {
		add(l, base.subscribe(provider.on_did_change_active_descendant, l, proc(data: rawptr, _: struct{}) {
			update_active_descendant(cast(^List)data)
		}))
	}
	update_type_navigation(l)

	// mouse
	set_multiple_selection_controller(l, options.multiple_selection_support.? or_else true)
	l.mouse_support = options.mouse_support.? or_else true
	if l.mouse_support {
		add(l, base.subscribe(&l.view.on_mouse_down, l, proc(data: rawptr, e: List_Mouse_Event) {
			self := cast(^List)data
			if is_monaco_editor(target_element(e.browser_event)) do return
			if get_active_element() != e.browser_event.target do list_dom_focus(self)
		}))
		add(l, base.subscribe(&l.view.on_mouse_dbl_click, l, on_double_click))
	}
	add(l, base.subscribe(&l.view.on_context_menu, l, on_context_menu_from_mouse))
	add(l, base.subscribe(&l.view.on_mouse_click, l, on_view_pointer))
	add(l, base.subscribe(&l.view.on_mouse_middle_click, l, on_view_pointer))
	add(l, base.subscribe(list_view_on_did_scroll(l.view), l, proc(data: rawptr, _: base.Scroll_Event) {
		update_active_descendant(cast(^List)data)
	}))

	if accessible {
		switch label in provider.get_widget_aria_label(provider.data) {
		case string: list_set_aria_label(l, label)
		case ^base.Value_With_Change_Event(string):
			list_set_aria_label(l, label.value)
			Label_Listener :: struct {
				list:  ^List,
				label: ^base.Value_With_Change_Event(string),
			}
			listener := new(Label_Listener)
			listener^ = {l, label}
			add(l, base.subscribe(&label.on_did_change, listener, proc(data: rawptr, _: struct{}) {
				self := cast(^Label_Listener)data
				list_set_aria_label(self.list, self.label.value)
			}))
			add(l, base.to_disposable(listener, proc(data: rawptr) {free(cast(^Label_Listener)data, ui_heap())}))
		}
	}
	if options.multiple_selection_support.? or_else true do dom.set_attribute(root, "aria-multiselectable", "true")
	return l
}

list_destroy :: proc(l: ^List) {
	base.fire(&l.on_did_dispose, struct{}{})
	for request in l.page_requests {
		base.clear_timeout(request.timer)
		free(request, ui_heap())
	}
	delete(l.page_requests)
	base.timeout_timer_destroy(&l.type_clear_timer)
	base.store_destroy(&l.disposables)
	if l.sheet != nil do destroy_style_sheet(l.sheet)
	list_view_destroy(l.view)
	trait_destroy(&l.focus)
	trait_destroy(&l.selection)
	trait_destroy(&l.anchor)
	delete(l.pending_events)
	strings.builder_destroy(&l.typed)
	base.emitter_destroy(&l.on_did_change_focus)
	base.emitter_destroy(&l.on_did_change_selection)
	base.emitter_destroy(&l.on_context_menu)
	base.emitter_destroy(&l.on_pointer)
	base.emitter_destroy(&l.on_did_focus)
	base.emitter_destroy(&l.on_did_blur)
	base.emitter_destroy(&l.on_did_dispose)
	delete(l.pipelines, ui_heap())
	delete(l.aria_label, ui_heap())
	delete(l.user, ui_heap())
	free(l, ui_heap())
}

// ---- rendering: traits, labels, and then the renderer of the user ----

@(private = "file")
pipeline_render_template :: proc(data: rawptr, container: ^dom.Element) -> rawptr {
	p := cast(^Pipeline)data
	t := new(Pipeline_Template, ui_heap())
	t.container = container
	t.data = p.renderer.render_template(p.renderer.data, container)
	return t
}

@(private = "file")
pipeline_render_element :: proc(data: rawptr, element: rawptr, index: int, template_data: rawptr, details: List_Element_Render_Details) {
	p, t := cast(^Pipeline)data, cast(^Pipeline_Template)template_data
	trait_render_element(&p.list.focus, index, t.container)
	trait_render_element(&p.list.selection, index, t.container)
	if a, ok := p.list.options.accessibility_provider.?; ok {
		base.dispose(&t.label_changes)
		switch label in a.get_aria_label(a.data, element) {
		case string: set_or_remove(t.container, "aria-label", label)
		case ^base.Value_With_Change_Event(string):
			set_or_remove(t.container, "aria-label", label.value)
			t.label = label
			t.label_changes = base.subscribe(&label.on_did_change, t, proc(data: rawptr, _: struct{}) {
				self := cast(^Pipeline_Template)data
				set_or_remove(self.container, "aria-label", self.label.value)
			})
		case: set_or_remove(t.container, "aria-label", "")
		}
		if a.get_aria_level != nil {
			if level, has := a.get_aria_level(a.data, element).?; has do dom.set_aria_int(t.container, "aria-level", level)
			else do dom.remove_attribute(t.container, "aria-level")
		}
	}
	p.renderer.render_element(p.renderer.data, element, index, t.data, details)
}

@(private = "file")
set_or_remove :: proc(el: ^dom.Element, name, value: string) {
	if value != "" do dom.set_attribute(el, name, value)
	else do dom.remove_attribute(el, name)
}

@(private = "file")
pipeline_dispose_element :: proc(data: rawptr, element: rawptr, index: int, template_data: rawptr, details: List_Element_Render_Details) {
	p, t := cast(^Pipeline)data, cast(^Pipeline_Template)template_data
	base.dispose(&t.label_changes)
	if p.renderer.dispose_element != nil do p.renderer.dispose_element(p.renderer.data, element, index, t.data, details)
}

@(private = "file")
pipeline_dispose_template :: proc(data: rawptr, template_data: rawptr) {
	p, t := cast(^Pipeline)data, cast(^Pipeline_Template)template_data
	trait_dispose_template(&p.list.focus, t.container)
	trait_dispose_template(&p.list.selection, t.container)
	base.dispose(&t.label_changes)
	p.renderer.dispose_template(p.renderer.data, t.data)
	free(t, ui_heap())
}

// ---- trait events ----

@(private = "file")
trait_changed :: proc(l: ^List, t: ^List_Trait, e: ^dom.Event) {
	if t == &l.anchor do return // nobody listens
	event := Pending_Event{t, slice.clone(t.indexes, context.temp_allocator), e}
	if l.buffering > 0 do append(&l.pending_events, event)
	else do fire_trait_event(l, event)
}

@(private = "file")
fire_trait_event :: proc(l: ^List, p: Pending_Event) {
	root := l.view.dom_node
	emitter := &l.on_did_change_focus
	if p.trait == &l.focus {
		dom.toggle_class(root, "element-focused", len(l.focus.indexes) > 0)
		update_active_descendant(l)
	} else {
		emitter = &l.on_did_change_selection
		count := len(l.selection.indexes)
		dom.toggle_class(root, "selection-none", count == 0)
		dom.toggle_class(root, "selection-single", count == 1)
		dom.toggle_class(root, "selection-multiple", count > 1)
	}
	if !base.emitter_has_listeners(emitter) do return
	elements := make([]rawptr, len(p.indexes), context.temp_allocator)
	// A buffered event can be older than the last change of the list.
	for index, i in p.indexes do if index < len(l.view.items) do elements[i] = list_view_element(l.view, index)
	base.fire(emitter, List_Event{elements, p.indexes, p.event})
}

@(private = "file")
update_active_descendant :: proc(l: ^List) {
	root := l.view.dom_node
	if len(l.focus.indexes) == 0 || l.focus.indexes[0] >= len(l.view.items) {
		list_view_set_dom_id_index(l.view, -1)
		dom.remove_attribute(root, "aria-activedescendant")
		return
	}
	index := l.focus.indexes[0]
	list_view_set_dom_id_index(l.view, index)
	id := ""
	if a, ok := l.options.accessibility_provider.?; ok && a.get_active_descendant_id != nil {
		id = a.get_active_descendant_id(a.data, list_view_element(l.view, index))
	}
	if id == "" && list_view_dom_element(l.view, index) != nil do id = list_view_get_element_dom_id(l.view, index)
	set_or_remove(root, "aria-activedescendant", id)
}

// ---- keyboard ----

@(private = "file")
on_key_down :: proc(data: rawptr, browser_event: ^dom.Event) {
	l := cast(^List)data
	event := standard_keyboard_event(browser_event)
	e := &event
	editable := in_editable(browser_event)
	if !editable && e.key_code == .Tab && !e.ctrl_key && !e.meta_key && !e.shift_key && !e.alt_key do on_tab(l, e)
	if !editable && (l.options.keyboard_support.? or_else true) do keyboard_controller(l, e)
	if !editable && l.type_navigation_enabled do type_navigation_key(l, e)
	if base.emitter_has_listeners(&l.on_context_menu) {
		l.did_just_press_context_menu_key = is_context_menu_key(e)
		if l.did_just_press_context_menu_key do event_helper_stop(browser_event, true)
	}
}

@(private = "file")
is_context_menu_key :: proc(e: ^Standard_Keyboard_Event) -> bool {
	return e.key_code == .Context_Menu || e.shift_key && e.key_code == .F10
}

@(private = "file")
on_key_up :: proc(data: rawptr, browser_event: ^dom.Event) {
	l := cast(^List)data
	l.did_just_press_context_menu_key = false
	if !base.emitter_has_listeners(&l.on_context_menu) do return
	event := standard_keyboard_event(browser_event)
	if !is_context_menu_key(&event) do return
	event_helper_stop(browser_event, true)
	menu_event := List_Context_Menu_Event{browser_event, nil, -1, l.view.dom_node}
	if len(l.focus.indexes) > 0 {
		menu_event.index = l.focus.indexes[0]
		menu_event.element = list_view_element(l.view, menu_event.index)
		if row := list_view_dom_element(l.view, menu_event.index); row != nil do menu_event.anchor = row
	}
	fire_context_menu(l, menu_event)
}

@(private = "file")
keyboard_controller :: proc(l: ^List, e: ^Standard_Keyboard_Event) {
	stop :: proc(e: ^Standard_Keyboard_Event) {event_helper_stop(e.browser_event, true)}
	#partial switch e.key_code {
	case .Enter:
		stop(e)
		list_set_selection(l, l.focus.indexes, e.browser_event)
	case .Up_Arrow, .Down_Arrow, .Page_Up, .Page_Down:
		stop(e)
		#partial switch e.key_code {
		case .Up_Arrow: list_focus_previous(l, 1, false, e.browser_event)
		case .Down_Arrow: list_focus_next(l, 1, false, e.browser_event)
		case .Page_Up: list_focus_previous_page(l, e.browser_event)
		case .Page_Down: list_focus_next_page(l, e.browser_event)
		}
		// Without a focus the page scrolls first; the focus follows.
		if len(l.focus.indexes) > 0 {
			index := l.focus.indexes[0]
			list_set_anchor(l, index)
			list_reveal(l, index)
		} else {
			list_set_anchor(l, nil)
		}
		dom.focus(l.view.dom_node)
	case .Escape:
		if len(l.selection.indexes) == 0 do return
		stop(e)
		list_set_selection(l, nil, e.browser_event)
		list_set_anchor(l, nil)
		dom.focus(l.view.dom_node)
	case .Key_A:
		if l.multiple_selection_controller == nil || !(e.meta_key when base.IS_MACINTOSH else e.ctrl_key) do return
		stop(e)
		selection := span_indexes(0, list_length(l))
		// Filter by group if identity provider has get_group_id
		if len(l.focus.indexes) > 0 {
			if group := list_get_element_group_id(l, l.focus.indexes[0]); group != nil do selection = list_filter_indices_by_group(l, selection, group)
		}
		list_set_selection(l, selection, e.browser_event)
		list_set_anchor(l, nil)
		dom.focus(l.view.dom_node)
	}
}

// Tab moves from the list to the first tab stop in the focused row.
@(private = "file")
on_tab :: proc(l: ^List, e: ^Standard_Keyboard_Event) {
	if e.target != l.view.dom_node || len(l.focus.indexes) == 0 do return
	row := list_view_dom_element(l.view, l.focus.indexes[0])
	if row == nil do return
	find :: proc(element: ^dom.Element) -> ^dom.Element {
		for child := element.first; child != nil; child = child.next {
			if !is_html_element(child) do continue
			if dom.has_attribute(child, "tabindex") && dom.tab_index(child) != -1 && !dom.matches(child, ":disabled") {
				if dom.has_box(child) && dom.computed_value(child, "visibility") != "hidden" do return child
			}
			if found := find(child); found != nil do return found
		}
		return nil
	}
	if target := find(row); target != nil {
		event_helper_stop(e.browser_event, true)
		dom.focus(target)
	}
}

// ---- type navigation ----

@(private = "file")
update_type_navigation :: proc(l: ^List) {
	enabled := l.options.keyboard_navigation_label_provider != nil && (l.options.type_navigation_enabled.? or_else true)
	if enabled == l.type_navigation_enabled do return
	l.type_navigation_enabled = enabled
	l.type_triggered, l.typing = false, false
	strings.builder_reset(&l.typed)
	base.timeout_timer_cancel(&l.type_clear_timer)
}

// In the mode Trigger: the next characters navigate, until typing stops.
list_trigger_type_navigation :: proc(l: ^List) {
	if l.options.keyboard_navigation_label_provider != nil do l.type_triggered = !l.type_triggered
}

@(private = "file")
type_navigation_key :: proc(l: ^List, e: ^Standard_Keyboard_Event) {
	if (l.options.type_navigation_mode.? or_else .Automatic) != .Automatic && !l.type_triggered do return
	d := &l.options.keyboard_navigation_delegate
	if !l.typing && d.event_filter != nil && !d.event_filter(d.data, e) do return
	printable := d.might_produce_printable_character if d.might_produce_printable_character != nil else default_might_produce_printable_character
	if !printable(d.data, e) do return
	event_helper_stop(e.browser_event, true)
	strings.write_string(&l.typed, e.browser_event.key)
	base.timeout_timer_cancel_and_set(&l.type_clear_timer, l, proc(data: rawptr) {
		self := cast(^List)data
		strings.builder_reset(&self.typed)
		self.type_searching, self.type_triggered = false, false
		type_navigation_end(self)
		self.typing = false
	}, 800)
	l.typing = true
	type_navigation_search(l, strings.to_string(l.typed))
}

@(private = "file")
type_navigation_end :: proc(l: ^List) {
	if len(l.focus.indexes) > 0 && l.focus.indexes[0] == l.type_previously_focused {
		// List: re-announce element on typing end since typed keys will interrupt aria label of focused element
		// Do not announce if there was a focus change at the end to prevent duplication https://github.com/microsoft/vscode/issues/95961
		if a, ok := l.options.accessibility_provider.?; ok {
			switch label in a.get_aria_label(a.data, list_element(l, l.focus.indexes[0])) {
			case string: aria_alert(label)
			case ^base.Value_With_Change_Event(string): aria_alert(label.value)
			}
		}
	}
	l.type_previously_focused = -1
}

@(private = "file")
type_navigation_search :: proc(l: ^List, word: string) {
	provider := l.options.keyboard_navigation_label_provider.?
	start := l.focus.indexes[0] if len(l.focus.indexes) > 0 else 0
	delta := 0 if l.type_searching else 1
	l.type_searching = true
	word16 := base.string_to_utf16(word, context.temp_allocator)
	fuzzy_enabled := l.options.type_navigation_enabled.? or_else false

	count := list_length(l)
	for i in 0 ..< count {
		index := (start + i + delta) % count
		label, has_label := provider.get_keyboard_navigation_label(provider.data, list_element(l, index))
		matched := !has_label && !fuzzy_enabled
		if has_label {
			label16 := base.string_to_utf16(label, context.temp_allocator)
			_, matched = base.matches_prefix(word16, label16, context.temp_allocator)
			if !matched && fuzzy_enabled {
				// A single run of more than one character, so that one character only matches prefixes.
				fuzzy, ok := base.matches_fuzzy2(word16, label16, context.temp_allocator)
				matched = ok && len(fuzzy) == 1 && fuzzy[0].end - fuzzy[0].start > 1
			}
		}
		if matched {
			l.type_previously_focused = start
			list_set_focus(l, {index})
			list_reveal(l, index)
			return
		}
	}
}

// ---- mouse ----

// Marks a click as done, so that a list around this one ignores it. isHandledByList upstream.
@(private = "file")
handled_marker: u8

@(private = "file")
set_multiple_selection_controller :: proc(l: ^List, support: bool) {
	if support do l.multiple_selection_controller = l.options.multiple_selection_controller.? or_else DEFAULT_LIST_MULTIPLE_SELECTION_CONTROLLER
	else do l.multiple_selection_controller = nil
}

@(private = "file")
is_single_change :: proc(l: ^List, e: List_Mouse_Event) -> bool {
	c, ok := l.multiple_selection_controller.?
	return ok && c.is_selection_single_change_event(c.data, e)
}
@(private = "file")
is_range_change :: proc(l: ^List, e: List_Mouse_Event) -> bool {
	c, ok := l.multiple_selection_controller.?
	return ok && c.is_selection_range_change_event(c.data, e)
}

@(private = "file")
fire_context_menu :: proc(l: ^List, e: List_Context_Menu_Event) {
	if l.mouse_support && !in_editable_or_editor(e.browser_event) do list_set_focus(l, {e.index} if e.index >= 0 else nil, e.browser_event)
	base.fire(&l.on_context_menu, e)
}

@(private = "file")
on_context_menu_from_mouse :: proc(data: rawptr, e: List_Mouse_Event) {
	l := cast(^List)data
	if l.did_just_press_context_menu_key do return
	fire_context_menu(l, {e.browser_event, e.element, e.index, standard_mouse_event(e.browser_event)})
}

@(private = "file")
on_view_pointer :: proc(data: rawptr, e: List_Mouse_Event) {
	l := cast(^List)data
	b := e.browser_event
	if !l.mouse_support || in_editable_or_editor(b) || b.user == &handled_marker do return
	b.user = &handled_marker
	if e.index < 0 {
		list_set_focus(l, nil, b)
		list_set_selection(l, nil, b)
		list_set_anchor(l, nil)
		return
	}
	if is_single_change(l, e) || is_range_change(l, e) {
		change_selection(l, e)
		return
	}
	list_set_focus(l, {e.index}, b)
	list_set_anchor(l, e.index)
	// list_set_selection leaves out elements that are not selectable, but it must not clear the selection for them.
	if b.button != 2 && !is_not_selectable(l, e.index) do list_set_selection(l, {e.index}, b)
	base.fire(&l.on_pointer, e)
}

@(private = "file")
is_not_selectable :: proc(l: ^List, index: int) -> bool {
	_, not_selectable := list_get_element_group_id(l, index).(List_Not_Selectable)
	return not_selectable
}

@(private = "file")
on_double_click :: proc(data: rawptr, e: List_Mouse_Event) {
	l := cast(^List)data
	b := e.browser_event
	if in_editable_or_editor(b) || is_single_change(l, e) || is_range_change(l, e) || b.user == &handled_marker do return
	b.user = &handled_marker
	list_set_selection(l, l.focus.indexes, b)
}

@(private = "file")
change_selection :: proc(l: ^List, e: List_Mouse_Event) {
	focus, b := e.index, e.browser_event
	if is_range_change(l, e) {
		anchor, has_anchor := list_get_anchor(l).?
		if !has_anchor {
			anchor = l.focus.indexes[0] if len(l.focus.indexes) > 0 else focus
			list_set_anchor(l, anchor)
		}
		range_selection := span_indexes(min(anchor, focus), max(anchor, focus) + 1)
		if len(l.selection.indexes) > 0 {
			if group := list_get_element_group_id(l, l.selection.indexes[0]); group != nil do range_selection = list_filter_indices_by_group(l, range_selection, group)
		}
		// Upstream merges the selection in the order it was made; sorted, the result is the same or better.
		selection := slice.clone(l.selection.sorted_indexes, context.temp_allocator)
		contiguous := contiguous_range_containing(sorted_union(selection, {anchor}), anchor)
		if len(contiguous) == 0 do return
		list_set_selection(l, sorted_union(range_selection, sorted_difference(selection, contiguous)), b)
		list_set_focus(l, {focus}, b)
		return
	}
	if !is_single_change(l, e) do return
	new_selection := make([dynamic]int, 0, len(l.selection.indexes) + 1, context.temp_allocator)
	for i in l.selection.indexes do if i != focus do append(&new_selection, i)
	was_selected := len(new_selection) != len(l.selection.indexes)
	list_set_focus(l, {focus})
	list_set_anchor(l, focus)
	group := list_get_element_group_id(l, focus)
	if is_not_selectable(l, focus) do return
	indexes := new_selection[:]
	if !was_selected {
		append(&new_selection, focus)
		indexes = new_selection[:]
		if group != nil do indexes = list_filter_indices_by_group(l, indexes, group)
	}
	list_set_selection(l, indexes, b)
}

// ---- options and model ----

list_update_options :: proc(l: ^List, update: List_Options_Update) {
	o := &l.options
	merge :: proc(dst: ^Maybe($T), src: Maybe(T)) {if src != nil do dst^ = src}
	merge(&o.smooth_scrolling, update.smooth_scrolling)
	merge(&o.horizontal_scrolling, update.horizontal_scrolling)
	merge(&o.scroll_by_page, update.scroll_by_page)
	merge(&o.mouse_wheel_scroll_sensitivity, update.mouse_wheel_scroll_sensitivity)
	merge(&o.fast_scroll_sensitivity, update.fast_scroll_sensitivity)
	merge(&o.padding_top, update.padding_top)
	merge(&o.padding_bottom, update.padding_bottom)
	merge(&o.type_navigation_enabled, update.type_navigation_enabled)
	merge(&o.type_navigation_mode, update.type_navigation_mode)
	merge(&o.multiple_selection_support, update.multiple_selection_support)

	update_type_navigation(l)
	if o.multiple_selection_controller != nil {
		if o.multiple_selection_support.? or_else false do dom.set_attribute(l.view.dom_node, "aria-multiselectable", "true")
		else do dom.remove_attribute(l.view.dom_node, "aria-multiselectable")
	}
	if support, ok := update.multiple_selection_support.?; ok do set_multiple_selection_controller(l, support)
	list_view_update_options(l.view, update.view)
}

// Replaces `delete_count` elements at `start`. With an identity provider the new elements keep the focus and selection of old ones with
// the same id. The change events come after the splice.
list_splice :: proc(l: ^List, start, delete_count: int, elements: []rawptr = nil) {
	if start < 0 || start > list_length(l) do list_error(l, "Invalid start index", start)
	if delete_count < 0 do list_error(l, "Invalid delete count", delete_count)
	if delete_count == 0 && len(elements) == 0 do return
	l.buffering += 1
	for t in ([?]^List_Trait{&l.focus, &l.selection, &l.anchor}) {
		with_trait: []bool
		if provider, ok := l.options.identity_provider.?; ok && len(t.indexes) > 0 {
			ids := make(map[string]struct{}, len(t.indexes) * 2, context.temp_allocator)
			for i in t.indexes {
				id := provider.get_id(provider.data, list_element(l, i))
				ids[strings.clone(id, context.temp_allocator)] = {}
			}
			with_trait = make([]bool, len(elements), context.temp_allocator)
			for element, i in elements do with_trait[i] = provider.get_id(provider.data, element) in ids
		}
		trait_splice(l, t, start, min(delete_count, list_length(l) - start), len(elements), with_trait)
	}
	list_view_splice(l.view, start, delete_count, elements)
	l.buffering -= 1
	if l.buffering > 0 do return
	events := slice.clone(l.pending_events[:], context.temp_allocator)
	clear(&l.pending_events)
	for e in events do fire_trait_event(l, e)
}

list_update_width :: proc(l: ^List, index: int) {list_view_update_width(l.view, index)}
list_update_element_height :: proc(l: ^List, index: int, size: Maybe(f64)) {list_view_update_element_height(l.view, index, size)}
list_with_scroll_anchor_at_bottom :: proc(l: ^List, data: rawptr, fn: proc(data: rawptr)) {
	list_view_with_scroll_anchor_at_bottom(l.view, data, fn)
}
list_rerender :: proc(l: ^List) {list_view_rerender(l.view)}
list_element :: proc(l: ^List, index: int) -> rawptr {return list_view_element(l.view, index)}
list_index_of :: proc(l: ^List, element: rawptr) -> int {return list_view_index_of(l.view, element)}
list_index_at :: proc(l: ^List, position: f64) -> int {return list_view_index_at(l.view, position)}
list_length :: proc(l: ^List) -> int {return len(l.view.items)}
list_content_height :: proc(l: ^List) -> f64 {return list_view_content_height(l.view)}
list_content_width :: proc(l: ^List) -> f64 {return list_view_content_width(l.view)}
list_get_scroll_top :: proc(l: ^List) -> f64 {return list_view_get_scroll_top(l.view)}
list_set_scroll_top :: proc(l: ^List, scroll_top: f64) {list_view_set_scroll_top(l.view, scroll_top)}
list_get_scroll_left :: proc(l: ^List) -> f64 {return list_view_get_scroll_left(l.view)}
list_set_scroll_left :: proc(l: ^List, scroll_left: f64) {list_view_set_scroll_left(l.view, scroll_left)}
list_scroll_height :: proc(l: ^List) -> f64 {return list_view_scroll_height(l.view)}
list_render_height :: proc(l: ^List) -> f64 {return list_view_render_height(l.view)}
list_first_visible_index :: proc(l: ^List) -> int {return list_view_first_visible_index(l.view)}
list_first_mostly_visible_index :: proc(l: ^List) -> int {return list_view_first_mostly_visible_index(l.view)}
list_last_visible_index :: proc(l: ^List) -> int {return list_view_last_visible_index(l.view)}
list_layout :: proc(l: ^List, height: Maybe(f64) = nil, width: Maybe(f64) = nil) {list_view_layout(l.view, height, width)}
list_dom_focus :: proc(l: ^List) {dom.focus(l.view.dom_node, true)}
list_is_dom_focused :: proc(l: ^List) -> bool {return is_active_element(l.view.dom_node)}
list_get_html_element :: proc(l: ^List) -> ^dom.Element {return l.view.dom_node}
list_get_scrollable_element :: proc(l: ^List) -> ^dom.Element {return l.view.scrollable_element.dom_node}
list_get_element_id :: proc(l: ^List, index: int) -> string {return list_view_get_element_dom_id(l.view, index)} // only the focused row has it
list_get_element_top :: proc(l: ^List, index: int) -> f64 {return list_view_element_top(l.view, index)}
list_get_element_height :: proc(l: ^List, index: int) -> f64 {return list_view_element_height(l.view, index)}
list_get_user_selection_text :: proc(l: ^List, allocator := context.allocator) -> string16 {
	return list_view_get_user_selection_text(l.view, allocator)
}
list_delegate_scroll_from_mouse_wheel_event :: proc(l: ^List, e: ^dom.Event) {list_view_delegate_scroll_from_mouse_wheel_event(l.view, e)}

list_set_aria_label :: proc(l: ^List, value: string) {
	old := l.aria_label
	l.aria_label = strings.clone(value, ui_heap())
	delete(old, ui_heap())
	dom.set_attribute(l.view.dom_node, "aria-label", value)
}

list_style :: proc(l: ^List, styles: List_Styles) {
	if l.sheet != nil do dom.sheet_set_text(l.sheet, list_styles_to_css(styles, l.view.dom_id))
	else do l.options.style_controller(l.options.style_data, l.view.dom_id, styles)
}

// ---- selection, anchor, focus ----

@(private = "file")
check_indexes :: proc(l: ^List, indexes: []int) {
	for index in indexes do if index < 0 || index >= list_length(l) do list_error(l, "Invalid index", index)
}

@(private = "file")
trait_set_indexes :: proc(l: ^List, t: ^List_Trait, indexes: []int, e: ^dom.Event) {
	sorted := slice.clone(indexes, context.temp_allocator)
	slice.sort(sorted)
	trait_set(l, t, indexes, sorted, e)
}

list_set_selection :: proc(l: ^List, indexes: []int, browser_event: ^dom.Event = nil) {
	check_indexes(l, indexes)
	selectable := make([dynamic]int, 0, len(indexes), context.temp_allocator)
	for i in indexes do if !is_not_selectable(l, i) do append(&selectable, i)
	trait_set_indexes(l, &l.selection, selectable[:], browser_event)
}
list_get_selection :: proc(l: ^List) -> []int {return l.selection.indexes}
// In the temp allocator.
list_get_selected_elements :: proc(l: ^List) -> []rawptr {return elements_at(l, l.selection.indexes)}

@(private = "file")
elements_at :: proc(l: ^List, indexes: []int) -> []rawptr {
	result := make([]rawptr, len(indexes), context.temp_allocator)
	for index, i in indexes do result[i] = list_element(l, index)
	return result
}

// Where a range selection starts; nil = none.
list_set_anchor :: proc(l: ^List, index: Maybe(int)) {
	if i, ok := index.?; ok {
		check_indexes(l, {i})
		trait_set_indexes(l, &l.anchor, {i}, nil)
	} else {
		trait_set_indexes(l, &l.anchor, nil, nil)
	}
}
list_get_anchor :: proc(l: ^List) -> Maybe(int) {
	if len(l.anchor.indexes) == 0 do return nil
	return l.anchor.indexes[0]
}
// nil without an anchor.
list_get_anchor_element :: proc(l: ^List) -> rawptr {
	return list_element(l, l.anchor.indexes[0]) if len(l.anchor.indexes) > 0 else nil
}

// nil without groups.
list_get_element_group_id :: proc(l: ^List, index: int) -> List_Group_Id {
	provider, ok := l.options.identity_provider.?
	if !ok || provider.get_group_id == nil do return nil
	return provider.get_group_id(provider.data, list_element(l, index))
}

// The indices of elements in the group, in the temp allocator; `indices` itself without groups.
list_filter_indices_by_group :: proc(l: ^List, indices: []int, reference: List_Group_Id) -> []int {
	provider, ok := l.options.identity_provider.?
	if !ok || provider.get_group_id == nil do return indices
	if _, not_selectable := reference.(List_Not_Selectable); not_selectable do return nil
	result := make([dynamic]int, 0, len(indices), context.temp_allocator)
	for index in indices do if list_get_element_group_id(l, index) == reference do append(&result, index)
	return result[:]
}

list_set_focus :: proc(l: ^List, indexes: []int, browser_event: ^dom.Event = nil) {
	check_indexes(l, indexes)
	if len(indexes) == 0 && !l.clearing_focus_for_page_scroll do l.explicit_focus_clear_count += 1
	// A synchronous focus listener can issue its own explicit clear.
	l.clearing_focus_for_page_scroll = false
	trait_set_indexes(l, &l.focus, indexes, browser_event)
}
list_get_focus :: proc(l: ^List) -> []int {return l.focus.indexes}
// In the temp allocator.
list_get_focused_elements :: proc(l: ^List) -> []rawptr {return elements_at(l, l.focus.indexes)}

list_focus_next :: proc(l: ^List, n := 1, loop := false, browser_event: ^dom.Event = nil, filter := List_Filter{}) {
	index := find_next_index(l, l.focus.indexes[0] + n if len(l.focus.indexes) > 0 else 0, loop, filter)
	if index >= 0 do list_set_focus(l, {index}, browser_event)
}
list_focus_previous :: proc(l: ^List, n := 1, loop := false, browser_event: ^dom.Event = nil, filter := List_Filter{}) {
	index := find_previous_index(l, l.focus.indexes[0] - n if len(l.focus.indexes) > 0 else 0, loop, filter)
	if index >= 0 do list_set_focus(l, {index}, browser_event)
}
list_focus_last :: proc(l: ^List, browser_event: ^dom.Event = nil, filter := List_Filter{}) {
	index := find_previous_index(l, list_length(l) - 1, false, filter)
	if index >= 0 do list_set_focus(l, {index}, browser_event)
}
list_focus_first :: proc(l: ^List, browser_event: ^dom.Event = nil, filter := List_Filter{}) {list_focus_nth(l, 0, browser_event, filter)}
list_focus_nth :: proc(l: ^List, n: int, browser_event: ^dom.Event = nil, filter := List_Filter{}) {
	index := find_next_index(l, n, false, filter)
	if index >= 0 do list_set_focus(l, {index}, browser_event)
}

@(private = "file")
find_next_index :: proc(l: ^List, start: int, loop: bool, filter: List_Filter) -> int {
	index, count := start, list_length(l)
	for _ in 0 ..< count {
		if index >= count && !loop do return -1
		index %= count
		if filter.call == nil || filter.call(filter.data, list_element(l, index)) do return index
		index += 1
	}
	return -1
}
@(private = "file")
find_previous_index :: proc(l: ^List, start: int, loop: bool, filter: List_Filter) -> int {
	index, count := start, list_length(l)
	for _ in 0 ..< count {
		if index < 0 && !loop do return -1
		index = (count + index % count) % count
		if filter.call == nil || filter.call(filter.data, list_element(l, index)) do return index
		index -= 1
	}
	return -1
}

// Clears the focus and continues after the scroll has rendered, unless somebody clears the focus in between.
@(private = "file")
continue_page_after_scroll :: proc(l: ^List, request: Page_Request) {
	r := new(Page_Request, ui_heap())
	r^ = request
	r.list = l
	r.clear_count = l.explicit_focus_clear_count
	l.clearing_focus_for_page_scroll = true
	list_set_focus(l, nil)
	l.clearing_focus_for_page_scroll = false
	append(&l.page_requests, r)
	r.timer = base.set_timeout(0, r, proc(data: rawptr) {
		r := (cast(^Page_Request)data)^
		free(data, ui_heap())
		for other, i in r.list.page_requests do if rawptr(other) == data {
			unordered_remove(&r.list.page_requests, i)
			break
		}
		if r.list.explicit_focus_clear_count != r.clear_count do return
		// The event of the key press is gone by now.
		if r.next do list_focus_next_page(r.list, nil, r.filter)
		else do list_focus_previous_page(r.list, nil, r.filter, r.padding_data, r.get_padding_top)
	})
}

// Moves the focus to the last element of the page, or, if it is there, scrolls by a page and moves the focus a moment later.
list_focus_next_page :: proc(l: ^List, browser_event: ^dom.Event = nil, filter := List_Filter{}) {
	if list_length(l) == 0 do return
	last := max(list_index_at(l, list_get_scroll_top(l) + list_render_height(l)) - 1, 0)
	focused := l.focus.indexes[0] if len(l.focus.indexes) > 0 else -1
	if last > focused {
		good := find_previous_index(l, last, false, filter)
		list_set_focus(l, {good if good >= 0 && focused != good else last}, browser_event)
		return
	}
	previous := list_get_scroll_top(l)
	list_set_scroll_top(l, previous + list_render_height(l))
	if list_get_scroll_top(l) != previous do continue_page_after_scroll(l, {next = true, filter = filter})
}

// `get_padding_top` gives the height of what covers the top of the list, such as sticky rows.
list_focus_previous_page :: proc(
	l: ^List,
	browser_event: ^dom.Event = nil,
	filter := List_Filter{},
	padding_data: rawptr = nil,
	get_padding_top: proc(data: rawptr) -> f64 = nil,
) {
	if list_length(l) == 0 do return
	padding_top := get_padding_top(padding_data) if get_padding_top != nil else 0
	scroll_top := list_get_scroll_top(l) + padding_top
	first := list_index_at(l, scroll_top) if scroll_top == 0 else list_view_index_after(l.view, scroll_top - 1)
	first = min(first, list_length(l) - 1)
	focused := l.focus.indexes[0] if len(l.focus.indexes) > 0 else -1
	if focused != first && (focused < 0 || focused >= first) {
		good := find_next_index(l, first, false, filter)
		list_set_focus(l, {good if good >= 0 && focused != good else first}, browser_event)
		return
	}
	list_set_scroll_top(l, scroll_top - list_render_height(l) - padding_top)
	new_padding_top := get_padding_top(padding_data) if get_padding_top != nil else 0
	if list_get_scroll_top(l) + new_padding_top != scroll_top {
		continue_page_after_scroll(l, {filter = filter, padding_data = padding_data, get_padding_top = get_padding_top})
	}
}

// Scrolls until the element is visible. `relative_top` in 0..1 places it: 0 at the top, 1 at the bottom.
list_reveal :: proc(l: ^List, index: int, relative_top: Maybe(f64) = nil, padding_top: f64 = 0) {
	check_indexes(l, {index})
	scroll_top, render_height := list_get_scroll_top(l), list_render_height(l)
	top, height := list_get_element_top(l, index), list_get_element_height(l, index)
	if relative, ok := relative_top.?; ok {
		// y = mx + b
		m := height - render_height + padding_top
		list_set_scroll_top(l, m * clamp(relative, 0, 1) + top - padding_top)
		return
	}
	bottom, scroll_bottom := top + height, scroll_top + render_height
	above, below := top < scroll_top + padding_top, bottom >= scroll_bottom
	switch {
	case above && below: // The element is already overflowing the viewport, no-op
	case above || below && height >= render_height: list_set_scroll_top(l, top - padding_top)
	case below: list_set_scroll_top(l, bottom - render_height)
	}
}

// The relative position of an element for list_reveal. nil if the element isn't *entirely* in the visible viewport.
list_get_relative_top :: proc(l: ^List, index: int, padding_top: f64 = 0) -> Maybe(f64) {
	check_indexes(l, {index})
	scroll_top, render_height := list_get_scroll_top(l), list_render_height(l)
	top, height := list_get_element_top(l, index), list_get_element_height(l, index)
	if top < scroll_top + padding_top || top + height > scroll_top + render_height do return nil
	// y = mx + b
	m := height - render_height + padding_top
	return abs((scroll_top + padding_top - top) / m) if m != 0 else 0
}
