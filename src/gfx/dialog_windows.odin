// File dialogs, message dialogs and other requests to the shell of Windows.
package gfx

import "base:runtime"
import "core:strings"
import "hc:base"
import win "core:sys/windows"

// The modal loops of the dialogs must not run inside of the caller, so everything is prepared at once and shown on a later turn.
@(private = "file")
Panel :: struct {
	arena:  runtime.Arena, // the texts of a message dialog
	window: ^Window, // may be nil
	data:   rawptr,

	// File dialog
	dialog: ^win.IFileDialog, // owned, nil if there is none
	open:   bool,
	files:  Dialog_Files_Done,

	// Message dialog
	config:  TASKDIALOGCONFIG,
	message: Dialog_Message_Done,
	cancel:  int, // reported when the dialog ends without a button
	count:   int,
}

@(private = "file") CLSCTX_INPROC_SERVER :: 1
@(private = "file") FIRST_BUTTON :: 1000

@(private = "file")
is_absolute :: proc(native: string) -> bool {
	return strings.has_prefix(native, "\\\\") || (len(native) >= 3 && native[1] == ':' && native[2] == '\\')
}

// Nil if there is no such file. The caller releases it.
@(private = "file")
shell_item :: proc(path: string) -> ^win.IShellItem {
	if !is_absolute(base.win_native_path(path)) do return nil
	item: rawptr
	if !ok_hr(win.SHCreateItemFromParsingName(base.win_path(path, prefix = false), nil, win.IID_IShellItem, &item)) do return nil
	return (^win.IShellItem)(item)
}

@(private = "file")
item_path :: proc(item: ^win.IShellItem) -> string { // temp
	text: win.LPWSTR
	if !ok_hr(item->GetDisplayName(.FILESYSPATH, &text)) || text == nil do return ""
	defer win.CoTaskMemFree(rawptr(text))
	units := ([^]u16)(rawptr(text))
	length := 0
	for units[length] != 0 do length += 1
	return base.win_from_wide(units[:length])
}

@(private = "file")
file_dialog :: proc(class, id: ^GUID, title, button_label, directory: string, show_hidden: bool, filters: []File_Filter, more: u32) -> ^win.IFileDialog {
	object: rawptr
	if !ok_hr(win.CoCreateInstance(class, nil, CLSCTX_INPROC_SERVER, id, &object)) do return nil
	d := (^win.IFileDialog)(object)
	options: win.DWORD
	if !ok_hr(d->GetOptions(&options)) do options = 0
	options |= win.FOS_FORCEFILESYSTEM | win.FOS_NOCHANGEDIR | more
	if show_hidden do options |= win.FOS_FORCESHOWHIDDEN
	if !ok_hr(d->SetOptions(options)) {
		com_release(d)
		return nil
	}
	// Without these the dialog is still of use
	if title != "" do _ = d->SetTitle(wide(title))
	if button_label != "" do _ = d->SetOkButtonLabel(wide(button_label))
	if directory != "" {
		if item := shell_item(directory); item != nil {
			_ = d->SetFolder(item)
			com_release(item)
		}
	}
	if len(filters) > 0 && options & win.FOS_PICKFOLDERS == 0 {
		specs := make([]win.COMDLG_FILTERSPEC, len(filters), context.temp_allocator)
		for f, i in filters {
			patterns := make([]string, len(f.extensions), context.temp_allocator)
			for extension, at in f.extensions do patterns[at] = "*.*" if extension == "*" else strings.concatenate({"*.", strings.trim_left(extension, ".")}, context.temp_allocator)
			joined := strings.join(patterns, ";", context.temp_allocator) if len(patterns) > 0 else "*.*"
			specs[i] = {wide(f.name if f.name != "" else joined), wide(joined)}
		}
		_ = d->SetFileTypes(u32(len(specs)), raw_data(specs))
	}
	return d
}

