// Written for Hypercode; behaviour follows vscode/extensions/git/src/{fileSystemProvider,uri}.ts (MIT)
// Files as they are in the index or in a commit, as documents with the scheme "git": the path is that of the file on the disk and
// the query says which version.
package wb_scm

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:unicode/utf16"
import "core:unicode/utf8"
import "hc:base"
import wb "hc:workbench"

// Versions besides the name of a commit.
VERSION_INDEX :: "~"
VERSION_BASE :: ":1" // the stages of a conflict
VERSION_OURS :: ":2"
VERSION_THEIRS :: ":3"

// Larger files are not shown.
@(private)
MAX_FILE_BYTES :: 50 * 1024 * 1024

// `path` is absolute.
git_uri :: proc(path, version: string, allocator := context.temp_allocator) -> base.Uri {
	file := base.uri_file(path, context.temp_allocator)
	return base.uri_clone(base.Uri{scheme = GIT_SCHEME, path = file.path, query = version}, allocator)
}

// The name of the object for git, or "" for a version that could be taken for an option.
@(private)
object_name :: proc(version, relative: string) -> string {
	switch version {
	case VERSION_INDEX: return fmt.tprintf(":0:%s", relative)
	case VERSION_BASE, VERSION_OURS, VERSION_THEIRS: return fmt.tprintf("%s:%s", version, relative)
	}
	if version == "" || version[0] == '-' || version[0] == ':' do return ""
	return fmt.tprintf("%s:%s", version, relative)
}

@(private)
flow_read_version :: proc(f: ^Flow, version, relative: string) -> (bytes: []u8, ok: bool) {
	name := object_name(version, relative)
	if name == "" do return nil, false
	r := flow_git(f, {lane = .Read, max_output = MAX_FILE_BYTES}, "cat-file", "blob", name)
	return r.stdout, r.ok
}

@(private = "file")
Provide :: struct {
	promise:           ^base.Promise(string16),
	version, relative: string,
	text:              string16,
	is_binary:         bool,
}

@(private)
provide_revision :: proc(data: rawptr, _: ^wb.Workbench, resource: base.Uri) -> ^base.Promise(string16) {
	s := cast(^Scm)data
	path := base.uri_fs_path(base.Uri{scheme = "file", path = resource.path}, context.temp_allocator)
	r := scm_repository_of_path(s, path)
	if r == nil do return base.promise_rejected(string16, base.error_create("The repository of this file is not open."))
	relative, _ := repository_relative(r, path)
	f := flow_create(s, r, proc(f: ^Flow) {
		a := cast(^Provide)f.data
		// A file that does not exist in this version is empty: that is what a comparison with it needs
		bytes, _ := flow_read_version(f, a.version, a.relative)
		a.is_binary = bytes_are_binary(bytes)
		if !a.is_binary do a.text = decode_bytes(bytes, f.allocator)
	}, proc(f: ^Flow) {
		a := cast(^Provide)f.data
		switch {
		case flow_is_cancelled(f): base.promise_reject(a.promise, base.cancellation_error())
		case a.is_binary: base.promise_reject(a.promise, base.error_create("The file is binary."))
		case:
			copied := make([]u16, len(a.text), wb.sh_heap())
			copy(copied, transmute([]u16)a.text)
			base.promise_resolve(a.promise, string16(copied))
		}
		base.promise_release(a.promise)
	})
	f.is_quiet = true
	a := flow_args(f, Provide)
	a.version, a.relative = flow_text(f, resource.query), flow_text(f, relative)
	a.promise = base.promise_create(string16, proc(text: string16) {base.text_delete_utf16(text, wb.sh_heap())})
	result := base.promise_retain(a.promise)
	flow_start(f)
	return result
}

// The index and HEAD can mean something else now.
@(private)
revisions_changed :: proc(s: ^Scm, r: ^Repository) {
	files := wb.editors_of(s.w).files
	list := make([dynamic]base.Uri, context.temp_allocator)
	for f in files.list {
		if f.resource.scheme != GIT_SCHEME || !path_is_inside(f.resource.path, r.root) do continue
		if strings.has_prefix(f.resource.query, ":") || f.resource.query == VERSION_INDEX || f.resource.query == "HEAD" do append(&list, base.uri_clone(f.resource, context.temp_allocator))
	}
	for uri in list do wb.text_files_refresh_virtual(files, uri)
}

// Like git: a zero byte near the start.
@(private)
bytes_are_binary :: proc(bytes: []u8) -> bool {
	if len(bytes) >= 2 && (bytes[0] == 0xFF && bytes[1] == 0xFE || bytes[0] == 0xFE && bytes[1] == 0xFF) do return false
	for b in bytes[:min(len(bytes), 8000)] do if b == 0 do return true
	return false
}

// UTF-8, or UTF-16 with a byte order mark. The mark is not part of the text.
@(private)
decode_bytes :: proc(bytes: []u8, allocator: runtime.Allocator) -> string16 {
	rest := bytes
	if len(rest) >= 2 && (rest[0] == 0xFF && rest[1] == 0xFE || rest[0] == 0xFE && rest[1] == 0xFF) {
		is_little := rest[0] == 0xFF
		rest = rest[2:]
		units := make([]u16, len(rest) / 2, allocator)
		for &unit, i in units do unit = u16(rest[2 * i + (0 if is_little else 1)]) | u16(rest[2 * i + (1 if is_little else 0)]) << 8
		return string16(units)
	}
	if len(rest) >= 3 && rest[0] == 0xEF && rest[1] == 0xBB && rest[2] == 0xBF do rest = rest[3:]
	units := make([]u16, len(rest), allocator) // never more units than bytes
	n := 0
	for len(rest) > 0 {
		if rest[0] < 0x80 {
			units[n] = u16(rest[0])
			n += 1
			rest = rest[1:]
			continue
		}
		c, size := utf8.decode_rune(rest)
		rest = rest[max(size, 1):]
		if c >= 0x10000 {
			high, low := utf16.encode_surrogate_pair(c)
			units[n], units[n + 1] = u16(high), u16(low)
			n += 2
		} else {
			units[n] = u16(c)
			n += 1
		}
	}
	return string16(units[:n])
}
