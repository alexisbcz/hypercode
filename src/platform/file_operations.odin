// Ported from vscode/src/vs/platform/files/common/fileService.ts (MIT): the part that runs on worker threads
package platform

import "core:bytes"
import "core:slice"
import "core:strings"
import "core:sync"
import "hc:base"

// context.allocator is the platform heap here, and context.temp_allocator is emptied after every job.

@(private = "file")
BUFFER_SIZE :: 256 * 1024

@(private = "file")
resource_for_error :: proc(resource: base.Uri) -> string {
	if resource.scheme == base.SCHEMAS_FILE do return base.uri_fs_path(resource, context.temp_allocator)
	return base.uri_to_string(resource, true, context.temp_allocator)
}

@(private = "file")
error_text :: proc(err: base.Error) -> string {
	return base.get_error_message(err)
}

@(private = "file")
message_error :: proc(format: string, args: ..any) -> base.Error {
	return base.error_format(.Error, format, ..args, allocator = heap())
}

// Replaces the message of an error, keeping what it means.
@(private = "file")
wrap_error :: proc(format: string, resource: base.Uri, err: base.Error) -> base.Error {
	if base.is_cancellation_error(err) do return err
	defer base.error_destroy(err)
	return file_operation_error(to_file_operation_result(err), format, resource_for_error(resource), error_text(err))
}

@(private)
provider_for :: proc(provider: ^File_System_Provider, resource: base.Uri) -> (^File_System_Provider, base.Error) {
	if !base.resources_is_absolute_path(resource) {
		return nil, file_operation_error(.File_Invalid_Path, "Unable to resolve filesystem provider with relative file path '%s'", resource_for_error(resource))
	}
	if provider == nil {
		return nil, message_error("ENOPRO: No file system provider found for resource '%s'", base.uri_to_string(resource, allocator = context.temp_allocator))
	}
	return provider, nil
}

@(private = "file")
read_provider_for :: proc(provider: ^File_System_Provider, resource: base.Uri) -> (p: ^File_System_Provider, err: base.Error) {
	p = provider_for(provider, resource) or_return
	if p.capabilities & {.File_Read_Write, .File_Open_Read_Write_Close} == {} {
		return nil, message_error("Filesystem provider for scheme '%s' neither has FileReadWrite, FileReadStream nor FileOpenReadWriteClose capability which is needed for the read operation.", resource.scheme)
	}
	return p, nil
}

@(private = "file")
write_provider_for :: proc(provider: ^File_System_Provider, resource: base.Uri) -> (p: ^File_System_Provider, err: base.Error) {
	p = provider_for(provider, resource) or_return
	if p.capabilities & {.File_Read_Write, .File_Open_Read_Write_Close} == {} {
		return nil, message_error("Filesystem provider for scheme '%s' neither has FileReadWrite nor FileOpenReadWriteClose capability which is needed for the write operation.", resource.scheme)
	}
	return p, fs_throw_if_readonly(p, resource)
}

@(private)
fs_throw_if_readonly :: proc(provider: ^File_System_Provider, resource: base.Uri) -> base.Error {
	if .Readonly not_in provider.capabilities do return nil
	return file_operation_error(.File_Permission_Denied, "Unable to modify read-only file '%s'", resource_for_error(resource))
}

@(private = "file")
throw_if_file_is_readonly :: proc(resource: base.Uri, stat: Provider_Stat) -> base.Error {
	if .Readonly not_in stat.permissions do return nil
	return file_operation_error(.File_Permission_Denied, "Unable to modify read-only file '%s'", resource_for_error(resource))
}

