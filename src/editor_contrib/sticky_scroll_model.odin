// Ported from vscode/src/vs/editor/contrib/stickyScroll/browser/{stickyScrollElement.ts,stickyScrollModelProvider.ts,stickyScrollProvider.ts} (MIT)
package editor_contrib

import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

Sticky_Element :: struct {
	start_line_number: int, // the lines spanned by the scope; unused by the root
	end_line_number:   int,
	children:          [dynamic]^Sticky_Element, // sorted by start line number
}

// Owns its elements.
Sticky_Model :: struct {
	version: int, // of the text model
	element: Sticky_Element, // the root
	arena:   virtual.Arena,
}

@(private = "file")
model_create :: proc(text_model: ^ec.Text_Model) -> ^Sticky_Model {
	m := new(Sticky_Model, editing_heap())
	m.version = ec.text_model_get_version_id(text_model)
	m.element.children.allocator = virtual.arena_allocator(&m.arena)
	return m
}

@(private = "file")
model_destroy :: proc(m: ^Sticky_Model) {
	if m == nil do return
	virtual.arena_destroy(&m.arena)
	free(m, editing_heap())
}

@(private = "file")
add_element :: proc(m: ^Sticky_Model, parent: ^Sticky_Element, start_line_number, end_line_number: int) -> ^Sticky_Element {
	allocator := virtual.arena_allocator(&m.arena)
	e := new(Sticky_Element, allocator)
	e.start_line_number, e.end_line_number = start_line_number, end_line_number
	e.children.allocator = allocator
	append(&parent.children, e)
	return e
}

@(private = "file")
sort_children :: proc(e: ^Sticky_Element) {
	slice.stable_sort_by(e.children[:], proc(a, b: ^Sticky_Element) -> bool {
		return a.start_line_number < b.start_line_number if a.start_line_number != b.start_line_number else a.end_line_number > b.end_line_number
	})
}

Sticky_Line_Candidate :: struct {
	start_line_number: int,
	end_line_number:   int,
	top:               f64,
	height:            f64,
}

// Finds the scopes of the document: from its outline, else from its folding ranges, else from the indentation.
Sticky_Line_Candidate_Provider :: struct {
	on_did_change_sticky_scroll: base.Emitter(struct{}),
	// The rest is private.
	editor:                      ^eb.Code_Editor,
	features:                    ^ec.Language_Features_Service, // may be nil
	language_configuration:      ^ec.Language_Configuration_Service,
	model:                       ^Sticky_Model, // may be nil
	preferred_outline_provider:  string, // owned: the one used last
	syntax_source:               ^Folding_Range_Source, // nil: there are no providers
	limit_reporter:              Ranges_Limit_Reporter,
	request:                     ^Request, // the one that runs
	request_token:               ^base.Cancellation_Token_Source,
	update_timer:                base.Timeout_Timer,
	update_soon:                 base.Run_Once_Scheduler,
	is_enabled:                  bool,
	store:                       base.Disposable_Store,
	session_store:               base.Disposable_Store,
}

@(private = "file")
Request :: struct {
	provider: ^Sticky_Line_Candidate_Provider, // nil: cancelled
	step:     ec.Sticky_Scroll_Default_Model,
}

sticky_line_candidate_provider_create :: proc(editor: ^eb.Code_Editor) -> ^Sticky_Line_Candidate_Provider {
	p := new(Sticky_Line_Candidate_Provider, editing_heap())
	p.editor = editor
	p.features = platform.services_get(editor.services, ec.Language_Features_Service)
	p.language_configuration = editing_language_configuration_service(editor.services)
	p.store.items.allocator, p.session_store.items.allocator = editing_heap(), editing_heap()
	base.run_once_scheduler_init(&p.update_soon, p, proc(data: rawptr) {sticky_line_candidate_provider_update(cast(^Sticky_Line_Candidate_Provider)data)}, 50)
	base.store_add(&p.store, base.subscribe(&editor.on_did_change_configuration, p, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		if e.values[.Sticky_Scroll] do read_configuration(cast(^Sticky_Line_Candidate_Provider)data)
	}))
	read_configuration(p)
	return p
}

sticky_line_candidate_provider_destroy :: proc(p: ^Sticky_Line_Candidate_Provider) {
	if p == nil do return
	base.store_destroy(&p.store)
	base.store_destroy(&p.session_store)
	cancel_request(p)
	folding_range_source_destroy(p.syntax_source)
	base.timeout_timer_destroy(&p.update_timer)
	base.run_once_scheduler_destroy(&p.update_soon)
	base.emitter_destroy(&p.on_did_change_sticky_scroll)
	base.emitter_destroy(&p.limit_reporter.on_did_change)
	model_destroy(p.model)
	delete(p.preferred_outline_provider, editing_heap())
	free(p, editing_heap())
}

