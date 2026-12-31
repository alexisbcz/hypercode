// Ported from pierre/packages/wat-tools/wat/{input,lexer-state,output,records}.wat (Apache-2.0)
// The state one highlighter owns, where upstream has the globals and the linear memory of a module.
#+private
package highlights

import "base:intrinsics"
import "core:mem"
import "core:unicode/utf8"

// Upstream uses -1 (u32) for "absent". Positions use 0 for "no position", which is why input starts at INPUT.
NONE :: ~u32(0)

// Two scratch regions live in front of the input because lexers pass their addresses to the same
// procedures that read the source: the delimiter a chunk left open, and a lowercase copy of a word.
DELIMITER :: u32(16)
DELIMITER_SIZE :: 32
LOWER_SCRATCH :: u32(64)
INPUT :: u32(160)
SLACK :: 64 // zero bytes after the input, so wide loads near the end stay in the buffer

// One lexer record: the token of the bytes up to `end` (relative to Lexer.src_base).
Record :: struct {
	end:      u32,
	token:    u16, // 0xffff: a leading gap, only in records handed to a parent lexer
	language: u16, // the language whose lexer produced it
}

// State kept between chunks. Every live line state holds a copy, so it is packed: equal states have equal bytes.
Core_Stream :: struct #packed {
	// The construct the last chunk left open: 0 none, 1 block comment, 2 string, 3 raw string, 20 fixed
	// delimiter, 21 nested comment, 22 whole-line delimiter; other values belong to one language.
	stream_mode:           u32,
	stream_a:              u32,
	stream_b:              u32,
	stream_c:              u32,
	stream_hl:             u32,
	stream_region_kind:    u32, // open embedded region, see `stream_set_region`
	stream_region_started: u32,
	carry:                 u32, // token of the last record plus one, 0 before the first
	carry_language:        u16,
	using sig:             Sig_Stream,
}

// See shared_sig.odin.
Sig_Stream :: struct #packed {
	sig_parens, sig_mask, sig_obscure: u32,
	sig_pattern:                       bool,
	sig_angle:                         u32,
	sig_fn_pend:                       bool,
	sig_fn_angle:                      u32,
}

Lexer :: struct {
	// Source bytes at their addresses: [0, INPUT) scratch, then the input, then SLACK zero bytes.
	src:                 []u8,
	buffer:              [dynamic]u8,
	src_base:            u32, // input base; record ends and start-of-input checks are relative to it
	// Start of the document for this run, or 0 for a continuation. Only this position accepts
	// document-start syntax such as `#!` or front matter.
	doc_start:           u32,
	eof:                 u32, // input end
	end:                 u32, // scan end: `eof`, or the end of an embedded range
	ptr:                 u32, // read cursor

	// Suspension of the main loop inside a long line, see `live_enter`.
	live_limit:          u32,
	live_suspended:      bool,
	live_entering:       bool,
	live_local_bytes:    [64]u64,

	streaming:           bool,
	stream_reset:        bool,
	stream_depth:        bool, // a lexer that saves its locals is running
	using stream:        Core_Stream,
	using languages:     Stream_States, // generated: the *_Stream struct of every lexer
	using states:        Lexer_States, // generated: the *_State struct of every lexer
	checkpoints:         Checkpoints, // generated: the *_Carry struct of every lexer
	// The saved range [lo, hi) of `checkpoints`; every byte outside it is zero.
	checkpoint_lo:       int,
	checkpoint_hi:       int,
	// The nesting stack of a lexer that keeps one: its owner's language id and the bytes in use.
	live_stack_owner:    u32,
	live_stack_bytes:    u32,

	language:            u32, // language of the lexer that is running, stored in its records
	records:             [dynamic]Record,
}

lexer_init :: proc(h: ^Lexer, allocator := context.allocator) {
	h^ = {}
	h.buffer.allocator = allocator
	h.records.allocator = allocator
	h.live_limit = NONE
	h.checkpoint_lo = size_of(Checkpoints)
	resize(&h.buffer, int(INPUT))
	lexer_reset(h)
}

lexer_deinit :: proc(h: ^Lexer) {
	delete(h.buffer)
	delete(h.records)
	h^ = {}
}

// Everything a lexer can leave behind goes back to its initial value, as in a new instance upstream.
lexer_reset :: proc(h: ^Lexer) {
	h.stream = {}
	h.languages = {}
	h.states = {}
	lexer_states_init(h)
	stream_clear_checkpoints(h)
	h.live_stack_owner, h.live_stack_bytes = 0, 0
	mem.zero_slice(h.buffer[:INPUT])
}

