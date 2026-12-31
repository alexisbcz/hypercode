// Ported from vscode/src/vs/editor/contrib/gotoError/browser/{markerNavigationService,markerSelectionStatus}.ts (MIT)
package editor_contrib

import "core:slice"
import "core:strings"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

// `marker` is borrowed until the list changes.
Marker_Coordinate :: struct {
	marker: ^platform.Marker,
	index:  int, // from 1
	total:  int,
}

Marker_List_Filter :: struct {
	resource: Maybe(base.Uri), // borrowed; the list makes a copy
	data:     rawptr,
	accepts:  proc(data: rawptr, uri: base.Uri) -> bool, // instead of `resource`; optional
}

// The problems to go through, sorted, with a position in them.
Marker_List :: struct {
	services:         ^platform.Services,
	filter:           Marker_List_Filter,
	compare_position: bool, // before the severity
	markers:          []platform.Marker, // owned
	next_index:       int, // -1: none
	listener:         base.Disposable,
	on_did_change:    base.Emitter(struct{}),
}

// Without a filter: the problems of all files.
marker_list_create :: proc(services: ^platform.Services, filter := Marker_List_Filter{}) -> ^Marker_List {
	l := p2_new(Marker_List)
	l.services, l.filter, l.next_index = services, filter, -1
	if resource, ok := filter.resource.?; ok do l.filter.resource = base.uri_clone(resource, p2_heap())
	if services.configuration != nil {
		l.compare_position = platform.configuration_service_get_string(services.configuration, "problems.sortOrder", "severity") == "position"
	}
	update_markers(l)
	l.listener = platform.marker_service_on_marker_changed(services.markers, l, proc(data: rawptr, resources: []base.Uri) {
		self := cast(^Marker_List)data
		if has_filter(self) {
			concerned := false
			for resource in resources do if accepts(self, resource) do concerned = true
			if !concerned do return
		}
		if update_markers(self) {
			self.next_index = -1
			base.fire(&self.on_did_change, struct{}{})
		}
	})
	return l
}

marker_list_destroy :: proc(l: ^Marker_List) {
	if l == nil do return
	base.dispose(&l.listener)
	base.emitter_destroy(&l.on_did_change)
	p2_markers_delete(l.markers)
	l.markers = nil
	if resource, ok := l.filter.resource.?; ok do base.uri_destroy(resource, p2_heap())
	p2_free_later(l)
}

@(private = "file")
has_filter :: proc(l: ^Marker_List) -> bool {return l.filter.accepts != nil || l.filter.resource != nil}

@(private = "file")
accepts :: proc(l: ^Marker_List, uri: base.Uri) -> bool {
	if l.filter.accepts != nil do return l.filter.accepts(l.filter.data, uri)
	resource, ok := l.filter.resource.?
	return !ok || uri_compare(resource, uri) == 0
}

@(private = "file")
uri_compare :: proc(a, b: base.Uri) -> int {
	if a == b do return 0
	return strings.compare(base.uri_to_string(a, allocator = context.temp_allocator), base.uri_to_string(b, allocator = context.temp_allocator))
}

@(private = "file")
update_markers :: proc(l: ^Marker_List) -> bool {
	options := platform.Marker_Read_Options{severities = int(platform.Marker_Severity.Error) | int(platform.Marker_Severity.Warning) | int(platform.Marker_Severity.Info)}
	if l.filter.accepts == nil do options.resource = l.filter.resource
	markers := make([dynamic]platform.Marker, context.temp_allocator)
	for marker in platform.marker_service_read(l.services.markers, options, context.temp_allocator) do if accepts(l, marker.resource) do append(&markers, marker)

	context.user_ptr = l
	slice.stable_sort_by(markers[:], proc(a, b: platform.Marker) -> bool {
		result := uri_compare(a.resource, b.resource)
		if result != 0 do return result < 0
		by_position := ec.range_compare_ranges_using_starts(p2_marker_range(a.data), p2_marker_range(b.data))
		by_severity := platform.marker_severity_compare(a.severity, b.severity)
		if (^Marker_List)(context.user_ptr).compare_position do return (by_position if by_position != 0 else by_severity) < 0
		return (by_severity if by_severity != 0 else by_position) < 0
	})

	if len(markers) == len(l.markers) {
		same := true
		for a, i in markers {
			b := l.markers[i]
			if uri_compare(a.resource, b.resource) != 0 || p2_marker_range(a.data) != p2_marker_range(b.data) || a.severity != b.severity || a.message != b.message {
				same = false
				break
			}
		}
		if same do return false
	}
	old := l.markers
	l.markers = p2_markers_clone(markers[:])
	p2_markers_delete(old)
	return true
}

