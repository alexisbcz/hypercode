// Ported from vscode/src/vs/workbench/contrib/bulkEdit/browser/bulkEditService.ts and bulkTextEdits.ts (MIT)
// Applies workspace edits: text edits in open and closed documents, and file operations, as one step of undo.
//
// Edits come from language servers, which are untrusted. So, unlike upstream:
// - Before anything is changed, all text edits are checked, and every target must be inside of a workspace folder, also behind
//   symbolic links. For others the `confirm` hook is asked, and without a hook the edit is refused.
// - Changes that the server wants to have confirmed go to the preview, or else to the `confirm` hook, or are refused.
// - Files that were not open are written at once, because nobody else would save them; undo writes them again.
//
// The types have the shape of editor_browser's Bulk_Edit_Service, which this package cannot import.
package editor_lsp

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

Edit_Options :: struct {
	origin:                   Maybe(base.Uri), // the document the user works in: changing its text needs no confirmation
	progress:                 Maybe(platform.Progress_Reporter), // must stay valid until the promise settles
	token:                    base.Cancellation_Token,
	show_preview:             bool,
	label:                    string,
	code:                     string,
	quotable_label:           string,
	undo_redo_source:         ^platform.Undo_Redo_Source, // like `progress`
	undo_redo_group_id:       int, // joins the undo step with this id
	undo_stop_before:         Maybe(bool),
	undo_stop_after:          Maybe(bool),
	confirm_before_undo:      bool,
	respect_auto_save_config: bool,
	reason:                   ^ec.Text_Model_Edit_Source, // like `progress`
}

Edit_Step :: struct {
	edits:            []ec.Workspace_Edit_Entry,
	undo_stop_before: Maybe(bool),
	undo_stop_after:  Maybe(bool),
}

// Borrowed from the promise.
Edit_Result :: struct {
	aria_summary: string,
	is_applied:   bool,
}

// Resolves with the edits that the user chose. The arguments are borrowed until the promise settles, the result belongs to it.
Edit_Preview_Handler :: struct {
	data: rawptr,
	call: proc(data: rawptr, edits: []ec.Workspace_Edit_Entry, options: Edit_Options) -> ^base.Promise([]ec.Workspace_Edit_Entry),
}

// A change of files on disk by a workspace edit.
Disk_Operation_Kind :: enum u8 {
	Create,
	Rename,
	Copy,
	Delete,
}
Disk_Operation :: struct {
	kind:      Disk_Operation_Kind,
	uri:       base.Uri, // that is created or deleted, or the source
	new_uri:   base.Uri, // of a rename or copy
	is_folder: bool,
}
// Borrowed for the call.
Disk_Operations_Event :: struct {
	kind:               Disk_Operation_Kind,
	operations:         []Disk_Operation,
	undo_redo_group_id: int, // for edits that belong to the same undo step
	is_undoing:         bool,
	token:              base.Cancellation_Token,
}

// See server_pool_file_hooks.
Disk_Operation_Hooks :: struct {
	data:        rawptr,
	// Before files change on disk: a chance to save, and to ask the language servers. An error stops the edit. May return nil.
	will_change: proc(data: rawptr, event: Disk_Operations_Event) -> ^base.Promise(struct{}),
	did_change:  proc(data: rawptr, event: Disk_Operations_Event),
}

// All optional, except that some edits are refused without `confirm`.
Edit_Hooks :: struct {
	confirm:       Edit_Confirm_Hook,
	data:          rawptr, // for the procedures below
	// Changes the text through an editor that shows the model, so that its cursors move along; pushes no undo element of its own.
	// The edits are sorted. false: no editor shows the model.
	apply_in_editor:  proc(data: rawptr, model: ^ec.Text_Model, edits: []ec.Workspace_Text_Edit, reason: ^ec.Text_Model_Edit_Source) -> bool,
	get_selections:   proc(data: rawptr, model: ^ec.Text_Model, allocator: runtime.Allocator) -> []ec.Selection,
	// The text of a snippet where there is no editor to insert it. Without it the snippet is inserted as it is written.
	snippet_to_text:  proc(data: rawptr, snippet: string16, allocator: runtime.Allocator) -> string16,
	files:            Disk_Operation_Hooks,
}

@(private = "file")
Active_Group :: struct {
	group: platform.Undo_Redo_Group,
	refs:  int,
}

Workspace_Edit_Service :: struct {
	services:        ^platform.Services,
	models:          ^ec.Model_Service,
	documents:       Document_Access,
	hooks:           Edit_Hooks,
	preview_handler: Edit_Preview_Handler,
	preview_id:      u64,
	groups:          [dynamic]^Active_Group, // of the running edits
	performing:      int,
	labels:          map[string]struct{}, // see intern_label
	life:            ^Service_Life,
}

// Lets pending edits and undo elements notice that the service is gone.
@(private)
Service_Life :: struct {
	refs:    int,
	service: ^Workspace_Edit_Service, // nil = gone
}

@(private)
life_retain :: proc(l: ^Service_Life) -> ^Service_Life {
	l.refs += 1
	return l
}

@(private)
life_release :: proc(l: ^Service_Life) {
	l.refs -= 1
	if l.refs == 0 do free(l, heap())
}

DEFAULT_EDIT_LABEL :: "Workspace Edit"
DEFAULT_EDIT_CODE :: "undoredo.workspaceEdit"
FILES_REFACTORING_AUTO_SAVE :: "files.refactoring.autoSave"
FILES_ENABLE_TRASH :: "files.enableTrash"

