// Written for Hypercode; behaviour follows
// vscode/src/vs/workbench/contrib/terminal/browser/{terminalEditor,terminalEditorInput,terminalEditorService,terminalEditorSerializer}.ts (MIT)
// Terminals in the editor area.
package wb_terminal

import "core:slice"
import "core:strings"
import "hc:base"
import "hc:dom"
import "hc:platform"
import tui "hc:terminal_ui"
import wb "hc:workbench"

EDITOR_INPUT_TYPE :: "workbench.editors.terminal"
@(private = "file")
EDITOR_PANE_ID :: "terminalEditor"

Terminal_Editor_Input :: struct {
	using input: wb.Editor_Input,
	window:      int,
	instance:    ^Instance, // nil after it ended or moved to the panel
}

@(private = "file")
Terminal_Pane :: struct {
	using pane: wb.Editor_Pane,
	w:          ^wb.Workbench,
	shown:      ^Terminal_Editor_Input, // retained
	visible:    bool,
}

@(private = "file")
input_procs := wb.Editor_Input_Procs {
	confirm_close = proc(input: ^wb.Editor_Input) -> ^base.Promise(bool) {
		i := (^Terminal_Editor_Input)(input).instance
		return confirm_kill(i.t, {i}) if i != nil else nil
	},
	get_name = proc(input: ^wb.Editor_Input, allocator := context.allocator) -> string {
		i := (^Terminal_Editor_Input)(input).instance
		return strings.clone(i.title if i != nil else "Terminal", allocator)
	},
	get_description = proc(input: ^wb.Editor_Input, verbosity: wb.Editor_Title_Verbosity, allocator := context.allocator) -> string {
		i := (^Terminal_Editor_Input)(input).instance
		return strings.clone(i.description if i != nil else "", allocator)
	},
	get_title = proc(input: ^wb.Editor_Input, verbosity: wb.Editor_Title_Verbosity, allocator := context.allocator) -> string {
		i := (^Terminal_Editor_Input)(input).instance
		return strings.clone(i.title if i != nil else "Terminal", allocator)
	},
	get_icon = proc(input: ^wb.Editor_Input) -> base.Theme_Icon {
		i := (^Terminal_Editor_Input)(input).instance
		if i == nil do return base.CODICON_TERMINAL
		if s := status_primary(i); s != nil do return s.icon
		return instance_icon(i)
	},
	matches = proc(input, other: ^wb.Editor_Input) -> bool {return input == other},
	copy = proc(input: ^wb.Editor_Input) -> ^wb.Editor_Input {
		parent := (^Terminal_Editor_Input)(input).instance
		if parent == nil do return wb.editor_input_retain(input)
		i := instance_create(parent.t, launch_for_split(parent))
		instance_start(i)
		return &editor_input_for(i).input
	},
	destroy = proc(input: ^wb.Editor_Input) {
		e := (^Terminal_Editor_Input)(input)
		if i := e.instance; i != nil {
			i.editor = nil
			instance_dispose(i)
		}
		base.emitter_destroy(&e.on_did_change_label)
		base.emitter_destroy(&e.on_did_change_dirty)
		base.emitter_destroy(&e.on_did_change_capabilities)
		base.emitter_destroy(&e.on_will_dispose)
		free(e, wb.sh_heap())
	},
}

// The one reference goes to the caller.
@(private)
editor_input_for :: proc(i: ^Instance) -> ^Terminal_Editor_Input {
	e := wb.sh_new(Terminal_Editor_Input)
	wb.editor_input_init(&e.input, EDITOR_INPUT_TYPE, &input_procs, {.Singleton})
	e.window, e.instance = i.t.w.id, i
	i.editor = e
	instance_apply_theme(i)
	return e
}

// Opens a terminal that is nowhere in the editor area.
@(private)
editor_open :: proc(i: ^Instance, target: wb.Open_Editor_Target, preserve_focus := false) {
	e := editor_input_for(i)
	w := i.t.w
	p := w.editors.open_input(w.editors.data, &e.input, {preserve_focus = preserve_focus, pinned = true}, target)
	base.promise_release(p)
	wb.editor_input_release(&e.input)
}

// The terminal of the active editor, or nil.
@(private)
terminal_editor_active :: proc(t: ^Terminals) -> ^Instance {
	if t.w.editors.active_input == nil do return nil
	input := t.w.editors.active_input(t.w.editors.data)
	if input == nil || input.type_id != EDITOR_INPUT_TYPE do return nil
	return (^Terminal_Editor_Input)(input).instance
}

