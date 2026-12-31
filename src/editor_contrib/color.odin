// Ported from vscode/src/vs/editor/contrib/colorPicker/browser/{color,defaultDocumentColorProvider,colorPickerContribution}.ts (MIT)
package editor_contrib

import "base:runtime"
import "core:slice"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

Color_Data :: struct {
	info:     ec.Color_Information,
	provider: ^ec.Document_Color_Provider, // may be gone later: see color_provider_is_valid
}

@(private = "file")
Find_Colors :: struct {
	registry:        ^ec.Language_Feature_Registry(ec.Document_Color_Provider),
	model:           ^ec.Text_Model, // nil once it is disposed
	gone:            base.Disposable,
	cts:             ^base.Cancellation_Token_Source,
	enablement:      ec.Default_Color_Decorators,
	providers:       []^ec.Document_Color_Provider, // best first
	next:            int, // goes down
	use_default:     bool, // the last round asks the default provider
	has_default:     bool,
	provider:        ^ec.Document_Color_Provider, // that is asked now
	found_provider:  bool, // one gave an answer
	out:             ^base.Promise([]Color_Data),
	colors:          [dynamic]Color_Data,
	// Collects presentations instead of colors
	color:           Maybe(ec.Color_Information),
	out_js:          ^base.Promise(base.Js_Value),
	js:              ^base.Js_Array,
}

// The colors of a document from all providers. The default provider is only asked if no other gave an answer, or if it is always on. The
// caller releases the promise, which owns the result.
get_colors :: proc(
	registry: ^ec.Language_Feature_Registry(ec.Document_Color_Provider), model: ^ec.Text_Model, token: base.Cancellation_Token,
	enablement := ec.Default_Color_Decorators.Auto,
) -> ^base.Promise([]Color_Data) {
	f := find_create(registry, model, token, enablement)
	f.out = base.promise_create([]Color_Data, proc(value: []Color_Data) {delete(value, p2_heap())})
	out := base.promise_retain(f.out)
	find_next(f)
	return out
}

@(private = "file")
find_create :: proc(registry: ^ec.Language_Feature_Registry(ec.Document_Color_Provider), model: ^ec.Text_Model, token: base.Cancellation_Token, enablement: ec.Default_Color_Decorators) -> ^Find_Colors {
	f := p2_new(Find_Colors)
	f.registry, f.model, f.enablement = registry, model, enablement
	f.cts = base.cancellation_token_source_create(token)
	f.gone = base.subscribe(&model.on_will_dispose, f, proc(data: rawptr, _: struct{}) {(^Find_Colors)(data).model = nil})
	f.providers = ec.language_feature_registry_ordered(registry, model, allocator = p2_heap())
	f.next = len(f.providers) - 1
	f.colors.allocator = p2_heap()
	return f
}

@(private = "file")
find_next :: proc(f: ^Find_Colors) {
	for f.model != nil && (f.next >= 0 || f.use_default) {
		if f.use_default {
			f.use_default = false
			f.provider = &default_document_color_provider
		} else {
			f.provider = f.providers[f.next]
			f.next -= 1
			if f.provider == &default_document_color_provider && f.enablement != .Always {
				f.has_default = true
				if f.next < 0 do start_default_round(f)
				continue
			}
			if !color_provider_is_valid(f.registry, f.model, f.provider) {
				if f.next < 0 do start_default_round(f)
				continue
			}
		}
		token := base.cancellation_token_source_token(f.cts)
		if color, ok := f.color.?; ok {
			promise := f.provider.provide_color_presentations(f.provider.data, f.model, color, token)
			if promise != nil {
				base.promise_then(promise, f, on_presentations, proc(data: rawptr) {find_finish(cast(^Find_Colors)data)})
				base.promise_release(promise)
				return
			}
		} else {
			promise := f.provider.provide_document_colors(f.provider.data, f.model, token)
			if promise != nil {
				base.promise_then(promise, f, on_colors, proc(data: rawptr) {find_finish(cast(^Find_Colors)data)})
				base.promise_release(promise)
				return
			}
		}
		if f.next < 0 do start_default_round(f)
	}
	find_finish(f)
}

// Once all other providers were asked
@(private = "file")
start_default_round :: proc(f: ^Find_Colors) {
	if !f.has_default || f.found_provider || f.enablement == .Never do return
	f.has_default = false
	f.use_default = true
}

