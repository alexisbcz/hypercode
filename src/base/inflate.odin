// DEFLATE into a buffer whose size is known, so that a small file cannot fill the memory. core:compress/zlib has no limit and runs forever on
// some damaged data.
package base

import "base:intrinsics"

@(private = "file")
Bits :: struct {
	data:   []u8,
	pos:    int,
	hold:   u64,
	count:  uint,
	failed: bool, // the data ended too early
}

@(private = "file")
fill :: proc(s: ^Bits) {
	for s.count <= 56 && s.pos < len(s.data) {
		s.hold |= u64(s.data[s.pos]) << s.count
		s.pos += 1
		s.count += 8
	}
}

@(private = "file")
take :: proc(s: ^Bits, n: uint) -> int {
	if s.count < n do fill(s)
	if s.count < n {
		s.failed = true
		return 0
	}
	value := s.hold & (1 << n - 1)
	s.hold >>= n
	s.count -= n
	return int(value)
}

@(private = "file")
Huffman :: struct {
	counts:  [16]int, // codes of each length
	symbols: [288]u16, // in the order of the codes
	fast:    [512]u16, // symbol << 4 | length for the next 9 bits; 0 = a longer code
}

// false if there are more codes than fit, or fewer, unless there is only one.
@(private = "file")
huffman_init :: proc(h: ^Huffman, lengths: []u8) -> bool {
	h^ = {}
	for l in lengths do h.counts[l] += 1
	used := len(lengths) - h.counts[0]
	h.counts[0] = 0
	left := 1
	for length in 1 ..< 16 {
		left = left << 1 - h.counts[length]
		if left < 0 do return false
	}
	offsets: [16]int
	for length in 1 ..< 15 do offsets[length + 1] = offsets[length] + h.counts[length]
	for l, symbol in lengths do if l != 0 {
		h.symbols[offsets[l]] = u16(symbol)
		offsets[l] += 1
	}
	code, k := 0, 0
	for length in uint(1) ..= 9 {
		for _ in 0 ..< h.counts[length] {
			turned := int(intrinsics.reverse_bits(u16(code)) >> (16 - length)) // the stream has the first bit lowest
			for i := turned; i < 512; i += 1 << length do h.fast[i] = h.symbols[k] << 4 | u16(length)
			code += 1
			k += 1
		}
		code <<= 1
	}
	return left == 0 || used <= 1
}

@(private = "file")
decode :: proc(s: ^Bits, h: ^Huffman) -> int {
	if s.count < 15 do fill(s)
	if f := h.fast[s.hold & 511]; f != 0 && uint(f & 15) <= s.count {
		s.hold >>= uint(f & 15)
		s.count -= uint(f & 15)
		return int(f >> 4)
	}
	code, first, index := 0, 0, 0
	for length in 1 ..< 16 {
		code |= take(s, 1)
		if s.failed do return -1
		count := h.counts[length]
		if code - count < first do return int(h.symbols[index + code - first])
		index += count
		first = (first + count) << 1
		code <<= 1
	}
	return -1
}

@(private = "file", rodata)
LENGTH_BASE := [29]int{3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258}
@(private = "file", rodata)
LENGTH_EXTRA := [29]uint{0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0}
@(private = "file", rodata)
DISTANCE_BASE := [30]int{1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577}
@(private = "file", rodata)
DISTANCE_EXTRA := [30]uint{0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13}
@(private = "file", rodata)
LENGTH_ORDER := [19]int{16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15}

// `ok` is false for damaged data and when `out` is too small; the first `at` bytes are there all the same.
inflate :: proc(packed, out: []u8) -> (at: int, ok: bool) {
	s := Bits{data = packed}
	literals, distances: Huffman
	for is_last := false; !is_last; {
		is_last = take(&s, 1) == 1
		kind := take(&s, 2)
		if s.failed do return
		switch kind {
		case 0:
			s.pos -= int(s.count / 8) // whole bytes that were read ahead
			s.hold, s.count = 0, 0
			if s.pos + 4 > len(packed) do return
			size := int(packed[s.pos]) | int(packed[s.pos + 1]) << 8
			if size != ~(int(packed[s.pos + 2]) | int(packed[s.pos + 3]) << 8) & 0xffff do return
			s.pos += 4
			if s.pos + size > len(packed) || at + size > len(out) do return
			copy(out[at:], packed[s.pos:][:size])
			s.pos += size
			at += size
			continue
		case 1:
			lengths: [288]u8
			for &l, i in lengths do l = 8 if i < 144 else 9 if i < 256 else 7 if i < 280 else 8
			_ = huffman_init(&literals, lengths[:])
			for &l in lengths[:30] do l = 5
			_ = huffman_init(&distances, lengths[:30]) // two codes are not in use, so it is not complete
		case 2:
			literal_count, distance_count, length_count := take(&s, 5) + 257, take(&s, 5) + 1, take(&s, 4) + 4
			if s.failed || literal_count > 286 || distance_count > 30 do return
			lengths: [320]u8
			for i in 0 ..< length_count do lengths[LENGTH_ORDER[i]] = u8(take(&s, 3))
			if s.failed || !huffman_init(&literals, lengths[:19]) do return
			codes := literals
			lengths = {}
			for i := 0; i < literal_count + distance_count; {
				symbol := decode(&s, &codes)
				if symbol < 0 do return
				if symbol < 16 {
					lengths[i] = u8(symbol)
					i += 1
					continue
				}
				value: u8
				repeat := 0
				switch symbol {
				case 16:
					if i == 0 do return
					value = lengths[i - 1]
					repeat = 3 + take(&s, 2)
				case 17: repeat = 3 + take(&s, 3)
				case: repeat = 11 + take(&s, 7)
				}
				if s.failed || i + repeat > literal_count + distance_count do return
				for _ in 0 ..< repeat {
					lengths[i] = value
					i += 1
				}
			}
			if lengths[256] == 0 do return // no end
			if !huffman_init(&literals, lengths[:literal_count]) || !huffman_init(&distances, lengths[literal_count:][:distance_count]) do return
		case: return
		}
		for {
			symbol := decode(&s, &literals)
			if symbol < 0 do return
			if symbol == 256 do break
			if symbol < 256 {
				if at >= len(out) do return
				out[at] = u8(symbol)
				at += 1
				continue
			}
			if symbol - 257 >= len(LENGTH_BASE) do return
			length := LENGTH_BASE[symbol - 257] + take(&s, LENGTH_EXTRA[symbol - 257])
			code := decode(&s, &distances)
			if code < 0 || code >= len(DISTANCE_BASE) do return
			distance := DISTANCE_BASE[code] + take(&s, DISTANCE_EXTRA[code])
			if s.failed || distance > at || at + length > len(out) do return
			for _ in 0 ..< length {
				out[at] = out[at - distance]
				at += 1
			}
		}
	}
	return at, true
}
