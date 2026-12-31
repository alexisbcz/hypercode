// Ported from pierrecomputer/pierre/packages/path-store-wat/lib/events.ts (Apache-2.0)
package path_store

import "base:runtime"
import "core:strings"
import "hc:base"

// An open batch. Nested batches merge into the outer one; only the outermost emits.
@(private)
Transaction :: struct {
	ancestor_ids: base.Js_Set(Node_Id),
	node_ids:     base.Js_Set(Node_Id),
	events:       [dynamic]Event,
}

// Events live in an arena that is reset when no mutation, batch or listener needs it any more.
@(private)
events_begin :: proc(s: ^Path_Store) -> runtime.Allocator {
	s.event_users += 1
	return runtime.arena_allocator(&s.event_arena)
}

@(private)
events_end :: proc(s: ^Path_Store) {
	s.event_users -= 1
	if s.event_users == 0 do runtime.arena_free_all(&s.event_arena)
}

// Listeners of one type run before those of path_store_on_any. A listener may change the store.
path_store_on :: proc(s: ^Path_Store, type: Event_Type, data: rawptr, call: proc(data: rawptr, event: ^Event)) -> base.Disposable {
	return base.subscribe(&s.on_event[type], data, call)
}

path_store_on_any :: proc(s: ^Path_Store, data: rawptr, call: proc(data: rawptr, event: ^Event)) -> base.Disposable {
	return base.subscribe(&s.on_any_event, data, call)
}

@(private = "file")
emit :: proc(s: ^Path_Store, event: ^Event) {
	base.fire(&s.on_event[event.operation], event)
	base.fire(&s.on_any_event, event)
}

// `event` was built with the allocator of events_begin; `previous_visible_count` is from before the mutation.
@(private)
record_event :: proc(s: ^Path_Store, event: Event, previous_visible_count: int) {
	event := event
	event.visible_count_delta = path_store_get_visible_count(s) - previous_visible_count
	if len(s.transactions) == 0 {
		emit(s, &event)
		return
	}
	t := &s.transactions[len(s.transactions) - 1]
	append(&t.events, event)
	for id in event.affected_node_ids do base.js_set_add(&t.node_ids, id)
	for id in event.affected_ancestor_ids do base.js_set_add(&t.ancestor_ids, id)
}

@(private)
transaction_begin :: proc(s: ^Path_Store) {
	allocator := events_begin(s)
	t: Transaction
	base.js_set_init(&t.ancestor_ids, allocator)
	base.js_set_init(&t.node_ids, allocator)
	t.events.allocator = allocator
	append(&s.transactions, t)
}

// After an error the changes made so far stay, but no event is emitted for them.
@(private)
transaction_end :: proc(s: ^Path_Store, ok: bool, previous_visible_count: int) {
	defer events_end(s)
	t := pop(&s.transactions)
	if !ok do return
	if len(s.transactions) > 0 {
		parent := &s.transactions[len(s.transactions) - 1]
		append(&parent.events, ..t.events[:])
		cursor: base.Js_Map_Cursor
		for id in base.js_set_next(&t.ancestor_ids, &cursor) do base.js_set_add(&parent.ancestor_ids, id)
		cursor = {}
		for id in base.js_set_next(&t.node_ids, &cursor) do base.js_set_add(&parent.node_ids, id)
		return
	}
	allocator := runtime.arena_allocator(&s.event_arena)
	event := Event {
		operation             = .Batch,
		affected_ancestor_ids = base.js_set_items(&t.ancestor_ids, allocator),
		affected_node_ids     = base.js_set_items(&t.node_ids, allocator),
		events                = t.events[:],
		visible_count_delta   = path_store_get_visible_count(s) - previous_visible_count,
	}
	for child in t.events {
		event.canonical_changed |= child.canonical_changed
		event.projection_changed |= child.projection_changed
	}
	emit(s, &event)
}

// The node and its ancestors up to the root.
@(private)
ancestor_ids :: proc(s: ^Path_Store, id: Node_Id, allocator: runtime.Allocator) -> []Node_Id {
	ids := make([]Node_Id, s.nodes[id].depth + 1, allocator)
	current := id
	for &out in ids {
		out = current
		current = s.nodes[current].parent
	}
	return ids
}

@(private)
one_id :: proc(id: Node_Id, allocator: runtime.Allocator) -> []Node_Id {
	ids := make([]Node_Id, 1, allocator)
	ids[0] = id
	return ids
}

@(private)
event_text :: proc(text: string, allocator: runtime.Allocator) -> string {return strings.clone(text, allocator)}
