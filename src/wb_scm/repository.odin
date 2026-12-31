// Written for Hypercode; behaviour follows vscode/extensions/git/src/repository.ts (MIT)
// One repository on the disk: its status, which is read again when files change, and its watchers. Main thread, except for the
// procedures of the refresh.
package wb_scm

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "hc:base"
import "hc:platform"
import "hc:trees"
import wb "hc:workbench"

Repository_Kind :: enum u8 {
	Repository,
	Submodule,
	Worktree,
}

Remote :: struct {
	name:      string,
	fetch_url: string,
	push_url:  string,
}

// What a file or folder of the explorer shows.
File_State :: struct {
	kind:       Change_Kind,
	group:      Group,
	is_ignored: bool,
	is_submodule: bool,
}

// A snapshot; it goes with the next one. All strings belong to its arena.
Status :: struct {
	arena:         runtime.Arena,
	head:          Head,
	changes:       [Group][]Change, // sorted by path
	too_many:      bool,
	stashes:       int,
	state:         Operation_State,
	progress:      string, // of a rebase: "3/7"
	state_name:    string, // the branch that is being rebased, or the commit that is being picked
	merge_message: string, // what git suggests for the next commit
	template:      string, // commit.template
	remotes:       []Remote,
	push_remote:   string, // of the branch, "" = none configured
	files:         map[string]File_State, // by path; folders without '/'
	folders:       map[string]File_State, // that have changes below them
	ignored:       []string, // folders end with '/'
	failure:       string, // why git could not read the repository
	is_unsafe:     bool, // it belongs to another user
}

Repository :: struct {
	refs:         int,
	scm:          ^Scm, // nil after it was closed
	root:         string, // absolute, without a '/' at the end
	name:         string,
	git_dir:      string,
	common_dir:   string,
	kind:         Repository_Kind,
	parent:       string, // the root of the repository that this submodule or worktree belongs to
	lanes:        ^Lanes,
	status:       ^Status, // nil until it was read for the first time
	on_did_change: base.Emitter(^Repository), // a new status

	refresh:      ^Flow,
	again:        bool,
	timer:        base.Timer,
	watchers:     [dynamic]Repository_Watcher,

	message:      string, // of the next commit, owned
	suggested:    string, // the last merge message that was put into the input, owned
	generation:   int, // counts the statuses
}

@(private)
Repository_Watcher :: struct {
	watcher:      ^platform.File_System_Watcher,
	subscription: base.Disposable,
}

@(private)
repository_create :: proc(s: ^Scm, root, git_dir, common_dir: string, kind: Repository_Kind, parent: string) -> ^Repository {
	r := wb.sh_new(Repository)
	r.refs = 1
	r.scm = s
	r.root, r.git_dir, r.common_dir, r.parent = wb.sh_clone(root), wb.sh_clone(git_dir), wb.sh_clone(common_dir), wb.sh_clone(parent)
	r.name = wb.sh_clone(base.posix_basename(root))
	r.kind = kind
	// Worktrees have an index of their own but share the branches: one lane for all is the simple and safe choice
	r.lanes = lanes_retain(common_dir)
	r.watchers.allocator = wb.sh_heap()
	key := message_key(r)
	if text, ok := platform.storage_service_get(s.w.services.storage, key, .Workspace); ok do r.message = wb.sh_clone(text)
	watch(r, r.root)
	if !path_is_inside(r.git_dir, r.root) do watch(r, r.git_dir)
	if r.common_dir != r.git_dir && !path_is_inside(r.common_dir, r.root) do watch(r, r.common_dir)
	repository_refresh_soon(r, 0)
	return r
}

@(private = "file")
message_key :: proc(r: ^Repository) -> string {return fmt.tprintf("scm.input:%s", r.root)}

@(private)
repository_retain :: proc(r: ^Repository) -> ^Repository {
	r.refs += 1
	return r
}

