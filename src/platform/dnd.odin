// Ported from vscode/src/vs/platform/dnd/browser/dnd.ts (MIT)
package platform

import "base:runtime"
import "core:strings"
import "hc:base"

// Formats of a drag, besides text and files.
CODE_DATA_TRANSFER_EDITORS :: "CodeEditors"
CODE_DATA_TRANSFER_FILES :: "CodeFiles"
CODE_DATA_TRANSFER_SYMBOLS :: "application/vnd.code.symbols"
CODE_DATA_TRANSFER_MARKERS :: "application/vnd.code.diagnostics"
DATA_TRANSFER_RESOURCES :: "ResourceURLs" // DataTransfers.RESOURCES of vs/base/browser/dnd.ts

// The data of a drag. The implementer returns borrowed data that stays valid during the drop, or "".
Drag_Data :: struct {
	data:     rawptr,
	get_data: proc(data: rawptr, format: string) -> string,
	paths:    []string, // files from other applications
}

Dragged_Resource_Editor_Input :: struct {
	resource:             Maybe(base.Uri),
	selection:            Maybe(Text_Editor_Selection),
	contents:             string,
	label:                string,
	is_external:          bool, // dropped from outside of the application
	allow_workspace_open: bool, // a folder or workspace file opens as a workspace
}

dragged_editor_inputs_destroy :: proc(inputs: []Dragged_Resource_Editor_Input, allocator := context.allocator) {
	for i in inputs {
		if uri, ok := i.resource.?; ok do base.uri_destroy(uri, allocator)
		delete(i.contents, allocator)
		delete(i.label, allocator)
	}
	delete(inputs, allocator)
}

@(private = "file")
parse_json :: proc(text: string) -> (value: base.Js_Value, ok: bool) {
	errors: [dynamic]base.Json_Parse_Error
	errors.allocator = context.temp_allocator
	value = base.json_parse(text, &errors, allocator = context.temp_allocator)
	return value, len(errors) == 0
}

// The first of several inputs for the same resource wins. The result is owned by the caller.
extract_editors_drop_data :: proc(e: Drag_Data, allocator := context.allocator) -> []Dragged_Resource_Editor_Input {
	found := make([dynamic]Dragged_Resource_Editor_Input, allocator)
	defer delete(found)
	if raw := e.get_data(e.data, CODE_DATA_TRANSFER_EDITORS); raw != "" {
		if value, ok := parse_json(raw); ok do if list, is_array := value.(^base.Js_Array); is_array {
			for item in list.items do if o, is_object := item.(^base.Js_Object); is_object do append(&found, editor_input_from_js(o, allocator))
		}
	} else {
		inputs := create_dragged_editor_input_from_raw_resources_data(e.get_data(e.data, DATA_TRANSFER_RESOURCES), allocator)
		append(&found, ..inputs)
		delete(inputs, allocator)
	}
	for path in e.paths do append_file(&found, path, allocator)
	if raw := e.get_data(e.data, CODE_DATA_TRANSFER_FILES); raw != "" {
		if value, ok := parse_json(raw); ok do if list, is_array := value.(^base.Js_Array); is_array {
			for item in list.items do if path, is_text := item.(string); is_text do append_file(&found, path, allocator)
		}
	}
	for contribution in drag_and_drop_contributions {
		raw := e.get_data(e.data, contribution.data_format_key)
		if raw == "" do continue
		inputs := contribution.get_editor_inputs(contribution.data, raw, allocator)
		append(&found, ..inputs)
		delete(inputs, allocator)
	}

	out := make([dynamic]Dragged_Resource_Editor_Input, allocator)
	seen: base.Js_Set(string)
	base.js_set_init(&seen, context.temp_allocator)
	for input in found {
		uri, has_uri := input.resource.?
		if has_uri && !base.js_set_add(&seen, base.uri_to_string(uri, allocator = context.temp_allocator)) {
			one := make([]Dragged_Resource_Editor_Input, 1, allocator)
			one[0] = input
			dragged_editor_inputs_destroy(one, allocator)
			continue
		}
		append(&out, input)
	}
	return out[:]
}

@(private = "file")
append_file :: proc(out: ^[dynamic]Dragged_Resource_Editor_Input, path: string, allocator: runtime.Allocator) {
	uri, ok := base.uri_file(path, allocator)
	if ok do append(out, Dragged_Resource_Editor_Input{resource = uri, is_external = true, allow_workspace_open = true})
}

