// What the editors of the workbench show: text files and untitled documents, differences between two of them, and images.
// Behaviour follows vscode/src/vs/workbench/{contrib/files/browser/editors/fileEditorInput,common/editor/diffEditorInput,
// services/editor/common/editorResolverService}.ts (MIT).
package workbench

import "core:fmt"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

TEXT_FILE_INPUT :: "workbench.editors.files.fileEditorInput" // files, untitled and virtual documents
DIFF_INPUT :: "workbench.editors.diffEditorInput"
IMAGE_INPUT :: "workbench.editors.imagePreviewInput"
DEFAULT_EDITOR_ID :: "default"
IMAGE_EDITOR_ID :: "imagePreview.previewEditor"
IMAGE_PATTERN :: "*.{png,jpg,jpe,jpeg,gif,bmp,ico,icns,webp,avif,heic,tif,tiff}"

// ---------------------------------------------------------------------------------------------------------------------
// Text

Text_File_Input :: struct {
	using input:  Editor_Input, // first
	w:            ^Workbench,
	file:         ^Text_File, // a reference
	label:        string, // owned; "" = the name of the file
	description:  string, // owned
	store:        base.Disposable_Store,
}

// The document of an input, also of the changed side of a diff. nil for other inputs.
text_file_of_input :: proc(input: ^Editor_Input) -> ^Text_File {
	if input == nil do return nil
	switch input.type_id {
	case TEXT_FILE_INPUT: return (cast(^Text_File_Input)input).file
	case DIFF_INPUT: return (cast(^Diff_Input)input).modified
	}
	return nil
}

@(private = "file")
text_input_procs := Editor_Input_Procs {
	get_name = proc(input: ^Editor_Input, allocator := context.allocator) -> string {
		i := cast(^Text_File_Input)input
		return strings.clone(i.label if i.label != "" else text_file_name(i.file), allocator)
	},
	get_description = proc(input: ^Editor_Input, verbosity: Editor_Title_Verbosity, allocator := context.allocator) -> string {
		i := cast(^Text_File_Input)input
		if i.description != "" do return strings.clone(i.description, allocator)
		return describe_folder(i.w, i.file, verbosity, allocator)
	},
	get_title = proc(input: ^Editor_Input, verbosity: Editor_Title_Verbosity, allocator := context.allocator) -> string {
		i := cast(^Text_File_Input)input
		if verbosity == .Short || (i.file.kind == .Untitled && !i.file.associated_path) do return input.get_name(input, allocator)
		return platform.label_service_get_uri_label(i.w.services.labels, disk_resource(i.file), {relative = verbosity == .Medium}, allocator)
	},
	matches = proc(input, other: ^Editor_Input) -> bool {
		return other.type_id == TEXT_FILE_INPUT && (cast(^Text_File_Input)input).file == (cast(^Text_File_Input)other).file
	},
	is_dirty = proc(input: ^Editor_Input) -> bool {return (cast(^Text_File_Input)input).file.dirty},
	is_saving = proc(input: ^Editor_Input) -> bool {return text_file_is_saving((cast(^Text_File_Input)input).file)},
	save = proc(input: ^Editor_Input, options: Editor_Save_Options) -> ^base.Promise(^Editor_Input) {
		return save_file_input(input, (cast(^Text_File_Input)input).file, options, false)
	},
	save_as = proc(input: ^Editor_Input, options: Editor_Save_Options) -> ^base.Promise(^Editor_Input) {
		return save_file_input(input, (cast(^Text_File_Input)input).file, options, true)
	},
	revert = proc(input: ^Editor_Input, options: Editor_Revert_Options) -> ^base.Promise(struct{}) {
		return revert_file((cast(^Text_File_Input)input).file, options)
	},
	destroy = proc(input: ^Editor_Input) {
		i := cast(^Text_File_Input)input
		base.store_destroy(&i.store)
		text_file_release(i.file)
		sh_drop(i.label)
		sh_drop(i.description)
		free(i, sh_heap())
	},
}

// The resource without the scheme of untitled documents that already know their path.
@(private = "file")
disk_resource :: proc(f: ^Text_File) -> base.Uri {
	r := f.resource
	if f.associated_path do r.scheme = base.SCHEMAS_FILE
	return r
}