// `services`, `models` and what `documents` and `hooks` point to are borrowed. `services` needs files, undo_redo and workspace; the
// configuration is optional.
workspace_edit_service_create :: proc(services: ^platform.Services, models: ^ec.Model_Service, documents: Document_Access, hooks := Edit_Hooks{}) -> ^Workspace_Edit_Service {
	s := new(Workspace_Edit_Service, heap())
	s.services, s.models, s.documents, s.hooks = services, models, documents, hooks
	s.groups.allocator = heap()
	s.labels.allocator = heap()
	s.life = new(Service_Life, heap())
	// One reference is never given back: undo elements of documents point to it, and cannot tell when they are freed.
	s.life^ = {2, s}
	return s
}

// Undo elements that it made can no longer open or change files, so do it when nobody undoes anything any more. Running edits stop
// at their next step.
workspace_edit_service_destroy :: proc(s: ^Workspace_Edit_Service) {
	if s == nil do return
	s.life.service = nil
	life_release(s.life)
	for g in s.groups do free(g, heap()) // their edits look at `life` first
	delete(s.groups)
	delete(s.labels) // the labels themselves may still be in undo elements
	free(s, heap())
}

workspace_edit_service_has_preview_handler :: proc(s: ^Workspace_Edit_Service) -> bool {
	return s.preview_handler.call != nil
}

// Dispose the result before the service is destroyed.
workspace_edit_service_set_preview_handler :: proc(s: ^Workspace_Edit_Service, handler: Edit_Preview_Handler) -> base.Disposable {
	s.preview_handler = handler
	s.preview_id += 1
	return {s, s.preview_id, proc(data: rawptr, id: u64) {
		self := cast(^Workspace_Edit_Service)data
		if self.preview_id == id do self.preview_handler = {}
	}}
}

// Whether to ask before the application quits.
workspace_edit_service_is_performing :: proc(s: ^Workspace_Edit_Service) -> bool {
	return s.performing > 0
}

// Undo elements keep their label without owning it. The number of different labels is small, unless a server makes them up.
@(private = "file")
intern_label :: proc(s: ^Workspace_Edit_Service, text, default: string) -> string {
	MAX_LABELS :: 1000
	if text == "" || text == default do return default
	for label in s.labels do if label == text do return label
	if len(s.labels) >= MAX_LABELS do return default
	owned := strings.clone(text, heap())
	s.labels[owned] = {}
	return owned
}

// ---------------------------------------------------------------------------------------------------------------------

@(private)
Text_Task :: struct {
	reference: ^base.Promise(^ec.Resolved_Text_Editor_Model),
	resource:  base.Uri,
	edits:     [dynamic]ec.Workspace_Text_Edit,
	was_open:  bool,
	is_outside: bool,
}

// BulkEdit: one call of workspace_edit_service_apply.
@(private)
Edit_Run :: struct {
	using queue: Step_Queue,
	life:        ^Service_Life,
	arena:       runtime.Arena,
	allocator:   runtime.Allocator,
	edits:       []ec.Workspace_Edit_Entry, // in the arena
	contents:    [dynamic]^base.Promise([]byte), // retained, of file edits
	options:     Edit_Options, // strings in the arena or interned
	label, code: string, // interned
	group:       ^Active_Group,
	source:      ^platform.Undo_Redo_Source,
	outside:     map[string]struct{}, // keys of the resources outside of the workspace that were allowed
	tasks:       [dynamic]^Text_Task, // of the running group of text edits
	touched:     [dynamic]base.Uri,
	next:        int, // the first entry that was not looked at
	groups_done: int,
	is_single:   bool, // there is only one group of edits
	applied:     bool,
	sequence:    []Edit_Step, // of apply_sequence, else nil
	out:         ^base.Promise(Edit_Result),
}

@(private = "file")
run_of :: proc(q: ^Step_Queue) -> ^Edit_Run {
	return cast(^Edit_Run)q // `queue` is the first field
}

// Resolves once everything is applied and closed files are written. Rejects when a check fails, before anything has changed, or
// when a step fails; what was done until then can be undone. The arguments are borrowed for the call, except where Edit_Options says
// otherwise.
workspace_edit_service_apply :: proc(s: ^Workspace_Edit_Service, edits: []ec.Workspace_Edit_Entry, options := Edit_Options{}) -> ^base.Promise(Edit_Result) {
	if len(edits) == 0 do return base.promise_resolved(Edit_Result{"Made no edits", false})
	r := run_create(s, edits, options)
	steps_push(r, step_execute)
	steps_push(r, step_check_targets)
	steps_push(r, step_confirm_annotations)
	out := base.promise_retain(r.out)
	steps_start(r)
	return out
}

@(private = "file")
run_create :: proc(s: ^Workspace_Edit_Service, edits: []ec.Workspace_Edit_Entry, options: Edit_Options) -> ^Edit_Run {
	r := new(Edit_Run, heap())
	steps_init(r, run_finish)
	r.life = life_retain(s.life)
	r.arena.backing_allocator = heap()
	r.allocator = runtime.arena_allocator(&r.arena)
	r.contents.allocator = heap()
	r.tasks.allocator = heap()
	r.outside.allocator = heap()
	r.touched.allocator = r.allocator
	r.options = options
	r.options.token = base.cancellation_token_retain(options.token)
	if origin, ok := options.origin.?; ok do r.options.origin = base.resources_normalize_path(origin, r.allocator)
	r.label = intern_label(s, options.quotable_label if options.quotable_label != "" else options.label, DEFAULT_EDIT_LABEL)
	r.code = intern_label(s, options.code, DEFAULT_EDIT_CODE)
	r.options.label, r.options.quotable_label, r.options.code = r.label, r.label, r.code
	r.source = options.undo_redo_source
	r.edits = clone_entries(r, edits)

	if options.undo_redo_group_id != 0 do for group in s.groups do if group.group.id == options.undo_redo_group_id do r.group = group
	if r.group == nil {
		r.group = new(Active_Group, heap())
		// An id that is not active any more still groups: undo goes by the id.
		r.group.group = {options.undo_redo_group_id, 1} if options.undo_redo_group_id != 0 else platform.undo_redo_group_create()
		append(&s.groups, r.group)
	}
	r.group.refs += 1
	s.performing += 1
	r.out = base.promise_create(Edit_Result)
	return r
}

