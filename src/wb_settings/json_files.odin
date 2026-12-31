// Writes to settings and keybinding files that keep comments and formatting. Behaviour follows
// vscode/src/vs/workbench/services/configuration/common/configurationEditing.ts (MIT).
//
//  - A file with errors is never written. The user is told and can open it.
//  - A file with unsaved changes in an editor is saved first, if the user agrees; else nothing is written.
//  - A write names the version of the file that it is based on. If the file changed in between, the edit starts again.
//  - All writes of the application run one after the other.
package wb_settings

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:platform"
import wb "hc:workbench"

// A value at a path; nil removes it.
Json_Step :: struct {
	path:  []base.Json_Segment,
	value: base.Js_Value,
}

// Looks at the parsed file and appends the changes, each based on the text after the one before. `root` is nil for an empty file.
// Everything may be in the temp allocator. Runs again when the file changed on the disk.
Json_Compute :: struct {
	data:    rawptr,
	compute: proc(data: rawptr, root: base.Js_Value, steps: ^[dynamic]Json_Step),
	free:    proc(data: rawptr), // optional
}

@(private = "file")
MAX_ATTEMPTS :: 5

@(private = "file")
SIZE_LIMIT :: 32 * platform.MB

@(private = "file")
Json_Write :: struct {
	window:   int,
	resource: base.Uri,
	is_list:  bool, // the root is an array
	compute:  Json_Compute,
	attempts: int,
	out:      ^base.Promise(struct{}),
}

@(private = "file")
queue: base.Sequencer

// Applies the edit. Problems are shown to the user, then the promise rejects with a cancellation, so callers only bring their view up
// to date. Releasing the promise does not stop the write.
json_file_edit :: proc(w: ^wb.Workbench, resource: base.Uri, compute: Json_Compute, is_list := false) -> ^base.Promise(struct{}) {
	e := new_clone(Json_Write{w.id, base.uri_clone(resource, heap()), is_list, compute, 0, base.promise_create(struct{})}, heap())
	return base.sequencer_queue(&queue, base.Task(struct{}){e, proc(data: rawptr) -> ^base.Promise(struct{}) {
		e := (^Json_Write)(data)
		out := base.promise_retain(e.out)
		attempt(e)
		return out
	}})
}

@(private)
json_files_shutdown :: proc() {base.sequencer_destroy(&queue)}

@(private = "file")
write_end :: proc(e: ^Json_Write, err: base.Error = nil) {
	if err != nil do base.promise_reject(e.out, err)
	else do base.promise_resolve(e.out, struct{}{})
	base.promise_release(e.out)
	if e.compute.free != nil do e.compute.free(e.compute.data)
	base.uri_destroy(e.resource, heap())
	free(e, heap())
}

// The document in a window where it has unsaved changes.
@(private)
dirty_document :: proc(resource: base.Uri) -> ^wb.Text_File {
	app := wb.application()
	if app == nil do return nil
	for w in app.windows {
		if w.editors.data == nil do continue
		f := wb.text_files_get(wb.editors_of(w).files, resource)
		if f != nil && f.dirty do return f
	}
	return nil
}

@(private = "file")
file_name :: proc(e: ^Json_Write) -> string {return base.resources_basename(e.resource)}

@(private = "file")
attempt :: proc(e: ^Json_Write) {
	w := wb.application_get_window(e.window)
	if w == nil {
		write_end(e, base.cancellation_error())
		return
	}
	if dirty_document(e.resource) != nil {
		ask(w, .Warning, fmt.tprintf("'%s' has unsaved changes.", file_name(e)), "Save the file so that the change can be written into it.", {"&&Save and Continue", "&&Open File"}, e, on_dirty_answer)
		return
	}
	e.attempts += 1
	p := platform.file_service_read_file(w.services.files, e.resource, {atomic = true, size_limit = SIZE_LIMIT})
	defer base.promise_release(p)
	settled_then(p, e, on_read)
}

// promise_then for steps that own their data: a promise that dies unsettled counts as cancelled.
@(private)
settled_then :: proc(p: ^base.Promise($T), data: rawptr, call: proc(data: rawptr, value: T, err: base.Error)) {
	Step :: struct {
		data: rawptr,
		call: proc(data: rawptr, value: T, err: base.Error),
		done: bool,
	}
	s := new_clone(Step{data, call, false}, heap())
	_ = wb.sh_then(p, s, proc(data: rawptr, value: T, err: base.Error) {
		s := (^Step)(data)
		s.done = true
		s.call(s.data, value, err)
	}, proc(data: rawptr) {
		s := (^Step)(data)
		if !s.done {
			nothing: T
			s.call(s.data, nothing, base.cancellation_error())
		}
		free(s, heap())
	})
}

@(private = "file")
on_dirty_answer :: proc(data: rawptr, w: ^wb.Workbench, choice: int) {
	e := (^Json_Write)(data)
	f := dirty_document(e.resource)
	switch {
	case w == nil || choice < 0:
		write_end(e, base.cancellation_error())
	case choice == 1:
		open_resource(w, e.resource)
		write_end(e, base.cancellation_error())
	case f == nil:
		attempt(e) // saved in the meantime
	case:
		p := wb.text_file_save(f)
		defer base.promise_release(p)
		settled_then(p, e, proc(data: rawptr, saved: bool, err: base.Error) {
			e := (^Json_Write)(data)
			if err != nil || !saved do write_end(e, base.cancellation_error())
			else do attempt(e)
		})
	}
}

