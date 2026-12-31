// Written for Hypercode: upstream (monaco-editor/monaco-lsp-client, MIT) connects to servers that somebody else started
// The language servers that Hypercode knows. They are only looked up on PATH, or at a path from the user's settings; nothing is ever
// downloaded or installed.
package lsp

import "base:runtime"
import "core:os"
import "core:strings"
import "hc:base"

// Built-in entry. JSON texts are parsed when the registry is created.
@(private = "file")
Built_In :: struct {
	id, name, command:      string,
	arguments:              []string,
	language_ids:           []string,
	root_markers:           []string,
	initialization_options: string, // JSON, "" = none
	settings:               string, // JSON, "" = none
	needs_root:             bool,
	home_page:              string,
}

Server_Definition :: struct {
	id:                     string, // key in the settings
	name:                   string,
	command:                string, // a name to look up on PATH, or an absolute path
	arguments:              []string,
	environment:            []Env_Var,
	language_ids:           []string, // of the editor
	root_markers:           []string, // files or folders that mark the root of a project, the most telling ones first
	needs_root:             bool, // do not start it for a file outside of a project
	initialization_options: base.Js_Value,
	settings:               base.Js_Value,
	home_page:              string, // where the user finds installation instructions
	is_enabled:             bool,
	is_built_in:            bool,
}

@(private = "file", rodata)
BUILT_IN := [?]Built_In {
	{
		id = "typescript-language-server",
		name = "TypeScript Language Server",
		command = "typescript-language-server",
		arguments = {"--stdio"},
		language_ids = {"typescript", "typescriptreact", "javascript", "javascriptreact"},
		root_markers = {"tsconfig.json", "jsconfig.json", "package.json", ".git"},
		initialization_options = `{"hostInfo": "hypercode"}`,
		home_page = "https://github.com/typescript-language-server/typescript-language-server",
	},
	{
		id = "vscode-html-language-server",
		name = "HTML Language Server",
		command = "vscode-html-language-server",
		arguments = {"--stdio"},
		language_ids = {"html"},
		root_markers = {"package.json", ".git"},
		initialization_options = `{"provideFormatter": true, "embeddedLanguages": {"css": true, "javascript": true}, "configurationSection": ["html", "css", "javascript"]}`,
		home_page = "https://github.com/hrsh7th/vscode-langservers-extracted",
	},
	{
		id = "vscode-css-language-server",
		name = "CSS Language Server",
		command = "vscode-css-language-server",
		arguments = {"--stdio"},
		language_ids = {"css", "scss", "less"},
		root_markers = {"package.json", ".git"},
		initialization_options = `{"provideFormatter": true}`,
		settings = `{"css": {"validate": true}, "scss": {"validate": true}, "less": {"validate": true}}`,
		home_page = "https://github.com/hrsh7th/vscode-langservers-extracted",
	},
	{
		id = "vscode-json-language-server",
		name = "JSON Language Server",
		command = "vscode-json-language-server",
		arguments = {"--stdio"},
		language_ids = {"json", "jsonc"},
		root_markers = {".git"},
		initialization_options = `{"provideFormatter": true}`,
		settings = `{"json": {"validate": {"enable": true}, "format": {"enable": true}}}`,
		home_page = "https://github.com/hrsh7th/vscode-langservers-extracted",
	},
	{
		id = "gopls",
		name = "gopls",
		command = "gopls",
		language_ids = {"go"},
		root_markers = {"go.work", "go.mod", ".git"},
		home_page = "https://go.dev/gopls",
	},
	{
		id = "rust-analyzer",
		name = "rust-analyzer",
		command = "rust-analyzer",
		language_ids = {"rust"},
		root_markers = {"rust-project.json", "Cargo.toml", ".git"},
		home_page = "https://rust-analyzer.github.io",
	},
	{
		id = "pyright",
		name = "Pyright",
		command = "pyright-langserver",
		arguments = {"--stdio"},
		language_ids = {"python"},
		root_markers = {"pyrightconfig.json", "pyproject.toml", "setup.py", "setup.cfg", "requirements.txt", "Pipfile", ".git"},
		settings = `{"python": {"analysis": {"autoSearchPaths": true, "useLibraryCodeForTypes": true, "diagnosticMode": "openFilesOnly"}}}`,
		home_page = "https://github.com/microsoft/pyright",
	},
	{
		id = "clangd",
		name = "clangd",
		command = "clangd",
		language_ids = {"c", "cpp", "objective-c", "objective-cpp"},
		root_markers = {".clangd", "compile_commands.json", "compile_flags.txt", ".git"},
		home_page = "https://clangd.llvm.org",
	},
	{
		id = "ols",
		name = "Odin Language Server",
		command = "ols",
		language_ids = {"odin"},
		root_markers = {"ols.json", ".git"},
		home_page = "https://github.com/DanielGavin/ols",
	},
	{
		id = "zls",
		name = "Zig Language Server",
		command = "zls",
		language_ids = {"zig"},
		root_markers = {"zls.json", "build.zig", ".git"},
		home_page = "https://github.com/zigtools/zls",
	},
	{
		id = "lua-language-server",
		name = "Lua Language Server",
		command = "lua-language-server",
		language_ids = {"lua"},
		root_markers = {".luarc.json", ".luarc.jsonc", ".luacheckrc", "stylua.toml", ".stylua.toml", ".git"},
		settings = `{"Lua": {"telemetry": {"enable": false}}}`,
		home_page = "https://github.com/LuaLS/lua-language-server",
	},
	{
		id = "bash-language-server",
		name = "Bash Language Server",
		command = "bash-language-server",
		arguments = {"start"},
		language_ids = {"shell", "shellscript"},
		root_markers = {".git"},
		home_page = "https://github.com/bash-lsp/bash-language-server",
	},
	{
		id = "yaml-language-server",
		name = "YAML Language Server",
		command = "yaml-language-server",
		arguments = {"--stdio"},
		language_ids = {"yaml"},
		root_markers = {".git"},
		settings = `{"redhat": {"telemetry": {"enabled": false}}}`,
		home_page = "https://github.com/redhat-developer/yaml-language-server",
	},
	{
		id = "sourcekit-lsp",
		name = "SourceKit-LSP",
		command = "sourcekit-lsp",
		language_ids = {"swift"},
		root_markers = {"Package.swift", "buildServer.json", ".git"},
		needs_root = true,
		home_page = "https://github.com/swiftlang/sourcekit-lsp",
	},
}

