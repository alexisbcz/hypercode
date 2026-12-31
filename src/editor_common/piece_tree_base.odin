// Ported from vscode/src/vs/editor/common/model/pieceTreeTextBuffer/pieceTreeBase.ts (MIT)
//
// The document text: immutable chunks of UTF-16 units plus one growing change buffer, addressed by the pieces of a
// red-black tree. Lines cost 2 or 4 bytes each in a line start table and have no objects of their own.
//
// Borrowed text: line contents and chunks are slices of the buffers. They stay valid until the next edit of the tree.
package editor_common

import "base:intrinsics"
import "base:runtime"
import "core:simd"
import "core:slice"
import "core:sync"
import "hc:regex"

// Avoid splitting between \r\n and surrogate pairs; also keeps the line starts of a chunk in 16 bits.
AVERAGE_BUFFER_SIZE :: 65535

@(private = "file")
Lanes :: #simd[8]u16

// The first index at or after from whose unit is \r or \n, or len(units).
find_line_break :: proc "contextless" (units: []u16, from: int) -> int #no_bounds_check {
	i := from
	cr, lf := Lanes('\r'), Lanes('\n')
	for ; i + 8 <= len(units); i += 8 {
		v := intrinsics.unaligned_load((^Lanes)(&units[i]))
		if simd.reduce_or(simd.lanes_eq(v, cr) | simd.lanes_eq(v, lf)) != 0 do break
	}
	for ; i < len(units); i += 1 {
		if units[i] == '\r' || units[i] == '\n' do return i
	}
	return i
}

// Copies text to out with every line break replaced by eol. prev_cr carries a \r at the end of one call to the next.
append_with_eol :: proc(out: ^[dynamic]u16, text: []u16, eol: string16, prev_cr: ^bool) {
	i := 0
	if len(text) > 0 {
		if prev_cr^ && text[0] == '\n' do i = 1
		prev_cr^ = false
	}
	for {
		j := find_line_break(text, i)
		append(out, ..text[i:j])
		if j == len(text) do return
		append(out, ..transmute([]u16)eol)
		if text[j] == '\r' {
			if j + 1 == len(text) {
				prev_cr^ = true
				return
			}
			if text[j + 1] == '\n' do j += 1
		}
		i = j + 1
	}
}

// Appends the start of every line but the first, plus base.
append_line_starts :: proc(starts: ^[dynamic]u32, text: []u16, base := 0) {
	for i := find_line_break(text, 0); i < len(text); i = find_line_break(text, i) {
		if text[i] == '\r' && i + 1 < len(text) && text[i + 1] == '\n' do i += 1
		i += 1
		append(starts, u32(base + i))
	}
}

Line_Starts :: struct {
	cr, lf, crlf:   int,
	is_basic_ascii: bool,
}

// Counts the line breaks of str and fills r with its line starts.
create_line_starts :: proc(r: ^[dynamic]u32, text: []u16) -> (result: Line_Starts) #no_bounds_check {
	clear(r)
	append(r, 0)
	result.is_basic_ascii = true
	low, high, tab := Lanes(32), Lanes(126), Lanes('\t')
	cr, lf := Lanes('\r'), Lanes('\n')
	for i := 0; i < len(text); {
		if i + 8 <= len(text) {
			v := intrinsics.unaligned_load((^Lanes)(&text[i]))
			breaks := simd.lanes_eq(v, cr) | simd.lanes_eq(v, lf)
			if simd.reduce_or(breaks) == 0 {
				if result.is_basic_ascii {
					odd := (simd.lanes_lt(v, low) & simd.lanes_ne(v, tab)) | simd.lanes_gt(v, high)
					if simd.reduce_or(odd) != 0 do result.is_basic_ascii = false
				}
				i += 8
				continue
			}
		}
		// One line break is among the next units, or the end of the text is near.
		for stop := min(i + 8, len(text)); i < stop; i += 1 {
			switch c := text[i]; {
			case c == '\r':
				if i + 1 < len(text) && text[i + 1] == '\n' {
					result.crlf += 1
					i += 1
				} else {
					result.cr += 1
				}
				append(r, u32(i + 1))
			case c == '\n':
				result.lf += 1
				append(r, u32(i + 1))
			case c != '\t' && (c < 32 || c > 126):
				result.is_basic_ascii = false
			}
		}
	}
	return
}

Buffer_Cursor :: struct {
	line:   int, // line number in the buffer
	column: int, // offset from the start of that line
}

Piece :: struct {
	buffer_index:  int,
	start, end:    Buffer_Cursor,
	length:        int,
	line_feed_cnt: int,
}

// Text and its line starts. All but the change buffer are immutable and shared with snapshots through refs.
String_Buffer :: struct {
	units:     []u16,
	small:     []u16, // line starts, when they fit
	large:     []u32, // otherwise
	refs:      int, // atomic
	allocator: runtime.Allocator,
}

// Takes ownership of units, which must come from allocator; copies starts. With starts == nil it computes them.
string_buffer_create :: proc(units: []u16, starts: []u32, allocator := context.allocator) -> ^String_Buffer {
	b := new(String_Buffer, allocator)
	b.allocator = allocator
	b.refs = 1
	b.units = units
	string_buffer_set_line_starts(b, starts)
	return b
}

string_buffer_set_line_starts :: proc(b: ^String_Buffer, starts: []u32) {
	delete(b.small, b.allocator)
	delete(b.large, b.allocator)
	b.small, b.large = nil, nil
	starts := starts
	computed: [dynamic]u32
	defer delete(computed)
	if starts == nil {
		append(&computed, 0)
		append_line_starts(&computed, b.units)
		starts = computed[:]
	}
	if starts[len(starts) - 1] < 65536 {
		b.small = make([]u16, len(starts), b.allocator)
		for s, i in starts do b.small[i] = u16(s)
	} else {
		b.large = slice.clone(starts, b.allocator)
	}
}

string_buffer_retain :: proc(b: ^String_Buffer) -> ^String_Buffer {
	sync.atomic_add(&b.refs, 1)
	return b
}

string_buffer_release :: proc(b: ^String_Buffer) {
	if sync.atomic_sub(&b.refs, 1) != 1 do return
	delete(b.units, b.allocator)
	delete(b.small, b.allocator)
	delete(b.large, b.allocator)
	free(b, b.allocator)
}

string_buffer_line_count :: #force_inline proc "contextless" (b: ^String_Buffer) -> int {
	return len(b.small) if b.small != nil else len(b.large)
}

string_buffer_line_start :: #force_inline proc "contextless" (b: ^String_Buffer, line: int) -> int {
	return int(b.small[line]) if b.small != nil else int(b.large[line])
}

Node_Position :: struct {
	node:              ^Tree_Node, // nil: not found
	remainder:         int, // offset in the piece
	node_start_offset: int, // offset of the node in the document; not set by node_at2
}

// Upstream's cache holds a list with a limit of one entry.
Piece_Tree_Search_Cache :: struct {
	node:                   ^Tree_Node, // nil: empty
	node_start_offset:      int,
	node_start_line_number: int, // 0: unknown
}

Piece_Tree_Base :: struct {
	root:                   ^Tree_Node,
	sentinel:               Tree_Node,
	buffers:                [dynamic]^String_Buffer, // 0 is the change buffer
	change:                 String_Buffer, // views of the two arrays below
	change_units:           [dynamic]u16,
	change_starts:          [dynamic]u32,
	line_cnt:               int,
	length:                 int,
	eol:                    string16, // static, "\n" or "\r\n"
	eol_normalized:         bool,
	last_change_buffer_pos: Buffer_Cursor,
	search_cache:           Piece_Tree_Search_Cache,
	joined_lines:           map[int][]u16, // lines that span pieces, until the next edit
	allocator:              runtime.Allocator,
}

