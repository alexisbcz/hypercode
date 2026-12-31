// Questions to the user and the file dialogs. Message boxes are native sheets, or drawn by us: setting window.dialogStyle.
// Behaviour follows vscode/src/vs/workbench/services/dialogs and electron-browser/parts/dialogs (MIT).
package workbench

import "core:slice"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:gfx"
import "hc:platform"
import "hc:platform_ui"

Dialogs :: struct {
	w:       ^Workbench,
	service: platform.Dialog_Service,
	files:   platform.File_Dialog_Service,
	queue:   [dynamic]^Ask, // the first one is on the screen
}

@(private = "file")
Ask_Kind :: enum u8 {
	Confirm,
	Prompt,
	Input,
}

@(private = "file")
Ask :: struct {
	owner:     ^Dialogs,
	kind:      Ask_Kind,
	type:      platform.Dialog_Type,
	message:   string, // owned, as all below
	detail:    string,
	markdown:  bool, // of the detail
	trust:     base.Markdown_Trust,
	extra:     [dynamic]Extra_Markdown,
	buttons:   []string,
	sublabels: []string,
	checkbox:  string,
	checked:   bool,
	custom:    bool,
	classes:   []string,
	icon:      Maybe(base.Theme_Icon),
	no_close:  bool,
	vertical:  bool,
	inputs:    []platform.Input_Element,
	runners:   []platform.Prompt_Button, // labels not used
	cancel_runner: Maybe(platform.Prompt_Button),
	cancel:    Maybe(int), // index in `buttons`
	confirm:   ^base.Promise(platform.Confirmation_Result),
	prompt:    ^base.Promise(platform.Prompt_Result),
	input:     ^base.Promise(platform.Input_Dialog_Result),
	dialog:    ^base_ui.Dialog,
	rendered:  [dynamic]^platform_ui.Rendered_Markdown,
	token:     base.Cancellation_Token,
	on_cancel: base.Disposable,
	cancelled: bool, // by the token
	shown:     bool,
	done:      bool,
	closed:    bool, // the window went away while a native sheet still points here
}

@(private = "file")
Extra_Markdown :: struct {
	text:    string, // owned
	trust:   base.Markdown_Trust,
	data:    rawptr,
	handler: proc(data: rawptr, link: string) -> ^base.Promise(bool),
}

