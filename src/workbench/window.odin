// One window: its services, its document, and the order in which they begin and end. See "Startup" in docs/WORKBENCH.md.
package workbench

import "core:fmt"
import "core:os"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:editor_contrib"
import "hc:gfx"
import "hc:platform"
import "hc:platform_ui"

Window_Place :: struct {
	frame:      Maybe(gfx.Rect), // on the screen; nil = the default size in a free place
	fullscreen: bool,
	maximized:  bool,
}

Window_Options :: struct {
	target:     Workspace_Target,
	place:      Window_Place,
	restricted: bool,
	background: bool, // does not take the focus
	files:      []Open_Path, // to open once the window is ready
}

@(private = "file")
CODICONS := #load("../../assets/codicons/codicon.ttf")

@(private)
Close_State :: struct {
	participants: [dynamic]Registered_Participant,
	next_id:      int,
	running:      ^base.Promise(bool), // while the participants are asked
	reason:       Close_Reason,
	change:       ^Change, // borrowed: the window goes on as this
	keeps:        bool, // it goes on with the same workspace
	asked_last:   bool, // everybody has answered, and so has the user about the workspace
	moved_to:     string, // owned: the workspace file that takes the state of this window
	discard:      bool, // the untitled workspace of the window goes away
	trust_asked:  bool,
	index:        int, // of the participant that is asked now
	pending:      int, // promises of will_close
	timer:        base.Timer,
	files:        []Open_Path, // owned; until the window is ready
	connected:    base.Disposable, // the keyboard
	background:   bool,
	place:        Window_Place,
	command:      string, // owned; to run once the window is ready
	bridge:       base.Disposable_Store, // between the storages
	bridging:     bool,
	container_events: base.Disposable_Store,
}

@(private)
Registered_Participant :: struct {
	id:          int,
	participant: Close_Participant,
}

// ---------------------------------------------------------------------------------------------------------------------
// Opening

// Makes the window; it shows once its settings are read. A folder that does not exist opens as well: the explorer says so.
application_open_window :: proc(options: Window_Options) -> ^Workbench {
	app := the_application
	w := sh_new(Workbench)
	app.next_id += 1
	w.id, w.app = app.next_id, app
	w.features.allocator = sh_heap()
	w.close_state.participants.allocator = sh_heap()
	w.close_state.place, w.close_state.background = options.place, options.background
	files := make([]Open_Path, len(options.files), sh_heap())
	for f, i in options.files do files[i] = {sh_clone(f.path), f.line, f.column}
	w.close_state.files = files

	target := options.target
	if target.folder == "" && target.file == "" && target.empty_id == "" do target.empty_id = fmt.tprintf("empty-%s", base.generate_uuid(context.temp_allocator))
	make_services(w, target)
	append(&app.windows, w)
	if app.active == nil do app.active = w

	workspace_info_create(w, target)
	trust_create(w, options.restricted)
	workspace_info_load(w.workspace_info)

	settings := platform.configuration_service_initialize(w.services.configuration)
	both := base.promise_all([]^base.Promise(struct{}){settings, w.workspace_info.ready})
	Opening :: struct {window: int}
	o := sh_new(Opening)
	o.window = w.id
	_ = sh_finally(both, o, proc(data: rawptr) {
		if w := application_get_window((^Opening)(data).window); w != nil do show(w)
	}, proc(data: rawptr) {free(data, sh_heap())})
	base.promise_release(settings)
	base.promise_release(both)
	return w
}

// The services below the user interface. Those of the disk, the theme and the clipboard are the same in all windows.
@(private = "file")
make_services :: proc(w: ^Workbench, target: Workspace_Target) {
	app := w.app
	s := new(platform.Services, sh_heap())
	w.services = s
	s.others.allocator = sh_heap()
	shared := app.services
	s.disk, s.files, s.uri_identity, s.theme, s.clipboard = shared.disk, shared.files, shared.uri_identity, shared.theme, shared.clipboard

	a := context.temp_allocator
	id := workspace_id_of(target, a)
	s.storage = platform.storage_service_create(strings.concatenate({app.paths.workspaces, "/", id, ".json"}, a))
	platform.storage_service_switch_workspace(s.storage, id)
	bridge_storage(w)
	s.configuration = platform.configuration_service_create(s.files, base.uri_file(app.paths.settings, allocator = a))
	s.markers = platform.marker_service_create()
	s.undo_redo = platform.undo_redo_service_create(s)
	s.context_keys = platform.context_key_service_create(s.configuration)
	s.commands = platform.command_service_create(s)
	s.keybindings = platform.keybinding_service_create(s, base.uri_file(app.paths.keybindings, allocator = a))
	s.menus = platform.menu_service_create(s)
	s.opener = platform.opener_service_create(s)
	s.labels = platform.label_service_create(s, app.paths.home, base.uri_file(app.paths.untitled, allocator = a))
	platform.services_set(s, w)
	platform.services_set(s, app.hovers)
	register_openers(w)
}

