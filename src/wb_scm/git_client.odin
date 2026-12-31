// Written for Hypercode; behaviour follows vscode/extensions/git/src/git.ts (MIT)
// Finds the git of the user, prepares its environment, reads the settings and puts git's failures into words.
package wb_scm

import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "hc:base"
import wb "hc:workbench"

// What a thread needs to start git.
@(private)
Git_Client :: struct {
	executable:  string, // absolute; "" = not found
	version:     [3]int,
	environment: []string,
}

@(private)
git_client_copy :: proc(c: ^Git_Client, allocator: runtime.Allocator) -> Git_Client {
	result := Git_Client{strings.clone(c.executable, allocator), c.version, make([]string, len(c.environment), allocator)}
	for v, i in c.environment do result.environment[i] = strings.clone(v, allocator)
	return result
}

@(private)
git_client_destroy :: proc(c: ^Git_Client) {
	h := wb.sh_heap()
	delete(c.executable, h)
	for v in c.environment do delete(v, h)
	delete(c.environment, h)
	c^ = {}
}

// Variables that point git to another repository or change what it prints. Hypercode may have been started from a git hook.
@(private = "file")
STRIPPED := [?]string {
	"GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_COMMON_DIR", "GIT_NAMESPACE", "GIT_PREFIX",
	"GIT_QUARANTINE_PATH", "GIT_CEILING_DIRECTORIES", "GIT_EXTERNAL_DIFF", "GIT_DIFF_OPTS", "GIT_PAGER", "GIT_EDITOR", "GIT_SEQUENCE_EDITOR", "GIT_ASKPASS",
	"GIT_TERMINAL_PROMPT", "GIT_LITERAL_PATHSPECS", "GIT_GLOB_PATHSPECS", "GIT_NOGLOB_PATHSPECS", "GIT_ICASE_PATHSPECS", "GIT_OPTIONAL_LOCKS",
	"GIT_REFLOG_ACTION", "GIT_TRACE", "GIT_FLUSH", "SSH_ASKPASS", "SSH_ASKPASS_REQUIRE", "SSH_ASKPASS_PROMPT", "HYPERCODE_ASKPASS_DIR", "HYPERCODE_ASKPASS_PIPE",
	"LC_ALL", "LANG", "LC_MESSAGES", "LANGUAGE", "GCM_INTERACTIVE",
}

@(private = "file")
Search :: struct {
	window:      int,
	control:     Process_Control,
	arena:       runtime.Arena,
	configured:  string,
	environment: []string,
	found:       Git_Client,
}

// Looks for git and calls scm_git_found. `environment` is the one of the user's shell.
@(private)
git_client_find :: proc(s: ^Scm, environment: []string) {
	q := wb.sh_new(Search)
	q.arena.backing_allocator = wb.sh_heap()
	a := runtime.arena_allocator(&q.arena)
	q.window = s.w.id
	q.configured = strings.clone(strings.trim_space(wb.sh_string(s.w, "git.path")), a)
	list := make([dynamic]string, a)
	outer: for v in environment {
		name, _, _ := strings.partition(v, "=")
		for other in STRIPPED do if name == other || base.IS_WINDOWS && strings.equal_fold(name, other) do continue outer
		if strings.has_prefix(name, "GIT_CONFIG_") do continue
		append(&list, strings.clone(v, a))
	}
	q.environment = list[:]
	base.job_run(q, proc(data: rawptr, _: ^base.Job) {
		q := cast(^Search)data
		context.allocator = runtime.arena_allocator(&q.arena)
		context.temp_allocator = context.allocator
		q.found.environment = q.environment
		if q.configured != "" {
			if try_git(q, expand_home(q.environment, q.configured)) do return
		}
		when ODIN_OS == .Windows {
			git_client_find_windows(q)
			return
		}
		for v in q.environment do if strings.has_prefix(v, "PATH=") {
			for directory in strings.split(v[5:], ":") {
				// Not a relative one: that would be a program of the folder
				if !strings.has_prefix(directory, "/") do continue
				if try_git(q, fmt.tprintf("%s/git", strings.trim_right(directory, "/"))) do return
			}
		}
		for path in ([4]string{"/opt/homebrew/bin/git", "/usr/local/bin/git", "/opt/local/bin/git", "/usr/bin/git"}) do if try_git(q, path) do return
	}, proc(data: rawptr, _: bool) {
		q := cast(^Search)data
		if w := wb.application_get_window(q.window); w != nil {
			if s := scm_of(w); s != nil {
				old := s.client
				s.client = git_client_copy(&q.found, wb.sh_heap())
				git_client_destroy(&old)
				scm_git_found(s)
			}
		}
		runtime.arena_destroy(&q.arena)
		free(q, wb.sh_heap())
	})
}