@(private)
dialogs_create :: proc(w: ^Workbench) -> ^Dialogs {
	d := sh_new(Dialogs)
	w.dialogs = d
	d.w = w
	d.queue.allocator = sh_heap()
	s := &d.service
	s.data = d
	s.has_dialog = proc(data: rawptr) -> bool {return len((^Dialogs)(data).queue) > 0}
	s.confirm = proc(data: rawptr, c: platform.Confirmation) -> ^base.Promise(platform.Confirmation_Result) {
		a := ask_create((^Dialogs)(data), .Confirm, c.base_options, platform.Dialog_Type.Question)
		a.buttons = clone_strings(platform.dialog_get_confirmation_buttons(c, context.temp_allocator))
		a.cancel = len(a.buttons) - 1
		a.confirm = base.promise_create(platform.Confirmation_Result)
		return base.promise_retain(enqueue(a).confirm)
	}
	s.prompt = proc(data: rawptr, p: platform.Prompt) -> ^base.Promise(platform.Prompt_Result) {
		a := ask_create((^Dialogs)(data), .Prompt, p.base_options, platform.Dialog_Type.Info)
		a.buttons = clone_strings(platform.dialog_get_prompt_buttons(p, context.temp_allocator))
		a.runners = slice.clone(p.buttons, sh_heap())
		switch c in p.cancel_button {
		case bool: if c do a.cancel = len(a.buttons) - 1
		case string: a.cancel = len(a.buttons) - 1
		case platform.Prompt_Button:
			a.cancel = len(a.buttons) - 1
			a.cancel_runner = c
		}
		// With one button Escape is as good as that button
		if a.cancel == nil && len(a.buttons) == 1 do a.cancel = 0
		a.prompt = base.promise_create(platform.Prompt_Result, proc(value: platform.Prompt_Result) {base.js_value_destroy(value.result, sh_heap())})
		return base.promise_retain(enqueue(a).prompt)
	}
	s.input = proc(data: rawptr, i: platform.Input_Dialog) -> ^base.Promise(platform.Input_Dialog_Result) {
		a := ask_create((^Dialogs)(data), .Input, i.base_options, platform.Dialog_Type.Question)
		a.buttons = clone_strings(platform.dialog_get_input_buttons(i, context.temp_allocator))
		a.cancel = len(a.buttons) - 1
		a.custom = true
		a.inputs = make([]platform.Input_Element, len(i.inputs), sh_heap())
		for x, n in i.inputs do a.inputs[n] = {x.password, sh_clone(x.value), sh_clone(x.placeholder)}
		a.input = base.promise_create(platform.Input_Dialog_Result, proc(value: platform.Input_Dialog_Result) {
			for v in value.values do sh_drop(v)
			delete(value.values, sh_heap())
		})
		return base.promise_retain(enqueue(a).input)
	}
	s.about = proc(data: rawptr) -> ^base.Promise(struct{}) {
		d := (^Dialogs)(data)
		p := platform.dialog_service_info(&d.service, APPLICATION_NAME, application_about_text(context.temp_allocator))
		defer base.promise_release(p)
		return base.promise_map(p, nil, proc(_: rawptr, _: platform.Prompt_Result) -> (struct{}, base.Error) {return {}, nil})
	}
	w.services.dialog = s
	file_dialogs_init(d)
	w.services.file_dialog = &d.files
	return d
}

@(private)
dialogs_destroy :: proc(d: ^Dialogs) {
	if d == nil do return
	for len(d.queue) > 0 {
		a := d.queue[0]
		native := a.shown && a.dialog == nil
		finish(a, -1, nil, nil)
		if native do a.closed = true
	}
	delete(d.queue)
	base.emitter_destroy(&d.service.on_will_show_dialog)
	base.emitter_destroy(&d.service.on_did_show_dialog)
	d.w.services.dialog, d.w.services.file_dialog = nil, nil
	d.w.dialogs = nil
	sh_free_later(d)
}

@(private = "file")
clone_strings :: proc(list: []string) -> []string {
	out := make([]string, len(list), sh_heap())
	for s, i in list do out[i] = sh_clone(s)
	return out
}

@(private = "file")
drop_strings :: proc(list: []string) {
	for s in list do sh_drop(s)
	delete(list, sh_heap())
}

@(private = "file")
ask_create :: proc(d: ^Dialogs, kind: Ask_Kind, o: platform.Base_Dialog_Options, default: platform.Dialog_Type) -> ^Ask {
	a := sh_new(Ask)
	a.owner, a.kind, a.type = d, kind, o.type.? or_else default
	a.extra.allocator, a.rendered.allocator = sh_heap(), sh_heap()
	a.message = sh_clone(o.message)
	switch detail in o.detail {
	case string: a.detail = sh_clone(detail)
	case base.Markdown_String:
		a.markdown, a.custom = true, true
		a.detail = sh_clone(detail.value)
		a.trust = clone_trust(detail)
	}
	if c, ok := o.checkbox.?; ok do a.checkbox, a.checked = sh_clone(c.label), c.checked
	a.token = base.cancellation_token_retain(o.token)
	if o.custom {
		a.custom = true
		a.sublabels = clone_strings(o.options.button_details)
		a.classes = clone_strings(o.options.classes)
		a.icon, a.no_close, a.vertical = o.options.icon, o.options.disable_close_action, o.options.alignment == .Vertical
		for m in o.options.markdown_details {
			append(&a.extra, Extra_Markdown{text = sh_clone(m.markdown.value), trust = clone_trust(m.markdown), data = m.data, handler = m.action_handler})
		}
	}
	return a
}

