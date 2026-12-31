// The open text documents of a window: files, untitled documents and read-only documents of other schemes. Behaviour follows
// vscode/src/vs/workbench/services/{textfile,workingCopy,untitled} (MIT).
//
// Rules that keep the user's text safe:
//  - A save names the state of the file that the text is based on (File_Stamp) and fails when the disk has another one.
//  - A failed save leaves the document dirty and tells why. Documents are clean only when their exact version is on the disk.
//  - Bytes that are not valid text make a document read-only until the user agrees to lose them.
//  - Dirty documents have a backup, written shortly after each change and once more before the window closes.
//  - Text models are destroyed from the event loop, never inside of an event.
package workbench

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:unicode"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

Text_File_Kind :: enum u8 {
	File, // on the disk
	Untitled, // not saved yet
	Virtual, // from a content provider, read-only
}

Text_File_Resolve_Options :: struct {
	encoding:      Maybe(ec.Text_File_Encoding), // decode the file with it instead of guessing
	force_reload:  bool, // read the disk again, also when already open
	accept_binary: bool,
	accept_large:  bool,
}

Text_File_Save_Event :: struct {
	file:   ^Text_File,
	reason: Editor_Save_Reason,
}

// One open document. References are counted: text_file_acquire and text_file_release. A dirty document keeps itself open.
Text_File :: struct {
	files:              ^Text_Files,
	kind:               Text_File_Kind,
	resource:           base.Uri, // owned
	key:                string, // owned
	path:               string, // owned; files only
	refs:               int,
	model:              ^ec.Text_Model, // nil until resolved
	dirty:              bool,
	orphaned:           bool, // deleted on the disk
	in_conflict:        bool, // the disk has something newer
	in_error:           bool, // the last save failed
	has_invalid_bytes:  bool, // see allow_invalid
	allow_invalid:      bool, // the user agreed that saving replaces those bytes
	is_writable:        bool, // the permissions of the file
	session_readonly:   Maybe(bool), // the choice of the user for this session
	associated_path:    bool, // an untitled document that will be saved to its path
	language_is_explicit: bool,
	load_error:         Text_File_Error_Kind, // of the last resolve
	encoding:           ec.Text_File_Encoding,
	accept_binary:      bool, // the user wants to see it anyway
	accept_large:       bool,
	for_edit:           bool, // open only for a workspace edit, as plain text; see text_file_end_edit

	// The rest is private.
	initial_text:       []u16, // of an untitled document, until it has a model
	initial_language:   string,
	stamp:              File_Stamp, // what the text is based on
	saved_version:      int, // alternative version id; -1 = none
	saved_encoding:     ec.Text_File_Encoding,
	resolving:          ^base.Promise(^Text_File),
	pending_options:    Text_File_Resolve_Options,
	save:               ^Save_Operation,
	next_save:          ^Save_Operation,
	applying:           bool, // our own change of the text
	checking:           bool, // looks at the disk
	check_again:        bool,
	backup:             Backup_State,
	auto_save_timer:    base.Timer,
	label:              string, // owned; the first line of an untitled document
	watch:              base.Disposable,
	on_content:         base.Disposable,
	on_language:        base.Disposable,
	on_dispose:         base.Disposable,
	destroying:         bool,
	destroy_timer:      base.Timer,
	detached:           bool, // the window has gone; only a save or backup that still runs keeps the document
	last_version:       int, // of the text when that happened
	last_backup:        ^Backup_Job, // of that text, waits until the running job has ended
}

@(private)
Backup_State :: struct {
	path:         string, // owned; "" until there is one
	exists:       bool,
	version:      int, // alternative version id in the backup; -1 = none
	busy:         bool, // a job writes it
	discard:      bool, // delete it when the job has ended
	failed:       bool,
	timer:        base.Timer,
}

// Runs before a document is written: formatting and the like. Edits go to the model with its undo stack.
Save_Participant :: struct {
	id:          string,
	order:       int,
	data:        rawptr,
	participate: proc(data: rawptr, w: ^Workbench, file: ^Text_File, reason: Editor_Save_Reason) -> ^base.Promise(struct{}), // nil = done
}

// The text of read-only documents, for example "git:" uris.
Text_Content_Provider :: struct {
	data:    rawptr,
	provide: proc(data: rawptr, w: ^Workbench, resource: base.Uri) -> ^base.Promise(string16), // borrowed from the promise
}

@(private = "file")
Provider_Entry :: struct {
	id:       u64,
	scheme:   string,
	provider: Text_Content_Provider,
}

@(private = "file")
Participant_Entry :: struct {
	id:          u64,
	participant: Save_Participant,
}

Text_Files :: struct {
	w:                      ^Workbench,
	list:                   [dynamic]^Text_File,
	by_key:                 map[string]^Text_File,
	participants:           [dynamic]Participant_Entry,
	providers:              [dynamic]Provider_Entry,
	last_id:                u64,
	alive:                  int, // the documents that exist, also after shutting down
	backup_folder:          string, // owned
	old_backups:            map[string]string, // from the last session: key of the document -> path; both owned
	flushes:                [dynamic]^base.Promise(bool), // waiting for all backups
	on_did_resolve:         base.Emitter(^Text_File), // has a model now, or a new text from the disk
	on_did_change_dirty:    base.Emitter(^Text_File),
	on_did_change_state:    base.Emitter(^Text_File), // orphaned, conflict, read-only, encoding, label
	on_did_save:            base.Emitter(Text_File_Save_Event),
	on_will_destroy:        base.Emitter(^Text_File),
	// Saved under another name: {from, to}. Fired before the old document reverts.
	on_did_save_as:         base.Emitter([2]base.Uri),
	store:                  base.Disposable_Store,
	shutting_down:          bool,
}

// ---------------------------------------------------------------------------------------------------------------------
// The collection

text_files_create :: proc(w: ^Workbench, backup_folder: string) -> ^Text_Files {
	s := new(Text_Files, wb_heap())
	s.w = w
	h := wb_heap()
	s.list.allocator, s.by_key.allocator, s.participants.allocator, s.providers.allocator = h, h, h, h
	s.old_backups.allocator, s.flushes.allocator, s.store.items.allocator = h, h, h
	s.backup_folder = strings.clone(backup_folder, h)
	base.store_add(&s.store, base.subscribe(&w.services.files.on_did_files_change, s, on_files_change))
	base.store_add(&s.store, base.subscribe(&w.on_did_change_focus, s, proc(data: rawptr, focused: bool) {
		s := cast(^Text_Files)data
		if focused do for f in s.list do check_disk(f)
		if focused do return
		for f in snapshot_of(s) do if mode := auto_save_mode(f); mode == .On_Focus_Change || mode == .On_Window_Change do auto_save(f, .Window_Change)
	}))
	base.store_add(&s.store, base.subscribe(&w.services.configuration.on_did_change_configuration, s, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		s := cast(^Text_Files)data
		if sh_affects(e, "files.readonlyInclude", "files.readonlyExclude", "files.readonlyFromPermissions") {
			for f in snapshot_of(s) do base.fire(&s.on_did_change_state, f)
		}
		if sh_affects(e, "files.autoSave", "files.autoSaveDelay") do for f in snapshot_of(s) do if f.dirty do schedule_auto_save(f)
	}))
	return s
}

// At the end of the window, after the editors let go of all models. Backups must have been flushed before.
text_files_destroy :: proc(s: ^Text_Files) {
	// Usually they are written already. Not when the system ends the application without asking
	for f in s.list {
		if !f.dirty || f.model == nil || f.backup.discard || backup_is_current(f) do continue
		j := backup_job_create(f)
		if f.backup.busy { // with an older text, which must not come last
			f.last_backup = j
			continue
		}
		// Now, because the folder can move once the window has gone
		f.backup.busy = true
		backup_job_run(j)
		backup_job_end(j)
		if f.backup.failed do report_failure(f, base.error_format(.Error, "The changes in '%s' could not be backed up", text_file_name(f), allocator = context.temp_allocator))
	}
	s.shutting_down = true
	base.store_destroy(&s.store)
	for p in s.flushes {
		base.promise_resolve(p, false)
		base.promise_release(p)
	}
	clear(&s.flushes)
	for len(s.list) > 0 do destroy_now(s.list[len(s.list) - 1])
	delete(s.list)
	delete(s.by_key)
	delete(s.participants)
	delete(s.providers)
	for key, path in s.old_backups {
		delete(key, wb_heap())
		delete(path, wb_heap())
	}
	delete(s.old_backups)
	delete(s.flushes)
	delete(s.backup_folder, wb_heap())
	base.emitter_destroy(&s.on_did_resolve)
	base.emitter_destroy(&s.on_did_change_dirty)
	base.emitter_destroy(&s.on_did_change_state)
	base.emitter_destroy(&s.on_did_save)
	base.emitter_destroy(&s.on_will_destroy)
	base.emitter_destroy(&s.on_did_save_as) // firing them has no effect from now on
	s.w = nil
	collection_free(s)
}

