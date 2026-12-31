// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/browser/debugConfigurationManager.ts (MIT).
// The launch configurations: .vscode/launch.json of every folder and the "launch" setting of the user, and which one is chosen.
package wb_debug

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import wb "hc:workbench"

@(private = "file")
SELECTED_ROOT :: "debug.selectedroot"
@(private = "file")
SELECTED_NAME :: "debug.selectedconfigname"
@(private = "file")
SELECTED_TYPE :: "debug.selectedtype"

@(private)
Launch :: struct {
	d:      ^Debug,
	folder: string, // uri of the workspace folder, "" for the settings of the user; owned
	path:   string, // of the folder; owned
	name:   string, // owned
	uri:    base.Uri, // of the file; owned
	config: ^base.Js_Object, // nil without a file; owned
	exists: bool,
}

@(private = "file")
launch_destroy :: proc(l: ^Launch) {
	h := heap()
	wb.sh_drop(l.folder)
	wb.sh_drop(l.path)
	wb.sh_drop(l.name)
	base.uri_destroy(l.uri, h)
	if l.config != nil do base.js_value_destroy(l.config, h)
	free(l, h)
}

@(private)
launches_destroy :: proc(d: ^Debug) {
	base.store_destroy(&d.launch_watch)
	for l in d.launches do launch_destroy(l)
	delete(d.launches)
}

@(private = "file")
launch_read :: proc(l: ^Launch) {
	h := heap()
	if l.config != nil do base.js_value_destroy(l.config, h)
	l.config, l.exists = nil, false
	if l.folder == "" {
		v := platform.configuration_service_inspect(l.d.w.services.configuration, "launch")
		if o, ok := platform.get_config_value_in_target(v, .User).(^base.Js_Object); ok {
			l.config = base.js_value_clone(o, h).(^base.Js_Object)
			l.exists = true
		}
		return
	}
	path := base.uri_fs_path(l.uri, context.temp_allocator)
	bytes, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return
	l.exists = true
	if o, ok := base.json_parse(string(bytes), allocator = h).(^base.Js_Object); ok do l.config = o
}

// Reads all files again. They are small, and a start must not use an older version than the one the user just saved.
@(private)
launches_reload :: proc(d: ^Debug) {
	for l in d.launches do launch_read(l)
	keep_selection(d)
}

@(private)
launches_init :: proc(d: ^Debug) {
	launches_rebuild(d)
	s := d.w.services.storage
	if root, ok := platform.storage_service_get(s, SELECTED_ROOT, .Workspace); ok {
		for l, i in d.launches do if uri_key(l.uri) == root do d.selected = i
	}
	if name, ok := platform.storage_service_get(s, SELECTED_NAME, .Workspace); ok do wb.sh_assign(&d.selected_name, name)
	if type, ok := platform.storage_service_get(s, SELECTED_TYPE, .Workspace); ok do wb.sh_assign(&d.selected_type, type)
	keep_selection(d)
	base.store_add(&d.store, base.subscribe(&d.w.workspace_info.service.on_did_change_workspace_folders, d, proc(data: rawptr, _: platform.Workspace_Folders_Change_Event) {
		d := (^Debug)(data)
		launches_rebuild(d)
		launches_changed(d)
	}))
	base.store_add(&d.store, base.subscribe(&d.w.services.configuration.on_did_change_configuration, d, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		d := (^Debug)(data)
		if !wb.sh_affects(e, "launch") do return
		launches_reload(d)
		launches_changed(d)
	}))
}

@(private = "file")
launches_rebuild :: proc(d: ^Debug) {
	base.store_clear(&d.launch_watch)
	for l in d.launches do launch_destroy(l)
	clear(&d.launches)
	h := heap()
	for f in d.w.workspace.folders {
		l := wb.sh_new(Launch)
		l.d, l.folder, l.name = d, wb.sh_clone(uri_key(f.uri)), wb.sh_clone(f.name)
		l.path = base.uri_fs_path(f.uri, h)
		l.uri = platform.workspace_folder_to_resource(f, ".vscode/launch.json", h)
		launch_read(l)
		append(&d.launches, l)
		if d.w.services.files != nil do base.store_add(&d.launch_watch, platform.file_service_watch(d.w.services.files, l.uri))
	}
	user := wb.sh_new(Launch)
	user.d, user.folder, user.path, user.name = d, wb.sh_clone(""), wb.sh_clone(""), wb.sh_clone("user settings")
	user.uri = base.uri_clone(d.w.services.configuration.settings_resource, h)
	launch_read(user)
	append(&d.launches, user)
	if d.w.services.files != nil {
		base.store_add(&d.launch_watch, base.subscribe(&d.w.services.files.on_did_files_change, d, proc(data: rawptr, e: ^platform.File_Changes_Event) {
			d := (^Debug)(data)
			touched := false
			for l in d.launches do if l.folder != "" && platform.file_changes_event_contains(e, l.uri) {
				launch_read(l)
				touched = true
			}
			if !touched do return
			keep_selection(d)
			launches_changed(d)
		}))
	}
	d.selected = min(d.selected, len(d.launches) - 1)
	keep_selection(d)
}