// Without a list of commands the answer is yes or no.
@(private = "file")
clone_trust :: proc(m: base.Markdown_String) -> base.Markdown_Trust {
	if yes, ok := m.is_trusted.(bool); ok do return yes
	return false
}

@(private = "file")
enqueue :: proc(a: ^Ask) -> ^Ask {
	d := a.owner
	append(&d.queue, a)
	if a.token != nil do a.on_cancel = base.cancellation_token_on_cancellation_requested(a.token, a, proc(data: rawptr, _: struct{}) {
		a := (^Ask)(data)
		a.cancelled = true
		if a.dialog != nil || !a.shown do finish(a, a.cancel.? or_else -1, nil, nil)
	})
	// Later: the caller gets the promise first
	base.set_timeout(0, d.w, proc(data: rawptr) {
		w := (^Workbench)(data)
		if w.dialogs != nil do show_next(w.dialogs)
	})
	return a
}

@(private = "file")
show_next :: proc(d: ^Dialogs) {
	if len(d.queue) == 0 || d.queue[0].shown do return
	a := d.queue[0]
	a.shown = true
	base.fire(&d.service.on_will_show_dialog, struct{}{})
	native := !a.custom && !base.IS_LINUX && sh_string(d.w, "window.dialogStyle", "native") == "native"
	if native do show_native(a)
	else do show_custom(a)
}

@(private = "file")
show_native :: proc(a: ^Ask) {
	buttons := make([]string, len(a.buttons), context.temp_allocator)
	for b, i in a.buttons do buttons[i] = base.mnemonic_button_label(b, context.temp_allocator).without_mnemonic
	kind := gfx.Message_Kind.Info
	#partial switch a.type {
	case .Warning: kind = .Warning
	case .Error: kind = .Error
	}
	gfx.dialog_message(a.owner.w.window, {
		kind = kind, message = a.message, detail = a.detail, buttons = buttons, cancel = a.cancel, checkbox = a.checkbox, checkbox_checked = a.checked,
	}, a, proc(data: rawptr, button: int, checkbox: bool) {
		a := (^Ask)(data)
		if a.closed {
			free(a, sh_heap())
			return
		}
		checked: Maybe(bool)
		if a.checkbox != "" do checked = checkbox
		finish(a, button, checked, nil)
	})
}

@(private = "file")
show_custom :: proc(a: ^Ask) {
	w := a.owner.w
	types := [platform.Dialog_Type]base_ui.Dialog_Type{.None = .None, .Info = .Info, .Error = .Error, .Question = .Question, .Warning = .Warning}
	inputs := make([]base_ui.Dialog_Input_Options, len(a.inputs), context.temp_allocator)
	for x, i in a.inputs do inputs[i] = {placeholder = x.placeholder, value = x.value, type = .Password if x.password else .Text}
	details := make([]base_ui.Dialog_Button_Options, len(a.sublabels), context.temp_allocator)
	for x, i in a.sublabels do details[i].sublabel = x
	options := base_ui.Dialog_Options {
		data = a, cancel_id = a.cancel, type = types[a.type], checkbox_label = a.checkbox, checkbox_checked = a.checked, inputs = inputs,
		button_options = details, extra_classes = a.classes, icon = a.icon, disable_close_action = a.no_close,
		alignment = .Vertical if a.vertical else .Horizontal,
		button_styles = platform_ui.DEFAULT_BUTTON_STYLES, checkbox_styles = platform_ui.DEFAULT_CHECKBOX_STYLES,
		input_box_styles = platform_ui.DEFAULT_INPUT_BOX_STYLES, dialog_styles = platform_ui.DEFAULT_DIALOG_STYLES,
		// Our keybindings must not reach the editor behind the dialog
		key_event_processor = proc(data: rawptr, e: ^base_ui.Standard_Keyboard_Event) {
			a := (^Ask)(data)
			id, found := keybinding_command_of(a.owner.w, e)
			allowed := [?]string{"workbench.action.quit", "workbench.action.reloadWindow", "copy", "cut", "paste", "editor.action.selectAll", "editor.action.clipboardCopyAction", "editor.action.clipboardCutAction", "editor.action.clipboardPasteAction"}
			if found && !slice.contains(allowed[:], id) do base_ui.event_helper_stop(e.browser_event, true)
		},
	}
	if a.markdown || len(a.extra) > 0 {
		options.render_body = proc(data: rawptr, container: ^dom.Element) {
			a := (^Ask)(data)
			if a.markdown do add_markdown(a, container, a.detail, a.trust)
			for x in a.extra do add_markdown(a, container, x.text, x.trust)
		}
	}
	if !a.markdown do options.detail = a.detail
	a.dialog = base_ui.dialog_create(w.container, a.message, a.buttons, options)
	p := base_ui.dialog_show(a.dialog)
	defer base.promise_release(p)
	_ = sh_then(p, a, proc(data: rawptr, r: base_ui.Dialog_Result, err: base.Error) {
		if err != nil do return
		a := (^Ask)(data)
		if a.done do return
		finish(a, r.button, r.checkbox_checked, r.values)
	})
}

