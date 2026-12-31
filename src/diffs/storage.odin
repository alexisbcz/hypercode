// Ported from pierre/packages/diffs/src/utils/{cloneFileDiffMetadata.ts,detachString.ts,setLanguageOverride.ts} (Apache-2.0)
// Memory of files and diffs. JavaScript shares strings and arrays freely; here they live in reference-counted arenas.
//
// - File_Contents and File_Diff_Metadata are heap objects with a count. `_create` and the parsers return them with a
//   count of 1; `_retain` adds one, `_release` drops one and frees at 0. Counting is atomic: jobs hold their own references.
// - Their text and arrays live in a Storage. Several objects can share one (all files of a patch, a resolved diff and its
//   source). A Storage keeps the storages alive that its text points into.
// - The contents of a Storage never change once the object that was built in it is visible to others.
package diffs

import "base:intrinsics"
import "base:runtime"
import "hc:base"

Storage :: struct {
	refs:  int, // atomic
	arena: runtime.Arena,
	deps:  [dynamic]^Storage, // storages that text in this one points into
}

storage_create :: proc() -> ^Storage {
	s := new(Storage, runtime.heap_allocator())
	s.refs = 1
	s.arena.backing_allocator = runtime.heap_allocator()
	s.arena.minimum_block_size = 4096
	s.deps.allocator = runtime.heap_allocator()
	return s
}

storage_retain :: proc(s: ^Storage) -> ^Storage {
	if s != nil do intrinsics.atomic_add(&s.refs, 1)
	return s
}

storage_release :: proc(s: ^Storage) {
	if s == nil || intrinsics.atomic_sub(&s.refs, 1) != 1 do return
	for dep in s.deps do storage_release(dep)
	delete(s.deps)
	runtime.arena_destroy(&s.arena)
	free(s, runtime.heap_allocator())
}

// Only for the thread that is building the storage.
storage_allocator :: proc(s: ^Storage) -> runtime.Allocator {
	return runtime.arena_allocator(&s.arena)
}

// Keeps `dep` alive for as long as `s` lives.
storage_add_dependency :: proc(s, dep: ^Storage) {
	if dep == nil || dep == s do return
	for existing in s.deps do if existing == dep do return
	append(&s.deps, storage_retain(dep))
}

// ---------------------------------------------------------------------------------------------------------------------
// Files

// Copies everything. The caller owns one reference.
file_contents_create :: proc(name: string, contents: string16, lang := "", header := "", cache_key := "") -> ^File_Contents {
	s := storage_create()
	a := storage_allocator(s)
	f := new(File_Contents, runtime.heap_allocator())
	f^ = {
		name      = base.text_clone(name, a),
		contents  = base.text_clone(contents, a),
		lang      = base.text_clone(lang, a),
		header    = base.text_clone(header, a),
		cache_key = base.text_clone(cache_key, a),
		refs      = 1,
		storage   = s,
	}
	return f
}

// Like file_contents_create for UTF-8 text, such as a file read from disk.
file_contents_create_utf8 :: proc(name: string, contents: string, lang := "", header := "", cache_key := "") -> ^File_Contents {
	s := storage_create()
	a := storage_allocator(s)
	f := new(File_Contents, runtime.heap_allocator())
	f^ = {
		name      = base.text_clone(name, a),
		contents  = base.string_to_utf16(contents, a),
		lang      = base.text_clone(lang, a),
		header    = base.text_clone(header, a),
		cache_key = base.text_clone(cache_key, a),
		refs      = 1,
		storage   = s,
	}
	return f
}

// nil stays nil. Only for files from file_contents_create.
file_contents_retain :: proc(f: ^File_Contents) -> ^File_Contents {
	if f == nil do return nil
	before := intrinsics.atomic_add(&f.refs, 1)
	assert(before > 0, "File_Contents that are kept must come from file_contents_create")
	return f
}

file_contents_release :: proc(f: ^File_Contents) {
	if f == nil || intrinsics.atomic_sub(&f.refs, 1) != 1 do return
	storage_release(f.storage)
	free(f, runtime.heap_allocator())
}

// The text of `f`, valid as long as `s`: shared when `f` is managed, else copied.
storage_share_contents :: proc(s: ^Storage, f: ^File_Contents) -> string16 {
	if f.storage != nil {
		storage_add_dependency(s, f.storage)
		return f.contents
	}
	return base.text_clone(f.contents, storage_allocator(s))
}

// ---------------------------------------------------------------------------------------------------------------------
// Diffs

// A new diff object with one reference. Takes over the caller's reference to `storage`.
file_diff_create :: proc(data: File_Diff_Metadata, storage: ^Storage) -> ^File_Diff_Metadata {
	d := new(File_Diff_Metadata, runtime.heap_allocator())
	d^ = data
	d.refs = 1
	d.storage = storage
	return d
}

// nil stays nil.
file_diff_retain :: proc(d: ^File_Diff_Metadata) -> ^File_Diff_Metadata {
	if d == nil do return nil
	before := intrinsics.atomic_add(&d.refs, 1)
	assert(before > 0, "a released File_Diff_Metadata was retained")
	return d
}

file_diff_release :: proc(d: ^File_Diff_Metadata) {
	if d == nil || intrinsics.atomic_sub(&d.refs, 1) != 1 do return
	storage_release(d.storage)
	free(d, runtime.heap_allocator())
}

// A copy that shares the text and arrays. Hydration may replace the fields of `d` afterwards without touching the copy,
// so this is what jobs read. The caller owns one reference.
file_diff_snapshot :: proc(d: ^File_Diff_Metadata) -> ^File_Diff_Metadata {
	return file_diff_create(d^, storage_retain(d.storage))
}

// Copies the hunks and their content lists.
clone_hunks :: proc(hunks: []Hunk, allocator := context.allocator) -> []Hunk {
	out := make([]Hunk, len(hunks), allocator)
	for hunk, i in hunks {
		out[i] = hunk
		out[i].hunk_content = make([]Hunk_Content, len(hunk.hunk_content), allocator)
		copy(out[i].hunk_content, hunk.hunk_content)
	}
	return out
}

// setLanguageOverride: the same file or diff with another highlighting language. The caller owns one reference.
set_language_override :: proc {
	set_file_language_override,
	set_diff_language_override,
}

set_file_language_override :: proc(f: ^File_Contents, lang: Supported_Languages) -> ^File_Contents {
	return file_contents_create(f.name, f.contents, lang, f.header, f.cache_key)
}

set_diff_language_override :: proc(d: ^File_Diff_Metadata, lang: Supported_Languages) -> ^File_Diff_Metadata {
	s := storage_create()
	storage_add_dependency(s, d.storage)
	out := file_diff_create(d^, s)
	out.lang = base.text_clone(lang, storage_allocator(s))
	return out
}
