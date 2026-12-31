// Ported from vscode/src/vs/platform/opener/common/opener.ts and vscode/src/vs/editor/browser/services/openerService.ts (MIT)
package platform

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:gfx"

DEFAULT_EXTERNAL_URI_OPENER_ID :: "default"
OPEN_LINKS_IN_MODAL_ON_MIDDLE_CLICK_SETTING :: "workbench.editor.openLinksInModalOnMiddleClick"

Open_Target :: union #no_nil {
	base.Uri,
	string, // kept as written
}

// false, true, or only these commands.
Allow_Commands :: union {
	bool,
	[]string,
}

// false, true, or the id of the preferred opener.
Allow_Contributed_Openers :: union {
	bool,
	string,
}

Open_Options :: struct {
	// Internal
	open_to_side:               bool,
	open_in_modal:              bool,
	editor_options:             ^Text_Editor_Options, // borrowed until the promise settles
	from_user_gesture:          bool,
	allow_commands:             Allow_Commands,

	// External
	open_external:              bool,
	allow_tunneling:            bool,
	allow_contributed_openers:  Allow_Contributed_Openers,
	from_workspace:             bool,
	skip_validation:            bool,
	source_window_id:           int,
}

// Resolves to whether it opened the target. All arguments are borrowed until the promise settles.
Opener :: struct {
	data: rawptr,
	open: proc(data: rawptr, target: Open_Target, options: Open_Options) -> ^base.Promise(bool),
}

External_Uri_Open_Context :: struct {
	source_uri:          base.Uri,
	source_href:         string,
	preferred_opener_id: string,
	open_beside:         bool, // upstream's viewColumn === ViewColumn.Beside
	open_in_modal:       bool,
	source_window_id:    int,
}

External_Opener :: struct {
	data:          rawptr,
	open_external: proc(data: rawptr, href: string, ctx: External_Uri_Open_Context) -> ^base.Promise(bool),
}

Open_Validator :: struct {
	data:        rawptr,
	should_open: proc(data: rawptr, target: Open_Target, options: Open_Options) -> ^base.Promise(bool),
}

// Owned by whoever gets it: resolved_external_uri_destroy.
Resolved_External_Uri :: struct {
	resolved: base.Uri, // allocated with the heap allocator
	handle:   base.Disposable, // e.g. closes a tunnel
}

resolved_external_uri_destroy :: proc(r: Resolved_External_Uri) {
	base.uri_destroy(r.resolved, heap())
	handle := r.handle
	base.dispose(&handle)
}

// Resolves to nil when it is not responsible. The uri must come from uri_clone(_, runtime.heap_allocator()).
External_Uri_Resolver :: struct {
	data:                 rawptr,
	resolve_external_uri: proc(data: rawptr, resource: base.Uri, options: Open_Options) -> ^base.Promise(Maybe(Resolved_External_Uri)),
}

// ---------------------------------------------------------------------------------------------------------------------

@(private)
Opener_Entry :: struct($T: typeid) {
	value: T,
	refs:  int, // the service, and every open request that may still ask it
	dead:  bool,
	list:  ^[dynamic]^Opener_Entry(T),
	life:  ^Life,
}

Opener_Service :: struct {
	services:                 ^Services,
	life:                     ^Life,
	openers:                  [dynamic]^Opener_Entry(Opener), // asked from last to first
	validators:               [dynamic]^Opener_Entry(Open_Validator),
	resolvers:                [dynamic]^Opener_Entry(External_Uri_Resolver),
	external_openers:         [dynamic]^Opener_Entry(External_Opener),
	default_external_opener:  External_Opener,
	editor_opener:            Opener,
	resolved_uri_targets:     base.Js_Map(string, base.Uri), // the original uri by scheme and authority of the resolved one
}

// Free with opener_service_destroy. Requests that are still running are rejected at their next step.
opener_service_create :: proc(services: ^Services) -> ^Opener_Service {
	s := new(Opener_Service, heap())
	s.services = services
	s.life = life_create()
	s.openers.allocator = heap()
	s.validators.allocator = heap()
	s.resolvers.allocator = heap()
	s.external_openers.allocator = heap()
	base.js_map_init(&s.resolved_uri_targets, heap())
	s.default_external_opener = {nil, proc(_: rawptr, href: string, _: External_Uri_Open_Context) -> ^base.Promise(bool) {
		return base.promise_resolved(gfx.shell_open_url(href))
	}}
	return s
}

