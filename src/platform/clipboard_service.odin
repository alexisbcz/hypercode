// Ported from vscode/src/vs/platform/clipboard/common/clipboardService.ts and browser/clipboardService.ts (MIT)
package platform

import "hc:base"
import "hc:gfx"

@(private = "file")
RESOURCES_FORMAT :: "application/vnd.code.resources"

@(private = "file")
IMAGE_FORMATS := [?]string{"public.png", "public.jpeg", "com.compuserve.gif", "public.tiff", "com.microsoft.bmp"}

// The system clipboard. Upstream keeps typed text, the find text and resources in memory because browsers cannot share them;
// here the find text and the resources are on the system pasteboards.
Clipboard_Service :: struct {
	text_by_type: base.Js_Map(string, string16), // interned keys, owned values
}

clipboard_service_create :: proc() -> ^Clipboard_Service {
	s := new(Clipboard_Service, heap())
	base.js_map_init(&s.text_by_type, heap())
	return s
}

clipboard_service_destroy :: proc(s: ^Clipboard_Service) {
	cursor: base.Js_Map_Cursor
	for _, text in base.js_map_next(&s.text_by_type, &cursor) do delete(transmute([]u16)text, heap())
	base.js_map_destroy(&s.text_by_type)
	free(s, heap())
}

// `type` names a private clipboard in memory, like upstream's 'selection'.
clipboard_service_write_text :: proc(s: ^Clipboard_Service, text: string16, type := "") {
	if type == "" {
		gfx.clipboard_write_text(text)
		return
	}
	copy_ := make([]u16, len(text), heap())
	copy(copy_, transmute([]u16)text)
	if old, ok := base.js_map_get(&s.text_by_type, type); ok do delete(transmute([]u16)old, heap())
	base.js_map_set(&s.text_by_type, intern(type), transmute(string16)copy_)
}

// Owned by the caller.
clipboard_service_read_text :: proc(s: ^Clipboard_Service, type := "", allocator := context.allocator) -> string16 {
	if type == "" do return gfx.clipboard_read_text(allocator)
	text := base.js_map_get(&s.text_by_type, type) or_else ""
	copy_ := make([]u16, len(text), allocator)
	copy(copy_, transmute([]u16)text)
	return transmute(string16)copy_
}

// Owned by the caller.
clipboard_service_read_find_text :: proc(s: ^Clipboard_Service, allocator := context.allocator) -> string16 {
	return gfx.clipboard_read_find_text(allocator)
}

clipboard_service_write_find_text :: proc(s: ^Clipboard_Service, text: string16) {
	gfx.clipboard_write_find_text(text)
}

// Files are also put on the clipboard as such, so that Finder can paste them. An empty list clears the clipboard.
clipboard_service_write_resources :: proc(s: ^Clipboard_Service, resources: []base.Uri) {
	list := base.js_array_create(context.temp_allocator)
	paths := make([dynamic]string, context.temp_allocator)
	for r in resources {
		append(&list.items, base.uri_to_string(r, allocator = context.temp_allocator))
		if r.scheme == base.SCHEMAS_FILE do append(&paths, base.uri_fs_path(r, context.temp_allocator))
	}
	if len(resources) == 0 {
		gfx.clipboard_write({})
		return
	}
	json := base.js_value_stringify(list, allocator = context.temp_allocator)
	gfx.clipboard_write({paths = paths[:], custom = {{RESOURCES_FORMAT, transmute([]u8)json}}})
}

// Ours, or files copied in Finder. Owned by the caller.
clipboard_service_read_resources :: proc(s: ^Clipboard_Service, allocator := context.allocator) -> []base.Uri {
	out := make([dynamic]base.Uri, allocator)
	if raw := gfx.clipboard_read_custom(RESOURCES_FORMAT, context.temp_allocator); raw != nil {
		parsed := base.json_parse(string(raw), allocator = context.temp_allocator)
		if list, is_array := parsed.(^base.Js_Array); is_array {
			for item in list.items do if text, is_text := item.(string); is_text {
				if uri, ok := base.uri_parse(text, allocator = allocator); ok do append(&out, uri)
			}
			return out[:]
		}
	}
	for path in gfx.clipboard_read_paths(context.temp_allocator) {
		if uri, ok := base.uri_file(path, allocator); ok do append(&out, uri)
	}
	return out[:]
}

clipboard_service_has_resources :: proc(s: ^Clipboard_Service) -> bool {
	return gfx.clipboard_read_custom(RESOURCES_FORMAT, context.temp_allocator) != nil || clipboard_service_has_native_files(s)
}

clipboard_service_has_native_files :: proc(s: ^Clipboard_Service) -> bool {
	return len(gfx.clipboard_read_paths(context.temp_allocator)) > 0
}

// An encoded image (PNG, JPEG, GIF, TIFF or BMP), or nil. Owned by the caller.
clipboard_service_read_image :: proc(s: ^Clipboard_Service, allocator := context.allocator) -> []u8 {
	for format in IMAGE_FORMATS do if data := gfx.clipboard_read_custom(format, allocator); data != nil do return data
	return nil
}

clipboard_service_write_image :: proc(s: ^Clipboard_Service, png: []u8) {
	gfx.clipboard_write({custom = {{"public.png", png}}})
}
