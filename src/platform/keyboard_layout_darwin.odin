// Written for Hypercode in place of the native-keymap module (see
// vscode/src/vs/platform/keyboardLayout/electron-main/keyboardLayoutMainService.ts): the keyboard layout from Text Input Sources.
package platform

import "base:runtime"
import cf "core:sys/darwin/CoreFoundation"
import "hc:base"

foreign import Carbon "system:Carbon.framework"
@(private = "file", default_calling_convention = "c")
foreign Carbon {
	kTISPropertyInputSourceID, kTISPropertyLocalizedName, kTISPropertyUnicodeKeyLayoutData, kTISNotifySelectedKeyboardInputSourceChanged: rawptr
	TISCopyCurrentKeyboardLayoutInputSource :: proc() -> rawptr ---
	TISCopyCurrentASCIICapableKeyboardLayoutInputSource :: proc() -> rawptr ---
	TISGetInputSourceProperty :: proc(source: rawptr, key: rawptr) -> rawptr ---
	LMGetKbdType :: proc() -> u8 ---
	UCKeyTranslate :: proc(
		layout: rawptr, key_code, action: u16, modifiers, keyboard_type, options: u32, dead_key_state: ^u32,
		max_length: uint, length: ^uint, out: [^]u16,
	) -> i32 ---
}

foreign import LayoutFoundation "system:CoreFoundation.framework"
@(private = "file", default_calling_convention = "c")
foreign LayoutFoundation {
	CFDataGetBytePtr :: proc(data: rawptr) -> rawptr ---
	CFNotificationCenterGetDistributedCenter :: proc() -> rawptr ---
	CFNotificationCenterAddObserver :: proc(
		center, observer: rawptr, callback: proc "c" (center, observer, name, object, info: rawptr), name, object: rawptr, behavior: int,
	) ---
	CFNotificationCenterRemoveObserver :: proc(center, observer, name, object: rawptr) ---
}

@(private = "file")
Physical_Key :: struct {
	key_code:  u16, // virtual key code
	scan_code: base.Scan_Code,
}

// The keys that type something, like gfx reports them.
@(rodata, private = "file")
PHYSICAL_KEYS := [?]Physical_Key{
	{0x00, .Key_A}, {0x01, .Key_S}, {0x02, .Key_D}, {0x03, .Key_F}, {0x04, .Key_H}, {0x05, .Key_G}, {0x06, .Key_Z}, {0x07, .Key_X},
	{0x08, .Key_C}, {0x09, .Key_V}, {0x0A, .Intl_Backslash}, {0x0B, .Key_B}, {0x0C, .Key_Q}, {0x0D, .Key_W}, {0x0E, .Key_E},
	{0x0F, .Key_R}, {0x10, .Key_Y}, {0x11, .Key_T}, {0x12, .Digit1}, {0x13, .Digit2}, {0x14, .Digit3}, {0x15, .Digit4},
	{0x16, .Digit6}, {0x17, .Digit5}, {0x18, .Equal}, {0x19, .Digit9}, {0x1A, .Digit7}, {0x1B, .Minus}, {0x1C, .Digit8},
	{0x1D, .Digit0}, {0x1E, .Bracket_Right}, {0x1F, .Key_O}, {0x20, .Key_U}, {0x21, .Bracket_Left}, {0x22, .Key_I}, {0x23, .Key_P},
	{0x25, .Key_L}, {0x26, .Key_J}, {0x27, .Quote}, {0x28, .Key_K}, {0x29, .Semicolon}, {0x2A, .Backslash}, {0x2B, .Comma},
	{0x2C, .Slash}, {0x2D, .Key_N}, {0x2E, .Key_M}, {0x2F, .Period}, {0x31, .Space}, {0x32, .Backquote}, {0x5D, .Intl_Yen},
	{0x5E, .Intl_Ro},
}

@(private = "file")
translate :: proc(table: rawptr, key_code: u16, modifiers: u32, keyboard_type: u8) -> u16 {
	KEY_DOWN :: u16(0)
	SPACE :: u16(0x31)
	dead: u32
	units: [4]u16
	length: uint
	if UCKeyTranslate(table, key_code, KEY_DOWN, modifiers, u32(keyboard_type), 0, &dead, len(units), &length, &units[0]) != 0 do return 0
	if length == 0 && dead != 0 {
		// A dead key: followed by a space, it types the accent.
		if UCKeyTranslate(table, SPACE, KEY_DOWN, 0, u32(keyboard_type), 0, &dead, len(units), &length, &units[0]) != 0 do return 0
	}
	if length == 0 || units[0] < 0x20 || units[0] == 0x7F do return 0
	return units[0]
}

// The current layout. ok is false when the system does not tell its characters; the US layout by key code is the fallback then.
@(private)
keyboard_layout_read :: proc() -> (layout: Keyboard_Layout, ok: bool) {
	source := TISCopyCurrentKeyboardLayoutInputSource()
	defer if source != nil do cf.Release(cf.TypeRef(source))
	if source != nil {
		name :: proc(from: rawptr, key: rawptr) -> string {
			value := TISGetInputSourceProperty(from, key)
			if value == nil do return ""
			text, _ := cf.StringCopyToOdinString(cf.String(value), heap())
			return text
		}
		layout.id = name(source, kTISPropertyInputSourceID)
		layout.localized_name = name(source, kTISPropertyLocalizedName)
		layout.is_us_standard = layout.id == "com.apple.keylayout.US"
	}
	data := TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) if source != nil else nil
	ascii: rawptr
	defer if ascii != nil do cf.Release(cf.TypeRef(ascii))
	if data == nil { // a layout without Unicode data
		ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()
		if ascii != nil do data = TISGetInputSourceProperty(ascii, kTISPropertyUnicodeKeyLayoutData)
	}
	if data == nil do return layout, false
	table := CFDataGetBytePtr(data)
	SHIFT, OPTION :: u32(2), u32(8) // shiftKey >> 8, optionKey >> 8
	keyboard_type := LMGetKbdType()
	for key in PHYSICAL_KEYS {
		layout.mapping[key.scan_code] = {
			value             = translate(table, key.key_code, 0, keyboard_type),
			with_shift        = translate(table, key.key_code, SHIFT, keyboard_type),
			with_alt_gr       = translate(table, key.key_code, OPTION, keyboard_type),
			with_shift_alt_gr = translate(table, key.key_code, SHIFT | OPTION, keyboard_type),
			present           = true,
		}
	}
	return layout, true
}

@(private = "file")
Layout_Watch :: struct {
	ctx:  runtime.Context,
	data: rawptr,
	call: proc(data: rawptr),
}

// Calls back on the main thread when the user changes the input source.
@(private)
keyboard_layout_watch :: proc(data: rawptr, call: proc(data: rawptr)) -> base.Disposable {
	w := new_clone(Layout_Watch{context, data, call}, heap())
	DELIVER_IMMEDIATELY :: 4
	CFNotificationCenterAddObserver(CFNotificationCenterGetDistributedCenter(), w, proc "c" (_, observer, _, _, _: rawptr) {
		self := cast(^Layout_Watch)observer
		context = self.ctx
		self.call(self.data)
	}, kTISNotifySelectedKeyboardInputSourceChanged, nil, DELIVER_IMMEDIATELY)
	return base.to_disposable(w, proc(observer: rawptr) {
		CFNotificationCenterRemoveObserver(CFNotificationCenterGetDistributedCenter(), observer, kTISNotifySelectedKeyboardInputSourceChanged, nil)
		free(observer, heap())
	})
}
