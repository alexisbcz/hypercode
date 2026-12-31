// File panels (the desktop portal, or zenity without one), message dialogs and other requests to the desktop.
package gfx

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:strings"
import "core:thread"
import "hc:base"
import sdl "vendor:sdl3"

@(private = "file")
Panel :: struct {
	data:    rawptr,
	done:    Dialog_Files_Done,
	filters: []sdl.DialogFileFilter,
	props:   sdl.PropertiesID,
	paths:   []string,
}

// Everything of a panel is on the heap of the C library: SDL may answer from another thread.
@(private = "file")
panel_done :: proc "c" (userdata: rawptr, list: [^]cstring, _: c.int) {
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	p := (^Panel)(userdata)
	if list != nil {
		count := 0
		for list[count] != nil do count += 1
		p.paths = make([]string, count)
		for &path, i in p.paths do path = strings.clone_from_cstring(list[i])
	}
	app_post(p, panel_answer)
}

@(private = "file")
panel_answer :: proc(data: rawptr) {
	p := (^Panel)(data)
	paths := make([dynamic]string, context.temp_allocator)
	for path in p.paths {
		name := path_of_url(path) if strings.has_prefix(path, "file:") else path
		if strings.has_prefix(name, "/") do append(&paths, name)
	}
	if p.done != nil do p.done(p.data, paths[:])
	context.allocator = runtime.heap_allocator()
	for f in p.filters {
		delete(f.name)
		delete(f.pattern)
	}
	for path in p.paths do delete(path)
	delete(p.filters)
	delete(p.paths)
	sdl.DestroyProperties(p.props)
	free(p)
}

@(private = "file")
panel_show :: proc(
	w: ^Window, type: sdl.FileDialogType, title, button_label, location: string, multiple: bool, filters: []File_Filter, data: rawptr, done: Dialog_Files_Done,
) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	context.allocator = runtime.heap_allocator()
	p := new(Panel)
	p.data, p.done = data, done
	p.props = sdl.CreateProperties()
	set :: proc(props: sdl.PropertiesID, name: cstring, value: string) {
		if value != "" do sdl.SetStringProperty(props, name, strings.clone_to_cstring(value, context.temp_allocator))
	}
	set(p.props, sdl.PROP_FILE_DIALOG_TITLE_STRING, title)
	set(p.props, sdl.PROP_FILE_DIALOG_ACCEPT_STRING, button_label)
	set(p.props, sdl.PROP_FILE_DIALOG_LOCATION_STRING, location)
	sdl.SetBooleanProperty(p.props, sdl.PROP_FILE_DIALOG_MANY_BOOLEAN, multiple)
	if w != nil do sdl.SetPointerProperty(p.props, sdl.PROP_FILE_DIALOG_WINDOW_POINTER, impl(w).window)
	if type != .OPENFOLDER && len(filters) > 0 {
		list := make([dynamic]sdl.DialogFileFilter)
		for f in filters {
			// SDL takes letters, digits, '-', '_' and '.' in an extension and refuses the whole panel for any other
			pattern := strings.builder_make(context.temp_allocator)
			for extension in f.extensions {
				valid := extension != ""
				for r in extension do switch r {
				case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_', '.':
				case: valid = false
				}
				if extension == "*" {
					strings.builder_reset(&pattern)
					strings.write_byte(&pattern, '*')
					break
				}
				if !valid do continue
				if strings.builder_len(pattern) > 0 do strings.write_byte(&pattern, ';')
				strings.write_string(&pattern, extension)
			}
			if strings.builder_len(pattern) == 0 do continue
			append(&list, sdl.DialogFileFilter{strings.clone_to_cstring(f.name if f.name != "" else "Files"), strings.clone_to_cstring(strings.to_string(pattern))})
		}
		p.filters = list[:]
		sdl.SetPointerProperty(p.props, sdl.PROP_FILE_DIALOG_FILTERS_POINTER, raw_data(p.filters))
		sdl.SetNumberProperty(p.props, sdl.PROP_FILE_DIALOG_NFILTERS_NUMBER, i64(len(p.filters)))
	}
	sdl.ShowFileDialogWithProperties(type, panel_done, p, p.props)
}

// Attached to `w`, or free-standing when `w` is nil. The options are copied. One panel offers files or folders, never both: files win.
dialog_open :: proc(w: ^Window, options: Open_Options, data: rawptr, done: Dialog_Files_Done) {
	folders := options.directories && !options.files
	location := options.directory
	if location != "" && !strings.has_suffix(location, "/") do location = strings.concatenate({location, "/"}, context.temp_allocator)
	panel_show(w, .OPENFOLDER if folders else .OPENFILE, options.title, options.button_label, location, options.multiple, options.filters, data, done)
}

// Asks before replacing an existing file. `paths` has at most one element.
dialog_save :: proc(w: ^Window, options: Save_Options, data: rawptr, done: Dialog_Files_Done) {
	location := options.file_name
	if options.directory != "" do location = strings.concatenate({strings.trim_right(options.directory, "/"), "/", options.file_name}, context.temp_allocator)
	panel_show(w, .SAVEFILE, options.title, options.button_label, location, false, options.filters, data, done)
}

@(private = "file")
Message :: struct {
	window:   ^Window_Impl,
	options:  Message_Options,
	data:     rawptr,
	done:     Dialog_Message_Done,
	arena:    runtime.Arena,
}

