// Written for Hypercode; behaviour follows vscode/extensions/git/src/{commands,repository}.ts (MIT)
// What the user does with changes: staging, discarding, committing and stashing.
package wb_scm

import "core:fmt"
import "core:os"
import "core:strings"
import "hc:base"
import "hc:platform"
import wb "hc:workbench"

// A flow that the user has asked for, in the given or else the selected repository. nil when that is not possible now.
@(private)
action_create :: proc(s: ^Scm, repo: ^Repository, title: string, run: proc(f: ^Flow), done: proc(f: ^Flow) = nil) -> ^Flow {
	r := repo if repo != nil else s.selected
	if s.state != .Ready || r == nil || r.scm == nil || !wb.workspace_is_trusted(s.w) do return nil
	f := flow_create(s, r, run, done)
	f.title = title
	return f
}

@(private)
Path_Args :: struct {
	paths:   []string,
	changes: []Change,
	flag:    bool,
	text:    string,
}

@(private)
copy_changes :: proc(f: ^Flow, changes: []Change) -> []Change {
	result := make([]Change, len(changes), f.allocator)
	for c, i in changes {
		result[i] = c
		result[i].path = flow_text(f, c.path)
		result[i].original = flow_text(f, c.original)
	}
	return result
}

// "a", "b" and 3 more
@(private)
name_list :: proc(names: []string, limit := 10) -> string {
	b := strings.builder_make()
	for name, i in names {
		if i == limit {
			fmt.sbprintf(&b, "\nand %d more", len(names) - limit)
			break
		}
		if i > 0 do strings.write_byte(&b, '\n')
		strings.write_string(&b, name)
	}
	return strings.to_string(b)
}

// ---------------------------------------------------------------------------------------------------------------------
// Staging

@(private)
stage_changes :: proc(s: ^Scm, r: ^Repository, changes: []Change) {
	f := action_create(s, r, "Staging Changes", stage_run)
	if f == nil do return
	a := flow_args(f, Path_Args)
	a.changes = copy_changes(f, changes)
	flow_start(f)
}

@(private = "file")
stage_run :: proc(f: ^Flow) {
	a := cast(^Path_Args)f.data
	paths := make([dynamic]string)
	removed := make([dynamic]string)
	marked := make([dynamic]string)
	for c in a.changes {
		#partial switch c.kind {
		case .Deleted_By_Them, .Deleted_By_Us:
			ours := c.kind == .Deleted_By_Them
			message := fmt.tprintf("File \"%s\" was deleted by %s and modified by %s.\n\nWhat would you like to do?", base.posix_basename(c.path), "them" if ours else "us", "us" if ours else "them")
			switch flow_choose(f, message, c.path, "Keep Our Version" if ours else "Keep Their Version", "Delete File") {
			case 0: append(&paths, c.path)
			case 1: append(&removed, c.path)
			case: return
			}
			continue
		case .Both_Deleted:
			append(&removed, c.path)
			continue
		}
		append(&paths, c.path)
		if c.group == .Merge && has_conflict_markers(fmt.tprintf("%s/%s", f.root, c.path)) do append(&marked, c.path)
	}
	if len(marked) > 0 {
		message := fmt.tprintf("Are you sure you want to stage %d files with merge conflicts?", len(marked)) if len(marked) > 1 else fmt.tprintf("Are you sure you want to stage %s with merge conflicts?", base.posix_basename(marked[0]))
		if !flow_confirm(f, message, name_list(marked[:]), "&&Stage") do return
	}
	if !flow_hold(f, .Write) do return
	if len(paths) > 0 && !flow_check(f, flow_git(f, {paths = paths[:]}, "add", "-A"), "The changes were not staged") do return
	if len(removed) > 0 do flow_check(f, flow_git(f, {paths = removed[:]}, "rm", "-q"), "The files were not deleted")
}

@(private)
has_conflict_markers :: proc(path: string) -> bool {
	bytes, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return false
	rest := string(bytes)
	for line in strings.split_lines_iterator(&rest) {
		if strings.has_prefix(line, "<<<<<<< ") || strings.has_prefix(line, ">>>>>>> ") do return true
	}
	return false
}

