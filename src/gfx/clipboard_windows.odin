// The clipboard, and the formats that it shares with drag and drop.
package gfx

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "hc:base"
import win "core:sys/windows"

// One format with its bytes, as they are in the memory that Windows wants.
@(private)
Format_Data :: struct { format: u16, bytes: []u8 }

@(private)
format_html :: proc() -> u16 {
	@(static) id: u32
	if id == 0 do id = win.RegisterClipboardFormatW("HTML Format")
	return u16(id)
}

@(private)
format_named :: proc(name: string) -> u16 { return u16(win.RegisterClipboardFormatW(wide(name))) }

// Terminated with a zero.
@(private = "file")
text_bytes :: proc(text: string16, allocator := context.temp_allocator) -> []u8 {
	units := make([]u16, len(text) + 1, allocator)
	copy(units, transmute([]u16)text)
	return slice.to_bytes(units)
}

// "HTML Format": UTF-8 with a header that has the byte offsets of its parts.
@(private = "file")
html_bytes :: proc(html: string) -> []u8 {
	HEADER :: "Version:0.9\r\nStartHTML:%010d\r\nEndHTML:%010d\r\nStartFragment:%010d\r\nEndFragment:%010d\r\n"
	BEFORE, AFTER :: "<html><body>\r\n<!--StartFragment-->", "<!--EndFragment-->\r\n</body></html>"
	size := len(fmt.tprintf(HEADER, 0, 0, 0, 0))
	start := size + len(BEFORE)
	end := start + len(html)
	header := fmt.tprintf(HEADER, size, end + len(AFTER), start, end)
	return transmute([]u8)strings.concatenate({header, BEFORE, html, AFTER, "\x00"}, context.temp_allocator)
}

@(private = "file")
html_fragment :: proc(bytes: []u8) -> string {
	text := string(bytes)
	offset :: proc(text, name: string) -> (int, bool) {
		at := strings.index(text, name)
		if at < 0 do return 0, false
		rest := text[at + len(name):]
		end := strings.index_any(rest, "\r\n")
		if end < 0 do return 0, false
		return strconv.parse_int(strings.trim_space(rest[:end]), 10)
	}
	start, has_start := offset(text, "StartFragment:")
	end, has_end := offset(text, "EndFragment:")
	if !has_start || !has_end || start < 0 || end > len(text) || start > end do return ""
	return text[start:end]
}

// CF_HDROP: a header and the paths, each with a zero, and one more zero.
@(private = "file")
path_bytes :: proc(paths: []string) -> []u8 {
	units := make([dynamic]u16, context.temp_allocator)
	for path in paths {
		native := win.utf8_to_utf16(base.win_native_path(path), context.temp_allocator)
		append(&units, ..native)
		append(&units, 0)
	}
	append(&units, 0)
	header := DROPFILES{files = size_of(DROPFILES), wide = true}
	out := make([]u8, size_of(DROPFILES) + len(units) * 2, context.temp_allocator)
	runtime.mem_copy(raw_data(out), &header, size_of(header))
	copy(out[size_of(DROPFILES):], slice.to_bytes(units[:]))
	return out
}

// All formats of the content; temp.
@(private)
content_formats :: proc(content: Clipboard_Content) -> []Format_Data {
	out := make([dynamic]Format_Data, context.temp_allocator)
	if len(content.text) > 0 do append(&out, Format_Data{CF_UNICODETEXT, text_bytes(content.text)})
	if content.html != "" do append(&out, Format_Data{format_html(), html_bytes(content.html)})
	if len(content.paths) > 0 do append(&out, Format_Data{CF_HDROP, path_bytes(content.paths)})
	for c in content.custom do append(&out, Format_Data{format_named(c.format), c.data})
	return out[:]
}

// Movable memory with a copy of the bytes; nil if there is none.
@(private)
global_copy :: proc(bytes: []u8) -> rawptr {
	GMEM_MOVEABLE :: 0x2
	memory := win.GlobalAlloc(GMEM_MOVEABLE, uint(max(len(bytes), 1)))
	if memory == nil do return nil
	to := win.GlobalLock(win.HGLOBAL(memory))
	if to == nil {
		win.GlobalFree(memory)
		return nil
	}
	runtime.mem_copy(to, raw_data(bytes), len(bytes))
	win.GlobalUnlock(win.HGLOBAL(memory))
	return memory
}

