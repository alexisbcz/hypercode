// Written for Hypercode: upstream's vscode-languageclient asks the extension host to watch
// Tells the language servers about files that change on disk, also outside of the editor.
package editor_lsp

import "base:runtime"
import "core:os"
import "core:strings"
import "hc:base"
import "hc:lsp"
import "hc:platform"

@(private = "file")
BATCH_DELAY_MS :: 100

@(private = "file")
Pending_Event :: struct {
	uri:  base.Uri, // owned
	type: lsp.File_Change_Type,
	is_dropped: bool, // created and deleted again
}

@(private)
File_Events :: struct {
	pending: [dynamic]Pending_Event, // in the order of the first event of each file
	by_key:  map[string]int, // owned keys
	timer:   base.Timer,
}

@(private)
file_events_init :: proc(p: ^Server_Pool) {
	context.allocator = heap()
	p.files.pending.allocator = heap()
	p.files.by_key.allocator = heap()
	files := p.to.services.files
	if files == nil do return
	base.store_add(&p.store, base.subscribe(&files.on_did_files_change, p, proc(data: rawptr, event: ^platform.File_Changes_Event) {
		self := cast(^Server_Pool)data
		for uri in event.deleted do add_file_event(self, uri, .Deleted)
		for uri in event.added do add_file_event(self, uri, .Created)
		for uri in event.updated do add_file_event(self, uri, .Changed)
	}))
}

@(private)
file_events_destroy :: proc(p: ^Server_Pool) {
	base.clear_timeout(p.files.timer)
	p.files.timer = 0
	clear_file_events(p)
	delete(p.files.pending)
	delete(p.files.by_key)
}

@(private = "file")
clear_file_events :: proc(p: ^Server_Pool) {
	for event in p.files.pending do base.uri_destroy(event.uri, heap())
	for key in p.files.by_key do delete(key, heap())
	clear(&p.files.pending)
	clear(&p.files.by_key)
}

@(private = "file")
add_file_event :: proc(p: ^Server_Pool, uri: base.Uri, type: lsp.File_Change_Type) {
	wanted := false
	for s in p.servers do wanted ||= s.watch_requests > 0
	if !wanted do return
	key := uri_key(uri, heap())
	if index, known := p.files.by_key[key]; known {
		delete(key, heap())
		event := &p.files.pending[index]
		if event.is_dropped {
			event.type, event.is_dropped = type, false
			return
		}
		switch {
		case event.type == .Created && type == .Deleted: event.is_dropped = true
		case event.type == .Created: // still new
		case event.type == .Deleted && type == .Created: event.type = .Changed
		case: event.type = type
		}
		return
	}
	p.files.by_key[key] = len(p.files.pending)
	append(&p.files.pending, Pending_Event{uri = base.uri_clone(uri, heap()), type = type})
	if p.files.timer == 0 do p.files.timer = base.set_timeout(BATCH_DELAY_MS, p, send_file_events)
}

@(private = "file")
send_file_events :: proc(data: rawptr) {
	p := cast(^Server_Pool)data
	p.files.timer = 0
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	events := make([dynamic]lsp.Watched_File_Event, 0, len(p.files.pending), context.temp_allocator)
	for event in p.files.pending do if !event.is_dropped do append(&events, lsp.Watched_File_Event{event.uri, event.type})
	if len(events) > 0 {
		for s in p.servers do if lsp.client_wants_file_events(s.client) do lsp.client_did_change_watched_files(s.client, events[:])
	}
	clear_file_events(p)
}

// Watches the root of a server for as long as the server wants to know about files.
@(private)
server_watch_files :: proc(s: ^Pool_Server) {
	context.allocator = heap()
	base.store_add(&s.store, lsp.capabilities_registry_register_handler(s.client.capabilities, lsp.CAPABILITY_WORKSPACE_DID_CHANGE_WATCHED_FILES, true, s, proc(data: rawptr, _: ^lsp.Did_Change_Watched_Files_Registration_Options) -> base.Disposable {
		self := cast(^Pool_Server)data
		self.watch_requests += 1
		if self.watch_requests == 1 do start_watching_root(self)
		return base.to_disposable(self, proc(server: rawptr) {
			this := cast(^Pool_Server)server
			this.watch_requests -= 1
			if this.watch_requests == 0 do base.dispose(&this.watch)
		})
	}))
}

// The excludes are the defaults of `files.watcherExclude`.
@(private = "file")
start_watching_root :: proc(s: ^Pool_Server) {
	files := s.pool.to.services.files
	if files == nil do return
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	// A single file in the home folder is no reason to watch all of it.
	root := base.uri_fs_path(s.root, context.temp_allocator)
	home := base.home_folder(context.temp_allocator)
	if root == "/" || base.IS_WINDOWS && base.path_dirname(root) == root || home != "" && (home == root || strings.has_prefix(home, strings.concatenate({root, "/"}, context.temp_allocator))) do return
	s.watch = platform.file_service_watch(files, s.root, {
		recursive = true,
		excludes  = {"**/.git/objects/**", "**/.git/subtree-cache/**", "**/.hg/store/**"},
	})
}