// Takes over one reference of every chunk. The tree must not move in memory afterwards.
piece_tree_base_init :: proc(
	t: ^Piece_Tree_Base,
	chunks: []^String_Buffer,
	eol: string16,
	eol_normalized: bool,
	allocator := context.allocator,
) {
	t^ = {allocator = allocator}
	t.buffers.allocator = allocator
	t.change_units.allocator = allocator
	t.change_starts.allocator = allocator
	t.joined_lines.allocator = allocator
	create(t, chunks, eol, eol_normalized)
}

piece_tree_base_destroy :: proc(t: ^Piece_Tree_Base) {
	reset(t)
	delete(t.buffers)
	delete(t.change_units)
	delete(t.change_starts)
	delete(t.joined_lines)
}

@(private = "file")
reset :: proc(t: ^Piece_Tree_Base) {
	if t.root != nil do rb_destroy_nodes(t)
	for b, i in t.buffers do if i > 0 do string_buffer_release(b)
	clear(&t.buffers)
	clear(&t.change_units)
	clear(&t.change_starts)
	t.search_cache = {}
	forget_joined_lines(t)
}

@(private = "file")
create :: proc(t: ^Piece_Tree_Base, chunks: []^String_Buffer, eol: string16, eol_normalized: bool) {
	rb_reset(t)
	append(&t.buffers, &t.change)
	append(&t.change_starts, 0)
	sync_change_buffer(t)
	t.last_change_buffer_pos = {}
	t.line_cnt = 1
	t.length = 0
	t.eol = "\r\n" if len(eol) == 2 else "\n"
	t.eol_normalized = eol_normalized
	last_node: ^Tree_Node
	for chunk in chunks {
		if len(chunk.units) == 0 {
			string_buffer_release(chunk)
			continue
		}
		append(&t.buffers, chunk)
		last_node = insert_right(t, last_node, whole_buffer_piece(t, len(t.buffers) - 1))
	}
	t.search_cache = {}
	compute_buffer_metadata(t)
}

@(private = "file")
whole_buffer_piece :: proc(t: ^Piece_Tree_Base, index: int) -> Piece {
	b := t.buffers[index]
	last := string_buffer_line_count(b) - 1
	return {
		buffer_index = index,
		end = {last, len(b.units) - string_buffer_line_start(b, last)},
		line_feed_cnt = last,
		length = len(b.units),
	}
}

@(private = "file")
sync_change_buffer :: proc(t: ^Piece_Tree_Base) {
	t.change.units = t.change_units[:]
	t.change.large = t.change_starts[:]
}

@(private = "file")
forget_joined_lines :: proc(t: ^Piece_Tree_Base) {
	if len(t.joined_lines) == 0 do return
	for _, line in t.joined_lines do delete(line, t.allocator)
	clear(&t.joined_lines)
}

@(private = "file")
normalize_eol :: proc(t: ^Piece_Tree_Base, eol: string16) {
	MIN :: AVERAGE_BUFFER_SIZE - AVERAGE_BUFFER_SIZE / 3
	MAX :: MIN * 2
	chunks: [dynamic]^String_Buffer
	defer delete(chunks)
	temp: [dynamic]u16
	defer delete(temp)
	source_len := 0 // units before the conversion
	prev_cr := false

	flush :: proc(t: ^Piece_Tree_Base, chunks: ^[dynamic]^String_Buffer, temp: ^[dynamic]u16) {
		append(chunks, string_buffer_create(slice.clone(temp[:], t.allocator), nil, t.allocator))
		clear(temp)
	}
	for node := first_node(t); node != &t.sentinel; node = tree_node_next(t, node) {
		text := node_content(t, node)
		if !(source_len <= MIN || source_len + len(text) < MAX) {
			flush(t, &chunks, &temp)
			source_len = 0
		}
		append_with_eol(&temp, text, eol, &prev_cr)
		source_len += len(text)
	}
	if len(temp) > 0 do flush(t, &chunks, &temp)
	reset(t)
	create(t, chunks[:], eol, true)
}

piece_tree_base_get_eol :: proc(t: ^Piece_Tree_Base) -> string16 {return t.eol}

piece_tree_base_set_eol :: proc(t: ^Piece_Tree_Base, new_eol: string16) {
	normalize_eol(t, "\r\n" if len(new_eol) == 2 else "\n")
}

@(private = "file")
first_node :: proc(t: ^Piece_Tree_Base) -> ^Tree_Node {
	return t.root if t.root == &t.sentinel else rb_leftest(t, t.root)
}

// #region Snapshot

// The text at one moment. It holds references to the immutable chunks and a copy of the used part of the change buffer,
// so it stays valid whatever happens to the tree, and any thread may read it.
Piece_Tree_Snapshot :: struct {
	pieces:    [][]u16, // slices of the buffers below
	buffers:   []^String_Buffer,
	change:    []u16,
	bom:       string16, // static
	index:     int,
	allocator: runtime.Allocator,
}

piece_tree_base_create_snapshot :: proc(t: ^Piece_Tree_Base, bom: string16, allocator := context.allocator) -> ^Piece_Tree_Snapshot {
	s := new(Piece_Tree_Snapshot, allocator)
	s.allocator = allocator
	s.bom = bom
	s.change = slice.clone(t.change.units, allocator)
	s.buffers = make([]^String_Buffer, len(t.buffers) - 1, allocator)
	for b, i in t.buffers[1:] do s.buffers[i] = string_buffer_retain(b)
	pieces := make([dynamic][]u16, allocator)
	for node := first_node(t); node != &t.sentinel; node = tree_node_next(t, node) {
		p := node.piece
		if p.buffer_index == 0 {
			start := offset_in_buffer(t, 0, p.start)
			append(&pieces, s.change[start:][:p.length])
		} else {
			append(&pieces, node_content(t, node))
		}
	}
	s.pieces = pieces[:]
	return s
}

// The next run of text, borrowed until the snapshot is destroyed; ok is false at the end. The BOM comes first, on its
// own (upstream joins it with the first piece).
piece_tree_snapshot_read :: proc(s: ^Piece_Tree_Snapshot) -> (text: string16, ok: bool) {
	if s.index == 0 {
		s.index = 1
		if len(s.bom) > 0 || len(s.pieces) == 0 do return s.bom, true
	}
	if s.index > len(s.pieces) do return "", false
	s.index += 1
	return string16(s.pieces[s.index - 2]), true
}

piece_tree_snapshot_destroy :: proc(s: ^Piece_Tree_Snapshot) {
	for b in s.buffers do string_buffer_release(b)
	delete(s.buffers, s.allocator)
	delete(s.change, s.allocator)
	delete(s.pieces, s.allocator)
	free(s, s.allocator)
}

// #endregion

piece_tree_base_equal :: proc(t, other: ^Piece_Tree_Base) -> bool {
	if t.length != other.length || t.line_cnt != other.line_cnt do return false
	a, b := first_node(t), first_node(other)
	x, y: []u16
	for {
		for len(x) == 0 && a != &t.sentinel {
			x = node_content(t, a)
			a = tree_node_next(t, a)
		}
		for len(y) == 0 && b != &other.sentinel {
			y = node_content(other, b)
			b = tree_node_next(other, b)
		}
		n := min(len(x), len(y))
		if n == 0 do return len(x) == len(y)
		if !slice.equal(x[:n], y[:n]) do return false
		x, y = x[n:], y[n:]
	}
}