// A marshalled uri: a string or {scheme, authority, path, query, fragment}.
@(private)
uri_from_js :: proc(value: base.Js_Value, allocator := context.allocator) -> (uri: base.Uri, ok: bool) {
	#partial switch v in value {
	case string: return base.uri_parse(v, allocator = allocator)
	case ^base.Js_Object:
		text :: proc(o: ^base.Js_Object, key: string) -> string {
			s, _ := base.js_object_get(o, key).(string)
			return s
		}
		scheme := text(v, "scheme")
		if scheme == "" do return {}, false
		return base.uri_clone({scheme, text(v, "authority"), text(v, "path"), text(v, "query"), text(v, "fragment")}, allocator), true
	}
	return {}, false
}

// JSON.stringify(uri.toJSON()) without the $mid and fsPath caches.
@(private)
uri_to_js :: proc(uri: base.Uri, allocator := context.allocator) -> ^base.Js_Object {
	o := base.js_object_create(allocator)
	base.js_object_set(o, "scheme", base.js_string(uri.scheme, allocator))
	if uri.authority != "" do base.js_object_set(o, "authority", base.js_string(uri.authority, allocator))
	base.js_object_set(o, "path", base.js_string(uri.path, allocator))
	if uri.query != "" do base.js_object_set(o, "query", base.js_string(uri.query, allocator))
	if uri.fragment != "" do base.js_object_set(o, "fragment", base.js_string(uri.fragment, allocator))
	return o
}

@(private = "file")
integer :: proc(o: ^base.Js_Object, key: string) -> Maybe(int) {
	if number, ok := base.js_object_get(o, key).(f64); ok do return int(number)
	return nil
}

@(private = "file")
editor_input_from_js :: proc(o: ^base.Js_Object, allocator: runtime.Allocator) -> (input: Dragged_Resource_Editor_Input) {
	if uri, ok := uri_from_js(base.js_object_get(o, "resource"), allocator); ok do input.resource = uri
	if text, ok := base.js_object_get(o, "contents").(string); ok do input.contents = strings.clone(text, allocator)
	if text, ok := base.js_object_get(o, "label").(string); ok do input.label = strings.clone(text, allocator)
	input.is_external, _ = base.js_object_get(o, "isExternal").(bool)
	input.allow_workspace_open, _ = base.js_object_get(o, "allowWorkspaceOpen").(bool)
	if options, ok := base.js_object_get(o, "options").(^base.Js_Object); ok {
		if s, has_selection := base.js_object_get(options, "selection").(^base.Js_Object); has_selection {
			input.selection = Text_Editor_Selection {
				start_line_number = integer(s, "startLineNumber").? or_else 1,
				start_column      = integer(s, "startColumn").? or_else 1,
				end_line_number   = integer(s, "endLineNumber"),
				end_column        = integer(s, "endColumn"),
			}
		}
	}
	return
}

// The value of CODE_DATA_TRANSFER_EDITORS. Owned by the caller.
editors_to_drag_data :: proc(inputs: []Dragged_Resource_Editor_Input, allocator := context.allocator) -> string {
	list := base.js_array_create(context.temp_allocator)
	for i in inputs {
		o := base.js_object_create(context.temp_allocator)
		if uri, ok := i.resource.?; ok do base.js_object_set(o, "resource", uri_to_js(uri, context.temp_allocator))
		if i.contents != "" do base.js_object_set(o, "contents", base.js_string(i.contents, context.temp_allocator))
		if i.label != "" do base.js_object_set(o, "label", base.js_string(i.label, context.temp_allocator))
		if i.is_external do base.js_object_set(o, "isExternal", true)
		if i.allow_workspace_open do base.js_object_set(o, "allowWorkspaceOpen", true)
		if s, ok := i.selection.?; ok {
			selection := base.js_object_create(context.temp_allocator)
			base.js_object_set(selection, "startLineNumber", f64(s.start_line_number))
			base.js_object_set(selection, "startColumn", f64(s.start_column))
			if line, has_line := s.end_line_number.?; has_line do base.js_object_set(selection, "endLineNumber", f64(line))
			if column, has_column := s.end_column.?; has_column do base.js_object_set(selection, "endColumn", f64(column))
			options := base.js_object_create(context.temp_allocator)
			base.js_object_set(options, "selection", selection)
			base.js_object_set(o, "options", options)
		}
		append(&list.items, o)
	}
	return base.js_value_stringify(list, allocator = allocator)
}

