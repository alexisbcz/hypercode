// Ported from vscode/src/vs/platform/label/common/label.ts, vscode/src/vs/base/common/labels.ts and
// vscode/src/vs/workbench/services/label/common/{labelService,resourceLabelTemplate}.ts (MIT)
package platform

import "core:fmt"
import "core:strings"
import "hc:base"

Label_Verbosity :: enum u8 {
	Short,
	Medium,
	Long,
}

// How to show the uris of a scheme. `label` may have ${scheme}, ${authority}, ${authoritySuffix}, ${path} and ${query.key}.
Resource_Label_Formatting :: struct {
	label:                         string, // e.g. myLabel:/${path}
	separator:                     string, // "/", "\\" or ""
	tildify:                       bool,
	normalize_drive_letter:        bool,
	workspace_suffix:              string,
	workspace_tooltip:             string,
	authority_prefix:              string,
	strip_path_starting_separator: bool,
	strip_path_segments:           int,
}

Resource_Label_Formatter :: struct {
	scheme:     string,
	authority:  string, // a glob pattern; "" for every authority
	home:       string, // a path: the formatter is only for resources below it, which are shown relative to it
	priority:   bool,
	formatting: Resource_Label_Formatting,
}

Resource_Label_Formatting_Context :: struct {
	resource:   base.Uri,
	home:       base.Uri,
	parameters: ^base.Js_Map(string, string),
}

// For a home whose path has segments like ${name}. The template must be created with resource_label_template_create.
Resource_Label_Template_Formatter :: struct {
	home:                     base.Uri,
	data:                     rawptr,
	on_did_change_formatting: ^base.Emitter(struct{}), // optional
	formatting:               proc(data: rawptr, ctx: Resource_Label_Formatting_Context) -> (Resource_Label_Formatting, bool),
}

Workspace_Label_Decorator :: struct {
	data:                      rawptr,
	on_did_change:             ^base.Emitter(base.Uri), // optional
	get_folder_location_label: proc(data: rawptr, folder: base.Uri, allocator := context.allocator) -> string, // "" when unknown
}

Uri_Label_Options :: struct {
	relative:                bool, // to the workspace folder
	no_prefix:               bool, // no folder name, no ~
	separator:               string, // "" for the usual one
	append_workspace_suffix: bool,
}

Workspace_Label_Options :: struct {
	verbose:       Label_Verbosity,
	with_location: bool,
}

// Turns uris into text for people. All labels are owned by the caller.
Label_Service :: struct {
	services:                 ^Services, // workspace and uri_identity
	on_did_change_formatters: base.Emitter(string), // the scheme
	formatters:               [dynamic]^Resource_Label_Formatter,
	home_formatters:          [dynamic]^Home_Formatter,
	decorators:               [dynamic]^Decorator_Registration,
	os:                       base.Operating_System,
	user_home:                base.Uri,
	untitled_workspaces_home: base.Uri,
}

@(private)
Home_Formatter :: struct {
	service:   ^Label_Service,
	formatter: Resource_Label_Template_Formatter,
	segments:  []string, // of the path; borrowed from the home of the formatter
	is_root:   bool,
	listener:  base.Disposable,
}

@(private)
Decorator_Registration :: struct {
	service:   ^Label_Service,
	decorator: Workspace_Label_Decorator,
	listener:  base.Disposable,
}

// `user_home` is a path, shown as "~". `untitled_workspaces_home` holds the workspace files that have no name yet.
label_service_create :: proc(services: ^Services, user_home := "", untitled_workspaces_home := base.Uri{}) -> ^Label_Service {
	s := new(Label_Service, heap())
	s.services = services
	s.os = base.OS
	s.formatters.allocator = heap()
	s.home_formatters.allocator = heap()
	s.decorators.allocator = heap()
	if user_home != "" do s.user_home, _ = base.uri_file(user_home, heap())
	s.untitled_workspaces_home = base.uri_clone(untitled_workspaces_home, heap())
	return s
}