when ODIN_OS == .Windows {
	@(private = "file")
	git_client_find_windows :: proc(q: ^Search) {
		variable :: proc(q: ^Search, name: string) -> string {
			for v in q.environment do if len(v) > len(name) && v[len(name)] == '=' && strings.equal_fold(v[:len(name)], name) do return v[len(name) + 1:]
			return ""
		}
		if path := base.win_find_program("git", variable(q, "PATH")); path != "" && try_git(q, path) do return
		// Where the installer puts it, for everybody or for one user
		for name in ([4]string{"ProgramW6432", "ProgramFiles", "ProgramFiles(x86)", "LocalAppData"}) {
			folder := variable(q, name)
			if folder == "" do continue
			if try_git(q, fmt.tprintf("%s%s/Git/cmd/git.exe", base.win_editor_path(folder), "/Programs" if name == "LocalAppData" else "")) do return
		}
	}
}

@(private = "file")
try_git :: proc(q: ^Search, path: string) -> bool {
	if !base.path_is_absolute(path) || !path_is_executable(path) do return false
	if base.IS_MACINTOSH && path == "/usr/bin/git" {
		// Without the command line tools this one opens a dialog of the system
		r := process_run(&q.control, {executable = "/usr/bin/xcode-select", arguments = {"-p"}, environment = q.environment, max_output = 1 << 16}, context.allocator)
		if r.failure != .None || r.exit_code != 0 do return false
	}
	r := process_run(&q.control, {executable = path, arguments = {"--version"}, environment = q.environment, max_output = 1 << 16}, context.allocator)
	if r.failure != .None || r.exit_code != 0 do return false
	text := strings.trim_space(string(r.stdout))
	if !strings.has_prefix(text, "git version ") do return false
	text = text[len("git version "):]
	version: [3]int
	for &n in version {
		digits := 0
		for digits < len(text) && text[digits] >= '0' && text[digits] <= '9' do digits += 1
		n = strconv.parse_int(text[:digits], 10) or_else 0
		text = text[digits:]
		if !strings.has_prefix(text, ".") do break
		text = text[1:]
	}
	q.found.executable = strings.clone(path)
	q.found.version = version
	return true
}

// "~/" at the start becomes the home folder of the environment.
@(private)
expand_home :: proc(environment: []string, path: string) -> string {
	if !strings.has_prefix(path, "~/") do return path
	for v in environment do if strings.has_prefix(v, "HOME=") do return strings.concatenate({v[5:], path[1:]})
	return strings.concatenate({base.home_folder(), path[1:]}) if base.IS_WINDOWS else path
}

// The form of `git status` that is read here came with this version.
@(private)
git_version_is_supported :: proc(c: Git_Client) -> bool {return git_version_at_least(c, 2, 11)}

@(private)
git_version_at_least :: proc(c: Git_Client, major, minor: int) -> bool {
	return c.version[0] > major || c.version[0] == major && c.version[1] >= minor
}

// ---------------------------------------------------------------------------------------------------------------------

@(private)
Git_Settings :: struct {
	status_limit:                                                       int,
	similarity:                                                         int,
	untracked:                                                          string, // "mixed", "separate", "hidden"
	ignore_submodules:                                                  bool,
	default_branch, branch_prefix:                                      string,
	branch_whitespace:                                                  string,
	branch_protection:                                                  []string,
	branch_protection_prompt:                                           string,
	smart_commit, suggest_smart_commit:                                 bool,
	smart_commit_changes:                                               string,
	sign_commits, always_sign_off:                                      bool,
	confirm_empty_commits, confirm_sync, allow_force_push:              bool,
	allow_no_verify, confirm_no_verify:                    bool,
	auto_stash, fetch_on_pull, pull_tags, prune, rebase_when_sync:      bool,
	follow_tags:                                                        bool,
	post_commit:                                                        string,
	require_user, show_push_success:                                    bool,
	checkout_local, checkout_remote, checkout_tags:                     bool,
	sort_branches_by_name:                                              bool,
	hash_length:                                                        int,
	clone_directory, open_after_clone:                                  string,
	blame_ignores_whitespace, use_input_as_stash_message:               bool,
	pull_before_checkout:                                               bool,
}

