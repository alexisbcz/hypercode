// Ported from pierrecomputer/pierre/packages/patches/src/mem.wat (Apache-2.0)
package patches

import "base:intrinsics"
import "base:runtime"
import "core:math/rand"

// Buffers of one diff call. They stay allocated between calls, up to the limit of set_memory_limit, because
// most diffs are small (one line pair) and very frequent. Upstream keeps the WASM memory for the same reason.
@(private)
Workspace :: struct {
	ready:         bool,
	hash_mul:      u64, // odd and random, so crafted tokens cannot force collisions
	text:          [dynamic]u8, // WTF-8: old text, new text, 32 bytes of padding
	old, new:      Side,
	table:         [dynamic]Slot, // intern table, open addressing
	key_ends:      [dynamic]u32,
	best_path:     [dynamic]Path,
	nodes:         [dynamic]u32, // see myers.odin
	compact_at:    int,
	node_limit:    int,
	comps:         [dynamic]u32, // count | added << 31 | removed << 30
	comps_from:    int, // the components are comps[comps_from:]
}

@(private)
Side :: struct {
	base:  int, // start in Workspace.text
	size:  int, // bytes
	ascii: bool, // UTF-16 units equal bytes
	count: int, // tokens
	offs:  [dynamic]u32, // count + 1 byte offsets
	ids:   [dynamic]u32, // equal tokens have equal ids
}

@(private)
Slot :: struct {
	start: u32, // position in Workspace.text plus 1, 0 = empty
	size:  u32,
}

Error :: enum {
	None,
	Out_Of_Memory, // also: a text of 256 MB or more
	Invalid_Context, // a negative context
}

@(private = "file")
MAX_TEXT_BYTES :: 0x10000000

@(private = "file", thread_local)
workspace: Workspace

@(private = "file")
max_bytes: int = 32 << 20

// How many bytes each thread keeps between calls (default 32 MB). max(int) keeps all memory.
set_memory_limit :: proc(bytes: int) {
	assert(bytes >= 0, "the memory limit must be a non-negative number")
	intrinsics.atomic_store(&max_bytes, bytes)
	workspace_release(&workspace)
}

// Frees the memory that this thread keeps. Call it before a worker thread that ran diffs ends.
release_memory :: proc() {
	workspace_free(&workspace)
}

@(private)
workspace_get :: proc() -> ^Workspace {
	ws := &workspace
	if !ws.ready {
		heap := runtime.heap_allocator()
		ws.text.allocator = heap
		ws.old.offs.allocator = heap
		ws.old.ids.allocator = heap
		ws.new.offs.allocator = heap
		ws.new.ids.allocator = heap
		ws.table.allocator = heap
		ws.key_ends.allocator = heap
		ws.best_path.allocator = heap
		ws.nodes.allocator = heap
		ws.comps.allocator = heap
		ws.hash_mul = rand.uint64() | 1
		ws.ready = true
	}
	return ws
}

@(private = "file")
workspace_free :: proc(ws: ^Workspace) {
	if !ws.ready do return
	delete(ws.text)
	delete(ws.old.offs)
	delete(ws.old.ids)
	delete(ws.new.offs)
	delete(ws.new.ids)
	delete(ws.table)
	delete(ws.key_ends)
	delete(ws.best_path)
	delete(ws.nodes)
	delete(ws.comps)
	ws^ = {}
}

// Called at the end of each diff.
@(private)
workspace_release :: proc(ws: ^Workspace) {
	bytes :: proc(a: [dynamic]$T) -> int {return cap(a) * size_of(T)}
	total := bytes(ws.text) + bytes(ws.old.offs) + bytes(ws.old.ids) + bytes(ws.new.offs) + bytes(ws.new.ids)
	total += bytes(ws.table) + bytes(ws.key_ends) + bytes(ws.best_path) + bytes(ws.nodes) + bytes(ws.comps)
	if total > intrinsics.atomic_load(&max_bytes) do workspace_free(ws)
}

// Sets the length without clearing; false when memory runs out.
@(private)
set_len :: proc(a: ^[dynamic]$T, n: int) -> bool {
	if n > cap(a^) {
		if non_zero_reserve(a, max(n, cap(a^) + cap(a^) / 4)) != nil do return false
	}
	return non_zero_resize(a, n) == nil
}

