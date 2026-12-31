// Ported from vscode/src/vs/platform/markers/common/markerService.ts (MIT)
package platform

import "core:fmt"
import "core:strings"
import "hc:base"

// Resources of these schemes do not count in the statistics.
@(rodata)
MARKER_UNSUPPORTED_SCHEMAS := [?]string {
	base.SCHEMAS_IN_MEMORY,
	base.SCHEMAS_VSCODE_SOURCE_CONTROL,
	base.SCHEMAS_WALK_THROUGH,
	base.SCHEMAS_WALK_THROUGH_SNIPPET,
	base.SCHEMAS_VSCODE_CHAT_CODE_BLOCK,
	base.SCHEMAS_VSCODE_TERMINAL,
}

// The markers of one (owner, resource) pair. Owns everything.
@(private = "file")
Markers :: struct {
	owner:        string,
	resource:     base.Uri,
	markers:      []Marker, // owner and resource borrow from this struct
	is_truncated: bool,
}

@(private = "file")
Owner_Map :: base.Js_Map(string, ^Markers)

// Owned by Services. Marker columns are UTF-16 units like the text model's.
Marker_Service :: struct {
	on_marker_changed_emitter: base.Microtask_Emitter([]base.Uri),
	by_resource:               base.Resource_Map(^Owner_Map),
	by_owner:                  base.Js_Map(string, ^base.Resource_Map(^Markers)), // keys owned
	stats:                     Marker_Statistics,
	stats_by_resource:         base.Resource_Map(Marker_Statistics),
	stats_listener:            base.Disposable,
	filtered_resources:        base.Resource_Map(^[dynamic]string), // reasons are owned
	merged:                    []base.Uri, // the event being delivered
}

marker_service_create :: proc() -> ^Marker_Service {
	s := new(Marker_Service, heap())
	base.resource_map_init(&s.by_resource, allocator = heap())
	base.js_map_init(&s.by_owner, heap())
	base.resource_map_init(&s.stats_by_resource, allocator = heap())
	base.resource_map_init(&s.filtered_resources, allocator = heap())
	s.on_marker_changed_emitter.data = s
	s.on_marker_changed_emitter.merge = merge_changes
	s.stats_listener = marker_service_on_marker_changed(s, s, update_stats)
	return s
}

marker_service_destroy :: proc(s: ^Marker_Service) {
	base.dispose(&s.stats_listener)
	for event in s.on_marker_changed_emitter.queued_events do uris_free(event)
	base.microtask_emitter_destroy(&s.on_marker_changed_emitter)
	uris_free(s.merged)
	cursor: base.Js_Map_Cursor
	for owner, resources in base.js_map_next(&s.by_owner, &cursor) {
		inner: base.Js_Map_Cursor
		for _, markers in base.resource_map_next(resources, &inner) do markers_free(markers)
		base.resource_map_destroy(resources)
		free(resources, heap())
		delete(owner, heap())
	}
	base.js_map_destroy(&s.by_owner)
	cursor = {}
	for _, owners in base.resource_map_next(&s.by_resource, &cursor) {
		base.js_map_destroy(owners)
		free(owners, heap())
	}
	base.resource_map_destroy(&s.by_resource)
	cursor = {}
	for _, reasons in base.resource_map_next(&s.filtered_resources, &cursor) do reasons_free(reasons)
	base.resource_map_destroy(&s.filtered_resources)
	base.resource_map_destroy(&s.stats_by_resource)
	free(s, heap())
}

// The changed resources, once per task. The slice is borrowed for the call.
marker_service_on_marker_changed :: proc(s: ^Marker_Service, data: rawptr, call: proc(data: rawptr, resources: []base.Uri)) -> base.Disposable {
	return base.subscribe(&s.on_marker_changed_emitter.emitter, data, call)
}

@(private = "file")
uris_free :: proc(uris: []base.Uri) {
	for u in uris do base.uri_destroy(u, heap())
	delete(uris, heap())
}

@(private = "file")
reasons_free :: proc(reasons: ^[dynamic]string) {
	for r in reasons do delete(r, heap())
	delete(reasons^)
	free(reasons, heap())
}

@(private = "file")
fire_changed :: proc(s: ^Marker_Service, resources: ..base.Uri) {
	uris := make([]base.Uri, len(resources), heap())
	for r, i in resources do uris[i] = base.uri_clone(r, heap())
	base.microtask_emitter_fire(&s.on_marker_changed_emitter, uris)
}

