// Records keys: the box "Press desired key combination", and the pieces for searching by keys. Behaviour follows
// vscode/src/vs/workbench/contrib/preferences/browser/keybindingWidgets.ts (MIT).
package wb_settings

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"
import "hc:platform_ui"
import wb "hc:workbench"

// Up to two chords as keybindings.json writes them.
@(private)
Key_Recording :: struct {
	chords: [2]string, // owned
	count:  int,
}

@(private)
recording_clear :: proc(r: ^Key_Recording) {
	for &c in r.chords do wb.sh_assign(&c, "")
	r.count = 0
}

@(private)
recording_free :: proc(r: ^Key_Recording) {
	for c in r.chords do delete(c, heap())
	r^ = {}
}

// Temporary.
@(private)
recording_text :: proc(r: ^Key_Recording) -> string {return strings.join(r.chords[:r.count], " ", context.temp_allocator)}

// Takes a key press. false when it is only a modifier key.
@(private)
recording_add :: proc(r: ^Key_Recording, w: ^wb.Workbench, e: ^dom.Event) -> bool {
	event := base_ui.standard_keyboard_event(e)
	#partial switch event.key_code {
	case .Ctrl, .Shift, .Alt, .Meta, .Unknown: if event.key_code != .Unknown || e.code == "" do return false
	}
	resolved := platform.keybinding_service_resolve_keyboard_event(w.services.keybindings, platform_ui.to_keyboard_event(&event))
	defer if resolved.destroy != nil do resolved.destroy(resolved.data)
	text := resolved.get_user_settings_label(resolved.data, context.temp_allocator).? or_else ""
	if text == "" do return false
	if r.count == len(r.chords) do recording_clear(r)
	wb.sh_assign(&r.chords[r.count], text)
	r.count += 1
	return true
}

// ---------------------------------------------------------------------------------------------------------------------
// The box

Define_Done :: proc(data: rawptr, w: ^wb.Workbench, keys: string, ok: bool)

@(private = "file")
Define_Box :: struct {
	window:    int,
	root:      ^dom.Element, // retained
	field:     ^dom.Element,
	output:    ^dom.Element,
	hint:      ^dom.Element,
	conflict:  ^dom.Element,
	label:     ^base_ui.Keybinding_Label,
	recording: Key_Recording,
	except:    string, // owned: the command that gets the keys
	previous:  ^dom.Element, // retained: had the focus
	closing:   bool,
	timer:     base.Timer,
	data:      rawptr,
	done:      Define_Done,
}

@(private = "file")
open_boxes: [dynamic]^Define_Box

// Asks for keys inside of `parent`. Calls back once, later, with the keys in the form of keybindings.json, or `ok` false.
@(private)
define_keybinding :: proc(w: ^wb.Workbench, parent: ^dom.Element, command: string, data: rawptr, done: Define_Done) {
	b := new_clone(Define_Box{window = w.id, data = data, done = done, except = strings.clone(command, heap())}, heap())
	if active := dom.active_element(w.doc); active != nil do b.previous = dom.node_retain(active)
	b.root = dom.node_retain(wb.sh_append(parent, "define-keybinding"))
	dom.set_attribute(b.root, "role", "dialog")
	title := "Press desired key combination and then press ENTER."
	text_element(b.root, "define-keybinding-title", title)
	b.field = wb.sh_append(b.root, "define-keybinding-field")
	dom.set_attribute(b.field, "tabindex", "0")
	dom.set_attribute(b.field, "role", "textbox")
	dom.set_attribute(b.field, "aria-label", joined(title, " ESCAPE to cancel."))
	b.output = wb.sh_append(b.root, "define-keybinding-output")
	b.hint = wb.sh_append(b.root, "define-keybinding-hint")
	b.conflict = wb.sh_append(b.root, "define-keybinding-conflict")
	b.label = base_ui.keybinding_label_create(b.output, base.OS, {styles = platform_ui.DEFAULT_KEYBINDING_LABEL_STYLES})
	_ = dom.add_listener(b.field, .Key_Down, b, on_key, {capture = true})
	_ = dom.add_listener(b.field, .Blur, b, proc(data: rawptr, _: ^dom.Event) {close_box((^Define_Box)(data), false)})
	if open_boxes == nil do open_boxes = make([dynamic]^Define_Box, heap())
	append(&open_boxes, b)
	dom.focus(b.field)
}

@(private = "file")
on_key :: proc(data: rawptr, e: ^dom.Event) {
	b := (^Define_Box)(data)
	base_ui.event_helper_stop(e, true) // no shortcut runs while the user chooses one
	plain := !e.ctrl_key && !e.shift_key && !e.alt_key && !e.meta_key
	if e.key == "Escape" && plain {
		close_box(b, false)
		return
	}
	if e.key == "Enter" && plain {
		close_box(b, b.recording.count > 0)
		return
	}
	w := wb.application_get_window(b.window)
	if w == nil || !recording_add(&b.recording, w, e) do return
	keys := recording_text(&b.recording)
	dom.set_text_utf8(b.field, keys)
	hint := ""
	for k in platform.keybinding_service_resolve_user_binding(w.services.keybindings, keys) {
		resolved := k
		base_ui.keybinding_label_set(b.label, &resolved)
		if !k.is_wysiwyg(k.data) do hint = fmt.tprintf("On this keyboard layout: %s. The file names the key by its place on the keyboard: %s.", k.get_label(k.data, context.temp_allocator).? or_else "", keys)
		break
	}
	dom.set_text_utf8(b.hint, hint)
	model := keybindings_model_create(w)
	defer keybindings_model_destroy(model)
	others := make([dynamic]string, context.temp_allocator)
	for entry in keybinding_conflicts(model, keys) do if entry.command != b.except do append(&others, entry.title if entry.title != "" else entry.command)
	text := ""
	if len(others) > 0 do text = fmt.tprintf("%s: %s%s", "1 existing command has this keybinding" if len(others) == 1 else fmt.tprintf("%d existing commands have this keybinding", len(others)),
		strings.join(others[:min(len(others), 3)], ", ", context.temp_allocator), ", ..." if len(others) > 3 else "")
	dom.set_text_utf8(b.conflict, text)
	dom.announce(w.doc, joined(keys, ". ", text))
}

@(private = "file")
close_box :: proc(b: ^Define_Box, ok: bool) {
	if b.closing do return
	b.closing = true
	if !ok do b.recording.count = 0
	b.timer = base.set_timeout(0, b, proc(data: rawptr) {finish_box((^Define_Box)(data))})
}

@(private = "file")
finish_box :: proc(b: ^Define_Box) {
	for other, i in open_boxes do if other == b {
		unordered_remove(&open_boxes, i)
		break
	}
	if len(open_boxes) == 0 {
		delete(open_boxes)
		open_boxes = nil
	}
	keys := recording_text(&b.recording)
	w := wb.application_get_window(b.window)
	base_ui.keybinding_label_destroy(b.label)
	if b.root.parent != nil do dom.remove(b.root)
	if w != nil && b.previous != nil && b.previous.parent != nil do dom.focus(b.previous)
	wb.sh_release(&b.previous)
	wb.sh_release(&b.root)
	b.done(b.data, w, keys, w != nil && keys != "")
	recording_free(&b.recording)
	delete(b.except, heap())
	free(b, heap())
}

// For the end of a window: cancels its box at once.
@(private)
define_boxes_close :: proc(window: int) {
	#reverse for b in open_boxes do if b.window == window {
		b.closing = true
		b.recording.count = 0
		wb.sh_clear_timer(&b.timer)
		finish_box(b)
		if open_boxes == nil do return
	}
}