// Writes both texts as WTF-8: a lone surrogate keeps its code unit, so different ones stay different.
@(private)
workspace_load :: proc(ws: ^Workspace, old_text, new_text: string16) -> Error {
	if len(old_text) >= MAX_TEXT_BYTES || len(new_text) >= MAX_TEXT_BYTES do return .Out_Of_Memory
	// at most 3 bytes per UTF-16 unit
	if !set_len(&ws.text, (len(old_text) + len(new_text)) * 3 + 32) do return .Out_Of_Memory
	ws.old.base = 0
	ws.old.size = encode_wtf8(ws.text[:], old_text)
	ws.new.base = ws.old.size
	ws.new.size = encode_wtf8(ws.text[ws.new.base:], new_text)
	ws.old.ascii = ws.old.size == len(old_text)
	ws.new.ascii = ws.new.size == len(new_text)
	if ws.old.size >= MAX_TEXT_BYTES || ws.new.size >= MAX_TEXT_BYTES do return .Out_Of_Memory
	end := ws.new.base + ws.new.size
	for &b in ws.text[end:end + 32] do b = 0
	return .None
}

@(private)
encode_wtf8 :: proc(out: []u8, s: string16) -> int {
	n := 0
	for i := 0; i < len(s); i += 1 {
		c := u32(s[i])
		if c < 0x80 {
			out[n] = u8(c)
			n += 1
			continue
		}
		if c < 0x800 {
			out[n] = u8(0xc0 | c >> 6)
			n += 1
		} else {
			if c >= 0xd800 && c < 0xdc00 && i + 1 < len(s) && s[i + 1] >= 0xdc00 && s[i + 1] < 0xe000 {
				c = 0x10000 + (c - 0xd800) << 10 + (u32(s[i + 1]) - 0xdc00)
				i += 1
				out[n] = u8(0xf0 | c >> 18)
				out[n + 1] = u8(0x80 | (c >> 12) & 63)
				n += 2
			} else {
				out[n] = u8(0xe0 | c >> 12)
				n += 1
			}
			out[n] = u8(0x80 | (c >> 6) & 63)
			n += 1
		}
		out[n] = u8(0x80 | c & 63)
		n += 1
	}
	return n
}

// WTF-8 to UTF-16. Malformed bytes (only possible in file names and headers) become U+FFFD.
@(private)
decode_wtf8 :: proc(s: []u8, allocator := context.allocator) -> string16 {
	units := 0
	for i := 0; i < len(s); {
		cp, w := decode_cp(s, i)
		units += 2 if cp >= 0x10000 && cp < 0x110000 else 1
		i += w
	}
	out := make([]u16, units, allocator)
	n := 0
	for i := 0; i < len(s); {
		cp, w := decode_cp(s, i)
		i += w
		switch {
		case cp >= 0x110000:
			out[n] = 0xfffd
		case cp >= 0x10000:
			out[n] = u16(0xd800 + (cp - 0x10000) >> 10)
			n += 1
			out[n] = u16(0xdc00 + (cp - 0x10000) & 0x3ff)
		case:
			out[n] = u16(cp)
		}
		n += 1
	}
	return string16(out)
}

@(private)
load64 :: #force_inline proc "contextless" (p: [^]u8) -> u64 {
	return intrinsics.unaligned_load(cast(^u64)p)
}

// Multiply-mix hash of 1 or more bytes. Reads up to 7 bytes past the token (the text has padding).
// It never affects results: interning compares the bytes.
@(private)
hash_token :: proc "contextless" (p: [^]u8, size: int, k: u64) -> u32 {
	h, g := u64(size), u64(0)
	at, tail := 0, (size - 1) &~ 7
	for ; at < tail; at += 8 {
		t := (h ~ load64(p[at:])) * k
		t = t >> 32 | t << 32
		h, g = g, t
	}
	last := load64(p[tail:]) & (max(u64) >> (uint(-size & 7) * 8))
	h = ((h ~ last) * k) ~ g
	x := u32(h ~ h >> 32)
	return x ~ x >> 16
}
