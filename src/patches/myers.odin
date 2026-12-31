// Ported from pierrecomputer/pierre/packages/patches/src/myers.wat (Apache-2.0)
package patches

import "base:intrinsics"
import "core:simd"

// The furthest path on a diagonal. `last` links to its last node, 0 is the empty path.
@(private)
Path :: struct {
	old_pos: i32,
	last:    u32,
}

// Paths share immutable nodes in Workspace.nodes. A link is a node index << 2 | its kind:
//   0  two words: previous link, flags | count (flags 0 = common run)
//   1  one word: previous link; one removed token
//   2  one word: previous link; one added token
// The first word of a node that reserve_nodes has moved is the new link | 3.
@(private = "file")
UNDEFINED :: i32(-0x7f7f7f80) // 0x80808080: fails every range test below
@(private = "file")
COUNT_MASK :: u32(0x3fffffff)
@(private = "file")
NODE_BASE :: 1 // so that no link is 0
// Node words before the first compaction and after it. Below the first bar a diff pays nothing for it;
// later a small bar is fastest, because the nodes stay in the cache.
@(private = "file")
COMPACT_FIRST :: 0x10000000 / 4
@(private = "file")
COMPACT_MIN :: 0x400000 / 4

// flags | count of the node that a link points to
@(private = "file")
node_run :: #force_inline proc(nodes: []u32, link: u32) -> u32 {
	kind := link & 3
	return kind << 30 | 1 if kind != 0 else nodes[link >> 2 + 1]
}

// Makes room for `room` words at `top` and returns the new top. Most nodes die as diagonals move on, but the
// bump allocation keeps them: past the bar, this copies the paths of best_path[first:last + 1], joining each
// added or removed run into one node, and slides them down to the first node.
@(private = "file")
reserve_nodes :: proc(ws: ^Workspace, old_top, room, first, last: int) -> (top: int, err: Error) {
	top = old_top
	if top - NODE_BASE + room > ws.compact_at {
		start := top
		to := start
		delta := start - NODE_BASE // links hold final positions
		for &entry in ws.best_path[first:last + 1] {
			if entry.old_pos == UNDEFINED do continue
			link := entry.last
			slot := &entry.last
			slot_node := -1 // the slot is a node word that can move when `nodes` grows
			set :: #force_inline proc(ws: ^Workspace, slot: ^u32, slot_node: int, v: u32) {
				if slot_node >= 0 do ws.nodes[slot_node] = v
				else do slot^ = v
			}
			walk: for {
				if link == 0 {
					set(ws, slot, slot_node, 0)
					break
				}
				node := link >> 2
				next := ws.nodes[node]
				if next & 3 == 3 {
					set(ws, slot, slot_node, next &~ 3)
					break
				}
				if to + 2 > len(ws.nodes) {
					if !set_len(&ws.nodes, to + max(to / 4, 1024)) do return 0, .Out_Of_Memory
				}
				copied := u32(to - delta) << 2
				set(ws, slot, slot_node, copied)
				run := node_run(ws.nodes[:], link)
				ws.nodes[node] = copied | 3
				link = next
				for link != 0 {
					node = link >> 2
					v := node_run(ws.nodes[:], link)
					if (v ~ run) >> 30 != 0 do break
					next = ws.nodes[node]
					if next & 3 == 3 {
						// an older part of this run is already copied: end on its count and link
						p := int(next >> 2) + delta
						ws.nodes[to] = ws.nodes[p]
						ws.nodes[to + 1] = run + ws.nodes[p + 1] & COUNT_MASK
						to += 2
						break walk
					}
					run += v & COUNT_MASK
					link = next
				}
				ws.nodes[to + 1] = run
				slot_node = to
				to += 2
			}
		}
		live := to - start
		copy(ws.nodes[NODE_BASE:], ws.nodes[start:to])
		top = NODE_BASE + live
		ws.compact_at = max(2 * live, COMPACT_MIN)
	}
	if top + room > len(ws.nodes) {
		size := top + room
		size += size / 4
		if size >= 1 << 30 do size = top + room
		if size >= 1 << 30 || !set_len(&ws.nodes, size) do return 0, .Out_Of_Memory
	}
	ws.node_limit = len(ws.nodes)
	// stop at the bar, so that a compaction finds free memory above `top` for its copies
	bar := NODE_BASE + ws.compact_at
	if bar - top > room && bar < ws.node_limit do ws.node_limit = bar
	return
}

