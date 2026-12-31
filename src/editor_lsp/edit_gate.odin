// Written for Hypercode: upstream trusts its extensions, but language servers are untrusted
// Finds the parts of an edit that leave the folders of the workspace.
package editor_lsp

import "base:runtime"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

@(private = "file")
Gate_Target :: struct {
	path:      string, // absolute and normalized; "" = no file
	is_entry:  bool, // the edit moves or removes the directory entry, not what a link behind it leads to
	is_inside: bool, // by its name
}

@(private = "file")
Gate_Job :: struct {
	arena:   runtime.Arena,
	folders: []string,
	targets: []Gate_Target,
	outside: []bool,
}

// What an edit writes to, in the order of the result of check_targets.
@(private)
Edit_Target :: struct {
	resource: base.Uri,
	is_entry: bool,
}

// For each target whether it is outside of all workspace folders: by its name, or because a symbolic link on the way leads outside.
// Without folders everything is outside, and so is everything that is no file. The folders themselves count as outside when
// they would be moved or removed. The result is borrowed from the promise.
@(private)
check_targets :: proc(services: ^platform.Services, targets: []Edit_Target) -> ^base.Promise([]bool) {
	job := new(Gate_Job, heap())
	job.arena.backing_allocator = heap()
	allocator := runtime.arena_allocator(&job.arena)
	job.outside = make([]bool, len(targets), heap())
	folders := make([dynamic]string, allocator)
	if services.workspace != nil {
		for folder in services.workspace.get_workspace(services.workspace.data).folders {
			if folder.uri.scheme != "file" do continue
			uri := base.resources_normalize_path(folder.uri, allocator)
			append(&folders, base.uri_fs_path(base.resources_remove_trailing_path_separator(uri, allocator = allocator), allocator))
		}
	}
	job.folders = folders[:]
	job.targets = make([]Gate_Target, len(targets), allocator)
	for target, i in targets {
		if target.resource.scheme != "file" || target.resource.authority != "" do continue
		uri := base.resources_normalize_path(target.resource, allocator)
		uri = base.resources_remove_trailing_path_separator(uri, allocator = allocator)
		path := base.uri_fs_path(uri, allocator)
		if !base.path_is_absolute(path) || strings.index_byte(path, 0) >= 0 do continue
		job.targets[i] = {path = path, is_entry = target.is_entry, is_inside = is_in_folders(job.folders, path, target.is_entry)}
	}
	return base.promise_from_job(job, proc(data: rawptr, _: ^base.Job) -> ([]bool, base.Error) {
		self := cast(^Gate_Job)data
		// The arena belongs to this thread until the job has ended.
		allocator := runtime.arena_allocator(&self.arena)
		real_folders := make([dynamic]string, allocator)
		for folder in self.folders do if resolved, ok := resolve_real_path(folder, allocator); ok do append(&real_folders, resolved)
		for target, i in self.targets {
			self.outside[i] = true
			if target.path == "" || !target.is_inside do continue
			path, ok := target.path, true
			if target.is_entry {
				slash := strings.last_index_byte(target.path, '/')
				parent: string
				parent, ok = resolve_real_path(target.path[:slash + 1 if base.IS_WINDOWS && slash == 2 else slash] if slash > 0 else "/", allocator)
				if base.IS_WINDOWS do parent = strings.trim_suffix(parent, "/") // "c:/"
				path = strings.concatenate({parent, target.path[slash:]}, allocator)
			} else {
				path, ok = resolve_real_path(target.path, allocator)
			}
			if ok do self.outside[i] = !is_in_folders(real_folders[:], path, target.is_entry)
		}
		return self.outside, nil
	}, proc(data: rawptr) {
		self := cast(^Gate_Job)data
		runtime.arena_destroy(&self.arena)
		free(self, heap())
	}, nil, proc(value: []bool) {delete(value, heap())})
}

// The case counts even where the file system ignores it: a wrong guess only leads to a question.
@(private = "file")
is_in_folders :: proc(folders: []string, path: string, below: bool) -> bool {
	for given in folders {
		folder := strings.trim_suffix(given, "/") if base.IS_WINDOWS else given // "c:/"
		if path == folder && !below do return true
		if folder == "/" do return path != "/"
		if len(path) > len(folder) + 1 && strings.has_prefix(path, folder) && path[len(folder)] == '/' do return true
	}
	return false
}

// ---------------------------------------------------------------------------------------------------------------------

Edit_Confirmation_Kind :: enum u8 {
	// The edit would change files that do not belong to the workspace.
	Outside_Workspace,
	// The language server wants the user to look at these changes first, and there is no preview.
	Needs_Confirmation,
}

// Borrowed for the call.
Edit_Confirmation :: struct {
	kind:         Edit_Confirmation_Kind,
	label:        string, // of the whole edit
	resources:    []base.Uri,
	descriptions: []string, // what the server says about the changes, if anything
}

// Asks the user. The promise may take its time; false gives up the whole edit.
Edit_Confirm_Hook :: struct {
	data: rawptr,
	call: proc(data: rawptr, confirmation: Edit_Confirmation) -> ^base.Promise(bool),
}

// The hook that asks with the dialog service. `services` is borrowed and must have a dialog service by then.
edit_confirm_with_dialog :: proc(services: ^platform.Services) -> Edit_Confirm_Hook {
	return {services, proc(data: rawptr, confirmation: Edit_Confirmation) -> ^base.Promise(bool) {
		s := cast(^platform.Services)data
		if s.dialog == nil do return base.promise_resolved(false)
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		MAX_LISTED :: 10
		b := strings.builder_make(context.temp_allocator)
		for description in confirmation.descriptions {
			strings.write_string(&b, description)
			strings.write_byte(&b, '\n')
		}
		for resource, i in confirmation.resources {
			if i == MAX_LISTED {
				strings.write_string(&b, "...")
				break
			}
			strings.write_string(&b, base.uri_fs_path(resource, context.temp_allocator) if resource.scheme == "file" else base.uri_to_string(resource, true, context.temp_allocator))
			strings.write_byte(&b, '\n')
		}
		message := "Do you want to apply these changes?"
		if confirmation.kind == .Outside_Workspace do message = "This edit changes files outside of the workspace. Do you want to allow it?"
		asked := s.dialog.confirm(s.dialog.data, {
			base_options = {type = .Warning, title = confirmation.label, message = message, detail = strings.trim_space(strings.to_string(b))},
			primary_button = "Apply",
		})
		defer base.promise_release(asked)
		return base.promise_map(asked, nil, proc(_: rawptr, result: platform.Confirmation_Result) -> (bool, base.Error) {return result.confirmed, nil})
	}}
}

// Every file that an entry writes to.
@(private)
collect_targets :: proc(entry: ec.Workspace_Edit_Entry, targets: ^[dynamic]Edit_Target) {
	switch e in entry {
	case ec.Workspace_Text_Edit: append(targets, Edit_Target{e.resource, false})
	case ec.Workspace_File_Edit:
		options := e.options.? or_else {}
		old, has_old := e.old_resource.?
		new_, has_new := e.new_resource.?
		if has_old && !options.copy do append(targets, Edit_Target{old, true})
		if has_new do append(targets, Edit_Target{new_, has_old})
	case ec.Custom_Edit: // changes no file
	}
}