// Dispose all registrations first.
label_service_destroy :: proc(s: ^Label_Service) {
	assert(len(s.formatters) == 0 && len(s.home_formatters) == 0 && len(s.decorators) == 0, "label formatters are still registered")
	base.emitter_destroy(&s.on_did_change_formatters)
	delete(s.formatters)
	delete(s.home_formatters)
	delete(s.decorators)
	base.uri_destroy(s.user_home, heap())
	base.uri_destroy(s.untitled_workspaces_home, heap())
	free(s, heap())
}

// ---------------------------------------------------------------------------------------------------------------------
// Registration

@(private = "file")
Formatter_Registration :: struct {
	service:   ^Label_Service,
	formatter: Resource_Label_Formatter,
}

// The strings must live until the registration is disposed.
label_service_register_formatter :: proc(s: ^Label_Service, formatter: Resource_Label_Formatter) -> base.Disposable {
	r := new_clone(Formatter_Registration{s, formatter}, heap())
	append(&s.formatters, &r.formatter)
	base.fire(&s.on_did_change_formatters, formatter.scheme)
	return base.to_disposable(r, proc(data: rawptr) {
		self := cast(^Formatter_Registration)data
		service, scheme := self.service, self.formatter.scheme
		for f, i in service.formatters do if f == &self.formatter {
			ordered_remove(&service.formatters, i)
			break
		}
		free(self, heap())
		base.fire(&service.on_did_change_formatters, scheme)
	})
}

// The home must live until the registration is disposed. ok is false when its path is not a valid template: a parameter must
// take a whole segment, and its name must be unique.
label_service_register_template_formatter :: proc(s: ^Label_Service, formatter: Resource_Label_Template_Formatter) -> (registration: base.Disposable, ok: bool) {
	path := formatter.home.path
	if len(path) > 1 do path = strings.trim_right(path, "/")
	h := Home_Formatter{service = s, formatter = formatter, is_root = path == "" || path == "/"}
	if !h.is_root {
		h.segments = strings.split(path, "/", heap())
		for segment, i in h.segments {
			name, is_parameter := template_parameter(segment)
			valid := is_parameter || !strings.contains(segment, "${")
			if is_parameter do for other in h.segments[:i] do if previous, also := template_parameter(other); also && previous == name do valid = false
			if !valid {
				delete(h.segments, heap())
				return {}, false
			}
		}
	}
	r := new_clone(h, heap())
	append(&s.home_formatters, r)
	base.fire(&s.on_did_change_formatters, formatter.home.scheme)
	if formatter.on_did_change_formatting != nil {
		r.listener = base.subscribe(formatter.on_did_change_formatting, r, proc(data: rawptr, _: struct{}) {
			self := cast(^Home_Formatter)data
			base.fire(&self.service.on_did_change_formatters, self.formatter.home.scheme)
		})
	}
	return base.to_disposable(r, proc(data: rawptr) {
		self := cast(^Home_Formatter)data
		service, scheme := self.service, self.formatter.home.scheme
		base.dispose(&self.listener)
		for f, i in service.home_formatters do if f == self {
			ordered_remove(&service.home_formatters, i)
			break
		}
		delete(self.segments, heap())
		free(self, heap())
		base.fire(&service.on_did_change_formatters, scheme)
	}), true
}

label_service_register_workspace_label_decorator :: proc(s: ^Label_Service, decorator: Workspace_Label_Decorator) -> base.Disposable {
	r := new_clone(Decorator_Registration{service = s, decorator = decorator}, heap())
	append(&s.decorators, r)
	if decorator.on_did_change != nil {
		r.listener = base.subscribe(decorator.on_did_change, r, proc(data: rawptr, folder: base.Uri) {
			base.fire(&(cast(^Decorator_Registration)data).service.on_did_change_formatters, folder.scheme)
		})
	}
	return base.to_disposable(r, proc(data: rawptr) {
		self := cast(^Decorator_Registration)data
		base.dispose(&self.listener)
		for d, i in self.service.decorators do if d == self {
			ordered_remove(&self.service.decorators, i)
			break
		}
		free(self, heap())
	})
}