opener_service_destroy :: proc(s: ^Opener_Service) {
	life_end(s.life)
	clear_entries(&s.openers)
	clear_entries(&s.validators)
	clear_entries(&s.resolvers)
	clear_entries(&s.external_openers)
	cursor: base.Js_Map_Cursor
	for key, uri in base.js_map_next(&s.resolved_uri_targets, &cursor) {
		base.uri_destroy(uri, heap())
		delete(key, heap())
	}
	base.js_map_destroy(&s.resolved_uri_targets)
	free(s, heap())
}

@(private = "file")
entry_release :: proc(e: ^Opener_Entry($T)) {
	e.refs -= 1
	if e.refs > 0 do return
	life_release(e.life)
	free(e, heap())
}

@(private = "file")
clear_entries :: proc(list: ^[dynamic]^Opener_Entry($T)) {
	for e in list {
		e.dead = true
		entry_release(e)
	}
	delete(list^)
	list^ = {}
}

@(private = "file")
register :: proc(s: ^Opener_Service, list: ^[dynamic]^Opener_Entry($T), value: T) -> base.Disposable {
	e := new(Opener_Entry(T), heap())
	e^ = {value = value, refs = 2, list = list, life = life_retain(s.life)}
	append(list, e)
	return base.to_disposable(e, proc(data: rawptr) {
		self := cast(^Opener_Entry(T))data
		if !self.dead {
			self.dead = true
			for other, i in self.list do if other == self {
				ordered_remove(self.list, i)
				break
			}
			entry_release(self)
		}
		entry_release(self)
	})
}

// Asked before all others that exist.
opener_service_register_opener :: proc(s: ^Opener_Service, opener: Opener) -> base.Disposable {
	return register(s, &s.openers, opener)
}

// Every validator must agree before something opens.
opener_service_register_validator :: proc(s: ^Opener_Service, validator: Open_Validator) -> base.Disposable {
	return register(s, &s.validators, validator)
}

opener_service_register_external_uri_resolver :: proc(s: ^Opener_Service, resolver: External_Uri_Resolver) -> base.Disposable {
	return register(s, &s.resolvers, resolver)
}

opener_service_register_external_opener :: proc(s: ^Opener_Service, opener: External_Opener) -> base.Disposable {
	return register(s, &s.external_openers, opener)
}

// By default the system opens the link.
opener_service_set_default_external_opener :: proc(s: ^Opener_Service, opener: External_Opener) {
	s.default_external_opener = opener
}

// The last resort: opens the target in an editor. Set by the layer that has editors; upstream's EditorOpener does
// extract_selection, resources_normalize_path for files, and openCodeEditor.
opener_service_set_editor_opener :: proc(s: ^Opener_Service, opener: Opener) {
	s.editor_opener = opener
}

// ---------------------------------------------------------------------------------------------------------------------
// Targets

@(private = "file")
target_clone :: proc(t: Open_Target) -> Open_Target {
	switch v in t {
	case base.Uri: return base.uri_clone(v, heap())
	case string: return clone(v)
	}
	return ""
}

@(private = "file")
target_destroy :: proc(t: Open_Target) {
	switch v in t {
	case base.Uri: base.uri_destroy(v, heap())
	case string: delete(v, heap())
	}
}

@(private = "file")
target_uri :: proc(t: Open_Target) -> base.Uri {
	switch v in t {
	case base.Uri: return base.uri_clone(v, heap())
	case string:
		uri, _ := base.uri_parse(v, allocator = heap())
		return uri
	}
	return {}
}

@(private = "file")
target_matches :: proc(t: Open_Target, schemes: ..string) -> bool {
	switch v in t {
	case base.Uri: return base.matches_some_scheme(v, ..schemes)
	case string: return base.matches_some_scheme(v, ..schemes)
	}
	return false
}

@(private = "file")
should_open_external :: proc(t: Open_Target, options: Open_Options) -> bool {
	return options.open_external || target_matches(t, base.SCHEMAS_MAILTO, base.SCHEMAS_HTTP, base.SCHEMAS_HTTPS, base.SCHEMAS_VSLS)
}

