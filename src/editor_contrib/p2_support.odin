// Written for Hypercode: helpers shared by message, hover, code actions, code lens, inlay hints, marker navigation, color picker,
// unicode highlighter and floating menu. No upstream counterpart.
package editor_contrib

import "base:runtime"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"

@(private)
P2_WEIGHT :: int(platform.Keybinding_Weight.Editor_Contrib)

@(private)
p2_heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

@(private)
p2_new :: proc($T: typeid) -> ^T {return new(T, p2_heap())}

@(private)
p2_clone :: proc(s: string) -> string {return strings.clone(s, p2_heap())}

@(private)
p2_delete :: proc(s: string) {delete(s, p2_heap())}

@(private)
p2_assign :: proc(dst: ^string, s: string) {
	old := dst^
	dst^ = p2_clone(s)
	p2_delete(old)
}

@(private)
p2_utf16 :: proc(s: string, allocator := context.temp_allocator) -> string16 {return base.string_to_utf16(s, allocator)}

@(private)
p2_utf8 :: proc(s: string16, allocator := context.temp_allocator) -> string {return base.utf16_to_string(s, allocator)}

// Frees after the running callbacks have returned.
@(private)
p2_free_later :: proc(p: rawptr) {
	base.set_timeout(0, p, proc(data: rawptr) {free(data, p2_heap())})
}

// Gives up a node that was retained: it leaves its parent, and goes away with its listeners unless somebody else retains it.
@(private)
p2_release_node :: proc(node: ^^dom.Element) {
	n := node^
	if n == nil do return
	node^ = nil
	if n.parent != nil do dom.remove(n)
	dom.node_release(n)
}

@(private)
p2_done :: proc() -> ^base.Promise(struct{}) {return base.promise_resolved(struct{}{})}

@(private)
p2_features :: proc(services: ^platform.Services) -> ^ec.Language_Features_Service {
	return platform.services_get(services, ec.Language_Features_Service)
}

@(private)
p2_position :: proc(editor: ^eb.Code_Editor) -> ec.Position {
	return eb.code_editor_get_position(editor).? or_else ec.Position{1, 1}
}

@(private)
p2_doc :: proc(editor: ^eb.Code_Editor) -> ^dom.Document {return editor.dom_element.doc}

// Subscribes and keeps the subscription in `store`.
@(private)
p2_listen :: proc(store: ^base.Disposable_Store, e: ^base.Emitter($T), data: rawptr, call: proc(data: rawptr, event: T)) {
	base.store_add(store, base.subscribe(e, data, call))
}

@(private)
p2_dom_listen :: proc(store: ^base.Disposable_Store, n: ^dom.Node, type: dom.Event_Type, data: rawptr, call: proc(data: rawptr, e: ^dom.Event), options := dom.Listener_Options{}) {
	base.store_add(store, dom.add_listener(n, type, data, call, options))
}

// ---- results of commands ----

@(private)
p2_range_to_js :: proc(range: ec.Range, allocator: runtime.Allocator) -> base.Js_Value {
	o := base.js_object_create(allocator)
	base.js_object_set(o, "startLineNumber", f64(range.start_line_number))
	base.js_object_set(o, "startColumn", f64(range.start_column))
	base.js_object_set(o, "endLineNumber", f64(range.end_line_number))
	base.js_object_set(o, "endColumn", f64(range.end_column))
	return o
}

@(private)
p2_range_from_js :: proc(value: base.Js_Value) -> (range: ec.Range, ok: bool) {
	o := value.(^base.Js_Object) or_return
	range.start_line_number = int(base.js_object_get(o, "startLineNumber").(f64) or_return)
	range.start_column = int(base.js_object_get(o, "startColumn").(f64) or_return)
	range.end_line_number = int(base.js_object_get(o, "endLineNumber").(f64) or_return)
	range.end_column = int(base.js_object_get(o, "endColumn").(f64) or_return)
	return range, true
}

