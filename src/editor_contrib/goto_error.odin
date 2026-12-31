// Ported from vscode/src/vs/editor/contrib/gotoError/browser/gotoError.ts (MIT)
package editor_contrib

import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

MARKER_CONTROLLER_ID :: "editor.contrib.markerController"
NEXT_MARKER_ACTION_ID :: "editor.action.marker.next"
PREV_MARKER_ACTION_ID :: "editor.action.marker.prev"
NEXT_MARKER_IN_FILES_ACTION_ID :: "editor.action.marker.nextInFiles"
PREV_MARKER_IN_FILES_ACTION_ID :: "editor.action.marker.prevInFiles"

MARKERS_NAVIGATION_VISIBLE := platform.Raw_Context_Key{key = "markersNavigationVisible", default_value = false}

Marker_Controller :: struct {
	editor:         ^eb.Code_Editor,
	widget_visible: platform.Context_Key,
	session:        base.Disposable_Store,
	model:          ^Marker_List,
	widget:         ^Marker_Navigation_Widget,
}

marker_controller_get :: proc(editor: ^eb.Code_Editor) -> ^Marker_Controller {
	return cast(^Marker_Controller)eb.code_editor_get_contribution(editor, MARKER_CONTROLLER_ID)
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := p2_new(Marker_Controller)
	c.editor = editor
	c.widget_visible = platform.raw_context_key_bind_to(MARKERS_NAVIGATION_VISIBLE, editor.context_key_service)
	return {data = c, dispose = proc(data: rawptr) {
		self := cast(^Marker_Controller)data
		clean_up(self)
		base.store_destroy(&self.session)
		p2_free_later(self)
	}}
}

@(private = "file")
clean_up :: proc(c: ^Marker_Controller) {
	platform.context_key_reset(c.widget_visible)
	base.store_clear(&c.session)
	widget, model := c.widget, c.model
	c.widget, c.model = nil, nil
	if widget != nil do zone_widget_dispose(widget)
	marker_list_destroy(model)
}

// nil: the problems of all files
@(private = "file")
get_or_create_model :: proc(c: ^Marker_Controller, uri: Maybe(base.Uri)) -> ^Marker_List {
	if c.model != nil && marker_list_matches(c.model, uri) do return c.model
	reuse_position := c.model != nil
	if reuse_position do clean_up(c)

	c.model = marker_navigation_get_marker_list(c.editor.services, uri)
	if reuse_position do marker_list_move(c.model, true, eb.code_editor_get_model(c.editor), p2_position(c.editor))
	c.widget = marker_navigation_widget_create(c.editor)
	p2_listen(&c.session, &c.widget.on_did_close, c, proc(data: rawptr, _: ^Peek_View_Widget) {
		self := cast(^Marker_Controller)data
		self.widget = nil
		marker_controller_close(self)
	})
	platform.context_key_set(c.widget_visible, true)

	// Follow the cursor
	p2_listen(&c.session, &c.editor.on_did_change_cursor_position, c, proc(data: rawptr, e: ec.Cursor_Position_Changed_Event) {
		self := cast(^Marker_Controller)data
		if self.model == nil do return
		selected, ok := marker_list_get_selected(self.model).?
		if !ok || !ec.range_contains_position(p2_marker_range(selected.marker.data), e.position) do marker_list_reset_index(self.model)
	})
	// Update the markers
	p2_listen(&c.session, &c.model.on_did_change, c, proc(data: rawptr, _: struct{}) {
		self := cast(^Marker_Controller)data
		model := eb.code_editor_get_model(self.editor)
		if self.widget == nil || self.model == nil || model == nil do return
		position, ok := zone_widget_get_position(self.widget).?
		if !ok do return
		if found, is_found := marker_list_find(self.model, model.uri, position).?; is_found do marker_navigation_widget_update_marker(self.widget, found.marker^)
		else do marker_navigation_widget_show_stale(self.widget)
	})
	// Open related information
	p2_listen(&c.session, &c.widget.on_did_select_related_information, c, proc(data: rawptr, related: platform.Related_Information) {
		self := cast(^Marker_Controller)data
		at := ec.Range{related.start_line_number, related.start_column, related.start_line_number, related.start_column}
		base.promise_release(p2_open_code_editor(self.editor, related.resource, at, true))
		marker_controller_close(self, false)
	})
	p2_listen(&c.session, &c.editor.on_did_change_model, c, proc(data: rawptr, _: ec.Model_Changed_Event) {clean_up(cast(^Marker_Controller)data)})
	return c.model
}

marker_controller_close :: proc(c: ^Marker_Controller, focus_editor := true) {
	clean_up(c)
	if focus_editor do eb.code_editor_focus(c.editor)
}

@(private = "file")
show_selected :: proc(c: ^Marker_Controller) {
	if selected, ok := marker_list_get_selected(c.model).?; ok && c.widget != nil do marker_navigation_widget_show_at_marker(c.widget, selected)
}

marker_controller_show_at_marker :: proc(c: ^Marker_Controller, marker: platform.Marker_Data) {
	text_model := eb.code_editor_get_model(c.editor)
	if text_model == nil do return
	at := ec.Position{marker.start_line_number, marker.start_column}
	model := get_or_create_model(c, text_model.uri)
	marker_list_reset_index(model)
	marker_list_move(model, true, text_model, at)
	show_selected(c)
}

