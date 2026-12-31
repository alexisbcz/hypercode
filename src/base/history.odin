// Ported from vscode/src/vs/base/common/history.ts (MIT)
package base

import "core:strings"

// Upstream's IHistory<string>: an ordered set of texts, oldest first. Implementations copy the strings they keep.
History :: struct {
	data:          rawptr,
	delete:        proc(data: rawptr, t: string) -> bool,
	add:           proc(data: rawptr, t: string),
	has:           proc(data: rawptr, t: string) -> bool,
	clear:         proc(data: rawptr),
	elements:      proc(data: rawptr) -> []string, // allocated with context.temp_allocator, strings borrowed
	replace:       proc(data: rawptr, t: []string), // optional
	on_did_change: Event([]string), // optional
}

// Walks through a history, starting behind its newest entry. Must not move after init. Returned strings are borrowed until the
// history changes.
History_Navigator :: struct {
	history:    History,
	limit:      int,
	elements:   []string, // owned snapshot
	index:      int, // -1 before the first, len(elements) behind the last
	disposable: Disposable,
	own:        Js_Set(string), // backs `history` when the caller gave none, or one that cannot be shortened
}

@(private = "file")
own_history :: proc(set: ^Js_Set(string)) -> History {
	return {
		data = set,
		delete = proc(data: rawptr, t: string) -> bool {
			own := cast(^Js_Set(string))data
			for key in js_set_items(own, context.temp_allocator) do if key == t {
				js_set_delete(own, t)
				delete(key, async_heap())
				return true
			}
			return false
		},
		add = proc(data: rawptr, t: string) {
			own := cast(^Js_Set(string))data
			if !js_set_has(own, t) do js_set_add(own, strings.clone(t, async_heap()))
		},
		has = proc(data: rawptr, t: string) -> bool {
			return js_set_has(cast(^Js_Set(string))data, t)
		},
		clear = proc(data: rawptr) {
			own := cast(^Js_Set(string))data
			keys := js_set_items(own, context.temp_allocator)
			js_set_clear(own)
			for key in keys do delete(key, async_heap())
		},
		elements = proc(data: rawptr) -> []string {
			return js_set_items(cast(^Js_Set(string))data, context.temp_allocator)
		},
	}
}

// Without `history` the navigator keeps its own.
history_navigator_init :: proc(n: ^History_Navigator, history: Maybe(History) = nil, limit := 10) {
	n^ = {limit = limit}
	js_set_init(&n.own, async_heap())
	n.history = history.? or_else own_history(&n.own)
	on_change(n)
	n.disposable = event_subscribe(n.history.on_did_change, n, proc(data: rawptr, _: []string) {
		on_change(cast(^History_Navigator)data)
	})
}

history_navigator_destroy :: proc(n: ^History_Navigator) {
	dispose(&n.disposable)
	own := own_history(&n.own)
	own.clear(own.data)
	js_set_destroy(&n.own)
	free_elements(n)
}

@(private = "file")
free_elements :: proc(n: ^History_Navigator) {
	for e in n.elements do delete(e, async_heap())
	delete(n.elements, async_heap())
	n.elements = nil
}

// Moves the cursor back behind the newest entry.
@(private = "file")
on_change :: proc(n: ^History_Navigator) {
	data := n.history.elements(n.history.data)
	if len(data) > n.limit {
		kept := make([]string, n.limit, context.temp_allocator)
		for t, i in data[len(data) - n.limit:] do kept[i] = strings.clone(t, context.temp_allocator)
		if n.history.replace != nil {
			n.history.replace(n.history.data, kept)
		} else {
			own := own_history(&n.own)
			own.clear(own.data)
			for t in kept do own.add(own.data, t)
			n.history = own
		}
		data = n.history.elements(n.history.data)
	}
	next := make([]string, len(data), async_heap())
	for t, i in data do next[i] = strings.clone(t, async_heap())
	free_elements(n)
	n.elements = next
	n.index = len(next)
}

history_navigator_get_history :: proc(n: ^History_Navigator) -> []string {
	return n.elements
}

history_navigator_add :: proc(n: ^History_Navigator, t: string) {
	text := strings.clone(t, context.temp_allocator) // `t` may be one of our own strings
	n.history.delete(n.history.data, text)
	n.history.add(n.history.data, text)
	on_change(n)
}

history_navigator_current :: proc(n: ^History_Navigator) -> (string, bool) {
	if n.index < 0 || n.index >= len(n.elements) do return "", false
	return n.elements[n.index], true
}

// Goes past the last entry; the input should then be cleared.
history_navigator_next :: proc(n: ^History_Navigator) -> (string, bool) {
	n.index = min(n.index + 1, len(n.elements))
	return history_navigator_current(n)
}

history_navigator_previous :: proc(n: ^History_Navigator) -> (string, bool) {
	if current_position(n) == 0 do return "", false
	n.index = max(n.index - 1, -1)
	return history_navigator_current(n)
}

history_navigator_first :: proc(n: ^History_Navigator) -> (string, bool) {
	n.index = 0
	return history_navigator_current(n)
}

history_navigator_last :: proc(n: ^History_Navigator) -> (string, bool) {
	n.index = len(n.elements) - 1
	return history_navigator_current(n)
}

history_navigator_is_first :: proc(n: ^History_Navigator) -> bool {
	return current_position(n) == 0
}

history_navigator_is_last :: proc(n: ^History_Navigator) -> bool {
	return current_position(n) >= len(n.elements) - 1
}

history_navigator_is_nowhere :: proc(n: ^History_Navigator) -> bool {
	_, ok := history_navigator_current(n)
	return !ok
}

history_navigator_has :: proc(n: ^History_Navigator, t: string) -> bool {
	return n.history.has(n.history.data, t)
}

history_navigator_clear :: proc(n: ^History_Navigator) {
	n.history.clear(n.history.data)
	on_change(n)
}

// -1 for no entry and, like upstream, for an empty one.
@(private = "file")
current_position :: proc(n: ^History_Navigator) -> int {
	current, _ := history_navigator_current(n)
	return -1 if current == "" else n.index
}
