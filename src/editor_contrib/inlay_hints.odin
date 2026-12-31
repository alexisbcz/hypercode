// Ported from vscode/src/vs/editor/contrib/inlayHints/browser/{inlayHints,inlayHintsContribution}.ts (MIT)
package editor_contrib

import "base:runtime"
import "core:slice"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

Inlay_Hint_Direction :: enum u8 {
	Before,
	After,
}

// The range that a hint is attached to, and at which end of it.
Inlay_Hint_Anchor :: struct {
	range:     ec.Range,
	direction: Inlay_Hint_Direction,
}

// The answer of a provider. Lives until the last hint of it is gone, instead of upstream's dispose.
@(private = "file")
Answer :: struct {
	refs:    int,
	promise: ^base.Promise(Maybe(ec.Inlay_Hint_List)),
}

@(private = "file")
answer_release :: proc(a: ^Answer) {
	a.refs -= 1
	if a.refs > 0 do return
	if list, ok := a.promise.value.?; ok do ec.result_dispose(list.disposer)
	base.promise_release(a.promise)
	free(a, p2_heap())
}

// What the copies of an item have in common.
@(private = "file")
Shared_Hint :: struct {
	refs:        int,
	hint:        ec.Inlay_Hint, // borrowed from `answer` and `resolved`
	answer:      ^Answer,
	is_resolved: bool,
	resolved:    ^base.Promise(Maybe(ec.Inlay_Hint)), // what the hint became; nil: nothing new
	resolving:   ^base.Promise(struct{}), // while the provider works on it
}

// Reference counted.
Inlay_Hint_Item :: struct {
	refs:     int,
	hint:     ^ec.Inlay_Hint,
	anchor:   Inlay_Hint_Anchor,
	provider: ^ec.Inlay_Hints_Provider, // may be gone; only inlay_hint_item_resolve looks into it
	source:   string, // display name of the provider, owned
	shared:   ^Shared_Hint, // private
}

inlay_hint_item_retain :: proc(item: ^Inlay_Hint_Item) -> ^Inlay_Hint_Item {
	item.refs += 1
	return item
}

@(private = "file")
shared_release :: proc(s: ^Shared_Hint) {
	s.refs -= 1
	if s.refs > 0 do return
	answer_release(s.answer)
	base.promise_release(s.resolved)
	free(s, p2_heap())
}

inlay_hint_item_release :: proc(item: ^Inlay_Hint_Item) {
	if item == nil do return
	item.refs -= 1
	if item.refs > 0 do return
	shared_release(item.shared)
	p2_delete(item.source)
	free(item, p2_heap())
}

// A copy at another place, that shares the hint. The caller releases it.
inlay_hint_item_with_anchor :: proc(item: ^Inlay_Hint_Item, anchor: Inlay_Hint_Anchor) -> ^Inlay_Hint_Item {
	copied := p2_new(Inlay_Hint_Item)
	copied^ = {1, item.hint, anchor, item.provider, p2_clone(item.source), item.shared}
	item.shared.refs += 1
	return copied
}

@(private = "file")
Waiting_Resolve :: struct {
	services: ^platform.Services,
	item:     ^Inlay_Hint_Item,
	token:    base.Cancellation_Token,
	out:      ^base.Promise(struct{}),
}

@(private = "file")
waiting_resolve_end :: proc(data: rawptr) {
	w := cast(^Waiting_Resolve)data
	base.promise_resolve(w.out, struct{}{})
	base.promise_release(w.out)
	base.cancellation_token_release(w.token)
	inlay_hint_item_release(w.item)
	free(w, p2_heap())
}