@(private = "file")
describe_folder :: proc(w: ^Workbench, f: ^Text_File, verbosity: Editor_Title_Verbosity, allocator := context.allocator) -> string {
	if f.kind == .Untitled && !f.associated_path do return strings.clone(f.resource.path if f.label != "" else "", allocator)
	folder := base.resources_dirname(disk_resource(f), context.temp_allocator)
	if verbosity == .Short do return strings.clone(base.resources_basename(folder), allocator)
	return platform.label_service_get_uri_label(w.services.labels, folder, {relative = verbosity == .Medium}, allocator)
}

@(private = "file")
revert_file :: proc(f: ^Text_File, options: Editor_Revert_Options) -> ^base.Promise(struct{}) {
	p := text_file_revert(f, options)
	defer base.promise_release(p)
	result := base.promise_create(struct{})
	_ = base.promise_then(p, base.promise_retain(result), proc(data: rawptr, _: bool, _: base.Error) {
		r := cast(^base.Promise(struct{}))data
		base.promise_resolve(r, struct{}{})
		base.promise_release(r)
	}, proc(data: rawptr) {base.promise_release(cast(^base.Promise(struct{}))data)})
	return result
}

@(private = "file")
Input_Save :: struct {
	input:   ^Editor_Input, // a reference
	promise: ^base.Promise(^Editor_Input),
	window:  int,
}

@(private = "file")
input_save_end :: proc(s: ^Input_Save, shown: ^Editor_Input) {
	base.promise_resolve(s.promise, shown) // the reference goes to the promise
	base.promise_release(s.promise)
	editor_input_release(s.input)
	free(s, sh_heap())
}

// The promise owns a reference to its value.
@(private = "file")
save_file_input :: proc(input: ^Editor_Input, f: ^Text_File, options: Editor_Save_Options, as: bool) -> ^base.Promise(^Editor_Input) {
	s := sh_new(Input_Save)
	s.input, s.promise = editor_input_retain(input), base.promise_create(^Editor_Input, proc(i: ^Editor_Input) {editor_input_release(i)})
	if f.files.w != nil do s.window = f.files.w.id
	result := base.promise_retain(s.promise)
	if !as && f.kind == .File {
		p := text_file_save(f, options)
		defer base.promise_release(p)
		_ = base.promise_then(p, s, proc(data: rawptr, ok: bool, _: base.Error) {
			s := cast(^Input_Save)data
			input_save_end(s, editor_input_retain(s.input) if ok else nil)
		}, proc(data: rawptr) {input_save_end(cast(^Input_Save)data, nil)})
		return result
	}
	if !as && f.kind == .Virtual {
		input_save_end(s, nil)
		return result
	}
	p := text_file_save_as(f)
	defer base.promise_release(p)
	_ = base.promise_then(p, s, proc(data: rawptr, target: Maybe(base.Uri), _: base.Error) {
		s := cast(^Input_Save)data
		uri, ok := target.?
		e := editors_in(s.window)
		input_save_end(s, file_input_create(e.w, uri) if ok && e != nil else nil)
	}, proc(data: rawptr) {input_save_end(cast(^Input_Save)data, nil)})
	return result
}

@(private = "file")
input_from_file :: proc(w: ^Workbench, file: ^Text_File, label, description: string) -> ^Editor_Input {
	text_file_end_edit(file)
	i := sh_new(Text_File_Input)
	editor_input_init(i, TEXT_FILE_INPUT, &text_input_procs)
	i.editor_id = DEFAULT_EDITOR_ID
	i.w, i.file, i.resource = w, file, file.resource
	i.label, i.description = sh_clone(label), sh_clone(description)
	i.store.items.allocator = sh_heap()
	update_capabilities(i)
	files := file.files
	base.store_add(&i.store, base.subscribe(&files.on_did_change_dirty, i, proc(data: rawptr, f: ^Text_File) {
		i := cast(^Text_File_Input)data
		if f == i.file do base.fire(&i.on_did_change_dirty, struct{}{})
	}))
	base.store_add(&i.store, base.subscribe(&files.on_did_change_state, i, proc(data: rawptr, f: ^Text_File) {
		i := cast(^Text_File_Input)data
		if f != i.file do return
		if update_capabilities(i) do base.fire(&i.on_did_change_capabilities, struct{}{})
		base.fire(&i.on_did_change_label, struct{}{})
	}))
	base.store_add(&i.store, base.subscribe(&files.on_did_resolve, i, proc(data: rawptr, f: ^Text_File) {
		i := cast(^Text_File_Input)data
		if f == i.file do base.fire(&i.on_did_change_label, struct{}{}) // the language, and with it the icon
	}))
	return i
}

