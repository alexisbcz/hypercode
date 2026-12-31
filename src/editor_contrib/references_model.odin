// Ported from vscode/src/vs/editor/contrib/gotoSymbol/browser/referencesModel.ts (MIT)
//
// Locations grouped by file. A model is reference counted and owns its groups and references; a promise that delivers one releases
// it, so retain a model that you keep.
package editor_contrib

import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"

One_Reference :: struct {
	id:                string,
	is_provider_first: bool,
	parent:            ^File_References,
	link:              ec.Location_Link,
	moved_range:       Maybe(ec.Range),
}

one_reference_get_uri :: proc(r: ^One_Reference) -> base.Uri {return r.link.uri}

one_reference_get_range :: proc(r: ^One_Reference) -> ec.Range {
	if range, ok := r.moved_range.?; ok do return range
	return r.link.target_selection_range.? or_else r.link.range
}

one_reference_set_range :: proc(r: ^One_Reference, range: ec.Range) {
	r.moved_range = range
	base.fire(&r.parent.parent.on_did_change_reference_range, r)
}

one_reference_get_aria_message :: proc(r: ^One_Reference, allocator := context.allocator) -> string {
	range := one_reference_get_range(r)
	name := base.resources_basename(r.link.uri)
	preview, ok := file_references_get_preview_text(r.parent, r, context.temp_allocator)
	if !ok do return fmt.aprintf("in %s on line %d at column %d", name, range.start_line_number, range.start_column, allocator = allocator)
	return fmt.aprintf("%s in %s on line %d at column %d", preview.value, name, range.start_line_number, range.start_column, allocator = allocator)
}

Reference_Preview :: struct {
	value:     string, // one line of source code, trimmed; belongs to the caller
	highlight: [2]int, // bytes of value
}

@(private = "file")
Document_Preview :: struct {
	uri:       base.Uri, // borrowed from the model
	reference: ^base.Promise(^ec.Resolved_Text_Editor_Model), // keeps the document open
	document:  ^ec.Resolved_Text_Editor_Model,
}

@(private = "file")
document_preview_text :: proc(d: ^Document_Preview, range: ec.Range, allocator := context.allocator, n := 8) -> (preview: Reference_Preview, ok: bool) {
	model := d.document.text_editor_model
	if model == nil do return
	word := ec.text_model_get_word_until_position(model, ec.text_model_validate_position(model, {range.start_line_number, max(1, range.start_column - n)}))
	before_range := ec.range_create(range.start_line_number, word.start_column, range.start_line_number, range.start_column)
	after_range := ec.range_create(range.end_line_number, range.end_column, range.end_line_number, 1 << 30)

	text :: proc(model: ^ec.Text_Model, range: ec.Range) -> string {
		return lf_utf8(ec.text_model_get_value_in_range(model, range, allocator = context.temp_allocator))
	}
	before := base.text_trim_start(text(model, before_range))
	inside := text(model, range)
	after := base.text_trim_end(text(model, after_range))
	return {strings.concatenate({before, inside, after}, allocator), {len(before), len(before) + len(inside)}}, true
}

File_References :: struct {
	parent:   ^References_Model,
	uri:      base.Uri,
	children: [dynamic]^One_Reference,
	previews: [dynamic]Document_Preview,
	resolve:  ^base.Promise(struct{}), // nil before file_references_resolve
}

// ok = false while the document is not open or if it cannot be opened.
file_references_get_preview_text :: proc(f: ^File_References, child: ^One_Reference, allocator := context.allocator) -> (preview: Reference_Preview, ok: bool) {
	for &d in f.previews do if base.resources_is_equal(d.uri, child.link.uri) do return document_preview_text(&d, one_reference_get_range(child), allocator)
	return
}

file_references_get_aria_message :: proc(f: ^File_References, allocator := context.allocator) -> string {
	name, path := base.resources_basename(f.uri), base.uri_fs_path(f.uri, context.temp_allocator)
	if len(f.children) == 1 do return fmt.aprintf("1 symbol in %s, full path %s", name, path, allocator = allocator)
	return fmt.aprintf("%d symbols in %s, full path %s", len(f.children), name, path, allocator = allocator)
}

