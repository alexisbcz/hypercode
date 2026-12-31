// Ported from vscode/src/vs/editor/browser/editorExtensions.ts (MIT)
//
// Commands, actions and contributions of the editor. Nothing registers itself: each feature has a `register_*` proc that the
// application calls once at startup, after register_editor_context_keys and before the services are created. The registries live
// until editor_extensions_shutdown; all strings and metadata are borrowed for that long, option slices only for the call.
package editor_browser

import "base:runtime"
import "core:slice"
import "hc:base"
import ui "hc:base_ui"
import ec "hc:editor_common"
import "hc:platform"

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

Editor_Contribution_Instantiation :: enum u8 {
	// Created with the editor. Only these can save and restore view state.
	Eager,
	// At the latest 50 ms after the first render of a model; sooner in idle time, or when it is asked for.
	After_First_Render,
	// Before the editor emits events of the user (mouse, keyboard); sooner in idle time, or when it is asked for.
	Before_First_Interaction,
	// In idle time, at the latest 5000 ms after the creation of the editor; sooner when it is asked for.
	Eventually,
	// Only when it is asked for.
	Lazy,
}

Editor_Contribution_Description :: struct {
	id:            string,
	// The contribution belongs to the editor, which calls `dispose`. The services are in `editor.services`.
	create:        proc(editor: ^Code_Editor) -> ec.Editor_Contribution,
	instantiation: Editor_Contribution_Instantiation,
}

// ---------------------------------------------------------------------------------------------------------------------
// Command

Command_Keybinding_Options :: struct {
	using keys: platform.Keybindings,
	kb_expr:    ^platform.Context_Key_Expression,
	weight:     int, // platform.Keybinding_Weight plus something
	args:       base.Js_Value,
}

Command_Menu_Options :: struct {
	menu_id:        platform.Menu_Id,
	group:          string,
	order:          f64,
	when_:          ^platform.Context_Key_Expression,
	title:          string,
	mnemonic_title: string, // the title with "&&" before the mnemonic
	icon:           platform.Icon,
}

Command_Options :: struct {
	id:           string,
	precondition: ^platform.Context_Key_Expression,
	kb_opts:      []Command_Keybinding_Options,
	metadata:     ^platform.Command_Metadata,
	menu_opts:    []Command_Menu_Options,
}

// Registers a command with its menu items and keybindings, for good. `Command.register`.
register_extension_command :: proc(opts: Command_Options, data: rawptr, handler: platform.Command_Handler) {
	for item in opts.menu_opts {
		_ = platform.menu_registry_append_menu_item(item.menu_id, platform.Menu_Item{
			group   = item.group,
			command = {
				id           = opts.id,
				title        = platform.command_title(item.title, item.mnemonic_title),
				icon         = item.icon,
				precondition = opts.precondition,
			},
			when_   = item.when_,
			order   = item.order,
		})
	}
	for kb in opts.kb_opts {
		platform.register_keybinding_rule_forever({
			keys   = kb.keys,
			id     = opts.id,
			weight = kb.weight,
			args   = kb.args,
			when_  = and(kb.kb_expr, opts.precondition),
		})
	}
	_ = platform.commands_registry_register_command(platform.Command{
		id       = opts.id,
		data     = data,
		handler  = handler,
		metadata = opts.metadata,
	})
}

@(private = "file")
and :: proc(a, b: ^platform.Context_Key_Expression) -> ^platform.Context_Key_Expression {
	if a == nil do return b
	if b == nil do return a
	return platform.context_key_expr_and(a, b)
}

// Builds the schema of a command argument from JSON text with the keywords `type`, `required`, `properties`, `items`, `enum`,
// `default` and `description`. It lives until the process ends, like the command.
command_argument_schema_create :: proc(json: string) -> ^base.Json_Schema {
	context.allocator = heap()
	value := base.json_parse(json)
	return schema_from_js(value)
}

