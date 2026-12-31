// Ported from vscode/src/vs/base/browser/ui/list/listPaging.ts (MIT)
// The elements of the inner List are indexes; renderers and events get the elements of the model.
package base_ui

import "hc:base"
import "hc:dom"

// IPagedModel of common/paging.ts: a list whose elements are loaded on demand.
Paged_Model :: struct {
	data:                    rawptr,
	length:                  proc(data: rawptr) -> int,
	on_did_increment_length: ^base.Emitter(int), // the new length
	is_resolved:             proc(data: rawptr, index: int) -> bool,
	get:                     proc(data: rawptr, index: int) -> rawptr, // only when resolved
	// Calls `done` later on the main thread. Disposing the result cancels the request; `done` is then not called.
	resolve:                 proc(data: rawptr, index: int, done_data: rawptr, done: proc(data: rawptr, element: rawptr)) -> base.Disposable,
}

Paged_Renderer :: struct {
	using renderer:     List_Renderer,
	render_placeholder: proc(data: rawptr, index: int, template_data: rawptr),
}

@(private = "file")
Paged_Pipeline :: struct {
	list:     ^Paged_List,
	renderer: Paged_Renderer,
}

@(private = "file")
Paged_Template :: struct {
	pipeline: ^Paged_Pipeline,
	data:     rawptr,
	request:  base.Disposable,
	index:    int,
	details:  List_Element_Render_Details,
}

// On the heap. `list` is the inner list: use it for focus, selection, scrolling and layout. Its mouse events carry the element as an
// index in pointer form; paged_list_element turns an index into an element.
Paged_List :: struct {
	list:                    ^List,
	model:                   Paged_Model,
	pipelines:               []Paged_Pipeline,
	accessibility:           List_Accessibility_Provider,
	model_listener:          base.Disposable,
	disposables:             base.Disposable_Store,
	on_mouse_click:          base.Emitter(List_Mouse_Event),
	on_mouse_dbl_click:      base.Emitter(List_Mouse_Event),
	on_pointer:              base.Emitter(List_Mouse_Event),
	on_did_change_focus:     base.Emitter(List_Event),
	on_did_change_selection: base.Emitter(List_Event),
	on_context_menu:         base.Emitter(List_Context_Menu_Event),
}

@(private = "file")
render_element :: proc(data: rawptr, element: rawptr, index: int, template_data: rawptr, details: List_Element_Render_Details) {
	p, t := cast(^Paged_Pipeline)data, cast(^Paged_Template)template_data
	base.dispose(&t.request)
	m, r := &p.list.model, &p.renderer
	i := int(uintptr(element))
	if m.is_resolved(m.data, i) {
		r.render_element(r.data, m.get(m.data, i), i, t.data, details)
		return
	}
	t.index, t.details = i, details
	r.render_placeholder(r.data, i, t.data)
	t.request = m.resolve(m.data, i, t, proc(data: rawptr, element: rawptr) {
		self := cast(^Paged_Template)data
		self.request = {}
		renderer := &self.pipeline.renderer
		renderer.render_element(renderer.data, element, self.index, self.data, self.details)
	})
}

