// Ported from vscode/src/vs/editor/contrib/format/browser/format.ts (MIT)
package editor_contrib

import "core:slice"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

// A document formatter, or a range formatter, which can also format a whole document. One of the two is nil.
Formatter :: struct {
	extension_id: string,
	display_name: string,
	document:     ^ec.Document_Formatting_Edit_Provider,
	range:        ^ec.Document_Range_Formatting_Edit_Provider,
}

@(private = "file")
Edits_Promise :: ^base.Promise([]ec.Languages_Text_Edit)

// May return nil.
@(private = "file")
provide_document_edits :: proc(f: Formatter, model: ^ec.Text_Model, options: ec.Formatting_Options, token: base.Cancellation_Token) -> Edits_Promise {
	if f.document != nil do return f.document.provide_document_formatting_edits(f.document.data, model, options, token)
	return f.range.provide_document_range_formatting_edits(f.range.data, model, ec.text_model_get_full_model_range(model), options, token)
}

// What can format the whole document, best first. The slice belongs to the caller.
get_real_and_synthetic_document_formatters_ordered :: proc(features: ^ec.Language_Features_Service, model: ^ec.Text_Model, allocator := context.allocator) -> []Formatter {
	result := make([dynamic]Formatter, allocator)
	seen := make([dynamic]string, context.temp_allocator)

	// (1) add all document formatter
	for f in ec.language_feature_registry_ordered(&features.document_formatting_edit_provider, model, false, context.temp_allocator) {
		append(&result, Formatter{extension_id = f.extension_id, display_name = f.display_name, document = f})
		if f.extension_id != "" do append(&seen, f.extension_id)
	}

	// (2) add all range formatter as document formatter (unless the same extension already did that)
	for f in range_formatters_ordered(features, model) {
		if f.extension_id != "" {
			if slice.contains(seen[:], f.extension_id) do continue
			append(&seen, f.extension_id)
		}
		append(&result, f)
	}
	return result[:]
}

@(private = "file")
range_formatters_ordered :: proc(features: ^ec.Language_Features_Service, model: ^ec.Text_Model) -> []Formatter { // temp
	providers := ec.language_feature_registry_ordered(&features.document_range_formatting_edit_provider, model, false, context.temp_allocator)
	result := make([]Formatter, len(providers), context.temp_allocator)
	for p, i in providers do result[i] = {extension_id = p.extension_id, display_name = p.display_name, range = p}
	return result
}

Formatting_Kind :: enum u8 {
	File      = 1,
	Selection = 2,
}

Formatting_Mode :: enum u8 {
	Explicit = 1,
	Silent   = 2,
}

// Chooses when there are formatters: resolves to the index of one, or -1 for none. The slice is borrowed for the call.
Formatter_Selector :: struct {
	data:   rawptr,
	select: proc(data: rawptr, formatters: []Formatter, document: ^ec.Text_Model, mode: Formatting_Mode, kind: Formatting_Kind) -> ^base.Promise(int),
}

@(private = "file")
Registered_Selector :: struct {
	using selector: Formatter_Selector,
}

@(private = "file")
selectors: [dynamic]^Registered_Selector // the last one is asked

formatting_conflicts_set_formatter_selector :: proc(selector: Formatter_Selector) -> base.Disposable {
	if selectors.allocator.procedure == nil do selectors.allocator = lf_heap()
	s := new_clone(Registered_Selector{selector}, lf_heap())
	append(&selectors, s)
	return base.to_disposable(s, proc(data: rawptr) {
		if i, ok := slice.linear_search(selectors[:], cast(^Registered_Selector)data); ok do ordered_remove(&selectors, i)
		free(data, lf_heap())
	})
}

formatting_conflicts_select :: proc(formatters: []Formatter, document: ^ec.Text_Model, mode: Formatting_Mode, kind: Formatting_Kind) -> ^base.Promise(int) {
	if len(formatters) == 0 || len(selectors) == 0 do return base.promise_resolved(-1)
	s := selectors[len(selectors) - 1]
	return s.select(s.data, formatters, document, mode, kind)
}

