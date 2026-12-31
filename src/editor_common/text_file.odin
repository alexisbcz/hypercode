// Ported from vscode/src/vs/workbench/services/textfile/common/encoding.ts (MIT)
//
// Between the bytes of files and text buffers. Files are UTF-8, or UTF-16 if they have its byte order mark or look like it.
//
// To open a file: feed its bytes to a Text_File_Decoder in chunks of any size (see platform's file_service_read_file_stream),
// call text_file_decoder_finish and give the factory to text_model_create. To save: make a snapshot of the model, wrap it with
// text_file_encoder_create and write what text_file_encoder_read returns (it fits platform's File_Readable). Nothing here depends
// on a thread, so both can run on a worker if the allocator is thread safe. A snapshot is not affected by later edits.
package editor_common

import "base:intrinsics"
import "base:runtime"
import "hc:base"

Text_File_Encoding :: enum u8 {
	Utf8,
	Utf8_With_Bom,
	Utf16_Le, // these are always written with a byte order mark
	Utf16_Be,
}

@(rodata)
TEXT_FILE_ENCODING_LABELS := [Text_File_Encoding]string {
	.Utf8          = "UTF-8",
	.Utf8_With_Bom = "UTF-8 with BOM",
	.Utf16_Le      = "UTF-16 LE",
	.Utf16_Be      = "UTF-16 BE",
}

// The ids that the setting `files.encoding` uses. Other encodings of that setting are not supported.
@(rodata)
TEXT_FILE_ENCODING_IDS := [Text_File_Encoding]string {
	.Utf8          = "utf8",
	.Utf8_With_Bom = "utf8bom",
	.Utf16_Le      = "utf16le",
	.Utf16_Be      = "utf16be",
}

text_file_encoding_from_id :: proc(id: string) -> (encoding: Text_File_Encoding, ok: bool) {
	for known, e in TEXT_FILE_ENCODING_IDS do if known == id do return e, true
	return
}

// Number of bytes to look at to decide about a file being binary or not.
TEXT_FILE_DETECTION_LENGTH :: 512

detect_text_file_encoding_by_bom :: proc(head: []byte) -> (encoding: Text_File_Encoding, ok: bool) {
	if len(head) < 2 do return
	if head[0] == 0xFE && head[1] == 0xFF do return .Utf16_Be, true
	if head[0] == 0xFF && head[1] == 0xFE do return .Utf16_Le, true
	if len(head) >= 3 && head[0] == 0xEF && head[1] == 0xBB && head[2] == 0xBF do return .Utf8_With_Bom, true
	return
}

// Looks at the first bytes of a file. ok = false: nothing speaks against UTF-8.
detect_text_file_encoding :: proc(head: []byte) -> (encoding: Text_File_Encoding, ok: bool, seems_binary: bool) {
	// Always first check for BOM to find out about encoding
	encoding, ok = detect_text_file_encoding_by_bom(head)
	if ok && encoding != .Utf8_With_Bom do return

	// This is a simplified guess to detect UTF-16 BE or LE by just checking if the first 512 bytes have the 0-byte at a specific
	// location. For UTF-16 LE this would be the odd byte index and for UTF-16 BE the even one.
	// Note: this can produce false positives (a binary file that uses a 2-byte encoding of the same format as UTF-16) and false
	// negatives (a UTF-16 file that is using 4 bytes to encode a character).
	could_be_le, could_be_be := true, true
	contains_zero_byte := false
	for b, i in head[:min(len(head), TEXT_FILE_DETECTION_LENGTH)] {
		is_odd, is_zero := i % 2 == 1, b == 0
		if is_zero do contains_zero_byte = true
		if is_odd != is_zero do could_be_le = false // expect e.g. 0xAA 0x00
		if is_odd == is_zero do could_be_be = false // expect e.g. 0x00 0xAA
		if is_zero && !could_be_le && !could_be_be do break
	}
	if contains_zero_byte {
		if could_be_le do return .Utf16_Le, true, false
		if could_be_be do return .Utf16_Be, true, false
		seems_binary = true
	}
	return
}

// #region Reading