// Completes the hint with the help of the provider. Never fails; the caller releases the promise.
inlay_hint_item_resolve :: proc(services: ^platform.Services, item: ^Inlay_Hint_Item, token: base.Cancellation_Token) -> ^base.Promise(struct{}) {
	s := item.shared
	if s.resolving != nil {
		// Wait for an active resolve operation and try again when that's done.
		w := p2_new(Waiting_Resolve)
		w^ = {services, inlay_hint_item_retain(item), base.cancellation_token_retain(token), base.promise_create(struct{})}
		out := base.promise_retain(w.out)
		base.promise_then(s.resolving, w, proc(data: rawptr, _: struct{}, _: base.Error) {
			self := cast(^Waiting_Resolve)data
			if !base.cancellation_token_is_cancellation_requested(self.token) {
				again := inlay_hint_item_resolve(self.services, self.item, self.token)
				base.promise_follow(self.out, again)
				base.promise_release(again)
				base.promise_release(self.out)
				self.out = p2_done()
			}
			waiting_resolve_end(self)
		}, waiting_resolve_end)
		return out
	}
	features := p2_features(services)
	if s.is_resolved || features == nil do return p2_done()
	is_registered := false
	for entry in features.inlay_hints_provider.entries do if entry.provider == item.provider do is_registered = true
	if !is_registered || item.provider.resolve_inlay_hint == nil do return p2_done()

	resolved := item.provider.resolve_inlay_hint(item.provider.data, &s.hint, token)
	if resolved == nil {
		s.is_resolved = true
		return p2_done()
	}
	s.refs += 1
	s.resolved = resolved
	s.resolving = base.promise_create(struct{})
	out := base.promise_retain(s.resolving)
	finish :: proc(s: ^Shared_Hint, ok: bool) {
		s.is_resolved = ok
		if !ok {
			base.promise_release(s.resolved)
			s.resolved = nil
		}
		done := s.resolving
		s.resolving = nil
		base.promise_resolve(done, struct{}{})
		base.promise_release(done)
		shared_release(s)
	}
	base.promise_then(resolved, s, proc(data: rawptr, value: Maybe(ec.Inlay_Hint), err: base.Error) {
		self := cast(^Shared_Hint)data
		if err != nil {
			base.on_unexpected_external_error(err)
			finish(self, false)
			return
		}
		if hint, ok := value.?; ok {
			if hint.tooltip != nil do self.hint.tooltip = hint.tooltip
			if hint.label != nil do self.hint.label = hint.label
			if hint.text_edits != nil do self.hint.text_edits = hint.text_edits
		}
		finish(self, true)
	}, proc(data: rawptr) {finish(cast(^Shared_Hint)data, false)})
	return out
}

// ---- fragments ----

// The hints of some ranges, by position. Belongs to its promise; items that are kept have to be retained.
Inlay_Hints_Fragments :: struct {
	items:     []^Inlay_Hint_Item,
	ranges:    []ec.Range,
	providers: []^ec.Inlay_Hints_Provider, // those that gave hints or can announce new ones, once each
}

@(private = "file")
fragments_destroy :: proc(f: ^Inlay_Hints_Fragments) {
	if f == nil do return
	for item in f.items do inlay_hint_item_release(item)
	delete(f.items, p2_heap())
	delete(f.ranges, p2_heap())
	delete(f.providers, p2_heap())
	free(f, p2_heap())
}

@(private = "file")
Request :: struct {
	features: ^ec.Language_Features_Service,
	model:    ^ec.Text_Model, // nil once it is disposed
	gone:     base.Disposable,
	token:    base.Cancellation_Token,
	ranges:   []ec.Range,
	slots:    []Slot,
	pending:  int,
	out:      ^base.Promise(^Inlay_Hints_Fragments),
}

@(private = "file")
Slot :: struct {
	request:  ^Request,
	provider: ^ec.Inlay_Hints_Provider,
	promise:  ^base.Promise(Maybe(ec.Inlay_Hint_List)), // retained; nil without an answer
	failed:   bool,
}

// Rejects with a cancellation error when the token is cancelled or the model is disposed. The caller releases the promise.
inlay_hints_fragments_create :: proc(features: ^ec.Language_Features_Service, model: ^ec.Text_Model, ranges: []ec.Range, token: base.Cancellation_Token) -> ^base.Promise(^Inlay_Hints_Fragments) {
	r := p2_new(Request)
	r.features, r.model, r.token = features, model, base.cancellation_token_retain(token)
	r.gone = base.subscribe(&model.on_will_dispose, r, proc(data: rawptr, _: struct{}) {(^Request)(data).model = nil})
	r.ranges = slice.clone(ranges, p2_heap())
	r.out = base.promise_create(^Inlay_Hints_Fragments, fragments_destroy)
	out := base.promise_retain(r.out)
	providers := ec.language_feature_registry_ordered(&features.inlay_hints_provider, model, allocator = context.temp_allocator)
	slice.reverse(providers)
	r.slots = make([]Slot, len(providers) * len(ranges), p2_heap())
	r.pending = 1
	for provider, i in providers do for range, j in ranges {
		s := &r.slots[i * len(ranges) + j]
		s.request, s.provider = r, provider
		s.promise = provider.provide_inlay_hints(provider.data, model, range, r.token)
		if s.promise == nil do continue
		r.pending += 1
		base.promise_then(s.promise, s, proc(data: rawptr, _: Maybe(ec.Inlay_Hint_List), err: base.Error) {
			self := cast(^Slot)data
			if err != nil {
				base.on_unexpected_external_error(err)
				self.failed = true
			}
			finish_one(self.request)
		}, proc(data: rawptr) {
			self := cast(^Slot)data
			self.failed = true
			finish_one(self.request)
		})
	}
	finish_one(r)
	return out
}

