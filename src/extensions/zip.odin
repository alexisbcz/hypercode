// Reads ZIP archives (.vsix files) that nobody can trust: every offset is checked, the sizes are bounded, and names that lead out of a
// folder are refused. Written for Hypercode after the ZIP and DEFLATE (RFC 1951) specifications. Nothing here writes files.
package extensions

import "core:hash"
import "core:strings"

@(private = "file")
MAX_ENTRIES :: 50_000
MAX_ARCHIVE :: 256 * 1024 * 1024
MAX_UNPACKED_FILE :: 32 * 1024 * 1024

Zip_Entry :: struct {
	name:            string, // borrowed from the archive
	method:          u16,
	flags:           u16,
	crc:             u32,
	packed_size:     int,
	size:            int,
	offset:          int, // of the local header
	is_folder:       bool,
	is_link:         bool, // or anything else that is no plain file
	is_program:      bool, // may be run, by the mode in the archive
}

@(private = "file")
le16 :: proc(b: []u8, at: int) -> int {return int(b[at]) | int(b[at + 1]) << 8}
@(private = "file")
le32 :: proc(b: []u8, at: int) -> int {return le16(b, at) | le16(b, at + 2) << 16}

// Why a name cannot be a file below a folder, or "". Names of archives and paths in a package.json both go through here.
relative_path_problem :: proc(name: string) -> string {
	if name == "" do return "has no name"
	if len(name) > 1024 do return "has a name that is too long"
	if name[0] == '/' || name[0] == '~' do return "has an absolute path"
	for c in transmute([]u8)name {
		if c == '\\' || c == ':' do return "has a path of another system"
		if c < 32 || c == 127 do return "has a name with control characters"
	}
	rest := name
	for part in strings.split_iterator(&rest, "/") {
		if part == ".." do return "leads out of the folder"
		if len(part) > 255 do return "has a name that is too long"
	}
	return ""
}

// The list of the files, from the central directory. `problem` is for people; "" = fine. The list belongs to the caller.
zip_entries :: proc(b: []u8, allocator := context.allocator) -> (entries: []Zip_Entry, problem: string) {
	END_SIZE :: 22
	if len(b) < END_SIZE || len(b) > MAX_ARCHIVE do return nil, "The file is no ZIP archive, or too large."
	end := -1
	for at := len(b) - END_SIZE; at >= max(0, len(b) - END_SIZE - 0xffff); at -= 1 {
		if le32(b, at) == 0x06054b50 && at + END_SIZE + le16(b, at + 20) == len(b) {
			end = at
			break
		}
	}
	if end < 0 do return nil, "The file is no ZIP archive, or it is damaged."
	if le16(b, end + 4) != 0 || le16(b, end + 6) != 0 || le16(b, end + 8) != le16(b, end + 10) do return nil, "Archives in several parts cannot be read."
	count, size, start := le16(b, end + 10), le32(b, end + 12), le32(b, end + 16)
	if count == 0xffff || size == 0xffff_ffff || start == 0xffff_ffff do return nil, "ZIP64 archives cannot be read."
	if count > MAX_ENTRIES do return nil, "The archive has too many files."
	if start + size > end do return nil, "The archive is damaged."
	list := make([dynamic]Zip_Entry, allocator)
	at := start
	for _ in 0 ..< count {
		HEADER :: 46
		if at + HEADER > start + size || le32(b, at) != 0x02014b50 do return nil, "The archive is damaged."
		name_size, extra_size, comment_size := le16(b, at + 28), le16(b, at + 30), le16(b, at + 32)
		next := at + HEADER + name_size + extra_size + comment_size
		if next > start + size do return nil, "The archive is damaged."
		e := Zip_Entry {
			name = string(b[at + HEADER:][:name_size]), flags = u16(le16(b, at + 8)), method = u16(le16(b, at + 10)), crc = u32(le32(b, at + 16)),
			packed_size = le32(b, at + 20), size = le32(b, at + 24), offset = le32(b, at + 42),
		}
		e.is_folder = strings.has_suffix(e.name, "/")
		// The upper half of the attributes is the mode of the file, whatever system claims to have made it: 8 = plain, 4 = folder
		mode := le32(b, at + 38) >> 16
		e.is_program = mode & 0o111 != 0
		if type := mode >> 12; type != 0 && type != 8 && type != 4 do e.is_link = true
		else if type == 4 do e.is_folder = true
		append(&list, e)
		at = next
	}
	return list[:], ""
}