@(private = "file")
on_colors :: proc(data: rawptr, colors: []ec.Color_Information, err: base.Error) {
	f := cast(^Find_Colors)data
	if err != nil {
		if !base.is_cancellation_error(err) do base.on_unexpected_external_error(err)
	} else {
		f.found_provider = true
		for color in colors do append(&f.colors, Color_Data{color, f.provider})
	}
	if f.next < 0 do start_default_round(f)
	find_next(f)
}

@(private = "file")
on_presentations :: proc(data: rawptr, presentations: []ec.Color_Presentation, err: base.Error) {
	f := cast(^Find_Colors)data
	if err != nil {
		if !base.is_cancellation_error(err) do base.on_unexpected_external_error(err)
	} else {
		f.found_provider = true
		allocator := platform.command_result_allocator()
		for presentation in presentations {
			o := base.js_object_create(allocator)
			base.js_object_set(o, "label", p2_utf8(presentation.label, allocator))
			if edit, ok := presentation.text_edit.?; ok do base.js_object_set(o, "textEdit", text_edit_to_js(edit, allocator))
			if len(presentation.additional_text_edits) > 0 {
				edits := base.js_array_create(allocator)
				for edit in presentation.additional_text_edits do append(&edits.items, text_edit_to_js(edit, allocator))
				base.js_object_set(o, "additionalTextEdits", edits)
			}
			append(&f.js.items, o)
		}
	}
	if f.next < 0 do start_default_round(f)
	find_next(f)
}

@(private = "file")
text_edit_to_js :: proc(edit: ec.Languages_Text_Edit, allocator: runtime.Allocator) -> base.Js_Value {
	o := base.js_object_create(allocator)
	base.js_object_set(o, "range", p2_range_to_js(edit.range, allocator))
	base.js_object_set(o, "text", p2_utf8(edit.text, allocator))
	return o
}

@(private = "file")
find_finish :: proc(f: ^Find_Colors) {
	if f.out != nil {
		if !f.found_provider do clear(&f.colors)
		shrink(&f.colors)
		base.promise_resolve(f.out, f.colors[:])
		base.promise_release(f.out)
	} else {
		delete(f.colors)
		base.promise_resolve(f.out_js, f.js)
		base.promise_release(f.out_js)
	}
	base.dispose(&f.gone)
	base.cancellation_token_source_destroy(f.cts)
	delete(f.providers, p2_heap())
	p2_free_later(f)
}

// Whether the provider can still be asked.
color_provider_is_valid :: proc(registry: ^ec.Language_Feature_Registry(ec.Document_Color_Provider), model: ^ec.Text_Model, provider: ^ec.Document_Color_Provider) -> bool {
	return provider == &default_document_color_provider || slice.contains(ec.language_feature_registry_all(registry, model, context.temp_allocator), provider)
}

// ---- default provider ----

// Finds hex, rgb and hsl colors in every document.
default_document_color_provider := ec.Document_Color_Provider {
	provide_document_colors = proc(_: rawptr, model: ^ec.Text_Model, _: base.Cancellation_Token) -> ^base.Promise([]ec.Color_Information) {
		return ec.editor_worker_compute_default_document_colors(model)
	},
	provide_color_presentations = proc(_: rawptr, _: ^ec.Text_Model, info: ec.Color_Information, _: base.Cancellation_Token) -> ^base.Promise([]ec.Color_Presentation) {
		color := color_from_information(info)
		result := make([]ec.Color_Presentation, 3, p2_heap())
		texts := [3]string {
			base.color_css_format_rgb(color, context.temp_allocator),
			base.color_css_format_hsl(color, context.temp_allocator),
			base.color_css_format_hex_a(color, true, context.temp_allocator),
		}
		for text, i in texts {
			label := p2_utf16(text, p2_heap())
			result[i] = {label = label, text_edit = ec.Languages_Text_Edit{range = info.range, text = label}}
		}
		return base.promise_resolved(result, proc(value: []ec.Color_Presentation) {
			for presentation in value do base.text_delete_utf16(presentation.label, p2_heap())
			delete(value, p2_heap())
		})
	},
}

@(private)
color_from_information :: proc(info: ec.Color_Information) -> base.Color {
	c := info.color
	return base.color_from_rgba(base.rgba_create(base.js_round(c.red * 255), base.js_round(c.green * 255), base.js_round(c.blue * 255), c.alpha))
}

@(private)
color_to_information :: proc(color: base.Color, range: ec.Range) -> ec.Color_Information {
	c := color.rgba
	return {range, {f64(c.r) / 255, f64(c.g) / 255, f64(c.b) / 255, c.a}}
}

