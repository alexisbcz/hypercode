// Written for Hypercode in place of the native-keymap module (see
// vscode/src/vs/platform/keyboardLayout/electron-main/keyboardLayoutMainService.ts): the keyboard layout of the current input language.
package platform

import "base:runtime"
import "core:strings"
import win "core:sys/windows"
import "hc:base"

foreign import layout_user32 "system:User32.lib"
@(private = "file", default_calling_convention = "system")
foreign layout_user32 {
	GetKeyboardLayout :: proc(thread: u32) -> rawptr ---
	GetKeyboardLayoutNameW :: proc(name: [^]u16) -> win.BOOL ---
	MapVirtualKeyExW :: proc(code, map_type: u32, layout: rawptr) -> u32 ---
	ToUnicodeEx :: proc(virtual_key, scan_code: u32, state: [^]u8, out: [^]u16, out_len: i32, flags: u32, layout: rawptr) -> i32 ---
}

@(private = "file")
Physical_Key :: struct {
	system: u32, // scan code of set 1
	code:   base.Scan_Code,
}

// The keys that type something, like gfx reports them.
@(rodata, private = "file")
PHYSICAL_KEYS := [?]Physical_Key{
	{0x02, .Digit1}, {0x03, .Digit2}, {0x04, .Digit3}, {0x05, .Digit4}, {0x06, .Digit5}, {0x07, .Digit6}, {0x08, .Digit7}, {0x09, .Digit8},
	{0x0A, .Digit9}, {0x0B, .Digit0}, {0x0C, .Minus}, {0x0D, .Equal}, {0x10, .Key_Q}, {0x11, .Key_W}, {0x12, .Key_E}, {0x13, .Key_R},
	{0x14, .Key_T}, {0x15, .Key_Y}, {0x16, .Key_U}, {0x17, .Key_I}, {0x18, .Key_O}, {0x19, .Key_P}, {0x1A, .Bracket_Left},
	{0x1B, .Bracket_Right}, {0x1E, .Key_A}, {0x1F, .Key_S}, {0x20, .Key_D}, {0x21, .Key_F}, {0x22, .Key_G}, {0x23, .Key_H}, {0x24, .Key_J},
	{0x25, .Key_K}, {0x26, .Key_L}, {0x27, .Semicolon}, {0x28, .Quote}, {0x29, .Backquote}, {0x2B, .Backslash}, {0x2C, .Key_Z}, {0x2D, .Key_X},
	{0x2E, .Key_C}, {0x2F, .Key_V}, {0x30, .Key_B}, {0x31, .Key_N}, {0x32, .Key_M}, {0x33, .Comma}, {0x34, .Period}, {0x35, .Slash},
	{0x39, .Space}, {0x56, .Intl_Backslash}, {0x73, .Intl_Ro}, {0x7D, .Intl_Yen},
}

@(private = "file")
translate :: proc(layout: rawptr, key, scan_code: u32, shift, alt_gr: bool) -> u16 {
	VK_SHIFT, VK_CONTROL, VK_MENU :: 0x10, 0x11, 0x12
	KEEP_STATE :: 0x4 // dead keys that the user has begun stay as they are (Windows 10 1607)
	state: [256]u8
	if shift do state[VK_SHIFT] = 0x80
	if alt_gr do state[VK_CONTROL], state[VK_MENU] = 0x80, 0x80
	units: [8]u16
	n := ToUnicodeEx(key, scan_code, &state[0], &units[0], len(units), KEEP_STATE, layout)
	// Negative: a dead key, and the accent that it stands for
	if n == 0 || units[0] < 0x20 || units[0] == 0x7F do return 0
	return units[0]
}

