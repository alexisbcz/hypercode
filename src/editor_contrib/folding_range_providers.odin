// Ported from vscode/src/vs/editor/contrib/folding/browser/{indentRangeProvider.ts,syntaxRangeProvider.ts} (MIT)
package editor_contrib

import "core:slice"
import "hc:base"
import ec "hc:editor_common"
import "hc:regex"

FOLDING_INDENT_PROVIDER_ID :: "indent"
FOLDING_SYNTAX_PROVIDER_ID :: "syntax"

// `RangeProvider`: IndentRangeProvider without providers, else SyntaxRangeProvider.
Folding_Range_Source :: struct {
	model:                  ^ec.Text_Model,
	language_configuration: ^ec.Language_Configuration_Service, // nil: no fallback to the indentation
	providers:              []^ec.Folding_Range_Provider, // owned
	limit:                  Folding_Limit_Reporter,
	data:                   rawptr,
	on_ranges_change:       proc(data: rawptr), // may be nil
	store:                  base.Disposable_Store,
}

// The providers are copied. nil: by indentation.
folding_range_source_create :: proc(
	model: ^ec.Text_Model,
	language_configuration: ^ec.Language_Configuration_Service,
	providers: []^ec.Folding_Range_Provider,
	limit: Folding_Limit_Reporter,
	data: rawptr = nil,
	on_ranges_change: proc(data: rawptr) = nil,
) -> ^Folding_Range_Source {
	s := new(Folding_Range_Source, editing_heap())
	s.model, s.language_configuration, s.limit, s.data, s.on_ranges_change = model, language_configuration, limit, data, on_ranges_change
	s.providers = slice.clone(providers, editing_heap())
	s.store.items.allocator = editing_heap()
	if on_ranges_change != nil do for p in s.providers do if p.on_did_change.subscribe != nil {
		base.store_add(&s.store, base.event_subscribe(p.on_did_change, s, proc(data: rawptr, _: ^ec.Folding_Range_Provider) {
			s := cast(^Folding_Range_Source)data
			s.on_ranges_change(s.data)
		}))
	}
	return s
}

folding_range_source_id :: proc(s: ^Folding_Range_Source) -> string {return FOLDING_SYNTAX_PROVIDER_ID if len(s.providers) > 0 else FOLDING_INDENT_PROVIDER_ID}

// Requests that still run need only the model and the reporter, and those only until their token is cancelled.
folding_range_source_destroy :: proc(s: ^Folding_Range_Source) {
	if s == nil do return
	base.store_destroy(&s.store)
	delete(s.providers, editing_heap())
	free(s, editing_heap())
}

@(private = "file")
Request :: struct {
	model:                  ^ec.Text_Model,
	language_configuration: ^ec.Language_Configuration_Service,
	limit:                  Folding_Limit_Reporter,
	token:                  base.Cancellation_Token, // retained
	promises:               []^base.Promise([]ec.Folding_Range), // by provider; some are nil
	pending:                int,
	data:                   rawptr,
	done:                   proc(data: rawptr, regions: ^Folding_Regions),
}

// `done` gets the regions and owns them; nil: there are none, or the request was cancelled. It may be called before this returns.
// Cancel the token before the model goes away.
folding_range_source_compute :: proc(s: ^Folding_Range_Source, token: base.Cancellation_Token, data: rawptr, done: proc(data: rawptr, regions: ^Folding_Regions)) {
	if len(s.providers) == 0 {
		done(data, compute_by_indentation(s.model, s.language_configuration, s.limit))
		return
	}
	r := new(Request, editing_heap())
	r.model, r.language_configuration, r.limit, r.data, r.done = s.model, s.language_configuration, s.limit, data, done
	r.token = base.cancellation_token_retain(token)
	r.promises = make([]^base.Promise([]ec.Folding_Range), len(s.providers), editing_heap())
	r.pending = 1
	providers := slice.clone(s.providers, context.temp_allocator) // a provider may cause the source to go away
	for p, i in providers {
		if base.cancellation_token_is_cancellation_requested(token) do break
		promise := p.provide_folding_ranges(p.data, r.model, {}, token)
		if promise == nil do continue
		r.promises[i] = promise
		r.pending += 1
		base.promise_then(promise, r, proc(data: rawptr, _: []ec.Folding_Range, err: base.Error) {
			base.on_unexpected_error(err)
			request_arrived(cast(^Request)data)
		}, proc(data: rawptr) {request_arrived(cast(^Request)data)})
	}
	request_arrived(r)
}

