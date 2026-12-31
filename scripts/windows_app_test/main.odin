// Drives the real app on a Windows desktop with real input, takes a picture after each step and looks at the files that must have changed.
// It presses keys in whatever has the focus: for a machine that nobody uses.
//
//   app_test.exe <Hypercode.exe> <folder for the pictures> [part]...
//
// Parts: look, edit, again, git, terminal, window, extension, close (default: all). Settings and files live in a new folder below the temporary one.
// Exit code: 0 = all passed, 1 = some failed, 2 = it could not start, 3 = it hung.
package windows_app_test

import "core:fmt"
import "core:os"
import "core:slice"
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
	VkKeyScanW :: proc(unit: u16) -> i16 ---
	ChangeDisplaySettingsW :: proc(mode: ^win.DEVMODEW, flags: u32) -> i32 ---
}

failed: int
exe, pictures, root, project, roaming: string
number: int
process: os.Process
window: win.HWND
parts: []string

check :: proc(name: string, ok: bool, detail := "") {
	if !ok do failed += 1
	fmt.printfln("%s  %s%s%s", "ok  " if ok else "FAIL", name, ": " if detail != "" else "", detail)
}
join :: proc(parts: ..string) -> string {return strings.concatenate(parts, context.temp_allocator)}
sleep :: proc(milliseconds: int) {time.sleep(time.Duration(milliseconds) * time.Millisecond)}
wants :: proc(part: string) -> bool {return len(parts) == 0 || slice.contains(parts, part)}

main :: proc() {
	base.win_crash_report_install()
	base.win_read_arguments()
	if len(os.args) < 3 {
		fmt.eprintln("usage: app_test <Hypercode.exe> <folder for the pictures> [part]...")
		os.exit(2)
	}
	parts = os.args[3:]
	thread.create_and_start(proc() {
		time.sleep(8 * time.Minute)
		fmt.eprintln("FAIL  hung")
		os.exit(3)
	})
	win.SetProcessDpiAwarenessContext(win.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)
	larger_screen()
	dark_mode(false)
	exe, _ = os.get_absolute_path(os.args[1], context.allocator)
	pictures, _ = os.get_absolute_path(os.args[2], context.allocator)
	_ = os.make_directory_all(pictures)
	prepare()

	if !start({project, join(project, "\\main.odin")}) do finish()
	sleep(4000)
	picture("start")
	check("the title names file and folder", strings.contains(title(), "main.odin") && strings.contains(title(), "project"), title())
	if wants("look") do part_look()
	if wants("edit") do part_edit()
	if wants("again") do part_again()
	if wants("git") do part_git()
	if wants("terminal") do part_terminal()
	if wants("window") do part_window()
	if wants("extension") do part_extension()
	if wants("close") do part_close()
	finish()
}

finish :: proc() -> ! {
	_ = os.process_kill(process)
	fmt.printfln("%d checks failed", failed)
	os.exit(1 if failed > 0 else 0)
}

// ---- The parts

// The system changes to dark while the app runs, and the menus.
part_look :: proc() {
	press("Alt+F")
	sleep(800)
	picture("menu_file")
	press("Escape")
	sleep(300)
	press("Escape")
	dark_mode(true)
	sleep(1500)
	picture("dark")
}

part_edit :: proc() {
	press("Ctrl+P")
	sleep(700)
	picture("quick_open")
	write("notes")
	sleep(1000)
	picture("quick_open_filtered")
	press("Enter")
	sleep(1500)
	check("quick open opens a file", strings.contains(title(), "notes.md"), title())
	press("Ctrl+End")
	press("Enter")
	write("Typed here: (a) [b] {c} \"d\" ")
	write_text("é漢😀")
	sleep(700)
	picture("typed")
	press("Ctrl+S")
	sleep(1500)
	text := read(join(project, "\\notes.md"))
	check("typing and saving", strings.contains(text, "Typed here: (a) [b] {c} \"d\" é漢😀"), fmt.tprintf("%q", text))
	check("line ends stay", strings.contains(text, "first line\r\nsecond line"))
	press("Ctrl+Shift+P")
	sleep(1000)
	picture("commands")
	press("Escape")
	press("Ctrl+F")
	sleep(300)
	write("line")
	sleep(700)
	picture("find")
	press("Escape")
	press("Ctrl+Shift+F")
	sleep(700)
	write("println")
	sleep(2500)
	picture("search")
	press("Ctrl+Shift+E")
	sleep(500)
}

