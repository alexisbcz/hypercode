// Ported from pierre/packages/theming/src/modules/createThemeResolver.ts (Apache-2.0)
// Registry of theme loaders and cache of loaded themes. Concurrent requests for one name share a load. Loaders run on the
// worker pool; everything else, including the callbacks, is main-thread only.
package theming

import "base:runtime"
import "core:strings"
import "hc:base"

// `theme` is owned by the resolver and stays valid until theme_resolver_destroy; `err` is borrowed during the call.
// The callback may start other requests, but must not destroy the resolver.
Theme_Done :: proc(data: rawptr, theme: ^Theme, err: base.Error)

Theme_Resolver_Options :: struct {
	// Loads names that are not registered.
	fallback_loader: Theme_Loader,
	// Changes a loaded theme before it is cached, on the worker thread. theme_resolve runs afterwards.
	normalize:       struct {
		data: rawptr,
		call: proc(data: rawptr, theme: ^Theme, name: string) -> base.Error,
	},
}

Theme_Resolver :: struct {
	options:          Theme_Resolver_Options,
	loaders:          map[string]Theme_Loader, // owns its keys
	resolved:         map[string]^Theme, // owns its keys
	retired:          [dynamic]^Theme, // no longer cached, but possibly still in use
	inflight:         map[string]^Load, // keys belong to the loads
	loads:            [dynamic]^Load, // every load that has not finished, also after a clear
	cache_generation: int,
	allocator:        runtime.Allocator,
}

@(private = "file")
Waiter :: struct {
	data: rawptr,
	done: Theme_Done,
}

@(private = "file")
Load :: struct {
	resolver:   ^Theme_Resolver, // nil once the resolver is destroyed
	name:       string,
	loader:     Theme_Loader,
	options:    Theme_Resolver_Options,
	generation: int,
	waiters:    [dynamic]Waiter,
	// Written by the worker
	theme:      ^Theme,
	err:        base.Error,
}

// Owned by the caller.
theme_resolver_create :: proc(options := Theme_Resolver_Options{}, allocator := context.allocator) -> ^Theme_Resolver {
	r := new(Theme_Resolver, allocator)
	r.options = options
	r.allocator = allocator
	r.loaders.allocator = allocator
	r.resolved.allocator = allocator
	r.retired.allocator = allocator
	r.inflight.allocator = allocator
	r.loads.allocator = allocator
	return r
}

// Frees every theme. Requests that are still waiting are called with a cancellation error first.
theme_resolver_destroy :: proc(r: ^Theme_Resolver) {
	if r == nil do return
	for load in r.loads do load.resolver = nil
	for load in r.loads {
		waiters := load.waiters
		load.waiters = {}
		for w in waiters do w.done(w.data, nil, base.cancellation_error())
		delete(waiters)
	}
	theme_resolver_clear_resolved_themes(r)
	for theme in r.retired do theme_destroy(theme)
	for name in r.loaders do delete(name, r.allocator)
	delete(r.loaders)
	delete(r.resolved)
	delete(r.retired)
	delete(r.inflight)
	delete(r.loads)
	free(r, r.allocator)
}

// Fails if the name is already registered.
theme_resolver_register_theme :: proc(r: ^Theme_Resolver, name: string, loader: Theme_Loader) -> base.Error {
	if !theme_resolver_register_theme_if_absent(r, name, loader) {
		return base.error_format(.Error, "Theme \"%s\" is already registered", name)
	}
	return nil
}

// Returns false, and keeps the existing loader, if the name is already registered.
theme_resolver_register_theme_if_absent :: proc(r: ^Theme_Resolver, name: string, loader: Theme_Loader) -> bool {
	if name in r.loaders do return false
	r.loaders[strings.clone(name, r.allocator)] = loader
	return true
}

theme_resolver_has_registered_theme :: proc(r: ^Theme_Resolver, name: string) -> bool {
	return name in r.loaders
}

theme_resolver_has_resolved_theme :: proc(r: ^Theme_Resolver, name: string) -> bool {
	return name in r.resolved
}

theme_resolver_has_resolved_themes :: proc(r: ^Theme_Resolver, names: []string) -> bool {
	for name in names do if name not_in r.resolved do return false
	return true
}

// nil if the theme has not been resolved yet. Borrowed.
theme_resolver_get_resolved_theme :: proc(r: ^Theme_Resolver, name: string) -> ^Theme {
	return r.resolved[name] or_else nil
}

// Fails on the first name that has not been resolved. The slice is owned by the caller, the themes are borrowed.
theme_resolver_get_resolved_themes :: proc(r: ^Theme_Resolver, names: []string, allocator := context.allocator) -> (themes: []^Theme, err: base.Error) {
	for name in names do if name not_in r.resolved {
		return nil, base.error_format(.Error, "Theme \"%s\" has not been resolved", name)
	}
	themes = make([]^Theme, len(names), allocator)
	for name, i in names do themes[i] = r.resolved[name]
	return
}

// Puts a theme into the cache and takes ownership of it. No loader is registered or run.
theme_resolver_seed_resolved_theme :: proc(r: ^Theme_Resolver, name: string, theme: ^Theme) {
	if existing, ok := &r.resolved[name]; ok {
		if existing^ == theme do return
		append(&r.retired, existing^)
		existing^ = theme
		return
	}
	r.resolved[strings.clone(name, r.allocator)] = theme
}

// Empties the cache and forgets running loads, so that later requests load again. Registered loaders stay. Themes that were
// handed out stay valid until the resolver is destroyed.
theme_resolver_clear_resolved_themes :: proc(r: ^Theme_Resolver) {
	r.cache_generation += 1
	for name, theme in r.resolved {
		append(&r.retired, theme)
		delete(name, r.allocator)
	}
	clear(&r.resolved)
	clear(&r.inflight)
}