@(private = "file")
Resolving :: struct {
	file:     ^File_References,
	service:  ^ec.Text_Model_Service,
	next:     int,
	document: Document_Preview,
}

// Opens the documents for the previews. Never fails; the caller owns the promise.
file_references_resolve :: proc(f: ^File_References, service: ^ec.Text_Model_Service) -> ^base.Promise(struct{}) {
	if f.resolve == nil {
		f.resolve = base.promise_create(struct{})
		if service == nil {
			base.promise_resolve(f.resolve, struct{}{})
		} else {
			r := new(Resolving, lf_heap())
			r.file, r.service = f, service
			references_model_retain(f.parent)
			resolve_next(r)
		}
	}
	return base.promise_retain(f.resolve)
}

@(private = "file")
resolve_next :: proc(r: ^Resolving) {
	f := r.file
	search: for !f.parent.is_disposed && r.next < len(f.children) {
		child := f.children[r.next]
		r.next += 1
		for d in f.previews do if base.resources_is_equal(d.uri, child.link.uri) do continue search
		r.document = {uri = child.link.uri, reference = r.service.create_model_reference(r.service.data, child.link.uri)}
		base.promise_then(r.document.reference, r, proc(data: rawptr, document: ^ec.Resolved_Text_Editor_Model, err: base.Error) {
			r := cast(^Resolving)data
			if err != nil || document == nil || r.file.parent.is_disposed {
				if err != nil do base.on_unexpected_error(err)
				base.promise_release(r.document.reference)
			} else {
				r.document.document = document
				append(&r.file.previews, r.document)
			}
			resolve_next(r)
		}, proc(data: rawptr) {resolve_next(cast(^Resolving)data)})
		return
	}
	base.promise_resolve(f.resolve, struct{}{})
	references_model_release(f.parent)
	free(r, lf_heap())
}

References_Model :: struct {
	title:                         string,
	groups:                        [dynamic]^File_References,
	references:                    [dynamic]^One_Reference,
	on_did_change_reference_range: base.Emitter(^One_Reference),
	is_disposed:                   bool, // the documents of the previews are closed
	// The rest is private.
	arena:                         virtual.Arena,
	refs:                          int,
	links:                         []ec.Location_Link, // all, in the order of the provider
}

@(private = "file")
compare_references :: proc(a, b: ec.Location_Link) -> int {
	if c := base.resources_compare(a.uri, b.uri); c != 0 do return c
	return ec.range_compare_ranges_using_starts(a.range, b.range)
}

// Copies the links. The caller holds the first reference.
references_model_create :: proc(links: []ec.Location_Link, title: string) -> ^References_Model {
	m := new(References_Model, lf_heap())
	m.refs = 1
	allocator := virtual.arena_allocator(&m.arena)
	m.title = strings.clone(title, allocator)
	m.groups.allocator, m.references.allocator = allocator, allocator
	m.links = make([]ec.Location_Link, len(links), allocator)
	sorted := make([]^ec.Location_Link, len(links), context.temp_allocator)
	for link, i in links {
		m.links[i] = link
		m.links[i].uri = base.uri_clone(link.uri, allocator)
		sorted[i] = &m.links[i]
	}

	// grouping and sorting
	slice.stable_sort_by(sorted, proc(a, b: ^ec.Location_Link) -> bool {return compare_references(a^, b^) < 0})
	current: ^File_References
	for link in sorted {
		if current == nil || !base.resources_is_equal(current.uri, link.uri, true) {
			// new group
			current = new(File_References, allocator)
			current.parent, current.uri = m, link.uri
			current.children.allocator, current.previews.allocator = allocator, allocator
			append(&m.groups, current)
		}
		// append, check for equality first!
		if n := len(current.children); n == 0 || compare_references(link^, current.children[n - 1].link) != 0 {
			r := new(One_Reference, allocator)
			r.id = base.id_generator_next_id(&base.default_generator, allocator)
			r.is_provider_first = link == &m.links[0]
			r.parent, r.link = current, link^
			append(&m.references, r)
			append(&current.children, r)
		}
	}
	return m
}