@(private = "file")
add_markdown :: proc(a: ^Ask, container: ^dom.Element, text: string, trust: base.Markdown_Trust) {
	r := platform_ui.render_markdown(a.owner.w.services, container.doc, {value = text, is_trusted = trust, support_theme_icons = true})
	append(&a.rendered, r)
	dom.append_child(container, r.view.element)
}

// `button` as in `buttons`; -1 = the window closes.
@(private = "file")
finish :: proc(a: ^Ask, button: int, checked: Maybe(bool), values: []string) {
	if a.done do return
	a.done = true
	d := a.owner
	if i, found := slice.linear_search(d.queue[:], a); found do ordered_remove(&d.queue, i)
	base.dispose(&a.on_cancel)
	choice := button if !a.cancelled else a.cancel.? or_else -1
	switch a.kind {
	case .Confirm:
		base.promise_resolve(a.confirm, platform.Confirmation_Result{checkbox = {checked}, confirmed = choice == 0})
		base.promise_release(a.confirm)
	case .Prompt:
		finish_prompt(a, choice, checked)
	case .Input:
		list: []string
		if choice == 0 do list = clone_strings(values)
		base.promise_resolve(a.input, platform.Input_Dialog_Result{confirmation = {checkbox = {checked}, confirmed = choice == 0}, values = list})
		base.promise_release(a.input)
	}
	if a.dialog != nil do base_ui.dialog_destroy(a.dialog)
	for r in a.rendered do platform_ui.rendered_markdown_destroy(r)
	delete(a.rendered)
	base.cancellation_token_release(a.token)
	sh_drop(a.message)
	sh_drop(a.detail)
	sh_drop(a.checkbox)
	drop_strings(a.buttons)
	drop_strings(a.sublabels)
	drop_strings(a.classes)
	for x in a.extra do sh_drop(x.text)
	delete(a.extra)
	for x in a.inputs {
		sh_drop(x.value)
		sh_drop(x.placeholder)
	}
	delete(a.inputs, sh_heap())
	delete(a.runners, sh_heap())
	native_open := button == -1 && a.dialog == nil && a.shown
	base.fire(&d.service.on_did_show_dialog, struct{}{})
	if !d.w.closing do show_next(d)
	// A native sheet of a closing window still calls back: it frees the struct then
	if !native_open do sh_free_later(a)
}