@(private = "file")
run_finish :: proc(q: ^Step_Queue) {
	r := run_of(q)
	if r.err != nil {
		base.promise_reject(r.out, r.err)
	} else {
		text := aria_message(r.edits if r.applied else nil)
		owner := base.promise_create(string, proc(value: string) {delete(value, heap())})
		base.promise_resolve(owner, text)
		append(&r.out.sources, cast(^base.Promise_Header)owner)
		base.promise_resolve(r.out, Edit_Result{text, r.applied})
	}
	release_tasks(r)
	if s := r.life.service; s != nil {
		s.performing -= 1
		r.group.refs -= 1
		if r.group.refs == 0 do for group, i in s.groups do if group == r.group {
			ordered_remove(&s.groups, i)
			free(group, heap())
			break
		}
	}
	for p in r.contents do base.promise_release(p)
	delete(r.contents)
	delete(r.tasks)
	delete(r.outside)
	base.cancellation_token_release(r.options.token)
	life_release(r.life)
	base.promise_release(r.out)
	steps_destroy(r)
	runtime.arena_destroy(&r.arena)
	free(r, heap())
}

// Also normalizes the paths, so that `..` cannot hide where an edit goes.
@(private = "file")
clone_entries :: proc(r: ^Edit_Run, edits: []ec.Workspace_Edit_Entry) -> []ec.Workspace_Edit_Entry {
	metadata :: proc(m: Maybe(ec.Workspace_Edit_Metadata), allocator: runtime.Allocator) -> Maybe(ec.Workspace_Edit_Metadata) {
		value, ok := m.?
		if !ok do return nil
		value.label = strings.clone(value.label, allocator)
		value.description = strings.clone(value.description, allocator)
		value.icon_path = nil // the edits of language servers have none
		return value
	}
	uri :: proc(u: Maybe(base.Uri), allocator: runtime.Allocator) -> Maybe(base.Uri) {
		value, ok := u.?
		if !ok do return nil
		return base.resources_normalize_path(value, allocator)
	}
	result := make([]ec.Workspace_Edit_Entry, len(edits), r.allocator)
	for entry, i in edits do switch e in entry {
	case ec.Workspace_Text_Edit:
		copied := e
		copied.resource = base.resources_normalize_path(e.resource, r.allocator)
		copied.text_edit.text = base.text_clone(e.text_edit.text, r.allocator)
		copied.metadata = metadata(e.metadata, r.allocator)
		result[i] = copied
	case ec.Workspace_File_Edit:
		copied := e
		copied.old_resource, copied.new_resource = uri(e.old_resource, r.allocator), uri(e.new_resource, r.allocator)
		copied.metadata = metadata(e.metadata, r.allocator)
		if options, ok := e.options.?; ok && options.contents != nil do append(&r.contents, base.promise_retain(options.contents))
		result[i] = copied
	case ec.Custom_Edit:
		copied := e
		copied.resource = base.uri_clone(e.resource, r.allocator)
		copied.metadata = metadata(e.metadata, r.allocator)
		result[i] = copied
	}
	return result
}

@(private = "file")
entry_metadata :: proc(entry: ec.Workspace_Edit_Entry) -> Maybe(ec.Workspace_Edit_Metadata) {
	switch e in entry {
	case ec.Workspace_Text_Edit: return e.metadata
	case ec.Workspace_File_Edit: return e.metadata
	case ec.Custom_Edit: return e.metadata
	}
	return nil
}

// Allocated with heap().
@(private = "file")
aria_message :: proc(edits: []ec.Workspace_Edit_Entry) -> string {
	context.allocator = heap()
	text_files, other_files: base.Resource_Set
	defer base.resource_set_destroy(&text_files)
	defer base.resource_set_destroy(&other_files)
	text_edits := 0
	for entry in edits do switch e in entry {
	case ec.Workspace_Text_Edit:
		text_edits += 1
		base.resource_set_add(&text_files, e.resource)
	case ec.Workspace_File_Edit:
		base.resource_set_add(&other_files, e.old_resource.? or_else (e.new_resource.? or_else {}))
	case ec.Custom_Edit:
	}
	files, others := base.resource_set_len(&text_files), base.resource_set_len(&other_files)
	switch {
	case len(edits) == 0: return strings.clone("Made no edits")
	case others > 0: return fmt.aprintf("Made %d text edits in %d files, also created or deleted %d files", text_edits, files, others)
	case text_edits > 1 && files > 1: return fmt.aprintf("Made %d text edits in %d files", text_edits, files)
	}
	return fmt.aprintf("Made %d text edits in one file", text_edits)
}

// ---------------------------------------------------------------------------------------------------------------------
// Before anything is changed