// nil: all files
marker_list_matches :: proc(l: ^Marker_List, uri: Maybe(base.Uri)) -> bool {
	resource, ok := uri.?
	if !ok || !has_filter(l) do return !ok && !has_filter(l)
	return accepts(l, resource)
}

marker_list_get_selected :: proc(l: ^Marker_List) -> Maybe(Marker_Coordinate) {
	if l.next_index < 0 || l.next_index >= len(l.markers) do return nil
	return Marker_Coordinate{&l.markers[l.next_index], l.next_index + 1, len(l.markers)}
}

@(private = "file")
init_index :: proc(l: ^Marker_List, model: ^ec.Text_Model, position: ec.Position, forward: bool) {
	index := -1
	for marker, i in l.markers do if base.resources_is_equal(marker.resource, model.uri) {
		index = i
		break
	}
	if index < 0 {
		// Ignore the position because this will be a different file
		index = len(l.markers)
		for marker, i in l.markers do if uri_compare(marker.resource, model.uri) > 0 {
			index = i
			break
		}
		l.next_index = index if forward else (len(l.markers) + index - 1) % len(l.markers)
	} else {
		// Find the marker for the file
		found, went_past := false, false
		for i in index ..< len(l.markers) {
			marker := &l.markers[i]
			range := p2_marker_range(marker.data)
			if ec.range_is_empty(range) {
				if word, ok := ec.text_model_get_word_at_position(model, ec.range_get_start_position(range)); ok {
					range = {range.start_line_number, word.start_column, range.start_line_number, word.end_column}
				}
			}
			contains := ec.range_contains_position(range, position)
			if contains || ec.position_is_before_or_equal(position, ec.range_get_start_position(range)) {
				l.next_index = i
				found, went_past = true, !contains
				break
			}
			if uri_compare(marker.resource, model.uri) != 0 do break
		}
		if !found do l.next_index = 0 if forward else len(l.markers) - 1 // after the last change
		else if went_past && !forward do l.next_index -= 1 // we went past and have to go one back
	}
	if l.next_index < 0 do l.next_index = len(l.markers) - 1
}

marker_list_reset_index :: proc(l: ^Marker_List) {l.next_index = -1}

marker_list_move :: proc(l: ^Marker_List, forward: bool, model: ^ec.Text_Model, position: ec.Position) -> bool {
	if len(l.markers) == 0 do return false
	old := l.next_index
	switch {
	case old == -1: init_index(l, model, position, forward)
	case forward: l.next_index = (l.next_index + 1) % len(l.markers)
	case: l.next_index = (l.next_index - 1 + len(l.markers)) % len(l.markers)
	}
	return old != l.next_index
}

marker_list_find :: proc(l: ^Marker_List, uri: base.Uri, position: ec.Position) -> Maybe(Marker_Coordinate) {
	in_file := false
	for &marker, i in l.markers {
		if !in_file && uri_compare(marker.resource, uri) != 0 do continue
		in_file = true
		if ec.range_contains_position(p2_marker_range(marker.data), position) do return Marker_Coordinate{&marker, i + 1, len(l.markers)}
	}
	return nil
}

// ---- service ----