@(private = "file")
file_dialog_run :: proc(data: rawptr) {
	p := (^Panel)(data)
	defer free(p, app.ctx.allocator)
	defer if p.dialog != nil do com_release(p.dialog)
	paths := make([dynamic]string, context.temp_allocator)
	owner, usable := owner_of(p.window)
	if p.dialog != nil && usable && ok_hr(p.dialog->Show(owner)) { // an error is also how it says "cancelled"
		if p.open {
			list: ^win.IShellItemArray
			if ok_hr((^win.IFileOpenDialog)(p.dialog)->GetResults(&list)) && list != nil {
				defer com_release(list)
				count: win.DWORD
				if !ok_hr(list->GetCount(&count)) do count = 0
				for i in 0 ..< count {
					item: ^win.IShellItem
					if !ok_hr(list->GetItemAt(i, &item)) || item == nil do continue
					if path := item_path(item); path != "" do append(&paths, path)
					com_release(item)
				}
			}
		} else {
			item: ^win.IShellItem
			if ok_hr(p.dialog->GetResult(&item)) && item != nil {
				if path := item_path(item); path != "" do append(&paths, path)
				com_release(item)
			}
		}
	}
	if p.window != nil && window_alive(impl(p.window)) do sync_buttons(impl(p.window))
	if p.files != nil do p.files(p.data, paths[:])
}

// The window that the dialog belongs to. Not usable if it was closed in the meantime.
@(private = "file")
owner_of :: proc(w: ^Window) -> (owner: HWND, usable: bool) {
	if w == nil do return nil, true
	if !window_alive(impl(w)) do return nil, false
	return impl(w).window, true
}

// Modal to `w`, or free-standing when `w` is nil. The options are copied. Windows has either a dialog for files or one for folders: with both
// asked for it is the one for folders.
dialog_open :: proc(w: ^Window, options: Open_Options, data: rawptr, done: Dialog_Files_Done) {
	context.allocator = app.ctx.allocator
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	more: u32 = win.FOS_FILEMUSTEXIST | win.FOS_PATHMUSTEXIST
	if options.directories do more |= win.FOS_PICKFOLDERS
	if options.multiple do more |= win.FOS_ALLOWMULTISELECT
	title := options.title if options.title != "" else options.message // there is no place for a message
	p := new(Panel)
	p^ = {window = w, data = data, files = done, open = true}
	p.dialog = file_dialog(win.CLSID_FileOpenDialog, win.IID_IFileOpenDialog, title, options.button_label, options.directory, options.show_hidden, options.filters, more)
	app_post(p, file_dialog_run)
}

// Asks before replacing an existing file. `paths` has at most one element.
dialog_save :: proc(w: ^Window, options: Save_Options, data: rawptr, done: Dialog_Files_Done) {
	context.allocator = app.ctx.allocator
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	title := options.title if options.title != "" else options.message
	p := new(Panel)
	p^ = {window = w, data = data, files = done}
	p.dialog = file_dialog(
		win.CLSID_FileSaveDialog, win.IID_IFileSaveDialog, title, options.button_label, options.directory, options.show_hidden, options.filters,
		win.FOS_OVERWRITEPROMPT | win.FOS_PATHMUSTEXIST,
	)
	if p.dialog != nil {
		if options.file_name != "" do _ = p.dialog->SetFileName(wide(options.file_name))
		if len(options.filters) > 0 && len(options.filters[0].extensions) > 0 && options.filters[0].extensions[0] != "*" {
			// Added to names without one, and changed with the type
			_ = p.dialog->SetDefaultExtension(wide(strings.trim_left(options.filters[0].extensions[0], ".")))
		}
	}
	app_post(p, file_dialog_run)
}