piece_tree_base_get_offset_at :: proc(t: ^Piece_Tree_Base, line_number, column: int) -> int {
	line_number := line_number
	left_len := 0 // inorder
	x := t.root
	for x != &t.sentinel {
		if x.left != &t.sentinel && x.lf_left + 1 >= line_number {
			x = x.left
		} else if x.lf_left + x.piece.line_feed_cnt + 1 >= line_number {
			left_len += x.size_left
			// line_number >= 2
			return left_len + get_accumulated_value(t, x, line_number - x.lf_left - 2) + column - 1
		} else {
			line_number -= x.lf_left + x.piece.line_feed_cnt
			left_len += x.size_left + x.piece.length
			x = x.right
		}
	}
	return left_len
}

piece_tree_base_get_position_at :: proc(t: ^Piece_Tree_Base, raw_offset: int) -> Position {
	offset := max(0, raw_offset)
	x := t.root
	lf_cnt := 0
	original_offset := offset
	for x != &t.sentinel {
		if x.size_left != 0 && x.size_left >= offset {
			x = x.left
		} else if x.size_left + x.piece.length >= offset {
			index, remainder := get_index_of(t, x, offset - x.size_left)
			lf_cnt += x.lf_left + index
			if index == 0 {
				line_start_offset := piece_tree_base_get_offset_at(t, lf_cnt + 1, 1)
				return {lf_cnt + 1, original_offset - line_start_offset + 1}
			}
			return {lf_cnt + 1, remainder + 1}
		} else {
			offset -= x.size_left + x.piece.length
			lf_cnt += x.lf_left + x.piece.line_feed_cnt
			if x.right == &t.sentinel {
				// last node
				line_start_offset := piece_tree_base_get_offset_at(t, lf_cnt + 1, 1)
				return {lf_cnt + 1, original_offset - offset - line_start_offset + 1}
			}
			x = x.right
		}
	}
	return {1, 1}
}

// The text of range, owned by the caller. eol "" keeps the line breaks as they are.
piece_tree_base_get_value_in_range :: proc(t: ^Piece_Tree_Base, range: Range, eol: string16 = "", allocator := context.allocator) -> string16 {
	if range.start_line_number == range.end_line_number && range.start_column == range.end_column do return ""
	out := make([dynamic]u16, allocator)
	piece_tree_base_append_value_in_range(t, &out, range, eol)
	return string16(out[:])
}

piece_tree_base_append_value_in_range :: proc(t: ^Piece_Tree_Base, out: ^[dynamic]u16, range: Range, eol: string16 = "") {
	if range.start_line_number == range.end_line_number && range.start_column == range.end_column do return
	start_position := node_at2(t, range.start_line_number, range.start_column)
	end_position := node_at2(t, range.end_line_number, range.end_column)
	if start_position.node == nil || end_position.node == nil do return
	convert := eol != "" && (eol != t.eol || !t.eol_normalized)
	{
		start := piece_tree_base_get_offset_at(t, range.start_line_number, range.start_column)
		end := piece_tree_base_get_offset_at(t, range.end_line_number, range.end_column)
		extra := max(0, range.end_line_number - range.start_line_number) if convert && len(eol) == 2 else 0
		reserve(out, len(out) + max(0, end - start) + extra)
	}
	prev_cr := false
	for x := start_position.node; x != &t.sentinel; x = tree_node_next(t, x) {
		text := node_content(t, x)
		if x == end_position.node do text = text[:clamp(end_position.remainder, 0, len(text))]
		if x == start_position.node do text = text[min(start_position.remainder, len(text)):]
		if convert do append_with_eol(out, text, eol, &prev_cr)
		else do append(out, ..text)
		if x == end_position.node do break
	}
}

// All lines without their line breaks. The array belongs to the caller, the lines are borrowed.
piece_tree_base_get_lines_content :: proc(t: ^Piece_Tree_Base, allocator := context.allocator) -> []string16 {
	lines := make([]string16, t.line_cnt, allocator)
	for &line, i in lines do line = piece_tree_base_get_line_content(t, i + 1)
	return lines
}

piece_tree_base_get_length :: proc(t: ^Piece_Tree_Base) -> int {return t.length}

piece_tree_base_get_line_count :: proc(t: ^Piece_Tree_Base) -> int {return t.line_cnt}

// Without the line break. Borrowed until the next edit.
piece_tree_base_get_line_content :: proc(t: ^Piece_Tree_Base, line_number: int) -> string16 {
	if line_number == t.line_cnt do return get_line_raw_content(t, line_number)
	if t.eol_normalized do return get_line_raw_content(t, line_number, len(t.eol))
	line := transmute([]u16)get_line_raw_content(t, line_number)
	n := len(line)
	if n > 0 && line[n - 1] == '\n' {
		n -= 1
		if n > 0 && line[n - 1] == '\r' do n -= 1
	} else if n > 0 && line[n - 1] == '\r' {
		n -= 1
	}
	return string16(line[:n])
}

// 0 at the end of the text.
@(private = "file")
char_code_at :: proc(t: ^Piece_Tree_Base, pos: Node_Position) -> int {
	if pos.node == nil do return 0
	node, remainder := pos.node, pos.remainder
	for remainder >= node.piece.length {
		// the char we want to fetch is at the head of the next node
		remainder -= node.piece.length
		node = tree_node_next(t, node)
		if node == &t.sentinel do return 0
	}
	start := offset_in_buffer(t, node.piece.buffer_index, node.piece.start)
	return int(t.buffers[node.piece.buffer_index].units[start + remainder])
}

piece_tree_base_get_line_char_code :: proc(t: ^Piece_Tree_Base, line_number, index: int) -> int {
	return char_code_at(t, node_at2(t, line_number, index + 1))
}

piece_tree_base_get_line_length :: proc(t: ^Piece_Tree_Base, line_number: int) -> int {
	start := piece_tree_base_get_offset_at(t, line_number, 1)
	if line_number == t.line_cnt do return t.length - start
	return piece_tree_base_get_offset_at(t, line_number + 1, 1) - start - len(t.eol)
}

piece_tree_base_get_char_code :: proc(t: ^Piece_Tree_Base, offset: int) -> int {
	return char_code_at(t, node_at(t, offset))
}

// The text from offset to the end of its piece; empty only at the end of the document. Borrowed until the next edit.
piece_tree_base_get_nearest_chunk :: proc(t: ^Piece_Tree_Base, offset: int) -> string16 {
	pos := node_at(t, offset)
	if pos.node == nil do return ""
	if pos.remainder == pos.node.piece.length {
		next := tree_node_next(t, pos.node)
		if next == &t.sentinel do return ""
		return string16(node_content(t, next))
	}
	return string16(node_content(t, pos.node)[pos.remainder:])
}

// The piece that holds offset, and where it starts. offset must be before the end of the text. Borrowed until the next edit.
piece_tree_base_chunk_at :: proc(t: ^Piece_Tree_Base, offset: int) -> (chunk: []u16, start: int) {
	pos := node_at(t, offset)
	if pos.node == nil do return nil, offset
	start = pos.node_start_offset
	for pos.remainder >= pos.node.piece.length {
		next := tree_node_next(t, pos.node)
		if next == &t.sentinel do return nil, offset
		pos.remainder -= pos.node.piece.length
		start += pos.node.piece.length
		pos.node = next
	}
	return node_content(t, pos.node), start
}

