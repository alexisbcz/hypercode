// One row of the settings editor: title, description, control and what the user has to know about the value. Behaviour follows
// vscode/src/vs/workbench/contrib/preferences/browser/{settingsTree,settingsWidgets,settingsEditorSettingIndicators}.ts (MIT).
package wb_settings

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:gfx"
import "hc:platform"
import "hc:platform_ui"
import wb "hc:workbench"

@(private = "file")
NOT_EDITING :: -1
@(private = "file")
NEW_ENTRY :: -2

@(private = "file")
SAVE_DELAY :: 800 // ms after the last key

@(private)
Row_View :: struct {
	editor:        ^Settings_Editor,
	container:     ^dom.Element,
	root:          ^dom.Element, // nil when empty
	row:           ^Settings_Row,
	first_control: ^dom.Element,
	indicators:    ^dom.Element,
	invalid:       ^dom.Element,
	shown:         base.Js_Value, // owned: the value on the screen
	select:        ^base_ui.Select_Box,
	input:         ^base_ui.Input_Box,
	checks:        [dynamic]^base_ui.Checkbox,
	check_keys:    [dynamic]string, // of a Checkbox_Object; borrowed from the schema
	markdown:      [dynamic]^platform_ui.Rendered_Markdown,
	buttons:       [dynamic]^base_ui.Button,
	pending:       bool, // the input has text that is not written yet
	stale:         bool, // the value changed while the user was writing
	save_timer:    base.Timer,
	rebuild_timer: base.Timer,
	// Lists and objects
	entries:       []List_Entry, // owned
	editing:       int, // an entry, NOT_EDITING or NEW_ENTRY
	key_input:     ^Suggest_Input,
	key_select:    ^base_ui.Select_Box,
	key_names:     []string, // owned: of key_select
	value_input:   ^base_ui.Input_Box,
	value_select:  ^base_ui.Select_Box,
	value_field:   ^dom.Element,
	value_select_index: int,
	chosen_key:    string, // owned
	store:         base.Disposable_Store,
}

@(private)
List_Entry :: struct {
	key:          string, // owned: the text of a list, or the key of an object
	value:        base.Js_Value, // owned
	from_default: bool, // nobody has set it
	has_default:  bool,
}

@(private)
row_view_create :: proc(data: rawptr, container: ^dom.Element) -> rawptr {
	v := new(Row_View, heap())
	v.editor, v.container, v.editing = (^Settings_Editor)(data), container, NOT_EDITING
	v.checks.allocator, v.check_keys.allocator, v.markdown.allocator, v.buttons.allocator = heap(), heap(), heap(), heap()
	v.store.items.allocator = heap()
	return v
}

@(private)
row_view_destroy :: proc(v: ^Row_View) {
	row_view_clear(v)
	delete(v.checks)
	delete(v.check_keys)
	delete(v.markdown)
	delete(v.buttons)
	free(v, heap())
}

@(private)
row_view_clear :: proc(v: ^Row_View) {
	if v.root == nil do return
	save_pending(v)
	v.editing = NOT_EDITING
	for other, i in v.editor.live do if other == v {
		unordered_remove(&v.editor.live, i)
		break
	}
	drop_content(v)
	v.row = nil
}

@(private = "file")
drop_content :: proc(v: ^Row_View) {
	wb.sh_clear_timer(&v.save_timer)
	wb.sh_clear_timer(&v.rebuild_timer)
	base.store_clear(&v.store)
	if v.select != nil do base_ui.select_box_destroy(v.select)
	if v.input != nil do base_ui.input_box_destroy(v.input)
	drop_edit_fields(v)
	for c in v.checks do base_ui.checkbox_destroy(c)
	for m in v.markdown do platform_ui.rendered_markdown_destroy(m)
	for b in v.buttons do base_ui.button_destroy(b)
	clear(&v.checks)
	clear(&v.check_keys)
	clear(&v.markdown)
	clear(&v.buttons)
	v.select, v.input, v.first_control, v.indicators, v.invalid = nil, nil, nil, nil, nil
	v.pending, v.stale = false, false
	base.js_value_destroy(v.shown, heap())
	v.shown = nil
	free_entries(v)
	dom.clear_children(v.container)
	v.root = nil
}

@(private = "file")
drop_edit_fields :: proc(v: ^Row_View) {
	if v.key_input != nil do suggest_input_destroy(v.key_input)
	if v.key_select != nil do base_ui.select_box_destroy(v.key_select)
	drop_value_field(v)
	free_strings(v.key_names)
	v.key_input, v.key_select, v.key_names, v.value_field = nil, nil, nil, nil
	wb.sh_assign(&v.chosen_key, "")
}

@(private = "file")
drop_value_field :: proc(v: ^Row_View) {
	if v.value_input != nil do base_ui.input_box_destroy(v.value_input)
	if v.value_select != nil do base_ui.select_box_destroy(v.value_select)
	v.value_input, v.value_select = nil, nil
}

@(private = "file")
free_entries :: proc(v: ^Row_View) {
	for x in v.entries {
		delete(x.key, heap())
		base.js_value_destroy(x.value, heap())
	}
	delete(v.entries, heap())
	v.entries = nil
}

@(private = "file")
window_of :: proc(v: ^Row_View) -> ^wb.Workbench {return wb.application_get_window(v.editor.window)}

@(private)
row_view_show :: proc(v: ^Row_View, row: ^Settings_Row) {
	row_view_clear(v)
	v.row = row
	append(&v.editor.live, v)
	build(v)
}