@(private)
repository_release :: proc(r: ^Repository) {
	if r == nil do return
	r.refs -= 1
	if r.refs > 0 do return
	status_destroy(r.status)
	lanes_release(r.lanes)
	for s in ([7]string{r.root, r.name, r.git_dir, r.common_dir, r.parent, r.message, r.suggested}) do wb.sh_drop(s)
	base.emitter_destroy(&r.on_did_change)
	delete(r.watchers)
	free(r, wb.sh_heap())
}

// It leaves the window. Its flows are cancelled; the rest goes with the last reference.
@(private)
repository_close :: proc(r: ^Repository) {
	wb.sh_clear_timer(&r.timer)
	for &w in r.watchers {
		base.dispose(&w.subscription)
		platform.file_system_watcher_destroy(w.watcher)
	}
	clear(&r.watchers)
	if s := r.scm; s != nil do for f in s.flows do if f.repo == r do flow_cancel(f)
	r.scm = nil
	repository_release(r)
}

@(private)
status_destroy :: proc(s: ^Status) {
	if s == nil do return
	arena := s.arena // `s` itself is in it
	runtime.arena_destroy(&arena)
}

@(private)
path_is_inside :: proc(path, folder: string) -> bool {
	return path == folder || folder == "/" || strings.has_prefix(path, folder) && len(path) > len(folder) && path[len(folder)] == '/'
}

// The path of a file relative to the root; false when it is not in the repository.
repository_relative :: proc(r: ^Repository, path: string) -> (relative: string, ok: bool) {
	if !path_is_inside(path, r.root) do return
	return strings.trim_prefix(path[len(r.root):], "/"), true
}

// In the temp allocator.
repository_absolute :: proc(r: ^Repository, relative: string, allocator := context.temp_allocator) -> string {
	return strings.concatenate({r.root, "/", relative}, allocator)
}

@(private)
repository_set_message :: proc(r: ^Repository, text: string) {
	if r.message == text do return
	wb.sh_assign(&r.message, text)
	if r.scm == nil do return
	storage := r.scm.w.services.storage
	if text == "" do platform.storage_service_remove(storage, message_key(r), .Workspace)
	else do platform.storage_service_store(storage, message_key(r), text, .Workspace, .Machine)
}

repository_change_count :: proc(r: ^Repository, group: Group) -> int {return len(r.status.changes[group]) if r.status != nil else 0}

// ---------------------------------------------------------------------------------------------------------------------
// Watching

@(private = "file")
watch :: proc(r: ^Repository, folder: string) {
	files := r.scm.w.services.files
	uri := base.uri_file(folder, context.temp_allocator)
	w := Repository_Watcher{watcher = platform.file_service_create_watcher(files, uri, {recursive = true})}
	w.subscription = base.subscribe(&w.watcher.on_did_change, r, proc(data: rawptr, e: ^platform.File_Changes_Event) {
		r := cast(^Repository)data
		if r.scm == nil || r.timer != 0 do return
		for list in ([3][]base.Uri{e.updated, e.added, e.deleted}) do for uri in list {
			if !matters(r, base.uri_fs_path(uri, context.temp_allocator)) do continue
			if wb.sh_bool(r.scm.w, "git.autorefresh", true) do repository_refresh_soon(r, 300)
			return
		}
	})
	append(&r.watchers, w)
}

// Whether a change of this file can change the status.
@(private = "file")
matters :: proc(r: ^Repository, path: string) -> bool {
	for directory in ([2]string{r.git_dir, r.common_dir}) do if path_is_inside(path, directory) {
		rest := strings.trim_prefix(path[len(directory):], "/")
		if rest == "" || strings.has_suffix(rest, ".lock") do return false
		for skipped in ([8]string{"objects", "logs", "lfs", "fsmonitor--daemon", "fsmonitor--daemon.ipc", "hooks", "COMMIT_EDITMSG", "gc.log"}) do if path_is_inside(rest, skipped) do return false
		// The repositories of submodules have watchers of their own
		if path_is_inside(rest, "modules") || path_is_inside(rest, "worktrees") do return false
		return true
	}
	relative, ok := repository_relative(r, path)
	if !ok do return false
	if strings.has_prefix(relative, ".watchman-cookie-") || strings.contains(relative, "/.watchman-cookie-") do return false
	if r.status != nil {
		if path_is_ignored(r.status, relative) do return false
		if r.kind == .Repository && relative == "" do return false
	}
	return true
}

