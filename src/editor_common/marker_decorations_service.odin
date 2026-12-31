// Ported from vscode/src/vs/editor/common/services/markerDecorationsService.ts and markerDecorations.ts (MIT)
package editor_common

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"

import "hc:base"
import "hc:platform"

@(private = "file")
MAX_MARKER_DECORATIONS_LIMIT :: 5000

Marker_Limit :: struct {
	is_markers_source_truncated: bool, // who made the markers left some out
	is_markers_truncated:        int, // if there are more markers than decorations: how many decorations; else 0
}

Live_Marker :: struct {
	range:  Range, // where it is now
	marker: ^platform.Marker, // borrowed until the markers of the document change
}

@(private = "file")
Suppression :: struct {
	id:    u64,
	range: Range,
}

@(private = "file")
Marker_Decoration :: struct {
	marker: platform.Marker, // a copy, as those of the marker service go away before the decorations are updated
	key:    string, // the content of the marker, to find out what changed
	id:     string, // of the decoration, owned
}

@(private = "file")
Marker_Decorations :: struct {
	model:   ^Text_Model,
	markers: [dynamic]^Marker_Decoration,
	limit:   Marker_Limit,
}

// Shows the markers (problems) of every open document as decorations.
Marker_Decorations_Service :: struct {
	models:                     ^Model_Service,
	markers:                    ^platform.Marker_Service,
	on_did_change_marker:       base.Emitter(^Text_Model),
	on_did_change_marker_limit: base.Emitter(^Text_Model),
	// The rest is private.
	decorations:                map[^Text_Model]rawptr, // ^Marker_Decorations
	suppressed_ranges:          base.Resource_Map(rawptr), // ^[dynamic]Suppression
	last_id:                    u64,
	listeners:                  [3]base.Disposable,
	allocator:                  runtime.Allocator,
}

marker_decorations_service_create :: proc(models: ^Model_Service, markers: ^platform.Marker_Service, allocator := context.allocator) -> ^Marker_Decorations_Service {
	s := new(Marker_Decorations_Service, allocator)
	s.models, s.markers, s.allocator = models, markers, allocator
	s.decorations.allocator = allocator
	base.resource_map_init(&s.suppressed_ranges, allocator = allocator)
	for model in model_service_get_models(models, context.temp_allocator) do on_model_added(s, model)
	s.listeners = {
		base.subscribe(&models.on_model_added, s, on_model_added),
		base.subscribe(&models.on_model_removed, s, on_model_removed),
		platform.marker_service_on_marker_changed(markers, s, on_markers_changed),
	}
	return s
}

// Before the model service.
marker_decorations_service_destroy :: proc(s: ^Marker_Decorations_Service) {
	if s == nil do return
	for &listener in s.listeners do base.dispose(&listener)
	for _, d in s.decorations do marker_decorations_destroy(s, cast(^Marker_Decorations)d)
	delete(s.decorations)
	cursor: base.Js_Map_Cursor
	for _, ranges in base.resource_map_next(&s.suppressed_ranges, &cursor) do suppressions_destroy(s, ranges)
	base.resource_map_destroy(&s.suppressed_ranges)
	base.emitter_destroy(&s.on_did_change_marker)
	base.emitter_destroy(&s.on_did_change_marker_limit)
	free(s, s.allocator)
}

@(private = "file")
suppressions_destroy :: proc(s: ^Marker_Decorations_Service, ranges: rawptr) {
	list := cast(^[dynamic]Suppression)ranges
	delete(list^)
	free(list, s.allocator)
}

@(private = "file")
decorations_of :: proc(s: ^Marker_Decorations_Service, uri: base.Uri) -> ^Marker_Decorations {
	model := model_service_get_model(s.models, uri)
	return cast(^Marker_Decorations)s.decorations[model] if model != nil else nil
}

// The marker that a decoration stands for, nil if none. Borrowed until the markers of the document change.
marker_decorations_service_get_marker :: proc(s: ^Marker_Decorations_Service, uri: base.Uri, decoration: Model_Decoration) -> ^platform.Marker {
	d := decorations_of(s, uri)
	if d == nil do return nil
	for m in d.markers do if m.id == decoration.id do return &m.marker
	return nil
}

