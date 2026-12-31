// Ported from vscode/src/vs/base/common/lifecycle.ts (MIT)
// Completes core.odin (Disposable, Disposable_Store). The object behind a Disposable is its `data` pointer.
package base

@(private = "file")
Function_Disposable :: struct {
	data: rawptr,
	call: proc(data: rawptr),
}

@(private = "file")
functions: map[u64]Function_Disposable

@(private = "file")
last_function_id: u64

// Calls `call` at most once, however many copies of the Disposable exist.
to_disposable :: proc(data: rawptr, call: proc(data: rawptr)) -> Disposable {
	last_function_id += 1
	if functions.allocator.procedure == nil do functions.allocator = async_heap()
	functions[last_function_id] = {data, call}
	return Disposable{data, last_function_id, proc(data: rawptr, id: u64) {
		f, ok := functions[id]
		if !ok do return
		delete_key(&functions, id)
		f.call(f.data)
	}}
}

// Disposes all of them, in order. The slice is copied.
combined_disposable :: proc(disposables: ..Disposable) -> Disposable {
	Combined :: struct {
		items: []Disposable,
	}
	c := new(Combined, async_heap())
	c.items = make([]Disposable, len(disposables), async_heap())
	copy(c.items, disposables)
	return to_disposable(c, proc(data: rawptr) {
		self := cast(^Combined)data
		for &d in self.items do dispose(&d)
		delete(self.items, async_heap())
		free(self, async_heap())
	})
}

dispose_all :: proc(disposables: []Disposable) {
	for &d in disposables do dispose(&d)
}

// Removes the disposable without disposing it. Returns false when the store does not hold it.
store_delete_and_leak :: proc(s: ^Disposable_Store, d: Disposable) -> bool {
	for item, i in s.items do if item == d {
		ordered_remove(&s.items, i)
		return true
	}
	return false
}

// Removes and disposes.
store_delete :: proc(s: ^Disposable_Store, d: Disposable) {
	v := d
	store_delete_and_leak(s, d)
	dispose(&v)
}

store_is_disposed :: proc(s: ^Disposable_Store) -> bool {
	return s.disposed
}

// ---------------------------------------------------------------------------------------------------------------------

// Holds one disposable that can be replaced; the zero value is ready to use.
Mutable_Disposable :: struct {
	value:       Disposable,
	is_disposed: bool,
}

// Disposes the previous value. After mutable_disposable_destroy the new value is disposed at once (upstream leaks it).
mutable_disposable_set :: proc(m: ^Mutable_Disposable, value: Disposable) {
	next := value
	if m.is_disposed {
		dispose(&next)
		return
	}
	if next == m.value do return
	previous := m.value
	m.value = next
	dispose(&previous)
}

mutable_disposable_clear :: proc(m: ^Mutable_Disposable) {
	dispose(&m.value)
}

// The caller takes over the value.
mutable_disposable_clear_and_leak :: proc(m: ^Mutable_Disposable) -> Disposable {
	value := m.value
	m.value = {}
	return value
}

mutable_disposable_destroy :: proc(m: ^Mutable_Disposable) {
	m.is_disposed = true
	dispose(&m.value)
}

// Disposes its value when the last reference is released. Starts with one reference.
Ref_Counted_Disposable :: struct {
	counter:    int,
	disposable: Disposable,
}

ref_counted_disposable_init :: proc(r: ^Ref_Counted_Disposable, d: Disposable) {
	r^ = {1, d}
}

ref_counted_disposable_acquire :: proc(r: ^Ref_Counted_Disposable) {
	r.counter += 1
}

ref_counted_disposable_release :: proc(r: ^Ref_Counted_Disposable) {
	r.counter -= 1
	if r.counter == 0 {
		d := r.disposable // may free `r`
		r.disposable = {}
		dispose(&d)
	}
}

// ---------------------------------------------------------------------------------------------------------------------

// `object` is borrowed until the reference is disposed.
Reference :: struct($T: typeid) {
	object:         T,
	using disposer: Disposable,
}

@(private = "file")
Counted :: struct($T: typeid) {
	object:  T,
	counter: int,
}