// Saves that still run need the documents, and those need the collection.
@(private = "file")
collection_free :: proc(s: ^Text_Files) {
	if s.shutting_down && s.w == nil && s.alive == 0 do free(s, wb_heap())
}

@(private = "file")
snapshot_of :: proc(s: ^Text_Files) -> []^Text_File {
	out := make([]^Text_File, len(s.list), context.temp_allocator)
	copy(out, s.list[:])
	return out
}

@(private = "file")
key_of :: proc(s: ^Text_Files, resource: base.Uri, allocator: runtime.Allocator) -> string {
	return base.ext_uri_get_comparison_key(s.w.services.uri_identity.ext_uri, resource, true, allocator)
}

// Borrowed; nil when the document is not open.
text_files_get :: proc(s: ^Text_Files, resource: base.Uri) -> ^Text_File {
	return s.by_key[key_of(s, resource, context.temp_allocator)] or_else nil
}

text_files_get_by_model :: proc(s: ^Text_Files, model: ^ec.Text_Model) -> ^Text_File {
	if model != nil do for f in s.list do if f.model == model do return f
	return nil
}

text_files_dirty_count :: proc(s: ^Text_Files) -> (count: int) {
	for f in s.list do if f.dirty do count += 1
	return
}

text_files_register_save_participant :: proc(s: ^Text_Files, participant: Save_Participant) -> base.Disposable {
	s.last_id += 1
	index := len(s.participants)
	for p, i in s.participants do if p.participant.order > participant.order {
		index = i
		break
	}
	inject_at(&s.participants, index, Participant_Entry{s.last_id, participant})
	return {s, s.last_id, proc(data: rawptr, id: u64) {
		s := cast(^Text_Files)data
		for p, i in s.participants do if p.id == id {
			ordered_remove(&s.participants, i)
			return
		}
	}}
}

// The scheme must live as long as the registration.
text_files_register_content_provider :: proc(s: ^Text_Files, scheme: string, provider: Text_Content_Provider) -> base.Disposable {
	s.last_id += 1
	append(&s.providers, Provider_Entry{s.last_id, scheme, provider})
	return {s, s.last_id, proc(data: rawptr, id: u64) {
		s := cast(^Text_Files)data
		for p, i in s.providers do if p.id == id {
			ordered_remove(&s.providers, i)
			return
		}
	}}
}

@(private = "file")
find_provider :: proc(s: ^Text_Files, scheme: string) -> Maybe(Text_Content_Provider) {
	#reverse for p in s.providers do if p.scheme == scheme do return p.provider
	return nil
}

text_files_can_open :: proc(s: ^Text_Files, resource: base.Uri) -> bool {
	return resource.scheme == base.SCHEMAS_FILE || resource.scheme == base.SCHEMAS_UNTITLED || find_provider(s, resource.scheme) != nil
}

// The open document or a new one that is not resolved yet. The caller gives the reference back with text_file_release.
text_file_acquire :: proc(s: ^Text_Files, resource: base.Uri) -> ^Text_File {
	if f := text_files_get(s, resource); f != nil do return text_file_retain(f)
	kind := Text_File_Kind.Virtual
	switch resource.scheme {
	case base.SCHEMAS_FILE: kind = .File
	case base.SCHEMAS_UNTITLED: kind = .Untitled
	}
	f := new(Text_File, wb_heap())
	f^ = {files = s, kind = kind, refs = 1, saved_version = -1, is_writable = true}
	f.backup.version = -1
	f.resource = base.uri_clone(resource, wb_heap())
	f.key = key_of(s, resource, wb_heap())
	if kind == .File do f.path = base.uri_fs_path(resource, wb_heap())
	append(&s.list, f)
	s.alive += 1
	s.by_key[f.key] = f
	return f
}

// A new untitled document. With `associated` it is saved to that path without a question.
text_file_create_untitled :: proc(s: ^Text_Files, contents := "", language_id := "", encoding := "", associated: Maybe(base.Uri) = nil) -> ^Text_File {
	resource: base.Uri
	if a, ok := associated.?; ok {
		resource = a
		resource.scheme = base.SCHEMAS_UNTITLED
	} else {
		for n := 1;; n += 1 {
			resource = {scheme = base.SCHEMAS_UNTITLED, path = fmt.tprintf("Untitled-%d", n)}
			if text_files_get(s, resource) == nil && key_of(s, resource, context.temp_allocator) not_in s.old_backups do break
		}
	}
	if f := text_files_get(s, resource); f != nil do return text_file_retain(f)
	f := text_file_acquire(s, resource)
	f.associated_path = associated != nil
	f.initial_text = base.text_units(base.string_to_utf16(contents, wb_heap()))
	f.initial_language = strings.clone(language_id, wb_heap())
	f.encoding = ec.text_file_encoding_from_id(encoding) or_else default_encoding(f)
	f.saved_encoding = f.encoding
	return f
}

@(private = "file")
default_encoding :: proc(f: ^Text_File) -> ec.Text_File_Encoding {
	id := text_file_setting_string(f, "files.encoding", "utf8")
	return ec.text_file_encoding_from_id(id) or_else .Utf8
}

text_file_retain :: proc(f: ^Text_File) -> ^Text_File {
	f.refs += 1
	return f
}

// Somebody wants to see the document, which was open only for a workspace edit: it gets its language.
@(private)
text_file_end_edit :: proc(f: ^Text_File) {
	if !f.for_edit do return
	f.for_edit, f.language_is_explicit = false, false
	text_file_set_initial_language(f, "")
	if f.model == nil do return
	id := ec.language_service_guess_language_id_by_filepath_or_first_line(f.files.w.editor_services.languages, f.resource, ec.text_model_get_line_content(f.model, 1))
	if id != "" do ec.text_model_set_language(f.model, id)
}

text_file_release :: proc(f: ^Text_File) {
	if f == nil do return
	f.refs -= 1
	if f.refs > 0 do return
	if f.detached {
		document_free(f)
		return
	}
	if f.destroying || f.files.shutting_down do return
	f.destroying = true
	f.destroy_timer = base.set_timeout(0, f, destroy_when_idle)
}

@(private = "file")
destroy_when_idle :: proc(data: rawptr) {
	f := cast(^Text_File)data
	f.destroy_timer = 0
	if f.refs > 0 { // somebody opened it again
		f.destroying = false
		return
	}
	if f.model != nil && ec.text_model_is_attached_to_editor(f.model) {
		f.destroy_timer = base.set_timeout(50, f, destroy_when_idle)
		return
	}
	destroy_now(f)
}

@(private = "file")
destroy_now :: proc(f: ^Text_File) {
	s := f.files
	if f.model != nil do f.last_version = ec.text_model_get_alternative_version_id(f.model)
	if op := f.save; op != nil && op.running != nil {
		// The window goes while a formatter or a language server still works: write the text as it is
		base.dispose(&op.waiting)
		base.clear_timeout(op.timer)
		op.timer = 0
		running := op.running
		op.running = nil
		base.promise_cancel(running)
		base.promise_release(running)
		save_write(op)
	}
	base.fire(&s.on_will_destroy, f)
	for other, i in s.list do if other == f {
		ordered_remove(&s.list, i)
		break
	}
	delete_key(&s.by_key, f.key)
	base.clear_timeout(f.auto_save_timer)
	base.clear_timeout(f.backup.timer)
	base.clear_timeout(f.destroy_timer)
	f.auto_save_timer, f.backup.timer, f.destroy_timer = 0, 0, 0
	base.dispose(&f.watch)
	base.dispose(&f.on_content)
	base.dispose(&f.on_language)
	base.dispose(&f.on_dispose)
	if f.model != nil && !ec.text_model_is_disposed(f.model) do ec.text_model_destroy(f.model)
	f.model = nil
	if p := f.resolving; p != nil {
		f.resolving = nil
		base.promise_reject(p, base.cancellation_error())
		base.promise_release(p)
	}
	f.detached = true
	if f.dirty do f.refs -= 1 // see text_file_update_dirty
	if f.refs <= 0 do document_free(f) // otherwise the last reference does
}

@(private = "file")
document_free :: proc(f: ^Text_File) {
	s := f.files
	h := wb_heap()
	base.uri_destroy(f.resource, h)
	delete(f.key, h)
	delete(f.path, h)
	delete(f.label, h)
	delete(f.initial_text, h)
	delete(f.initial_language, h)
	delete(f.backup.path, h)
	free(f, h)
	s.alive -= 1
	collection_free(s)
}

// All of the text is on the disk although the window has gone.
@(private = "file")
detached_saved :: proc(f: ^Text_File) {
	f.dirty = false // its reference was given back before
	discard_backup(f)
}