// `^\$\{(?<name>[a-zA-Z_][\w]*)\}$`
@(private = "file")
template_parameter :: proc(segment: string) -> (name: string, ok: bool) {
	if len(segment) < 4 || !strings.has_prefix(segment, "${") || segment[len(segment) - 1] != '}' do return "", false
	name = segment[2:len(segment) - 1]
	for c, i in transmute([]u8)name do switch c {
	case 'a' ..= 'z', 'A' ..= 'Z', '_':
	case '0' ..= '9': if i == 0 do return "", false
	case: return "", false
	}
	return name, true
}

// ---------------------------------------------------------------------------------------------------------------------
// Choosing a formatter

@(private = "file")
Resolved_Home :: struct {
	home:             base.Uri, // scratch
	formatting:       Resource_Label_Formatting,
	literal_label:    bool,
	home_length:      int,
	authority_length: int,
	from_template:    bool,
}

@(private = "file")
ext_uri :: proc(s: ^Label_Service) -> base.Ext_Uri {
	return s.services.uri_identity.ext_uri if s.services.uri_identity != nil else base.EXT_URI
}

// -1, 0, 1: how good `a` is, compared to `b`.
@(private = "file")
compare_homes :: proc(a, b: Resolved_Home) -> int {
	if a.home_length != b.home_length do return 1 if a.home_length > b.home_length else -1
	if a.authority_length != b.authority_length do return 1 if a.authority_length > b.authority_length else -1
	return 0
}

@(private = "file")
find_home_formatter :: proc(s: ^Label_Service, resource: base.Uri) -> (best: Resolved_Home, found: bool) {
	for f in s.formatters {
		if f.home == "" || f.scheme != resource.scheme do continue
		if f.authority != "" && !base.glob_match(f.authority, resource.authority, base.Glob_Options{ignore_case = true}) do continue
		home := base.Uri{scheme = resource.scheme, authority = resource.authority, path = f.home}
		if !base.ext_uri_is_equal_or_parent(ext_uri(s), resource, home) do continue
		result := Resolved_Home{home = home, formatting = f.formatting, home_length = len(f.home), authority_length = len(f.authority)}
		order := compare_homes(result, best) if found else 1
		if order > 0 || order == 0 && f.priority do best, found = result, true
	}
	for h in s.home_formatters {
		wanted := h.formatter.home
		if wanted.scheme != resource.scheme || wanted.authority != "" && !base.resources_is_equal_authority(wanted.authority, resource.authority) do continue
		parameters: base.Js_Map(string, string)
		base.js_map_init(&parameters, context.temp_allocator)
		home := match_template(s, h, resource, &parameters) or_continue
		formatting := h.formatter.formatting(h.formatter.data, {resource, home, &parameters}) or_continue
		result := Resolved_Home{home, formatting, true, len(home.path), len(wanted.authority), true}
		order := compare_homes(result, best) if found else 1
		if order > 0 || order == 0 && !best.from_template do best, found = result, true
	}
	return
}

@(private = "file")
match_template :: proc(s: ^Label_Service, h: ^Home_Formatter, resource: base.Uri, parameters: ^base.Js_Map(string, string)) -> (home: base.Uri, ok: bool) {
	home = {scheme = resource.scheme, authority = resource.authority, path = h.formatter.home.path}
	if h.is_root do return home, true
	segments := strings.split(resource.path, "/", context.temp_allocator)
	if len(segments) < len(h.segments) do return {}, false
	for expected, i in h.segments {
		actual := segments[i]
		if name, is_parameter := template_parameter(expected); is_parameter {
			if actual == "." || actual == ".." do return {}, false
			base.js_map_set(parameters, name, actual)
			continue
		}
		a, b := home, home
		a.path = strings.concatenate({"/", actual}, context.temp_allocator)
		b.path = strings.concatenate({"/", expected}, context.temp_allocator)
		if !base.ext_uri_is_equal(ext_uri(s), a, b) do return {}, false
	}
	home.path = strings.join(segments[:len(h.segments)], "/", context.temp_allocator)
	return home, true
}