// Plain and modal for the whole program, for what must be said before there is a window; the app draws its own dialogs. No checkbox: it is
// reported as it was given.
dialog_message :: proc(w: ^Window, options: Message_Options, data: rawptr, done: Dialog_Message_Done) {
	m := new(Message, app.ctx.allocator)
	allocator := runtime.arena_allocator(&m.arena)
	m.window, m.data, m.done, m.options = impl(w), data, done, options
	m.options.message, m.options.detail = strings.clone(options.message, allocator), strings.clone(options.detail, allocator)
	m.options.buttons = make([]string, max(len(options.buttons), 1), allocator)
	m.options.buttons[0] = "OK"
	for title, i in options.buttons do m.options.buttons[i] = strings.clone(title, allocator)
	m.options.checkbox = ""
	app_post(m, message_run)
}

@(private = "file")
message_run :: proc(data: rawptr) {
	m := (^Message)(data)
	cancel := m.options.cancel.? or_else len(m.options.buttons) - 1
	buttons := make([]sdl.MessageBoxButtonData, len(m.options.buttons), context.temp_allocator)
	for title, i in m.options.buttons {
		buttons[i] = {buttonID = c.int(i), text = strings.clone_to_cstring(title, context.temp_allocator)}
		if i == 0 do buttons[i].flags += {.RETURNKEY_DEFAULT}
		if i == cancel do buttons[i].flags += {.ESCAPEKEY_DEFAULT}
	}
	text := m.options.message
	if m.options.detail != "" do text = strings.concatenate({text, "\n\n", m.options.detail}, context.temp_allocator)
	box := sdl.MessageBoxData{
		flags = {.ERROR if m.options.kind == .Error else .WARNING if m.options.kind == .Warning else .INFORMATION, .BUTTONS_RIGHT_TO_LEFT},
		window = m.window.window if m.window != nil && window_alive(m.window) else nil,
		title = "Hypercode", message = strings.clone_to_cstring(text, context.temp_allocator),
		numbuttons = c.int(len(buttons)), buttons = raw_data(buttons),
	}
	pressed := c.int(-1)
	if !sdl.ShowMessageBox(box, &pressed) do fmt.eprintln(m.options.message)
	if m.done != nil do m.done(m.data, int(pressed) if pressed >= 0 else cancel, m.options.checkbox_checked)
	runtime.arena_destroy(&m.arena)
	free(m, app.ctx.allocator)
}

// ---- Desktop

// Opens a URL in the default application. A string without a scheme is rejected.
shell_open_url :: proc(url: string) -> bool {
	colon := strings.index_byte(url, ':')
	if colon <= 0 || strings.index_byte(url, 0) >= 0 do return false
	for r, i in url[:colon] do switch r {
	case 'a' ..= 'z', 'A' ..= 'Z':
	case '0' ..= '9', '+', '-', '.': if i == 0 do return false
	case: return false
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	return sdl.OpenURL(strings.clone_to_cstring(url, context.temp_allocator))
}

// Opens a file or directory in its default application.
shell_open_path :: proc(path: string) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	return sdl.OpenURL(strings.clone_to_cstring(url_of_path(path), context.temp_allocator))
}

// Shows the files in the file manager, selected; where none can do that, opens their folder.
shell_reveal :: proc(paths: []string) {
	if len(paths) == 0 do return
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	context.allocator = runtime.heap_allocator()
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "array:string:")
	for path, i in paths {
		if i > 0 do strings.write_byte(&b, ',') // url_of_path encodes the commas of names
		strings.write_string(&b, url_of_path(path))
	}
	Reveal :: struct { items, folder: cstring }
	r := new(Reveal)
	slash := strings.last_index_byte(paths[0], '/')
	r.items = strings.clone_to_cstring(strings.to_string(b))
	r.folder = strings.clone_to_cstring(url_of_path(paths[0][:max(slash, 1)] if slash >= 0 else "/"))
	// The file manager may have to start first
	thread.run_with_data(r, proc(data: rawptr) {
		r := (^Reveal)(data)
		arguments := [?]cstring{
			"dbus-send", "--session", "--print-reply", "--dest=org.freedesktop.FileManager1", "/org/freedesktop/FileManager1",
			"org.freedesktop.FileManager1.ShowItems", r.items, "string:", nil,
		}
		props := sdl.CreateProperties()
		defer sdl.DestroyProperties(props)
		sdl.SetPointerProperty(props, sdl.PROP_PROCESS_CREATE_ARGS_POINTER, &arguments)
		sdl.SetNumberProperty(props, sdl.PROP_PROCESS_CREATE_STDOUT_NUMBER, i64(sdl.ProcessIO.STDIO_NULL))
		sdl.SetNumberProperty(props, sdl.PROP_PROCESS_CREATE_STDERR_NUMBER, i64(sdl.ProcessIO.STDIO_NULL))
		code := c.int(-1)
		if process := sdl.CreateProcessWithProperties(props); process != nil {
			_ = sdl.WaitProcess(process, true, &code)
			sdl.DestroyProcess(process)
		}
		app_post(r, proc(data: rawptr) {
			r := (^Reveal)(data)
			if r.folder != nil do _ = sdl.OpenURL(r.folder)
			context.allocator = runtime.heap_allocator()
			delete(r.items)
			delete(r.folder)
			free(r)
		} if code != 0 else proc(data: rawptr) {
			r := (^Reveal)(data)
			context.allocator = runtime.heap_allocator()
			delete(r.items)
			delete(r.folder)
			free(r)
		})
	})
}

// Moves a file or directory to the trash.
shell_trash :: proc(path: string) -> bool {
	_, _, ok := base.trash_move(path, context.temp_allocator)
	return ok
}

// SDL has no sound for this.
shell_beep :: proc() {}