// The slice is owned by the caller.
marker_decorations_service_get_live_markers :: proc(s: ^Marker_Decorations_Service, uri: base.Uri, allocator := context.allocator) -> []Live_Marker {
	d := decorations_of(s, uri)
	if d == nil do return nil
	out := make([dynamic]Live_Marker, 0, len(d.markers), allocator)
	for m in d.markers do if range, ok := text_model_get_decoration_range(d.model, m.id); ok do append(&out, Live_Marker{range, &m.marker})
	return out[:]
}

marker_decorations_service_get_marker_limits :: proc(s: ^Marker_Decorations_Service, uri: base.Uri) -> (limit: Marker_Limit, ok: bool) #optional_ok {
	d := decorations_of(s, uri)
	if d == nil do return
	return d.limit, true
}

// Hides the markers that touch the range until the result is disposed. The range does not follow edits.
marker_decorations_service_add_marker_suppression :: proc(s: ^Marker_Decorations_Service, uri: base.Uri, range: Range) -> base.Disposable {
	ranges := cast(^[dynamic]Suppression)(base.resource_map_get(&s.suppressed_ranges, uri) or_else nil)
	if ranges == nil {
		ranges = new([dynamic]Suppression, s.allocator)
		ranges.allocator = s.allocator
		base.resource_map_set(&s.suppressed_ranges, uri, rawptr(ranges))
	}
	s.last_id += 1
	append(ranges, Suppression{s.last_id, range})
	on_markers_changed(s, {uri})
	return {data = s, id = s.last_id, dispose = proc(data: rawptr, id: u64) {
		s := cast(^Marker_Decorations_Service)data
		cursor: base.Js_Map_Cursor
		for uri, list in base.resource_map_next(&s.suppressed_ranges, &cursor) {
			ranges := cast(^[dynamic]Suppression)list
			for item, i in ranges do if item.id == id {
				ordered_remove(ranges, i)
				resource := base.uri_clone(uri, context.temp_allocator)
				if len(ranges) == 0 {
					base.resource_map_delete(&s.suppressed_ranges, resource)
					suppressions_destroy(s, ranges)
				}
				on_markers_changed(s, {resource})
				return
			}
		}
	}}
}

@(private = "file")
on_markers_changed :: proc(data: rawptr, resources: []base.Uri) {
	s := cast(^Marker_Decorations_Service)data
	for resource in resources do if d := decorations_of(s, resource); d != nil do update_decorations(s, d)
}

@(private = "file")
on_model_added :: proc(data: rawptr, model: ^Text_Model) {
	s := cast(^Marker_Decorations_Service)data
	d := new(Marker_Decorations, s.allocator)
	d.model = model
	d.markers.allocator = s.allocator
	s.decorations[model] = d
	update_decorations(s, d)
}

@(private = "file")
on_model_removed :: proc(data: rawptr, model: ^Text_Model) {
	s := cast(^Marker_Decorations_Service)data
	if d := cast(^Marker_Decorations)s.decorations[model]; d != nil {
		delete_key(&s.decorations, model)
		marker_decorations_destroy(s, d)
	}
	// clean up markers for internal, transient models
	switch model.uri.scheme {
	case "inmemory", "private", "vscode":
		owners := make([dynamic]string, context.temp_allocator)
		for marker in platform.marker_service_read(s.markers, {resource = model.uri}, context.temp_allocator) {
			if !slice.contains(owners[:], marker.owner) do append(&owners, strings.clone(marker.owner, context.temp_allocator))
		}
		for owner in owners do platform.marker_service_remove(s.markers, owner, {model.uri})
	}
}

