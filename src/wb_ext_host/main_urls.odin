// Ported from vscode/src/vs/workbench/api/browser/mainThreadUrls.ts (MIT)
package wb_ext_host

import "core:fmt"
import "core:strings"
import "hc:base"
import x "hc:ext_host"
import "hc:platform"
import wb "hc:workbench"

@(private)
URL_SCHEME :: "hypercode"

@(private, rodata)
urls_methods := [?]x.Method {
	{"$registerUriHandler", proc(data: rawptr, call: ^x.Call) {
		s := (^Service)(data)
		id := strings.to_lower(x.js_text(x.call_json(call, 1), "value"), context.temp_allocator)
		if id not_in s.urls do s.urls[wb.sh_clone(id)] = x.call_int(call, 0)
	}},
	{"$unregisterUriHandler", proc(data: rawptr, call: ^x.Call) {
		s := (^Service)(data)
		handle := x.call_int(call, 0)
		for id, h in s.urls do if h == handle {
			key, _ := delete_key(&s.urls, id)
			delete(key, heap())
			break
		}
	}},
	{"$createAppUri", create_app_uri},
}

@(private = "file")
create_app_uri :: proc(data: rawptr, call: ^x.Call) {
	v := x.call_json(call, 0)
	uri := base.Uri{scheme = URL_SCHEME, authority = x.js_text(v, "authority"), path = x.js_text(v, "path"), query = x.js_text(v, "query"), fragment = x.js_text(v, "fragment")}
	if uri.path != "" && uri.path[0] != '/' do uri.path = strings.concatenate({"/", uri.path}, context.temp_allocator)
	x.call_reply(call, x.rpc_json(x.js_uri(uri)))
}

// The link opens in the extension after the user agreed.
@(private)
urls_open :: proc(s: ^Service, url: base.Uri) -> bool {
	if s.host == nil do return false
	e := x.host_find_extension(s.host, url.authority)
	dialog := s.w.services.dialog
	if e == nil || e.untrusted || dialog == nil do return false
	Pending :: struct {
		window: int,
		id:     string, // owned, in lower case
		url:    base.Uri, // owned
	}
	p := wb.sh_new(Pending)
	p^ = {s.w.id, strings.to_lower(url.authority, heap()), base.uri_clone(url, heap())}
	free_pending :: proc(data: rawptr) {
		p := (^Pending)(data)
		wb.sh_drop(p.id)
		base.uri_destroy(p.url, heap())
		free(p, heap())
	}
	asked := dialog.confirm(dialog.data, {type = .Question, message = fmt.tprintf("Allow '%s' extension to open this URI?", e.label), detail = uri_key(url), primary_button = "Open"})
	defer base.promise_release(asked)
	_ = wb.sh_then(asked, p, proc(data: rawptr, result: platform.Confirmation_Result, err: base.Error) {
		p := (^Pending)(data)
		s := service_in(p.window)
		if err != nil || !result.confirmed || s == nil {
			free_pending(p)
			return
		}
		ready := activate(s, "onUri")
		defer base.promise_release(ready)
		_ = wb.sh_then(ready, p, proc(data: rawptr, _: struct{}, err: base.Error) {
			p := (^Pending)(data)
			s := service_in(p.window)
			if err != nil || s == nil || s.rpc == nil do return
			if handle, ok := s.urls[p.id]; ok do notify(s, .Ext_Urls, "$handleExternalUri", num(handle), x.js_uri(p.url))
			else do warn(s.w, fmt.tprintf("The extension '%s' does not open links.", p.id))
		}, free_pending)
	})
	return true
}
