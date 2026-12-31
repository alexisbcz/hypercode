// Ported from monaco-editor/monaco-lsp-client/src/adapters/languageFeatures/LspDiagnosticsFeature.ts (MIT)
// The diagnostics of one server as markers of the editor. Pushed and pulled ones, and those of several registrations, add up.
package editor_lsp

import "base:runtime"
import "core:fmt"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:lsp"
import "hc:platform"

// The last answer of one source for one file.
@(private = "file")
Diagnostic_Set :: struct {
	is_pull:     bool,
	identifier:  string,
	version:     Maybe(int),
	diagnostics: []lsp.Diagnostic, // the originals: the server gets them back, with `data`, for code actions
	arena:       runtime.Arena, // holds the fields above
}

@(private = "file")
File_Diagnostics :: struct {
	owner:      ^Client_Diagnostics, // nil when it is gone
	refs:       int, // 1 for the map, 1 for each running conversion
	uri:        base.Uri, // owned
	sets:       [dynamic]^Diagnostic_Set,
	generation: int, // only the newest conversion counts
}

Client_Diagnostics :: struct {
	features:     ^Features,
	files:        map[string]^File_Diagnostics, // by uri_key, owned
	subscription: base.Disposable,
}

@(private)
client_diagnostics_create :: proc(f: ^Features) -> ^Client_Diagnostics {
	d := new(Client_Diagnostics, heap())
	d.features = f
	d.files.allocator = heap()
	d.subscription = base.subscribe(&f.client.diagnostics.on_did_change_diagnostics, d, on_did_change_diagnostics)
	return d
}

// Removes the markers.
@(private)
client_diagnostics_destroy :: proc(d: ^Client_Diagnostics) {
	base.dispose(&d.subscription)
	for key, file in d.files {
		if len(file.sets) > 0 do platform.marker_service_change_one(d.features.services.markers, d.features.marker_owner, file.uri, nil)
		file.owner = nil
		file_diagnostics_release(file)
		delete(key, heap())
	}
	delete(d.files)
	free(d, heap())
}

@(private = "file")
file_diagnostics_release :: proc(file: ^File_Diagnostics) {
	file.refs -= 1
	if file.refs > 0 do return
	for set in file.sets do diagnostic_set_destroy(set)
	delete(file.sets)
	base.uri_destroy(file.uri, heap())
	free(file, heap())
}

@(private = "file")
diagnostic_set_destroy :: proc(set: ^Diagnostic_Set) {
	runtime.arena_destroy(&set.arena)
	free(set, heap())
}

@(private = "file")
on_did_change_diagnostics :: proc(data: rawptr, event: lsp.Diagnostics_Event) {
	d := cast(^Client_Diagnostics)data
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	uri, ok := parse_uri(event.uri, context.temp_allocator)
	if !ok do return
	key := uri_key(uri, context.temp_allocator)
	file := d.files[key]
	if file == nil {
		if len(event.diagnostics) == 0 do return
		file = new(File_Diagnostics, heap())
		file.owner, file.refs = d, 1
		file.uri = base.uri_clone(uri, heap())
		file.sets.allocator = heap()
		d.files[strings.clone(key, heap())] = file
	}
	for set, i in file.sets do if set.is_pull == event.is_pull && set.identifier == event.identifier {
		ordered_remove(&file.sets, i)
		diagnostic_set_destroy(set)
		break
	}
	if len(event.diagnostics) > 0 {
		set := new(Diagnostic_Set, heap())
		set.arena.backing_allocator = heap()
		allocator := runtime.arena_allocator(&set.arena)
		set.is_pull = event.is_pull
		set.identifier = strings.clone(event.identifier, allocator)
		set.version = event.version
		copies := make([dynamic]lsp.Diagnostic, 0, len(event.diagnostics), allocator)
		decoder := lsp.Decoder{allocator = allocator}
		for &diagnostic in event.diagnostics {
			copied: lsp.Diagnostic
			if lsp.diagnostic_from_js(&decoder, base.js_value_clone(lsp.diagnostic_to_js(&diagnostic, allocator), allocator), &copied) do append(&copies, copied)
		}
		set.diagnostics = copies[:]
		append(&file.sets, set)
	}
	update_markers(d, file)
}

@(private = "file")
Marker_Update :: struct {
	file:       ^File_Diagnostics,
	generation: int,
	markers:    ^base.Promise([]platform.Marker_Data),
}