@(private = "file")
refuse :: proc(e: ^Json_Write, message, detail: string) {
	w := wb.application_get_window(e.window)
	if w == nil {
		write_end(e, base.cancellation_error())
		return
	}
	ask(w, .Error, message, detail, {"&&Open File"}, e, proc(data: rawptr, w: ^wb.Workbench, choice: int) {
		e := (^Json_Write)(data)
		if w != nil && choice == 0 do open_resource(w, e.resource)
		write_end(e, base.cancellation_error())
	})
}

@(private)
strip_bom :: proc(text: string) -> string {return strings.trim_prefix(text, "\ufeff")}

@(private)
json_formatting :: proc(w: ^wb.Workbench) -> base.Json_Formatting_Options {
	overrides := platform.Configuration_Overrides{override_identifier = "jsonc"}
	c := w.services.configuration
	return {
		tab_size = int(platform.configuration_service_get_number(c, "editor.tabSize", 4, overrides)),
		insert_spaces = platform.configuration_service_get_bool(c, "editor.insertSpaces", true, overrides),
		eol = "\r\n" if platform.configuration_service_get_string(c, "files.eol", "auto", overrides) == "\r\n" else "\n",
	}
}

@(private = "file")
on_read :: proc(data: rawptr, content: platform.File_Content, err: base.Error) {
	e := (^Json_Write)(data)
	w := wb.application_get_window(e.window)
	if w == nil {
		write_end(e, base.cancellation_error())
		return
	}
	missing := err != nil && platform.to_file_operation_result(err) == .File_Not_Found
	if err != nil && !missing {
		wb.sh_report(w, err)
		write_end(e, base.cancellation_error())
		return
	}
	original := "" if missing else string(content.value)
	has_bom := strings.has_prefix(original, "\ufeff")
	text := to16(strip_bom(original))
	is_empty := base.text_trim(text) == ""
	if is_empty do text = "[]" if e.is_list else "{}"

	errors := make([dynamic]base.Json_Parse_Error, context.temp_allocator)
	root := base.json_parse(text, &errors, {allow_trailing_comma = true, allow_empty_content = true}, heap())
	defer base.js_value_destroy(root, heap())
	if len(errors) > 0 {
		line, column := line_and_column(text, errors[0].offset)
		refuse(e, fmt.tprintf("Unable to write into '%s' because the file has errors.", file_name(e)),
			fmt.tprintf("%s in line %d, column %d. The file was not changed. Correct it and try again.", json_parse_error_message(errors[0].error), line, column))
		return
	}
	_, is_object := root.(^base.Js_Object)
	_, is_array := root.(^base.Js_Array)
	if root != nil && (e.is_list && !is_array || !e.is_list && !is_object) {
		refuse(e, fmt.tprintf("Unable to write into '%s'.", file_name(e)), fmt.tprintf("The file must contain %s. It was not changed.", "a list ([...])" if e.is_list else "an object ({...})"))
		return
	}

	steps := make([dynamic]Json_Step, context.temp_allocator)
	e.compute.compute(e.compute.data, root, &steps)
	options := json_formatting(w)
	result := text
	for step in steps {
		edits, ok := base.json_set_property(result, step.path, step.value, options, allocator = context.temp_allocator)
		next: string16
		if ok do next, ok = base.json_apply_edits(result, edits, context.temp_allocator)
		if !ok {
			refuse(e, fmt.tprintf("Unable to write into '%s'.", file_name(e)), "The change does not fit to the content of the file. The file was not changed.")
			return
		}
		result = next
	}
	if result == text && !is_empty || len(steps) == 0 {
		write_end(e)
		return
	}
	bytes := to8(result)
	if has_bom do bytes = joined("\ufeff", bytes)
	write: platform.Write_File_Options
	if !missing do write = {mtime = content.mtime, etag = content.etag}
	p := platform.file_service_write_file(w.services.files, e.resource, transmute([]u8)bytes, write)
	defer base.promise_release(p)
	settled_then(p, e, proc(data: rawptr, _: platform.File_Stat, err: base.Error) {
		e := (^Json_Write)(data)
		if err == nil {
			write_end(e)
			return
		}
		if platform.to_file_operation_result(err) == .File_Modified_Since && e.attempts < MAX_ATTEMPTS {
			attempt(e)
			return
		}
		if w := wb.application_get_window(e.window); w != nil do wb.sh_report(w, err)
		write_end(e, base.cancellation_error())
	})
}

// 1-based
@(private)
line_and_column :: proc(text: string16, offset: int) -> (line, column: int) {
	line, column = 1, 1
	for unit, i in base.text_units(text) {
		if i >= offset do break
		column += 1
		if unit == '\n' do line, column = line + 1, 1
	}
	return
}

// The words of VS Code's JSON support.
@(private)
json_parse_error_message :: proc(code: base.Json_Parse_Error_Code) -> string {
	switch code {
	case .Invalid_Symbol: return "Invalid symbol"
	case .Invalid_Number_Format: return "Invalid number format"
	case .Property_Name_Expected: return "Property name expected"
	case .Value_Expected: return "Value expected"
	case .Colon_Expected: return "Colon expected"
	case .Comma_Expected: return "Comma expected"
	case .Close_Brace_Expected: return "Closing brace expected"
	case .Close_Bracket_Expected: return "Closing bracket expected"
	case .End_Of_File_Expected: return "End of file expected"
	case .Invalid_Comment_Token: return "Comments are not permitted"
	case .Unexpected_End_Of_Comment: return "Unexpected end of comment"
	case .Unexpected_End_Of_String: return "Unexpected end of string"
	case .Unexpected_End_Of_Number: return "Unexpected end of number"
	case .Invalid_Unicode: return "Invalid unicode sequence in string"
	case .Invalid_Escape_Character: return "Invalid escape character in string"
	case .Invalid_Character: return "Invalid characters in string. Control characters must be escaped"
	}
	return "Invalid JSON"
}
