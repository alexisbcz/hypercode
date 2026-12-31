// Ported from vscode/src/vs/workbench/api/browser/mainThreadDocumentContentProviders.ts (MIT)
package wb_ext_host

import x "hc:ext_host"
import wb "hc:workbench"

@(private, rodata)
content_provider_methods := [?]x.Method {
	{"$registerTextContentProvider", proc(data: rawptr, call: ^x.Call) {
		s := (^Service)(data)
		handle := x.call_int(call, 0)
		s.files.sources[handle] = content_source_create(s, handle, x.call_text(call, 1), false)
	}},
	{"$unregisterTextContentProvider", proc(data: rawptr, call: ^x.Call) {
		_, c := delete_key(&(^Service)(data).files.sources, x.call_int(call, 0))
		if c != nil do content_source_free(c)
	}},
	// The new text comes along, but the document asks for it once more: it has one way to read
	{"$onVirtualDocumentChange", proc(data: rawptr, call: ^x.Call) {
		if uri, ok := x.uri_of(x.call_json(call, 0)); ok do wb.text_files_refresh_virtual(wb.editors_of((^Service)(data).w).files, uri)
	}},
}
