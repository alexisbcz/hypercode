// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/browser/{repl,breakpointWidget}.ts and
// vscode/src/vs/workbench/contrib/codeEditor/browser/simpleEditorOptions.ts (MIT).
// A small editor for expressions, with completions from the debug adapter: the input of the console and of the breakpoint widget.
package wb_debug

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:dap"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import wb "hc:workbench"

@(private = "file")
INPUT_SCHEME :: "debuginput"

@(private)
Code_Input :: struct {
	d:           ^Debug,
	id:          int,
	host:        ^dom.Element, // retained
	editor:      ^eb.Code_Editor,
	model:       ^ec.Text_Model,
	store:       base.Disposable_Store,
	data:        rawptr,
	on_change:   proc(data: rawptr), // optional: the text or the height
	history:     []string, // borrowed from the owner: completions too
	max_lines:   int,
	width:       f64,
	completes:   bool,
	uri:         base.Uri, // of the place that a breakpoint has, for the words of the program; owned
}

@(private = "file")
inputs: map[int]^Code_Input
@(private = "file")
last_input: int

@(private)
code_input_create :: proc(d: ^Debug, parent: ^dom.Element, keys: ^platform.Context_Key_Service, label, placeholder: string, max_lines: int, data: rawptr, on_change: proc(data: rawptr)) -> ^Code_Input {
	if inputs.allocator.procedure == nil do inputs.allocator = heap()
	i := wb.sh_new(Code_Input)
	last_input += 1
	i.d, i.id, i.data, i.on_change, i.max_lines, i.completes = d, last_input, data, on_change, max_lines, true
	i.store.items.allocator = heap()
	inputs[i.id] = i
	i.host = wb.sh_element(d.w.doc, "debug-code-input")
	dom.append_child(parent, i.host)
	i.model = ec.model_service_create_model(d.w.editor_services.models, string16{}, nil, base.Uri{scheme = INPUT_SCHEME, path = fmt.tprintf("/%d", i.id)}, true)
	options: eb.Editor_Construction_Options
	v := &options.values
	v[.Word_Wrap] = "on"
	v[.Overview_Ruler_Lanes] = 0.0
	v[.Glyph_Margin] = false
	v[.Line_Numbers] = "off"
	v[.Folding] = false
	v[.Select_On_Line_Numbers] = false
	v[.Hide_Cursor_In_Overview_Ruler] = true
	v[.Selection_Highlight] = false
	v[.Line_Decorations_Width] = 0.0
	v[.Overview_Ruler_Border] = false
	v[.Scroll_Beyond_Last_Line] = false
	v[.Render_Line_Highlight] = "none"
	v[.Fixed_Overflow_Widgets] = true
	v[.Drag_And_Drop] = false
	v[.Accept_Suggestion_On_Enter] = wb.sh_string(d.w, "debug.console.acceptSuggestionOnEnter", "off")
	v[.Aria_Label] = base.js_string(label, context.temp_allocator)
	v[.Placeholder] = base.js_string(placeholder, context.temp_allocator)
	v[.Font_Size] = input_font_size(d.w)
	v[.Font_Family] = base.js_string(input_font_family(d.w), context.temp_allocator)
	minimap := base.js_object_create(context.temp_allocator)
	base.js_object_set(minimap, "enabled", false)
	v[.Minimap] = minimap
	guides := base.js_object_create(context.temp_allocator)
	base.js_object_set(guides, "indentation", false)
	v[.Guides] = guides
	scrollbar := base.js_object_create(context.temp_allocator)
	base.js_object_set(scrollbar, "horizontal", "hidden")
	base.js_object_set(scrollbar, "alwaysConsumeMouseWheel", false)
	v[.Scrollbar] = scrollbar
	contributions := eb.get_some_editor_contributions({
		"editor.contrib.suggestController", "snippetController2", "editor.contrib.contextmenu", "editor.contrib.placeholderText",
		"editor.contrib.selectionClipboard", "editor.contrib.copyPasteActionController",
	}, context.temp_allocator)
	i.editor = eb.code_editor_create(d.w.services, i.host, &options, {is_simple_widget = true, contributions = contributions, context_keys = keys})
	eb.code_editor_set_model(i.editor, i.model)
	base.store_add(&i.store, base.subscribe(&i.editor.on_did_change_model_content, i, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {input_changed((^Code_Input)(data))}))
	return i
}

@(private)
input_font_size :: proc(w: ^wb.Workbench) -> f64 {
	size := wb.sh_number(w, "debug.console.fontSize", 12)
	return size if size > 0 else 12
}

@(private)
input_font_family :: proc(w: ^wb.Workbench) -> string {
	family := wb.sh_string(w, "debug.console.fontFamily", "default")
	return wb.sh_string(w, "editor.fontFamily", "Menlo, Monaco, 'Courier New', monospace") if family == "default" || family == "" else family
}

@(private = "file")
input_changed :: proc(i: ^Code_Input) {
	if i.on_change != nil do i.on_change(i.data)
}

