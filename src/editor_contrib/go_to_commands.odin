// Ported from vscode/src/vs/editor/contrib/gotoSymbol/browser/goToCommands.ts (MIT)
package editor_contrib

import "core:fmt"
import "hc:base"
import ui "hc:base_ui"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

Symbol_Navigation_Config :: struct {
	open_to_side: bool,
	open_in_peek: bool,
	mute_message: bool,
}

// Where to look when it is not the cursor. The model has to outlive the action.
Symbol_Navigation_Anchor :: struct {
	model:    ^ec.Text_Model,
	position: ec.Position,
}

Symbol_Navigation_Kind :: enum u8 {
	Definition,
	Declaration,
	Type_Definition,
	Implementation,
	References,
	Compact_References, // two results of which one is the declaration are one
	Locations, // those of the action
}

Symbol_Navigation_Action :: struct {
	id:                 string, // of the command, "" for none; a constant
	kind:               Symbol_Navigation_Kind,
	using config:       Symbol_Navigation_Config,
	// Only for Locations. Borrowed for the call.
	locations:          []ec.Location,
	multiple:           Maybe(ec.Go_To_Location_Values),
	no_results_message: string,
}

@(private = "file")
symbol_navigation_commands: map[string]Symbol_Navigation_Action

@(private = "file")
active_alternative_commands: map[string]int

@(private = "file")
Run :: struct {
	services:           ^platform.Services,
	action:             Symbol_Navigation_Action, // owns no_results_message
	editor:             Lf_Editor_Ref,
	target:             Lf_Editor_Ref, // the editor that was opened
	anchor:             Maybe(Symbol_Navigation_Anchor),
	position:           ec.Position, // of the cursor
	range:              Maybe(ec.Range),
	cts:                ^Editor_State_Cancellation_Token_Source,
	references:         ^References_Model,
	goto_location:      ec.Go_To_Location_Values,
	peek:               bool,
	alternative_active: bool,
	out:                ^base.Promise(struct{}),
}

@(private = "file")
run_finish :: proc(data: rawptr) {
	r := cast(^Run)data
	if r.cts != nil do editor_state_cancellation_token_source_destroy(r.cts)
	if r.alternative_active {
		active_alternative_commands[r.action.id] -= 1
		if active_alternative_commands[r.action.id] <= 0 do delete_key(&active_alternative_commands, r.action.id)
	}
	lf_editor_ref_destroy(&r.editor)
	lf_editor_ref_destroy(&r.target)
	references_model_release(r.references)
	lf_delete(r.action.no_results_message)
	base.promise_resolve(r.out, struct{}{})
	base.promise_release(r.out)
	free(r, lf_heap())
}

@(private = "file")
no_result_message :: proc(action: Symbol_Navigation_Action, word: ec.Word_At_Position, has_word: bool) -> string {
	name := ""
	switch action.kind {
	case .Definition: name = "definition"
	case .Declaration: name = "declaration"
	case .Type_Definition: name = "type definition"
	case .Implementation: name = "implementation"
	case .References, .Compact_References: name = "references"
	case .Locations:
		if action.no_results_message != "" do return action.no_results_message
		return fmt.tprintf("No results for '%s'", lf_utf8(word.word)) if has_word else ""
	}
	if has_word && len(word.word) > 0 do return fmt.tprintf("No %s found for '%s'", name, lf_utf8(word.word))
	return fmt.tprintf("No %s found", name)
}

@(private = "file")
title_of :: proc(kind: Symbol_Navigation_Kind) -> string {
	switch kind {
	case .Definition: return "Definitions"
	case .Declaration: return "Declarations"
	case .Type_Definition: return "Type Definitions"
	case .Implementation: return "Implementations"
	case .References, .Compact_References: return "References"
	case .Locations: return "Locations"
	}
	return ""
}

