// Written for Hypercode: in upstream, extensions decide which servers run (vscode-languageclient)
// Runs the language servers that the open documents need: one client for each server and project root. A server starts with the
// first document and ends some time after the last one is closed. After a crash the client starts it again by itself.
package editor_lsp

import "base:runtime"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:lsp"
import "hc:platform"

// An object as described at lsp.server_registry_create. Only the user's own settings count, never those of a workspace, because they
// say which programs run.
LANGUAGE_SERVERS_SETTING :: "hypercode.languageServers"

@(private = "file")
DEFAULT_STOP_DELAY_MS :: 30_000

Server_Pool_Options :: struct {
	search_path:    string, // the PATH of the user's login shell; "" = that of the editor
	client_version: string,
	locale:         string,
	stop_delay_ms:  f64, // after the last document; 0 = 30 s
	trace:          lsp.Trace_Values,
}

@(private)
Pool_Document :: struct {
	model:    ^ec.Text_Model,
	source:   ^Model_Source,
	server:   ^Pool_Server, // nil = none is responsible
	document: ^lsp.Document, // may be gone already, see pool_document_get
}

// Read-only outside of this package. Valid until on_did_change_servers fires without it.
Pool_Server :: struct {
	pool:               ^Server_Pool,
	id:                 string, // of the definition; owned
	name:               string, // owned
	root:               base.Uri, // owned
	fingerprint:        string, // the user's settings for it; owned
	client:             ^lsp.Client,
	features:           ^Features,
	host:               ^Host,
	documents:          int,
	is_stopped_by_user: bool, // server_pool_start starts it again
	stop_timer:         base.Timer,
	store:              base.Disposable_Store,
	watch_requests:     int, // registrations of the server for file events
	watch:              base.Disposable,
}

// A server for a language of an open document that could not be found.
Missing_Server :: struct {
	id, name:    string, // owned
	home_page:   string, // owned
	language_id: string, // owned
}

Server_Pool :: struct {
	to:             Feature_Services,
	edits:          ^Workspace_Edit_Service,
	options:        Server_Pool_Options, // owned strings
	registry:       ^lsp.Server_Registry,
	user_settings:  base.Js_Value, // owned
	commands:       map[string]string, // definition id -> path, "" = not installed; owned
	servers:        [dynamic]^Pool_Server,
	ending:         [dynamic]^Pool_Server, // wait for their process
	missing:        [dynamic]Missing_Server,
	documents:      map[^ec.Text_Model]^Pool_Document,
	store:          base.Disposable_Store,
	files:          File_Events,
	asking:         [dynamic]int, // undo groups whose file operations the servers are asked about, see will_change_files
	life:           ^Pool_Life,
	reassign_queued: bool,
	on_did_change_servers: base.Emitter(struct{}), // list, state, number of documents or progress
	on_did_miss_server:    base.Emitter(Missing_Server), // once for each server and language; borrowed
}

@(private)
Pool_Life :: struct {
	refs: int,
	pool: ^Server_Pool, // nil = destroyed
}

@(private)
pool_life_retain :: proc(l: ^Pool_Life) -> ^Pool_Life {
	l.refs += 1
	return l
}

@(private)
pool_life_release :: proc(l: ^Pool_Life) {
	l.refs -= 1
	if l.refs == 0 do free(l, heap())
}

// The schema of LANGUAGE_SERVERS_SETTING. Call it once at startup.
register_language_server_settings :: proc() {
	node := platform.configuration_node_create("languageServers", "Language Servers")
	platform.configuration_node_add_property(node, LANGUAGE_SERVERS_SETTING, {
		scope                = .Application,
		type                 = {.Object},
		markdown_description = "The language servers to run, by id. For each: `command`, `arguments`, `environment`, `languages`, `rootMarkers`, `settings`, `initializationOptions` and `enabled`. Settings of a workspace are ignored.",
	})
	platform.configuration_registry_register_configuration(platform.get_configuration_registry(), node)
}