@(private = "file")
Navigation :: struct {
	next, multi_file: bool,
}

marker_controller_navigate :: proc(c: ^Marker_Controller, next, multi_file: bool) {
	text_model := eb.code_editor_get_model(c.editor)
	if text_model == nil do return
	uri: Maybe(base.Uri)
	if !multi_file do uri = text_model.uri
	model := get_or_create_model(c, uri)
	marker_list_move(model, next, text_model, p2_position(c.editor))
	selected, ok := marker_list_get_selected(model).?
	if !ok do return
	if selected.marker.resource == text_model.uri {
		show_selected(c)
		return
	}

	// Show it in a different editor
	resource := base.uri_clone(selected.marker.resource, context.temp_allocator)
	range := p2_marker_range(selected.marker.data)
	clean_up(c)
	navigation := p2_new(Navigation)
	navigation^ = {next, multi_file}
	opening := p2_open_code_editor(c.editor, resource, range, false, .Near_Top)
	base.promise_then(opening, navigation, proc(data: rawptr, editor: ^eb.Code_Editor, err: base.Error) {
		wanted := (^Navigation)(data)^
		free(data, p2_heap())
		if err != nil do base.on_unexpected_error(err)
		if err != nil || editor == nil do return
		if controller := marker_controller_get(editor); controller != nil {
			marker_controller_close(controller)
			marker_controller_navigate(controller, wanted.next, wanted.multi_file)
		}
	}, proc(data: rawptr) {free(data, p2_heap())})
	base.promise_release(opening)
}

@(private)
register_goto_error :: proc() {
	platform.register_raw_context_keys(&MARKERS_NAVIGATION_VISIBLE)
	register_marker_navigation_colors()
	register_marker_selection_status()
	eb.register_editor_contribution(MARKER_CONTROLLER_ID, create, .Lazy)

	@(static, rodata) navigations := [4]Navigation{{true, false}, {false, false}, {true, true}, {false, true}}
	action :: proc(id, label: string, key: u32, navigation: ^Navigation, menu: eb.Command_Menu_Options) {
		eb.register_editor_action({
			id        = id,
			label     = label,
			kb_opts   = {{kb_expr = platform.raw_context_key_expr(ec.EDITOR_CONTEXT_FOCUS), primary = key, weight = P2_WEIGHT}},
			menu_opts = {menu},
		}, navigation, proc(data: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
			wanted := cast(^Navigation)data
			if controller := marker_controller_get(editor); controller != nil do marker_controller_navigate(controller, wanted.next, wanted.multi_file)
			return nil
		})
	}
	F8 :: u32(base.Key_Code.F8)
	NEXT :: "Go to Next Problem (Error, Warning, Info)"
	PREVIOUS :: "Go to Previous Problem (Error, Warning, Info)"
	action(NEXT_MARKER_ACTION_ID, NEXT, base.KEY_MOD_ALT | F8, &navigations[0], {
		menu_id = MARKER_NAVIGATION_TITLE_MENU, title = NEXT, group = "navigation", order = 1,
		icon = platform.register_icon("marker-navigation-next", base.CODICON_ARROW_DOWN, "Icon for goto next marker."),
	})
	action(PREV_MARKER_ACTION_ID, PREVIOUS, base.KEY_MOD_SHIFT | base.KEY_MOD_ALT | F8, &navigations[1], {
		menu_id = MARKER_NAVIGATION_TITLE_MENU, title = PREVIOUS, group = "navigation", order = 2,
		icon = platform.register_icon("marker-navigation-previous", base.CODICON_ARROW_UP, "Icon for goto previous marker."),
	})
	action(NEXT_MARKER_IN_FILES_ACTION_ID, "Go to Next Problem in Files (Error, Warning, Info)", F8, &navigations[2], {
		menu_id = platform.MENU_MENUBAR_GO_MENU, title = "Next Problem", mnemonic_title = "Next &&Problem", group = "6_problem_nav", order = 1,
	})
	action(PREV_MARKER_IN_FILES_ACTION_ID, "Go to Previous Problem in Files (Error, Warning, Info)", base.KEY_MOD_SHIFT | F8, &navigations[3], {
		menu_id = platform.MENU_MENUBAR_GO_MENU, title = "Previous Problem", mnemonic_title = "Previous &&Problem", group = "6_problem_nav", order = 2,
	})

	ESCAPE :: u32(base.Key_Code.Escape)
	eb.register_editor_command({
		id           = "closeMarkersNavigation",
		precondition = platform.raw_context_key_expr(MARKERS_NAVIGATION_VISIBLE),
		kb_opts      = {{
			weight    = P2_WEIGHT + 50,
			kb_expr   = platform.raw_context_key_expr(ec.EDITOR_CONTEXT_FOCUS),
			primary   = ESCAPE,
			secondary = {base.KEY_MOD_SHIFT | ESCAPE},
		}},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		if controller := marker_controller_get(editor); controller != nil do marker_controller_close(controller)
		return nil
	})
}