@(private = "file")
request_arrived :: proc(r: ^Request) {
	r.pending -= 1
	if r.pending > 0 do return
	regions: ^Folding_Regions
	if !base.cancellation_token_is_cancellation_requested(r.token) {
		ranges := make([dynamic]Ranked_Range, context.temp_allocator)
		has_ranges := false
		line_count := ec.text_model_get_line_count(r.model)
		for promise, rank in r.promises do if promise != nil && base.promise_is_settled(promise) && promise.value != nil {
			has_ranges = true
			for range in promise.value do if range.start > 0 && range.end > range.start && range.end <= line_count do append(&ranges, Ranked_Range{range, rank})
		}
		if has_ranges do regions = sanitize_ranges(ranges[:], r.limit)
		else if r.language_configuration != nil do regions = compute_by_indentation(r.model, r.language_configuration, r.limit)
	}
	data, done := r.data, r.done
	for promise in r.promises do if promise != nil do base.promise_release(promise)
	delete(r.promises, editing_heap())
	base.cancellation_token_release(r.token)
	free(r, editing_heap())
	done(data, regions)
}

// ---------------------------------------------------------------------------------------------------------------------
// By indentation

@(private = "file")
compute_by_indentation :: proc(model: ^ec.Text_Model, service: ^ec.Language_Configuration_Service, limit: Folding_Limit_Reporter) -> ^Folding_Regions {
	rules := ec.language_configuration_service_get_language_configuration(service, ec.text_model_get_language_id(model)).folding_rules
	return folding_compute_ranges(model, rules.off_side, rules.markers, limit)
}

@(private = "file")
Indent_Range :: struct {
	start, end, indent: i32,
}

@(private = "file")
Previous_Region :: struct {
	indent:    int, // indent or -2 if a marker
	end_above: int, // end line number for the region above
	line:      int, // start line of the region. Only used for marker regions.
}

folding_compute_ranges :: proc(model: ^ec.Text_Model, off_side: bool, markers: Maybe(ec.Folding_Markers), limit: Folding_Limit_Reporter) -> ^Folding_Regions {
	tab_size := ec.text_model_get_options(model).tab_size
	found := make([dynamic]Indent_Range, editing_heap()) // from the end of the document
	defer delete(found)
	insert_first :: proc(found: ^[dynamic]Indent_Range, start, end, indent: int) {
		if start <= MAX_FOLDING_LINE_NUMBER && end <= MAX_FOLDING_LINE_NUMBER do append(found, Indent_Range{i32(start), i32(end), i32(indent)})
	}

	start_program, end_program: ^regex.Program
	same_flags := false
	if m, ok := markers.?; ok {
		if m.start != nil do start_program = ec.lazy_reg_exp_program(m.start)
		if m.end != nil do end_program = ec.lazy_reg_exp_program(m.end)
		same_flags = m.start != nil && m.end != nil && m.start.flags == m.end.flags
	}
	matcher: regex.Matcher
	regex.matcher_init(&matcher)
	defer regex.matcher_destroy(&matcher)

	regions := make([dynamic]Previous_Region, editing_heap())
	defer delete(regions)
	line_count := ec.text_model_get_line_count(model)
	append(&regions, Previous_Region{-1, line_count + 1, line_count + 1}) // sentinel, to make sure there's at least one entry

	for line := line_count; line > 0; line -= 1 {
		content := ec.text_model_get_line_content(model, line)
		indent := ec.compute_indent_level(content, tab_size)
		if indent == -1 {
			// for offSide languages, empty lines are associated to the previous block
			// note: the next block is already written to the results, so this only
			// impacts the end position of the block before
			if off_side do regions[len(regions) - 1].end_above = line
			continue // only whitespace
		}
		is_start, is_end := false, false
		input := regex.Input{units = transmute([]u16)content}
		start_index := 0
		if start_program != nil {
			match, status := regex.exec(&matcher, start_program, input)
			is_start = status == .Match
			if is_start {
				start_index = match.captures[0].start
				// one pattern of both upstream: a start without text counts as an end
				if same_flags && match.captures[0].end == start_index do is_start, is_end = false, true
			}
		}
		if end_program != nil && !is_end && (!is_start || same_flags && start_index > 0) {
			match, status := regex.exec(&matcher, end_program, input)
			// With one pattern the first match counts
			if status == .Match && (!is_start || match.captures[0].start < start_index) do is_start, is_end = false, true
		}
		if is_end {
			append(&regions, Previous_Region{-2, line, line})
			continue
		}
		if is_start {
			// discard all regions until the folding pattern
			i := len(regions) - 1
			for i > 0 && regions[i].indent != -2 do i -= 1
			if i > 0 {
				resize(&regions, i + 1)
				// new folding range from pattern, includes the end line
				insert_first(&found, line, regions[i].line, indent)
				regions[i] = {indent, line, line}
				continue
			} // else no end marker found, treat line as a regular line
		}
		if regions[len(regions) - 1].indent > indent {
			// discard all regions with larger indent
			for regions[len(regions) - 1].indent > indent do pop(&regions)
			// new folding range
			end_line := regions[len(regions) - 1].end_above - 1
			if end_line - line >= 1 do insert_first(&found, line, end_line, indent) // needs at east size 1
		}
		if previous := &regions[len(regions) - 1]; previous.indent == indent do previous.end_above = line
		else do append(&regions, Previous_Region{indent, line, line}) // new region with a bigger indent
	}

	count, maximum := len(found), folding_limit_reporter_get(limit)
	if count <= maximum {
		folding_limit_reporter_update(limit, count, nil)
		result := folding_regions_create(count)
		#reverse for range, i in found do result.start[count - 1 - i], result.end[count - 1 - i] = range.start, range.end
		return result
	}
	folding_limit_reporter_update(limit, count, maximum)
	// Keep the lowest indentations
	occurrences: [1000]int
	max_indent := 0
	for range in found do if range.indent < 1000 {
		occurrences[range.indent] += 1
		max_indent = max(max_indent, int(range.indent) + 1)
	}
	kept, max_kept := keep_lowest(occurrences[:max_indent], maximum)
	picked := make([dynamic]Indent_Range, 0, maximum, context.temp_allocator)
	#reverse for range in found {
		if int(range.indent) == max_kept {
			kept += 1
			if kept > maximum do continue
		} else if int(range.indent) > max_kept do continue
		append(&picked, range)
	}
	result := folding_regions_create(len(picked))
	for range, i in picked do result.start[i], result.end[i] = range.start, range.end
	return result
}

