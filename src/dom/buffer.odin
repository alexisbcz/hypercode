// Recycled buffers for attribute values, inline style tokens, text and computed styles. A buffer keeps its capacity while its
// content changes, and freed ones are handed out again, so that recycled rows settle without heap allocations.
package dom

import "core:mem"

@(private = "file")
SMALLEST :: 32
@(private = "file")
LARGEST :: SMALLEST << (BUFFER_CLASSES - 1) // 64 KiB; larger blocks go straight to the allocator
@(private)
BUFFER_CLASSES :: 12

@(private = "file")
Free_Buffer :: struct { next: ^Free_Buffer }

@(private)
Buffer_Pool :: struct { free: [BUFFER_CLASSES]rawptr }

@(private = "file")
buffer_class :: proc(size: int) -> (class, capacity: int) {
	capacity = SMALLEST
	for capacity < size {
		capacity *= 2
		class += 1
	}
	return
}

// Capacity that buffer_alloc gives for `size`.
@(private)
buffer_size :: proc(size: int) -> int {
	if size > LARGEST do return size
	_, capacity := buffer_class(size)
	return capacity
}

// Uninitialized memory of at least `size` bytes; pass the returned capacity to buffer_free.
@(private)
buffer_alloc :: proc(d: ^Document, size: int) -> (p: rawptr, capacity: int) {
	if size <= 0 do return nil, 0
	capacity = size
	if size <= LARGEST {
		class: int
		class, capacity = buffer_class(size)
		if head := (^Free_Buffer)(d.buffers.free[class]); head != nil {
			d.buffers.free[class] = head.next
			return head, capacity
		}
	}
	block, err := mem.alloc_bytes_non_zeroed(capacity, 16, d.allocator)
	assert(err == nil, "out of memory")
	return raw_data(block), capacity
}

@(private)
buffer_free :: proc(d: ^Document, p: rawptr, capacity: int) {
	if p == nil || capacity <= 0 do return
	if capacity > LARGEST {
		mem.free_with_size(p, capacity, d.allocator)
		return
	}
	class, _ := buffer_class(capacity)
	b := (^Free_Buffer)(p)
	b.next = (^Free_Buffer)(d.buffers.free[class])
	d.buffers.free[class] = b
}

@(private)
buffers_release :: proc(d: ^Document) {
	capacity := SMALLEST
	for &head in d.buffers.free {
		for head != nil {
			b := (^Free_Buffer)(head)
			head = b.next
			mem.free_with_size(b, capacity, d.allocator)
		}
		capacity *= 2
	}
}

// Overwrites `dst` with a copy of `src`, in place when it fits. `src` may be a part of `dst`.
@(private)
buffer_set :: proc(d: ^Document, dst: ^[]$T, capacity: ^int, src: []T) {
	need := len(src) * size_of(T)
	old := raw_data(dst^)
	// A large buffer that became mostly empty is given back.
	if need <= capacity^ && (capacity^ <= 4096 || need >= capacity^ / 4) {
		if need > 0 do mem.copy(old, raw_data(src), need)
		dst^ = ([^]T)(old)[:len(src)]
		return
	}
	p, c := buffer_alloc(d, need)
	if need > 0 do mem.copy(p, raw_data(src), need)
	buffer_free(d, old, capacity^)
	dst^ = ([^]T)(p)[:len(src)]
	capacity^ = c
}

@(private)
buffer_drop :: proc(d: ^Document, dst: ^[]$T, capacity: ^int) {
	buffer_free(d, raw_data(dst^), capacity^)
	dst^, capacity^ = nil, 0
}

@(private)
attr_store :: proc(d: ^Document, a: ^Attr, value: string) {
	bytes := transmute([]u8)a.value
	buffer_set(d, &bytes, &a.capacity, transmute([]u8)value)
	a.value = string(bytes)
}
@(private)
attr_drop :: proc(d: ^Document, a: ^Attr) {
	bytes := transmute([]u8)a.value
	buffer_drop(d, &bytes, &a.capacity)
	a.value = ""
}
@(private)
decl_drop :: proc(d: ^Document, x: ^Decl) {buffer_drop(d, &x.tokens, &x.capacity)}

// Adds a declaration with a copy of its tokens to the inline style.
@(private)
inline_append :: proc(n: ^Node, decl: Decl) {
	x := decl
	x.tokens, x.capacity = nil, 0
	buffer_set(n.doc, &x.tokens, &x.capacity, decl.tokens)
	append(&n.inline, x)
}
