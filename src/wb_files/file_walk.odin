// Written for Hypercode; behaviour follows ripgrep's `--files` as vscode/src/vs/workbench/services/search/node/ripgrepFileSearch.ts (MIT)
// calls it.
// Lists the files of folders on several threads, without those that ignore files and exclude settings hide. Quick open and the search
// use it. For the rules see file_walk_ignore.odin and file_walk_exclude.odin.
//
//	walk := file_walk_start({roots = {{path = "/project", excludes = rules}}, use_ignore_files = true}, {data, on_batch, nil, done})
//	file_walk_cancel(walk) // optional, any time before `done`
package wb_files

import "base:intrinsics"
import "base:runtime"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/info"
import "hc:base"

File_Walk_Root :: struct {
	path:     string, // absolute, without a slash at the end
	excludes: ^Exclude_Rules, // optional
	// Only these files or folders, relative to `path`. The rules of the folders above them count. nil = everything.
	starts:   []string,
}

// Copied by file_walk_start; the rules are retained.
File_Walk_Options :: struct {
	roots:                   []File_Walk_Root,
	use_ignore_files:        bool, // .gitignore, .ignore and .git/info/exclude
	use_parent_ignore_files: bool, // also those above the roots
	global_ignore_file:      string, // "" = none; see file_walk_default_global_ignore_file
	ignore_case:             bool, // of the ignore files
	follow_symlinks:         bool, // into folders. Links to files are always listed
	max_files:               int, // 0 = no limit
	batch_size:              int, // files; 0 = 4096
	threads:                 int, // 0 = as many as make sense
}

File_Walk_Entry :: struct {
	start:      u32, // in File_Batch.text
	length:     u16,
	name_start: u16, // of the file name, in the path
}

// Files of one root, in no order. Belongs to whoever gets it.
File_Batch :: struct {
	root:  int,
	text:  []u8, // all paths, relative to the root, with "/"
	files: []File_Walk_Entry,
}

file_batch_path :: proc "contextless" (b: ^File_Batch, index: int) -> string {
	e := b.files[index]
	return string(b.text[e.start:][:e.length])
}

file_batch_name :: proc "contextless" (b: ^File_Batch, index: int) -> string {
	e := b.files[index]
	return string(b.text[e.start:][e.name_start:e.length])
}

file_batch_destroy :: proc(b: ^File_Batch) {
	if b == nil do return
	delete(b.text, runtime.heap_allocator())
	delete(b.files, runtime.heap_allocator())
	free(b, runtime.heap_allocator())
}

File_Walk_Result :: struct {
	files:       int,
	unreadable:  int, // folders
	limit_hit:   bool,
	cancelled:   bool,
}

// One of `on_batch` and `on_worker_batch`. Both take over the batch.
File_Walk_Listener :: struct {
	data:            rawptr,
	on_batch:        proc(data: rawptr, batch: ^File_Batch), // on the main thread
	// On the thread that found the files, several at a time. For work that continues with the files right away; the walk waits for it.
	on_worker_batch: proc(data: rawptr, batch: ^File_Batch, job: ^base.Job),
	// Once, on the main thread, after the last batch and also after a cancellation. The walk is gone after it.
	done:            proc(data: rawptr, result: File_Walk_Result),
}

// The ignore files of one folder. Counted, because folders are walked in any order.
@(private = "file")
Ignore_Node :: struct {
	refs:       int, // atomic; the parent is counted by its children
	parent:     ^Ignore_Node,
	path_len:   int, // of the folder: what follows, without the slash, is what the rules see
	ignore:     ^Ignore_File, // .ignore
	git:        ^Ignore_File, // .gitignore
	exclude:    ^Ignore_File, // .git/info/exclude
	repository: bool, // the .gitignore files above it do not count
}

// A link that was followed: where it was, on the real disk.
@(private = "file")
Link_Node :: struct {
	refs:   int, // atomic
	parent: ^Link_Node,
	real:   string,
}

@(private = "file")
Folder_Task :: struct {
	root:        int,
	path:        string, // absolute, owned
	node:        ^Ignore_Node, // retained, or nil
	link:        ^Link_Node, // retained, or nil
	real:        string, // owned; "" = like `path`, as long as no link was followed
	is_excluded: bool, // only here because it may lead to an exception
	is_start:    bool, // path is not checked yet; see walk_start
}