// The area may keep a closed editor to open it again, but its process ends.
@(private)
editor_closed :: proc(data: rawptr, input: ^wb.Editor_Input) {
	t := (^Terminals)(data)
	if t.closing || input.type_id != EDITOR_INPUT_TYPE do return
	i := (^Terminal_Editor_Input)(input).instance
	if i == nil do return
	// It may only have moved to another group
	base.set_timeout(0, instance_ref(i), proc(data: rawptr) {
		defer free_ref(data)
		instance := instance_resolve((^Instance_Ref)(data))
		if instance == nil || instance.editor == nil || instance.t.closing do return
		editors := &instance.t.w.editors
		all := editors.all_inputs(editors.data, context.temp_allocator)
		if slice.contains(all, &instance.editor.input) do return
		instance.editor.instance = nil
		instance.editor = nil
		instance_dispose(instance)
	})
}

@(private = "file")
hide :: proc(p: ^Terminal_Pane) {
	if p.shown == nil do return
	if i := p.shown.instance; i != nil && i.element.parent == p.element do dom.remove(i.element)
	input := p.shown
	p.shown = nil
	wb.editor_input_release(&input.input)
}

@(private = "file")
pane_procs := wb.Editor_Pane_Procs {
	set_input = proc(pane: ^wb.Editor_Pane, input: ^wb.Editor_Input, options: ^platform.Text_Editor_Options, token: base.Cancellation_Token) -> ^base.Promise(struct{}) {
		p := (^Terminal_Pane)(pane)
		wb.editor_input_retain(input)
		hide(p)
		p.shown = (^Terminal_Editor_Input)(input)
		if i := p.shown.instance; i != nil {
			dom.append_child(p.element, i.element)
			i.t.last_editor = i
			set_active(i)
			context_keys_update(i.t)
		}
		return base.promise_resolved(struct{}{})
	},
	clear_input = proc(pane: ^wb.Editor_Pane) {hide((^Terminal_Pane)(pane))},
	layout = proc(pane: ^wb.Editor_Pane, width, height: f64) {
		p := (^Terminal_Pane)(pane)
		dom.style_set_px(p.element, .Width, width)
		dom.style_set_px(p.element, .Height, height)
	},
	focus = proc(pane: ^wb.Editor_Pane) {
		p := (^Terminal_Pane)(pane)
		if p.shown != nil && p.shown.instance != nil do tui.view_focus(p.shown.instance.view)
	},
	destroy = proc(pane: ^wb.Editor_Pane) {
		p := (^Terminal_Pane)(pane)
		hide(p)
		base.emitter_destroy(&p.on_did_change_selection)
		base.emitter_destroy(&p.on_did_change_control)
		base.emitter_destroy(&p.on_did_focus)
		if p.element.parent != nil do dom.remove(p.element)
		wb.sh_release(&p.element)
		free(p, wb.sh_heap())
	},
}

@(private = "file")
INPUT_TYPES := [?]string{EDITOR_INPUT_TYPE}

@(private)
register_terminal_editor :: proc() {
	wb.register_editor_pane({
		id = EDITOR_PANE_ID, name = "Terminal", input_types = INPUT_TYPES[:],
		create = proc(data: rawptr, w: ^wb.Workbench) -> ^wb.Editor_Pane {
			p := wb.sh_new(Terminal_Pane)
			p.w, p.procs = w, &pane_procs
			p.element = wb.sh_element(w.doc, "terminal-editor integrated-terminal")
			return &p.pane
		},
	})
	wb.register_editor_serializer({
		type_id = EDITOR_INPUT_TYPE,
		serialize = proc(data: rawptr, w: ^wb.Workbench, input: ^wb.Editor_Input, allocator := context.allocator) -> (text: string, ok: bool) {
			i := (^Terminal_Editor_Input)(input).instance
			if i == nil || i.launch.kind != .Shell || i.launch.transient || !persistence_enabled(i.t) do return
			o := instance_to_json(i, context.temp_allocator)
			return base.js_value_stringify(o, allocator = allocator), true
		},
		deserialize = proc(data: rawptr, w: ^wb.Workbench, text: string) -> ^wb.Editor_Input {
			t := terminals_of(w)
			if t == nil || !persistence_enabled(t) || !may_start(t) do return nil
			o, ok := base.json_parse(text, allocator = context.temp_allocator).(^base.Js_Object)
			if !ok do return nil
			i := instance_from_json(t, o)
			instance_start(i)
			return &editor_input_for(i).input
		},
	})
}