// What to format. With an editor, its cursors and scroll position are kept, and `model` is not used.
Format_Target :: struct {
	editor: ^eb.Code_Editor,
	model:  ^ec.Text_Model,
}

// Hears which formatter runs. `report` is optional.
Format_Progress :: struct {
	data:   rawptr,
	report: proc(data: rawptr, formatter: Formatter),
}

// Formatting -----------------------------------------------------------------------------------------------------------

@(private = "file")
Format_Run :: struct {
	editor:         Lf_Editor_Ref,
	has_editor:     bool,
	model:          ^ec.Text_Model, // nil once it is disposed
	model_listener: base.Disposable,
	token:          base.Cancellation_Token, // retained: of the caller

	// Selecting
	formatters:     []Formatter,
	is_range:       bool,
	mode:           Formatting_Mode,
	progress:       Format_Progress,

	// Formatting
	formatter:      Formatter,
	editor_cts:     ^Editor_State_Cancellation_Token_Source,
	model_cts:      ^Text_Model_Cancellation_Token_Source,
	ranges:         [dynamic]ec.Range,
	raw:            [dynamic]Edits_Promise, // one for each range, or one for all; nil = no edits
	minimal:        [dynamic]Edits_Promise,
	asked:          Edits_Promise, // the answer that is waited for
	out:            ^base.Promise(bool),
}

// `ranges` is not used for a document. nil without a model.
@(private = "file")
run_create :: proc(target: Format_Target, ranges: []ec.Range, token: base.Cancellation_Token) -> ^Format_Run {
	model := eb.code_editor_get_model(target.editor) if target.editor != nil else target.model
	if model == nil do return nil
	r := new(Format_Run, lf_heap())
	r.model = model
	r.has_editor = target.editor != nil
	if r.has_editor do lf_editor_ref_init(&r.editor, target.editor)
	r.model_listener = base.subscribe(&model.on_will_dispose, r, proc(data: rawptr, _: struct{}) {(cast(^Format_Run)data).model = nil})
	r.token = base.cancellation_token_retain(token)
	r.ranges.allocator, r.raw.allocator, r.minimal.allocator = lf_heap(), lf_heap(), lf_heap()
	r.out = base.promise_create(bool)

	// make sure that ranges don't overlap nor touch each other
	sorted := slice.clone(ranges, context.temp_allocator)
	slice.stable_sort_by(sorted, proc(a, b: ec.Range) -> bool {return ec.range_compare_ranges_using_starts(a, b) < 0})
	for range in sorted {
		if n := len(r.ranges); n > 0 && ec.range_are_intersecting_or_touching(r.ranges[n - 1], range) do r.ranges[n - 1] = ec.range_plus_range(r.ranges[n - 1], range)
		else do append(&r.ranges, range)
	}
	return r
}

@(private = "file")
run_drop :: proc(data: rawptr) {
	r := cast(^Format_Run)data
	end_source(r)
	base.dispose(&r.model_listener)
	lf_editor_ref_destroy(&r.editor)
	base.cancellation_token_release(r.token)
	for p in r.raw do if p != nil do base.promise_release(p)
	for p in r.minimal do base.promise_release(p)
	if r.asked != nil do base.promise_release(r.asked)
	delete(r.ranges)
	delete(r.raw)
	delete(r.minimal)
	delete(r.formatters, lf_heap())
	base.promise_release(r.out)
	free(r, lf_heap())
}

// The result says whether there were edits or the run was cancelled.
@(private = "file")
run_finish :: proc(r: ^Format_Run, result: bool) {
	base.promise_resolve(r.out, result)
	run_drop(r)
}

@(private = "file")
end_source :: proc(r: ^Format_Run) {
	if r.editor_cts != nil do editor_state_cancellation_token_source_destroy(r.editor_cts)
	if r.model_cts != nil do text_model_cancellation_token_source_destroy(r.model_cts)
	r.editor_cts, r.model_cts = nil, nil
}

@(private = "file")
source_token :: proc(r: ^Format_Run) -> base.Cancellation_Token {
	return editor_state_cancellation_token_source_token(r.editor_cts) if r.editor_cts != nil else text_model_cancellation_token_source_token(r.model_cts)
}