@(private)
path_is_ignored :: proc(s: ^Status, relative: string) -> bool {
	for entry in s.ignored {
		if strings.has_suffix(entry, "/") {
			if strings.has_prefix(relative, entry) || relative == entry[:len(entry) - 1] do return true
		} else if relative == entry do return true
	}
	return false
}

// Reads the status again after `delay` milliseconds, once the window has the focus.
@(private)
repository_refresh_soon :: proc(r: ^Repository, delay: f64) {
	if r.scm == nil do return
	if delay == 0 {
		wb.sh_clear_timer(&r.timer)
		repository_refresh(r)
		return
	}
	if r.timer == 0 do r.timer = base.set_timeout(delay, r, proc(data: rawptr) {
		r := cast(^Repository)data
		r.timer = 0
		if r.scm != nil && r.scm.focused do repository_refresh(r)
		else do r.again = true
	})
}

// The window has the focus again.
@(private)
repository_catch_up :: proc(r: ^Repository) {
	if r.again && r.refresh == nil do repository_refresh(r)
}

@(private = "file")
Refresh :: struct {
	status: ^Status,
}

repository_refresh :: proc(r: ^Repository) {
	s := r.scm
	if s == nil || s.client.executable == "" || !wb.workspace_is_trusted(s.w) do return
	if r.refresh != nil {
		r.again = true
		return
	}
	r.again = false
	f := flow_create(s, r, refresh_run, refresh_done)
	f.is_quiet = true
	flow_args(f, Refresh)
	r.refresh = flow_start(f)
}

@(private = "file")
refresh_done :: proc(f: ^Flow) {
	r := f.repo
	r.refresh = nil
	status := (cast(^Refresh)f.data).status
	if r.scm == nil || status == nil {
		status_destroy(status)
		return
	}
	old := r.status
	r.status = status
	r.generation += 1
	// The message of a merge goes into the input, unless the user has written something else
	if status.merge_message != "" && (r.message == "" || r.message == r.suggested) {
		repository_set_message(r, status.merge_message)
		wb.sh_assign(&r.suggested, status.merge_message)
	} else if status.merge_message == "" && r.suggested != "" {
		if r.message == r.suggested do repository_set_message(r, "")
		wb.sh_assign(&r.suggested, "")
	}
	base.fire(&r.on_did_change, r)
	if r.scm != nil do scm_repository_changed(r.scm, r)
	status_destroy(old)
	if r.again && r.scm != nil do repository_refresh_soon(r, 100)
}

// ---------------------------------------------------------------------------------------------------------------------
// Reading the status, on the thread