@(private)
unstage_paths :: proc(s: ^Scm, r: ^Repository, paths: []string) {
	f := action_create(s, r, "Unstaging Changes", proc(f: ^Flow) {
		a := cast(^Path_Args)f.data
		flow_check(f, unstage(f, a.paths), "The changes were not unstaged")
	})
	if f == nil do return
	flow_args(f, Path_Args).paths = flow_texts(f, paths)
	flow_start(f)
}

@(private)
unstage :: proc(f: ^Flow, paths: []string) -> Git_Result {
	if f.head.oid == "" {
		if len(paths) == 0 do return flow_git(f, {lane = .Write}, "rm", "-q", "--cached", "-r", "--ignore-unmatch", "--", ".")
		return flow_git(f, {lane = .Write, paths = paths}, "rm", "-q", "--cached", "-r")
	}
	if len(paths) == 0 do return flow_git(f, {lane = .Write}, "reset", "-q", "HEAD", "--")
	return flow_git(f, {lane = .Write, paths = paths}, "reset", "-q", "HEAD")
}

// Applies a part of a diff: to the index, or in reverse to the index or the files.
@(private)
apply_patch :: proc(f: ^Flow, patch: []u8, to_index, reverse: bool) -> Git_Result {
	arguments := make([dynamic]string)
	append(&arguments, "apply", "--whitespace=nowarn")
	if to_index do append(&arguments, "--cached")
	if reverse do append(&arguments, "--reverse")
	append(&arguments, "-")
	return flow_git(f, {lane = .Write, stdin = patch}, ..arguments[:])
}

// ---------------------------------------------------------------------------------------------------------------------
// Discarding

@(private)
discard_changes :: proc(s: ^Scm, r: ^Repository, changes: []Change) {
	f := action_create(s, r, "Discarding Changes", discard_run)
	if f == nil do return
	flow_args(f, Path_Args).changes = copy_changes(f, changes)
	flow_start(f)
}

@(private = "file")
discard_run :: proc(f: ^Flow) {
	a := cast(^Path_Args)f.data
	tracked, untracked, added, submodules, names := make([dynamic]string), make([dynamic]string), make([dynamic]string), make([dynamic]string), make([dynamic]string)
	only_deleted := true
	for c in a.changes {
		if c.group == .Merge || c.group == .Index do continue
		append(&names, c.path)
		if c.kind != .Deleted do only_deleted = false
		#partial switch c.kind {
		case .Untracked: append(&untracked, strings.trim_suffix(c.path, "/"))
		case .Intent_To_Add: append(&added, c.path)
		case: append(&submodules if c.is_submodule else &tracked, c.path)
		}
	}
	if len(names) == 0 do return
	to_trash := len(untracked) + len(added)

	// The question names the files, and what cannot be brought back
	message, detail, button: string
	switch {
	case only_deleted:
		message = fmt.tprintf("Are you sure you want to restore \"%s\"?", base.posix_basename(names[0])) if len(names) == 1 else fmt.tprintf("Are you sure you want to restore %d files?", len(names))
		detail = name_list(names[:])
		button = "&&Restore File" if len(names) == 1 else "&&Restore Files"
	case to_trash == len(names):
		message = fmt.tprintf("Are you sure you want to delete the following untracked file: \"%s\"?", base.posix_basename(names[0])) if len(names) == 1 else fmt.tprintf("Are you sure you want to delete the %d untracked files?", len(names))
		detail = fmt.tprintf("%s\n\nYou can restore %s from the Trash.", name_list(names[:]), "this file" if len(names) == 1 else "these files")
		button = "&&Move to Trash"
	case:
		message = fmt.tprintf("Are you sure you want to discard changes in \"%s\"?", base.posix_basename(names[0])) if len(names) == 1 else fmt.tprintf("Are you sure you want to discard ALL changes in %d files?", len(names))
		trash_note := fmt.tprintf("\n%d untracked files go to the Trash.", to_trash) if to_trash > 0 else ""
		detail = fmt.tprintf("%s\n\nThis is IRREVERSIBLE: the changes of the tracked files will be FOREVER LOST.%s", name_list(names[:]), trash_note)
		button = "&&Discard File" if len(names) == 1 else fmt.tprintf("&&Discard All %d Files", len(names))
	}
	if !flow_confirm(f, message, detail, button) do return

	if len(tracked) > 0 && !flow_check(f, flow_git(f, {lane = .Write, paths = tracked[:]}, "checkout", "-q"), "The changes were not discarded") do return
	if len(submodules) > 0 && !flow_check(f, flow_git(f, {lane = .Write, paths = submodules[:], may_ask = true}, "submodule", "update"), "The submodules were not reset") do return
	if len(added) > 0 {
		if !flow_check(f, flow_git(f, {lane = .Write, paths = added[:]}, "rm", "-q", "--cached"), "The changes were not discarded") do return
		append(&untracked, ..added[:])
	}
	if len(untracked) > 0 do flow_trash(f, untracked[:])
}