@(private)
p2_markdown_to_js :: proc(m: base.Markdown_String, allocator: runtime.Allocator) -> base.Js_Value {
	o := base.js_object_create(allocator)
	base.js_object_set(o, "value", base.js_string(m.value, allocator))
	switch trust in m.is_trusted {
	case bool: base.js_object_set(o, "isTrusted", trust)
	case base.Markdown_String_Trusted_Options:
		options, commands := base.js_object_create(allocator), base.js_array_create(allocator)
		for command in trust.enabled_commands do append(&commands.items, base.js_string(command, allocator))
		base.js_object_set(options, "enabledCommands", commands)
		base.js_object_set(o, "isTrusted", options)
	}
	if m.support_theme_icons do base.js_object_set(o, "supportThemeIcons", true)
	if m.support_html do base.js_object_set(o, "supportHtml", true)
	return o
}

@(private)
p2_command_to_js :: proc(c: ec.Command, allocator: runtime.Allocator) -> base.Js_Value {
	o := base.js_object_create(allocator)
	base.js_object_set(o, "id", base.js_string(c.id, allocator))
	base.js_object_set(o, "title", base.js_string(c.title, allocator))
	if c.tooltip != "" do base.js_object_set(o, "tooltip", base.js_string(c.tooltip, allocator))
	if len(c.arguments) > 0 {
		arguments := base.js_array_create(allocator)
		for argument in c.arguments do append(&arguments.items, base.js_value_clone(argument, allocator))
		base.js_object_set(o, "arguments", arguments)
	}
	return o
}

// ---- elements ----

// `innerText`: with line breaks between blocks.
@(private)
p2_inner_text :: proc(el: ^dom.Element, allocator := context.temp_allocator) -> string {
	return base.utf16_to_string(dom.range_text(dom.range_of_contents(el), context.temp_allocator), allocator)
}

@(private)
p2_set_tab_index :: proc(el: ^dom.Element, index: string) {dom.set_attribute(el, "tabindex", index)}

// The label of the keybinding of a command; "" if it has none.
@(private)
p2_keybinding_label :: proc(services: ^platform.Services, command_id: string, aria := false, allocator := context.temp_allocator) -> string {
	if services.keybindings == nil || command_id == "" do return ""
	keybinding, ok := platform.keybinding_service_lookup_keybinding(services.keybindings, command_id).?
	if !ok do return ""
	defer if keybinding.destroy != nil do keybinding.destroy(keybinding.data)
	label := keybinding.get_aria_label(keybinding.data, allocator) if aria else keybinding.get_label(keybinding.data, allocator)
	return label.? or_else ""
}

// A tooltip through the hover service. The content is copied.
@(private)
p2_managed_hover :: proc(services: ^platform.Services, target: ^dom.Element, content: ui.Managed_Hover_Content, placement := ui.Hover_Placement.Element) -> ui.Managed_Hover {
	hovers := platform.services_get(services, pui.Hover_Service)
	if hovers == nil do return {}
	return pui.hover_service_setup_managed_hover(hovers, ui.get_default_hover_delegate(placement), target, content)
}

@(private)
p2_managed_hover_disposable :: proc(h: ui.Managed_Hover) -> base.Disposable {
	return base.to_disposable(h.data, h.dispose) if h.dispose != nil else {}
}

// ---- events ----

// A mouse event that is looked at later. What is under the mouse is found again then, because the text may have changed.
@(private)
P2_Kept_Mouse_Event :: struct {
	is_set: bool,
	event:  ui.Standard_Mouse_Event, // `target` is retained, `browser_event` nil
}

@(private)
p2_kept_mouse_event_set :: proc(k: ^P2_Kept_Mouse_Event, e: eb.Editor_Mouse_Event) {
	target := e.event.target
	if target != nil do dom.node_retain(target)
	p2_kept_mouse_event_clear(k)
	k^ = {true, e.event^}
	k.event.browser_event = nil
}

@(private)
p2_kept_mouse_event_clear :: proc(k: ^P2_Kept_Mouse_Event) {
	target := k.event.target
	k^ = {}
	if target != nil do dom.node_release(target)
}

// The event borrows from `k`.
@(private)
p2_kept_mouse_event_get :: proc(k: ^P2_Kept_Mouse_Event, editor: ^eb.Code_Editor) -> (e: eb.Editor_Mouse_Event, ok: bool) {
	if !k.is_set do return
	e.event = &k.event
	e.target = eb.code_editor_get_target_at_client_point(editor, k.event.posx, k.event.posy).? or_return
	return e, true
}