dialog_message :: proc(w: ^Window, options: Message_Options, data: rawptr, done: Dialog_Message_Done) {
	context.allocator = app.ctx.allocator
	p := new(Panel)
	p^ = {window = w, data = data, message = done}
	texts := runtime.arena_allocator(&p.arena)
	names := options.buttons if len(options.buttons) > 0 else []string{"OK"}
	cancel, has_cancel := options.cancel.?
	p.cancel = cancel if has_cancel else len(names) - 1
	p.count = len(names)

	buttons := make([]TASKDIALOG_BUTTON, len(names), texts)
	for name, i in names {
		// '&' would underline a letter
		title, _ := strings.replace_all(name, "&", "&&", texts)
		buttons[i] = {i32(FIRST_BUTTON + i), wide(title, texts)}
	}
	ALLOW_CANCELLATION, VERIFICATION_CHECKED, RELATIVE_TO_WINDOW, SIZE_TO_CONTENT :: 0x8, 0x100, 0x1000, 0x1000000
	c := &p.config
	c.size = size_of(TASKDIALOGCONFIG)
	c.instance = nil // else the icon is searched in this program
	c.flags = ALLOW_CANCELLATION | RELATIVE_TO_WINDOW | SIZE_TO_CONTENT
	c.title = wide("Hypercode", texts)
	WARNING, ERROR, INFORMATION :: 0xFFFF, 0xFFFE, 0xFFFD
	icon: uintptr
	switch options.kind {
	case .Info:    icon = INFORMATION
	case .Warning: icon = WARNING
	case .Error:   icon = ERROR
	}
	c.main_icon = win.wstring(rawptr(icon))
	c.instruction = wide(options.message, texts)
	if options.detail != "" do c.content = wide(options.detail, texts)
	c.button_count, c.buttons, c.default_button = u32(len(buttons)), raw_data(buttons), FIRST_BUTTON
	if options.checkbox != "" {
		c.verification = wide(options.checkbox, texts)
		if options.checkbox_checked do c.flags |= VERIFICATION_CHECKED
	}
	app_post(p, message_run)
}

@(private = "file")
message_run :: proc(data: rawptr) {
	p := (^Panel)(data)
	defer {
		runtime.arena_destroy(&p.arena)
		free(p, app.ctx.allocator)
	}
	VERIFICATION_CHECKED :: 0x100
	chosen: i32
	checked := BOOL(p.config.flags & VERIFICATION_CHECKED != 0)
	if owner, usable := owner_of(p.window); usable {
		p.config.parent = owner
		// Only the version 6 of this library has it, which the manifest of the program asks for
		show := Task_Dialog_Indirect(system_procedure("comctl32.dll", "TaskDialogIndirect"))
		if show == nil || !ok_hr(show(&p.config, &chosen, nil, &checked)) do chosen = i32(message_box(p, owner))
	}
	if p.window != nil && window_alive(impl(p.window)) do sync_buttons(impl(p.window))
	index := int(chosen) - FIRST_BUTTON
	if index < 0 || index >= p.count do index = p.cancel
	if p.message != nil do p.message(p.data, index, bool(checked))
}

// The old dialog knows no names for its buttons: it asks about the first one, and "Cancel" is the one for Escape.
@(private = "file")
message_box :: proc(p: ^Panel, owner: HWND) -> int {
	text := make([dynamic]u16, context.temp_allocator)
	add :: proc(text: ^[dynamic]u16, more: win.wstring) {
		units := ([^]u16)(rawptr(more))
		if units == nil do return
		for i := 0; units[i] != 0; i += 1 do append(text, units[i])
	}
	add(&text, p.config.instruction)
	append(&text, '\n', '\n')
	add(&text, p.config.content)
	if p.count > 1 {
		append(&text, '\n', '\n', 'O', 'K', ' ', '=', ' ')
		add(&text, p.config.buttons[0].text)
	}
	append(&text, 0)
	OK_CANCEL, ICON_WARNING, ANSWER_OK :: 0x1, 0x30, 1
	answer := win.MessageBoxW(owner, cstring16(raw_data(text)), p.config.title, ICON_WARNING | (OK_CANCEL if p.count > 1 else 0))
	return FIRST_BUTTON if answer == ANSWER_OK else 0
}

// ---- Shell of the desktop