@(private = "file")
should_use_contributed :: proc(t: Open_Target, options: Open_Options) -> bool {
	switch v in options.allow_contributed_openers {
	case bool: if !v do return false
	case string: if v == "" || v == DEFAULT_EXTERNAL_URI_OPENER_ID do return false
	case nil: return false
	}
	return should_open_external(t, options)
}

@(private = "file")
HEX := "0123456789ABCDEF"

// encodeURI
@(private = "file")
encode_uri :: proc(s: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for c in transmute([]u8)s do switch c {
	case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', ';', ',', '/', '?', ':', '@', '&', '=', '+', '$', '-', '_', '.', '!', '~', '*', '\'', '(', ')', '#':
		strings.write_byte(&b, c)
	case:
		strings.write_byte(&b, '%')
		strings.write_byte(&b, HEX[c >> 4])
		strings.write_byte(&b, HEX[c & 15])
	}
	return strings.to_string(b)
}

// decodeURIComponent; ok is false for a broken escape.
@(private = "file")
decode_uri_component :: proc(s: string, allocator := context.allocator) -> (result: string, ok: bool) {
	digit :: proc(c: u8) -> (u8, bool) {
		switch c {
		case '0' ..= '9': return c - '0', true
		case 'a' ..= 'f': return c - 'a' + 10, true
		case 'A' ..= 'F': return c - 'A' + 10, true
		}
		return 0, false
	}
	b := strings.builder_make(allocator)
	for i := 0; i < len(s); i += 1 {
		if s[i] != '%' {
			strings.write_byte(&b, s[i])
			continue
		}
		if i + 2 >= len(s) do return "", false
		high := digit(s[i + 1]) or_return
		low := digit(s[i + 2]) or_return
		strings.write_byte(&b, high << 4 | low)
		i += 2
	}
	return strings.to_string(b), true
}

// The key of resolved_uri_targets.
@(private = "file")
origin_key :: proc(uri: base.Uri, allocator := context.temp_allocator) -> string {
	return base.uri_to_string(base.Uri{scheme = uri.scheme, authority = uri.authority}, allocator = allocator)
}

// ---------------------------------------------------------------------------------------------------------------------
// Resolving

@(private = "file")
Resolve_Run :: struct {
	service:  ^Opener_Service,
	life:     ^Life,
	resource: base.Uri,
	options:  Open_Options,
	list:     []^Opener_Entry(External_Uri_Resolver),
	next:     int,
	out:      ^base.Promise(Resolved_External_Uri),
}

// The first resolver that knows the uri wins. Rejects when there is none. A failing resolver counts as "not responsible".
opener_service_resolve_external_uri :: proc(s: ^Opener_Service, resource: base.Uri, options := Open_Options{}) -> ^base.Promise(Resolved_External_Uri) {
	r := new(Resolve_Run, heap())
	r^ = {
		service  = s,
		life     = life_retain(s.life),
		resource = base.uri_clone(resource, heap()),
		options  = options_clone(options),
		list     = retain_entries(s.resolvers[:]),
		out      = base.promise_create(Resolved_External_Uri, resolved_external_uri_destroy),
	}
	out := base.promise_retain(r.out)
	resolve_step(r)
	return out
}

@(private = "file")
retain_entries :: proc(list: []^Opener_Entry($T)) -> []^Opener_Entry(T) {
	for e in list do e.refs += 1
	return slice.clone(list, heap())
}

@(private = "file")
release_entries :: proc(list: []^Opener_Entry($T)) {
	for e in list do entry_release(e)
	delete(list, heap())
}

@(private = "file")
resolve_step :: proc(r: ^Resolve_Run) {
	for !r.life.dead && r.next < len(r.list) {
		e := r.list[r.next]
		r.next += 1
		if e.dead do continue
		p := e.value.resolve_external_uri(e.value.data, r.resource, r.options)
		defer base.promise_release(p)
		_ = base.promise_then(p, r, proc(data: rawptr, value: Maybe(Resolved_External_Uri), err: base.Error) {
			self := cast(^Resolve_Run)data
			result, resolved := value.?
			if err != nil || !resolved {
				resolve_step(self)
				return
			}
			if !self.life.dead {
				s := self.service
				key := origin_key(result.resolved)
				if !base.js_map_has(&s.resolved_uri_targets, key) {
					base.js_map_set(&s.resolved_uri_targets, clone(key), base.uri_clone(self.resource, heap()))
				}
			}
			base.promise_resolve(self.out, result)
			resolve_free(self)
		})
		return
	}
	text := base.uri_to_string(r.resource, allocator = context.temp_allocator)
	err := base.error_format(.Error, "Could not resolve external URI: %s", text)
	defer base.error_destroy(err)
	base.promise_reject(r.out, err)
	resolve_free(r)
}