@(private)
launches_changed :: proc(d: ^Debug) {
	update_keys(d)
	changed(d, {.Launches})
}

@(private)
launch_folder :: proc(l: ^Launch) -> ^platform.Workspace_Folder {
	if l == nil || l.folder == "" do return nil
	for f in l.d.w.workspace.folders do if uri_key(f.uri) == l.folder do return f
	return nil
}

@(private)
selected_launch :: proc(d: ^Debug) -> ^Launch {
	return d.launches[d.selected] if d.selected >= 0 && d.selected < len(d.launches) else nil
}

@(private)
Config_Entry :: struct { // borrowed
	launch:   ^Launch,
	name:     string, // unique in the launch; in the temp allocator
	object:   ^base.Js_Object,
	compound: bool,
	group:    string,
	order:    f64,
	index:    int,
}

// The configurations and compounds of a launch, sorted and without the hidden ones.
@(private)
launch_entries :: proc(l: ^Launch, hidden := false) -> []Config_Entry {
	out := make([dynamic]Config_Entry, context.temp_allocator)
	if l == nil || l.config == nil do return nil
	for list in ([?]string{"configurations", "compounds"}) {
		seen := make(map[string]int, context.temp_allocator)
		for item, i in js_items(l.config, list) {
			o := item.(^base.Js_Object) or_continue
			name := js_text(o, "name")
			if name == "" do continue
			n := seen[name]
			seen[name] = n + 1
			compound := list == "compounds"
			if compound && len(js_items(o, "configurations")) == 0 do continue
			shown := js_object(js_object(o, "osx"), "presentation")
			if shown == nil do shown = js_object(o, "presentation")
			if js_flag(shown, "hidden") && !hidden do continue
			append(&out, Config_Entry{
				launch = l, name = name if n == 0 else fmt.tprintf("%s (%d)", name, n), object = o, compound = compound,
				group = js_text(shown, "group"), order = base.js_object_get(shown, "order").(f64) or_else max(f64) if shown != nil else max(f64), index = i + (1 << 20 if compound else 0),
			})
		}
	}
	slice.sort_by(out[:], entry_less)
	return out[:]
}

@(private)
entry_less :: proc(a, b: Config_Entry) -> bool {
	// Without a group or an order first come those with one
	if (a.group == "") != (b.group == "") do return a.group != ""
	if a.group != b.group do return a.group < b.group
	if a.order != b.order do return a.order < b.order
	return a.index < b.index
}

@(private)
all_entries :: proc(d: ^Debug) -> []Config_Entry {
	out := make([dynamic]Config_Entry, context.temp_allocator)
	for l in d.launches do append(&out, ..launch_entries(l))
	return out[:]
}

@(private)
launch_entry :: proc(l: ^Launch, name: string, compounds := true) -> (Config_Entry, bool) {
	if l == nil || name == "" do return {}, false
	for e in launch_entries(l, true) do if e.name == name && (compounds || !e.compound) do return e, true
	return {}, false
}

// The configuration with what it says for this system. In the given allocator.
@(private)
config_for_platform :: proc(o: ^base.Js_Object, allocator := context.temp_allocator) -> ^base.Js_Object {
	out := base.js_value_clone(o, allocator).(^base.Js_Object)
	for key in ([?]string{"osx", "mac"}) do if special := js_object(out, key); special != nil {
		cursor: base.Js_Map_Cursor
		for {
			name, item := base.js_map_next(&special.props, &cursor) or_break
			base.js_object_set(out, name, item)
		}
	}
	for key in ([?]string{"windows", "osx", "linux", "mac"}) do base.js_object_delete(out, key)
	return out
}

// ---- The chosen one

