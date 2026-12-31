// Ported from vscode/src/vs/editor/contrib/suggest/browser/wordDistance.ts (MIT)
package editor_contrib

import "base:runtime"
import "core:slice"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"

// How far the next occurrence of a suggested word is from the cursor, in nested blocks. nil is `WordDistance.None`.
Word_Distance :: struct {
	refs:         int,
	editor:       ^eb.Code_Editor,
	position:     ec.Position,
	current_word: string16, // owned; does not count
	ranges:       ^base.Promise([][]ec.Range), // one list: the blocks around the position
	word_ranges:  ^base.Promise(ec.Word_Ranges),
}

@(private = "file")
FAR :: 2 << 20

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

word_distance_retain :: proc(w: ^Word_Distance) -> ^Word_Distance {
	if w != nil do w.refs += 1
	return w
}

word_distance_release :: proc(w: ^Word_Distance) {
	if w == nil do return
	w.refs -= 1
	if w.refs > 0 do return
	if w.ranges != nil do base.promise_release(w.ranges)
	if w.word_ranges != nil do base.promise_release(w.word_ranges)
	base.text_delete_utf16(w.current_word, heap())
	free(w, heap())
}

@(private = "file")
Creation :: struct {
	distance:         ^Word_Distance,
	model:            ^ec.Text_Model, // nil once it is gone
	on_model_dispose: base.Disposable,
	result:           ^base.Promise(^Word_Distance),
}

// Only for as long as the editor lives. The value is owned by the promise.
word_distance_create :: proc(editor: ^eb.Code_Editor) -> ^base.Promise(^Word_Distance) {
	model := eb.code_editor_get_model(editor)
	if !eb.code_editor_get_options(editor).suggest.locality_bonus || model == nil || !ec.editor_worker_can_compute(model) {
		return base.promise_resolved((^Word_Distance)(nil), word_distance_release)
	}
	position := eb.code_editor_get_position(editor).?

	c := new(Creation, heap())
	c.model = model
	c.on_model_dispose = base.subscribe(&model.on_will_dispose, c, proc(data: rawptr, _: struct{}) {
		c := cast(^Creation)data
		c.model = nil
		base.dispose(&c.on_model_dispose)
	})
	c.result = base.promise_create(^Word_Distance, word_distance_release)
	c.distance = new(Word_Distance, heap())
	c.distance^ = {
		refs         = 1,
		editor       = editor,
		position     = position,
		current_word = base.text_clone(ec.text_model_get_word_until_position(model, position).word, heap()),
	}
	c.distance.ranges = bracket_selection_ranges(model, {position})
	result := base.promise_retain(c.result)

	// ok = false: no word distance
	finish :: proc(c: ^Creation, ok: bool) {
		if !ok {
			word_distance_release(c.distance)
			c.distance = nil
		}
		base.promise_resolve(c.result, c.distance)
		base.promise_release(c.result)
		base.dispose(&c.on_model_dispose)
		free(c, heap())
	}
	base.promise_then(c.distance.ranges, c, proc(data: rawptr, ranges: [][]ec.Range, err: base.Error) {
		c := cast(^Creation)data
		if err != nil || c.model == nil || len(ranges) == 0 || len(ranges[0]) == 0 {
			finish(c, false)
			return
		}
		configuration := ec.language_configuration_service_get_language_configuration(c.model.language_configuration, ec.text_model_get_language_id(c.model))
		word_definition := ec.resolved_language_configuration_get_word_definition(configuration)
		c.distance.word_ranges = ec.editor_worker_compute_word_ranges(c.model, ranges[0][0], word_definition)
		if c.distance.word_ranges == nil {
			finish(c, false)
			return
		}
		base.promise_then(c.distance.word_ranges, c, proc(data: rawptr, _: ec.Word_Ranges, err: base.Error) {
			finish(cast(^Creation)data, err == nil)
		}, proc(data: rawptr) {finish(cast(^Creation)data, false)})
	}, proc(data: rawptr) {finish(cast(^Creation)data, false)})
	return result
}

word_distance_distance :: proc(w: ^Word_Distance, anchor: ec.Position, item: ^ec.Completion_Item) -> f64 {
	if w == nil do return 0
	if position, ok := eb.code_editor_get_position(w.editor).?; !ok || position != w.position do return 0
	if item.kind == .Keyword || item.label.label == w.current_word do return FAR
	word_lines := w.word_ranges.value[item.label.label]
	if len(word_lines) == 0 do return FAR

	idx, found := slice.binary_search_by(word_lines[:], ec.range_from_positions(anchor, anchor), proc(a, key: ec.Range) -> slice.Ordering {
		order := ec.range_compare_ranges_using_starts(a, key)
		return .Less if order < 0 else .Greater if order > 0 else .Equal
	})
	best_word_range := word_lines[idx if found else max(0, idx - 1)]
	blocks := w.ranges.value[0]
	block_distance := len(blocks)
	for range in blocks {
		if !ec.range_contains_range(range, best_word_range) do break
		block_distance -= 1
	}
	return f64(block_distance)
}