// `options` are those of the list. Of the accessibility provider only the labels are used. `virtual_delegate` gets indexes as elements.
paged_list_create :: proc(user: string, container: ^dom.Element, virtual_delegate: List_Virtual_Delegate, renderers: []Paged_Renderer, options := List_Options{}) -> ^Paged_List {
	context.allocator = ui_heap()
	l := new(Paged_List)
	l.disposables.items.allocator = ui_heap()
	l.pipelines = make([]Paged_Pipeline, len(renderers))
	list_renderers := make([]List_Renderer, len(renderers), context.temp_allocator)
	for r, i in renderers {
		l.pipelines[i] = {l, r}
		list_renderers[i] = {
			data = &l.pipelines[i],
			template_id = r.template_id,
			render_template = proc(data: rawptr, container: ^dom.Element) -> rawptr {
				p := cast(^Paged_Pipeline)data
				t := new(Paged_Template, ui_heap())
				t.pipeline = p
				t.data = p.renderer.render_template(p.renderer.data, container)
				return t
			},
			render_element = render_element,
			dispose_template = proc(data: rawptr, template_data: rawptr) {
				p, t := cast(^Paged_Pipeline)data, cast(^Paged_Template)template_data
				base.dispose(&t.request)
				p.renderer.dispose_template(p.renderer.data, t.data)
				free(t, ui_heap())
			},
		}
	}
	list_options := options
	if provider, ok := options.accessibility_provider.?; ok {
		l.accessibility = provider
		list_options.accessibility_provider = List_Accessibility_Provider {
			view = {data = l},
			get_widget_aria_label = proc(data: rawptr) -> List_Aria_Label {
				a := &(cast(^Paged_List)data).accessibility
				return a.get_widget_aria_label(a.data)
			},
			get_aria_label = proc(data: rawptr, element: rawptr) -> List_Aria_Label {
				self := cast(^Paged_List)data
				i := int(uintptr(element))
				if !self.model.is_resolved(self.model.data, i) do return nil
				return self.accessibility.get_aria_label(self.accessibility.data, self.model.get(self.model.data, i))
			},
		}
	}
	l.list = list_create(user, container, virtual_delegate, list_renderers, list_options)

	add :: proc(l: ^Paged_List, d: base.Disposable) {base.store_add(&l.disposables, d)}
	mouse_event :: proc(l: ^Paged_List, e: List_Mouse_Event) -> List_Mouse_Event {return {e.browser_event, paged_list_element(l, e.index), e.index}}
	list_event :: proc(l: ^Paged_List, e: List_Event) -> List_Event {
		elements := make([]rawptr, len(e.indexes), context.temp_allocator)
		for index, i in e.indexes do elements[i] = paged_list_element(l, index)
		return {elements, e.indexes, e.browser_event}
	}
	add(l, base.subscribe(&l.list.view.on_mouse_click, l, proc(data: rawptr, e: List_Mouse_Event) {
		self := cast(^Paged_List)data
		base.fire(&self.on_mouse_click, mouse_event(self, e))
	}))
	add(l, base.subscribe(&l.list.view.on_mouse_dbl_click, l, proc(data: rawptr, e: List_Mouse_Event) {
		self := cast(^Paged_List)data
		base.fire(&self.on_mouse_dbl_click, mouse_event(self, e))
	}))
	add(l, base.subscribe(&l.list.on_pointer, l, proc(data: rawptr, e: List_Mouse_Event) {
		self := cast(^Paged_List)data
		base.fire(&self.on_pointer, mouse_event(self, e))
	}))
	add(l, base.subscribe(&l.list.on_did_change_focus, l, proc(data: rawptr, e: List_Event) {
		self := cast(^Paged_List)data
		if base.emitter_has_listeners(&self.on_did_change_focus) do base.fire(&self.on_did_change_focus, list_event(self, e))
	}))
	add(l, base.subscribe(&l.list.on_did_change_selection, l, proc(data: rawptr, e: List_Event) {
		self := cast(^Paged_List)data
		if base.emitter_has_listeners(&self.on_did_change_selection) do base.fire(&self.on_did_change_selection, list_event(self, e))
	}))
	add(l, base.subscribe(&l.list.on_context_menu, l, proc(data: rawptr, e: List_Context_Menu_Event) {
		self := cast(^Paged_List)data
		base.fire(&self.on_context_menu, List_Context_Menu_Event{e.browser_event, paged_list_element(self, e.index), e.index, e.anchor})
	}))
	return l
}

paged_list_destroy :: proc(l: ^Paged_List) {
	base.dispose(&l.model_listener)
	base.store_destroy(&l.disposables)
	list_destroy(l.list)
	base.emitter_destroy(&l.on_mouse_click)
	base.emitter_destroy(&l.on_mouse_dbl_click)
	base.emitter_destroy(&l.on_pointer)
	base.emitter_destroy(&l.on_did_change_focus)
	base.emitter_destroy(&l.on_did_change_selection)
	base.emitter_destroy(&l.on_context_menu)
	delete(l.pipelines, ui_heap())
	free(l, ui_heap())
}

// The element of the model; nil for index -1 and for elements that are not loaded.
paged_list_element :: proc(l: ^Paged_List, index: int) -> rawptr {
	if index < 0 || !l.model.is_resolved(l.model.data, index) do return nil
	return l.model.get(l.model.data, index)
}

@(private = "file")
index_elements :: proc(start, end: int) -> []rawptr {
	result := make([]rawptr, max(end - start, 0), context.temp_allocator)
	for &e, i in result do e = rawptr(uintptr(start + i))
	return result
}

// The data behind the model is borrowed until it is replaced or the list is destroyed.
paged_list_set_model :: proc(l: ^Paged_List, model: Paged_Model) {
	base.dispose(&l.model_listener)
	l.model = model
	list_splice(l.list, 0, list_length(l.list), index_elements(0, model.length(model.data)))
	if model.on_did_increment_length == nil do return
	l.model_listener = base.subscribe(model.on_did_increment_length, l, proc(data: rawptr, new_length: int) {
		self := cast(^Paged_List)data
		length := list_length(self.list)
		list_splice(self.list, length, 0, index_elements(length, new_length))
	})
}

// In the temp allocator.
paged_list_get_selected_elements :: proc(l: ^Paged_List) -> []rawptr {
	selection := list_get_selection(l.list)
	result := make([]rawptr, len(selection), context.temp_allocator)
	for index, i in selection do result[i] = paged_list_element(l, index)
	return result
}