// `raw` is a JSON array of uri strings, whose fragments may be selections. Owned by the caller.
create_dragged_editor_input_from_raw_resources_data :: proc(raw: string, allocator := context.allocator) -> []Dragged_Resource_Editor_Input {
	out := make([dynamic]Dragged_Resource_Editor_Input, allocator)
	if raw == "" do return out[:]
	value, valid := parse_json(raw)
	list, is_array := value.(^base.Js_Array)
	if !valid || !is_array do return out[:]
	for item in list.items do if text, ok := item.(string); ok && strings.index_byte(text, ':') > 0 {
		uri, parsed := base.uri_parse(text, allocator = context.temp_allocator)
		if !parsed do continue
		selection, rest := extract_selection(uri)
		append(&out, Dragged_Resource_Editor_Input{resource = base.uri_clone(rest, allocator), selection = selection})
	}
	return out[:]
}

// Whether a drag has one of the formats. Upper and lower case do not matter.
contains_drag_type :: proc(formats: []string, drag_types_to_find: ..string) -> bool {
	for wanted in drag_types_to_find do for format in formats do if strings.equal_fold(wanted, format) do return true
	return false
}

// ---------------------------------------------------------------------------------------------------------------------
// Contributions

Resource_Stat :: struct {
	resource:     base.Uri,
	is_directory: bool,
	selection:    Maybe(Text_Editor_Selection),
}

// The strings must be static.
Drag_And_Drop_Contribution :: struct {
	data:              rawptr,
	data_format_key:   string,
	get_editor_inputs: proc(data: rawptr, raw: string, allocator: runtime.Allocator) -> []Dragged_Resource_Editor_Input,
	// Adds the format to a drag of resources; the caller passes how. Optional.
	set_data:          proc(data: rawptr, resources: []Resource_Stat, drag: rawptr, add: proc(drag: rawptr, format, value: string)),
}

// Resolves to whether it handled the dropped resource.
Resource_Drop_Handler :: struct {
	data:        rawptr,
	handle_drop: proc(data: rawptr, resource: base.Uri, services: ^Services) -> ^base.Promise(bool),
}

@(private = "file")
drag_and_drop_contributions: [dynamic]Drag_And_Drop_Contribution

@(private = "file")
Drop_Handler_Entry :: struct {
	handler: Resource_Drop_Handler,
	refs:    int,
	dead:    bool,
}

@(private = "file")
drop_handlers: [dynamic]^Drop_Handler_Entry

register_drag_and_drop_contribution :: proc(contribution: Drag_And_Drop_Contribution) {
	for c in drag_and_drop_contributions do assert(c.data_format_key != contribution.data_format_key, "A drag and drop contribution with this key was already registered.")
	if drag_and_drop_contributions.allocator.procedure == nil do drag_and_drop_contributions.allocator = heap()
	append(&drag_and_drop_contributions, contribution)
}

// Borrowed until the next registration.
get_drag_and_drop_contributions :: proc() -> []Drag_And_Drop_Contribution {
	return drag_and_drop_contributions[:]
}

@(private = "file")
drop_handler_release :: proc(e: ^Drop_Handler_Entry) {
	e.refs -= 1
	if e.refs == 0 do free(e, heap())
}

register_resource_drop_handler :: proc(handler: Resource_Drop_Handler) -> base.Disposable {
	if drop_handlers.allocator.procedure == nil do drop_handlers.allocator = heap()
	e := new_clone(Drop_Handler_Entry{handler, 1, false}, heap())
	append(&drop_handlers, e)
	return base.to_disposable(e, proc(data: rawptr) {
		self := cast(^Drop_Handler_Entry)data
		self.dead = true
		for other, i in drop_handlers do if other == self {
			ordered_remove(&drop_handlers, i)
			break
		}
		drop_handler_release(self)
	})
}

@(private = "file")
Drop_Run :: struct {
	resource: base.Uri,
	services: ^Services,
	list:     []^Drop_Handler_Entry,
	next:     int,
	out:      ^base.Promise(bool),
}

// Asks the handlers one after the other until one handles the resource. `services` must outlive the promise.
handle_resource_drop :: proc(resource: base.Uri, services: ^Services) -> ^base.Promise(bool) {
	r := new(Drop_Run, heap())
	r^ = {resource = base.uri_clone(resource, heap()), services = services, out = base.promise_create(bool)}
	r.list = make([]^Drop_Handler_Entry, len(drop_handlers), heap())
	for e, i in drop_handlers {
		e.refs += 1
		r.list[i] = e
	}
	out := base.promise_retain(r.out)
	drop_step(r)
	return out
}

@(private = "file")
drop_free :: proc(r: ^Drop_Run) {
	for e in r.list do drop_handler_release(e)
	delete(r.list, heap())
	base.uri_destroy(r.resource, heap())
	base.promise_release(r.out)
	free(r, heap())
}