@(private = "file")
Trash :: struct {
	paths:  []string,
	next:   int,
	failed: string,
}

// Moves files to the Trash. When that is impossible they stay.
@(private)
flow_trash :: proc(f: ^Flow, relative: []string) -> bool {
	t := Trash{paths = relative}
	f.is_write = true
	flow_wait(f, &t, trash_next)
	if t.failed != "" {
		f.failed = true
		flow_notify(f, .Error, "\"%s\" could not be moved to the Trash and was not deleted.", t.failed)
	}
	return t.failed == "" && t.next == len(t.paths)
}

@(private = "file")
trash_next :: proc(f: ^Flow, slot: rawptr) {
	t := cast(^Trash)slot
	if t.next >= len(t.paths) || f.scm == nil {
		flow_answer(f)
		return
	}
	path := fmt.tprintf("%s/%s", f.root, t.paths[t.next])
	p := platform.file_service_delete(f.scm.w.services.files, base.uri_file(path, context.temp_allocator), {recursive = true, use_trash = true})
	defer base.promise_release(p)
	f.pending = base.promise_then(p, f, proc(data: rawptr, _: struct{}, err: base.Error) {
		f := cast(^Flow)data
		t := cast(^Trash)f.slot
		if err != nil {
			t.failed = t.paths[t.next]
			flow_answer(f)
			return
		}
		t.next += 1
		trash_next(f, t)
	}, flow_answer)
}

// Discards a part of the changes of a file. `patch` is the whole diff of the file from the index to the disk.
@(private)
Patch_Args :: struct {
	patch:             []u8, // what to apply
	to_index, reverse: bool,
	question, detail:  string, // "" = do not ask
	button:            string,
	failure:           string,
}

@(private)
apply_part :: proc(s: ^Scm, r: ^Repository, title: string, args: Patch_Args, data: rawptr = nil, done: proc(f: ^Flow) = nil) {
	f := action_create(s, r, title, proc(f: ^Flow) {
		a := cast(^Patch_Args)f.data
		if a.question != "" && !flow_confirm(f, a.question, a.detail, a.button) do return
		flow_check(f, apply_patch(f, a.patch, a.to_index, a.reverse), a.failure)
	}, done)
	if f == nil do return
	a := flow_args(f, Patch_Args)
	a^ = args
	a.patch = make([]u8, len(args.patch), f.allocator)
	copy(a.patch, args.patch)
	a.question, a.detail, a.button, a.failure = flow_text(f, args.question), flow_text(f, args.detail), flow_text(f, args.button), flow_text(f, args.failure)
	flow_start(f)
}

// ---------------------------------------------------------------------------------------------------------------------
// Unsaved documents

@(private = "file")
Unsaved :: struct {
	paths: []string, // only these, nil = all of the repository
	names: [dynamic]string,
	next:  int,
	ok:    bool,
}