// jsdiff's Myers O(ND) loop over token ids: same tie-breaks and diagonal limits. Returns the last link of the
// finished path. `found` is false when the edit distance is larger than max_edits.
@(private)
myers :: proc(ws: ^Workspace, old_ids, new_ids: []u32, max_edits := max(int)) -> (last: u32, found: bool, err: Error) {
	#no_bounds_check {
		if len(old_ids) + len(new_ids) > 0x0ffffffc do return 0, false, .Out_Of_Memory
		m, n := i32(len(old_ids)), i32(len(new_ids))
		max_d := i32(min(len(old_ids) + len(new_ids), max(max_edits, 0)))
		ws.compact_at = COMPACT_FIRST
		if !set_len(&ws.best_path, 2 * int(max_d) + 4) do return 0, false, .Out_Of_Memory
		if !set_len(&ws.nodes, max(len(ws.nodes), 1024)) do return 0, false, .Out_Of_Memory
		best := raw_data(ws.best_path)[max_d + 1:] // indexed by diagonal
		nodes := raw_data(ws.nodes)
		limit := min(len(ws.nodes), NODE_BASE + ws.compact_at)
		top := NODE_BASE
		best[-1].old_pos = UNDEFINED
		best[1].old_pos = UNDEFINED
		min_diag, max_diag := i32(-0x40000000), i32(0x40000000)
		d, k, k_end := i32(0), i32(0), i32(0)
		old_pos := i32(-1) // the seed: diagonal 0 with an empty path
		link := u32(0)
		for {
			// extend along the common run
			po, pn := int(old_pos) + 1, int(old_pos - k) + 1
			room := min(len(old_ids) - po, len(new_ids) - pn)
			run := 0
			if room > 0 && old_ids[po] == new_ids[pn] {
				run = 1
				for run + 4 <= room {
					a := intrinsics.unaligned_load(cast(^#simd[4]u32)&old_ids[po + run])
					b := intrinsics.unaligned_load(cast(^#simd[4]u32)&new_ids[pn + run])
					if simd.reduce_or(a ~ b) != 0 do break
					run += 4
				}
				for run < room && old_ids[po + run] == new_ids[pn + run] do run += 1
				old_pos += i32(run)
				nodes[top] = link
				nodes[top + 1] = u32(run)
				link = u32(top) << 2
				top += 2
			}

			new_end := old_pos - k + 1 >= n
			if old_pos + 1 >= m {
				if new_end do return link, true, .None
				// bottom edge: higher diagonals can no longer win (jsdiff skips this for the seed)
				if d != 0 && k - 1 < max_diag {
					max_diag = k - 1
					k_end = k - 1
				}
			}
			best[k] = {old_pos, link}
			if new_end && d != 0 && k + 1 > min_diag do min_diag = k + 1

			// the next diagonal that a path can reach
			k += 2
			remove, add: Path
			can_add, can_remove: bool
			for {
				if k > k_end {
					d += 1
					if d > max_d do return 0, false, .None
					best[-d - 1].old_pos = UNDEFINED
					best[d + 1].old_pos = UNDEFINED
					k = max(min_diag, -d)
					k_end = min(max_diag, d)
					words := (int(d) + 1) * 4 // at most 3 words per step
					if words > limit - top {
						// only best[k - 1 .. k_end + 1] can be read from now on
						zero := int(max_d) + 1
						top, err = reserve_nodes(ws, top, words, zero + int(k) - 1, zero + int(k_end) + 1)
						if err != .None do return 0, false, err
						nodes = raw_data(ws.nodes)
						limit = ws.node_limit
					}
					continue
				}
				remove = best[k - 1]
				best[k - 1].old_pos = UNDEFINED
				add = best[k + 1]
				// 0 <= new position after an insertion < n, and the same for a removal in the old text
				can_add = u32(add.old_pos - k) < u32(n)
				can_remove = u32(remove.old_pos + 1) < u32(m)
				if can_add || can_remove do break
				best[k].old_pos = UNDEFINED // a dead end
				k += 2
			}

			// branch from the path whose old position is farthest from the start
			use_add := !can_remove || (can_add && remove.old_pos < add.old_pos)
			from := add if use_add else remove
			old_pos = from.old_pos if use_add else from.old_pos + 1
			nodes[top] = from.last
			link = u32(top) << 2 | (2 if use_add else 1)
			top += 1
		}
	}
}

// Flattens a path into Workspace.comps in output order. Adjacent added (or removed) nodes join.
@(private)
build_comps :: proc(ws: ^Workspace, last: u32) -> Error {
	count := 0
	for link := last; link != 0; link = ws.nodes[link >> 2] do count += 1
	if !set_len(&ws.comps, count) do return .Out_Of_Memory
	at := count
	for link := last; link != 0; link = ws.nodes[link >> 2] {
		run := node_run(ws.nodes[:], link)
		if at < count && (ws.comps[at] ~ run) >> 30 == 0 {
			ws.comps[at] += run & COUNT_MASK
		} else {
			at -= 1
			ws.comps[at] = run
		}
	}
	ws.comps_from = at
	return .None
}

@(private)
comp_count :: #force_inline proc(comp: u32) -> int {return int(comp & COUNT_MASK)}
@(private)
comp_added :: #force_inline proc(comp: u32) -> bool {return comp >> 31 != 0}
@(private)
comp_removed :: #force_inline proc(comp: u32) -> bool {return (comp >> 30) & 1 != 0}
