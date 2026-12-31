// Ported from vscode/src/vs/workbench/api/browser/mainThreadConsole.ts (MIT)
// What extensions write with `console`.
package wb_ext_host

import "core:strings"
import "hc:base"
import x "hc:ext_host"

@(private, rodata)
console_methods := [?]x.Method{{"$logExtensionHostMessage", log_message}}

@(private = "file")
log_message :: proc(data: rawptr, call: ^x.Call) {
	message := x.call_json(call, 0)
	level := x.Log_Level.Info
	switch x.js_text(message, "severity") {
	case "error": level = .Error
	case "warn": level = .Warning
	case "debug": level = .Debug
	}
	arguments := base.json_parse(x.js_text(message, "arguments"), allocator = context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	for a in x.js_items(arguments) {
		if x.js_text(a, "__$stack") != "" do continue
		if strings.builder_len(b) > 0 do strings.write_byte(&b, ' ')
		strings.write_string(&b, a.(string) or_else base.js_value_stringify(a, allocator = context.temp_allocator))
	}
	output_log((^Service)(data), level, strings.to_string(b))
}
