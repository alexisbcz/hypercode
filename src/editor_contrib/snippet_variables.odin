// Ported from vscode/src/vs/editor/contrib/snippet/browser/snippetVariables.ts, common/snippetVariableNames.ts (MIT)
//
// Upstream chains one resolver per group of names. No name belongs to two groups, so this is one resolver.
package editor_contrib

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

SNIPPET_KNOWN_VARIABLE_NAMES := [?]string {
	"CURRENT_YEAR",
	"CURRENT_YEAR_SHORT",
	"CURRENT_MONTH",
	"CURRENT_DATE",
	"CURRENT_HOUR",
	"CURRENT_MINUTE",
	"CURRENT_SECOND",
	"CURRENT_MILLISECOND",
	"CURRENT_DAY_NAME",
	"CURRENT_DAY_NAME_SHORT",
	"CURRENT_MONTH_NAME",
	"CURRENT_MONTH_NAME_SHORT",
	"CURRENT_SECONDS_UNIX",
	"CURRENT_MILLISECONDS_UNIX",
	"CURRENT_TIMEZONE_OFFSET",
	"CURRENT_TIMEZONE_NAME",
	"SELECTION",
	"CLIPBOARD",
	"TM_SELECTED_TEXT",
	"TM_CURRENT_LINE",
	"TM_CURRENT_WORD",
	"TM_LINE_INDEX",
	"TM_LINE_NUMBER",
	"TM_FILENAME",
	"TM_FILENAME_BASE",
	"TM_DIRECTORY",
	"TM_DIRECTORY_BASE",
	"TM_FILEPATH",
	"CURSOR_INDEX",
	"CURSOR_NUMBER",
	"RELATIVE_FILEPATH",
	"BLOCK_COMMENT_START",
	"BLOCK_COMMENT_END",
	"LINE_COMMENT",
	"WORKSPACE_NAME",
	"WORKSPACE_FOLDER",
	"RANDOM",
	"RANDOM_HEX",
	"UUID",
}

// What the variables of one inserted snippet refer to. Everything is borrowed.
Snippet_Variables :: struct {
	model:               ^ec.Text_Model,
	labels:              ^platform.Label_Service,
	workspace:           ^platform.Workspace_Context_Service, // may be nil
	selection:           ec.Selection,
	selection_idx:       int,
	selection_count:     int,
	clipboard_text:      Maybe(string16),
	clipboard_spread:    bool, // one line of the clipboard per cursor, if the numbers match
	overtyping_capturer: ^Overtyping_Capturer, // may be nil
	now:                 time.Time,
}

// `v` must stay where it is.
snippet_variables_resolver :: proc(v: ^Snippet_Variables) -> Snippet_Variable_Resolver {
	return {v, proc(data: rawptr, variable: ^Snippet_Marker, allocator: runtime.Allocator) -> (string16, bool) {
		return resolve(cast(^Snippet_Variables)data, variable, allocator)
	}}
}