@(private = "file")
update_capabilities :: proc(i: ^Text_File_Input) -> bool {
	c := Editor_Input_Capabilities{.Can_Split_In_Group}
	if text_file_is_readonly(i.file) do c += {.Readonly}
	if i.file.kind == .Untitled do c += {.Untitled}
	if c == i.capabilities do return false
	i.capabilities = c
	return true
}

// A text editor for a file, or a document of a registered scheme. The reference goes to the caller.
file_input_create :: proc(w: ^Workbench, resource: base.Uri, label := "", description := "") -> ^Editor_Input {
	return input_from_file(w, text_file_acquire(editors_of(w).files, resource), label, description)
}

untitled_input_create :: proc(w: ^Workbench, contents := "", language_id := "", encoding := "", associated: Maybe(base.Uri) = nil) -> ^Editor_Input {
	return input_from_file(w, text_file_create_untitled(editors_of(w).files, contents, language_id, encoding, associated), "", "")
}

// ---------------------------------------------------------------------------------------------------------------------
// Differences

// Either side may be missing: the file is new or deleted. Text comes from the open documents, so unsaved changes show.
Diff_Input :: struct {
	using input:        Editor_Input, // first
	w:                  ^Workbench,
	original, modified: ^Text_File, // references
	label:              string, // owned; "" = made from both names
	description:        string, // owned
	store:              base.Disposable_Store,
}

@(private = "file")
diff_input_procs := Editor_Input_Procs {
	get_name = proc(input: ^Editor_Input, allocator := context.allocator) -> string {
		i := cast(^Diff_Input)input
		switch {
		case i.label != "": return strings.clone(i.label, allocator)
		case i.original == nil: return strings.clone(text_file_name(i.modified), allocator)
		case i.modified == nil: return strings.clone(text_file_name(i.original), allocator)
		}
		return fmt.aprintf("%s \u2194 %s", text_file_name(i.original), text_file_name(i.modified), allocator = allocator)
	},
	get_description = proc(input: ^Editor_Input, verbosity: Editor_Title_Verbosity, allocator := context.allocator) -> string {
		i := cast(^Diff_Input)input
		if i.description != "" do return strings.clone(i.description, allocator)
		return describe_folder(i.w, i.modified if i.modified != nil else i.original, verbosity, allocator)
	},
	get_title = proc(input: ^Editor_Input, verbosity: Editor_Title_Verbosity, allocator := context.allocator) -> string {
		i := cast(^Diff_Input)input
		if verbosity == .Short || i.original == nil || i.modified == nil do return input.get_name(input, allocator)
		a := platform.label_service_get_uri_label(i.w.services.labels, i.original.resource, {relative = verbosity == .Medium}, context.temp_allocator)
		b := platform.label_service_get_uri_label(i.w.services.labels, i.modified.resource, {relative = verbosity == .Medium}, context.temp_allocator)
		if a == b do return strings.clone(a, allocator)
		return fmt.aprintf("%s \u2194 %s", a, b, allocator = allocator)
	},
	matches = proc(input, other: ^Editor_Input) -> bool {
		if other.type_id != DIFF_INPUT do return false
		a, b := cast(^Diff_Input)input, cast(^Diff_Input)other
		return a.original == b.original && a.modified == b.modified
	},
	is_dirty = proc(input: ^Editor_Input) -> bool {
		m := (cast(^Diff_Input)input).modified
		return m != nil && m.dirty
	},
	is_saving = proc(input: ^Editor_Input) -> bool {
		m := (cast(^Diff_Input)input).modified
		return m != nil && text_file_is_saving(m)
	},
	save = proc(input: ^Editor_Input, options: Editor_Save_Options) -> ^base.Promise(^Editor_Input) {
		m := (cast(^Diff_Input)input).modified
		if m == nil do return base.promise_resolved((^Editor_Input)(nil))
		return save_file_input(input, m, options, false)
	},
	save_as = proc(input: ^Editor_Input, options: Editor_Save_Options) -> ^base.Promise(^Editor_Input) {
		m := (cast(^Diff_Input)input).modified
		if m == nil do return base.promise_resolved((^Editor_Input)(nil))
		return save_file_input(input, m, options, true)
	},
	revert = proc(input: ^Editor_Input, options: Editor_Revert_Options) -> ^base.Promise(struct{}) {
		m := (cast(^Diff_Input)input).modified
		if m == nil do return base.promise_resolved(struct{}{})
		return revert_file(m, options)
	},
	destroy = proc(input: ^Editor_Input) {
		i := cast(^Diff_Input)input
		base.store_destroy(&i.store)
		text_file_release(i.original)
		text_file_release(i.modified)
		sh_drop(i.label)
		sh_drop(i.description)
		free(i, sh_heap())
	},
}

