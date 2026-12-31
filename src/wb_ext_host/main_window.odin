// Ported from vscode/src/vs/workbench/api/browser/mainThreadWindow.ts (MIT)
package wb_ext_host

import "hc:base"
import x "hc:ext_host"
import "hc:gfx"
import "hc:platform"

@(private, rodata)
window_methods := [?]x.Method {
	{"$getInitialState", proc(data: rawptr, call: ^x.Call) {
		focused := gfx.window_is_focused((^Service)(data).w.window)
		x.call_reply(call, x.rpc_json(x.js_object({"isFocused", focused}, {"isActive", focused})))
	}},
	{"$openUri", open_uri},
	{"$asExternalUri", as_external_uri},
}

@(private)
window_connect :: proc(s: ^Service) {
	listen(s, &s.w.on_did_change_focus, proc(data: rawptr, focused: bool) {
		notify((^Service)(data), .Ext_Window, "$onDidChangeWindowFocus", focused)
		notify((^Service)(data), .Ext_Window, "$onDidChangeWindowActive", focused)
	})
}

@(private = "file")
open_options :: proc(v: base.Js_Value) -> platform.Open_Options {
	o := platform.Open_Options{open_external = true, open_to_side = x.js_bool(v, "openToSide"), allow_tunneling = x.js_bool(v, "allowTunneling")}
	#partial switch opener in x.js_get(v, "allowContributedOpeners") {
	case bool: o.allow_contributed_openers = opener
	case string: o.allow_contributed_openers = opener
	}
	return o
}

@(private = "file")
open_uri :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	uri, ok := x.uri_of(x.call_json(call, 0))
	if !ok {
		x.call_error(call, "Invalid uri")
		return
	}
	target: platform.Open_Target = uri
	// Called with a text that means the same: keep it as it was written
	if text := x.call_text(call, 1); text != "" {
		if parsed, valid := base.uri_parse(text, allocator = context.temp_allocator); valid && uri_key(parsed) == uri_key(uri) do target = text
	}
	answer(call, platform.opener_service_open(s.w.services.opener, target, open_options(x.call_json(call, 2))), from_bool)
}

@(private = "file")
as_external_uri :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	uri, ok := x.uri_of(x.call_json(call, 0))
	if !ok {
		x.call_error(call, "Invalid uri")
		return
	}
	answer(call, platform.opener_service_resolve_external_uri(s.w.services.opener, uri, open_options(x.call_json(call, 1))), proc(r: platform.Resolved_External_Uri) -> x.Rpc_Value {return x.rpc_json(x.js_uri(r.resolved))})
}
