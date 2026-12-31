// Ported from vscode/src/vs/workbench/api/browser/mainThreadDiagnostics.ts (MIT)
package wb_ext_host

import "core:fmt"
import "core:strings"
import "hc:base"
import x "hc:ext_host"
import "hc:platform"
import wb "hc:workbench"

@(private)
Diagnostics :: struct {
	owners: map[string]bool, // that have markers of this host; owned keys
	origin: string, // owned: marks what came from this host, which knows it already
}

@(private)
diagnostics_init :: proc(s: ^Service) {
	s.diagnostics.owners.allocator = heap()
	s.diagnostics.origin = fmt.aprintf("extHost%d", s.w.id, allocator = heap())
}

@(private)
diagnostics_destroy :: proc(s: ^Service) {
	delete(s.diagnostics.owners)
	wb.sh_drop(s.diagnostics.origin)
}

@(private, rodata)
diagnostics_methods := [?]x.Method{{"$changeMany", change_many}, {"$clear", clear_owner}}

@(private)
diagnostics_connect :: proc(s: ^Service) {
	base.store_add(&s.connection, platform.marker_service_on_marker_changed(s.w.services.markers, s, forward))
	all := platform.marker_service_read(s.w.services.markers, {ignore_resource_filters = true}, context.temp_allocator)
	seen := make(map[string]bool, context.temp_allocator)
	resources := make([dynamic]base.Uri, context.temp_allocator)
	for m in all {
		key := uri_key(m.resource)
		if key in seen do continue
		seen[key] = true
		append(&resources, m.resource)
	}
	forward(s, resources[:])
}

@(private)
diagnostics_disconnect :: proc(s: ^Service) {
	for owner in s.diagnostics.owners do platform.marker_service_change_all(s.w.services.markers, owner, nil)
	clear_keys(&s.diagnostics.owners)
}

@(private = "file")
forward :: proc(data: rawptr, resources: []base.Uri) {
	s := (^Service)(data)
	if s.rpc == nil do return
	list := x.js_array()
	for resource in resources {
		markers := x.js_array()
		for m in platform.marker_service_read(s.w.services.markers, {resource = resource, ignore_resource_filters = true}, context.temp_allocator) {
			if m.origin != s.diagnostics.origin do append(&markers.(^base.Js_Array).items, marker_to_js(m.data))
		}
		append(&list.(^base.Js_Array).items, x.js_array(x.js_uri(resource), markers))
	}
	if len(resources) > 0 do notify(s, .Ext_Diagnostics, "$acceptMarkersChange", list)
}

@(private)
marker_to_js :: proc(m: platform.Marker_Data) -> base.Js_Value {
	related := x.js_array()
	for r in m.related_information {
		append(&related.(^base.Js_Array).items, x.js_object(
			{"resource", x.js_uri(r.resource)}, {"message", r.message}, {"startLineNumber", num(r.start_line_number)}, {"startColumn", num(r.start_column)},
			{"endLineNumber", num(r.end_line_number)}, {"endColumn", num(r.end_column)},
		))
	}
	tags := x.js_array()
	for t in m.tags do append(&tags.(^base.Js_Array).items, num(int(t)))
	code: base.Js_Value
	if target, ok := m.code.target.?; ok do code = x.js_object({"value", m.code.value}, {"target", x.js_uri(target)})
	else if m.code.value != "" do code = m.code.value
	return x.js_object(
		{"severity", num(int(m.severity))}, {"message", m.message}, {"source", m.source if m.source != "" else nil}, {"code", code},
		{"startLineNumber", num(m.start_line_number)}, {"startColumn", num(m.start_column)}, {"endLineNumber", num(m.end_line_number)}, {"endColumn", num(m.end_column)},
		{"relatedInformation", related if len(m.related_information) > 0 else nil}, {"tags", tags if len(m.tags) > 0 else nil},
	)
}

// Borrows from `v`; the slices are temporary.
@(private)
marker_from_js :: proc(v: base.Js_Value, origin: string) -> platform.Marker_Data {
	m := platform.Marker_Data {
		severity          = platform.Marker_Severity(x.js_int(v, "severity")),
		message           = x.js_text(v, "message"),
		source            = x.js_text(v, "source"),
		start_line_number = x.js_int(v, "startLineNumber"),
		start_column      = x.js_int(v, "startColumn"),
		end_line_number   = x.js_int(v, "endLineNumber"),
		end_column        = x.js_int(v, "endColumn"),
		origin            = origin,
	}
	code := x.js_get(v, "code")
	if text, ok := code.(string); ok do m.code.value = text
	else if code != nil {
		m.code.value = x.js_text(code, "value")
		if target, valid := x.uri_of(x.js_get(code, "target")); valid do m.code.target = target
	}
	related := x.js_items(v, "relatedInformation")
	m.related_information = make([]platform.Related_Information, len(related), context.temp_allocator)
	for r, i in related {
		resource, _ := x.uri_of(x.js_get(r, "resource"))
		m.related_information[i] = {resource, x.js_text(r, "message"), x.js_int(r, "startLineNumber"), x.js_int(r, "startColumn"), x.js_int(r, "endLineNumber"), x.js_int(r, "endColumn")}
	}
	tags := make([dynamic]platform.Marker_Tag, context.temp_allocator)
	for t in x.js_items(v, "tags") do if n := int(t.(f64) or_else 0); n == 1 || n == 2 do append(&tags, platform.Marker_Tag(n))
	m.tags = tags[:]
	return m
}

@(private = "file")
change_many :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	owner := x.call_text(call, 0)
	for entry in x.js_items(x.call_json(call, 1)) {
		parts := x.js_items(entry)
		if len(parts) == 0 do continue
		uri, ok := x.uri_of(parts[0])
		if !ok do continue
		values := x.js_items(parts[1]) if len(parts) > 1 else nil
		markers := make([]platform.Marker_Data, len(values), context.temp_allocator)
		for v, i in values do markers[i] = marker_from_js(v, s.diagnostics.origin)
		platform.marker_service_change_one(s.w.services.markers, owner, uri, markers, len(parts) > 2 && (parts[2].(bool) or_else false))
	}
	if owner not_in s.diagnostics.owners do s.diagnostics.owners[strings.clone(owner, heap())] = true
}

@(private = "file")
clear_owner :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	platform.marker_service_change_all(s.w.services.markers, x.call_text(call, 0), nil)
	key, found := delete_key(&s.diagnostics.owners, x.call_text(call, 0))
	if found do delete(key, heap())
}