@(private)
p2_platform_keyboard_event :: proc(e: ^ui.Standard_Keyboard_Event) -> platform.Keyboard_Event {
	return {
		modifiers     = {ctrl_key = e.ctrl_key, shift_key = e.shift_key, alt_key = e.alt_key, meta_key = e.meta_key},
		alt_graph_key = e.alt_graph_key,
		key_code      = e.key_code,
		code          = e.code,
	}
}

// ---- commands ----

// Runs a command with its arguments. The caller releases the promise.
@(private)
p2_execute_command :: proc(services: ^platform.Services, command: ec.Command) -> ^base.Promise(base.Js_Value) {
	arguments := make([]any, len(command.arguments), context.temp_allocator)
	for &argument, i in command.arguments do arguments[i] = argument
	return platform.command_service_execute_command(services.commands, command.id, ..arguments)
}

// The result is valid during the call of the command.
@(private)
p2_uri_from_arg :: proc(arg: any) -> (uri: base.Uri, ok: bool) {
	switch v in arg {
	case base.Uri: return v, true
	case ^base.Uri: return v^, true
	case string: return base.uri_parse(v, allocator = context.temp_allocator), true
	case base.Js_Value:
		text := v.(string) or_return
		return base.uri_parse(text, allocator = context.temp_allocator), true
	}
	return
}

@(private)
p2_selection_from_js :: proc(o: ^base.Js_Object) -> (selection: ec.Selection, ok: bool) {
	return ec.selection_create(
			int(base.js_object_get(o, "selectionStartLineNumber").(f64) or_return),
			int(base.js_object_get(o, "selectionStartColumn").(f64) or_return),
			int(base.js_object_get(o, "positionLineNumber").(f64) or_return),
			int(base.js_object_get(o, "positionColumn").(f64) or_return),
		), true
}

// JavaScript's `\s`
@(private)
p2_is_white_space :: proc(c: u16) -> bool {
	switch c {
	case 0x09 ..= 0x0D, 0x20, 0xA0, 0x1680, 0x2000 ..= 0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF: return true
	}
	return false
}

// Registers settings that upstream registers next to a feature, below the settings of the editor. `json`: an object from setting ids to
// JSON schemas. All of them can be overridden per language.
@(private)
p2_register_settings :: proc(json: string) {
	context.allocator = p2_heap()
	node := platform.configuration_node_create(ec.EDITOR_CONFIGURATION_ID, ec.EDITOR_CONFIGURATION_TITLE, ec.EDITOR_CONFIGURATION_ORDER, ec.EDITOR_CONFIGURATION_SCOPE)
	schema := eb.command_argument_schema_create(json) // an object schema with `properties`
	cursor: base.Js_Map_Cursor
	for key, property in base.js_map_next(&schema.properties, &cursor) {
		platform.configuration_node_add_property(node, key, {json = property^, scope = .Language_Overridable})
	}
	platform.configuration_registry_register_configuration(platform.get_configuration_registry(), node)
}

// The description of a command, which the registries keep a pointer to. The text must be constant.
@(private)
p2_metadata :: proc(description: string, args_schema := "") -> ^platform.Command_Metadata {
	m := p2_new(platform.Command_Metadata)
	m.description = description
	if args_schema != "" {
		m.args = make([]platform.Command_Argument, 1, p2_heap())
		m.args[0] = {name = "args", schema = eb.command_argument_schema_create(args_schema)}
	}
	return m
}

// ---- markers ----

@(private)
p2_marker_clone :: proc(marker: platform.Marker) -> (result: platform.Marker) {
	result.owner = p2_clone(marker.owner)
	result.resource = base.uri_clone(marker.resource, p2_heap())
	result.data = platform.marker_data_clone(marker.data, p2_heap())
	return
}

@(private)
p2_marker_delete :: proc(marker: platform.Marker) {
	p2_delete(marker.owner)
	base.uri_destroy(marker.resource, p2_heap())
	platform.marker_data_destroy(marker.data, p2_heap())
}

@(private)
p2_markers_clone :: proc(markers: []platform.Marker) -> []platform.Marker {
	result := make([]platform.Marker, len(markers), p2_heap())
	for marker, i in markers do result[i] = p2_marker_clone(marker)
	return result
}