// A second start hands its files to the first one. Paths in other letters lead to the same folder.
part_again :: proc() {
	again :: proc(path: string) -> bool {
		environment := app_environment()
		second, error := os.process_start({command = {exe, path}, env = environment, working_dir = root, stdout = os.stdout, stderr = os.stderr})
		if error != nil do return false
		state, wait_error := os.process_wait(second, 20 * time.Second)
		sleep(2000)
		return wait_error == nil && state.exited && state.exit_code == 0
	}
	windows :: proc() -> (count: int) {
		win.EnumWindows(proc "system" (hwnd: win.HWND, data: int) -> win.BOOL {
			name: [64]u16
			n := win.GetClassNameW(hwnd, &name[0], len(name))
			WANTED := [?]u16{'H', 'y', 'p', 'e', 'r', 'c', 'o', 'd', 'e', 'W', 'i', 'n', 'd', 'o', 'w'}
			if win.IsWindowVisible(hwnd) && n == len(WANTED) && ([^]u16)(&name[0])[len(WANTED) - 1] == 'w' && name[0] == 'H' && name[9] == 'W' do (^int)(uintptr(data))^ += 1
			return true
		}, int(uintptr(&count)))
		return
	}
	check("a second start ends at once", again(join(project, "\\SRC\\LIST.TS")))
	check("its file opens in the first window, with the name on the disk", strings.contains(title(), "list.ts"), title())
	check("the folder in other letters", again(strings.to_upper(project, context.temp_allocator)))
	check("is the window that is open", windows() == 1, fmt.tprint(windows()))
	picture("second_start")
	win.SetForegroundWindow(window)
	sleep(500)
}

part_git :: proc() {
	press("Ctrl+Shift+G")
	sleep(3000)
	picture("git")
}

part_terminal :: proc() {
	press("Ctrl+`")
	sleep(6000)
	write("Set-Content out.txt ('from ' + 'PowerShell')")
	press("Enter")
	sleep(1500)
	write("Get-ChildItem")
	press("Enter")
	sleep(1500)
	picture("terminal")
	text := read(join(project, "\\out.txt"))
	check("a PowerShell terminal", strings.contains(text, "from PowerShell"), fmt.tprintf("%q", text))
	write("Start-Sleep 100")
	press("Enter")
	sleep(1500)
	press("Ctrl+C")
	sleep(800)
	write("Set-Content after.txt interrupted")
	press("Enter")
	sleep(2000)
	picture("terminal_interrupted")
	check("Ctrl+C in the terminal", strings.contains(read(join(project, "\\after.txt")), "interrupted"))
	press("Ctrl+`")
	sleep(500)
}

part_window :: proc() {
	r: win.RECT
	win.GetClientRect(window, &r)
	scale := f32(win.GetDpiForWindow(window)) / 96
	corner: win.POINT
	win.ClientToScreen(window, &corner)
	right := corner.x + r.right
	button := win.POINT{right - i32(69 * scale), corner.y + i32(16 * scale)}
	hit := win.SendMessageW(window, win.WM_NCHITTEST, 0, int(u32(u16(button.x)) | u32(u16(button.y)) << 16))
	check("the maximise button is one for Windows", hit == win.HTMAXBUTTON, fmt.tprint(hit))
	move(button)
	sleep(1500)
	picture("snap_layouts")
	was := bool(win.IsZoomed(window))
	click(button)
	sleep(1200)
	picture("maximise_button")
	check("a click on it changes the size", bool(win.IsZoomed(window)) != was)
	win.GetClientRect(window, &r)
	corner = {}
	win.ClientToScreen(window, &corner)
	click({corner.x + r.right - i32(69 * scale), corner.y + i32(16 * scale)})
	sleep(1200)
	check("and back", bool(win.IsZoomed(window)) == was)
}