@(private = "file")
update_decorations :: proc(s: ^Marker_Decorations_Service, d: ^Marker_Decorations) {
	uri := d.model.uri
	markers := platform.marker_service_read(s.markers, {resource = uri, take = MAX_MARKER_DECORATIONS_LIMIT + 1}, context.temp_allocator)
	limit := Marker_Limit{is_markers_source_truncated = platform.marker_service_is_source_truncated(s.markers, uri)}
	if len(markers) > MAX_MARKER_DECORATIONS_LIMIT {
		markers = markers[:MAX_MARKER_DECORATIONS_LIMIT]
		limit.is_markers_truncated = MAX_MARKER_DECORATIONS_LIMIT
	}
	// filter markers from suppressed ranges
	if ranges := cast(^[dynamic]Suppression)(base.resource_map_get(&s.suppressed_ranges, uri) or_else nil); ranges != nil {
		kept := make([dynamic]platform.Marker, 0, len(markers), context.temp_allocator)
		outer: for marker in markers {
			for r in ranges do if range_are_intersecting_or_touching(r.range, marker_range(marker)) do continue outer
			append(&kept, marker)
		}
		markers = kept[:]
	}
	if marker_decorations_update(s, d, markers) do base.fire(&s.on_did_change_marker, d.model)
	if d.limit != limit {
		d.limit = limit
		base.fire(&s.on_did_change_marker_limit, d.model)
	}
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
marker_range :: proc(m: platform.Marker) -> Range {
	return range_create(m.start_line_number, m.start_column, m.end_line_number, m.end_column)
}

@(private = "file")
marker_decorations_destroy :: proc(s: ^Marker_Decorations_Service, d: ^Marker_Decorations) {
	ids := make([]string, len(d.markers), context.temp_allocator)
	for m, i in d.markers do ids[i] = m.id
	delete(text_model_delta_decorations(d.model, ids, nil, 0, s.allocator), s.allocator)
	for m in d.markers do marker_decoration_destroy(m, s.allocator)
	delete(d.markers)
	free(d, s.allocator)
}

@(private = "file")
marker_decoration_destroy :: proc(m: ^Marker_Decoration, allocator: runtime.Allocator) {
	platform.marker_data_destroy(m.marker.data, allocator)
	delete(m.marker.owner, allocator)
	base.uri_destroy(m.marker.resource, allocator)
	delete(m.key, allocator)
	delete(m.id, allocator)
	free(m, allocator)
}

// Everything that a marker consists of.
@(private = "file")
marker_key :: proc(m: platform.Marker, allocator: runtime.Allocator) -> string {
	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, "%q %d %d:%d-%d:%d %q %q %q %q", m.owner, int(m.severity), m.start_line_number, m.start_column, m.end_line_number, m.end_column, m.message, m.source, m.code.value, m.origin)
	if target, ok := m.code.target.?; ok do fmt.sbprintf(&b, " %q", base.uri_to_string(target, allocator = context.temp_allocator))
	if version, ok := m.model_version_id.?; ok do fmt.sbprintf(&b, " v%d", version)
	for tag in m.tags do fmt.sbprintf(&b, " t%d", int(tag))
	for r in m.related_information {
		fmt.sbprintf(&b, " r%q %q %d:%d-%d:%d", base.uri_to_string(r.resource, allocator = context.temp_allocator), r.message, r.start_line_number, r.start_column, r.end_line_number, r.end_column)
	}
	return strings.to_string(b)
}

// Upstream compares references of markers, so markers that were set again are new ones and their decorations go back to the reported
// place. This compares their content: a decoration stays if its marker is still the same and edits have not moved it since.
@(private = "file")
marker_decorations_update :: proc(s: ^Marker_Decorations_Service, d: ^Marker_Decorations, markers: []platform.Marker) -> bool {
	// how many decorations there are to be of each content
	wanted := make(map[string]int, context.temp_allocator)
	serials := make(map[string]u64, context.temp_allocator)
	keys := make([]string, len(markers), context.temp_allocator)
	for m, i in markers {
		keys[i] = marker_key(m, context.temp_allocator)
		wanted[keys[i]] += 1
		serials[keys[i]] = m.serial
	}
	present := make(map[string]int, context.temp_allocator)
	removed := make([dynamic]^Marker_Decoration, context.temp_allocator)
	kept := 0
	for m in d.markers {
		if key, count := m.key, wanted[m.key]; count > present[key] && is_in_place(d.model, m, serials[key]) {
			m.marker.serial = serials[key]
			present[key] += 1
			d.markers[kept] = m
			kept += 1
		} else {
			append(&removed, m)
		}
	}
	if len(removed) == 0 && kept == len(markers) do return false
	resize(&d.markers, kept)

	old_ids := make([]string, len(removed), context.temp_allocator)
	for m, i in removed do old_ids[i] = m.id
	added := make([dynamic]^Marker_Decoration, context.temp_allocator)
	new_decorations := make([dynamic]Model_Delta_Decoration, context.temp_allocator)
	for m, i in markers {
		if present[keys[i]] > 0 {
			present[keys[i]] -= 1
			continue
		}
		entry := new(Marker_Decoration, s.allocator)
		entry.key = strings.clone(keys[i], s.allocator)
		entry.marker = {strings.clone(m.owner, s.allocator), base.uri_clone(m.resource, s.allocator), platform.marker_data_clone(m.data, s.allocator), m.serial}
		append(&added, entry)
		append(&new_decorations, Model_Delta_Decoration{create_decoration_range(d.model, &entry.marker), decoration_options(m)})
	}
	ids := text_model_delta_decorations(d.model, old_ids, new_decorations[:], 0, context.temp_allocator)
	for m in removed do marker_decoration_destroy(m, s.allocator)
	for entry, i in added {
		entry.id = strings.clone(ids[i], s.allocator)
		append(&d.markers, entry)
	}
	return true
}