Text_File_Decoder :: struct {
	builder:           Piece_Tree_Text_Buffer_Builder,
	encoding:          Text_File_Encoding,
	seems_binary:      bool, // known after the first 512 bytes; the caller may stop then
	has_invalid_bytes: bool, // U+FFFD stands for them; saving the file would change them

	// Private.
	forced:            bool,
	started:           bool,
	head:              [TEXT_FILE_DETECTION_LENGTH]byte, // before the start: what came so far
	head_length:       int,
	rest:              [4]byte, // the start of a character
	rest_length:       int,
	units:             [dynamic]u16, // the next chunk
	allocator:         runtime.Allocator,
}

// Give an encoding to skip its detection ("Reopen with Encoding"). A byte order mark still wins.
text_file_decoder_init :: proc(d: ^Text_File_Decoder, encoding: Maybe(Text_File_Encoding) = nil, allocator := context.allocator) {
	d^ = {allocator = allocator}
	d.encoding, d.forced = encoding.?
	piece_tree_text_buffer_builder_init(&d.builder, allocator)
	d.units = make([dynamic]u16, 0, AVERAGE_BUFFER_SIZE + 2, allocator)
}

// Only for a decoder that was not finished.
text_file_decoder_destroy :: proc(d: ^Text_File_Decoder) {
	piece_tree_text_buffer_builder_destroy(&d.builder)
	delete(d.units)
	d.units = nil
}

// The bytes are only read.
text_file_decoder_write :: proc(d: ^Text_File_Decoder, chunk: []byte) {
	bytes := chunk
	if !d.started {
		n := copy(d.head[d.head_length:], bytes)
		d.head_length += n
		bytes = bytes[n:]
		if d.head_length < len(d.head) do return
		start(d)
	}
	decode(d, bytes)
}

@(private = "file")
start :: proc(d: ^Text_File_Decoder) {
	d.started = true
	head := d.head[:d.head_length]
	encoding, found, seems_binary := detect_text_file_encoding(head)
	d.seems_binary = seems_binary
	if d.forced {
		by_bom, has_bom := detect_text_file_encoding_by_bom(head)
		if has_bom do d.encoding = by_bom
		d.seems_binary = false
	} else {
		d.encoding = encoding if found else .Utf8
	}
	decode(d, head)
}

// Ends the decoder. The factory is for text_model_create, which empties it.
text_file_decoder_finish :: proc(d: ^Text_File_Decoder) -> Piece_Tree_Text_Buffer_Factory {
	if !d.started do start(d)
	if d.rest_length > 0 {
		append(&d.units, 0xFFFD) // the file ends inside of a character
		d.has_invalid_bytes = true
		d.rest_length = 0
	}
	flush_units(d)
	delete(d.units)
	d.units = nil
	return piece_tree_text_buffer_builder_finish(&d.builder)
}

@(private = "file")
flush_units :: proc(d: ^Text_File_Decoder) {
	piece_tree_text_buffer_builder_accept_chunk(&d.builder, string16(d.units[:]))
	clear(&d.units)
}

@(private = "file")
decode :: proc(d: ^Text_File_Decoder, bytes: []byte) {
	switch d.encoding {
	case .Utf8, .Utf8_With_Bom: decode_utf8(d, bytes)
	case .Utf16_Le, .Utf16_Be: decode_utf16(d, bytes)
	}
}

@(private = "file")
decode_utf16 :: proc(d: ^Text_File_Decoder, raw: []byte) {
	bytes := raw
	high, low := uint(1), uint(0)
	if d.encoding == .Utf16_Be do high, low = 0, 1
	if d.rest_length == 1 && len(bytes) > 0 {
		d.rest[1] = bytes[0]
		append(&d.units, u16(d.rest[high]) << 8 | u16(d.rest[low]))
		d.rest_length = 0
		bytes = bytes[1:]
	}
	for len(bytes) >= 2 {
		if len(d.units) >= AVERAGE_BUFFER_SIZE do flush_units(d)
		append(&d.units, u16(bytes[high]) << 8 | u16(bytes[low]))
		bytes = bytes[2:]
	}
	if len(bytes) == 1 {
		d.rest[0] = bytes[0]
		d.rest_length = 1
	}
}