// The formatting that applies to a uri, not counting formatters with a home.
label_service_find_formatting :: proc(s: ^Label_Service, resource: base.Uri) -> (formatting: Resource_Label_Formatting, found: bool) {
	best: ^Resource_Label_Formatter
	for f in s.formatters {
		if f.home != "" || f.scheme != resource.scheme do continue
		if f.authority == "" {
			if best == nil || f.priority do best = f
			continue
		}
		if !base.glob_match(f.authority, resource.authority, base.Glob_Options{ignore_case = true}) do continue
		if best == nil || best.authority == "" || len(f.authority) > len(best.authority) || len(f.authority) == len(best.authority) && f.priority do best = f
	}
	if best == nil do return {}, false
	return best.formatting, true
}

// The folder that the labels of a resource are relative to. Owned by the caller.
label_service_get_uri_home :: proc(s: ^Label_Service, resource: base.Uri, allocator := context.allocator) -> Maybe(base.Uri) {
	home, found := find_home_formatter(s, resource)
	if !found do return nil
	return base.uri_clone(home.home, allocator)
}

// ---------------------------------------------------------------------------------------------------------------------
// Labels

label_service_get_uri_label :: proc(s: ^Label_Service, resource: base.Uri, options := Uri_Label_Options{}, allocator := context.allocator) -> string {
	scratch := context.temp_allocator
	if !options.no_prefix do if home, found := find_home_formatter(s, resource); found {
		separator := options.separator if options.separator != "" else home.formatting.separator
		with_casing := home.home
		with_casing.path = resource.path[:min(len(home.home.path), len(resource.path))]
		label := home.formatting.label if home.literal_label else format_uri(s, home.home, home.formatting)
		path := base.ext_uri_relative_path(ext_uri(s), with_casing, resource, scratch).? or_else ""
		if path == "" do return strings.clone(label, allocator)
		return strings.concatenate({label, separator, adjust_path_separators(s, path, separator)}, allocator)
	}
	formatting, found := label_service_find_formatting(s, resource)
	if found && options.separator != "" do formatting.separator = options.separator
	label := uri_label(s, resource, formatting, found, options)
	if !found && options.separator != "" do label = adjust_path_separators(s, label, options.separator)
	if options.append_workspace_suffix do label = append_workspace_suffix(s, label, resource)
	return strings.clone(label, allocator)
}

// All of the following return scratch memory.
@(private = "file")
uri_label :: proc(s: ^Label_Service, resource: base.Uri, formatting: Resource_Label_Formatting, has_formatting: bool, options: Uri_Label_Options) -> string {
	scratch := context.temp_allocator
	workspace: ^Workspace
	if w := s.services.workspace; w != nil && options.relative do workspace = w.get_workspace(w.data)
	if !has_formatting {
		if workspace != nil do if label, ok := get_relative_path_label(resource, workspace, s.os, options.no_prefix, scratch).?; ok do return label
		return get_path_label(resource, s.os, s.user_home if s.user_home.path != "" else nil, scratch)
	}
	if workspace != nil {
		folder := workspace_get_folder(workspace, resource)
		if folder == nil && len(workspace.folders) > 0 && resource.scheme != workspace.folders[0].uri.scheme && strings.has_prefix(resource.path, "/") {
			// The resource may have another scheme than the folders: try with theirs.
			moved := workspace.folders[0].uri
			moved.path = resource.path
			folder = workspace_get_folder(workspace, moved)
		}
		if folder != nil {
			folder_label := format_uri(s, folder.uri, formatting, options.no_prefix)
			label := format_uri(s, resource, formatting, options.no_prefix)
			overlap := 0
			for overlap < len(label) && overlap < len(folder_label) && label[overlap] == folder_label[overlap] do overlap += 1
			if overlap == len(label) || len(formatting.separator) == 1 && label[overlap] == formatting.separator[0] {
				label = label[min(1 + overlap, len(label)):]
			} else if overlap == len(folder_label) && folder.uri.path == "/" {
				label = label[overlap:]
			}
			return with_root_name(label, folder, len(workspace.folders), options.no_prefix, scratch)
		}
	}
	return format_uri(s, resource, formatting, options.no_prefix)
}

