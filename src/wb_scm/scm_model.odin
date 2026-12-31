// Written for Hypercode; behaviour follows vscode/extensions/git/src/model.ts (MIT)
// The source control of a window: finds the repositories of its folders and keeps track of them. Nothing here starts git before the
// user trusts the folder, because the configuration of a repository can name programs that git runs.
package wb_scm

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:platform"
import wb "hc:workbench"

FEATURE_ID :: "workbench.scm"
GIT_SCHEME :: "git"

Scm_State :: enum u8 {
	Starting, // looks for git and repositories
	Disabled, // the setting git.enabled
	Untrusted,
	No_Git,
	Old_Git,
	Ready,
}

Scm :: struct {
	w:                         ^wb.Workbench,
	state:                     Scm_State,
	client:                    Git_Client,
	repos:                     [dynamic]^Repository, // sorted by root; references
	selected:                  ^Repository, // borrowed from `repos`; nil when there are none
	focused:                   bool, // the window has the focus
	flows:                     [dynamic]^Flow, // that are running

	on_did_change_state:       base.Emitter(struct{}), // the state, the repositories or the selection
	on_did_change:             base.Emitter(^Repository), // the status of a repository
	on_did_change_busy:        base.Emitter(struct{}),
	on_did_change_decorations: base.Emitter(struct{}),

	scan:                      ^Flow,
	scan_again:                bool,
	scan_timer:                base.Timer,
	closed:                    [dynamic]string, // roots that the user has closed, owned
	parents:                   [dynamic]string, // roots above the open folder that wait for the user, owned
	unsafe:                    [dynamic]string, // folders that git refuses because of their owner, owned
	probed:                    map[string]struct{}, // folders of open files that were looked at, owned
	fetch_timer:               base.Timer,
	when_found:                proc(s: ^Scm),
	is_restoring:              bool,

	view:                      ^Scm_View, // while it exists
	repositories:              ^Repositories_View,
	history:                   ^History_View,
	file_history:              ^File_History_View,
	status_bar:                Scm_Status_Bar,
	quick_diffs:               [dynamic]^Quick_Diff,
	blame:                     Blame_Annotations,
	keys:                      Scm_Keys,
	store:                     base.Disposable_Store,
}

@(private)
Scm_Keys :: struct {
	state, count, operation, has_remotes, has_upstream, has_head, has_stash, changes, staged, is_busy: platform.Context_Key,
}

// nil before the feature was created.
scm_of :: proc(w: ^wb.Workbench) -> ^Scm {return cast(^Scm)wb.feature_instance(w, FEATURE_ID)}

@(private)
scm_create :: proc(_: rawptr, w: ^wb.Workbench) -> rawptr {
	s := wb.sh_new(Scm)
	h := wb.sh_heap()
	s.w = w
	s.focused = true
	s.repos.allocator, s.flows.allocator, s.closed.allocator, s.parents.allocator, s.unsafe.allocator = h, h, h, h, h
	s.quick_diffs.allocator, s.probed.allocator, s.store.items.allocator = h, h, h

	keys := w.services.context_keys
	key :: platform.context_key_service_create_key
	s.keys = {
		state        = key(keys, "git.state", "starting"),
		count        = key(keys, "gitOpenRepositoryCount", f64(0)),
		operation    = key(keys, "gitOperation", ""),
		has_remotes  = key(keys, "gitHasRemotes", false),
		has_upstream = key(keys, "gitHasUpstream", false),
		has_head     = key(keys, "gitHasHead", false),
		has_stash    = key(keys, "gitHasStash", false),
		changes      = key(keys, "gitChangeCount", f64(0)),
		staged       = key(keys, "gitStagedCount", f64(0)),
		is_busy      = key(keys, "gitIsBusy", false),
	}

	base.store_add(&s.store, wb.text_files_register_content_provider(wb.editors_of(w).files, GIT_SCHEME, {data = s, provide = provide_revision}))
	base.store_add(&s.store, base.subscribe(&w.trust.management.on_did_change_trust, s, proc(data: rawptr, _: bool) {scm_restart(cast(^Scm)data)}))
	base.store_add(&s.store, base.subscribe(&w.services.workspace.on_did_change_workspace_folders, s, proc(data: rawptr, _: platform.Workspace_Folders_Change_Event) {scm_scan(cast(^Scm)data)}))
	base.store_add(&s.store, base.subscribe(&w.on_did_change_focus, s, proc(data: rawptr, focused: bool) {
		s := cast(^Scm)data
		s.focused = focused
		if focused do for r in s.repos do repository_catch_up(r)
	}))
	base.store_add(&s.store, base.subscribe(&w.services.files.on_did_files_change, s, on_files_change))
	base.store_add(&s.store, base.subscribe(&w.services.configuration.on_did_change_configuration, s, on_settings_change))
	base.store_add(&s.store, base.subscribe(&w.editors.on_did_active_editor_change, s, proc(data: rawptr, _: struct{}) {look_at_active_file(cast(^Scm)data)}))
	quick_diff_start(s)
	blame_start(s)
	status_bar_start(s)
	scm_restart(s)
	return s
}

