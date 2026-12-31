// Self-test of the Windows backend of gfx: opens a window, draws every kind of command into it and into a picture, looks at the pixels, sends
// itself keys and clicks, and tries the clipboard. Needs a desktop session, but no graphics card.
//
//   odin run scripts/windows_gfx_test -collection:hc=src -- frame.png [window.png]
//
// frame.png gets the frame as gfx draws it, window.png what the compositor of Windows shows of the window. Prints a line for each check. Exit
// code: 0 = all passed, 1 = some failed, 2 = it could not start, 3 = it hung.
package windows_gfx_test

import "core:fmt"
import "core:os"
import "core:strings"
import win "core:sys/windows"
import "core:thread"
import "core:time"
import "core:unicode/utf16"
import "hc:base"
import "hc:gfx"

foreign import user32 "system:User32.lib"
@(default_calling_convention = "system")
foreign user32 {
	LoadKeyboardLayoutW :: proc(name: win.wstring, flags: u32) -> rawptr ---
	PrintWindow :: proc(window: win.HWND, dc: win.HDC, flags: u32) -> win.BOOL ---
}

WIDTH :: 640
HEIGHT :: 480
BACKGROUND :: gfx.Color{0.12, 0.12, 0.12, 1}

Test :: struct {
	failed:      int,
	window:      ^gfx.Window,
	hwnd:        win.HWND,
	texture:     gfx.Texture,
	step, wait:  int,
	appearance, resize, focus: int, // events
	frames:      int,
	key, code, unmodified: string, // of the last key-down
	text:        string,
	downs, ups, moves: int,
	wheel:       f32,
	posted:      bool,
	french:      bool,
}
test: Test
arguments: []string

check :: proc(name: string, ok: bool, detail := "", loc := #caller_location) {
	if !ok do test.failed += 1
	fmt.printfln("%s  %s%s%s", "ok  " if ok else "FAIL", name, ": " if detail != "" else "", detail)
}

main :: proc() {
	base.win_crash_report_install()
	base.win_read_arguments()
	arguments = os.args[1:]
	if len(arguments) == 0 {
		fmt.eprintln("usage: windows_gfx_test <frame.png> [window.png]")
		os.exit(2)
	}
	thread.create_and_start(proc() {
		time.sleep(90 * time.Second)
		fmt.eprintfln("FAIL  hung in step %d after %d frames", test.step, test.frames)
		os.exit(3)
	})
	gfx.app_post(nil, proc(_: rawptr) { test.posted = true })
	if !gfx.app_init() {
		fmt.eprintln("FAIL  gfx.app_init")
		os.exit(2)
	}
	name, software := gfx.renderer_name()
	fmt.printfln("renderer: %s%s", name, " (software)" if software else "")
	fmt.println("appearance:", gfx.app_appearance())

	check_text()
	check_pictures()
	make_texture()
	check_frame()
	check_clipboard()

	test.window = gfx.window_create({title = "gfx test", size = {WIDTH, HEIGHT}, min_size = {200, 150}, hidden_titlebar = true, on_event = on_event})
	test.hwnd = win.FindWindowW("HypercodeWindow", nil)
	check("window exists", test.hwnd != nil)
	size, scale := gfx.window_size(test.window)
	check("window size", abs(size.x - WIDTH) <= 1 && abs(size.y - HEIGHT) <= 1, fmt.tprint(size, "scale", scale))
	gfx.window_request_frame(test.window)
	gfx.app_run()

	fmt.printfln("%d frames, %d checks failed", test.frames, test.failed)
	os.exit(1 if test.failed > 0 else 0)
}

// ---- Without a window

