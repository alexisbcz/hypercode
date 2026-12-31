// Ported from vscode/src/vs/workbench/api/browser/mainThreadErrors.ts (MIT)
package wb_ext_host

import x "hc:ext_host"

@(private, rodata)
errors_methods := [?]x.Method{{"$onUnexpectedError", proc(data: rawptr, call: ^x.Call) {output_log((^Service)(data), .Error, error_text(x.call_json(call, 0)))}}}