@(private = "file")
is_gone :: proc(r: ^Edit_Run) -> bool {
	if r.life.service != nil do return false
	steps_fail(r, base.cancellation_error())
	return true
}

@(private = "file")
step_confirm_annotations :: proc(q: ^Step_Queue, _: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	r := run_of(q)
	s := r.life.service
	resources := make([dynamic]base.Uri, r.allocator)
	descriptions := make([dynamic]string, r.allocator)
	needs_confirmation := false
	for entry in r.edits {
		metadata := entry_metadata(entry).? or_continue
		if !metadata.needs_confirmation do continue
		needs_confirmation = true
		targets := make([dynamic]Edit_Target, r.allocator)
		collect_targets(entry, &targets)
		for target in targets do add_unique(&resources, target.resource)
		text := metadata.label
		if metadata.description != "" do text = fmt.aprintf("%s: %s", metadata.label, metadata.description, allocator = r.allocator)
		if text != "" && !slice.contains(descriptions[:], text) do append(&descriptions, text)
	}
	if s.preview_handler.call != nil && (needs_confirmation || r.options.show_preview) {
		steps_push(q, step_previewed)
		return s.preview_handler.call(s.preview_handler.data, r.edits, r.options)
	}
	if !needs_confirmation do return nil
	return ask(r, {.Needs_Confirmation, r.label, resources[:], descriptions[:]}, "The edit needs to be confirmed, and nobody can be asked")
}

@(private = "file")
add_unique :: proc(list: ^[dynamic]base.Uri, uri: base.Uri) {
	for other in list do if other == uri do return
	append(list, uri)
}

@(private = "file")
ask :: proc(r: ^Edit_Run, confirmation: Edit_Confirmation, refusal: string) -> ^base.Promise_Header {
	hook := r.life.service.hooks.confirm
	if hook.call == nil {
		steps_fail(r, base.error_create(refusal))
		return nil
	}
	steps_push(r, step_confirmed)
	return hook.call(hook.data, confirmation)
}

@(private = "file")
step_confirmed :: proc(q: ^Step_Queue, _: rawptr, waited: ^base.Promise_Header) -> ^base.Promise_Header {
	if waited == nil || !waited_value(waited, bool) do steps_fail(q, base.cancellation_error())
	return nil
}

@(private = "file")
step_previewed :: proc(q: ^Step_Queue, _: rawptr, waited: ^base.Promise_Header) -> ^base.Promise_Header {
	r := run_of(q)
	if waited == nil do return nil
	r.edits = clone_entries(r, waited_value(waited, []ec.Workspace_Edit_Entry))
	if len(r.edits) == 0 do steps_stop(q)
	return nil
}

@(private = "file")
step_check_targets :: proc(q: ^Step_Queue, _: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	r := run_of(q)
	if is_gone(r) || is_cancelled(r) do return nil
	targets := make([dynamic]Edit_Target, r.allocator)
	for entry in r.edits do collect_targets(entry, &targets)
	copied := new_clone(targets[:], r.allocator)
	steps_push(q, step_targets_checked, copied)
	return check_targets(r.life.service.services, targets[:])
}

@(private = "file")
is_cancelled :: proc(r: ^Edit_Run) -> bool {
	if !base.cancellation_token_is_cancellation_requested(r.options.token) do return false
	steps_stop(r)
	return true
}

@(private = "file")
step_targets_checked :: proc(q: ^Step_Queue, data: rawptr, waited: ^base.Promise_Header) -> ^base.Promise_Header {
	r := run_of(q)
	if is_gone(r) do return nil
	targets := (cast(^[]Edit_Target)data)^
	outside := waited_value(waited, []bool)
	resources := make([dynamic]base.Uri, r.allocator)
	for target, i in targets {
		if !outside[i] do continue
		r.outside[uri_key(target.resource, r.allocator)] = {}
		if !target.is_entry && !is_created(r, target.resource) {
			if origin, ok := r.options.origin.?; ok && base.ext_uri_is_equal(base.EXT_URI_BIASED_IGNORE_PATH_CASE, origin, target.resource) do continue
			// Text that has no file is not written anywhere.
			if target.resource.scheme == base.SCHEMAS_UNTITLED && ec.model_service_get_model(r.life.service.models, target.resource) != nil do continue
		}
		add_unique(&resources, target.resource)
	}
	// After the question, because the documents may change while the user thinks.
	steps_push(q, step_validate_versions)
	if len(resources) == 0 do return nil
	return ask(r, {.Outside_Workspace, r.label, resources[:], nil}, "The edit changes files outside of the workspace")
}

// The exemptions are for text edits only, not for files that are made in the same place.
@(private = "file")
is_created :: proc(r: ^Edit_Run, uri: base.Uri) -> bool {
	for entry in r.edits do if e, ok := entry.(ec.Workspace_File_Edit); ok {
		if created, has := e.new_resource.?; has && base.ext_uri_is_equal(base.EXT_URI_BIASED_IGNORE_PATH_CASE, created, uri) do return true
	}
	return false
}

// Text_Only_Transactional: no text edit may fail after others were made.
@(private = "file")
step_validate_versions :: proc(q: ^Step_Queue, _: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	r := run_of(q)
	if is_gone(r) do return nil
	for entry in r.edits do if e, ok := entry.(ec.Workspace_Text_Edit); ok do validate_version(r, e)
	return nil
}

