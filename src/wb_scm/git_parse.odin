// Written for Hypercode; behaviour follows vscode/extensions/git/src/git.ts (MIT)
// Reads what git prints. All strings are slices of the text, and lists come from `allocator`.
package wb_scm

import "base:runtime"
import "core:strconv"
import "core:strings"
import "hc:base"

Group :: enum u8 {
	Merge,
	Index,
	Working_Tree,
	Untracked,
}

// What happened to a file on one side.
Change_Kind :: enum u8 {
	Modified,
	Added,
	Deleted,
	Renamed,
	Copied,
	Type_Changed,
	Untracked,
	Intent_To_Add,
	Both_Deleted,
	Added_By_Us,
	Deleted_By_Them,
	Added_By_Them,
	Deleted_By_Us,
	Both_Added,
	Both_Modified,
}

Change :: struct {
	path:         string, // relative to the root, with '/'
	original:     string, // of a rename or copy
	group:        Group,
	kind:         Change_Kind,
	is_submodule: bool,
	is_folder:    bool, // an untracked folder that git did not look into, such as another repository; the path ends with '/'
}

Head :: struct {
	name:          string, // the branch; "" when detached
	oid:           string, // "" before the first commit
	upstream:      string, // "origin/main"
	ahead, behind: int,
	has_counts:    bool, // false: the upstream branch does not exist (any more)
}

Operation_State :: enum u8 {
	None,
	Merge,
	Rebase,
	Cherry_Pick,
	Revert,
	Apply_Mailbox,
}

@(private)
head_copy :: proc(h: Head, allocator: runtime.Allocator) -> Head {
	c := h
	c.name = strings.clone(h.name, allocator)
	c.oid = strings.clone(h.oid, allocator)
	c.upstream = strings.clone(h.upstream, allocator)
	return c
}

// Cuts off the text before `separator`, which must be one byte. False at the end.
@(private)
next_field :: proc(rest: ^string, separator: u8 = 0) -> (field: string, ok: bool) {
	if len(rest) == 0 do return "", false
	i := strings.index_byte(rest^, separator)
	if i < 0 {
		field = rest^
		rest^ = ""
	} else {
		field = rest[:i]
		rest^ = rest[i + 1:]
	}
	return field, true
}

@(private = "file")
skip_fields :: proc(line: string, count: int) -> string {
	rest := line
	for _ in 0 ..< count do next_field(&rest, ' ')
	return rest
}

@(private = "file")
kind_of :: proc(letter: u8) -> Change_Kind {
	switch letter {
	case 'A': return .Added
	case 'D': return .Deleted
	case 'R': return .Renamed
	case 'C': return .Copied
	case 'T': return .Type_Changed
	}
	return .Modified
}

@(private)
Parsed_Status :: struct {
	head:     Head,
	stashes:  int,
	changes:  [Group][dynamic]Change,
	ignored:  [dynamic]string, // folders end with '/'
	too_many: bool,
}