@(private = "file")
build :: proc(v: ^Row_View) {
	w := window_of(v)
	e, row := v.editor, v.row
	switch row.kind {
	case .Title:
		g := e.model.groups[row.group]
		v.root = text_element(v.container, "settings-group-title" if g.depth == 0 else "settings-group-title sub", g.label)
		return
	case .Message:
		v.root = text_element(v.container, "settings-message", row.text)
		return
	case .Setting:
	}
	item := row.item
	v.root = wb.sh_append(v.container, "setting-item")
	dom.set_attribute(v.root, "data-key", item.key)
	if w == nil do return
	state := setting_state(w, scope_of(e), item, e.language, e.restricted)
	v.shown = base.js_value_clone(state.value, heap())
	wb.sh_append(v.root, "setting-item-modified")

	title := wb.sh_append(v.root, "setting-item-title")
	if item.category != "" do text_element(title, "setting-item-category", joined(item.category, ": "), "span")
	label := text_element(title, "setting-item-label", item.label, "span")
	dom.set_attribute(label, "title", item.key)
	v.indicators = wb.sh_append(title, "setting-item-indicators", "span")
	gear := icon_button(title, base.CODICON_GEAR, "More Actions... ", v, proc(data: rawptr, ev: ^dom.Event) {show_setting_menu((^Row_View)(data), ev.current_target)})
	dom.add_class(gear, "setting-item-gear")
	fill_indicators(v, w, state)

	if state.is_untrusted do notice(v, "This folder has a value for the setting. It is ignored, because the folder is not trusted.")
	else if (item.schema.restricted.? or_else false) && e.scope != .User && !wb.workspace_is_trusted(w) do notice(v, "In a folder this setting only counts after you trust the folder.")

	problem := invalid_type_message(item.schema, state.value)
	if item.kind == .Boolean && problem == "" {
		line := wb.sh_append(v.root, "setting-item-checkline")
		check := base_ui.checkbox_create(v.root.doc, setting_name(item), state.value.(bool) or_else false, platform_ui.DEFAULT_CHECKBOX_STYLES)
		append(&v.checks, check)
		dom.append_child(line, check.dom_node)
		v.first_control = check.dom_node
		base.store_add(&v.store, base.subscribe(&check.on_change, v, proc(data: rawptr, _: bool) {
			v := (^Row_View)(data)
			commit(v, base_ui.checkbox_is_checked(v.checks[0]))
		}))
		describe(v, line, item)
	} else {
		describe(v, v.root, item)
		if problem != "" || item.kind == .Complex {
			control := wb.sh_append(v.root, "setting-item-control")
			v.first_control = link(control, "Edit in settings.json", v, proc(data: rawptr, _: ^dom.Event) {edit_in_file((^Row_View)(data))}, "settings-link")
			dom.style_set_px(v.first_control, .Margin_Left, 0)
		} else do build_control(v, w, item, state)
	}
	v.invalid = wb.sh_append(v.root, "setting-item-invalid")
	dom.set_attribute(v.invalid, "role", "alert")
	if problem == "" do problem = validate_setting_value(item.schema, state.value)
	show_invalid(v, problem, false)

	deprecation := item.schema.markdown_deprecation_message.? or_else (item.schema.deprecation_message.? or_else "")
	if deprecation != "" do add_markdown(v, wb.sh_append(v.root, "setting-item-deprecation"), deprecation)
}

@(private = "file")
setting_name :: proc(item: ^Setting_Item) -> string {
	return joined(item.category, ": ", item.label) if item.category != "" else item.label
}

@(private)
setting_aria_label :: proc(e: ^Settings_Editor, item: ^Setting_Item) -> string {
	w := wb.application_get_window(e.window)
	if w == nil do return setting_name(item)
	state := setting_state(w, scope_of(e), item, e.language, e.restricted)
	return joined(setting_name(item), ", ", json_value_text(state.value) if state.value != nil else "not set", ", modified" if state.is_configured else "")
}

@(private = "file")
notice :: proc(v: ^Row_View, text: string) {
	line := wb.sh_append(v.root, "setting-item-notice")
	wb.sh_icon(line, base.CODICON_WORKSPACE_UNTRUSTED)
	text_element(line, "", text)
	link(line, "Manage Workspace Trust", v, proc(data: rawptr, _: ^dom.Event) {
		if w := window_of((^Row_View)(data)); w != nil do run_command(w, "workbench.trust.manage")
	})
}

@(private = "file")
describe :: proc(v: ^Row_View, parent: ^dom.Element, item: ^Setting_Item) {
	el := wb.sh_append(parent, "setting-item-description")
	if text, ok := item.schema.markdown_description.?; ok do add_markdown(v, el, text)
	else {
		dom.style_set(el, .White_Space, "pre-line")
		dom.set_text_utf8(el, item.schema.description.? or_else "")
	}
	if item.kind != .Boolean do return
	dom.set_attribute(el, "data-toggles", "true")
	wb.sh_listen(&v.store, el, .Click, v, proc(data: rawptr, ev: ^dom.Event) {
		v := (^Row_View)(data)
		if ev.default_prevented || len(v.checks) == 0 || ev.target != nil && dom.closest(ev.target if ev.target.kind == .Element else ev.target.parent, "a") != nil do return
		dom.click(v.checks[0].dom_node)
	})
}

@(private = "file")
add_markdown :: proc(v: ^Row_View, parent: ^dom.Element, text: string) {
	w := window_of(v)
	if w == nil do return
	m: base.Markdown_String
	base.markdown_string_init(&m, fix_setting_links(text), {}, context.temp_allocator)
	r := platform_ui.render_markdown(w.services, w.doc, m, {link_handler = {v, proc(data: rawptr, target: string, ev: ^dom.Event) {
		v := (^Row_View)(data)
		window := window_of(v)
		if window == nil do return
		if ev != nil do dom.prevent_default(ev)
		if strings.has_prefix(target, "#") {
			// The row goes away while its link is clicked
			Jump :: struct {
				window: int,
				key:    string,
			}
			j := new_clone(Jump{window.id, strings.clone(target[1:], heap())}, heap())
			_ = base.set_timeout(0, j, proc(data: rawptr) {
				j := (^Jump)(data)
				if e := settings_editor_of(j.window); e != nil do search_for(e, joined("@id:", j.key))
				delete(j.key, heap())
				free(j, heap())
			})
			return
		}
		base.promise_release(platform_ui.open_link_from_markdown(window.services, target, base.Markdown_String_Trusted_Options{{"workbench.action.openSettings", "workbench.action.openSettingsJson"}}))
	}}})
	append(&v.markdown, r)
	dom.append_child(parent, r.view.element)
}

SCOPE_NAMES := [Scope_Kind]string{.User = "User", .Workspace = "Workspace", .Folder = "Folder"}

