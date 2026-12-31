// Ported from vscode/src/vs/base/common/labels.ts (MIT)
package base

// Upper-cases the drive letter of a Windows path. Owned by the caller.
normalize_drive_letter :: proc(
	path: string,
	is_windows_os := ODIN_OS == .Windows,
	allocator := context.allocator,
) -> string {
	result := text_clone_utf8(path, allocator)
	if has_drive_letter(path, is_windows_os) {
		bytes := transmute([]u8)result
		if bytes[0] >= 'a' do bytes[0] -= 32
	}
	return result
}

Mnemonic_Button_Label :: struct {
	with_mnemonic, without_mnemonic: string,
}

// Handles mnemonics for buttons. Depending on OS:
// - Windows: Supported via & character (replace && with & and & with && for escaping)
// -   Linux: Supported via _ character (replace && with _)
// -   macOS: Unsupported (replace && with empty string)
// For upstream's `forceDisableMnemonics` use `without_mnemonic`. Both strings are separate and owned by the caller.
mnemonic_button_label :: proc(label: string, allocator := context.allocator) -> (result: Mnemonic_Button_Label) {
	// Drops "(&&x)" groups and every remaining "&&".
	buf := text_buffer(u8, len(label), allocator)
	for i := 0; i < len(label); {
		switch {
		case text_starts_with(label, "(&&", i) &&
		     text_is_word_char(u32(max(text_char_code_at(label, i + 3), 0))) &&
		     text_char_code_at(label, i + 4) == ')':
			i += 5
		case text_starts_with(label, "&&", i):
			i += 2
		case:
			append(&buf, label[i])
			i += 1
		}
	}
	result.without_mnemonic = text_finish(buf)

	when ODIN_OS == .Darwin {
		result.with_mnemonic = text_clone_utf8(result.without_mnemonic, allocator)
	} else {
		with := text_buffer(u8, len(label) + 4, allocator)
		for i := 0; i < len(label); {
			if text_starts_with(label, "&&", i) {
				append(&with, '&' when ODIN_OS == .Windows else '_')
				i += 2
			} else {
				append(&with, label[i])
				when ODIN_OS == .Windows {
					if label[i] == '&' do append(&with, '&')
				}
				i += 1
			}
		}
		result.with_mnemonic = text_finish(with)
	}
	return
}