@(private = "file")
update_markers :: proc(d: ^Client_Diagnostics, file: ^File_Diagnostics) {
	f := d.features
	file.generation += 1
	if len(file.sets) == 0 {
		platform.marker_service_change_one(f.services.markers, f.marker_owner, file.uri, nil)
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		key, _ := delete_key(&d.files, uri_key(file.uri, context.temp_allocator))
		delete(key, heap())
		file_diagnostics_release(file)
		return
	}
	// The conversion may have to read other files first.
	q := query_create(f.own, nil, nil)
	q.state = file
	u := new(Marker_Update, heap())
	u^ = {file, file.generation, query_convert(q, base.promise_resolved(struct{}{}), []platform.Marker_Data, proc(q: ^Query, _: struct{}) -> []platform.Marker_Data {
		changed := cast(^File_Diagnostics)q.state
		markers := make([dynamic]platform.Marker_Data, q.allocator)
		for set in changed.sets do for &diagnostic in set.diagnostics {
			marker := marker_from_diagnostic(q, changed.uri, &diagnostic, q.allocator)
			marker.model_version_id = set.version
			append(&markers, marker)
		}
		return markers[:]
	}, .Empty_If_Modified)}
	file.refs += 1
	finish :: proc(update: ^Marker_Update) {
		file_diagnostics_release(update.file)
		base.promise_release(update.markers)
		free(update, heap())
	}
	_ = base.promise_then(u.markers, u, proc(data: rawptr, markers: []platform.Marker_Data, err: base.Error) {
		update := cast(^Marker_Update)data
		if owner := update.file.owner; owner != nil && err == nil && update.generation == update.file.generation {
			platform.marker_service_change_one(owner.features.services.markers, owner.features.marker_owner, update.file.uri, markers)
		}
		finish(update)
	}, proc(data: rawptr) {finish(cast(^Marker_Update)data)})
}

// Allocated from `allocator`, an arena, and borrowed from the diagnostic.
@(private)
marker_from_diagnostic :: proc(q: ^Query, resource: base.Uri, diagnostic: ^lsp.Diagnostic, allocator: runtime.Allocator) -> (m: platform.Marker_Data) {
	range := query_range_in(q, resource, diagnostic.range)
	m.start_line_number, m.start_column = range.start_line_number, range.start_column
	m.end_line_number, m.end_column = range.end_line_number, range.end_column
	m.message = diagnostic.message
	m.source = diagnostic.source.? or_else ""
	switch diagnostic.severity.? or_else .Error {
	case .Error: m.severity = .Error
	case .Warning: m.severity = .Warning
	case .Information: m.severity = .Info
	case .Hint: m.severity = .Hint
	}
	switch code in diagnostic.code {
	case int: m.code.value = fmt.aprintf("%d", code, allocator = allocator)
	case string: m.code.value = code
	}
	if description, ok := diagnostic.code_description.?; ok && !lsp.is_command_uri(description.href) {
		if target, parsed := parse_uri(description.href, allocator); parsed do m.code.target = target
	}
	tags := make([dynamic]platform.Marker_Tag, allocator)
	for tag in diagnostic.tags.? or_else nil do switch tag {
	case .Unnecessary: append(&tags, platform.Marker_Tag.Unnecessary)
	case .Deprecated: append(&tags, platform.Marker_Tag.Deprecated)
	}
	m.tags = tags[:]
	related := make([dynamic]platform.Related_Information, allocator)
	for info in diagnostic.related_information.? or_else nil {
		location := location_from_lsp(q, info.location) or_continue
		append(&related, platform.Related_Information {
			resource = location.uri,
			message = info.message,
			start_line_number = location.range.start_line_number,
			start_column = location.range.start_column,
			end_line_number = location.range.end_line_number,
			end_column = location.range.end_column,
		})
	}
	m.related_information = related[:]
	return
}

// What the server said about a part of a file, touching ends included. Copied to `allocator`, but still borrowed inside.
@(private)
client_diagnostics_in_range :: proc(d: ^Client_Diagnostics, resource: base.Uri, range: lsp.Range, limit: int, allocator: runtime.Allocator) -> []lsp.Diagnostic {
	before :: proc(a, b: lsp.Position) -> bool {return a.line < b.line || a.line == b.line && a.character < b.character}
	result := make([dynamic]lsp.Diagnostic, allocator)
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator.data == context.temp_allocator.data)
	file := d.files[uri_key(resource, context.temp_allocator)]
	if file == nil do return nil
	for set in file.sets do for diagnostic in set.diagnostics {
		if before(diagnostic.range.end, range.start) || before(range.end, diagnostic.range.start) do continue
		if len(result) >= limit do return result[:]
		append(&result, diagnostic)
	}
	return result[:]
}