@(private = "file")
throw_if_cancelled :: proc(job: ^base.Job) -> base.Error {
	return base.cancellation_error() if job != nil && base.job_is_cancelled(job) else nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Resolving

@(private)
to_file_stat :: proc(provider: ^File_System_Provider, resource: base.Uri, stat: Provider_Stat, has_metadata: bool) -> File_Stat {
	return {
		resource = base.uri_clone(resource),
		name = strings.clone(base.resources_basename(resource)),
		is_file = .File in stat.type,
		is_directory = .Directory in stat.type,
		is_symbolic_link = .Symbolic_Link in stat.type,
		has_metadata = has_metadata,
		mtime = stat.mtime,
		ctime = stat.ctime,
		size = stat.size,
		readonly = .Readonly in stat.permissions || .Readonly in provider.capabilities,
		locked = .Locked in stat.permissions,
		executable = .Executable in stat.permissions,
		etag = file_etag(stat.mtime, stat.size) if has_metadata else "",
	}
}

@(private = "file")
Resolver :: struct {
	provider: ^File_System_Provider,
	resource: base.Uri,
	options:  Resolve_File_Options,
	tree:     base.Ternary_Search_Tree(base.Uri, bool),
	has_tree: bool,
}

@(private)
fs_resolve :: proc(p: ^File_System_Provider, resource: base.Uri, options: Resolve_File_Options) -> (result: File_Stat, err: base.Error) {
	provider := provider_for(p, resource) or_return
	stat, stat_err := provider.stat(provider.data, resource)
	if stat_err != nil {
		// Specially handle file not found case as file operation result
		if to_file_system_error_code(stat_err) != .File_Not_Found do return {}, stat_err
		base.error_destroy(stat_err)
		return {}, file_operation_error(.File_Not_Found, "Unable to resolve nonexistent file '%s'", resource_for_error(resource))
	}
	r := Resolver{provider = provider, resource = resource, options = options}
	defer if r.has_tree do base.ternary_search_tree_destroy(&r.tree)
	return resolve_stat(&r, resource, stat, true, -1), nil
}

@(private = "file")
resolve_stat :: proc(r: ^Resolver, resource: base.Uri, stat: Provider_Stat, has_metadata: bool, siblings: int) -> File_Stat {
	should_recurse :: proc(r: ^Resolver, resource: base.Uri, siblings: int) -> bool {
		if !r.has_tree {
			r.has_tree = true
			casing := base.Uri_Predicate{r, proc(data: rawptr, _: base.Uri) -> bool {
				return .Path_Case_Sensitive not_in (cast(^Resolver)data).provider.capabilities
			}}
			r.tree = base.ternary_search_tree_for_uris(bool, casing)
			_ = base.ternary_search_tree_set(&r.tree, r.resource, true)
			for uri in r.options.resolve_to do _ = base.ternary_search_tree_set(&r.tree, uri, true)
		}
		// check for recursive resolving
		if base.ternary_search_tree_get(&r.tree, resource) or_else false do return true
		plain := resource
		plain.query, plain.fragment = "", ""
		if len(base.ternary_search_tree_find_superstr(&r.tree, plain, context.temp_allocator)) > 0 do return true
		// check for resolving single child folders
		return r.options.resolve_single_child_descendants && siblings == 1
	}

	out := to_file_stat(r.provider, resource, stat, has_metadata)
	if !out.is_directory || !should_recurse(r, resource, siblings) do return out
	entries, err := r.provider.readdir(r.provider.data, resource, r.options.max_children)
	limit, has_limit := r.options.max_children.?
	if err != nil {
		defer base.error_destroy(err)
		if has_limit && to_file_system_error_code(err) == .File_Too_Large do out.children_limit_exceeded = true
		else do out.has_children = true // gracefully handle errors, we may not have permissions to read
		return out
	}
	defer directory_entries_destroy(entries)
	if has_limit && len(entries) > limit {
		out.children_limit_exceeded = true
		return out
	}
	children := make([dynamic]File_Stat, 0, len(entries))
	for entry in entries {
		child := base.resources_join_path(resource, entry.name, allocator = context.temp_allocator)
		child_stat := Provider_Stat{type = entry.type}
		if r.options.resolve_metadata {
			full, child_err := r.provider.stat(r.provider.data, child)
			if child_err != nil {
				base.error_destroy(child_err) // can happen e.g. due to permission errors
				continue
			}
			child_stat = full
		}
		append(&children, resolve_stat(r, child, child_stat, r.options.resolve_metadata, len(entries)))
	}
	out.has_children = true
	out.children = children[:]
	return out
}

@(private)
fs_exists :: proc(provider: ^File_System_Provider, resource: base.Uri) -> bool {
	_, err := provider.stat(provider.data, resource)
	base.error_destroy(err)
	return err == nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Writing

@(private)
fs_validate_create :: proc(p: ^File_System_Provider, resource: base.Uri, overwrite: bool) -> base.Error {
	if overwrite do return nil
	provider := provider_for(p, resource) or_return
	if !fs_exists(provider, resource) do return nil
	return file_operation_error(.File_Modified_Since, "Unable to create file '%s' that already exists when overwrite flag is not set", resource_for_error(resource))
}

@(private)
fs_write_file :: proc(op: ^File_Op, job: ^base.Job) -> (result: File_Stat, err: base.Error) {
	provider := write_provider_for(op.source_provider, op.source) or_return
	options := op.write
	if has_atomic_write(provider) && options.atomic_postfix == "" && provider.enforce_atomic_write_file != nil {
		options.atomic_postfix = provider.enforce_atomic_write_file(provider.data, op.source)
	}
	if write_err := write_file(op, provider, options, job); write_err != nil {
		return {}, wrap_error("Unable to write file '%s' (%s)", op.source, write_err)
	}
	append(&op.events, Pending_Event{resource = op.source, operation = .Write})
	return fs_resolve(provider, op.source, {resolve_metadata = true})
}

@(private = "file")
has_atomic_write :: proc(provider: ^File_System_Provider) -> bool {
	return provider.capabilities >= {.File_Read_Write, .File_Atomic_Write}
}

@(private = "file")
write_file :: proc(op: ^File_Op, provider: ^File_System_Provider, options: Write_File_Options, job: ^base.Job) -> (err: base.Error) {
	peeked: [dynamic]u8
	defer delete(peeked)
	content := op.content
	more := false // whether the readable has more than `content`
	if op.readable.read != nil {
		// Consume up to 3 chunks: small files are written in one step.
		for _ in 0 ..< 3 {
			chunk := op.readable.read(op.readable.data)
			more = chunk != nil
			if !more do break
			append(&peeked, ..chunk)
		}
		content = peeked[:]
	}

	stat, exists := validate_write_file(op, provider, options, content, more, job) or_return
	_ = stat
	if !exists do fs_mkdirp(provider, base.resources_dirname(op.source, context.temp_allocator)) or_return

	keyed_locks_wait(&op.shared.locks, op.ticket)
	defer keyed_locks_release(&op.shared.locks, &op.ticket)
	unbuffered := .File_Read_Write in provider.capabilities
	if .File_Open_Read_Write_Close not_in provider.capabilities || unbuffered && (!more || has_atomic_write(provider) && options.atomic_postfix != "") {
		for more {
			chunk := op.readable.read(op.readable.data)
			if chunk == nil do break
			append(&peeked, ..chunk)
			content = peeked[:]
		}
		return provider.write_file(provider.data, op.source, content, {true, true, options.unlock, options.append, options.atomic_postfix})
	}
	fd := provider.open(provider.data, op.source, {write = true, unlock = options.unlock, append = options.append}) or_return
	defer {
		close_err := provider.close(provider.data, fd)
		if err == nil do err = close_err
		else do base.error_destroy(close_err)
	}
	position: i64
	write_buffer(provider, fd, position, content) or_return
	position += i64(len(content))
	for more {
		chunk := op.readable.read(op.readable.data)
		if chunk == nil do break
		write_buffer(provider, fd, position, chunk) or_return
		position += i64(len(chunk))
	}
	return nil
}

@(private = "file")
write_buffer :: proc(provider: ^File_System_Provider, fd: int, position: i64, buffer: []u8) -> base.Error {
	written := 0
	for written < len(buffer) do written += provider.write(provider.data, fd, position + i64(written), buffer[written:]) or_return
	return nil
}

@(private = "file")
validate_write_file :: proc(op: ^File_Op, provider: ^File_System_Provider, options: Write_File_Options, content: []u8, more: bool, job: ^base.Job) -> (stat: Provider_Stat, exists: bool, err: base.Error) {
	name := resource_for_error(op.source)
	if options.unlock && .File_Write_Unlock not_in provider.capabilities {
		return {}, false, message_error("Unable to unlock file '%s' because provider does not support it.", name)
	}
	if options.append && .File_Append not_in provider.capabilities {
		return {}, false, file_operation_error(.File_Permission_Denied, "Filesystem provider for scheme '%s' does not does not support append", name)
	}
	if options.atomic_postfix != "" {
		if .File_Atomic_Write not_in provider.capabilities {
			return {}, false, message_error("Unable to atomically write file '%s' because provider does not support it.", name)
		}
		if .File_Read_Write not_in provider.capabilities {
			return {}, false, message_error("Unable to atomically write file '%s' because provider does not support unbuffered writes.", name)
		}
		if options.unlock do return {}, false, message_error("Unable to unlock file '%s' because atomic write is enabled.", name)
	}
	stat_err: base.Error
	stat, stat_err = provider.stat(provider.data, op.source)
	if stat_err != nil {
		base.error_destroy(stat_err)
		return {}, false, nil // file might not exist
	}
	if .Directory in stat.type {
		return {}, false, file_operation_error(.File_Is_Directory, "Unable to write file '%s' that is actually a directory", name)
	}
	throw_if_file_is_readonly(op.source, stat) or_return
	// Dirty write prevention: if the file on disk has been changed and does not match our expected mtime and etag, we bail out.
	// First, only an mtime that has advanced is an indicator. Second, the sizes are compared through the etag. Third, writing is
	// allowed when the contents are identical.
	mtime, has_mtime := options.mtime.?
	if has_mtime && options.etag != ETAG_DISABLED && mtime < stat.mtime && options.etag != file_etag(mtime, stat.size, context.temp_allocator) {
		if !more && i64(len(content)) == stat.size {
			on_disk, read_err := read_all(provider, op.source, false, job)
			defer delete(on_disk)
			base.error_destroy(read_err)
			if read_err == nil && bytes.equal(on_disk, content) do return stat, true, nil
		}
		return {}, false, file_operation_error(.File_Modified_Since, "File Modified Since")
	}
	return stat, true, nil
}

@(private)
fs_mkdirp :: proc(provider: ^File_System_Provider, folder: base.Uri) -> base.Error {
	e := provider_ext_uri(provider)
	names := make([dynamic]string, context.temp_allocator)
	directory := folder
	// mkdir until we reach root
	for {
		parent := base.resources_dirname(directory, context.temp_allocator)
		if base.ext_uri_is_equal(e, directory, parent) do break
		stat, err := provider.stat(provider.data, directory)
		if err == nil {
			if .Directory in stat.type do break // we have hit a directory that exists -> good
			return message_error("Unable to create folder '%s' that already exists but is not a directory", resource_for_error(directory))
		}
		if to_file_system_error_code(err) != .File_Not_Found do return err
		base.error_destroy(err)
		append(&names, base.resources_basename(directory))
		directory = parent
	}
	#reverse for name in names {
		directory = base.resources_join_path(directory, name, allocator = context.temp_allocator)
		if err := provider.mkdir(provider.data, directory); err != nil {
			// Tolerate that the folder exists by now, to reduce the chances of race conditions
			// (see also https://github.com/microsoft/vscode/issues/89834)
			if to_file_system_error_code(err) != .File_Exists do return err
			base.error_destroy(err)
		}
	}
	return nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Reading

@(private = "file")
validate_read_file :: proc(provider: ^File_System_Provider, resource: base.Uri, options: Read_File_Options) -> (stat: File_Stat, err: base.Error) {
	provider_stat, stat_err := provider.stat(provider.data, resource)
	if stat_err != nil do return {}, stat_err
	name := resource_for_error(resource)
	if .Directory in provider_stat.type {
		return {}, file_operation_error(.File_Is_Directory, "Unable to read file '%s' that is actually a directory", name)
	}
	stat = to_file_stat(provider, resource, provider_stat, true)
	defer if err != nil {
		file_stat_destroy(stat)
		stat = {}
	}
	// Throw if file not modified since (unless disabled)
	if options.etag != ETAG_DISABLED && options.etag == stat.etag {
		return stat, file_operation_error(.File_Not_Modified_Since, "File not modified since")
	}
	return stat, validate_limits(resource, stat.size, options)
}

@(private = "file")
validate_limits :: proc(resource: base.Uri, size: i64, options: Read_File_Options) -> base.Error {
	limit, ok := options.size_limit.?
	if !ok || size <= limit do return nil
	return file_operation_error(.File_Too_Large, "Unable to read file '%s' that is too large to open", resource_for_error(resource))
}

@(private = "file")
is_atomic_read :: proc(provider: ^File_System_Provider, resource: base.Uri, options: Read_File_Options) -> bool {
	if provider.capabilities & {.File_Read_Write, .File_Atomic_Read} != {.File_Read_Write, .File_Atomic_Read} do return false
	return options.atomic || provider.enforce_atomic_read_file != nil && provider.enforce_atomic_read_file(provider.data, resource)
}

@(private = "file")
read_all :: proc(provider: ^File_System_Provider, resource: base.Uri, atomic: bool, job: ^base.Job) -> (content: []u8, err: base.Error) {
	if .File_Read_Write in provider.capabilities do return provider.read_file(provider.data, resource, atomic, job)
	fd := provider.open(provider.data, resource, {}) or_return
	defer base.error_destroy(provider.close(provider.data, fd))
	out: [dynamic]u8
	defer if err != nil do delete(out)
	for {
		throw_if_cancelled(job) or_return
		start := len(out)
		resize(&out, start + BUFFER_SIZE)
		n := provider.read(provider.data, fd, i64(start), out[start:], job) or_return
		resize(&out, start + n)
		if n == 0 do return out[:], nil
	}
}

// Applies position and length to a buffer.
@(private = "file")
cut :: proc(content: []u8, options: Read_File_Options) -> []u8 {
	out := content
	if position, ok := options.position.?; ok do out = out[clamp(int(position), 0, len(out)):]
	if length, ok := options.length.?; ok do out = out[:clamp(int(length), 0, len(out))]
	return out
}

@(private)
fs_read_file :: proc(op: ^File_Op, job: ^base.Job) -> (result: File_Content, err: base.Error) {
	provider := read_provider_for(op.source_provider, op.source) or_return
	stat, stat_err := validate_read_file(provider, op.source, op.read)
	if stat_err != nil do return {}, wrap_error("Unable to read file '%s' (%s)", op.source, stat_err)
	content, read_err := read_all(provider, op.source, is_atomic_read(provider, op.source, op.read), job)
	if read_err == nil {
		part := cut(content, op.read)
		// Throw if file is too large to load
		read_err = validate_limits(op.source, i64(len(part)), op.read)
		if read_err == nil && len(part) != len(content) {
			copied := slice.clone(part)
			delete(content)
			content = copied
		}
	}
	if read_err != nil {
		delete(content)
		file_stat_destroy(stat)
		return {}, wrap_error("Unable to read file '%s' (%s)", op.source, read_err)
	}
	return {stat, content}, nil
}

// Hands chunks to the main thread, a few at a time.
@(private = "file")
Stream :: struct {
	listener: File_Stream_Listener,
	free:     sync.Sema, // chunks that can be in flight
	refs:     int, // atomic
	stopped:  bool, // atomic
}

@(private = "file")
Stream_Message :: struct {
	stream: ^Stream,
	stat:   ^File_Stat, // owned
	chunk:  []u8, // owned
}

@(private = "file")
STREAM_CHUNKS :: 4

@(private = "file")
stream_release :: proc(s: ^Stream) {
	if sync.atomic_sub(&s.refs, 1) == 1 do free(s, heap())
}

@(private = "file")
stream_post :: proc(s: ^Stream, stat: ^File_Stat, chunk: []u8) {
	sync.atomic_add(&s.refs, 1)
	m := new_clone(Stream_Message{s, stat, chunk}, heap())
	base.main_queue_post(m, proc(data: rawptr) {
		message := cast(^Stream_Message)data
		stream := message.stream
		if !sync.atomic_load(&stream.stopped) {
			if message.stat != nil {
				if stream.listener.on_start != nil do stream.listener.on_start(stream.listener.data, message.stat)
			} else {
				stream.listener.on_data(stream.listener.data, message.chunk)
			}
		}
		if message.stat != nil {
			file_stat_destroy(message.stat^, heap())
			free(message.stat, heap())
		} else {
			delete(message.chunk, heap())
			sync.sema_post(&stream.free)
		}
		stream_release(stream)
		free(message, heap())
	})
}

// The result of the job is posted after the last chunk, so the promise settles after all of them were delivered.
@(private)
fs_read_file_stream :: proc(op: ^File_Op, job: ^base.Job) -> (result: File_Stat, err: base.Error) {
	provider := read_provider_for(op.source_provider, op.source) or_return
	stat, stat_err := validate_read_file(provider, op.source, op.read)
	if stat_err != nil do return {}, wrap_error("Unable to read file '%s' (%s)", op.source, stat_err)
	s := new(Stream, heap())
	s^ = {listener = op.listener, refs = 1}
	sync.sema_post(&s.free, STREAM_CHUNKS)
	defer stream_release(s)
	stream_post(s, new_clone(file_stat_clone(stat), heap()), nil)

	if read_err := stream_chunks(op, provider, s, job); read_err != nil {
		if base.is_cancellation_error(read_err) do sync.atomic_store(&s.stopped, true)
		file_stat_destroy(stat)
		return {}, wrap_error("Unable to read file '%s' (%s)", op.source, read_err)
	}
	return stat, nil
}

@(private = "file")
stream_chunks :: proc(op: ^File_Op, provider: ^File_System_Provider, s: ^Stream, job: ^base.Job) -> (err: base.Error) {
	// The main thread may be waiting for this job to end, so never wait for it without looking.
	wait_for_room :: proc(op: ^File_Op, s: ^Stream, job: ^base.Job) -> base.Error {
		for !sync.sema_wait_with_timeout(&s.free, 50 * 1000 * 1000) {
			throw_if_cancelled(job) or_return
			sync.mutex_lock(&op.shared.mutex)
			disposed := op.shared.disposed
			sync.mutex_unlock(&op.shared.mutex)
			if disposed do return base.cancellation_error()
		}
		return nil
	}

	atomic := is_atomic_read(provider, op.source, op.read)
	if atomic || .File_Open_Read_Write_Close not_in provider.capabilities {
		content := read_all(provider, op.source, atomic, job) or_return
		defer delete(content)
		part := cut(content, op.read)
		validate_limits(op.source, i64(len(part)), op.read) or_return
		wait_for_room(op, s, job) or_return
		stream_post(s, nil, slice.clone(part))
		return nil
	}
	fd := provider.open(provider.data, op.source, {}) or_return
	defer base.error_destroy(provider.close(provider.data, fd))
	position := op.read.position.? or_else 0
	remaining, has_length := op.read.length.?
	total: i64
	for !has_length || remaining > 0 {
		throw_if_cancelled(job) or_return
		wait_for_room(op, s, job) or_return
		size := BUFFER_SIZE if !has_length else int(min(remaining, BUFFER_SIZE))
		chunk := make([]u8, size)
		filled := 0
		read_err: base.Error
		for filled < size {
			n: int
			n, read_err = provider.read(provider.data, fd, position, chunk[filled:], job)
			if read_err != nil || n == 0 do break
			filled += n
			position += i64(n)
		}
		total += i64(filled)
		remaining -= i64(filled)
		if read_err == nil do read_err = validate_limits(op.source, total, op.read)
		if read_err != nil || filled == 0 {
			delete(chunk)
			return read_err
		}
		if filled < size {
			copied := slice.clone(chunk[:filled])
			delete(chunk)
			stream_post(s, nil, copied)
			return nil
		}
		stream_post(s, nil, chunk)
	}
	return nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Moving and copying

@(private = "file")
Move_Copy_Check :: struct {
	exists:                                   bool,
	is_same_resource_with_different_path_case: bool,
	target_stat:                              Maybe(Provider_Stat),
}

@(private)
fs_can_move_copy :: proc(op: ^File_Op, move: bool) -> base.Error {
	if op.source == op.target do return nil
	source: ^File_System_Provider
	if move do source = write_provider_for(op.source_provider, op.source) or_return
	else do source = read_provider_for(op.source_provider, op.source) or_return
	target := write_provider_for(op.target_provider, op.target) or_return
	validate_move_copy(source, op.source, target, op.target, move, op.overwrite, false) or_return
	return nil
}

@(private = "file")
validate_move_copy :: proc(sp: ^File_System_Provider, source: base.Uri, tp: ^File_System_Provider, target: base.Uri, move, overwrite, atomic: bool) -> (check: Move_Copy_Check, err: base.Error) {
	source_name, target_name := resource_for_error(source), resource_for_error(target)
	// Check if source is equal or parent to target (requires providers to be the same)
	e := provider_ext_uri(sp)
	if sp == tp {
		if .Path_Case_Sensitive not_in sp.capabilities do check.is_same_resource_with_different_path_case = base.ext_uri_is_equal(e, source, target)
		if check.is_same_resource_with_different_path_case && !move {
			return {}, message_error("Unable to copy when source '%s' is same as target '%s' with different path case on a case insensitive file system", source_name, target_name)
		}
		if !check.is_same_resource_with_different_path_case && base.ext_uri_is_equal_or_parent(e, target, source) {
			return {}, message_error("Unable to move/copy when source '%s' is parent of target '%s'.", source_name, target_name)
		}
	}
	// Extra checks if target exists and this is not a rename
	stat, stat_err := tp.stat(tp.data, target)
	if stat_err == nil {
		check.exists = true
		check.target_stat = stat
	} else if atomic && to_file_system_error_code(stat_err) != .File_Not_Found {
		return {}, stat_err
	} else {
		base.error_destroy(stat_err)
	}
	if check.exists && !check.is_same_resource_with_different_path_case {
		// Bail out if target exists and we are not about to overwrite
		if !overwrite {
			return {}, file_operation_error(.File_Move_Conflict, "Unable to move/copy '%s' because target '%s' already exists at destination.", source_name, target_name)
		}
		// If the target is a parent of the source, we cannot delete it as it would delete the source as well
		if sp == tp && base.ext_uri_is_equal_or_parent(e, source, target) {
			return {}, message_error("Unable to move/copy '%s' into '%s' since a file would replace the folder it is contained in.", source_name, target_name)
		}
	}
	return check, nil
}

@(private)
fs_move :: proc(op: ^File_Op, job: ^base.Job) -> (result: File_Stat, err: base.Error) {
	source := write_provider_for(op.source_provider, op.source) or_return
	target := write_provider_for(op.target_provider, op.target) or_return
	moved := do_move_copy(op, source, target, true, op.atomic, job) or_return
	return finish_move_copy(op, target, .Move if moved else .Copy)
}

@(private)
fs_copy :: proc(op: ^File_Op, job: ^base.Job) -> (result: File_Stat, err: base.Error) {
	source := read_provider_for(op.source_provider, op.source) or_return
	target := write_provider_for(op.target_provider, op.target) or_return
	do_move_copy(op, source, target, false, false, job) or_return
	return finish_move_copy(op, target, .Copy)
}

@(private = "file")
finish_move_copy :: proc(op: ^File_Op, target: ^File_System_Provider, operation: File_Operation) -> (stat: File_Stat, err: base.Error) {
	stat = fs_resolve(target, op.target, {resolve_metadata = true}) or_return
	append(&op.events, Pending_Event{op.source, operation, file_stat_clone(stat)})
	return stat, nil
}

@(private = "file")
do_move_copy :: proc(op: ^File_Op, sp, tp: ^File_System_Provider, move, atomic: bool, job: ^base.Job) -> (moved: bool, err: base.Error) {
	source, target := op.source, op.target
	if source == target do return move, nil // simulate node.js behaviour here and do a no-op if paths match
	if atomic && sp != tp do return false, message_error("Atomic moves require the same file system provider.")
	if atomic && .File_Atomic_Rename not_in sp.capabilities do return false, message_error("The file system provider does not support atomic rename.")
	check := validate_move_copy(sp, source, tp, target, move, op.overwrite, atomic) or_return
	if atomic {
		stat := sp.stat(sp.data, source) or_return
		if .File not_in stat.type do return false, message_error("Atomic moves only support files.")
		if t, ok := check.target_stat.?; ok && .File not_in t.type do return false, message_error("Atomic moves only support replacing files.")
	}
	throw_if_cancelled(job) or_return
	// delete as needed (unless target is same resource with different path case)
	if check.exists && !check.is_same_resource_with_different_path_case && op.overwrite && !atomic {
		// Ensure the source exists before deleting the target.
		_ = sp.stat(sp.data, source) or_return
		fs_delete(op, tp, target, {recursive = true}) or_return
	}
	// Atomic sibling replacement already validated the source and thus its parent.
	parent := base.resources_dirname(target, context.temp_allocator)
	if !atomic || !base.ext_uri_is_equal(provider_ext_uri(tp), base.resources_dirname(source, context.temp_allocator), parent) {
		fs_mkdirp(tp, parent) or_return
	}
	if !move {
		copy_across(op, sp, tp, job) or_return
		return false, nil
	}
	// same provider: leverage rename() functionality
	if sp == tp {
		rename := sp.rename_file_atomic if atomic else sp.rename
		rename(sp.data, source, target, op.overwrite) or_return
		return true, nil
	}
	// across providers: copy to target & delete at source. Cancellation only applies while copying: once the copy completed, the
	// source is always deleted to not end up with the contents in both locations.
	copy_across(op, sp, tp, job) or_return
	return false, fs_delete(op, sp, source, {recursive = true})
}

@(private = "file")
copy_across :: proc(op: ^File_Op, sp, tp: ^File_System_Provider, job: ^base.Job) -> base.Error {
	// same provider with fast copy: leverage copy() functionality
	if sp == tp && .File_Folder_Copy in sp.capabilities do return sp.copy(sp.data, op.source, op.target, op.overwrite)
	stat := sp.stat(sp.data, op.source) or_return
	err := copy_folder(op, sp, op.source, tp, op.target, job) if .Directory in stat.type else copy_file(op, sp, op.source, tp, op.target, job)
	// Report a cancellation consistently. The copy already removed what it created.
	if err != nil && base.job_is_cancelled(job) {
		base.error_destroy(err)
		return base.cancellation_error()
	}
	return err
}

@(private = "file")
delete_cancelled_copy :: proc(provider: ^File_System_Provider, target: base.Uri) {
	base.error_destroy(provider.delete(provider.data, target, {recursive = true}))
}

@(private = "file")
copy_folder :: proc(op: ^File_Op, sp: ^File_System_Provider, source: base.Uri, tp: ^File_System_Provider, target: base.Uri, job: ^base.Job) -> (err: base.Error) {
	throw_if_cancelled(job) or_return
	tp.mkdir(tp.data, target) or_return
	// Creating the folder fails when it exists, so this copy created it: remove it when the copy is cancelled.
	defer if err != nil && base.job_is_cancelled(job) do delete_cancelled_copy(tp, target)
	entries, read_err := sp.readdir(sp.data, source, nil)
	if read_err != nil {
		base.error_destroy(read_err) // like a folder without children
		return nil
	}
	defer directory_entries_destroy(entries)
	for entry in entries {
		child := base.resources_join_path(source, entry.name, allocator = context.temp_allocator)
		target_child := base.resources_join_path(target, entry.name, allocator = context.temp_allocator)
		child_err := copy_folder(op, sp, child, tp, target_child, job) if .Directory in entry.type else copy_file(op, sp, child, tp, target_child, job)
		// All children are tried; the first error is reported.
		if err == nil do err = child_err
		else do base.error_destroy(child_err)
		if base.job_is_cancelled(job) do break
	}
	return err
}

// Writes to the target wait for this copy and it waits for them.
@(private = "file")
copy_file :: proc(op: ^File_Op, sp: ^File_System_Provider, source: base.Uri, tp: ^File_System_Provider, target: base.Uri, job: ^base.Job) -> (err: base.Error) {
	ticket := keyed_locks_acquire(&op.shared.locks, lock_key(tp, target))
	defer keyed_locks_release(&op.shared.locks, &ticket)
	throw_if_cancelled(job) or_return
	target_buffered := .File_Open_Read_Write_Close in tp.capabilities
	if .File_Open_Read_Write_Close not_in sp.capabilities || !target_buffered {
		content := read_all(sp, source, false, job) or_return
		defer delete(content)
		throw_if_cancelled(job) or_return
		if !target_buffered do return tp.write_file(tp.data, target, content, {create = true, overwrite = true})
		target_fd := tp.open(tp.data, target, {write = true}) or_return
		err = write_buffer(tp, target_fd, 0, content)
		close_err := tp.close(tp.data, target_fd)
		if err == nil do err = close_err
		else do base.error_destroy(close_err)
		return err
	}

	source_fd := sp.open(sp.data, source, {}) or_return
	defer base.error_destroy(sp.close(sp.data, source_fd))
	target_fd := tp.open(tp.data, target, {write = true}) or_return
	defer {
		close_err := tp.close(tp.data, target_fd)
		if err == nil do err = close_err
		else do base.error_destroy(close_err)
		if err != nil && base.job_is_cancelled(job) do delete_cancelled_copy(tp, target)
	}
	buffer := make([]u8, BUFFER_SIZE)
	defer delete(buffer)
	position: i64
	for {
		throw_if_cancelled(job) or_return
		n := sp.read(sp.data, source_fd, position, buffer, job) or_return
		if n == 0 do return nil
		write_buffer(tp, target_fd, position, buffer[:n]) or_return
		position += i64(n)
	}
}

@(private)
fs_clone_file :: proc(op: ^File_Op, job: ^base.Job) -> (err: base.Error) {
	sp := provider_for(op.source_provider, op.source) or_return
	tp := write_provider_for(op.target_provider, op.target) or_return
	if sp == tp && base.ext_uri_is_equal(provider_ext_uri(sp), op.source, op.target) do return nil
	// same provider, use clone_file when native support is provided
	if sp == tp && .File_Clone in sp.capabilities do return sp.clone_file(sp.data, op.source, op.target)
	// otherwise emulate a clone as best as we can with the other primitives
	fs_mkdirp(tp, base.resources_dirname(op.target, context.temp_allocator)) or_return
	if sp == tp && .File_Folder_Copy in sp.capabilities {
		// queue on the source to ensure atomic read
		ticket := keyed_locks_acquire(&op.shared.locks, lock_key(sp, op.source))
		defer keyed_locks_release(&op.shared.locks, &ticket)
		return sp.copy(sp.data, op.source, op.target, true)
	}
	return copy_file(op, sp, op.source, tp, op.target, job)
}

// ---------------------------------------------------------------------------------------------------------------------
// Deleting

@(private)
fs_validate_delete :: proc(p: ^File_System_Provider, resource: base.Uri, options: File_Delete_Options) -> base.Error {
	provider := provider_for(p, resource) or_return
	fs_throw_if_readonly(provider, resource) or_return
	name := resource_for_error(resource)
	if options.use_trash && .Trash not_in provider.capabilities {
		return message_error("Unable to delete file '%s' via trash because provider does not support it.", name)
	}
	if options.atomic_postfix != "" && .File_Atomic_Delete not_in provider.capabilities {
		return message_error("Unable to delete file '%s' atomically because provider does not support it.", name)
	}
	if options.use_trash && options.atomic_postfix != "" {
		return message_error("Unable to atomically delete file '%s' because using trash is enabled.", name)
	}
	stat, err := provider.stat(provider.data, resource)
	if err != nil {
		base.error_destroy(err)
		return file_operation_error(.File_Not_Found, "Unable to delete nonexistent file '%s'", name)
	}
	throw_if_file_is_readonly(resource, stat) or_return
	if !options.recursive && .Directory in stat.type {
		entries, read_err := provider.readdir(provider.data, resource, nil)
		defer directory_entries_destroy(entries)
		base.error_destroy(read_err)
		if len(entries) > 0 do return message_error("Unable to delete non-empty folder '%s'.", name)
	}
	return nil
}

@(private)
fs_delete :: proc(op: ^File_Op, provider: ^File_System_Provider, resource: base.Uri, options: File_Delete_Options) -> base.Error {
	fs_validate_delete(provider, resource, options) or_return
	o := options
	if .File_Atomic_Delete in provider.capabilities && o.atomic_postfix == "" && provider.enforce_atomic_delete != nil {
		o.atomic_postfix = provider.enforce_atomic_delete(provider.data, resource)
	}
	provider.delete(provider.data, resource, o) or_return
	append(&op.events, Pending_Event{resource = resource, operation = .Delete})
	return nil
}
