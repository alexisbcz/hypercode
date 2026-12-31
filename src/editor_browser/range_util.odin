// Ported from vscode/src/vs/editor/browser/viewParts/viewLines/rangeUtil.ts (MIT)
//
// Results are in the temporary allocator; nil = nothing to measure.
package editor_browser

import "core:slice"
import "hc:base"
import "hc:dom"

@(private = "file")
merge_adjacent_ranges :: proc(ranges: []Float_Horizontal_Range) -> []Float_Horizontal_Range {
	if len(ranges) == 1 do return ranges // There is nothing to merge
	slice.stable_sort_by(ranges, proc(a, b: Float_Horizontal_Range) -> bool {return float_horizontal_range_compare(a, b) < 0})
	n := 0
	for range in ranges[1:] {
		prev := &ranges[n]
		if prev.left + prev.width + 0.9 >= range.left { 	// account for rounding errors
			prev.width = max(prev.width, range.left + range.width - prev.left)
		} else {
			n += 1
			ranges[n] = range
		}
	}
	return ranges[:n + 1]
}

// The rects of bidirectional text do not come sorted.
@(private = "file")
create_horizontal_ranges_from_client_rects :: proc(client_rects: []dom.Box, c: ^Dom_Reading_Context) -> []Float_Horizontal_Range {
	if len(client_rects) == 0 do return nil
	delta_left, scale := dom_reading_context_client_rect(c)
	result := make([]Float_Horizontal_Range, len(client_rects), context.temp_allocator)
	for r, i in client_rects do result[i] = {max(0, (r.x - delta_left) / scale), r.w / scale}
	return merge_adjacent_ranges(result)
}

// The horizontal range of a single child. Unlike a collapsed text range, this gives the edges of its box, not of its glyphs.
range_util_read_horizontal_range_for_element :: proc(dom_node: ^dom.Element, child_index: int, c: ^Dom_Reading_Context) -> (Float_Horizontal_Range, bool) {
	child := dom.child_at(dom_node, child_index)
	if child == nil do return {}, false
	client_rects := dom.get_client_rects(child)
	dom_reading_context_mark_did_dom_layout(c)
	ranges := create_horizontal_ranges_from_client_rects(client_rects, c)
	if len(ranges) == 0 do return {}, false
	return ranges[0], true
}

range_util_read_horizontal_ranges :: proc(
	dom_node: ^dom.Element,
	start_child_index, start_offset, end_child_index, end_offset: int,
	c: ^Dom_Reading_Context,
) -> []Float_Horizontal_Range {
	start_child_index, end_child_index := start_child_index, end_child_index
	start_offset, end_offset := start_offset, end_offset
	last := int(dom_node.child_count) - 1
	if last < 0 do return nil
	start_child_index = clamp(start_child_index, 0, last)
	end_child_index = clamp(end_child_index, 0, last)

	start_child := dom.child_at(dom_node, start_child_index)
	if start_child_index == end_child_index && start_offset == end_offset && start_offset == 0 && start_child.first == nil {
		// We must find the position at the beginning of a <span>
		// To cover cases of empty <span>s, avoid using a range and use the <span>'s bounding box
		client_rects := dom.get_client_rects(start_child)
		dom_reading_context_mark_did_dom_layout(c)
		return create_horizontal_ranges_from_client_rects(client_rects, c)
	}

	// If crossing over to a span only to select offset 0, then use the previous span's maximum offset
	if start_child_index != end_child_index && end_child_index > 0 && end_offset == 0 {
		end_child_index -= 1
		end_offset = base.MAX_SAFE_SMALL_INTEGER
	}

	start_element := start_child.first
	end_child := start_child if end_child_index == start_child_index else dom.child_at(dom_node, end_child_index)
	end_element := end_child.first
	if start_element == nil || end_element == nil {
		// When having an empty <span> (without any text content), try to move to the previous <span>
		if start_element == nil && start_offset == 0 && start_child_index > 0 {
			start_element = dom.child_at(dom_node, start_child_index - 1).first
			start_offset = base.MAX_SAFE_SMALL_INTEGER
		}
		if end_element == nil && end_offset == 0 && end_child_index > 0 {
			end_element = dom.child_at(dom_node, end_child_index - 1).first
			end_offset = base.MAX_SAFE_SMALL_INTEGER
		}
	}
	if start_element == nil || end_element == nil do return nil

	start_offset = clamp(start_offset, 0, len(start_element.text))
	end_offset = clamp(end_offset, 0, len(end_element.text))
	client_rects := dom.get_range_client_rects({{start_element, start_offset}, {end_element, end_offset}})
	dom_reading_context_mark_did_dom_layout(c)
	return create_horizontal_ranges_from_client_rects(client_rects, c)
}
