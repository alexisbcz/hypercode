// File panels, message dialogs and other requests to the desktop shell.
package gfx

import "base:runtime"
import NS "core:sys/darwin/Foundation"

@(private = "file") RESPONSE_OK :: int(1)

@(private = "file")
Panel :: struct {
	panel: id, // owned NSOpenPanel, NSSavePanel or NSAlert
	data:  rawptr,
	files: Dialog_Files_Done,
	open:  bool,
	message: Dialog_Message_Done,
	cancel:  int, // reported when the alert ends without a button, e.g. because its window was closed
}

@(private = "file")
set_text :: proc(object: id, setter: SEL, text: string) {
	if text != "" do send(id, object, "performSelector:withObject:", setter, ns_string(text))
}

@(private = "file")
set_common :: proc(panel: id, title, message, button_label, directory: string, show_hidden: bool, filters: []File_Filter) {
	set_text(panel, selector("setTitle:"), title)
	set_text(panel, selector("setMessage:"), message)
	set_text(panel, selector("setPrompt:"), button_label)
	if directory != "" do send(nil, panel, "setDirectoryURL:", ns_file_url(directory))
	send(nil, panel, "setShowsHiddenFiles:", show_hidden)
	// macOS panels have one combined list of types and no names for them.
	types := send(id, class("NSMutableArray"), "array")
	for f in filters do for extension in f.extensions {
		if extension == "*" do return
		if type := send(id, class("UTType"), "typeWithFilenameExtension:", ns_string(extension)); type != nil {
			send(nil, types, "addObject:", type)
		}
	}
	if ns_count(types) > 0 do send(nil, panel, "setAllowedContentTypes:", types)
}

// Runs when the user closed the panel; still inside AppKit's callback, so the answer is posted.
@(private = "file")
Answer :: struct { panel: ^Panel, response: int }

@(private = "file")
panel_closed :: proc "c" (data: rawptr, response: int) {
	context = app.ctx
	answer := new(Answer)
	answer^ = {(^Panel)(data), response}
	app_post(answer, panel_answer)
}

@(private = "file")
panel_answer :: proc(data: rawptr) {
	answer := (^Answer)(data)
	p := answer.panel
	defer {
		release(p.panel)
		free(p)
		free(answer)
	}
	if p.message != nil {
		FIRST_BUTTON :: 1000
		button := answer.response - FIRST_BUTTON if answer.response >= FIRST_BUTTON else p.cancel
		checkbox := send(id, p.panel, "suppressionButton")
		p.message(p.data, button, checkbox != nil && send(int, checkbox, "state") == 1)
		return
	}
	if p.files == nil do return
	paths: []string
	if answer.response == RESPONSE_OK {
		urls := send(id, p.panel, "URLs") if p.open else ns_array(send(id, p.panel, "URL"))
		paths = paths_from_urls(urls)
	}
	p.files(p.data, paths)
}

@(private = "file")
panel_show :: proc(w: ^Window, p: ^Panel) {
	block := NS.Block_createLocalWithParam(p, panel_closed)
	defer release(id(block))
	if w != nil {
		send(nil, p.panel, "beginSheetModalForWindow:completionHandler:", impl(w).window, block)
	} else if p.message != nil {
		app_post(p, proc(data: rawptr) {
			panel_closed(data, send(int, (^Panel)(data).panel, "runModal"))
		})
	} else {
		send(nil, p.panel, "beginWithCompletionHandler:", block)
	}
}

// Attached to `w` as a sheet, or free-standing when `w` is nil. The options are copied.
dialog_open :: proc(w: ^Window, options: Open_Options, data: rawptr, done: Dialog_Files_Done) {
	context.allocator = app.ctx.allocator
	autorelease_pool()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	panel := retain(send(id, class("NSOpenPanel"), "openPanel"))
	set_common(panel, options.title, options.message, options.button_label, options.directory, options.show_hidden, options.filters)
	send(nil, panel, "setCanChooseFiles:", options.files || !options.directories)
	send(nil, panel, "setCanChooseDirectories:", options.directories)
	send(nil, panel, "setAllowsMultipleSelection:", options.multiple)
	send(nil, panel, "setCanCreateDirectories:", options.directories)
	p := new(Panel)
	p^ = {panel = panel, data = data, files = done, open = true}
	panel_show(w, p)
}