@(private = "file")
unregistered_error :: proc(name: string) -> base.Error {
	return base.error_format(.Error, "No loader registered for theme \"%s\"", name)
}

@(private = "file")
run_loader :: proc(loader: Theme_Loader, options: Theme_Resolver_Options, name: string) -> (theme: ^Theme, err: base.Error) {
	theme, err = loader.load(loader.data, name)
	if err == nil && theme == nil do err = unregistered_error(name)
	if err == nil && options.normalize.call != nil {
		err = options.normalize.call(options.normalize.data, theme, name)
		if err == nil do theme_resolve(theme)
	}
	if err != nil {
		theme_destroy(theme)
		theme = nil
	}
	return
}

@(private = "file")
find_loader :: proc(r: ^Theme_Resolver, name: string) -> (loader: Theme_Loader, ok: bool) {
	loader, ok = r.loaders[name]
	if ok do return
	return r.options.fallback_loader, r.options.fallback_loader.load != nil
}

// Resolves a theme. If it is cached, or no loader knows it, `done` runs before this returns; otherwise later, on the main
// thread. `done` always runs exactly once. A failed load can be tried again.
theme_resolver_resolve_theme :: proc(r: ^Theme_Resolver, name: string, data: rawptr, done: Theme_Done) {
	if theme, ok := r.resolved[name]; ok {
		done(data, theme, nil)
		return
	}
	if load, ok := r.inflight[name]; ok {
		append(&load.waiters, Waiter{data, done})
		return
	}
	loader, known := find_loader(r, name)
	if !known {
		err := unregistered_error(name)
		done(data, nil, err)
		base.error_destroy(err)
		return
	}
	// Loads outlive the resolver, so they use the heap.
	heap := runtime.heap_allocator()
	load := new(Load, heap)
	load^ = {resolver = r, name = strings.clone(name, heap), loader = loader, options = r.options, generation = r.cache_generation}
	load.waiters.allocator = heap
	append(&load.waiters, Waiter{data, done})
	r.inflight[load.name] = load
	append(&r.loads, load)
	base.job_run(load, proc(data: rawptr, job: ^base.Job) {
		load := (^Load)(data)
		context.allocator = runtime.heap_allocator()
		load.theme, load.err = run_loader(load.loader, load.options, load.name)
	}, finish_load)
}

@(private = "file")
finish_load :: proc(data: rawptr, cancelled: bool) {
	load := (^Load)(data)
	r := load.resolver
	if r == nil {
		theme_destroy(load.theme)
	} else {
		for other, i in r.loads do if other == load {
			unordered_remove(&r.loads, i)
			break
		}
		if r.inflight[load.name] == load do delete_key(&r.inflight, load.name)
		if load.theme != nil {
			if load.generation != r.cache_generation {
				append(&r.retired, load.theme)
			} else if existing, ok := r.resolved[load.name]; ok {
				// Seeded or resolved synchronously meanwhile; there must be one theme object per name.
				theme_destroy(load.theme)
				load.theme = existing
			} else {
				theme_resolver_seed_resolved_theme(r, load.name, load.theme)
			}
		}
		for w in load.waiters do w.done(w.data, load.theme, load.err)
	}
	base.error_destroy(load.err)
	delete(load.waiters)
	delete(load.name, runtime.heap_allocator())
	free(load, runtime.heap_allocator())
}

// Runs the loader on the calling (main) thread, for the first frame of the application. The theme is borrowed; free the
// error with base.error_destroy.
theme_resolver_resolve_theme_now :: proc(r: ^Theme_Resolver, name: string) -> (theme: ^Theme, err: base.Error) {
	if cached, ok := r.resolved[name]; ok do return cached, nil
	loader, known := find_loader(r, name)
	if !known do return nil, unregistered_error(name)
	context.allocator = runtime.heap_allocator()
	theme = run_loader(loader, r.options, name) or_return
	theme_resolver_seed_resolved_theme(r, name, theme)
	return
}

@(private = "file")
Batch :: struct {
	themes:    []^Theme,
	remaining: int,
	failed:    bool,
	data:      rawptr,
	done:      proc(data: rawptr, themes: []^Theme, err: base.Error),
}

@(private = "file")
Batch_Item :: struct {
	batch: ^Batch,
	index: int,
}

// Resolves several themes; the result keeps the order of `names`. `done` runs once: with all themes (the slice is borrowed
// during the call) or with the first error.
theme_resolver_resolve_themes :: proc(r: ^Theme_Resolver, names: []string, data: rawptr, done: proc(data: rawptr, themes: []^Theme, err: base.Error)) {
	if len(names) == 0 {
		done(data, nil, nil)
		return
	}
	heap := runtime.heap_allocator()
	batch := new(Batch, heap)
	batch^ = {themes = make([]^Theme, len(names), heap), remaining = len(names), data = data, done = done}
	for name, i in names {
		item := new(Batch_Item, heap)
		item^ = {batch, i}
		theme_resolver_resolve_theme(r, name, item, proc(data: rawptr, theme: ^Theme, err: base.Error) {
			memory := runtime.heap_allocator()
			finished := (^Batch_Item)(data)
			b := finished.batch
			b.themes[finished.index] = theme
			free(finished, memory)
			b.remaining -= 1
			if err != nil && !b.failed {
				b.failed = true
				b.done(b.data, nil, err)
			}
			if b.remaining > 0 do return
			if !b.failed do b.done(b.data, b.themes, nil)
			delete(b.themes, memory)
			free(b, memory)
		})
	}
}