File_Walk :: struct {
	options:  File_Walk_Options, // owned
	listener: File_Walk_Listener,
	global:   ^Ignore_File,
	jobs:     [dynamic]base.Job_Id, // main thread
	open:     int, // jobs that have not finished, main thread
	mutex:    sync.Mutex, // for the next ones
	cond:     sync.Cond,
	tasks:    [dynamic]^Folder_Task,
	active:   int, // threads inside of a folder
	stop:     bool,
	files:    int, // atomic, like the rest
	unread:   int,
	limited:  bool,
	cancelled: bool,
}

@(private = "file")
DEFAULT_BATCH :: 4096
@(private = "file")
MAX_IGNORE_FILE :: 16 * 1024 * 1024

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

// "~/.config/git/ignore" or the like, in the allocator; "" without a home folder. A path in git's own configuration (core.excludesFile)
// is up to the caller.
file_walk_default_global_ignore_file :: proc(allocator := context.allocator) -> string {
	if config := os.get_env("XDG_CONFIG_HOME", context.temp_allocator); config != "" do return strings.concatenate({config, "/git/ignore"}, allocator)
	home := base.home_folder(context.temp_allocator)
	return strings.concatenate({home, "/.config/git/ignore"}, allocator) if home != "" else ""
}

// Main thread. `listener.done` runs in any case, never during this call.
file_walk_start :: proc(options: File_Walk_Options, listener: File_Walk_Listener) -> ^File_Walk {
	context.allocator = heap()
	w := new(File_Walk)
	w.listener, w.options = listener, options
	w.options.global_ignore_file = strings.clone(options.global_ignore_file)
	if w.options.batch_size <= 0 do w.options.batch_size = DEFAULT_BATCH
	w.options.roots = make([]File_Walk_Root, len(options.roots))
	w.tasks.allocator, w.jobs.allocator = heap(), heap()
	for root, i in options.roots {
		own := &w.options.roots[i]
		own.path = strings.clone(strings.trim_suffix(root.path, "/"))
		if root.excludes != nil do own.excludes = exclude_rules_retain(root.excludes)
		own.starts = make([]string, len(root.starts))
		for start, k in root.starts do own.starts[k] = strings.clone(strings.trim(start, "/"))
		if root.starts == nil do append(&w.tasks, new_clone(Folder_Task{root = i, path = strings.clone(own.path), is_start = true}))
		else do for start in own.starts {
			path := strings.concatenate({own.path, "/", start}) if start != "" else strings.clone(own.path)
			append(&w.tasks, new_clone(Folder_Task{root = i, path = path, is_start = true}))
		}
	}
	threads := options.threads
	if threads <= 0 {
		_, logical, _ := info.cpu_core_count()
		threads = clamp(logical - 2, 1, 8)
		if len(w.tasks) > 0 && options.roots[0].starts != nil do threads = min(threads, 2)
	}
	w.open = threads
	for _ in 0 ..< threads {
		append(&w.jobs, base.job_run(w, walk_work, proc(data: rawptr, _: bool) {
			w := (^File_Walk)(data)
			w.open -= 1
			if w.open == 0 do walk_finish(w)
		}))
	}
	return w
}

// Main thread, before `done`. No batches arrive on worker threads after they noticed it; `done` still runs.
file_walk_cancel :: proc(w: ^File_Walk) {
	if w == nil do return
	intrinsics.atomic_store(&w.cancelled, true)
	for id in w.jobs do base.job_cancel(id)
	walk_stop(w)
}

@(private = "file")
walk_stop :: proc(w: ^File_Walk) {
	sync.mutex_lock(&w.mutex)
	w.stop = true
	sync.cond_broadcast(&w.cond)
	sync.mutex_unlock(&w.mutex)
}

@(private = "file")
walk_finish :: proc(w: ^File_Walk) {
	context.allocator = heap()
	result := File_Walk_Result{min(w.files, w.options.max_files) if w.options.max_files > 0 else w.files, w.unread, w.limited, w.cancelled}
	if w.listener.done != nil do w.listener.done(w.listener.data, result)
	for task in w.tasks do task_free(task)
	delete(w.tasks)
	delete(w.jobs)
	for root in w.options.roots {
		delete(root.path)
		exclude_rules_release(root.excludes)
		for start in root.starts do delete(start)
		delete(root.starts)
	}
	delete(w.options.roots)
	delete(w.options.global_ignore_file)
	ignore_file_destroy(w.global)
	free(w)
}

@(private = "file")
task_free :: proc(t: ^Folder_Task) {
	delete(t.path, heap())
	delete(t.real, heap())
	node_release(t.node)
	link_release(t.link)
	free(t, heap())
}

@(private = "file")
node_retain :: proc(n: ^Ignore_Node) -> ^Ignore_Node {
	if n != nil do intrinsics.atomic_add(&n.refs, 1)
	return n
}