// The memory rounds sizes up, so there may be a few bytes more than were written.
@(private)
global_bytes :: proc(memory: rawptr, allocator := context.temp_allocator) -> []u8 {
	if memory == nil do return nil
	from := win.GlobalLock(win.HGLOBAL(memory))
	if from == nil do return nil
	defer win.GlobalUnlock(win.HGLOBAL(memory))
	return slice.clone(([^]u8)(from)[:win.GlobalSize(memory)], allocator)
}

@(private)
text_of_bytes :: proc(bytes: []u8, allocator := context.temp_allocator) -> string16 {
	units := ([^]u16)(raw_data(bytes))[:len(bytes) / 2]
	length := 0
	for length < len(units) && units[length] != 0 do length += 1
	return transmute(string16)slice.clone(units[:length], allocator)
}

// From the bytes of CF_HDROP, which may come from any program. The caller owns the slice and the strings.
@(private)
paths_of_bytes :: proc(bytes: []u8, allocator := context.temp_allocator) -> []string {
	header: DROPFILES
	if len(bytes) < size_of(header) do return nil
	runtime.mem_copy(&header, raw_data(bytes), size_of(header))
	if !header.wide || int(header.files) > len(bytes) || header.files % 2 != 0 do return nil
	rest := bytes[header.files:]
	units := ([^]u16)(raw_data(rest))[:len(rest) / 2]
	out := make([dynamic]string, allocator)
	for start := 0; start < len(units) && units[start] != 0; {
		end := start
		for end < len(units) && units[end] != 0 do end += 1
		append(&out, base.win_from_wide(units[start:end], allocator))
		start = end + 1
	}
	return out[:]
}

// ---- The clipboard itself

// Another program may have it open for a moment.
@(private = "file")
open :: proc() -> bool {
	for attempt in 0 ..< 10 {
		if win.OpenClipboard(app.hub) do return true
		if attempt < 9 do win.Sleep(5)
	}
	return false
}

@(private = "file")
read :: proc(format: u16) -> []u8 { // temp
	if format == 0 || !win.IsClipboardFormatAvailable(u32(format)) || !open() do return nil
	defer win.CloseClipboard()
	return global_bytes(rawptr(win.GetClipboardData(u32(format))))
}

// Replaces the clipboard with all given formats.
clipboard_write :: proc(content: Clipboard_Content) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	formats := content_formats(content)
	if !open() do return
	defer win.CloseClipboard()
	win.EmptyClipboard()
	for f in formats {
		memory := global_copy(f.bytes)
		if f.format == 0 || memory == nil || win.SetClipboardData(u32(f.format), win.HANDLE(memory)) == nil do win.GlobalFree(memory)
	}
}

clipboard_write_text :: proc(text: string16) { clipboard_write({text = text}) }

clipboard_read_text :: proc(allocator := context.allocator) -> string16 {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	return text_of_bytes(read(CF_UNICODETEXT), allocator)
}

clipboard_read_html :: proc(allocator := context.allocator) -> string {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	return strings.clone(html_fragment(read(format_html())), allocator)
}

// Copied files. The caller owns the slice and the strings.
clipboard_read_paths :: proc(allocator := context.allocator) -> []string {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	return paths_of_bytes(read(CF_HDROP), allocator)
}

// A Clipboard_Custom format; nil if absent.
clipboard_read_custom :: proc(format: string, allocator := context.allocator) -> []u8 {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	bytes := read(format_named(format))
	if bytes == nil do return nil
	// Windows rounds the size up and fills with zeros, which no text ends with
	for len(bytes) > 0 && bytes[len(bytes) - 1] == 0 do bytes = bytes[:len(bytes) - 1]
	return slice.clone(bytes, allocator)
}

// Changes whenever any application writes to the clipboard.
clipboard_change_count :: proc() -> int { return int(win.GetClipboardSequenceNumber()) }

// Windows has no search text that applications share: it is shared between the windows of this process.
@(private = "file")
find_text: string16

clipboard_read_find_text :: proc(allocator := context.allocator) -> string16 {
	return transmute(string16)slice.clone(transmute([]u16)find_text, allocator)
}
clipboard_write_find_text :: proc(text: string16) {
	delete(find_text, app.ctx.allocator)
	find_text = transmute(string16)slice.clone(transmute([]u16)text, app.ctx.allocator)
}