@(private = "file")
validate_version :: proc(r: ^Edit_Run, edit: ec.Workspace_Text_Edit) {
	expected, ok := edit.version_id.?
	if !ok do return
	model := ec.model_service_get_model(r.life.service.models, edit.resource)
	if model != nil && ec.text_model_get_version_id(model) != expected do fail_changed(r, edit.resource)
}

@(private = "file")
fail_changed :: proc(r: ^Edit_Run, resource: base.Uri) {
	fail_with(r, "%s has changed in the meantime", resource)
}

@(private = "file")
fail_with :: proc(r: ^Edit_Run, format: string, resource: base.Uri) {
	err := base.error_format(.Error, format, base.uri_to_string(resource, allocator = r.allocator), allocator = r.allocator)
	steps_fail(r, err)
}

// ---------------------------------------------------------------------------------------------------------------------
// The groups: neighbouring edits of the same kind go together

@(private = "file")
Entry_Kind :: enum {
	Text,
	File,
	Custom,
}

@(private = "file")
kind_of :: proc(entry: ec.Workspace_Edit_Entry) -> Entry_Kind {
	switch _ in entry {
	case ec.Workspace_Text_Edit: return .Text
	case ec.Workspace_File_Edit: return .File
	case ec.Custom_Edit: return .Custom
	}
	return .Custom
}

@(private = "file")
step_execute :: proc(q: ^Step_Queue, _: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	r := run_of(q)
	if is_gone(r) || is_cancelled(r) do return nil
	if r.next == len(r.edits) {
		steps_push(q, step_auto_save)
		return nil
	}
	start := r.next
	kind := kind_of(r.edits[start])
	for r.next < len(r.edits) && kind_of(r.edits[r.next]) == kind do r.next += 1
	r.is_single = start == 0 && r.next == len(r.edits)
	group := new_clone(r.edits[start:r.next], r.allocator)
	if progress, ok := r.options.progress.?; ok && start == 0 do platform.progress_reporter_report(progress, {total = f64(len(r.edits))})

	steps_push(q, step_execute) // the next group
	switch kind {
	case .Text:
		steps_push(q, step_apply_text)
		make_tasks(r, group^)
		for i := len(r.tasks) - 1; i >= 0; i -= 1 do steps_push(q, step_open_document, r.tasks[i])
	case .File: steps_push(q, step_file_edits, group)
	case .Custom: steps_push(q, step_custom_edits, group)
	}
	return nil
}

@(private)
report_progress :: proc(r: ^Edit_Run, count: int) {
	if progress, ok := r.options.progress.?; ok do platform.progress_reporter_report(progress, {increment = f64(count)})
}

// One task for each document, in the order of the edits.
@(private = "file")
make_tasks :: proc(r: ^Edit_Run, group: []ec.Workspace_Edit_Entry) {
	outer: for entry in group {
		edit := entry.(ec.Workspace_Text_Edit)
		for task in r.tasks do if base.ext_uri_is_equal(base.EXT_URI_BIASED_IGNORE_PATH_CASE, task.resource, edit.resource) {
			append(&task.edits, edit)
			continue outer
		}
		task := new(Text_Task, r.allocator)
		task.resource = edit.resource
		task.edits.allocator = r.allocator
		task.was_open = ec.model_service_get_model(r.life.service.models, edit.resource) != nil
		task.is_outside = uri_key(edit.resource, r.allocator) in r.outside
		append(&task.edits, edit)
		append(&r.tasks, task)
	}
}

@(private = "file")
release_tasks :: proc(r: ^Edit_Run) {
	for task in r.tasks do base.promise_release(task.reference)
	clear(&r.tasks)
}

@(private = "file")
step_open_document :: proc(q: ^Step_Queue, data: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	r := run_of(q)
	task := cast(^Text_Task)data
	if is_gone(r) do return nil
	documents := r.life.service.documents
	task.reference = documents.open(documents.data, task.resource)
	return base.promise_retain(task.reference)
}

@(private = "file")
task_model :: proc(task: ^Text_Task) -> ^ec.Text_Model {
	return task.reference.value.text_editor_model
}

@(private = "file")
step_apply_text :: proc(q: ^Step_Queue, _: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	r := run_of(q)
	if is_gone(r) || is_cancelled(r) do return nil
	s := r.life.service
	// Everything is checked before the first change, and nothing below waits.
	for task in r.tasks {
		model := task_model(task)
		if model == nil {
			fail_with(r, "%s was closed", task.resource)
			return nil
		}
		if task.reference.value.readonly {
			fail_with(r, "%s is read-only", task.resource)
			return nil
		}
		for edit in task.edits {
			expected, ok := edit.version_id.?
			if ok && task.was_open && ec.text_model_get_version_id(model) != expected {
				fail_changed(r, task.resource)
				return nil
			}
		}
		if !task_prepare(task, r.allocator) {
			fail_with(r, "Overlapping ranges are not allowed: %s", task.resource)
			return nil
		}
	}

	all_open := true
	for task in r.tasks do all_open &&= task.was_open
	if len(r.tasks) == 1 && all_open {
		task := r.tasks[0]
		if len(task.edits) > 0 {
			before := r.options.undo_stop_before.? or_else true if r.is_single else true
			after := r.options.undo_stop_after.? or_else true if r.is_single else true
			apply_with_undo_stops(r, task, before, after)
			append(&r.touched, task.resource)
			r.applied = true
		}
		report_progress(r, 1)
		steps_push(q, step_texts_saved)
		return nil
	}

	// Several documents, or one that will be closed again: an element that can open them for an undo.
	context.allocator = heap()
	parts := make([dynamic]^ec.Single_Model_Edit_Stack_Element, r.allocator)
	for task in r.tasks {
		if len(task.edits) == 0 do continue
		ec.text_model_push_stack_element(task_model(task))
		append(&parts, ec.single_model_edit_stack_element_create(r.label, r.code, task_model(task), selections_of(r, task_model(task)), heap()))
	}
	if len(parts) > 0 {
		element := ec.multi_model_edit_stack_element_create(r.label, r.code, parts[:], heap())
		element.confirm_before_undo = r.options.confirm_before_undo
		ec.multi_model_edit_stack_element_set_delegate(element, {s.life, prepare_undo_redo})
		platform.undo_redo_service_push_element(s.services.undo_redo, element, &r.group.group, r.source)
		for task in r.tasks {
			if len(task.edits) == 0 do continue
			task_apply(r, task)
			append(&r.touched, task.resource)
		}
		ec.multi_model_edit_stack_element_close(element)
		r.applied = true
	}
	report_progress(r, len(r.tasks))

	steps_push(q, step_texts_saved)
	for i := len(r.tasks) - 1; i >= 0; i -= 1 {
		if !r.tasks[i].was_open && len(r.tasks[i].edits) > 0 do steps_push(q, step_save_document, r.tasks[i])
	}
	return nil
}