@(private = "file")
read_configuration :: proc(p: ^Sticky_Line_Candidate_Provider) {
	base.store_clear(&p.session_store)
	cancel_request(p)
	base.run_once_scheduler_cancel(&p.update_soon)
	folding_range_source_destroy(p.syntax_source)
	p.syntax_source = nil
	p.is_enabled = eb.code_editor_get_options(p.editor).sticky_scroll.enabled
	if !p.is_enabled do return

	base.store_add(&p.session_store, base.subscribe(&p.editor.on_did_change_model, p, proc(data: rawptr, _: ec.Model_Changed_Event) {
		p := cast(^Sticky_Line_Candidate_Provider)data
		cancel_request(p)
		set_model(p, nil)
		delete(p.preferred_outline_provider, editing_heap())
		p.preferred_outline_provider = ""
		update_syntax_source(p)
		base.fire(&p.on_did_change_sticky_scroll, struct{}{})
		sticky_line_candidate_provider_update(p)
	}))
	base.store_add(&p.session_store, base.subscribe(&p.editor.on_did_change_hidden_areas, p, proc(data: rawptr, _: struct{}) {sticky_line_candidate_provider_update(cast(^Sticky_Line_Candidate_Provider)data)}))
	base.store_add(&p.session_store, base.subscribe(&p.editor.on_did_change_model_content, p, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
		base.run_once_scheduler_schedule(&(cast(^Sticky_Line_Candidate_Provider)data).update_soon)
	}))
	if p.features != nil {
		base.store_add(&p.session_store, base.subscribe(&p.features.document_symbol_provider.on_did_change, p, proc(data: rawptr, _: int) {sticky_line_candidate_provider_update(cast(^Sticky_Line_Candidate_Provider)data)}))
		base.store_add(&p.session_store, base.subscribe(&p.features.folding_range_provider.on_did_change, p, proc(data: rawptr, _: int) {update_syntax_source(cast(^Sticky_Line_Candidate_Provider)data)}))
	}
	update_syntax_source(p)
	sticky_line_candidate_provider_update(p)
}

@(private = "file")
update_syntax_source :: proc(p: ^Sticky_Line_Candidate_Provider) {
	folding_range_source_destroy(p.syntax_source)
	p.syntax_source = nil
	model := eb.code_editor_get_model(p.editor)
	if model == nil || eb.code_editor_get_options(p.editor).sticky_scroll.default_model == .Indentation_Model do return
	providers := folding_get_range_providers(p.features, model)
	if len(providers) == 0 do return
	p.syntax_source = folding_range_source_create(model, nil, providers, ranges_limit_reporter(&p.limit_reporter), p, proc(data: rawptr) {
		base.run_once_scheduler_schedule(&(cast(^Sticky_Line_Candidate_Provider)data).update_soon)
	})
}

// The version of the text that the scopes belong to.
sticky_line_candidate_provider_get_version_id :: proc(p: ^Sticky_Line_Candidate_Provider) -> Maybe(int) {
	if p.model == nil do return nil
	return p.model.version
}

@(private = "file")
set_model :: proc(p: ^Sticky_Line_Candidate_Provider, model: ^Sticky_Model) {
	model_destroy(p.model)
	p.model = model
}

@(private = "file")
cancel_request :: proc(p: ^Sticky_Line_Candidate_Provider) {
	base.timeout_timer_cancel(&p.update_timer)
	if p.request != nil {
		p.request.provider = nil
		p.request = nil
	}
	token := p.request_token
	p.request_token = nil
	base.cancellation_token_source_destroy(token, true)
}

// Update the sticky line candidates. Fires on_did_change_sticky_scroll when done.
sticky_line_candidate_provider_update :: proc(p: ^Sticky_Line_Candidate_Provider) {
	cancel_request(p)
	model := eb.code_editor_get_model(p.editor)
	if model == nil || !p.is_enabled || ec.text_model_is_too_large_for_tokenization(model) {
		set_model(p, nil)
		base.fire(&p.on_did_change_sticky_scroll, struct{}{})
		return
	}
	base.timeout_timer_cancel_and_set(&p.update_timer, p, proc(data: rawptr) {
		p := cast(^Sticky_Line_Candidate_Provider)data
		if eb.code_editor_get_model(p.editor) == nil do return
		o := eb.code_editor_get_options(p.editor)
		p.limit_reporter.limit = o.folding_maximum_regions
		r := new(Request, editing_heap())
		r^ = {p, o.sticky_scroll.default_model}
		p.request = r
		p.request_token = base.cancellation_token_source_create(nil)
		request_step(r)
	}, 300)
}