part_extension :: proc() {
	press("Ctrl+Shift+X")
	sleep(1500)
	write("PKief.material-icon-theme")
	sleep(6000)
	picture("extension_search")
	corner: win.POINT
	win.ClientToScreen(window, &corner)
	scale := f32(win.GetDpiForWindow(window)) / 96
	click({corner.x + i32(293 * scale), corner.y + i32(194 * scale)}) // "Install" of the first one
	sleep(3000)
	picture("extension_trust")
	press("Enter")
	sleep(12000)
	picture("extension_installed")
	names := ""
	entries, _ := os.read_all_directory_by_path(join(roaming, "\\Hypercode\\extensions"), context.temp_allocator)
	for e in entries do names = join(names, " ", e.name)
	check("the extension is installed", strings.contains(strings.to_lower(names, context.temp_allocator), "pkief.material-icon-theme"), names)
	press("Enter") // use the icons
	sleep(3000)
	press("Ctrl+Shift+E")
	sleep(1500)
	picture("extension_icons")
}

part_close :: proc() {
	press("Ctrl+P")
	sleep(500)
	write("notes")
	sleep(1000)
	press("Enter")
	sleep(1000)
	press("Ctrl+End")
	write("not saved")
	sleep(500)
	press("Alt+F4")
	sleep(1500)
	picture("close_unsaved")
	check("the app asks before it closes", running())
	before := read(join(project, "\\notes.md"))
	press("Escape")
	sleep(700)
	check("cancel keeps it open", running() && strings.contains(title(), "notes.md"), title())
	press("Alt+F4")
	sleep(1500)
	press("Tab") // "Don't Save"
	press("Enter")
	for _ in 0 ..< 100 {
		if !running() do break
		sleep(100)
	}
	code := exit_code()
	check("then it ends", code == 0, fmt.tprintf("%x", code))
	check("without saving", read(join(project, "\\notes.md")) == before && !strings.contains(before, "not saved"))
}

// ---- The app