@(private = "file")
finish_prompt :: proc(a: ^Ask, button: int, checked: Maybe(bool)) {
	runner: Maybe(platform.Prompt_Button)
	if c, ok := a.cancel.?; ok && button == c && a.cancel_runner != nil do runner = a.cancel_runner
	else if button >= 0 && button < len(a.runners) do runner = a.runners[button]
	result: ^base.Promise(base.Js_Value)
	if r, ok := runner.?; ok && r.run != nil && button >= 0 do result = r.run(r.data, {checked})
	if result == nil {
		base.promise_resolve(a.prompt, platform.Prompt_Result{checkbox = {checked}})
		base.promise_release(a.prompt)
		return
	}
	Wait :: struct {
		prompt:  ^base.Promise(platform.Prompt_Result),
		checked: Maybe(bool),
	}
	wait := sh_new(Wait)
	wait^ = {a.prompt, checked}
	_ = sh_then(result, wait, proc(data: rawptr, value: base.Js_Value, err: base.Error) {
		wait := (^Wait)(data)
		if err != nil do base.promise_reject(wait.prompt, err)
		else do base.promise_resolve(wait.prompt, platform.Prompt_Result{checkbox = {wait.checked}, result = base.js_value_clone(value, sh_heap())})
	}, proc(data: rawptr) {
		base.promise_release((^Wait)(data).prompt)
		free(data, sh_heap())
	})
	base.promise_release(result)
}

// ---------------------------------------------------------------------------------------------------------------------
// File dialogs

@(private = "file")
Pick :: struct {
	d:       ^Dialogs,
	window:  int,
	options: platform.Pick_And_Open_Options,
	many:    ^base.Promise([]base.Uri),
	one:     ^base.Promise(Maybe(base.Uri)),
	opened:  ^base.Promise(struct{}),
}