@(private = "file")
request_step :: proc(r: ^Request) {
	p := r.provider
	model := eb.code_editor_get_model(p.editor)
	token := base.cancellation_token_source_token(p.request_token)
	switch r.step {
	case .Outline_Model:
		// share the request and the result with breadcrumbs, the outline and other consumers
		service := outline_model_service_get(p.editor.services)
		if service == nil {
			request_invalid(r)
			return
		}
		promise := outline_model_service_get_or_create(service, model, token)
		defer base.promise_release(promise)
		base.promise_then(promise, r, proc(data: rawptr, outline: ^Outline_Model, err: base.Error) {
			r := cast(^Request)data
			if r.provider == nil {
				free(r, editing_heap())
				return
			}
			if err != nil {
				base.on_unexpected_error(err)
				request_finish(r, nil)
			} else if outline == nil || base.js_map_len(&outline.children) == 0 do request_invalid(r)
			else do request_finish(r, model_from_outline(r.provider, outline))
		}, proc(data: rawptr) {
			r := cast(^Request)data
			if r.provider != nil do request_finish(r, nil)
			else do free(r, editing_heap())
		})
	case .Folding_Provider_Model:
		if p.syntax_source == nil do request_invalid(r)
		else do folding_range_source_compute(p.syntax_source, token, r, on_regions)
	case .Indentation_Model:
		source := folding_range_source_create(model, p.language_configuration, nil, ranges_limit_reporter(&p.limit_reporter))
		defer folding_range_source_destroy(source)
		folding_range_source_compute(source, token, r, on_regions)
	}
}

@(private = "file")
on_regions :: proc(data: rawptr, regions: ^Folding_Regions) {
	r := cast(^Request)data
	defer folding_regions_destroy(regions)
	if r.provider == nil do free(r, editing_heap())
	else if regions == nil do request_invalid(r)
	else do request_finish(r, model_from_folding_regions(r.provider, regions))
}

// There is nothing to see from this source: ask the next one.
@(private = "file")
request_invalid :: proc(r: ^Request) {
	if r.step == .Indentation_Model {
		request_finish(r, nil)
		return
	}
	r.step += ec.Sticky_Scroll_Default_Model(1)
	request_step(r)
}