@(private = "file")
resolve :: proc(v: ^Snippet_Variables, variable: ^Snippet_Marker, allocator: runtime.Allocator) -> (value: string16, ok: bool) {
	temp := context.temp_allocator
	name := base.utf16_to_string(variable.value, temp)

	utf8 :: proc(s: string, allocator: runtime.Allocator) -> (string16, bool) {return base.string_to_utf16(s, allocator), true}
	format :: proc(allocator: runtime.Allocator, f: string, args: ..any) -> (string16, bool) {
		return base.string_to_utf16(fmt.tprintf(f, ..args), allocator), true
	}

	switch name {
	// selection
	case "SELECTION", "TM_SELECTED_TEXT":
		return resolve_selection(v, variable, allocator)
	case "TM_CURRENT_LINE":
		return base.text_clone(ec.text_model_get_line_content(v.model, v.selection.position_line_number), allocator), true
	case "TM_CURRENT_WORD":
		word, has_word := ec.text_model_get_word_at_position(v.model, {v.selection.position_line_number, v.selection.position_column})
		if !has_word || len(word.word) == 0 do return
		return base.text_clone(word.word, allocator), true
	case "TM_LINE_INDEX":
		return format(allocator, "%d", v.selection.position_line_number - 1)
	case "TM_LINE_NUMBER":
		return format(allocator, "%d", v.selection.position_line_number)
	case "CURSOR_INDEX":
		return format(allocator, "%d", v.selection_idx)
	case "CURSOR_NUMBER":
		return format(allocator, "%d", v.selection_idx + 1)

	// model
	case "TM_FILENAME":
		return utf8(base.posix_basename(base.uri_fs_path(v.model.uri, temp)), allocator)
	case "TM_FILENAME_BASE":
		file := base.posix_basename(base.uri_fs_path(v.model.uri, temp))
		if idx := strings.last_index_byte(file, '.'); idx > 0 do file = file[:idx]
		return utf8(file, allocator)
	case "TM_DIRECTORY":
		if base.posix_dirname(base.uri_fs_path(v.model.uri, temp)) == "." do return "", true
		return utf8(platform.label_service_get_uri_label(v.labels, base.resources_dirname(v.model.uri, temp), allocator = temp), allocator)
	case "TM_DIRECTORY_BASE":
		directory := base.posix_dirname(base.uri_fs_path(v.model.uri, temp))
		if directory == "." do return "", true
		return utf8(base.posix_basename(directory), allocator)
	case "TM_FILEPATH":
		return utf8(platform.label_service_get_uri_label(v.labels, v.model.uri, allocator = temp), allocator)
	case "RELATIVE_FILEPATH":
		return utf8(platform.label_service_get_uri_label(v.labels, v.model.uri, {relative = true, no_prefix = true}, temp), allocator)

	// clipboard
	case "CLIPBOARD":
		text := v.clipboard_text.? or_return
		if len(text) == 0 do return
		if v.clipboard_spread {
			// `spread` is assigning each cursor a line of the clipboard text whenever the line count equals the cursor count
			lines := base.split_lines(text, temp)
			count := 0
			for line in lines do if !base.is_falsy_or_whitespace(line) {
				lines[count] = line
				count += 1
			}
			if count == v.selection_count do text = lines[v.selection_idx]
		}
		return base.text_clone(text, allocator), true

	// comments
	case "LINE_COMMENT", "BLOCK_COMMENT_START", "BLOCK_COMMENT_END":
		language := ec.text_model_get_language_id_at_position(v.model, v.selection.selection_start_line_number, v.selection.selection_start_column)
		configuration := ec.language_configuration_service_get_language_configuration(v.model.language_configuration, language)
		comments := configuration.comments.? or_return
		token := comments.line_comment_token
		if name == "BLOCK_COMMENT_START" do token = comments.block_comment_start_token
		if name == "BLOCK_COMMENT_END" do token = comments.block_comment_end_token
		if len(token) == 0 do return
		return base.text_clone(token, allocator), true

	// workspace
	case "WORKSPACE_NAME", "WORKSPACE_FOLDER":
		if v.workspace == nil do return
		return resolve_workspace(v, name == "WORKSPACE_NAME", allocator)

	// random
	case "RANDOM":
		return format(allocator, "%06d", rand.int_max(1_000_000))
	case "RANDOM_HEX":
		return format(allocator, "%06x", rand.int_max(1 << 24))
	case "UUID":
		return utf8(base.generate_uuid(temp), allocator)
	}

	if strings.has_prefix(name, "CURRENT_") do return resolve_time(v, name[len("CURRENT_"):], allocator)
	return
}

@(private = "file")
resolve_selection :: proc(v: ^Snippet_Variables, variable: ^Snippet_Marker, allocator: runtime.Allocator) -> (string16, bool) {
	temp := context.temp_allocator
	value := ec.text_model_get_value_in_range(v.model, v.selection.range, allocator = temp)
	is_multiline := v.selection.start_line_number != v.selection.end_line_number

	// If there was no selected text, try to get last overtyped text
	if len(value) == 0 && v.overtyping_capturer != nil {
		if info, ok := overtyping_capturer_get_last_overtyped_info(v.overtyping_capturer, v.selection_idx); ok {
			value = info.value
			is_multiline = info.multiline
		}
	}
	if len(value) == 0 do return "", false

	snippet := snippet_marker_snippet(variable)
	if !is_multiline || snippet == nil do return base.text_clone(value, allocator), true

	// Selection is a multiline string which we indentation we now need to adjust. We compare the indentation of this variable with the
	// indentation at the editor position and add potential extra indentation to the value
	line := ec.text_model_get_line_content(v.model, v.selection.start_line_number)
	line_leading_whitespace := base.get_leading_whitespace(line, 0, v.selection.start_column - 1)

	var_leading_whitespace := line_leading_whitespace
	w := snippet_walk(snippet)
	for marker in snippet_walk_next(&w) {
		if marker == variable do break
		if marker.kind == .Text {
			lines := base.split_lines(marker.value, temp)
			var_leading_whitespace = base.get_leading_whitespace(lines[len(lines) - 1])
		}
	}
	extra := var_leading_whitespace[base.common_prefix_length(var_leading_whitespace, line_leading_whitespace):]

	out := base.text_buffer(u16, len(value) + 16, allocator)
	units := base.text_units(value)
	for unit, i in units {
		append(&out, unit)
		if unit == '\n' || unit == '\r' && (i + 1 == len(units) || units[i + 1] != '\n') do append(&out, ..base.text_units(extra))
	}
	return base.text_finish(out), true
}

