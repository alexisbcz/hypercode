// Written for Hypercode; behaviour follows vscode/extensions/git/src/{commands,repository,pushError}.ts (MIT)
// Branches, tags, merging, rebasing and everything with remotes.
package wb_scm

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "hc:base"
import wb "hc:workbench"

@(private)
BRANCH_ICON :: "codicon codicon-git-branch"

@(private)
relative_time :: proc(seconds: int) -> string {
	if seconds == 0 do return ""
	passed := int(time.time_to_unix(time.now())) - seconds
	if passed < 30 do return "now" if passed > -30 else "in the future"
	units := [?]struct {
		size: int,
		name: string,
	}{{365 * 86400, "yr"}, {30 * 86400, "mo"}, {7 * 86400, "wk"}, {86400, "day"}, {3600, "hr"}, {60, "min"}, {1, "sec"}}
	for unit in units do if passed >= unit.size {
		n := passed / unit.size
		return fmt.tprintf("%d %s%s ago", n, unit.name, "s" if n != 1 && unit.name != "mo" else "")
	}
	return "now"
}

@(private)
read_refs :: proc(f: ^Flow, patterns: ..string) -> []Ref {
	arguments := make([dynamic]string)
	append(&arguments, "for-each-ref", REF_FORMAT if git_version_at_least(f.client, 2, 23) else REF_FORMAT_OLD)
	append(&arguments, "--sort=refname" if f.settings.sort_branches_by_name else "--sort=-committerdate")
	append(&arguments, ..patterns)
	return parse_refs(flow_read(f, ..arguments[:]), f.allocator)
}

// ---------------------------------------------------------------------------------------------------------------------
// Names

