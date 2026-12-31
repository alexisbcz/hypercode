// .vsix files: opening one with all checks, and unpacking it into the folder of extensions. Nothing of it is run. For worker threads.
package extensions

import "base:intrinsics"
import "base:runtime"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:os"
import "core:strings"

@(private = "file")
MAX_FILE :: 256 * 1024 * 1024 // extensions bring programs
@(private = "file")
MAX_TOTAL :: 1024 * 1024 * 1024
@(private = "file")
ROOT :: "extension/"

// Lives in its own arena: vsix_destroy.
Vsix :: struct {
	arena:    runtime.Arena,
	bytes:    []u8, // of the heap, owned
	files:    []Vsix_File, // below "extension/"
	manifest: Manifest,
}

Vsix_File :: struct {
	path:  string, // relative to the folder of the extension
	entry: Zip_Entry,
}

vsix_destroy :: proc(v: ^Vsix) {
	if v == nil do return
	delete(v.bytes, heap())
	runtime.arena_destroy(&v.arena)
	free(v, heap())
}

vsix_open_file :: proc(path: string) -> (v: ^Vsix, problem: string) {
	info, err := os.stat(path, context.temp_allocator)
	if err != nil || info.type != .Regular do return nil, "The file cannot be read."
	if info.size > MAX_ARCHIVE do return nil, "The file is too large."
	bytes, read_err := os.read_entire_file(path, heap())
	if read_err != nil {
		delete(bytes, heap())
		return nil, "The file cannot be read."
	}
	return vsix_open(bytes)
}

// Checks every name before anything is unpacked, and reads the manifest. Takes the bytes (of the heap) over, also when it fails.
// `problem` is for people, a constant or in the temp allocator.
vsix_open :: proc(bytes: []u8) -> (^Vsix, string) {
	v := new(Vsix, heap())
	v.bytes = bytes
	v.arena.backing_allocator = heap()
	if problem := read(v); problem != "" {
		vsix_destroy(v)
		return nil, problem
	}
	return v, ""
}

@(private = "file")
read :: proc(v: ^Vsix) -> (problem: string) {
	bytes := v.bytes
	a := runtime.arena_allocator(&v.arena)
	entries, broken := zip_entries(bytes, context.temp_allocator)
	if broken != "" do return broken
	files := make([dynamic]Vsix_File, a)
	seen := make(map[string]bool, context.temp_allocator) // in lower case, as the disk sees names
	total := 0
	manifest, nls := -1, -1
	for e in entries {
		// One bad name, and nothing of the archive is used: no tool for making extensions writes such names
		if why := relative_path_problem(strings.trim_suffix(e.name, "/")); why != "" do return joined("The archive is not safe: an entry ", why, ".")
		if e.is_link do return "The archive is not safe: it has links in it."
		if e.is_folder || !strings.has_prefix(e.name, ROOT) do continue
		path, ok := resolve_in_package("", e.name[len(ROOT):]) // "a//b" and "./a" are one name each
		if !ok do return "The archive is damaged: a file has no name."
		key := strings.to_lower(path, context.temp_allocator)
		if key in seen do return joined("The archive is damaged: it has the file '", path, "' twice.")
		seen[key] = true
		total += e.size
		if e.size > MAX_FILE || total > MAX_TOTAL do return "The extension is too large."
		switch path {
		case "package.json": manifest = len(files)
		case "package.nls.json": nls = len(files)
		}
		append(&files, Vsix_File{strings.clone(path, a), e})
	}
	v.files = files[:]
	if manifest < 0 do return "The file is no VS Code extension."
	text, why := zip_read(bytes, files[manifest].entry, context.temp_allocator, MAX_MANIFEST)
	if why != "" do return joined("The file package.json ", why, ".")
	texts: []u8
	if nls >= 0 do texts, _ = zip_read(bytes, files[nls].entry, context.temp_allocator, MAX_MANIFEST)
	v.manifest, problem = manifest_parse(string(text), string(texts), a)
	return
}

// Unpacks into a hidden folder and puts it in the place of "publisher.name-version"; then the other versions go. `folder` is the name of the
// new entry, in the temp allocator. Counts the files in `state`.
vsix_install :: proc(v: ^Vsix, extensions: string, state: ^Task_State = nil) -> (folder: string, problem: string) {
	if err := os.make_directory_all(extensions, FOLDER_MODE); err != nil && err != .Exist do return "", "The folder of the extensions cannot be written."
	remove_leftovers(extensions)
	name := joined(v.manifest.id, "-", plain_version(v.manifest.version))
	target := hidden_name(extensions)
	if os.make_directory(target, FOLDER_MODE) != nil do return "", "The folder of the extensions cannot be written."
	done := false
	defer if !done do os.remove_all(target)
	if state != nil {
		intrinsics.atomic_store(&state.received, 0)
		intrinsics.atomic_store(&state.total, i64(len(v.files)))
	}
	made := make(map[string]bool, context.temp_allocator)
	for f in v.files {
		if task_is_cancelled(state) do return "", http_failure_text(.Cancelled)
		if relative_path_problem(f.path) != "" do return "", joined("'", f.path, "' cannot be written.") // was tested; here it matters
		if slash := strings.last_index_byte(f.path, '/'); slash >= 0 && f.path[:slash] not_in made {
			if err := os.make_directory_all(joined(target, "/", f.path[:slash]), FOLDER_MODE); err != nil && err != .Exist do return "", joined("'", f.path, "' cannot be written.")
			made[f.path[:slash]] = true
		}
		full := joined(target, "/", f.path)
		if os.exists(full) do return "", joined("The archive is damaged: it has the file '", f.path, "' twice.") // names that only the disk finds equal
		data, why := zip_read(v.bytes, f.entry, heap(), MAX_FILE)
		if why != "" do return "", joined("The file '", f.path, "' of the extension ", why, ".")
		err := os.write_entire_file(full, data, PROGRAM_MODE if f.entry.is_program else FILE_MODE)
		delete(data, heap())
		if err != nil do return "", joined("'", f.path, "' cannot be written.")
		if state != nil do intrinsics.atomic_add(&state.received, 1)
	}

	place := joined(extensions, "/", name)
	old := ""
	if _, err := os.lstat(place, context.temp_allocator); err == nil {
		old = hidden_name(extensions)
		if os.rename(place, old) != nil do return "", "The old version cannot be replaced."
	}
	if os.rename(target, place) != nil {
		if old != "" do os.rename(old, place)
		return "", "The folder of the extensions cannot be written."
	}
	done = true
	if old != "" do remove_entry(old)
	remove_versions(extensions, v.manifest.id, name)
	return name, ""
}

@(private)
FOLDER_MODE :: os.Permissions{.Read_User, .Write_User, .Execute_User, .Read_Group, .Execute_Group, .Read_Other, .Execute_Other}
@(private)
FILE_MODE :: os.Permissions{.Read_User, .Write_User, .Read_Group, .Read_Other}
@(private)
PROGRAM_MODE :: FOLDER_MODE

// Compares with the text of a .sha256 file: 64 hexadecimal digits, maybe with a file name behind them.
sha256_matches :: proc(bytes: []u8, expected: string) -> bool {
	text := strings.trim_space(expected)
	if len(text) < 64 || len(text) > 64 && text[64] != ' ' && text[64] != '\t' && text[64] != '\n' && text[64] != '\r' do return false
	digest := hash.hash_bytes(.SHA256, bytes, context.temp_allocator)
	actual, _ := hex.encode(digest, context.temp_allocator)
	return strings.equal_fold(string(actual), text[:64])
}