@(private = "file")
report_unsaved :: proc(f: ^Text_File, name, reason: string) {
	hint := " Your changes are in a backup and come back when the folder is opened again." if f.backup.exists && !f.backup.failed else ""
	report_failure(f, base.error_format(.Error, "Failed to save '%s': %s%s", name, reason, hint, allocator = context.temp_allocator))
}

// Tells the user about a failure of a document, in another window when its own has gone.
@(private = "file")
report_failure :: proc(f: ^Text_File, err: base.Error) {
	w := f.files.w
	if w == nil || f.files.shutting_down do w = application_active_window()
	if w != nil && !w.closing do sh_report(w, err)
	else do fmt.eprintln(base.get_error_message(err)) // the application ends; the text is in the backup
}

// ---------------------------------------------------------------------------------------------------------------------
// Settings and state

@(private)
text_file_overrides :: proc(f: ^Text_File) -> platform.Configuration_Overrides {
	return {resource = f.resource, override_identifier = ec.text_model_get_language_id(f.model) if f.model != nil else ""}
}
@(private)
text_file_setting_bool :: proc(f: ^Text_File, key: string, default := false) -> bool {
	return platform.configuration_service_get_bool(f.files.w.services.configuration, key, default, text_file_overrides(f))
}
@(private)
text_file_setting_string :: proc(f: ^Text_File, key: string, default := "") -> string {
	return platform.configuration_service_get_string(f.files.w.services.configuration, key, default, text_file_overrides(f))
}
@(private)
text_file_setting_number :: proc(f: ^Text_File, key: string, default: f64 = 0) -> f64 {
	return platform.configuration_service_get_number(f.files.w.services.configuration, key, default, text_file_overrides(f))
}

// The name for tabs and messages. Borrowed for a moment only.
text_file_name :: proc(f: ^Text_File) -> string {
	if f.kind == .Untitled && !f.associated_path && f.label != "" do return f.label
	return base.resources_basename(f.resource)
}

text_file_is_readonly :: proc(f: ^Text_File) -> bool {
	if f.kind == .Virtual do return true
	if f.has_invalid_bytes && !f.allow_invalid do return true
	if choice, ok := f.session_readonly.?; ok do return choice
	if f.kind != .File do return false
	if text_file_setting_bool(f, "files.readonlyFromPermissions") && !f.is_writable do return true
	return matches_globs(f, "files.readonlyInclude") && !matches_globs(f, "files.readonlyExclude")
}

// A setting like {"**/node_modules/**": true}.
@(private = "file")
matches_globs :: proc(f: ^Text_File, key: string) -> bool {
	value := platform.configuration_service_get_value(f.files.w.services.configuration, key, {resource = f.resource})
	object, ok := value.(^base.Js_Object)
	if !ok do return false
	cursor: base.Js_Map_Cursor
	for pattern, on in base.js_map_next(&object.props, &cursor) {
		if (on.(bool) or_else false) && base.glob_match(pattern, f.path) do return true
	}
	return false
}

// Why it is read-only, for the message when somebody types. "" = it is not.
text_file_readonly_reason :: proc(f: ^Text_File) -> string {
	if !text_file_is_readonly(f) do return ""
	switch {
	case f.kind == .Virtual: return "Cannot edit in read-only editor"
	case f.has_invalid_bytes && !f.allow_invalid: return "The file contains bytes that are not valid text. Editing and saving would replace them."
	case f.session_readonly != nil: return "Editor is read-only for this session. Use the command 'Set Active Editor Writeable in Session' to change this."
	}
	return "Editor is read-only because of settings or the permissions of the file."
}

text_file_set_session_readonly :: proc(f: ^Text_File, readonly: Maybe(bool)) {
	f.session_readonly = readonly
	base.fire(&f.files.on_did_change_state, f)
}

@(private)
text_file_update_dirty :: proc(f: ^Text_File) {
	if f.model == nil do return
	dirty: bool
	switch f.kind {
	case .Virtual:
	case .Untitled:
		dirty = f.associated_path || ec.text_model_get_value_length(f.model) > 0
		if f.saved_version == ec.text_model_get_alternative_version_id(f.model) do dirty = false // reverted
	case .File: dirty = f.saved_version != ec.text_model_get_alternative_version_id(f.model) || f.encoding != f.saved_encoding
	}
	if !dirty {
		f.in_conflict, f.in_error = false, false
		if f.backup.exists || f.backup.busy do discard_backup(f)
	}
	if dirty == f.dirty do return
	f.dirty = dirty
	if dirty do f.refs += 1
	base.fire(&f.files.on_did_change_dirty, f)
	if !dirty do text_file_release(f)
}

@(private = "file")
update_label :: proc(f: ^Text_File) {
	if f.kind != .Untitled || f.associated_path do return
	line := ec.text_model_get_line_content(f.model, 1)
	line = line[:min(len(line), 60)]
	text := strings.trim_space(base.utf16_to_string(line, context.temp_allocator))
	label := ""
	for r in text do if unicode.is_letter(r) || unicode.is_digit(r) {
		label = text
		break
	}
	count := 0
	for _, i in label {
		if count == 40 {
			label = label[:i]
			break
		}
		count += 1
	}
	if label == f.label do return
	sh_assign(&f.label, label)
	base.fire(&f.files.on_did_change_state, f)
}

// ---------------------------------------------------------------------------------------------------------------------
// Opening

// Gives the document its model. Rejects with the reason in text_file.load_error; the error's code is its name ("Not_Found", ...).
// The value is borrowed: keep the reference to the document.
text_file_resolve :: proc(f: ^Text_File, options := Text_File_Resolve_Options{}) -> ^base.Promise(^Text_File) {
	if f.resolving != nil do return base.promise_retain(f.resolving)
	if f.model != nil && (!options.force_reload || f.kind != .File) do return base.promise_resolved(f)
	f.load_error = .None
	f.pending_options = options
	if options.accept_binary do f.accept_binary = true
	if options.accept_large do f.accept_large = true
	f.resolving = base.promise_create(^Text_File)
	result := base.promise_retain(f.resolving)
	s := f.files
	if path, ok := s.old_backups[f.key]; ok && f.model == nil {
		load_backup(f, path)
		return result
	}
	switch f.kind {
	case .Untitled: open_untitled(f)
	case .Virtual: open_virtual(f)
	case .File: read_from_disk(f, options)
	}
	return result
}

@(private = "file")
finish_resolve :: proc(f: ^Text_File, kind: Text_File_Error_Kind = .None, message := "") {
	p := f.resolving
	f.resolving = nil
	f.load_error = kind
	if kind == .None {
		base.fire(&f.files.on_did_resolve, f)
		if p != nil do base.promise_resolve(p, f)
	} else if p != nil {
		base.promise_reject(p, base.error_create(message, code = fmt.tprint(kind)))
	}
	if p != nil do base.promise_release(p)
}

@(private = "file")
attach_model :: proc(f: ^Text_File, source: ec.Text_Model_Source, language := "") {
	services := &f.files.w.editor_services
	selection: ec.Language_Id_Or_Selection
	if language != "" {
		selection = ec.language_service_create_by_id(services.languages, language, wb_heap())
	} else {
		first_line: string16
		if factory, ok := source.(^ec.Piece_Tree_Text_Buffer_Factory); ok do first_line = ec.piece_tree_text_buffer_factory_get_first_line_text(factory, 1000)
		else if text, is_text := source.(string16); is_text {
			end := 0
			for end < min(len(text), 1000) && base.text_units(text)[end] != '\n' && base.text_units(text)[end] != '\r' do end += 1
			first_line = text[:end]
		}
		if f.kind == .Untitled && !f.associated_path {
			id := text_file_setting_string(f, "files.defaultLanguage")
			selection = ec.language_service_create_by_id(services.languages, id if id != "" else ec.PLAINTEXT_LANGUAGE_ID, wb_heap())
		} else {
			resource := f.resource
			if f.kind == .Untitled do resource.scheme = base.SCHEMAS_FILE
			selection = ec.language_service_create_by_filepath_or_first_line(services.languages, resource, first_line, wb_heap())
		}
	}
	f.language_is_explicit = language != ""
	f.applying = true
	f.model = ec.model_service_create_model(services.models, source, selection, f.resource)
	f.applying = false
	f.on_content = base.subscribe(&f.model.on_did_change_content, f, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
		content_changed(cast(^Text_File)data)
	})
	f.on_language = base.subscribe(&f.model.on_did_change_language, f, proc(data: rawptr, _: ec.Model_Language_Changed_Event) {
		f := cast(^Text_File)data
		if f.dirty do schedule_backup(f)
		base.fire(&f.files.on_did_change_state, f)
	})
	f.on_dispose = base.subscribe(&f.model.on_will_dispose, f, proc(data: rawptr, _: struct{}) {
		// Only when the model service goes away before us
		f := cast(^Text_File)data
		f.model = nil
	})
	if f.kind == .File do f.watch = platform.file_service_watch(f.files.w.services.files, f.resource)
}