@(private = "file")
schema_from_js :: proc(value: base.Js_Value) -> ^base.Json_Schema {
	object, is_object := value.(^base.Js_Object)
	if !is_object do return nil
	type_of_name :: proc(v: base.Js_Value) -> (t: base.Json_Schema_Type, ok: bool) {
		switch v.(string) or_else "" {
		case "string": return .String, true
		case "number": return .Number, true
		case "integer": return .Integer, true
		case "boolean": return .Boolean, true
		case "null": return .Null, true
		case "array": return .Array, true
		case "object": return .Object, true
		}
		return
	}
	s := new(base.Json_Schema)
	type := base.js_object_get(object, "type")
	if list, is_list := type.(^base.Js_Array); is_list {
		for item in list.items do if t, ok := type_of_name(item); ok do s.type += {t}
	} else if t, ok := type_of_name(type); ok {
		s.type = {t}
	}
	if text, ok := base.js_object_get(object, "description").(string); ok do s.description = text
	s.default = base.js_object_get(object, "default")
	if list, ok := base.js_object_get(object, "enum").(^base.Js_Array); ok do s.enum_ = list.items[:]
	if list, ok := base.js_object_get(object, "required").(^base.Js_Array); ok {
		s.required = make([]string, len(list.items))
		for item, i in list.items do s.required[i] = item.(string) or_else ""
	}
	if items := schema_from_js(base.js_object_get(object, "items")); items != nil do s.items = items
	if properties, ok := base.js_object_get(object, "properties").(^base.Js_Object); ok {
		base.js_map_init(&s.properties)
		cursor: base.Js_Map_Cursor
		for key, property in base.js_map_next(&properties.props, &cursor) do base.js_map_set(&s.properties, key, schema_from_js(property))
	}
	return s
}

@(private = "file")
to_js_result :: proc(p: ^base.Promise(struct{})) -> ^base.Promise(base.Js_Value) {
	if p == nil do return nil
	defer base.promise_release(p)
	result := platform.command_result_create()
	base.promise_then(p, base.promise_retain(result), proc(data: rawptr, _: struct{}, err: base.Error) {
		out := cast(^base.Promise(base.Js_Value))data
		if err != nil do base.promise_reject(out, err)
		else do base.promise_resolve(out, nil)
		base.promise_release(out)
	}, proc(data: rawptr) {base.promise_release(cast(^base.Promise(base.Js_Value))data)})
	return result
}

// ---------------------------------------------------------------------------------------------------------------------
// Multi_Command

// One way to run a command. Returns handled = true if it did; that stops the others. The promise may be nil.
Command_Implementation :: proc(data: rawptr, services: ^platform.Services, args: base.Js_Value) -> (handled: bool, promise: ^base.Promise(struct{}))

@(private = "file")
Command_Implementation_Registration :: struct {
	command:        ^Multi_Command,
	priority:       int,
	name:           string,
	data:           rawptr,
	implementation: Command_Implementation,
	when_:          ^platform.Context_Key_Expression,
}

// A command that others implement. The first implementation that handles it wins.
Multi_Command :: struct {
	id:              string,
	implementations: [dynamic]^Command_Implementation_Registration,
}

@(private = "file")
run_multi_command :: proc(data: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
	command := cast(^Multi_Command)data
	arg := platform.command_arg_js(args, 0)
	// An implementation may remove itself
	implementations := slice.clone(command.implementations[:], context.temp_allocator)
	for impl in implementations {
		if impl.when_ != nil {
			ctx := platform.context_key_service_get_context(services.context_keys, ui.get_active_element())
			if !platform.context_key_expression_evaluate(impl.when_, ctx) do continue
		}
		if handled, promise := impl.implementation(impl.data, services, arg); handled do return to_js_result(promise)
	}
	return nil
}

register_multi_command :: proc(opts: Command_Options) -> ^Multi_Command {
	command := new(Multi_Command, heap())
	command.id = opts.id
	command.implementations.allocator = heap()
	register_extension_command(opts, command, run_multi_command)
	append(&registry().multi_commands, command)
	return command
}

// Registers another command that does the same as `command`. `ProxyCommand`.
register_proxy_command :: proc(command: ^Multi_Command, opts: Command_Options) {
	register_extension_command(opts, command, run_multi_command)
}

