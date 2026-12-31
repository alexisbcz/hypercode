// Reading and writing text files without ever losing one. Behaviour follows vscode/src/vs/workbench/services/textfile and
// platform/files (MIT); the way files are replaced is our own. The system calls are in text_file_io_posix.odin and the files of the systems.
//
// Everything runs in jobs of the thread pool. A File_Stamp says which state of the file on disk the text belongs to; a save names the
// stamp that it expects, and does not touch a file that has another one.
package workbench

import "base:runtime"
import "core:fmt"
import "core:hash/xxhash"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"

// A state of a file on disk. The zero value: there is no file.
File_Stamp :: struct {
	exists: bool,
	device: u64,
	inode:  u64,
	size:   i64,
	mtime:  i64, // nanoseconds
	digest: u128, // of the bytes; 0 = not known
}

Text_File_Error_Kind :: enum u8 {
	None,
	Not_Found,
	Is_Directory,
	Not_Regular, // a device, a pipe ...
	Too_Large, // more than the limit of the request
	Binary,
	Modified_Since, // the file on disk is not the one that was expected
	Write_Locked, // read-only, but we own it, so that it can be unlocked
	No_Permission,
	No_Space,
	Cancelled,
	Other,
}

Text_File_Error :: struct {
	kind:    Text_File_Error_Kind,
	message: string, // owned by the request
}

Text_File_Read :: struct {
	// Input
	path:           string, // owned
	encoding:       Maybe(ec.Text_File_Encoding), // nil = detect
	limit:          i64, // bytes; 0 = none
	accept_binary:  bool,
	// Output
	error:          Text_File_Error,
	stamp:          File_Stamp,
	factory:        ec.Piece_Tree_Text_Buffer_Factory, // the receiver takes it and sets has_text to false
	has_text:       bool,
	used_encoding:  ec.Text_File_Encoding,
	has_invalid_bytes: bool,
	is_writable:    bool,
	// Reply
	data:           rawptr,
	done:           proc(data: rawptr, read: ^Text_File_Read), // main thread; the request is freed afterwards
	job:            base.Job_Id,
}

Text_File_Write :: struct {
	// Input
	path:           string, // owned
	snapshot:       ec.Text_Snapshot, // taken over
	encoding:       ec.Text_File_Encoding,
	expected:       File_Stamp, // the state that the text is based on
	overwrite:      bool, // whatever is there; the user has agreed
	unlock:         bool, // make a read-only file writable first
	// Written and flushed before the file is changed in place, which happens only when it cannot be replaced.
	recovery_path:  string, // owned
	recovery_header: string, // owned
	recovery:       ec.Text_Snapshot, // taken over
	// Output
	error:          Text_File_Error,
	stamp:          File_Stamp,
	in_place:       bool, // the recovery copy was written
	partly_written: bool, // after an error: the file is damaged, `stamp` is its state now
	started:        bool,
	// Reply
	data:           rawptr,
	done:           proc(data: rawptr, write: ^Text_File_Write),
}

@(private)
wb_heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

@(private)
text_file_fail :: proc(e: ^Text_File_Error, kind: Text_File_Error_Kind, format: string, args: ..any) {
	delete(e.message, wb_heap())
	e.kind = kind
	e.message = fmt.aprintf(format, ..args, allocator = wb_heap())
}

@(private = "file")
snapshot_destroy :: proc(s: ^ec.Text_Snapshot) {
	if s.destroy != nil do s.destroy(s.data)
	s^ = {}
}

// Copies the path. Always calls back, also after a cancellation.
text_file_read :: proc(request: Text_File_Read) -> base.Job_Id {
	r := new_clone(request, wb_heap())
	r.path = strings.clone(request.path, wb_heap())
	r.job = base.job_run(r, proc(data: rawptr, job: ^base.Job) {
		context.allocator = wb_heap()
		read_file(cast(^Text_File_Read)data, job)
	}, proc(data: rawptr, cancelled: bool) {
		r := cast(^Text_File_Read)data
		if cancelled && r.error.kind == .None do text_file_fail(&r.error, .Cancelled, "Canceled")
		r.done(r.data, r)
		if r.has_text do ec.piece_tree_text_buffer_factory_destroy(&r.factory)
		delete(r.path, wb_heap())
		delete(r.error.message, wb_heap())
		free(r, wb_heap())
	})
	return r.job
}