// The bytes of an entry, with its checksum tested. An entry larger than `limit` is refused.
zip_read :: proc(b: []u8, e: Zip_Entry, allocator := context.allocator, limit := MAX_UNPACKED_FILE) -> (data: []u8, problem: string) {
	HEADER :: 30
	if e.is_link do return nil, "is a link"
	if e.is_folder do return nil, "is a folder"
	if e.flags & 1 != 0 do return nil, "is encrypted"
	if e.size > limit do return nil, "is too large"
	if e.offset + HEADER > len(b) || le32(b, e.offset) != 0x04034b50 do return nil, "is damaged"
	start := e.offset + HEADER + le16(b, e.offset + 26) + le16(b, e.offset + 28)
	if start + e.packed_size > len(b) do return nil, "is damaged"
	packed := b[start:][:e.packed_size]
	switch e.method {
	case 0:
		if e.packed_size != e.size do return nil, "is damaged"
		data = make([]u8, e.size, allocator)
		copy(data, packed)
	case 8:
		data = make([]u8, e.size, allocator)
		if !inflate(packed, data) {
			delete(data, allocator)
			return nil, "is damaged"
		}
	case: return nil, "is packed in a way that cannot be read"
	}
	if hash.crc32(data) != e.crc {
		delete(data, allocator)
		return nil, "is damaged"
	}
	return data, ""
}

// ---------------------------------------------------------------------------------------------------------------------
// DEFLATE into a buffer whose size is known, so a small archive cannot fill the memory

@(private = "file")
Bits :: struct {
	data:   []u8,
	pos:    int,
	hold:   u32,
	count:  uint,
	failed: bool, // the data ended too early
}

@(private = "file")
take :: proc(s: ^Bits, n: uint) -> int {
	for s.count < n {
		if s.pos >= len(s.data) {
			s.failed = true
			return 0
		}
		s.hold |= u32(s.data[s.pos]) << s.count
		s.pos += 1
		s.count += 8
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
	return left == 0 || used <= 1
}

@(private = "file")
decode :: proc(s: ^Bits, h: ^Huffman) -> int {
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

// true if `packed` fills `out` exactly.
@(private = "file")
inflate :: proc(packed, out: []u8) -> bool {
	s := Bits{data = packed}
	at := 0
	literals, distances: Huffman
	for is_last := false; !is_last; {
		is_last = take(&s, 1) == 1
		kind := take(&s, 2)
		if s.failed do return false
		switch kind {
		case 0:
			s.hold, s.count = 0, 0
			if s.pos + 4 > len(packed) do return false
			size := le16(packed, s.pos)
			if size != ~le16(packed, s.pos + 2) & 0xffff do return false
			s.pos += 4
			if s.pos + size > len(packed) || at + size > len(out) do return false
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
			if s.failed || literal_count > 286 || distance_count > 30 do return false
			lengths: [320]u8
			for i in 0 ..< length_count do lengths[LENGTH_ORDER[i]] = u8(take(&s, 3))
			if s.failed || !huffman_init(&literals, lengths[:19]) do return false
			codes := literals
			lengths = {}
			for i := 0; i < literal_count + distance_count; {
				symbol := decode(&s, &codes)
				if symbol < 0 do return false
				if symbol < 16 {
					lengths[i] = u8(symbol)
					i += 1
					continue
				}
				value: u8
				repeat := 0
				switch symbol {
				case 16:
					if i == 0 do return false
					value = lengths[i - 1]
					repeat = 3 + take(&s, 2)
				case 17: repeat = 3 + take(&s, 3)
				case: repeat = 11 + take(&s, 7)
				}
				if s.failed || i + repeat > literal_count + distance_count do return false
				for _ in 0 ..< repeat {
					lengths[i] = value
					i += 1
				}
			}
			if lengths[256] == 0 do return false // no end
			if !huffman_init(&literals, lengths[:literal_count]) || !huffman_init(&distances, lengths[literal_count:][:distance_count]) do return false
		case: return false
		}
		for {
			symbol := decode(&s, &literals)
			if symbol < 0 do return false
			if symbol == 256 do break
			if symbol < 256 {
				if at >= len(out) do return false
				out[at] = u8(symbol)
				at += 1
				continue
			}
			if symbol - 257 >= len(LENGTH_BASE) do return false
			length := LENGTH_BASE[symbol - 257] + take(&s, LENGTH_EXTRA[symbol - 257])
			code := decode(&s, &distances)
			if code < 0 || code >= len(DISTANCE_BASE) do return false
			distance := DISTANCE_BASE[code] + take(&s, DISTANCE_EXTRA[code])
			if s.failed || distance > at || at + length > len(out) do return false
			for _ in 0 ..< length {
				out[at] = out[at - distance]
				at += 1
			}
		}
	}
	return at == len(out)
}