@(private)
git_settings_read :: proc(w: ^wb.Workbench, allocator: runtime.Allocator) -> (s: Git_Settings) {
	text :: proc(w: ^wb.Workbench, key, default: string, allocator: runtime.Allocator) -> string {return strings.clone(wb.sh_string(w, key, default), allocator)}
	s.status_limit = int(wb.sh_number(w, "git.statusLimit", 10000))
	s.similarity = clamp(int(wb.sh_number(w, "git.similarityThreshold", 50)), 0, 100)
	s.untracked = text(w, "git.untrackedChanges", "mixed", allocator)
	s.ignore_submodules = wb.sh_bool(w, "git.ignoreSubmodules")
	s.default_branch = text(w, "git.defaultBranchName", "main", allocator)
	s.branch_prefix = text(w, "git.branchPrefix", "", allocator)
	s.branch_whitespace = text(w, "git.branchWhitespaceChar", "-", allocator)
	s.branch_protection = setting_texts(w, "git.branchProtection", allocator)
	s.branch_protection_prompt = text(w, "git.branchProtectionPrompt", "alwaysPrompt", allocator)
	s.smart_commit = wb.sh_bool(w, "git.enableSmartCommit")
	s.suggest_smart_commit = wb.sh_bool(w, "git.suggestSmartCommit", true)
	s.smart_commit_changes = text(w, "git.smartCommitChanges", "all", allocator)
	s.sign_commits = wb.sh_bool(w, "git.enableCommitSigning")
	s.always_sign_off = wb.sh_bool(w, "git.alwaysSignOff")
	s.confirm_empty_commits = wb.sh_bool(w, "git.confirmEmptyCommits", true)
	s.confirm_sync = wb.sh_bool(w, "git.confirmSync", true)
	s.allow_force_push = wb.sh_bool(w, "git.allowForcePush")
	s.allow_no_verify = wb.sh_bool(w, "git.allowNoVerifyCommit")
	s.confirm_no_verify = wb.sh_bool(w, "git.confirmNoVerifyCommit", true)
	s.auto_stash = wb.sh_bool(w, "git.autoStash")
	s.fetch_on_pull = wb.sh_bool(w, "git.fetchOnPull")
	s.pull_tags = wb.sh_bool(w, "git.pullTags", true)
	s.prune = wb.sh_bool(w, "git.pruneOnFetch")
	s.rebase_when_sync = wb.sh_bool(w, "git.rebaseWhenSync")
	s.follow_tags = wb.sh_bool(w, "git.followTagsWhenSync")
	s.post_commit = text(w, "git.postCommitCommand", "none", allocator)
	s.require_user = wb.sh_bool(w, "git.requireGitUserConfig", true)
	s.show_push_success = wb.sh_bool(w, "git.showPushSuccessNotification")
	kinds := setting_texts(w, "git.checkoutType", context.temp_allocator)
	for kind in kinds do switch kind {
	case "local": s.checkout_local = true
	case "remote": s.checkout_remote = true
	case "tags": s.checkout_tags = true
	}
	if len(kinds) == 0 do s.checkout_local, s.checkout_remote, s.checkout_tags = true, true, true
	s.sort_branches_by_name = wb.sh_string(w, "git.branchSortOrder") == "alphabetically"
	s.hash_length = clamp(int(wb.sh_number(w, "git.commitShortHashLength", 7)), 7, 40)
	s.clone_directory = text(w, "git.defaultCloneDirectory", "", allocator)
	s.open_after_clone = text(w, "git.openAfterClone", "prompt", allocator)
	s.blame_ignores_whitespace = wb.sh_bool(w, "git.blame.ignoreWhitespace")
	s.use_input_as_stash_message = wb.sh_bool(w, "git.useCommitInputAsStashMessage")
	s.pull_before_checkout = wb.sh_bool(w, "git.pullBeforeCheckout")
	return
}

