// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/files/browser/fileActions.ts (deleteFiles; MIT)
// Deleting files and folders, after asking.
package wb_files

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:platform"
import wb "hc:workbench"

@(private = "file")
Deletion :: struct {
	window:         int,
	uris:           []base.Uri, // owned
	folders:        int, // how many of them are folders
	use_trash:      bool,
	skip_confirm:   bool,
	ignore_missing: bool,
	refs:           int,
}

@(private = "file")
deletion_release :: proc(data: rawptr) {
	d := (^Deletion)(data)
	d.refs -= 1
	if d.refs > 0 do return
	for uri in d.uris do base.uri_destroy(uri, heap())
	delete(d.uris, heap())
	free(d, heap())
}

// Asks and deletes. Folders of the window themselves are skipped.
@(private)
explorer_delete :: proc(e: ^Explorer, items: []^Explorer_Item, use_trash: bool) {
	uris := make([dynamic]base.Uri, heap())
	d := new(Deletion, heap())
	d.window, d.use_trash, d.refs = e.w.id, use_trash && wb.sh_bool(e.w, "files.enableTrash", true), 1
	defer deletion_release(d)
	is_readonly := false
	for item in items do if item.parent != nil {
		append(&uris, base.uri_clone(item.resource, heap()))
		if item.is_directory && !item.is_symbolic_link do d.folders += 1
		if item.readonly do is_readonly = true
		if !has_trash(e.w.services.files, item.resource) do d.use_trash = false
	}
	d.uris = uris[:]
	if len(d.uris) == 0 do return
	button := "&&Move to Trash" if d.use_trash else "&&Delete"

	// Changes that nobody saved
	dirty := dirty_files(d, e.w)
	if len(dirty) > 0 {
		message := "You are deleting files with unsaved changes. Do you want to continue?"
		if len(d.uris) == 1 {
			name := uri_name(d.uris[0])
			switch {
			case d.folders == 0: message = fmt.tprintf("You are deleting %s with unsaved changes. Do you want to continue?", name)
			case len(dirty) == 1: message = fmt.tprintf("You are deleting a folder %s with unsaved changes in 1 file. Do you want to continue?", name)
			case: message = fmt.tprintf("You are deleting a folder %s with unsaved changes in %d files. Do you want to continue?", name, len(dirty))
			}
		}
		ask(d, e.w, {type = .Warning, message = message, detail = "Your changes will be lost if you don't save them."}, button, proc(d: ^Deletion, w: ^wb.Workbench) {
			d.skip_confirm = true
			confirm(d, w)
		})
		return
	}
	if is_readonly {
		message := "You are deleting files that are configured to be read-only. Do you want to continue?"
		if len(d.uris) == 1 do message = fmt.tprintf("You are deleting %s, which is configured to be read-only. Do you want to continue?", uri_name(d.uris[0]))
		ask(d, e.w, {type = .Warning, message = message}, "Continue", confirm)
		return
	}
	confirm(d, e.w)
}

@(private = "file")
dirty_files :: proc(d: ^Deletion, w: ^wb.Workbench) -> []^wb.Text_File {
	out := make([dynamic]^wb.Text_File, temp())
	s := wb.editors_of(w)
	if s == nil || s.files == nil do return nil
	for f in s.files.list do if f.dirty do for uri in d.uris do if uri_is_inside(f.resource, uri) {
		append(&out, f)
		break
	}
	return out[:]
}

@(private = "file")
Asked :: struct {
	d:    ^Deletion,
	then: proc(d: ^Deletion, w: ^wb.Workbench),
}

@(private = "file")
ask :: proc(d: ^Deletion, w: ^wb.Workbench, options: platform.Base_Dialog_Options, button: string, then: proc(d: ^Deletion, w: ^wb.Workbench)) {
	d.refs += 1
	p := w.services.dialog.confirm(w.services.dialog.data, {base_options = options, primary_button = button})
	defer base.promise_release(p)
	_ = wb.sh_then(p, new_clone(Asked{d, then}, heap()), proc(data: rawptr, r: platform.Confirmation_Result, err: base.Error) {
		a := (^Asked)(data)
		w := wb.application_get_window(a.d.window)
		if w == nil do return
		if err != nil do wb.sh_report(w, err)
		if err != nil || !r.confirmed do return
		if r.checkbox_checked.? or_else false do wb.setting_update(w, "explorer.confirmDelete", false)
		a.then(a.d, w)
	}, proc(data: rawptr) {
		deletion_release((^Asked)(data).d)
		free(data, heap())
	})
}