// A higher priority gets to be looked at first.
multi_command_add_implementation :: proc(
	command: ^Multi_Command,
	priority: int,
	name: string,
	data: rawptr,
	implementation: Command_Implementation,
	when_: ^platform.Context_Key_Expression = nil,
) -> base.Disposable {
	r := new(Command_Implementation_Registration, heap())
	r^ = {command, priority, name, data, implementation, when_}
	append(&command.implementations, r)
	slice.stable_sort_by(command.implementations[:], proc(a, b: ^Command_Implementation_Registration) -> bool {return a.priority > b.priority})
	return base.to_disposable(r, proc(data: rawptr) {
		self := cast(^Command_Implementation_Registration)data
		if index, found := slice.linear_search(self.command.implementations[:], self); found do ordered_remove(&self.command.implementations, index)
		free(self, heap())
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Editor commands

// `args` is the first argument of the command, borrowed for the call. nil means "done"; otherwise return a promise reference.
// Upstream's `bindToContribution` is a runner that looks its contribution up in the editor first.
Editor_Command_Runner :: proc(data: rawptr, services: ^platform.Services, editor: ^Code_Editor, args: base.Js_Value) -> ^base.Promise(struct{})

Editor_Command :: struct {
	id:           string,
	precondition: ^platform.Context_Key_Expression,
	data:         rawptr,
	run:          Editor_Command_Runner,
}

// The editor with text focus, or else the active one. May be nil.
get_focused_or_active_code_editor :: proc(services: ^platform.Services) -> ^Code_Editor {
	s := platform.services_get(services, Code_Editor_Service)
	if s == nil do return nil
	if editor := code_editor_service_get_focused_code_editor(s); editor != nil do return editor
	return code_editor_service_get_active_code_editor(s)
}

// Runs something on the focused or active editor if the precondition holds there. `EditorCommand.runEditorCommand`.
run_editor_command :: proc(
	services: ^platform.Services,
	args: base.Js_Value,
	precondition: ^platform.Context_Key_Expression,
	data: rawptr,
	runner: Editor_Command_Runner,
) -> ^base.Promise(struct{}) {
	editor := get_focused_or_active_code_editor(services)
	if editor == nil do return nil // well, at least we tried...
	if !platform.context_key_service_context_matches_rules(editor.context_key_service, precondition) do return nil
	return runner(data, services, editor, args)
}

@(private = "file")
run_registered_editor_command :: proc(data: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
	command := cast(^Editor_Command)data
	return to_js_result(run_editor_command(services, platform.command_arg_js(args, 0), command.precondition, command.data, command.run))
}

// The editor also runs these commands through code_editor_trigger.
register_editor_command :: proc(opts: Command_Options, data: rawptr, run: Editor_Command_Runner) -> ^Editor_Command {
	command := new(Editor_Command, heap())
	command^ = {opts.id, opts.precondition, data, run}
	register_extension_command(opts, command, run_registered_editor_command)
	registry().editor_commands[command.id] = command
	append(&registry().owned_commands, command)
	return command
}

// ---------------------------------------------------------------------------------------------------------------------
// Editor actions

Editor_Action_Context_Menu_Options :: struct {
	group:   string,
	order:   f64,
	when_:   ^platform.Context_Key_Expression,
	menu_id: platform.Menu_Id, // "" = the context menu of the editor
	title:   string, // "" = the label
}

Editor_Action_Options :: struct {
	using command:     Command_Options,
	label:             string,
	alias:             string, // the English label; "" = the label
	context_menu_opts: []Editor_Action_Context_Menu_Options,
}

// A command with a label, which code_editor_get_action finds. Upstream's class `EditorAction`.
Editor_Action_Description :: struct {
	using command: Editor_Command,
	label:         string,
	alias:         string,
	metadata:      ^platform.Command_Metadata,
}

register_editor_action :: proc(opts: Editor_Action_Options, data: rawptr, run: Editor_Command_Runner) -> ^Editor_Action_Description {
	action := new(Editor_Action_Description, heap())
	action.command = {opts.id, opts.precondition, data, run}
	action.label = opts.label
	action.alias = opts.alias != "" ? opts.alias : opts.label
	action.metadata = opts.metadata

	command := opts.command
	menus := make([dynamic]Command_Menu_Options, 0, len(opts.menu_opts) + len(opts.context_menu_opts), context.temp_allocator)
	append(&menus, ..opts.menu_opts)
	for item in opts.context_menu_opts {
		append(&menus, Command_Menu_Options{
			menu_id = item.menu_id != "" ? item.menu_id : platform.MENU_EDITOR_CONTEXT,
			group   = item.group,
			order   = item.order,
			when_   = and(opts.precondition, item.when_),
			title   = item.title != "" ? item.title : opts.label,
		})
	}
	command.menu_opts = menus[:]
	register_extension_command(command, &action.command, run_registered_editor_command)
	append(&registry().editor_actions, action)
	return action
}

Editor_Action_Implementation :: proc(data: rawptr, services: ^platform.Services, editor: ^Code_Editor, args: base.Js_Value) -> (handled: bool, promise: ^base.Promise(struct{}))

@(private = "file")
Editor_Action_Implementation_Registration :: struct {
	action:         ^Multi_Editor_Action,
	priority:       int,
	data:           rawptr,
	implementation: Editor_Action_Implementation,
}

// An action that others implement. The first implementation that handles it wins.
Multi_Editor_Action :: struct {
	action:          ^Editor_Action_Description,
	implementations: [dynamic]^Editor_Action_Implementation_Registration,
}

register_multi_editor_action :: proc(opts: Editor_Action_Options) -> ^Multi_Editor_Action {
	multi := new(Multi_Editor_Action, heap())
	multi.implementations.allocator = heap()
	multi.action = register_editor_action(opts, multi, proc(data: rawptr, services: ^platform.Services, editor: ^Code_Editor, args: base.Js_Value) -> ^base.Promise(struct{}) {
		self := cast(^Multi_Editor_Action)data
		implementations := slice.clone(self.implementations[:], context.temp_allocator)
		for impl in implementations {
			if handled, promise := impl.implementation(impl.data, services, editor, args); handled do return promise
		}
		return nil
	})
	append(&registry().multi_actions, multi)
	return multi
}

// A higher priority gets to be looked at first.
multi_editor_action_add_implementation :: proc(action: ^Multi_Editor_Action, priority: int, data: rawptr, implementation: Editor_Action_Implementation) -> base.Disposable {
	r := new(Editor_Action_Implementation_Registration, heap())
	r^ = {action, priority, data, implementation}
	append(&action.implementations, r)
	slice.stable_sort_by(action.implementations[:], proc(a, b: ^Editor_Action_Implementation_Registration) -> bool {return a.priority > b.priority})
	return base.to_disposable(r, proc(data: rawptr) {
		self := cast(^Editor_Action_Implementation_Registration)data
		if index, found := slice.linear_search(self.action.implementations[:], self); found do ordered_remove(&self.action.implementations, index)
		free(self, heap())
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Editor actions that are menu actions

// Gets all arguments and can return a value, see platform.command_result.
Editor_Action2_Runner :: proc(data: rawptr, services: ^platform.Services, editor: ^Code_Editor, args: []any) -> ^base.Promise(base.Js_Value)

@(private = "file")
Editor_Action2 :: struct {
	precondition: ^platform.Context_Key_Expression,
	data:         rawptr,
	run:          Editor_Action2_Runner,
}

// Like platform.register_action2 for an action that needs an editor. `desc.data` and `desc.run` are not used. `EditorAction2`.
register_editor_action2 :: proc(desc: platform.Action2, data: rawptr, run: Editor_Action2_Runner) -> base.Disposable {
	Registration :: struct {
		using action: Editor_Action2,
		registration: base.Disposable,
	}
	r := new(Registration, heap())
	r.action = {desc.precondition, data, run}
	d := desc
	d.data = r
	d.run = proc(data: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
		self := cast(^Registration)data
		editor := get_focused_or_active_code_editor(services)
		if editor == nil do return nil // well, at least we tried...
		if !platform.context_key_service_context_matches_rules(editor.context_key_service, self.precondition) do return nil
		return self.run(self.data, services, editor, args)
	}
	r.registration = platform.register_action2(d)
	return base.to_disposable(r, proc(data: rawptr) {
		self := cast(^Registration)data
		base.dispose(&self.registration)
		free(self, heap())
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Commands on a model and a position

// `args` are the arguments after the position, borrowed for the call.
Model_And_Position_Handler :: proc(services: ^platform.Services, model: ^ec.Text_Model, position: ec.Position, args: []base.Js_Value) -> ^base.Promise(base.Js_Value)

// { lineNumber, column }
position_from_js_value :: proc(value: base.Js_Value) -> (position: ec.Position, ok: bool) {
	object := value.(^base.Js_Object) or_return
	position.line_number = int(base.js_object_get(object, "lineNumber").(f64) or_return)
	position.column = int(base.js_object_get(object, "column").(f64) or_return)
	return position, true
}

// A command whose first two arguments are a resource (a base.Uri or its text) and a position (an editor_common.Position or its JS
// form). A document that is not open is opened for the call.
register_model_and_position_command :: proc(id: string, handler: Model_And_Position_Handler) -> base.Disposable {
	return platform.commands_registry_register_command(id, rawptr(handler), proc(data: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
		call := cast(Model_And_Position_Handler)data
		if len(args) < 2 do return base.promise_rejected(base.Js_Value, base.error_create("Expected a resource and a position"))
		resource: base.Uri
		switch v in args[0] {
		case base.Uri: resource = v
		case ^base.Uri: resource = v^
		case string: resource = base.uri_parse(v, allocator = context.temp_allocator)
		case base.Js_Value:
			text, is_text := v.(string)
			if !is_text do return base.promise_rejected(base.Js_Value, base.error_create("Expected a resource"))
			resource = base.uri_parse(text, allocator = context.temp_allocator)
		case: return base.promise_rejected(base.Js_Value, base.error_create("Expected a resource"))
		}
		position, is_position := args[1].(ec.Position)
		if !is_position do position, is_position = position_from_js_value(platform.command_arg_js(args, 1))
		if !is_position do return base.promise_rejected(base.Js_Value, base.error_create("Expected a position"))
		rest := make([]base.Js_Value, len(args) - 2, context.temp_allocator)
		for &value, i in rest do value = platform.command_arg_js(args, i + 2)

		if models := platform.services_get(services, ec.Model_Service); models != nil {
			if model := ec.model_service_get_model(models, resource); model != nil do return call(services, model, position, rest)
		}
		documents := platform.services_get(services, ec.Text_Model_Service)
		if documents == nil do return base.promise_rejected(base.Js_Value, base.error_create("The document is not open"))

		Pending :: struct {
			services:  ^platform.Services,
			handler:   Model_And_Position_Handler,
			position:  ec.Position,
			args:      []base.Js_Value,
			reference: ^base.Promise(^ec.Resolved_Text_Editor_Model),
			result:    ^base.Promise(base.Js_Value),
		}
		p := new(Pending, heap())
		p.services, p.handler, p.position = services, call, position
		p.args = make([]base.Js_Value, len(rest), heap())
		for value, i in rest do p.args[i] = base.js_value_clone(value, heap())
		p.reference = documents.create_model_reference(documents.data, resource)
		p.result = platform.command_result_create()
		finish :: proc(p: ^Pending) {
			base.promise_release(p.reference)
			base.promise_release(p.result)
			for value in p.args do base.js_value_destroy(value, heap())
			delete(p.args, heap())
			free(p, heap())
		}
		result := base.promise_retain(p.result)
		base.promise_then(p.reference, p, proc(data: rawptr, document: ^ec.Resolved_Text_Editor_Model, err: base.Error) {
			self := cast(^Pending)data
			if err != nil {
				base.promise_reject(self.result, err)
				finish(self)
				return
			}
			answer := self.handler(self.services, document.text_editor_model, self.position, self.args)
			if answer == nil {
				base.promise_resolve(self.result, nil)
				finish(self)
				return
			}
			// The document stays open until the handler is done
			base.promise_follow(self.result, answer)
			base.promise_finally(answer, self, proc(data: rawptr) {finish(cast(^Pending)data)}, proc(data: rawptr) {finish(cast(^Pending)data)})
			base.promise_release(answer)
		}, proc(data: rawptr) {finish(cast(^Pending)data)})
		return result
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// The registry

@(private = "file")
Editor_Contribution_Registry :: struct {
	contributions:   [dynamic]Editor_Contribution_Description,
	editor_actions:  [dynamic]^Editor_Action_Description,
	editor_commands: map[string]^Editor_Command, // the newest per id
	owned_commands:  [dynamic]^Editor_Command,
	multi_commands:  [dynamic]^Multi_Command,
	multi_actions:   [dynamic]^Multi_Editor_Action,
	initialized:     bool,
}

@(private = "file")
the_registry: Editor_Contribution_Registry

@(private = "file")
registry :: proc() -> ^Editor_Contribution_Registry {
	r := &the_registry
	if !r.initialized {
		r.initialized = true
		r.contributions.allocator = heap()
		r.editor_actions.allocator = heap()
		r.editor_commands.allocator = heap()
		r.owned_commands.allocator = heap()
		r.multi_commands.allocator = heap()
		r.multi_actions.allocator = heap()
	}
	return r
}

// A contribution lives as long as the editor that it is created for.
register_editor_contribution :: proc(id: string, create: proc(editor: ^Code_Editor) -> ec.Editor_Contribution, instantiation: Editor_Contribution_Instantiation) {
	append(&registry().contributions, Editor_Contribution_Description{id, create, instantiation})
}

// nil if there is none.
get_editor_command :: proc(command_id: string) -> ^Editor_Command {
	return registry().editor_commands[command_id]
}

// Borrowed until the next registration.
get_editor_actions :: proc() -> []^Editor_Action_Description {return registry().editor_actions[:]}

// Borrowed until the next registration.
get_editor_contributions :: proc() -> []Editor_Contribution_Description {return registry().contributions[:]}

get_some_editor_contributions :: proc(ids: []string, allocator := context.allocator) -> []Editor_Contribution_Description {
	result := make([dynamic]Editor_Contribution_Description, allocator)
	for c in registry().contributions do if slice.contains(ids, c.id) do append(&result, c)
	return result[:]
}

// After all editors are gone and before platform.platform_shutdown.
editor_extensions_shutdown :: proc() {
	r := registry()
	core_commands_shutdown()
	for command in r.owned_commands do free(command, heap())
	for action in r.editor_actions do free(action, heap())
	for command in r.multi_commands {
		for impl in command.implementations do free(impl, heap())
		delete(command.implementations)
		free(command, heap())
	}
	for action in r.multi_actions {
		for impl in action.implementations do free(impl, heap())
		delete(action.implementations)
		free(action, heap())
	}
	delete(r.contributions)
	delete(r.editor_actions)
	delete(r.editor_commands)
	delete(r.owned_commands)
	delete(r.multi_commands)
	delete(r.multi_actions)
	the_registry = {}
	undo_command, redo_command, select_all_command = nil, nil, nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Undo, redo, select all

undo_command: ^Multi_Command
redo_command: ^Multi_Command
select_all_command: ^Multi_Command

// Part of register_core_commands.
@(private)
register_multi_commands :: proc() {
	CTRL_CMD, SHIFT :: base.KEY_MOD_CTRL_CMD, base.KEY_MOD_SHIFT
	weight := int(platform.Keybinding_Weight.Editor_Core)

	undo_command = register_multi_command({
		id        = "undo",
		kb_opts   = {{weight = weight, keys = {primary = CTRL_CMD | u32(base.Key_Code.Key_Z)}}},
		menu_opts = {
			{menu_id = platform.MENU_MENUBAR_EDIT_MENU, group = "1_do", title = "Undo", mnemonic_title = "&&Undo", order = 1},
			{menu_id = platform.MENU_COMMAND_PALETTE, title = "Undo", order = 1},
			{menu_id = platform.MENU_SIMPLE_EDITOR_CONTEXT, group = "1_do", title = "Undo", order = 1},
		},
	})
	register_proxy_command(undo_command, {id = "default:undo"})

	redo_command = register_multi_command({
		id        = "redo",
		kb_opts   = {{
			weight = weight,
			keys   = {
				primary   = CTRL_CMD | u32(base.Key_Code.Key_Y),
				secondary = {CTRL_CMD | SHIFT | u32(base.Key_Code.Key_Z)},
				mac       = platform.Platform_Keys{primary = CTRL_CMD | SHIFT | u32(base.Key_Code.Key_Z)},
			},
		}},
		menu_opts = {
			{menu_id = platform.MENU_MENUBAR_EDIT_MENU, group = "1_do", title = "Redo", mnemonic_title = "&&Redo", order = 2},
			{menu_id = platform.MENU_COMMAND_PALETTE, title = "Redo", order = 1},
			{menu_id = platform.MENU_SIMPLE_EDITOR_CONTEXT, group = "1_do", title = "Redo", order = 2},
		},
	})
	register_proxy_command(redo_command, {id = "default:redo"})

	select_all_command = register_multi_command({
		id        = "editor.action.selectAll",
		kb_opts   = {{weight = weight, keys = {primary = CTRL_CMD | u32(base.Key_Code.Key_A)}}},
		menu_opts = {
			{menu_id = platform.MENU_MENUBAR_SELECTION_MENU, group = "1_basic", title = "Select All", mnemonic_title = "&&Select All", order = 1},
			{menu_id = platform.MENU_COMMAND_PALETTE, title = "Select All", order = 1},
			{menu_id = platform.MENU_SIMPLE_EDITOR_CONTEXT, group = "9_select", title = "Select All", order = 1},
		},
	})
}