@(private = "file")
read_file :: proc(r: ^Text_File_Read, job: ^base.Job) {
	// A file that somebody writes while we read is read again, so that text and stamp belong together
	for attempt in 0 ..< 3 {
		if attempt > 0 do sys_sleep_ms(50 * attempt)
		if read_file_once(r, job) do return
	}
	if r.error.kind == .None do text_file_fail(&r.error, .Other, "The file keeps changing while it is read.")
}

@(private = "file")
READ_CHUNK :: 256 * 1024

// false = the file changed meanwhile.
@(private = "file")
read_file_once :: proc(r: ^Text_File_Read, job: ^base.Job) -> (finished: bool) {
	fd, before, ok := sys_open_for_read(r.path, &r.error)
	if !ok do return true
	defer sys_close(fd)
	if r.limit > 0 && before.size > r.limit {
		r.stamp = before
		text_file_fail(&r.error, .Too_Large, "The file is too large to open (%d MB).", before.size / (1024 * 1024))
		return true
	}
	decoder: ec.Text_File_Decoder
	ec.text_file_decoder_init(&decoder, r.encoding, wb_heap())
	keep := false
	defer if !keep do ec.text_file_decoder_destroy(&decoder)

	state, _ := xxhash.XXH3_create_state(wb_heap())
	defer xxhash.XXH3_destroy_state(state, wb_heap())
	xxhash.XXH3_128_reset(state)
	buffer := make([]u8, READ_CHUNK, wb_heap())
	defer delete(buffer, wb_heap())
	total: i64
	for {
		if base.job_is_cancelled(job) {
			text_file_fail(&r.error, .Cancelled, "Canceled")
			return true
		}
		n, read_ok := sys_read(fd, buffer, &r.error)
		if !read_ok do return true
		if n == 0 do break
		total += i64(n)
		if r.limit > 0 && total > r.limit {
			r.stamp = before
			text_file_fail(&r.error, .Too_Large, "The file is too large to open.")
			return true
		}
		xxhash.XXH3_128_update(state, buffer[:n])
		ec.text_file_decoder_write(&decoder, buffer[:n])
		if decoder.seems_binary && !r.accept_binary do break
	}
	r.stamp = before
	if decoder.seems_binary && !r.accept_binary {
		text_file_fail(&r.error, .Binary, "The file is binary or uses an unsupported text encoding.")
		return true
	}
	after, after_ok := sys_stamp_of(fd)
	if !after_ok || after != before || total != before.size do return false
	// A replaced file has another inode: the path must still lead to what we read
	if at_path, there := sys_stamp_at(r.path); !there || at_path != before do return false

	keep = true
	r.factory = ec.text_file_decoder_finish(&decoder)
	if decoder.seems_binary && !r.accept_binary { // short files are examined at the end
		ec.piece_tree_text_buffer_factory_destroy(&r.factory)
		text_file_fail(&r.error, .Binary, "The file is binary or uses an unsupported text encoding.")
		return true
	}
	r.has_text = true
	r.used_encoding, r.has_invalid_bytes = decoder.encoding, decoder.has_invalid_bytes
	r.stamp.digest = digest_or_one(u128(xxhash.XXH3_128_digest(state)))
	r.is_writable = sys_is_writable(r.path)
	return true
}

@(private = "file")
digest_or_one :: proc(digest: u128) -> u128 {return digest if digest != 0 else 1}

@(private)
digest_of_bytes :: proc(bytes: []u8) -> u128 {return digest_or_one(u128(xxhash.XXH3_128(bytes)))}