@(private)
scm_destroy :: proc(instance: rawptr) {
	s := cast(^Scm)instance
	h := wb.sh_heap()
	base.store_destroy(&s.store)
	wb.sh_clear_timer(&s.scan_timer)
	wb.sh_clear_timer(&s.fetch_timer)
	status_bar_stop(s)
	blame_stop(s)
	quick_diff_stop(s)
	s.selected = nil
	for r in s.repos do repository_close(r)
	delete(s.repos)
	// Their threads may still be busy. They end by themselves and find that the window has gone
	for f in s.flows {
		flow_cancel(f)
		f.scm = nil
	}
	delete(s.flows)
	for list in ([3][dynamic]string{s.closed, s.parents, s.unsafe}) {
		for text in list do delete(text, h)
		delete(list)
	}
	for path in s.probed do delete(path, h)
	delete(s.probed)
	git_client_destroy(&s.client)
	base.emitter_destroy(&s.on_did_change_state)
	base.emitter_destroy(&s.on_did_change)
	base.emitter_destroy(&s.on_did_change_busy)
	base.emitter_destroy(&s.on_did_change_decorations)
	free(s, h)
}

@(private = "file")
set_state :: proc(s: ^Scm, state: Scm_State) {
	s.state = state
	names := [Scm_State]string{.Starting = "starting", .Disabled = "disabled", .Untrusted = "untrusted", .No_Git = "noGit", .Old_Git = "oldGit", .Ready = "ready"}
	platform.context_key_set(s.keys.state, names[state])
	scm_update_keys(s)
	base.fire(&s.on_did_change_state, struct{}{})
	base.fire(&s.on_did_change_decorations, struct{}{})
}

// Begins again: after a change of trust or of the settings, or because the user has installed git.
@(private)
scm_restart :: proc(s: ^Scm) {
	close_all(s)
	if !wb.sh_bool(s.w, "git.enabled", true) {
		set_state(s, .Disabled)
		return
	}
	if !wb.workspace_is_trusted(s.w) {
		set_state(s, .Untrusted)
		return
	}
	set_state(s, .Starting)
	find_git(s)
}

@(private = "file")
find_git :: proc(s: ^Scm) {
	p := wb.application_shell_environment()
	defer base.promise_release(p)
	_ = base.promise_then(p, rawptr(uintptr(s.w.id)), proc(data: rawptr, environment: []string, _: base.Error) {
		w := wb.application_get_window(int(uintptr(data)))
		if w == nil do return
		if s := scm_of(w); s != nil do git_client_find(s, environment)
	})
}

@(private)
scm_git_found :: proc(s: ^Scm) {
	if then := s.when_found; then != nil {
		s.when_found = nil
		if s.client.executable != "" do then(s)
		else do scm_notify(s, .Error, "Git was not found. Install it or set its path in the setting git.path.")
	}
	if s.state == .Disabled || s.state == .Untrusted do return
	if s.client.executable == "" {
		set_state(s, .No_Git)
		return
	}
	if !git_version_is_supported(s.client) {
		set_state(s, .Old_Git)
		return
	}
	scm_scan(s)
}

// For what works without a repository, also in a window that has not looked for git yet.
@(private)
scm_need_git :: proc(s: ^Scm, then: proc(s: ^Scm)) {
	s.when_found = then
	find_git(s)
}

@(private = "file")
close_all :: proc(s: ^Scm) {
	s.selected = nil
	repos := s.repos
	s.repos = {}
	s.repos.allocator = wb.sh_heap()
	for r in repos do repository_close(r)
	delete(repos)
	if s.scan != nil do flow_cancel(s.scan)
}