// nil for a side that does not exist, but not for both. The reference goes to the caller.
diff_input_create :: proc(w: ^Workbench, original, modified: Maybe(base.Uri), label := "", description := "") -> ^Editor_Input {
	files := editors_of(w).files
	a, has_a := original.?
	b, has_b := modified.?
	assert(has_a || has_b, "A diff needs a document")
	i := sh_new(Diff_Input)
	editor_input_init(i, DIFF_INPUT, &diff_input_procs, {.Readonly})
	i.w = w
	if has_a do i.original = text_file_acquire(files, a)
	if has_b do i.modified = text_file_acquire(files, b)
	if has_a do text_file_end_edit(i.original)
	if has_b do text_file_end_edit(i.modified)
	i.resource = (i.modified if has_b else i.original).resource
	i.label, i.description = sh_clone(label), sh_clone(description)
	i.store.items.allocator = sh_heap()
	base.store_add(&i.store, base.subscribe(&files.on_did_change_dirty, i, proc(data: rawptr, f: ^Text_File) {
		i := cast(^Diff_Input)data
		if f == i.modified do base.fire(&i.on_did_change_dirty, struct{}{})
	}))
	base.store_add(&i.store, base.subscribe(&files.on_did_change_state, i, proc(data: rawptr, f: ^Text_File) {
		i := cast(^Diff_Input)data
		if f == i.modified || f == i.original do base.fire(&i.on_did_change_label, struct{}{})
	}))
	return i
}

// Opens the differences between two documents. nil = that side does not exist. The promise belongs to the caller.
open_diff_editor :: proc(w: ^Workbench, original, modified: Maybe(base.Uri), label := "", options := platform.Text_Editor_Options{}, target := Open_Editor_Target.Active_Group) -> ^base.Promise(^Editor_Pane) {
	input := diff_input_create(w, original, modified, label)
	defer editor_input_release(input)
	return w.editors.open_input(w.editors.data, input, options, target)
}

// The scheme of the text that a document has on the disk; the path is that of the file.
@(private = "file")
SAVED_SCHEME :: "saved-file"

// Compares the text of the editor with the file as it is now on the disk.
text_file_compare_with_disk :: proc(f: ^Text_File) {
	if f.kind != .File do return
	saved := f.resource
	saved.scheme = SAVED_SCHEME
	text_files_refresh_virtual(f.files, saved)
	base.promise_release(open_diff_editor(f.files.w, saved, f.resource, fmt.tprintf("%s (in file) \u2194 %s", text_file_name(f), text_file_name(f)), {pinned = true}))
}