@(private = "file")
shell_execute :: proc(file: win.wstring) -> bool {
	SEE_MASK_NOASYNC, SEE_MASK_FLAG_NO_UI :: 0x100, 0x400
	info := win.SHELLEXECUTEINFOW{cbSize = size_of(win.SHELLEXECUTEINFOW), fMask = SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI, lpFile = file, nShow = win.SW_SHOWNORMAL}
	return bool(win.ShellExecuteExW(&info))
}

// Opens a URL in the default application. A string without a scheme is rejected, and so is a file on another computer: opening a program from
// there would run it.
shell_open_url :: proc(url: string) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	colon := strings.index_byte(url, ':')
	if colon < 2 do return false // a single letter is a drive
	for c, i in url[:colon] {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z':
		case '0' ..= '9', '+', '-', '.': if i == 0 do return false
		case: return false
		}
	}
	if strings.equal_fold(url[:colon], "file") {
		uri := base.uri_parse(url, allocator = context.temp_allocator)
		if uri.authority != "" && uri.authority != "localhost" do return false
		uri.scheme, uri.authority = "file", ""
		path := base.win_native_path(base.uri_fs_path(uri, context.temp_allocator))
		return !strings.has_prefix(path, "\\\\") && shell_open_path(path)
	}
	// The other program gets it in its command line, so nothing in it may end an argument
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< len(url) {
		switch url[i] {
		case 0 ..< 0x20, 0x7F: return false
		case ' ': strings.write_string(&b, "%20")
		case '"': strings.write_string(&b, "%22")
		case:     strings.write_byte(&b, url[i])
		}
	}
	return shell_execute(wide(strings.to_string(b)))
}

// Opens a file or directory in its default application.
shell_open_path :: proc(path: string) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if !is_absolute(base.win_native_path(path)) do return false // else it would be searched for
	return shell_execute(base.win_path(path, prefix = false))
}

// Shows the files in the Explorer, selected.
shell_reveal :: proc(paths: []string) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	parent :: proc(path: string) -> string {
		p := base.win_native_path(path)
		if len(p) > 3 && p[len(p) - 1] == '\\' do p = p[:len(p) - 1]
		return p[:strings.last_index_byte(p, '\\') + 1]
	}
	shown := make([]bool, len(paths), context.temp_allocator)
	for path, first in paths {
		if shown[first] || !is_absolute(base.win_native_path(path)) do continue
		// One window for each folder
		folder := parent(path)
		items := make([dynamic]rawptr, context.temp_allocator)
		for other, i in paths[first:] do if !shown[first + i] && parent(other) == folder {
			shown[first + i] = true
			if item := ILCreateFromPathW(base.win_path(other, prefix = false)); item != nil do append(&items, item)
		}
		defer for item in items do ILFree(item)
		list := ILCreateFromPathW(base.win_path(folder, prefix = false))
		if list == nil do continue
		defer ILFree(list)
		if len(items) == 0 || !ok_hr(SHOpenFolderAndSelectItems(list, u32(len(items)), raw_data(items), 0)) do shell_open_path(folder)
	}
}

// Moves a file or directory to the Recycle Bin. False if it cannot go there, e.g. on a network drive: it is never deleted for good.
shell_trash :: proc(path: string) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	// Counted, when the thread has it already
	entered := ok_hr(win.CoInitializeEx(nil, .APARTMENTTHREADED))
	defer if entered do win.CoUninitialize()
	item := shell_item(path)
	if item == nil do return false
	defer com_release(item)
	object: rawptr
	CLSCTX_ALL :: 23
	if !ok_hr(win.CoCreateInstance(&CLSID_FileOperation, nil, CLSCTX_ALL, &IID_IFileOperation, &object)) do return false
	operation := (^IFileOperation)(object)
	defer com_release(operation)
	NO_UI, ALLOW_UNDO, WANT_NUKE_WARNING :: 0x614, 0x40, 0x4000
	RECYCLE_ON_DELETE, EARLY_FAILURE, ADD_UNDO_RECORD :: 0x80000, 0x100000, 0x20000000
	if !ok_hr(operation->SetOperationFlags(NO_UI | ALLOW_UNDO | WANT_NUKE_WARNING | RECYCLE_ON_DELETE | EARLY_FAILURE | ADD_UNDO_RECORD)) do return false
	sink := win.IFileOperationProgressSink{Vtbl = &sink_table}
	if !ok_hr(operation->DeleteItem(item, &sink)) || !ok_hr(operation->PerformOperations()) do return false
	aborted: BOOL
	if !ok_hr(operation->GetAnyOperationsAborted(&aborted)) || aborted do return false
	return !base.win_exists(path)
}

