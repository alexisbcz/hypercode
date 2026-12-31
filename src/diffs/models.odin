// Ported from pierre/packages/diffs/src/model/{DiffModel,FileModel}.ts (Apache-2.0)
// Read-only views of a diff or a file for the layouts. Edit sessions are not ported (docs/gaps/diffs.md).
package diffs

import "base:runtime"

// Where a change block sits, one entry for each block with lines on both sides.
@(private = "file")
Change_Block :: struct {
	deletion_start: int, // index of the first line
	addition_start: int,
	pairs:          int, // lines that have a partner
}

@(private = "file")
next_model_id :: proc() -> u64 {
	@(static) last: u64
	last += 1
	return last
}

// Keeps a reference to the diff. diff_model_init, diff_model_destroy.
Diff_Model :: struct {
	id:     u64, // changes whenever the lines may have changed; never used again
	diff:   ^File_Diff_Metadata,
	hunks:  rawptr, // the hunks the blocks are for; hydration replaces them
	blocks: []Change_Block, // both starts ascend
}

diff_model_init :: proc(m: ^Diff_Model, diff: ^File_Diff_Metadata) {
	m.diff = file_diff_retain(diff)
	diff_model_index_blocks(m)
}

diff_model_destroy :: proc(m: ^Diff_Model) {
	delete(m.blocks, runtime.heap_allocator())
	file_diff_release(m.diff)
	m^ = {}
}

// Points the model at `diff`, keeping what is still right. Returns whether anything changed.
diff_model_set :: proc(m: ^Diff_Model, diff: ^File_Diff_Metadata) -> bool {
	if m.diff == diff && m.hunks == raw_data(diff.hunks) do return false
	file_diff_retain(diff)
	diff_model_destroy(m)
	m.diff = diff
	diff_model_index_blocks(m)
	return true
}

@(private = "file")
diff_model_index_blocks :: proc(m: ^Diff_Model) {
	m.id = next_model_id()
	m.hunks = raw_data(m.diff.hunks)
	count := 0
	for hunk in m.diff.hunks do for content in hunk.hunk_content do if content.type == .Change && min(content.deletions, content.additions) > 0 do count += 1
	m.blocks = make([]Change_Block, count, runtime.heap_allocator())
	n := 0
	for hunk in m.diff.hunks do for content in hunk.hunk_content {
		if content.type != .Change || min(content.deletions, content.additions) <= 0 do continue
		m.blocks[n] = {content.deletion_line_index, content.addition_line_index, min(content.deletions, content.additions)}
		n += 1
	}
}

diff_model_line_count :: proc(m: ^Diff_Model) -> int {
	return len(m.diff.addition_lines)
}

// The line on the other side that a changed line is compared with, by its position in the change block. None for context
// and for lines without a partner.
diff_model_pair_for :: proc(m: ^Diff_Model, side: Selection_Side, line_index: int) -> (partner: int, ok: bool) {
	low, high := 0, len(m.blocks)
	for low < high {
		middle := (low + high) / 2
		block := m.blocks[middle]
		start := block.deletion_start if side == .Deletions else block.addition_start
		if start <= line_index do low = middle + 1
		else do high = middle
	}
	if low == 0 do return
	block := m.blocks[low - 1]
	offset := line_index - (block.deletion_start if side == .Deletions else block.addition_start)
	if offset >= block.pairs do return
	deletion_index, addition_index := block.deletion_start + offset, block.addition_start + offset
	if deletion_index >= len(m.diff.deletion_lines) || addition_index >= len(m.diff.addition_lines) do return
	return addition_index if side == .Deletions else deletion_index, true
}

// The lines of a plain file. Keeps a reference to the file.
File_Model :: struct {
	id:    u64, // see Diff_Model.id
	file:  ^File_Contents,
	lines: []string16, // each with its line break; an empty last line counts
}

file_model_init :: proc(m: ^File_Model, file: ^File_Contents) {
	m.id = next_model_id()
	m.file = file_contents_retain(file)
	m.lines = lines_from_file_contents(file.contents, runtime.heap_allocator())
}

file_model_destroy :: proc(m: ^File_Model) {
	delete(m.lines, runtime.heap_allocator())
	file_contents_release(m.file)
	m^ = {}
}

// Points the model at `file`, keeping the lines when it is the same object.
file_model_set :: proc(m: ^File_Model, file: ^File_Contents) {
	if m.file == file do return
	file_contents_retain(file)
	file_model_destroy(m)
	m.id = next_model_id()
	m.file = file
	m.lines = lines_from_file_contents(file.contents, runtime.heap_allocator())
}

file_model_line_count :: proc(m: ^File_Model) -> int {
	return len(m.lines)
}