@(private = "file")
step_save_document :: proc(q: ^Step_Queue, data: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	r := run_of(q)
	model := task_model(cast(^Text_Task)data)
	if is_gone(r) || model == nil do return nil
	documents := r.life.service.documents
	return documents.save(documents.data, model)
}

@(private = "file")
step_texts_saved :: proc(q: ^Step_Queue, _: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	release_tasks(run_of(q))
	return nil
}

// Sorts the edits and drops those that change nothing. false if they overlap.
@(private = "file")
task_prepare :: proc(task: ^Text_Task, allocator: runtime.Allocator) -> bool {
	model := task_model(task)
	kept := make([dynamic]ec.Workspace_Text_Edit, 0, len(task.edits), allocator)
	new_eol: Maybe(ec.End_Of_Line_Sequence)
	for edit in task.edits {
		if edit.text_edit.eol != nil do new_eol = edit.text_edit.eol
		item := edit
		// No range: the whole document.
		item.text_edit.range = ec.text_model_get_full_model_range(model) if edit.text_edit.range == {} else ec.text_model_validate_range(model, edit.text_edit.range)
		if ec.range_is_empty(item.text_edit.range) && item.text_edit.text == "" && item.text_edit.eol == nil do continue
		item.text_edit.eol = nil
		append(&kept, item)
	}
	slice.stable_sort_by(kept[:], proc(a, b: ec.Workspace_Text_Edit) -> bool {
		return ec.range_compare_ranges_using_starts(a.text_edit.range, b.text_edit.range) < 0
	})
	for i in 1 ..< len(kept) {
		if ec.position_is_before(ec.range_get_start_position(kept[i].text_edit.range), ec.range_get_end_position(kept[i - 1].text_edit.range)) do return false
	}
	// The last one wins, and it goes last.
	if new_eol != nil && len(kept) > 0 do kept[len(kept) - 1].text_edit.eol = new_eol
	task.edits = kept
	return true
}

@(private = "file")
selections_of :: proc(r: ^Edit_Run, model: ^ec.Text_Model) -> []ec.Selection {
	hooks := &r.life.service.hooks
	return hooks.get_selections(hooks.data, model, r.allocator) if hooks.get_selections != nil else nil
}

// ModelEditTask.apply, and EditorEditTask.apply where the hook knows an editor.
@(private = "file")
task_apply :: proc(r: ^Edit_Run, task: ^Text_Task) {
	model := task_model(task)
	hooks := r.life.service.hooks
	new_eol := task.edits[len(task.edits) - 1].text_edit.eol
	if hooks.apply_in_editor == nil || !hooks.apply_in_editor(hooks.data, model, task.edits[:], r.options.reason) {
		operations := make([dynamic]ec.Identified_Single_Edit_Operation, 0, len(task.edits), r.allocator)
		for edit in task.edits {
			text := edit.text_edit.text
			if edit.insert_as_snippet && hooks.snippet_to_text != nil do text = hooks.snippet_to_text(hooks.data, text, r.allocator)
			if ec.range_is_empty(edit.text_edit.range) && text == "" do continue
			append(&operations, ec.Identified_Single_Edit_Operation{operation = ec.edit_operation_replace_move(edit.text_edit.range, text)})
		}
		if len(operations) > 0 do ec.text_model_push_edit_operations(model, nil, operations[:], {}, &r.group.group, r.options.reason, r.allocator)
	}
	if eol, ok := new_eol.?; ok do ec.text_model_push_eol(model, eol)
}

@(private = "file")
apply_with_undo_stops :: proc(r: ^Edit_Run, task: ^Text_Task, stop_before, stop_after: bool) {
	context.allocator = heap()
	model := task_model(task)
	undo_redo := r.life.service.services.undo_redo
	if stop_before do ec.text_model_push_stack_element(model)
	// Continues the last element if that is one of this model that is still open.
	last := platform.undo_redo_service_get_last_element(undo_redo, model.uri) if !stop_before else nil
	single := ec.single_model_edit_stack_element_create(r.label, r.code, model, selections_of(r, model), heap())
	if last != nil && last.type == .Resource && last.undo == single.undo && ec.single_model_edit_stack_element_can_append(cast(^ec.Single_Model_Edit_Stack_Element)last, model) {
		single.destroy(single)
		single = cast(^ec.Single_Model_Edit_Stack_Element)last
	} else {
		single.confirm_before_undo = r.options.confirm_before_undo
		platform.undo_redo_service_push_element(undo_redo, single, &r.group.group, r.source)
	}
	task_apply(r, task)
	if stop_after do ec.single_model_edit_stack_element_close(single)
}

