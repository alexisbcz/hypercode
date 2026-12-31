// Ported from vscode/src/vs/workbench/api/browser/mainThreadLogService.ts (MIT)
// The host writes its log files itself; what it sends here shows in the output of the extension host.
package wb_ext_host

import x "hc:ext_host"

@(private, rodata)
logger_methods := [?]x.Method {
	{"$log", log},
	{"$flush", proc(_: rawptr, _: ^x.Call) {}},
	{"$createLogger", proc(_: rawptr, _: ^x.Call) {}},
	{"$registerLogger", proc(_: rawptr, _: ^x.Call) {}},
	{"$deregisterLogger", proc(_: rawptr, _: ^x.Call) {}},
	{"$setVisibility", proc(_: rawptr, _: ^x.Call) {}},
}

@(private = "file")
log :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	for message in x.js_items(x.call_json(call, 1)) {
		pair := x.js_items(message)
		if len(pair) < 2 do continue
		level := int(pair[0].(f64) or_else 3)
		output_log(s, x.Log_Level(clamp(level, 0, int(max(x.Log_Level)))), pair[1].(string) or_else "")
	}
}