@(private = "file")
merge_changes :: proc(data: rawptr, all: [][]base.Uri) -> []base.Uri {
	s := cast(^Marker_Service)data
	set: base.Resource_Set
	base.resource_set_init(&set, allocator = heap())
	defer base.resource_set_destroy(&set)
	for uris in all do for u in uris do base.resource_set_add(&set, u)
	merged := make([dynamic]base.Uri, 0, base.resource_set_len(&set), heap())
	cursor: base.Js_Map_Cursor
	for u in base.resource_set_next(&set, &cursor) do append(&merged, base.uri_clone(u, heap()))
	for uris in all do uris_free(uris)
	uris_free(s.merged)
	s.merged = merged[:]
	return s.merged
}

@(private = "file")
markers_free :: proc(m: ^Markers) {
	for marker in m.markers do marker_data_destroy(marker.data, heap())
	delete(m.markers, heap())
	delete(m.owner, heap())
	base.uri_destroy(m.resource, heap())
	free(m, heap())
}

@(private = "file")
data_get :: proc(s: ^Marker_Service, resource: base.Uri, owner: string) -> ^Markers {
	owners := base.resource_map_get(&s.by_resource, resource) or_else nil
	if owners == nil do return nil
	return base.js_map_get(owners, owner) or_else nil
}

@(private = "file")
data_delete :: proc(s: ^Marker_Service, resource: base.Uri, owner: string) -> bool {
	markers := data_get(s, resource, owner)
	if markers == nil do return false
	owners := base.resource_map_get(&s.by_resource, resource)
	base.js_map_delete(owners, owner)
	if base.js_map_len(owners) == 0 {
		base.resource_map_delete(&s.by_resource, resource)
		base.js_map_destroy(owners)
		free(owners, heap())
	}
	resources := base.js_map_get(&s.by_owner, owner) or_else nil
	assert(resources != nil, "illegal state")
	base.resource_map_delete(resources, resource)
	if base.resource_map_len(resources) == 0 {
		for &e in s.by_owner.entries do if e.live && e.key == owner {
			key := e.key
			base.js_map_delete(&s.by_owner, key)
			delete(key, heap())
			break
		}
		base.resource_map_destroy(resources)
		free(resources, heap())
	}
	markers_free(markers)
	return true
}

// Takes over the markers.
@(private = "file")
data_set :: proc(s: ^Marker_Service, markers: ^Markers) {
	old := data_get(s, markers.resource, markers.owner)
	owners := base.resource_map_get(&s.by_resource, markers.resource) or_else nil
	if owners == nil {
		owners = new(Owner_Map, heap())
		base.js_map_init(owners, heap())
		base.resource_map_set(&s.by_resource, markers.resource, owners)
	}
	resources := base.js_map_get(&s.by_owner, markers.owner) or_else nil
	if resources == nil {
		resources = new(base.Resource_Map(^Markers), heap())
		base.resource_map_init(resources, allocator = heap())
		base.js_map_set(&s.by_owner, strings.clone(markers.owner, heap()), resources)
	}
	// The key borrows from the value, so replace it too.
	if p := base.js_map_get_ptr(owners, markers.owner); p != nil {
		p^ = markers
		for &e in owners.entries do if e.live && e.value == markers do e.key = markers.owner
		if len(owners.index) > 0 {
			i := owners.index[markers.owner]
			delete_key(&owners.index, markers.owner)
			owners.index[markers.owner] = i
		}
	} else {
		base.js_map_set(owners, markers.owner, markers)
	}
	base.resource_map_set(resources, markers.resource, markers)
	if old != nil do markers_free(old)
}

// Copies and sanitises. False for a marker without message.
@(private = "file")
to_marker :: proc(m: ^Markers, data: Marker_Data) -> (marker: Marker, ok: bool) {
	if data.message == "" do return
	d := marker_data_clone(data, heap())
	d.start_line_number = d.start_line_number if d.start_line_number > 0 else 1
	d.start_column = d.start_column if d.start_column > 0 else 1
	d.end_line_number = d.end_line_number if d.end_line_number >= d.start_line_number else d.start_line_number
	d.end_column = d.end_column if d.end_column > 0 else d.start_column
	return {m.owner, m.resource, d, 0}, true
}

@(private = "file")
markers_create :: proc(owner: string, resource: base.Uri) -> ^Markers {
	m := new(Markers, heap())
	m.owner = strings.clone(owner, heap())
	m.resource = base.uri_clone(resource, heap())
	return m
}