// A setting that is a list of strings.
@(private)
setting_texts :: proc(w: ^wb.Workbench, key: string, allocator: runtime.Allocator) -> []string {
	array, ok := setting_value(w, key).(^base.Js_Array)
	if !ok do return nil
	result := make([dynamic]string, 0, len(array.items), allocator)
	for item in array.items do if s, is_string := item.(string); is_string do append(&result, strings.clone(s, allocator))
	return result[:]
}

// ---------------------------------------------------------------------------------------------------------------------

@(private)
Git_Error :: enum u8 {
	None,
	Other,
	Repository_Is_Locked,
	Authentication_Failed,
	Not_A_Repository,
	Bad_Config_File,
	Repository_Not_Found,
	Cannot_Access_Remote,
	Branch_Not_Fully_Merged,
	No_Remote_Reference,
	Branch_Already_Exists,
	Invalid_Branch_Name,
	Dirty_Work_Tree,
	Not_A_Safe_Repository,
	Worktree_Contains_Changes,
	Worktree_Already_Exists,
	Worktree_Branch_Already_Used,
	Conflict,
	Local_Changes_Overwritten,
	No_User_Name,
	No_Local_Changes,
	Push_Rejected,
	Force_Push_Rejected,
	Patch_Does_Not_Apply,
	Nothing_To_Commit,
	Cannot_Fast_Forward,
	Cherry_Pick_Empty,
	Tag_Conflict,
	Empty_Message,
}

@(private)
git_error_of :: proc(r: Git_Result) -> Git_Error {
	if r.ok do return .None
	e, o := string(r.stderr), string(r.stdout)
	has :: proc(text: string, parts: ..string) -> bool {
		for part in parts do if strings.contains(text, part) do return true
		return false
	}
	switch {
	case has(e, "Another git process seems to be running in this repository", "If no other git process is currently running"): return .Repository_Is_Locked
	case has(e, "detected dubious ownership in repository at"): return .Not_A_Safe_Repository
	case has(e, "Authentication failed", "authentication failed", "Permission denied (publickey", "could not read Username", "could not read Password", "Host key verification failed"): return .Authentication_Failed
	case has(e, "ot a git repository"): return .Not_A_Repository
	case has(e, "bad config file", "bad config line"): return .Bad_Config_File
	case has(e, "Repository not found", "does not appear to be a git repository"): return .Repository_Not_Found
	case has(e, "Please tell me who you are", "empty ident name", "unable to auto-detect email"): return .No_User_Name
	case has(e, "stale info", "remote ref updated since checkout"): return .Force_Push_Rejected
	case has(e, "failed to push some refs", "[rejected]") && !has(e, "would clobber existing tag"): return .Push_Rejected
	case has(e, "would clobber existing tag"): return .Tag_Conflict
	case has(e, "unable to access", "Could not read from remote repository", "Could not resolve host"): return .Cannot_Access_Remote
	case has(e, "is not fully merged"): return .Branch_Not_Fully_Merged
	case has(e, "Couldn't find remote ref", "couldn't find remote ref"): return .No_Remote_Reference
	case has(e, "A branch named '", "a branch named '") && has(e, "already exists"): return .Branch_Already_Exists
	case has(e, "is not a valid branch name"): return .Invalid_Branch_Name
	case has(e, "is already used by worktree at", "is already checked out at"): return .Worktree_Branch_Already_Used
	case has(e, "contains modified or untracked files", "use --force to delete it"): return .Worktree_Contains_Changes
	case has(e, "would be overwritten by"): return .Local_Changes_Overwritten
	case has(e, "Please commit your changes or stash them", "Please, commit your changes or stash them", "cannot pull with rebase: You have unstaged changes", "Your index contains uncommitted changes"): return .Dirty_Work_Tree
	case has(e, "patch does not apply", "patch failed"): return .Patch_Does_Not_Apply
	case has(e, "Not possible to fast-forward", "Need to specify how to reconcile divergent branches"): return .Cannot_Fast_Forward
	case has(e, "The previous cherry-pick is now empty") || has(o, "The previous cherry-pick is now empty"): return .Cherry_Pick_Empty
	case has(o, "CONFLICT", "Merge conflict in") || has(e, "CONFLICT", "could not apply", "needs merge", "you need to resolve"): return .Conflict
	case has(e, "Aborting commit due to empty commit message"): return .Empty_Message
	case has(o, "nothing to commit", "nothing added to commit", "no changes added to commit"): return .Nothing_To_Commit
	case has(o, "No local changes to save"): return .No_Local_Changes
	case has(e, "' already exists"): return .Worktree_Already_Exists
	}
	return .Other
}