// Input is appended between `input_begin` and `input_end`.
input_begin :: proc(h: ^Lexer) {
	resize(&h.buffer, int(INPUT))
}

input_append :: proc(h: ^Lexer, text: string) {
	append(&h.buffer, text)
}

// Appends UTF-16 text as UTF-8. A high surrogate at the end of the chunk waits in `pending`; surrogates
// without a partner become U+FFFD.
input_append_utf16 :: proc(h: ^Lexer, text: []u16, pending: ^u16) {
	i := 0
	for i < len(text) {
		start := i
		if pending^ == 0 {
			for i < len(text) && text[i] < 0x80 do i += 1
			if i > start {
				at := len(h.buffer)
				resize(&h.buffer, at + i - start)
				out := h.buffer[at:]
				for c, k in text[start:i] do out[k] = u8(c)
				continue
			}
		}
		c := rune(text[i])
		if pending^ != 0 {
			high := rune(pending^)
			pending^ = 0
			if c >= 0xdc00 && c <= 0xdfff {
				c = 0x10000 + (high - 0xd800) << 10 + (c - 0xdc00)
				i += 1
			} else {
				c = 0xfffd // the unit at i is read again on its own
			}
		} else {
			i += 1
			if c >= 0xd800 && c <= 0xdbff {
				pending^ = u16(c)
				continue
			}
			if c >= 0xdc00 && c <= 0xdfff do c = 0xfffd
		}
		bytes, n := utf8.encode_rune(c)
		append(&h.buffer, ..bytes[:n])
	}
}

// Closes the input: zero bytes follow it, and the cursor and ends cover all of it. Returns its size.
input_end :: proc(h: ^Lexer, pending: u16 = 0) -> int {
	if pending != 0 do append(&h.buffer, "\ufffd")
	size := len(h.buffer) - int(INPUT)
	assert(u64(len(h.buffer)) + SLACK < u64(max(u32)))
	resize(&h.buffer, len(h.buffer) + SLACK)
	mem.zero_slice(h.buffer[int(INPUT) + size:])
	h.src = h.buffer[:]
	h.src_base = INPUT
	h.ptr = INPUT
	h.eof = INPUT + u32(size)
	h.end = h.eof
	return size
}

// The input as text, for output that copies it.
input_text :: proc(h: ^Lexer) -> string {
	return string(h.src[h.src_base:h.eof])
}

// --- source access ---
// Reads past the buffer return zero: lexers look ahead freely and check bounds afterwards, as upstream does.

byte_at :: #force_inline proc "contextless" (h: ^Lexer, p: u32) -> u32 #no_bounds_check {
	return u32(h.src[p]) if int(p) < len(h.src) else 0
}

// The byte at p, or 0 at or past the scan end.
byte_in_range :: #force_inline proc "contextless" (h: ^Lexer, p: u32) -> u32 {
	return byte_at(h, p) if p < h.end else 0
}

@(private = "file")
load :: #force_inline proc "contextless" (h: ^Lexer, p: u32, $T: typeid) -> (v: T) #no_bounds_check {
	if int(p) + size_of(T) <= len(h.src) do v = intrinsics.unaligned_load((^T)(&h.src[p]))
	return
}

load16 :: #force_inline proc "contextless" (h: ^Lexer, p: u32) -> u32 {return u32(load(h, p, u16))}
load32 :: #force_inline proc "contextless" (h: ^Lexer, p: u32) -> u32 {return load(h, p, u32)}
load64 :: #force_inline proc "contextless" (h: ^Lexer, p: u32) -> u64 {return load(h, p, u64)}
load128 :: #force_inline proc "contextless" (h: ^Lexer, p: u32) -> Vec {return load(h, p, Vec)}

// Writes go to the scratch regions only.
@(private = "file")
store :: #force_inline proc(h: ^Lexer, p: u32, v: $T) {
	assert(p + size_of(T) <= INPUT)
	intrinsics.unaligned_store((^T)(&h.src[p]), v)
}

store8 :: #force_inline proc(h: ^Lexer, p, v: u32) {store(h, p, u8(v))}
store16 :: #force_inline proc(h: ^Lexer, p, v: u32) {store(h, p, u16(v))}
store32 :: #force_inline proc(h: ^Lexer, p, v: u32) {store(h, p, v)}
store64 :: #force_inline proc(h: ^Lexer, p: u32, v: u64) {store(h, p, v)}
store128 :: #force_inline proc(h: ^Lexer, p: u32, v: Vec) {store(h, p, v)}