// The current layout. ok is false when the system does not tell its characters; the US layout by key code is the fallback then.
@(private)
keyboard_layout_read :: proc() -> (layout: Keyboard_Layout, ok: bool) {
	handle := GetKeyboardLayout(0)
	name: [16]u16
	if GetKeyboardLayoutNameW(&name[0]) {
		n := 0
		for n < len(name) && name[n] != 0 do n += 1
		layout.id, _ = win.utf16_to_utf8(name[:n], heap())
		layout.localized_name = layout_text(layout.id)
		layout.is_us_standard = layout.id == "00000409"
	}
	if handle == nil do return layout, false
	SCAN_CODE_TO_KEY :: 3
	any := false
	for key in PHYSICAL_KEYS {
		virtual_key := MapVirtualKeyExW(key.system, SCAN_CODE_TO_KEY, handle)
		if virtual_key == 0 do continue // not on this keyboard
		layout.mapping[key.code] = {
			value             = translate(handle, virtual_key, key.system, false, false),
			with_shift        = translate(handle, virtual_key, key.system, true, false),
			with_alt_gr       = translate(handle, virtual_key, key.system, false, true),
			with_shift_alt_gr = translate(handle, virtual_key, key.system, true, true),
			present           = true,
		}
		any ||= layout.mapping[key.code].value != 0
	}
	return layout, any
}

// The name of a layout such as "00000409" for people.
@(private = "file")
layout_text :: proc(id: string) -> string {
	STRING_VALUE :: 0x2
	LOCAL_MACHINE := win.HKEY(~uintptr(0x7FFFFFFD)) // 0x80000002 as a negative number
	key := win.utf8_to_wstring(strings.concatenate({`SYSTEM\CurrentControlSet\Control\Keyboard Layouts\`, id}, context.temp_allocator), context.temp_allocator)
	buffer: [128]u16
	size := u32(size_of(buffer))
	if win.RegGetValueW(LOCAL_MACHINE, key, win.L("Layout Text"), STRING_VALUE, nil, &buffer[0], &size) != 0 do return strings.clone(id, heap())
	n := 0
	for n < len(buffer) && buffer[n] != 0 do n += 1
	text, _ := win.utf16_to_utf8(buffer[:n], heap())
	return text
}

@(private = "file")
Layout_Watch :: struct {
	ctx:    runtime.Context,
	data:   rawptr,
	call:   proc(data: rawptr), // nil after the end
	refs:   int, // the owner and the messages under way
	layout: rawptr, // the last one that was seen
	hook:   win.HHOOK,
	next:   ^Layout_Watch,
}

// Of the main thread
@(private = "file")
layout_watches: ^Layout_Watch

// Calls back on the main thread when the user changes the input language. A window of this thread gets a message then; the hook sees it.
@(private)
keyboard_layout_watch :: proc(data: rawptr, call: proc(data: rawptr)) -> base.Disposable {
	CALL_WINDOW_PROC :: 4
	w := new_clone(Layout_Watch{ctx = context, data = data, call = call, refs = 1, layout = GetKeyboardLayout(0), next = layout_watches}, heap())
	layout_watches = w
	w.hook = win.SetWindowsHookExW(CALL_WINDOW_PROC, on_sent_message, nil, win.GetCurrentThreadId())
	return base.to_disposable(w, proc(data: rawptr) {
		w := cast(^Layout_Watch)data
		if w.hook != nil do win.UnhookWindowsHookEx(w.hook)
		for at := &layout_watches; at^ != nil; at = &at^.next do if at^ == w {
			at^ = w.next
			break
		}
		w.call = nil
		layout_watch_release(w)
	})
}

@(private = "file")
layout_watch_release :: proc(w: ^Layout_Watch) {
	w.refs -= 1
	if w.refs == 0 do free(w, heap())
}

@(private = "file")
on_sent_message :: proc "system" (code: i32, wparam: win.WPARAM, lparam: win.LPARAM) -> win.LRESULT {
	Sent_Message :: struct { // CWPSTRUCT
		lparam:  win.LPARAM,
		wparam:  win.WPARAM,
		message: u32,
		window:  win.HWND,
	}
	INPUT_LANGUAGE_CHANGE :: 0x0051
	if code >= 0 && (cast(^Sent_Message)uintptr(lparam)).message == INPUT_LANGUAGE_CHANGE {
		for w := layout_watches; w != nil; w = w.next {
			context = w.ctx
			now := GetKeyboardLayout(0)
			if now == w.layout do continue
			w.layout = now
			w.refs += 1
			// Later: the window is in the middle of its message
			base.main_queue_post(w, proc(data: rawptr) {
				w := cast(^Layout_Watch)data
				if w.call != nil do w.call(w.data)
				layout_watch_release(w)
			})
		}
	}
	return win.CallNextHookEx(nil, code, wparam, lparam)
}