check_text :: proc() {
	families := gfx.font_families(context.temp_allocator)
	check("font families", len(families) > 10, fmt.tprint(len(families)))
	for family in ([?]string{"Segoe UI", "Consolas", "Segoe UI Emoji"}) do fmt.printfln("      %s installed: %v", family, gfx.font_exists(family))
	check("unknown font", !gfx.font_exists("No Such Font 123"))
	mono := gfx.font_get({families = {"monospace"}, size = 14, weight = 400})
	metrics := gfx.font_metrics(mono)
	check("font metrics", metrics.ascent > 7 && metrics.ascent < 20 && metrics.descent > 1 && metrics.descent < 9 && metrics.x_height > 4, fmt.tprint(metrics))
	narrow, wide := gfx.shape(mono, utf16_of("iiii"), context.temp_allocator), gfx.shape(mono, utf16_of("WWWW"), context.temp_allocator)
	check("monospace advances", len(narrow.glyphs) == 4 && abs(narrow.width - wide.width) < 0.01 && narrow.width > 20, fmt.tprint(narrow.width, wide.width))
	bold := gfx.shape(gfx.font_get({families = {"system-ui"}, size = 14, weight = 700}), utf16_of("Hamburg"), context.temp_allocator)
	plain := gfx.shape(gfx.font_get({families = {"system-ui"}, size = 14, weight = 400}), utf16_of("Hamburg"), context.temp_allocator)
	check("bold is wider", bold.width > plain.width, fmt.tprint(plain.width, bold.width))
	for sample in ([?]string{"漢字かな", "שלום", "مرحبا", "देवनागरी", "👩‍👩‍👧", "🇫🇷", "e\u0301"}) {
		run := gfx.shape(mono, utf16_of(sample), context.temp_allocator)
		missing := 0
		for g in run.glyphs do if g.id == 0 do missing += 1
		check(fmt.tprintf("shapes %s", sample), len(run.glyphs) > 0 && run.width > 0, fmt.tprintf("%d glyphs, %d missing, %.2f wide", len(run.glyphs), missing, run.width))
	}
	empty := gfx.shape(mono, {}, context.temp_allocator)
	check("empty text", len(empty.glyphs) == 0 && empty.width == 0)
}

checker :: proc() -> []u8 { // 16 x 16: magenta and green squares, the last quarter half transparent
	pixels := make([]u8, 16 * 16 * 4, context.temp_allocator)
	for y in 0 ..< 16 do for x in 0 ..< 16 {
		p := pixels[(y * 16 + x) * 4:][:4]
		first := (x < 8) == (y < 8)
		p[0], p[1], p[2], p[3] = 255 if first else 0, 0 if first else 200, 255 if first else 0, 128 if x >= 8 && y >= 8 else 255
	}
	return pixels
}

check_pictures :: proc() {
	pixels := checker()
	png, encoded := gfx.picture_encode_png(pixels, 16, 16, context.temp_allocator)
	check("encode a PNG", encoded, fmt.tprint(len(png), "bytes"))
	back, decoded := gfx.picture_decode(png, 16, true, allocator = context.temp_allocator)
	same := decoded && back.width == 16 && back.height == 16
	if same do for v, i in back.pixels do if abs(int(v) - int(pixels[i])) > 1 do same = false
	check("decode it again", same)
	small, shrunk := gfx.picture_decode(png, 8, true, allocator = context.temp_allocator)
	check("decode it smaller", shrunk && small.width == 8 && small.height == 8 && small.natural_width == 16)
	_, broken := gfx.picture_decode(png[:len(png) / 4], 16, true, allocator = context.temp_allocator)
	_, garbage := gfx.picture_decode(pixels, 16, true, allocator = context.temp_allocator)
	check("refuse what is no picture", !garbage, fmt.tprint("a cut one decodes:", broken))
}

make_texture :: proc() {
	test.texture = gfx.texture_create(16, 16, checker())
	check("texture", test.texture != 0)
}