@(private = "file")
refresh_run :: proc(f: ^Flow) {
	args := cast(^Refresh)f.data
	arena: runtime.Arena
	arena.backing_allocator = runtime.heap_allocator()
	s := new(Status, runtime.arena_allocator(&arena))
	s.arena = arena
	a := runtime.arena_allocator(&s.arena)
	args.status = s

	// While something writes, a half-done state is all that could be seen
	if !flow_hold(f, .Status) do return
	untracked := "--untracked-files=all"
	if f.settings.untracked == "hidden" do untracked = "--untracked-files=no"
	arguments := make([dynamic]string)
	append(&arguments, "status", "--porcelain=v2", "--branch", "-z", untracked, "--ignored=matching")
	if git_version_at_least(f.client, 2, 35) do append(&arguments, "--show-stash")
	if git_version_at_least(f.client, 2, 18) do append(&arguments, fmt.tprintf("--find-renames=%d%%", f.settings.similarity))
	if f.settings.ignore_submodules do append(&arguments, "--ignore-submodules")
	r := flow_git(f, {lane = .Status}, ..arguments[:])
	if r.failure == .Cancelled {
		status_destroy(s)
		args.status = nil
		return
	}
	if !r.ok {
		s.failure = git_failure_message(r, "The repository cannot be read")
		s.failure = strings.clone(s.failure, a)
		s.is_unsafe = git_error_of(r) == .Not_A_Safe_Repository
		return
	}
	config := string(flow_git(f, {lane = .Status}, "config", "-z", "--get-regexp", `^(remote\..*\.(url|pushurl)|branch\..*\.(remote|pushremote)|commit\.template)$`).stdout)
	read_state(f.git_dir, s, a)
	flow_let_go(f)

	parsed := parse_status(strings.clone(string(r.stdout), a), f.settings.status_limit, a)
	s.head = parsed.head
	s.stashes = parsed.stashes
	s.too_many = parsed.too_many
	s.ignored = parsed.ignored[:]
	for group in Group do s.changes[group] = parsed.changes[group][:]
	if !git_version_at_least(f.client, 2, 35) && s.head.oid != "" {
		text := flow_read(f, "stash", "list", "--format=%H")
		s.stashes = strings.count(text, "\n")
	}

	remotes := make([dynamic]Remote, a)
	branch_remote, branch_push := "", ""
	rest := config
	for key, value in next_config_entry(&rest) {
		if key == "commit.template" {
			path := value
			if strings.has_prefix(path, "~/") do for v in f.client.environment do if strings.has_prefix(v, "HOME=") do path = strings.concatenate({v[5:], path[1:]})
			if !strings.has_prefix(path, "/") do path = fmt.tprintf("%s/%s", f.root, path)
			if bytes, err := os.read_entire_file(path, a); err == nil && len(bytes) < 1 << 16 do s.template = string(bytes)
			continue
		}
		section, _, tail := strings.partition(key, ".")
		dot := strings.last_index_byte(tail, '.')
		if dot < 0 do continue
		name, field := tail[:dot], tail[dot + 1:]
		if section == "branch" {
			if name != s.head.name || name == "" do continue
			if field == "remote" do branch_remote = value
			else do branch_push = value
			continue
		}
		index := -1
		for other, i in remotes do if other.name == name do index = i
		if index < 0 {
			index = len(remotes)
			append(&remotes, Remote{name = strings.clone(name, a)})
		}
		remote := &remotes[index]
		if field == "pushurl" do remote.push_url = strings.clone(value, a)
		else if remote.fetch_url == "" do remote.fetch_url = strings.clone(value, a)
	}
	for &remote in remotes do if remote.push_url == "" do remote.push_url = remote.fetch_url
	s.remotes = remotes[:]
	s.push_remote = strings.clone(branch_push if branch_push != "" else branch_remote, a)

	s.files.allocator, s.folders.allocator = a, a
	for group in ([4]Group{.Index, .Untracked, .Working_Tree, .Merge}) do for c in s.changes[group] {
		state := File_State{kind = c.kind, group = c.group, is_submodule = c.is_submodule}
		path := strings.trim_suffix(c.path, "/")
		s.files[path] = state
		if c.kind == .Deleted do continue // upstream does not color the folders of a deleted file
		for slash := strings.last_index_byte(path, '/'); slash > 0; slash = strings.last_index_byte(path[:slash], '/') {
			folder := path[:slash]
			old, known := s.folders[folder]
			if known && file_state_weight(old) >= file_state_weight(state) do continue
			s.folders[folder] = state
		}
	}
}

// Which state wins for a folder.
@(private)
file_state_weight :: proc(s: File_State) -> int {
	if s.group == .Merge do return 4
	#partial switch s.kind {
	case .Modified, .Type_Changed, .Renamed: return 2
	case .Untracked, .Added, .Intent_To_Add, .Copied: return 1
	}
	return 1
}