// Always shows the name of the root when there are several.
@(private = "file")
with_root_name :: proc(label: string, folder: ^Workspace_Folder, folder_count: int, no_prefix: bool, allocator := context.allocator) -> string {
	if folder_count <= 1 || no_prefix do return strings.clone(label, allocator)
	root := folder.name if folder.name != "" else base.resources_basename_or_authority(folder.uri)
	return strings.concatenate({root, " • ", label}, allocator) if label != "" else strings.clone(root, allocator)
}

label_service_get_uri_basename_label :: proc(s: ^Label_Service, resource: base.Uri, allocator := context.allocator) -> string {
	formatting, found := label_service_find_formatting(s, resource)
	label := uri_label(s, resource, formatting, found, {})
	windows := s.os == .Windows
	if found && formatting.separator != "" do windows = formatting.separator == "\\"
	return strings.clone(base.win32_basename(label) if windows else base.posix_basename(label), allocator)
}

@(private = "file")
adjust_path_separators :: proc(s: ^Label_Service, label, separator: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for c in transmute([]u8)label {
		// On Unix, a backslash is a valid character of a file name.
		if c == '/' || c == '\\' && s.os == .Windows do strings.write_string(&b, separator)
		else do strings.write_byte(&b, c)
	}
	return strings.to_string(b)
}

@(private = "file")
append_workspace_suffix :: proc(s: ^Label_Service, label: string, uri: base.Uri) -> string {
	formatting, _ := label_service_find_formatting(s, uri)
	if formatting.workspace_suffix == "" do return label
	return fmt.tprintf("%s [%s]", label, formatting.workspace_suffix)
}

@(private = "file")
format_uri :: proc(s: ^Label_Service, resource: base.Uri, formatting: Resource_Label_Formatting, no_tildify := false) -> string {
	b := strings.builder_make(context.temp_allocator)
	rest := formatting.label
	for {
		start := strings.index(rest, "${")
		if start < 0 do break
		strings.write_string(&b, rest[:start])
		rest = rest[start:]
		length := strings.index_byte(rest, '}')
		value, known := "", false
		if length > 0 do value, known = format_token(resource, formatting, rest[2:length])
		if known {
			strings.write_string(&b, value)
			rest = rest[length + 1:]
		} else {
			strings.write_string(&b, "${")
			rest = rest[2:]
		}
	}
	strings.write_string(&b, rest)
	label := strings.to_string(b)

	// \c:\something => C:\something
	if formatting.normalize_drive_letter && len(label) > 2 && label[2] == ':' {
		label = strings.concatenate({strings.to_upper(label[1:2], context.temp_allocator), label[2:]}, context.temp_allocator)
	}
	if formatting.tildify && !no_tildify && s.user_home.path != "" {
		label = tildify(label, base.uri_fs_path(s.user_home, context.temp_allocator), s.os, context.temp_allocator)
	}
	if formatting.authority_prefix != "" && resource.authority != "" {
		label = strings.concatenate({formatting.authority_prefix, label}, context.temp_allocator)
	}
	return adjust_path_separators(s, label, formatting.separator)
}

@(private = "file")
format_token :: proc(resource: base.Uri, formatting: Resource_Label_Formatting, token: string) -> (value: string, known: bool) {
	switch token {
	case "scheme": return resource.scheme, true
	case "authority": return resource.authority, true
	case "authoritySuffix":
		plus := strings.index_byte(resource.authority, '+')
		return resource.authority[plus + 1:], true
	case "path":
		path := resource.path
		if formatting.strip_path_segments > 0 {
			pos := 0
			for _ in 0 ..< formatting.strip_path_segments {
				if pos + 1 > len(path) do break
				next := strings.index_byte(path[pos + 1:], '/')
				if next < 0 do break
				pos += 1 + next
			}
			path = path[pos:]
		}
		if formatting.strip_path_starting_separator && formatting.separator != "" do path = strings.trim_prefix(path, formatting.separator)
		return path, true
	}
	if !strings.has_prefix(token, "query.") || len(token) == len("query.") do return "", false
	query := resource.query
	if len(query) < 2 || query[0] != '{' || query[len(query) - 1] != '}' do return "", true
	parsed := base.json_parse(query, allocator = context.temp_allocator)
	o, is_object := parsed.(^base.Js_Object)
	if !is_object do return "", true
	item := base.js_object_get(o, token[len("query."):])
	if text, is_text := item.(string); is_text do return text, true
	if base.js_value_is_falsy(item) do return "", true
	return base.js_value_stringify(item, allocator = context.temp_allocator), true
}