@(private = "file")
is_cancelled :: proc(r: ^Format_Run) -> bool {
	return r.model == nil || r.has_editor && r.editor.editor == nil || base.cancellation_token_is_cancellation_requested(source_token(r))
}

// Lets the user or the application choose one of `r.formatters`, then formats.
@(private = "file")
run_select :: proc(r: ^Format_Run) -> ^base.Promise(bool) {
	out := base.promise_retain(r.out)
	selected := formatting_conflicts_select(r.formatters, r.model, r.mode, .Selection if r.is_range else .File)
	base.promise_then(selected, r, proc(data: rawptr, index: int, err: base.Error) {
		r := cast(^Format_Run)data
		if err != nil {
			base.promise_reject(r.out, err)
			run_drop(r)
			return
		}
		if index < 0 || index >= len(r.formatters) || r.model == nil || r.has_editor && r.editor.editor == nil {
			run_finish(r, false)
			return
		}
		r.formatter = r.formatters[index]
		if r.progress.report != nil do r.progress.report(r.progress.data, r.formatter)
		run_start(r)
	}, run_drop)
	base.promise_release(selected)
	return out
}

@(private = "file")
run_start :: proc(r: ^Format_Run) {
	if r.has_editor do r.editor_cts = editor_state_cancellation_token_source_create(r.editor.editor, {.Value, .Position}, nil, r.token)
	else do r.model_cts = text_model_cancellation_token_source_create(r.model, r.token)

	options := ec.text_model_get_formatting_options(r.model)
	if !r.is_range {
		run_ask(r, provide_document_edits(r.formatter, r.model, options, source_token(r)))
	} else if provider := r.formatter.range; provider.provide_document_ranges_formatting_edits != nil {
		run_ask(r, provider.provide_document_ranges_formatting_edits(provider.data, r.model, r.ranges[:], options, source_token(r)))
	} else {
		run_next_range(r)
	}
}

// Adds the answer, which may be nil, to `raw` and goes on.
@(private = "file")
run_ask :: proc(r: ^Format_Run, p: Edits_Promise) {
	if p == nil {
		append(&r.raw, nil)
		run_next(r)
		return
	}
	r.asked = p
	base.promise_then(p, r, proc(data: rawptr, _: []ec.Languages_Text_Edit, err: base.Error) {
		r := cast(^Format_Run)data
		if err != nil {
			base.promise_reject(r.out, err)
			run_drop(r)
			return
		}
		append(&r.raw, r.asked)
		r.asked = nil
		run_next(r)
	}, run_drop)
}

@(private = "file")
run_next :: proc(r: ^Format_Run) {
	if r.is_range && r.formatter.range.provide_document_ranges_formatting_edits == nil do run_next_range(r)
	else do run_minimize(r)
}

// One range after the other. Ranges whose edits intersect are formatted again as one.
@(private = "file")
run_next_range :: proc(r: ^Format_Run) {
	if is_cancelled(r) {
		run_finish(r, true)
		return
	}
	scan: if len(r.raw) == len(r.ranges) {
		for i in 0 ..< len(r.ranges) do for j in i + 1 ..< len(r.ranges) {
			if !has_intersecting_edit(edits_of(r.raw[i]), edits_of(r.raw[j])) do continue
			merged := ec.range_plus_range(r.ranges[i], r.ranges[j])
			for k in ([2]int{j, i}) {
				if r.raw[k] != nil do base.promise_release(r.raw[k])
				ordered_remove(&r.raw, k)
				ordered_remove(&r.ranges, k)
			}
			append(&r.ranges, merged)
			break scan
		}
		run_minimize(r)
		return
	}
	provider := r.formatter.range
	run_ask(r, provider.provide_document_range_formatting_edits(provider.data, r.model, r.ranges[len(r.raw)], ec.text_model_get_formatting_options(r.model), source_token(r)))
}

@(private = "file")
edits_of :: proc(p: Edits_Promise) -> []ec.Languages_Text_Edit {return p.value if p != nil else nil}

