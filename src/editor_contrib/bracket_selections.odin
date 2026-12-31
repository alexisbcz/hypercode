// Ported from vscode/src/vs/editor/contrib/smartSelect/browser/bracketSelections.ts (MIT)
package editor_contrib

import "base:runtime"
import "core:mem/virtual"
import "core:slice"
import "core:time"
import "hc:base"
import ec "hc:editor_common"

@(private = "file")
MAX_DURATION :: 30 * time.Millisecond
@(private = "file")
MAX_ROUNDS :: 2

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

@(private)
selection_ranges_destroy :: proc(value: [][]ec.Range) {
	for ranges in value do delete(ranges, heap())
	delete(value, heap())
}

// Brackets of one kind.
@(private = "file")
Bracket :: struct {
	text:   string16, // of the opening one
	count:  int, // in this round: brackets that wait for their counterpart
	ranges: [dynamic]ec.Range, // closing brackets without an opening one
}

@(private = "file")
Search :: struct {
	model:            ^ec.Text_Model,
	positions:        []ec.Position,
	buckets:          [][dynamic]ec.Range,
	index:            int, // of the current position
	is_left:          bool, // first to the right, then to the left
	round:            int,
	position:         ec.Position,
	brackets:         [dynamic]Bracket,
	timer:            base.Timer,
	on_model_dispose: base.Disposable,
	result:           ^base.Promise([][]ec.Range),
	arena:            virtual.Arena, // positions and texts
}

// For each position the ranges inside and outside of the brackets around it. Takes breaks when it is slow. When the model goes away in one,
// the result has what was found so far.
bracket_selection_ranges :: proc(model: ^ec.Text_Model, positions: []ec.Position) -> ^base.Promise([][]ec.Range) {
	s := new(Search, heap())
	arena := virtual.arena_allocator(&s.arena)
	s.model = model
	s.positions = slice.clone(positions, arena)
	s.buckets = make([][dynamic]ec.Range, len(positions), arena)
	for &bucket in s.buckets do bucket.allocator = heap()
	s.brackets.allocator = heap()
	s.result = base.promise_create([][]ec.Range, selection_ranges_destroy)
	s.on_model_dispose = base.subscribe(&model.on_will_dispose, s, proc(data: rawptr, _: struct{}) {finish(cast(^Search)data)})
	result := base.promise_retain(s.result)
	if len(positions) > 0 do s.position = positions[0]
	run(s)
	return result
}

@(private = "file")
finish :: proc(s: ^Search) {
	base.clear_timeout(s.timer)
	base.dispose(&s.on_model_dispose)
	ranges := make([][]ec.Range, len(s.buckets), heap())
	for bucket, i in s.buckets do ranges[i] = bucket[:]
	base.promise_resolve(s.result, ranges)
	base.promise_release(s.result)
	clear_brackets(s)
	delete(s.brackets)
	virtual.arena_destroy(&s.arena)
	free(s, heap())
}

@(private = "file")
clear_brackets :: proc(s: ^Search) {
	for b in s.brackets do delete(b.ranges)
	clear(&s.brackets)
}

@(private = "file")
run :: proc(s: ^Search) {
	for s.index < len(s.positions) {
		if !search(s) {
			// continue later
			s.round += 1
			s.timer = base.set_timeout(0, s, proc(data: rawptr) {run(cast(^Search)data)})
			return
		}
		s.round = 0
		if s.is_left {
			s.index += 1
			clear_brackets(s)
		}
		s.is_left = !s.is_left
		if s.index < len(s.positions) do s.position = s.positions[s.index]
	}
	finish(s)
}

@(private = "file")
find_bracket :: proc(s: ^Search, text: string16) -> ^Bracket {
	for &b in s.brackets do if b.text == text do return &b
	append(&s.brackets, Bracket{text = base.text_clone(text, virtual.arena_allocator(&s.arena))})
	b := &s.brackets[len(s.brackets) - 1]
	b.ranges.allocator = heap()
	return b
}

@(private = "file")
has_closing_brackets :: proc(s: ^Search) -> bool {
	for b in s.brackets do if len(b.ranges) > 0 do return true
	return false
}

// false when it took too long and must be continued
@(private = "file")
search :: proc(s: ^Search) -> bool {
	for &b in s.brackets do b.count = 0
	start := time.tick_now()
	for {
		if s.round >= MAX_ROUNDS && (!s.is_left || !has_closing_brackets(s)) do return true
		found: ec.Found_Bracket
		ok: bool
		if s.is_left do found, ok = ec.bracket_pairs_text_model_part_find_prev_bracket(s.model.bracket_pairs, s.position)
		else do found, ok = ec.bracket_pairs_text_model_part_find_next_bracket(s.model.bracket_pairs, s.position)
		if !ok do return true
		if time.tick_since(start) > MAX_DURATION do return false

		is_opening: bool
		text: string16
		switch kind in found.bracket_info {
		case ^ec.Opening_Bracket_Kind: is_opening, text = true, kind.bracket_text
		case ^ec.Closing_Bracket_Kind: text = ec.closing_bracket_kind_get_opening_brackets(kind)[0].bracket_text
		}
		b := find_bracket(s, text)

		if is_opening == !s.is_left {
			// wait for closing (or opening)
			b.count += 1
		} else if b.count > 0 {
			b.count -= 1
		} else if !s.is_left {
			// process closing
			append(&b.ranges, found.range)
		} else if len(b.ranges) > 0 {
			// opening
			closing := b.ranges[0]
			ordered_remove(&b.ranges, 0)
			inner := ec.range_from_positions(ec.range_get_end_position(found.range), ec.range_get_start_position(closing))
			outer := ec.range_from_positions(ec.range_get_start_position(found.range), ec.range_get_end_position(closing))
			append(&s.buckets[s.index], inner, outer)
			add_bracket_leading(s.model, outer, &s.buckets[s.index])
		}
		s.position = ec.range_get_start_position(found.range) if s.is_left else ec.range_get_end_position(found.range)
	}
}

@(private = "file")
add_bracket_leading :: proc(model: ^ec.Text_Model, bracket: ec.Range, bucket: ^[dynamic]ec.Range) {
	if bracket.start_line_number == bracket.end_line_number do return
	// xxxxxxxx {
	//
	// }
	start_line := bracket.start_line_number
	column := ec.text_model_get_line_first_non_whitespace_column(model, start_line)
	if column != 0 && column != bracket.start_column {
		append(bucket, ec.range_create(start_line, column, bracket.end_line_number, bracket.end_column))
		append(bucket, ec.range_create(start_line, 1, bracket.end_line_number, bracket.end_column))
	}

	// xxxxxxxx
	// {
	//
	// }
	above_line := start_line - 1
	if above_line > 0 {
		above_column := ec.text_model_get_line_first_non_whitespace_column(model, above_line)
		if above_column == bracket.start_column && above_column != ec.text_model_get_line_last_non_whitespace_column(model, above_line) {
			append(bucket, ec.range_create(above_line, above_column, bracket.end_line_number, bracket.end_column))
			append(bucket, ec.range_create(above_line, 1, bracket.end_line_number, bracket.end_column))
		}
	}
}