// Offsets in the text as it would be with LF line breaks. Only for a normalized CRLF tree, where no piece splits a CRLF.
@(private = "file")
node_at_lf_offset :: proc(t: ^Piece_Tree_Base, lf_offset: int) -> (pos: Node_Position, lf_start: int) {
	rest := lf_offset
	last: ^Tree_Node
	for x := t.root; x != &t.sentinel; {
		left := x.size_left - x.lf_left
		size := x.piece.length - x.piece.line_feed_cnt
		if rest < left {
			x = x.left
			continue
		}
		pos.node_start_offset += x.size_left
		lf_start += left
		rest -= left
		last = x
		if rest < size || x.right == &t.sentinel do break
		pos.node_start_offset += x.piece.length
		lf_start += size
		rest -= size
		x = x.right
	}
	pos.node, pos.remainder = last, rest
	return
}

// Like piece_tree_base_chunk_at for an offset in the LF text. The chunk still has its CRLFs; lf_start is where it starts
// in the LF text.
piece_tree_base_chunk_at_lf_offset :: proc(t: ^Piece_Tree_Base, lf_offset: int) -> (chunk: []u16, lf_start: int) {
	pos: Node_Position
	pos, lf_start = node_at_lf_offset(t, lf_offset)
	if pos.node == nil do return nil, lf_offset
	return node_content(t, pos.node), lf_start
}

// The offset in the text of an offset in the LF text.
piece_tree_base_offset_from_lf_offset :: proc(t: ^Piece_Tree_Base, lf_offset: int) -> int {
	pos, _ := node_at_lf_offset(t, lf_offset)
	if pos.node == nil do return 0
	// The number of line breaks in the piece that end at or before the offset.
	low, high := 0, pos.node.piece.line_feed_cnt
	for low < high {
		mid := (low + high + 1) / 2
		if get_accumulated_value(t, pos.node, mid - 1) - mid <= pos.remainder do low = mid
		else do high = mid - 1
	}
	return pos.node_start_offset + pos.remainder + low
}

// #region Search

@(private = "file")
find_matches_in_node :: proc(
	t: ^Piece_Tree_Base,
	node: ^Tree_Node,
	search: ^Line_Searcher,
	start_line_number, start_column: int,
	start_cursor, end_cursor: Buffer_Cursor,
	capture_matches: bool,
	limit_result_count: int,
	result: ^[dynamic]Find_Match,
) {
	units := t.buffers[node.piece.buffer_index].units
	start_offset_in_buffer := offset_in_buffer(t, node.piece.buffer_index, node.piece.start)
	start := offset_in_buffer(t, node.piece.buffer_index, start_cursor)
	end := offset_in_buffer(t, node.piece.buffer_index, end_cursor)
	text: []u16
	delta := 0
	if search.data.word_separators != nil {
		// The word filter must not look at text outside of the range.
		text = units[start:end]
		delta = start
		regex.searcher_reset(&search.searcher, 0)
	} else {
		text = units[:end]
		regex.searcher_reset(&search.searcher, start)
	}
	// Matches come in order, so the line of one is found from the one before it.
	line := start_cursor.line
	b := t.buffers[node.piece.buffer_index]
	line_count := string_buffer_line_count(b)
	for {
		m, status := regex.searcher_next(&search.searcher, regex.input(text))
		if status != .Match do return
		match_start := m.captures[0].start + delta
		match_length := m.captures[0].end - m.captures[0].start
		if match_start >= end do return
		if line + 1 < line_count && string_buffer_line_start(b, line + 1) <= match_start {
			line = position_in_buffer(t, node, match_start - start_offset_in_buffer).line
		}
		column := match_start - string_buffer_line_start(b, line)
		line_feed_cnt := line - start_cursor.line
		column = column - start_cursor.column + start_column if line_feed_cnt == 0 else column + 1
		range := Range{start_line_number + line_feed_cnt, column, start_line_number + line_feed_cnt, column + match_length}
		append(result, create_find_match(range, regex.input(text), m, capture_matches, result.allocator))
		if match_start + match_length >= end || len(result) >= limit_result_count do return
	}
}

// Finds matches of a search without line breaks. The result is owned by the caller.
piece_tree_base_find_matches_line_by_line :: proc(
	t: ^Piece_Tree_Base,
	search_range: Range,
	search_data: Search_Data,
	capture_matches: bool,
	limit_result_count: int,
	allocator := context.allocator,
) -> []Find_Match {
	result := make([dynamic]Find_Match, allocator)
	search: Line_Searcher
	line_searcher_init(&search, search_data)
	defer line_searcher_destroy(&search)

	start_position := node_at2(t, search_range.start_line_number, search_range.start_column)
	end_position := node_at2(t, search_range.end_line_number, search_range.end_column)
	if start_position.node == nil || end_position.node == nil do return result[:]
	start := position_in_buffer(t, start_position.node, start_position.remainder)
	end := position_in_buffer(t, end_position.node, end_position.remainder)

	if start_position.node == end_position.node {
		find_matches_in_node(
			t, start_position.node, &search, search_range.start_line_number, search_range.start_column,
			start, end, capture_matches, limit_result_count, &result,
		)
		return result[:]
	}

	start_line_number := search_range.start_line_number
	for current := start_position.node; current != end_position.node; {
		line_break_cnt := get_line_feed_cnt(t, current.piece.buffer_index, start, current.piece.end)
		if line_break_cnt >= 1 {
			// last line break position
			next_line_start := string_buffer_line_start(t.buffers[current.piece.buffer_index], start.line + line_break_cnt)
			start_offset_in_buffer := offset_in_buffer(t, current.piece.buffer_index, current.piece.start)
			start_column := search_range.start_column if start_line_number == search_range.start_line_number else 1
			stop := position_in_buffer(t, current, next_line_start - start_offset_in_buffer)
			find_matches_in_node(
				t, current, &search, start_line_number, start_column, start, stop,
				capture_matches, limit_result_count, &result,
			)
			if len(result) >= limit_result_count do return result[:]
			start_line_number += line_break_cnt
		}
		start_column := search_range.start_column - 1 if start_line_number == search_range.start_line_number else 0
		// search for the remaining content
		line := piece_tree_base_get_line_content(t, start_line_number)
		if start_line_number == search_range.end_line_number {
			text := line[min(start_column, len(line)):min(search_range.end_column - 1, len(line))]
			find_matches_in_line(&search, text, search_range.end_line_number, start_column, &result, capture_matches, limit_result_count)
			return result[:]
		}
		find_matches_in_line(&search, line[min(start_column, len(line)):], start_line_number, start_column, &result, capture_matches, limit_result_count)
		if len(result) >= limit_result_count do return result[:]

		start_line_number += 1
		start_position = node_at2(t, start_line_number, 1)
		current = start_position.node
		if current == nil do return result[:]
		start = position_in_buffer(t, current, start_position.remainder)
	}

	if start_line_number == search_range.end_line_number {
		start_column := search_range.start_column - 1 if start_line_number == search_range.start_line_number else 0
		line := piece_tree_base_get_line_content(t, start_line_number)
		text := line[min(start_column, len(line)):min(search_range.end_column - 1, len(line))]
		find_matches_in_line(&search, text, search_range.end_line_number, start_column, &result, capture_matches, limit_result_count)
		return result[:]
	}
	start_column := search_range.start_column if start_line_number == search_range.start_line_number else 1
	find_matches_in_node(
		t, end_position.node, &search, start_line_number, start_column, start, end,
		capture_matches, limit_result_count, &result,
	)
	return result[:]
}