@(private = "file")
preferences_of :: proc(action: Symbol_Navigation_Action, editor: ^eb.Code_Editor) -> (alternative: string, go_to: ec.Go_To_Location_Values) {
	options := &eb.code_editor_get_options(editor).goto_location
	switch action.kind {
	case .Definition: return options.alternative_definition_command, options.multiple_definitions
	case .Declaration: return options.alternative_declaration_command, options.multiple_declarations
	case .Type_Definition: return options.alternative_type_definition_command, options.multiple_type_definitions
	case .Implementation: return options.alternative_implementation_command, options.multiple_implementations
	case .References, .Compact_References: return options.alternative_reference_command, options.multiple_references
	case .Locations: return "", action.multiple.? or_else options.multiple_references
	}
	return
}

// `SymbolNavigationAction.runEditorCommand`: goes to what is at the cursor or at `anchor`, or shows it in a peek view at `range`.
// Errors are shown to the user, so the promise, which the caller owns, never fails.
symbol_navigation_action_run :: proc(
	services: ^platform.Services,
	editor: ^eb.Code_Editor,
	action: Symbol_Navigation_Action,
	anchor: Maybe(Symbol_Navigation_Anchor) = nil,
	range: Maybe(ec.Range) = nil,
) -> ^base.Promise(struct{}) {
	model := eb.code_editor_get_model(editor)
	position, has_position := eb.code_editor_get_position(editor).?
	if model == nil || !has_position do return lf_done()
	at := anchor.? or_else Symbol_Navigation_Anchor{model, position}

	r := new(Run, lf_heap())
	r.services, r.action, r.anchor, r.position, r.range = services, action, anchor, position, range
	r.action.locations = nil
	r.action.no_results_message = lf_clone(action.no_results_message)
	lf_editor_ref_init(&r.editor, editor)
	r.cts = editor_state_cancellation_token_source_create(editor, {.Value, .Position})
	r.out = base.promise_create(struct{})
	out := base.promise_retain(r.out)

	token := editor_state_cancellation_token_source_token(r.cts)
	features := lf_features(services)
	links: ^base.Promise([]ec.Location_Link)
	switch action.kind {
	case .Definition: links = get_definitions_at_position(features, at.model, at.position, false, token)
	case .Declaration: links = get_declarations_at_position(features, at.model, at.position, false, token)
	case .Type_Definition: links = get_type_definitions_at_position(features, at.model, at.position, false, token)
	case .Implementation: links = get_implementations_at_position(features, at.model, at.position, false, token)
	case .References: links = get_references_at_position(features, at.model, at.position, false, false, token)
	case .Compact_References: links = get_references_at_position(features, at.model, at.position, true, false, token)
	case .Locations:
		given := make([]ec.Location_Link, len(action.locations), lf_heap())
		for l, i in action.locations do given[i] = {uri = base.uri_clone(l.uri, lf_heap()), range = l.range}
		links = base.promise_resolved(given, proc(links: []ec.Location_Link) {
			for l in links do base.uri_destroy(l.uri, lf_heap())
			delete(links, lf_heap())
		})
	}
	raced := base.race_cancellation(links, token)
	base.promise_release(links)
	base.promise_then(raced, r, on_locations, run_finish)
	base.promise_release(raced)

	if services.editor_progress != nil {
		shown := services.editor_progress.show_while(services.editor_progress.data, out, 250)
		if shown != nil do base.promise_release(shown)
	}
	return out
}