@(private = "file")
content_changed :: proc(f: ^Text_File) {
	if f.applying || f.model == nil do return
	update_label(f)
	text_file_update_dirty(f)
	if !f.dirty do return
	schedule_backup(f)
	schedule_auto_save(f)
}

@(private = "file")
open_untitled :: proc(f: ^Text_File) {
	attach_model(f, string16(f.initial_text), f.initial_language)
	delete(f.initial_text, wb_heap())
	f.initial_text = nil
	if eol, ok := eol_setting(f).?; ok && ec.text_model_get_line_count(f.model) == 1 do ec.text_model_set_eol(f.model, eol)
	update_label(f)
	text_file_update_dirty(f)
	if f.dirty do schedule_backup(f)
	finish_resolve(f)
}

@(private = "file")
eol_setting :: proc(f: ^Text_File) -> Maybe(ec.End_Of_Line_Sequence) {
	switch text_file_setting_string(f, "files.eol", "auto") {
	case "\n": return .LF
	case "\r\n": return .CRLF
	}
	return nil
}

@(private = "file")
open_virtual :: proc(f: ^Text_File) {
	provider, ok := find_provider(f.files, f.resource.scheme).?
	promise: ^base.Promise(string16)
	if ok do promise = provider.provide(provider.data, f.files.w, f.resource)
	if promise == nil {
		finish_resolve(f, .Not_Found, fmt.tprintf("Unable to resolve '%s'", base.uri_to_string(f.resource, true, context.temp_allocator)))
		return
	}
	defer base.promise_release(promise)
	text_file_retain(f)
	_ = base.promise_then(promise, f, proc(data: rawptr, text: string16, err: base.Error) {
		f := cast(^Text_File)data
		defer text_file_release(f)
		if f.detached do return
		if err != nil {
			finish_resolve(f, .Other, base.get_error_message(err))
			return
		}
		if f.model == nil do attach_model(f, text, f.initial_language)
		f.saved_version = ec.text_model_get_alternative_version_id(f.model)
		finish_resolve(f)
	}, proc(data: rawptr) {
		f := cast(^Text_File)data
		if !f.detached do finish_resolve(f, .Other, "The document could not be provided.")
		text_file_release(f)
	})
}

// For content providers whose text changed: asks them again. Without effect when the document is not open.
text_files_refresh_virtual :: proc(s: ^Text_Files, resource: base.Uri) {
	f := text_files_get(s, resource)
	if f == nil || f.kind != .Virtual || f.model == nil do return
	provider, ok := find_provider(s, resource.scheme).?
	if !ok do return
	promise := provider.provide(provider.data, s.w, resource)
	if promise == nil do return
	defer base.promise_release(promise)
	_ = base.promise_then(promise, text_file_retain(f), proc(data: rawptr, text: string16, err: base.Error) {
		f := cast(^Text_File)data
		defer text_file_release(f)
		if err != nil || f.model == nil do return
		ec.model_service_update_model(f.files.w.editor_services.models, f.model, text)
		f.saved_version = ec.text_model_get_alternative_version_id(f.model)
	}, proc(data: rawptr) {text_file_release(cast(^Text_File)data)})
}

@(private = "file")
LARGE_FILE_DEFAULT_MB :: 1024

@(private = "file")
read_from_disk :: proc(f: ^Text_File, options: Text_File_Resolve_Options) {
	limit: i64
	if !f.accept_large do limit = i64(max(1, text_file_setting_number(f, "workbench.editorLargeFileConfirmation", LARGE_FILE_DEFAULT_MB))) * 1024 * 1024
	encoding := options.encoding
	if encoding == nil && f.model == nil {
		// The setting counts only when it says something else than the default, which is also what detection falls back to
		if e := default_encoding(f); e != .Utf8 && e != .Utf8_With_Bom do encoding = e
	} else if encoding == nil && f.model != nil {
		encoding = f.saved_encoding
	}
	text_file_retain(f)
	text_file_read({path = f.path, encoding = encoding, limit = limit, accept_binary = f.accept_binary, data = f, done = proc(data: rawptr, r: ^Text_File_Read) {
		f := cast(^Text_File)data
		defer text_file_release(f)
		if f.files.shutting_down do return
		if r.error.kind != .None {
			if r.error.kind == .Not_Found do set_orphaned(f, true)
			finish_resolve(f, r.error.kind, r.error.message)
			return
		}
		apply_read(f, r)
		finish_resolve(f)
	}})
}

// Takes the text of the disk; what was in the document stays on its undo stack.
@(private = "file")
apply_read :: proc(f: ^Text_File, r: ^Text_File_Read) {
	f.stamp, f.encoding, f.saved_encoding, f.is_writable = r.stamp, r.used_encoding, r.used_encoding, r.is_writable
	f.has_invalid_bytes, f.allow_invalid = r.has_invalid_bytes, false
	f.orphaned, f.in_conflict, f.in_error = false, false, false
	if f.model == nil {
		attach_model(f, &r.factory, f.initial_language)
	} else {
		f.applying = true
		ec.model_service_update_model(f.files.w.editor_services.models, f.model, &r.factory)
		f.applying = false
	}
	f.saved_version = ec.text_model_get_alternative_version_id(f.model)
	text_file_update_dirty(f)
	base.fire(&f.files.on_did_change_state, f)
}

// ---------------------------------------------------------------------------------------------------------------------
// Changes on the disk

@(private = "file")
set_orphaned :: proc(f: ^Text_File, orphaned: bool) {
	if f.orphaned == orphaned do return
	f.orphaned = orphaned
	base.fire(&f.files.on_did_change_state, f)
}

@(private = "file")
on_files_change :: proc(data: rawptr, e: ^platform.File_Changes_Event) {
	s := cast(^Text_Files)data
	for f in snapshot_of(s) do if f.kind == .File && platform.file_changes_event_contains(e, f.resource) do check_disk(f)
}

@(private = "file")
Disk_Check :: struct {
	file:     ^Text_File,
	path:     string,
	stamp:    File_Stamp,
	ok:       bool,
	writable: bool,
}

@(private = "file")
same_stamp :: proc(a, b: File_Stamp) -> bool {
	x, y := a, b
	x.digest, y.digest = 0, 0
	return x == y
}

// Compares the disk with what the document is based on. A clean document follows the disk, a dirty one gets into conflict.
@(private)
check_disk :: proc(f: ^Text_File) {
	if f.kind != .File || f.model == nil do return
	if f.checking || f.save != nil || f.resolving != nil {
		f.check_again = true
		return
	}
	f.checking, f.check_again = true, false
	c := new(Disk_Check, wb_heap())
	c.file, c.path = text_file_retain(f), strings.clone(f.path, wb_heap())
	base.job_run(c, proc(data: rawptr, _: ^base.Job) {
		c := cast(^Disk_Check)data
		c.stamp, c.ok = sys_stamp_at(c.path)
		c.writable = sys_is_writable(c.path)
	}, proc(data: rawptr, _: bool) {
		c := cast(^Disk_Check)data
		f := c.file
		defer {
			delete(c.path, wb_heap())
			free(c, wb_heap())
			text_file_release(f)
		}
		f.checking = false
		if f.files.shutting_down || f.model == nil do return
		if f.save != nil || !c.ok { // the save looks for itself, and calls us again
			f.check_again = f.save != nil
			return
		}
		if c.writable != f.is_writable && c.stamp.exists {
			f.is_writable = c.writable
			base.fire(&f.files.on_did_change_state, f)
		}
		set_orphaned(f, !c.stamp.exists)
		if c.stamp.exists && !same_stamp(c.stamp, f.stamp) do read_changes(f)
		else if f.check_again do check_disk(f)
	})
}

@(private = "file")
read_changes :: proc(f: ^Text_File) {
	f.checking = true
	text_file_retain(f)
	text_file_read({path = f.path, encoding = f.saved_encoding, accept_binary = true, data = f, done = proc(data: rawptr, r: ^Text_File_Read) {
		f := cast(^Text_File)data
		defer text_file_release(f)
		f.checking = false
		if f.files.shutting_down || f.model == nil do return
		if f.save != nil {
			f.check_again = true
			return
		}
		if r.error.kind == .None {
			if r.stamp.digest == f.stamp.digest && f.stamp.digest != 0 {
				f.stamp = r.stamp // touched, or written with the same bytes
			} else if !f.dirty {
				apply_read(f, r)
				base.fire(&f.files.on_did_resolve, f)
			} else if !f.in_conflict {
				f.in_conflict = true // the stamp stays: a save must fail until the user decides
				base.fire(&f.files.on_did_change_state, f)
			}
		}
		if f.check_again do check_disk(f)
	}})
}

// ---------------------------------------------------------------------------------------------------------------------
// Backups

@(private = "file")
HEX :: "%x"

