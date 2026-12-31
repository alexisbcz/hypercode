// Connects a document to a gfx window.
package dom

import "base:runtime"
import "core:os"
import "core:strings"
import "hc:base"
import "hc:gfx"

// Host services of a native window. `load_resource` reads file paths and file:// URLs; replace it to serve other schemes.
host_from_window :: proc(w: ^gfx.Window) -> Host {
	return {
		data = w,
		font_get = proc(data: rawptr, desc: gfx.Font_Desc) -> gfx.Font {return gfx.font_get(desc)},
		font_metrics = proc(data: rawptr, font: gfx.Font) -> gfx.Font_Metrics {return gfx.font_metrics(font)},
		shape = proc(data: rawptr, font: gfx.Font, text: string16, allocator := context.allocator) -> gfx.Glyph_Run {return gfx.shape(font, text, allocator)},
		run_destroy = proc(data: rawptr, run: ^gfx.Glyph_Run, allocator := context.allocator) {gfx.run_destroy(run, allocator)},
		font_register = proc(data: rawptr, family: string, bytes: []u8) -> bool {return gfx.font_register_data(bytes, family)},
		texture_create = proc(data: rawptr, w, h: int, rgba: []u8) -> gfx.Texture {return gfx.texture_create(w, h, rgba)},
		texture_update = proc(data: rawptr, t: gfx.Texture, x, y, w, h: int, rgba: []u8) {gfx.texture_update(t, x, y, w, h, rgba)},
		texture_destroy = proc(data: rawptr, t: gfx.Texture) {gfx.texture_destroy(t)},
		request_frame = proc(data: rawptr) {gfx.window_request_frame((^gfx.Window)(data))},
		present = proc(data: rawptr, commands: []gfx.Command, clear: gfx.Color) {gfx.window_present((^gfx.Window)(data), commands, clear)},
		set_cursor = proc(data: rawptr, cursor: gfx.Cursor) {gfx.window_set_cursor((^gfx.Window)(data), cursor)},
		set_ime_rect = proc(data: rawptr, rect: gfx.Rect) {gfx.window_set_ime_rect((^gfx.Window)(data), rect)},
		set_ime_enabled = proc(data: rawptr, enabled: bool) {gfx.window_set_ime_enabled((^gfx.Window)(data), enabled)},
		cancel_composition = proc(data: rawptr) {gfx.window_cancel_composition((^gfx.Window)(data))},
		clipboard_read = read_clipboard,
		clipboard_write = write_clipboard,
		start_drag = proc(data: rawptr, source: gfx.Drag_Source) -> bool {return gfx.window_start_drag((^gfx.Window)(data), source)},
		load_resource = read_file,
		window_scale = proc(data: rawptr) -> f64 {
			_, scale := gfx.window_size((^gfx.Window)(data))
			return f64(scale)
		},
		accessible_event = proc(data: rawptr, id: gfx.Accessible_Id, event: gfx.Accessible_Event) {gfx.window_accessible_event((^gfx.Window)(data), id, event)},
		accessible_gone = proc(data: rawptr, id: gfx.Accessible_Id) {gfx.window_accessible_gone((^gfx.Window)(data), id)},
		announce = proc(data: rawptr, text: string, assertive: bool) {gfx.window_announce((^gfx.Window)(data), text, assertive)},
		source_ended = proc(data: rawptr) {gfx.window_set_accessible_source((^gfx.Window)(data), {})},
	}
}

// A document that fills `w`. Forward every event of the window to document_handle_event.
document_create_for_window :: proc(w: ^gfx.Window, allocator := context.allocator) -> ^Document {
	size, scale := gfx.window_size(w)
	d := document_create(host_from_window(w), f64(size.x), f64(size.y), f64(scale), allocator)
	gfx.window_set_accessible_source(w, accessible_source(d))
	return d
}

@(private = "file")
read_clipboard :: proc(data: rawptr, format: string, allocator := context.allocator) -> []u8 {
	switch format {
	case "text/plain", "text":
		return transmute([]u8)base.utf16_to_string(gfx.clipboard_read_text(context.temp_allocator), allocator)
	case "text/html": return transmute([]u8)gfx.clipboard_read_html(allocator)
	case "text/x-file-paths":
		paths := gfx.clipboard_read_paths(context.temp_allocator)
		return transmute([]u8)strings.join(paths, "\n", allocator)
	}
	return gfx.clipboard_read_custom(format, allocator)
}

@(private = "file")
write_clipboard :: proc(data: rawptr, items: []Transfer_Item) {
	content: gfx.Clipboard_Content
	custom := make([dynamic]gfx.Clipboard_Custom, 0, len(items), context.temp_allocator)
	for it in items do switch it.format {
	case "text/plain", "text": content.text = base.string_to_utf16(string(it.data), context.temp_allocator)
	case "text/html": content.html = string(it.data)
	case "text/x-file-paths": content.paths = strings.split_lines(string(it.data), context.temp_allocator)
	case: append(&custom, gfx.Clipboard_Custom{it.format, it.data})
	}
	content.custom = custom[:]
	gfx.clipboard_write(content)
}

@(private = "file")
read_file :: proc(data: rawptr, url: string, allocator: runtime.Allocator) -> (bytes: []u8, ok: bool) {
	path := url // a plain path is taken as it is
	if strings.has_prefix(url, "file://") do path = base.uri_fs_path(base.uri_parse(url, allocator = context.temp_allocator), context.temp_allocator)
	contents, err := os.read_entire_file(path, allocator)
	return contents, err == nil
}