@(private = "file")
on_locations :: proc(data: rawptr, links: []ec.Location_Link, err: base.Error) {
	r := cast(^Run)data
	waits := false
	defer if !waits do run_finish(r)
	if err != nil {
		// report an error
		lf_notify_error(r.services, err)
		return
	}
	editor := r.editor.editor
	if editor == nil || base.cancellation_token_is_cancellation_requested(editor_state_cancellation_token_source_token(r.cts)) do return
	model := eb.code_editor_get_model(editor)
	if model == nil do return

	references := references_model_create(links, title_of(r.action.kind))
	r.references = references
	ui.aria_alert(references_model_get_aria_message(references, context.temp_allocator))

	alternative, preference := preferences_of(r.action, editor)
	alt_action: Symbol_Navigation_Action
	has_alternative := false
	if references_model_reference_at(references, model.uri, r.position) != nil && alternative not_in active_alternative_commands {
		alt_action, has_alternative = symbol_navigation_commands[alternative]
	}

	count := len(references.references)
	if count == 0 {
		// no result -> show message
		if r.action.mute_message do return
		word, has_word := ec.text_model_get_word_at_position(model, r.position)
		if c := message_controller_get(editor); c != nil do message_controller_show_message(c, no_result_message(r.action, word, has_word), r.position)
	} else if count == 1 && has_alternative {
		// already at the only result, run alternative
		if active_alternative_commands.allocator.procedure == nil do active_alternative_commands.allocator = lf_heap()
		active_alternative_commands[r.action.id] += 1
		r.alternative_active = true
		waits = true
		p := symbol_navigation_action_run(r.services, editor, alt_action, r.anchor, r.range)
		base.promise_finally(p, r, run_finish, run_finish)
		base.promise_release(p)
	} else {
		// normal results handling
		r.goto_location = preference
		waits = on_result(r, editor)
	}
}

// Returns whether something is still going on, which will call run_finish.
@(private = "file")
on_result :: proc(r: ^Run, editor: ^eb.Code_Editor) -> bool {
	model := r.references
	many := len(model.references) > 1
	if eb.embedded_code_editor_get_parent_editor(editor) == nil && (r.action.open_in_peek || r.goto_location == .Peek && many) {
		open_in_peek(r, editor)
		return false
	}
	r.peek = many && r.goto_location == .Goto_And_Peek
	next := references_model_first_reference(model)
	// range is the target-selection-range when we have one
	// and the fallback is the 'full' range
	range := next.link.target_selection_range.? or_else next.link.range
	opened := lf_open_code_editor(r.services, next.link.uri, platform.Text_Editor_Options {
		selection             = lf_editor_selection(ec.range_collapse_to_start(range)),
		selection_reveal_type = .Near_Top_If_Outside_Viewport,
		selection_source      = platform.TEXT_EDITOR_SELECTION_SOURCE_JUMP,
	}, editor, r.action.open_to_side)
	base.promise_then(opened, r, proc(data: rawptr, target: ^eb.Code_Editor, err: base.Error) {
		r := cast(^Run)data
		defer run_finish(r)
		if err != nil {
			lf_notify_error(r.services, err)
			return
		}
		next := references_model_first_reference(r.references)
		if target != nil {
			if r.peek do open_in_peek(r, target)
			else do highlight(target, next.link.target_selection_range.? or_else next.link.range)
		}
		// keep remaining locations around when using
		// 'goto'-mode
		if r.goto_location == .Goto do symbol_navigation_service_put(symbol_navigation_service_get(r.services), next)
	}, run_finish)
	base.promise_release(opened)
	return true
}

@(private = "file")
open_in_peek :: proc(r: ^Run, target: ^eb.Code_Editor) {
	controller := references_controller_get(target)
	selection, has_model := eb.code_editor_get_selection(target).?
	if controller == nil || !has_model do return
	range := r.range.? or_else selection.range
	references_controller_toggle_widget(controller, range, references_model_promise(references_model_retain(r.references)), r.action.open_in_peek)
}

@(private = "file")
Highlight :: struct {
	editor:      Lf_Editor_Ref,
	decorations: eb.Editor_Decorations_Collection,
}

// Shows for a moment where the editor went.
@(private = "file")
highlight :: proc(editor: ^eb.Code_Editor, range: ec.Range) {
	h := new(Highlight, lf_heap())
	lf_editor_ref_init(&h.editor, editor)
	h.decorations.editor = editor
	options := ec.Model_Decoration_Options{description = "symbol-navigate-action-highlight", class_name = "symbolHighlight"}
	eb.editor_decorations_collection_set(&h.decorations, {{range = range, options = &options}})
	base.set_timeout(350, h, proc(data: rawptr) {
		h := cast(^Highlight)data
		if h.editor.editor != nil do eb.editor_decorations_collection_clear(&h.decorations)
		eb.code_editor_decorations_collection_destroy(&h.decorations)
		lf_editor_ref_destroy(&h.editor)
		free(h, lf_heap())
	})
}

