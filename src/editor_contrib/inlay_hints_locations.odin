// Ported from vscode/src/vs/editor/contrib/inlayHints/browser/inlayHintsLocations.ts (MIT)
package editor_contrib

import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"

// The symbol navigation actions that are in the context menu of the editor itself.
@(private = "file", rodata)
NAVIGATION_ACTIONS := [?]struct {
	id:   string,
	kind: Symbol_Navigation_Kind,
} {
	{"editor.action.revealDefinition", .Definition},
	{"editor.action.revealDeclaration", .Declaration},
	{"editor.action.goToTypeDefinition", .Type_Definition},
	{"editor.action.goToImplementation", .Implementation},
	{"editor.action.goToReferences", .Compact_References},
}

// ---- navigation ----

@(private = "file")
Navigation :: struct {
	services:  ^platform.Services,
	editor:    ^eb.Code_Editor,
	action:    Symbol_Navigation_Action, // only constants
	position:  ec.Position, // in the document of the location
	range:     ec.Range, // for the peek view
	reference: ^base.Promise(^ec.Resolved_Text_Editor_Model),
	out:       ^base.Promise(struct{}),
}

// Opens the document of `location` and runs the action from there. The caller releases the promise.
@(private = "file")
navigate :: proc(services: ^platform.Services, editor: ^eb.Code_Editor, action: Symbol_Navigation_Action, location: ec.Location, range: ec.Range) -> ^base.Promise(struct{}) {
	documents := platform.services_get(services, ec.Text_Model_Service)
	if documents == nil do return base.promise_rejected(struct{}, base.error_create("There is no text model service"))
	n := p2_new(Navigation)
	n^ = {services, editor, action, ec.range_get_start_position(location.range), range, documents.create_model_reference(documents.data, location.uri), base.promise_create(struct{})}
	out := base.promise_retain(n.out)
	finish :: proc(data: rawptr) {
		self := cast(^Navigation)data
		base.promise_resolve(self.out, struct{}{})
		base.promise_release(self.out)
		base.promise_release(self.reference)
		free(self, p2_heap())
	}
	base.promise_then(n.reference, n, proc(data: rawptr, document: ^ec.Resolved_Text_Editor_Model, err: base.Error) {
		self := cast(^Navigation)data
		if err != nil do base.promise_reject(self.out, err)
		if err != nil || document == nil || document.text_editor_model == nil || !p2_editor_is_alive(self.services, self.editor) {
			finish(self)
			return
		}
		running := symbol_navigation_action_run(self.services, self.editor, self.action, Symbol_Navigation_Anchor{document.text_editor_model, self.position}, self.range)
		base.promise_finally(running, self, finish, finish)
		base.promise_release(running)
	}, finish)
	return out
}

@(private)
inlay_hints_go_to_definition_with_location :: proc(services: ^platform.Services, open_to_side: bool, editor: ^eb.Code_Editor, location: ec.Location) {
	in_peek, _ := platform.context_key_service_get_context_key_value(editor.context_key_service, PEEK_CONTEXT_IN_PEEK_EDITOR.key).(bool)
	can_peek := !open_to_side && eb.code_editor_get_options(editor).definition_link_opens_in_peek && !in_peek
	running := navigate(services, editor, {kind = .Definition, config = {open_to_side = open_to_side, open_in_peek = can_peek, mute_message = true}}, location, location.range)
	base.promise_then(running, nil, proc(_: rawptr, _: struct{}, err: base.Error) {
		if err != nil do base.on_unexpected_error(err)
	})
	base.promise_release(running)
}

// ---- menu ----

@(private = "file")
Menu :: struct {
	services: ^platform.Services,
	editor:   ^eb.Code_Editor,
	anchor:   ^dom.Element, // retained
	item:     ^Inlay_Hint_Item, // retained
	index:    int, // of the part of the label
	actions:  [dynamic]^base.Action,
}