@(private = "file")
finish_one :: proc(r: ^Request) {
	r.pending -= 1
	if r.pending > 0 do return
	cancelled := r.model == nil || base.cancellation_token_is_cancellation_requested(r.token)
	items := make([dynamic]^Inlay_Hint_Item, p2_heap())
	used := make([dynamic]^ec.Inlay_Hints_Provider, p2_heap())
	for s in r.slots {
		is_registered := false
		for entry in r.features.inlay_hints_provider.entries do if entry.provider == s.provider do is_registered = true
		list: ec.Inlay_Hint_List
		if s.promise != nil && !s.failed do list = s.promise.value.? or_else {}
		if !cancelled && !s.failed && is_registered && (len(list.hints) > 0 || s.provider.on_did_change_inlay_hints.subscribe != nil) {
			if !slice.contains(used[:], s.provider) do append(&used, s.provider)
		}
		if s.promise == nil do continue
		answer := p2_new(Answer)
		answer^ = {1, s.promise}
		if !cancelled do for hint in list.hints {
			shared := p2_new(Shared_Hint)
			shared.refs, shared.hint, shared.answer = 1, hint, answer
			answer.refs += 1
			item := p2_new(Inlay_Hint_Item)
			item.refs, item.shared, item.hint, item.provider = 1, shared, &shared.hint, s.provider
			item.source = p2_clone(s.provider.display_name if is_registered else "")
			item.anchor = compute_anchor(r.model, hint.position)
			append(&items, item)
		}
		answer_release(answer)
	}
	slice.stable_sort_by(items[:], proc(a, b: ^Inlay_Hint_Item) -> bool {return ec.position_compare(a.hint.position, b.hint.position) < 0})

	if cancelled {
		delete(r.ranges, p2_heap())
		base.promise_reject(r.out, base.cancellation_error())
		delete(items)
		delete(used)
	} else {
		shrink(&items)
		shrink(&used)
		f := p2_new(Inlay_Hints_Fragments)
		f^ = {items[:], r.ranges, used[:]}
		base.promise_resolve(r.out, f)
	}
	base.promise_release(r.out)
	base.dispose(&r.gone)
	base.cancellation_token_release(r.token)
	delete(r.slots, p2_heap())
	p2_free_later(r)
}

// The range to which the item should be attached to.
@(private = "file")
compute_anchor :: proc(model: ^ec.Text_Model, hint_position: ec.Position) -> Inlay_Hint_Anchor {
	position := ec.text_model_validate_position(model, hint_position)
	word_range := get_range_at_position(model, position)
	start, end := ec.range_get_start_position(word_range), ec.range_get_end_position(word_range)
	if ec.position_compare(start, position) < 0 do return {ec.range_from_positions(start, position), .After}
	return {ec.range_from_positions(position, end), .Before}
}

@(private = "file")
get_range_at_position :: proc(model: ^ec.Text_Model, position: ec.Position) -> ec.Range {
	line := position.line_number
	// Always prefer the word range
	if word, ok := ec.text_model_get_word_at_position(model, position); ok do return {line, word.start_column, line, word.end_column}

	ec.tokenization_text_model_part_tokenize_if_cheap(model.tokenization, line)
	tokens := ec.tokenization_text_model_part_get_line_tokens(model.tokenization, line)
	offset := position.column - 1
	index := ec.line_tokens_find_token_index_at_offset(tokens, offset)
	start, end := ec.line_tokens_get_start_offset(tokens, index), ec.line_tokens_get_end_offset(tokens, index)
	if end - start == 1 {
		// Single character token, when at its end try leading/trailing token instead
		if start == offset && index > 1 {
			// leading token
			start, end = ec.line_tokens_get_start_offset(tokens, index - 1), ec.line_tokens_get_end_offset(tokens, index - 1)
		} else if end == offset && index < ec.line_tokens_get_count(tokens) - 1 {
			// trailing token
			start, end = ec.line_tokens_get_start_offset(tokens, index + 1), ec.line_tokens_get_end_offset(tokens, index + 1)
		}
	}
	return {line, start + 1, line, end + 1}
}