// Shares one object per key and destroys it with the last reference. Must not move while references exist.
Reference_Collection :: struct($T: typeid) {
	data:                      rawptr,
	create_referenced_object:  proc(data: rawptr, key: string) -> T,
	destroy_referenced_object: proc(data: rawptr, key: string, object: T),
	references:                map[string]Counted(T), // owns the keys
}

reference_collection_acquire :: proc(c: ^Reference_Collection($T), key: string) -> Reference(T) {
	Handle :: struct {
		collection: ^Reference_Collection(T),
		key:        string,
	}
	if key not_in c.references {
		object := c.create_referenced_object(c.data, key)
		if c.references.allocator.procedure == nil do c.references.allocator = async_heap()
		owned := make([]u8, len(key), async_heap())
		copy(owned, key)
		c.references[string(owned)] = {object, 0}
	}
	entry := &c.references[key]
	entry.counter += 1
	object := entry.object

	h := new(Handle, async_heap())
	for stored in c.references do if stored == key do h^ = {c, stored}
	return Reference(T){object, to_disposable(h, proc(data: rawptr) {
		self := cast(^Handle)data
		collection, stored_key := self.collection, self.key
		free(self, async_heap())
		counted := &collection.references[stored_key]
		counted.counter -= 1
		if counted.counter > 0 do return
		last := counted.object
		delete_key(&collection.references, stored_key)
		collection.destroy_referenced_object(collection.data, stored_key, last)
		delete(stored_key, async_heap())
	})}
}

// All references must have been disposed.
reference_collection_destroy :: proc(c: ^Reference_Collection($T)) {
	assert(len(c.references) == 0)
	delete(c.references)
}

// ---------------------------------------------------------------------------------------------------------------------

// Insertion-ordered; owns its values. The zero value is ready to use. Keys are not copied.
Disposable_Map :: struct($K: typeid) {
	store:       Js_Map(K, Disposable),
	is_disposed: bool,
}

disposable_map_destroy :: proc(m: ^Disposable_Map($K)) {
	m.is_disposed = true
	disposable_map_clear_and_dispose_all(m)
	js_map_destroy(&m.store)
}

// The map stays usable.
disposable_map_clear_and_dispose_all :: proc(m: ^Disposable_Map($K)) {
	store := m.store
	m.store = {}
	cursor: Js_Map_Cursor
	for _, value in js_map_next(&store, &cursor) {
		d := value
		dispose(&d)
	}
	js_map_destroy(&store)
}

disposable_map_has :: proc(m: ^Disposable_Map($K), key: K) -> bool {
	return js_map_has(&m.store, key)
}

disposable_map_size :: proc(m: ^Disposable_Map($K)) -> int {
	return js_map_len(&m.store)
}

disposable_map_get :: proc(m: ^Disposable_Map($K), key: K) -> (Disposable, bool) #optional_ok {
	return js_map_get(&m.store, key)
}

// Disposes the value it replaces, unless told otherwise. After destroy the new value is disposed at once (upstream leaks it).
disposable_map_set :: proc(m: ^Disposable_Map($K), key: K, value: Disposable, skip_dispose_on_overwrite := false) {
	if m.is_disposed {
		d := value
		dispose(&d)
		return
	}
	if !skip_dispose_on_overwrite {
		if previous, ok := js_map_get(&m.store, key); ok do dispose(&previous)
	}
	js_map_set(&m.store, key, value)
}

disposable_map_delete_and_dispose :: proc(m: ^Disposable_Map($K), key: K) {
	if value, ok := js_map_delete(&m.store, key); ok do dispose(&value)
}

// The caller takes over the value.
disposable_map_delete_and_leak :: proc(m: ^Disposable_Map($K), key: K) -> Disposable {
	value, _ := js_map_delete(&m.store, key)
	return value
}

// for key, value in disposable_map_next(&m, &cursor) { ... }
disposable_map_next :: proc(m: ^Disposable_Map($K), cursor: ^Js_Map_Cursor) -> (K, Disposable, bool) {
	return js_map_next(&m.store, cursor)
}