@(private = "file") Sink :: win.IFileOperationProgressSink
@(private = "file") Item :: win.IShellItem

// Refuses the deletion when it would be a permanent one. Lives on the stack of shell_trash.
@(private = "file")
sink_table := win.IFileOperationProgressSinkVtbl{
	QueryInterface = proc "system" (this: ^IUnknown, id: ^GUID, out: ^rawptr) -> HRESULT {
		if out == nil do return E_INVALIDARG
		out^ = this if id^ == IID_IFileOperationProgressSink || id^ == IID_IUnknown else nil
		return S_OK if out^ != nil else E_NOINTERFACE
	},
	AddRef = proc "system" (this: ^IUnknown) -> u32 { return 2 },
	Release = proc "system" (this: ^IUnknown) -> u32 { return 1 },
	StartOperations = proc "system" (this: ^Sink) -> HRESULT { return S_OK },
	FinishOperations = proc "system" (this: ^Sink, hr: HRESULT) -> HRESULT { return S_OK },
	PreRenameItem = proc "system" (this: ^Sink, flags: u32, item: ^Item, name: win.wstring) -> HRESULT { return S_OK },
	PostRenameItem = proc "system" (this: ^Sink, flags: u32, item: ^Item, name: win.wstring, hr: HRESULT, created: ^Item) -> HRESULT { return S_OK },
	PreMoveItem = proc "system" (this: ^Sink, flags: u32, item, folder: ^Item, name: win.wstring) -> HRESULT { return S_OK },
	PostMoveItem = proc "system" (this: ^Sink, flags: u32, item, folder: ^Item, name: win.wstring, hr: HRESULT, created: ^Item) -> HRESULT { return S_OK },
	PreCopyItem = proc "system" (this: ^Sink, flags: u32, item, folder: ^Item, name: win.wstring) -> HRESULT { return S_OK },
	PostCopyItem = proc "system" (this: ^Sink, flags: u32, item, folder: ^Item, name: win.wstring, hr: HRESULT, created: ^Item) -> HRESULT { return S_OK },
	PreDeleteItem = proc "system" (this: ^Sink, flags: u32, item: ^Item) -> HRESULT {
		RECYCLE_IF_POSSIBLE :: 0x80
		return S_OK if flags & RECYCLE_IF_POSSIBLE != 0 else E_ABORT
	},
	PostDeleteItem = proc "system" (this: ^Sink, flags: u32, item: ^Item, hr: HRESULT, created: ^Item) -> HRESULT { return S_OK },
	PreNewItem = proc "system" (this: ^Sink, flags: u32, folder: ^Item, name: win.wstring) -> HRESULT { return S_OK },
	PostNewItem = proc "system" (this: ^Sink, flags: u32, folder: ^Item, name, template: win.wstring, attributes: u32, hr: HRESULT, item: ^Item) -> HRESULT { return S_OK },
	UpdateProgress = proc "system" (this: ^Sink, total, so_far: u32) -> HRESULT { return S_OK },
	ResetTimer = proc "system" (this: ^Sink) -> HRESULT { return S_OK },
	PauseTimer = proc "system" (this: ^Sink) -> HRESULT { return S_OK },
	ResumeTimer = proc "system" (this: ^Sink) -> HRESULT { return S_OK },
}

shell_beep :: proc() { win.MessageBeep(0) }
