// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/common/{debugSource,debugContentProvider}.ts (MIT).
// Sources of an adapter: files, or text that only the adapter has, which opens as a read-only document "debug:...".
package wb_debug

import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "hc:base"
import "hc:dap"
import ec "hc:editor_common"
import "hc:platform"
import wb "hc:workbench"

@(private)
SCHEME :: "debug"

@(private = "file")
looks_like_uri :: proc(path: string) -> bool {
	colon := strings.index_byte(path, ':')
	if colon < 2 do return false
	for c, i in transmute([]u8)path[:colon] {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z':
		case '0' ..= '9', '+', '-', '.': if i == 0 do return false
		case: return false
		}
	}
	return true
}

// The document of a source, in the temp allocator.
@(private)
source_uri :: proc(raw: dap.Source, session_id: string) -> base.Uri {
	a := context.temp_allocator
	path := raw.path if raw.path != "" else raw.name
	reference := maybe_int(raw.source_reference)
	virtual :: proc(path, query: string) -> base.Uri {
		p := strings.trim_left(path, "/")
		return base.Uri{scheme = SCHEME, path = strings.concatenate({"/" if strings.has_prefix(path, "/") else "", p}, context.temp_allocator), query = query}
	}
	if reference > 0 do return virtual(path, fmt.tprintf("session=%s&ref=%d", session_id, reference))
	if strings.has_prefix(path, "/") {
		if uri, ok := base.uri_file(base.posix_normalize(path, a), a); ok do return uri
	} else if looks_like_uri(path) {
		// Only documents that this window can show. A command: or untitled: address from an adapter stays a text
		if uri, ok := base.uri_parse(path, allocator = a); ok && (uri.scheme == "file" || uri.scheme == SCHEME) do return uri
	}
	return virtual(path if path != "" else "unknown", fmt.tprintf("session=%s", session_id))
}

// The source with that document, made on first sight. Lives as long as the session.
@(private)
session_source :: proc(s: ^Session, raw: dap.Source) -> ^Source {
	uri := source_uri(raw, s.id)
	key := uri_key(uri)
	if known, ok := s.sources[key]; ok {
		known.hint = raw.presentation_hint.? or_else .Normal
		if known.raw.adapter_data == nil && raw.adapter_data != nil do known.raw.adapter_data = base.js_value_clone(raw.adapter_data, runtime.arena_allocator(&known.arena))
		return known
	}
	out := wb.sh_new(Source)
	out.arena.backing_allocator = heap()
	out.key = wb.sh_clone(key)
	out.uri = base.uri_clone(uri, heap())
	out.raw = dap.clone_source(raw, runtime.arena_allocator(&out.arena))
	out.available = true
	out.hint = raw.presentation_hint.? or_else .Normal
	s.sources[out.key] = out
	return out
}

@(private)
source_destroy :: proc(s: ^Source) {
	base.uri_destroy(s.uri, heap())
	wb.sh_drop(s.key)
	runtime.arena_destroy(&s.arena)
	free(s, heap())
}

// What to call a document in a request, also when the adapter never named it.
@(private)
raw_source :: proc(s: ^Session, key: string) -> dap.Source {
	if known, ok := s.sources[key]; ok do return known.raw
	uri := base.uri_parse(key, allocator = context.temp_allocator)
	out := dap.Source{name = base_name(uri)}
	switch uri.scheme {
	case "file": out.path = base.uri_fs_path(uri, context.temp_allocator)
	case SCHEME:
		out.path = uri.path
		if _, reference := document_owner(uri); reference > 0 do out.source_reference = reference
	case: out.path = key
	}
	return out
}

@(private = "file")
document_owner :: proc(uri: base.Uri) -> (session_id: string, reference: int) {
	query := uri.query
	for part in strings.split_iterator(&query, "&") {
		if strings.has_prefix(part, "session=") do session_id = part[len("session="):]
		if strings.has_prefix(part, "ref=") do reference = strconv.parse_int(part[len("ref="):], 10) or_else 0
	}
	return
}

@(private)
sources_register :: proc(d: ^Debug) {
	files := wb.editors_of(d.w).files
	if files == nil do return
	base.store_add(&d.store, wb.text_files_register_content_provider(files, SCHEME, {to_data(d.handle), provide_source}))
}

@(private = "file")
provide_source :: proc(data: rawptr, w: ^wb.Workbench, resource: base.Uri) -> ^base.Promise(string16) {
	d := debug_of(w)
	if d == nil do return base.promise_rejected(string16, base.error_create("Unable to resolve the resource without a debug session"))
	id, reference := document_owner(resource)
	s := session_by_id(d, id)
	if s == nil do s = focused_session(d)
	if s == nil do return base.promise_rejected(string16, base.error_create("Unable to resolve the resource without a debug session"))
	Wait :: struct {
		out:  ^base.Promise(string16),
		path: string,
	}
	wait := wb.sh_new(Wait)
	wait.out = base.promise_create(string16, proc(text: string16) {delete(text, heap())})
	wait.path = wb.sh_clone(resource.path)
	out := base.promise_retain(wait.out)
	arguments := dap.Source_Arguments{source = raw_source(s, uri_key(resource)), source_reference = reference}
	ask(s, dap.SOURCE, arguments, wait, proc(data: rawptr, body: ^dap.Source_Response_Body, err: base.Error) {
		wait := (^Wait)(data)
		text := body.content if err == nil else fmt.tprintf("Could not load source '%s': %s.", wait.path, base.get_error_message(err))
		base.promise_resolve(wait.out, base.string_to_utf16(text, heap()))
		base.promise_release(wait.out)
		wb.sh_drop(wait.path)
		free(wait, heap())
	})
	return out
}

// Opens a source at a place, in the middle of the editor when it is not on the screen yet.
@(private)
open_source :: proc(d: ^Debug, source: ^Source, range: Maybe(ec.Range), how := Reveal{}) {
	if source == nil || !source.available || d.w.editors.open == nil do return
	untyped := platform.Untyped_Editor_Input{resource = source.uri}
	untyped.options.preserve_focus = how.preserve_focus
	untyped.options.pinned = how.pinned
	untyped.options.reveal_if_opened = true
	untyped.options.selection_reveal_type = .Center_If_Outside_Viewport
	if r, ok := range.?; ok {
		at := r
		at.start_line_number, at.start_column = max(at.start_line_number, 1), max(at.start_column, 1)
		untyped.options.selection = platform.Text_Editor_Selection{start_line_number = at.start_line_number, start_column = at.start_column}
	}
	p := d.w.editors.open(d.w.editors.data, untyped, .Side_Group if how.to_side else .Active_Group)
	defer base.promise_release(p)
	_ = base.promise_then(p, to_data(d.handle), proc(data: rawptr, _: ^wb.Editor_Pane, err: base.Error) {
		if d := get_debug(to_handle(data)); d != nil && err != nil do wb.sh_report(d.w, err)
	})
}

// Shows where a stack frame is: its source, or its instructions when that is what the user looks at or all there is.
@(private)
open_frame :: proc(d: ^Debug, f: ^Frame, how := Reveal{}) {
	t := f.thread
	reason := t.details.reason
	at_instruction := !how.preserve_focus && (reason == "instruction breakpoint" || (reason == "step" && t.last_granularity == .Instruction))
	if f.instruction != "" && (at_instruction || disassembly_is_active(d) || (!frame_source_available(f) && t.session.caps.supports_disassemble_request)) {
		disassembly_open(d, how.preserve_focus)
		return
	}
	open_source(d, f.source, f.range, how)
}