@(private = "file")
node_release :: proc(node: ^Ignore_Node) {
	n := node
	for n != nil && intrinsics.atomic_sub(&n.refs, 1) == 1 {
		parent := n.parent
		ignore_file_destroy(n.ignore)
		ignore_file_destroy(n.git)
		ignore_file_destroy(n.exclude)
		free(n, heap())
		n = parent
	}
}

@(private = "file")
link_release :: proc(node: ^Link_Node) {
	n := node
	for n != nil && intrinsics.atomic_sub(&n.refs, 1) == 1 {
		parent := n.parent
		delete(n.real, heap())
		free(n, heap())
		n = parent
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// On the threads

@(private = "file")
Walker :: struct {
	walk:  ^File_Walk,
	job:   ^base.Job,
	arena: runtime.Arena, // of one folder
	root:  int, // of the batch
	text:  [dynamic]u8,
	files: [dynamic]File_Walk_Entry,
	found: [dynamic]^Folder_Task, // to be added to the tasks
}

@(private = "file")
walk_work :: proc(data: rawptr, job: ^base.Job) {
	w := (^File_Walk)(data)
	v := Walker{walk = w, job = job}
	v.arena.backing_allocator = heap()
	v.text.allocator, v.files.allocator, v.found.allocator = heap(), heap(), heap()
	defer {
		runtime.arena_destroy(&v.arena)
		delete(v.text)
		delete(v.files)
		delete(v.found)
	}

	sync.mutex_lock(&w.mutex)
	if w.global == nil && w.options.use_ignore_files && w.options.global_ignore_file != "" {
		w.global = read_ignore_file(w, w.options.global_ignore_file)
	}
	for !w.stop {
		if len(w.tasks) == 0 {
			if w.active == 0 do break
			if len(v.files) > 0 {
				// Nothing to do: show what there is
				sync.mutex_unlock(&w.mutex)
				flush(&v)
				sync.mutex_lock(&w.mutex)
				continue
			}
			sync.cond_wait(&w.cond, &w.mutex)
			continue
		}
		task := pop(&w.tasks)
		w.active += 1
		sync.mutex_unlock(&w.mutex)

		if task.is_start do walk_start(&v, task)
		else do walk_folder(&v, task)
		task_free(task)
		runtime.arena_free_all(&v.arena)

		sync.mutex_lock(&w.mutex)
		w.active -= 1
		for t in v.found do append(&w.tasks, t)
		if len(v.found) > 0 || w.active == 0 do sync.cond_broadcast(&w.cond)
		clear(&v.found)
	}
	sync.mutex_unlock(&w.mutex)
	flush(&v)
}

@(private = "file")
is_stopped :: proc(v: ^Walker) -> bool {
	return base.job_is_cancelled(v.job) || intrinsics.atomic_load(&v.walk.limited)
}

@(private = "file")
flush :: proc(v: ^Walker) {
	if len(v.files) == 0 do return
	if intrinsics.atomic_load(&v.walk.cancelled) {
		clear(&v.files)
		clear(&v.text)
		return
	}
	b := new(File_Batch, heap())
	b.root = v.root
	b.text = make([]u8, len(v.text), heap())
	copy(b.text, v.text[:])
	b.files = make([]File_Walk_Entry, len(v.files), heap())
	copy(b.files, v.files[:])
	clear(&v.files)
	clear(&v.text)
	listener := v.walk.listener
	if listener.on_worker_batch != nil {
		listener.on_worker_batch(listener.data, b, v.job)
		return
	}
	Message :: struct {
		walk:  ^File_Walk,
		batch: ^File_Batch,
	}
	// The walk is still there: the end of this job is posted later
	base.main_queue_post(new_clone(Message{v.walk, b}, heap()), proc(data: rawptr) {
		m := (^Message)(data)
		if m.walk.cancelled || m.walk.listener.on_batch == nil do file_batch_destroy(m.batch)
		else do m.walk.listener.on_batch(m.walk.listener.data, m.batch)
		free(m, heap())
	})
}

@(private = "file")
add_file :: proc(v: ^Walker, root: int, path: string) {
	w := v.walk
	count := intrinsics.atomic_add(&w.files, 1) + 1
	if w.options.max_files > 0 && count > w.options.max_files {
		if !intrinsics.atomic_exchange(&w.limited, true) do walk_stop(w)
		return
	}
	if v.root != root || len(v.files) >= w.options.batch_size || len(v.text) > 1 << 30 do flush(v)
	v.root = root
	append(&v.files, File_Walk_Entry{u32(len(v.text)), u16(min(len(path), int(max(u16)))), u16(strings.last_index_byte(path, '/') + 1)})
	append(&v.text, ..transmute([]u8)path)
}

@(private = "file")
read_ignore_file :: proc(w: ^File_Walk, path: string) -> ^Ignore_File {
	// A pipe with this name would block
	if disk_kind_of(path, true) != .File do return nil
	if size := disk_file_size(path); size <= 0 || size > MAX_IGNORE_FILE do return nil
	data, err := os.read_entire_file(path, heap())
	defer delete(data, heap())
	if err != nil do return nil
	return ignore_file_parse(string(data), w.options.ignore_case)
}

// The ignore files of a folder on top of those above it. nil and the parent's when it has none. `children`: what is in the folder.
@(private = "file")
node_for_folder :: proc(v: ^Walker, path: string, parent: ^Ignore_Node, children: []Disk_Child) -> ^Ignore_Node {
	w := v.walk
	if !w.options.use_ignore_files do return nil
	has_ignore, has_git, is_repository := false, false, false
	for c in children do switch c.name {
	case ".ignore": has_ignore = true
	case ".gitignore": has_git = true
	case ".git": is_repository = true
	}
	if !has_ignore && !has_git && !is_repository do return node_retain(parent)
	allocator := runtime.arena_allocator(&v.arena)
	n := new_clone(Ignore_Node{refs = 1, parent = node_retain(parent), path_len = len(path), repository = is_repository}, heap())
	if has_ignore do n.ignore = read_ignore_file(w, strings.concatenate({path, "/.ignore"}, allocator))
	if has_git do n.git = read_ignore_file(w, strings.concatenate({path, "/.gitignore"}, allocator))
	if is_repository do n.exclude = read_ignore_file(w, strings.concatenate({path, "/.git/info/exclude"}, allocator))
	return n
}

// A deeper file wins over one above it, and every .ignore over every .gitignore.
@(private = "file")
is_ignored :: proc(w: ^File_Walk, node: ^Ignore_Node, path: string, is_directory: bool) -> bool {
	if !w.options.use_ignore_files do return false
	by_ignore, by_git, by_exclude: Ignore_Verdict
	in_repository := true
	top := 0
	for n := node; n != nil; n = n.parent {
		relative := path[n.path_len + 1:]
		if by_ignore == .None && n.ignore != nil do by_ignore = ignore_file_match(n.ignore, relative, is_directory)
		if by_ignore != .None do break
		if in_repository {
			if by_git == .None && n.git != nil do by_git = ignore_file_match(n.git, relative, is_directory)
			if by_exclude == .None && n.exclude != nil do by_exclude = ignore_file_match(n.exclude, relative, is_directory)
			if n.repository do in_repository = false
		}
		top = n.path_len
	}
	for verdict in ([?]Ignore_Verdict{by_ignore, by_git, by_exclude}) do if verdict != .None do return verdict == .Ignored
	return w.global != nil && ignore_file_match(w.global, path[top + 1:], is_directory) == .Ignored
}

@(private = "file")
Siblings :: struct {
	children: []Disk_Child,
	names:    map[string]struct{},
}

@(private = "file")
has_sibling :: proc(data: rawptr, name: string) -> bool {
	s := (^Siblings)(data)
	if len(s.names) == 0 do for c in s.children do s.names[c.name] = {}
	return name in s.names
}

// Whether an entry shows, or a folder leads to something that does.
@(private = "file")
is_visited :: proc(v: ^Walker, root: int, node: ^Ignore_Node, path, name: string, is_directory, is_parent_excluded: bool, siblings: ^Siblings) -> (visited, excluded: bool) {
	r := &v.walk.options.roots[root]
	excluded, visited = exclude_rules_evaluate(r.excludes, {
		path = path[len(r.path) + 1:],
		name = name,
		is_directory = is_directory,
		is_parent_excluded = is_parent_excluded,
		is_ignored = is_ignored(v.walk, node, path, is_directory),
		siblings = {siblings, has_sibling},
	})
	return visited, excluded
}

// The first task of a root or of one of its `starts`: looks at the folders from the top down to it, as if they were walked.
@(private = "file")
walk_start :: proc(v: ^Walker, t: ^Folder_Task) {
	w := v.walk
	root := &w.options.roots[t.root]
	allocator := runtime.arena_allocator(&v.arena)
	node: ^Ignore_Node
	defer node_release(node)
	enter :: proc(v: ^Walker, node: ^^Ignore_Node, path: string, children: []Disk_Child) {
		next := node_for_folder(v, path, node^, children)
		node_release(node^)
		node^ = next
	}
	if w.options.use_ignore_files && w.options.use_parent_ignore_files {
		for i in 1 ..< len(root.path) do if root.path[i] == '/' {
			// Only the names that matter: listing the folders above could take long
			known := make([dynamic]Disk_Child, allocator)
			for name in ([?]string{".ignore", ".gitignore", ".git"}) {
				if disk_kind_of(strings.concatenate({root.path[:i], "/", name}, allocator), true) != .Unknown do append(&known, Disk_Child{name, .File})
			}
			enter(v, &node, root.path[:i], known[:])
		}
	}
	excluded := false
	for i := len(root.path); i < len(t.path); {
		children, _ := disk_read_directory(t.path[:i], allocator)
		enter(v, &node, t.path[:i], children)
		end := strings.index_byte(t.path[i + 1:], '/')
		end = len(t.path) if end < 0 else i + 1 + end
		path, name := t.path[:end], t.path[i + 1:end]
		kind := disk_kind_of(path, true)
		if kind == .Unknown || end < len(t.path) && kind != .Directory do return
		if kind == .Directory && !w.options.follow_symlinks && disk_kind_of(path, false) == .Symbolic_Link do return
		siblings := Siblings{children = children}
		siblings.names.allocator = allocator
		visited: bool
		visited, excluded = is_visited(v, t.root, node, path, name, kind == .Directory, excluded, &siblings)
		if !visited do return
		if kind != .Directory {
			if kind == .File do add_file(v, t.root, path[len(root.path) + 1:])
			return
		}
		i = end
	}
	real := disk_real_path(t.path, heap())
	if real == "" do return // it is gone
	folder := Folder_Task{root = t.root, path = t.path, node = node, real = real, is_excluded = excluded}
	walk_folder(v, &folder)
	delete(folder.real, heap())
}

@(private = "file")
is_equal_or_parent :: proc(path, parent: string) -> bool {
	return strings.has_prefix(path, parent) && (len(path) == len(parent) || parent == "/" || base.IS_WINDOWS && strings.has_suffix(parent, "/") || path[len(parent)] == '/')
}

@(private = "file")
walk_folder :: proc(v: ^Walker, t: ^Folder_Task) {
	w := v.walk
	allocator := runtime.arena_allocator(&v.arena)
	children, ok := disk_read_directory(t.path, allocator)
	if !ok do intrinsics.atomic_add(&w.unread, 1)
	node := node_for_folder(v, t.path, t.node, children)
	defer node_release(node)
	root_len := len(w.options.roots[t.root].path)
	siblings := Siblings{children = children}
	siblings.names.allocator = allocator

	path := make([]u8, len(t.path) + 1 + 1024 * 4, allocator)
	copy(path, t.path)
	path[len(t.path)] = '/'
	for child, i in children {
		if i % 256 == 255 && is_stopped(v) do return
		if len(child.name) > 1024 * 4 do continue
		copy(path[len(t.path) + 1:], child.name)
		full := string(path[:len(t.path) + 1 + len(child.name)])
		kind := child.kind
		if kind == .Unknown do kind = disk_kind_of(full, false)
		is_link := kind == .Symbolic_Link
		if is_link do kind = disk_kind_of(full, true)
		if kind != .File && kind != .Directory do continue
		if kind == .Directory && is_link && !w.options.follow_symlinks do continue
		visited, excluded := is_visited(v, t.root, node, full, child.name, kind == .Directory, t.is_excluded, &siblings)
		if !visited do continue
		if kind == .File {
			add_file(v, t.root, full[root_len + 1:])
			continue
		}
		next := Folder_Task{root = t.root, is_excluded = excluded}
		if is_link {
			target := disk_real_path(full, allocator)
			if target == "" || is_equal_or_parent(t.real, target) do continue
			circular := false
			for l := t.link; l != nil; l = l.parent do circular ||= is_equal_or_parent(l.real, target)
			if circular do continue
			next.real = strings.clone(target, heap())
			if t.link != nil do intrinsics.atomic_add(&t.link.refs, 1)
			next.link = new_clone(Link_Node{1, t.link, strings.clone(t.real, heap())}, heap())
		} else {
			next.real = strings.concatenate({t.real, "/", child.name}, heap())
			next.link = t.link
			if next.link != nil do intrinsics.atomic_add(&next.link.refs, 1)
		}
		next.path = strings.clone(full, heap())
		next.node = node_retain(node)
		append(&v.found, new_clone(next, heap()))
	}
}
