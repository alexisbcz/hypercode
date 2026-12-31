// Ported from pierrecomputer/pierre/packages/path-store-wat/{lib/compact.ts,lib/encodeCompact.ts,src/preorder.wat} (Apache-2.0)
//
// Compact listings describe a whole tree without repeating directory paths: one record per node in tree order, with the
// depth + 32 as one ASCII byte, the kind ('.' file, '/' directory, '+' explicit empty directory), the escaped name and LF.
//
// A large tree replaces a small preview in steps: take the preview (path_store_compact_preview), feed the chunks to a
// Compact_Loader and finish it. The loader touches no other store, so all of that may run in one base.job_run job.
package path_store

import "base:runtime"
import "core:bytes"
import "core:strings"
import "hc:base"

Compact_Listing :: struct {
	path_count: int, // files and explicit empty directories
	node_count: int, // all nodes except the root
}

@(private = "file")
MAX_NODES :: 4_000_000
@(private = "file")
MAX_CHUNK :: 256 << 10
@(private = "file")
MAX_BYTES :: 128 << 20
@(private = "file")
MAX_PATH :: 16 << 10
@(private = "file")
MAX_DEPTH :: 95

// Owned by the caller until compact_loader_finish succeeds: compact_loader_destroy.
Compact_Loader :: struct {
	store:          ^Path_Store,
	listing:        Compact_Listing,
	expanded_paths: []string, // borrowed
	leaves:         int,
	received:       int,
	max_depth:      int, // of the next record
	parents:        [MAX_DEPTH + 1]Node_Id,
	prefix:         [MAX_DEPTH + 2]int, // encoded length of each ancestor's path
	tail:           [dynamic]u8, // unfinished record of the last chunk
}

validate_compact_listing :: proc(listing: Compact_Listing) -> Error {
	if listing.path_count <= 0 || listing.node_count < listing.path_count || listing.node_count > MAX_NODES {
		return error("Invalid compact listing manifest")
	}
	return nil
}

// The paths of a store that a compact listing may replace: small, fully loaded and in the default order.
path_store_compact_preview :: proc(s: ^Path_Store, listing: Compact_Listing, allocator := context.allocator) -> (preview: Path_List, err: Error) {
	validate_compact_listing(listing) or_return
	if s.active_count > 8192 || base.js_map_len(&s.load_info) > 0 || s.sort.call != nil {
		return {}, error("Compact load requires a small, fully loaded preview")
	}
	if len(s.root_order) > 0 do return {}, error("Compact load requires default root ordering")
	preview = path_store_list(s, "", allocator)
	if len(preview.paths) > listing.path_count {
		path_list_destroy(preview, allocator)
		return {}, error("Compact listing is shorter than the preview")
	}
	return
}

// Only the flatten and expansion options are used. `initial_expanded_paths` is borrowed until the loader is finished.
compact_loader_create :: proc(listing: Compact_Listing, options := Create_Options{}, allocator := context.allocator) -> (^Compact_Loader, Error) {
	if err := validate_compact_listing(listing); err != nil do return nil, err
	l := new(Compact_Loader, allocator)
	l.listing = listing
	l.expanded_paths = options.initial_expanded_paths
	l.store = store_new({
			flatten_empty_directories = options.flatten_empty_directories,
			initial_expansion = options.initial_expansion,
		}, allocator)
	tables_init(l.store, listing.path_count)
	l.tail.allocator = allocator
	return l, nil
}

compact_loader_destroy :: proc(l: ^Compact_Loader) {
	if l == nil do return
	path_store_destroy(l.store)
	delete(l.tail)
	free(l, l.tail.allocator)
}

// Chunks may end anywhere, even inside a character. The loader is unusable after an error.
compact_loader_push :: proc(l: ^Compact_Loader, chunk: []u8) -> Error {
	l.received += len(chunk)
	if len(chunk) == 0 || len(chunk) > MAX_CHUNK || l.received > MAX_BYTES do return error("Invalid or oversized compact chunk")
	chunk := chunk
	if len(l.tail) > 0 {
		end := bytes.index_byte(chunk, '\n') + 1
		append(&l.tail, ..chunk[:end if end > 0 else len(chunk)])
		// A record is at most a depth, a kind, a path and LF.
		if len(l.tail) > MAX_PATH + 3 do return error("Invalid or oversized compact chunk")
		if end == 0 do return nil
		consume(l, string(l.tail[:])) or_return
		clear(&l.tail)
		chunk = chunk[end:]
	}
	end := bytes.last_index_byte(chunk, '\n') + 1
	if end > 0 do consume(l, string(chunk[:end])) or_return
	if len(chunk) - end > MAX_PATH + 3 do return error("Invalid or oversized compact chunk")
	append(&l.tail, ..chunk[end:])
	return nil
}