@(private)
register_saved_file_provider :: proc(files: ^Text_Files) -> base.Disposable {
	return text_files_register_content_provider(files, SAVED_SCHEME, {nil, proc(_: rawptr, w: ^Workbench, resource: base.Uri) -> ^base.Promise(string16) {
		uri := resource
		uri.scheme = base.SCHEMAS_FILE
		Read :: struct {
			promise: ^base.Promise(string16),
		}
		r := sh_new(Read)
		r.promise = base.promise_create(string16, proc(text: string16) {delete(base.text_units(text), sh_heap())})
		encoding: Maybe(ec.Text_File_Encoding)
		if f := text_files_get(editors_of(w).files, uri); f != nil do encoding = f.saved_encoding
		text_file_read({path = base.uri_fs_path(uri, context.temp_allocator), encoding = encoding, accept_binary = true, data = r, done = proc(data: rawptr, read: ^Text_File_Read) {
			r := cast(^Read)data
			if read.error.kind != .None {
				base.promise_reject(r.promise, base.error_create(read.error.message))
			} else {
				buffer := ec.piece_tree_text_buffer_factory_create_buffer(&read.factory, .LF)
				defer ec.piece_tree_text_buffer_destroy(buffer)
				text := ec.piece_tree_text_buffer_get_value_in_range(buffer, ec.piece_tree_text_buffer_get_range_at(buffer, 0, ec.piece_tree_text_buffer_get_length(buffer)), .Text_Defined, context.temp_allocator)
				units := make([]u16, len(text), sh_heap())
				copy(units, base.text_units(text))
				base.promise_resolve(r.promise, string16(units))
			}
			base.promise_release(r.promise)
			free(r, sh_heap())
		}})
		return base.promise_retain(r.promise)
	}})
}

// ---------------------------------------------------------------------------------------------------------------------
// Images

Image_Input :: struct {
	using input: Editor_Input, // first
	w:           ^Workbench,
	uri:         base.Uri, // owned
}

@(private = "file")
image_input_procs := Editor_Input_Procs {
	get_name = proc(input: ^Editor_Input, allocator := context.allocator) -> string {
		return strings.clone(base.resources_basename((cast(^Image_Input)input).uri), allocator)
	},
	get_description = proc(input: ^Editor_Input, verbosity: Editor_Title_Verbosity, allocator := context.allocator) -> string {
		i := cast(^Image_Input)input
		folder := base.resources_dirname(i.uri, context.temp_allocator)
		if verbosity == .Short do return strings.clone(base.resources_basename(folder), allocator)
		return platform.label_service_get_uri_label(i.w.services.labels, folder, {relative = verbosity == .Medium}, allocator)
	},
	get_title = proc(input: ^Editor_Input, verbosity: Editor_Title_Verbosity, allocator := context.allocator) -> string {
		i := cast(^Image_Input)input
		if verbosity == .Short do return input.get_name(input, allocator)
		return platform.label_service_get_uri_label(i.w.services.labels, i.uri, {relative = verbosity == .Medium}, allocator)
	},
	destroy = proc(input: ^Editor_Input) {
		i := cast(^Image_Input)input
		base.uri_destroy(i.uri, sh_heap())
		free(i, sh_heap())
	},
}

image_input_create :: proc(w: ^Workbench, resource: base.Uri) -> ^Editor_Input {
	i := sh_new(Image_Input)
	editor_input_init(i, IMAGE_INPUT, &image_input_procs, {.Readonly})
	i.editor_id = IMAGE_EDITOR_ID
	i.w, i.uri = w, base.uri_clone(resource, sh_heap())
	i.resource = i.uri
	return i
}

// ---------------------------------------------------------------------------------------------------------------------
// Which editor opens what

@(private = "file")
opener_matches :: proc(pattern: string, resource: base.Uri) -> bool {
	if pattern == "*" || pattern == "" do return true
	if i := strings.index(pattern, ":"); i > 0 && strings.has_suffix(pattern, "**") do return resource.scheme == pattern[:i]
	name := base.resources_basename(resource) if !strings.contains(pattern, "/") else resource.path
	return base.glob_match(strings.to_lower(pattern, context.temp_allocator), strings.to_lower(name, context.temp_allocator))
}

// All editors that can show a resource, the best first. In the temp allocator.
editors_for_resource :: proc(w: ^Workbench, resource: base.Uri) -> []^Editor_Opener {
	out := make([dynamic]^Editor_Opener, context.temp_allocator)
	better :: proc(a, b: ^Editor_Opener) -> bool { // a was registered later
		if a.priority != b.priority {
			if a.priority == .Option || b.priority == .Option do return b.priority == .Option && a.priority != .Option
			return a.priority > b.priority
		}
		return len(a.pattern) >= len(b.pattern)
	}
	all := get_editor_openers()
	for opener in all do if opener_matches(opener.pattern, resource) {
		at := len(out)
		for other, i in out do if better(opener, other) {
			at = i
			break
		}
		inject_at(&out, at, opener)
	}
	// What the user chose for these files wins, unless an editor is exclusive
	if len(out) > 0 && out[0].priority != .Exclusive {
		if chosen := association_for(w, resource); chosen != "" {
			for opener, i in out do if opener.id == chosen {
				ordered_remove(&out, i)
				inject_at(&out, 0, opener)
				break
			}
		}
	}
	return out[:]
}

