// Ported from vscode/src/vs/editor/browser/dataTransfer.ts (MIT)
package editor_browser

import "base:runtime"
import "core:os"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import "hc:platform"

// The system clipboard cannot list its formats, so these are asked for.
@(private = "file")
CLIPBOARD_FORMATS := [?]string{base.MIMES_TEXT, base.MIMES_HTML, base.MIMES_URI_LIST, CLIPBOARD_METADATA_FORMAT, ui.DATA_TRANSFERS_INTERNAL_URI_LIST}

@(private = "file")
FILE_PATHS_FORMAT :: "text/x-file-paths" // how dom passes files on, no format of its own

@(private = "file")
INTERNAL_DND_MIME_TYPES := [?]string {
	platform.CODE_DATA_TRANSFER_EDITORS,
	platform.CODE_DATA_TRANSFER_FILES,
	ui.DATA_TRANSFERS_RESOURCES,
	ui.DATA_TRANSFERS_INTERNAL_URI_LIST,
}

// Copies everything, so the result outlives the event. Free it with base.vs_data_transfer_destroy.
to_vs_data_transfer :: proc(data_transfer: ^dom.Data_Transfer, allocator := context.allocator) -> (out: base.VS_Data_Transfer) {
	base.vs_data_transfer_init(&out, allocator)
	for item in data_transfer.items do if item.format != FILE_PATHS_FORMAT {
		base.vs_data_transfer_append(&out, item.format, base.create_string_data_transfer_item(string(item.data), allocator = allocator))
	}
	if data_transfer.clipboard {
		for format in CLIPBOARD_FORMATS {
			if base.vs_data_transfer_has(&out, format) do continue
			if text := dom.transfer_get_data(data_transfer, format); text != "" {
				base.vs_data_transfer_append(&out, format, base.create_string_data_transfer_item(text, allocator = allocator))
			}
		}
	}
	for path in dom.transfer_files(data_transfer) {
		base.vs_data_transfer_append(&out, mime_type_of_file(path), create_file_item(path, allocator))
	}
	return
}

@(private = "file")
create_file_item :: proc(path: string, allocator: runtime.Allocator) -> ^base.Data_Transfer_Item {
	heap := runtime.heap_allocator()
	uri: Maybe(base.Uri)
	if u, ok := base.uri_file(path, context.temp_allocator); ok do uri = u
	owned := new(string, heap)
	owned^ = strings.clone(path, heap)
	free_path :: proc(data: rawptr) {
		path := cast(^string)data
		delete(path^, runtime.heap_allocator())
		free(path, runtime.heap_allocator())
	}
	return base.create_file_data_transfer_item(base.path_basename(path), uri, owned, proc(data: rawptr) -> ^base.Promise([]u8) {
		heap := runtime.heap_allocator()
		copy := new(string, heap) // the item may go away first
		copy^ = strings.clone((cast(^string)data)^, heap)
		return base.promise_from_job(copy, proc(data: rawptr, _: ^base.Job) -> ([]u8, base.Error) {
			path := (cast(^string)data)^
			bytes, err := os.read_entire_file(path, runtime.heap_allocator())
			if err != nil do return nil, base.error_format(.Error, "Unable to read file '%s'", path, allocator = runtime.heap_allocator())
			return bytes, nil
		}, free_path, nil, proc(bytes: []u8) {delete(bytes, runtime.heap_allocator())})
	}, destroy_data = free_path, allocator = allocator)
}

// `File.type`: what a browser derives from the extension; "" if it is unknown.
@(private = "file")
mime_type_of_file :: proc(path: string) -> string {
	switch strings.to_lower(base.path_extname(path), context.temp_allocator) {
	case ".png": return "image/png"
	case ".jpg", ".jpeg", ".jpe": return "image/jpeg"
	case ".gif": return "image/gif"
	case ".webp": return "image/webp"
	case ".svg": return "image/svg+xml"
	case ".bmp": return "image/bmp"
	case ".ico": return "image/x-icon"
	case ".avif": return "image/avif"
	case ".tif", ".tiff": return "image/tiff"
	case ".mp4", ".m4v": return "video/mp4"
	case ".webm": return "video/webm"
	case ".mov": return "video/quicktime"
	case ".mp3": return "audio/mpeg"
	case ".wav": return "audio/wav"
	case ".ogg", ".oga": return "audio/ogg"
	case ".pdf": return "application/pdf"
	case ".zip": return "application/zip"
	case ".json": return "application/json"
	case ".txt", ".text", ".log": return base.MIMES_TEXT
	case ".md", ".markdown": return base.MIMES_MARKDOWN
	case ".html", ".htm": return base.MIMES_HTML
	case ".css": return "text/css"
	case ".csv": return "text/csv"
	case ".js", ".mjs": return "text/javascript"
	case ".xml": return "text/xml"
	}
	return ""
}

// What providers may see: the internal types are gone, and `text/uri-list` names the dragged resources.
to_external_vs_data_transfer :: proc(source: ^dom.Data_Transfer, overwrite_uri_list := false, allocator := context.allocator) -> base.VS_Data_Transfer {
	out := to_vs_data_transfer(source, allocator)

	// Try to expose the internal uri-list type as the standard type
	if uri_list := base.vs_data_transfer_get(&out, ui.DATA_TRANSFERS_INTERNAL_URI_LIST); uri_list != nil {
		text := uri_list.value.? or_else ""
		base.vs_data_transfer_replace(&out, base.MIMES_URI_LIST, base.create_string_data_transfer_item(text, allocator = allocator))
	} else if overwrite_uri_list || !base.vs_data_transfer_has(&out, base.MIMES_URI_LIST) {
		// Otherwise, fallback to adding dragged resources to the uri list
		uris := make([dynamic]base.Uri, context.temp_allocator)
		for path in dom.transfer_files(source) {
			if uri, ok := base.uri_file(path, context.temp_allocator); ok do append(&uris, uri)
		}
		if len(uris) > 0 {
			text := base.uri_list_create(uris[:], context.temp_allocator)
			base.vs_data_transfer_replace(&out, base.MIMES_URI_LIST, base.create_string_data_transfer_item(text, allocator = allocator))
		}
	}

	for internal in INTERNAL_DND_MIME_TYPES do base.vs_data_transfer_delete(&out, internal)
	return out
}