references_model_retain :: proc(m: ^References_Model) -> ^References_Model {
	if m != nil do m.refs += 1
	return m
}

references_model_release :: proc(m: ^References_Model) {
	if m == nil do return
	m.refs -= 1
	if m.refs > 0 do return
	references_model_dispose(m)
	for g in m.groups do if g.resolve != nil do base.promise_release(g.resolve)
	virtual.arena_destroy(&m.arena)
	free(m, lf_heap())
}

// Closes the documents of the previews. The references stay valid as long as somebody holds the model.
references_model_dispose :: proc(m: ^References_Model) {
	if m.is_disposed do return
	m.is_disposed = true
	for g in m.groups {
		for d in g.previews do base.promise_release(d.reference)
		clear(&g.previews)
	}
	base.emitter_destroy(&m.on_did_change_reference_range)
}

references_model_clone :: proc(m: ^References_Model) -> ^References_Model {return references_model_create(m.links, m.title)}

references_model_is_empty :: proc(m: ^References_Model) -> bool {return len(m.groups) == 0}

references_model_get_aria_message :: proc(m: ^References_Model, allocator := context.allocator) -> string {
	if references_model_is_empty(m) do return strings.clone("No results found", allocator)
	if len(m.references) == 1 {
		return fmt.aprintf("Found 1 symbol in %s", base.uri_fs_path(m.references[0].link.uri, context.temp_allocator), allocator = allocator)
	}
	if len(m.groups) == 1 {
		return fmt.aprintf("Found %d symbols in %s", len(m.references), base.uri_fs_path(m.groups[0].uri, context.temp_allocator), allocator = allocator)
	}
	return fmt.aprintf("Found %d symbols in %d files", len(m.references), len(m.groups), allocator = allocator)
}

references_model_next_or_previous_reference :: proc(m: ^References_Model, reference: ^One_Reference, next: bool) -> ^One_Reference {
	index_of :: proc(list: []^$T, item: ^T) -> int {
		for x, i in list do if x == item do return i
		return -1
	}
	parent := reference.parent
	i := index_of(parent.children[:], reference)
	child_count, group_count := len(parent.children), len(m.groups)
	if group_count == 1 || next && i + 1 < child_count || !next && i > 0 {
		// cycling within one file
		return parent.children[(i + 1) % child_count if next else (i + child_count - 1) % child_count]
	}
	i = index_of(m.groups[:], parent)
	if next do return m.groups[(i + 1) % group_count].children[0]
	children := m.groups[(i + group_count - 1) % group_count].children[:]
	return children[len(children) - 1]
}

// nil if there are no references.
references_model_nearest_reference :: proc(m: ^References_Model, resource: base.Uri, position: ec.Position) -> ^One_Reference {
	key := lf_uri_key(resource)
	best: ^One_Reference
	best_prefix, best_distance: int
	for r in m.references {
		prefix := base.common_prefix_length(lf_uri_key(r.link.uri), key)
		range := one_reference_get_range(r)
		distance := abs(range.start_line_number - position.line_number) * 100 + abs(range.start_column - position.column)
		if best == nil || prefix > best_prefix || prefix == best_prefix && distance < best_distance {
			best, best_prefix, best_distance = r, prefix, distance
		}
	}
	return best
}

references_model_reference_at :: proc(m: ^References_Model, resource: base.Uri, position: ec.Position) -> ^One_Reference {
	key := lf_uri_key(resource)
	for r in m.references {
		if lf_uri_key(r.link.uri) == key && ec.range_contains_position(one_reference_get_range(r), position) do return r
	}
	return nil
}

// The first one of the provider.
references_model_first_reference :: proc(m: ^References_Model) -> ^One_Reference {
	for r in m.references do if r.is_provider_first do return r
	return m.references[0] if len(m.references) > 0 else nil
}