@(private = "file")
with_folder_location :: proc(s: ^Label_Service, folder: base.Uri, label: string, options: Workspace_Label_Options) -> string {
	if !options.with_location do return label
	location := label_service_get_folder_location_label(s, folder, context.temp_allocator)
	return fmt.tprintf("%s (%s)", label, location) if location != "" else label
}

@(private = "file")
single_folder_label :: proc(s: ^Label_Service, folder: base.Uri, options: Workspace_Label_Options, name := "") -> string {
	label: string
	if options.verbose == .Long {
		label = label_service_get_uri_label(s, folder, allocator = context.temp_allocator)
	} else {
		label = name if name != "" else base.resources_basename(folder)
		if label == "" do label = "/"
	}
	return label if options.verbose == .Short else append_workspace_suffix(s, label, folder)
}

@(private = "file")
workspace_file_label :: proc(s: ^Label_Service, file: base.Uri, options: Workspace_Label_Options) -> string {
	if s.untitled_workspaces_home.path != "" && is_untitled_workspace(file, s.untitled_workspaces_home) do return "Untitled (Workspace)"
	if is_temporary_workspace(file) do return "Workspace"
	name := strings.trim_suffix(base.resources_basename(file), WORKSPACE_SUFFIX)
	label: string
	switch options.verbose {
	case .Short: return name
	case .Long:
		folder := base.resources_dirname(file, context.temp_allocator)
		full := base.resources_join_path(folder, name, allocator = context.temp_allocator)
		label = fmt.tprintf("%s (Workspace)", label_service_get_uri_label(s, full, allocator = context.temp_allocator))
	case .Medium: label = fmt.tprintf("%s (Workspace)", name)
	}
	return append_workspace_suffix(s, label, file)
}

label_service_get_workspace_label :: proc {
	label_service_get_workspace_label_from_workspace,
	label_service_get_workspace_label_from_identifier,
	label_service_get_workspace_label_from_folder,
}

label_service_get_workspace_label_from_workspace :: proc(s: ^Label_Service, workspace: ^Workspace, options := Workspace_Label_Options{verbose = .Medium}, allocator := context.allocator) -> string {
	identifier := to_workspace_identifier(workspace)
	if is_empty_workspace_identifier(identifier) do return strings.clone(workspace.name, allocator)
	return label_service_get_workspace_label_from_identifier(s, identifier, options, allocator)
}

label_service_get_workspace_label_from_identifier :: proc(s: ^Label_Service, workspace: Workspace_Identifier, options := Workspace_Label_Options{verbose = .Medium}, allocator := context.allocator) -> string {
	if folder, ok := workspace.uri.?; ok do return label_service_get_workspace_label_from_folder(s, folder, options, allocator)
	if file, ok := workspace.config_path.?; ok do return strings.clone(workspace_file_label(s, file, options), allocator)
	return strings.clone("", allocator)
}

label_service_get_workspace_label_from_folder :: proc(s: ^Label_Service, folder: base.Uri, options := Workspace_Label_Options{verbose = .Medium}, allocator := context.allocator) -> string {
	return strings.clone(with_folder_location(s, folder, single_folder_label(s, folder, options), options), allocator)
}

// Where a folder is, e.g. the name of a worktree; "" when no decorator knows.
label_service_get_folder_location_label :: proc(s: ^Label_Service, folder: base.Uri, allocator := context.allocator) -> string {
	for d in s.decorators {
		label := d.decorator.get_folder_location_label(d.decorator.data, folder, allocator)
		if label != "" do return label
	}
	return ""
}