commands :: proc() -> []gfx.Command {
	c := make([dynamic]gfx.Command, context.temp_allocator)
	white := gfx.Color{0.9, 0.9, 0.9, 1}
	text :: proc(c: ^[dynamic]gfx.Command, desc: gfx.Font_Desc, s: string, at: gfx.Vec2, color: gfx.Color) {
		append(c, gfx.Cmd_Glyphs{at, gfx.shape(gfx.font_get(desc), utf16_of(s), context.temp_allocator).glyphs, color})
	}
	// First row: a plain, a rounded and a bordered box, a shadow, a gradient
	append(&c, gfx.Cmd_Rect{rect = {20, 20, 80, 60}, fill = {1, 0, 0, 1}})
	append(&c, gfx.Cmd_Rect{rect = {120, 20, 80, 60}, radii = {20, 20, 20, 20}, fill = {0, 0, 1, 1}})
	blue := gfx.Color{0.3, 0.6, 1, 1}
	append(&c, gfx.Cmd_Rect{rect = {220, 20, 80, 60}, radii = {8, 8, 8, 8}, fill = {0.2, 0.2, 0.2, 1}, border_widths = {4, 4, 4, 4}, border_colors = {blue, blue, blue, blue}})
	append(&c, gfx.Cmd_Shadow{rect = {330, 30, 70, 40}, radii = {6, 6, 6, 6}, offset = {0, 4}, blur = 16, color = {0, 0, 0, 1}})
	append(&c, gfx.Cmd_Rect{rect = {330, 30, 70, 40}, radii = {6, 6, 6, 6}, fill = white})
	stops := make([]gfx.Gradient_Stop, 3, context.temp_allocator)
	stops[0], stops[1], stops[2] = {0, {1, 0, 0, 1}}, {0.5, {0, 1, 0, 1}}, {1, {0, 0, 1, 1}}
	append(&c, gfx.Cmd_Gradient{rect = {430, 20, 180, 60}, from = {430, 0}, to = {610, 0}, stops = stops})
	// Second row: clips, transforms, opacity, a picture, a path
	append(&c, gfx.Cmd_Push_Clip{rect = {20, 100, 40, 60}}, gfx.Cmd_Rect{rect = {20, 100, 80, 60}, fill = {0, 1, 1, 1}}, gfx.Cmd_Pop_Clip{})
	append(&c, gfx.Cmd_Push_Clip{rect = {120, 100, 60, 60}, radii = {30, 30, 30, 30}}, gfx.Cmd_Rect{rect = {120, 100, 60, 60}, fill = {1, 1, 0, 1}}, gfx.Cmd_Pop_Clip{})
	append(&c, gfx.Cmd_Push_Transform{{0.7071, 0.7071, -0.7071, 0.7071, 260, 95}}, gfx.Cmd_Rect{rect = {0, 0, 48, 48}, fill = {1, 0.5, 0, 1}}, gfx.Cmd_Pop_Transform{})
	append(&c, gfx.Cmd_Push_Opacity{0.5}, gfx.Cmd_Rect{rect = {330, 100, 40, 60}, fill = {1, 1, 1, 1}}, gfx.Cmd_Rect{rect = {350, 100, 40, 60}, fill = {1, 1, 1, 1}}, gfx.Cmd_Pop_Opacity{})
	append(&c, gfx.Cmd_Image{rect = {430, 100, 64, 64}, uv = {0, 0, 1, 1}, texture = test.texture, tint = {1, 1, 1, 1}})
	points := make([]gfx.Vec2, 3, context.temp_allocator)
	points[0], points[1], points[2] = {520, 160}, {560, 100}, {600, 160}
	contours := make([]int, 1, context.temp_allocator)
	append(&c, gfx.Cmd_Path{points = points, contours = contours, color = {0.4, 1, 0.4, 1}})
	// Lines
	for style, i in gfx.Line_Style do append(&c, gfx.Cmd_Line{{20, 180 + f32(i) * 12}, {620, 180 + f32(i) * 12}, 2, white, style})
	// Text
	text(&c, {families = {"system-ui"}, size = 13, weight = 400}, "The quick brown fox jumps over the lazy dog. 0123456789", {20, 270}, white)
	text(&c, {families = {"system-ui"}, size = 13, weight = 700}, "The quick brown fox jumps over the lazy dog.", {20, 292}, white)
	text(&c, {families = {"system-ui"}, size = 13, weight = 400, style = .Italic}, "The quick brown fox jumps over the lazy dog.", {330, 292}, white)
	text(&c, {families = {"monospace"}, size = 14, weight = 400}, "main :: proc() { return a != b -> c }", {20, 316}, {0.6, 0.85, 1, 1})
	text(&c, {families = {"system-ui"}, size = 18, weight = 400}, "漢字 かな 한국어 Ελληνικά Кириллица שלום مرحبا देवनागरी", {20, 346}, white)
	text(&c, {families = {"system-ui"}, size = 40, weight = 400}, "😀🚀👩‍👩‍👧❤️", {20, 410}, white)
	text(&c, {families = {"system-ui"}, size = 40, weight = 300}, "Light Ág", {330, 410}, white)
	return c[:]
}