@(private = "file")
fill_indicators :: proc(v: ^Row_View, w: ^wb.Workbench, state: Setting_State) {
	dom.clear_children(v.indicators)
	dom.toggle_class(v.root, "configured", state.is_configured)
	for kind in state.elsewhere {
		text := joined("(Also modified in: ", SCOPE_NAMES[kind], ")") if state.is_configured else joined("(Modified in: ", SCOPE_NAMES[kind], ")")
		if kind == .Folder {
			text_element(v.indicators, "setting-item-indicator", text, "span")
			continue
		}
		el := link(v.indicators, text, v, proc(data: rawptr, ev: ^dom.Event) {
			kind := Scope_Kind.Workspace if dom.has_attribute(ev.current_target, "data-workspace") else Scope_Kind.User
			jump_to_scope((^Row_View)(data), kind)
		}, "setting-item-indicator link")
		if kind == .Workspace do dom.set_attribute(el, "data-workspace", "")
	}
	if len(state.languages) > 0 && v.editor.language == "" {
		el := link(v.indicators, joined("(Changed for: ", strings.join(state.languages, ", ", context.temp_allocator), ")"), v, proc(data: rawptr, ev: ^dom.Event) {
			language, _ := dom.get_attribute(ev.current_target, "data-language")
			v := (^Row_View)(data)
			jump(v.editor.window, joined("@lang:", language, " @id:", v.row.item.key), nil)
		}, "setting-item-indicator link")
		dom.set_attribute(el, "data-language", state.languages[0])
	}
	if v.editor.language != "" do text_element(v.indicators, "setting-item-indicator", joined("(for ", v.editor.language, ")"), "span")
}

@(private = "file")
jump_to_scope :: proc(v: ^Row_View, kind: Scope_Kind) {jump(v.editor.window, joined("@id:", v.row.item.key), kind)}

// Later, because the row that asks for it goes away.
@(private = "file")
jump :: proc(window: int, query: string, scope: Maybe(Scope_Kind)) {
	Jump :: struct {
		window: int,
		query:  string,
		scope:  Maybe(Scope_Kind),
	}
	j := new_clone(Jump{window, strings.clone(query, heap()), scope}, heap())
	_ = base.set_timeout(0, j, proc(data: rawptr) {
		j := (^Jump)(data)
		if e := settings_editor_of(j.window); e != nil {
			if kind, ok := j.scope.?; ok do set_scope(e, kind, {})
			search_for(e, j.query)
		}
		delete(j.query, heap())
		free(j, heap())
	})
}

@(private = "file")
edit_in_file :: proc(v: ^Row_View) {
	if w := window_of(v); w != nil do reveal_setting_in_file(w, scope_of(v.editor), v.row.item.key, v.editor.language)
}

@(private = "file")
show_setting_menu :: proc(v: ^Row_View, anchor: ^dom.Element) {
	w := window_of(v)
	if w == nil do return
	Target :: struct {
		key, language: string,
		scope:         Scope_Kind,
		folder:        base.Uri,
	}
	e := v.editor
	t := new_clone(Target{strings.clone(v.row.item.key, heap()), strings.clone(e.language, heap()), e.scope, base.uri_clone(e.folder, heap())}, heap())
	state := setting_state(w, scope_of(e), v.row.item, e.language, e.restricted)
	show_menu(w, anchor, {
		{label = "Reset Setting", disabled = !state.is_configured, run = proc(data: rawptr, w: ^wb.Workbench) {
			t := (^Target)(data)
			base.promise_release(setting_write(w, {t.scope, t.folder}, t.key, nil, t.language))
		}},
		{},
		{label = "Copy Setting ID", run = proc(data: rawptr, w: ^wb.Workbench) {copy_text(w, (^Target)(data).key)}},
		{label = "Copy Setting as JSON", run = proc(data: rawptr, w: ^wb.Workbench) {
			t := (^Target)(data)
			model := settings_model_create()
			defer settings_model_destroy(model)
			item := model.by_key[t.key]
			if item == nil do return
			value := setting_state(w, {t.scope, t.folder}, item, t.language, nil).value
			copy_text(w, joined(json_value_text(t.key), ": ", base.json_to_formatted_string(value, {insert_spaces = false}, context.temp_allocator)))
		}},
		{},
		{label = "Show in settings.json", run = proc(data: rawptr, w: ^wb.Workbench) {
			t := (^Target)(data)
			reveal_setting_in_file(w, {t.scope, t.folder}, t.key, t.language)
		}},
	}, t, proc(data: rawptr) {
		t := (^Target)(data)
		delete(t.key, heap())
		delete(t.language, heap())
		base.uri_destroy(t.folder, heap())
		free(t, heap())
	})
}

@(private)
copy_text :: proc(w: ^wb.Workbench, text: string) {
	platform.clipboard_service_write_text(w.services.clipboard, to16(text))
}

@(private = "file")
height_changed :: proc(v: ^Row_View) {
	if v.row == nil do return
	for r, i in v.editor.rows do if r == v.row {
		base_ui.list_update_element_height(v.editor.list.list, i, nil)
		return
	}
}

@(private)
row_view_layout :: proc(v: ^Row_View) {if v.input != nil do base_ui.input_box_layout(v.input)}

@(private = "file")
show_invalid :: proc(v: ^Row_View, message: string, measure := true) {
	if v.invalid == nil do return
	was := dom.has_class(v.invalid, "visible")
	dom.set_text_utf8(v.invalid, message)
	dom.toggle_class(v.invalid, "visible", message != "")
	if measure && (was || message != "") do height_changed(v)
}

// ---------------------------------------------------------------------------------------------------------------------
// Changes from outside and to the outside

@(private = "file")
has_focus_inside :: proc(v: ^Row_View) -> bool {
	active := dom.active_element(v.container.doc)
	return active != nil && dom.contains(v.container, active)
}

@(private)
row_view_refresh :: proc(v: ^Row_View) {
	if v.row == nil || v.row.kind != .Setting do return
	w := window_of(v)
	if w == nil do return
	state := setting_state(w, scope_of(v.editor), v.row.item, v.editor.language, v.editor.restricted)
	if base.js_value_equals(state.value, v.shown) && v.row.item.kind != .Object && v.row.item.kind != .Pattern_List {
		fill_indicators(v, w, state)
		return
	}
	if v.pending || v.editing != NOT_EDITING || v.input != nil && base_ui.input_box_has_focus(v.input) && same_input(v, state.value) {
		// The user is writing; what is written wins
		v.stale = true
		if !v.pending && v.editing == NOT_EDITING {
			base.js_value_destroy(v.shown, heap())
			v.shown = base.js_value_clone(state.value, heap())
			v.stale = false
		}
		fill_indicators(v, w, state)
		return
	}
	rebuild(v)
}