// Each window keeps what belongs to its folder in its own file. The rest is a copy of the application's storage, in step with it.
@(private = "file")
bridge_storage :: proc(w: ^Workbench) {
	own, all := w.services.storage, w.app.services.storage
	for scope in ([?]platform.Storage_Scope{.Application, .Profile}) {
		for key in platform.storage_service_keys(own, scope, allocator = context.temp_allocator) {
			if key != platform.STORAGE_TARGET_KEY && key != platform.STORAGE_IS_NEW_KEY do if _, ok := platform.storage_service_get(all, key, scope); !ok do platform.storage_service_remove(own, key, scope)
		}
		for key in platform.storage_service_keys(all, scope, allocator = context.temp_allocator) {
			if key == platform.STORAGE_TARGET_KEY || key == platform.STORAGE_IS_NEW_KEY do continue
			if value, ok := platform.storage_service_get(all, key, scope); ok do platform.storage_service_store(own, key, value, scope, .Machine)
		}
		base.store_add(&w.close_state.bridge, platform.storage_service_on_did_change_value(own, scope, "", w, proc(data: rawptr, e: platform.Storage_Value_Change_Event) {
			w := (^Workbench)(data)
			carry(w, w.services.storage, w.app.services.storage, e)
		}))
		base.store_add(&w.close_state.bridge, platform.storage_service_on_did_change_value(all, scope, "", w, proc(data: rawptr, e: platform.Storage_Value_Change_Event) {
			w := (^Workbench)(data)
			carry(w, w.app.services.storage, w.services.storage, e)
		}))
	}
}

@(private = "file")
carry :: proc(w: ^Workbench, from, to: ^platform.Storage_Service, e: platform.Storage_Value_Change_Event) {
	if w.close_state.bridging || e.key == platform.STORAGE_TARGET_KEY || e.key == platform.STORAGE_IS_NEW_KEY do return
	w.close_state.bridging = true
	defer w.close_state.bridging = false
	value, ok := platform.storage_service_get(from, e.key, e.scope)
	if !ok do platform.storage_service_remove(to, e.key, e.scope)
	else if old, known := platform.storage_service_get(to, e.key, e.scope); !known || old != value do platform.storage_service_store(to, e.key, value, e.scope, e.target.? or_else .Machine)
}

// Links to files open in this window: file:///folder/name#12,5 or #L12.
@(private = "file")
register_openers :: proc(w: ^Workbench) {
	platform.opener_service_set_editor_opener(w.services.opener, {w, proc(data: rawptr, target: platform.Open_Target, options: platform.Open_Options) -> ^base.Promise(bool) {
		w := (^Workbench)(data)
		if w.editors.open == nil do return base.promise_resolved(false)
		uri: base.Uri
		switch t in target {
		case string: uri, _ = base.uri_parse(t, allocator = context.temp_allocator)
		case base.Uri: uri = t
		}
		untyped := platform.Untyped_Editor_Input{}
		if options.editor_options != nil do untyped.options = options.editor_options^
		selection, clean := platform.extract_selection(uri)
		untyped.resource = clean
		if selection != nil do untyped.options.selection = selection
		p := w.editors.open(w.editors.data, untyped, .Side_Group if options.open_to_side else .Active_Group)
		defer base.promise_release(p)
		out := base.promise_create(bool)
		_ = sh_then(p, base.promise_retain(out), proc(data: rawptr, pane: ^Editor_Pane, err: base.Error) {
			if err != nil do base.promise_reject((^base.Promise(bool))(data), err)
			else do base.promise_resolve((^base.Promise(bool))(data), pane != nil)
		}, proc(data: rawptr) {base.promise_release((^base.Promise(bool))(data))})
		return out
	}})
}