@(private)
p2_markers_delete :: proc(markers: []platform.Marker) {
	for marker in markers do p2_marker_delete(marker)
	delete(markers, p2_heap())
}

@(private)
p2_marker_range :: proc(marker: platform.Marker_Data) -> ec.Range {
	return {marker.start_line_number, marker.start_column, marker.end_line_number, marker.end_column}
}

// ---- opening ----

@(private = "file")
Opening :: struct {
	resource: base.Uri, // owned
	options:  platform.Text_Editor_Options,
}

@(private = "file")
opening_create :: proc(resource: base.Uri, selection: Maybe(ec.Range)) -> ^Opening {
	o := p2_new(Opening)
	o.resource = base.uri_clone(resource, p2_heap())
	if range, ok := selection.?; ok do o.options.selection = platform.Text_Editor_Selection {
		start_line_number = range.start_line_number,
		start_column      = range.start_column,
		end_line_number   = range.end_line_number,
		end_column        = range.end_column,
	}
	return o
}

@(private = "file")
opening_destroy :: proc(data: rawptr) {
	o := cast(^Opening)data
	base.uri_destroy(o.resource, p2_heap())
	free(o, p2_heap())
}

// Opens a link from outside, such as the documentation of a problem. The opener decides whether it may; commands do not run.
@(private)
p2_open :: proc(services: ^platform.Services, uri: base.Uri, selection: Maybe(ec.Range) = nil, from_user_gesture := false) {
	if services.opener == nil do return
	o := opening_create(uri, selection)
	options := platform.Open_Options{from_user_gesture = from_user_gesture}
	if selection != nil do options.editor_options = &o.options
	opening := platform.opener_service_open(services.opener, o.resource, options)
	base.promise_then(opening, o, proc(data: rawptr, _: bool, err: base.Error) {
		if err != nil && !base.is_cancellation_error(err) do base.on_unexpected_error(err)
		opening_destroy(data)
	}, opening_destroy)
	base.promise_release(opening)
}

// Opens a document in an editor, beside `source` if possible. The caller releases the promise, which resolves to nil when nobody can open
// it.
@(private)
p2_open_code_editor :: proc(source: ^eb.Code_Editor, resource: base.Uri, selection: ec.Range, pinned: bool, reveal := platform.Text_Editor_Selection_Reveal_Type{}) -> ^base.Promise(^eb.Code_Editor) {
	editors := platform.services_get(source.services, eb.Code_Editor_Service)
	if editors == nil do return base.promise_resolved((^eb.Code_Editor)(nil))
	o := opening_create(resource, selection)
	o.options.pinned = pinned
	o.options.reveal_if_opened = true
	o.options.selection_reveal_type = reveal
	opening := eb.code_editor_service_open_code_editor(editors, {o.resource, &o.options}, source)
	base.promise_finally(opening, o, opening_destroy, opening_destroy)
	return opening
}

@(private = "file")
Running_Command :: struct {
	services: ^platform.Services,
	command:  ec.Command, // owned
	source:   string, // owned
}

// Runs a command of a provider, of which it makes a copy: the command may well take its origin away. Errors are shown to the user, as coming from
// `source`.
@(private)
p2_run_command :: proc(services: ^platform.Services, command: ec.Command, source := "") {
	r := p2_new(Running_Command)
	r^ = {services, ec.command_clone(command, p2_heap()), p2_clone(source)}
	destroy :: proc(data: rawptr) {
		self := cast(^Running_Command)data
		ec.command_destroy(self.command, p2_heap())
		p2_delete(self.source)
		free(self, p2_heap())
	}
	running := p2_execute_command(services, r.command)
	base.promise_then(running, r, proc(data: rawptr, _: base.Js_Value, err: base.Error) {
		self := cast(^Running_Command)data
		if n := self.services.notification; err != nil && n != nil {
			message := platform.Notification{severity = .Error, message = base.get_error_message(err)}
			if self.source != "" do message.source = platform.Notification_Source{self.source, self.source}
			n.notify(n.data, message)
		}
		destroy(self)
	}, destroy)
	base.promise_release(running)
}