@(private = "file")
same_input :: proc(v: ^Row_View, value: base.Js_Value) -> bool {
	parsed, problem := input_value(v)
	return problem == "" && base.js_value_equals(parsed, value)
}

@(private = "file")
rebuild :: proc(v: ^Row_View) {
	row, editing, focused := v.row, v.editing, has_focus_inside(v)
	drop_content(v)
	v.row, v.editing = row, editing
	build(v)
	height_changed(v)
	if !focused do return
	if v.editing != NOT_EDITING do focus_edit_field(v)
	else if v.first_control != nil do dom.focus(v.first_control)
}

// Out of a handler of a widget that the rebuild destroys.
@(private = "file")
rebuild_soon :: proc(v: ^Row_View) {
	wb.sh_clear_timer(&v.rebuild_timer)
	v.rebuild_timer = base.set_timeout(0, v, proc(data: rawptr) {
		v := (^Row_View)(data)
		v.rebuild_timer = 0
		if v.root != nil do rebuild(v)
	})
}

// Writes the value; nil resets. The value may be temporary.
@(private = "file")
commit :: proc(v: ^Row_View, value: base.Js_Value) {
	w := window_of(v)
	if w == nil || v.row == nil do return
	item := v.row.item
	Commit :: struct {
		window: int,
		key:    string,
	}
	c := new_clone(Commit{w.id, item.key}, heap())
	scope := scope_of(v.editor)
	written := value
	if scope.kind == .User && v.editor.language == "" && base.js_value_equals(value, item.schema.default) do written = nil
	p := setting_write(w, scope, item.key, written, v.editor.language)
	defer base.promise_release(p)
	_ = wb.sh_then(p, c, proc(data: rawptr, _: struct{}, err: base.Error) {
		c := (^Commit)(data)
		if err == nil do return
		// Not written: the row shows what counts
		if window := wb.application_get_window(c.window); window != nil && !base.is_cancellation_error(err) do wb.sh_report(window, err)
		if e := settings_editor_of(c.window); e != nil do for view in e.live do if view.row.kind == .Setting && view.row.item.key == c.key {
			view.pending = false
			rebuild(view)
			break
		}
	}, proc(data: rawptr) {free(data, heap())})
}

// ---------------------------------------------------------------------------------------------------------------------
// Controls

@(private = "file")
build_control :: proc(v: ^Row_View, w: ^wb.Workbench, item: ^Setting_Item, state: Setting_State) {
	control := wb.sh_append(v.root, "setting-item-control")
	#partial switch item.kind {
	case .Enum: build_enum(v, w, control, item, state)
	case .Number, .String, .Multiline:
		dom.add_class(control, "number" if item.kind == .Number else "text")
		if item.kind == .Multiline do dom.add_class(control, "multiline")
		v.input = base_ui.input_box_create(control, platform_ui.context_view_provider(w.services), {
			aria_label = setting_name(item), input_box_styles = platform_ui.DEFAULT_INPUT_BOX_STYLES,
			flexible_height = item.kind == .Multiline, flexible_max_height = 150 if item.kind == .Multiline else nil,
		})
		text: string
		#partial switch x in state.value {
		case string: text = x
		case f64: text = number_text(x)
		}
		base_ui.input_box_set_value(v.input, text)
		v.first_control = v.input.input
		base.store_add(&v.store, base.subscribe(&v.input.on_did_change, v, proc(data: rawptr, _: string) {
			v := (^Row_View)(data)
			_, problem := input_value(v)
			show_invalid(v, problem)
			v.pending = true
			wb.sh_clear_timer(&v.save_timer)
			if problem != "" do return
			v.save_timer = base.set_timeout(SAVE_DELAY, v, proc(data: rawptr) {
				v := (^Row_View)(data)
				v.save_timer = 0
				save_pending(v)
			})
		}))
		base.store_add(&v.store, base.subscribe(&v.input.on_did_height_change, v, proc(data: rawptr, _: f64) {height_changed((^Row_View)(data))}))
		wb.sh_listen(&v.store, v.input.input, .Blur, v, proc(data: rawptr, _: ^dom.Event) {
			v := (^Row_View)(data)
			save_pending(v)
			if v.stale do rebuild_soon(v)
		})
		if item.kind != .Multiline do wb.sh_listen(&v.store, v.input.input, .Key_Down, v, proc(data: rawptr, ev: ^dom.Event) {
			if ev.key != "Enter" || ev.is_composing do return
			save_pending((^Row_View)(data))
			base_ui.event_helper_stop(ev, true)
		})
	case .String_List, .Object, .Pattern_List:
		fill_entries(v, item, state)
		build_entries(v, w, control, item)
	case .Checkbox_Object: build_checks(v, control, item, state)
	}
}

// What the input says, in the terms of the setting. The value is temporary; nil = nothing, for settings that can be null.
@(private = "file")
input_value :: proc(v: ^Row_View) -> (value: base.Js_Value, problem: string) {
	item := v.row.item
	text := base_ui.input_box_value(v.input)
	if item.kind == .Number {
		trimmed := strings.trim_space(text)
		if trimmed == "" {
			if .Null in item.schema.type do return base.Js_Null{}, ""
			return nil, "Value must be a number."
		}
		number, ok := strconv.parse_f64(trimmed)
		if !ok do return nil, "Value must be a number."
		return number, validate_setting_value(item.schema, number)
	}
	if text == "" && .Null in item.schema.type do return base.Js_Null{}, ""
	return text, validate_setting_value(item.schema, text)
}

@(private = "file")
save_pending :: proc(v: ^Row_View) {
	wb.sh_clear_timer(&v.save_timer)
	if !v.pending || v.input == nil do return
	value, problem := input_value(v)
	if problem != "" do return // stays in the field with the message
	v.pending = false
	if base.js_value_equals(value, v.shown) do return
	base.js_value_destroy(v.shown, heap())
	v.shown = base.js_value_clone(value, heap())
	commit(v, value)
}