@(private = "file")
show :: proc(w: ^Workbench) {
	app := w.app
	s := w.services
	place := w.close_state.place
	empty := workbench_state(w) == .Empty
	size := gfx.Vec2{platform.DEFAULT_EMPTY_WINDOW_WIDTH, platform.DEFAULT_EMPTY_WINDOW_HEIGHT} if empty else gfx.Vec2{platform.DEFAULT_WORKSPACE_WINDOW_WIDTH, platform.DEFAULT_WORKSPACE_WINDOW_HEIGHT}
	position: Maybe(gfx.Vec2)
	if frame, ok := place.frame.?; ok do size, position = {frame.w, frame.h}, gfx.Vec2{frame.x, frame.y}
	else if app.active != nil && app.active != w && app.active.window != nil {
		// Beside the last one
		frame = gfx.window_frame(app.active.window)
		size, position = {frame.w, frame.h}, gfx.Vec2{frame.x + 30, frame.y + 30}
	}
	w.window = gfx.window_create({
		title = APPLICATION_NAME, size = size, min_size = {platform.WINDOW_MINIMUM_WIDTH, platform.WINDOW_MINIMUM_HEIGHT}, position = position,
		hidden_titlebar = true, user = w, on_event = on_event,
	})
	if frame, ok := place.frame.?; ok do gfx.window_set_frame(w.window, frame)

	// The document. Fonts and colours exist before anything measures or paints
	w.doc = dom.document_create_for_window(w.window, sh_heap())
	w.doc.host.present = present
	w.doc.host.set_ime_rect = set_ime_rect
	base_ui.register_window(w.doc)
	base_ui.register_codicon_font(w.doc, CODICONS)
	appearance := gfx.app_appearance()
	dom.document_set_appearance(w.doc, appearance.dark, appearance.high_contrast, appearance.reduced_motion)
	w.container = sh_element(w.doc, "monaco-workbench")
	when ODIN_OS == .Darwin do dom.add_class(w.container, "mac")
	else when ODIN_OS == .Windows do dom.add_class(w.container, "windows")
	else do dom.add_class(w.container, "linux")
	dom.set_attribute(w.container, "tabindex", "-1")
	dom.append_child(w.doc.body, w.container)
	theme_manager_apply_to_window(app.themes, w)
	icon_theme_add_fonts(app.themes, w)
	w.close_state.connected = platform_ui.connect_window_input(s, w.doc)
	apply_zoom(w)
	layout_create(w)

	// Services of the user interface, then those of the editors
	w.ui.accessibility = platform_ui.accessibility_service_create(s)
	w.ui.context_views = platform_ui.context_view_service_create(s)
	w.ui.context_menus = platform_ui.context_menu_service_create(s)
	w.ui.action_widgets = platform_ui.action_widget_service_create(s)
	w.ui.action_view_items = platform_ui.action_view_item_service_create(s)
	w.ui.lists = platform_ui.list_service_create(s)
	w.ui.markdown = platform_ui.markdown_renderer_service_create(s)
	w.ui.quick_input = platform_ui.quick_input_service_create(s, {})
	dialogs_create(w)
	notifications_create(w)
	progress_create(w)
	make_editor_services(w)
	if app.active == w do application_set_active_services(app, w)
	// Features use these from the start; the views and the editors in them are restored later
	views_create(w)
	status_bar_create(w)
	if factory := registry().editor_area; factory.create != nil do w.editors = factory.create(factory.data, w)
	features_start(w, .Starting)

	// The parts
	title_bar_create(w)
	activity_bar_create(w)
	for location in View_Container_Location do w.views.parts[location] = composite_part_create(w, location)
	title_bar_connect_editors(w)
	views_restore(w)
	layout_build(w)
	notifications_connect(w)
	trust_connect(w)
	connect(w)
	enter_phase(w, .Ready)
	base.fire(&app.on_did_open_window, w)

	if !w.close_state.background {
		window_focus(w)
		application_set_active(app, w)
	}
	if place.fullscreen do gfx.window_set_fullscreen(w.window, true)
	else if place.maximized && !gfx.window_state(w.window).maximized do gfx.window_toggle_maximized(w.window)
	layout_restore_modes(w)
	sessions_save(app)

	Restore :: struct {window: int}
	r := sh_new(Restore)
	r.window = w.id
	done :: proc(data: rawptr) {
		w := application_get_window((^Restore)(data).window)
		if w == nil do return
		files := w.close_state.files
		w.close_state.files = nil
		enter_phase(w, .Restored)
		window_open_files(w, files)
		for f in files do sh_drop(f.path)
		delete(files, sh_heap())
		if w.close_state.command != "" {
			run_command_by_id(w, w.close_state.command)
			sh_assign(&w.close_state.command, "")
		}
		if w.app.active == w && !layout_has_focus(w, .Side_Bar) && !layout_has_focus(w, .Panel) do editor_area_focus(w)
		base.set_timeout(2500, rawptr(uintptr(w.id)), proc(data: rawptr) {
			if w := application_get_window(int(uintptr(data))); w != nil do enter_phase(w, .Eventually)
		})
	}
	p: ^base.Promise(struct{})
	if w.editors.restore != nil do p = w.editors.restore(w.editors.data)
	if p == nil do p = base.promise_resolved(struct{}{})
	_ = sh_finally(p, r, done, proc(data: rawptr) {free(data, sh_heap())})
	base.promise_release(p)
}