prepare :: proc() {
	temporary := base.win_environment("RUNNER_TEMP")
	if temporary == "" do temporary = base.win_environment("TEMP")
	root = strings.clone(fmt.tprintf("%s\\hypercode_app_test_%d", temporary, time.now()._nsec / 1_000_000))
	project, roaming = strings.concatenate({root, "\\project"}), strings.concatenate({root, "\\roaming"})
	_ = os.make_directory_all(join(project, "\\src"))
	_ = os.make_directory_all(join(roaming, "\\Hypercode\\User"))
	put(join(roaming, "\\Hypercode\\User\\settings.json"), "{\n\t\"security.workspace.trust.enabled\": false\n}\n")
	put(join(project, "\\main.odin"), MAIN)
	put(join(project, "\\src\\list.ts"), "export function first<T>(list: T[]): T | undefined {\n\treturn list[0]; // may be missing\n}\n")
	put(join(project, "\\notes.md"), "# Notes\r\n\r\nfirst line\r\nsecond line\r\n")
	run :: proc(command: ..string) {
		state, _, stderr, error := os.process_exec({command = command, working_dir = project}, context.temp_allocator)
		if error != nil || state.exit_code != 0 do fmt.printfln("      %v: %v %s", command, error, string(stderr))
	}
	run("git", "init", "-q", "-b", "main")
	run("git", "config", "core.autocrlf", "false")
	run("git", "add", "-A")
	run("git", "-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "-m", "first")
	put(join(project, "\\src\\new.txt"), "a new file\n")
	put(join(project, "\\main.odin"), join(MAIN, "\n// changed\n"))
}

MAIN :: `package main

import "core:fmt"
import "core:strings"

// A small program to look at.
Point :: struct {
	x, y: f32,
	name: string,
}

main :: proc() {
	points := [?]Point{{1, 2, "first"}, {3.5, -4, "second"}}
	for p, i in points {
		if strings.has_prefix(p.name, "f") do continue
		fmt.println(i, p.name, p.x + p.y)
	}
}
`

app_environment :: proc() -> []string {
	environment := make([dynamic]string, context.temp_allocator)
	list, _ := os.environ(context.temp_allocator)
	for e in list do if !strings.has_prefix(strings.to_upper(e, context.temp_allocator), "APPDATA=") do append(&environment, e)
	append(&environment, join("APPDATA=", roaming))
	return environment[:]
}

start :: proc(arguments: []string) -> bool {
	command := make([dynamic]string, context.temp_allocator)
	append(&command, exe)
	append(&command, ..arguments)
	error: os.Error
	process, error = os.process_start({command = command[:], env = app_environment(), working_dir = root, stdout = os.stdout, stderr = os.stderr})
	if error != nil {
		check("the app starts", false, fmt.tprint(error))
		return false
	}
	for _ in 0 ..< 300 {
		sleep(100)
		if !running() do break
		window = win.FindWindowW("HypercodeWindow", nil)
		if window != nil && win.IsWindowVisible(window) do break
	}
	check("a window opens", window != nil && running())
	if window == nil do picture("no_window")
	// Another program may have the keyboard
	win.SetForegroundWindow(window)
	return window != nil
}

STILL_ACTIVE :: 259
running :: proc() -> bool {return exit_code() == STILL_ACTIVE}

exit_code :: proc() -> u32 {
	code := max(u32)
	win.GetExitCodeProcess(win.HANDLE(process.handle), &code)
	return code
}

title :: proc() -> string {
	units: [500]u16
	n := win.GetWindowTextW(window, &units[0], len(units))
	text, _ := win.utf16_to_utf8(units[:max(n, 0)], context.temp_allocator)
	return text
}

put :: proc(path, text: string) {if e := os.write_entire_file(path, transmute([]u8)text); e != nil do fmt.println("      cannot write", path, e)}
read :: proc(path: string) -> string {
	bytes, _ := os.read_entire_file(path, context.temp_allocator)
	return string(bytes)
}

// ---- Input

send :: proc(inputs: ..win.INPUT) {
	if int(win.SendInput(u32(len(inputs)), raw_data(inputs), size_of(win.INPUT))) != len(inputs) do fmt.println("      SendInput:", win.GetLastError())
	sleep(15)
}

key_input :: proc(code, scan: u16, flags: u32) -> (i: win.INPUT) {
	i.type = .KEYBOARD
	i.ki.wVk, i.ki.wScan, i.ki.dwFlags = code, scan, flags
	return
}

UP :: 2
UNICODE :: 4
EXTENDED :: 1

stroke :: proc(code: u16, modifiers: []u16) {
	flags: u32
	switch code {
	case win.VK_END, win.VK_HOME, win.VK_LEFT, win.VK_RIGHT, win.VK_UP, win.VK_DOWN, win.VK_DELETE: flags = EXTENDED
	}
	scan :: proc(code: u16) -> u16 {return u16(win.MapVirtualKeyW(u32(code), 0))}
	for m in modifiers do send(key_input(m, scan(m), 0))
	send(key_input(code, scan(code), flags))
	send(key_input(code, scan(code), flags | UP))
	#reverse for m in modifiers do send(key_input(m, scan(m), UP))
}

// "Ctrl+Shift+P"
press :: proc(keys: string) {
	expect_alive(keys)
	modifiers := make([dynamic]u16, context.temp_allocator)
	rest := keys
	for {
		at := strings.index_byte(rest, '+')
		if at <= 0 do break
		switch rest[:at] {
		case "Ctrl": append(&modifiers, win.VK_CONTROL)
		case "Shift": append(&modifiers, win.VK_SHIFT)
		case "Alt": append(&modifiers, win.VK_MENU)
		}
		rest = rest[at + 1:]
	}
	code: u16
	switch rest {
	case "Enter": code = win.VK_RETURN
	case "Escape": code = win.VK_ESCAPE
	case "End": code = win.VK_END
	case "Home": code = win.VK_HOME
	case "Tab": code = win.VK_TAB
	case "Down": code = win.VK_DOWN
	case "Delete": code = win.VK_DELETE
	case "F4": code = win.VK_F4
	case: code = u16(VkKeyScanW(u16(rest[0] | 0x20 if rest[0] >= 'A' && rest[0] <= 'Z' else rest[0])) & 0xFF)
	}
	stroke(code, modifiers[:])
}

// With the keys of the layout, as a person does.
write :: proc(text: string) {
	expect_alive(text)
	for c in text {
		found := VkKeyScanW(u16(c))
		modifiers := make([dynamic]u16, context.temp_allocator)
		if found & 0x100 != 0 do append(&modifiers, win.VK_SHIFT)
		if found & 0x200 != 0 do append(&modifiers, win.VK_CONTROL)
		if found & 0x400 != 0 do append(&modifiers, win.VK_MENU)
		stroke(u16(found & 0xFF), modifiers[:])
	}
}

// As the emoji panel does: characters without keys.
write_text :: proc(text: string) {
	units := make([]u16, len(text), context.temp_allocator)
	for u in units[:utf16.encode_string(units, text)] {
		send(key_input(0, u, UNICODE))
		send(key_input(0, u, UNICODE | UP))
	}
}

move :: proc(p: win.POINT) {
	// In steps: programs look for movement
	from: win.POINT
	win.GetCursorPos(&from)
	for i in i32(1) ..= 10 {
		win.SetCursorPos(from.x + (p.x - from.x) * i / 10, from.y + (p.y - from.y) * i / 10)
		sleep(15)
	}
}

click :: proc(p: win.POINT) {
	expect_alive("click")
	move(p)
	i: win.INPUT
	i.type = .MOUSE
	i.mi.dwFlags = win.MOUSEEVENTF_LEFTDOWN
	send(i)
	i.mi.dwFlags = win.MOUSEEVENTF_LEFTUP
	send(i)
}

expect_alive :: proc(before: string) {
	if !running() {
		picture("gone")
		check(fmt.tprintf("still running before %q", before), false)
		finish()
	}
	if win.GetForegroundWindow() != window do fmt.printfln("      before %q another window has the keyboard", before)
}

// ---- Pictures

dark_mode :: proc(on: bool) {
	light := u32(0 if on else 1)
	for name in ([?]string{"AppsUseLightTheme", "SystemUsesLightTheme"}) {
		win.RegSetKeyValueW(win.HKEY_CURRENT_USER, `Software\Microsoft\Windows\CurrentVersion\Themes\Personalize`, win.utf8_to_wstring(name), win.REG_DWORD, &light, size_of(light))
	}
	result: win.DWORD_PTR
	SMTO_ABORTIFHUNG :: 2
	win.SendMessageTimeoutW(win.HWND_BROADCAST, win.WM_SETTINGCHANGE, 0, transmute(int)rawptr(win.utf8_to_wstring("ImmersiveColorSet")), SMTO_ABORTIFHUNG, 1000, &result)
}

larger_screen :: proc() {
	mode := win.DEVMODEW{dmSize = size_of(win.DEVMODEW)}
	for i := u32(0); win.EnumDisplaySettingsW(nil, i, &mode); i += 1 {
		if mode.dmPelsWidth != 1600 || mode.dmPelsHeight != 900 do continue
		fmt.println("      screen 1600 x 900:", ChangeDisplaySettingsW(&mode, 0))
		sleep(1500)
		break
	}
}

picture :: proc(name: string) {
	number += 1
	w, h := int(win.GetSystemMetrics(win.SM_CXSCREEN)), int(win.GetSystemMetrics(win.SM_CYSCREEN))
	info := win.BITMAPINFO{bmiHeader = {biSize = size_of(win.BITMAPINFOHEADER), biWidth = i32(w), biHeight = -i32(h), biPlanes = 1, biBitCount = 32}}
	memory: rawptr
	bitmap := win.CreateDIBSection(nil, &info, win.DIB_RGB_COLORS, &memory, nil, 0)
	if bitmap == nil do return
	defer win.DeleteObject(win.HGDIOBJ(bitmap))
	screen := win.GetDC(nil)
	defer win.ReleaseDC(nil, screen)
	dc := win.CreateCompatibleDC(screen)
	defer win.DeleteDC(dc)
	before := win.SelectObject(dc, win.HGDIOBJ(bitmap))
	copied := win.BitBlt(dc, 0, 0, i32(w), i32(h), screen, 0, 0, win.SRCCOPY)
	win.SelectObject(dc, before)
	if !copied do return
	pixels := make([]u8, w * h * 4)
	defer delete(pixels)
	copy(pixels, ([^]u8)(memory)[:len(pixels)])
	for i := 0; i < len(pixels); i += 4 do pixels[i], pixels[i + 2], pixels[i + 3] = pixels[i + 2], pixels[i], 255
	png, ok := gfx.picture_encode_png(pixels, w, h, context.temp_allocator)
	path := fmt.tprintf("%s\\%02d_%s.png", pictures, number, name)
	if !ok || os.write_entire_file(path, png) != nil do fmt.println("      no picture", path)
}