// Offers to save documents with changes before git looks at the files. False: the user cancelled or saving failed.
@(private)
flow_save_documents :: proc(f: ^Flow, setting: string, action: string, staged_only: []string = nil) -> bool {
	Read :: struct {
		using unsaved: Unsaved,
		setting, mode: string,
	}
	u := Read{setting = setting}
	u.paths = staged_only
	u.names.allocator = f.allocator
	flow_sync(f, &u, proc(f: ^Flow, data: rawptr) {
		u := cast(^Read)data
		u.mode = flow_text(f, wb.sh_string(f.scm.w, u.setting, "always"))
		for file in wb.editors_of(f.scm.w).files.list do if file.dirty && file.kind == .File && path_is_inside(file.path, f.root) do append(&u.names, flow_text(f, strings.trim_prefix(file.path[len(f.root):], "/")))
	})
	if u.mode == "never" do return true
	if u.mode == "staged" || staged_only != nil {
		kept := make([dynamic]string)
		for name in u.names do for path in staged_only do if path == name do append(&kept, name)
		u.names = kept
	}
	if len(u.names) == 0 do return true
	message := fmt.tprintf("The following file has unsaved changes which won't be included if you %s: %s.\n\nWould you like to save it first?", action, base.posix_basename(u.names[0])) if len(u.names) == 1 else fmt.tprintf("There are %d unsaved files.\n\nWould you like to save them before you %s?", len(u.names), action)
	switch flow_choose(f, message, name_list(u.names[:]), "&&Save & Continue", "Continue &&Without Saving") {
	case 0:
	case 1: return true
	case: return false
	}
	flow_wait(f, &u, proc(f: ^Flow, slot: rawptr) {save_next(f, slot)})
	return u.ok
}

@(private = "file")
save_next :: proc(f: ^Flow, slot: rawptr) {
	u := cast(^Unsaved)slot
	if f.scm == nil {
		flow_answer(f)
		return
	}
	for u.next < len(u.names) {
		path := fmt.tprintf("%s/%s", f.root, u.names[u.next])
		file := wb.text_files_get(wb.editors_of(f.scm.w).files, base.uri_file(path, context.temp_allocator))
		u.next += 1
		if file == nil || !file.dirty do continue
		p := wb.text_file_save(file)
		defer base.promise_release(p)
		f.pending = base.promise_then(p, f, proc(data: rawptr, saved: bool, err: base.Error) {
			f := cast(^Flow)data
			if saved && err == nil do save_next(f, f.slot)
			else do flow_answer(f)
		}, flow_answer)
		return
	}
	u.ok = true
	flow_answer(f)
}

// ---------------------------------------------------------------------------------------------------------------------
// Committing

@(private)
Commit_Options :: struct {
	message:                                  string,
	all, amend, sign_off, no_verify, empty:   bool,
	staged_only:                              bool, // do not offer to stage
	then:                                     string, // "push" or "sync"; "" = the setting
	keep_message:                             bool, // the message did not come from the input
}

@(private)
commit :: proc(s: ^Scm, r: ^Repository, options: Commit_Options) {
	f := action_create(s, r, "Committing", commit_run)
	if f == nil do return
	o := flow_args(f, Commit_Options)
	o^ = options
	if o.message == "" && !o.keep_message do o.message = f.repo.message
	o.message = flow_text(f, o.message)
	flow_start(f)
}

