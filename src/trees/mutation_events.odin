// Ported from pierrecomputer/pierre/packages/trees/src/model/mutationEvents.ts (Apache-2.0)
// Turns the events of the path store into the narrower events of the tree, and moves tracked paths along with them.
package trees

import "base:runtime"
import "core:strings"
import "hc:path_store"

@(private)
is_path_mutation :: proc(event: ^path_store.Event) -> bool {
	#partial switch event.operation {
	case .Add, .Remove, .Move, .Batch: return true
	}
	return false
}

// The edits of a batch, or the event itself.
@(private)
event_edits :: proc(event: ^path_store.Event) -> []path_store.Event {
	return event.events if event.operation == .Batch else ([^]path_store.Event)(event)[:1]
}

@(private)
has_remove_or_move :: proc(event: ^path_store.Event) -> bool {
	for &edit in event_edits(event) do if edit.operation == .Remove || edit.operation == .Move do return true
	return false
}

// Whether `path` is `parent` or lies below it. A file path has nothing below it, but a bare directory name is accepted too.
@(private = "file")
is_same_or_below :: proc(path, parent: string) -> (rest: string, ok: bool) {
	if path == parent do return "", true
	bare := strings.trim_suffix(parent, "/")
	if len(path) > len(bare) && path[len(bare)] == '/' && strings.has_prefix(path, bare) do return path[len(bare) + 1:], true
	return "", false
}

// Where a tracked path is after a mutation, so that focus and selection follow moved items. ok = false when it was removed;
// with `preserve_removed` the old path is kept instead. The result is `path` itself or allocated.
@(private)
remap_path_through_mutation :: proc(path: string, event: ^path_store.Event, preserve_removed := false, allocator := context.temp_allocator) -> (result: string, ok: bool) {
	#partial switch event.operation {
	case .Remove:
		if _, removed := is_same_or_below(path, event.path); removed && !preserve_removed do return "", false
	case .Move:
		if path == event.from do return strings.clone(event.to, allocator), true
		if rest, moved := is_same_or_below(path, event.from); moved {
			return strings.concatenate({strings.trim_suffix(event.to, "/"), "/", rest}, allocator), true
		}
	case .Batch:
		result = path
		for &child in event.events do result = remap_path_through_mutation(result, &child, preserve_removed, allocator) or_return
		return result, true
	}
	return path, true
}

// The strings are borrowed from the store event, the slices are allocated. ok = false for events that change no paths.
@(private)
to_mutation_event :: proc(event: ^path_store.Event, allocator: runtime.Allocator) -> (out: Mutation_Event, ok: bool) {
	out = {
		canonical_changed   = event.canonical_changed,
		projection_changed  = event.projection_changed,
		visible_count_delta = event.visible_count_delta,
	}
	#partial switch event.operation {
	case .Add:
		out.operation = .Add
		out.path = event.path
	case .Remove:
		out.operation = .Remove
		out.path = event.path
		out.recursive = event.recursive
	case .Move:
		out.operation = .Move
		out.from = event.from
		out.to = event.to
	case .Batch:
		out.operation = .Batch
		events := make([dynamic]Mutation_Event, 0, len(event.events), allocator)
		for &child in event.events do if child.operation != .Batch {
			if converted, converted_ok := to_mutation_event(&child, allocator); converted_ok do append(&events, converted)
		}
		out.events = events[:]
	case: return {}, false
	}
	return out, true
}