@(private)
select_configuration :: proc(d: ^Debug, l: ^Launch, name: string, type := "") {
	at, _ := slice.linear_search(d.launches[:], l)
	d.selected = at
	wb.sh_assign(&d.selected_name, name)
	wb.sh_assign(&d.selected_type, type)
	keep_selection(d)
	s := d.w.services.storage
	if chosen := selected_launch(d); chosen != nil do platform.storage_service_store(s, SELECTED_ROOT, uri_key(chosen.uri), .Workspace, .Machine)
	store :: proc(s: ^platform.Storage_Service, key, value: string) {
		if value != "" do platform.storage_service_store(s, key, value, .Workspace, .Machine)
		else do platform.storage_service_remove(s, key, .Workspace)
	}
	store(s, SELECTED_NAME, d.selected_name)
	store(s, SELECTED_TYPE, d.selected_type)
	launches_changed(d)
}

// Something that exists stays chosen as long as anything exists.
@(private = "file")
keep_selection :: proc(d: ^Debug) {
	l := selected_launch(d)
	if d.selected_type != "" do return // no file has it
	if _, ok := launch_entry(l, d.selected_name); ok do return
	entries := launch_entries(l)
	if len(entries) == 0 do for other, i in d.launches do if found := launch_entries(other); len(found) > 0 {
		d.selected, entries = i, found
		break
	}
	if d.selected < 0 && len(d.launches) > 0 do d.selected = 0
	wb.sh_assign(&d.selected_name, entries[0].name if len(entries) > 0 else "")
}

@(private)
selected_type :: proc(d: ^Debug) -> string {
	if d.selected_type != "" do return d.selected_type
	if e, ok := launch_entry(selected_launch(d), d.selected_name); ok do return js_text(e.object, "type")
	return ""
}

// ---- The file

@(private = "file")
initial_text :: proc(configuration: string) -> string {
	return strings.concatenate({
		"{\n\t// Use IntelliSense to learn about possible attributes.\n\t// Hover to view descriptions of existing attributes.\n\t\"version\": \"0.2.0\",\n\t\"configurations\": [",
		"\n\t\t" if configuration != "" else "", configuration, "\n\t" if configuration != "" else "", "]\n}\n",
	}, context.temp_allocator)
}

// The adapter that fits the active editor.
@(private)
adapter_of_editor :: proc(d: ^Debug) -> (Adapter_Definition, bool) {
	m := active_model(d.w)
	if m == nil do return {}, false
	return adapter_for_language(d, ec.text_model_get_language_id(m))
}

// Opens the configurations at the one with that name, and makes the file first when it does not exist.
@(private)
open_launch_file :: proc(d: ^Debug, l: ^Launch, name := "", type := "", preserve_focus := false) {
	l := l
	if l == nil do for other in d.launches do if other.folder != "" && l == nil do l = other
	if l == nil && len(d.launches) > 0 do l = d.launches[len(d.launches) - 1]
	if l == nil do return
	if l.folder == "" {
		wb.run_command_by_id(d.w, "workbench.action.openSettingsJson")
		return
	}
	path := base.uri_fs_path(l.uri, context.temp_allocator)
	created := false
	if !os.exists(path) {
		definition: Adapter_Definition
		known: bool
		if type != "" do definition, known = adapter_find(d, type)
		else do definition, known = adapter_of_editor(d)
		if !known {
			pick_adapter(d, "Select debugger", to_data(d.handle), proc(data: rawptr, definition: Adapter_Definition) {
				d := get_debug(to_handle(data))
				if d != nil do open_launch_file(d, selected_folder_launch(d), "", definition.type)
			})
			return
		}
		os.make_directory(base.posix_dirname(path))
		if err := os.write_entire_file(path, transmute([]u8)initial_text(definition.initial)); err != nil {
			wb.sh_report(d.w, base.error_create(fmt.tprintf("Unable to create 'launch.json' file inside the '.vscode' folder (%v).", err)))
			return
		}
		launch_read(l)
		keep_selection(d)
		launches_changed(d)
		created = true
	}
	range: Maybe(ec.Range)
	if bytes, err := os.read_entire_file(path, context.temp_allocator); err == nil do range = place_of_configuration(string(bytes), name if name != "" else d.selected_name)
	open_at(d.w, l.uri, range, {preserve_focus = preserve_focus, pinned = created})
}

@(private)
selected_folder_launch :: proc(d: ^Debug) -> ^Launch {
	if l := selected_launch(d); l != nil && l.folder != "" do return l
	for l in d.launches do if l.folder != "" do return l
	return nil
}

