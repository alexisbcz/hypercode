// Ported from pierre/packages/highlights/src/live.wat (Apache-2.0)
// Line states: everything a lexer keeps between two lines, as bytes, stored once per distinct value.
#+private
package highlights

import "core:hash/xxhash"
import "core:mem"

STATE_UNKNOWN :: i32(-1) // a line that was never tokenized
STATE_NONE :: i32(0) // the state before the first line; real ids start at 1

State :: struct {
	bytes: []u8, // from `state_capture`; nil when the slot is free
	hash:  u64,
	refs:  i32,
	next:  i32, // the next state with this hash, or the next free slot; 0 ends the list
}

// Equal states share an id, so comparing two line states compares two integers.
State_Store :: struct {
	states:    [dynamic]State,
	by_hash:   map[u64]i32,
	free:      i32,
	allocator: mem.Allocator,
}

state_store_init :: proc(s: ^State_Store, allocator: mem.Allocator) {
	s.allocator = allocator
	s.states.allocator = allocator
	s.by_hash.allocator = allocator
	append(&s.states, State{}) // slot 0 is STATE_NONE
}

state_store_clear :: proc(s: ^State_Store) {
	for state in s.states do delete(state.bytes, s.allocator)
	resize(&s.states, 1)
	clear(&s.by_hash)
	s.free = 0
}

state_store_destroy :: proc(s: ^State_Store) {
	state_store_clear(s)
	delete(s.states)
	delete(s.by_hash)
}

state_bytes :: proc(s: ^State_Store, id: i32) -> []u8 {
	return s.states[id].bytes
}

state_retain :: proc(s: ^State_Store, id: i32) {
	if id > 0 do s.states[id].refs += 1
}

// The id of these bytes, with one more reference for the caller.
state_intern :: proc(s: ^State_Store, bytes: []u8) -> i32 {
	hash := u64(xxhash.XXH64(bytes))
	head := s.by_hash[hash] // 0 when absent
	for id := head; id != 0; id = s.states[id].next {
		if string(s.states[id].bytes) == string(bytes) {
			s.states[id].refs += 1
			return id
		}
	}
	id := s.free
	if id != 0 {
		s.free = s.states[id].next
	} else {
		id = i32(len(s.states))
		append(&s.states, State{})
	}
	copied := make([]u8, len(bytes), s.allocator)
	copy(copied, bytes)
	s.states[id] = {copied, hash, 1, head}
	s.by_hash[hash] = id
	return id
}

state_release :: proc(s: ^State_Store, id: i32) {
	if id <= 0 do return
	state := &s.states[id]
	state.refs -= 1
	if state.refs > 0 do return
	if head := s.by_hash[state.hash]; head == id {
		if state.next != 0 {
			s.by_hash[state.hash] = state.next
		} else {
			delete_key(&s.by_hash, state.hash)
		}
	} else {
		before := head
		for s.states[before].next != id do before = s.states[before].next
		s.states[before].next = state.next
	}
	delete(state.bytes, s.allocator)
	state^ = {next = s.free}
	s.free = id
}

// --- capture and restore ---
// The packed structs come first, then the parts of the stacks in use, then the saved locals from their
// first nonzero byte. The structs give the stack sizes, so equal bytes mean equal states. Trailing zeros
// are dropped, and `state_restore` reads zeros past the end.

@(private = "file")
State_Head :: struct #packed {
	live_stack_owner, live_stack_bytes: u32,
	stream:                             Core_Stream,
	languages:                          Stream_States,
	delimiter:                          [DELIMITER_SIZE]u8,
}

// Offsets of the checkpoint bytes, stored as their distance from the start plus one, so that 0 means none.
@(private = "file")
Stack_Parts :: [5][]u8

@(private = "file")
stack_parts :: proc(h: ^Lexer) -> Stack_Parts {
	part :: proc(bytes: []u8, used: u32) -> []u8 {return bytes[:min(int(used), len(bytes))]}
	return {
		part(live_stack_region(h, h.live_stack_owner), h.live_stack_bytes),
		part(mem.slice_to_bytes(h.js_template_bracket_stack[:]), h.js_template_lex_sp * 4),
		part(mem.slice_to_bytes(h.js_template_fn[:]), h.js_template_emit_sp * 4),
		part(mem.slice_to_bytes(h.js_bracket_stack[:]), h.brk_sp),
		part(mem.slice_to_bytes(h.jsx_stack[:]), h.jsx_sp * 8),
	}
}

state_capture :: proc(h: ^Lexer, out: ^[dynamic]u8) {
	clear(out)
	head := State_Head {
		live_stack_owner = h.live_stack_owner,
		live_stack_bytes = h.live_stack_bytes,
		stream           = h.stream,
		languages        = h.languages,
	}
	copy(head.delimiter[:], h.src[DELIMITER:][:DELIMITER_SIZE])
	append(out, ..mem.ptr_to_bytes(&head))
	for part in stack_parts(h) do append(out, ..part)

	saved := mem.ptr_to_bytes(&h.checkpoints)
	lo, hi := h.checkpoint_lo, h.checkpoint_hi
	for lo < hi && saved[lo] == 0 do lo += 1
	if lo < hi {
		at := u32(lo)
		append(out, ..mem.ptr_to_bytes(&at))
		append(out, ..saved[lo:hi])
	}
	n := len(out)
	for n > 0 && out[n - 1] == 0 do n -= 1
	resize(out, n)
}

state_restore :: proc(h: ^Lexer, bytes: []u8) {
	take :: proc(rest: ^[]u8, to: []u8) {
		n := copy(to, rest^)
		mem.zero_slice(to[n:])
		rest^ = rest[n:]
	}
	rest := bytes
	head: State_Head
	take(&rest, mem.ptr_to_bytes(&head))
	h.live_stack_owner, h.live_stack_bytes = head.live_stack_owner, head.live_stack_bytes
	h.stream = head.stream
	h.languages = head.languages
	copy(h.buffer[DELIMITER:], head.delimiter[:])
	for part in stack_parts(h) do take(&rest, part)

	stream_clear_checkpoints(h)
	at: u32
	take(&rest, mem.ptr_to_bytes(&at))
	if len(rest) > 0 {
		copy(mem.ptr_to_bytes(&h.checkpoints)[at:], rest)
		h.checkpoint_lo, h.checkpoint_hi = int(at), int(at) + len(rest)
	}
}
