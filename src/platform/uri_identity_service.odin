// Ported from vscode/src/vs/platform/uriIdentity/common/uriIdentity.ts and uriIdentityService.ts (MIT)
package platform

import "core:strings"
import "hc:base"

// Knows whether two uris mean the same file. Must not move: `ext_uri` points back here.
Uri_Identity_Service :: struct {
	ext_uri:         base.Ext_Uri, // respects the path casing rules of the file system providers
	files:           ^File_Service,
	ignores_casing:  base.Js_Map(string, bool), // by scheme; owned keys
	canonical_uris:  base.Js_Map(string, Canonical_Uri), // by comparison key; owned keys
	clock:           int,
	on_registration: base.Disposable,
	on_capabilities: base.Disposable,
}

@(private)
Canonical_Uri :: struct {
	uri:  base.Uri,
	time: int,
}

@(private = "file")
CANONICAL_URI_LIMIT :: 1 << 16

// Free with uri_identity_service_destroy, before the file service.
uri_identity_service_create :: proc(files: ^File_Service) -> ^Uri_Identity_Service {
	s := new(Uri_Identity_Service, heap())
	s.files = files
	base.js_map_init(&s.ignores_casing, heap())
	base.js_map_init(&s.canonical_uris, heap())
	s.ext_uri = {s, ignore_path_casing}
	s.on_registration = base.subscribe(&files.on_did_change_file_system_provider_registrations, s, proc(data: rawptr, e: File_System_Provider_Registration_Event) {
		forget_scheme(cast(^Uri_Identity_Service)data, e.scheme)
	})
	s.on_capabilities = base.subscribe(&files.on_did_change_file_system_provider_capabilities, s, proc(data: rawptr, e: File_System_Provider_Capabilities_Change_Event) {
		forget_scheme(cast(^Uri_Identity_Service)data, e.scheme)
	})
	return s
}

uri_identity_service_destroy :: proc(s: ^Uri_Identity_Service) {
	base.dispose(&s.on_registration)
	base.dispose(&s.on_capabilities)
	cursor: base.Js_Map_Cursor
	for key, entry in base.js_map_next(&s.canonical_uris, &cursor) {
		base.uri_destroy(entry.uri, heap())
		delete(key, heap())
	}
	base.js_map_destroy(&s.canonical_uris)
	cursor = {}
	for scheme in base.js_map_next(&s.ignores_casing, &cursor) do delete(scheme, heap())
	base.js_map_destroy(&s.ignores_casing)
	free(s, heap())
}

// Path casing matters unless the provider says otherwise; so it does for virtual documents and every private scheme.
@(private = "file")
ignore_path_casing :: proc(data: rawptr, uri: base.Uri) -> bool {
	s := cast(^Uri_Identity_Service)data
	if known, ok := base.js_map_get(&s.ignores_casing, uri.scheme); ok do return known
	ignores := file_service_has_provider(s.files, uri) && !file_service_has_capability(s.files, uri, .Path_Case_Sensitive)
	base.js_map_set(&s.ignores_casing, strings.clone(uri.scheme, heap()), ignores)
	return ignores
}

@(private = "file")
forget_scheme :: proc(s: ^Uri_Identity_Service, scheme: string) {
	before, known := base.js_map_get(&s.ignores_casing, scheme)
	if !known do return
	remove_key(&s.ignores_casing, scheme)
	if ignore_path_casing(s, base.Uri{scheme = scheme}) == before do return
	// The keys of this scheme were made with the other rule. Upstream means to do this, but compares the new value with itself.
	keys := base.js_map_keys(&s.canonical_uris, context.temp_allocator)
	for key in keys {
		entry := base.js_map_get(&s.canonical_uris, key)
		if entry.uri.scheme == scheme do remove_canonical(s, key)
	}
}

// Deletes an entry together with its owned key.
@(private = "file")
remove_key :: proc(m: ^base.Js_Map(string, $V), key: string) {
	cursor: base.Js_Map_Cursor
	for owned in base.js_map_next(m, &cursor) do if owned == key {
		stored := owned
		base.js_map_delete(m, stored)
		delete(stored, heap())
		return
	}
}

@(private = "file")
remove_canonical :: proc(s: ^Uri_Identity_Service, key: string) {
	entry, _ := base.js_map_delete(&s.canonical_uris, key)
	base.uri_destroy(entry.uri, heap())
	delete(key, heap())
}

// The first uri seen for a file is its canonical form; the fragment is always that of `uri`. Owned by the caller.
uri_identity_service_as_canonical_uri :: proc(s: ^Uri_Identity_Service, uri: base.Uri, allocator := context.allocator) -> base.Uri {
	normalized := uri
	if file_service_has_provider(s.files, uri) do normalized = base.resources_normalize_path(uri, context.temp_allocator)
	key := base.ext_uri_get_comparison_key(s.ext_uri, normalized, true, allocator = context.temp_allocator)
	if entry := base.js_map_get_ptr(&s.canonical_uris, key); entry != nil {
		entry.time = s.clock
		s.clock += 1
		canonical := entry.uri
		canonical.fragment = uri.fragment
		return base.uri_clone(canonical, allocator)
	}
	base.js_map_set(&s.canonical_uris, strings.clone(key, heap()), Canonical_Uri{base.uri_clone(normalized, heap()), s.clock})
	s.clock += 1
	check_trim(s)
	return base.uri_clone(normalized, allocator)
}

// Drops the least recently used half.
@(private = "file")
check_trim :: proc(s: ^Uri_Identity_Service) {
	count := base.js_map_len(&s.canonical_uris)
	if count < CANONICAL_URI_LIMIT do return
	s.clock = 1
	times := make([]int, count, heap())
	defer delete(times, heap())
	cursor: base.Js_Map_Cursor
	i := 0
	for _, entry in base.js_map_next(&s.canonical_uris, &cursor) {
		times[i] = entry.time
		i += 1
	}
	median := base.quick_select(count / 2, times, base.Comparator(int){nil, proc(_: rawptr, a, b: int) -> int {return a - b}})
	keys := base.js_map_keys(&s.canonical_uris, heap())
	defer delete(keys, heap())
	for key in keys {
		entry := base.js_map_get_ptr(&s.canonical_uris, key)
		// <= and not <: when nothing was used since the last trim, the median is 0 and nothing else would be removed.
		if entry.time <= median do remove_canonical(s, key)
		else do entry.time = 0
	}
}