@(private = "file")
commit_run :: proc(f: ^Flow) {
	o := cast(^Commit_Options)f.data
	if !flow_save_documents(f, "git.promptToSaveFilesBeforeCommit", "commit") do return

	r := flow_git(f, {lane = .Status}, "status", "--porcelain=v2", "--branch", "-z", "--untracked-files=normal")
	if !flow_check(f, r, "The repository cannot be read") do return
	now := parse_status(string(r.stdout), 0, f.allocator)
	staged, tracked, untracked := len(now.changes[.Index]), len(now.changes[.Working_Tree]), len(now.changes[.Untracked])
	state := flow_operation(f)
	if len(now.changes[.Merge]) > 0 {
		flow_notify(f, .Warning, "There are merge conflicts. Resolve and stage them before you commit.")
		return
	}

	if git_name_is_protected(now.head.name, f.settings.branch_protection) {
		choice := 0
		switch f.settings.branch_protection_prompt {
		case "alwaysCommit":
		case "alwaysCommitToNewBranch": choice = 1
		case: choice = flow_choose(f, "You are trying to commit to a protected branch and you might not have permission to push your commits to the remote.\n\nHow would you like to proceed?", now.head.name, "&&Commit Anyway", "Commit to a &&New Branch")
		}
		switch choice {
		case 0:
		case 1:
			name, ok := ask_branch_name(f, "")
			if !ok || !flow_check(f, flow_git(f, {lane = .Write}, "checkout", "-q", "-b", name, "--no-track"), "The branch was not created") do return
			now.head.upstream = ""
		case: return
		}
	}

	all := o.all
	if staged == 0 && !all && !o.empty && !o.staged_only && (tracked > 0 || untracked > 0) && !o.amend {
		if f.settings.smart_commit {
			all = true
		} else if f.settings.suggest_smart_commit {
			switch flow_choose(f, "There are no staged changes to commit.\n\nWould you like to stage all your changes and commit them directly?", "", "&&Yes", "&&Always", "&&Never") {
			case 0: all = true
			case 1:
				all = true
				flow_sync(f, nil, proc(f: ^Flow, _: rawptr) {setting_write(f.scm.w, "git.enableSmartCommit", true)})
			case 2:
				flow_sync(f, nil, proc(f: ^Flow, _: rawptr) {setting_write(f.scm.w, "git.suggestSmartCommit", false)})
				return
			case: return
			}
		} else if state == .None {
			flow_notify(f, .Info, "There are no staged changes to commit.")
			return
		}
	}
	with_untracked := all && f.settings.smart_commit_changes == "all" && f.settings.untracked == "mixed"
	has_something := staged > 0 || all && (tracked > 0 || with_untracked && untracked > 0)
	if !has_something && !o.amend && !o.empty && state == .None {
		if !f.settings.confirm_empty_commits do o.empty = true
		else if flow_choose(f, "There are no changes to commit.", "Would you like to create an empty commit?", "Create &&Empty Commit", severity = .Info) == 0 do o.empty = true
		else do return
	}

	if o.no_verify {
		if !f.settings.allow_no_verify {
			flow_notify(f, .Error, "Commits without verification are not allowed, please enable them with the \"git.allowNoVerifyCommit\" setting.")
			return
		}
		if f.settings.confirm_no_verify && !flow_confirm(f, "You are about to commit your changes without verification, this skips pre-commit hooks and can be undesirable.\n\nAre you sure to continue?", "", "&&OK") do return
	}
	if o.amend && now.head.oid == "" {
		flow_notify(f, .Warning, "There is no commit to amend.")
		return
	}
	if o.amend && now.head.upstream != "" && now.head.has_counts && now.head.ahead == 0 {
		detail := fmt.tprintf("%s\n\nAmending replaces it with another commit, and pushing that needs a force push.", flow_read_line(f, "log", "-1", "--format=%h %s"))
		if !flow_confirm(f, fmt.tprintf("The last commit is already on %s. Do you want to amend it anyway?", now.head.upstream), detail, "&&Amend") do return
	}

	message := strings.trim_space(o.message)
	if message == "" && !o.amend && state != .Rebase {
		message = strings.trim_space(flow_merge_message(f))
		if message == "" {
			text, ok := flow_input(f, {title = "Commit", prompt = "Please provide a commit message", placeholder = fmt.tprintf("Commit message for \"%s\"", now.head.name if now.head.name != "" else "HEAD")})
			message = strings.trim_space(text)
			if !ok do return
			if message == "" {
				flow_notify(f, .Warning, "The commit was cancelled because its message is empty.")
				return
			}
		}
	}

	if !flow_hold(f, .Write) do return
	if all {
		if !flow_check(f, flow_git(f, {}, "add", "-A" if with_untracked else "-u", "--", "."), "The changes were not staged") do return
	}
	if state == .Rebase && staged == 0 && !all {
		// Nothing to add to this step
		finish_operation(f, .Rebase, true)
	} else {
		arguments := make([dynamic]string)
		append(&arguments, "commit", "--quiet")
		if message != "" do append(&arguments, "--file=-")
		else do append(&arguments, "--no-edit")
		if o.amend do append(&arguments, "--amend")
		if o.sign_off || f.settings.always_sign_off do append(&arguments, "--signoff")
		if f.settings.sign_commits do append(&arguments, "--gpg-sign")
		if o.no_verify do append(&arguments, "--no-verify")
		if o.empty || o.amend do append(&arguments, "--allow-empty")
		result := flow_git(f, {stdin = transmute([]u8)message, may_ask = true}, ..arguments[:])
		if !flow_check(f, result, "The changes were not committed") do return
		if state == .Rebase do finish_operation(f, .Rebase, true)
	}
	flow_let_go(f)
	if !o.keep_message do flow_sync(f, nil, proc(f: ^Flow, _: rawptr) {
		repository_set_message(f.repo, "")
		wb.sh_assign(&f.repo.suggested, "")
		scm_view_message_changed(f.scm, f.repo)
	})
	flow_reread_head(f)
	switch o.then if o.then != "" else f.settings.post_commit {
	case "push": push(f, {})
	case "sync": sync_run(f)
	}
}