@(private = "file")
build_enum :: proc(v: ^Row_View, w: ^wb.Workbench, control: ^dom.Element, item: ^Setting_Item, state: Setting_State) {
	s := item.schema
	options := make([dynamic]base_ui.Select_Option_Item, context.temp_allocator)
	selected := -1
	for value, i in s.enum_ {
		text := value.(string) or_else json_value_text(value)
		o := base_ui.Select_Option_Item{text = s.enum_item_labels[i] if i < len(s.enum_item_labels) && s.enum_item_labels[i] != "" else text}
		if o.text != text do o.detail = text
		if o.text == "" do o.text = "(empty)"
		if i < len(s.markdown_enum_descriptions) && s.markdown_enum_descriptions[i] != "" do o.description, o.description_is_markdown = s.markdown_enum_descriptions[i], true
		else if i < len(s.enum_descriptions) do o.description = s.enum_descriptions[i]
		if base.js_value_equals(value, state.default) do o.decorator_right = "default"
		if base.js_value_equals(value, state.value) do selected = i
		append(&options, o)
	}
	if .Null in s.type && !has_null(s.enum_) {
		if state.value == nil || is_null(state.value) do selected = len(options)
		append(&options, base_ui.Select_Option_Item{text = "null", decorator_right = "default" if is_null(state.default) else ""})
	}
	if selected < 0 { // a value that is not allowed any more; the message below says so
		selected = len(options)
		append(&options, base_ui.Select_Option_Item{text = state.value.(string) or_else json_value_text(state.value), is_disabled = true})
	}
	v.select = base_ui.select_box_create(v.root.doc, options[:], selected, platform_ui.context_view_provider(w.services), platform_ui.DEFAULT_SELECT_BOX_STYLES, {
		use_custom_drawn = true, aria_label = setting_name(item),
	})
	base_ui.select_box_render(v.select, control)
	v.first_control = base_ui.select_box_get_dom_node(v.select)
	base.store_add(&v.store, base_ui.select_box_on_did_select(v.select, v, proc(data: rawptr, chosen: base_ui.Select_Data) {
		v := (^Row_View)(data)
		values := v.row.item.schema.enum_
		value: base.Js_Value = base.Js_Null{}
		if chosen.index < len(values) do value = values[chosen.index]
		if !base.js_value_equals(value, v.shown) do commit(v, value)
	}))
}

@(private = "file")
is_null :: proc(value: base.Js_Value) -> bool {
	_, ok := value.(base.Js_Null)
	return ok
}

@(private = "file")
has_null :: proc(values: []base.Js_Value) -> bool {
	for x in values do if is_null(x) do return true
	return false
}

// ---------------------------------------------------------------------------------------------------------------------
// An object with known switches