// The rules of git check-ref-format. The problem, or "".
@(private)
branch_name_problem :: proc(name: string) -> string {
	bad := name == "" || name == "@" || name == "HEAD" || strings.has_prefix(name, "-") || strings.has_prefix(name, "/") || strings.has_suffix(name, "/") || strings.has_suffix(name, ".")
	for part in ([3]string{"..", "//", "@{"}) do if strings.contains(name, part) do bad = true
	for c in transmute([]u8)name do if c <= ' ' || c == 0x7F || strings.contains_rune(`~^:?*[\`, rune(c)) do bad = true
	rest := name
	for part in next_field(&rest, '/') do if strings.has_prefix(part, ".") || strings.has_suffix(part, ".lock") do bad = true
	return "" if !bad else "This name is not possible for a branch or tag."
}

// Spaces become the character of the setting git.branchWhitespaceChar.
@(private)
clean_branch_name :: proc(name, space: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	in_space := false
	for c in strings.trim_space(name) {
		if c == ' ' || c == '\t' {
			if !in_space do strings.write_string(&b, space)
			in_space = true
			continue
		}
		in_space = false
		strings.write_rune(&b, c)
	}
	return strings.to_string(b)
}

@(private)
ask_branch_name :: proc(f: ^Flow, suggestion: string, title := "Branch name") -> (name: string, ok: bool) {
	text, given := flow_input(f, {
		title       = title,
		placeholder = "Branch name",
		prompt      = "Please provide a new branch name",
		value       = suggestion if suggestion != "" else f.settings.branch_prefix,
		data        = f,
		validate    = proc(data: rawptr, value: string) -> string {return branch_name_problem(clean_branch_name(value, (cast(^Flow)data).settings.branch_whitespace))},
	})
	return clean_branch_name(text, f.settings.branch_whitespace), given && text != ""
}

// ---------------------------------------------------------------------------------------------------------------------
// Branches

@(private)
Ref_Args :: struct {
	name:   string, // of a branch, tag, commit or remote
	mode:   int,
	flag:   bool,
	path:   string,
}

@(private)
ref_action :: proc(s: ^Scm, r: ^Repository, title: string, args: Ref_Args, run: proc(f: ^Flow), done: proc(f: ^Flow) = nil) {
	f := action_create(s, r, title, run, done)
	if f == nil do return
	a := flow_args(f, Ref_Args)
	a^ = args
	a.name, a.path = flow_text(f, args.name), flow_text(f, args.path)
	flow_start(f)
}

// Lets the user pick a branch, remote branch or tag to check out, or make a new branch.
@(private)
checkout_pick :: proc(s: ^Scm, r: ^Repository, detached := false) {
	ref_action(s, r, "Checking Out", {flag = detached}, proc(f: ^Flow) {
		a := cast(^Ref_Args)f.data
		patterns := make([dynamic]string)
		if f.settings.checkout_local do append(&patterns, "refs/heads")
		if f.settings.checkout_remote do append(&patterns, "refs/remotes")
		if f.settings.checkout_tags do append(&patterns, "refs/tags")
		refs := read_refs(f, ..patterns[:])
		picks := make([dynamic]Pick)
		if !a.flag {
			append(&picks, Pick{label = "Create new branch...", icon = "codicon codicon-plus", always_show = true})
			append(&picks, Pick{label = "Create new branch from...", icon = "codicon codicon-plus", always_show = true})
			append(&picks, Pick{label = "Checkout detached...", icon = "codicon codicon-debug-disconnect", always_show = true})
		}
		order := append_ref_picks(&picks, refs)
		first := 0 if a.flag else 3
		index := flow_pick(f, "Checkout", "Select a branch or tag to checkout in detached mode" if a.flag else "Select a branch or tag to checkout", picks[:])
		switch {
		case index < 0:
		case !a.flag && index == 0: create_branch_run(f, "")
		case !a.flag && index == 1:
			from := pick_ref(f, "Select a ref to create the branch from", refs)
			if from != nil do create_branch_run(f, from.full)
		case !a.flag && index == 2:
			ref := pick_ref(f, "Select a branch or tag to checkout in detached mode", refs)
			if ref != nil do checkout_run(f, "The branch was not checked out", "--detach", ref.full)
		case:
			ref := order[index - first]
			if ref == nil do return
			if a.flag do checkout_run(f, "The branch was not checked out", "--detach", ref.full)
			else do checkout_ref_run(f, ref^, refs)
		}
	})
}

// Adds the refs with a separator per kind. The result has the ref of each entry that was added.
@(private = "file")
append_ref_picks :: proc(picks: ^[dynamic]Pick, refs: []Ref) -> []^Ref {
	order := make([dynamic]^Ref)
	titles := [Ref_Kind]string{.Branch = "branches", .Remote = "remote branches", .Tag = "tags"}
	icons := [Ref_Kind]string{.Branch = BRANCH_ICON, .Remote = "codicon codicon-cloud", .Tag = "codicon codicon-tag"}
	for kind in Ref_Kind {
		is_first := true
		for &ref in refs do if ref.kind == kind {
			if is_first {
				append(picks, Pick{label = titles[kind], is_separator = true})
				append(&order, nil)
				is_first = false
			}
			description := relative_time(ref.time)
			if ref.track != "" do description = fmt.tprintf("%s  %s", ref.track, description)
			append(picks, Pick{label = ref.name, description = description, detail = fmt.tprintf("%s  %s  %s", ref.oid[:min(8, len(ref.oid))], ref.author, ref.subject), icon = "codicon codicon-check" if ref.is_head else icons[kind]})
			append(&order, &ref)
		}
	}
	return order[:]
}

@(private)
pick_ref :: proc(f: ^Flow, placeholder: string, refs: []Ref) -> ^Ref {
	if len(refs) == 0 {
		flow_notify(f, .Info, "There is nothing to choose from.")
		return nil
	}
	picks := make([dynamic]Pick)
	order := append_ref_picks(&picks, refs)
	index := flow_pick(f, "Git", placeholder, picks[:])
	return order[index] if index >= 0 else nil
}

@(private = "file")
checkout_ref_run :: proc(f: ^Flow, ref: Ref, refs: []Ref) -> bool {
	what := "The branch was not checked out"
	switch ref.kind {
	case .Branch: return checkout_run(f, what, ref.name)
	case .Tag: return checkout_run(f, what, ref.full)
	case .Remote:
		// A local branch that follows it, or else a new one
		for other in refs do if other.kind == .Branch && other.upstream == ref.full do return checkout_run(f, what, other.name)
		_, _, name := strings.partition(ref.name, "/")
		for remote in flow_remotes(f) do if strings.has_prefix(ref.name, remote.name) && len(ref.name) > len(remote.name) && ref.name[len(remote.name)] == '/' do name = ref.name[len(remote.name) + 1:]
		if flow_git(f, {lane = .Read}, "show-ref", "--verify", "--quiet", fmt.tprintf("refs/heads/%s", name)).ok do return checkout_run(f, what, name)
		return checkout_run(f, what, "-b", name, "--track", ref.full)
	}
	return false
}

// git checkout, with a way out when local changes are in the way. `--` keeps a name from being taken for a file.
@(private)
checkout_run :: proc(f: ^Flow, what: string, arguments: ..string) -> bool {
	all := make([dynamic]string)
	append(&all, "checkout", "-q")
	append(&all, ..arguments)
	append(&all, "--")
	r := flow_git(f, {lane = .Write, may_ask = true}, ..all[:])
	error := git_error_of(r)
	if error != .Dirty_Work_Tree && error != .Local_Changes_Overwritten do return flow_check(f, r, what)
	detail := name_list(overwritten_files(string(r.stderr)))
	choice := flow_choose(f, "Your local changes would be overwritten by checkout.", detail, "&&Stash & Checkout", "&&Migrate Changes")
	if choice < 0 do return false
	if !flow_check(f, stash_now(f, .Untracked, ""), "The changes were not stashed") do return false
	r = flow_git(f, {lane = .Write, may_ask = true}, ..all[:])
	if !r.ok {
		// Back to where it was
		flow_git(f, {lane = .Write}, "stash", "pop", "--index")
		return flow_check(f, r, what)
	}
	if choice == 1 {
		r = flow_git(f, {lane = .Write}, "stash", "pop")
		if git_error_of(r) == .Conflict do flow_notify(f, .Warning, "Your changes conflict with this branch. Resolve the conflicts; the stash was kept.")
		else do return flow_check(f, r, "The changes were not migrated. They are still in the stash")
	}
	return true
}

// The names that git indents with a tab.
@(private = "file")
overwritten_files :: proc(text: string) -> []string {
	names := make([dynamic]string)
	rest := text
	for line in strings.split_lines_iterator(&rest) do if strings.has_prefix(line, "\t") do append(&names, strings.trim_space(line))
	return names[:]
}

// `ref` "" = asks nothing and branches off HEAD.
@(private)
create_branch :: proc(s: ^Scm, r: ^Repository, ref := "", pick := false) {
	ref_action(s, r, "Creating Branch", {name = ref, flag = pick}, proc(f: ^Flow) {
		a := cast(^Ref_Args)f.data
		from := a.name
		if a.flag {
			picked := pick_ref(f, "Select a ref to create the branch from", read_refs(f, "refs/heads", "refs/remotes", "refs/tags"))
			if picked == nil do return
			from = picked.full
		}
		create_branch_run(f, from)
	})
}

@(private)
create_branch_run :: proc(f: ^Flow, from: string) {
	name, ok := ask_branch_name(f, "")
	if !ok do return
	if from != "" do checkout_run(f, "The branch was not created", "-b", name, "--no-track", from)
	else do flow_check(f, flow_git(f, {lane = .Write}, "checkout", "-q", "-b", name), "The branch was not created")
}

@(private)
rename_branch :: proc(s: ^Scm, r: ^Repository) {
	ref_action(s, r, "Renaming Branch", {}, proc(f: ^Flow) {
		if f.head.name == "" {
			flow_notify(f, .Warning, "No branch is checked out.")
			return
		}
		name, ok := ask_branch_name(f, f.head.name, "Rename Branch")
		if ok && name != f.head.name do flow_check(f, flow_git(f, {lane = .Write}, "branch", "-m", name), "The branch was not renamed")
	})
}

@(private)
delete_branch :: proc(s: ^Scm, r: ^Repository, name := "") {
	ref_action(s, r, "Deleting Branch", {name = name}, proc(f: ^Flow) {
		a := cast(^Ref_Args)f.data
		if a.name == "" {
			refs := make([dynamic]Ref)
			for ref in read_refs(f, "refs/heads") do if !ref.is_head do append(&refs, ref)
			ref := pick_ref(f, "Select a branch to delete", refs[:])
			if ref == nil do return
			a.name = ref.name
		}
		full := fmt.tprintf("refs/heads/%s", a.name)
		oid := flow_read_line(f, "rev-parse", "--verify", "--quiet", full)
		if oid == "" {
			flow_notify(f, .Warning, "The branch \"%s\" does not exist.", a.name)
			return
		}
		// Commits that no other branch, remote or tag has
		lost := flow_read(f, "log", "--format=%h %s", "-100", full, "--not", fmt.tprintf("--exclude=%s", full), "--all")
		count := strings.count(lost, "\n")
		message, detail: string
		if count > 0 {
			message = fmt.tprintf("The branch \"%s\" is not fully merged. Delete anyway?", a.name)
			detail = fmt.tprintf("%s commits are only on this branch and will be lost:\n%s", "100 or more" if count >= 100 else fmt.tprint(count), first_lines(lost, 10))
		} else {
			message = fmt.tprintf("Are you sure you want to delete the branch \"%s\"?", a.name)
			detail = fmt.tprintf("It points to %s. Its commits are also on other branches.", oid[:8])
		}
		if !flow_confirm(f, message, detail, "&&Delete Branch") do return
		if !flow_hold(f, .Write) do return
		if strings.trim_space(string(flow_git(f, {}, "rev-parse", "--verify", "--quiet", full).stdout)) != oid {
			flow_notify(f, .Warning, "The branch has changed meanwhile and was not deleted.")
			return
		}
		flow_check(f, flow_git(f, {}, "branch", "-D", "--", a.name), "The branch was not deleted")
	})
}

@(private)
delete_remote_branch :: proc(s: ^Scm, r: ^Repository) {
	ref_action(s, r, "Deleting Remote Branch", {}, proc(f: ^Flow) {
		ref := pick_ref(f, "Select a remote branch to delete", read_refs(f, "refs/remotes"))
		if ref == nil do return
		remote, branch, ok := split_upstream(f, ref.name)
		if !ok do return
		lost := flow_read(f, "log", "--format=%h %s", "-100", ref.full, "--not", fmt.tprintf("--exclude=%s", ref.full), "--all")
		count := strings.count(lost, "\n")
		detail := "Other people may use it."
		if count > 0 do detail = fmt.tprintf("%s commits are only on this branch and will be lost:\n%s", "100 or more" if count >= 100 else fmt.tprint(count), first_lines(lost, 10))
		if !flow_confirm(f, fmt.tprintf("Are you sure you want to delete the branch \"%s\" on the remote \"%s\"?", branch, remote), detail, "&&Delete Remote Branch") do return
		lease := fmt.tprintf("--force-with-lease=refs/heads/%s:%s", branch, ref.oid)
		flow_check(f, flow_git(f, {lane = .Network, may_ask = true}, "push", lease, "--", remote, fmt.tprintf(":refs/heads/%s", branch)), "The remote branch was not deleted")
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Merge, rebase, cherry-pick, revert

@(private)
Join_Mode :: enum u8 {
	Merge,
	Squash,
	Rebase,
	Cherry_Pick,
	Revert,
}

// `ref` "" lets the user pick a branch.
@(private)
join :: proc(s: ^Scm, r: ^Repository, mode: Join_Mode, ref := "") {
	titles := [Join_Mode]string{.Merge = "Merging", .Squash = "Merging", .Rebase = "Rebasing", .Cherry_Pick = "Cherry-Picking", .Revert = "Reverting"}
	ref_action(s, r, titles[mode], {name = ref, mode = int(mode)}, proc(f: ^Flow) {
		a := cast(^Ref_Args)f.data
		mode := Join_Mode(a.mode)
		if a.name == "" {
			refs := make([dynamic]Ref)
			for ref in read_refs(f, "refs/heads", "refs/remotes", "refs/tags") do if !ref.is_head do append(&refs, ref)
			placeholder := "Select a branch to rebase onto" if mode == .Rebase else "Select a branch or tag to merge from"
			ref := pick_ref(f, placeholder, refs[:])
			if ref == nil do return
			a.name = ref.full if ref.kind == .Tag else ref.name // so that the message of the merge has the name
		}
		r: Git_Result
		options := Git_Options{lane = .Write, may_ask = true}
		switch mode {
		case .Merge: r = flow_git(f, options, "merge", "--no-edit", a.name)
		case .Squash: r = flow_git(f, options, "merge", "--squash", a.name)
		case .Rebase: r = flow_git(f, options, ..([]string{"rebase", a.name, "--autostash"})[:3 if f.settings.auto_stash else 2])
		case .Cherry_Pick:
			parents := strings.fields(flow_read_line(f, "log", "-1", "--format=%P", a.name))
			r = flow_git(f, options, ..([]string{"cherry-pick", a.name, "-m", "1"})[:4 if len(parents) > 1 else 2])
		case .Revert:
			parents := strings.fields(flow_read_line(f, "log", "-1", "--format=%P", a.name))
			r = flow_git(f, options, ..([]string{"revert", "--no-edit", a.name, "-m", "1"})[:5 if len(parents) > 1 else 3])
		}
		report_join(f, r, mode)
	})
}

@(private)
report_join :: proc(f: ^Flow, r: Git_Result, mode: Join_Mode) -> bool {
	if r.ok do return true
	names := [Join_Mode]string{.Merge = "merge", .Squash = "merge", .Rebase = "rebase", .Cherry_Pick = "cherry-pick", .Revert = "revert"}
	failures := [Join_Mode]string{.Merge = "The branch was not merged", .Squash = "The branch was not merged", .Rebase = "The branch was not rebased", .Cherry_Pick = "The commit was not picked", .Revert = "The commit was not reverted"}
	#partial switch git_error_of(r) {
	case .Conflict:
		f.failed = true
		flow_notify(f, .Warning, "There are merge conflicts. Resolve them, stage the files and then continue the %s.", names[mode])
		return false
	case .Cherry_Pick_Empty:
		// Nothing of it is new here. git waits for a decision, and skipping loses nothing
		flow_git(f, {lane = .Write}, "cherry-pick", "--skip")
		flow_notify(f, .Info, "The changes of this commit are already here.")
		return false
	}
	return flow_check(f, r, failures[mode])
}

// Continues what was interrupted. During a commit the lane is held already.
@(private)
finish_operation :: proc(f: ^Flow, state: Operation_State, inside_commit := false) -> bool {
	options := Git_Options{lane = .Write, may_ask = true}
	r: Git_Result
	mode := Join_Mode.Rebase
	switch state {
	case .None: return true
	case .Merge: r, mode = flow_git(f, options, "commit", "--no-edit", "--quiet"), .Merge
	case .Rebase:
		if inside_commit && flow_operation(f) == .None do return true
		r = flow_git(f, options, "rebase", "--continue")
	case .Cherry_Pick:
		if flow_operation(f) == .None do return true
		r, mode = flow_git(f, options, "cherry-pick", "--continue"), .Cherry_Pick
	case .Revert: r, mode = flow_git(f, options, "revert", "--continue"), .Revert
	case .Apply_Mailbox: r = flow_git(f, options, "am", "--continue")
	}
	return report_join(f, r, mode)
}

@(private)
operation_continue :: proc(s: ^Scm, r: ^Repository) {
	ref_action(s, r, "Continuing", {}, proc(f: ^Flow) {
		state := flow_operation(f)
		if state == .None {
			flow_notify(f, .Info, "There is nothing to continue.")
			return
		}
		if flow_read(f, "ls-files", "--unmerged", "-z") != "" {
			flow_notify(f, .Warning, "There are still files with merge conflicts. Resolve and stage them first.")
			return
		}
		finish_operation(f, state)
	})
}

@(private)
operation_words := [Operation_State]string{.None = "", .Merge = "merge", .Rebase = "rebase", .Cherry_Pick = "cherry-pick", .Revert = "revert", .Apply_Mailbox = "am"}

@(private)
operation_abort :: proc(s: ^Scm, r: ^Repository) {
	ref_action(s, r, "Aborting", {}, proc(f: ^Flow) {
		state := flow_operation(f)
		if state == .None {
			flow_notify(f, .Info, "There is nothing to abort.")
			return
		}
		word := operation_words[state]
		// Everything that differs from HEAD goes: resolved conflicts too
		changed := flow_read(f, "diff", "--name-only", "HEAD", "--")
		detail := "The branch goes back to where it was before."
		if changed != "" do detail = fmt.tprintf("%s The conflicts that you have resolved and other changes in these files will be lost:\n%s", detail, first_lines(changed, 10))
		if !flow_confirm(f, fmt.tprintf("Are you sure you want to abort the %s?", word), detail, "&&Abort") do return
		flow_check(f, flow_git(f, {lane = .Write}, word, "--abort"), "The operation was not aborted")
	})
}

@(private)
operation_skip :: proc(s: ^Scm, r: ^Repository) {
	ref_action(s, r, "Skipping", {}, proc(f: ^Flow) {
		state := flow_operation(f)
		if state != .Rebase && state != .Cherry_Pick && state != .Revert && state != .Apply_Mailbox {
			flow_notify(f, .Info, "There is no commit to skip.")
			return
		}
		what := flow_read_line(f, "log", "-1", "--format=%h %s", "REBASE_HEAD" if state == .Rebase else "CHERRY_PICK_HEAD" if state == .Cherry_Pick else "REVERT_HEAD" if state == .Revert else "HEAD")
		changed := flow_read(f, "diff", "--name-only", "HEAD", "--")
		detail := fmt.tprintf("The commit is left out: %s", what)
		if changed != "" do detail = fmt.tprintf("%s\n\nThe changes in these files will be lost:\n%s", detail, first_lines(changed, 10))
		if !flow_confirm(f, "Are you sure you want to skip this commit?", detail, "&&Skip") do return
		report_join(f, flow_git(f, {lane = .Write, may_ask = true}, operation_words[state], "--skip"), .Cherry_Pick if state == .Cherry_Pick else .Revert if state == .Revert else .Rebase)
	})
}

@(private)
Reset_Mode :: enum u8 {
	Soft,
	Mixed,
	Hard,
}

@(private)
reset_to :: proc(s: ^Scm, r: ^Repository, commit: string, mode: Reset_Mode) {
	ref_action(s, r, "Resetting", {name = commit, mode = int(mode)}, proc(f: ^Flow) {
		a := cast(^Ref_Args)f.data
		mode := Reset_Mode(a.mode)
		oid := flow_read_line(f, "rev-parse", "--verify", "--quiet", fmt.tprintf("%s^{{commit}}", a.name))
		if oid == "" {
			flow_notify(f, .Warning, "This commit does not exist.")
			return
		}
		commits := flow_read(f, "log", "--format=%h %s", "-100", fmt.tprintf("%s..HEAD", oid))
		b := strings.builder_make()
		if commits != "" do fmt.sbprintf(&b, "These commits leave the branch:\n%s\n", first_lines(commits, 10))
		if mode == .Hard {
			if files := flow_read(f, "diff", "--name-only", "HEAD", "--"); files != "" do fmt.sbprintf(&b, "\nThe uncommitted changes in these files will be FOREVER LOST:\n%s", first_lines(files, 10))
		} else {
			strings.write_string(&b, "\nThe files stay as they are.")
		}
		names := [Reset_Mode]string{.Soft = "--soft", .Mixed = "--mixed", .Hard = "--hard"}
		target := flow_read_line(f, "log", "-1", "--format=%h %s", oid)
		if !flow_confirm(f, fmt.tprintf("Are you sure you want to reset %s to \"%s\"?", f.head.name if f.head.name != "" else "HEAD", target), strings.to_string(b), "&&Reset") do return
		flow_check(f, flow_git(f, {lane = .Write}, "reset", "-q", names[mode], oid, "--"), "The branch was not reset")
	})
}

@(private)
checkout_commit :: proc(s: ^Scm, r: ^Repository, commit: string) {
	ref_action(s, r, "Checking Out", {name = commit}, proc(f: ^Flow) {
		checkout_run(f, "The commit was not checked out", "--detach", (cast(^Ref_Args)f.data).name)
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Tags

@(private)
create_tag :: proc(s: ^Scm, r: ^Repository, commit := "") {
	ref_action(s, r, "Creating Tag", {name = commit}, proc(f: ^Flow) {
		a := cast(^Ref_Args)f.data
		text, ok := flow_input(f, {title = "Tag", placeholder = "Tag name", prompt = "Please provide a tag name", data = f, validate = proc(data: rawptr, value: string) -> string {
			return branch_name_problem(clean_branch_name(value, (cast(^Flow)data).settings.branch_whitespace))
		}})
		if !ok do return
		name := clean_branch_name(text, f.settings.branch_whitespace)
		message, given := flow_input(f, {title = "Tag", placeholder = "Message", prompt = "Please provide a message to annotate the tag, or leave it empty"})
		if !given do return
		arguments := make([dynamic]string)
		append(&arguments, "tag")
		if strings.trim_space(message) != "" do append(&arguments, "-a", "-m", message)
		append(&arguments, "--", name)
		if a.name != "" do append(&arguments, a.name)
		flow_check(f, flow_git(f, {lane = .Write, may_ask = true}, ..arguments[:]), "The tag was not created")
	})
}

@(private)
delete_tag :: proc(s: ^Scm, r: ^Repository, on_remote := false) {
	ref_action(s, r, "Deleting Tag", {flag = on_remote}, proc(f: ^Flow) {
		a := cast(^Ref_Args)f.data
		ref := pick_ref(f, "Select a tag to delete", read_refs(f, "refs/tags"))
		if ref == nil do return
		if a.flag {
			remote, ok := pick_remote(f, "Select a remote to delete the tag from")
			if !ok || !flow_confirm(f, fmt.tprintf("Are you sure you want to delete the tag \"%s\" on the remote \"%s\"?", ref.name, remote), "Other people may use it. The tag stays in this repository.", "&&Delete Remote Tag") do return
			flow_check(f, flow_git(f, {lane = .Network, may_ask = true}, "push", "--", remote, fmt.tprintf(":%s", ref.full)), "The remote tag was not deleted")
			return
		}
		if !flow_confirm(f, fmt.tprintf("Are you sure you want to delete the tag \"%s\"?", ref.name), fmt.tprintf("It points to %s %s", ref.oid[:min(8, len(ref.oid))], ref.subject), "&&Delete Tag") do return
		flow_check(f, flow_git(f, {lane = .Write}, "tag", "-d", "--", ref.name), "The tag was not deleted")
	})
}

@(private)
push_tags :: proc(s: ^Scm, r: ^Repository) {
	ref_action(s, r, "Pushing Tags", {}, proc(f: ^Flow) {
		remote, ok := pick_remote(f, "Pick a remote to push the tags to")
		if !ok do return
		if flow_check(f, flow_git(f, {lane = .Network, may_ask = true}, "push", "--tags", "--", remote), "The tags were not pushed") do flow_notify(f, .Info, "Successfully pushed the tags to %s.", remote)
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Remotes

@(private)
flow_remotes :: proc(f: ^Flow) -> []Remote {
	list := make([dynamic]Remote)
	text := flow_read(f, "remote")
	for name in strings.split_lines_iterator(&text) do if name != "" {
		url := flow_read_line(f, "remote", "get-url", "--", name)
		push_url := flow_read_line(f, "remote", "get-url", "--push", "--", name)
		append(&list, Remote{name, git_hide_password(url), git_hide_password(push_url)})
	}
	return list[:]
}

// The only one, or the one that the user picks.
@(private)
pick_remote :: proc(f: ^Flow, placeholder: string) -> (name: string, ok: bool) {
	remotes := flow_remotes(f)
	if len(remotes) == 0 {
		flow_notify(f, .Warning, "Your repository has no remotes configured.")
		return
	}
	if len(remotes) == 1 do return remotes[0].name, true
	picks := make([]Pick, len(remotes))
	for remote, i in remotes do picks[i] = {label = remote.name, description = remote.push_url, icon = "codicon codicon-cloud"}
	index := flow_pick(f, "Git", placeholder, picks)
	return remotes[index].name if index >= 0 else "", index >= 0
}

// "origin/feature/x" -> "origin", "feature/x"
@(private)
split_upstream :: proc(f: ^Flow, upstream: string) -> (remote, branch: string, ok: bool) {
	names := flow_read(f, "remote")
	for name in strings.split_lines_iterator(&names) {
		if name != "" && strings.has_prefix(upstream, name) && len(upstream) > len(name) + 1 && upstream[len(name)] == '/' && len(name) > len(remote) do remote = name
	}
	if remote == "" do return
	return remote, upstream[len(remote) + 1:], true
}

@(private)
add_remote :: proc(s: ^Scm, r: ^Repository) {
	ref_action(s, r, "Adding Remote", {}, proc(f: ^Flow) {
		url, ok := flow_input(f, {title = "Add Remote", placeholder = "URL", prompt = "Provide the URL of the remote", validate = proc(_: rawptr, value: string) -> string {return url_problem(value)}})
		if !ok do return
		name, given := flow_input(f, {title = "Add Remote", placeholder = "Remote name", prompt = "Please provide a remote name", value = "origin" if len(flow_remotes(f)) == 0 else "", validate = proc(_: rawptr, value: string) -> string {return branch_name_problem(value)}})
		if !given do return
		if !flow_check(f, flow_git(f, {lane = .Write}, "remote", "add", "--", name, strings.trim_space(url)), "The remote was not added") do return
		flow_check(f, flow_git(f, {lane = .Network, may_ask = true}, "fetch", "--", name), "The remote was added, but it cannot be fetched")
	})
}

@(private)
remove_remote :: proc(s: ^Scm, r: ^Repository) {
	ref_action(s, r, "Removing Remote", {}, proc(f: ^Flow) {
		remotes := flow_remotes(f)
		if len(remotes) == 0 {
			flow_notify(f, .Info, "Your repository has no remotes configured.")
			return
		}
		picks := make([]Pick, len(remotes))
		for remote, i in remotes do picks[i] = {label = remote.name, description = remote.fetch_url}
		index := flow_pick(f, "Remove Remote", "Pick a remote to remove", picks)
		if index < 0 do return
		if !flow_confirm(f, fmt.tprintf("Are you sure you want to remove the remote \"%s\"?", remotes[index].name), fmt.tprintf("%s\n\nIts branches go away here and branches that follow them lose their upstream. The remote repository itself is not changed.", remotes[index].fetch_url), "&&Remove Remote") do return
		flow_check(f, flow_git(f, {lane = .Write}, "remote", "remove", "--", remotes[index].name), "The remote was not removed")
	})
}

// An address that git would take for an option or for a program ("ext::sh ...") is refused.
@(private)
url_problem :: proc(value: string) -> string {
	url := strings.trim_space(value)
	if url == "" do return "Please provide a URL."
	if strings.has_prefix(url, "-") || strings.contains(url, "::") do return "This is not the URL of a repository."
	return ""
}

@(private)
Fetch_Mode :: enum u8 {
	Default,
	Prune,
	All,
}

@(private)
fetch :: proc(s: ^Scm, r: ^Repository, mode := Fetch_Mode.Default) {
	ref_action(s, r, "Fetching", {mode = int(mode)}, proc(f: ^Flow) {
		mode := Fetch_Mode((cast(^Ref_Args)f.data).mode)
		if flow_read(f, "remote") == "" {
			flow_notify(f, .Warning, "This repository has no remotes configured to fetch from.")
			return
		}
		arguments := make([dynamic]string)
		append(&arguments, "fetch")
		if mode == .Prune || f.settings.prune do append(&arguments, "--prune")
		if mode == .All do append(&arguments, "--all")
		flow_check(f, flow_git(f, {lane = .Network, may_ask = true}, ..arguments[:]), "The remote was not fetched")
	})
}

@(private)
Pull_Mode :: enum u8 {
	Default,
	Rebase,
	From, // asks for the remote and branch
}

@(private)
pull :: proc(s: ^Scm, r: ^Repository, mode := Pull_Mode.Default) {
	ref_action(s, r, "Pulling", {mode = int(mode)}, proc(f: ^Flow) {
		switch Pull_Mode((cast(^Ref_Args)f.data).mode) {
		case .Default: pull_run(f, false)
		case .Rebase: pull_run(f, true)
		case .From:
			ref := pick_ref(f, "Pick a branch to pull from", read_refs(f, "refs/remotes"))
			if ref == nil do return
			if remote, branch, ok := split_upstream(f, ref.name); ok do pull_run(f, false, remote, branch)
		}
	})
}

@(private)
pull_run :: proc(f: ^Flow, rebase: bool, remote := "", branch := "") -> bool {
	if remote == "" && f.head.upstream == "" {
		flow_notify(f, .Warning, "The branch \"%s\" has no remote branch to pull from. Publish it or choose \"Pull from...\".", f.head.name if f.head.name != "" else "HEAD")
		return false
	}
	// First the part that uses the network, so that everything else can go on meanwhile
	fetched := make([dynamic]string)
	append(&fetched, "fetch")
	if f.settings.pull_tags do append(&fetched, "--tags")
	if f.settings.prune do append(&fetched, "--prune")
	if remote != "" do append(&fetched, "--", remote, branch)
	r := flow_git(f, {lane = .Network, may_ask = true}, ..fetched[:])
	if git_error_of(r) == .Tag_Conflict {
		// Tags that differ stay as they are here
		for &argument in fetched do if argument == "--tags" do argument = "--no-tags"
		r = flow_git(f, {lane = .Network, may_ask = true}, ..fetched[:])
	}
	if !flow_check(f, r, "The changes were not pulled") do return false

	target := "FETCH_HEAD" if remote != "" else "@{upstream}"
	if remote != "" do target = flow_read_line(f, "rev-parse", "FETCH_HEAD")
	counts := strings.fields(flow_read_line(f, "rev-list", "--left-right", "--count", fmt.tprintf("HEAD...%s", target)))
	if len(counts) == 2 && counts[1] == "0" do return true // nothing new
	with_rebase := rebase
	diverged := len(counts) == 2 && counts[0] != "0" && counts[1] != "0"
	if diverged && !rebase {
		configured := flow_read_line(f, "config", "--get", fmt.tprintf("branch.%s.rebase", f.head.name))
		if configured == "" do configured = flow_read_line(f, "config", "--get", "pull.rebase")
		switch configured {
		case "false":
		case "":
			switch flow_choose(f, "Your branch and the remote branch have diverged.", fmt.tprintf("You have %s commits that the remote does not have, and it has %s that you do not have.", counts[0], counts[1]), "&&Merge", "&&Rebase") {
			case 0:
			case 1: with_rebase = true
			case: return false
			}
		case: with_rebase = true
		}
	}
	options := Git_Options{lane = .Write, may_ask = true}
	arguments := make([dynamic]string)
	if with_rebase do append(&arguments, "rebase")
	else do append(&arguments, "merge", "--no-edit")
	if f.settings.auto_stash do append(&arguments, "--autostash")
	append(&arguments, target)
	return report_join(f, flow_git(f, options, ..arguments[:]), .Rebase if with_rebase else .Merge)
}

@(private)
Push_Options :: struct {
	force: bool,
	to:    bool, // asks for the remote
	tags:  bool,
}

@(private)
push_action :: proc(s: ^Scm, r: ^Repository, options := Push_Options{}) {
	f := action_create(s, r, "Pushing", proc(f: ^Flow) {push(f, (cast(^Push_Options)f.data)^)})
	if f == nil do return
	flow_args(f, Push_Options)^ = options
	flow_start(f)
}

@(private)
push :: proc(f: ^Flow, options: Push_Options) -> bool {
	if f.head.name == "" {
		flow_notify(f, .Warning, "Please check out a branch to push to a remote.")
		return false
	}
	if f.head.oid == "" {
		flow_notify(f, .Warning, "There is nothing to push yet.")
		return false
	}
	remote, branch: string
	set_upstream := false
	if options.to || f.head.upstream == "" {
		if !options.to {
			// The branch is new on the remote: publish it
			if flow_read(f, "remote") == "" {
				flow_notify(f, .Warning, "Your repository has no remotes configured to push to.")
				return false
			}
			if !flow_confirm(f, fmt.tprintf("The branch \"%s\" has no remote branch. Would you like to publish this branch?", f.head.name), "", "&&OK") do return false
		}
		ok: bool
		remote, ok = pick_remote(f, "Pick a remote to publish the branch to")
		if !ok do return false
		branch, set_upstream = f.head.name, f.head.upstream == ""
	} else {
		ok: bool
		remote, branch, ok = split_upstream(f, f.head.upstream)
		if !ok {
			flow_notify(f, .Warning, "The upstream \"%s\" does not belong to a remote.", f.head.upstream)
			return false
		}
	}
	arguments := make([dynamic]string)
	append(&arguments, "push")
	if options.tags || f.settings.follow_tags do append(&arguments, "--follow-tags")
	if set_upstream do append(&arguments, "--set-upstream")
	if options.force {
		if !f.settings.allow_force_push {
			flow_notify(f, .Error, "Force push is not allowed, please enable it with the \"git.allowForcePush\" setting.")
			return false
		}
		tracking := fmt.tprintf("refs/remotes/%s/%s", remote, branch)
		known := flow_read_line(f, "rev-parse", "--verify", "--quiet", tracking)
		detail := "The branch does not exist on the remote yet."
		if known != "" {
			lost := flow_read(f, "log", "--format=%h %an: %s", "-100", fmt.tprintf("HEAD..%s", tracking))
			detail = fmt.tprintf("These commits on the remote will be lost:\n%s", first_lines(lost, 10)) if lost != "" else "All commits that you know on the remote are part of your branch."
			detail = fmt.tprintf("%s\n\nIf the remote has anything newer, nothing is overwritten.", detail)
		}
		if !flow_confirm(f, fmt.tprintf("You are about to force push your changes to %s/%s. This can be destructive and could inadvertently overwrite changes made by others.\n\nAre you sure to continue?", remote, branch), detail, "&&Force Push") do return false
		// Exactly what the user has seen; an empty name means that the branch must not exist
		append(&arguments, fmt.tprintf("--force-with-lease=refs/heads/%s:%s", branch, known))
	}
	append(&arguments, "--", remote, fmt.tprintf("refs/heads/%s:refs/heads/%s", f.head.name, branch))
	r := flow_git(f, {lane = .Network, may_ask = true}, ..arguments[:])
	if !options.force && git_error_of(r) == .Push_Rejected {
		f.failed = true
		if flow_choose(f, fmt.tprintf("The remote has changes that you do not have, so \"%s\" was not pushed.", f.head.name), "Pull them first, then push again.", "&&Pull") == 0 && pull_run(f, f.settings.rebase_when_sync) {
			return push(f, options)
		}
		return false
	}
	if !flow_check(f, r, "The changes were not pushed") do return false
	if f.settings.show_push_success do flow_notify(f, .Info, "Successfully pushed.")
	return true
}

@(private)
publish_branch :: proc(s: ^Scm, r: ^Repository) {
	ref_action(s, r, "Publishing Branch", {}, proc(f: ^Flow) {
		if f.head.name == "" || f.head.oid == "" {
			flow_notify(f, .Warning, "Please check out a branch with commits to publish it.")
			return
		}
		remote, ok := pick_remote(f, fmt.tprintf("Pick a remote to publish the branch \"%s\" to", f.head.name))
		if !ok do return
		flow_check(f, flow_git(f, {lane = .Network, may_ask = true}, "push", "--set-upstream", "--", remote, fmt.tprintf("refs/heads/%s:refs/heads/%s", f.head.name, f.head.name)), "The branch was not published")
	})
}

@(private)
sync_changes :: proc(s: ^Scm, r: ^Repository) {
	ref_action(s, r, "Synchronizing Changes", {}, proc(f: ^Flow) {sync_run(f)})
}

@(private)
sync_run :: proc(f: ^Flow) {
	if f.head.name != "" && f.head.upstream == "" {
		push(f, {})
		return
	}
	if f.settings.confirm_sync {
		switch flow_choose(f, fmt.tprintf("This action will pull and push commits from and to \"%s\".", f.head.upstream), "", "&&OK", "OK, &&Don't Show Again", severity = .Info) {
		case 0:
		case 1: flow_sync(f, nil, proc(f: ^Flow, _: rawptr) {setting_write(f.scm.w, "git.confirmSync", false)})
		case: return
		}
	}
	if !pull_run(f, f.settings.rebase_when_sync) do return
	flow_reread_head(f)
	if f.head.ahead > 0 || !f.head.has_counts do push(f, {})
}

// Stops what uses the network or writes. Asked for by the user.
@(private)
cancel_running :: proc(s: ^Scm, r: ^Repository) {
	flows := slice.clone(s.flows[:], context.temp_allocator)
	for f in flows do if f.title != "" && f.repo == r do flow_cancel(f)
}

// ---------------------------------------------------------------------------------------------------------------------
// Worktrees and submodules

@(private)
add_worktree :: proc(s: ^Scm, r: ^Repository) {
	ref_action(s, r, "Creating Worktree", {}, proc(f: ^Flow) {
		refs := read_refs(f, "refs/heads", "refs/remotes")
		picks := make([dynamic]Pick)
		append(&picks, Pick{label = "Create new branch...", icon = "codicon codicon-plus", always_show = true})
		order := append_ref_picks(&picks, refs)
		index := flow_pick(f, "Create Worktree", "Select a branch to create the new worktree from", picks[:])
		if index < 0 do return
		name: string
		arguments := make([dynamic]string)
		append(&arguments, "worktree", "add")
		reference: string
		if index == 0 {
			ok: bool
			name, ok = ask_branch_name(f, "")
			if !ok do return
			append(&arguments, "-b", name)
			reference = "HEAD"
		} else {
			ref := order[index - 1]
			if ref == nil do return
			if ref.kind == .Remote {
				_, branch, ok := split_upstream(f, ref.name)
				if !ok do return
				name = branch
				append(&arguments, "--track", "-b", branch)
				reference = ref.full
			} else {
				name, reference = ref.name, ref.name
			}
		}
		parent, ok := flow_folder(f, "Choose the folder in which the worktree is created", "Create Worktree Here")
		if !ok do return
		folder, _ := strings.replace_all(name, "/", "-")
		path := fmt.tprintf("%s/%s-%s", parent, base.posix_basename(f.root), folder)
		if os.exists(path) {
			flow_notify(f, .Error, "\"%s\" already exists.", path)
			return
		}
		append(&arguments, "--", path, reference)
		if !flow_check(f, flow_git(f, {lane = .Write}, ..arguments[:]), "The worktree was not created") do return
		offer_to_open(f, path, "Would you like to open the new worktree?")
	})
}

// Open it in a window of its own, with its own question about trust; or remove it.
@(private)
worktree_do :: proc(s: ^Scm, r: ^Repository, remove: bool) {
	ref_action(s, r, "Removing Worktree" if remove else "Reading Worktrees", {flag = remove}, proc(f: ^Flow) {
		a := cast(^Ref_Args)f.data
		trees := make([dynamic]Worktree)
		for tree, i in list_worktrees(f, f.root) do if i > 0 || !a.flag do if !tree.is_bare && strings.trim_right(tree.path, "/") != f.root do append(&trees, tree)
		if len(trees) == 0 {
			flow_notify(f, .Info, "There are no other worktrees.")
			return
		}
		picks := make([]Pick, len(trees))
		for tree, i in trees do picks[i] = {label = base.posix_basename(tree.path), description = tree.branch if tree.branch != "" else tree.oid[:min(8, len(tree.oid))], detail = tree.path}
		index := flow_pick(f, "Worktrees", "Select a worktree to delete" if a.flag else "Select a worktree to open", picks)
		if index < 0 do return
		tree := trees[index]
		if !a.flag {
			a.path = tree.path
			return
		}
		changed := ""
		if os.exists(tree.path) do changed = string(flow_git(f, {lane = .Read, directory = tree.path}, "status", "--porcelain").stdout)
		detail := tree.path
		if changed != "" do detail = fmt.tprintf("%s\n\nThe uncommitted changes in these files will be FOREVER LOST:\n%s", detail, first_lines(changed, 10))
		if !flow_confirm(f, fmt.tprintf("Are you sure you want to delete the worktree \"%s\"?", base.posix_basename(tree.path)), detail, "&&Delete Worktree") do return
		if changed != "" do flow_check(f, flow_git(f, {lane = .Write}, "worktree", "remove", "--force", "--", tree.path), "The worktree was not deleted")
		else do flow_check(f, flow_git(f, {lane = .Write}, "worktree", "remove", "--", tree.path), "The worktree was not deleted")
	}, proc(f: ^Flow) {
		a := cast(^Ref_Args)f.data
		if f.scm != nil && a.path != "" do wb.application_open_paths({{path = a.path}}, {new_window = true})
	})
}

@(private)
update_submodules :: proc(s: ^Scm, r: ^Repository) {
	ref_action(s, r, "Updating Submodules", {}, proc(f: ^Flow) {
		flow_check(f, flow_git(f, {lane = .Write, may_ask = true}, "submodule", "update", "--init", "--recursive"), "The submodules were not updated")
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// New repositories

@(private)
offer_to_open :: proc(f: ^Flow, path, question: string) {
	Open :: struct {
		path:       string,
		new_window: bool,
	}
	mode := f.settings.open_after_clone
	is_empty := false
	flow_sync(f, &is_empty, proc(f: ^Flow, data: rawptr) {(cast(^bool)data)^ = len(f.scm.w.workspace.folders) == 0})
	o := Open{path = path}
	switch {
	case mode == "always" || mode == "whenNoFolderOpen" && is_empty:
	case mode == "alwaysNewWindow": o.new_window = true
	case:
		switch flow_choose(f, question, path, "&&Open", "Open in &&New Window", severity = .Info) {
		case 0:
		case 1: o.new_window = true
		case: return
		}
	}
	flow_sync(f, &o, proc(f: ^Flow, data: rawptr) {
		o := cast(^Open)data
		wb.application_open_paths({{path = o.path}}, {window = f.scm.w.id, new_window = o.new_window, reuse_window = !o.new_window})
	})
}

// Works without an open repository. The hooks of a cloned repository do not run and its files are not opened without a question.
@(private)
clone :: proc(s: ^Scm, url := "", recursive := false) {
	if s.client.executable == "" {
		scm_need_git(s, clone_later if !recursive else clone_recursive_later)
		return
	}
	f := flow_create(s, nil, clone_run)
	f.title = "Cloning"
	a := flow_args(f, Ref_Args)
	a.name, a.flag = flow_text(f, url), recursive
	flow_start(f)
}

@(private = "file")
clone_later :: proc(s: ^Scm) {clone(s)}
@(private = "file")
clone_recursive_later :: proc(s: ^Scm) {clone(s, recursive = true)}

@(private = "file")
clone_run :: proc(f: ^Flow) {
	a := cast(^Ref_Args)f.data
	url := strings.trim_space(a.name)
	if url == "" {
		text, ok := flow_input(f, {title = "Clone Repository", placeholder = "Repository URL", prompt = "Provide the URL of a git repository", validate = proc(_: rawptr, value: string) -> string {return url_problem(value)}})
		if !ok do return
		url = strings.trim_space(text)
	}
	if problem := url_problem(url); problem != "" {
		flow_notify(f, .Error, "%s", problem)
		return
	}
	name := strings.trim_suffix(strings.trim_right(url, "/"), ".git")
	if at := strings.last_index_any(name, "/:"); at >= 0 do name = name[at + 1:]
	if name == "" || name == "." || name == ".." || strings.has_prefix(name, "-") do name = "repository"
	parent := f.settings.clone_directory
	if strings.has_prefix(parent, "~/") do for v in f.client.environment do if strings.has_prefix(v, "HOME=") do parent = strings.concatenate({v[5:], parent[1:]})
	if !strings.has_prefix(parent, "/") || !os.is_directory(parent) {
		ok: bool
		parent, ok = flow_folder(f, "Choose a folder to clone the repository into", "Select as Repository Destination")
		if !ok do return
	}
	path := fmt.tprintf("%s/%s", strings.trim_right(parent, "/"), name)
	for n := 1; os.exists(path); n += 1 do path = fmt.tprintf("%s/%s-%d", strings.trim_right(parent, "/"), name, n)

	progress := progress_open(f, fmt.tprintf("Cloning git repository \"%s\"...", git_hide_password(url)))
	arguments := make([dynamic]string)
	append(&arguments, "clone", "--progress")
	if a.flag do append(&arguments, "--recursive")
	append(&arguments, "--", url, path)
	r := flow_git(f, {directory = parent, may_ask = true, on_stderr = clone_progress}, ..arguments[:])
	progress_close(progress)
	if !flow_check(f, r, "The repository was not cloned") do return
	offer_to_open(f, path, "Would you like to open the cloned repository?")
}

// "Receiving objects:  45% (450/1000)"
@(private = "file")
clone_progress :: proc(data: rawptr, bytes: []u8) {
	f := cast(^Flow)data
	text := string(bytes)
	last := ""
	for part in strings.split_iterator(&text, "\r") do if strings.contains(part, "%") do last = part
	if last == "" do return
	if line := strings.last_index_byte(last, '\n'); line >= 0 do last = last[line + 1:]
	progress_report(f, strings.trim_space(strings.trim_prefix(last, "remote: ")))
}

@(private)
init_repository :: proc(s: ^Scm) {
	if s.client.executable == "" {
		scm_need_git(s, init_repository)
		return
	}
	f := flow_create(s, nil, proc(f: ^Flow) {
		folders := (cast(^Path_Args)f.data)
		target := ""
		switch len(folders.paths) {
		case 0:
			ok: bool
			target, ok = flow_folder(f, "Choose a folder to initialize as a repository", "Initialize Repository")
			if !ok do return
		case 1: target = folders.paths[0]
		case:
			picks := make([dynamic]Pick)
			for path in folders.paths do append(&picks, Pick{label = base.posix_basename(path), description = path, icon = "codicon codicon-folder"})
			append(&picks, Pick{label = "Choose Folder...", icon = "codicon codicon-folder-opened"})
			index := flow_pick(f, "Initialize Repository", "Pick a workspace folder to initialize a git repo in", picks[:])
			if index < 0 do return
			if index < len(folders.paths) {
				target = folders.paths[index]
			} else {
				ok: bool
				target, ok = flow_folder(f, "Choose a folder to initialize as a repository", "Initialize Repository")
				if !ok do return
			}
		}
		arguments := make([dynamic]string)
		append(&arguments, "init", "-q")
		if git_version_at_least(f.client, 2, 28) && f.settings.default_branch != "" do append(&arguments, "-b", f.settings.default_branch)
		if !flow_check(f, flow_git(f, {directory = target}, ..arguments[:]), "The repository was not created") do return
		for path in folders.paths do if path == target {
			folders.flag = true
			return
		}
		offer_to_open(f, target, "Would you like to open the initialized repository?")
	}, proc(f: ^Flow) {
		if f.scm != nil && (cast(^Path_Args)f.data).flag do scm_scan(f.scm)
	})
	f.title = "Initializing Repository"
	a := flow_args(f, Path_Args)
	list := make([dynamic]string, f.allocator)
	if wb.workspace_is_trusted(s.w) do for folder in s.w.workspace.folders do if folder.uri.scheme == "file" do append(&list, base.uri_fs_path(folder.uri, f.allocator))
	a.paths = list[:]
	flow_start(f)
}