// ---- command ----

@(private = "file")
documentation_to_js :: proc(o: ^base.Js_Object, tooltip: ec.Documentation, allocator: runtime.Allocator) {
	switch t in tooltip {
	case string: base.js_object_set(o, "tooltip", base.js_string(t, allocator))
	case base.Markdown_String: base.js_object_set(o, "tooltip", p2_markdown_to_js(t, allocator))
	}
}

@(private = "file")
hint_to_js :: proc(hint: ec.Inlay_Hint, allocator: runtime.Allocator) -> base.Js_Value {
	o := base.js_object_create(allocator)
	switch label in hint.label {
	case string16: base.js_object_set(o, "label", p2_utf8(label, allocator))
	case []ec.Inlay_Hint_Label_Part:
		parts := base.js_array_create(allocator)
		for part in label {
			p := base.js_object_create(allocator)
			base.js_object_set(p, "label", p2_utf8(part.label, allocator))
			documentation_to_js(p, part.tooltip, allocator)
			if command, ok := part.command.?; ok do base.js_object_set(p, "command", p2_command_to_js(command, allocator))
			if location, ok := part.location.?; ok {
				l := base.js_object_create(allocator)
				base.js_object_set(l, "uri", base.uri_to_string(location.uri, allocator = allocator))
				base.js_object_set(l, "range", p2_range_to_js(location.range, allocator))
				base.js_object_set(p, "location", l)
			}
			append(&parts.items, p)
		}
		base.js_object_set(o, "label", parts)
	}
	documentation_to_js(o, hint.tooltip, allocator)
	if hint.text_edits != nil {
		edits := base.js_array_create(allocator)
		for edit in hint.text_edits {
			e := base.js_object_create(allocator)
			base.js_object_set(e, "range", p2_range_to_js(edit.range, allocator))
			base.js_object_set(e, "text", p2_utf8(edit.text, allocator))
			append(&edits.items, e)
		}
		base.js_object_set(o, "textEdits", edits)
	}
	position := base.js_object_create(allocator)
	base.js_object_set(position, "lineNumber", f64(hint.position.line_number))
	base.js_object_set(position, "column", f64(hint.position.column))
	base.js_object_set(o, "position", position)
	if hint.kind != .Unknown do base.js_object_set(o, "kind", f64(int(hint.kind)))
	if hint.padding_left do base.js_object_set(o, "paddingLeft", true)
	if hint.padding_right do base.js_object_set(o, "paddingRight", true)
	return o
}

register_inlay_hints :: proc() {
	eb.register_editor_contribution(INLAY_HINTS_CONTROLLER_ID, inlay_hints_controller_create, .After_First_Render)
	register_hover_participant(inlay_hints_hover_create)

	// Arguments: resource, range
	_ = platform.commands_registry_register_command("_executeInlayHintProvider", nil, proc(_: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
		illegal :: proc() -> ^base.Promise(base.Js_Value) {return base.promise_rejected(base.Js_Value, base.error_create("Illegal argument"))}
		if len(args) < 2 do return illegal()
		uri, is_uri := p2_uri_from_arg(args[0])
		range, is_range := args[1].(ec.Range)
		if !is_range do range, is_range = p2_range_from_js(platform.command_arg_js(args, 1))
		if !is_uri || !is_range do return illegal()
		return lf_with_model(services, uri, new_clone(range, p2_heap()), proc(data: rawptr, services: ^platform.Services, model: ^ec.Text_Model) -> ^base.Promise(base.Js_Value) {
			fragments := inlay_hints_fragments_create(p2_features(services), model, {(^ec.Range)(data)^}, nil)
			return lf_command_map(fragments, proc(f: ^Inlay_Hints_Fragments) -> base.Js_Value {
				allocator := platform.command_result_allocator()
				result := base.js_array_create(allocator)
				for item in f.items do append(&result.items, hint_to_js(item.hint^, allocator))
				return result
			})
		}, proc(data: rawptr) {free(data, p2_heap())})
	})
}