@(private = "file")
resolve_free :: proc(r: ^Resolve_Run) {
	release_entries(r.list)
	base.uri_destroy(r.resource, heap())
	options_destroy(r.options)
	life_release(r.life)
	base.promise_release(r.out)
	free(r, heap())
}

// ---------------------------------------------------------------------------------------------------------------------
// Opening

@(private = "file")
options_clone :: proc(options: Open_Options) -> Open_Options {
	copy_ := options
	if ids, ok := options.allow_commands.([]string); ok {
		list := make([]string, len(ids), heap())
		for id, i in ids do list[i] = clone(id)
		copy_.allow_commands = list
	}
	if id, ok := options.allow_contributed_openers.(string); ok do copy_.allow_contributed_openers = clone(id)
	return copy_
}

@(private = "file")
options_destroy :: proc(options: Open_Options) {
	if ids, ok := options.allow_commands.([]string); ok {
		for id in ids do delete(id, heap())
		delete(ids, heap())
	}
	if id, ok := options.allow_contributed_openers.(string); ok do delete(id, heap())
}

@(private = "file")
Open_Phase :: enum u8 {
	Contributed, // external openers registered by others
	Validate,
	Openers,
	External, // the default external opener; its answer is final
	External_Handled, // the same, but the target counts as opened
}

@(private = "file")
Open_Run :: struct {
	service:           ^Opener_Service,
	life:              ^Life,
	target:            Open_Target,
	uri:               base.Uri, // the target, parsed
	options:           Open_Options,
	phase:             Open_Phase,
	next:              int,
	external:          []^Opener_Entry(External_Opener),
	validators:        []^Opener_Entry(Open_Validator),
	openers:           []^Opener_Entry(Opener),
	validation_target: Open_Target, // owned

	// upstream's IExternalUriOpenTarget
	has_external:      bool,
	source_href:       string,
	href:              string,
	validate_original: bool, // the target as given is what will be opened
	external_uri:      base.Uri,

	out:               ^base.Promise(bool),
}

// Opens links in the browser, "command:" links by running the command, and everything else in an editor. Resolves to whether
// the target was handled.
opener_service_open :: proc(s: ^Opener_Service, target: Open_Target, options := Open_Options{}) -> ^base.Promise(bool) {
	uri := target_uri(target)
	// Internal schemes are not openable and must instead be handled in event listeners.
	if uri.scheme == base.SCHEMAS_INTERNAL {
		base.uri_destroy(uri, heap())
		return base.promise_resolved(false)
	}
	r := new(Open_Run, heap())
	r^ = {
		service           = s,
		life              = life_retain(s.life),
		target            = target_clone(target),
		uri               = uri,
		options           = options_clone(options),
		validation_target = "",
		out               = base.promise_create(bool),
	}
	out := base.promise_retain(r.out)
	if should_use_contributed(target, options) {
		r.phase = .Contributed
		resolve_open_target(r)
	} else {
		start_validation(r)
	}
	return out
}

@(private = "file")
open_free :: proc(r: ^Open_Run) {
	release_entries(r.external)
	release_entries(r.validators)
	release_entries(r.openers)
	if text, is_text := r.validation_target.(string); !is_text || text != "" do target_destroy(r.validation_target)
	target_destroy(r.target)
	base.uri_destroy(r.uri, heap())
	base.uri_destroy(r.external_uri, heap())
	options_destroy(r.options)
	delete(r.source_href, heap())
	delete(r.href, heap())
	life_release(r.life)
	base.promise_release(r.out)
	free(r, heap())
}

@(private = "file")
open_finish :: proc(r: ^Open_Run, opened: bool) {
	base.promise_resolve(r.out, opened)
	open_free(r)
}