// #endregion

// #region Piece Table

// value must not be a slice of this tree's own buffers.
piece_tree_base_insert :: proc(t: ^Piece_Tree_Base, offset: int, value: string16, eol_normalized := false) {
	value := transmute([]u16)value
	if len(value) == 0 do return
	t.eol_normalized = t.eol_normalized && eol_normalized
	forget_joined_lines(t)

	if t.root == &t.sentinel {
		// insert new node
		pieces := create_new_pieces(t, value)
		defer delete(pieces)
		node := insert_left(t, nil, pieces[0])
		for p in pieces[1:] do node = insert_right(t, node, p)
		compute_buffer_metadata(t)
		return
	}

	joined: [dynamic]u16
	defer delete(joined)
	pos := node_at(t, offset)
	node := pos.node
	piece := node.piece
	insert_pos_in_buffer := position_in_buffer(t, node, pos.remainder)
	if piece.buffer_index == 0 &&
	   piece.end == t.last_change_buffer_pos &&
	   pos.node_start_offset + piece.length == offset &&
	   len(value) < AVERAGE_BUFFER_SIZE {
		// changed buffer
		append_to_node(t, node, value)
		compute_buffer_metadata(t)
		return
	}

	if pos.node_start_offset == offset {
		insert_content_to_node_left(t, value, node)
		validate_search_cache(t, offset)
	} else if pos.node_start_offset + piece.length > offset {
		// we are inserting into the middle of a node.
		delete_node := false
		new_right_piece := Piece {
			buffer_index  = piece.buffer_index,
			start         = insert_pos_in_buffer,
			end           = piece.end,
			line_feed_cnt = get_line_feed_cnt(t, piece.buffer_index, insert_pos_in_buffer, piece.end),
			length        = offset_in_buffer(t, piece.buffer_index, piece.end) - offset_in_buffer(t, piece.buffer_index, insert_pos_in_buffer),
		}
		if should_check_crlf(t) && text_ends_with_cr(value) && node_char_code_at(t, node, pos.remainder) == '\n' {
			new_start := Buffer_Cursor{new_right_piece.start.line + 1, 0}
			new_right_piece.start = new_start
			new_right_piece.line_feed_cnt = get_line_feed_cnt(t, piece.buffer_index, new_start, piece.end)
			new_right_piece.length -= 1
			append(&joined, ..value)
			append(&joined, '\n')
			value = joined[:]
		}
		// reuse node for content before insertion point.
		if should_check_crlf(t) && text_starts_with_lf(value) && node_char_code_at(t, node, pos.remainder - 1) == '\r' {
			previous_pos := position_in_buffer(t, node, pos.remainder - 1)
			delete_node_tail(t, node, previous_pos)
			with_cr: [dynamic]u16
			reserve(&with_cr, len(value) + 1)
			append(&with_cr, '\r')
			append(&with_cr, ..value)
			delete(joined)
			joined = with_cr
			value = joined[:]
			delete_node = node.piece.length == 0
		} else {
			delete_node_tail(t, node, insert_pos_in_buffer)
		}
		new_pieces := create_new_pieces(t, value)
		defer delete(new_pieces)
		if new_right_piece.length > 0 do insert_right(t, node, new_right_piece)
		tmp_node := node
		for p in new_pieces do tmp_node = insert_right(t, tmp_node, p)
		if delete_node do rb_delete(t, node)
	} else {
		insert_content_to_node_right(t, value, node)
	}
	compute_buffer_metadata(t)
}

piece_tree_base_delete :: proc(t: ^Piece_Tree_Base, offset, cnt: int) {
	if cnt <= 0 || t.root == &t.sentinel do return
	forget_joined_lines(t)

	start_position := node_at(t, offset)
	end_position := node_at(t, offset + cnt)
	start_node, end_node := start_position.node, end_position.node

	if start_node == end_node {
		start_split := position_in_buffer(t, start_node, start_position.remainder)
		end_split := position_in_buffer(t, start_node, end_position.remainder)
		if start_position.node_start_offset == offset {
			if cnt == start_node.piece.length { // delete node
				next := tree_node_next(t, start_node)
				rb_delete(t, start_node)
				validate_crlf_with_prev_node(t, next)
				compute_buffer_metadata(t)
				return
			}
			delete_node_head(t, start_node, end_split)
			validate_search_cache(t, offset)
			validate_crlf_with_prev_node(t, start_node)
			compute_buffer_metadata(t)
			return
		}
		if start_position.node_start_offset + start_node.piece.length == offset + cnt {
			delete_node_tail(t, start_node, start_split)
			validate_crlf_with_next_node(t, start_node)
			compute_buffer_metadata(t)
			return
		}
		// delete content in the middle, this node will be splitted to nodes
		shrink_node(t, start_node, start_split, end_split)
		compute_buffer_metadata(t)
		return
	}

	nodes_to_del: [dynamic]^Tree_Node
	defer delete(nodes_to_del)
	start_split := position_in_buffer(t, start_node, start_position.remainder)
	delete_node_tail(t, start_node, start_split)
	validate_search_cache(t, offset)
	if start_node.piece.length == 0 do append(&nodes_to_del, start_node)

	// update last touched node
	end_split := position_in_buffer(t, end_node, end_position.remainder)
	delete_node_head(t, end_node, end_split)
	if end_node.piece.length == 0 do append(&nodes_to_del, end_node)

	// delete nodes in between
	for node := tree_node_next(t, start_node); node != &t.sentinel && node != end_node; node = tree_node_next(t, node) {
		append(&nodes_to_del, node)
	}
	prev := tree_node_prev(t, start_node) if start_node.piece.length == 0 else start_node
	for node in nodes_to_del do rb_delete(t, node)
	validate_crlf_with_next_node(t, prev)
	compute_buffer_metadata(t)
}

@(private = "file")
insert_content_to_node_left :: proc(t: ^Piece_Tree_Base, value: []u16, node: ^Tree_Node) {
	// we are inserting content to the beginning of node
	value := value
	joined: [dynamic]u16
	defer delete(joined)
	delete_node := false
	if should_check_crlf(t) && text_ends_with_cr(value) && node_starts_with_lf(t, node) {
		// move `\n` to new node.
		drop_leading_lf(t, node)
		append(&joined, ..value)
		append(&joined, '\n')
		value = joined[:]
		delete_node = node.piece.length == 0
	}
	new_pieces := create_new_pieces(t, value)
	defer delete(new_pieces)
	new_node := insert_left(t, node, new_pieces[len(new_pieces) - 1])
	for k := len(new_pieces) - 2; k >= 0; k -= 1 do new_node = insert_left(t, new_node, new_pieces[k])
	validate_crlf_with_prev_node(t, new_node)
	if delete_node do rb_delete(t, node)
}

