// Ported from vscode/src/vs/workbench/api/browser/mainThreadClipboard.ts (MIT)
package wb_ext_host

import x "hc:ext_host"
import "hc:platform"

@(private, rodata)
clipboard_methods := [?]x.Method {
	{"$readText", proc(data: rawptr, call: ^x.Call) {
		text := platform.clipboard_service_read_text((^Service)(data).w.services.clipboard, allocator = context.temp_allocator)
		x.call_reply(call, x.rpc_json(utf8(text)))
	}},
	{"$writeText", proc(data: rawptr, call: ^x.Call) {platform.clipboard_service_write_text((^Service)(data).w.services.clipboard, utf16(x.call_text(call, 0)))}},
}