@(private = "file")
file_dialogs_init :: proc(d: ^Dialogs) {
	f := &d.files
	f.data = d
	resolved :: proc(uri: base.Uri) -> ^base.Promise(base.Uri) {
		return base.promise_resolved(base.uri_clone(uri, sh_heap()), proc(value: base.Uri) {base.uri_destroy(value, sh_heap())})
	}
	folder :: proc(d: ^Dialogs) -> base.Uri {
		w := d.w
		if w.editors.active_input != nil {
			input := w.editors.active_input(w.editors.data)
			if input != nil do if uri, ok := input.resource.?; ok && uri.scheme == base.SCHEMAS_FILE do return base.resources_dirname(uri, context.temp_allocator)
		}
		if len(w.workspace.folders) > 0 do return w.workspace.folders[0].uri
		if last, ok := application_last_folder(w.app); ok do return base.uri_file(last, allocator = context.temp_allocator)
		return base.uri_file(w.app.paths.home, allocator = context.temp_allocator)
	}
	f.default_file_path = proc(data: rawptr, _: string) -> ^base.Promise(base.Uri) {return resolved(folder((^Dialogs)(data)))}
	f.default_folder_path = proc(data: rawptr, _: string) -> ^base.Promise(base.Uri) {
		d := (^Dialogs)(data)
		if len(d.w.workspace.folders) == 1 do return resolved(base.resources_dirname(d.w.workspace.folders[0].uri, context.temp_allocator))
		return resolved(folder(d))
	}
	f.default_workspace_path = f.default_folder_path
	f.preferred_home = proc(data: rawptr, _: string) -> ^base.Promise(base.Uri) {return resolved(base.uri_file((^Dialogs)(data).w.app.paths.home, allocator = context.temp_allocator))}
	f.pick_file_folder_and_open = proc(data: rawptr, o: platform.Pick_And_Open_Options) -> ^base.Promise(struct{}) {return pick_and_open((^Dialogs)(data), o, true, true)}
	f.pick_file_and_open = proc(data: rawptr, o: platform.Pick_And_Open_Options) -> ^base.Promise(struct{}) {return pick_and_open((^Dialogs)(data), o, true, false)}
	f.pick_folder_and_open = proc(data: rawptr, o: platform.Pick_And_Open_Options) -> ^base.Promise(struct{}) {return pick_and_open((^Dialogs)(data), o, false, true)}
	f.pick_workspace_and_open = proc(data: rawptr, o: platform.Pick_And_Open_Options) -> ^base.Promise(struct{}) {
		extensions := [?]string{platform.WORKSPACE_EXTENSION}
		filters := [?]platform.File_Filter{{name = platform.WORKSPACE_FILTER_NAME, extensions = extensions[:]}}
		return pick_and_open((^Dialogs)(data), o, true, false, filters[:], "Open Workspace from File")
	}
	f.pick_file_to_save = proc(data: rawptr, default_uri: base.Uri, _: []string) -> ^base.Promise(Maybe(base.Uri)) {
		return save_dialog((^Dialogs)(data), {title = "Save As", default_uri = default_uri})
	}
	f.show_save_dialog = proc(data: rawptr, o: platform.Save_Dialog_Options) -> ^base.Promise(Maybe(base.Uri)) {return save_dialog((^Dialogs)(data), o)}
	f.show_open_dialog = proc(data: rawptr, o: platform.Open_Dialog_Options) -> ^base.Promise([]base.Uri) {
		d := (^Dialogs)(data)
		pick := sh_new(Pick)
		pick.d, pick.window = d, d.w.id
		pick.many = base.promise_create([]base.Uri, proc(value: []base.Uri) {
			for uri in value do base.uri_destroy(uri, sh_heap())
			delete(value, sh_heap())
		})
		p := base.promise_retain(pick.many)
		uri := o.default_uri.? or_else folder(d)
		gfx.dialog_open(d.w.window, {
			title = o.title, button_label = base.mnemonic_button_label(o.open_label.with_mnemonic if o.open_label.with_mnemonic != "" else "Open", context.temp_allocator).without_mnemonic,
			directory = base.uri_fs_path(uri, allocator = context.temp_allocator), files = o.can_select_files || !o.can_select_folders, directories = o.can_select_folders,
			multiple = o.can_select_many, filters = file_filters(o.filters),
		}, pick, proc(data: rawptr, paths: []string) {
			pick := (^Pick)(data)
			list := make([]base.Uri, len(paths), sh_heap())
			for path, i in paths do list[i] = base.uri_file(path, allocator = sh_heap())
			base.promise_resolve(pick.many, list)
			base.promise_release(pick.many)
			free(pick, sh_heap())
		})
		return p
	}
	f.show_save_confirm = proc(data: rawptr, names: []string) -> ^base.Promise(platform.Confirm_Result) {
		d := (^Dialogs)(data)
		result := base.promise_create(platform.Confirm_Result)
		if len(names) == 0 {
			base.promise_resolve(result, platform.Confirm_Result.Dont_Save)
			return result
		}
		a := context.temp_allocator
		message := joined("Do you want to save the changes you made to ", names[0], "?")
		detail := "Your changes will be lost if you don't save them."
		if len(names) > 1 {
			message = joined("Do you want to save the changes to the following ", sh_int(len(names)), " files?")
			detail = joined(platform.get_file_names_message(names, a), "\n", detail)
		}
		choose :: proc(data: rawptr, choice: platform.Confirm_Result) -> ^base.Promise(base.Js_Value) {
			base.promise_resolve((^base.Promise(platform.Confirm_Result))(data), choice)
			return nil
		}
		buttons := [?]platform.Prompt_Button {
			{label = "&&Save" if len(names) == 1 else "&&Save All", data = result, run = proc(data: rawptr, _: platform.Checkbox_Result) -> ^base.Promise(base.Js_Value) {return choose(data, .Save)}},
			{label = "Do&&n't Save", data = result, run = proc(data: rawptr, _: platform.Checkbox_Result) -> ^base.Promise(base.Js_Value) {return choose(data, .Dont_Save)}},
		}
		cancel_button_1 := platform.Prompt_Button{data = result, run = proc(data: rawptr, _: platform.Checkbox_Result) -> ^base.Promise(base.Js_Value) {return choose(data, .Cancel)}}
		p := d.service.prompt(d, {type = .Warning, message = message, detail = detail, buttons = buttons[:], cancel_button = cancel_button_1})
		defer base.promise_release(p)
		_ = sh_finally(p, base.promise_retain(result), proc(data: rawptr) {
			base.promise_resolve((^base.Promise(platform.Confirm_Result))(data), platform.Confirm_Result.Cancel) // closed otherwise
		}, proc(data: rawptr) {base.promise_release((^base.Promise(platform.Confirm_Result))(data))})
		return result
	}
}