@(private = "file")
enter_phase :: proc(w: ^Workbench, phase: Lifecycle_Phase) {
	w.phase = phase
	features_start(w, phase)
	if phase == .Ready do views_create_contents(w)
	base.fire(&w.on_did_change_phase, phase)
}

@(private = "file")
make_editor_services :: proc(w: ^Workbench) {
	s, e := w.services, &w.editor_services
	h := sh_heap()
	e.languages = ec.language_service_create(allocator = h)
	platform.services_set(s, e.languages)
	e.language_configurations = ec.language_configuration_service_create(s.configuration, e.languages, h)
	platform.services_set(s, e.language_configurations)
	e.language_features = sh_new(ec.Language_Features_Service)
	ec.language_features_service_init(e.language_features, h)
	platform.services_set(s, e.language_features)
	e.debounce = sh_new(ec.Language_Feature_Debounce_Service)
	ec.language_feature_debounce_service_init(e.debounce, allocator = h)
	platform.services_set(s, e.debounce)
	e.models = ec.model_service_create({undo_redo = s.undo_redo, language = e.languages, language_configuration = e.language_configurations}, s.configuration, h)
	platform.services_set(s, e.models)
	e.resource_configuration = sh_new(ec.Text_Resource_Configuration_Service)
	e.resource_configuration^ = {s.configuration, e.models, e.languages}
	platform.services_set(s, e.resource_configuration)
	e.marker_decorations = ec.marker_decorations_service_create(e.models, s.markers, h)
	platform.services_set(s, e.marker_decorations)
	e.semantic_styling = ec.semantic_tokens_styling_service_create(s.theme, h)
	platform.services_set(s, e.semantic_styling)
	e.worker = eb.editor_worker_service_create(s, e.resource_configuration)
	platform.services_set(s, e.worker)
	e.code_editors = eb.code_editor_service_create(s)
	platform.services_set(s, e.code_editors)
}

@(private = "file")
destroy_editor_services :: proc(w: ^Workbench) {
	s, e := w.services, &w.editor_services
	if e.languages == nil do return
	eb.code_editor_service_destroy(s, e.code_editors)
	eb.editor_worker_service_destroy(e.worker)
	ec.semantic_tokens_styling_service_destroy(e.semantic_styling)
	ec.marker_decorations_service_destroy(e.marker_decorations)
	free(e.resource_configuration, sh_heap())
	ec.model_service_destroy(e.models)
	ec.language_feature_debounce_service_destroy(e.debounce)
	free(e.debounce, sh_heap())
	ec.language_features_service_destroy(e.language_features)
	free(e.language_features, sh_heap())
	ec.language_configuration_service_destroy(e.language_configurations)
	ec.language_service_destroy(e.languages)
	e^ = {}
}

@(private = "file")
application_set_active_services :: proc(app: ^Application, w: ^Workbench) {
	app.active = nil
	application_set_active(app, w)
}

// Opens the files in the active group; a missing one becomes an editor for a new file.
@(private)
window_open_files :: proc(w: ^Workbench, files: []Open_Path) {
	if len(files) == 0 do return
	if w.phase < .Restored {
		// The window is still coming
		old := w.close_state.files
		merged := make([]Open_Path, len(old) + len(files), sh_heap())
		copy(merged, old)
		for f, i in files do merged[len(old) + i] = {sh_clone(f.path), f.line, f.column}
		delete(old, sh_heap())
		w.close_state.files = merged
		return
	}
	uris := make([]base.Uri, len(files), context.temp_allocator)
	for f, i in files do uris[i] = base.uri_file(f.path, allocator = context.temp_allocator)
	Wait :: struct {
		window: int,
		files:  []Open_Path,
	}
	wait := sh_new(Wait)
	wait.window = w.id
	wait.files = make([]Open_Path, len(files), sh_heap())
	for f, i in files do wait.files[i] = {sh_clone(f.path), f.line, f.column}
	p := w.trust.requests.request_open_files_trust(w.trust, uris)
	defer base.promise_release(p)
	_ = sh_then(p, wait, proc(data: rawptr, answer: platform.Workspace_Trust_Uri_Response, err: base.Error) {
		wait := (^Wait)(data)
		w := application_get_window(wait.window)
		if w == nil || err != nil do return
		switch answer {
		case .Cancel:
		case .Open_In_New_Window: _ = application_open_window({restricted = true, files = wait.files})
		case .Open: for f in wait.files {
			if w.editors.open == nil do break
			untyped := platform.Untyped_Editor_Input{resource = base.uri_file(f.path, allocator = context.temp_allocator)}
			options := platform.Text_Editor_Options{}
			options.pinned = true
			if f.line > 0 do options.selection = platform.Text_Editor_Selection{start_line_number = f.line, start_column = max(1, f.column)}
			untyped.options = options
			pane := w.editors.open(w.editors.data, untyped, .Active_Group)
			Report :: struct {window: int}
			r := sh_new(Report)
			r.window = w.id
			_ = sh_then(pane, r, proc(data: rawptr, _: ^Editor_Pane, err: base.Error) {
				if w := application_get_window((^Report)(data).window); w != nil do sh_report(w, err)
			}, proc(data: rawptr) {free(data, sh_heap())})
			base.promise_release(pane)
			recents_add(w.app.recents, .File, f.path)
		}
		}
	}, proc(data: rawptr) {
		wait := (^Wait)(data)
		for f in wait.files do sh_drop(f.path)
		delete(wait.files, sh_heap())
		free(wait, sh_heap())
	})
}

