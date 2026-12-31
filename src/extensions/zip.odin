// Reads ZIP archives (.vsix files) that nobody can trust: every offset is checked, the sizes are bounded, and names that lead out of a
// folder are refused. Written for Hypercode after the ZIP and DEFLATE (RFC 1951) specifications. Nothing here writes files.
package extensions

import "core:hash"
import "core:strings"
import "hc:base"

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
	when ODIN_OS == .Windows {
		// Windows would make another file of these, or a device
		for c in transmute([]u8)name do switch c {
		case '<', '>', '"', '|', '?', '*': return "has a name that Windows does not allow"
		}
	}
	rest := name
	for part in strings.split_iterator(&rest, "/") {
		if part == ".." do return "leads out of the folder"
		if len(part) > 255 do return "has a name that is too long"
		when ODIN_OS == .Windows do if part != "." {
			if strings.has_suffix(part, ".") || strings.has_suffix(part, " ") do return "has a name that Windows does not allow"
			stem := strings.trim_right(part[:strings.index_byte(part, '.')] if strings.contains_rune(part, '.') else part, " ")
			for device in ([?]string{"CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"}) do if strings.equal_fold(stem, device) do return "has the name of a device"
			if len(stem) > 3 && (strings.equal_fold(stem[:3], "COM") || strings.equal_fold(stem[:3], "LPT")) {
				switch stem[3:] {
				case "0" ..= "9", "\u00b9", "\u00b2", "\u00b3": if len(stem) == 4 || stem[3] >= 0x80 do return "has the name of a device"
				}
			}
		}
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
		if size, ok := base.inflate(packed, data); !ok || size != len(data) {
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