@(private = "file")
backup_path_of :: proc(f: ^Text_File) -> string {
	if f.backup.path == "" {
		name := fmt.tprintf("%032x.hcbackup", digest_of_bytes(transmute([]u8)f.key))
		f.backup.path = strings.concatenate({f.files.backup_folder, "/", name}, wb_heap())
	}
	return f.backup.path
}

// What is needed to bring the document back. In the temp allocator.
@(private)
text_file_backup_header :: proc(f: ^Text_File) -> string {
	o := base.js_object_create(context.temp_allocator)
	text :: proc(o: ^base.Js_Object, key, value: string) {base.js_object_set(o, key, base.js_string(value, context.temp_allocator))}
	base.js_object_set(o, "version", 1)
	text(o, "resource", base.uri_to_string(f.resource, false, context.temp_allocator))
	text(o, "encoding", ec.TEXT_FILE_ENCODING_IDS[f.encoding])
	text(o, "savedEncoding", ec.TEXT_FILE_ENCODING_IDS[f.saved_encoding])
	text(o, "eol", "crlf" if ec.text_model_get_end_of_line_sequence(f.model) == .CRLF else "lf")
	if f.language_is_explicit || f.kind == .Untitled do text(o, "language", ec.text_model_get_language_id(f.model))
	if f.associated_path do base.js_object_set(o, "associated", true)
	if f.stamp.exists {
		text(o, "device", fmt.tprintf(HEX, f.stamp.device))
		text(o, "inode", fmt.tprintf(HEX, f.stamp.inode))
		text(o, "size", fmt.tprintf(HEX, f.stamp.size))
		text(o, "mtime", fmt.tprintf(HEX, f.stamp.mtime))
		text(o, "digest", fmt.tprintf(HEX, f.stamp.digest))
	}
	return base.js_value_stringify(o, false, context.temp_allocator)
}

@(private = "file")
schedule_backup :: proc(f: ^Text_File) {
	if f.kind == .Virtual || f.files.shutting_down do return
	f.backup.discard = false
	if f.backup.timer != 0 do return // do not let steady typing postpone it for ever
	delay := 1000.0 if ec.text_model_get_value_length(f.model) < 8_000_000 else 5000.0
	f.backup.timer = base.set_timeout(delay, f, proc(data: rawptr) {
		f := cast(^Text_File)data
		f.backup.timer = 0
		write_backup(f)
	})
}

@(private = "file")
backup_is_current :: proc(f: ^Text_File) -> bool {
	return f.backup.exists && f.backup.version == ec.text_model_get_alternative_version_id(f.model)
}

@(private = "file")
Backup_Job :: struct {
	file:         ^Text_File,
	path, header: string,
	snapshot:     ec.Text_Snapshot,
	version:      int,
	started:      bool,
	ok:           bool,
	error:        Text_File_Error,
}

@(private = "file")
write_backup :: proc(f: ^Text_File) {
	if f.model == nil || !f.dirty || f.backup.busy || backup_is_current(f) do return
	backup_job_start(backup_job_create(f))
}

@(private = "file")
backup_job_create :: proc(f: ^Text_File) -> ^Backup_Job {
	j := new(Backup_Job, wb_heap())
	j.file = text_file_retain(f)
	j.path = strings.clone(backup_path_of(f), wb_heap())
	j.header = strings.clone(text_file_backup_header(f), wb_heap())
	j.version = ec.text_model_get_alternative_version_id(f.model)
	j.snapshot = ec.text_model_create_snapshot(f.model, false, wb_heap())
	return j
}

@(private = "file")
backup_job_run :: proc(j: ^Backup_Job) {
	context.allocator = wb_heap()
	j.started = true
	j.ok = backup_write_now(j.path, j.header, j.snapshot, &j.error)
}

// Takes over the job, with its reference to the document.
@(private = "file")
backup_job_end :: proc(j: ^Backup_Job) {
	f := j.file
	f.backup.busy, f.backup.failed = false, !j.ok
	if j.ok do f.backup.exists, f.backup.version = true, j.version
	else do fmt.eprintln("Cannot write a backup:", j.error.message)
	if j.snapshot.destroy != nil do j.snapshot.destroy(j.snapshot.data)
	delete(j.path, wb_heap())
	delete(j.header, wb_heap())
	delete(j.error.message, wb_heap())
	free(j, wb_heap())
	text_file_release(f)
}

@(private = "file")
backup_job_start :: proc(j: ^Backup_Job) {
	j.file.backup.busy, j.file.backup.discard = true, false
	base.job_run(j, proc(data: rawptr, _: ^base.Job) {backup_job_run(cast(^Backup_Job)data)}, proc(data: rawptr, _: bool) {
		j := cast(^Backup_Job)data
		if !j.started do backup_job_run(j) // the application ends, which skips jobs that wait
		f := text_file_retain(j.file)
		backup_job_end(j)
		if f.detached {
			// The text cannot be asked any more. The backup counts when the document was dirty at the end
			last := f.last_backup
			f.last_backup = nil
			if last != nil {
				if !f.backup.discard && f.dirty {
					backup_job_run(last)
					backup_job_end(last)
				} else {
					last.started, last.ok = true, true // not needed any more
					backup_job_end(last)
				}
			}
			if f.backup.discard || !f.dirty do delete_backup(f)
			else if f.backup.failed do report_failure(f, base.error_format(.Error, "The changes in '%s' could not be backed up", text_file_name(f), allocator = context.temp_allocator))
			text_file_release(f)
			return
		}
		if f.backup.discard || !f.dirty do delete_backup(f)
		else if j_ok := f.backup.exists; j_ok && !backup_is_current(f) && f.backup.timer == 0 do schedule_backup(f)
		check_flushes(f.files)
		text_file_release(f)
	})
}

@(private = "file")
delete_backup :: proc(f: ^Text_File) {
	f.backup.exists, f.backup.version, f.backup.discard = false, -1, false
	sys_delete_file(backup_path_of(f))
}

@(private = "file")
discard_backup :: proc(f: ^Text_File) {
	base.clear_timeout(f.backup.timer)
	f.backup.timer = 0
	if f.backup.busy do f.backup.discard = true
	else do delete_backup(f)
}

// Writes everything that is not in a backup yet. Resolves with false when one could not be written.
text_files_backup_all :: proc(s: ^Text_Files) -> ^base.Promise(bool) {
	p := base.promise_create(bool)
	append(&s.flushes, base.promise_retain(p))
	for f in s.list do f.backup.failed = false
	check_flushes(s)
	return p
}

@(private = "file")
check_flushes :: proc(s: ^Text_Files) {
	if len(s.flushes) == 0 do return
	busy, failed := false, false
	for f in snapshot_of(s) {
		if f.save != nil do busy = true // closing waits for saves as well
		if !f.dirty || f.model == nil do continue
		if f.backup.failed do failed = true
		else if !f.backup.busy && !backup_is_current(f) do write_backup(f)
		if f.backup.busy do busy = true
	}
	if busy do return
	flushes := s.flushes
	s.flushes = {}
	s.flushes.allocator = wb_heap()
	for p in flushes {
		base.promise_resolve(p, !failed)
		base.promise_release(p)
	}
	delete(flushes)
}

// Finds what the last session left. Returns the documents, in the given allocator.
text_files_load_backups :: proc(s: ^Text_Files, allocator := context.allocator) -> []base.Uri {
	out := make([dynamic]base.Uri, allocator)
	for path in sys_list_files(s.backup_folder, ".hcbackup", context.temp_allocator) {
		header, ok := backup_read_header(path, context.temp_allocator)
		if !ok do continue // stays on the disk for the user
		object, is_object := base.json_parse(header, allocator = context.temp_allocator).(^base.Js_Object)
		if !is_object do continue
		resource := base.uri_parse(sh_text(base.js_object_get(object, "resource")), allocator = allocator) or_continue
		key := key_of(s, resource, wb_heap())
		if key in s.old_backups {
			delete(key, wb_heap())
			continue
		}
		s.old_backups[key] = strings.clone(path, wb_heap())
		append(&out, resource)
	}
	return out[:]
}

@(private = "file")
Backup_Load :: struct {
	file:   ^Text_File,
	path:   string,
	header: string,
	text:   []u16,
	ok:     bool,
}

