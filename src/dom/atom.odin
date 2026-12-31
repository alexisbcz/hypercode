// Interned names. Tags, attributes, classes and CSS identifiers are compared as integers.
package dom

import "base:runtime"
import "core:hash"
import "core:mem"
import "core:strings"

// 0 is the empty string. Atoms live until the process ends, except those that only serve as element ids: list rows have ever new
// ids. Main thread only.
Atom :: distinct u32

@(private = "file")
Atom_Table :: struct {
	ids:   map[string]Atom,
	names: [dynamic]string,
	lower: [dynamic]Atom, // 0 = not computed
	uses:  [dynamic]i32, // elements that hold an atom created by id_atom; 0 = permanent
	caps:  [dynamic]i32, // bytes allocated for the name
	free:  [dynamic]Atom,
}

@(private = "file")
atoms: Atom_Table

// Lists shared by computed styles. Interned values are never freed, so equality is pointer equality.
@(private = "file")
lists: map[u64][dynamic][]u8

@(private)
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

@(private = "file")
atoms_init :: proc() {
	atoms.ids = make(map[string]Atom, 1024, heap())
	atoms.names = make([dynamic]string, 0, 1024, heap())
	atoms.lower = make([dynamic]Atom, 0, 1024, heap())
	atoms.uses = make([dynamic]i32, 0, 1024, heap())
	atoms.caps = make([dynamic]i32, 0, 1024, heap())
	atoms.free.allocator = heap()
	append(&atoms.names, "")
	append(&atoms.lower, Atom(0))
	append(&atoms.uses, 0)
	append(&atoms.caps, 0)
	atoms.ids[""] = 0
}

// Interns `s`; the text is copied when it is new.
atom :: proc(s: string) -> Atom {
	if atoms.ids == nil do atoms_init()
	if id, ok := atoms.ids[s]; ok {
		atoms.uses[id] = 0 // now known by name: permanent
		return id
	}
	id := Atom(len(atoms.names))
	name := strings.clone(s, heap())
	append(&atoms.names, name)
	append(&atoms.lower, Atom(0))
	append(&atoms.uses, 0)
	append(&atoms.caps, i32(len(name)))
	atoms.ids[name] = id
	return id
}

// Atom for an element id, counted per holder. Nothing but the element may keep it.
@(private)
id_atom :: proc(s: string) -> Atom {
	if atoms.ids == nil do atoms_init()
	if id, ok := atoms.ids[s]; ok do return id_atom_retain(id)
	id: Atom
	if len(atoms.free) > 0 do id = pop(&atoms.free)
	else {
		id = Atom(len(atoms.names))
		append(&atoms.names, "")
		append(&atoms.lower, Atom(0))
		append(&atoms.uses, 0)
		append(&atoms.caps, 0)
	}
	buf := raw_data(atoms.names[id])
	if int(atoms.caps[id]) < len(s) {
		capacity := (len(s) + 31) &~ 31
		block, _ := mem.alloc_bytes(capacity, 1, heap())
		if atoms.caps[id] > 0 do free(buf, heap())
		buf = raw_data(block)
		atoms.caps[id] = i32(capacity)
	}
	mem.copy(buf, raw_data(s), len(s))
	atoms.names[id] = string(buf[:len(s)])
	atoms.lower[id] = 0
	atoms.uses[id] = 1
	atoms.ids[atoms.names[id]] = id
	return id
}

@(private)
id_atom_retain :: proc(id: Atom) -> Atom {
	if atoms.uses[id] > 0 do atoms.uses[id] += 1
	return id
}

@(private)
id_atom_release :: proc(id: Atom) {
	if atoms.ids == nil || atoms.uses[id] == 0 do return
	atoms.uses[id] -= 1
	if atoms.uses[id] > 0 do return
	delete_key(&atoms.ids, atoms.names[id])
	append(&atoms.free, id)
}

// Finds an existing atom without creating one. Compare it, do not store it: see Atom.
atom_find :: proc(s: string) -> (id: Atom, ok: bool) {
	if atoms.ids == nil do atoms_init()
	return atoms.ids[s]
}

// The returned string is valid forever; that of an element id until the id changes.
atom_string :: proc(a: Atom) -> string {
	if atoms.ids == nil do atoms_init()
	return atoms.names[a]
}

@(private)
atom_lower :: proc(a: Atom) -> Atom {
	if a == 0 do return 0
	if l := atoms.lower[a]; l != 0 do return l
	name := atoms.names[a]
	l := a
	for i in 0 ..< len(name) do if name[i] >= 'A' && name[i] <= 'Z' {
		l = atom(strings.to_lower(name, context.temp_allocator))
		break
	}
	atoms.lower[a] = l
	return l
}

@(private)
hash_string :: proc(s: string) -> u64 {return hash.fnv64a(transmute([]u8)s)}

@(private)
hash_mix :: proc(a, b: u64) -> u64 {return (a ~ b) * 0x100000001b3 ~ (a >> 29)}

// Returns a permanent copy of `items`. Elements must be plain data with zeroed padding.
@(private)
intern_list :: proc(items: []$T) -> []T {
	if len(items) == 0 do return nil
	bytes := mem.slice_to_bytes(items)
	key := hash_mix(hash.fnv64a(bytes), u64(size_of(T)))
	if lists == nil do lists = make(map[u64][dynamic][]u8, 256, heap())
	bucket, found := &lists[key]
	if !found {
		lists[key] = make([dynamic][]u8, 0, 1, heap())
		bucket = &lists[key]
	}
	for b in bucket do if len(b) == len(bytes) && mem.compare(b, bytes) == 0 {
		return mem.slice_data_cast([]T, b)
	}
	copy_, _ := mem.alloc_bytes(len(bytes), max(align_of(T), 8), heap())
	copy(copy_, bytes)
	append(bucket, copy_)
	return mem.slice_data_cast([]T, copy_)
}

@(private)
intern_one :: proc(value: $T) -> ^T {
	v := value
	return &intern_list(([^]T)(&v)[:1])[0]
}
