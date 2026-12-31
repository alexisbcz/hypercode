// Ported from ghostty/example/{c-vt-formatter,c-vt-snapshot}/src/main.c (MIT)
// The contents of a terminal as text, HTML or VT sequences, and binary snapshots that restore a terminal exactly.
package hc_terminal

import "hc:ghostty"

@(private)
format_text :: proc(s: ^Session, format: ghostty.Formatter_Format, selection: ^ghostty.Selection, extras: ghostty.Formatter_Extras, allocator := context.allocator) -> string {
	formatter: ghostty.Formatter
	if ghostty.formatter_terminal_new(nil, &formatter, s.vt) != .Success do return ""
	defer ghostty.formatter_free(formatter)
	emit_format, unwrap, trim, state := format, true, true, extras
	ghostty.formatter_set(formatter, .Emit, &emit_format)
	ghostty.formatter_set(formatter, .Unwrap, &unwrap)
	ghostty.formatter_set(formatter, .Trim, &trim)
	if selection != nil do ghostty.formatter_set(formatter, .Selection, selection)
	if format == .Vt do ghostty.formatter_set(formatter, .Extras, &state)
	data: [^]u8
	length: uint
	if ghostty.formatter_format_alloc(formatter, nil, &data, &length) != .Success do return ""
	defer ghostty.free(nil, data, length)
	return clone_string(string(data[:length]), allocator)
}

// The active screen with its scrollback. .Vt with extras can be written to another terminal. The caller owns the string.
session_text :: proc(s: ^Session, format := ghostty.Formatter_Format.Plain, extras := ghostty.FORMATTER_EXTRAS_DEFAULT, allocator := context.allocator) -> string {
	return format_text(s, format, nil, extras, allocator)
}

// Everything that libghostty knows: both screens, scrollback, modes, images and a half received sequence. Pass it as
// Options.snapshot to get the terminal back; commands_serialize saves the commands. The caller owns the bytes.
session_snapshot :: proc(s: ^Session, allocator := context.allocator) -> (data: []u8, ok: bool) {
	encoded: [^]u8
	length: uint
	if ghostty.snapshot_encode_alloc(s.vt, nil, &encoded, &length) != .Success do return
	defer ghostty.free(nil, encoded, length)
	data = make([]u8, int(length), allocator)
	copy(data, encoded[:length])
	return data, true
}

@(private)
snapshot_decode :: proc(data: []u8, image_limit: int, terminal: ^ghostty.Terminal) -> ghostty.Result {
	decoder: ghostty.Snapshot_Decoder
	ghostty.snapshot_decoder_new_buf(nil, &decoder, raw_data(data), len(data)) or_return
	defer ghostty.snapshot_decoder_free(decoder)
	continuation, limit, retain, compress := uint(1 << 20), u64(image_limit), true, true
	ghostty.snapshot_decoder_set(decoder, .Max_Continuation_Bytes, &continuation) or_return
	ghostty.snapshot_decoder_set(decoder, .Retain_Continuation, &retain) or_return
	ghostty.snapshot_decoder_set(decoder, .Kitty_Image_Storage_Limit, &limit) or_return
	ghostty.snapshot_decoder_set(decoder, .Compress_History, &compress) or_return
	return ghostty.snapshot_decoder_decode(decoder, terminal)
}