// The definitions, in order of preference: the first enabled one that exists wins for a language.
Server_Registry :: struct {
	arena:       runtime.Arena, // holds all definitions
	definitions: [dynamic]Server_Definition,
}

// `user_settings` is the user's configuration, or nil:
//
//	{
//	  "gopls": {"arguments": ["-remote=auto"], "environment": {"GOFLAGS": "-tags=x"}, "settings": {"gopls": {"staticcheck": true}}},
//	  "pyright": {"enabled": false},
//	  "my-server": {"command": "/opt/my/server", "languages": ["mylang"], "rootMarkers": ["my.toml"]}
//	}
//
// Further keys: "name", "needsRoot", "initializationOptions". Objects are merged with the built-in values, everything else
// replaces them; a null in "environment" removes the variable. The user's own servers come before the built-in ones.
//
// Only pass settings of the user, never those of the opened project: they decide which programs run.
server_registry_create :: proc(user_settings: base.Js_Value = nil, allocator := context.allocator) -> ^Server_Registry {
	r := new(Server_Registry, allocator)
	r.arena.backing_allocator = allocator
	arena := runtime.arena_allocator(&r.arena)
	r.definitions.allocator = arena

	settings, has_settings := user_settings.(^base.Js_Object)
	if has_settings {
		cursor: base.Js_Map_Cursor
		next_own: for id, value in base.js_map_next(&settings.props, &cursor) {
			for b in BUILT_IN do if b.id == id do continue next_own
			own := value.(^base.Js_Object) or_continue
			d := Server_Definition{id = strings.clone(id, arena), name = strings.clone(id, arena), command = strings.clone(id, arena), is_enabled = true}
			configure(&d, own, arena)
			append(&r.definitions, d)
		}
	}
	for b in BUILT_IN {
		d := Server_Definition {
			id                     = b.id,
			name                   = b.name,
			command                = b.command,
			arguments              = b.arguments,
			language_ids           = b.language_ids,
			root_markers           = b.root_markers,
			needs_root             = b.needs_root,
			initialization_options = parse_json(b.initialization_options, arena),
			settings               = parse_json(b.settings, arena),
			home_page              = b.home_page,
			is_enabled             = true,
			is_built_in            = true,
		}
		if has_settings do if own, ok := base.js_object_get(settings, b.id).(^base.Js_Object); ok do configure(&d, own, arena)
		append(&r.definitions, d)
	}
	return r

	parse_json :: proc(text: string, arena: runtime.Allocator) -> base.Js_Value {
		return base.json_parse(text, allocator = arena) if text != "" else nil
	}
}

server_registry_destroy :: proc(r: ^Server_Registry) {
	if r == nil do return
	allocator := r.arena.backing_allocator
	runtime.arena_destroy(&r.arena)
	free(r, allocator)
}