// One or a few sentences for the user.
@(private)
git_failure_message :: proc(r: Git_Result, what: string) -> string {
	#partial switch r.failure {
	case .Not_Found: return "Git was not found. Install it or set its path in the setting git.path."
	case .No_Directory: return fmt.tprintf("%s: the folder does not exist any more.", what)
	case .Cannot_Start: return fmt.tprintf("%s: git could not be started.", what)
	case .Too_Much_Output: return fmt.tprintf("%s: there is too much to show.", what)
	}
	reason: string
	#partial switch git_error_of(r) {
	case .Repository_Is_Locked: reason = "Another git process is using this repository. If there is none, a file named index.lock was left behind in its git folder."
	case .Authentication_Failed: reason = "The authentication with the remote failed."
	case .Repository_Not_Found: reason = "The remote repository was not found."
	case .Cannot_Access_Remote: reason = "The remote cannot be reached."
	case .No_User_Name: reason = "Set your name and address first: git config --global user.name and git config --global user.email."
	case .Dirty_Work_Tree: reason = "Commit or stash your changes first."
	case .Local_Changes_Overwritten: reason = "Your local changes would be overwritten."
	case .Push_Rejected: reason = "The remote has commits that you do not have. Pull first."
	case .Force_Push_Rejected: reason = "The remote has changed since you fetched last, so nothing was overwritten. Fetch and check again."
	case .Conflict: reason = "There are merge conflicts. Resolve them before you go on."
	case .Patch_Does_Not_Apply: reason = "The file has changed since the changes were shown. Try again."
	case .Nothing_To_Commit: reason = "There are no changes to commit."
	case .No_Local_Changes: reason = "There are no local changes."
	case .Not_A_Safe_Repository: reason = "The folder belongs to another user of this computer, so git refuses to use it."
	}
	first := git_first_error_line(string(r.stderr))
	if first == "" do first = git_first_error_line(string(r.stdout))
	if reason == "" do return fmt.tprintf("%s: %s", what, first if first != "" else fmt.tprintf("git ended with code %d.", r.exit_code))
	return fmt.tprintf("%s: %s", what, reason) if first == "" else fmt.tprintf("%s: %s (%s)", what, reason, first)
}

// Without the passwords that somebody may have put into the address of a remote.
@(private = "file")
git_first_error_line :: proc(text: string) -> string {
	found := ""
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		t := strings.trim_space(line)
		if t == "" || strings.has_prefix(t, "hint:") || strings.has_prefix(t, "warning:") do continue
		if found == "" do found = t
		is_error := false
		for prefix in ([4]string{"fatal: ", "error: ", "remote: error: ", "! "}) do if strings.has_prefix(t, prefix) {
			t = t[len(prefix):]
			is_error = true
			break
		}
		if is_error {
			found = t
			break
		}
	}
	found = found[:min(len(found), 400)]
	return git_hide_password(found, context.temp_allocator)
}

// "https://name:secret@host" -> "https://host"
@(private)
git_hide_password :: proc(text: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	rest := text
	for {
		at := strings.index(rest, "://")
		if at < 0 do break
		start := at + 3
		end := start
		for end < len(rest) && !strings.contains_rune(" /'\"", rune(rest[end])) do end += 1
		sign := strings.last_index_byte(rest[start:end], '@')
		strings.write_string(&b, rest[:start])
		has_password := sign >= 0 && strings.contains(rest[start:start + sign], ":")
		strings.write_string(&b, rest[start + sign + 1 if has_password else start:end])
		rest = rest[end:]
	}
	strings.write_string(&b, rest)
	return strings.to_string(b)
}