@(private = "file")
decode_utf8 :: proc(d: ^Text_File_Decoder, raw: []byte) {
	bytes := raw
	// The character that the last chunk ended in.
	for d.rest_length > 0 && len(bytes) > 0 {
		d.rest[d.rest_length] = bytes[0]
		r, size, status := decode_character(d.rest[:d.rest_length + 1])
		switch status {
		case .Incomplete:
			d.rest_length += 1
			bytes = bytes[1:]
		case .Valid:
			append_character(&d.units, r)
			d.rest_length = 0
			bytes = bytes[1:]
		case .Invalid:
			// All bytes before the new one are one invalid sequence. The new one starts again.
			assert(size == d.rest_length)
			append(&d.units, 0xFFFD)
			d.has_invalid_bytes = true
			d.rest_length = 0
		}
	}
	for len(bytes) > 0 {
		if len(d.units) >= AVERAGE_BUFFER_SIZE do flush_units(d)
		// Most text is ASCII.
		n := ascii_length(bytes[:min(len(bytes), max(AVERAGE_BUFFER_SIZE - len(d.units), 1))])
		if n > 0 {
			from := len(d.units)
			resize(&d.units, from + n)
			out := raw_data(d.units)[from:]
			for i in 0 ..< n do out[i] = u16(bytes[i])
			bytes = bytes[n:]
			continue
		}
		r, size, status := decode_character(bytes)
		switch status {
		case .Incomplete:
			d.rest_length = copy(d.rest[:], bytes)
			return
		case .Valid:
			append_character(&d.units, r)
		case .Invalid:
			append(&d.units, 0xFFFD)
			d.has_invalid_bytes = true
		}
		bytes = bytes[size:]
	}
}

@(private = "file")
ascii_length :: proc(bytes: []byte) -> int {
	i := 0
	for i + 8 <= len(bytes) {
		word := intrinsics.unaligned_load((^u64)(raw_data(bytes[i:])))
		if word & 0x8080808080808080 != 0 do break
		i += 8
	}
	for i < len(bytes) && bytes[i] < 0x80 do i += 1
	return i
}

@(private = "file")
append_character :: proc(units: ^[dynamic]u16, r: u32) {
	if r < 0x10000 {
		append(units, u16(r))
	} else {
		v := r - 0x10000
		append(units, u16(0xD800 + v >> 10), u16(0xDC00 + v & 0x3FF))
	}
}

@(private = "file")
Character_Status :: enum u8 {
	Valid,
	Invalid, // `size` bytes become one U+FFFD, like browsers do it
	Incomplete,
}

@(private = "file")
decode_character :: proc(b: []byte) -> (r: u32, size: int, status: Character_Status) {
	first := b[0]
	needed: int
	low, high: byte = 0x80, 0xBF // for the second byte
	switch first {
	case 0x00 ..= 0x7F: return u32(first), 1, .Valid
	case 0xC2 ..= 0xDF: needed, r = 1, u32(first & 0x1F)
	case 0xE0 ..= 0xEF:
		needed, r = 2, u32(first & 0x0F)
		if first == 0xE0 do low = 0xA0
		if first == 0xED do high = 0x9F // no surrogates
	case 0xF0 ..= 0xF4:
		needed, r = 3, u32(first & 0x07)
		if first == 0xF0 do low = 0x90
		if first == 0xF4 do high = 0x8F
	case: return 0, 1, .Invalid
	}
	for i in 1 ..= needed {
		if i >= len(b) do return 0, i, .Incomplete
		if b[i] < low || b[i] > high do return 0, i, .Invalid
		low, high = 0x80, 0xBF
		r = r << 6 | u32(b[i] & 0x3F)
	}
	return r, needed + 1, .Valid
}

// #endregion
// #region Writing

