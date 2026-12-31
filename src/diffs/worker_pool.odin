// Ported from pierre/packages/diffs/src/worker/WorkerPoolManager.ts (Apache-2.0)
// Highlights files and diffs in the background and remembers the results by cache key. Web workers became jobs of `base` on
// immutable snapshots, so there are no workers to start, retry or keep in step. Main thread only.
//
// The pool also holds the render options that all views connected to it share. A view without a pool highlights on the main
// thread and uses its own options.
package diffs

import "base:runtime"
import "core:log"
import "core:strings"
import "hc:base"
import "hc:highlights"

Highlight_Pool :: Worker_Pool_Manager

Render_Options :: struct {
	theme:                    Themes_Type,
	tokenize_max_line_length: int, // 0: no limit
	line_diff_type:           Line_Diff_Types,
	max_line_diff_length:     int,
}

DEFAULT_RENDER_OPTIONS :: Render_Options {
	tokenize_max_line_length = DEFAULT_TOKENIZE_MAX_LINE_LENGTH,
	max_line_diff_length     = DEFAULT_MAX_LINE_DIFF_LENGTH,
}

Worker_Pool_Options :: struct {
	render:                    Render_Options,
	cache_size:                int, // results of each kind; 0: 100
	// Files and diffs with at most this many UTF-16 units are highlighted on the main thread, so they never show plain
	// first. 0: none.
	main_thread_max_characters: int,
}

Theme_Subscriber :: struct {
	data:            rawptr,
	on_theme_change: proc(data: rawptr),
}

// Someone who wants the result of a background highlight, identified by `data`. `subject` is what was asked for: a
// ^File_Contents or a ^File_Diff_Metadata, borrowed. So is `result`; retain it to keep it.
Highlight_Client :: struct {
	data:      rawptr,
	on_result: proc(data: rawptr, subject: rawptr, result: ^Highlight_Result),
}

// Called once, also when the pool is terminated first.
Prime_Done :: struct {
	data: rawptr,
	call: proc(data: rawptr),
}

@(private = "file")
Task :: struct {
	pool:      ^Worker_Pool_Manager, // nil once abandoned
	file:      ^File_Contents, // one of these two
	diff:      ^File_Diff_Metadata,
	snapshot:  ^File_Diff_Metadata, // of `diff`, read by the job
	languages: [Selection_Side]highlights.Language_Id,
	clients:   [dynamic]Highlight_Client,
	primes:    [dynamic]Prime_Done,
	keep:      bool, // fills the cache, so it runs without clients too
	finished:  bool, // its callbacks are running
	job:       base.Job_Id,
	result:    ^Highlight_Result, // written by the job
}

@(private = "file")
Cached_Result :: struct {
	result: ^Highlight_Result,
	used:   u64, // the larger, the more recent
}

@(private = "file")
Result_Cache :: struct {
	entries: map[string]Cached_Result, // owns keys
	clock:   u64,
}

Worker_Pool_Manager :: struct {
	options:     Worker_Pool_Options, // owns the theme names
	wanted:      Render_Options, // waiting for its theme; owns the theme names
	has_wanted:  bool,
	terminated:  bool,
	tasks:       [dynamic]^Task,
	file_cache:  Result_Cache,
	diff_cache:  Result_Cache,
	subscribers: [dynamic]Theme_Subscriber,
}

@(private = "file")
clone_theme :: proc(theme: Themes_Type) -> Themes_Type {
	heap := runtime.heap_allocator()
	t := effective_theme(theme)
	return {strings.clone(t.single, heap), strings.clone(t.dark, heap), strings.clone(t.light, heap)}
}

@(private = "file")
delete_theme :: proc(theme: Themes_Type) {
	heap := runtime.heap_allocator()
	delete(theme.single, heap)
	delete(theme.dark, heap)
	delete(theme.light, heap)
}

worker_pool_manager_create :: proc(options := Worker_Pool_Options{render = DEFAULT_RENDER_OPTIONS}) -> ^Worker_Pool_Manager {
	heap := runtime.heap_allocator()
	p := new(Worker_Pool_Manager, heap)
	p.options = options
	p.options.render.theme = clone_theme(options.render.theme)
	if p.options.cache_size <= 0 do p.options.cache_size = 100
	p.tasks.allocator = heap
	p.subscribers.allocator = heap
	p.file_cache.entries.allocator = heap
	p.diff_cache.entries.allocator = heap
	load_themes(p.options.render.theme)
	return p
}