@(private = "file")
has_intersecting_edit :: proc(a, b: []ec.Languages_Text_Edit) -> bool {
	if len(a) == 0 || len(b) == 0 do return false
	// quick exit if the list of ranges are completely unrelated [O(n)]
	merged := a[0].range
	for edit in a do merged = ec.range_plus_range(merged, edit.range)
	related := false
	for edit in b do if _, ok := ec.range_intersect_ranges(merged, edit.range); ok do related = true
	if !related do return false
	// fallback to a complete check [O(n^2)]
	for edit in a do for other in b do if _, ok := ec.range_intersect_ranges(edit.range, other.range); ok do return true
	return false
}

// Makes the raw edits smaller, one answer after the other, and applies them in the end.
@(private = "file")
run_minimize :: proc(r: ^Format_Run) {
	if is_cancelled(r) {
		run_finish(r, true)
		return
	}
	if len(r.minimal) < len(r.raw) {
		p := ec.editor_worker_compute_more_minimal_edits(r.model, edits_of(r.raw[len(r.minimal)]))
		append(&r.minimal, p)
		base.promise_then(p, r, proc(data: rawptr, _: []ec.Languages_Text_Edit, err: base.Error) {
			r := cast(^Format_Run)data
			if err != nil {
				base.promise_reject(r.out, err)
				run_drop(r)
				return
			}
			run_minimize(r)
		}, run_drop)
		return
	}
	end_source(r)

	edits := make([dynamic]ec.Languages_Text_Edit, context.temp_allocator)
	for p in r.minimal do append(&edits, ..p.value)
	if len(edits) == 0 {
		run_finish(r, false)
		return
	}
	if r.has_editor {
		// use editor to apply edits
		editor := r.editor.editor
		is_silent := !r.is_range && r.mode == .Silent
		formatting_edit_execute(editor, edits[:], !is_silent)
		if !is_silent && r.editor.editor != nil {
			if position, ok := eb.code_editor_get_position(editor).?; ok do eb.code_editor_reveal_position_in_center_if_outside_viewport(editor, position, .Immediate)
		}
	} else {
		apply_to_model(r.model, edits[:])
	}
	run_finish(r, true)
}

@(private = "file")
apply_to_model :: proc(model: ^ec.Text_Model, edits: []ec.Languages_Text_Edit) {
	operations := make([dynamic]ec.Identified_Single_Edit_Operation, 0, len(edits), context.temp_allocator)
	for edit in edits {
		if !formatting_edit_has_range(edit) do continue
		append(&operations, ec.Identified_Single_Edit_Operation{operation = ec.edit_operation_replace_move(ec.range_lift(edit.range), edit.text)})
	}
	if len(operations) == 0 do return
	to_selection :: proc(r: ec.Range) -> ec.Selection {
		return ec.selection_create(r.start_line_number, r.start_column, r.end_line_number, r.end_column)
	}
	initial := to_selection(operations[0].range)
	after := ec.text_model_push_edit_operations(model, {initial}, operations[:], {&initial, proc(data: rawptr, undo_edits: []ec.Valid_Edit_Operation) -> []ec.Selection {
		initial := cast(^ec.Selection)data
		for edit in undo_edits {
			if ec.range_are_intersecting_or_touching(edit.range, initial.range) do return slice.clone([]ec.Selection{to_selection(edit.range)})
		}
		return nil
	}})
	delete(after)
}

// The promises belong to the caller. Those with a selected provider do nothing when none is selected; the others say whether there
// were edits, or true when it was cancelled.

format_document_ranges_with_selected_provider :: proc(
	services: ^platform.Services,
	target: Format_Target,
	ranges: []ec.Range,
	mode: Formatting_Mode,
	progress: Format_Progress,
	token: base.Cancellation_Token,
) -> ^base.Promise(bool) {
	r := run_create(target, ranges, token)
	if r == nil do return base.promise_resolved(false)
	r.is_range, r.mode, r.progress = true, mode, progress
	r.formatters = slice.clone(range_formatters_ordered(lf_features(services), r.model), lf_heap())
	return run_select(r)
}