copy_bytes :: proc(h: ^Lexer, to, from, n: u32) {
	assert(to + n <= INPUT)
	for i in 0 ..< n do h.src[to + i] = u8(byte_at(h, from + i))
}

fill_bytes :: proc(h: ^Lexer, to, value, n: u32) {
	assert(to + n <= INPUT)
	for i in 0 ..< n do h.src[to + i] = u8(value)
}

mem_zero :: proc(s: []$T) {mem.zero_slice(s)}

// Do the bytes at p spell `text`? The bytes may lie past the scan end; the caller checks that.
match_at :: #force_inline proc "contextless" (h: ^Lexer, p: u32, $text: string) -> bool {
	when len(text) == 2 {
		return load(h, p, u16) == u16(pack32(text))
	} else when len(text) == 4 {
		return load(h, p, u32) == pack32(text)
	} else when len(text) == 8 {
		return load(h, p, u64) == pack64(text)
	} else {
		#no_bounds_check {
			return int(p) + len(text) <= len(h.src) && string(h.src[p:][:len(text)]) == text
		}
	}
}

// Text as the integer a load of the same bytes gives.
pack32 :: #force_inline proc "contextless" ($text: string) -> u32 where len(text) <= 4 {
	v := u32(text[0])
	when len(text) > 1 do v |= u32(text[1]) << 8
	when len(text) > 2 do v |= u32(text[2]) << 16
	when len(text) > 3 do v |= u32(text[3]) << 24
	return v
}

pack64 :: #force_inline proc "contextless" ($text: string) -> u64 where len(text) <= 8 {
	when len(text) <= 4 {
		return u64(pack32(text))
	} else {
		v := u64(text[0]) | u64(text[1]) << 8 | u64(text[2]) << 16 | u64(text[3]) << 24 | u64(text[4]) << 32
		when len(text) > 5 do v |= u64(text[5]) << 40
		when len(text) > 6 do v |= u64(text[6]) << 48
		when len(text) > 7 do v |= u64(text[7]) << 56
		return v
	}
}

// --- records ---

// Emits [lhs, rhs) as `token`. Tokens arrive in order; adjacent ones of the same kind merge.
emit :: proc(h: ^Lexer, token, lhs, rhs: u32) {
	if lhs < rhs do record_add(h, token, rhs)
}

// Whitespace between tokens belongs to the token before it.
emit_gap :: proc(h: ^Lexer, lhs, rhs: u32) {
	if lhs >= rhs do return
	if len(h.records) > 0 {
		h.records[len(h.records) - 1].end = rhs - h.src_base
	} else {
		record_add(h, TOKEN_NONE, rhs)
	}
}

record_add :: proc(h: ^Lexer, token, rhs: u32) {
	if n := len(h.records); n > 0 {
		last := &h.records[n - 1]
		if u32(last.token) == token && u32(last.language) == h.language {
			last.end = rhs - h.src_base
			return
		}
	}
	append(&h.records, Record{rhs - h.src_base, u16(token), u16(h.language)})
}

// An empty record with the last token of the previous chunk, so that a leading gap extends that token.
records_begin :: proc(h: ^Lexer, reset: bool) {
	clear(&h.records)
	if reset {
		h.carry, h.carry_language = 0, 0
	} else if h.carry != 0 {
		append(&h.records, Record{0, u16(h.carry - 1), h.carry_language})
	}
}

records_end :: proc(h: ^Lexer) {
	if n := len(h.records); n > 0 {
		h.carry = u32(h.records[n - 1].token) + 1
		h.carry_language = h.records[n - 1].language
	}
}

// Records get `language` until the end of the calling scope. Every language entry point opens one.
@(deferred_in_out = language_scope_end)
language_scope :: proc(h: ^Lexer, language: u32) -> (previous: u32) {
	previous = h.language
	h.language = language
	return
}

@(private = "file")
language_scope_end :: proc(h: ^Lexer, language: u32, previous: u32) {
	h.language = previous
}

// --- checkpoints: the locals of a lexer between chunks ---

// True when the calling lexer owns this chunk's checkpoint: it is not nested in another lexer that does.
checkpoint_begin :: proc(h: ^Lexer) -> bool {
	if !h.streaming || h.stream_depth do return false
	h.stream_depth = true
	return true
}