check_frame :: proc() {
	rgba, ok := gfx.renderer_capture(commands(), WIDTH, HEIGHT, 1, BACKGROUND, context.temp_allocator)
	check("draw into a picture", ok)
	if !ok do return
	save(arguments[0], rgba, WIDTH, HEIGHT)
	pixel :: proc(name: string, rgba: []u8, x, y: int, want: [3]int, tolerance := 3) {
		p := rgba[(y * WIDTH + x) * 4:][:4]
		good := p[3] == 255
		for k in 0 ..< 3 do if abs(int(p[k]) - want[k]) > tolerance do good = false
		check(name, good, "" if good else fmt.tprintf("at %d,%d there is %v, not %v", x, y, p, want))
	}
	BACK :: [3]int{31, 31, 31}
	pixel("background", rgba, 5, 5, BACK)
	pixel("rectangle", rgba, 60, 50, {255, 0, 0})
	pixel("its first pixel", rgba, 20, 20, {255, 0, 0})
	pixel("before it", rgba, 19, 20, BACK)
	pixel("rounded rectangle", rgba, 160, 50, {0, 0, 255})
	pixel("its corner", rgba, 121, 21, BACK)
	pixel("border", rgba, 222, 50, {77, 153, 255})
	pixel("inside of the border", rgba, 260, 50, {51, 51, 51})
	pixel("gradient, start", rgba, 432, 50, {252, 3, 0}, 8)
	pixel("gradient, middle", rgba, 520, 50, {0, 255, 0}, 8)
	pixel("gradient, end", rgba, 607, 50, {0, 6, 249}, 10)
	pixel("clip, inside", rgba, 40, 130, {0, 255, 255})
	pixel("clip, outside", rgba, 80, 130, BACK)
	pixel("round clip, inside", rgba, 150, 130, {255, 255, 0})
	pixel("round clip, outside", rgba, 122, 102, BACK)
	pixel("transform", rgba, 260, 129, {255, 128, 0})
	pixel("group opacity", rgba, 340, 130, {143, 143, 143})
	pixel("group opacity, overlap", rgba, 360, 130, {143, 143, 143})
	pixel("image", rgba, 440, 110, {255, 0, 255})
	pixel("image, second square", rgba, 480, 110, {0, 200, 0})
	pixel("image, transparent square", rgba, 480, 150, {143, 15, 143})
	pixel("path", rgba, 560, 140, {102, 255, 102})
	pixel("path, outside", rgba, 525, 110, BACK)
	pixel("solid line", rgba, 300, 180, {230, 230, 230})
	below := rgba[(78 * WIDTH + 365) * 4:][:4]
	check("shadow", below[0] < 25, fmt.tprint(below))

	lit :: proc(rgba: []u8, x0, y0, x1, y1: int) -> (count, colored: int) {
		for y in y0 ..< y1 do for x in x0 ..< x1 {
			p := rgba[(y * WIDTH + x) * 4:][:4]
			lo, hi := min(p[0], p[1], p[2]), max(p[0], p[1], p[2])
			if hi > 60 do count += 1
			if hi - lo > 60 do colored += 1
		}
		return
	}
	plain, plain_color := lit(rgba, 20, 258, 330, 274)
	bold, _ := lit(rgba, 20, 280, 325, 296)
	check("text", plain > 400 && plain_color == 0, fmt.tprint(plain, "pixels"))
	check("bold text", bold > 400, fmt.tprint(bold, "pixels"))
	_, emoji := lit(rgba, 20, 370, 220, 420)
	check("colour emoji", emoji > 500, fmt.tprint(emoji, "coloured pixels"))
}

check_clipboard :: proc() {
	content := "Clipboard \"Ä漢😀\"\r\nsecond line"
	custom := [1]gfx.Clipboard_Custom{{"hypercode-test", transmute([]u8)string("{\"a\":1}")}}
	paths := [2]string{"c:/windows/win.ini", "c:/windows/a b.txt"}
	before := gfx.clipboard_change_count()
	gfx.clipboard_write({text = utf16_of(content), html = "<b>Ä</b>", custom = custom[:], paths = paths[:]})
	check("clipboard count", gfx.clipboard_change_count() != before)
	check("clipboard text", utf8_of(gfx.clipboard_read_text(context.temp_allocator)) == content)
	check("clipboard HTML", gfx.clipboard_read_html(context.temp_allocator) == "<b>Ä</b>")
	check("clipboard format", string(gfx.clipboard_read_custom("hypercode-test", context.temp_allocator)) == "{\"a\":1}")
	check("clipboard, missing format", gfx.clipboard_read_custom("hypercode-other", context.temp_allocator) == nil)
	back := gfx.clipboard_read_paths(context.temp_allocator)
	check("clipboard files", len(back) == 2 && back[0] == paths[0] && back[1] == paths[1], fmt.tprint(back))
}