// Editors save what they show themselves; the setting asks for it when an edit has touched several files.
@(private = "file")
step_auto_save :: proc(q: ^Step_Queue, _: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	r := run_of(q)
	s := r.life.service
	configuration := s.services.configuration
	enabled := platform.configuration_service_get_bool(configuration, FILES_REFACTORING_AUTO_SAVE, true) if configuration != nil else true
	unique := make([dynamic]base.Uri, r.allocator)
	for uri in r.touched do add_unique(&unique, uri)
	if !r.options.respect_auto_save_config || !enabled || len(unique) <= 1 do return nil
	for uri in unique {
		model := ec.model_service_get_model(s.models, uri)
		if model == nil || uri.scheme == base.SCHEMAS_UNTITLED || uri_key(uri, r.allocator) in r.outside do continue
		steps_push(q, step_auto_saved, handles_errors = true)
		steps_push(q, step_auto_save_one, new_clone(uri, r.allocator), true)
	}
	return nil
}

@(private = "file")
step_auto_save_one :: proc(q: ^Step_Queue, data: rawptr, waited: ^base.Promise_Header) -> ^base.Promise_Header {
	step_auto_saved(q, nil, waited)
	r := run_of(q)
	if r.life.service == nil do return nil
	s := r.life.service
	model := ec.model_service_get_model(s.models, (cast(^base.Uri)data)^)
	return s.documents.save(s.documents.data, model) if model != nil else nil
}

// The edit was made even if a document could not be saved.
@(private = "file")
step_auto_saved :: proc(q: ^Step_Queue, _: rawptr, waited: ^base.Promise_Header) -> ^base.Promise_Header {
	if waited != nil && waited.status == .Rejected do base.on_unexpected_error(waited.error)
	return nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Undo in closed documents

@(private = "file")
Undo_Documents :: struct {
	life:       ^Service_Life,
	references: []^base.Promise(^ec.Resolved_Text_Editor_Model),
}

@(private = "file")
Undo_Saving :: struct {
	reference: ^base.Promise(^ec.Resolved_Text_Editor_Model),
	saving:    ^base.Promise(struct{}),
}

// ModelUndoRedoParticipant.prepareUndoRedo: opens the documents of the element that are closed. When the undo is done, they are
// saved and closed again. A document that cannot be opened is left out, as upstream does: it may have been deleted.
@(private = "file")
prepare_undo_redo :: proc(data: rawptr, element: ^ec.Multi_Model_Edit_Stack_Element) -> platform.Undo_Redo_Preparation {
	context.allocator = heap()
	life := cast(^Service_Life)data
	s := life.service
	if s == nil do return nil
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	missing := ec.multi_model_edit_stack_element_get_missing_models(element, context.temp_allocator)
	if len(missing) == 0 do return nil
	d := new(Undo_Documents, heap())
	d.life = life_retain(life)
	d.references = make([]^base.Promise(^ec.Resolved_Text_Editor_Model), len(missing), heap())
	for uri, i in missing do d.references[i] = s.documents.open(s.documents.data, uri)
	opened := base.promise_all_settled(d.references)
	defer base.promise_release(opened)
	return base.promise_map(opened, d, proc(data: rawptr, _: []base.Promise_Result(^ec.Resolved_Text_Editor_Model)) -> (base.Disposable, base.Error) {
		return base.to_disposable(data, save_after_undo), nil
	})
}

@(private = "file")
save_after_undo :: proc(data: rawptr) {
	d := cast(^Undo_Documents)data
	for reference in d.references {
		s := d.life.service
		if s == nil || reference.status != .Resolved || reference.value.text_editor_model == nil {
			base.promise_release(reference)
			continue
		}
		u := new_clone(Undo_Saving{reference, s.documents.save(s.documents.data, reference.value.text_editor_model)}, heap())
		_ = base.promise_then(u.saving, u, proc(data: rawptr, _: struct{}, err: base.Error) {
			self := cast(^Undo_Saving)data
			if err != nil do base.on_unexpected_error(err)
			undo_saved(self)
		}, proc(data: rawptr) {undo_saved(cast(^Undo_Saving)data)})
	}
	delete(d.references, heap())
	life_release(d.life)
	free(d, heap())
}

@(private = "file")
undo_saved :: proc(u: ^Undo_Saving) {
	base.promise_release(u.saving)
	base.promise_release(u.reference)
	free(u, heap())
}

// ---------------------------------------------------------------------------------------------------------------------
// Custom edits

@(private = "file")
Custom_Element :: struct {
	using element: platform.Undo_Redo_Element,
	edits:         []ec.Custom_Edit, // owned with their uris
	uris:          []base.Uri,
}

// OpaqueEdits.
@(private = "file")
step_custom_edits :: proc(q: ^Step_Queue, data: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	r := run_of(q)
	group := (cast(^[]ec.Workspace_Edit_Entry)data)^
	context.allocator = heap()
	e := new(Custom_Element, heap())
	e.edits = make([]ec.Custom_Edit, len(group), heap())
	e.uris = make([]base.Uri, len(group), heap())
	for entry, i in group {
		e.edits[i] = entry.(ec.Custom_Edit)
		e.edits[i].resource = base.uri_clone(e.edits[i].resource, heap())
		e.edits[i].metadata = nil
		e.uris[i] = e.edits[i].resource
	}
	e.element = {
		type = .Workspace,
		resources = e.uris,
		label = r.label,
		code = r.code,
		confirm_before_undo = r.options.confirm_before_undo,
		undo = proc(raw: ^platform.Undo_Redo_Element) -> (^base.Promise(struct{}), base.Error) {
			return custom_run(cast(^Custom_Element)raw, true), nil
		},
		redo = proc(raw: ^platform.Undo_Redo_Element) -> (^base.Promise(struct{}), base.Error) {
			return custom_run(cast(^Custom_Element)raw, false), nil
		},
		destroy = proc(raw: ^platform.Undo_Redo_Element) {
			self := cast(^Custom_Element)raw
			for uri in self.uris do base.uri_destroy(uri, heap())
			delete(self.uris, heap())
			delete(self.edits, heap())
			free(self, heap())
		},
	}
	platform.undo_redo_service_push_element(r.life.service.services.undo_redo, e, &r.group.group, r.source)
	r.applied = true
	report_progress(r, len(group))
	return custom_run(e, false)
}

@(private = "file")
custom_run :: proc(e: ^Custom_Element, undo: bool) -> ^base.Promise(struct{}) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	promises := make([dynamic]^base.Promise(struct{}), context.temp_allocator)
	for i in 0 ..< len(e.edits) {
		edit := e.edits[len(e.edits) - 1 - i] if undo else e.edits[i]
		call := edit.undo if undo else edit.redo
		if call != nil do if p := call(edit.data); p != nil do append(&promises, p)
	}
	all := base.promise_all(promises[:])
	defer base.promise_release(all)
	for p in promises do base.promise_release(p)
	done := base.promise_create(struct{})
	out := base.promise_retain(done)
	_ = base.promise_then(all, done, proc(data: rawptr, _: []struct{}, err: base.Error) {
		self := cast(^base.Promise(struct{}))data
		if err != nil do base.promise_reject(self, err)
		else do base.promise_resolve(self, struct{}{})
		base.promise_release(self)
	})
	return out
}