// Copies the strings and takes over the snapshots. Always calls back, and cannot be cancelled.
text_file_write :: proc(request: Text_File_Write) {
	w := new_clone(request, wb_heap())
	w.path = strings.clone(request.path, wb_heap())
	w.recovery_path = strings.clone(request.recovery_path, wb_heap())
	w.recovery_header = strings.clone(request.recovery_header, wb_heap())
	work :: proc(w: ^Text_File_Write) {
		context.allocator = wb_heap()
		w.started = true
		// All bytes first: whatever goes wrong here has not touched the disk
		bytes := encode_all(w.snapshot, w.encoding)
		w.snapshot = {}
		defer delete(bytes)
		sys_replace_file(w, bytes)
	}
	base.job_run(w, proc(data: rawptr, _: ^base.Job) {work(cast(^Text_File_Write)data)}, proc(data: rawptr, _: bool) {
		w := cast(^Text_File_Write)data
		// The end of the application skips jobs that have not started. A save is not optional
		if !w.started do work(w)
		w.done(w.data, w)
		snapshot_destroy(&w.snapshot)
		snapshot_destroy(&w.recovery)
		delete(w.path, wb_heap())
		delete(w.recovery_path, wb_heap())
		delete(w.recovery_header, wb_heap())
		delete(w.error.message, wb_heap())
		free(w, wb_heap())
	})
}

// Takes over the snapshot.
@(private = "file")
encode_all :: proc(snapshot: ec.Text_Snapshot, encoding: ec.Text_File_Encoding) -> []u8 {
	encoder := ec.text_file_encoder_create(snapshot, encoding, wb_heap())
	defer ec.text_file_encoder_destroy(encoder)
	out := make([dynamic]u8, wb_heap())
	for chunk := ec.text_file_encoder_read(encoder); chunk != nil; chunk = ec.text_file_encoder_read(encoder) do append(&out, ..chunk)
	return out[:]
}

// ---------------------------------------------------------------------------------------------------------------------
// Backups: one line of JSON, then the text as UTF-16 LE, which keeps every unit. They are replaced atomically as well.

// Takes the text from the snapshot, which stays with the caller. Any thread.
@(private)
backup_write_now :: proc(path, header: string, snapshot: ec.Text_Snapshot, error: ^Text_File_Error) -> bool {
	out := make([dynamic]u8, wb_heap())
	defer delete(out)
	append(&out, header)
	append(&out, '\n')
	for {
		chunk, ok := snapshot.read(snapshot.data)
		if !ok do break
		for unit in base.text_units(chunk) do append(&out, u8(unit), u8(unit >> 8))
	}
	return sys_write_private_file(path, out[:], error)
}

// Both results are owned by the caller.
@(private)
backup_read_now :: proc(path: string, allocator: runtime.Allocator) -> (header: string, text: []u16, ok: bool) {
	error: Text_File_Error
	defer delete(error.message, wb_heap())
	bytes := sys_read_whole(path, &error) or_return
	defer delete(bytes, wb_heap())
	end := strings.index_byte(string(bytes), '\n')
	if end < 0 do return
	body := bytes[end + 1:]
	if len(body) % 2 != 0 do return
	text = make([]u16, len(body) / 2, allocator)
	for &unit, i in text do unit = u16(body[2 * i]) | u16(body[2 * i + 1]) << 8
	return strings.clone(string(bytes[:end]), allocator), text, true
}

// Only the line of JSON, owned by the caller.
@(private)
backup_read_header :: proc(path: string, allocator: runtime.Allocator) -> (header: string, ok: bool) {
	error: Text_File_Error
	defer delete(error.message, wb_heap())
	fd, _ := sys_open_for_read(path, &error) or_return
	defer sys_close(fd)
	out := make([dynamic]u8, allocator)
	buffer: [4096]u8
	for len(out) < 1024 * 1024 {
		n := sys_read(fd, buffer[:], &error) or_return
		if n == 0 do return
		if end := strings.index_byte(string(buffer[:n]), '\n'); end >= 0 {
			append(&out, ..buffer[:end])
			return string(out[:]), true
		}
		append(&out, ..buffer[:n])
	}
	return
}