// What git is in the middle of, now.
@(private)
flow_operation :: proc(f: ^Flow) -> Operation_State {
	exists :: proc(f: ^Flow, name: string) -> bool {return os.exists(fmt.tprintf("%s/%s", f.git_dir, name))}
	switch {
	case exists(f, "rebase-merge"): return .Rebase
	case exists(f, "rebase-apply"): return .Apply_Mailbox if exists(f, "rebase-apply/applying") else .Rebase
	case exists(f, "MERGE_HEAD"): return .Merge
	case exists(f, "CHERRY_PICK_HEAD"): return .Cherry_Pick
	case exists(f, "REVERT_HEAD"): return .Revert
	}
	return .None
}

@(private = "file")
flow_merge_message :: proc(f: ^Flow) -> string {
	for name in ([2]string{"MERGE_MSG", "SQUASH_MSG"}) {
		bytes, err := os.read_entire_file(fmt.tprintf("%s/%s", f.git_dir, name), f.allocator)
		if err == nil do return without_comments(string(bytes))
	}
	return ""
}

// The branch and its counts may be different after a write.
@(private)
flow_reread_head :: proc(f: ^Flow) {
	r := flow_git(f, {lane = .Read}, "status", "--porcelain=v2", "--branch", "-z", "--untracked-files=no", "--ignore-submodules")
	if r.ok do f.head = parse_status(string(r.stdout), 1, f.allocator).head
}

// "release/*" and the like.
@(private)
git_name_is_protected :: proc(name: string, patterns: []string) -> bool {
	if name == "" do return false
	matches :: proc(pattern, text: string) -> bool {
		if pattern == "" do return text == ""
		if pattern[0] == '*' {
			for i in 0 ..= len(text) do if matches(pattern[1:], text[i:]) do return true
			return false
		}
		return text != "" && (pattern[0] == '?' || pattern[0] == text[0]) && matches(pattern[1:], text[1:])
	}
	for pattern in patterns do if matches(strings.trim_space(pattern), name) do return true
	return false
}

@(private)
undo_last_commit :: proc(s: ^Scm, r: ^Repository) {
	f := action_create(s, r, "Undoing Last Commit", proc(f: ^Flow) {
		text := flow_read(f, "log", "-1", "-z", LOG_FORMAT, "--decorate=full")
		commits := parse_log(text, f.allocator)
		if len(commits) == 0 {
			flow_notify(f, .Warning, "Can't undo because HEAD doesn't point to any commit.")
			return
		}
		c := commits[0]
		if len(c.parents) > 1 && !flow_confirm(f, "The last commit was a merge commit. Are you sure you want to undo it?", c.subject, "&&Undo Merge Commit") do return
		if f.head.upstream != "" && f.head.has_counts && f.head.ahead == 0 {
			if !flow_confirm(f, fmt.tprintf("The last commit is already on %s. Do you want to undo it anyway?", f.head.upstream), fmt.tprintf("%s\n\nIt is only undone here: the remote keeps it.", c.subject), "&&Undo Commit") do return
		}
		result: Git_Result
		if len(c.parents) > 0 do result = flow_git(f, {lane = .Write}, "reset", "-q", "--soft", "HEAD~1")
		else do result = flow_git(f, {lane = .Write}, "update-ref", "-d", "HEAD")
		if !flow_check(f, result, "The commit was not undone") do return
		message := fmt.tprintf("%s\n\n%s", c.subject, c.body) if c.body != "" else c.subject
		flow_sync(f, &message, proc(f: ^Flow, data: rawptr) {
			if f.repo.message == "" do repository_set_message(f.repo, (cast(^string)data)^)
			scm_view_message_changed(f.scm, f.repo)
		})
	})
	if f != nil do flow_start(f)
}

