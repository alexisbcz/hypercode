// Ported from vscode/src/vs/workbench/api/browser/mainThreadTelemetry.ts (MIT)
// Hypercode has no telemetry: the host is told so, and whatever comes is dropped unread.
package wb_ext_host

import x "hc:ext_host"

@(private, rodata)
telemetry_methods := [?]x.Method {
	{"$publicLog", proc(_: rawptr, _: ^x.Call) {}},
	{"$publicLog2", proc(_: rawptr, _: ^x.Call) {}},
}

@(private)
telemetry_connect :: proc(s: ^Service) {
	notify(s, .Ext_Telemetry, "$initializeTelemetryLevel", num(0), false, x.js_object({"usage", false}, {"error", false}))
}