@(private = "file")
question :: proc(d: ^Deletion, verb: string) -> string {
	n := len(d.uris)
	if n == 1 {
		if d.folders == 1 do return fmt.tprintf("Are you sure you want to %s '%s' and its contents?", verb, uri_name(d.uris[0]))
		return fmt.tprintf("Are you sure you want to %s '%s'?", verb, uri_name(d.uris[0]))
	}
	what := "files"
	if d.folders == n do what = "directories and their contents"
	else if d.folders > 0 do what = "files/directories and their contents"
	return fmt.tprintf("Are you sure you want to %s the following %d %s?", verb, n, what)
}

// The names, when there are several, then `text`.
@(private = "file")
detail_of :: proc(d: ^Deletion, text: string) -> string {
	if len(d.uris) == 1 do return text
	names := make([]string, len(d.uris), temp())
	for uri, i in d.uris do names[i] = uri_name(uri)
	return strings.concatenate({platform.get_file_names_message(names, temp()), "\n", text}, temp())
}

@(private = "file")
confirm :: proc(d: ^Deletion, w: ^wb.Workbench) {
	if d.use_trash {
		if d.skip_confirm || !wb.sh_bool(w, "explorer.confirmDelete", true) {
			run(d, w)
			return
		}
		many := len(d.uris) > 1
		ask(d, w, {
			type = .Question, message = question(d, "delete"),
			detail = detail_of(d, "You can restore these files from the Trash." if many else "You can restore this file from the Trash."),
			checkbox = platform.Dialog_Checkbox{label = "Do not ask me again"},
		}, "&&Move to Trash", run)
		return
	}
	// What does not go to the Trash is always asked about, except after the question about unsaved changes
	if d.skip_confirm {
		run(d, w)
		return
	}
	undoable, _ := file_operations_undoable(w, true)
	ask(d, w, {
		type = .Warning, message = question(d, "permanently delete"),
		detail = detail_of(d, "You can restore this file using the Undo command." if undoable && d.folders == 0 && len(d.uris) == 1 else "This action is irreversible!"),
	}, "&&Delete", run)
}

@(private = "file")
run :: proc(d: ^Deletion, w: ^wb.Workbench) {
	f := files_of(w)
	if f == nil do return
	// Documents that close must not ask about their changes
	for file in dirty_files(d, w) do wb.text_file_soft_revert(file)
	steps := make([]File_Step, len(d.uris), temp())
	for uri, i in d.uris do steps[i] = {kind = .Delete, uri = uri, use_trash = d.use_trash, ignore_missing = d.ignore_missing}
	undoable, confirm_undo := file_operations_undoable(w, false)
	label := fmt.tprintf("Delete %d files", len(d.uris))
	if len(d.uris) == 1 do label = fmt.tprintf("Delete %s", uri_name(d.uris[0]))
	d.refs += 1
	p := file_operations_run(f.operations, steps, {label = label, code = "undoredo.bulkDelete" if len(d.uris) > 1 else "undoredo.delete", undoable = undoable, confirm = confirm_undo})
	defer base.promise_release(p)
	_ = wb.sh_then(p, d, proc(data: rawptr, _: File_Operation_Outcome, err: base.Error) {
		d := (^Deletion)(data)
		w := wb.application_get_window(d.window)
		if w == nil || err == nil || base.is_cancellation_error(err) do return
		// The first of the files may be gone already
		d.ignore_missing = true
		message := (err.? or_else {}).message
		if d.use_trash {
			// This one is asked again even when the user does not want to be asked
			ask(d, w, {
				type = .Warning, message = "Failed to delete using the Trash. Do you want to permanently delete instead?",
				detail = strings.concatenate({message, "\n\nThis action is irreversible!"}, temp()),
			}, "&&Delete Permanently", proc(d: ^Deletion, w: ^wb.Workbench) {
				d.use_trash = false
				run(d, w)
			})
			return
		}
		ask(d, w, {type = .Error, message = message}, "&&Retry", run)
	}, deletion_release)
}