// Asks before replacing an existing file. `paths` has at most one element.
dialog_save :: proc(w: ^Window, options: Save_Options, data: rawptr, done: Dialog_Files_Done) {
	context.allocator = app.ctx.allocator
	autorelease_pool()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	panel := retain(send(id, class("NSSavePanel"), "savePanel"))
	set_common(panel, options.title, options.message, options.button_label, options.directory, options.show_hidden, options.filters)
	set_text(panel, selector("setNameFieldStringValue:"), options.file_name)
	send(nil, panel, "setCanCreateDirectories:", YES)
	send(nil, panel, "setAllowsOtherFileTypes:", YES)
	send(nil, panel, "setExtensionHidden:", NO)
	p := new(Panel)
	p^ = {panel = panel, data = data, files = done}
	panel_show(w, p)
}

dialog_message :: proc(w: ^Window, options: Message_Options, data: rawptr, done: Dialog_Message_Done) {
	context.allocator = app.ctx.allocator
	autorelease_pool()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	alert := new_object("NSAlert")
	style: uint
	switch options.kind {
	case .Warning: style = 0
	case .Info:    style = 1
	case .Error:   style = 2
	}
	send(nil, alert, "setAlertStyle:", style)
	send(nil, alert, "setMessageText:", ns_string(options.message))
	send(nil, alert, "setInformativeText:", ns_string(options.detail))
	buttons := options.buttons if len(options.buttons) > 0 else []string{"OK"}
	cancel, has_cancel := options.cancel.?
	for title, index in buttons {
		button := send(id, alert, "addButtonWithTitle:", ns_string(title))
		if has_cancel && index == cancel && index != 0 do send(nil, button, "setKeyEquivalent:", ns_string("\e"))
	}
	if options.checkbox != "" {
		send(nil, alert, "setShowsSuppressionButton:", YES)
		checkbox := send(id, alert, "suppressionButton")
		send(nil, checkbox, "setTitle:", ns_string(options.checkbox))
		send(nil, checkbox, "setState:", int(1) if options.checkbox_checked else int(0))
	}
	ignore :: proc(_: rawptr, _: int, _: bool) {}
	p := new(Panel)
	p^ = {panel = alert, data = data, message = done if done != nil else ignore, cancel = cancel if has_cancel else len(buttons) - 1}
	panel_show(w, p)
}

// ---- Desktop shell

// Opens a URL in the default application. A string without a scheme is rejected.
shell_open_url :: proc(url: string) -> bool {
	autorelease_pool()
	object := send(id, class("NSURL"), "URLWithString:", ns_string(url))
	if object == nil || send(id, object, "scheme") == nil do return false
	return send(bool, send(id, class("NSWorkspace"), "sharedWorkspace"), "openURL:", object)
}

// Opens a file or directory in its default application.
shell_open_path :: proc(path: string) -> bool {
	autorelease_pool()
	return send(bool, send(id, class("NSWorkspace"), "sharedWorkspace"), "openURL:", ns_file_url(path))
}

// Shows the files in Finder, selected.
shell_reveal :: proc(paths: []string) {
	autorelease_pool()
	urls := send(id, class("NSMutableArray"), "array")
	for path in paths do send(nil, urls, "addObject:", ns_file_url(path))
	if ns_count(urls) > 0 do send(nil, send(id, class("NSWorkspace"), "sharedWorkspace"), "activateFileViewerSelectingURLs:", urls)
}

// Moves a file or directory to the Trash.
shell_trash :: proc(path: string) -> bool {
	autorelease_pool()
	manager := send(id, class("NSFileManager"), "defaultManager")
	none: ^id
	return send(bool, manager, "trashItemAtURL:resultingItemURL:error:", ns_file_url(path), none, none)
}

shell_beep :: proc() { NSBeep() }

foreign import AppKit "system:AppKit.framework"
@(private = "file", default_calling_convention = "c")
foreign AppKit {
	NSBeep :: proc() ---
}