@(private = "file")
menu_destroy :: proc(data: rawptr) {
	m := cast(^Menu)data
	for action in m.actions do base.action_destroy(action)
	delete(m.actions)
	dom.node_release(m.anchor)
	inlay_hint_item_release(m.item)
	free(m, p2_heap())
}

// Shows what can be done with the location and the command of a part of a hint.
@(private)
inlay_hints_show_go_to_context_menu :: proc(services: ^platform.Services, editor: ^eb.Code_Editor, anchor: ^dom.Element, item: ^Inlay_Hint_Item, index: int) {
	m := p2_new(Menu)
	m^ = {services = services, editor = editor, anchor = dom.node_retain(anchor), item = inlay_hint_item_retain(item), index = index}
	m.actions.allocator = p2_heap()
	resolving := inlay_hint_item_resolve(services, item, nil)
	base.promise_then(resolving, m, proc(data: rawptr, _: struct{}, _: base.Error) {show(cast(^Menu)data)}, menu_destroy)
	base.promise_release(resolving)
}

@(private = "file")
show :: proc(m: ^Menu) {
	menus := platform.services_get(m.services, pui.Context_Menu_Service)
	part := inlay_hint_item_get_part(m.item, m.index)
	if part.location == nil || menus == nil || !p2_editor_is_alive(m.services, m.editor) {
		menu_destroy(m)
		return
	}

	// From all registered (not active) context menu actions select those that are symbol navigation actions.
	registered := platform.menu_registry_get_menu_items(platform.MENU_EDITOR_CONTEXT, context.temp_allocator)
	for navigation in NAVIGATION_ACTIONS do for entry in registered {
		menu_item, is_item := entry.(^platform.Menu_Item)
		if !is_item || menu_item.command.id != navigation.id do continue
		append(&m.actions, base.action_create(navigation.id, platform.menu_item_action_label(menu_item.command, {render_short_title = true}), data = m, callback = run_navigation))
		break
	}
	if command, ok := part.command.?; ok {
		append(&m.actions, base.separator_create())
		append(&m.actions, base.action_create(command.id, command.title, data = m, callback = proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			self := cast(^Menu)data
			if c, has_command := inlay_hint_item_get_part(self.item, self.index).command.?; has_command do p2_run_command(self.services, c, self.item.source)
			return p2_done()
		}))
	}

	if len(m.actions) == 0 { // the service would not show such a menu
		menu_destroy(m)
		return
	}
	pui.context_menu_service_show(menus, {delegate = {
		data                = m,
		dom_for_shadow_root = eb.code_editor_get_dom_node(m.editor) if eb.code_editor_get_options(m.editor).use_shadow_dom else nil,
		get_anchor          = proc(data: rawptr) -> ui.Context_Menu_Anchor {
			box := ui.get_dom_node_page_position((^Menu)(data).anchor)
			return base.Anchor{x = box.left, y = box.top + box.height + 8}
		},
		get_actions         = proc(data: rawptr) -> []^base.Action {return (^Menu)(data).actions[:]},
		on_hide             = proc(data: rawptr, _: bool) {
			self := cast(^Menu)data
			if p2_editor_is_alive(self.services, self.editor) do eb.code_editor_focus(self.editor)
			// The picked action runs after this, and the service lets go of the actions in its next turn.
			base.set_timeout(0, self, proc(data: rawptr) {base.set_timeout(0, data, menu_destroy)})
		},
		auto_select_item    = true,
	}})
}

@(private = "file")
run_navigation :: proc(data: rawptr, action: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
	m := cast(^Menu)data
	location, ok := inlay_hint_item_get_part(m.item, m.index).location.?
	if !ok || !p2_editor_is_alive(m.services, m.editor) do return p2_done()
	for navigation in NAVIGATION_ACTIONS do if navigation.id == action.id {
		return navigate(m.services, m.editor, {id = navigation.id, kind = navigation.kind}, location, m.item.anchor.range)
	}
	return p2_done()
}