// Views that still use the pool must be destroyed first.
worker_pool_manager_destroy :: proc(p: ^Worker_Pool_Manager) {
	if p == nil do return
	worker_pool_manager_terminate(p)
	delete(p.tasks)
	delete(p.subscribers)
	delete(p.file_cache.entries)
	delete(p.diff_cache.entries)
	delete_theme(p.options.render.theme)
	free(p, runtime.heap_allocator())
}

// Drops all work and results. Views fall back to the main thread.
worker_pool_manager_terminate :: proc(p: ^Worker_Pool_Manager) {
	p.terminated = true
	cancel_theme_wait(p)
	if p.has_wanted do delete_theme(p.wanted.theme)
	p.has_wanted = false
	for len(p.tasks) > 0 do abandon_task(p.tasks[len(p.tasks) - 1])
	cache_clear(&p.file_cache)
	cache_clear(&p.diff_cache)
}

// Works again after worker_pool_manager_terminate.
worker_pool_manager_initialize :: proc(p: ^Worker_Pool_Manager) {
	p.terminated = false
	load_themes(p.options.render.theme)
}

worker_pool_manager_is_working :: proc(p: ^Worker_Pool_Manager) -> bool {
	return p != nil && !p.terminated
}

worker_pool_manager_should_highlight_on_main_thread :: proc(p: ^Worker_Pool_Manager, character_count: int) -> bool {
	return character_count <= p.options.main_thread_max_characters
}

// ---------------------------------------------------------------------------------------------------------------------
// Options

// The strings are borrowed until the next change.
worker_pool_manager_get_render_options :: proc(p: ^Worker_Pool_Manager) -> Render_Options {
	return p.options.render
}

// Applies new options once their theme has loaded, then tells the subscribers, which render again. Highlight results stay:
// they hold no colors.
worker_pool_manager_set_render_options :: proc(p: ^Worker_Pool_Manager, options: Render_Options) {
	cancel_theme_wait(p)
	if p.has_wanted do delete_theme(p.wanted.theme)
	p.has_wanted = false
	current, next := p.options.render, options
	same_theme := are_themes_equal(current.theme, next.theme)
	current.theme, next.theme = {}, {}
	if same_theme && current == next do return

	p.wanted = options
	p.wanted.theme = clone_theme(options.theme)
	p.has_wanted = true
	if are_themes_loaded(p.wanted.theme) do commit_options(p)
	else do wait_for_theme(p, p.wanted.theme, commit_options)
}

@(private = "file")
commit_options :: proc(owner: rawptr) {
	p := (^Worker_Pool_Manager)(owner)
	delete_theme(p.options.render.theme)
	p.options.render = p.wanted
	p.wanted = {}
	p.has_wanted = false
	// A callback can unsubscribe itself and others.
	subscribers := make([]Theme_Subscriber, len(p.subscribers), runtime.heap_allocator())
	defer delete(subscribers, runtime.heap_allocator())
	copy(subscribers, p.subscribers[:])
	for s in subscribers {
		for current in p.subscribers do if current == s {
			s.on_theme_change(s.data)
			break
		}
	}
}

worker_pool_manager_subscribe_to_theme_changes :: proc(p: ^Worker_Pool_Manager, subscriber: Theme_Subscriber) {
	for s in p.subscribers do if s == subscriber do return
	append(&p.subscribers, subscriber)
}