// Whole records.
@(private = "file")
consume :: proc(l: ^Compact_Loader, text: string) -> Error {
	if !has_canonical_escapes(text) do return error("Invalid compact path escape")
	s := l.store
	rest := text
	name_buffer: [MAX_PATH]u8
	for len(rest) > 0 {
		end := strings.index_byte(rest, '\n')
		record := rest[:end]
		rest = rest[end + 1:]
		if len(record) < 3 do return error("Invalid compact record")
		depth := int(record[0]) - 32
		flags: Node_Flags
		switch record[1] {
		case '.':
		case '/': flags = {.Dir}
		case '+': flags = {.Dir, .Explicit}
		case: return error("Invalid compact record")
		}
		name := record[2:]
		if depth < 0 || depth > l.max_depth || depth >= MAX_DEPTH || strings.index_byte(name, '/') >= 0 {
			return error("Invalid compact record")
		}
		path_length := l.prefix[depth] + len(name)
		if path_length >= MAX_PATH do return error("Invalid compact record")
		if strings.contains(name, "\ue000") {
			n := copy(name_buffer[:], name)
			name = unescape_in_place(name_buffer[:n])
		}
		parent := l.parents[depth]
		id := push_node(s, parent, segment_intern(&s.segments, name), i32(depth + 1), flags)
		s.dirs[s.nodes[parent].dir].child_count += 1
		l.max_depth = depth
		if .Dir in flags {
			l.max_depth = depth + 1
			l.parents[depth + 1] = id
			l.prefix[depth + 1] = path_length + 1
		}
		if flags != {.Dir} do l.leaves += 1
	}
	if l.leaves > l.listing.path_count || s.active_count > l.listing.node_count {
		return error("Compact listing exceeds declared counts")
	}
	return nil
}

// Checks the tree, that it starts with the preview, and hands the store over. On success the loader is freed. `last_path` is
// allocated with the loader's allocator.
compact_loader_finish :: proc(l: ^Compact_Loader, preview: []string = nil) -> (store: ^Path_Store, last_path: string, err: Error) {
	s := l.store
	if len(l.tail) > 0 || l.leaves != l.listing.path_count || s.active_count != l.listing.node_count {
		return nil, "", error("Incomplete compact listing")
	}
	link_children(s)
	validate_children(s) or_return
	resolve_expanded_paths(s, l.expanded_paths)
	init_counts(s)

	// Ids are in tree order, so the listed paths can be compared without building a list.
	id := Node_Id(1)
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	for expected in preview {
		for int(id) < len(s.nodes) && s.nodes[id].flags & {.Dir, .Explicit} == {.Dir} do id += 1
		if int(id) >= len(s.nodes) || node_path(s, id, context.temp_allocator) != expected {
			return nil, "", error("Compact listing differs from preview")
		}
		id += 1
	}
	last_path = node_path(s, Node_Id(len(s.nodes) - 1), s.allocator)
	l.store = nil
	compact_loader_destroy(l)
	return s, last_path, nil
}

// Siblings must be sorted and have different names. A file and a directory of the same name are not neighbours, so names are
// also stamped per directory.
@(private = "file")
validate_children :: proc(s: ^Path_Store) -> Error {
	seen := make([]i32, len(s.segments.items), s.allocator)
	defer delete(seen, s.allocator)
	for dir in 0 ..< i32(len(s.dirs)) {
		children := children_of(s, dir)
		if dir > 0 && has_flag(s, s.dirs[dir].node, .Explicit) != (len(children) == 0) {
			return error("Only empty directories can be explicit compact entries")
		}
		for child, i in children {
			name := s.nodes[child].name
			if seen[name] == dir + 1 || i > 0 && compare_siblings(s, children[i - 1], child) >= 0 {
				return error("Duplicate or out-of-order compact entry")
			}
			seen[name] = dir + 1
		}
	}
	return nil
}

// Paths must be in the default tree order. `data` is allocated.
encode_compact_listing :: proc(paths: []string, allocator := context.allocator) -> (data: []u8, listing: Compact_Listing, err: Error) {
	buf := make([dynamic]u8, allocator)
	defer if err != nil do delete(buf)
	previous_dir: string // directories of the previous path that have a record, with a trailing '/'
	for path in paths {
		is_directory := strings.has_suffix(path, "/")
		bare := strings.trim_suffix(path, "/")
		// Directories shared with the previous path.
		depth, start := 0, 0
		for i in 0 ..< min(len(bare), len(previous_dir)) {
			if bare[i] != previous_dir[i] do break
			if bare[i] == '/' {
				depth += 1
				start = i + 1
			}
		}
		for {
			end := strings.index_byte(bare[start:], '/')
			name := bare[start:] if end < 0 else bare[start:][:end]
			if len(name) == 0 || depth >= MAX_DEPTH do return nil, {}, error("Unsupported path in compact listing: \"%s\"", path)
			append(&buf, u8(32 + depth), '/' if end >= 0 else '+' if is_directory else '.')
			append_escaped(&buf, name)
			append(&buf, '\n')
			listing.node_count += 1
			if end < 0 do break
			start += end + 1
			depth += 1
		}
		previous_dir = path if is_directory else path[:start]
	}
	listing.path_count = len(paths)
	return buf[:], listing, nil
}