// ---- With a window

on_event :: proc(user: rawptr, w: ^gfx.Window, event: gfx.Event) -> bool {
	keep :: proc(to: ^string, s: string) {
		delete(to^)
		to^ = strings.clone(s)
	}
	#partial switch e in event {
	case gfx.Appearance_Event: test.appearance += 1
	case gfx.Focus_Event:      test.focus += 1
	case gfx.Resize_Event:
		if test.appearance == 0 do check("order of the first events", false)
		test.resize += 1
		gfx.window_request_frame(w)
	case gfx.Key_Event:
		if !e.down do break
		keep(&test.key, e.key)
		keep(&test.code, e.code)
		keep(&test.unmodified, e.key_unmodified)
	case gfx.Text_Event: keep(&test.text, utf8_of(e.text))
	case gfx.Mouse_Event:
		#partial switch e.kind {
		case .Down: test.downs += 1
		case .Up:   test.ups += 1
		case .Move: test.moves += 1
		}
	case gfx.Wheel_Event: test.wheel += e.delta.y
	case gfx.Frame_Event:
		test.frames += 1
		gfx.window_present(w, commands(), BACKGROUND)
		test.wait += 1
		if test.wait >= 20 { // time for messages between two steps
			test.wait = 0
			step()
		}
		gfx.window_request_frame(w)
	}
	return false
}

// One step does something, the next one looks at the result.
step :: proc() {
	SCAN_Q, SCAN_BRACKET :: 0x10, 0x1A
	key :: proc(code: win.WPARAM, scan: int) {
		win.PostMessageW(test.hwnd, win.WM_KEYDOWN, code, 1 | scan << 16)
		win.PostMessageW(test.hwnd, win.WM_KEYUP, code, 1 | scan << 16 | 0xC0000000)
	}
	point :: proc(x, y: int) -> int { return x | y << 16 }
	w := test.window
	defer test.step += 1
	switch test.step {
	case 0:
		check("first events", test.appearance == 1 && test.resize >= 1, fmt.tprintf("%d appearance, %d resize, %d focus", test.appearance, test.resize, test.focus))
		check("post before the start", test.posted)
		fmt.println("      focused:", gfx.window_is_focused(w), "state:", gfx.window_state(w), "frame:", gfx.window_frame(w))
		if len(arguments) > 1 do save_window(arguments[1])
		key('Q', SCAN_Q)
	case 1:
		check("key", test.code == "KeyQ" && test.key == "q" && test.unmodified == "q", fmt.tprintf("%q %q %q", test.code, test.key, test.unmodified))
		check("text of the key", test.text == "q", fmt.tprintf("%q", test.text))
		KLF_ACTIVATE :: 1
		if LoadKeyboardLayoutW("0000040C", KLF_ACTIVATE) == nil {
			fmt.println("      no French keyboard here")
			test.step += 2
			break
		}
		test.french = true
	case 2:
		key('A', SCAN_Q)
	case 3:
		check("French key", test.code == "KeyQ" && test.key == "a" && test.text == "a", fmt.tprintf("%q %q, text %q", test.code, test.key, test.text))
		key(win.VK_OEM_6, SCAN_BRACKET)
		key('E', 0x12)
	case 4:
		if test.french do check("dead key", test.code == "KeyE" && test.key == "ê" && test.text == "ê", fmt.tprintf("%q %q, text %q", test.code, test.key, test.text))
		win.PostMessageW(test.hwnd, win.WM_LBUTTONDOWN, 1, point(100, 100))
		win.PostMessageW(test.hwnd, win.WM_LBUTTONUP, 0, point(100, 100))
		win.PostMessageW(test.hwnd, win.WM_MOUSEWHEEL, win.WPARAM(0xFF880000), point(100, 100)) // one notch towards the user
	case 5:
		check("click", test.downs == 1 && test.ups == 1, fmt.tprint(test.downs, test.ups))
		check("wheel", test.wheel > 50, fmt.tprint(test.wheel))
		test.resize = 0
		gfx.window_toggle_maximized(w)
	case 6:
		size, _ := gfx.window_size(w)
		check("maximize", gfx.window_state(w).maximized && test.resize > 0, fmt.tprint(size))
		r: win.RECT
		win.GetClientRect(test.hwnd, &r)
		corner: win.POINT
		win.ClientToScreen(test.hwnd, &corner)
		check("a maximized window starts at the edge", corner.x == 0 && corner.y == 0, fmt.tprint(corner, r))
		gfx.window_toggle_maximized(w)
	case 7:
		size, _ := gfx.window_size(w)
		check("restore", !gfx.window_state(w).maximized && abs(size.x - WIDTH) <= 1 && abs(size.y - HEIGHT) <= 1, fmt.tprint(size))
		gfx.window_set_fullscreen(w, true)
	case 8:
		size, scale := gfx.window_size(w)
		check("full screen", gfx.window_state(w).fullscreen && abs(size.x * scale - f32(win.GetSystemMetrics(win.SM_CXSCREEN))) <= 1, fmt.tprint(size))
		gfx.window_set_fullscreen(w, false)
	case 9:
		size, _ := gfx.window_size(w)
		check("back from full screen", !gfx.window_state(w).fullscreen && abs(size.x - WIDTH) <= 1 && abs(size.y - HEIGHT) <= 1, fmt.tprint(size))
		f := gfx.window_frame(w)
		gfx.window_set_frame(w, {30, 40, f.w - 50, f.h - 30})
		g := gfx.window_frame(w)
		check("move", g == {30, 40, f.w - 50, f.h - 30}, fmt.tprint(f, g))
		check("hit test of the maximize button", hit_test_maximize() == win.HTMAXBUTTON)
		gfx.window_destroy(w) // from its own callback
		check("no window left", win.FindWindowW("HypercodeWindow", nil) == nil)
		gfx.app_quit()
	}
}