// The services are borrowed; `to.services` needs files, and uses configuration, workspace, workspace_trust, notification, dialog,
// progress and opener where they exist. `edits` is borrowed too: it gets server_pool_file_hooks unless it has such hooks.
// Models that are open already are served as well.
server_pool_create :: proc(to: Feature_Services, edits: ^Workspace_Edit_Service, options := Server_Pool_Options{}) -> ^Server_Pool {
	context.allocator = heap()
	p := new(Server_Pool, heap())
	p.to, p.edits, p.options = to, edits, options
	p.options.search_path = strings.clone(options.search_path)
	p.options.client_version = strings.clone(options.client_version)
	p.options.locale = strings.clone(options.locale)
	if p.options.stop_delay_ms <= 0 do p.options.stop_delay_ms = DEFAULT_STOP_DELAY_MS
	p.commands.allocator = heap()
	p.servers.allocator = heap()
	p.ending.allocator = heap()
	p.missing.allocator = heap()
	p.documents.allocator = heap()
	p.asking.allocator = heap()
	p.life = new(Pool_Life)
	p.life^ = {1, p}
	p.user_settings = read_user_settings(p)
	p.registry = lsp.server_registry_create(p.user_settings, heap())
	file_events_init(p)
	if edits.hooks.files == {} do edits.hooks.files = server_pool_file_hooks(p)

	models := to.models
	base.store_add(&p.store, base.subscribe(&models.on_model_added, p, proc(data: rawptr, model: ^ec.Text_Model) {
		add_model(cast(^Server_Pool)data, model)
	}))
	base.store_add(&p.store, base.subscribe(&models.on_model_removed, p, proc(data: rawptr, model: ^ec.Text_Model) {
		remove_model(cast(^Server_Pool)data, model)
	}))
	base.store_add(&p.store, base.subscribe(&models.on_model_language_changed, p, proc(data: rawptr, event: ec.Model_Language_Changed) {
		self := cast(^Server_Pool)data
		if d := self.documents[event.model]; d != nil do assign_document(self, d)
	}))
	if configuration := to.services.configuration; configuration != nil {
		base.store_add(&p.store, base.subscribe(&configuration.on_did_change_configuration, p, proc(data: rawptr, event: ^platform.Configuration_Change_Event) {
			if platform.configuration_change_event_affects_configuration(event, LANGUAGE_SERVERS_SETTING) do settings_changed(cast(^Server_Pool)data)
		}))
	}
	if workspace := to.services.workspace; workspace != nil {
		// The root of a project depends on the folder that its files are in.
		base.store_add(&p.store, base.subscribe(&workspace.on_did_change_workspace_folders, p, proc(data: rawptr, _: platform.Workspace_Folders_Change_Event) {
			assign_all_soon(cast(^Server_Pool)data)
		}))
	}
	if trust := to.services.workspace_trust; trust != nil {
		base.store_add(&p.store, base.subscribe(&trust.on_did_change_trust, p, proc(data: rawptr, _: bool) {
			assign_all_soon(cast(^Server_Pool)data)
		}))
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	for model in ec.model_service_get_models(models, context.temp_allocator) do add_model(p, model)
	return p
}

// Ends all servers without waiting for them. Destroy it before the services and `edits`, and not from a callback of a client.
server_pool_destroy :: proc(p: ^Server_Pool) {
	if p == nil do return
	p.life.pool = nil
	if p.edits.hooks.files.data == p do p.edits.hooks.files = {}
	base.store_destroy(&p.store)
	base.emitter_destroy(&p.on_did_change_servers) // nobody is told about the rest
	p.on_did_change_servers = {}
	base.emitter_destroy(&p.on_did_miss_server)
	p.on_did_miss_server = {}
	for _, d in p.documents {
		detach(d)
		model_source_destroy(d.source)
		free(d, heap())
	}
	delete(p.documents)
	for s in p.servers {
		server_close(s)
		server_free(s)
	}
	for s in p.ending do server_free(s)
	delete(p.servers)
	delete(p.ending)
	file_events_destroy(p)
	delete(p.asking)
	clear_missing(p)
	delete(p.missing)
	clear_commands(p)
	delete(p.commands)
	lsp.server_registry_destroy(p.registry)
	base.js_value_destroy(p.user_settings, heap())
	delete(p.options.search_path, heap())
	delete(p.options.client_version, heap())
	delete(p.options.locale, heap())
	pool_life_release(p.life)
	free(p, heap())
}

// ---------------------------------------------------------------------------------------------------------------------
// For a status bar and commands

// The array is owned by the caller.
server_pool_get_servers :: proc(p: ^Server_Pool, allocator := context.allocator) -> []^Pool_Server {
	result := make([]^Pool_Server, len(p.servers), allocator)
	copy(result, p.servers[:])
	return result
}

// The server that is responsible for a document, or nil.
server_pool_get_server_for_model :: proc(p: ^Server_Pool, model: ^ec.Text_Model) -> ^Pool_Server {
	d := p.documents[model]
	return d.server if d != nil else nil
}

pool_server_get_state :: proc(s: ^Pool_Server) -> lsp.Client_State {
	return s.client.state
}

// Also after it has failed or was stopped.
server_pool_start :: proc(p: ^Server_Pool, s: ^Pool_Server) {
	s.is_stopped_by_user = false
	lsp.client_start(s.client)
}

server_pool_restart :: proc(p: ^Server_Pool, s: ^Pool_Server) {
	s.is_stopped_by_user = false
	lsp.client_restart(s.client)
}

// Until server_pool_start or server_pool_restart, or until none of its documents is open any more.
server_pool_stop :: proc(p: ^Server_Pool, s: ^Pool_Server) {
	s.is_stopped_by_user = true
	lsp.client_stop(s.client)
}

server_pool_set_trace :: proc(p: ^Server_Pool, trace: lsp.Trace_Values) {
	p.options.trace = trace
	for s in p.servers do lsp.client_set_trace(s.client, trace)
}

// Looks for the installed servers again: after the user has installed one, or with another PATH. Servers that run go on.
server_pool_set_search_path :: proc(p: ^Server_Pool, search_path: string) {
	copied := strings.clone(search_path, heap())
	delete(p.options.search_path, heap())
	p.options.search_path = copied
	clear_commands(p)
	clear_missing(p)
	assign_all_soon(p)
}

// ---------------------------------------------------------------------------------------------------------------------
// Settings

// What the user has set, in the user's own settings only. Owned by the caller.
@(private = "file")
read_user_settings :: proc(p: ^Server_Pool) -> base.Js_Value {
	configuration := p.to.services.configuration
	if configuration == nil do return nil
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	inspected := platform.configuration_service_inspect(configuration, LANGUAGE_SERVERS_SETTING, allocator = context.temp_allocator)
	for target in ([]platform.Configuration_Target{.User, .User_Local, .Application}) {
		if value := inspected.targets[target].value; value != nil do return base.js_value_clone(value, heap())
	}
	return nil
}

@(private = "file")
fingerprint_of :: proc(settings: base.Js_Value, id: string) -> string {
	o, ok := settings.(^base.Js_Object)
	if !ok do return strings.clone("", heap())
	value := base.js_object_get(o, id)
	return base.js_value_stringify(value, true, heap()) if value != nil else strings.clone("", heap())
}

@(private = "file")
settings_changed :: proc(p: ^Server_Pool) {
	settings := read_user_settings(p)
	if base.js_value_equals(settings, p.user_settings) {
		base.js_value_destroy(settings, heap())
		return
	}
	base.js_value_destroy(p.user_settings, heap())
	p.user_settings = settings
	lsp.server_registry_destroy(p.registry)
	p.registry = lsp.server_registry_create(settings, heap())
	clear_commands(p)
	clear_missing(p)
	// assign_all finds that servers with another fingerprint do not fit any more.
	assign_all_soon(p)
}

@(private = "file")
clear_commands :: proc(p: ^Server_Pool) {
	for id, path in p.commands {
		delete(id, heap())
		delete(path, heap())
	}
	clear(&p.commands)
}

@(private = "file")
clear_missing :: proc(p: ^Server_Pool) {
	for m in p.missing {
		delete(m.id, heap())
		delete(m.name, heap())
		delete(m.home_page, heap())
		delete(m.language_id, heap())
	}
	clear(&p.missing)
}

// ---------------------------------------------------------------------------------------------------------------------
// Documents

@(private = "file")
add_model :: proc(p: ^Server_Pool, model: ^ec.Text_Model) {
	if model.uri.scheme != base.SCHEMAS_FILE || !ec.should_synchronize_model(model) || model in p.documents do return
	d := new(Pool_Document, heap())
	d.model = model
	d.source = model_source_create(model)
	p.documents[model] = d
	assign_document(p, d)
}

@(private = "file")
remove_model :: proc(p: ^Server_Pool, model: ^ec.Text_Model) {
	d := p.documents[model]
	if d == nil do return
	delete_key(&p.documents, model)
	detach(d)
	model_source_destroy(d.source)
	free(d, heap())
}

// nil if the client has no such document, or has dropped it by itself because the model went away.
@(private)
pool_document_get :: proc(d: ^Pool_Document) -> ^lsp.Document {
	if d.server == nil || d.document == nil do return nil
	for document in d.server.client.synchronizer.documents {
		if document == d.document && document.source.data == rawptr(d.source) do return document
	}
	return nil
}

@(private = "file")
detach :: proc(d: ^Pool_Document) {
	s := d.server
	if s == nil do return
	if document := pool_document_get(d); document != nil do lsp.client_remove_document(s.client, document)
	d.server, d.document = nil, nil
	s.documents -= 1
	if s.documents == 0 && s.pool.life.pool != nil && s.stop_timer == 0 {
		s.stop_timer = base.set_timeout(s.pool.options.stop_delay_ms, s, proc(data: rawptr) {
			self := cast(^Pool_Server)data
			self.stop_timer = 0
			if self.documents == 0 do server_retire(self)
		})
	}
	base.fire(&s.pool.on_did_change_servers, struct{}{})
}

@(private = "file")
attach :: proc(d: ^Pool_Document, s: ^Pool_Server) {
	base.clear_timeout(s.stop_timer)
	s.stop_timer = 0
	d.server = s
	s.documents += 1
	d.document = lsp.client_add_document(s.client, model_source_text_source(d.source))
	// A server that crashed too often gets another chance when its document is opened, but one that the user has stopped does not.
	if !s.is_stopped_by_user && (s.client.state == .Stopped || s.client.state == .Failed && s.documents == 1) do lsp.client_start(s.client)
	base.fire(&s.pool.on_did_change_servers, struct{}{})
}

@(private = "file")
assign_document :: proc(p: ^Server_Pool, d: ^Pool_Document) {
	s := find_server(p, d.model)
	if s == d.server do return // the client itself handles a new language
	detach(d)
	if s != nil do attach(d, s)
}

// Later, because many events of this kind come together, or from the middle of a client.
@(private = "file")
assign_all_soon :: proc(p: ^Server_Pool) {
	if p.reassign_queued do return
	p.reassign_queued = true
	base.main_queue_post(pool_life_retain(p.life), proc(data: rawptr) {
		life := cast(^Pool_Life)data
		defer pool_life_release(life)
		if life.pool == nil do return
		self := life.pool
		self.reassign_queued = false
		documents := make([dynamic]^Pool_Document, 0, len(self.documents), heap())
		defer delete(documents)
		for _, d in self.documents do append(&documents, d)
		for d in documents do assign_document(self, d)
		// Without documents, a server that is not wanted any more need not wait.
		#reverse for s in self.servers {
			if s.documents == 0 && !is_current(self, s) do server_retire(s)
		}
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Servers

@(private = "file")
is_trusted :: proc(p: ^Server_Pool) -> bool {
	trust := p.to.services.workspace_trust
	return trust == nil || trust.is_workspace_trusted == nil || trust.is_workspace_trusted(trust.data)
}

// Whether it would be started in the same way now.
@(private = "file")
is_current :: proc(p: ^Server_Pool, s: ^Pool_Server) -> bool {
	d := lsp.server_registry_get(p.registry, s.id)
	if d == nil || !d.is_enabled || !is_trusted(p) do return false
	fingerprint := fingerprint_of(p.user_settings, s.id)
	defer delete(fingerprint, heap())
	return fingerprint == s.fingerprint
}

// "" if it is not installed. Borrowed.
@(private = "file")
command_of :: proc(p: ^Server_Pool, d: ^lsp.Server_Definition) -> string {
	if path, known := p.commands[d.id]; known do return path
	// A PATH in the settings of the server counts more.
	path, found := lsp.server_find_command(d, "" if has_own_path(d) else p.options.search_path, heap())
	if !found do path = strings.clone("", heap())
	p.commands[strings.clone(d.id, heap())] = path
	return path
}

@(private = "file")
has_own_path :: proc(d: ^lsp.Server_Definition) -> bool {
	for variable in d.environment do if variable.name == "PATH" do return true
	return false
}

// The running or a new server for the document: the first installed one for its language. nil if there is none.
@(private = "file")
find_server :: proc(p: ^Server_Pool, model: ^ec.Text_Model) -> ^Pool_Server {
	// Programs that a project brings along, like the plugins of its tools, only run once the user trusts it.
	if !is_trusted(p) do return nil
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	language := ec.text_model_get_language_id(model)
	definition: ^lsp.Server_Definition
	candidates := lsp.server_registry_for_language(p.registry, language, context.temp_allocator)
	for candidate in candidates do if command_of(p, candidate) != "" {
		definition = candidate
		break
	}
	if definition == nil {
		if len(candidates) > 0 do report_missing(p, candidates[0], language)
		return nil
	}

	folder_path := ""
	if workspace := p.to.services.workspace; workspace != nil {
		if folder := platform.workspace_context_service_get_workspace_folder(workspace, model.uri); folder != nil && folder.uri.scheme == base.SCHEMAS_FILE {
			folder_path = base.uri_fs_path(folder.uri, context.temp_allocator)
		}
	}
	path := base.uri_fs_path(model.uri, context.temp_allocator)
	root_path, has_root := lsp.server_find_root(definition, path, folder_path, context.temp_allocator)
	if !has_root do return nil
	root := base.uri_file(root_path, context.temp_allocator)

	for s in p.servers {
		if s.id == definition.id && base.ext_uri_is_equal(base.EXT_URI_BIASED_IGNORE_PATH_CASE, s.root, root) && is_current(p, s) do return s
	}
	return server_create(p, definition, root)
}

@(private = "file")
report_missing :: proc(p: ^Server_Pool, d: ^lsp.Server_Definition, language: string) {
	for m in p.missing do if m.id == d.id && m.language_id == language do return
	m := Missing_Server{strings.clone(d.id, heap()), strings.clone(d.name, heap()), strings.clone(d.home_page, heap()), strings.clone(language, heap())}
	append(&p.missing, m)
	base.fire(&p.on_did_miss_server, m)
}

@(private = "file")
server_create :: proc(p: ^Server_Pool, d: ^lsp.Server_Definition, root: base.Uri) -> ^Pool_Server {
	context.allocator = heap()
	s := new(Pool_Server, heap())
	s.pool = p
	s.id, s.name = strings.clone(d.id), strings.clone(d.name)
	s.root = base.uri_clone(root, heap())
	s.fingerprint = fingerprint_of(p.user_settings, d.id)
	s.host = host_create(d.name, p.to.services, p.edits)

	options := lsp.server_client_options(d, command_of(p, d), root)
	environment := make([dynamic]lsp.Env_Var, context.temp_allocator)
	// Scripts look for their interpreter there.
	if p.options.search_path != "" do append(&environment, lsp.Env_Var{"PATH", p.options.search_path})
	append(&environment, ..d.environment)
	options.environment = environment[:]
	options.trace = p.options.trace
	options.locale = p.options.locale
	options.client_version = p.options.client_version
	options.host = host_client_host(s.host)
	s.client = lsp.client_create(options, heap())
	s.features = features_create(s.client, p.to)
	host_attach(s.host, s.client, s.features)
	base.store_add(&s.store, base.subscribe(&s.host.on_did_change_progress, s, proc(data: rawptr, _: struct{}) {
		base.fire(&(cast(^Pool_Server)data).pool.on_did_change_servers, struct{}{})
	}))
	base.store_add(&s.store, base.subscribe(&s.client.on_did_change_state, s, proc(data: rawptr, _: lsp.Client_State) {
		base.fire(&(cast(^Pool_Server)data).pool.on_did_change_servers, struct{}{})
	}))
	server_watch_files(s)
	append(&p.servers, s)
	return s
}

// Takes the server out of the editor. Its process may still run.
@(private = "file")
server_close :: proc(s: ^Pool_Server) {
	base.clear_timeout(s.stop_timer)
	s.stop_timer = 0
	base.store_destroy(&s.store)
	s.store = {}
	base.dispose(&s.watch)
	s.client.options.host = {} // the server may still ask something while it ends
	host_destroy(s.host)
	features_destroy(s.features)
	s.host, s.features = nil, nil
}

@(private = "file")
server_free :: proc(s: ^Pool_Server) {
	base.store_destroy(&s.store)
	lsp.client_destroy(s.client)
	delete(s.id, heap())
	delete(s.name, heap())
	base.uri_destroy(s.root, heap())
	delete(s.fingerprint, heap())
	free(s, heap())
}

// Asks the process to end, and frees everything when it has.
@(private = "file")
server_retire :: proc(s: ^Pool_Server) {
	p := s.pool
	for other, i in p.servers do if other == s {
		ordered_remove(&p.servers, i)
		break
	}
	server_close(s)
	append(&p.ending, s)
	context.allocator = heap()
	base.store_add(&s.store, base.subscribe(&s.client.on_did_change_state, s, proc(data: rawptr, state: lsp.Client_State) {
		if state == .Stopped || state == .Failed do free_ended_soon((cast(^Pool_Server)data).pool)
	}))
	lsp.client_stop(s.client)
	free_ended_soon(p) // it may not have run at all
	base.fire(&p.on_did_change_servers, struct{}{})
}

// Not from a callback of the client.
@(private = "file")
free_ended_soon :: proc(p: ^Server_Pool) {
	base.main_queue_post(pool_life_retain(p.life), proc(data: rawptr) {
		life := cast(^Pool_Life)data
		defer pool_life_release(life)
		if life.pool == nil do return
		#reverse for s, i in life.pool.ending do if s.client.state == .Stopped || s.client.state == .Failed {
			ordered_remove(&life.pool.ending, i)
			server_free(s)
		}
	})
}