@(private = "file")
insert_content_to_node_right :: proc(t: ^Piece_Tree_Base, value: []u16, node: ^Tree_Node) {
	// we are inserting to the right of this node.
	value := value
	joined: [dynamic]u16
	defer delete(joined)
	if adjust_carriage_return_from_next(t, value, node) {
		// move \n to the new node.
		append(&joined, ..value)
		append(&joined, '\n')
		value = joined[:]
	}
	new_pieces := create_new_pieces(t, value)
	defer delete(new_pieces)
	new_node := insert_right(t, node, new_pieces[0])
	tmp_node := new_node
	for p in new_pieces[1:] do tmp_node = insert_right(t, tmp_node, p)
	validate_crlf_with_prev_node(t, new_node)
}

@(private = "file")
position_in_buffer :: proc(t: ^Piece_Tree_Base, node: ^Tree_Node, remainder: int) -> Buffer_Cursor {
	piece := node.piece
	b := t.buffers[piece.buffer_index]
	offset := string_buffer_line_start(b, piece.start.line) + piece.start.column + remainder
	// binary search offset between startOffset and endOffset
	low, high := piece.start.line, piece.end.line
	mid, mid_start := 0, 0
	for low <= high {
		mid = low + (high - low) / 2
		mid_start = string_buffer_line_start(b, mid)
		if mid == high do break
		mid_stop := string_buffer_line_start(b, mid + 1)
		if offset < mid_start do high = mid - 1
		else if offset >= mid_stop do low = mid + 1
		else do break
	}
	return {mid, offset - mid_start}
}

@(private = "file")
get_line_feed_cnt :: proc(t: ^Piece_Tree_Base, buffer_index: int, start, end: Buffer_Cursor) -> int {
	// we don't need to worry about start: abc\r|\n, or abc|\r, or abc|\n, or abc|\r\n doesn't change the fact that, there
	// is one line break after start.
	// now let's take care of end: abc\r|\n, if end is in between \r and \n, we need to add line feed count by 1
	if end.column == 0 do return end.line - start.line
	b := t.buffers[buffer_index]
	if end.line == string_buffer_line_count(b) - 1 { 	// it means, there is no \n after end, otherwise, there will be one more lineStart.
		return end.line - start.line
	}
	next_line_start_offset := string_buffer_line_start(b, end.line + 1)
	end_offset := string_buffer_line_start(b, end.line) + end.column
	if next_line_start_offset > end_offset + 1 { 	// there are more than 1 character after end, which means it can't be \n
		return end.line - start.line
	}
	// endOffset + 1 === nextLineStartOffset
	// character at endOffset is \n, so we check the character before first
	// if character at endOffset is \r, end.column is 0 and we can't get here.
	if b.units[end_offset - 1] == '\r' do return end.line - start.line + 1
	return end.line - start.line
}

@(private = "file")
offset_in_buffer :: proc(t: ^Piece_Tree_Base, buffer_index: int, cursor: Buffer_Cursor) -> int {
	return string_buffer_line_start(t.buffers[buffer_index], cursor.line) + cursor.column
}

// The array belongs to the caller.
@(private = "file")
create_new_pieces :: proc(t: ^Piece_Tree_Base, value: []u16) -> []Piece {
	pieces: [dynamic]Piece
	if len(value) > AVERAGE_BUFFER_SIZE {
		// the content is large, operations like substring, charCode becomes slow
		// so here we split it into smaller chunks, just like what we did for CR/LF normalization
		for rest := value; len(rest) > 0; {
			n := len(rest)
			if n > AVERAGE_BUFFER_SIZE {
				n = AVERAGE_BUFFER_SIZE
				last := rest[n - 1]
				// last character is \r or a high surrogate => keep it back
				if last == '\r' || (last >= 0xD800 && last <= 0xDBFF) do n -= 1
			}
			append(&t.buffers, string_buffer_create(slice.clone(rest[:n], t.allocator), nil, t.allocator))
			append(&pieces, whole_buffer_piece(t, len(t.buffers) - 1))
			rest = rest[n:]
		}
		return pieces[:]
	}

	start_offset := len(t.change_units)
	start := t.last_change_buffer_pos
	if int(t.change_starts[len(t.change_starts) - 1]) == start_offset &&
	   start_offset != 0 &&
	   text_starts_with_lf(value) &&
	   text_ends_with_cr(t.change_units[:]) {
		// Keep the \r that ends the buffer apart from the \n that begins value.
		t.last_change_buffer_pos.column += 1
		start = t.last_change_buffer_pos
		append(&t.change_units, '_')
		start_offset += 1
	}
	append_line_starts(&t.change_starts, value, start_offset)
	append(&t.change_units, ..value)
	sync_change_buffer(t)
	end_offset := len(t.change_units)
	end_index := len(t.change_starts) - 1
	end_pos := Buffer_Cursor{end_index, end_offset - int(t.change_starts[end_index])}
	append(&pieces, Piece{0, start, end_pos, end_offset - start_offset, get_line_feed_cnt(t, 0, start, end_pos)})
	t.last_change_buffer_pos = end_pos
	return pieces[:]
}

// All of the text, owned by the caller.
piece_tree_base_get_lines_raw_content :: proc(t: ^Piece_Tree_Base, allocator := context.allocator) -> string16 {
	out := make([dynamic]u16, 0, t.length, allocator)
	for node := first_node(t); node != &t.sentinel; node = tree_node_next(t, node) do append(&out, ..node_content(t, node))
	return string16(out[:])
}

// The line without its last end_offset units, which must be (part of) its line break. Borrowed until the next edit: a
// slice of a buffer, or for a line that spans pieces a copy in joined_lines, which always holds the whole line.
@(private = "file")
get_line_raw_content :: proc(t: ^Piece_Tree_Base, line_number: int, end_offset := 0) -> string16 {
	x := t.root
	first: []u16
	cache := t.search_cache
	if cache.node != nil &&
	   cache.node_start_line_number != 0 &&
	   cache.node_start_line_number < line_number &&
	   cache.node_start_line_number + cache.node.piece.line_feed_cnt >= line_number {
		x = cache.node
		text := node_content(t, x)
		prev_accumulated := get_accumulated_value(t, x, line_number - cache.node_start_line_number - 1)
		if cache.node_start_line_number + x.piece.line_feed_cnt != line_number {
			accumulated := get_accumulated_value(t, x, line_number - cache.node_start_line_number)
			return string16(text[prev_accumulated:accumulated - end_offset])
		}
		first = text[prev_accumulated:]
	} else {
		line_number := line_number
		node_start_offset := 0
		original_line_number := line_number
		for x != &t.sentinel {
			if x.left != &t.sentinel && x.lf_left >= line_number - 1 {
				x = x.left
			} else if x.lf_left + x.piece.line_feed_cnt > line_number - 1 {
				prev_accumulated := get_accumulated_value(t, x, line_number - x.lf_left - 2)
				accumulated := get_accumulated_value(t, x, line_number - x.lf_left - 1)
				node_start_offset += x.size_left
				t.search_cache = {x, node_start_offset, original_line_number - (line_number - 1 - x.lf_left)}
				return string16(node_content(t, x)[prev_accumulated:accumulated - end_offset])
			} else if x.lf_left + x.piece.line_feed_cnt == line_number - 1 {
				first = node_content(t, x)[get_accumulated_value(t, x, line_number - x.lf_left - 2):]
				break
			} else {
				line_number -= x.lf_left + x.piece.line_feed_cnt
				node_start_offset += x.size_left + x.piece.length
				x = x.right
			}
		}
	}

	// search in order, to find the node contains end column
	if line, ok := t.joined_lines[line_number]; ok do return string16(line[:len(line) - end_offset])
	joined: [dynamic]u16
	joined.allocator = t.allocator
	is_joined := false
	for x = tree_node_next(t, x); x != &t.sentinel; x = tree_node_next(t, x) {
		text := node_content(t, x)
		last := x.piece.line_feed_cnt > 0
		if last do text = text[:get_accumulated_value(t, x, 0)]
		if len(first) == 0 && !is_joined {
			first = text
		} else if len(text) > 0 {
			if !is_joined {
				append(&joined, ..first)
				is_joined = true
			}
			append(&joined, ..text)
		}
		if last do break
	}
	if !is_joined do return string16(first[:max(0, len(first) - end_offset)])
	shrink(&joined)
	t.joined_lines[line_number] = joined[:]
	return string16(joined[:len(joined) - end_offset])
}