@(private = "file")
update_stats :: proc(data: rawptr, resources: []base.Uri) {
	s := cast(^Marker_Service)data
	for resource in resources {
		if old, ok := base.resource_map_get(&s.stats_by_resource, resource); ok {
			s.stats.errors -= old.errors
			s.stats.warnings -= old.warnings
			s.stats.infos -= old.infos
			s.stats.unknowns -= old.unknowns
		}
		new_stats := resource_stats(s, resource)
		s.stats.errors += new_stats.errors
		s.stats.warnings += new_stats.warnings
		s.stats.infos += new_stats.infos
		s.stats.unknowns += new_stats.unknowns
		base.resource_map_set(&s.stats_by_resource, resource, new_stats)
	}
}

@(private = "file")
resource_stats :: proc(s: ^Marker_Service, resource: base.Uri) -> (result: Marker_Statistics) {
	for scheme in MARKER_UNSUPPORTED_SCHEMAS do if scheme == resource.scheme do return
	for m in marker_service_read(s, {resource = resource}, context.temp_allocator) do switch m.severity {
	case .Error: result.errors += 1
	case .Warning: result.warnings += 1
	case .Info: result.infos += 1
	case .Hint: result.unknowns += 1
	}
	return
}

marker_service_get_statistics :: proc(s: ^Marker_Service) -> Marker_Statistics {
	return s.stats
}

marker_service_is_source_truncated :: proc(s: ^Marker_Service, resource: base.Uri) -> bool {
	owners := base.resource_map_get(&s.by_resource, resource) or_else nil
	if owners == nil do return false
	cursor: base.Js_Map_Cursor
	for _, markers in base.js_map_next(owners, &cursor) do if markers.is_truncated do return true
	return false
}

marker_service_remove :: proc(s: ^Marker_Service, owner: string, resources: []base.Uri) {
	for resource in resources do marker_service_change_one(s, owner, resource, nil)
}

// Replaces the markers of an owner for a resource. The data is copied.
marker_service_change_one :: proc(s: ^Marker_Service, owner: string, resource: base.Uri, marker_data: []Marker_Data, is_truncated := false) {
	if len(marker_data) == 0 {
		if data_delete(s, resource, owner) do fire_changed(s, resource)
		return
	}
	markers := markers_create(owner, resource)
	list := make([dynamic]Marker, heap())
	for data in marker_data do if marker, ok := to_marker(markers, data); ok do append(&list, marker)
	@(static) serial: u64
	serial += 1
	for &marker in list do marker.serial = serial
	markers.markers = list[:]
	markers.is_truncated = is_truncated
	data_set(s, markers)
	fire_changed(s, resource)
}

@(private = "file")
Filter_Registration :: struct {
	service:  ^Marker_Service,
	resource: base.Uri,
	reason:   string,
}

// Hides the markers of a resource behind one info marker until the Disposable runs.
marker_service_install_resource_filter :: proc(s: ^Marker_Service, resource: base.Uri, reason: string) -> base.Disposable {
	reasons := base.resource_map_get(&s.filtered_resources, resource) or_else nil
	if reasons == nil {
		reasons = new([dynamic]string, heap())
		reasons.allocator = heap()
		base.resource_map_set(&s.filtered_resources, resource, reasons)
	}
	append(reasons, strings.clone(reason, heap()))
	fire_changed(s, resource)
	f := new(Filter_Registration, heap())
	f^ = {s, base.uri_clone(resource, heap()), strings.clone(reason, heap())}
	return base.to_disposable(f, proc(data: rawptr) {
		f := cast(^Filter_Registration)data
		defer {
			base.uri_destroy(f.resource, heap())
			delete(f.reason, heap())
			free(f, heap())
		}
		reasons := base.resource_map_get(&f.service.filtered_resources, f.resource) or_else nil
		if reasons == nil do return
		for r, i in reasons do if r == f.reason {
			delete(r, heap())
			ordered_remove(reasons, i)
			if len(reasons) == 0 {
				base.resource_map_delete(&f.service.filtered_resources, f.resource)
				reasons_free(reasons)
			}
			fire_changed(f.service, f.resource)
			return
		}
	})
}