// Values of the wrong type are ignored.
@(private = "file")
configure :: proc(d: ^Server_Definition, o: ^base.Js_Object, arena: runtime.Allocator) {
	read_string :: proc(o: ^base.Js_Object, key: string, out: ^string, arena: runtime.Allocator) {
		if s, ok := base.js_object_get(o, key).(string); ok && s != "" do out^ = strings.clone(s, arena)
	}
	read_strings :: proc(o: ^base.Js_Object, key: string, out: ^[]string, arena: runtime.Allocator) {
		array, ok := base.js_object_get(o, key).(^base.Js_Array)
		if !ok do return
		list := make([dynamic]string, arena)
		for item in array.items do if s, is_string := item.(string); is_string do append(&list, strings.clone(s, arena))
		out^ = list[:]
	}
	read_value :: proc(o: ^base.Js_Object, key: string, out: ^base.Js_Value, arena: runtime.Allocator) {
		value := base.js_object_get(o, key)
		if value == nil do return
		from, from_ok := value.(^base.Js_Object)
		into, into_ok := out.(^base.Js_Object)
		if from_ok && into_ok do base.js_object_mixin(into, from)
		else do out^ = base.js_value_clone(value, arena)
	}
	read_string(o, "name", &d.name, arena)
	read_string(o, "command", &d.command, arena)
	read_strings(o, "arguments", &d.arguments, arena)
	read_strings(o, "languages", &d.language_ids, arena)
	read_strings(o, "rootMarkers", &d.root_markers, arena)
	read_value(o, "initializationOptions", &d.initialization_options, arena)
	read_value(o, "settings", &d.settings, arena)
	d.is_enabled = base.js_object_get(o, "enabled").(bool) or_else d.is_enabled
	d.needs_root = base.js_object_get(o, "needsRoot").(bool) or_else d.needs_root
	if environment, ok := base.js_object_get(o, "environment").(^base.Js_Object); ok {
		list := make([dynamic]Env_Var, arena)
		cursor: base.Js_Map_Cursor
		for name, value in base.js_map_next(&environment.props, &cursor) {
			#partial switch v in value {
			case string: append(&list, Env_Var{strings.clone(name, arena), strings.clone(v, arena)})
			case base.Js_Null: append(&list, Env_Var{strings.clone(name, arena), nil})
			}
		}
		d.environment = list[:]
	}
}

// Borrowed from the registry.
server_registry_get :: proc(r: ^Server_Registry, id: string) -> ^Server_Definition {
	for &d in r.definitions do if d.id == id do return &d
	return nil
}

// The enabled definitions for a language, installed or not. The array is owned by the caller, its items by the registry.
server_registry_for_language :: proc(r: ^Server_Registry, language_id: string, allocator := context.allocator) -> []^Server_Definition {
	out := make([dynamic]^Server_Definition, allocator)
	for &d in r.definitions do if d.is_enabled {
		for id in d.language_ids do if id == language_id {
			append(&out, &d)
			break
		}
	}
	return out[:]
}

// Looks a server up on `search_path`; "" stands for the PATH that the server would get. A macOS app started from the Finder has a
// very short PATH, so the editor should pass the one of the user's login shell, here and in Client_Options.environment. The
// path is owned by the caller.
server_find_command :: proc(d: ^Server_Definition, search_path := "", allocator := context.allocator) -> (path: string, ok: bool) {
	if search_path != "" do return find_executable(d.command, search_path, allocator)
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	environment := build_environment(d.environment, runtime.arena_allocator(&arena))
	return find_executable(d.command, environment_get(environment, "PATH"), allocator)
}

// The first server for a language that is installed. The path is owned by the caller.
server_registry_discover :: proc(r: ^Server_Registry, language_id: string, search_path := "", allocator := context.allocator) -> (d: ^Server_Definition, path: string) {
	candidates := server_registry_for_language(r, language_id, allocator)
	defer delete(candidates, allocator)
	for candidate in candidates {
		if found, ok := server_find_command(candidate, search_path, allocator); ok do return candidate, found
	}
	return nil, ""
}

// The folder of the project that `file_path` belongs to: for the first marker that exists in a folder above the file, the nearest
// such folder. Does not look above `workspace_folder` if the file is inside it. Without a marker the result is `workspace_folder`,
// or else the folder of the file, unless the server needs a real project: then ok is false. The path is owned by the caller.
server_find_root :: proc(d: ^Server_Definition, file_path: string, workspace_folder := "", allocator := context.allocator) -> (root: string, ok: bool) {
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	scratch := runtime.arena_allocator(&arena)

	limit := strings.trim_right(workspace_folder, "/\\")
	inside := limit != "" && strings.has_prefix(file_path, limit) && len(file_path) > len(limit) && is_separator(file_path[len(limit)])
	start := parent(file_path)
	for marker in d.root_markers {
		for directory := start; directory != ""; {
			if os.exists(strings.concatenate({directory, "/", marker}, scratch)) do return strings.clone(directory, allocator), true
			if inside && len(directory) <= len(limit) do break
			next := parent(directory)
			if next == directory do break
			directory = next
		}
	}
	if d.needs_root do return "", false
	return strings.clone(limit if inside else start, allocator), true

	is_separator :: proc(c: u8) -> bool {
		return c == '/' || ODIN_OS == .Windows && c == '\\'
	}
	parent :: proc(path: string) -> string {
		at := len(path) - 1
		for at >= 0 && !is_separator(path[at]) do at -= 1
		if at < 0 do return ""
		return path[:max(at, 1)]
	}
}

// Options to run a server: fill in `host`, `trace` and the rest before client_create, which copies them. Borrows from its
// arguments.
server_client_options :: proc(d: ^Server_Definition, command_path: string, root: base.Uri) -> Client_Options {
	return {
		name                   = d.name,
		command                = command_path,
		arguments              = d.arguments,
		environment            = d.environment,
		root                   = root,
		language_ids           = d.language_ids,
		initialization_options = d.initialization_options,
		settings               = d.settings,
	}
}
