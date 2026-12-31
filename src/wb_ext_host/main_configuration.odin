// Ported from vscode/src/vs/workbench/api/browser/mainThreadConfiguration.ts (MIT)
package wb_ext_host

import "hc:base"
import x "hc:ext_host"
import "hc:platform"
import wb "hc:workbench"

@(private, rodata)
configuration_methods := [?]x.Method {
	{"$updateConfigurationOption", proc(data: rawptr, call: ^x.Call) {write(data, call, x.call_json(call, 2), 3)}},
	{"$removeConfigurationOption", proc(data: rawptr, call: ^x.Call) {write(data, call, nil, 2)}},
}

@(private)
configuration_connect :: proc(s: ^Service) {
	notify(s, .Ext_Configuration, "$initializeConfiguration", init_data(s))
	listen(s, &s.w.services.configuration.on_did_change_configuration, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		s := (^Service)(data)
		overrides := x.js_array()
		for o in e.change.overrides do append(&overrides.(^base.Js_Array).items, x.js_array(o.identifier, x.js_strings(o.keys)))
		notify(s, .Ext_Configuration, "$acceptConfigurationChanged", init_data(s), x.js_object({"keys", x.js_strings(e.change.keys)}, {"overrides", overrides}))
	})
}

@(private = "file")
model_to_js :: proc(m: ^platform.Configuration_Model) -> base.Js_Value {
	if m == nil do return x.js_object({"contents", x.js_object()}, {"keys", x.js_array()}, {"overrides", x.js_array()})
	overrides := x.js_array()
	for &o in m.overrides do append(&overrides.(^base.Js_Array).items, x.js_object({"identifiers", x.js_strings(o.identifiers)}, {"keys", x.js_strings(base.js_set_items(&o.keys, context.temp_allocator))}, {"contents", o.contents}))
	return x.js_object({"contents", m.contents}, {"keys", x.js_strings(base.js_set_items(&m.keys, context.temp_allocator))}, {"overrides", overrides})
}

// The trees are borrowed: send it right away.
@(private = "file")
init_data :: proc(s: ^Service) -> base.Js_Value {
	d := platform.configuration_service_get_configuration_data(s.w.services.configuration)
	defer platform.configuration_data_destroy(&d)
	folders := x.js_array()
	cursor: base.Js_Map_Cursor
	for uri, m in base.resource_map_next(&d.folders, &cursor) do append(&folders.(^base.Js_Array).items, x.js_array(x.js_uri(uri), model_to_js(m)))
	scopes := x.js_array()
	properties := platform.configuration_registry_get_configuration_properties(platform.get_configuration_registry())
	at: base.Js_Map_Cursor
	for key, p in base.js_map_next(properties, &at) do append(&scopes.(^base.Js_Array).items, x.js_array(key, num(int(p.scope.? or_else .Window))))
	return x.js_object(
		{"defaults", model_to_js(d.defaults)}, {"policy", model_to_js(nil)}, {"application", model_to_js(d.application)}, {"userLocal", model_to_js(d.user_local)},
		{"userRemote", model_to_js(d.user_remote)}, {"workspace", model_to_js(d.workspace)}, {"folders", folders}, {"configurationScopes", scopes},
	)
}

// The arguments: target, key, [value], overrides, whether it is for the language.
@(private = "file")
write :: proc(data: rawptr, call: ^x.Call, value: base.Js_Value, rest: int) {
	s := (^Service)(data)
	w := s.w
	service := w.services.configuration
	key := x.call_text(call, 1)
	language := x.js_text(x.call_json(call, rest), "overrideIdentifier")
	uri, has_resource := x.uri_of(x.js_get(x.call_json(call, rest), "resource"))
	resource: Maybe(base.Uri) = uri if has_resource else nil

	target := platform.Configuration_Target(x.call_int(call, 0))
	if x.call_int(call, 0) == 0 {
		target = .Workspace
		if has_resource && w.workspace.configuration != nil {
			p, known := base.js_map_get(platform.configuration_registry_get_configuration_properties(platform.get_configuration_registry()), key)
			if known && (p.scope == .Resource || p.scope == .Language_Overridable) do target = .Workspace_Folder
		}
	}
	scope_to_language, said := x.call_json(call, rest + 1).(bool)
	if !said && language != "" {
		// Without a word about it: for the language if there is a value for it already
		v := platform.configuration_service_inspect(service, key, {overrides = {language, resource}})
		scope_to_language = v.targets[.User_Local if target == .User else target].override != nil
	}
	if language == "" do scope_to_language = false
	v := value
	if _, is_null := v.(base.Js_Null); is_null do v = nil

	#partial switch target {
	case .User, .User_Local, .User_Remote, .Application, .Memory:
		identifiers := [1]string{language}
		answer(call, platform.configuration_service_update_value(service, key, v, {identifiers[:] if scope_to_language else nil, resource}, .Memory if target == .Memory else .User))
	case .Workspace, .Workspace_Folder:
		if scope_to_language {
			x.call_error(call, "Hypercode cannot write settings of one language into a folder or workspace yet.")
			return
		}
		folder: Maybe(base.Uri)
		if target == .Workspace_Folder {
			if !has_resource {
				x.call_error(call, "Unable to write to Folder Settings because no resource is provided.")
				return
			}
			for f in w.workspace.folders do if base.resources_is_equal_or_parent(uri, f.uri) do folder = f.uri
		}
		answer(call, wb.workspace_update_setting(w, key, v, folder))
	case: x.call_error(call, "Invalid configuration target")
	}
}