// Commands -------------------------------------------------------------------------------------------------------------

@(private = "file")
Navigation_Command :: struct {
	id, title, mnemonic: string,
	kind:                Symbol_Navigation_Kind,
	config:              Symbol_Navigation_Config,
	provider:            platform.Raw_Context_Key,
	not_in_peek:         bool,
	not_in_embedded:     bool,
	keys:                platform.Keybindings,
	context_order:       f64, // in the context menu, or in its Peek submenu with open_in_peek; 0 = not there
	go_menu_order:       f64, // 0 = not there
}

@(private = "file")
register_navigation_command :: proc(c: Navigation_Command) {
	precondition := platform.raw_context_key_expr(c.provider)
	if c.not_in_peek do precondition = platform.context_key_expr_and(precondition, peek_context_not_in_peek_editor())
	if c.not_in_embedded do precondition = platform.context_key_expr_and(precondition, platform.raw_context_key_to_negated(ec.EDITOR_CONTEXT_IS_IN_EMBEDDED_EDITOR))

	menus := make([dynamic]platform.Action2_Menu, context.temp_allocator)
	if c.context_order != 0 {
		if c.config.open_in_peek do append(&menus, platform.Action2_Menu{id = platform.MENU_EDITOR_CONTEXT_PEEK, group = "peek", order = c.context_order, when_ = precondition})
		else do append(&menus, platform.Action2_Menu{id = platform.MENU_EDITOR_CONTEXT, group = "navigation", order = c.context_order, when_ = precondition})
	}
	if c.go_menu_order != 0 {
		append(&menus, platform.Action2_Menu{id = platform.MENU_MENUBAR_GO_MENU, group = "4_symbol_nav", order = c.go_menu_order, no_precondition = true})
	}
	keys := make([dynamic]platform.Keybinding_Rule, context.temp_allocator)
	if c.keys.primary != 0 do append(&keys, platform.Keybinding_Rule {
		keys   = c.keys,
		when_  = platform.raw_context_key_expr(ec.EDITOR_CONTEXT_TEXT_FOCUS),
		weight = int(platform.Keybinding_Weight.Editor_Contrib),
	})

	if symbol_navigation_commands.allocator.procedure == nil do symbol_navigation_commands.allocator = lf_heap()
	symbol_navigation_commands[c.id] = {id = c.id, kind = c.kind, config = c.config}
	title := platform.command_title(c.title)
	title.mnemonic_title = c.mnemonic
	_ = eb.register_editor_action2({
		command    = {id = c.id, title = title, precondition = precondition},
		f1         = true,
		menu       = menus[:],
		keybinding = keys[:],
	}, new_clone(symbol_navigation_commands[c.id], lf_heap()), proc(data: rawptr, services: ^platform.Services, editor: ^eb.Code_Editor, args: []any) -> ^base.Promise(base.Js_Value) {
		anchor: Maybe(Symbol_Navigation_Anchor)
		range: Maybe(ec.Range)
		if len(args) > 0 do if a, ok := args[0].(Symbol_Navigation_Anchor); ok do anchor = a
		if r, ok := lf_arg_range(args, 1); ok do range = r
		p := symbol_navigation_action_run(services, editor, (cast(^Symbol_Navigation_Action)data)^, anchor, range)
		return lf_command_map(p, proc(_: struct{}) -> base.Js_Value {return nil})
	})
}