hit_test_maximize :: proc() -> int {
	size, scale := gfx.window_size(test.window)
	p := win.POINT{i32((size.x - 69) * scale), i32(20 * scale)}
	win.ClientToScreen(test.hwnd, &p)
	return win.SendMessageW(test.hwnd, win.WM_NCHITTEST, 0, int(u32(u16(p.x)) | u32(u16(p.y)) << 16))
}

// ---- Helpers

utf16_of :: proc(s: string) -> string16 {
	units := make([]u16, len(s), context.temp_allocator)
	return transmute(string16)units[:utf16.encode_string(units, s)]
}

utf8_of :: proc(s: string16) -> string {
	text, _ := win.utf16_to_utf8(transmute([]u16)s, context.temp_allocator)
	return text
}

save :: proc(path: string, rgba: []u8, w, h: int) {
	png, ok := gfx.picture_encode_png(rgba, w, h, context.temp_allocator)
	check(fmt.tprintf("save %s", path), ok && os.write_entire_file(path, png) == nil)
}

// What is on the screen, through the compositor.
save_window :: proc(path: string) {
	PW_CLIENTONLY, PW_RENDERFULLCONTENT :: 1, 2
	r: win.RECT
	win.GetClientRect(test.hwnd, &r)
	w, h := int(r.right), int(r.bottom)
	info := win.BITMAPINFO{bmiHeader = {biSize = size_of(win.BITMAPINFOHEADER), biWidth = i32(w), biHeight = -i32(h), biPlanes = 1, biBitCount = 32}}
	memory: rawptr
	bitmap := win.CreateDIBSection(nil, &info, win.DIB_RGB_COLORS, &memory, nil, 0)
	if bitmap == nil do return
	defer win.DeleteObject(win.HGDIOBJ(bitmap))
	dc := win.CreateCompatibleDC(nil)
	defer win.DeleteDC(dc)
	before := win.SelectObject(dc, win.HGDIOBJ(bitmap))
	printed := PrintWindow(test.hwnd, dc, PW_CLIENTONLY | PW_RENDERFULLCONTENT)
	win.SelectObject(dc, before)
	if !printed do return
	pixels := make([]u8, w * h * 4, context.temp_allocator)
	copy(pixels, ([^]u8)(memory)[:len(pixels)])
	for i := 0; i < len(pixels); i += 4 do pixels[i], pixels[i + 2], pixels[i + 3] = pixels[i + 2], pixels[i], 255
	save(path, pixels, w, h)
	x, y := w * 60 / WIDTH, h * 50 / HEIGHT
	p := pixels[(y * w + x) * 4:][:3]
	check("the window shows the frame", p[0] > 240 && p[1] < 15 && p[2] < 15, fmt.tprint(p))
}