// git status --porcelain=v2 --branch --show-stash -z
@(private)
parse_status :: proc(text: string, limit: int, allocator: runtime.Allocator) -> (s: Parsed_Status) {
	for &list in s.changes do list.allocator = allocator
	s.ignored.allocator = allocator
	rest := text
	count := 0
	for line in next_field(&rest) {
		if len(line) < 2 do continue
		if limit > 0 && count >= limit {
			s.too_many = true
			break
		}
		switch line[0] {
		case '#':
			key, _, value := strings.partition(line[2:], " ")
			switch key {
			case "branch.oid": if value != "(initial)" do s.head.oid = value
			case "branch.head": if value != "(detached)" do s.head.name = value
			case "branch.upstream": s.head.upstream = value
			case "branch.ab":
				ahead, _, behind := strings.partition(value, " ")
				s.head.ahead = strconv.parse_int(strings.trim_prefix(ahead, "+"), 10) or_else 0
				s.head.behind = strconv.parse_int(strings.trim_prefix(behind, "-"), 10) or_else 0
				s.head.has_counts = true
			case "stash": s.stashes = strconv.parse_int(value, 10) or_else 0
			}
		case '1', '2':
			if len(line) < 9 do continue
			count += 1
			x, y := line[2], line[3]
			is_submodule := line[5] == 'S'
			c := Change{path = skip_fields(line, 8 if line[0] == '1' else 9), is_submodule = is_submodule}
			if line[0] == '2' do c.original, _ = next_field(&rest)
			if x != '.' {
				i := c
				i.group, i.kind = .Index, kind_of(x)
				if x != 'R' && x != 'C' do i.original = ""
				append(&s.changes[.Index], i)
			}
			if y != '.' {
				wt := c
				wt.group, wt.kind = .Working_Tree, kind_of(y)
				if y == 'A' do wt.kind = .Intent_To_Add
				if y != 'R' && y != 'C' do wt.original = ""
				append(&s.changes[.Working_Tree], wt)
			}
		case 'u':
			if len(line) < 9 do continue
			count += 1
			kind: Change_Kind
			switch line[2:4] {
			case "DD": kind = .Both_Deleted
			case "AU": kind = .Added_By_Us
			case "UD": kind = .Deleted_By_Them
			case "UA": kind = .Added_By_Them
			case "DU": kind = .Deleted_By_Us
			case "AA": kind = .Both_Added
			case: kind = .Both_Modified
			}
			append(&s.changes[.Merge], Change{path = skip_fields(line, 10), group = .Merge, kind = kind, is_submodule = line[5] == 'S'})
		case '?':
			count += 1
			path := line[2:]
			append(&s.changes[.Untracked], Change{path = path, group = .Untracked, kind = .Untracked, is_folder = strings.has_suffix(path, "/")})
		case '!':
			append(&s.ignored, line[2:])
		}
	}
	return
}

Ref_Kind :: enum u8 {
	Branch,
	Remote,
	Tag,
}

Ref :: struct {
	kind:           Ref_Kind,
	name:           string, // "main", "origin/main", "v1.0"
	full:           string, // "refs/heads/main"
	oid:            string, // the commit, also for an annotated tag
	upstream:       string, // "refs/remotes/origin/main"
	track:          string, // "[ahead 1, behind 2]", "[gone]"
	time:           int, // of the commit, seconds
	author:         string,
	subject:        string,
	worktree:       string, // the folder in which the branch is checked out
	is_head:        bool,
}

@(private)
REF_FORMAT :: "--format=%(refname)%00%(objectname)%00%(*objectname)%00%(upstream)%00%(upstream:track)%00%(committerdate:unix)%00%(*committerdate:unix)%00%(authorname)%00%(subject)%00%(HEAD)%00%(worktreepath)%00"
// Before 2.23, which added the folder.
@(private)
REF_FORMAT_OLD :: "--format=%(refname)%00%(objectname)%00%(*objectname)%00%(upstream)%00%(upstream:track)%00%(committerdate:unix)%00%(*committerdate:unix)%00%(authorname)%00%(subject)%00%(HEAD)%00%00"

@(private)
parse_refs :: proc(text: string, allocator: runtime.Allocator) -> []Ref {
	list := make([dynamic]Ref, allocator)
	rest := text
	for {
		rest = strings.trim_left(rest, "\r\n")
		fields: [11]string
		for &field in fields {
			ok: bool
			field, ok = next_field(&rest)
			if !ok do return list[:]
		}
		r := Ref{full = fields[0], oid = fields[2] if fields[2] != "" else fields[1], upstream = fields[3], track = fields[4], author = fields[7], subject = fields[8], is_head = fields[9] == "*", worktree = fields[10]}
		r.time = strconv.parse_int(fields[6] if fields[6] != "" else fields[5], 10) or_else 0
		switch {
		case strings.has_prefix(r.full, "refs/heads/"): r.kind, r.name = .Branch, r.full[len("refs/heads/"):]
		case strings.has_prefix(r.full, "refs/tags/"): r.kind, r.name = .Tag, r.full[len("refs/tags/"):]
		case strings.has_prefix(r.full, "refs/remotes/"):
			r.kind, r.name = .Remote, r.full[len("refs/remotes/"):]
			if strings.has_suffix(r.name, "/HEAD") do continue
		case: continue
		}
		append(&list, r)
	}
}