// [uri, position, locations, multiple, noResultsMessage, openInPeek]. Locations are JS values or a []ec.Location.
@(private = "file")
go_to_locations :: proc(services: ^platform.Services, args: []any, peek: bool) -> ^base.Promise(base.Js_Value) {
	Locations_Run :: struct {
		services:   ^platform.Services,
		position:   ec.Position,
		locations:  [dynamic]ec.Location, // owned uris
		multiple:   Maybe(ec.Go_To_Location_Values),
		no_results: string, // owned
		in_peek:    bool,
	}
	resource, has_resource := lf_arg_uri(args, 0)
	position, has_position := lf_arg_position(args, 1)
	if !has_resource || !has_position || len(args) < 3 do return lf_command_error("Unexpected type")

	r := new(Locations_Run, lf_heap())
	r.services, r.position, r.locations.allocator = services, position, lf_heap()
	drop :: proc(data: rawptr) {
		r := cast(^Locations_Run)data
		for l in r.locations do base.uri_destroy(l.uri, lf_heap())
		delete(r.locations)
		lf_delete(r.no_results)
		free(r, lf_heap())
	}
	valid := true
	if given, ok := args[2].([]ec.Location); ok {
		for l in given do append(&r.locations, ec.Location{base.uri_clone(l.uri, lf_heap()), l.range})
	} else if given, is_array := platform.command_arg_js(args, 2).(^base.Js_Array); is_array {
		for item in given.items {
			o, is_object := item.(^base.Js_Object)
			if !is_object do continue
			uri, has_uri := lf_uri_from_js(base.js_object_get(o, "uri"))
			range, has_range := lf_range_from_js(base.js_object_get(o, "range"))
			if has_uri && has_range do append(&r.locations, ec.Location{base.uri_clone(uri, lf_heap()), range})
		}
	} else {
		valid = false
	}
	switch v in platform.command_arg_js(args, 3) {
	case string:
		switch v {
		case "peek": r.multiple = .Peek
		case "gotoAndPeek": r.multiple = .Goto_And_Peek
		case "goto": r.multiple = .Goto
		}
	case base.Js_Null:
	case bool, f64, ^base.Js_Array, ^base.Js_Object: valid = false
	}
	if !peek {
		if message, ok := platform.command_arg_js(args, 4).(string); ok do r.no_results = lf_clone(message)
		r.in_peek, _ = platform.command_arg_js(args, 5).(bool)
	} else {
		r.in_peek = true
	}
	if !valid {
		drop(r)
		return lf_command_error("Unexpected type")
	}

	opened := lf_open_code_editor(services, resource, nil, eb.code_editor_service_get_focused_code_editor(platform.services_get(services, eb.Code_Editor_Service)))
	base.promise_then(opened, r, proc(data: rawptr, editor: ^eb.Code_Editor, err: base.Error) {
		r := cast(^Locations_Run)data
		defer drop(r)
		if err != nil || editor == nil do return
		eb.code_editor_set_position(editor, r.position)
		eb.code_editor_reveal_position_in_center_if_outside_viewport(editor, r.position, .Smooth)
		if eb.code_editor_get_model(editor) == nil do return
		lf_ignore(symbol_navigation_action_run(r.services, editor, {
			kind               = .Locations,
			config             = {mute_message = r.no_results == "", open_in_peek = r.in_peek},
			locations          = r.locations[:],
			multiple           = r.multiple,
			no_results_message = r.no_results,
		}))
	}, drop)
	return lf_command_map(opened, proc(_: ^eb.Code_Editor) -> base.Js_Value {return nil})
}