@(private = "file")
drop_step :: proc(r: ^Drop_Run) {
	for r.next < len(r.list) {
		e := r.list[r.next]
		r.next += 1
		if e.dead do continue
		p := e.handler.handle_drop(e.handler.data, r.resource, r.services)
		defer base.promise_release(p)
		_ = base.promise_then(p, r, proc(data: rawptr, handled: bool, err: base.Error) {
			self := cast(^Drop_Run)data
			if err == nil && !handled {
				drop_step(self)
				return
			}
			if err != nil do base.promise_reject(self.out, err)
			else do base.promise_resolve(self.out, true)
			drop_free(self)
		})
		return
	}
	base.promise_resolve(r.out, false)
	drop_free(r)
}

@(private)
dnd_shutdown :: proc() {
	delete(drag_and_drop_contributions)
	drag_and_drop_contributions = {}
	delete(drop_handlers) // the entries belong to their disposables
	drop_handlers = {}
}

// ---------------------------------------------------------------------------------------------------------------------
// Transfers inside the application

@(private = "file")
Local_Selection :: struct {
	proto: typeid,
	items: rawptr,
	count: int,
	free_: proc(items: rawptr, count: int),
}

@(private = "file")
local_selection: Local_Selection

// Data of a drag within the application, which needs no text form. T is the kind of the data: use a type of your own.
// The items are copied; what they point to must outlive the drag.
local_selection_transfer_set_data :: proc(data: []$T) {
	local_selection_transfer_clear()
	items := make([]T, len(data), heap())
	copy(items, data)
	local_selection = {T, raw_data(items), len(items), proc(old: rawptr, count: int) {
		delete((cast([^]T)old)[:count], heap())
	}}
}

local_selection_transfer_has_data :: proc($T: typeid) -> bool {
	return local_selection.proto == T
}

// Borrowed until the data is cleared or replaced; nil when there is none of this kind.
local_selection_transfer_get_data :: proc($T: typeid) -> []T {
	if local_selection.proto != T do return nil
	return (cast([^]T)local_selection.items)[:local_selection.count]
}

local_selection_transfer_clear_data :: proc($T: typeid) {
	if local_selection.proto == T do local_selection_transfer_clear()
}

@(private)
local_selection_transfer_clear :: proc() {
	if local_selection.free_ != nil do local_selection.free_(local_selection.items, local_selection.count)
	local_selection = {}
}

// ---------------------------------------------------------------------------------------------------------------------
// Symbols and markers

Document_Symbol_Transfer_Data :: struct {
	name:              string,
	fs_path:           string,
	start_line_number: int,
	start_column:      int,
	end_line_number:   int,
	end_column:        int,
	kind:              int,
}

// Upstream's JSON for CODE_DATA_TRANSFER_SYMBOLS. Owned by the caller.
symbols_to_drag_data :: proc(symbols: []Document_Symbol_Transfer_Data, allocator := context.allocator) -> string {
	list := base.js_array_create(context.temp_allocator)
	for s in symbols {
		range := base.js_object_create(context.temp_allocator)
		base.js_object_set(range, "startLineNumber", f64(s.start_line_number))
		base.js_object_set(range, "startColumn", f64(s.start_column))
		base.js_object_set(range, "endLineNumber", f64(s.end_line_number))
		base.js_object_set(range, "endColumn", f64(s.end_column))
		o := base.js_object_create(context.temp_allocator)
		base.js_object_set(o, "name", base.js_string(s.name, context.temp_allocator))
		base.js_object_set(o, "fsPath", base.js_string(s.fs_path, context.temp_allocator))
		base.js_object_set(o, "range", range)
		base.js_object_set(o, "kind", f64(s.kind))
		append(&list.items, o)
	}
	return base.js_value_stringify(list, allocator = allocator)
}

// Owned by the caller, with the strings.
extract_symbol_drop_data :: proc(e: Drag_Data, allocator := context.allocator) -> []Document_Symbol_Transfer_Data {
	out := make([dynamic]Document_Symbol_Transfer_Data, allocator)
	raw := e.get_data(e.data, CODE_DATA_TRANSFER_SYMBOLS)
	if raw == "" do return out[:]
	value, valid := parse_json(raw)
	list, is_array := value.(^base.Js_Array)
	if !valid || !is_array do return out[:]
	for item in list.items do if o, ok := item.(^base.Js_Object); ok {
		name, _ := base.js_object_get(o, "name").(string)
		path, _ := base.js_object_get(o, "fsPath").(string)
		symbol := Document_Symbol_Transfer_Data{name = strings.clone(name, allocator), fs_path = strings.clone(path, allocator)}
		symbol.kind = integer(o, "kind").? or_else 0
		if range, has_range := base.js_object_get(o, "range").(^base.Js_Object); has_range {
			symbol.start_line_number = integer(range, "startLineNumber").? or_else 0
			symbol.start_column = integer(range, "startColumn").? or_else 0
			symbol.end_line_number = integer(range, "endLineNumber").? or_else 0
			symbol.end_column = integer(range, "endColumn").? or_else 0
		}
		append(&out, symbol)
	}
	return out[:]
}