Commit :: struct {
	oid:          string,
	parents:      []string,
	author:       string,
	mail:         string,
	time:         int, // of the author, seconds
	commit_time:  int,
	refs:         string, // "HEAD -> refs/heads/main, tag: refs/tags/v1"
	subject:      string,
	body:         string,
}

// For a command with -z and --decorate=full.
@(private)
LOG_FORMAT :: "--format=%H%x00%P%x00%an%x00%ae%x00%at%x00%ct%x00%D%x00%s%x00%b"

@(private)
parse_log :: proc(text: string, allocator: runtime.Allocator) -> []Commit {
	list := make([dynamic]Commit, allocator)
	rest := text
	for {
		fields: [9]string
		for &field, i in fields {
			ok: bool
			field, ok = next_field(&rest)
			if !ok && i < 8 do return list[:]
		}
		c := Commit{oid = strings.trim_left(fields[0], "\n"), author = fields[2], mail = fields[3], refs = fields[6], subject = fields[7], body = strings.trim_space(fields[8])}
		c.time = strconv.parse_int(fields[4], 10) or_else 0
		c.commit_time = strconv.parse_int(fields[5], 10) or_else 0
		if fields[1] != "" do c.parents = strings.split(fields[1], " ", allocator)
		append(&list, c)
	}
}

Stash :: struct {
	oid:         string,
	description: string, // "WIP on main: 1234567 subject"
	time:        int,
}

@(private)
STASH_FORMAT :: "--format=%H%x00%gs%x00%ct"

// The place in the list is the number of the stash.
@(private)
parse_stashes :: proc(text: string, allocator: runtime.Allocator) -> []Stash {
	list := make([dynamic]Stash, allocator)
	rest := text
	for {
		oid := next_field(&rest) or_break
		description := next_field(&rest) or_break
		time := next_field(&rest) or_break
		append(&list, Stash{oid, description, strconv.parse_int(time, 10) or_else 0})
	}
	return list[:]
}

Worktree :: struct {
	path:        string,
	oid:         string,
	branch:      string, // "main"; "" when detached
	is_bare:     bool,
	is_locked:   bool,
	is_prunable: bool,
}

// `separator` is 0 with -z and a line break without.
@(private)
parse_worktrees :: proc(text: string, separator: u8, allocator: runtime.Allocator) -> []Worktree {
	list := make([dynamic]Worktree, allocator)
	rest := text
	for line in next_field(&rest, separator) {
		key, _, value := strings.partition(line, " ")
		if key == "worktree" {
			append(&list, Worktree{path = base.path_normalize(value, allocator) if base.IS_WINDOWS else value})
			continue
		}
		if len(list) == 0 do continue
		w := &list[len(list) - 1]
		switch key {
		case "HEAD": w.oid = value
		case "branch": w.branch = strings.trim_prefix(value, "refs/heads/")
		case "bare": w.is_bare = true
		case "locked": w.is_locked = true
		case "prunable": w.is_prunable = true
		}
	}
	return list[:]
}

// ---------------------------------------------------------------------------------------------------------------------

// A file of a diff.
Diff_Entry :: struct {
	old_mode, new_mode: string,
	old_oid, new_oid:   string,
	kind:               Change_Kind,
	path:               string,
	original:           string, // the path before, of a rename or copy
	patch:              []u8, // from "diff --git" on, byte for byte as git printed it
	is_binary:          bool,
}