@(private = "file")
request_finish :: proc(r: ^Request, model: ^Sticky_Model) {
	p := r.provider
	free(r, editing_heap())
	p.request = nil
	base.cancellation_token_source_destroy(p.request_token)
	p.request_token = nil
	set_model(p, model)
	base.fire(&p.on_did_change_sticky_scroll, struct{}{})
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
model_from_outline :: proc(p: ^Sticky_Line_Candidate_Provider, outline: ^Outline_Model) -> ^Sticky_Model {
	m := model_create(eb.code_editor_get_model(p.editor))
	elements := &outline.children

	// When several possible outline providers
	cursor: base.Js_Map_Cursor
	if _, first, ok := base.js_map_next(&outline.children, &cursor); ok && first.kind == .Group {
		chosen: ^Outline_Tree_Element
		max_total_sum_of_ranges := -1
		cursor = {}
		for _, group in base.js_map_next(&outline.children, &cursor) {
			if group.id == p.preferred_outline_provider {
				chosen = group
				break
			}
			if total := sum_of_ranges(group); total > max_total_sum_of_ranges do chosen, max_total_sum_of_ranges = group, total
		}
		if chosen != nil {
			elements = &chosen.children
			if chosen.id != p.preferred_outline_provider {
				delete(p.preferred_outline_provider, editing_heap())
				p.preferred_outline_provider = strings.clone(chosen.id, editing_heap())
			}
		}
	}

	add_outline_element :: proc(m: ^Sticky_Model, parent: ^Sticky_Element, item: ^Outline_Element, previous_start_line: int) {
		e := add_element(m, parent, item.symbol.selection_range.start_line_number, item.symbol.range.end_line_number)
		cursor: base.Js_Map_Cursor
		for _, node in base.js_map_next(&item.children, &cursor) {
			child := cast(^Outline_Element)node
			start := child.symbol.selection_range.start_line_number
			if start == child.symbol.range.end_line_number do continue
			if start != previous_start_line {
				add_outline_element(m, e, child, start)
				continue
			}
			inner: base.Js_Map_Cursor
			for _, subchild in base.js_map_next(&child.children, &inner) do add_outline_element(m, e, cast(^Outline_Element)subchild, start)
		}
		sort_children(e)
	}
	sorted := make([dynamic]^Outline_Element, context.temp_allocator)
	cursor = {}
	for _, node in base.js_map_next(elements, &cursor) do append(&sorted, cast(^Outline_Element)node)
	slice.stable_sort_by(sorted[:], proc(a, b: ^Outline_Element) -> bool {
		x, y := a.symbol.range, b.symbol.range
		return x.start_line_number < y.start_line_number if x.start_line_number != y.start_line_number else x.end_line_number > y.end_line_number
	})
	for item in sorted do add_outline_element(m, &m.element, item, item.symbol.selection_range.start_line_number)
	return m
}

@(private = "file")
sum_of_ranges :: proc(outline: ^Outline_Tree_Element) -> (result: int) {
	cursor: base.Js_Map_Cursor
	for _, child in base.js_map_next(&outline.children, &cursor) do result += sum_of_ranges(child)
	if outline.kind == .Element {
		symbol := (cast(^Outline_Element)outline).symbol
		result += symbol.range.end_line_number - symbol.selection_range.start_line_number
	}
	return
}

@(private = "file")
model_from_folding_regions :: proc(p: ^Sticky_Line_Candidate_Provider, regions: ^Folding_Regions) -> ^Sticky_Model {
	m := model_create(eb.code_editor_get_model(p.editor))
	elements := make([]^Sticky_Element, folding_regions_length(regions), editing_heap())
	defer delete(elements, editing_heap())
	for &element, i in elements {
		parent := folding_regions_get_parent_index(regions, i)
		element = add_element(m, elements[parent] if parent != -1 else &m.element, folding_regions_get_start_line_number(regions, i), folding_regions_get_end_line_number(regions, i) + 1)
	}
	return m
}

// ---------------------------------------------------------------------------------------------------------------------

// The scopes that intersect the lines, from the outside to the inside. In temporary memory.
sticky_line_candidate_provider_get_candidates :: proc(p: ^Sticky_Line_Candidate_Provider, start_line_number, end_line_number: int) -> []Sticky_Line_Candidate {
	text_model := eb.code_editor_get_model(p.editor)
	if p.model == nil || text_model == nil do return nil
	Search :: struct {
		editor:     ^eb.Code_Editor,
		text_model: ^ec.Text_Model,
		start, end: int,
		result:     [dynamic]Sticky_Line_Candidate,
	}
	// The child that starts at the line; else the last one before it. -1: there is none.
	find :: proc(children: []^Sticky_Element, line: int, last: bool) -> int {
		low, high := 0, len(children)
		for low < high {
			mid := (low + high) / 2
			if children[mid].start_line_number < line || last && children[mid].start_line_number == line do low = mid + 1
			else do high = mid
		}
		return low if !last && low < len(children) && children[low].start_line_number == line else low - 1
	}
	collect :: proc(s: ^Search, element: ^Sticky_Element, top: f64, last_start_line_number: int) {
		children := element.children[:]
		last_line := last_start_line_number
		upper_bound := max(find(children, s.end, true), 0)
		for i in max(find(children, s.start, false), 0) ..= upper_bound {
			if i >= len(children) do break
			child := children[i]
			start, end := child.start_line_number, child.end_line_number
			if end <= start + 1 || s.start > end + 1 || start - 1 > s.end || start == last_line do continue
			if !ec.text_model_is_valid_range(s.text_model, {start, 1, end, 1}) do continue
			last_line = start
			line_height := eb.code_editor_get_line_height_for_position(s.editor, {start, 1})
			append(&s.result, Sticky_Line_Candidate{start, end - 1, top, line_height})
			collect(s, child, top + line_height, start)
		}
	}
	s := Search{p.editor, text_model, start_line_number, end_line_number, make([dynamic]Sticky_Line_Candidate, context.temp_allocator)}
	collect(&s, &p.model.element, 0, -1)

	// Filter out sticky line candidates that are within hidden ranges.
	view_model := eb.code_editor_get_view_model(p.editor)
	if view_model == nil do return s.result[:]
	hidden_ranges := ec.view_model_get_hidden_areas(view_model, context.temp_allocator)
	count := 0
	next: for candidate in s.result {
		for hidden in hidden_ranges do if candidate.start_line_number >= hidden.start_line_number && candidate.end_line_number <= hidden.end_line_number + 1 do continue next
		s.result[count] = candidate
		count += 1
	}
	return s.result[:count]
}
