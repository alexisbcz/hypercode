// Ported from vscode/src/vs/base/common/keyCodes.ts (MIT)
// Key_Code, Scan_Code, EVENT_KEY_CODE_MAP and the IMMUTABLE_* tables are in key_codes_data.odin.
package base

import "core:slice"

// Modifier flags of a binary keybinding; combine them with a key code: `KEY_MOD_CTRL_CMD | u32(Key_Code.Key_S)`.
KEY_MOD_CTRL_CMD :: u32(1 << 11) // Command on macOS, Ctrl elsewhere
KEY_MOD_SHIFT :: u32(1 << 10)
KEY_MOD_ALT :: u32(1 << 9)
KEY_MOD_WIN_CTRL :: u32(1 << 8) // Ctrl on macOS, the Windows key elsewhere

key_chord :: proc(first_part, second_part: u32) -> u32 {
	return first_part | (second_part & 0xFFFF) << 16
}

is_modifier_key :: proc(key_code: Key_Code) -> bool {
	#partial switch key_code {
	case .Ctrl, .Shift, .Alt, .Meta: return true
	}
	return false
}

@(private = "file")
find_name :: proc(table: []$E, name: string, lower: bool) -> (i: int, ok: bool) {
	key := text_to_lower_case(name, context.temp_allocator) if lower else name
	return slice.binary_search_by(table, key, proc(e: E, key: string) -> slice.Ordering {return slice.cmp(e.name, key)})
}

@(private = "file")
key_code_string :: proc(table: []string, key_code: Key_Code) -> string {
	return table[key_code] if key_code >= Key_Code(0) && int(key_code) < len(table) else ""
}

// `name` must be in lower case.
scan_code_utils_lower_case_to_enum :: proc(name: string) -> Scan_Code {
	i, ok := find_name(SCAN_CODE_BY_LOWER_NAME[:], name, false)
	return SCAN_CODE_BY_LOWER_NAME[i].code if ok else .None
}

// From DOM `KeyboardEvent.code`, e.g. "KeyA".
scan_code_utils_to_enum :: proc(name: string) -> Scan_Code {
	i, ok := find_name(SCAN_CODE_BY_NAME[:], name, false)
	return SCAN_CODE_BY_NAME[i].code if ok else .None
}

scan_code_utils_to_string :: proc(scan_code: Scan_Code) -> string {
	if scan_code < .None || scan_code >= .MAX_VALUE || SCAN_CODE_STRINGS[scan_code] == "" do return "None"
	return SCAN_CODE_STRINGS[scan_code]
}

// The strings of the key_code_utils_to_* procedures are static, and "" for a value that is not a key.
key_code_utils_to_string :: proc(key_code: Key_Code) -> string {
	return key_code_string(KEY_CODE_UI_STRINGS[:], key_code)
}
key_code_utils_to_user_settings_us :: proc(key_code: Key_Code) -> string {
	return key_code_string(KEY_CODE_US_STRINGS[:], key_code)
}
key_code_utils_to_user_settings_general :: proc(key_code: Key_Code) -> string {
	return key_code_string(KEY_CODE_GENERAL_STRINGS[:], key_code)
}

key_code_utils_from_string :: proc(key: string) -> Key_Code {
	i, ok := find_name(KEY_CODE_BY_UI_NAME[:], key, true)
	return KEY_CODE_BY_UI_NAME[i].code if ok else .Unknown
}

key_code_utils_from_user_settings :: proc(key: string) -> Key_Code {
	if i, ok := find_name(KEY_CODE_BY_US_NAME[:], key, true); ok && KEY_CODE_BY_US_NAME[i].code != .Unknown {
		return KEY_CODE_BY_US_NAME[i].code
	}
	i, ok := find_name(KEY_CODE_BY_GENERAL_NAME[:], key, true)
	return KEY_CODE_BY_GENERAL_NAME[i].code if ok else .Unknown
}