@(private = "file")
build_checks :: proc(v: ^Row_View, control: ^dom.Element, item: ^Setting_Item, state: Setting_State) {
	own, _ := state.value.(^base.Js_Object)
	defaults, _ := state.default.(^base.Js_Object)
	cursor: base.Js_Map_Cursor
	for key, child in base.js_map_next(&item.schema.properties, &cursor) {
		value := base.js_object_get(own, key) if own != nil else nil
		if value == nil && defaults != nil do value = base.js_object_get(defaults, key)
		if value == nil do value = child.default
		line := wb.sh_append(control, "setting-list-check")
		check := base_ui.checkbox_create(v.root.doc, key, value.(bool) or_else false, platform_ui.DEFAULT_CHECKBOX_STYLES)
		dom.append_child(line, check.dom_node)
		if v.first_control == nil do v.first_control = check.dom_node
		append(&v.checks, check)
		append(&v.check_keys, key)
		text := schema_markdown(child)
		text_element(line, "setting-list-check-text", joined(key, ": ", text) if text != "" else key)
		base.store_add(&v.store, base.subscribe(&check.on_change, v, proc(data: rawptr, _: bool) {
			v := (^Row_View)(data)
			w := window_of(v)
			if w == nil do return
			// Keep what the user has, and only name the keys that differ from the defaults
			now := setting_state(w, scope_of(v.editor), v.row.item, v.editor.language, nil)
			old, _ := now.own.(^base.Js_Object)
			standard, _ := now.default.(^base.Js_Object)
			next := base.js_object_create(context.temp_allocator)
			for c, i in v.checks {
				name := v.check_keys[i]
				checked := base_ui.checkbox_is_checked(c)
				usual := base.js_object_get(standard, name) if standard != nil else nil
				if usual == nil do usual = (base.js_map_get(&v.row.item.schema.properties, name) or_else nil).default
				was_set := old != nil && base.js_object_has(old, name)
				if was_set || checked != (usual.(bool) or_else false) do base.js_object_set(next, name, checked)
			}
			commit(v, next)
		}))
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Lists and objects

@(private = "file")
fill_entries :: proc(v: ^Row_View, item: ^Setting_Item, state: Setting_State) {
	free_entries(v)
	out := make([dynamic]List_Entry, heap())
	if item.kind == .String_List {
		if list, ok := state.value.(^base.Js_Array); ok do for x in list.items do append(&out, List_Entry{key = strings.clone(x.(string) or_else json_value_text(x), heap()), from_default = !state.is_configured})
		v.entries = out[:]
		return
	}
	own, _ := state.own.(^base.Js_Object)
	defaults, _ := state.default.(^base.Js_Object)
	cursor: base.Js_Map_Cursor
	if defaults != nil do for key, value in base.js_map_next(&defaults.props, &cursor) {
		shown, from_default := value, true
		if own != nil && base.js_object_has(own, key) do shown, from_default = base.js_object_get(own, key), false
		append(&out, List_Entry{strings.clone(key, heap()), base.js_value_clone(shown, heap()), from_default, true})
	}
	cursor = {}
	if own != nil do for key, value in base.js_map_next(&own.props, &cursor) {
		if defaults != nil && base.js_object_has(defaults, key) do continue
		append(&out, List_Entry{strings.clone(key, heap()), base.js_value_clone(value, heap()), false, false})
	}
	v.entries = out[:]
}

@(private = "file")
build_entries :: proc(v: ^Row_View, w: ^wb.Workbench, control: ^dom.Element, item: ^Setting_Item) {
	index_of :: proc(ev: ^dom.Event) -> int {
		text, _ := dom.get_attribute(dom.closest(ev.current_target, ".setting-list-row"), "data-index")
		n, _ := strconv.parse_int(text)
		return n
	}
	if item.kind == .Object && len(v.entries) > 0 {
		header := wb.sh_append(control, "setting-list-row header")
		text_element(header, "setting-list-text", "Item")
		text_element(header, "setting-list-text", "Value")
	}
	for entry, i in v.entries {
		if v.editing == i {
			build_edit_line(v, w, control, item, entry)
			continue
		}
		if item.kind == .Pattern_List {
			if on, is_bool := entry.value.(bool); is_bool && !on do continue // switched off
		}
		line := wb.sh_append(control, "setting-list-row")
		dom.set_attribute(line, "data-index", wb.sh_int(i))
		dom.toggle_class(line, "from-default", entry.from_default)
		name := text_element(line, "setting-list-text", entry.key)
		dom.set_attribute(name, "title", entry.key)
		if item.kind == .Object do text_element(line, "setting-list-text", entry.value.(string) or_else json_value_text(entry.value))
		if item.kind == .Pattern_List do if o, ok := entry.value.(^base.Js_Object); ok {
			text_element(line, "setting-list-text", joined("when ", wb.sh_text(base.js_object_get(o, "when"))))
		}
		actions := wb.sh_append(line, "setting-list-actions")
		if item.kind == .String_List && len(v.entries) > 1 {
			if i > 0 do icon_button(actions, base.CODICON_ARROW_UP, "Move Up", v, proc(data: rawptr, ev: ^dom.Event) {move_entry((^Row_View)(data), index_of(ev), -1)})
			if i < len(v.entries) - 1 do icon_button(actions, base.CODICON_ARROW_DOWN, "Move Down", v, proc(data: rawptr, ev: ^dom.Event) {move_entry((^Row_View)(data), index_of(ev), 1)})
		}
		icon_button(actions, base.CODICON_EDIT, "Edit Item", v, proc(data: rawptr, ev: ^dom.Event) {
			v := (^Row_View)(data)
			start_editing(v, index_of(ev))
		})
		if item.kind == .Object && !entry.from_default && entry.has_default {
			icon_button(actions, base.CODICON_DISCARD, "Reset Item", v, proc(data: rawptr, ev: ^dom.Event) {remove_entry((^Row_View)(data), index_of(ev))})
		} else if can_remove(item, entry) {
			icon_button(actions, base.CODICON_CLOSE, "Remove Item", v, proc(data: rawptr, ev: ^dom.Event) {remove_entry((^Row_View)(data), index_of(ev))})
		}
		wb.sh_listen(&v.store, line, .Dblclick, v, proc(data: rawptr, ev: ^dom.Event) {
			text, _ := dom.get_attribute(ev.current_target, "data-index")
			n, _ := strconv.parse_int(text)
			start_editing((^Row_View)(data), n)
		})
	}
	if v.editing == NEW_ENTRY {
		build_edit_line(v, w, control, item, {})
		return
	}
	if item.kind == .Object && !takes_new_keys(item.schema) && len(free_keys(v, item.schema, "")) == 0 do return
	holder := wb.sh_append(control, "setting-list-add")
	button := base_ui.button_create(holder, {styles = platform_ui.DEFAULT_BUTTON_STYLES, secondary = true})
	base_ui.button_set_label(button, "Add Pattern" if item.kind == .Pattern_List else "Add Item")
	append(&v.buttons, button)
	if v.first_control == nil do v.first_control = button.element
	base.store_add(&v.store, base.subscribe(&button.on_did_click, v, proc(data: rawptr, _: ^dom.Event) {start_editing((^Row_View)(data), NEW_ENTRY)}))
}

@(private = "file")
start_editing :: proc(v: ^Row_View, index: int) {
	v.editing = index
	// The new fields take the focus, also when it was in an element that goes away
	dom.focus(v.first_control if v.first_control != nil else v.root)
	rebuild_soon(v)
}

@(private = "file")
stop_editing :: proc(v: ^Row_View) {
	v.editing = NOT_EDITING
	rebuild_soon(v)
}

// A default can only be switched off, if it is a switch.
@(private = "file")
can_remove :: proc(item: ^Setting_Item, entry: List_Entry) -> bool {
	if item.kind != .Object || !entry.has_default do return true
	_, is_switch := entry.value.(bool)
	return is_switch
}

@(private = "file")
takes_new_keys :: proc(s: ^base.Json_Schema) -> bool {
	if base.js_map_len(&s.pattern_properties) > 0 do return true
	switch extra in s.additional_properties {
	case bool: return extra
	case ^base.Json_Schema: return true
	}
	return true
}

// Known keys that are not in use, and `keep`. Temporary.
@(private = "file")
free_keys :: proc(v: ^Row_View, s: ^base.Json_Schema, keep: string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	used :: proc(v: ^Row_View, key: string) -> bool {
		for x in v.entries do if x.key == key do return true
		return false
	}
	cursor: base.Js_Map_Cursor
	for key in base.js_map_next(&s.properties, &cursor) do if key == keep || !used(v, key) do append(&out, key)
	if s.property_names != nil do for x in s.property_names.enum_ do if key, ok := x.(string); ok && (key == keep || !used(v, key)) && !slice.contains(out[:], key) do append(&out, key)
	return out[:]
}

@(private = "file")
build_edit_line :: proc(v: ^Row_View, w: ^wb.Workbench, control: ^dom.Element, item: ^Setting_Item, entry: List_Entry) {
	line := wb.sh_append(control, "setting-list-edit")
	field := wb.sh_append(line, "setting-list-field")
	items, _ := item.schema.items.(^base.Json_Schema)
	placeholder := "Item..."
	if item.kind == .Pattern_List do placeholder = "Pattern, for example **/*.js"
	names: []string
	if item.kind == .Object do names = free_keys(v, item.schema, entry.key)
	switch {
	case item.kind == .String_List && items != nil && len(items.enum_) > 0:
		list := make([dynamic]string, context.temp_allocator)
		unique := item.schema.unique_items.? or_else false
		for x in items.enum_ {
			text := x.(string) or_else ""
			if unique && text != entry.key {
				taken := false
				for other in v.entries do if other.key == text do taken = true
				if taken do continue
			}
			append(&list, text)
		}
		make_key_select(v, w, field, list[:], entry.key)
	case item.kind == .Object && !takes_new_keys(item.schema): make_key_select(v, w, field, names, entry.key)
	case:
		v.key_input = suggest_input_create(w, field, {placeholder = placeholder, aria_label = placeholder, input_box_styles = platform_ui.DEFAULT_INPUT_BOX_STYLES}, {v, proc(data: rawptr, before: string) -> ([]Suggestion, int) {
			v := (^Row_View)(data)
			if v.row == nil || v.row.item.kind != .Object do return nil, 0
			keep := v.entries[v.editing].key if v.editing >= 0 && v.editing < len(v.entries) else ""
			out := make([dynamic]Suggestion, context.temp_allocator)
			for key in free_keys(v, v.row.item.schema, keep) {
				child := base.js_map_get(&v.row.item.schema.properties, key) or_else nil
				append(&out, Suggestion{key, schema_markdown(child) if child != nil else "", key})
			}
			return out[:], 0
		}}, v)
		suggest_input_set_value(v.key_input, entry.key)
		wb.sh_assign(&v.chosen_key, entry.key)
		v.key_input.on_enter = proc(data: rawptr) {accept_edit((^Row_View)(data))}
		v.key_input.on_escape = proc(data: rawptr) -> bool {
			stop_editing((^Row_View)(data))
			return true
		}
		if item.kind == .Object do wb.sh_listen(&v.store, v.key_input.box.input, .Blur, v, proc(data: rawptr, _: ^dom.Event) {
			// The kind of the value depends on the key
			v := (^Row_View)(data)
			if v.key_input == nil do return
			key := suggest_input_value(v.key_input)
			if key == v.chosen_key do return
			before, _ := object_value_schema(v.row.item.schema, v.chosen_key)
			after, _ := object_value_schema(v.row.item.schema, key)
			wb.sh_assign(&v.chosen_key, key)
			if before != after do make_value_field(v, nil)
		})
	}
	if item.kind == .Object {
		v.value_field = wb.sh_append(line, "setting-list-field")
		make_value_field(v, entry.value)
	}
	ok := base_ui.button_create(line, {styles = platform_ui.DEFAULT_BUTTON_STYLES})
	base_ui.button_set_label(ok, "OK")
	cancel := base_ui.button_create(line, {styles = platform_ui.DEFAULT_BUTTON_STYLES, secondary = true})
	base_ui.button_set_label(cancel, "Cancel")
	append(&v.buttons, ok, cancel)
	base.store_add(&v.store, base.subscribe(&ok.on_did_click, v, proc(data: rawptr, _: ^dom.Event) {accept_edit((^Row_View)(data))}))
	base.store_add(&v.store, base.subscribe(&cancel.on_did_click, v, proc(data: rawptr, _: ^dom.Event) {stop_editing((^Row_View)(data))}))
	wb.sh_listen(&v.store, line, .Key_Down, v, proc(data: rawptr, ev: ^dom.Event) {
		if ev.default_prevented || ev.key != "Escape" do return
		base_ui.event_helper_stop(ev, true)
		stop_editing((^Row_View)(data))
	})
}

@(private = "file")
make_key_select :: proc(v: ^Row_View, w: ^wb.Workbench, field: ^dom.Element, names: []string, current: string) {
	options := make([]base_ui.Select_Option_Item, len(names), context.temp_allocator)
	selected := 0
	for name, i in names {
		child := base.js_map_get(&v.row.item.schema.properties, name) or_else nil
		options[i] = {text = name, description = schema_markdown(child) if child != nil else ""}
		if name == current do selected = i
	}
	v.key_names = clone_strings(names)
	v.key_select = base_ui.select_box_create(field.doc, options, selected, platform_ui.context_view_provider(w.services), platform_ui.DEFAULT_SELECT_BOX_STYLES, {use_custom_drawn = true, aria_label = "Item"})
	base_ui.select_box_render(v.key_select, field)
	if len(names) > 0 do wb.sh_assign(&v.chosen_key, names[selected])
	base.store_add(&v.store, base_ui.select_box_on_did_select(v.key_select, v, proc(data: rawptr, chosen: base_ui.Select_Data) {
		v := (^Row_View)(data)
		if chosen.index >= len(v.key_names) do return
		wb.sh_assign(&v.chosen_key, v.key_names[chosen.index])
		if v.value_field != nil do make_value_field(v, nil)
	}))
}

@(private = "file")
SWITCHES := [2]base.Js_Value{true, false}

// The options of a value with few possibilities.
@(private = "file")
value_options :: proc(s: ^base.Json_Schema) -> []base.Js_Value {
	if s == nil do return nil
	if len(s.enum_) > 0 do return s.enum_
	return SWITCHES[:] if s.type == {.Boolean} else nil
}

@(private = "file")
make_value_field :: proc(v: ^Row_View, value: base.Js_Value) {
	w := window_of(v)
	if w == nil do return
	drop_value_field(v)
	dom.clear_children(v.value_field)
	s, _ := object_value_schema(v.row.item.schema, v.chosen_key)
	current := value
	if current == nil && s != nil do current = s.default
	if values := value_options(s); values != nil {
		options := make([]base_ui.Select_Option_Item, len(values), context.temp_allocator)
		selected := 0
		for x, i in values {
			options[i] = {text = x.(string) or_else json_value_text(x), description = s.enum_descriptions[i] if i < len(s.enum_descriptions) else ""}
			if base.js_value_equals(x, current) do selected = i
		}
		v.value_select = base_ui.select_box_create(v.root.doc, options, selected, platform_ui.context_view_provider(w.services), platform_ui.DEFAULT_SELECT_BOX_STYLES, {use_custom_drawn = true, aria_label = "Value"})
		base_ui.select_box_render(v.value_select, v.value_field)
		v.value_select_index = selected
		_ = base_ui.select_box_on_did_select(v.value_select, v, proc(data: rawptr, chosen: base_ui.Select_Data) {(^Row_View)(data).value_select_index = chosen.index})
		return
	}
	v.value_input = base_ui.input_box_create(v.value_field, platform_ui.context_view_provider(w.services), {placeholder = "Value...", aria_label = "Value", input_box_styles = platform_ui.DEFAULT_INPUT_BOX_STYLES})
	if current != nil do base_ui.input_box_set_value(v.value_input, current.(string) or_else json_value_text(current))
	_ = dom.add_listener(v.value_input.input, .Key_Down, v, proc(data: rawptr, ev: ^dom.Event) {
		if ev.key != "Enter" || ev.is_composing do return
		base_ui.event_helper_stop(ev, true)
		accept_edit((^Row_View)(data))
	})
}

@(private = "file")
focus_edit_field :: proc(v: ^Row_View) {
	if v.key_input != nil do base_ui.input_box_focus(v.key_input.box)
	else if v.key_select != nil do base_ui.select_box_focus(v.key_select)
}

@(private = "file")
accept_edit :: proc(v: ^Row_View) {
	if v.row == nil || v.editing == NOT_EDITING do return
	item := v.row.item
	key := suggest_input_value(v.key_input) if v.key_input != nil else strings.clone(v.chosen_key, context.temp_allocator)
	if key == "" {
		stop_editing(v)
		return
	}
	value: base.Js_Value
	if item.kind == .Object {
		s, allowed := object_value_schema(item.schema, key)
		if message := validate_property_name(item.schema, key); message != "" || !allowed {
			show_invalid(v, message if message != "" else fmt.tprintf("Property %s is not allowed.", key))
			return
		}
		if v.value_select != nil {
			if values := value_options(s); v.value_select_index < len(values) do value = values[v.value_select_index]
		} else if v.value_input != nil {
			ok: bool
			value, ok = parse_value(s, base_ui.input_box_value(v.value_input))
			if !ok {
				show_invalid(v, "Value must be a number.")
				return
			}
		}
		if s != nil do if message := validate_setting_value(s, value); message != "" {
			show_invalid(v, message)
			return
		}
	}
	next: base.Js_Value
	if item.kind == .String_List {
		list := base.js_array_create(context.temp_allocator)
		for x, i in v.entries do append(&list.items, base.Js_Value(key if i == v.editing else x.key))
		if v.editing == NEW_ENTRY do append(&list.items, base.Js_Value(key))
		next = list
	} else {
		old := v.entries[v.editing] if v.editing >= 0 else List_Entry{}
		for x, i in v.entries do if x.key == key && i != v.editing && !(item.kind == .Pattern_List && base.js_value_equals(x.value, false)) {
			show_invalid(v, fmt.tprintf("There already is an item \"%s\".", key))
			return
		}
		if item.kind == .Pattern_List {
			value = true
			if o, ok := old.value.(^base.Js_Object); ok do value = o
		}
		next = own_object(v, old.key if old.key != key else "", key, value)
	}
	if message := validate_setting_value(item.schema, next); message != "" {
		show_invalid(v, message)
		return
	}
	v.editing = NOT_EDITING
	commit(v, next)
	rebuild_soon(v)
}

// The text of a field in the type of the schema. Without a schema whatever JSON says, else text.
@(private = "file")
parse_value :: proc(s: ^base.Json_Schema, text: string) -> (value: base.Js_Value, ok: bool) {
	takes :: proc(s: ^base.Json_Schema, type: base.Json_Schema_Type) -> bool {
		if s == nil do return true
		if type in s.type do return true
		for child in s.any_of do if takes(child, type) do return true
		return s.type == {} && len(s.any_of) == 0
	}
	trimmed := strings.trim_space(text)
	if takes(s, .Boolean) && (trimmed == "true" || trimmed == "false") do return trimmed == "true", true
	if takes(s, .Number) || takes(s, .Integer) do if number, is_number := strconv.parse_f64(trimmed); is_number do return number, true
	if takes(s, .String) do return text, true
	return nil, false
}

// What the scope says itself, with one key more or less; the keys that only have their default stay out. Temporary.
@(private = "file")
own_object :: proc(v: ^Row_View, without, key: string, value: base.Js_Value) -> base.Js_Value {
	out := base.js_object_create(context.temp_allocator)
	written := key == ""
	for x in v.entries {
		switch {
		case x.key == key && key != "":
			base.js_object_set(out, key, base.js_value_clone(value, context.temp_allocator))
			written = true
		case x.key == without && without != "":
			if !x.has_default do continue
			// A default can only be switched off
			if v.row.item.kind == .Pattern_List do base.js_object_set(out, x.key, false)
			else if _, is_switch := x.value.(bool); is_switch && x.from_default do base.js_object_set(out, x.key, false)
		case !x.from_default: base.js_object_set(out, x.key, base.js_value_clone(x.value, context.temp_allocator))
		}
	}
	if !written do base.js_object_set(out, key, base.js_value_clone(value, context.temp_allocator))
	return out if base.js_map_len(&out.props) > 0 else nil
}

@(private = "file")
remove_entry :: proc(v: ^Row_View, index: int) {
	if index < 0 || index >= len(v.entries) do return
	if v.row.item.kind != .String_List {
		commit(v, own_object(v, v.entries[index].key, "", nil))
		return
	}
	list := base.js_array_create(context.temp_allocator)
	for x, i in v.entries do if i != index do append(&list.items, base.Js_Value(x.key))
	if message := validate_setting_value(v.row.item.schema, list); message != "" do show_invalid(v, message)
	else do commit(v, list)
}

@(private = "file")
move_entry :: proc(v: ^Row_View, index, by: int) {
	other := index + by
	if index < 0 || other < 0 || index >= len(v.entries) || other >= len(v.entries) do return
	list := base.js_array_create(context.temp_allocator)
	for x in v.entries do append(&list.items, base.Js_Value(x.key))
	list.items[index], list.items[other] = list.items[other], list.items[index]
	commit(v, list)
}

// The fonts of this computer, for the command that chooses one.
@(private)
font_families :: proc() -> []string {
	list := gfx.font_families(context.temp_allocator)
	slice.sort_by(list, proc(a, b: string) -> bool {return strings.to_lower(a, context.temp_allocator) < strings.to_lower(b, context.temp_allocator)})
	return list
}
