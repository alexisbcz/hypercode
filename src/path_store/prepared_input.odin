// Ported from pierrecomputer/pierre/packages/path-store/src/{builder,path-bytes}.ts (Apache-2.0)
//
// A Prepared_Input is a list of paths in tree order that can build any number of stores without sorting again. Presorted
// path bytes are the form for files and other processes: UTF-8 records that end in LF. LF and U+E000 inside a path are
// written as U+E000 and four lowercase hex digits; so are lone surrogates.
package path_store

import "base:runtime"
import "core:bytes"
import "core:strings"
import "core:unicode/utf8"

// Owned by the caller: prepared_input_destroy.
Prepared_Input :: struct {
	paths:     []string,
	text:      []u8, // owned copy of the paths, only from path bytes
	allocator: runtime.Allocator,
}

Presorted_Path_Bytes :: struct {
	path_count: int,
	data:       []u8,
}

// Sorts the paths. The strings are borrowed and must outlive the result.
prepare_input :: proc(paths: []string, options := Options{}, allocator := context.allocator) -> Prepared_Input {
	return {paths = prepare_paths(paths, options, allocator), allocator = allocator}
}

// Trusts the order. The strings are borrowed and must outlive the result.
prepare_presorted_input :: proc(paths: []string, allocator := context.allocator) -> Prepared_Input {
	copied := make([]string, len(paths), allocator)
	copy(copied, paths)
	return {paths = copied, allocator = allocator}
}

// Copies and checks the bytes; the order is trusted.
prepare_presorted_path_bytes :: proc(input: Presorted_Path_Bytes, allocator := context.allocator) -> (out: Prepared_Input, err: Error) {
	validate_presorted_path_bytes(input) or_return
	out.allocator = allocator
	out.text = bytes.clone(input.data, allocator)
	out.paths = make([]string, input.path_count, allocator)
	rest := string(out.text)
	for &path in out.paths {
		end := strings.index_byte(rest, '\n')
		path = unescape_in_place(out.text[len(out.text) - len(rest):][:end])
		rest = rest[end + 1:]
	}
	return
}

prepared_input_destroy :: proc(input: ^Prepared_Input) {
	delete(input.paths, input.allocator)
	delete(input.text, input.allocator)
	input^ = {}
}

@(private = "file")
MARKER :: "\ue000"

@(private = "file")
HEX := "0123456789abcdef"

// Width of the character at `i` if it has to be escaped, and its code.
@(private = "file")
escaped_char :: proc(s: string, i: int) -> (code: u16, width: int) {
	switch {
	case s[i] == '\n': return '\n', 1
	case s[i] == 0xEE && strings.has_prefix(s[i:], MARKER): return 0xE000, 3
	case s[i] == 0xED && i + 2 < len(s) && s[i + 1] >= 0xA0: return 0xD000 | u16(s[i + 1] & 0x3F) << 6 | u16(s[i + 2] & 0x3F), 3
	}
	return 0, 0
}

@(private)
append_escaped :: proc(buf: ^[dynamic]u8, name: string) {
	for i := 0; i < len(name); {
		code, width := escaped_char(name, i)
		if width == 0 {
			append(buf, name[i])
			i += 1
			continue
		}
		append(buf, MARKER)
		for shift := 12; shift >= 0; shift -= 4 do append(buf, HEX[code >> uint(shift) & 15])
		i += width
	}
}

// The unescaped text is never longer.
@(private)
unescape_in_place :: proc(buf: []u8) -> string {
	text := string(buf)
	first := strings.index(text, MARKER)
	if first < 0 do return text
	out := first
	for i := first; i < len(text); {
		if !strings.has_prefix(text[i:], MARKER) {
			buf[out] = buf[i]
			out += 1
			i += 1
			continue
		}
		code: u32
		for c in transmute([]u8)text[i + 3:i + 7] do code = code << 4 | u32(c - '0' if c <= '9' else c - 'a' + 10)
		i += 7
		if code == '\n' {
			buf[out] = '\n'
			out += 1
		} else {
			buf[out] = u8(0xE0 | code >> 12)
			buf[out + 1] = u8(0x80 | code >> 6 & 0x3F)
			buf[out + 2] = u8(0x80 | code & 0x3F)
			out += 3
		}
	}
	return string(buf[:out])
}

// Every name must have one representation: only LF, U+E000 and lone surrogates may be escaped, in lowercase hex. A pair of
// surrogates is one character and must be plain UTF-8. The text must be valid UTF-8 as well.
@(private)
has_canonical_escapes :: proc(text: string) -> bool {
	if !utf8.valid_string(text) do return false
	rest := text
	previous_high := false // the text ends in an escaped high surrogate
	for {
		at := strings.index(rest, MARKER)
		if at < 0 do return true
		if at > 0 do previous_high = false
		if len(rest) < at + 7 do return false
		digits := rest[at + 3:at + 7]
		for c in transmute([]u8)digits do if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') do return false
		high := digits[0] == 'd' && digits[1] >= '8' && digits[1] <= 'b'
		low := digits[0] == 'd' && digits[1] >= 'c'
		if !high && !low && digits != "000a" && digits != "e000" do return false
		if low && previous_high do return false
		previous_high = high
		rest = rest[at + 7:]
	}
}

// Checks framing and encoding, not the order.
validate_presorted_path_bytes :: proc(input: Presorted_Path_Bytes) -> Error {
	if input.path_count < 0 do return error("Invalid presorted path byte version or count")
	text := string(input.data)
	if len(text) > 0 && text[len(text) - 1] != '\n' do return error("Presorted path bytes must end with LF")
	if strings.count(text, "\n") != input.path_count do return error("Presorted path byte count does not match the records")
	if !has_canonical_escapes(text) do return error("Non-canonical escape in presorted path bytes")
	return nil
}

// The paths must be in the default tree order. `data` is allocated.
encode_presorted_path_bytes :: proc(paths: []string, allocator := context.allocator) -> Presorted_Path_Bytes {
	buf := make([dynamic]u8, allocator)
	for path in paths {
		append_escaped(&buf, path)
		append(&buf, '\n')
	}
	return {len(paths), buf[:]}
}