@(private)
code_input_destroy :: proc(i: ^Code_Input) {
	if i == nil do return
	delete_key(&inputs, i.id)
	base.store_destroy(&i.store)
	eb.code_editor_set_model(i.editor, nil)
	eb.code_editor_destroy(i.editor)
	ec.model_service_destroy_model(i.d.w.editor_services.models, i.model.uri)
	base.uri_destroy(i.uri, heap())
	dom.remove(i.host)
	wb.sh_release(cast(^^dom.Node)&i.host)
	wb.sh_free_later(i)
}

@(private)
code_input_text :: proc(i: ^Code_Input) -> string {
	return base.utf16_to_string(ec.text_model_get_value(i.model, allocator = context.temp_allocator), context.temp_allocator)
}

@(private)
code_input_set_text :: proc(i: ^Code_Input, text: string) {
	value := text16(text)
	ec.text_model_set_value(i.model, value)
	eb.code_editor_set_position(i.editor, ec.text_model_get_position_at(i.model, len(value)))
}

// Returns the height that the text needs.
@(private)
code_input_layout :: proc(i: ^Code_Input, width: f64) -> f64 {
	i.width = max(width, 0)
	eb.code_editor_layout(i.editor, ec.Dimension{width = i.width, height = 20}, true)
	line := max(eb.code_editor_get_options(i.editor).line_height, 1)
	height := clamp(eb.code_editor_get_content_height(i.editor), line, line * f64(max(i.max_lines, 1)))
	eb.code_editor_layout(i.editor, ec.Dimension{width = i.width, height = height})
	return height
}

@(private)
code_input_set_placeholder :: proc(i: ^Code_Input, text: string) {
	options: ec.Editor_Options
	options.values[.Placeholder] = base.js_string(text, context.temp_allocator)
	eb.code_editor_update_options(i.editor, &options)
}

@(private)
code_input_focus :: proc(i: ^Code_Input) {eb.code_editor_focus(i.editor)}

// ---- Completions

@(private = "file")
TRIGGERS := [?]string16{".", "[", ":", ">", "\"", "'", "/", " "}

@(private)
input_completions_register :: proc(d: ^Debug) {
	p := wb.sh_new(ec.Completion_Item_Provider)
	p^ = {data = to_data(d.handle), debug_display_name = "debugConsole", trigger_characters = TRIGGERS[:3], provide_completion_items = provide}
	registry := &d.w.editor_services.language_features.completion_provider
	base.store_add(&d.store, ec.language_feature_registry_register(registry, ec.Language_Filter{scheme = INPUT_SCHEME, has_access_to_all_models = true}, p))
	base.store_add(&d.store, base.to_disposable(p, proc(data: rawptr) {free(data, heap())}))
}

@(private = "file")
Answer :: struct {
	d:        Handle,
	input:    int,
	version:  int, // of the text
	position: ec.Position,
	promise:  ^base.Promise(Maybe(ec.Completion_List)),
	s:        Handle,
	seq:      int,
	cancel:   base.Disposable,
}

@(private = "file")
Memory :: struct {
	arena: virtual.Arena,
}

@(private = "file")
dispose_list :: proc(value: Maybe(ec.Completion_List)) {
	if list, ok := value.?; ok && list.disposer.data != nil {
		memory := (^Memory)(list.disposer.data)
		virtual.arena_destroy(&memory.arena)
		free(memory, heap())
	}
}

@(private = "file")
provide :: proc(data: rawptr, model: ^ec.Text_Model, position: ec.Position, _: ec.Completion_Context, token: base.Cancellation_Token) -> ^base.Promise(Maybe(ec.Completion_List)) {
	d := get_debug(to_handle(data))
	input: ^Code_Input
	for _, i in inputs do if i.model == model do input = i
	promise := base.promise_create(Maybe(ec.Completion_List), dispose_list)
	s := focused_session(d) if d != nil else nil
	if s == nil || input == nil || !input.completes || session_state(s) == .Inactive || !s.caps.supports_completions_request {
		base.promise_resolve(promise, Maybe(ec.Completion_List)(nil) if input == nil else completions(input, position, nil))
		return promise
	}
	f := focused_frame(d)
	text := base.utf16_to_string(ec.text_model_get_value(model, allocator = context.temp_allocator), context.temp_allocator)
	a := wb.sh_new(Answer)
	a^ = {d = d.handle, input = input.id, version = ec.text_model_get_version_id(model), position = position, promise = base.promise_retain(promise), s = s.handle}
	arguments := dap.Completions_Arguments{text = text, column = position.column, line = position.line_number}
	if f != nil do arguments.frame_id = f.id
	a.seq = ask(s, dap.COMPLETIONS, arguments, a, proc(data: rawptr, body: ^dap.Completions_Response_Body, err: base.Error) {
		a := (^Answer)(data)
		input := inputs[a.input]
		if input == nil || ec.text_model_get_version_id(input.model) != a.version do base.promise_resolve(a.promise, Maybe(ec.Completion_List)(nil))
		else do base.promise_resolve(a.promise, completions(input, a.position, body.targets if err == nil else nil))
		base.dispose(&a.cancel)
		base.promise_release(a.promise)
		free(a, heap())
	})
	if base.cancellation_token_is_cancellation_requested(token) do return promise
	a.cancel = base.cancellation_token_on_cancellation_requested(token, a, proc(data: rawptr, _: struct{}) {
		a := (^Answer)(data)
		if s := get_session(a.s); s != nil && s.connection != nil do dap.connection_cancel_request(s.connection, a.seq)
	})
	return promise
}