// [uri, position]
@(private = "file")
find_references :: proc(services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
	Find_Run :: struct {
		services: ^platform.Services,
		position: ec.Position,
	}
	resource, has_resource := lf_arg_uri(args, 0)
	position, has_position := lf_arg_position(args, 1)
	if !has_resource || !has_position do return lf_command_error("Unexpected type")
	r := new_clone(Find_Run{services, position}, lf_heap())
	drop :: proc(data: rawptr) {free(data, lf_heap())}
	opened := lf_open_code_editor(services, resource, nil, eb.code_editor_service_get_focused_code_editor(platform.services_get(services, eb.Code_Editor_Service)))
	base.promise_then(opened, r, proc(data: rawptr, editor: ^eb.Code_Editor, err: base.Error) {
		r := cast(^Find_Run)data
		defer drop(r)
		if err != nil || editor == nil || eb.code_editor_get_model(editor) == nil do return
		controller := references_controller_get(editor)
		if controller == nil do return
		Request :: struct {
			run:   ^Find_Run,
			model: ^ec.Text_Model,
		}
		request := Request{r, eb.code_editor_get_model(editor)}
		// The callback runs at once.
		links := base.create_cancelable_promise([]ec.Location_Link, &request, proc(data: rawptr, token: base.Cancellation_Token) -> ^base.Promise([]ec.Location_Link) {
			q := cast(^Request)data
			return get_references_at_position(lf_features(q.run.services), q.model, q.run.position, false, false, token)
		})
		references_controller_toggle_widget(controller, ec.range_from_positions(r.position), references_model_from_links(links, "References"), false)
	}, drop)
	return lf_command_map(opened, proc(_: ^eb.Code_Editor) -> base.Js_Value {return nil})
}

// Takes over the promise; cancelling the result cancels it. `title` is a constant.
references_model_from_links :: proc(links: ^base.Promise([]ec.Location_Link), title: string) -> ^base.Promise(^References_Model) {
	Conversion :: struct {
		links: ^base.Promise([]ec.Location_Link),
		title: string,
		out:   ^base.Promise(^References_Model),
	}
	c := new(Conversion, lf_heap())
	c^ = {links, title, base.promise_create(^References_Model, references_model_release)}
	out := base.promise_retain(c.out)
	c.out.cancel_data = c
	c.out.cancel = proc(data: rawptr) {base.promise_cancel((cast(^Conversion)data).links)}
	finish :: proc(data: rawptr) {
		c := cast(^Conversion)data
		c.out.cancel, c.out.cancel_data = nil, nil
		base.promise_release(c.out)
		base.promise_release(c.links)
		free(c, lf_heap())
	}
	base.promise_then(links, c, proc(data: rawptr, links: []ec.Location_Link, err: base.Error) {
		c := cast(^Conversion)data
		if err != nil do base.promise_reject(c.out, err)
		else do base.promise_resolve(c.out, references_model_create(links, c.title))
		finish(c)
	}, finish)
	return out
}