checkpoint_save :: proc(h: ^Lexer, slot: ^$T, value: T) {
	slot^ = value
	at := int(uintptr(slot) - uintptr(&h.checkpoints))
	h.checkpoint_lo = min(h.checkpoint_lo, at)
	h.checkpoint_hi = max(h.checkpoint_hi, at + size_of(T))
}

stream_clear_checkpoints :: proc(h: ^Lexer) {
	if h.checkpoint_lo < h.checkpoint_hi {
		mem.zero_slice(mem.ptr_to_bytes(&h.checkpoints)[h.checkpoint_lo:h.checkpoint_hi])
	}
	h.checkpoint_lo, h.checkpoint_hi = size_of(Checkpoints), 0
}

// --- suspension: a long line lexes in several calls ---
// The outermost lexer checks `live_limit` at the head of its main loop, saves the locals the loop
// still needs, and returns. The next call jumps back into the loop. Nested lexers never yield,
// because their callers' locals are not saved.

live_enter :: proc(h: ^Lexer) -> bool {
	root := h.live_entering
	h.live_entering = false
	return root
}

live_locals :: #force_inline proc(h: ^Lexer, $T: typeid) -> ^T where size_of(T) <= size_of([64]u64) {
	return (^T)(&h.live_local_bytes)
}

// A lexer with its own nesting stack publishes how much of it is in use, see `live_stack_region`.
live_stack_used :: proc(h: ^Lexer, owner, bytes: u32) {
	h.live_stack_owner = owner if bytes != 0 else 0
	h.live_stack_bytes = bytes
}

// --- identifiers ---

is_id_start :: proc(h: ^Lexer, p, size: u32) -> bool {
	cp, ok := decode(h, p, size)
	return ok && in_ranges(ID_START_RANGES[:], cp)
}

is_id_continue :: proc(h: ^Lexer, p, size: u32) -> bool {
	cp, ok := decode(h, p, size)
	return ok && in_ranges(ID_CONTINUE_RANGES[:], cp)
}

// The code point in the `size` bytes at p. The bytes are not checked: upstream decodes them the same way.
@(private = "file")
decode :: proc(h: ^Lexer, p, size: u32) -> (cp: u32, ok: bool) {
	b0, b1, b2, b3 := byte_at(h, p), byte_at(h, p + 1) & 63, byte_at(h, p + 2) & 63, byte_at(h, p + 3) & 63
	switch size {
	case 2:
		cp = (b0 & 31) << 6 | b1
	case 3:
		cp = (b0 & 15) << 12 | b1 << 6 | b2
	case 4:
		cp = (b0 & 7) << 18 | b1 << 12 | b2 << 6 | b3
	case:
		return 0, false
	}
	return cp, cp <= 0x10ffff
}

@(private = "file")
in_ranges :: proc(ranges: [][2]u32, cp: u32) -> bool {
	lo, hi := 0, len(ranges)
	for lo < hi {
		mid := (lo + hi) / 2
		if cp > ranges[mid][1] {
			lo = mid + 1
		} else if cp < ranges[mid][0] {
			hi = mid
		} else {
			return true
		}
	}
	return false
}

// A span end clamped to `stop`, then extended over UTF-8 continuation bytes: an escape never splits a code point.
utf8_span_end :: proc(h: ^Lexer, e, stop: u32) -> u32 {
	e := e
	e = min(e, stop)
	for e < stop && byte_at(h, e) & 0xc0 == 0x80 do e += 1
	return e
}

// A chunk may start inside a code point; those bytes belong to the token before them.
lex_emit_leading_continuation :: proc(h: ^Lexer) {
	lhs := h.ptr
	h.ptr = utf8_span_end(h, h.ptr, h.end)
	emit_gap(h, lhs, h.ptr)
}

hl_plain :: proc(h: ^Lexer) {
	emit(h, TOKEN_NONE, h.ptr, h.end)
	h.ptr = h.end
}

// The language of a name in the source, such as a Markdown fence's, or LANGUAGE_PLAIN.
language_by_name_at :: proc(h: ^Lexer, lhs, rhs: u32) -> u32 {
	if rhs - lhs - 1 > 17 || int(rhs) > len(h.src) do return LANGUAGE_PLAIN
	return language_by_name(string(h.src[lhs:rhs])) or_else LANGUAGE_PLAIN
}