format_document_ranges_with_provider :: proc(provider: ^ec.Document_Range_Formatting_Edit_Provider, target: Format_Target, ranges: []ec.Range, token: base.Cancellation_Token) -> ^base.Promise(bool) {
	r := run_create(target, ranges, token)
	if r == nil do return base.promise_resolved(false)
	r.is_range = true
	r.formatter = {extension_id = provider.extension_id, display_name = provider.display_name, range = provider}
	out := base.promise_retain(r.out)
	run_start(r)
	return out
}

format_document_with_selected_provider :: proc(services: ^platform.Services, target: Format_Target, mode: Formatting_Mode, progress: Format_Progress, token: base.Cancellation_Token) -> ^base.Promise(bool) {
	r := run_create(target, nil, token)
	if r == nil do return base.promise_resolved(false)
	r.mode, r.progress = mode, progress
	r.formatters = get_real_and_synthetic_document_formatters_ordered(lf_features(services), r.model, lf_heap())
	return run_select(r)
}

format_document_with_provider :: proc(formatter: Formatter, target: Format_Target, mode: Formatting_Mode, token: base.Cancellation_Token) -> ^base.Promise(bool) {
	r := run_create(target, nil, token)
	if r == nil do return base.promise_resolved(false)
	r.mode, r.formatter = mode, formatter
	out := base.promise_retain(r.out)
	run_start(r)
	return out
}

// Edits without applying them ------------------------------------------------------------------------------------------

@(private = "file")
Edits_Request :: struct {
	model:          ^ec.Text_Model, // nil once it is disposed
	model_listener: base.Disposable,
	token:          base.Cancellation_Token, // retained
	formatters:     []Formatter,
	index:          int,
	range:          Maybe(ec.Range), // nil: the document
	options:        ec.Formatting_Options,
	asked:          Edits_Promise,
	out:            Edits_Promise,
}

@(private = "file")
request_create :: proc(model: ^ec.Text_Model, options: ec.Formatting_Options, token: base.Cancellation_Token) -> ^Edits_Request {
	r := new(Edits_Request, lf_heap())
	r.model, r.options, r.token = model, options, base.cancellation_token_retain(token)
	r.model_listener = base.subscribe(&model.on_will_dispose, r, proc(data: rawptr, _: struct{}) {(cast(^Edits_Request)data).model = nil})
	r.out = base.promise_create([]ec.Languages_Text_Edit)
	return r
}

@(private = "file")
request_drop :: proc(data: rawptr) {
	r := cast(^Edits_Request)data
	base.dispose(&r.model_listener)
	base.cancellation_token_release(r.token)
	delete(r.formatters, lf_heap())
	if r.asked != nil do base.promise_release(r.asked)
	base.promise_release(r.out)
	free(r, lf_heap())
}

@(private = "file")
request_empty :: proc(r: ^Edits_Request) {
	base.promise_resolve(r.out, ([]ec.Languages_Text_Edit)(nil))
	request_drop(r)
}

// Resolves to the minimal version of the edits that `r.asked` brings.
@(private = "file")
request_minimize :: proc(r: ^Edits_Request) {
	if r.model == nil || r.asked == nil {
		request_empty(r)
		return
	}
	minimal := ec.editor_worker_compute_more_minimal_edits(r.model, r.asked.value)
	base.promise_follow(r.out, minimal)
	base.promise_release(minimal)
	request_drop(r)
}

// Asks the formatters one after the other until there are edits.
@(private = "file")
request_until_result :: proc(r: ^Edits_Request) {
	for r.model != nil && r.index < len(r.formatters) {
		f := r.formatters[r.index]
		r.index += 1
		if range, ok := r.range.?; ok do r.asked = f.range.provide_document_range_formatting_edits(f.range.data, r.model, range, r.options, r.token)
		else do r.asked = provide_document_edits(f, r.model, r.options, r.token)
		if r.asked == nil do continue
		base.promise_then(r.asked, r, proc(data: rawptr, edits: []ec.Languages_Text_Edit, err: base.Error) {
			r := cast(^Edits_Request)data
			if err != nil do base.on_unexpected_external_error(err)
			if err == nil && len(edits) > 0 {
				request_minimize(r)
				return
			}
			base.promise_release(r.asked)
			r.asked = nil
			request_until_result(r)
		}, request_drop)
		return
	}
	request_empty(r)
}

