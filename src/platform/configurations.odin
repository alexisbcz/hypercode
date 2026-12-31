// Ported from vscode/src/vs/platform/configuration/common/configurations.ts (MIT)
package platform

import "hc:base"

// Borrowed for the call.
Default_Configuration_Change :: struct {
	defaults:   ^Configuration_Model,
	properties: []string,
}

// The layer of the registered defaults. Unlike upstream a change creates a new model, so that listeners can compare it with
// the previous one. Must not move after default_configuration_initialize.
Default_Configuration :: struct {
	on_did_change_configuration: base.Emitter(Default_Configuration_Change),
	model:                       ^Configuration_Model, // a reference; never nil
	listener:                    base.Disposable,
	listening:                   bool,
}

default_configuration_init :: proc(d: ^Default_Configuration) {
	d.model = configuration_model_create()
}

default_configuration_destroy :: proc(d: ^Default_Configuration) {
	if d.listening do base.dispose(&d.listener)
	configuration_model_release(d.model)
	base.emitter_destroy(&d.on_did_change_configuration)
	d^ = {}
}

// Reads the registry and follows it from now on. Borrowed.
default_configuration_initialize :: proc(d: ^Default_Configuration) -> ^Configuration_Model {
	default_configuration_reload(d)
	if !d.listening {
		d.listening = true
		d.listener = base.subscribe(&get_configuration_registry().on_did_update_configuration, d, on_did_update_configuration)
	}
	return d.model
}

default_configuration_reload :: proc(d: ^Default_Configuration) -> ^Configuration_Model {
	configuration_model_release(d.model)
	d.model = configuration_model_create()
	properties := &get_configuration_registry().properties
	cursor: base.Js_Map_Cursor
	for key, schema in base.js_map_next(properties, &cursor) do configuration_model_set_value(d.model, key, schema.default)
	return d.model
}

@(private = "file")
on_did_update_configuration :: proc(data: rawptr, update: Configuration_Registry_Update) {
	d := cast(^Default_Configuration)data
	model := configuration_model_merge(d.model) // clone by merging
	configuration_model_release(d.model)
	d.model = model
	for key in update.properties {
		if schema := base.js_map_get(&get_configuration_registry().properties, key) or_else nil; schema != nil {
			configuration_model_set_value(model, key, schema.default)
		} else {
			configuration_model_remove_value(model, key)
		}
	}
	base.fire(&d.on_did_change_configuration, Default_Configuration_Change{model, update.properties})
}