// The first level that does not fit completely below `maximum`, and how many entries the levels before it have.
@(private = "file")
keep_lowest :: proc(counts: []int, maximum: int) -> (entries, level: int) {
	for n, i in counts {
		if n + entries > maximum do return entries, i
		entries += n
	}
	return entries, len(counts)
}

// ---------------------------------------------------------------------------------------------------------------------
// From providers

@(private = "file")
Ranked_Range :: struct {
	using range: ec.Folding_Range,
	rank:        int, // of the provider
}

@(private = "file")
Nested_Range :: struct {
	range: Ranked_Range,
	level: int,
}

@(private = "file")
sanitize_ranges :: proc(ranges: []Ranked_Range, limit: Folding_Limit_Reporter) -> ^Folding_Regions {
	slice.stable_sort_by(ranges, proc(a, b: Ranked_Range) -> bool {return a.start < b.start if a.start != b.start else a.rank < b.rank})
	found := make([dynamic]Nested_Range, context.temp_allocator)
	add :: proc(found: ^[dynamic]Nested_Range, range: Ranked_Range, level: int) {
		if range.start <= MAX_FOLDING_LINE_NUMBER && range.end <= MAX_FOLDING_LINE_NUMBER do append(found, Nested_Range{range, level})
	}
	top: Maybe(Ranked_Range)
	previous := make([dynamic]Ranked_Range, context.temp_allocator)
	for entry in ranges {
		t, has_top := top.?
		if !has_top {
			top = entry
			add(&found, entry, len(previous))
			continue
		}
		if entry.start <= t.start do continue
		if entry.end <= t.end {
			append(&previous, t)
			top = entry
		} else if entry.start > t.end {
			for has_top && entry.start > t.end {
				if len(previous) > 0 do t = pop(&previous)
				else do has_top = false
			}
			if has_top do append(&previous, t)
			top = entry
		}
		add(&found, entry, len(previous))
	}

	count, maximum := len(found), folding_limit_reporter_get(limit)
	kept_ranges := found[:]
	if count <= maximum {
		folding_limit_reporter_update(limit, count, nil)
	} else {
		folding_limit_reporter_update(limit, count, maximum)
		counts: [30]int
		levels := 0
		for n in found do if n.level < 30 {
			counts[n.level] += 1
			levels = max(levels, n.level + 1)
		}
		kept, max_level := keep_lowest(counts[:levels], maximum)
		picked := make([dynamic]Nested_Range, 0, maximum, context.temp_allocator)
		for n in found {
			if n.level == max_level {
				kept += 1
				if kept > maximum do continue
			} else if n.level > max_level do continue
			append(&picked, n)
		}
		kept_ranges = picked[:]
	}
	result := folding_regions_create(len(kept_ranges), true)
	for n, i in kept_ranges {
		result.start[i], result.end[i] = i32(n.range.start), i32(n.range.end)
		if kind, ok := n.range.kind.?; ok do result.types[i] = folding_intern_type(kind.value)
	}
	return result
}
