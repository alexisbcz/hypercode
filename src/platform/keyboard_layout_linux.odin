// Written for Hypercode in place of the native-keymap module (see
// vscode/src/vs/platform/keyboardLayout/electron-main/keyboardLayoutMainService.ts): the keyboard layout as SDL has read it from X11 or
// Wayland. SDL does not tell the name of the layout. Main thread, like all of SDL's keyboard.
package platform

import "base:runtime"
import "core:fmt"
import "core:hash"
import "hc:base"
import sdl "vendor:sdl3"

@(private = "file")
Physical_Key :: struct {
	key:       sdl.Scancode,
	scan_code: base.Scan_Code,
}

// The keys that type something, like gfx reports them. SDL's numbers are those of USB.
@(rodata, private = "file")
PHYSICAL_KEYS := [?]Physical_Key {
	{.A, .Key_A}, {.B, .Key_B}, {.C, .Key_C}, {.D, .Key_D}, {.E, .Key_E}, {.F, .Key_F}, {.G, .Key_G}, {.H, .Key_H}, {.I, .Key_I},
	{.J, .Key_J}, {.K, .Key_K}, {.L, .Key_L}, {.M, .Key_M}, {.N, .Key_N}, {.O, .Key_O}, {.P, .Key_P}, {.Q, .Key_Q}, {.R, .Key_R},
	{.S, .Key_S}, {.T, .Key_T}, {.U, .Key_U}, {.V, .Key_V}, {.W, .Key_W}, {.X, .Key_X}, {.Y, .Key_Y}, {.Z, .Key_Z},
	{._1, .Digit1}, {._2, .Digit2}, {._3, .Digit3}, {._4, .Digit4}, {._5, .Digit5}, {._6, .Digit6}, {._7, .Digit7}, {._8, .Digit8},
	{._9, .Digit9}, {._0, .Digit0}, {.MINUS, .Minus}, {.EQUALS, .Equal}, {.LEFTBRACKET, .Bracket_Left},
	{.RIGHTBRACKET, .Bracket_Right}, {.BACKSLASH, .Backslash}, {.SEMICOLON, .Semicolon}, {.APOSTROPHE, .Quote}, {.GRAVE, .Backquote},
	{.COMMA, .Comma}, {.PERIOD, .Period}, {.SLASH, .Slash}, {.SPACE, .Space}, {.NONUSBACKSLASH, .Intl_Backslash},
	{.INTERNATIONAL1, .Intl_Ro}, {.INTERNATIONAL3, .Intl_Yen},
}

// The current layout. ok is false when the system does not tell its characters; the US layout by key code is the fallback then.
@(private)
keyboard_layout_read :: proc() -> (layout: Keyboard_Layout, ok: bool) {
	if sdl.WasInit(sdl.INIT_VIDEO) == {} do return // before the first window
	translate :: proc(key: sdl.Scancode, modifiers: sdl.Keymod) -> u16 {
		// Not for an event: the options of SDL for those would put letters of a US layout into others
		code := u32(sdl.GetKeyFromScancode(key, modifiers, false))
		EXTENDED_OR_SCANCODE :: 1 << 29 | 1 << 30 // keys without a character
		if code & EXTENDED_OR_SCANCODE != 0 || code < 0x20 || code == 0x7F || code > 0xFFFF do return 0
		return u16(code)
	}
	is_us := true
	for key in PHYSICAL_KEYS {
		m := Key_Mapping {
			value             = translate(key.key, {}),
			with_shift        = translate(key.key, {.LSHIFT}),
			with_alt_gr       = translate(key.key, {.MODE}),
			with_shift_alt_gr = translate(key.key, {.LSHIFT, .MODE}),
			present           = true,
		}
		// SDL repeats a level that the layout does not have
		if m.with_alt_gr == m.value && m.with_shift_alt_gr == m.with_shift do m.with_alt_gr, m.with_shift_alt_gr = 0, 0
		if m.value != 0 do ok = true
		layout.mapping[key.scan_code] = m
	}
	if !ok do return {}, false
	for expected in ([?]struct {
			code:  base.Scan_Code,
			value: u16,
		}{{.Key_Q, 'q'}, {.Key_A, 'a'}, {.Key_Z, 'z'}, {.Key_M, 'm'}, {.Minus, '-'}, {.Semicolon, ';'}, {.Bracket_Left, '['}, {.Backquote, '`'}, {.Quote, '\''}}) {
		if layout.mapping[expected.code].value != expected.value do is_us = false
	}
	layout.is_us_standard = is_us
	if is_us {
		layout.id, layout.localized_name = fmt.aprint("us", allocator = heap()), fmt.aprint("English (US)", allocator = heap())
	} else {
		bytes := ([^]u8)(&layout.mapping)[:size_of(layout.mapping)]
		layout.id = fmt.aprintf("xkb-%08x", hash.fnv32a(bytes), allocator = heap())
		layout.localized_name = fmt.aprint("Keyboard layout of the system", allocator = heap())
	}
	return layout, true
}

@(private = "file")
Layout_Watch :: struct {
	ctx:  runtime.Context,
	data: rawptr,
	call: proc(data: rawptr),
}

// Calls back on the main thread when the user changes the layout. Works from before the first window on.
@(private)
keyboard_layout_watch :: proc(data: rawptr, call: proc(data: rawptr)) -> base.Disposable {
	w := new_clone(Layout_Watch{context, data, call}, heap())
	_ = sdl.AddEventWatch(on_event, w)
	return base.to_disposable(w, proc(observer: rawptr) {
		sdl.RemoveEventWatch(on_event, observer)
		free(observer, heap())
	})
}

// SDL raises these events on the main thread. The layout that it finds when it starts is not told as a change, so look again with the first
// window; nothing happens when the layout is the same.
@(private = "file")
on_event :: proc "c" (observer: rawptr, event: ^sdl.Event) -> bool {
	#partial switch event.type {
	case .KEYMAP_CHANGED, .KEYBOARD_ADDED, .WINDOW_SHOWN:
		self := cast(^Layout_Watch)observer
		context = self.ctx
		if sdl.IsMainThread() do self.call(self.data)
	}
	return true
}