// ---------------------------------------------------------------------------------------------------------------------
// Stashes

@(private)
Stash_Mode :: enum u8 {
	Tracked,
	Untracked, // also
	Staged,
}

@(private)
stash_push :: proc(s: ^Scm, r: ^Repository, mode: Stash_Mode, paths: []string = nil) {
	Args :: struct {
		mode:    Stash_Mode,
		message: string,
		paths:   []string,
	}
	f := action_create(s, r, "Stashing", proc(f: ^Flow) {
		a := cast(^Args)f.data
		if !flow_save_documents(f, "git.promptToSaveFilesBeforeStash", "stash") do return
		message, ok := flow_input(f, {title = "Stash", prompt = "Optionally provide a stash message", placeholder = "Stash message", value = a.message if f.settings.use_input_as_stash_message else ""})
		if !ok do return
		flow_check(f, stash_now(f, a.mode, message, a.paths), "The changes were not stashed")
	})
	if f == nil do return
	a := flow_args(f, Args)
	a.mode = mode
	a.message = flow_text(f, f.repo.message)
	a.paths = flow_texts(f, paths)
	flow_start(f)
}

@(private)
stash_now :: proc(f: ^Flow, mode: Stash_Mode, message: string, paths: []string = nil) -> Git_Result {
	arguments := make([dynamic]string)
	append(&arguments, "stash", "push")
	switch mode {
	case .Tracked:
	case .Untracked: append(&arguments, "--include-untracked")
	case .Staged: append(&arguments, "--staged")
	}
	if strings.trim_space(message) != "" do append(&arguments, "-m", message)
	if len(paths) > 0 {
		append(&arguments, "--")
		for path in paths do append(&arguments, fmt.tprintf(":(top,literal)%s", path))
	}
	r := flow_git(f, {lane = .Write}, ..arguments[:])
	// git reports this as a success
	if r.ok && strings.contains(string(r.stdout), "No local changes to save") do r.ok = false
	return r
}

@(private)
Stash_Action :: enum u8 {
	Pop,
	Apply,
	Drop,
	Drop_All,
	View,
}

