// Ported from pierre/packages/diffs/src/utils/realignChangeContent.ts (Apache-2.0)
// A diff has one change block for each replaced run, with all deleted lines before all added lines. Renderers pair a
// block's lines by position, so {deletions: 1, additions: 2} pairs the deleted line with the first added line even when the
// second one is its edited version. realign_change_content_by_similarity splits such blocks so the most similar lines pair
// up and the rest become pure insert or delete rows at the block's edges.
package diffs

import "hc:base"

// Blocks that need more line comparisons than this keep the pairing by position.
@(private = "file")
MAX_ALIGNMENT_COMPARISONS :: 4096

// A shifted pairing must beat the pairing by position by this much for each pair.
@(private = "file")
MIN_IMPROVEMENT_PER_PAIR :: 0.5

// Replaces the content lists of the hunks where a better pairing exists. The number of rendered rows does not change.
realign_change_content_by_similarity :: proc(hunks: []Hunk, deletion_lines, addition_lines: []string16, allocator := context.allocator) {
	for &hunk in hunks {
		out: [dynamic]Hunk_Content
		out.allocator = context.temp_allocator
		changed := false
		for content, i in hunk.hunk_content {
			if content.type == .Change {
				if blocks, count := realign_change_block(content, deletion_lines, addition_lines); count > 0 {
					if !changed do append(&out, ..hunk.hunk_content[:i])
					changed = true
					append(&out, ..blocks[:count])
					continue
				}
			}
			if changed do append(&out, content)
		}
		if !changed do continue
		hunk.hunk_content = make([]Hunk_Content, len(out), allocator)
		copy(hunk.hunk_content, out[:])
	}
}

// The blocks a change block splits into; count 0 when it is balanced, too large, or already best paired by position.
@(private = "file")
realign_change_block :: proc(content: Hunk_Content, deletion_lines, addition_lines: []string16) -> (blocks: [3]Hunk_Content, count: int) {
	deletions, additions := content.deletions, content.additions
	pair_count := min(deletions, additions)
	surplus := abs(additions - deletions)
	if pair_count == 0 || surplus == 0 || pair_count * (surplus + 1) > MAX_ALIGNMENT_COMPARISONS do return

	// Whitespace does not matter for which lines pair up.
	stripped_deletions := strip_lines(deletion_lines, content.deletion_line_index, deletions)
	defer strip_lines_destroy(stripped_deletions)
	stripped_additions := strip_lines(addition_lines, content.addition_line_index, additions)
	defer strip_lines_destroy(stripped_additions)

	additions_are_longer := additions > deletions
	best_offset := 0
	best_score := -1.0
	for offset in 0 ..= surplus {
		score := 0.0
		for pair in 0 ..< pair_count {
			score += line_similarity(
				stripped_deletions[pair + (0 if additions_are_longer else offset)],
				stripped_additions[pair + (offset if additions_are_longer else 0)],
			)
		}
		if offset == 0 {
			best_score = score + f64(pair_count) * MIN_IMPROVEMENT_PER_PAIR
		} else if score > best_score {
			best_score = score
			best_offset = offset
		}
	}
	if best_offset == 0 do return

	push :: proc(blocks: ^[3]Hunk_Content, count: ^int, deletions, additions, deletion_index, addition_index: int) {
		if deletions <= 0 && additions <= 0 do return
		blocks[count^] = {
			type                = .Change,
			deletions           = deletions,
			additions           = additions,
			deletion_line_index = deletion_index,
			addition_line_index = addition_index,
		}
		count^ += 1
	}
	d, a := content.deletion_line_index, content.addition_line_index
	if additions_are_longer {
		push(&blocks, &count, 0, best_offset, d, a)
		push(&blocks, &count, pair_count, pair_count, d, a + best_offset)
		push(&blocks, &count, 0, additions - pair_count - best_offset, d + pair_count, a + best_offset + pair_count)
	} else {
		push(&blocks, &count, best_offset, 0, d, a)
		push(&blocks, &count, pair_count, pair_count, d + best_offset, a)
		push(&blocks, &count, deletions - pair_count - best_offset, 0, d + best_offset + pair_count, a + pair_count)
	}
	return
}

@(private = "file")
strip_lines :: proc(lines: []string16, start, count: int) -> [][]u16 {
	out := make([][]u16, count)
	for i in 0 ..< count {
		if start + i >= len(lines) do continue
		units := base.text_units(lines[start + i])
		stripped := make([]u16, len(units))
		n := 0
		for unit in units {
			if base.text_is_white_space(u32(unit)) do continue
			stripped[n] = unit
			n += 1
		}
		out[i] = stripped[:n]
	}
	return out
}

@(private = "file")
strip_lines_destroy :: proc(lines: [][]u16) {
	for line in lines do delete(line)
	delete(lines)
}

// 0..1: shared prefix plus shared suffix over the longer length.
@(private = "file")
line_similarity :: proc(a, b: []u16) -> f64 #no_bounds_check {
	max_length, min_length := max(len(a), len(b)), min(len(a), len(b))
	if max_length == 0 do return 1
	if min_length == 0 do return 0
	prefix := 0
	for prefix < min_length && a[prefix] == b[prefix] do prefix += 1
	suffix := 0
	for suffix < min_length - prefix && a[len(a) - 1 - suffix] == b[len(b) - 1 - suffix] do suffix += 1
	return f64(prefix + suffix) / f64(max_length)
}