@(private = "file")
resolve_workspace :: proc(v: ^Snippet_Variables, name: bool, allocator: runtime.Allocator) -> (string16, bool) {
	temp := context.temp_allocator
	workspace := v.workspace.get_workspace(v.workspace.data)
	if workspace == nil do return "", false
	identifier := platform.to_workspace_identifier(workspace)
	if platform.is_empty_workspace_identifier(identifier) do return "", false

	if folder, is_folder := identifier.uri.?; is_folder && platform.is_single_folder_workspace_identifier(identifier) {
		result := base.posix_basename(folder.path) if name else base.normalize_drive_letter(base.uri_fs_path(folder, temp), allocator = temp)
		return base.string_to_utf16(result, allocator), true
	}

	config, has_config := identifier.config_path.?
	if !has_config do return "", false
	filename := base.posix_basename(config.path)
	if name {
		if strings.has_suffix(filename, platform.WORKSPACE_EXTENSION) do filename = filename[:max(len(filename) - len(platform.WORKSPACE_EXTENSION) - 1, 0)]
		return base.string_to_utf16(filename, allocator), true
	}
	folder_path := base.uri_fs_path(config, temp)
	if strings.has_suffix(folder_path, filename) do folder_path = folder_path[:max(len(folder_path) - len(filename) - 1, 0)]
	return base.string_to_utf16(base.normalize_drive_letter(folder_path, allocator = temp) if folder_path != "" else "/", allocator), true
}

@(private = "file")
DAY_NAMES := [7]string{"Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"}
@(private = "file")
MONTH_NAMES := [12]string{"January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"}

@(private = "file")
resolve_time :: proc(v: ^Snippet_Variables, name: string, allocator: runtime.Allocator) -> (string16, bool) {
	milliseconds := time.to_unix_nanoseconds(v.now) / 1_000_000
	seconds := posix.time_t(milliseconds / 1000)
	tm: posix.tm
	posix.localtime_r(&seconds, &tm)
	year := int(tm.tm_year) + 1900

	text: string
	switch name {
	case "YEAR": text = fmt.tprintf("%d", year)
	case "YEAR_SHORT": text = fmt.tprintf("%02d", year % 100)
	case "MONTH": text = fmt.tprintf("%02d", int(tm.tm_mon) + 1)
	case "DATE": text = fmt.tprintf("%02d", int(tm.tm_mday))
	case "HOUR": text = fmt.tprintf("%02d", int(tm.tm_hour))
	case "MINUTE": text = fmt.tprintf("%02d", int(tm.tm_min))
	case "SECOND": text = fmt.tprintf("%02d", int(tm.tm_sec))
	case "MILLISECOND": text = fmt.tprintf("%03d", milliseconds % 1000)
	case "DAY_NAME": text = DAY_NAMES[tm.tm_wday]
	case "DAY_NAME_SHORT": text = DAY_NAMES[tm.tm_wday][:3]
	case "MONTH_NAME": text = MONTH_NAMES[tm.tm_mon]
	case "MONTH_NAME_SHORT": text = MONTH_NAMES[tm.tm_mon][:3]
	case "SECONDS_UNIX": text = fmt.tprintf("%d", milliseconds / 1000)
	case "MILLISECONDS_UNIX": text = fmt.tprintf("%d", milliseconds)
	case "TIMEZONE_OFFSET":
		minutes := abs(int(tm.tm_gmtoff)) / 60
		text = fmt.tprintf("%s%02d:%02d", "-" if tm.tm_gmtoff < 0 else "+", minutes / 60, minutes % 60)
	case "TIMEZONE_NAME": text = timezone_name()
	case: return "", false
	}
	return base.string_to_utf16(text, allocator), true
}

// The IANA name, like "Europe/Paris". Temporary.
@(private = "file")
timezone_name :: proc() -> string {
	if name, ok := os.lookup_env("TZ", context.temp_allocator); ok && name != "" do return strings.trim_prefix(name, ":")
	buffer: [1024]c.char
	n := posix.readlink("/etc/localtime", raw_data(buffer[:]), len(buffer))
	if n > 0 {
		path := string((cast([^]u8)raw_data(buffer[:]))[:n])
		if i := strings.index(path, "zoneinfo/"); i >= 0 do return strings.clone(path[i + len("zoneinfo/"):], context.temp_allocator)
	}
	return "UTC"
}