// Replaces all markers of an owner. The data is copied.
marker_service_change_all :: proc(s: ^Marker_Service, owner: string, data: []Resource_Marker) {
	changes := make([dynamic]base.Uri, heap())

	// remove old markers
	if resources := base.js_map_get(&s.by_owner, owner) or_else nil; resources != nil {
		cursor: base.Js_Map_Cursor
		for _, markers in base.resource_map_next(resources, &cursor) {
			if len(markers.markers) > 0 do append(&changes, base.uri_clone(markers.resource, heap()))
		}
		for change in changes do data_delete(s, change, owner)
	}

	// add new markers, grouped by resource
	Group :: struct {
		markers: ^Markers,
		list:    [dynamic]Marker,
	}
	groups: base.Resource_Map(Group)
	base.resource_map_init(&groups, allocator = heap())
	defer base.resource_map_destroy(&groups)
	for item in data {
		if item.marker.message == "" do continue // filter bad markers
		group := base.resource_map_get_ptr(&groups, item.resource)
		if group == nil {
			base.resource_map_set(&groups, item.resource, Group{markers_create(owner, item.resource), make([dynamic]Marker, heap())})
			group = base.resource_map_get_ptr(&groups, item.resource)
			append(&changes, base.uri_clone(item.resource, heap()))
		}
		marker, _ := to_marker(group.markers, item.marker)
		append(&group.list, marker)
	}
	cursor: base.Js_Map_Cursor
	for _, group in base.resource_map_next(&groups, &cursor) {
		group.markers.markers = group.list[:]
		data_set(s, group.markers)
	}
	if len(changes) > 0 do base.microtask_emitter_fire(&s.on_marker_changed_emitter, changes[:])
	else do delete(changes)
}

@(private = "file")
create_filtered_marker :: proc(resource: base.Uri, reasons: []string, allocator := context.allocator) -> Marker {
	message: string
	if len(reasons) == 1 do message = fmt.aprintf("Problems are paused because: \"%s\"", reasons[0], allocator = allocator)
	else do message = fmt.aprintf("Problems are paused because: \"%s\" and %d more", reasons[0], len(reasons) - 1, allocator = allocator)
	return {
		owner    = "markersFilter",
		resource = resource,
		data     = {severity = .Info, message = message, start_line_number = 1, start_column = 1, end_line_number = 1, end_column = 1},
	}
}

@(private = "file")
accept :: proc(marker: Marker, severities: Maybe(int)) -> bool {
	mask, ok := severities.?
	return !ok || mask & int(marker.severity) == int(marker.severity)
}

// The slice is allocated; the markers borrow from the service until their owner changes them. Use the temp allocator, or
// clone: the message of a "markersFilter" marker comes from the allocator too.
marker_service_read :: proc(s: ^Marker_Service, filter: Marker_Read_Options = {}, allocator := context.allocator) -> []Marker {
	result := make([dynamic]Marker, allocator)
	take := filter.take if filter.take > 0 else -1
	filtered: base.Resource_Set
	base.resource_set_init(&filtered, allocator = heap())
	defer base.resource_set_destroy(&filtered)

	add :: proc(
		s: ^Marker_Service,
		filter: Marker_Read_Options,
		take: int,
		markers: ^Markers,
		filtered: ^base.Resource_Set,
		result: ^[dynamic]Marker,
		allocator := context.allocator,
	) {
		if base.resource_set_has(filtered, markers.resource) || take > 0 && len(result) == take do return
		if !filter.ignore_resource_filters && len(markers.markers) > 0 {
			reasons := base.resource_map_get(&s.filtered_resources, markers.resource) or_else nil
			if reasons != nil && len(reasons) > 0 {
				append(result, create_filtered_marker(markers.resource, reasons[:], allocator))
				base.resource_set_add(filtered, markers.resource)
				return
			}
		}
		for marker in markers.markers {
			if take > 0 && len(result) == take do break
			if accept(marker, filter.severities) do append(result, marker)
		}
	}

	resource, has_resource := filter.resource.?
	cursor: base.Js_Map_Cursor
	if has_resource && filter.owner != "" {
		// exactly one owner AND resource
		if !filter.ignore_resource_filters {
			reasons := base.resource_map_get(&s.filtered_resources, resource) or_else nil
			if reasons != nil && len(reasons) > 0 {
				append(&result, create_filtered_marker(resource, reasons[:], allocator))
				return result[:]
			}
		}
		if markers := data_get(s, resource, filter.owner); markers != nil do add(s, filter, take, markers, &filtered, &result, allocator)
	} else if has_resource {
		owners := base.resource_map_get(&s.by_resource, resource) or_else nil
		if owners != nil do for _, markers in base.js_map_next(owners, &cursor) do add(s, filter, take, markers, &filtered, &result, allocator)
	} else {
		for owner, resources in base.js_map_next(&s.by_owner, &cursor) {
			if filter.owner != "" && filter.owner != owner do continue
			inner: base.Js_Map_Cursor
			for _, markers in base.resource_map_next(resources, &inner) do add(s, filter, take, markers, &filtered, &result, allocator)
		}
	}
	return result[:]
}