// A marker, or only its file.
Marker_Transfer_Data :: struct {
	resource: base.Uri,
	marker:   Maybe(Marker),
}

// Upstream's JSON for CODE_DATA_TRANSFER_MARKERS. Owned by the caller.
markers_to_drag_data :: proc(markers: []Marker_Transfer_Data, allocator := context.allocator) -> string {
	temp := context.temp_allocator
	list := base.js_array_create(temp)
	for item in markers {
		o := base.js_object_create(temp)
		m, has_marker := item.marker.?
		if !has_marker {
			base.js_object_set(o, "uri", uri_to_js(item.resource, temp))
			append(&list.items, o)
			continue
		}
		base.js_object_set(o, "owner", base.js_string(m.owner, temp))
		base.js_object_set(o, "resource", uri_to_js(m.resource, temp))
		base.js_object_set(o, "severity", f64(m.severity))
		base.js_object_set(o, "message", base.js_string(m.message, temp))
		if m.source != "" do base.js_object_set(o, "source", base.js_string(m.source, temp))
		if target, ok := m.code.target.?; ok {
			code := base.js_object_create(temp)
			base.js_object_set(code, "value", base.js_string(m.code.value, temp))
			base.js_object_set(code, "target", uri_to_js(target, temp))
			base.js_object_set(o, "code", code)
		} else if m.code.value != "" {
			base.js_object_set(o, "code", base.js_string(m.code.value, temp))
		}
		base.js_object_set(o, "startLineNumber", f64(m.start_line_number))
		base.js_object_set(o, "startColumn", f64(m.start_column))
		base.js_object_set(o, "endLineNumber", f64(m.end_line_number))
		base.js_object_set(o, "endColumn", f64(m.end_column))
		append(&list.items, o)
	}
	return base.js_value_stringify(list, allocator = allocator)
}

// ok is false when the drag has no markers. Everything is allocated with `allocator`; free it as a whole.
extract_marker_drop_data :: proc(e: Drag_Data, allocator := context.temp_allocator) -> (markers: []Marker_Transfer_Data, ok: bool) {
	raw := e.get_data(e.data, CODE_DATA_TRANSFER_MARKERS)
	if raw == "" do return nil, false
	value, valid := parse_json(raw)
	list, is_array := value.(^base.Js_Array)
	if !valid || !is_array do return nil, false
	out := make([dynamic]Marker_Transfer_Data, allocator)
	for item in list.items {
		o := item.(^base.Js_Object) or_continue
		if uri, has_uri := uri_from_js(base.js_object_get(o, "uri"), allocator); has_uri {
			append(&out, Marker_Transfer_Data{resource = uri})
			continue
		}
		resource := uri_from_js(base.js_object_get(o, "resource"), allocator) or_continue
		text :: proc(from: ^base.Js_Object, key: string, a: runtime.Allocator) -> string {
			s, _ := base.js_object_get(from, key).(string)
			return strings.clone(s, a)
		}
		m := Marker{owner = text(o, "owner", allocator), resource = resource}
		m.message = text(o, "message", allocator)
		m.source = text(o, "source", allocator)
		switch integer(o, "severity").? or_else 1 {
		case 8: m.severity = .Error
		case 4: m.severity = .Warning
		case 2: m.severity = .Info
		case: m.severity = .Hint
		}
		#partial switch code in base.js_object_get(o, "code") {
		case string: m.code.value = strings.clone(code, allocator)
		case ^base.Js_Object:
			m.code.value = text(code, "value", allocator)
			if target, has_target := uri_from_js(base.js_object_get(code, "target"), allocator); has_target do m.code.target = target
		}
		m.start_line_number = integer(o, "startLineNumber").? or_else 0
		m.start_column = integer(o, "startColumn").? or_else 0
		m.end_line_number = integer(o, "endLineNumber").? or_else 0
		m.end_column = integer(o, "endColumn").? or_else 0
		append(&out, Marker_Transfer_Data{resource, m})
	}
	return out[:], true
}