@(private = "file")
place_of_configuration :: proc(text, name: string) -> Maybe(ec.Range) {
	if name == "" do return nil
	text16 := base.string_to_utf16(text, context.temp_allocator)
	tree: base.Json_Tree
	base.json_parse_tree(&tree, text16)
	defer base.json_tree_destroy(&tree)
	if tree.root == nil do return nil
	for list in ([?]string{"configurations", "compounds"}) {
		nodes := base.json_find_node_at_location(tree.root, {list})
		if nodes == nil do continue
		seen := make(map[string]int, context.temp_allocator)
		for node in nodes.children {
			value := base.json_find_node_at_location(node, {"name"})
			if value == nil do continue
			own := value.value.(string) or_continue
			n := seen[own]
			seen[own] = n + 1
			if name != (own if n == 0 else fmt.tprintf("%s (%d)", own, n)) do continue
			line, column := 1, 1
			units := transmute([]u16)text16
			for c in units[:min(node.offset, len(units))] {
				if c == '\n' do line, column = line + 1, 1
				else do column += 1
			}
			return ec.Range{line, column, line, column}
		}
	}
	return nil
}

// Puts a new configuration at the top of the list, in the editor, so that it can be undone.
@(private)
add_configuration :: proc(d: ^Debug, l: ^Launch) {
	l := l if l != nil && l.folder != "" else selected_folder_launch(d)
	if l == nil {
		open_launch_file(d, nil)
		return
	}
	pick_adapter(d, "Select debugger", to_data(d.handle), proc(data: rawptr, definition: Adapter_Definition) {
		d := get_debug(to_handle(data))
		l := selected_folder_launch(d) if d != nil else nil
		if l == nil do return
		if !os.exists(base.uri_fs_path(l.uri, context.temp_allocator)) {
			open_launch_file(d, l, "", definition.type)
			return
		}
		Add :: struct {
			d:    Handle,
			text: string, // owned
		}
		add := wb.sh_new(Add)
		add^ = {d.handle, wb.sh_clone(definition.initial)}
		p := d.w.editors.open(d.w.editors.data, {resource = l.uri, options = {pinned = true}}, .Active_Group)
		defer base.promise_release(p)
		_ = wb.sh_then(p, add, proc(data: rawptr, pane: ^wb.Editor_Pane, err: base.Error) {
			add := (^Add)(data)
			d := get_debug(add.d)
			if d == nil || err != nil || pane == nil do return
			e := d.w.editors.active_code_editor(d.w.editors.data)
			m := code_editor_model(e)
			if m == nil do return
			text := ec.text_model_get_value(m, allocator = context.temp_allocator)
			value := base.json_parse(add.text, allocator = context.temp_allocator)
			edits, ok := base.json_set_property(text, {"configurations", 0}, value, {tab_size = 4, insert_spaces = false}, allocator = context.temp_allocator)
			if !ok do return
			operations := make([]ec.Identified_Single_Edit_Operation, len(edits), context.temp_allocator)
			for edit, i in edits {
				from, to := ec.text_model_get_position_at(m, edit.offset), ec.text_model_get_position_at(m, edit.offset + edit.length)
				operations[i].range = {from.line_number, from.column, to.line_number, to.column}
				operations[i].text = edit.content
			}
			eb.code_editor_push_undo_stop(e)
			eb.code_editor_execute_edits(e, "debug", operations)
			eb.code_editor_push_undo_stop(e)
			if len(edits) > 0 {
				at := ec.text_model_get_position_at(m, edits[0].offset)
				eb.code_editor_reveal_line_in_center_if_outside_viewport(e, at.line_number)
			}
			eb.code_editor_focus(e)
		}, proc(data: rawptr) {
			wb.sh_drop((^Add)(data).text)
			free(data, heap())
		})
	})
}

// ---- Pickers

// Lets the user choose an adapter. `call` runs only for a choice.
@(private)
pick_adapter :: proc(d: ^Debug, placeholder: string, data: rawptr, call: proc(data: rawptr, definition: Adapter_Definition)) {
	list := pick_list_create()
	best, fits := adapter_of_editor(d)
	if fits do pick_list_add(list, best.type, best.label, "Suggested")
	for a in adapter_definitions(d) do if !fits || a.type != best.type do pick_list_add(list, a.type, a.label, strings.join(a.languages, ", ", context.temp_allocator))
	Choice :: struct {
		data: rawptr,
		call: proc(data: rawptr, definition: Adapter_Definition),
	}
	c := wb.sh_new(Choice)
	c^ = {data, call}
	pick_show(d.w, list, {placeholder = placeholder}, c, proc(data: rawptr, w: ^wb.Workbench, item: ^Pick_Item) {
		c := (^Choice)(data)
		d := debug_of(w)
		if item == nil || d == nil do return
		if definition, ok := adapter_find(d, item.id); ok do c.call(c.data, definition)
	}, proc(data: rawptr) {free(data, heap())})
}