// The next three borrow from the formatter or the arguments.
label_service_get_separator :: proc(s: ^Label_Service, scheme: string, authority := "") -> string {
	formatting, _ := label_service_find_formatting(s, base.Uri{scheme = scheme, authority = authority})
	return formatting.separator if formatting.separator != "" else "/"
}

label_service_get_host_label :: proc(s: ^Label_Service, scheme: string, authority := "") -> string {
	formatting, _ := label_service_find_formatting(s, base.Uri{scheme = scheme, authority = authority})
	return formatting.workspace_suffix if formatting.workspace_suffix != "" else authority
}

label_service_get_host_tooltip :: proc(s: ^Label_Service, scheme: string, authority := "") -> string {
	formatting, _ := label_service_find_formatting(s, base.Uri{scheme = scheme, authority = authority})
	return formatting.workspace_tooltip
}

// ---------------------------------------------------------------------------------------------------------------------
// vs/base/common/labels.ts

// The path of a uri for people of the given system, with "~" for the home folder. Owned by the caller.
get_path_label :: proc(resource: base.Uri, os := base.OS, user_home: Maybe(base.Uri) = nil, allocator := context.allocator) -> string {
	scratch := context.temp_allocator
	path := base.uri_fs_path(resource, scratch)
	if os == .Windows && !base.IS_WINDOWS do path, _ = strings.replace_all(path, "/", "\\", scratch)
	else if os != .Windows && base.IS_WINDOWS do path, _ = strings.replace_all(path, "\\", "/", scratch)
	if home, ok := user_home.?; ok && os != .Windows {
		// The resource may be a home resource with another scheme.
		if resource.scheme != home.scheme && strings.has_prefix(resource.path, "/") && !strings.has_prefix(resource.path, "//") {
			moved := home
			moved.path = resource.path
			path = base.uri_fs_path(moved, scratch)
		}
		path = tildify(path, base.uri_fs_path(home, scratch), os, scratch)
	}
	path = base.normalize_drive_letter(path, os == .Windows, scratch)
	return base.win32_normalize(path, allocator) if os == .Windows else base.posix_normalize(path, allocator)
}

// nil when the resource is not in the workspace. Owned by the caller.
get_relative_path_label :: proc(resource: base.Uri, workspace: ^Workspace, os := base.OS, no_prefix := false, allocator := context.allocator) -> Maybe(string) {
	if len(workspace.folders) == 0 do return nil
	uris := base.EXT_URI if os == .Linux else base.EXT_URI_IGNORE_PATH_CASE
	moved := resource
	first := workspace.folders[0]
	if resource.scheme != first.uri.scheme && strings.has_prefix(resource.path, "/") && !strings.has_prefix(resource.path, "//") {
		moved = first.uri
		moved.path = resource.path
	}
	folder := workspace_get_folder(workspace, moved)
	if folder == nil do return nil
	label := ""
	if !base.ext_uri_is_equal(uris, folder.uri, moved) {
		label = base.ext_uri_relative_path(uris, folder.uri, moved, context.temp_allocator).? or_else ""
	}
	if label != "" do label = base.win32_normalize(label, context.temp_allocator) if os == .Windows else base.posix_normalize(label, context.temp_allocator)
	return with_root_name(label, folder, len(workspace.folders), no_prefix, allocator)
}

// Replaces the home folder at the start of a path with "~". Owned by the caller.
tildify :: proc(path, user_home: string, os := base.OS, allocator := context.allocator) -> string {
	if os == .Windows || path == "" || user_home == "" do return strings.clone(path, allocator)
	home := strings.concatenate({strings.trim_right(user_home, "/"), "/"}, context.temp_allocator)
	if os == .Linux ? strings.has_prefix(path, home) : base.starts_with_ignore_case(path, home) {
		return strings.concatenate({"~/", path[len(home):]}, allocator)
	}
	return strings.clone(path, allocator)
}

// Owned by the caller.
untildify :: proc(path, user_home: string, allocator := context.allocator) -> string {
	if strings.has_prefix(path, "~") && (len(path) == 1 || path[1] == '/' || path[1] == '\\') {
		return strings.concatenate({user_home, path[1:]}, allocator)
	}
	return strings.clone(path, allocator)
}