@(private = "file")
is_in_place :: proc(model: ^Text_Model, m: ^Marker_Decoration, serial: u64) -> bool {
	if m.marker.serial == serial do return true
	range, ok := text_model_get_decoration_range(model, m.id)
	return ok && range == create_decoration_range(model, &m.marker)
}

@(private = "file")
create_decoration_range :: proc(model: ^Text_Model, marker: ^platform.Marker) -> Range {
	range := marker_range(marker^)
	if marker.severity == .Hint && !slice.contains(marker.tags, platform.Marker_Tag.Unnecessary) && !slice.contains(marker.tags, platform.Marker_Tag.Deprecated) {
		// * never render hints on multiple lines
		// * make enough space for three dots
		range = range_set_end_position(range, range.start_line_number, range.start_column + 2)
	}
	range = text_model_validate_range(model, range)

	if range_is_empty(range) {
		max_column := text_model_get_line_last_non_whitespace_column(model, range.start_line_number)
		if max_column == 0 do max_column = text_model_get_line_max_column(model, range.start_line_number)
		// empty line or behind eol
		// keep the range as is, it will be rendered 1ch wide
		if max_column == 1 || range.end_column >= max_column do return range
		if word, ok := text_model_get_word_at_position(model, range_get_start_position(range)); ok {
			range = range_create(range.start_line_number, word.start_column, range.end_line_number, word.end_column)
		}
	} else if marker.end_column == max(int) && marker.start_column == 1 && range.start_line_number == range.end_line_number {
		min_column := text_model_get_line_first_non_whitespace_column(model, marker.start_line_number)
		if min_column < range.end_column {
			range = range_create(range.start_line_number, min_column, range.end_line_number, range.end_column)
			marker.start_column = min_column
		}
	}
	return range
}

// From the temp allocator: the model copies them.
@(private = "file")
decoration_options :: proc(m: platform.Marker) -> ^Model_Decoration_Options {
	o := Model_Decoration_Options {
		description       = "marker-decoration",
		stickiness        = .Never_Grows_When_Typing_At_Edges,
		show_if_collapsed = true,
	}
	unnecessary := slice.contains(m.tags, platform.Marker_Tag.Unnecessary)
	deprecated := slice.contains(m.tags, platform.Marker_Tag.Deprecated)
	color, minimap_color: Decoration_Color
	switch m.severity {
	case .Hint:
		if !deprecated do o.class_name = EDITOR_UNNECESSARY_DECORATION_CLASS if unnecessary else EDITOR_HINT_DECORATION_CLASS
	case .Info:
		o.class_name = EDITOR_INFO_DECORATION_CLASS
		o.z_index = 10
		color, minimap_color = base.Theme_Color{OVERVIEW_RULER_INFO}, base.Theme_Color{platform.MINIMAP_INFO}
	case .Warning:
		o.class_name = EDITOR_WARNING_DECORATION_CLASS
		o.z_index = 20
		color, minimap_color = base.Theme_Color{OVERVIEW_RULER_WARNING}, base.Theme_Color{platform.MINIMAP_WARNING}
	case .Error:
		o.class_name = EDITOR_ERROR_DECORATION_CLASS
		o.z_index = 30
		color, minimap_color = base.Theme_Color{OVERVIEW_RULER_ERROR}, base.Theme_Color{platform.MINIMAP_ERROR}
	}
	if unnecessary do o.inline_class_name = EDITOR_UNNECESSARY_INLINE_DECORATION_CLASS
	if deprecated do o.inline_class_name = EDITOR_DEPRECATED_INLINE_DECORATION_CLASS
	o.overview_ruler = new_clone(Model_Decoration_Overview_Ruler_Options{color = color, position = .Right}, context.temp_allocator)
	if minimap_color != nil do o.minimap = new_clone(Model_Decoration_Minimap_Options{color = minimap_color, position = .Inline}, context.temp_allocator)
	return new_clone(o, context.temp_allocator)
}