// `oid` names the stash; "" lets the user pick one, or takes the last one with `latest`.
@(private)
stash_do :: proc(s: ^Scm, r: ^Repository, action: Stash_Action, oid := "", latest := false) {
	Args :: struct {
		action: Stash_Action,
		oid:    string,
		latest: bool,
		view:   Stash,
	}
	titles := [Stash_Action]string{.Pop = "Popping Stash", .Apply = "Applying Stash", .Drop = "Dropping Stash", .Drop_All = "Dropping Stashes", .View = "Reading Stashes"}
	f := action_create(s, r, titles[action], proc(f: ^Flow) {
		a := cast(^Args)f.data
		list := parse_stashes(flow_read(f, "stash", "list", "-z", STASH_FORMAT), f.allocator)
		if len(list) == 0 {
			flow_notify(f, .Info, "There are no stashes in the repository.")
			return
		}
		if a.action == .Drop_All {
			names := make([dynamic]string)
			for stash, i in list do append(&names, fmt.tprintf("#%d: %s", i, stash.description))
			message := "Are you sure you want to drop ALL stashes? There is 1 stash that will be subject to pruning, and MAY BE IMPOSSIBLE TO RECOVER." if len(list) == 1 else fmt.tprintf("Are you sure you want to drop ALL stashes? There are %d stashes that will be subject to pruning, and MAY BE IMPOSSIBLE TO RECOVER.", len(list))
			if flow_confirm(f, message, name_list(names[:]), "&&Drop All Stashes") do flow_check(f, flow_git(f, {lane = .Write}, "stash", "clear"), "The stashes were not dropped")
			return
		}
		index := -1
		if a.latest {
			index = 0
		} else if a.oid != "" {
			for stash, i in list do if stash.oid == a.oid do index = i
			if index < 0 {
				flow_notify(f, .Warning, "This stash does not exist any more.")
				return
			}
		} else {
			picks := make([]Pick, len(list))
			for stash, i in list do picks[i] = {label = fmt.tprintf("#%d: %s", i, stash.description), description = relative_time(stash.time)}
			placeholders := [Stash_Action]string{.Pop = "Pick a stash to pop", .Apply = "Pick a stash to apply", .Drop = "Pick a stash to drop", .Drop_All = "", .View = "Pick a stash to view"}
			index = flow_pick(f, "Stash", placeholders[a.action], picks)
			if index < 0 do return
		}
		stash := list[index]
		if a.action == .View {
			a.view = stash
			return
		}
		if a.action == .Drop {
			detail := flow_read(f, "stash", "show", "--stat=80", stash.oid)
			if !flow_confirm(f, fmt.tprintf("Are you sure you want to drop the stash: %s?", stash.description), fmt.tprintf("These changes will be lost:\n%s", first_lines(detail, 12)), "&&Drop Stash") do return
		}
		// The numbers move when somebody else stashes meanwhile
		if !flow_hold(f, .Write) do return
		name := fmt.tprintf("stash@{%d}", index)
		if strings.trim_space(string(flow_git(f, {}, "rev-parse", "--verify", "--quiet", name).stdout)) != stash.oid {
			flow_notify(f, .Warning, "The stashes have changed meanwhile. Try again.")
			return
		}
		#partial switch a.action {
		case .Drop: flow_check(f, flow_git(f, {}, "stash", "drop", "-q", name), "The stash was not dropped")
		case .Pop, .Apply:
			word := "pop" if a.action == .Pop else "apply"
			result := flow_git(f, {}, "stash", word, "--index", name)
			if !result.ok && strings.contains(string(result.stderr), "--index") do result = flow_git(f, {}, "stash", word, name)
			if git_error_of(result) == .Conflict do flow_notify(f, .Warning, "There are merge conflicts while applying the stash. Please resolve them before committing your changes.%s", " The stash was kept." if a.action == .Pop else "")
			else do flow_check(f, result, "The stash was not applied")
		}
	}, proc(f: ^Flow) {
		a := cast(^Args)f.data
		if f.scm != nil && a.view.oid != "" && f.repo.scm != nil do review_open(f.scm, f.repo, .Stash, a.view.oid, a.view.description)
	})
	if f == nil do return
	a := flow_args(f, Args)
	a.action, a.oid, a.latest = action, flow_text(f, oid), latest
	flow_start(f)
}

@(private)
first_lines :: proc(text: string, limit: int) -> string {
	rest := text
	end := 0
	for _ in 0 ..< limit {
		at := strings.index_byte(rest, '\n')
		if at < 0 do return text
		end += at + 1
		rest = rest[at + 1:]
	}
	if len(rest) == 0 do return text
	return fmt.tprintf("%s…", text[:end])
}

// ---------------------------------------------------------------------------------------------------------------------

// Appends paths to the .gitignore of the root.
@(private)
ignore_paths :: proc(s: ^Scm, r: ^Repository, paths: []string) {
	f := action_create(s, r, "Adding to .gitignore", proc(f: ^Flow) {
		a := cast(^Path_Args)f.data
		if !flow_hold(f, .Write) do return
		f.is_write = true
		file := fmt.tprintf("%s/.gitignore", f.root)
		old: []u8
		if os.exists(file) {
			err: os.Error
			old, err = os.read_entire_file(file, f.allocator)
			if err != nil {
				flow_notify(f, .Error, "The file .gitignore cannot be read.")
				return
			}
		}
		b := strings.builder_make()
		strings.write_bytes(&b, old)
		eol := "\r\n" if strings.contains(string(old), "\r\n") else "\n"
		if len(old) > 0 && old[len(old) - 1] != '\n' do strings.write_string(&b, eol)
		for path in a.paths {
			strings.write_byte(&b, '/')
			for c in transmute([]u8)path {
				if strings.contains_rune(`\*?[ `, rune(c)) do strings.write_byte(&b, '\\')
				strings.write_byte(&b, c)
			}
			strings.write_string(&b, eol)
		}
		if err := os.write_entire_file(file, strings.to_string(b)); err != nil do flow_notify(f, .Error, "The file .gitignore cannot be written.")
	})
	if f == nil do return
	flow_args(f, Path_Args).paths = flow_texts(f, paths)
	flow_start(f)
}