// ---------------------------------------------------------------------------------------------------------------------
// Sequences

// Applies several edits of one document one after the other, each with its own undo stops: later steps refer to the text that the
// earlier ones left.
workspace_edit_service_apply_sequence :: proc(s: ^Workspace_Edit_Service, steps: []Edit_Step, options := Edit_Options{}) -> ^base.Promise(Edit_Result) {
	all := make([dynamic]ec.Workspace_Edit_Entry, heap())
	defer delete(all)
	resource: Maybe(base.Uri)
	for step in steps do for entry in step.edits {
		edit, is_text := entry.(ec.Workspace_Text_Edit)
		if !is_text do return base.promise_rejected(Edit_Result, base.error_create("applySequence only supports single-document text edits"))
		if first, ok := resource.?; !ok do resource = edit.resource
		else if first != edit.resource do return base.promise_rejected(Edit_Result, base.error_create("applySequence only supports edits targeting a single document"))
		append(&all, entry)
	}
	if len(all) == 0 do return base.promise_resolved(Edit_Result{"Made no edits", false})

	// Upstream does not group sequences: every stop can be undone by itself.
	own := options
	own.undo_redo_group_id = 0
	r := run_create(s, all[:], own)
	r.group.group = {}
	r.sequence = make([]Edit_Step, len(steps), r.allocator)
	next := 0
	for step, i in steps {
		r.sequence[i] = {r.edits[next:][:len(step.edits)], step.undo_stop_before, step.undo_stop_after}
		// Only the first step knows a version from before the sequence.
		if i > 0 do for &entry in r.sequence[i].edits do (&entry.(ec.Workspace_Text_Edit)).version_id = nil
		next += len(step.edits)
	}
	steps_push(r, step_run_sequence)
	steps_push(r, step_open_sequence)
	steps_push(r, step_check_targets)
	out := base.promise_retain(r.out)
	steps_start(r)
	return out
}

@(private = "file")
step_open_sequence :: proc(q: ^Step_Queue, _: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	r := run_of(q)
	if is_gone(r) || is_cancelled(r) do return nil
	make_tasks(r, r.edits)
	return step_open_document(q, r.tasks[0], nil)
}

@(private = "file")
step_run_sequence :: proc(q: ^Step_Queue, _: rawptr, _: ^base.Promise_Header) -> ^base.Promise_Header {
	r := run_of(q)
	if is_gone(r) || is_cancelled(r) do return nil
	task := r.tasks[0]
	model := task_model(task)
	if model == nil || task.reference.value.readonly {
		fail_with(r, "%s is read-only or was closed", task.resource)
		return nil
	}
	for edit in task.edits do if expected, ok := edit.version_id.?; ok && task.was_open && ec.text_model_get_version_id(model) != expected {
		fail_changed(r, task.resource)
		return nil
	}
	for step in r.sequence {
		clear(&task.edits)
		for entry in step.edits do append(&task.edits, entry.(ec.Workspace_Text_Edit))
		if !task_prepare(task, r.allocator) {
			fail_with(r, "Overlapping ranges are not allowed: %s", task.resource)
			break
		}
		if len(task.edits) == 0 do continue
		apply_with_undo_stops(r, task, step.undo_stop_before.? or_else true, step.undo_stop_after.? or_else true)
		r.applied = true
	}
	if !task.was_open && r.applied do steps_push(q, step_save_document, task)
	return nil
}