// The output of a diff with --patch-with-raw -z.
@(private)
parse_raw_diff :: proc(output: []u8, allocator: runtime.Allocator) -> []Diff_Entry {
	list := make([dynamic]Diff_Entry, allocator)
	rest := string(output)
	for len(rest) > 0 && rest[0] == ':' {
		header := next_field(&rest) or_break
		header = header[1:]
		e: Diff_Entry
		e.old_mode, _ = next_field(&header, ' ')
		e.new_mode, _ = next_field(&header, ' ')
		e.old_oid, _ = next_field(&header, ' ')
		e.new_oid, _ = next_field(&header, ' ')
		letter := header[0] if len(header) > 0 else 'M'
		e.kind = kind_of(letter)
		if letter == 'U' do e.kind = .Both_Modified
		e.path = next_field(&rest) or_break
		if letter == 'R' || letter == 'C' {
			e.original = e.path
			e.path = next_field(&rest) or_break
		}
		append(&list, e)
	}
	if len(rest) > 0 && rest[0] == 0 do rest = rest[1:]

	patches := split_patches(rest, allocator)
	at := 0
	for &e in list {
		if at >= len(patches) do break
		if e.kind == .Both_Modified && !strings.has_prefix(patches[at], "diff --git ") {
			// "* Unmerged path"
			continue
		}
		e.patch = transmute([]u8)patches[at]
		at += 1
		// A change of the type is a deletion and an addition, each with a header
		if e.kind == .Type_Changed && at < len(patches) {
			size := len(e.patch) + len(patches[at])
			e.patch = transmute([]u8)string((cast([^]u8)raw_data(e.patch))[:size])
			at += 1
		}
		e.is_binary = patch_is_binary(string(e.patch))
	}
	return list[:]
}

// Lines of the contents never begin with a "d", so the headers are easy to find.
@(private)
split_patches :: proc(text: string, allocator: runtime.Allocator) -> []string {
	HEADER :: "diff --git "
	list := make([dynamic]string, allocator)
	start := -1
	at := 0
	for at < len(text) {
		if strings.has_prefix(text[at:], HEADER) {
			if start >= 0 do append(&list, text[start:at])
			start = at
		}
		line := strings.index_byte(text[at:], '\n')
		if line < 0 do break
		at += line + 1
	}
	if start >= 0 do append(&list, text[start:])
	return list[:]
}

@(private = "file")
patch_is_binary :: proc(patch: string) -> bool {
	rest := patch
	for line in strings.split_lines_iterator(&rest) {
		if strings.has_prefix(line, "@@ ") do return false
		if strings.has_prefix(line, "Binary files ") || line == "GIT binary patch" do return true
	}
	return false
}

// ---------------------------------------------------------------------------------------------------------------------

Blame_Commit :: struct {
	oid:             string,
	author, mail:    string,
	time:            int,
	subject:         string,
	is_uncommitted:  bool,
}

// One commit for a range of lines; numbers start at 1.
Blame_Range :: struct {
	commit:    int, // into the commits
	line:      int,
	count:     int,
	original:  int, // the line in that commit
}

// git blame --porcelain
@(private)
parse_blame :: proc(text: string, allocator: runtime.Allocator) -> (commits: []Blame_Commit, ranges: []Blame_Range) {
	commit_list := make([dynamic]Blame_Commit, allocator)
	range_list := make([dynamic]Blame_Range, allocator)
	by_oid := make(map[string]int, allocator)
	current := -1
	rest := text
	for line in next_field(&rest, '\n') {
		if len(line) == 0 do continue
		if line[0] == '\t' {
			current = -1
			continue
		}
		if current < 0 {
			header := line
			oid := next_field(&header, ' ') or_continue
			original, _ := next_field(&header, ' ')
			final, _ := next_field(&header, ' ')
			count, has_count := next_field(&header, ' ')
			known: bool
			current, known = by_oid[oid]
			if !known {
				current = len(commit_list)
				by_oid[oid] = current
				append(&commit_list, Blame_Commit{oid = oid, is_uncommitted = strings.trim_left(oid, "0") == ""})
			}
			if has_count {
				append(&range_list, Blame_Range{current, strconv.parse_int(final, 10) or_else 0, strconv.parse_int(count, 10) or_else 1, strconv.parse_int(original, 10) or_else 0})
			}
			continue
		}
		c := &commit_list[current]
		key, _, value := strings.partition(line, " ")
		switch key {
		case "author": c.author = value
		case "author-mail": c.mail = strings.trim(value, "<>")
		case "author-time": c.time = strconv.parse_int(value, 10) or_else 0
		case "summary": c.subject = value
		}
	}
	return commit_list[:], range_list[:]
}

// git config -z --get-regexp: "key\nvalue\0"
@(private)
next_config_entry :: proc(rest: ^string) -> (key, value: string, ok: bool) {
	entry := next_field(rest) or_return
	key, _, value = strings.partition(entry, "\n")
	return key, value, true
}
