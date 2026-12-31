// Ported from vscode/src/vs/editor/common/model/pieceTreeTextBuffer/pieceTreeTextBufferBuilder.ts (MIT)
//
// Builds a text buffer from chunks of text. Everything here may run on a worker thread if the allocator is thread safe.
package editor_common

import "base:runtime"
import "core:slice"
import "hc:base"

Piece_Tree_Text_Buffer_Factory :: struct {
	chunks:                            [dynamic]^String_Buffer,
	bom:                               string16, // static
	cr, lf, crlf:                      int,
	contains_rtl:                      bool,
	contains_unusual_line_terminators: bool,
	is_basic_ascii:                    bool,
	normalize_eol:                     bool,
	allocator:                         runtime.Allocator,
}

// Only for a factory that was not turned into a buffer.
piece_tree_text_buffer_factory_destroy :: proc(f: ^Piece_Tree_Text_Buffer_Factory) {
	for c in f.chunks do string_buffer_release(c)
	delete(f.chunks)
	f^ = {}
}

@(private = "file")
get_eol :: proc(f: ^Piece_Tree_Text_Buffer_Factory, default_eol: Default_End_Of_Line) -> string16 {
	total_eol_count := f.cr + f.lf + f.crlf
	total_cr_count := f.cr + f.crlf
	// This is an empty file or a file with precisely one line
	if total_eol_count == 0 do return "\n" if default_eol == .LF else "\r\n"
	// More than half of the file contains \r\n ending lines
	if total_cr_count * 2 > total_eol_count do return "\r\n"
	// At least one line more ends in \n
	return "\n"
}

// Makes the buffer and leaves the factory empty.
piece_tree_text_buffer_factory_create_buffer :: proc(f: ^Piece_Tree_Text_Buffer_Factory, default_eol: Default_End_Of_Line) -> ^Piece_Tree_Text_Buffer {
	eol := get_eol(f, default_eol)
	if f.normalize_eol && (f.cr > 0 || (f.lf > 0 if len(eol) == 2 else f.crlf > 0)) {
		// Normalize pieces
		converted: [dynamic]u16
		defer delete(converted)
		for &chunk in f.chunks {
			clear(&converted)
			prev_cr := false
			append_with_eol(&converted, chunk.units, eol, &prev_cr)
			string_buffer_release(chunk)
			chunk = string_buffer_create(slice.clone(converted[:], f.allocator), nil, f.allocator)
		}
	}
	b := piece_tree_text_buffer_create(
		f.chunks[:], f.bom, eol, f.contains_rtl, f.contains_unusual_line_terminators, f.is_basic_ascii, f.normalize_eol, f.allocator,
	)
	delete(f.chunks)
	f^ = {}
	return b
}

// Borrowed from the factory.
piece_tree_text_buffer_factory_get_first_line_text :: proc(f: ^Piece_Tree_Text_Buffer_Factory, length_limit: int) -> string16 {
	if len(f.chunks) == 0 do return ""
	units := f.chunks[0].units
	units = units[:min(len(units), length_limit)]
	return string16(units[:find_line_break(units, 0)])
}

Piece_Tree_Text_Buffer_Builder :: struct {
	using factory:   Piece_Tree_Text_Buffer_Factory,
	previous_char:   u16, // a \r or high surrogate held back from the last chunk, 0 = none
	tmp_line_starts: [dynamic]u32,
	has_input:       bool,
}

piece_tree_text_buffer_builder_init :: proc(b: ^Piece_Tree_Text_Buffer_Builder, allocator := context.allocator) {
	b^ = {is_basic_ascii = true, allocator = allocator}
	b.chunks.allocator = allocator
	b.tmp_line_starts.allocator = allocator
}

// Only for a builder that was not finished.
piece_tree_text_buffer_builder_destroy :: proc(b: ^Piece_Tree_Text_Buffer_Builder) {
	delete(b.tmp_line_starts)
	b.tmp_line_starts = nil
	piece_tree_text_buffer_factory_destroy(&b.factory)
}

// Copies the chunk. Chunks of about AVERAGE_BUFFER_SIZE units make the smallest line tables.
piece_tree_text_buffer_builder_accept_chunk :: proc(b: ^Piece_Tree_Text_Buffer_Builder, chunk: string16) {
	units := transmute([]u16)chunk
	if len(units) == 0 do return
	if !b.has_input {
		b.has_input = true
		if units[0] == 0xFEFF {
			b.bom = base.UTF8_BOM_CHARACTER
			units = units[1:]
			if len(units) == 0 do return
		}
	}
	last := units[len(units) - 1]
	if last == '\r' || base.is_high_surrogate(int(last)) {
		// last character is \r or a high surrogate => keep it back
		if len(units) > 1 || b.previous_char != 0 do accept_units(b, units[:len(units) - 1])
		b.previous_char = last
	} else {
		accept_units(b, units)
		b.previous_char = 0
	}
}

@(private = "file")
accept_units :: proc(b: ^Piece_Tree_Text_Buffer_Builder, units: []u16) {
	extra := 1 if b.previous_char != 0 else 0
	owned := make([]u16, len(units) + extra, b.allocator)
	if extra == 1 do owned[0] = b.previous_char
	copy(owned[extra:], units)

	line_starts := create_line_starts(&b.tmp_line_starts, owned)
	append(&b.chunks, string_buffer_create(owned, b.tmp_line_starts[:], b.allocator))
	b.cr += line_starts.cr
	b.lf += line_starts.lf
	b.crlf += line_starts.crlf
	if !line_starts.is_basic_ascii {
		b.is_basic_ascii = false
		text := string16(owned)
		if !b.contains_rtl do b.contains_rtl = base.contains_rtl(text)
		// optional: detect unusual line terminators
		if !b.contains_unusual_line_terminators do b.contains_unusual_line_terminators = base.contains_unusual_line_terminators(text)
	}
}

// Ends the builder; its content moves to the factory.
piece_tree_text_buffer_builder_finish :: proc(b: ^Piece_Tree_Text_Buffer_Builder, normalize_eol := true) -> Piece_Tree_Text_Buffer_Factory {
	// Upstream appends the held back character to the last chunk. A chunk of its own is the same text, and cannot double a
	// lone \r as upstream does.
	if b.previous_char != 0 {
		last := b.previous_char
		b.previous_char = 0
		accept_units(b, {last})
	}
	delete(b.tmp_line_starts)
	b.tmp_line_starts = nil
	f := b.factory
	f.normalize_eol = normalize_eol
	b.factory = {}
	return f
}