@(private)
window_focus :: proc(w: ^Workbench) {
	if w.window == nil do return // takes the focus when it shows
	if gfx.window_state(w.window).minimized do gfx.window_minimize(w.window)
	gfx.window_focus(w.window)
}

@(private)
window_place :: proc(w: ^Workbench) -> Window_Place {
	if w.window == nil do return w.close_state.place
	state := gfx.window_state(w.window)
	p := Window_Place{fullscreen = state.fullscreen, maximized = state.maximized && !state.fullscreen}
	// The frame of a full screen is of no use: keep the one before
	if state.fullscreen do p.frame = w.close_state.place.frame
	else do p.frame = gfx.window_frame(w.window)
	return p
}

// ---------------------------------------------------------------------------------------------------------------------
// Events

@(private = "file")
on_event :: proc(user: rawptr, _: ^gfx.Window, event: gfx.Event) -> bool {
	w := (^Workbench)(user)
	if w.doc == nil || w.closing do return false
	// The callbacks of the event may close other things, but this window only ends in a later turn
	defer base.run_microtasks()
	zoom := f32(window_zoom_factor(w))
	#partial switch e in event {
	case gfx.Close_Event:
		if w.app.active != w do application_set_active(w.app, w)
		window_close_by_user(w)
		return true
	case gfx.Resize_Event:
		resized(w, e.size, e.scale)
		return true
	case gfx.Focus_Event:
		if e.focused do application_set_active(w.app, w)
		dom.document_handle_event(w.doc, event)
		base.fire(&w.on_did_change_focus, e.focused)
		return true
	case gfx.Appearance_Event:
		dom.document_handle_event(w.doc, event)
		theme_manager_appearance_changed(w.app.themes)
		return true
	case gfx.Mouse_Event:
		scaled := e
		scaled.pos /= zoom
		return dom.document_handle_event(w.doc, scaled)
	case gfx.Wheel_Event:
		scaled := e
		scaled.pos /= zoom
		scaled.delta /= zoom
		return dom.document_handle_event(w.doc, scaled)
	case gfx.Drag_Event:
		scaled := e
		scaled.pos /= zoom
		return dom.document_handle_event(w.doc, scaled)
	}
	return dom.document_handle_event(w.doc, event)
}

// The last window comes back with the next start.
@(private)
window_close_by_user :: proc(w: ^Workbench) {
	if len(w.app.windows) == 1 do sessions_save(w.app)
	base.promise_release(workbench_close(w, .Close))
}

@(private = "file")
resized :: proc(w: ^Workbench, size: gfx.Vec2, scale: f32) {
	zoom := window_zoom_factor(w)
	width, height := f64(size.x) / zoom, f64(size.y) / zoom
	dom.document_resize(w.doc, width, height, f64(scale) * zoom)
	if w.layout != nil do layout_resize(w, width, height)
	if state := gfx.window_state(w.window); !state.fullscreen do w.close_state.place.frame = gfx.window_frame(w.window)
}

