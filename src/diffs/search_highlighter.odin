// Ported from pierre/packages/diffs/src/search/{SearchHighlighter.ts,findRangeAtPoint.ts} (Apache-2.0)
// Paints matches over the text of mounted rows with ::highlight(). `dom` sets the ranges of a highlight name as a whole, so
// the highlighters of a document register themselves and their ranges are joined in the next frame.
package diffs

import "base:runtime"
import "core:slice"
import "hc:dom"

Search_Highlight_Range :: struct {
	start_character: int,
	end_character:   int,
	current:         bool,
}

// One painted match. The text nodes are retained, so a range outlives its row; `row` is only compared.
@(private = "file")
Painted_Range :: struct {
	range:           dom.Range,
	current:         bool,
	row:             ^dom.Element,
	start_character: int,
}

Search_Highlighter :: struct {
	doc:               ^dom.Document,
	ranges:            [dynamic]Painted_Range, // the ranges of a row together, in reading order
	marked_buttons:    [dynamic]^dom.Element, // retained
	current_range:     dom.Range,
	has_current_range: bool,
}

@(private = "file")
highlighters: [dynamic]^Search_Highlighter

// Fills `out` with the matches of a source line in order, borrowed until the next call; empty when there are none.
Search_Line_Matches :: proc(data: rawptr, line_number: int, side: Selection_Side) -> []Search_Highlight_Range

// The caller owns it: search_highlighter_destroy.
search_highlighter_create :: proc(doc: ^dom.Document, allocator := context.allocator) -> ^Search_Highlighter {
	h := new(Search_Highlighter, allocator)
	h.doc = doc
	h.ranges.allocator = allocator
	h.marked_buttons.allocator = allocator
	if highlighters.allocator.procedure == nil do highlighters.allocator = runtime.heap_allocator()
	append(&highlighters, h)
	return h
}

search_highlighter_destroy :: proc(h: ^Search_Highlighter) {
	if h == nil do return
	search_highlighter_clear(h)
	if i, found := slice.linear_search(highlighters[:], h); found do unordered_remove(&highlighters, i)
	delete(h.ranges)
	delete(h.marked_buttons)
	free(h, h.marked_buttons.allocator)
}

search_highlighter_clear :: proc(h: ^Search_Highlighter) {
	for button in h.marked_buttons {
		dom.remove_attribute(button, "data-search-match")
		dom.node_release(button)
	}
	clear(&h.marked_buttons)
	h.has_current_range = false
	if len(h.ranges) == 0 do return
	for r in h.ranges {
		dom.node_release(r.range.start.node)
		dom.node_release(r.range.end.node)
	}
	clear(&h.ranges)
	publish_ranges(h.doc)
}

search_row_line_number :: proc(row: ^dom.Element) -> int {return int_attribute(row, "data-line")}

// Unchanged rows on the old side of a split diff belong to the deletions too.
search_row_side :: proc(row: ^dom.Element) -> Selection_Side {
	if type, _ := dom.get_attribute(row, "data-line-type"); type == "change-deletion" do return .Deletions
	return dom.closest(row, "[data-deletions]") != nil ? .Deletions : .Additions
}

// The start of the painted match under a point in a row. The ranges are in reading order, so a binary search measures only a
// few of them even in a row that holds thousands.
search_highlighter_match_start_at_point :: proc(h: ^Search_Highlighter, row: ^dom.Element, x, y: f64) -> (start_character: int, ok: bool) {
	start, end := -1, len(h.ranges)
	for entry, i in h.ranges do if entry.row == row {
		start = i
		break
	}
	if start < 0 do return
	for start < end {
		middle := (start + end) / 2
		entry := h.ranges[middle]
		if entry.row != row {
			end = middle
			continue
		}
		rects := dom.get_range_client_rects(entry.range)
		if len(rects) == 0 do return
		first, last := rects[0], rects[len(rects) - 1]
		if y >= last.y + last.h || (y >= last.y && x >= last.x + last.w) {
			start = middle + 1
		} else if y < first.y || (y < first.y + first.h && x < first.x) {
			end = middle
		} else {
			// A match that wraps has a piece on each visual line. A point in the empty space beside one is not on it.
			for r in rects do if x >= r.x && x < r.x + r.w && y >= r.y && y < r.y + r.h do return entry.start_character, true
			return
		}
	}
	return
}

// Looks up matches only for the mounted rows below `root`, on each side of a split diff.
search_highlighter_paint :: proc(h: ^Search_Highlighter, root: ^dom.Node, data: rawptr, get_matches: Search_Line_Matches) {
	before := len(h.ranges)
	for row in dom.query_all(root, "[data-line][data-line-type]") {
		matches := get_matches(data, search_row_line_number(row), search_row_side(row))
		if len(matches) > 0 do paint_line(h, row, matches)
	}
	if len(h.ranges) != before do publish_ranges(h.doc)
}

// A range can cross token spans. Character and text node offsets are both UTF-16.
@(private = "file")
paint_line :: proc(h: ^Search_Highlighter, row: ^dom.Element, matches: []Search_Highlight_Range) {
	offset, index := 0, 0
	range: dom.Range
	open := false
	for node := next_text(row, row); node != nil && index < len(matches); node = next_text(node, row) {
		end := offset + len(node.text)
		for index < len(matches) {
			match := matches[index]
			if match.start_character >= end do break
			if !open {
				range.start = {node, match.start_character - offset}
				open = true
			}
			if match.end_character > end do break
			range.end = {node, match.end_character - offset}
			dom.node_retain(range.start.node)
			dom.node_retain(range.end.node)
			append(&h.ranges, Painted_Range{range, match.current, row, match.start_character})
			if match.current && !h.has_current_range do h.current_range, h.has_current_range = range, true
			open = false
			index += 1
		}
		offset = end
	}
	if index >= len(matches) do return
	// A match that does not fit is in the hidden part of a cut-off line. Its button stands in for it.
	button := dom.query(row, "[data-expand-line]")
	if button == nil do return
	current := matches[index].current
	dom.set_attribute(button, "data-search-match", current ? "current" : "")
	dom.node_retain(button)
	append(&h.marked_buttons, button)
	if current && !h.has_current_range do h.current_range, h.has_current_range = dom.range_of_contents(button), true
}

// The next text node in tree order after `node`, inside `root`.
@(private = "file")
next_text :: proc(node, root: ^dom.Node) -> ^dom.Node {
	n := node
	for {
		if n.first != nil do n = n.first
		else {
			for n != root && n.next == nil do n = n.parent
			if n == root do return nil
			n = n.next
		}
		if n.kind == .Text do return n
	}
}

@(private = "file")
publish_ranges :: proc(doc: ^dom.Document) {queue_render(doc, doc, run_publish)}

// Joins the ranges of all highlighters of a document. Runs before the frame is painted.
@(private = "file")
run_publish :: proc(data: rawptr, time: f64) {search_highlighter_flush((^dom.Document)(data))}

// Publishes the ranges now instead of in the next frame. Call it after painting inside a frame.
search_highlighter_flush :: proc(doc: ^dom.Document) {
	dequeue_render(doc, run_publish)
	matches := make([dynamic]dom.Range, context.temp_allocator)
	current := make([dynamic]dom.Range, context.temp_allocator)
	for h in highlighters do if h.doc == doc do for r in h.ranges do append(r.current ? &current : &matches, r.range)
	dom.highlight_set(doc, "diffs-search-match", matches[:])
	dom.highlight_set(doc, "diffs-search-current", current[:], 1)
}
