// Ported from vscode/src/vs/platform/extensions/common/{extensions,extensionValidator}.ts, extensionManagement/common/{extensionNls,
// implicitActivationEvents}.ts (MIT)
// Reads package.json of an extension folder into the description that the host gets, and knows what activates it.
package ext_host

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "hc:base"

Extension_Folder :: struct {
	path:              string, // absolute; contains package.json
	is_builtin:        bool,
	under_development: bool, // may use proposed API
}

// Owned by the host. `manifest` is package.json with the texts of package.nls.json and the fields of IExtensionDescription.
Extension :: struct {
	id:          string, // as written, "Publisher.name"
	key:         string, // lower case
	path:        string,
	label:       string, // displayName, else the name; borrowed from the manifest
	manifest:    base.Js_Value,
	events:      []string, // explicit and implicit activation events
	has_code:    bool, // `main`: runs in Node
	untrusted:   bool, // may run in Restricted Mode
	folder:      Extension_Folder,
}

extension_destroy :: proc(e: ^Extension) {
	delete(e.id, heap())
	delete(e.key, heap())
	delete(e.path, heap())
	for event in e.events do delete(event, heap())
	delete(e.events, heap())
	base.js_value_destroy(e.manifest, heap())
	free(e, heap())
}

// `problem` is a text for the log, from the temp allocator; nil comes with one.
extension_read :: proc(folder: Extension_Folder) -> (e: ^Extension, problem: string) {
	read :: proc(folder, name: string) -> (base.Js_Value, bool) {
		bytes, err := os.read_entire_file(fmt.tprintf("%s/%s", folder, name), heap())
		if err != nil do return nil, false
		defer delete(bytes, heap())
		text := strings.trim_prefix(string(bytes), "\ufeff")
		return json_read(text, heap())
	}
	manifest, ok := read(folder.path, "package.json")
	if !ok do return nil, fmt.tprintf("%s: package.json is missing or not valid JSON", folder.path)
	o, is_object := manifest.(^base.Js_Object)
	name, publisher := js_text(manifest, "name"), js_text(manifest, "publisher")
	if !is_object || name == "" || js_text(manifest, "version") == "" {
		base.js_value_destroy(manifest, heap())
		return nil, fmt.tprintf("%s: package.json has no name or version", folder.path)
	}
	if publisher == "" do publisher = "undefined_publisher"
	has_code := js_text(manifest, "main") != ""
	if engine := js_text(manifest, "engines", "vscode"); has_code && !folder.is_builtin && !engine_matches(engine, HOST_VERSION) {
		problem = fmt.tprintf("%s.%s needs VS Code %s; Hypercode offers the API of %s", publisher, name, engine if engine != "" else "(engines.vscode is missing)", HOST_VERSION)
		base.js_value_destroy(manifest, heap())
		return nil, problem
	}

	if texts, found := read(folder.path, "package.nls.json"); found {
		localize(manifest, texts)
		base.js_value_destroy(texts, heap())
	}

	e = new(Extension, heap())
	e.folder = folder
	e.manifest = manifest
	e.has_code = has_code
	e.id = strings.concatenate({publisher, ".", name}, heap())
	e.key = strings.to_lower(e.id, heap())
	e.path = strings.clone(folder.path, heap())
	e.folder.path = e.path
	e.untrusted = !has_code || js_bool(manifest, "capabilities", "untrustedWorkspaces", "supported")
	e.events = activation_events(e)
	e.label = js_text(manifest, "displayName")
	if e.label == "" do e.label = js_text(manifest, "name")

	set :: proc(o: ^base.Js_Object, key: string, value: base.Js_Value) {
		base.js_object_set(o, key, base.js_value_clone(value, heap()))
	}
	uri := base.uri_file(e.path, context.temp_allocator)
	set(o, "publisher", publisher)
	set(o, "id", e.id)
	set(o, "identifier", js_object({"value", e.id}, {"_lower", e.key}))
	set(o, "extensionLocation", js_uri(uri))
	set(o, "targetPlatform", TARGET_PLATFORM)
	set(o, "isBuiltin", folder.is_builtin)
	set(o, "isUserBuiltin", false)
	set(o, "isUnderDevelopment", folder.under_development)
	set(o, "preRelease", false)
	if !folder.under_development && len(js_items(manifest, "enabledApiProposals")) > 0 {
		set(o, "originalEnabledApiProposals", js_get(manifest, "enabledApiProposals"))
		set(o, "enabledApiProposals", js_array())
	}
	return e, ""
}

@(private = "file")
TARGET_PLATFORM :: ("darwin" when ODIN_OS == .Darwin else "win32" when ODIN_OS == .Windows else "linux") + ("-arm64" when ODIN_ARCH == .arm64 else "-x64")