@(private = "file")
connect :: proc(w: ^Workbench) {
	gfx.window_set_state_handler(w.window, {data = w, call = proc(data: rawptr, _: ^gfx.Window, state: gfx.Window_State) {
		w := (^Workbench)(data)
		if w.closing || w.doc == nil do return
		dom.document_set_visible(w.doc, state.visible && !state.minimized)
		layout_set_fullscreen(w, state.fullscreen)
		title_menus_state(w, state)
	}})
	store := &w.close_state.container_events
	base.store_add(store, base.subscribe(&w.services.configuration.on_did_change_configuration, w, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		if sh_affects(e, "window.zoomLevel") do apply_zoom((^Workbench)(data))
	}))
	if w.editors.active_input != nil do base.store_add(store, base.subscribe(&w.editors.on_did_change_dirty, w, proc(data: rawptr, _: struct{}) {
		w := (^Workbench)(data)
		gfx.window_set_edited(w.window, w.editors.dirty_count(w.editors.data) > 0)
	}))
	// Closing one editor may open another: look once that is over
	base.store_add(store, base.subscribe(&w.editors.on_did_close_editor, w, proc(data: rawptr, _: ^Editor_Input) {
		w := (^Workbench)(data)
		if w.phase < .Restored || workbench_state(w) != .Empty || !sh_bool(w, "window.closeWhenEmpty") do return
		base.set_timeout(0, rawptr(uintptr(w.id)), proc(data: rawptr) {
			w := application_get_window(int(uintptr(data)))
			if w == nil || w.close_state.running != nil || w.editors.all_inputs == nil || workbench_state(w) != .Empty do return
			if len(w.editors.all_inputs(w.editors.data, context.temp_allocator)) == 0 do window_close_by_user(w)
		})
	}))
	// Files and folders from the Finder, where no part takes them
	sh_listen(store, w.container, .Drag_Over, w, proc(data: rawptr, e: ^dom.Event) {
		if !e.default_prevented && dom.transfer_has(e.transfer, "Files") {
			dom.prevent_default(e)
			e.transfer.drop_effect = .Copy
		}
	})
	sh_listen(store, w.container, .Drop, w, proc(data: rawptr, e: ^dom.Event) {
		w := (^Workbench)(data)
		if e.default_prevented do return
		files := dom.transfer_files(e.transfer)
		if len(files) == 0 do return
		base_ui.event_helper_stop(e, true)
		list := make([]Open_Path, len(files), context.temp_allocator)
		for path, i in files do list[i].path = path
		application_open_paths(list, {window = w.id})
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Zoom. The document is laid out in its own, smaller or larger pixels, and drawn with a scale.

window_zoom_factor :: proc(w: ^Workbench) -> f64 {
	if w.doc == nil do return 1
	factor := base_ui.get_zoom_factor(w.doc)
	return factor if factor > 0 else 1
}

@(private)
apply_zoom :: proc(w: ^Workbench) {
	level := clamp(sh_number(w, "window.zoomLevel", 0), -8, 8)
	base_ui.set_zoom_factor(platform.zoom_level_to_zoom_factor(level), w.doc)
	base_ui.set_zoom_level(level, w.doc)
	size, scale := gfx.window_size(w.window)
	resized(w, size, scale)
}

@(private = "file")
window_of :: proc(data: rawptr) -> ^Workbench {
	for w in the_application.windows do if rawptr(w.window) == data do return w
	return nil
}

@(private = "file")
present :: proc(data: rawptr, commands: []gfx.Command, clear: gfx.Color) {
	w := window_of(data)
	zoom: f32 = 1
	if w != nil do zoom = f32(window_zoom_factor(w))
	if zoom == 1 {
		gfx.window_present((^gfx.Window)(data), commands, clear)
		return
	}
	scaled := make([]gfx.Command, len(commands) + 2, sh_heap())
	defer delete(scaled, sh_heap())
	scaled[0] = gfx.Cmd_Push_Transform{{zoom, 0, 0, zoom, 0, 0}}
	copy(scaled[1:], commands)
	scaled[len(scaled) - 1] = gfx.Cmd_Pop_Transform{}
	gfx.window_present((^gfx.Window)(data), scaled, clear)
}

@(private = "file")
set_ime_rect :: proc(data: rawptr, rect: gfx.Rect) {
	w := window_of(data)
	zoom: f32 = 1
	if w != nil do zoom = f32(window_zoom_factor(w))
	gfx.window_set_ime_rect((^gfx.Window)(data), {rect.x * zoom, rect.y * zoom, rect.w * zoom, rect.h * zoom})
}

// ---------------------------------------------------------------------------------------------------------------------
// Closing

// A participant of this window alone; dispose the result to stop. Features that exist in every window can use
// register_close_participant instead.
add_close_participant :: proc(w: ^Workbench, participant: Close_Participant) -> base.Disposable {
	c := &w.close_state
	c.next_id += 1
	append(&c.participants, Registered_Participant{c.next_id, participant})
	Handle :: struct {window, id: int}
	h := sh_new(Handle)
	h^ = {w.id, c.next_id}
	return base.to_disposable(h, proc(data: rawptr) {
		h := (^Handle)(data)
		if the_application != nil do for w in the_application.windows do if w.id == h.window {
			for p, i in w.close_state.participants do if p.id == h.id {
				ordered_remove(&w.close_state.participants, i)
				break
			}
		}
		free(h, sh_heap())
	})
}

// Asks everybody, saves and closes. Resolves with false when someone objects. The window ends in a later turn.
workbench_close :: proc(w: ^Workbench, reason: Close_Reason) -> ^base.Promise(bool) {
	c := &w.close_state
	if w.closing do return base.promise_resolved(true)
	if c.running != nil do return base.promise_retain(c.running)
	c.running, c.reason, c.index = base.promise_create(bool), reason, 0
	c.keeps = c.change != nil && c.change.options.keeps
	c.asked_last, c.discard, c.trust_asked = false, false, false
	sh_assign(&c.moved_to, "")
	result := base.promise_retain(c.running)
	if w.phase < .Ready do finish_close(w) // there is nothing to lose yet
	else do ask_next(w)
	return result
}

// While the window closes: whether the next one shows the same workspace, after a reload or after a folder became a workspace. Its
// state and its backups come along then, so what is kept for the end of the application can be kept here too.
workbench_keeps_workspace :: proc(w: ^Workbench) -> bool {return w.close_state.reason == .Change_Folder && w.close_state.keeps}

@(private = "file")
Close_Step :: struct {window: int}

@(private = "file")
ask_next :: proc(w: ^Workbench) {
	c := &w.close_state
	factories := registry().close_participants[:]
	for !c.asked_last {
		i := c.index
		c.index += 1
		p: ^base.Promise(bool)
		if i >= len(factories) + len(c.participants) {
			c.asked_last = true
			p = workspace_before_close(w)
		} else if i < len(factories) {
			if factories[i].before_close != nil do p = factories[i].before_close(w, c.reason)
		} else {
			x := c.participants[i - len(factories)].participant
			if x.before_close != nil do p = x.before_close(x.data, c.reason)
		}
		if p == nil do continue
		step := sh_new(Close_Step)
		step.window = w.id
		_ = sh_then(p, step, proc(data: rawptr, veto: bool, err: base.Error) {
			w := application_get_window((^Close_Step)(data).window)
			if w == nil do return
			// Who fails to answer may have something to lose
			if veto || err != nil {
				sh_report(w, err)
				settle_close(w, false)
			} else do ask_next(w)
		}, proc(data: rawptr) {free(data, sh_heap())})
		base.promise_release(p)
		return
	}
	will_close(w)
}

@(private = "file")
settle_close :: proc(w: ^Workbench, closed: bool) {
	p := w.close_state.running
	w.close_state.running = nil
	base.promise_resolve(p, closed)
	base.promise_release(p)
}

@(private = "file")
will_close :: proc(w: ^Workbench) {
	c := &w.close_state
	if w.editors.save_state != nil do w.editors.save_state(w.editors.data)
	c.pending = 1
	wait :: proc(w: ^Workbench, p: ^base.Promise(struct{})) {
		if p == nil do return
		w.close_state.pending += 1
		step := sh_new(Close_Step)
		step.window = w.id
		_ = sh_then(p, step, proc(data: rawptr, _: struct{}, err: base.Error) {
			if w := application_get_window((^Close_Step)(data).window); w != nil {
				if err != nil do base.on_unexpected_error(err)
				one_done(w)
			}
		}, proc(data: rawptr) {free(data, sh_heap())})
		base.promise_release(p)
	}
	for f in registry().close_participants do if f.will_close != nil do wait(w, f.will_close(w, c.reason))
	for x in c.participants do if x.participant.will_close != nil do wait(w, x.participant.will_close(x.participant.data, c.reason))
	c.timer = base.set_timeout(10_000, rawptr(uintptr(w.id)), proc(data: rawptr) {
		w := application_get_window(int(uintptr(data)))
		if w == nil do return
		w.close_state.timer = 0
		w.close_state.pending = 0
		finish_close(w)
	})
	one_done(w)
}

@(private = "file")
one_done :: proc(w: ^Workbench) {
	c := &w.close_state
	if c.pending <= 0 do return // too late
	c.pending -= 1
	if c.pending == 0 do finish_close(w)
}

@(private = "file")
finish_close :: proc(w: ^Workbench) {
	sh_clear_timer(&w.close_state.timer)
	if w.close_state.running == nil do return
	settle_close(w, true)
	w.closing = true
	base.set_timeout(0, rawptr(uintptr(w.id)), proc(data: rawptr) {
		if the_application == nil do return
		for w in the_application.windows do if w.id == int(uintptr(data)) {
			reason := w.close_state.reason
			window_destroy(w)
			// Only macOS keeps a program without windows
			when !base.IS_MACINTOSH do if reason == .Close && len(the_application.windows) == 0 do application_quit()
			return
		}
	})
}

// Tears the window down, in the reverse order of `show`. Not inside an event of the window.
@(private)
window_destroy :: proc(w: ^Workbench) {
	app := w.app
	if w.doc != nil && w.views != nil do views_save(w.views)
	if w.layout != nil do layout_save(w.layout)
	base.fire(&w.services.storage.on_will_save_state, platform.Will_Save_State_Reason.Shutdown)
	w.closing = true
	closing := &w.close_state
	reason := closing.reason
	application_window_gone(app, w)
	if w.window != nil do gfx.window_set_state_handler(w.window, {})

	if w.doc != nil && w.views != nil do views_destroy_contents(w)
	features_stop(w)
	base.store_destroy(&w.close_state.container_events)
	base.store_destroy(&w.store)
	if w.doc != nil {
		if w.editors.destroy != nil do w.editors.destroy(w.editors.data)
		editor_area_destroy_events(&w.editors)
		editor_contrib.code_lens_cache_destroy(w.services)
		editor_contrib.inlay_hints_cache_destroy(w.services)
		editor_contrib.default_color_provider_destroy(w.services)
		progress_destroy(w.progress)
		notifications_destroy(w.notifications)
		dialogs_destroy(w.dialogs)
		status_bar_destroy(w.status_bar)
		activity_bar_destroy(w.activity_bar)
		title_bar_destroy(w.title_bar)
		views_destroy(w.views)
		destroy_editor_services(w)
		platform_ui.quick_input_service_destroy(w.ui.quick_input)
		platform_ui.markdown_renderer_service_destroy(w.ui.markdown)
		platform_ui.list_service_destroy(w.ui.lists)
		platform_ui.action_view_item_service_destroy(w.ui.action_view_items)
		platform_ui.action_widget_service_destroy(w.ui.action_widgets)
		platform_ui.context_menu_service_destroy(w.ui.context_menus)
		platform_ui.context_view_service_destroy(w.ui.context_views)
		platform_ui.accessibility_service_destroy(w.ui.accessibility)
		layout_destroy(w.layout)
	}
	trust_destroy(w.trust)
	target := w.workspace_info.target
	forget := target.folder == "" && target.file == "" && !app.quitting && (reason == .Close && len(app.windows) > 1 || reason == .Change_Folder && (!closing.keeps || closing.moved_to != ""))
	old := Workspace_Target{strings.clone(target.folder, context.temp_allocator), strings.clone(target.file, context.temp_allocator), strings.clone(target.empty_id, context.temp_allocator)}
	id := workspace_id_of(target, context.temp_allocator)
	base.dispose(&w.close_state.connected)
	if w.doc != nil {
		sh_release(&w.container)
		base_ui.unregister_window(w.doc)
		dom.document_destroy(w.doc)
	}
	if w.window != nil do gfx.window_destroy(w.window)

	s := w.services
	workspace_info_destroy(w.workspace_info)
	if err := platform.storage_service_save_now(s.storage); err != nil do fmt.eprintln("Cannot save the state of the window:", base.get_error_message(err))
	base.store_destroy(&w.close_state.bridge)
	platform.label_service_destroy(s.labels)
	platform.opener_service_destroy(s.opener)
	platform.menu_service_destroy(s.menus)
	platform.keybinding_service_destroy(s.keybindings)
	platform.command_service_destroy(s.commands)
	platform.context_key_service_destroy(s.context_keys)
	platform.undo_redo_service_destroy(s.undo_redo)
	platform.marker_service_destroy(s.markers)
	platform.configuration_service_destroy(s.configuration)
	platform.storage_service_destroy(s.storage)
	delete(s.others)
	free(s, sh_heap())
	if closing.moved_to != "" || closing.discard {
		workspace_after_close(app, old, closing.moved_to, closing.discard, closing.trust_asked)
		if reason == .Close && closing.moved_to != "" do sessions_rename(app, old.file, closing.moved_to)
	}
	// Nothing can bring an empty window back once the user has closed it
	if forget do os.remove(strings.concatenate({app.paths.workspaces, "/", id, ".json"}, context.temp_allocator))

	base.emitter_destroy(&w.on_did_change_phase)
	base.emitter_destroy(&w.on_did_change_focus)
	delete(w.close_state.participants)
	sh_drop(w.close_state.command)
	sh_drop(w.close_state.moved_to)
	for f in w.close_state.files do sh_drop(f.path)
	delete(w.close_state.files, sh_heap())
	for x, i in app.windows do if x == w {
		ordered_remove(&app.windows, i)
		break
	}
	free(w, sh_heap())
}

@(private = "file")
editor_area_destroy_events :: proc(e: ^Editor_Area) {
	base.emitter_destroy(&e.on_did_active_editor_change)
	base.emitter_destroy(&e.on_did_visible_editors_change)
	base.emitter_destroy(&e.on_did_change_dirty)
	base.emitter_destroy(&e.on_did_change_size_limits)
	base.emitter_destroy(&e.on_did_close_editor)
}
