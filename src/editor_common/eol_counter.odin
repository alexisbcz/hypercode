// Ported from vscode/src/vs/editor/common/core/misc/eolCounter.ts (MIT)
package editor_common

import "hc:base"

String_EOL :: enum u8 {
	Unknown = 0, // no line break
	LF      = 1,
	CRLF    = 2,
	Invalid = 3, // both, or a lone \r
}

// `eol_count` line breaks; a lone \r is one too.
count_eol :: proc(text: string16) -> (eol_count, first_line_length, last_line_length: int, eol: String_EOL) {
	units := base.text_units(text)
	last_line_start := 0
	bits: u8
	for i := 0; i < len(units); i += 1 {
		unit := units[i]
		if unit != '\r' && unit != '\n' do continue
		if eol_count == 0 do first_line_length = i
		eol_count += 1
		if unit == '\n' {
			bits |= u8(String_EOL.LF)
		} else if i + 1 < len(units) && units[i + 1] == '\n' {
			bits |= u8(String_EOL.CRLF)
			i += 1
		} else {
			bits |= u8(String_EOL.Invalid)
		}
		last_line_start = i + 1
	}
	if eol_count == 0 do first_line_length = len(units)
	eol = String_EOL(bits)
	last_line_length = len(units) - last_line_start
	return
}