Text_File_Encoder :: struct {
	snapshot:       Text_Snapshot,
	encoding:       Text_File_Encoding,
	buffer:         [dynamic]byte,
	chunk:          []u16, // what is left of the last chunk of the snapshot
	high_surrogate: u16, // the last unit, if its other half is still to come
	wrote_bom:      bool,
	at_end:         bool,
	allocator:      runtime.Allocator,
}

@(private = "file")
ENCODER_CHUNK_UNITS :: 64 * 1024

// Takes over the snapshot, which must be made without its byte order mark: the encoding says whether there is one.
text_file_encoder_create :: proc(snapshot: Text_Snapshot, encoding: Text_File_Encoding, allocator := context.allocator) -> ^Text_File_Encoder {
	e := new(Text_File_Encoder, allocator)
	e^ = {snapshot = snapshot, encoding = encoding, allocator = allocator}
	e.buffer = make([dynamic]byte, 0, 3 * ENCODER_CHUNK_UNITS + 8, allocator)
	return e
}

text_file_encoder_destroy :: proc(e: ^Text_File_Encoder) {
	if e.snapshot.destroy != nil do e.snapshot.destroy(e.snapshot.data)
	delete(e.buffer)
	free(e, e.allocator)
}

// The next bytes of the file, nil at the end. Borrowed until the next call.
text_file_encoder_read :: proc(e: ^Text_File_Encoder) -> []byte {
	clear(&e.buffer)
	if !e.wrote_bom {
		e.wrote_bom = true
		if e.encoding != .Utf8 do encode_unit(e, 0xFEFF)
	}
	for !e.at_end && len(e.buffer) < ENCODER_CHUNK_UNITS {
		if len(e.chunk) == 0 {
			text, ok := e.snapshot.read(e.snapshot.data)
			if !ok {
				e.at_end = true
				if e.high_surrogate != 0 do encode_lone_surrogate(e)
				e.high_surrogate = 0
				break
			}
			e.chunk = base.text_units(text)
			continue
		}
		n := min(len(e.chunk), ENCODER_CHUNK_UNITS)
		units := e.chunk[:n]
		e.chunk = e.chunk[n:]
		switch e.encoding {
		case .Utf16_Le, .Utf16_Be: for u in units do encode_unit(e, u)
		case .Utf8, .Utf8_With_Bom: encode_utf8(e, units)
		}
	}
	return e.buffer[:] if len(e.buffer) > 0 else nil
}

@(private = "file")
encode_unit :: proc(e: ^Text_File_Encoder, u: u16) {
	switch e.encoding {
	case .Utf16_Le: append(&e.buffer, byte(u), byte(u >> 8))
	case .Utf16_Be: append(&e.buffer, byte(u >> 8), byte(u))
	case .Utf8, .Utf8_With_Bom: append(&e.buffer, byte(0xE0 | u >> 12), byte(0x80 | u >> 6 & 0x3F), byte(0x80 | u & 0x3F))
	}
}

@(private = "file")
encode_lone_surrogate :: proc(e: ^Text_File_Encoder) {
	encode_unit(e, 0xFFFD) // UTF-8 can not express it
}

@(private = "file")
encode_utf8 :: proc(e: ^Text_File_Encoder, units: []u16) {
	for u in units {
		if e.high_surrogate != 0 {
			high := e.high_surrogate
			e.high_surrogate = 0
			if u >= 0xDC00 && u <= 0xDFFF {
				r := 0x10000 + (u32(high) - 0xD800) << 10 + (u32(u) - 0xDC00)
				append(&e.buffer, byte(0xF0 | r >> 18), byte(0x80 | r >> 12 & 0x3F), byte(0x80 | r >> 6 & 0x3F), byte(0x80 | r & 0x3F))
				continue
			}
			encode_lone_surrogate(e)
		}
		switch u {
		case 0 ..= 0x7F: append(&e.buffer, byte(u))
		case 0x80 ..= 0x7FF: append(&e.buffer, byte(0xC0 | u >> 6), byte(0x80 | u & 0x3F))
		case 0xD800 ..= 0xDBFF: e.high_surrogate = u
		case 0xDC00 ..= 0xDFFF: encode_lone_surrogate(e)
		case: encode_unit(e, u)
		}
	}
}

// #endregion