@(private = "file")
on_settings_change :: proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
	s := cast(^Scm)data
	if wb.sh_affects(e, "git.enabled", "git.path") {
		scm_restart(s)
		return
	}
	if wb.sh_affects(e, "git.autoRepositoryDetection", "git.detectSubmodules", "git.detectWorktrees", "git.repositoryScanMaxDepth", "git.repositoryScanIgnoredFolders", "git.scanRepositories", "git.ignoredRepositories", "git.openRepositoryInParentFolders") do scm_scan(s)
	if wb.sh_affects(e, "git.untrackedChanges", "git.ignoreSubmodules", "git.statusLimit", "git.similarityThreshold") do for r in s.repos do repository_refresh(r)
	if wb.sh_affects(e, "git.autofetch", "git.autofetchPeriod") do schedule_fetch(s)
	if wb.sh_affects(e, "git.decorations.enabled") do base.fire(&s.on_did_change_decorations, struct{}{})
	if wb.sh_affects(e, "git.countBadge", "scm") do base.fire(&s.on_did_change_state, struct{}{})
}

// A repository appears or goes away.
@(private = "file")
on_files_change :: proc(data: rawptr, e: ^platform.File_Changes_Event) {
	s := cast(^Scm)data
	if s.state != .Ready || s.scan_timer != 0 do return
	found := false
	for list in ([2][]base.Uri{e.added, e.deleted}) do for uri in list do if base.resources_basename(uri) == ".git" do found = true
	if !found do return
	s.scan_timer = base.set_timeout(500, s, proc(data: rawptr) {
		s := cast(^Scm)data
		s.scan_timer = 0
		scm_scan(s)
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Repositories

@(private)
scm_repository_of_path :: proc(s: ^Scm, path: string) -> (best: ^Repository) {
	for r in s.repos do if path_is_inside(path, r.root) && (best == nil || len(r.root) > len(best.root)) do best = r
	return
}

// Only for files on the disk.
@(private)
scm_repository_of :: proc(s: ^Scm, uri: base.Uri) -> ^Repository {
	if uri.scheme != "file" do return nil
	return scm_repository_of_path(s, base.uri_fs_path(uri, context.temp_allocator))
}

@(private)
scm_find :: proc(s: ^Scm, root: string) -> ^Repository {
	for r in s.repos do if r.root == root do return r
	return nil
}

@(private)
scm_select :: proc(s: ^Scm, r: ^Repository) {
	if r == nil || s.selected == r do return
	s.selected = r
	if !s.is_restoring do platform.storage_service_store(s.w.services.storage, "scm.selectedRepository", r.root, .Workspace, .Machine)
	scm_update_keys(s)
	base.fire(&s.on_did_change_state, struct{}{})
}

@(private)
scm_update_keys :: proc(s: ^Scm) {
	k := s.keys
	set :: platform.context_key_set
	set(k.count, f64(len(s.repos)))
	r := s.selected
	status := r.status if r != nil else nil
	if status == nil {
		set(k.operation, "")
		for key in ([5]platform.Context_Key{k.has_remotes, k.has_upstream, k.has_head, k.has_stash, k.is_busy}) do set(key, false)
		set(k.changes, f64(0))
		set(k.staged, f64(0))
		return
	}
	names := [Operation_State]string{.None = "", .Merge = "merge", .Rebase = "rebase", .Cherry_Pick = "cherryPick", .Revert = "revert", .Apply_Mailbox = "am"}
	set(k.operation, names[status.state])
	set(k.has_remotes, len(status.remotes) > 0)
	set(k.has_upstream, status.head.upstream != "" && status.head.has_counts)
	set(k.has_head, status.head.oid != "")
	set(k.has_stash, status.stashes > 0)
	set(k.changes, f64(len(status.changes[.Working_Tree]) + len(status.changes[.Untracked]) + len(status.changes[.Merge])))
	set(k.staged, f64(len(status.changes[.Index])))
	set(k.is_busy, scm_is_busy(s, r))
}

@(private)
scm_repository_changed :: proc(s: ^Scm, r: ^Repository) {
	if r == s.selected do scm_update_keys(s)
	if r.status.is_unsafe do note_unsafe(s, r.root)
	base.fire(&s.on_did_change, r)
	base.fire(&s.on_did_change_decorations, struct{}{})
	revisions_changed(s, r)
}

// Whether something that the user has started is running.
@(private)
scm_is_busy :: proc(s: ^Scm, r: ^Repository) -> bool {
	for f in s.flows do if f.title != "" && f.repo == r do return true
	return false
}

// What is running, for the status bar; "" for nothing.
@(private)
scm_running_title :: proc(s: ^Scm, r: ^Repository) -> string {
	for f in s.flows do if f.title != "" && f.repo == r do return f.title
	return ""
}

@(private)
scm_busy_changed :: proc(s: ^Scm, r: ^Repository) {
	if r == s.selected do platform.context_key_set(s.keys.is_busy, scm_is_busy(s, r))
	base.fire(&s.on_did_change_busy, struct{}{})
}

@(private)
scm_notify :: proc(s: ^Scm, severity: base.Severity, message: string) {
	n := s.w.services.notification
	#partial switch severity {
	case .Error: platform.notification_service_error(n, message)
	case .Warning: platform.notification_service_warn(n, message)
	case: platform.notification_service_info(n, message)
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// The search for repositories

@(private = "file")
Found :: struct {
	root, git_dir, common_dir, parent: string,
	kind:                              Repository_Kind,
}

@(private = "file")
Scan :: struct {
	folders:          []string, // of the window
	extra:            []string, // from git.scanRepositories
	skipped:          []string, // names of folders that are not looked into
	depth:            int,
	subfolders:       bool,
	submodules:       int, // at most; 0 = do not look
	worktrees:        int,
	found:            [dynamic]Found,
	parents:          [dynamic]Found, // the folder is only a part of them
	unsafe:           [dynamic]string,
}

@(private)
scm_scan :: proc(s: ^Scm) {
	if s.client.executable == "" || s.state != .Starting && s.state != .Ready || !wb.workspace_is_trusted(s.w) do return
	if s.scan != nil {
		s.scan_again = true
		return
	}
	s.scan_again = false
	f := flow_create(s, nil, scan_run, scan_done)
	f.is_quiet = true
	a := flow_args(f, Scan)
	folders := make([dynamic]string, f.allocator)
	extra := make([dynamic]string, f.allocator)
	for folder in s.w.workspace.folders do if folder.uri.scheme == "file" do append(&folders, strings.trim_right(base.uri_fs_path(folder.uri, f.allocator), "/"))
	for path in setting_texts(s.w, "git.scanRepositories", context.temp_allocator) {
		if base.path_is_absolute(path) {
			// Outside of the folder that the user trusts is out of reach
			for folder in folders do if path_is_inside(path, folder) do append(&extra, flow_text(f, path))
		} else {
			for folder in folders {
				joined := base.path_join(folder, path, allocator = f.allocator)
				if path_is_inside(joined, folder) do append(&extra, joined)
			}
		}
	}
	for folder in s.probed do append(&extra, flow_text(f, folder))
	a.folders, a.extra = folders[:], extra[:]
	a.skipped = setting_texts(s.w, "git.repositoryScanIgnoredFolders", f.allocator)
	a.depth = int(wb.sh_number(s.w, "git.repositoryScanMaxDepth", 1))
	detection := wb.sh_string(s.w, "git.autoRepositoryDetection", "true")
	a.subfolders = detection == "true" || detection == "subFolders"
	if wb.sh_bool(s.w, "git.detectSubmodules", true) do a.submodules = int(wb.sh_number(s.w, "git.detectSubmodulesLimit", 10))
	if wb.sh_bool(s.w, "git.detectWorktrees") do a.worktrees = int(wb.sh_number(s.w, "git.detectWorktreesLimit", 50))
	s.scan = flow_start(f)
}

// Finds the repository of an open file when it lies deeper than the search goes.
@(private = "file")
look_at_active_file :: proc(s: ^Scm) {
	if s.state != .Ready && s.state != .Starting || s.client.executable == "" || !wb.workspace_is_trusted(s.w) do return
	detection := wb.sh_string(s.w, "git.autoRepositoryDetection", "true")
	if detection != "true" && detection != "openEditors" do return
	path := active_file(s.w)
	for folder in s.w.workspace.folders {
		if path == "" || folder.uri.scheme != "file" do continue
		root := strings.trim_right(base.uri_fs_path(folder.uri, context.temp_allocator), "/")
		if !path_is_inside(path, root) do continue
		for at := strings.last_index_byte(path, '/'); at > len(root); at = strings.last_index_byte(path[:at], '/') {
			inside := path[:at]
			if inside in s.probed || scm_find(s, inside) != nil do return
			if !os.exists(fmt.tprintf("%s/.git", inside)) do continue
			s.probed[wb.sh_clone(inside)] = {}
			scm_scan(s)
			return
		}
	}
}

@(private = "file")
scan_run :: proc(f: ^Flow) {
	a := cast(^Scan)f.data
	for folder in a.folders {
		probe(f, a, folder)
		if a.subfolders do look_below(f, a, folder, a.depth)
	}
	for path in a.extra do probe(f, a, path)

	// Submodules and worktrees of what was found, also those of submodules
	for i := 0; i < len(a.found); i += 1 {
		if flow_is_cancelled(f) do return
		r := a.found[i]
		if a.submodules > 0 && os.exists(fmt.tprintf("%s/.gitmodules", r.root)) {
			result := flow_git(f, {lane = .Read, directory = r.root}, "config", "--file", ".gitmodules", "-z", "--get-regexp", `^submodule\..*\.path$`)
			rest := string(result.stdout)
			count := 0
			for _, value in next_config_entry(&rest) {
				if count >= a.submodules do break
				// The file belongs to the repository: a path must not lead out of it
				path := base.path_normalize(fmt.tprintf("%s/%s", r.root, value))
				path = strings.trim_right(path, "/")
				if path == r.root || !path_is_inside(path, r.root) || !os.exists(fmt.tprintf("%s/.git", path)) do continue
				probe(f, a, path, .Submodule, r.root)
				count += 1
			}
		}
		if a.worktrees > 0 && r.kind != .Worktree {
			for tree, n in list_worktrees(f, r.root) {
				if n >= a.worktrees do break
				path := strings.trim_right(tree.path, "/")
				if tree.is_bare || tree.is_prunable || path == r.root do continue
				for folder in a.folders do if path_is_inside(path, folder) {
					probe(f, a, path, .Worktree, r.root)
					break
				}
			}
		}
	}
}

@(private)
list_worktrees :: proc(f: ^Flow, root: string) -> []Worktree {
	zero := git_version_at_least(f.client, 2, 36)
	arguments := [?]string{"worktree", "list", "--porcelain", "-z"}
	r := flow_git(f, {lane = .Read, directory = root}, ..arguments[:4 if zero else 3])
	return parse_worktrees(string(r.stdout), 0 if zero else '\n', f.allocator)
}

@(private = "file")
look_below :: proc(f: ^Flow, a: ^Scan, folder: string, depth: int) {
	if depth == 0 || flow_is_cancelled(f) do return
	entries, err := os.read_all_directory_by_path(folder, f.allocator)
	if err != nil do return
	outer: for e in entries {
		if e.type != .Directory || e.name == ".git" do continue
		for name in a.skipped do if name == e.name do continue outer
		path := fmt.tprintf("%s/%s", folder, e.name)
		if os.exists(fmt.tprintf("%s/.git", path)) do probe(f, a, path)
		look_below(f, a, path, depth - 1)
	}
}

// Asks git for the repository that a folder is in.
@(private = "file")
probe :: proc(f: ^Flow, a: ^Scan, folder: string, kind := Repository_Kind.Repository, parent := "") {
	r := flow_git(f, {lane = .Read, directory = folder}, "rev-parse", "--show-toplevel", "--show-prefix", "--git-dir", "--git-common-dir")
	if !r.ok {
		if git_error_of(r) == .Not_A_Safe_Repository do append(&a.unsafe, folder)
		return
	}
	rest := string(r.stdout)
	top, _ := next_field(&rest, '\n')
	prefix, _ := next_field(&rest, '\n')
	git_dir, _ := next_field(&rest, '\n')
	common, _ := next_field(&rest, '\n')
	absolute :: proc(folder, path: string) -> string {
		joined := path if base.path_is_absolute(path) else fmt.tprintf("%s/%s", folder, path)
		return strings.trim_right(base.path_normalize(joined), "/")
	}
	if base.IS_WINDOWS do top = base.path_normalize(top)
	found := Found{root = top, git_dir = absolute(folder, git_dir), common_dir = absolute(folder, common), kind = kind, parent = parent}
	// git resolves symbolic links. Keep the path that the user has opened
	inside := strings.trim_right(prefix, "/")
	if inside == "" do found.root = folder
	else if strings.has_suffix(folder, fmt.tprintf("/%s", inside)) do found.root = folder[:len(folder) - len(inside) - 1]
	if found.git_dir != found.common_dir && kind == .Repository && strings.contains(found.git_dir, "/worktrees/") do found.kind = .Worktree
	for other in a.found do if other.root == found.root do return
	if inside != "" {
		for other in a.parents do if other.root == found.root do return
		for window_folder in a.folders do if path_is_inside(found.root, window_folder) {
			append(&a.found, found)
			return
		}
		append(&a.parents, found)
		return
	}
	append(&a.found, found)
}

@(private = "file")
scan_done :: proc(f: ^Flow) {
	s := f.scm
	if s == nil do return
	s.scan = nil
	a := cast(^Scan)f.data
	if flow_is_cancelled(f) || s.state != .Starting && s.state != .Ready {
		if s.scan_again do scm_scan(s)
		return
	}
	ignored := setting_texts(s.w, "git.ignoredRepositories", context.temp_allocator)
	parent_mode := wb.sh_string(s.w, "git.openRepositoryInParentFolders", "prompt")
	wanted := make([dynamic]Found, context.temp_allocator)
	contains :: proc(list: []string, text: string) -> bool {return slice.contains(list, text)}
	for found in a.found do if !contains(ignored, found.root) && !contains(s.closed[:], found.root) do append(&wanted, found)
	for text in s.parents do delete(text, wb.sh_heap())
	clear(&s.parents)
	for found in a.parents {
		if contains(ignored, found.root) || contains(s.closed[:], found.root) do continue
		allowed := platform.storage_service_get_boolean(s.w.services.storage, fmt.tprintf("git.parentRepository:%s", found.root), .Workspace)
		if parent_mode == "always" || allowed do append(&wanted, found)
		else if parent_mode == "prompt" do append(&s.parents, wb.sh_clone(found.root))
	}

	changed := false
	#reverse for r, i in s.repos {
		stays := false
		for found in wanted do if found.root == r.root && found.git_dir == r.git_dir do stays = true
		if stays do continue
		ordered_remove(&s.repos, i)
		if s.selected == r do s.selected = nil
		repository_close(r)
		changed = true
	}
	for found in wanted do if scm_find(s, found.root) == nil {
		append(&s.repos, repository_create(s, found.root, found.git_dir, found.common_dir, found.kind, found.parent))
		changed = true
	}
	if changed do slice.stable_sort_by(s.repos[:], proc(a, b: ^Repository) -> bool {return a.root < b.root})
	for folder in a.unsafe do note_unsafe(s, folder)
	if s.selected == nil && len(s.repos) > 0 {
		s.is_restoring = true
		root := platform.storage_service_get(s.w.services.storage, "scm.selectedRepository", .Workspace)
		best := scm_find(s, root)
		if best == nil do for r in s.repos do if best == nil || len(r.root) < len(best.root) do best = r
		scm_select(s, best)
		s.is_restoring = false
	}
	set_state(s, .Ready)
	schedule_fetch(s)
	if len(s.parents) > 0 do ask_about_parent(s)
	look_at_active_file(s)
	if s.scan_again do scm_scan(s)
}

// The repositories above the open folder: their configuration belongs to a place that the user has not opened.
@(private = "file")
ask_about_parent :: proc(s: ^Scm) {
	root := s.parents[0]
	key := fmt.tprintf("git.askedAboutParent:%s", root)
	if platform.storage_service_get_boolean(s.w.services.storage, key, .Workspace) do return
	platform.storage_service_store(s.w.services.storage, key, true, .Workspace, .Machine)
	n := s.w.services.notification
	id := rawptr(uintptr(s.w.id))
	n.prompt(
		n.data,
		.Info,
		fmt.tprintf("A git repository was found in a parent folder of the open folder: \"%s\". Would you like to open it?", root),
		{
			{label = "Open Repository", data = id, run = proc(data: rawptr) {scm_open_parents(int(uintptr(data)), false)}},
			{label = "Always", data = id, run = proc(data: rawptr) {scm_open_parents(int(uintptr(data)), true)}},
			{label = "Never", is_secondary = true, data = id, run = proc(data: rawptr) {
				if w := wb.application_get_window(int(uintptr(data))); w != nil do setting_write(w, "git.openRepositoryInParentFolders", "never")
			}},
		},
		{},
		nil,
		nil,
	)
}

@(private)
scm_open_parents :: proc(window: int, always: bool) {
	w := wb.application_get_window(window)
	if w == nil do return
	s := scm_of(w)
	if s == nil do return
	if always do setting_write(w, "git.openRepositoryInParentFolders", "always")
	for root in s.parents do platform.storage_service_store(w.services.storage, fmt.tprintf("git.parentRepository:%s", root), true, .Workspace, .Machine)
	scm_scan(s)
}

@(private)
setting_write :: proc(w: ^wb.Workbench, key: string, value: base.Js_Value) {
	p := platform.configuration_service_update_value(w.services.configuration, key, value)
	base.promise_release(p)
}

@(private)
setting_value :: proc(w: ^wb.Workbench, key: string) -> base.Js_Value {
	return platform.configuration_service_get_value(w.services.configuration, key)
}

// git's check of the owner stays in force. The user can make an exception with a command of their own.
@(private = "file")
note_unsafe :: proc(s: ^Scm, folder: string) {
	if slice.contains(s.unsafe[:], folder) do return
	append(&s.unsafe, wb.sh_clone(folder))
	scm_offer_safe_command(s, folder)
}

@(private)
scm_offer_safe_command :: proc(s: ^Scm, folder: string) {
	Copy :: struct {
		window: int,
		text:   string,
	}
	quoted, _ := strings.replace_all(folder, "'", `'\''`, context.temp_allocator)
	c := wb.sh_new(Copy)
	c^ = {s.w.id, strings.concatenate({"git config --global --add safe.directory '", quoted, "'"}, wb.sh_heap())}
	n := s.w.services.notification
	n.prompt(
		n.data,
		.Warning,
		fmt.tprintf("The repository in \"%s\" belongs to another user, so git does not use it: its configuration can start programs. If you trust that user, add an exception in a terminal and look for repositories again.", folder),
		{
			{label = "Copy Command", keep_open = true, data = c, run = proc(data: rawptr) {
				c := cast(^Copy)data
				w := wb.application_get_window(c.window)
				if w != nil do platform.clipboard_service_write_text(w.services.clipboard, base.string_to_utf16(c.text, context.temp_allocator))
			}},
			{label = "Look Again", data = c, run = proc(data: rawptr) {
				if w := wb.application_get_window((cast(^Copy)data).window); w != nil do if s := scm_of(w); s != nil {
					for text in s.unsafe do delete(text, wb.sh_heap())
					clear(&s.unsafe)
					for r in s.repos do repository_refresh(r)
					scm_scan(s)
				}
			}},
		},
		{},
		c,
		proc(data: rawptr) {
			c := cast(^Copy)data
			wb.sh_drop(c.text)
			free(c, wb.sh_heap())
		},
	)
}

@(private)
scm_close_repository :: proc(s: ^Scm, r: ^Repository) {
	append(&s.closed, wb.sh_clone(r.root))
	scm_scan(s)
}

@(private)
scm_reopen_closed :: proc(s: ^Scm) {
	for text in s.closed do delete(text, wb.sh_heap())
	clear(&s.closed)
	scm_open_parents(s.w.id, false)
}

// Fetching now and then, if the user has asked for it. Nobody is asked for a password.
@(private = "file")
schedule_fetch :: proc(s: ^Scm) {
	wb.sh_clear_timer(&s.fetch_timer)
	mode := wb.sh_string(s.w, "git.autofetch", "false")
	if mode == "false" || s.state != .Ready do return
	period := max(wb.sh_number(s.w, "git.autofetchPeriod", 180), 30)
	s.fetch_timer = base.set_timeout(period * 1000, s, proc(data: rawptr) {
		s := cast(^Scm)data
		s.fetch_timer = 0
		if s.focused do for r in s.repos do if r.status != nil && len(r.status.remotes) > 0 && r.status.state == .None && !scm_is_busy(s, r) {
			f := flow_create(s, r, proc(f: ^Flow) {
				arguments := make([dynamic]string)
				append(&arguments, "fetch", "--no-auto-gc" if git_version_at_least(f.client, 2, 11) else "--quiet")
				if f.settings.prune do append(&arguments, "--prune")
				if (cast(^bool)f.data)^ do append(&arguments, "--all")
				flow_git(f, {lane = .Network}, ..arguments[:])
			})
			f.is_quiet = true
			flow_args(f, bool)^ = wb.sh_string(s.w, "git.autofetch") == "all"
			flow_start(f)
		}
		schedule_fetch(s)
	})
}