Marker_List_Provider :: struct {
	data:            rawptr,
	get_marker_list: proc(data: rawptr, services: ^platform.Services, resource: Maybe(base.Uri)) -> ^Marker_List, // for the caller; nil: ask the next one
}

@(private = "file")
Provider_Entry :: struct {
	using provider: Marker_List_Provider,
	id:             u64,
}

@(private = "file")
providers: [dynamic]Provider_Entry

@(private = "file")
last_provider_id: u64

// `IMarkerNavigationService.registerProvider`: decides which problems "Go to Next Problem" visits. The newest provider is asked first.
marker_navigation_register_provider :: proc(provider: Marker_List_Provider) -> base.Disposable {
	if providers.allocator.procedure == nil do providers.allocator = p2_heap()
	last_provider_id += 1
	inject_at(&providers, 0, Provider_Entry{provider, last_provider_id})
	return {id = last_provider_id, dispose = proc(_: rawptr, id: u64) {
		for entry, i in providers do if entry.id == id {
			ordered_remove(&providers, i)
			return
		}
	}}
}

// The caller destroys the list.
marker_navigation_get_marker_list :: proc(services: ^platform.Services, resource: Maybe(base.Uri)) -> ^Marker_List {
	for entry in providers do if list := entry.get_marker_list(entry.data, services, resource); list != nil do return list
	return marker_list_create(services, {resource = resource})
}

// ---- markerSelectionStatus ----

@(private = "file")
Marker_Selection_Status :: struct {
	editor:          ^eb.Code_Editor,
	has_diagnostics: platform.Context_Key,
	store:           base.Disposable_Store,
}

@(private = "file")
update_status :: proc(s: ^Marker_Selection_Status) {
	model := eb.code_editor_get_model(s.editor)
	selection, ok := eb.code_editor_get_selection(s.editor).?
	if model == nil || !ok {
		platform.context_key_reset(s.has_diagnostics)
		return
	}
	intersects := false
	markers := platform.marker_service_read(s.editor.services.markers, {
		resource   = model.uri,
		severities = int(platform.Marker_Severity.Error) | int(platform.Marker_Severity.Warning) | int(platform.Marker_Severity.Info),
	}, context.temp_allocator)
	for marker in markers do if ec.range_are_intersecting(p2_marker_range(marker.data), selection) {
		intersects = true
		break
	}
	platform.context_key_set(s.has_diagnostics, intersects)
}

@(private)
register_marker_selection_status :: proc() {
	eb.register_editor_contribution("editor.contrib.markerSelectionStatus", proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
		s := p2_new(Marker_Selection_Status)
		s.editor = editor
		s.has_diagnostics = platform.raw_context_key_bind_to(ec.EDITOR_CONTEXT_SELECTION_HAS_DIAGNOSTICS, editor.context_key_service)
		p2_listen(&s.store, &editor.on_did_change_cursor_selection, s, proc(data: rawptr, _: ec.Cursor_Selection_Changed_Event) {
			update_status(cast(^Marker_Selection_Status)data)
		})
		p2_listen(&s.store, &editor.on_did_change_model, s, proc(data: rawptr, _: ec.Model_Changed_Event) {update_status(cast(^Marker_Selection_Status)data)})
		base.store_add(&s.store, platform.marker_service_on_marker_changed(editor.services.markers, s, proc(data: rawptr, resources: []base.Uri) {
			self := cast(^Marker_Selection_Status)data
			model := eb.code_editor_get_model(self.editor)
			if model == nil do return
			for resource in resources do if base.resources_is_equal(resource, model.uri) {
				update_status(self)
				return
			}
		}))
		update_status(s)
		return {data = s, dispose = proc(data: rawptr) {
			self := cast(^Marker_Selection_Status)data
			platform.context_key_reset(self.has_diagnostics)
			base.store_destroy(&self.store)
			p2_free_later(self)
		}}
	}, .After_First_Render)
}