// Waits for `r.asked`, which may be nil, and reports its error.
@(private = "file")
request_wait :: proc(r: ^Edits_Request) {
	if r.asked == nil {
		request_empty(r)
		return
	}
	base.promise_then(r.asked, r, proc(data: rawptr, _: []ec.Languages_Text_Edit, err: base.Error) {
		r := cast(^Edits_Request)data
		if err != nil {
			base.on_unexpected_external_error(err)
			request_empty(r)
			return
		}
		request_minimize(r)
	}, request_drop)
}

// The next four resolve to nil when there are no edits. The value belongs to the promise, the promise to the caller.

get_document_range_formatting_edits_until_result :: proc(features: ^ec.Language_Features_Service, model: ^ec.Text_Model, range: ec.Range, options: ec.Formatting_Options, token: base.Cancellation_Token) -> ^base.Promise([]ec.Languages_Text_Edit) {
	r := request_create(model, options, token)
	r.range = range
	r.formatters = slice.clone(range_formatters_ordered(features, model), lf_heap())
	out := base.promise_retain(r.out)
	request_until_result(r)
	return out
}

get_document_formatting_edits_until_result :: proc(features: ^ec.Language_Features_Service, model: ^ec.Text_Model, options: ec.Formatting_Options, token: base.Cancellation_Token) -> ^base.Promise([]ec.Languages_Text_Edit) {
	r := request_create(model, options, token)
	r.formatters = get_real_and_synthetic_document_formatters_ordered(features, model, lf_heap())
	out := base.promise_retain(r.out)
	request_until_result(r)
	return out
}

get_document_formatting_edits_with_selected_provider :: proc(features: ^ec.Language_Features_Service, model: ^ec.Text_Model, mode: Formatting_Mode, token: base.Cancellation_Token) -> ^base.Promise([]ec.Languages_Text_Edit) {
	options := ec.text_model_get_options(model)
	r := request_create(model, {tab_size = options.tab_size, insert_spaces = options.insert_spaces}, token)
	r.formatters = get_real_and_synthetic_document_formatters_ordered(features, model, lf_heap())
	out := base.promise_retain(r.out)
	selected := formatting_conflicts_select(r.formatters, model, mode, .File)
	base.promise_then(selected, r, proc(data: rawptr, index: int, err: base.Error) {
		r := cast(^Edits_Request)data
		if err != nil {
			base.promise_reject(r.out, err)
			request_drop(r)
			return
		}
		if r.model != nil && index >= 0 && index < len(r.formatters) do r.asked = provide_document_edits(r.formatters[index], r.model, r.options, r.token)
		request_wait(r)
	}, request_drop)
	base.promise_release(selected)
	return out
}

get_on_type_formatting_edits :: proc(features: ^ec.Language_Features_Service, model: ^ec.Text_Model, position: ec.Position, ch: string16, options: ec.Formatting_Options, token: base.Cancellation_Token) -> ^base.Promise([]ec.Languages_Text_Edit) {
	r := request_create(model, options, token)
	out := base.promise_retain(r.out)
	providers := ec.language_feature_registry_ordered(&features.on_type_formatting_edit_provider, model, false, context.temp_allocator)
	if len(providers) > 0 && slice.contains(providers[0].auto_format_trigger_characters, ch) {
		r.asked = providers[0].provide_on_type_formatting_edits(providers[0].data, model, position, ch, options, token)
	}
	request_wait(r)
	return out
}

// Commands -------------------------------------------------------------------------------------------------------------

@(private = "file")
Format_Command :: struct {
	range:    ec.Range,
	position: ec.Position,
	ch:       string16, // owned
	options:  Maybe(ec.Formatting_Options), // nil: those of the document
}

@(private = "file")
command_drop :: proc(data: rawptr) {
	lf_delete16((cast(^Format_Command)data).ch)
	free(data, lf_heap())
}

