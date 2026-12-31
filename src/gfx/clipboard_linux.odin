// The clipboard of X11 and Wayland through SDL. The program that copied hands out the data when somebody pastes, so a copy is kept here for
// as long as the clipboard is ours.
package gfx

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:unicode/utf16"
import sdl "vendor:sdl3"

@(private = "file") MIME_PATHS :: "text/uri-list"
@(private = "file") MIME_GNOME :: "x-special/gnome-copied-files" // what Nautilus and its relatives read
@(private = "file") MIME_HTML :: "text/html"

@(private = "file")
Offer :: struct { mimes: [dynamic]cstring, data: [dynamic][]u8 }

@(private = "file")
find_text: string16

@(private)
utf8_of :: proc(text: string16, allocator := context.temp_allocator) -> string {
	out := make([]u8, len(text) * 3, allocator)
	return string(out[:utf16.decode_to_utf8(out, transmute([]u16)text)])
}

// file:///a%20b to /a b; "" for anything else. Files of other machines are left out.
@(private)
path_of_url :: proc(url: string, allocator := context.temp_allocator) -> string {
	if !strings.has_prefix(url, "file://") do return ""
	rest := url[len("file://"):]
	if strings.has_prefix(rest, "localhost/") do rest = rest[len("localhost"):]
	if !strings.has_prefix(rest, "/") do return ""
	out := make([dynamic]u8, 0, len(rest), allocator)
	hex :: proc(b: u8) -> int {
		switch b {
		case '0' ..= '9': return int(b - '0')
		case 'a' ..= 'f': return int(b - 'a') + 10
		case 'A' ..= 'F': return int(b - 'A') + 10
		}
		return -1
	}
	for i := 0; i < len(rest); i += 1 {
		if rest[i] == '%' && i + 2 < len(rest) {
			if high, low := hex(rest[i + 1]), hex(rest[i + 2]); high >= 0 && low >= 0 {
				if high | low == 0 do return "" // a zero ends a path for the system
				append(&out, u8(high << 4 | low))
				i += 2
				continue
			}
		}
		append(&out, rest[i])
	}
	return string(out[:])
}

@(private)
url_of_path :: proc(path: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "file://")
	for i in 0 ..< len(path) {
		switch path[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '/', '-', '_', '.', '~': strings.write_byte(&b, path[i])
		case: fmt.sbprintf(&b, "%%%02X", path[i])
		}
	}
	return strings.to_string(b)
}

@(private = "file")
offer_data :: proc "c" (userdata: rawptr, mime: cstring, size: ^uint) -> rawptr {
	offer := (^Offer)(userdata)
	for other, i in offer.mimes do if mime == other {
		size^ = len(offer.data[i])
		return raw_data(offer.data[i])
	}
	size^ = 0
	return nil
}

@(private = "file")
offer_free :: proc "c" (userdata: rawptr) {
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	offer := (^Offer)(userdata)
	for m in offer.mimes do delete(m)
	for d in offer.data do delete(d)
	delete(offer.mimes)
	delete(offer.data)
	free(offer)
}

@(private = "file")
offer_add :: proc(offer: ^Offer, data: []u8, mimes: ..string) {
	for mime in mimes {
		append(&offer.mimes, strings.clone_to_cstring(mime))
		append(&offer.data, slice.clone(data))
	}
}

// Replaces the clipboard with all given formats.
clipboard_write :: proc(content: Clipboard_Content) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	context.allocator = runtime.heap_allocator()
	app.clipboard_changes += 1
	offer := new(Offer)
	text := utf8_of(content.text)
	if len(content.paths) > 0 {
		list, gnome := strings.builder_make(context.temp_allocator), strings.builder_make(context.temp_allocator)
		strings.write_string(&gnome, "copy")
		for path in content.paths {
			url := url_of_path(path)
			fmt.sbprintf(&list, "%s\r\n", url)
			fmt.sbprintf(&gnome, "\n%s", url)
		}
		offer_add(offer, transmute([]u8)strings.to_string(list), MIME_PATHS)
		offer_add(offer, transmute([]u8)strings.to_string(gnome), MIME_GNOME)
		if text == "" do text = strings.join(content.paths, "\n", context.temp_allocator)
	}
	if text != "" do offer_add(offer, transmute([]u8)text, "text/plain;charset=utf-8", "text/plain", "UTF8_STRING", "STRING", "TEXT")
	if content.html != "" do offer_add(offer, transmute([]u8)content.html, MIME_HTML)
	for custom in content.custom do offer_add(offer, custom.data, custom.format)
	if len(offer.mimes) == 0 {
		offer_free(offer)
		sdl.ClearClipboardData()
		return
	}
	if !sdl.SetClipboardData(offer_data, offer_free, offer, raw_data(offer.mimes), len(offer.mimes)) {
		fmt.eprintln("gfx: the clipboard refused the data:", sdl.GetError())
	}
}

clipboard_write_text :: proc(text: string16) { clipboard_write({text = text}) }

clipboard_read_text :: proc(allocator := context.allocator) -> string16 {
	text := sdl.GetClipboardText()
	if text == nil do return {}
	defer sdl.free(text)
	return utf16_of(string(cstring(text)), allocator)
}

@(private = "file")
read :: proc(mime: string, allocator: mem.Allocator) -> []u8 {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	name := strings.clone_to_cstring(mime, context.temp_allocator)
	if !sdl.HasClipboardData(name) do return nil
	size: uint
	data := sdl.GetClipboardData(name, &size)
	if data == nil do return nil
	defer sdl.free(data)
	return slice.clone(([^]u8)(data)[:size], allocator)
}

clipboard_read_html :: proc(allocator := context.allocator) -> string {
	html := read(MIME_HTML, allocator)
	// Firefox writes UTF-16 with a mark
	if len(html) >= 2 && len(html) % 2 == 0 && html[0] == 0xFF && html[1] == 0xFE {
		defer delete(html, allocator)
		units := make([]u16, len(html) / 2 - 1, context.temp_allocator)
		for &u, i in units do u = u16(html[i * 2 + 2]) | u16(html[i * 2 + 3]) << 8
		return utf8_of(string16(units), allocator)
	}
	return string(html)
}

// Copied files. The caller owns the slice and the strings.
clipboard_read_paths :: proc(allocator := context.allocator) -> []string {
	list := string(read(MIME_PATHS, context.temp_allocator))
	paths := make([dynamic]string, allocator)
	for line in strings.split_lines_iterator(&list) {
		url := strings.trim_space(line)
		if url == "" || url[0] == '#' do continue
		if path := path_of_url(url, allocator); path != "" do append(&paths, path)
	}
	return paths[:]
}

// A Clipboard_Custom format; nil if absent.
clipboard_read_custom :: proc(format: string, allocator := context.allocator) -> []u8 { return read(format, allocator) }

// Changes whenever any application writes to the clipboard.
clipboard_change_count :: proc() -> int { return app.clipboard_changes }

// Only macOS shares the search text between applications; here it stays inside this one.
clipboard_read_find_text :: proc(allocator := context.allocator) -> string16 {
	return transmute(string16)slice.clone(transmute([]u16)find_text, allocator)
}
clipboard_write_find_text :: proc(text: string16) {
	context.allocator = app.ctx.allocator
	delete(find_text)
	find_text = transmute(string16)slice.clone(transmute([]u16)text)
}