// Which operation was interrupted, from the files that git leaves behind.
@(private = "file")
read_state :: proc(git_dir: string, s: ^Status, a: runtime.Allocator) {
	read :: proc(git_dir, name: string) -> (text: string, ok: bool) {
		bytes, err := os.read_entire_file(fmt.tprintf("%s/%s", git_dir, name), context.temp_allocator)
		return strings.trim_space(string(bytes)), err == nil
	}
	short :: proc(oid: string) -> string {return oid[:min(len(oid), 8)]}
	wants_message := true
	if name, ok := read(git_dir, "rebase-merge/head-name"); ok {
		s.state = .Rebase
		s.state_name = strings.clone(strings.trim_prefix(name, "refs/heads/"), a)
		done, _ := read(git_dir, "rebase-merge/msgnum")
		end, _ := read(git_dir, "rebase-merge/end")
		if done != "" && end != "" do s.progress = fmt.aprintf("%s/%s", done, end, allocator = a)
	} else if other, is_apply := read(git_dir, "rebase-apply/head-name"); is_apply {
		s.state = .Rebase
		s.state_name = strings.clone(strings.trim_prefix(other, "refs/heads/"), a)
		done, _ := read(git_dir, "rebase-apply/next")
		end, _ := read(git_dir, "rebase-apply/last")
		if done != "" && end != "" do s.progress = fmt.aprintf("%s/%s", done, end, allocator = a)
	} else if _, is_mail := read(git_dir, "rebase-apply/applying"); is_mail {
		s.state = .Apply_Mailbox
	} else if head, is_merge := read(git_dir, "MERGE_HEAD"); is_merge {
		s.state = .Merge
		s.state_name = strings.clone(short(head), a)
	} else if picked, is_pick := read(git_dir, "CHERRY_PICK_HEAD"); is_pick {
		s.state = .Cherry_Pick
		s.state_name = strings.clone(short(picked), a)
	} else if reverted, is_revert := read(git_dir, "REVERT_HEAD"); is_revert {
		s.state = .Revert
		s.state_name = strings.clone(short(reverted), a)
	} else {
		wants_message = false
	}
	message, has_message := read(git_dir, "MERGE_MSG")
	if !has_message do message, has_message = read(git_dir, "SQUASH_MSG")
	if has_message || wants_message do s.merge_message = strings.clone(without_comments(message), a)
}

// Lines that begin with '#' are git's explanations.
@(private)
without_comments :: proc(text: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		if strings.has_prefix(line, "#") do continue
		strings.write_string(&b, line)
		strings.write_byte(&b, '\n')
	}
	return strings.trim_space(strings.to_string(b))
}

// ---------------------------------------------------------------------------------------------------------------------
// For the explorer

File_Decoration :: struct {
	badge:         string, // one letter; "" for folders
	tooltip:       string,
	color_id:      string, // of the theme
	strikethrough: bool,
	is_ignored:    bool,
}

// What the explorer, tabs and pickers show for a file or folder. False: nothing. Strings are static.
file_decoration :: proc(w: ^wb.Workbench, path: string, is_directory: bool) -> (d: File_Decoration, ok: bool) {
	s := scm_of(w)
	if s == nil || !wb.sh_bool(w, "git.decorations.enabled", true) do return
	r := scm_repository_of_path(s, path)
	if r == nil || r.status == nil do return
	relative, _ := repository_relative(r, path)
	if relative == "" do return
	if state, found := r.status.files[relative]; found {
		_, text := change_letter(state.kind, state.group)
		if is_directory && !state.is_submodule do return {tooltip = "Contains changes", color_id = change_color(state)}, true
		letter, _ := change_letter(state.kind, state.group)
		return {letter if !state.is_submodule else "S", text, change_color(state), change_is_deletion(state.kind), false}, true
	}
	if is_directory do if state, found := r.status.folders[relative]; found do return {tooltip = "Contains changes", color_id = change_color(state)}, true
	if path_is_ignored(r.status, relative) do return {tooltip = "Ignored", color_id = IGNORED_RESOURCE, is_ignored = true}, true
	return
}