@(private = "file")
compute_buffer_metadata :: proc(t: ^Piece_Tree_Base) {
	lf_cnt, length := 1, 0
	for x := t.root; x != &t.sentinel; x = x.right {
		lf_cnt += x.lf_left + x.piece.line_feed_cnt
		length += x.size_left + x.piece.length
	}
	t.line_cnt = lf_cnt
	t.length = length
	validate_search_cache(t, length)
}

@(private = "file")
validate_search_cache :: proc(t: ^Piece_Tree_Base, offset: int) {
	if t.search_cache.node != nil && t.search_cache.node_start_offset >= offset do t.search_cache = {}
}

// #endregion
// #region node operations

@(private = "file")
get_index_of :: proc(t: ^Piece_Tree_Base, node: ^Tree_Node, accumulated_value: int) -> (index, remainder: int) {
	piece := node.piece
	pos := position_in_buffer(t, node, accumulated_value)
	line_cnt := pos.line - piece.start.line
	if offset_in_buffer(t, piece.buffer_index, piece.end) - offset_in_buffer(t, piece.buffer_index, piece.start) == accumulated_value {
		// we are checking the end of this node, so a CRLF check is necessary.
		real_line_cnt := get_line_feed_cnt(t, piece.buffer_index, piece.start, pos)
		if real_line_cnt != line_cnt {
			// aha yes, CRLF
			return real_line_cnt, 0
		}
	}
	return line_cnt, pos.column
}

@(private = "file")
get_accumulated_value :: proc(t: ^Piece_Tree_Base, node: ^Tree_Node, index: int) -> int {
	if index < 0 do return 0
	piece := node.piece
	b := t.buffers[piece.buffer_index]
	start := string_buffer_line_start(b, piece.start.line) + piece.start.column
	expected_line_start_index := piece.start.line + index + 1
	if expected_line_start_index > piece.end.line {
		return string_buffer_line_start(b, piece.end.line) + piece.end.column - start
	}
	return string_buffer_line_start(b, expected_line_start_index) - start
}

// Gives the node other bounds in the same buffer.
@(private = "file")
set_node_bounds :: proc(t: ^Piece_Tree_Base, node: ^Tree_Node, start, end: Buffer_Cursor) {
	old := node.piece
	node.piece = {
		buffer_index  = old.buffer_index,
		start         = start,
		end           = end,
		line_feed_cnt = get_line_feed_cnt(t, old.buffer_index, start, end),
		length        = offset_in_buffer(t, old.buffer_index, end) - offset_in_buffer(t, old.buffer_index, start),
	}
	rb_update_tree_metadata(t, node, node.piece.length - old.length, node.piece.line_feed_cnt - old.line_feed_cnt)
}

@(private = "file")
delete_node_tail :: proc(t: ^Piece_Tree_Base, node: ^Tree_Node, pos: Buffer_Cursor) {
	set_node_bounds(t, node, node.piece.start, pos)
}

@(private = "file")
delete_node_head :: proc(t: ^Piece_Tree_Base, node: ^Tree_Node, pos: Buffer_Cursor) {
	set_node_bounds(t, node, pos, node.piece.end)
}

@(private = "file")
shrink_node :: proc(t: ^Piece_Tree_Base, node: ^Tree_Node, start, end: Buffer_Cursor) {
	piece := node.piece
	// old piece, originalStartPos, start
	set_node_bounds(t, node, piece.start, start)
	// new right piece, end, originalEndPos
	new_piece := Piece {
		buffer_index  = piece.buffer_index,
		start         = end,
		end           = piece.end,
		line_feed_cnt = get_line_feed_cnt(t, piece.buffer_index, end, piece.end),
		length        = offset_in_buffer(t, piece.buffer_index, piece.end) - offset_in_buffer(t, piece.buffer_index, end),
	}
	new_node := insert_right(t, node, new_piece)
	validate_crlf_with_prev_node(t, new_node)
}

@(private = "file")
append_to_node :: proc(t: ^Piece_Tree_Base, node: ^Tree_Node, value: []u16) {
	value := value
	joined: [dynamic]u16
	defer delete(joined)
	if adjust_carriage_return_from_next(t, value, node) {
		append(&joined, ..value)
		append(&joined, '\n')
		value = joined[:]
	}
	hit_crlf := should_check_crlf(t) && text_starts_with_lf(value) && node_ends_with_cr(t, node)
	start_offset := len(t.change_units)
	append(&t.change_units, ..value)
	if hit_crlf {
		// The \r at the end of the buffer began a line of its own; now it belongs to this \n.
		pop(&t.change_starts)
	}
	append_line_starts(&t.change_starts, value, start_offset)
	sync_change_buffer(t)
	end_index := len(t.change_starts) - 1
	new_end := Buffer_Cursor{end_index, len(t.change_units) - int(t.change_starts[end_index])}
	new_line_feed_cnt := get_line_feed_cnt(t, 0, node.piece.start, new_end)
	lf_delta := new_line_feed_cnt - node.piece.line_feed_cnt
	node.piece.end = new_end
	node.piece.line_feed_cnt = new_line_feed_cnt
	node.piece.length += len(value)
	t.last_change_buffer_pos = new_end
	rb_update_tree_metadata(t, node, len(value), lf_delta)
}

@(private = "file")
node_at :: proc(t: ^Piece_Tree_Base, offset: int) -> Node_Position {
	cache := t.search_cache
	if cache.node != nil && cache.node_start_offset <= offset && cache.node_start_offset + cache.node.piece.length >= offset {
		return {cache.node, offset - cache.node_start_offset, cache.node_start_offset}
	}
	offset := offset
	node_start_offset := 0
	for x := t.root; x != &t.sentinel; {
		if x.size_left > offset {
			x = x.left
		} else if x.size_left + x.piece.length >= offset {
			node_start_offset += x.size_left
			t.search_cache = {
				node              = x,
				node_start_offset = node_start_offset,
			}
			return {x, offset - x.size_left, node_start_offset}
		} else {
			offset -= x.size_left + x.piece.length
			node_start_offset += x.size_left + x.piece.length
			x = x.right
		}
	}
	return {}
}