@(private = "file")
KINDS := [dap.Completion_Item_Type]ec.Completion_Item_Kind {
	.Method = .Method, .Function = .Function, .Constructor = .Constructor, .Field = .Field, .Variable = .Variable, .Class = .Class,
	.Interface = .Interface, .Module = .Module, .Property = .Property, .Unit = .Unit, .Value = .Value, .Enum = .Enum, .Keyword = .Keyword,
	.Snippet = .Snippet, .Text = .Text, .Color = .Color, .File = .File, .Reference = .Reference, .Customcolor = .Customcolor,
}

@(private = "file")
MAX_COMPLETIONS :: 5000

@(private = "file")
completions :: proc(i: ^Code_Input, position: ec.Position, targets: []dap.Completion_Item) -> Maybe(ec.Completion_List) {
	memory := wb.sh_new(Memory)
	if virtual.arena_init_growing(&memory.arena) != nil {
		free(memory, heap())
		return nil
	}
	a: runtime.Allocator = virtual.arena_allocator(&memory.arena)
	out := make([dynamic]ec.Completion_Item, a)
	line := ec.text_model_get_line_content(i.model, position.line_number)
	word := ec.text_model_get_word_until_position(i.model, position)
	before := position.column - word.start_column
	line_start := ec.text_model_get_offset_at(i.model, {position.line_number, 1})
	for t in targets[:min(len(targets), MAX_COMPLETIONS)] {
		if t.label == "" do continue
		length := maybe_int(t.length, before) if t.length != nil else before
		start := position.column - length
		if t.start != nil {
			// Counted from the start of the text, of one line in most cases
			start = maybe_int(t.start) - line_start + 1
			if t.length == nil do length = position.column - start
		}
		if start < 1 || length < 0 || start + length > len(line) + 1 || start > position.column do continue
		item := ec.Completion_Item{kind = KINDS[t.type.? or_else .Property]}
		item.label = {label = base.string_to_utf16(one_line(t.label, 300), a), description = base.string_to_utf16(one_line(t.detail, 300), a)}
		insert := base.string_to_utf16(clipped(t.text if t.text != "" else t.label, 10_000), a)
		if at, ok := t.selection_start.?; ok && at >= 0 && at <= len(insert) {
			// A part of the text is selected afterwards
			end := clamp(at + maybe_int(t.selection_length), at, len(insert))
			b := make([dynamic]u16, a)
			units := transmute([]u16)insert
			snippet_escape(&b, units[:at])
			if end > at {
				append(&b, ..transmute([]u16)string16("${1:"))
				snippet_escape(&b, units[at:end])
				append(&b, '}')
			}
			append(&b, '$', '0')
			snippet_escape(&b, units[end:])
			insert = string16(b[:])
			item.insert_text_rules = {.Insert_As_Snippet}
		}
		item.insert_text = insert
		item.sort_text = base.string_to_utf16(clipped(t.sort_text, 300), a)
		if t.start != nil {
			replaced := transmute([]u16)line
			item.filter_text = string16(slice.concatenate([][]u16{replaced[start - 1:min(start - 1 + length, len(replaced))], transmute([]u16)item.label.label}, a) or_else nil)
		}
		item.range = {
			insert = {position.line_number, start, position.line_number, position.column},
			replace = {position.line_number, start, position.line_number, max(start + length, position.column)},
		}
		append(&out, item)
	}
	if wb.sh_bool(i.d.w, "debug.console.historySuggestions", true) {
		text := ec.text_model_get_value(i.model, allocator = context.temp_allocator)
		first := string(base.utf16_to_string(text, context.temp_allocator))
		for h, n in i.history {
			if strings.contains(h, "\n") || h == first || !strings.has_prefix(h, first) || position.line_number != 1 do continue
			whole := ec.Range{1, 1, 1, len(line) + 1}
			item := ec.Completion_Item{kind = .Text, range = {insert = whole, replace = whole}}
			item.insert_text = base.string_to_utf16(h, a)
			item.label = {label = item.insert_text}
			item.sort_text = base.string_to_utf16(fmt.tprintf("ZZZ%05d", len(i.history) - n), a)
			append(&out, item)
		}
	}
	return ec.Completion_List{suggestions = out[:], disposer = {memory, nil}} // the receiver has nothing to call: dispose_list ends the memory with the promise
}

@(private = "file")
snippet_escape :: proc(b: ^[dynamic]u16, text: []u16) {
	for c in text {
		if c == '$' || c == '}' || c == '\\' do append(b, '\\')
		append(b, c)
	}
}