// Replaces "%key%". A text may be {"message": ..., "comment": [...]}.
@(private = "file")
localize :: proc(v: base.Js_Value, texts: base.Js_Value) {
	translated :: proc(v: base.Js_Value, texts: base.Js_Value) -> (out: string, ok: bool) {
		s := v.(string) or_return
		if len(s) < 3 || s[0] != '%' || s[len(s) - 1] != '%' do return
		text := js_get(texts, s[1:len(s) - 1])
		if o, is_object := text.(^base.Js_Object); is_object do text = base.js_object_get(o, "message")
		found := text.(string) or_return
		out = strings.clone(found, heap())
		delete(s, heap())
		return out, true
	}
	#partial switch x in v {
	case ^base.Js_Array:
		for &item in x.items {
			if text, ok := translated(item, texts); ok do item = text
			else do localize(item, texts)
		}
	case ^base.Js_Object:
		cursor: base.Js_Map_Cursor
		for key, _ in base.js_map_next(&x.props, &cursor) {
			value := base.js_map_get_ptr(&x.props, key)
			if text, ok := translated(value^, texts); ok do value^ = text
			else do localize(value^, texts)
		}
	}
}

// What activates it. Contributions activate their extension by themselves.
@(private = "file")
activation_events :: proc(e: ^Extension) -> []string {
	if !e.has_code do return nil
	out := make([dynamic]string, heap())
	for event in js_items(e.manifest, "activationEvents") {
		name := event.(string) or_continue
		append(&out, strings.concatenate({"onUri:", e.key}, heap()) if name == "onUri" else strings.clone(name, heap()))
	}
	add :: proc(out: ^[dynamic]string, prefix: string, v: base.Js_Value) {
		if name, ok := v.(string); ok && name != "" do append(out, strings.concatenate({prefix, name}, heap()))
	}
	Point :: struct {
		name, field, prefix, only_with: string,
	}
	points := [?]Point {
		{"commands", "command", "onCommand:", ""},
		{"languages", "id", "onLanguage:", "configuration"},
		{"taskDefinitions", "type", "onTaskType:", ""},
		{"walkthroughs", "id", "onWalkthrough:", ""},
		{"notebooks", "type", "onNotebookSerializer:", ""},
		{"notebookRenderer", "id", "onRenderer:", ""},
		{"customEditors", "viewType", "onCustomEditor:", ""},
		{"debugVisualizers", "id", "onDebugVisualizer:", ""},
		{"authentication", "id", "onAuthenticationRequest:", ""},
		{"terminalQuickFixes", "id", "onTerminalQuickFixRequest:", ""},
	}
	for point in points {
		value := js_get(e.manifest, "contributes", point.name)
		list := js_items(value)
		if _, is_object := value.(^base.Js_Object); is_object do list = {value}
		for item in list {
			if point.only_with != "" && js_get(item, point.only_with) == nil do continue
			add(&out, point.prefix, js_get(item, point.field))
		}
	}
	for profile in js_items(e.manifest, "contributes", "terminal", "profiles") do add(&out, "onTerminalProfile:", js_get(profile, "id"))
	if views, ok := js_get(e.manifest, "contributes", "views").(^base.Js_Object); ok {
		cursor: base.Js_Map_Cursor
		for _, list in base.js_map_next(&views.props, &cursor) do for view in js_items(list) do add(&out, "onView:", js_get(view, "id"))
	}
	return out[:]
}

// `engines.vscode`: *, 1.2.3, ^1.2.3, >=1.2.3, and x for any part. A pre-release suffix is ignored.
@(private)
engine_matches :: proc(wanted, offered: string) -> bool {
	text := strings.trim_space(wanted)
	if text == "*" do return true
	caret := strings.has_prefix(text, "^")
	minimum := strings.has_prefix(text, ">=")
	text = strings.trim_prefix(strings.trim_prefix(text, "^"), ">=")
	if dash := strings.index_byte(text, '-'); dash >= 0 do text = text[:dash]
	want: [3]int
	exact: [3]bool
	parts := strings.split(text, ".", context.temp_allocator)
	if len(parts) != 3 do return false
	for part, i in parts {
		if part == "x" do continue
		n, ok := strconv.parse_int(part, 10)
		if !ok || n < 0 do return false
		want[i], exact[i] = n, true
	}
	have: [3]int
	for part, i in strings.split(offered, ".", context.temp_allocator) do if i < 3 do have[i] = strconv.parse_int(part, 10) or_else 0
	if caret {
		exact[2] = false
		if want[0] > 0 do exact[1] = false
	}
	for i in 0 ..< 3 {
		if have[i] > want[i] do return minimum || !exact[i]
		if have[i] < want[i] do return false
	}
	return true
}