// Finds out what to pass to an external opener, then goes on with the phase.
@(private = "file")
resolve_open_target :: proc(r: ^Open_Run) {
	p := opener_service_resolve_external_uri(r.service, r.uri, r.options)
	defer base.promise_release(p)
	_ = base.promise_then(p, r, proc(data: rawptr, value: Resolved_External_Uri, err: base.Error) {
		self := cast(^Open_Run)data
		self.external_uri = base.uri_clone(value.resolved if err == nil else self.uri, heap())
		text, is_text := self.target.(string)
		same := base.uri_to_string(self.uri, allocator = context.temp_allocator) == base.uri_to_string(self.external_uri, allocator = context.temp_allocator)
		self.validate_original = is_text && same
		if self.validate_original do self.href = clone(text) // open the text as it is
		else do self.href = encode_uri(base.uri_to_string(self.external_uri, true, context.temp_allocator), heap())
		self.source_href = clone(text) if is_text else base.uri_to_string(self.uri, true, heap())
		self.has_external = true
		if self.life.dead {
			open_step(self)
			return
		}
		if self.phase == .Contributed do self.external = retain_entries(self.service.external_openers[:])
		open_step(self)
	})
}

@(private = "file")
start_validation :: proc(r: ^Open_Run) {
	r.phase = .Validate
	r.next = 0
	if !r.options.skip_validation {
		r.validators = retain_entries(r.service.validators[:])
		if r.has_external do r.validation_target = target_clone(r.target if r.validate_original else r.external_uri)
		else if original, ok := base.js_map_get(&r.service.resolved_uri_targets, origin_key(r.uri)); ok do r.validation_target = base.uri_clone(original, heap())
		else do r.validation_target = target_clone(r.target)
	}
	open_step(r)
}

@(private = "file")
open_context :: proc(r: ^Open_Run) -> External_Uri_Open_Context {
	return {source_uri = r.uri, source_href = r.source_href}
}

@(private = "file")
wait_for :: proc(r: ^Open_Run, p: ^base.Promise(bool)) {
	defer base.promise_release(p)
	_ = base.promise_then(p, r, proc(data: rawptr, value: bool, err: base.Error) {
		self := cast(^Open_Run)data
		if err != nil {
			base.promise_reject(self.out, err)
			open_free(self)
			return
		}
		switch self.phase {
		case .Validate:
			if !value {
				open_finish(self, false)
				return
			}
		case .External:
			open_finish(self, value)
			return
		case .External_Handled:
			open_finish(self, true)
			return
		case .Contributed, .Openers:
			if value {
				open_finish(self, true)
				return
			}
		}
		open_step(self)
	})
}

@(private = "file")
open_step :: proc(r: ^Open_Run) {
	if r.life.dead {
		base.promise_reject(r.out, base.cancellation_error())
		open_free(r)
		return
	}
	s := r.service
	switch r.phase {
	case .Contributed:
		for r.next < len(r.external) {
			e := r.external[r.next]
			r.next += 1
			if e.dead do continue
			ctx := open_context(r)
			ctx.preferred_opener_id, _ = r.options.allow_contributed_openers.(string)
			ctx.open_beside = r.options.open_to_side
			ctx.open_in_modal = r.options.open_in_modal
			ctx.source_window_id = r.options.source_window_id
			wait_for(r, e.value.open_external(e.value.data, r.href, ctx))
			return
		}
		start_validation(r)
	case .Validate:
		for r.next < len(r.validators) {
			e := r.validators[r.next]
			r.next += 1
			if e.dead do continue
			wait_for(r, e.value.should_open(e.value.data, r.validation_target, r.options))
			return
		}
		r.phase = .Openers
		r.openers = retain_entries(s.openers[:])
		r.next = len(r.openers)
		open_step(r)
	case .Openers:
		for r.next > 0 {
			r.next -= 1
			e := r.openers[r.next]
			if e.dead do continue
			wait_for(r, e.value.open(e.value.data, r.target, r.options))
			return
		}
		// The built-in ones: external links, commands, and editors for the rest.
		if r.has_external {
			r.phase = .External
			open_step(r)
		} else if should_open_external(r.target, r.options) {
			r.phase = .External_Handled
			resolve_open_target(r)
		} else if target_matches(r.target, base.SCHEMAS_COMMAND) {
			open_command(r)
		} else if s.editor_opener.open != nil {
			r.phase = .External // its answer is final
			wait_for(r, s.editor_opener.open(s.editor_opener.data, r.target, r.options))
		} else {
			open_finish(r, false)
		}
	case .External, .External_Handled:
		wait_for(r, s.default_external_opener.open_external(s.default_external_opener.data, r.href, open_context(r)))
	}
}