// `DefaultDocumentColorProviderFeature`: registers the default provider with the first editor of these services.
@(private)
Default_Color_Provider_Feature :: struct {
	registration: base.Disposable,
}

@(private)
default_color_provider_ensure :: proc(services: ^platform.Services) {
	if platform.services_get(services, Default_Color_Provider_Feature) != nil do return
	feature := p2_new(Default_Color_Provider_Feature)
	platform.services_set(services, feature)
	feature.registration = ec.language_feature_registry_register(&p2_features(services).color_provider, "*", &default_document_color_provider)
}

// Call when the editors are gone, before the services are destroyed.
default_color_provider_destroy :: proc(services: ^platform.Services) {
	feature := platform.services_get(services, Default_Color_Provider_Feature)
	if feature == nil do return
	platform.services_set(services, (^Default_Color_Provider_Feature)(nil))
	base.dispose(&feature.registration)
	free(feature, p2_heap())
}

// ---- commands ----

@(private = "file")
illegal :: proc() -> ^base.Promise(base.Js_Value) {return base.promise_rejected(base.Js_Value, base.error_create("Illegal argument"))}

@(private = "file")
setup_color_command :: proc(services: ^platform.Services, uri: base.Uri) -> ^Find_Colors {
	features, models := p2_features(services), platform.services_get(services, ec.Model_Service)
	if features == nil || models == nil do return nil
	model := ec.model_service_get_model(models, uri)
	if model == nil do return nil
	enablement := ec.Default_Color_Decorators.Auto
	switch platform.configuration_service_get_string(services.configuration, "editor.defaultColorDecorators", "auto", {resource = uri}) {
	case "always": enablement = .Always
	case "never": enablement = .Never
	}
	return find_create(&features.color_provider, model, nil, enablement)
}

@(private)
register_color_commands :: proc() {
	// Argument: resource
	_ = platform.commands_registry_register_command("_executeDocumentColorProvider", nil, proc(_: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
		if len(args) < 1 do return illegal()
		uri, ok := p2_uri_from_arg(args[0])
		if !ok do return illegal()
		f := setup_color_command(services, uri)
		if f == nil do return illegal()
		f.out = base.promise_create([]Color_Data, proc(value: []Color_Data) {delete(value, p2_heap())})
		colors := base.promise_retain(f.out)
		out := platform.command_result_create()
		base.promise_then(colors, base.promise_retain(out), proc(data: rawptr, value: []Color_Data, err: base.Error) {
			result := (^base.Promise(base.Js_Value))(data)
			allocator := platform.command_result_allocator()
			list := base.js_array_create(allocator)
			for color in value {
				o := base.js_object_create(allocator)
				base.js_object_set(o, "range", p2_range_to_js(color.info.range, allocator))
				components := base.js_array_create(allocator)
				c := color.info.color
				append(&components.items, c.red, c.green, c.blue, c.alpha)
				base.js_object_set(o, "color", components)
				append(&list.items, o)
			}
			base.promise_resolve(result, list)
			base.promise_release(result)
		}, proc(data: rawptr) {base.promise_release((^base.Promise(base.Js_Value))(data))})
		base.promise_release(colors)
		find_next(f)
		return out
	})
	// Arguments: [red, green, blue, alpha], {uri, range}
	_ = platform.commands_registry_register_command("_executeColorPresentationProvider", nil, proc(_: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
		where_, has_context := platform.command_arg_js(args, 1).(^base.Js_Object)
		if !has_context || where_ == nil do return nil
		components, is_array := platform.command_arg_js(args, 0).(^base.Js_Array)
		range, is_range := p2_range_from_js(base.js_object_get(where_, "range"))
		uri_text, has_uri := base.js_object_get(where_, "uri").(string)
		if !is_array || len(components.items) != 4 || !is_range || !has_uri do return illegal()
		c: [4]f64
		for item, i in components.items {
			number, is_number := item.(f64)
			if !is_number do return illegal()
			c[i] = number
		}
		f := setup_color_command(services, base.uri_parse(uri_text, allocator = context.temp_allocator))
		if f == nil do return illegal()
		f.color = ec.Color_Information{range, {c[0], c[1], c[2], c[3]}}
		f.js = base.js_array_create(platform.command_result_allocator())
		f.out_js = platform.command_result_create()
		out := base.promise_retain(f.out_js)
		find_next(f)
		return out
	})
}