@(private = "file")
load_backup :: proc(f: ^Text_File, path: string) {
	l := new(Backup_Load, wb_heap())
	l.file, l.path = text_file_retain(f), strings.clone(path, wb_heap())
	base.job_run(l, proc(data: rawptr, _: ^base.Job) {
		l := cast(^Backup_Load)data
		l.header, l.text, l.ok = backup_read_now(l.path, wb_heap())
	}, proc(data: rawptr, _: bool) {
		l := cast(^Backup_Load)data
		f := l.file
		s := f.files
		defer {
			delete(l.path, wb_heap())
			delete(l.header, wb_heap())
			delete(l.text, wb_heap())
			free(l, wb_heap())
			text_file_release(f)
		}
		if s.shutting_down do return
		if key, owned := delete_key(&s.old_backups, f.key); key != "" {
			delete(key, wb_heap())
			delete(owned, wb_heap())
		}
		o: ^base.Js_Object
		if l.ok do o, l.ok = base.json_parse(l.header, allocator = context.temp_allocator).(^base.Js_Object)
		if !l.ok {
			sh_report(s.w, base.error_create("A backup cannot be read. It stays in the backup folder."))
			switch f.kind {
			case .Untitled: open_untitled(f)
			case .Virtual: open_virtual(f)
			case .File: read_from_disk(f, f.pending_options)
			}
			return
		}
		hex :: proc(o: ^base.Js_Object, key: string) -> u128 {
			return strconv.parse_u128_of_base(sh_text(base.js_object_get(o, key)), 16) or_else 0
		}
		if base.js_object_has(o, "digest") {
			f.stamp = {true, u64(hex(o, "device")), u64(hex(o, "inode")), i64(hex(o, "size")), i64(hex(o, "mtime")), hex(o, "digest")}
		}
		f.associated_path = sh_json_bool(o, "associated")
		f.encoding = ec.text_file_encoding_from_id(sh_text(base.js_object_get(o, "encoding"))) or_else .Utf8
		f.saved_encoding = ec.text_file_encoding_from_id(sh_text(base.js_object_get(o, "savedEncoding"))) or_else .Utf8
		attach_model(f, string16(l.text), sh_text(base.js_object_get(o, "language")))
		ec.text_model_set_eol(f.model, .CRLF if sh_text(base.js_object_get(o, "eol")) == "crlf" else .LF)
		f.saved_version = -1
		sh_assign(&f.backup.path, l.path)
		f.backup.exists, f.backup.version = true, ec.text_model_get_alternative_version_id(f.model)
		update_label(f)
		text_file_update_dirty(f)
		finish_resolve(f)
		check_disk(f)
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Saving

@(private)
Save_Operation :: struct {
	file:         ^Text_File, // a reference
	options:      Editor_Save_Options,
	unlock:       bool,
	promise:      ^base.Promise(bool),
	step:         int, // the next participant
	last_id:      u64,
	running:      ^base.Promise(struct{}),
	waiting:      base.Disposable,
	timer:        base.Timer,
	version:      int,
	encoding:     ec.Text_File_Encoding,
}

@(private = "file")
PARTICIPANT_TIMEOUT_MS :: 5000

// Resolves with true when this version, or a newer one, is on the disk. Errors were shown to the user, unless the options say otherwise.
// Untitled documents and those without a path need text_file_save_as.
text_file_save :: proc(f: ^Text_File, options := Editor_Save_Options{}, unlock := false) -> ^base.Promise(bool) {
	if f.kind != .File || f.model == nil do return base.promise_resolved(false)
	if !f.dirty && !options.force && !options.ignore_modified_since && !unlock do return base.promise_resolved(true)
	if options.reason != .Explicit && (f.in_conflict || f.in_error) do return base.promise_resolved(false) // wait for the user
	if f.has_invalid_bytes && !f.allow_invalid {
		if options.reason != .Explicit do return base.promise_resolved(false)
		return ask_invalid_bytes(f, options)
	}
	if f.save != nil {
		// Once the running one has ended; more requests join
		if f.next_save == nil do f.next_save = save_operation_create(f, options, unlock)
		else {
			o := &f.next_save.options
			o.force |= options.force
			o.ignore_modified_since |= options.ignore_modified_since
			o.skip_participants &= options.skip_participants
			o.ignore_error_handler &= options.ignore_error_handler
			if options.reason == .Explicit do o.reason = .Explicit
			f.next_save.unlock |= unlock
		}
		return base.promise_retain(f.next_save.promise)
	}
	op := save_operation_create(f, options, unlock)
	result := base.promise_retain(op.promise)
	save_start(op)
	return result
}

@(private = "file")
save_operation_create :: proc(f: ^Text_File, options: Editor_Save_Options, unlock: bool) -> ^Save_Operation {
	op := new(Save_Operation, wb_heap())
	op^ = {file = text_file_retain(f), options = options, unlock = unlock, promise = base.promise_create(bool)}
	return op
}

@(private = "file")
save_start :: proc(op: ^Save_Operation) {
	f := op.file
	f.save = op
	base.clear_timeout(f.auto_save_timer)
	f.auto_save_timer = 0
	base.fire(&f.files.on_did_change_state, f)
	if op.options.skip_participants || text_file_is_readonly(f) do save_write(op)
	else do save_next_participant(op)
}

@(private = "file")
save_next_participant :: proc(op: ^Save_Operation) {
	f := op.file
	s := f.files
	if s.shutting_down do return
	for op.step < len(s.participants) {
		p := s.participants[op.step].participant
		op.step += 1
		if f.model == nil do break
		running := p.participate(p.data, s.w, f, op.options.reason)
		if running == nil do continue
		op.running = running
		op.waiting = base.promise_finally(running, op, proc(data: rawptr) {
			op := cast(^Save_Operation)data
			op.waiting = {}
			participant_ended(op)
		})
		op.timer = base.set_timeout(PARTICIPANT_TIMEOUT_MS, op, proc(data: rawptr) {
			op := cast(^Save_Operation)data
			op.timer = 0
			base.dispose(&op.waiting)
			base.promise_cancel(op.running)
			participant_ended(op)
		})
		return
	}
	save_write(op)
}

@(private = "file")
participant_ended :: proc(op: ^Save_Operation) {
	base.clear_timeout(op.timer)
	op.timer = 0
	base.promise_release(op.running)
	op.running = nil
	save_next_participant(op)
}

@(private = "file")
save_write :: proc(op: ^Save_Operation) {
	f := op.file
	if f.model == nil {
		save_finish(op, false)
		return
	}
	op.version, op.encoding = ec.text_model_get_alternative_version_id(f.model), f.encoding
	text_file_write({
		path            = f.path,
		snapshot        = ec.text_model_create_snapshot(f.model, false, wb_heap()),
		encoding        = f.encoding,
		expected        = f.stamp,
		overwrite       = op.options.ignore_modified_since,
		unlock          = op.unlock,
		recovery_path   = backup_path_of(f),
		recovery_header = text_file_backup_header(f),
		recovery        = ec.text_model_create_snapshot(f.model, false, wb_heap()),
		data            = op,
		done            = save_written,
	})
}

@(private = "file")
save_written :: proc(data: rawptr, w: ^Text_File_Write) {
	op := cast(^Save_Operation)data
	f := op.file
	if w.in_place do f.backup.exists = true // the safe copy uses its place
	if f.detached {
		// The window has gone. A backup from before is only out of date when all of the text is on the disk now
		if w.error.kind == .None && op.version == f.last_version do detached_saved(f)
		if w.error.kind != .None do report_unsaved(f, text_file_name(f), w.error.message)
		save_finish(op, w.error.kind == .None)
		return
	}
	if w.error.kind == .None {
		f.stamp, f.saved_version, f.saved_encoding = w.stamp, op.version, op.encoding
		f.in_error, f.in_conflict, f.orphaned, f.is_writable = false, false, false, true
		f.has_invalid_bytes, f.allow_invalid = false, false
		text_file_update_dirty(f)
		if f.dirty {
			f.backup.version = -1 // it names the old state of the file
			schedule_backup(f)
		} else if w.in_place {
			discard_backup(f)
		}
		base.fire(&f.files.on_did_change_state, f)
		base.fire(&f.files.on_did_save, Text_File_Save_Event{f, op.options.reason})
		save_finish(op, true)
		return
	}
	f.in_error = true
	if w.error.kind == .Modified_Since do f.in_conflict = true
	if w.partly_written {
		f.stamp = w.stamp
		f.saved_version = -1 // nothing on the disk is right any more
		text_file_update_dirty(f)
		f.in_error = true
	}
	base.fire(&f.files.on_did_change_state, f)
	if !op.options.ignore_error_handler do show_save_error(f, w.error, op.options)
	save_finish(op, false)
}

@(private = "file")
save_finish :: proc(op: ^Save_Operation, ok: bool) {
	f := op.file
	f.save = nil
	base.promise_resolve(op.promise, ok)
	base.promise_release(op.promise)
	free(op, wb_heap())
	next := f.next_save
	f.next_save = nil
	if f.detached {
		if next != nil do save_finish(next, false)
		text_file_release(f)
		return
	}
	if next != nil {
		if !ok && next.options.reason != .Explicit {
			save_finish(next, false)
		} else if ok && !f.dirty && !next.options.force {
			save_finish(next, true)
		} else {
			save_start(next)
		}
	} else {
		base.fire(&f.files.on_did_change_state, f)
		if f.check_again || !ok do check_disk(f)
		if f.dirty && ok do schedule_auto_save(f)
		check_flushes(f.files)
	}
	text_file_release(f)
}

@(private)
text_file_is_saving :: proc(f: ^Text_File) -> bool {return f.save != nil}

@(private = "file")
Save_Question :: struct {
	file:    ^Text_File,
	options: Editor_Save_Options,
	promise: ^base.Promise(bool),
}

@(private = "file")
ask_invalid_bytes :: proc(f: ^Text_File, options: Editor_Save_Options) -> ^base.Promise(bool) {
	q := new(Save_Question, wb_heap())
	q^ = {text_file_retain(f), options, base.promise_create(bool)}
	ed_ask(f.files.w, .Warning, fmt.tprintf("'%s' contains bytes that are not valid %s text.", text_file_name(f), ec.TEXT_FILE_ENCODING_LABELS[f.encoding]),
		"Saving replaces them with the character \uFFFD, and the original bytes are lost.", {"&&Save Anyway"}, true, q, proc(data: rawptr, choice: int) {
			q := cast(^Save_Question)data
			f := q.file
			if choice == 0 {
				f.allow_invalid = true
				base.fire(&f.files.on_did_change_state, f)
				options := q.options
				options.force = true
				p := text_file_save(f, options)
				base.promise_follow(q.promise, p)
				base.promise_release(p)
			} else {
				base.promise_resolve(q.promise, false)
			}
			base.promise_release(q.promise)
			text_file_release(f)
			free(q, wb_heap())
		})
	return base.promise_retain(q.promise)
}

// Makes a document with invalid bytes editable after a question.
text_file_allow_editing :: proc(f: ^Text_File) {
	if !f.has_invalid_bytes || f.allow_invalid do return
	ed_ask(f.files.w, .Warning, fmt.tprintf("'%s' contains bytes that are not valid %s text.", text_file_name(f), ec.TEXT_FILE_ENCODING_LABELS[f.encoding]),
		"You can edit the file, but saving replaces them with the character \uFFFD. Reopening the file with another encoding may show them.",
		{"&&Edit Anyway"}, true, text_file_retain(f), proc(data: rawptr, choice: int) {
			f := cast(^Text_File)data
			if choice == 0 {
				f.allow_invalid = true
				base.fire(&f.files.on_did_change_state, f)
			}
			text_file_release(f)
		})
}

// Tells why a save failed and offers what can be done about it.
@(private = "file")
show_save_error :: proc(f: ^Text_File, error: Text_File_Error, options: Editor_Save_Options) {
	Set :: struct {
		file:    ^Text_File,
		options: Editor_Save_Options,
	}
	c := new_clone(Set{text_file_retain(f), options}, wb_heap())
	retry :: proc(data: rawptr) {
		c := cast(^Set)data
		o := c.options
		o.reason, o.force = .Explicit, true
		base.promise_release(text_file_save(c.file, o))
	}
	overwrite :: proc(data: rawptr) {
		c := cast(^Set)data
		o := c.options
		o.reason, o.force, o.ignore_modified_since = .Explicit, true, true
		base.promise_release(text_file_save(c.file, o))
	}
	unlock :: proc(data: rawptr) {
		c := cast(^Set)data
		o := c.options
		o.reason, o.force = .Explicit, true
		base.promise_release(text_file_save(c.file, o, true))
	}
	save_as :: proc(data: rawptr) {
		c := cast(^Set)data
		base.promise_release(text_file_save_as(c.file))
	}
	revert :: proc(data: rawptr) {
		c := cast(^Set)data
		base.promise_release(text_file_revert(c.file))
	}
	compare :: proc(data: rawptr) {
		c := cast(^Set)data
		text_file_compare_with_disk(c.file)
	}
	name := text_file_name(f)
	message: string
	choices := make([dynamic]platform.Prompt_Choice, context.temp_allocator)
	#partial switch error.kind {
	case .Modified_Since:
		message = fmt.tprintf("Failed to save '%s': The content of the file is newer. Please compare your version with the file contents or overwrite the content of the file with your changes.", name)
		append(&choices, platform.Prompt_Choice{label = "Compare", data = c, run = compare}, platform.Prompt_Choice{label = "Overwrite", data = c, run = overwrite}, platform.Prompt_Choice{label = "Revert", data = c, run = revert, is_secondary = true})
	case .Write_Locked:
		message = fmt.tprintf("Failed to save '%s': File is read-only. Select 'Overwrite' to attempt to make it writeable.", name)
		append(&choices, platform.Prompt_Choice{label = "Overwrite", data = c, run = unlock}, platform.Prompt_Choice{label = "Save As...", data = c, run = save_as})
	case .No_Permission:
		message = fmt.tprintf("Failed to save '%s': Insufficient permissions. %s", name, error.message)
		append(&choices, platform.Prompt_Choice{label = "Retry", data = c, run = retry}, platform.Prompt_Choice{label = "Save As...", data = c, run = save_as})
	case:
		message = fmt.tprintf("Failed to save '%s': %s", name, error.message)
		append(&choices, platform.Prompt_Choice{label = "Retry", data = c, run = retry}, platform.Prompt_Choice{label = "Save As...", data = c, run = save_as})
	}
	service := f.files.w.services.notification
	if service == nil {
		text_file_release(f)
		free(c, wb_heap())
		return
	}
	service.prompt(service.data, .Error, message, choices[:], {sticky = true}, c, proc(data: rawptr) {
		c := cast(^Set)data
		text_file_release(c.file)
		free(c, wb_heap())
	})
}

// ---- save as ----

@(private = "file")
Save_As :: struct {
	file:     ^Text_File,
	target:   base.Uri, // owned
	version:  int,
	promise:  ^base.Promise(Maybe(base.Uri)),
	language: string, // owned
}

@(private = "file")
save_as_finish :: proc(a: ^Save_As, ok: bool) {
	if ok {
		// The value belongs to the promise
		base.promise_resolve(a.promise, base.uri_clone(a.target, wb_heap()))
	} else {
		base.promise_resolve(a.promise, nil)
	}
	base.promise_release(a.promise)
	base.uri_destroy(a.target, wb_heap())
	delete(a.language, wb_heap())
	text_file_release(a.file)
	free(a, wb_heap())
}

// Asks for a place, unless `target` names one, and writes the text there. Resolves with the place, nil when cancelled or failed.
// Afterwards an untitled document is empty and clean, a file is as on the disk.
text_file_save_as :: proc(f: ^Text_File, target: Maybe(base.Uri) = nil) -> ^base.Promise(Maybe(base.Uri)) {
	a := new(Save_As, wb_heap())
	a.file = text_file_retain(f)
	a.promise = base.promise_create(Maybe(base.Uri), proc(value: Maybe(base.Uri)) {
		if uri, ok := value.?; ok do base.uri_destroy(uri, wb_heap())
	})
	result := base.promise_retain(a.promise)
	if f.model == nil {
		save_as_finish(a, false)
		return result
	}
	if uri, ok := target.?; ok {
		a.target = base.uri_clone(uri, wb_heap())
		save_as_write(a, false)
		return result
	}
	if f.associated_path {
		uri := f.resource
		uri.scheme = base.SCHEMAS_FILE
		a.target = base.uri_clone(uri, wb_heap())
		save_as_write(a, false)
		return result
	}
	w := f.files.w
	default := f.resource
	default.scheme = base.SCHEMAS_FILE
	if f.kind != .File {
		name := strings.clone(text_file_name(f), context.temp_allocator)
		name, _ = strings.replace_all(name, "/", "-", context.temp_allocator)
		if ext := ec.language_service_get_extensions(w.editor_services.languages, ec.text_model_get_language_id(f.model)); len(ext) > 0 && !strings.contains(name, ".") {
			name = strings.concatenate({name, ext[0]}, context.temp_allocator)
		}
		folder := base.Uri{scheme = base.SCHEMAS_FILE, path = "/"}
		if len(w.workspace.folders) > 0 do folder = w.workspace.folders[0].uri
		else do folder = base.uri_file(os.get_env("HOME", context.temp_allocator), context.temp_allocator)
		default = base.resources_join_path(folder, name, allocator = context.temp_allocator)
	}
	picked := w.services.file_dialog.pick_file_to_save(w.services.file_dialog.data, default, nil)
	defer base.promise_release(picked)
	_ = base.promise_then(picked, a, proc(data: rawptr, uri: Maybe(base.Uri), err: base.Error) {
		a := cast(^Save_As)data
		target, ok := uri.?
		if err != nil || !ok || a.file.model == nil {
			save_as_finish(a, false)
			return
		}
		a.target = base.uri_clone(target, wb_heap())
		save_as_write(a, true)
	}, proc(data: rawptr) {
		a := cast(^Save_As)data
		save_as_finish(a, false)
	})
	return result
}

// `agreed`: the dialog asked before it returned the name of an existing file.
@(private = "file")
save_as_write :: proc(a: ^Save_As, agreed: bool) {
	f := a.file
	s := f.files
	if text_files_get(s, a.target) == f {
		p := text_file_save(f, {force = true, ignore_modified_since = agreed})
		defer base.promise_release(p)
		_ = base.promise_then(p, a, proc(data: rawptr, ok: bool, _: base.Error) {save_as_finish(cast(^Save_As)data, ok)}, proc(data: rawptr) {save_as_finish(cast(^Save_As)data, false)})
		return
	}
	a.version = ec.text_model_get_alternative_version_id(f.model)
	if f.language_is_explicit do a.language = strings.clone(ec.text_model_get_language_id(f.model), wb_heap())
	path := base.uri_fs_path(a.target, context.temp_allocator)
	text_file_write({
		path            = path,
		snapshot        = ec.text_model_create_snapshot(f.model, false, wb_heap()),
		encoding        = f.encoding,
		overwrite       = agreed,
		recovery_path   = backup_path_of(f),
		recovery_header = text_file_backup_header(f),
		recovery        = ec.text_model_create_snapshot(f.model, false, wb_heap()),
		data            = a,
		done            = proc(data: rawptr, w: ^Text_File_Write) {
			a := cast(^Save_As)data
			f := a.file
			s := f.files
			if w.in_place do f.backup.exists = true
			if f.detached {
				if w.error.kind == .None && a.version == f.last_version do detached_saved(f)
				if w.error.kind != .None do report_unsaved(f, base.resources_basename(a.target), w.error.message)
				save_as_finish(a, w.error.kind == .None)
				return
			}
			if w.error.kind != .None {
				f.in_error = true
				if w.error.kind == .Modified_Since {
					// A path that nobody confirmed exists already
					ask_overwrite(a)
					return
				}
				sh_report(s.w, base.error_format(.Error, "Failed to save '%s': %s", base.resources_basename(a.target), w.error.message, allocator = context.temp_allocator))
				save_as_finish(a, false)
				return
			}
			f.in_error = false
			if open := text_files_get(s, a.target); open != nil do check_disk(open)
			// Edits that came after the snapshot are not in the new file: the old document keeps them
			unchanged := f.model != nil && ec.text_model_get_alternative_version_id(f.model) == a.version
			base.fire(&s.on_did_save_as, [2]base.Uri{f.resource, a.target})
			if unchanged {
				if f.kind == .Untitled {
					text_file_soft_revert(f)
				} else if f.dirty {
					base.promise_release(text_file_revert(f))
				}
			}
			save_as_finish(a, true)
		},
	})
}

@(private = "file")
ask_overwrite :: proc(a: ^Save_As) {
	ed_ask(a.file.files.w, .Warning, fmt.tprintf("'%s' already exists. Do you want to replace it?", base.resources_basename(a.target)),
		"Replacing it will overwrite its current contents.", {"&&Replace"}, true, a, proc(data: rawptr, choice: int) {
			a := cast(^Save_As)data
			if choice == 0 && a.file.model != nil do save_as_write(a, true)
			else do save_as_finish(a, false)
		})
}

// ---------------------------------------------------------------------------------------------------------------------
// Reverting

// Forgets the changes without touching text or disk; for documents that close.
text_file_soft_revert :: proc(f: ^Text_File) {
	if f.model == nil do return
	f.saved_version = ec.text_model_get_alternative_version_id(f.model)
	f.encoding = f.saved_encoding
	text_file_update_dirty(f)
}

@(private = "file")
Revert :: struct {
	file:    ^Text_File,
	promise: ^base.Promise(bool),
}

// Goes back to what is on the disk. The changes stay on the undo stack. An untitled document becomes empty.
// Resolves with false when the disk could not be read; nothing has changed then.
text_file_revert :: proc(f: ^Text_File, options := Editor_Revert_Options{}) -> ^base.Promise(bool) {
	if f.model == nil || (!f.dirty && !options.force) do return base.promise_resolved(true)
	if options.soft || f.kind == .Virtual {
		text_file_soft_revert(f)
		return base.promise_resolved(true)
	}
	if f.kind == .Untitled {
		f.applying = true
		ec.model_service_update_model(f.files.w.editor_services.models, f.model, string16(""))
		f.applying = false
		text_file_soft_revert(f)
		return base.promise_resolved(true)
	}
	r := new(Revert, wb_heap())
	r^ = {text_file_retain(f), base.promise_create(bool)}
	result := base.promise_retain(r.promise)
	p := text_file_resolve(f, {force_reload = true, accept_binary = true, accept_large = true, encoding = f.saved_encoding})
	defer base.promise_release(p)
	_ = base.promise_then(p, r, proc(data: rawptr, _: ^Text_File, err: base.Error) {
		r := cast(^Revert)data
		f := r.file
		if err != nil && !f.files.shutting_down {
			sh_report(f.files.w, base.error_format(.Error, "Failed to revert '%s': %s", text_file_name(f), base.get_error_message(err), allocator = context.temp_allocator))
		}
		base.promise_resolve(r.promise, err == nil)
		base.promise_release(r.promise)
		text_file_release(f)
		free(r, wb_heap())
	}, proc(data: rawptr) {
		r := cast(^Revert)data
		base.promise_resolve(r.promise, false)
		base.promise_release(r.promise)
		text_file_release(r.file)
		free(r, wb_heap())
	})
	return result
}

// Saves with another encoding from now on; the document becomes dirty.
text_file_set_encoding :: proc(f: ^Text_File, encoding: ec.Text_File_Encoding) {
	if f.encoding == encoding || f.kind == .Virtual do return
	f.encoding = encoding
	text_file_update_dirty(f)
	if f.dirty && f.model != nil {
		f.backup.version = -1
		schedule_backup(f)
		schedule_auto_save(f)
	}
	base.fire(&f.files.on_did_change_state, f)
}

// Reads the file again with another encoding. A dirty document must be saved or reverted first.
text_file_reopen_with_encoding :: proc(f: ^Text_File, encoding: ec.Text_File_Encoding) {
	if f.kind != .File do return
	if f.dirty {
		sh_report(f.files.w, base.error_create("The file is dirty. Please save it first before reopening it with another encoding."))
		return
	}
	base.promise_release(text_file_resolve(f, {force_reload = true, encoding = encoding, accept_binary = true, accept_large = true}))
}

// The language of a document that has no text yet.
@(private)
text_file_set_initial_language :: proc(f: ^Text_File, language_id: string) {
	if f.model != nil || f.initial_language == language_id do return
	sh_assign(&f.initial_language, language_id)
}

@(private)
text_files_has_old_backup :: proc(s: ^Text_Files, resource: base.Uri) -> bool {
	return key_of(s, resource, context.temp_allocator) in s.old_backups
}

text_file_set_language :: proc(f: ^Text_File, language_id: string) {
	if f.model == nil do return
	f.language_is_explicit = true
	ec.text_model_set_language(f.model, language_id, "user")
}

// ---------------------------------------------------------------------------------------------------------------------
// Auto save

Auto_Save_Mode :: enum u8 {
	Off,
	After_Delay,
	On_Focus_Change,
	On_Window_Change,
}

@(private)
auto_save_mode :: proc(f: ^Text_File) -> Auto_Save_Mode {
	if f.kind != .File || f.files.shutting_down do return .Off
	if text_file_setting_bool(f, "files.autoSaveWorkspaceFilesOnly") && platform.workspace_get_folder(f.files.w.workspace, f.resource) == nil do return .Off
	if text_file_setting_bool(f, "files.autoSaveWhenNoErrors") {
		markers := platform.marker_service_read(f.files.w.services.markers, {resource = f.resource, severities = int(platform.Marker_Severity.Error), take = 1}, context.temp_allocator)
		if len(markers) > 0 do return .Off
	}
	switch text_file_setting_string(f, "files.autoSave", "off") {
	case "afterDelay": return .After_Delay
	case "onFocusChange": return .On_Focus_Change
	case "onWindowChange": return .On_Window_Change
	}
	return .Off
}

@(private = "file")
schedule_auto_save :: proc(f: ^Text_File) {
	base.clear_timeout(f.auto_save_timer)
	f.auto_save_timer = 0
	if text_file_setting_string(f, "files.autoSave", "off") != "afterDelay" do return
	f.auto_save_timer = base.set_timeout(max(0, text_file_setting_number(f, "files.autoSaveDelay", 1000)), f, proc(data: rawptr) {
		f := cast(^Text_File)data
		f.auto_save_timer = 0
		if auto_save_mode(f) == .After_Delay do auto_save(f, .Auto)
	})
}

// Saves a dirty file unless something is wrong with it. The focus left its editor, for example.
@(private)
auto_save :: proc(f: ^Text_File, reason: Editor_Save_Reason) {
	if !f.dirty || f.in_conflict || f.in_error || f.orphaned do return
	base.promise_release(text_file_save(f, {reason = reason}))
}

// The focus left the editor of this document.
@(private)
text_file_on_editor_blur :: proc(f: ^Text_File) {
	if auto_save_mode(f) == .On_Focus_Change do auto_save(f, .Focus_Change)
}