@(private = "file")
open_command :: proc(r: ^Open_Run) {
	// Commands that are not allowed are ignored silently. They still count as handled, so that no other opener gets them.
	switch allowed in r.options.allow_commands {
	case nil:
		open_finish(r, true)
		return
	case bool:
		if !allowed {
			open_finish(r, true)
			return
		}
	case []string:
		if !slice.contains(allowed, r.uri.path) {
			open_finish(r, true)
			return
		}
	}
	args: base.Js_Value
	parse :: proc(text: string) -> (value: base.Js_Value, ok: bool) {
		errors: [dynamic]base.Json_Parse_Error
		errors.allocator = context.temp_allocator
		parsed := base.json_parse(text, &errors, allocator = heap())
		if len(errors) == 0 do return parsed, true
		base.js_value_destroy(parsed, heap())
		return nil, false
	}
	parsed: bool
	if decoded, ok := decode_uri_component(r.uri.query, context.temp_allocator); ok do args, parsed = parse(decoded)
	if !parsed do args, parsed = parse(r.uri.query)
	defer base.js_value_destroy(args, heap())
	list := make([dynamic]any, context.temp_allocator)
	if array, is_array := args.(^base.Js_Array); is_array do for &item in array.items do append(&list, item)
	else if parsed do append(&list, args)

	p := command_service_execute_command(r.service.services.commands, r.uri.path, ..list[:])
	defer base.promise_release(p)
	_ = base.promise_then(p, r, proc(data: rawptr, _: base.Js_Value, err: base.Error) {
		self := cast(^Open_Run)data
		if err == nil {
			open_finish(self, true)
			return
		}
		base.promise_reject(self.out, err)
		open_free(self)
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Selections in fragments

// file:///some/file.js#73,84-83,52. Owned by the caller.
with_selection :: proc(uri: base.Uri, selection: Text_Editor_Selection, allocator := context.allocator) -> base.Uri {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%d,%d", selection.start_line_number, selection.start_column)
	if line, ok := selection.end_line_number.?; ok && line != 0 {
		fmt.sbprintf(&b, "-%d", line)
		if column, has_column := selection.end_column.?; has_column && column != 0 do fmt.sbprintf(&b, ",%d", column)
	}
	result := uri
	result.fragment = strings.to_string(b)
	return base.uri_clone(result, allocator)
}

// Reads `^L?(\d+)(?:,(\d+))?(-L?(\d+)(?:,(\d+))?)?` from the fragment:
//   #73   #L73   #73,84   #L73,84   #73-83   #L73-L83   #73,84-83,52   #L73,84-L83,52
// `rest` is the uri without the selection; it borrows from `uri`.
extract_selection :: proc(uri: base.Uri) -> (selection: Maybe(Text_Editor_Selection), rest: base.Uri) {
	number :: proc(s: string, pos: ^int) -> (value: int, ok: bool) {
		start := pos^
		for pos^ < len(s) && s[pos^] >= '0' && s[pos^] <= '9' {
			value = min(value * 10 + int(s[pos^] - '0'), 1 << 40)
			pos^ += 1
		}
		return value, pos^ > start
	}
	line_and_column :: proc(s: string, pos: ^int) -> (line, column: int, ok: bool) {
		if pos^ < len(s) && s[pos^] == 'L' do pos^ += 1
		line = number(s, pos) or_return
		column = 1
		if pos^ < len(s) && s[pos^] == ',' {
			after := pos^ + 1
			if value, found := number(s, &after); found {
				column = value
				pos^ = after
			}
		}
		return line, column, true
	}
	pos := 0
	line, column, ok := line_and_column(uri.fragment, &pos)
	if !ok do return nil, uri
	result := Text_Editor_Selection{start_line_number = line, start_column = column}
	if pos < len(uri.fragment) && uri.fragment[pos] == '-' {
		pos += 1
		if end_line, end_column, has_end := line_and_column(uri.fragment, &pos); has_end {
			result.end_line_number = end_line
			result.end_column = end_column
		}
	}
	rest = uri
	rest.fragment = ""
	return result, rest
}