// Fires when decorations may be different. nil without the feature.
file_decorations_changed :: proc(w: ^wb.Workbench) -> ^base.Emitter(struct{}) {
	s := scm_of(w)
	return &s.on_did_change_decorations if s != nil else nil
}

// The status of all changed files below a folder, for the git status of package `trees`. Paths are relative to the folder.
git_status_entries :: proc(w: ^wb.Workbench, folder: string, allocator := context.allocator) -> []trees.Git_Status_Entry {
	list := make([dynamic]trees.Git_Status_Entry, allocator)
	s := scm_of(w)
	if s == nil do return list[:]
	for r in s.repos do if r.status != nil && (path_is_inside(r.root, folder) || path_is_inside(folder, r.root)) {
		add :: proc(list: ^[dynamic]trees.Git_Status_Entry, r: ^Repository, folder, path: string, status: trees.Git_Status, allocator: runtime.Allocator) {
			absolute := repository_absolute(r, path)
			if !path_is_inside(absolute, folder) || len(absolute) <= len(folder) + 1 do return
			append(list, trees.Git_Status_Entry{path = strings.clone(absolute[len(folder) + 1:], allocator), status = status})
		}
		for path, state in r.status.files {
			status := trees.Git_Status.Modified
			#partial switch state.kind {
			case .Added, .Intent_To_Add, .Copied: status = .Added
			case .Deleted, .Both_Deleted, .Deleted_By_Them, .Deleted_By_Us: status = .Deleted
			case .Renamed: status = .Renamed
			case .Untracked: status = .Untracked
			}
			add(&list, r, folder, path, status, allocator)
		}
		for path in r.status.ignored do add(&list, r, folder, path, .Ignored, allocator)
	}
	return list[:]
}

@(private)
change_is_deletion :: proc(kind: Change_Kind) -> bool {
	#partial switch kind {
	case .Deleted, .Both_Deleted, .Deleted_By_Them, .Deleted_By_Us: return true
	}
	return false
}

// The letter and its meaning.
@(private)
change_letter :: proc(kind: Change_Kind, group: Group) -> (letter, text: string) {
	switch kind {
	case .Modified: return "M", "Index Modified" if group == .Index else "Modified"
	case .Added: return "A", "Index Added"
	case .Deleted: return "D", "Index Deleted" if group == .Index else "Deleted"
	case .Renamed: return "R", "Index Renamed" if group == .Index else "Renamed"
	case .Copied: return "C", "Index Copied"
	case .Type_Changed: return "T", "Type Changed"
	case .Untracked: return "U", "Untracked"
	case .Intent_To_Add: return "A", "Intent to Add"
	case .Both_Deleted: return "!", "Conflict: Both Deleted"
	case .Added_By_Us: return "!", "Conflict: Added By Us"
	case .Deleted_By_Them: return "!", "Conflict: Deleted By Them"
	case .Added_By_Them: return "!", "Conflict: Added By Them"
	case .Deleted_By_Us: return "!", "Conflict: Deleted By Us"
	case .Both_Added: return "!", "Conflict: Both Added"
	case .Both_Modified: return "!", "Conflict: Both Modified"
	}
	return "", ""
}

@(private)
change_color :: proc(s: File_State) -> string {
	if s.is_submodule do return SUBMODULE_RESOURCE
	if s.group == .Merge do return CONFLICTING_RESOURCE
	#partial switch s.kind {
	case .Deleted: return STAGE_DELETED_RESOURCE if s.group == .Index else DELETED_RESOURCE
	case .Added, .Intent_To_Add: return ADDED_RESOURCE
	case .Renamed, .Copied: return RENAMED_RESOURCE
	case .Untracked: return UNTRACKED_RESOURCE
	}
	return STAGE_MODIFIED_RESOURCE if s.group == .Index else MODIFIED_RESOURCE
}