@(private = "file")
file_filters :: proc(filters: []platform.File_Filter) -> []gfx.File_Filter {
	out := make([dynamic]gfx.File_Filter, context.temp_allocator)
	for f in filters do if !slice.contains(f.extensions, "*") do append(&out, gfx.File_Filter{name = f.name, extensions = f.extensions})
	return out[:]
}

@(private = "file")
save_dialog :: proc(d: ^Dialogs, o: platform.Save_Dialog_Options) -> ^base.Promise(Maybe(base.Uri)) {
	pick := sh_new(Pick)
	pick.d, pick.window = d, d.w.id
	pick.one = base.promise_create(Maybe(base.Uri), proc(value: Maybe(base.Uri)) {if uri, ok := value.?; ok do base.uri_destroy(uri, sh_heap())})
	p := base.promise_retain(pick.one)
	a := context.temp_allocator
	directory, name := "", ""
	if uri, ok := o.default_uri.?; ok {
		name = base.resources_basename(uri)
		directory = base.uri_fs_path(base.resources_dirname(uri, a), allocator = a)
	}
	label := o.save_label.with_mnemonic if o.save_label.with_mnemonic != "" else "Save"
	gfx.dialog_save(d.w.window, {
		title = o.title, button_label = base.mnemonic_button_label(label, a).without_mnemonic, directory = directory, file_name = name, filters = file_filters(o.filters),
	}, pick, proc(data: rawptr, paths: []string) {
		pick := (^Pick)(data)
		uri: Maybe(base.Uri)
		if len(paths) > 0 do uri = base.uri_file(paths[0], allocator = sh_heap())
		base.promise_resolve(pick.one, uri)
		base.promise_release(pick.one)
		free(pick, sh_heap())
	})
	return p
}

@(private = "file")
pick_and_open :: proc(d: ^Dialogs, o: platform.Pick_And_Open_Options, files, folders: bool, filters: []platform.File_Filter = nil, title := "") -> ^base.Promise(struct{}) {
	pick := sh_new(Pick)
	pick.d, pick.window, pick.options = d, d.w.id, o
	pick.options.default_uri = nil
	pick.opened = base.promise_create(struct{})
	p := base.promise_retain(pick.opened)
	directory := ""
	if uri, ok := o.default_uri.?; ok do directory = base.uri_fs_path(uri, allocator = context.temp_allocator)
	else if last, found := application_last_folder(d.w.app); found do directory = last
	gfx.dialog_open(d.w.window, {title = title if title != "" else "Open" if files else "Open Folder", files = files, directories = folders, multiple = files, directory = directory, filters = file_filters(filters)}, pick, proc(data: rawptr, paths: []string) {
		pick := (^Pick)(data)
		if len(paths) > 0 {
			request := make([]Open_Path, len(paths), context.temp_allocator)
			for path, i in paths do request[i].path = path
			application_open_paths(request, {window = pick.window, new_window = pick.options.force_new_window})
		}
		base.promise_resolve(pick.opened, struct{}{})
		base.promise_release(pick.opened)
		free(pick, sh_heap())
	})
	return p
}

@(private)
strings_trimmed_lines :: proc(text: string) -> []string {
	list := strings.split_lines(text, context.temp_allocator)
	out := make([dynamic]string, context.temp_allocator)
	for line in list do if trimmed := strings.trim_space(line); trimmed != "" do append(&out, trimmed)
	return out[:]
}