@(private = "file")
command_create :: proc(args: []any, options_index: int) -> ^Format_Command {
	c := new(Format_Command, lf_heap())
	if len(args) <= options_index do return c
	switch v in args[options_index] {
	case ec.Formatting_Options: c.options = v
	case base.Js_Value:
		o, is_object := v.(^base.Js_Object)
		if !is_object do break
		tab_size, has_tab_size := base.js_object_get(o, "tabSize").(f64)
		insert_spaces, has_insert_spaces := base.js_object_get(o, "insertSpaces").(bool)
		if has_tab_size && has_insert_spaces do c.options = ec.Formatting_Options{int(tab_size), insert_spaces}
	}
	return c
}

@(private = "file")
command_options :: proc(c: ^Format_Command, model: ^ec.Text_Model) -> ec.Formatting_Options {
	if options, ok := c.options.?; ok do return options
	options := ec.text_model_get_options(model)
	return {tab_size = options.tab_size, insert_spaces = options.insert_spaces}
}

@(private = "file")
js_edits :: proc(edits: []ec.Languages_Text_Edit) -> base.Js_Value {
	return lf_js_text_edits(edits) if len(edits) > 0 else nil
}

@(private)
register_format_commands :: proc() {
	// What upstream's editor.api.ts does: the best formatter wins, unless the application sets another selector.
	_ = formatting_conflicts_set_formatter_selector({nil, proc(_: rawptr, _: []Formatter, _: ^ec.Text_Model, _: Formatting_Mode, _: Formatting_Kind) -> ^base.Promise(int) {
		return base.promise_resolved(0)
	}})

	platform.commands_registry_register_command("_executeFormatRangeProvider", nil, proc(_: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
		uri, has_uri := lf_arg_uri(args, 0)
		range, has_range := lf_arg_range(args, 1)
		if !has_uri || !has_range do return lf_command_error("Unexpected type")
		c := command_create(args, 2)
		c.range = range
		return lf_with_model(services, uri, c, proc(data: rawptr, services: ^platform.Services, model: ^ec.Text_Model) -> ^base.Promise(base.Js_Value) {
			c := cast(^Format_Command)data
			return lf_command_map(get_document_range_formatting_edits_until_result(lf_features(services), model, c.range, command_options(c, model), nil), js_edits)
		}, command_drop)
	})
	platform.commands_registry_register_command("_executeFormatDocumentProvider", nil, proc(_: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
		uri, has_uri := lf_arg_uri(args, 0)
		if !has_uri do return lf_command_error("Unexpected type")
		return lf_with_model(services, uri, command_create(args, 1), proc(data: rawptr, services: ^platform.Services, model: ^ec.Text_Model) -> ^base.Promise(base.Js_Value) {
			c := cast(^Format_Command)data
			return lf_command_map(get_document_formatting_edits_until_result(lf_features(services), model, command_options(c, model), nil), js_edits)
		}, command_drop)
	})
	platform.commands_registry_register_command("_executeFormatOnTypeProvider", nil, proc(_: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
		uri, has_uri := lf_arg_uri(args, 0)
		position, has_position := lf_arg_position(args, 1)
		ch: string16
		has_ch := false
		if len(args) > 2 {
			switch v in args[2] {
			case string: ch, has_ch = lf_utf16(v), true
			case string16: ch, has_ch = v, true
			case base.Js_Value:
				text: string
				text, has_ch = v.(string)
				ch = lf_utf16(text)
			}
		}
		if !has_uri || !has_position || !has_ch do return lf_command_error("Unexpected type")
		c := command_create(args, 3)
		c.position, c.ch = position, lf_clone16(ch)
		return lf_with_model(services, uri, c, proc(data: rawptr, services: ^platform.Services, model: ^ec.Text_Model) -> ^base.Promise(base.Js_Value) {
			c := cast(^Format_Command)data
			return lf_command_map(get_on_type_formatting_edits(lf_features(services), model, c.position, c.ch, command_options(c, model), nil), js_edits)
		}, command_drop)
	})
}