// The id in the setting workbench.editorAssociations; the longest pattern wins.
@(private = "file")
association_for :: proc(w: ^Workbench, resource: base.Uri) -> (id: string) {
	object, ok := platform.configuration_service_get_value(w.services.configuration, "workbench.editorAssociations").(^base.Js_Object)
	if !ok do return
	best := -1
	cursor: base.Js_Map_Cursor
	for pattern, value in base.js_map_next(&object.props, &cursor) {
		if len(pattern) > best && opener_matches(pattern, resource) do id, best = sh_text(value), len(pattern)
	}
	return
}

// The input for something to open. nil = nothing can show it. The reference goes to the caller.
@(private)
input_for_untyped :: proc(w: ^Workbench, untyped: platform.Untyped_Editor_Input) -> ^Editor_Input {
	resource, has_resource := untyped.resource.?
	if !has_resource || untyped.force_untitled || (resource.scheme == base.SCHEMAS_UNTITLED && text_files_get(editors_of(w).files, resource) == nil && untyped.contents != nil) {
		associated: Maybe(base.Uri)
		if has_resource && len(resource.path) > 1 do associated = resource
		return untitled_input_create(w, untyped.contents.? or_else "", untyped.language_id, untyped.encoding, associated)
	}
	openers := editors_for_resource(w, resource)
	if id, ok := untyped.options.override.(string); ok do for opener in openers do if opener.id == id {
		if input := opener.create_input(opener.data, w, untyped); input != nil do return input
	}
	for opener in openers {
		if opener.priority == .Option && association_for(w, resource) != opener.id do continue
		if input := opener.create_input(opener.data, w, untyped); input != nil do return input
	}
	return nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Registration

@(private = "file")
json_text :: proc(o: ^base.Js_Object, key, value: string) {
	if value != "" do base.js_object_set(o, key, base.js_string(value, context.temp_allocator))
}
@(private = "file")
json_uri :: proc(o: ^base.Js_Object, key: string, uri: base.Uri) {json_text(o, key, base.uri_to_string(uri, false, context.temp_allocator))}
@(private = "file")
json_get_uri :: proc(o: ^base.Js_Object, key: string) -> (uri: base.Uri, ok: bool) {
	text := sh_text(base.js_object_get(o, key))
	if text == "" do return
	return base.uri_parse(text, allocator = context.temp_allocator)
}
@(private = "file")
json_parse_object :: proc(text: string) -> ^base.Js_Object {
	return base.json_parse(text, allocator = context.temp_allocator).(^base.Js_Object) or_else nil
}

@(private)
register_builtin_inputs :: proc() {
	register_editor_opener({
		id = DEFAULT_EDITOR_ID, label = "Text Editor", pattern = "*", priority = .Builtin,
		create_input = proc(_: rawptr, w: ^Workbench, untyped: platform.Untyped_Editor_Input) -> ^Editor_Input {
			resource := untyped.resource.? or_else {}
			files := editors_of(w).files
			if !text_files_can_open(files, resource) do return nil
			i := cast(^Text_File_Input)file_input_create(w, resource, untyped.label, untyped.description)
			if untyped.language_id != "" && i.file.model != nil do text_file_set_language(i.file, untyped.language_id)
			else if untyped.language_id != "" do text_file_set_initial_language(i.file, untyped.language_id)
			return i
		},
	})
	register_editor_opener({
		id = IMAGE_EDITOR_ID, label = "Image Preview", pattern = IMAGE_PATTERN, priority = .Default,
		create_input = proc(_: rawptr, w: ^Workbench, untyped: platform.Untyped_Editor_Input) -> ^Editor_Input {
			resource := untyped.resource.? or_else {}
			return image_input_create(w, resource) if resource.scheme == base.SCHEMAS_FILE else nil
		},
	})
	register_editor_opener({
		id = IMAGE_EDITOR_ID, label = "Image Preview", pattern = "*.svg", priority = .Option,
		create_input = proc(_: rawptr, w: ^Workbench, untyped: platform.Untyped_Editor_Input) -> ^Editor_Input {
			resource := untyped.resource.? or_else {}
			return image_input_create(w, resource) if resource.scheme == base.SCHEMAS_FILE else nil
		},
	})
	register_editor_serializer({
		type_id = TEXT_FILE_INPUT,
		serialize = proc(_: rawptr, w: ^Workbench, input: ^Editor_Input, allocator := context.allocator) -> (text: string, ok: bool) {
			i := cast(^Text_File_Input)input
			if i.file.kind == .Untitled && !i.file.dirty do return // nothing to bring back
			o := base.js_object_create(context.temp_allocator)
			json_uri(o, "resource", i.file.resource)
			json_text(o, "label", i.label)
			json_text(o, "description", i.description)
			if i.file.language_is_explicit && i.file.model != nil do json_text(o, "language", ec.text_model_get_language_id(i.file.model))
			return base.js_value_stringify(o, false, allocator), true
		},
		deserialize = proc(_: rawptr, w: ^Workbench, text: string) -> ^Editor_Input {
			o := json_parse_object(text)
			if o == nil do return nil
			uri, ok := json_get_uri(o, "resource")
			files := editors_of(w).files
			if !ok || !text_files_can_open(files, uri) do return nil
			// The text of an untitled document is in its backup. It may be open already, when a closed editor is opened again.
			if uri.scheme == base.SCHEMAS_UNTITLED && text_files_get(files, uri) == nil && !text_files_has_old_backup(files, uri) do return nil
			i := cast(^Text_File_Input)file_input_create(w, uri, sh_text(base.js_object_get(o, "label")), sh_text(base.js_object_get(o, "description")))
			if language := sh_text(base.js_object_get(o, "language")); language != "" && i.file.model == nil do text_file_set_initial_language(i.file, language)
			return i
		},
	})
	register_editor_serializer({
		type_id = DIFF_INPUT,
		serialize = proc(_: rawptr, w: ^Workbench, input: ^Editor_Input, allocator := context.allocator) -> (text: string, ok: bool) {
			i := cast(^Diff_Input)input
			o := base.js_object_create(context.temp_allocator)
			for f in ([2]^Text_File{i.original, i.modified}) do if f != nil && f.kind == .Untitled do return
			if i.original != nil do json_uri(o, "original", i.original.resource)
			if i.modified != nil do json_uri(o, "modified", i.modified.resource)
			json_text(o, "label", i.label)
			json_text(o, "description", i.description)
			return base.js_value_stringify(o, false, allocator), true
		},
		deserialize = proc(_: rawptr, w: ^Workbench, text: string) -> ^Editor_Input {
			o := json_parse_object(text)
			if o == nil do return nil
			files := editors_of(w).files
			original, modified: Maybe(base.Uri)
			if uri, ok := json_get_uri(o, "original"); ok {
				if !text_files_can_open(files, uri) do return nil
				original = uri
			}
			if uri, ok := json_get_uri(o, "modified"); ok {
				if !text_files_can_open(files, uri) do return nil
				modified = uri
			}
			if original == nil && modified == nil do return nil
			return diff_input_create(w, original, modified, sh_text(base.js_object_get(o, "label")), sh_text(base.js_object_get(o, "description")))
		},
	})
	register_editor_serializer({
		type_id = IMAGE_INPUT,
		serialize = proc(_: rawptr, w: ^Workbench, input: ^Editor_Input, allocator := context.allocator) -> (text: string, ok: bool) {
			o := base.js_object_create(context.temp_allocator)
			json_uri(o, "resource", (cast(^Image_Input)input).uri)
			return base.js_value_stringify(o, false, allocator), true
		},
		deserialize = proc(_: rawptr, w: ^Workbench, text: string) -> ^Editor_Input {
			o := json_parse_object(text)
			if o == nil do return nil
			uri, ok := json_get_uri(o, "resource")
			return image_input_create(w, uri) if ok else nil
		},
	})
}
