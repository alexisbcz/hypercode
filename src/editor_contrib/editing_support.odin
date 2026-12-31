// Written for Hypercode. Small helpers of the editing features (find, folding, lines, words, clipboard, ...) that upstream has in
// its base classes or writes out in every file.
package editor_contrib

import "base:runtime"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import "hc:regex"

@(private)
Editing_Mod :: enum u8 {
	Ctrl_Cmd,
	Shift,
	Alt,
	Win_Ctrl,
}

@(private)
EDITING_WEIGHT :: int(platform.Keybinding_Weight.Editor_Contrib)

// Contributions and commands allocate here, because callbacks may run under any context.
@(private)
editing_heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

// `KeyMod.CtrlCmd | KeyCode.KeyK`
@(private)
editing_key :: proc(mods: bit_set[Editing_Mod], code: base.Key_Code) -> u32 {
	key := u32(code)
	if .Ctrl_Cmd in mods do key |= base.KEY_MOD_CTRL_CMD
	if .Shift in mods do key |= base.KEY_MOD_SHIFT
	if .Alt in mods do key |= base.KEY_MOD_ALT
	if .Win_Ctrl in mods do key |= base.KEY_MOD_WIN_CTRL
	return key
}

// `KeyChord(CtrlCmd+K, second)`
@(private)
editing_chord_k :: proc(second: u32) -> u32 {
	return base.key_chord(editing_key({.Ctrl_Cmd}, .Key_K), second)
}

@(private)
editing_text_input_focus :: proc() -> ^platform.Context_Key_Expression {
	return platform.raw_context_key_expr(ec.EDITOR_CONTEXT_TEXT_INPUT_FOCUS)
}

@(private)
editing_editor_text_focus :: proc() -> ^platform.Context_Key_Expression {
	return platform.raw_context_key_expr(ec.EDITOR_CONTEXT_TEXT_FOCUS)
}

// Runs the commands between two undo stops. `commands` is borrowed, the commands themselves are taken over.
@(private)
editing_execute_commands :: proc(editor: ^eb.Code_Editor, id: string, commands: []ec.I_Command) {
	eb.code_editor_push_undo_stop(editor)
	eb.code_editor_execute_commands(editor, id, commands)
	eb.code_editor_push_undo_stop(editor)
}

@(private)
editing_args_object :: proc(args: base.Js_Value) -> ^base.Js_Object {
	object, _ := args.(^base.Js_Object)
	return object
}

// nil if the property is missing or is no boolean.
@(private)
editing_args_bool :: proc(args: base.Js_Value, key: string) -> Maybe(bool) {
	object := editing_args_object(args)
	if object == nil do return nil
	value, ok := base.js_object_get(object, key).(bool)
	return value if ok else nil
}

@(private)
editing_args_number :: proc(args: base.Js_Value, key: string) -> Maybe(int) {
	object := editing_args_object(args)
	if object == nil do return nil
	value, ok := base.js_object_get(object, key).(f64)
	return int(value) if ok else nil
}

// "" if the property is missing or is no string. Borrowed from `args`.
@(private)
editing_args_string :: proc(args: base.Js_Value, key: string) -> string {
	object := editing_args_object(args)
	if object == nil do return ""
	return base.js_object_get(object, key).(string) or_else ""
}

// Whether the cursor may write here: the editor has a model and is not read-only.
@(private)
editing_has_model :: proc(editor: ^eb.Code_Editor) -> bool {
	return eb.code_editor_has_model(editor)
}

// ILanguageConfigurationService. It lives longer than all editors.
@(private)
editing_language_configuration_service :: proc(services: ^platform.Services) -> ^ec.Language_Configuration_Service {
	models := platform.services_get(services, ec.Model_Service)
	return models.services.language_configuration if models != nil else nil
}

// Joined in the temporary allocator.
@(private)
editing_concat :: proc(parts: ..string16) -> string16 {
	total := 0
	for part in parts do total += len(part)
	out := make([dynamic]u16, 0, total, context.temp_allocator)
	for part in parts do append(&out, ..transmute([]u16)part)
	return string16(out[:])
}

@(private)
editing_join_lines :: proc(lines: []string16) -> string16 {
	total := len(lines)
	for line in lines do total += len(line)
	out := make([dynamic]u16, 0, total, context.temp_allocator)
	for line, i in lines {
		if i > 0 do append(&out, '\n')
		append(&out, ..transmute([]u16)line)
	}
	return string16(out[:])
}

// `getSpaceCnt`
@(private)
editing_get_space_count :: proc(indentation: string16, tab_size: int) -> (count: int) {
	for i in 0 ..< len(indentation) do count += tab_size if indentation[i] == '\t' else 1
	return
}

// `generateIndent`, in the temporary allocator.
@(private)
editing_generate_indent :: proc(space_count: int, tab_size: int, insert_spaces: bool) -> string16 {
	spaces := max(space_count, 0)
	tabs := 0
	if !insert_spaces do tabs, spaces = spaces / tab_size, spaces % tab_size
	out := make([]u16, tabs + spaces, context.temp_allocator)
	for &unit, i in out do unit = '\t' if i < tabs else ' '
	return string16(out)
}

@(private = "file")
Program_Key :: struct {
	pattern: string,
	flags:   regex.Flags,
}
@(private = "file")
programs: map[Program_Key]^regex.Program

// A constant pattern of the source code, compiled once for the process. Only for the main thread.
@(private)
editing_program :: proc(pattern: string, flags: regex.Flags) -> ^regex.Program {
	if program, ok := programs[{pattern, flags}]; ok do return program
	if programs.allocator.procedure == nil do programs.allocator = editing_heap()
	program, err := regex.compile(pattern, flags, editing_heap())
	assert(err.kind == .None, pattern)
	programs[{pattern, flags}] = program
	return program
}

// `text.replace(regex, callback)` for a global regex. `replace` appends the text for one match; groups that took no part are
// empty. The result is in the temporary allocator.
@(private)
editing_replace_all :: proc(program: ^regex.Program, text: string16, replace: proc(out: ^[dynamic]u16, groups: []string16)) -> string16 {
	units := transmute([]u16)text
	out := make([dynamic]u16, 0, len(units), context.temp_allocator)
	matcher: regex.Matcher
	regex.matcher_init(&matcher)
	defer regex.matcher_destroy(&matcher)
	searcher: regex.Searcher
	regex.searcher_init(&searcher, program, &matcher)
	regex.searcher_reset(&searcher, 0)
	last := 0
	for {
		match, status := regex.searcher_next(&searcher, {units = units})
		if status != .Match do break
		whole := match.captures[0]
		append(&out, ..units[last:whole.start])
		replace(&out, regex.match_strings({units = units}, match, context.temp_allocator))
		last = whole.end
	}
	append(&out, ..units[last:])
	return string16(out[:])
}

// `text.split(regex)` for a global regex without groups and without empty matches. The parts borrow from `text`, the slice is
// in the temporary allocator.
@(private)
editing_split :: proc(program: ^regex.Program, text: string16) -> []string16 {
	parts := make([dynamic]string16, context.temp_allocator)
	matcher: regex.Matcher
	regex.matcher_init(&matcher)
	defer regex.matcher_destroy(&matcher)
	searcher: regex.Searcher
	regex.searcher_init(&searcher, program, &matcher)
	regex.searcher_reset(&searcher, 0)
	last := 0
	for {
		match, status := regex.searcher_next(&searcher, {units = transmute([]u16)text})
		if status != .Match do break
		append(&parts, text[last:match.captures[0].start])
		last = match.captures[0].end
	}
	append(&parts, text[last:])
	return parts[:]
}