@(private)
register_goto_symbol :: proc() {
	register_go_to_symbol_commands()
	register_symbol_navigation()
	register_references_controller()
	register_go_to_definition_at_position()

	_ = platform.menu_registry_append_menu_item(platform.MENU_EDITOR_CONTEXT, platform.Submenu_Item {
		submenu = platform.MENU_EDITOR_CONTEXT_PEEK, title = platform.command_title("Peek"), group = "navigation", order = 100,
	})

	F12 :: u32(base.Key_Code.F12)
	peek := Symbol_Navigation_Config{open_in_peek = true}

	register_navigation_command({
		id = "editor.action.revealDefinition", title = "Go to Definition", mnemonic = "Go to &&Definition", kind = .Definition,
		provider = ec.EDITOR_CONTEXT_HAS_DEFINITION_PROVIDER, keys = {primary = F12}, context_order = 1.1, go_menu_order = 2,
	})
	register_navigation_command({
		id = "editor.action.revealDefinitionAside", title = "Open Definition to the Side", kind = .Definition, config = {open_to_side = true},
		provider = ec.EDITOR_CONTEXT_HAS_DEFINITION_PROVIDER, not_in_embedded = true,
		keys = {primary = base.key_chord(base.KEY_MOD_CTRL_CMD | u32(base.Key_Code.Key_K), F12)},
	})
	register_navigation_command({
		id = "editor.action.peekDefinition", title = "Peek Definition", kind = .Definition, config = peek,
		provider = ec.EDITOR_CONTEXT_HAS_DEFINITION_PROVIDER, not_in_peek = true, not_in_embedded = true,
		keys = {
			primary = base.KEY_MOD_ALT | F12,
			linux   = platform.Platform_Keys{primary = base.KEY_MOD_CTRL_CMD | base.KEY_MOD_SHIFT | u32(base.Key_Code.F10)},
		},
		context_order = 2,
	})
	_ = platform.commands_registry_register_command_alias("editor.action.goToDeclaration", "editor.action.revealDefinition")
	_ = platform.commands_registry_register_command_alias("editor.action.openDeclarationToTheSide", "editor.action.revealDefinitionAside")
	_ = platform.commands_registry_register_command_alias("editor.action.previewDeclaration", "editor.action.peekDefinition")

	register_navigation_command({
		id = "editor.action.revealDeclaration", title = "Go to Declaration", mnemonic = "Go to &&Declaration", kind = .Declaration,
		provider = ec.EDITOR_CONTEXT_HAS_DECLARATION_PROVIDER, not_in_embedded = true, context_order = 1.3, go_menu_order = 3,
	})
	register_navigation_command({
		id = "editor.action.peekDeclaration", title = "Peek Declaration", kind = .Declaration, config = peek,
		provider = ec.EDITOR_CONTEXT_HAS_DECLARATION_PROVIDER, not_in_peek = true, not_in_embedded = true, context_order = 3,
	})

	register_navigation_command({
		id = "editor.action.goToTypeDefinition", title = "Go to Type Definition", mnemonic = "Go to &&Type Definition", kind = .Type_Definition,
		provider = ec.EDITOR_CONTEXT_HAS_TYPE_DEFINITION_PROVIDER, context_order = 1.4, go_menu_order = 3,
	})
	register_navigation_command({
		id = "editor.action.peekTypeDefinition", title = "Peek Type Definition", kind = .Type_Definition, config = peek,
		provider = ec.EDITOR_CONTEXT_HAS_TYPE_DEFINITION_PROVIDER, not_in_peek = true, not_in_embedded = true, context_order = 4,
	})

	register_navigation_command({
		id = "editor.action.goToImplementation", title = "Go to Implementations", mnemonic = "Go to &&Implementations", kind = .Implementation,
		provider = ec.EDITOR_CONTEXT_HAS_IMPLEMENTATION_PROVIDER, keys = {primary = base.KEY_MOD_CTRL_CMD | F12}, context_order = 1.45, go_menu_order = 4,
	})
	register_navigation_command({
		id = "editor.action.peekImplementation", title = "Peek Implementations", kind = .Implementation, config = peek,
		provider = ec.EDITOR_CONTEXT_HAS_IMPLEMENTATION_PROVIDER, not_in_peek = true, not_in_embedded = true,
		keys = {primary = base.KEY_MOD_CTRL_CMD | base.KEY_MOD_SHIFT | F12}, context_order = 5,
	})

	register_navigation_command({
		id = "editor.action.goToReferences", title = "Go to References", mnemonic = "Go to &&References", kind = .Compact_References,
		provider = ec.EDITOR_CONTEXT_HAS_REFERENCE_PROVIDER, not_in_peek = true, not_in_embedded = true,
		keys = {primary = base.KEY_MOD_SHIFT | F12}, context_order = 1.45, go_menu_order = 5,
	})
	register_navigation_command({
		id = "editor.action.referenceSearch.trigger", title = "Peek References", kind = .References, config = peek,
		provider = ec.EDITOR_CONTEXT_HAS_REFERENCE_PROVIDER, not_in_peek = true, not_in_embedded = true, context_order = 6,
	})

	_ = platform.commands_registry_register_command("editor.action.goToLocations", nil, proc(_: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
		return go_to_locations(services, args, false)
	})
	_ = platform.commands_registry_register_command("editor.action.peekLocations", nil, proc(_: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
		return go_to_locations(services, args, true)
	})
	_ = platform.commands_registry_register_command("editor.action.findReferences", nil, proc(_: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
		return find_references(services, args)
	})
	// use NEW command
	_ = platform.commands_registry_register_command_alias("editor.action.showReferences", "editor.action.peekLocations")
}