worker_pool_manager_unsubscribe_to_theme_changes :: proc(p: ^Worker_Pool_Manager, data: rawptr) {
	for s, i in p.subscribers do if s.data == data {
		ordered_remove(&p.subscribers, i)
		return
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Results

@(private = "file")
cache_get :: proc(c: ^Result_Cache, key: string) -> ^Highlight_Result {
	if key == "" do return nil
	entry := &c.entries[key]
	if entry == nil do return nil
	c.clock += 1
	entry.used = c.clock
	return entry.result
}

@(private = "file")
cache_delete :: proc(c: ^Result_Cache, key: string) -> bool {
	if key not_in c.entries do return false
	owned, entry := delete_key(&c.entries, key)
	highlight_result_release(entry.result)
	delete(owned, runtime.heap_allocator())
	return true
}

@(private = "file")
cache_set :: proc(c: ^Result_Cache, key: string, result: ^Highlight_Result, limit: int) {
	if key == "" do return
	highlight_result_retain(result)
	cache_delete(c, key)
	if len(c.entries) >= limit {
		oldest: string
		used := max(u64)
		for k, entry in c.entries do if entry.used < used do oldest, used = k, entry.used
		cache_delete(c, oldest)
	}
	c.clock += 1
	c.entries[strings.clone(key, runtime.heap_allocator())] = {result, c.clock}
}

@(private = "file")
cache_clear :: proc(c: ^Result_Cache) {
	for key, entry in c.entries {
		highlight_result_release(entry.result)
		delete(key, runtime.heap_allocator())
	}
	clear(&c.entries)
}

// Borrowed; nil when there is none.
worker_pool_manager_get_file_result :: proc(p: ^Worker_Pool_Manager, file: ^File_Contents) -> ^Highlight_Result {
	return cache_get(&p.file_cache, file.cache_key)
}

// Borrowed; nil when there is none.
worker_pool_manager_get_diff_result :: proc(p: ^Worker_Pool_Manager, diff: ^File_Diff_Metadata) -> ^Highlight_Result {
	result := cache_get(&p.diff_cache, diff.cache_key)
	return result if result != nil && highlight_result_fits_diff(result, diff) else nil
}

worker_pool_manager_set_file_result :: proc(p: ^Worker_Pool_Manager, file: ^File_Contents, result: ^Highlight_Result) {
	cache_set(&p.file_cache, file.cache_key, result, p.options.cache_size)
}

worker_pool_manager_set_diff_result :: proc(p: ^Worker_Pool_Manager, diff: ^File_Diff_Metadata, result: ^Highlight_Result) {
	cache_set(&p.diff_cache, diff.cache_key, result, p.options.cache_size)
}

worker_pool_manager_evict_file_from_cache :: proc(p: ^Worker_Pool_Manager, cache_key: string) -> bool {
	return cache_delete(&p.file_cache, cache_key)
}

worker_pool_manager_evict_diff_from_cache :: proc(p: ^Worker_Pool_Manager, cache_key: string) -> bool {
	return cache_delete(&p.diff_cache, cache_key)
}

// ---------------------------------------------------------------------------------------------------------------------
// Work

// Highlights `file` for `client`. A client waits for one thing at a time: asking for something else forgets the first.
// Files that share a cache key share the work.
worker_pool_manager_highlight_file :: proc(p: ^Worker_Pool_Manager, client: Highlight_Client, file: ^File_Contents) {
	if is_file_plain_text(file) do return
	attach_client(p, client, file_task(p, file))
}

worker_pool_manager_highlight_diff :: proc(p: ^Worker_Pool_Manager, client: Highlight_Client, diff: ^File_Diff_Metadata) {
	if is_diff_plain_text(diff) do return
	attach_client(p, client, diff_task(p, diff))
}

// Highlights ahead of time. Needs a cache key to store the result under. `done` runs now when there is nothing to do.
worker_pool_manager_prime_file_highlight_cache :: proc(p: ^Worker_Pool_Manager, file: ^File_Contents, done := Prime_Done{}) {
	if file.cache_key == "" do log.warnf("priming the highlight cache needs a cache key; skipping %q", file.name)
	if p.terminated || file.cache_key == "" || is_file_plain_text(file) || worker_pool_manager_get_file_result(p, file) != nil {
		if done.call != nil do done.call(done.data)
		return
	}
	prime(file_task(p, file), done)
}

worker_pool_manager_prime_diff_highlight_cache :: proc(p: ^Worker_Pool_Manager, diff: ^File_Diff_Metadata, done := Prime_Done{}) {
	if diff.cache_key == "" do log.warnf("priming the highlight cache needs a cache key; skipping %q", diff.name)
	if p.terminated || diff.cache_key == "" || is_diff_plain_text(diff) || worker_pool_manager_get_diff_result(p, diff) != nil {
		if done.call != nil do done.call(done.data)
		return
	}
	prime(diff_task(p, diff), done)
}

// Forgets a client. Work that nobody waits for is cancelled.
worker_pool_manager_clean_up_tasks :: proc(p: ^Worker_Pool_Manager, data: rawptr) {
	detach_client(p, data, nil)
}

@(private = "file")
prime :: proc(t: ^Task, done: Prime_Done) {
	t.keep = true
	if done.call != nil do append(&t.primes, done)
}

@(private = "file")
attach_client :: proc(p: ^Worker_Pool_Manager, client: Highlight_Client, t: ^Task) {
	detach_client(p, client.data, t)
	for c in t.clients do if c.data == client.data do return
	append(&t.clients, client)
}

// Removes a client from every task but `except`.
@(private = "file")
detach_client :: proc(p: ^Worker_Pool_Manager, data: rawptr, except: ^Task) {
	for i := len(p.tasks) - 1; i >= 0; i -= 1 {
		t := p.tasks[i]
		if t == except do continue
		for c, n in t.clients do if c.data == data {
			ordered_remove(&t.clients, n)
			if len(t.clients) == 0 && !t.keep do abandon_task(t)
			break
		}
	}
}

@(private = "file")
file_task :: proc(p: ^Worker_Pool_Manager, file: ^File_Contents) -> ^Task {
	for t in p.tasks do if !t.finished && t.file != nil && are_file_targets_equal(t.file, file) do return t
	t := new(Task, runtime.heap_allocator())
	t.file = file_contents_retain(file)
	t.languages[.Additions] = resolve_highlight_language(file_language(file))
	start_task(p, t)
	return t
}

@(private = "file")
diff_task :: proc(p: ^Worker_Pool_Manager, diff: ^File_Diff_Metadata) -> ^Task {
	for t in p.tasks {
		// A diff whose missing lines were loaded meanwhile needs new work.
		if !t.finished && t.diff != nil && are_diff_targets_equal(t.diff, diff) && raw_data(t.snapshot.hunks) == raw_data(diff.hunks) do return t
	}
	t := new(Task, runtime.heap_allocator())
	t.diff = file_diff_retain(diff)
	t.snapshot = file_diff_snapshot(diff)
	for name, side in diff_languages(diff) do t.languages[side] = resolve_highlight_language(name)
	start_task(p, t)
	return t
}

@(private = "file")
start_task :: proc(p: ^Worker_Pool_Manager, t: ^Task) {
	t.pool = p
	t.clients.allocator = runtime.heap_allocator()
	t.primes.allocator = runtime.heap_allocator()
	append(&p.tasks, t)
	t.job = base.job_run(t, proc(data: rawptr, job: ^base.Job) {
		t := (^Task)(data)
		if t.file != nil do t.result = highlight_file(t.file.contents, t.languages[.Additions])
		else do t.result = highlight_diff(t.snapshot, t.languages, job)
	}, finish_task)
}

// The job may still run; its result is dropped.
@(private = "file")
abandon_task :: proc(t: ^Task) {
	for other, i in t.pool.tasks do if other == t {
		ordered_remove(&t.pool.tasks, i)
		break
	}
	t.pool = nil
	clear(&t.clients)
	base.job_cancel(t.job)
	primes := t.primes
	t.primes = {}
	t.primes.allocator = runtime.heap_allocator()
	for done in primes do done.call(done.data)
	delete(primes)
}

@(private = "file")
finish_task :: proc(data: rawptr, cancelled: bool) {
	t := (^Task)(data)
	if p := t.pool; p != nil {
		// The task stays in the list while the callbacks run, because they can destroy other clients.
		t.finished, t.keep = true, true
		if t.result != nil {
			if t.file != nil do worker_pool_manager_set_file_result(p, t.file, t.result)
			// Its key now stands for the complete diff when lines were loaded meanwhile.
			else if raw_data(t.snapshot.hunks) == raw_data(t.diff.hunks) do worker_pool_manager_set_diff_result(p, t.diff, t.result)
			subject: rawptr = t.file if t.file != nil else t.diff
			for len(t.clients) > 0 {
				c := pop_front(&t.clients)
				c.on_result(c.data, subject, t.result)
			}
		}
		for len(t.primes) > 0 {
			done := pop_front(&t.primes)
			done.call(done.data)
		}
		// nil when a callback terminated the pool
		if t.pool != nil do for other, i in p.tasks do if other == t {
			ordered_remove(&p.tasks, i)
			break
		}
	}
	delete(t.clients)
	delete(t.primes)
	file_contents_release(t.file)
	file_diff_release(t.diff)
	file_diff_release(t.snapshot)
	highlight_result_release(t.result)
	free(t, runtime.heap_allocator())
}