@(private = "file")
node_at2 :: proc(t: ^Piece_Tree_Base, line_number, column: int) -> Node_Position {
	line_number, column := line_number, column
	x := t.root
	for x != &t.sentinel {
		if x.left != &t.sentinel && x.lf_left >= line_number - 1 {
			x = x.left
		} else if x.lf_left + x.piece.line_feed_cnt > line_number - 1 {
			prev_accumulated := get_accumulated_value(t, x, line_number - x.lf_left - 2)
			accumulated := get_accumulated_value(t, x, line_number - x.lf_left - 1)
			return {node = x, remainder = min(prev_accumulated + column - 1, accumulated)}
		} else if x.lf_left + x.piece.line_feed_cnt == line_number - 1 {
			prev_accumulated := get_accumulated_value(t, x, line_number - x.lf_left - 2)
			if prev_accumulated + column - 1 <= x.piece.length do return {node = x, remainder = prev_accumulated + column - 1}
			column -= x.piece.length - prev_accumulated
			break
		} else {
			line_number -= x.lf_left + x.piece.line_feed_cnt
			x = x.right
		}
	}
	// search in order, to find the node contains position.column
	for x = tree_node_next(t, x); x != &t.sentinel; x = tree_node_next(t, x) {
		if x.piece.line_feed_cnt > 0 do return {node = x, remainder = min(column - 1, get_accumulated_value(t, x, 0))}
		if x.piece.length >= column - 1 do return {node = x, remainder = column - 1}
		column -= x.piece.length
	}
	return {}
}

// Only for line breaks: -1 when the node has none.
@(private = "file")
node_char_code_at :: proc(t: ^Piece_Tree_Base, node: ^Tree_Node, offset: int) -> int {
	if node.piece.line_feed_cnt < 1 do return -1
	units := t.buffers[node.piece.buffer_index].units
	i := offset_in_buffer(t, node.piece.buffer_index, node.piece.start) + offset
	return int(units[i]) if i >= 0 && i < len(units) else -1
}

// #endregion
// #region CRLF

@(private = "file")
should_check_crlf :: proc(t: ^Piece_Tree_Base) -> bool {return !(t.eol_normalized && t.eol == "\n")}

@(private = "file")
text_starts_with_lf :: proc(s: []u16) -> bool {return len(s) > 0 && s[0] == '\n'}

@(private = "file")
text_ends_with_cr :: proc(s: []u16) -> bool {return len(s) > 0 && s[len(s) - 1] == '\r'}

@(private = "file")
node_starts_with_lf :: proc(t: ^Piece_Tree_Base, node: ^Tree_Node) -> bool {
	if node == &t.sentinel || node.piece.line_feed_cnt == 0 do return false
	piece := node.piece
	b := t.buffers[piece.buffer_index]
	line := piece.start.line
	start_offset := string_buffer_line_start(b, line) + piece.start.column
	if line == string_buffer_line_count(b) - 1 do return false // last line, so there is no line feed at the end of this line
	if string_buffer_line_start(b, line + 1) > start_offset + 1 do return false
	return b.units[start_offset] == '\n'
}

@(private = "file")
node_ends_with_cr :: proc(t: ^Piece_Tree_Base, node: ^Tree_Node) -> bool {
	if node == &t.sentinel || node.piece.line_feed_cnt == 0 do return false
	return node_char_code_at(t, node, node.piece.length - 1) == '\r'
}

@(private = "file")
validate_crlf_with_prev_node :: proc(t: ^Piece_Tree_Base, next_node: ^Tree_Node) {
	if should_check_crlf(t) && node_starts_with_lf(t, next_node) {
		node := tree_node_prev(t, next_node)
		if node_ends_with_cr(t, node) do fix_crlf(t, node, next_node)
	}
}

@(private = "file")
validate_crlf_with_next_node :: proc(t: ^Piece_Tree_Base, node: ^Tree_Node) {
	if should_check_crlf(t) && node_ends_with_cr(t, node) {
		next_node := tree_node_next(t, node)
		if node_starts_with_lf(t, next_node) do fix_crlf(t, node, next_node)
	}
}

@(private = "file")
drop_leading_lf :: proc(t: ^Piece_Tree_Base, node: ^Tree_Node) {
	new_start := Buffer_Cursor{node.piece.start.line + 1, 0}
	node.piece.start = new_start
	node.piece.length -= 1
	node.piece.line_feed_cnt = get_line_feed_cnt(t, node.piece.buffer_index, new_start, node.piece.end)
	rb_update_tree_metadata(t, node, -1, -1)
}

@(private = "file")
fix_crlf :: proc(t: ^Piece_Tree_Base, prev, next: ^Tree_Node) {
	// update node
	b := t.buffers[prev.piece.buffer_index]
	new_end := prev.piece.end
	if new_end.column == 0 {
		// it means, last line ends with \r, not \r\n
		line := new_end.line
		new_end = {line - 1, string_buffer_line_start(b, line) - string_buffer_line_start(b, line - 1) - 1}
	} else {
		// \r\n
		new_end.column -= 1
	}
	prev.piece.end = new_end
	prev.piece.length -= 1
	prev.piece.line_feed_cnt -= 1
	rb_update_tree_metadata(t, prev, -1, -1)

	// update nextNode
	drop_leading_lf(t, next)

	// create new piece which contains \r\n
	pieces := create_new_pieces(t, {'\r', '\n'})
	defer delete(pieces)
	insert_right(t, prev, pieces[0])
	// delete empty nodes
	if prev.piece.length == 0 do rb_delete(t, prev)
	if next.piece.length == 0 do rb_delete(t, next)
}

// Takes the \n that follows node away when value ends with \r; the caller adds it to value.
@(private = "file")
adjust_carriage_return_from_next :: proc(t: ^Piece_Tree_Base, value: []u16, node: ^Tree_Node) -> bool {
	if !should_check_crlf(t) || !text_ends_with_cr(value) do return false
	next_node := tree_node_next(t, node)
	if !node_starts_with_lf(t, next_node) do return false
	// move `\n` forward
	if next_node.piece.length == 1 do rb_delete(t, next_node)
	else do drop_leading_lf(t, next_node)
	return true
}

// #endregion
// #region Tree operations

@(private = "file")
node_content :: proc(t: ^Piece_Tree_Base, node: ^Tree_Node) -> []u16 {
	if node == &t.sentinel do return nil
	start := offset_in_buffer(t, node.piece.buffer_index, node.piece.start)
	return t.buffers[node.piece.buffer_index].units[start:][:node.piece.length]
}

@(private = "file")
new_node :: proc(t: ^Piece_Tree_Base, p: Piece) -> ^Tree_Node {
	z := new(Tree_Node, t.allocator)
	z^ = {parent = &t.sentinel, left = &t.sentinel, right = &t.sentinel, color = .Red, piece = p}
	return z
}

//      node              node
//     /  \              /  \
//    a   b    <----   a    b
//                         /
//                        z
@(private = "file")
insert_right :: proc(t: ^Piece_Tree_Base, node: ^Tree_Node, p: Piece) -> ^Tree_Node {
	z := new_node(t, p)
	if t.root == &t.sentinel {
		t.root = z
		z.color = .Black
	} else if node.right == &t.sentinel {
		node.right = z
		z.parent = node
	} else {
		next_node := rb_leftest(t, node.right)
		next_node.left = z
		z.parent = next_node
	}
	rb_fix_insert(t, z)
	return z
}

//      node              node
//     /  \              /  \
//    a   b     ---->   a    b
//                       \
//                        z
@(private = "file")
insert_left :: proc(t: ^Piece_Tree_Base, node: ^Tree_Node, p: Piece) -> ^Tree_Node {
	z := new_node(t, p)
	if t.root == &t.sentinel {
		t.root = z
		z.color = .Black
	} else if node.left == &t.sentinel {
		node.left = z
		z.parent = node
	} else {
		prev_node := rb_righttest(t, node.left) // a
		prev_node.right = z
		z.parent = prev_node
	}
	rb_fix_insert(t, z)
	return z
}

// #endregion
