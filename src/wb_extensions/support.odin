// Helpers of this package: JSON, dialogs, menus and lists of choices. Written for Hypercode.
package wb_extensions

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"
import "hc:platform_ui"
import wb "hc:workbench"

@(private)
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

@(private)
joined :: proc(parts: ..string) -> string {return strings.concatenate(parts, context.temp_allocator)}

@(private)
plural :: proc(n: int, one, many: string) -> string {return fmt.tprintf("%d %s", n, one if n == 1 else many)}

@(private)
text_of :: proc(o: ^base.Js_Object, key: string) -> string {return base.js_object_get(o, key).(string) or_else "" if o != nil else ""}

@(private)
object_of :: proc(o: ^base.Js_Object, key: string) -> ^base.Js_Object {return base.js_object_get(o, key).(^base.Js_Object) or_else nil if o != nil else nil}

@(private)
list_of :: proc(o: ^base.Js_Object, key: string) -> []base.Js_Value {
	list := base.js_object_get(o, key).(^base.Js_Array) or_else nil if o != nil else nil
	return list.items[:] if list != nil else nil
}

// Borrows the texts. Leaves out what is no text, and empty ones.
@(private)
texts_of :: proc(o: ^base.Js_Object, key: string, a: runtime.Allocator) -> []string {
	out := make([dynamic]string, a)
	for v in list_of(o, key) do if text, ok := v.(string); ok && text != "" do append(&out, text)
	return out[:]
}

// As above, but each keeps its place.
@(private)
all_texts_of :: proc(o: ^base.Js_Object, key: string, a: runtime.Allocator) -> []string {
	list := list_of(o, key)
	if len(list) == 0 do return nil
	out := make([]string, len(list), a)
	for v, i in list do out[i] = v.(string) or_else ""
	return out
}

@(private = "file")
MAX_TEXT_FILE :: 4 * 1024 * 1024

// In the temp allocator.
@(private)
read_text :: proc(path: string) -> (text: string, ok: bool) {
	info, err := os.stat(path, context.temp_allocator)
	if err != nil || info.type != .Regular || info.size > MAX_TEXT_FILE do return
	bytes, read_err := os.read_entire_file(path, context.temp_allocator)
	return string(bytes), read_err == nil
}

@(private)
clone_strings :: proc(list: []string) -> []string {
	out := make([]string, len(list), heap())
	for s, i in list do out[i] = strings.clone(s, heap())
	return out
}

@(private)
free_strings :: proc(list: []string) {
	for s in list do delete(s, heap())
	delete(list, heap())
}

// ---------------------------------------------------------------------------------------------------------------------
// Questions

@(private = "file")
Question :: struct {
	window: int,
	data:   rawptr,
	done:   proc(data: rawptr, w: ^wb.Workbench, choice: int),
	told:   bool,
}

// A dialog with buttons and "Cancel". Calls back exactly once, later, with the index of the button; -1 = cancelled, or no window any
// more (`w` is nil then). The strings are borrowed for the call.
@(private)
ask :: proc(w: ^wb.Workbench, type: platform.Dialog_Type, message, detail: string, buttons: []string, data: rawptr, done: proc(data: rawptr, w: ^wb.Workbench, choice: int)) {
	q := new_clone(Question{w.id, data, done, false}, heap())
	list := make([]platform.Prompt_Button, len(buttons), context.temp_allocator)
	for label, i in buttons do list[i] = {label, rawptr(uintptr(i)), proc(data: rawptr, _: platform.Checkbox_Result) -> ^base.Promise(base.Js_Value) {
		return base.promise_resolved(base.Js_Value(f64(uintptr(data))))
	}}
	prompt := platform.Prompt{buttons = list, cancel_button = true}
	prompt.type, prompt.message = type, message
	if detail != "" do prompt.detail = detail
	p := w.services.dialog.prompt(w.services.dialog.data, prompt)
	defer base.promise_release(p)
	_ = wb.sh_then(p, q, proc(data: rawptr, result: platform.Prompt_Result, err: base.Error) {
		q := (^Question)(data)
		q.told = true
		q.done(q.data, wb.application_get_window(q.window), int(result.result.(f64) or_else -1) if err == nil else -1)
	}, proc(data: rawptr) {
		q := (^Question)(data)
		if !q.told do q.done(q.data, wb.application_get_window(q.window), -1)
		free(q, heap())
	})
}

@(private)
Choice :: struct {
	label, description: string,
	is_group:           bool, // a line with a title, not a choice
}

@(private = "file")
Choosing :: struct {
	window: int,
	data:   rawptr,
	done:   proc(data: rawptr, w: ^wb.Workbench, chosen: int),
	arena:  runtime.Arena,
	told:   bool,
}

// Calls back once, later, with the index of the choice; -1 when the user cancelled or the window is gone (`w` is nil then).
@(private)
choose :: proc(w: ^wb.Workbench, title, placeholder: string, choices: []Choice, data: rawptr, done: proc(data: rawptr, w: ^wb.Workbench, chosen: int)) {
	c := new_clone(Choosing{window = w.id, data = data, done = done}, heap())
	c.arena.backing_allocator = heap()
	a := runtime.arena_allocator(&c.arena)
	list := make([]^platform_ui.Quick_Pick_Item, len(choices), a)
	for choice, i in choices do list[i] = new_clone(platform_ui.Quick_Pick_Item {
		type = .Separator if choice.is_group else .Item, id = strings.clone(wb.sh_int(i), a), ignore_icons = true,
		label = base.string_to_utf16(choice.label, a), description = base.string_to_utf16(choice.description, a), data = rawptr(uintptr(i)),
	}, a)
	items := base.promise_resolved(list)
	defer base.promise_release(items)
	p := platform_ui.quick_input_service_pick(w.ui.quick_input, items, {title = title, placeholder = placeholder, match_on_description = true, sort_by_label = false})
	defer base.promise_release(p)
	_ = wb.sh_then(p, c, proc(data: rawptr, result: platform_ui.Quick_Pick_Result, err: base.Error) {
		c := (^Choosing)(data)
		c.told = true
		window := wb.application_get_window(c.window)
		c.done(c.data, window, int(uintptr(result.items[0].data)) if window != nil && err == nil && result.accepted && len(result.items) > 0 else -1)
	}, proc(data: rawptr) {
		c := (^Choosing)(data)
		if !c.told do c.done(c.data, wb.application_get_window(c.window), -1)
		runtime.arena_destroy(&c.arena)
		free(c, heap())
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// A menu of a few entries for one extension

@(private)
Menu_Entry :: struct {
	label:    string, // "" = a line between groups
	run:      proc(w: ^wb.Workbench, id: string),
	disabled: bool,
}

@(private = "file")
Open_Menu :: struct {
	window:  int,
	anchor:  base_ui.Context_Menu_Anchor,
	actions: []^base.Action,
	runs:    []proc(w: ^wb.Workbench, id: string),
	id:      string, // owned
}

@(private)
show_menu :: proc(w: ^wb.Workbench, anchor: base_ui.Context_Menu_Anchor, entries: []Menu_Entry, id: string) {
	m := new_clone(Open_Menu{window = w.id, anchor = anchor, id = strings.clone(id, heap())}, heap())
	if el, ok := anchor.(^dom.Element); ok do dom.node_retain(el)
	m.actions = make([]^base.Action, len(entries), heap())
	m.runs = make([]proc(w: ^wb.Workbench, id: string), len(entries), heap())
	for entry, i in entries {
		if entry.label == "" {
			m.actions[i] = base.separator_create()
			continue
		}
		m.runs[i] = entry.run
		m.actions[i] = base.action_create("extensions.menu", entry.label, "", !entry.disabled, m, proc(data: rawptr, action: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			m := (^Open_Menu)(data)
			for other, k in m.actions do if other == action {
				if w := wb.application_get_window(m.window); w != nil && m.runs[k] != nil do m.runs[k](w, m.id)
				break
			}
			return base.promise_resolved(struct{}{})
		})
	}
	platform_ui.context_menu_service_show(w.ui.context_menus, {delegate = {
		data = m,
		get_anchor = proc(data: rawptr) -> base_ui.Context_Menu_Anchor {return (^Open_Menu)(data).anchor},
		get_actions = proc(data: rawptr) -> []^base.Action {return (^Open_Menu)(data).actions},
		on_hide = proc(data: rawptr, _: bool) {
			// The chosen action may still run after the menu went away
			_ = base.set_timeout(0, data, proc(data: rawptr) {
				_ = base.set_timeout(0, data, proc(data: rawptr) {
					m := (^Open_Menu)(data)
					for a in m.actions do base.action_destroy(a)
					delete(m.actions, heap())
					delete(m.runs, heap())
					delete(m.id, heap())
					if el, ok := m.anchor.(^dom.Element); ok do dom.node_release(el)
					free(m, heap())
				})
			})
		},
	}})
}

// ---------------------------------------------------------------------------------------------------------------------
// Elements

@(private)
text_element :: proc(parent: ^dom.Node, classes, text: string, tag := "div") -> ^dom.Element {
	el := wb.sh_append(parent, classes, tag)
	dom.set_text_utf8(el, text)
	return el
}

// 1234567 as "1.2M"
@(private)
short_number :: proc(n: i64) -> string {
	switch {
	case n >= 1_000_000: return fmt.tprintf("%.1fM", f64(n) / 1e6)
	case n >= 1_000: return fmt.tprintf("%dK", n / 1000)
	}
	return fmt.tprint(n)
}

@(private)
element_text :: proc(el: ^dom.Element) -> string {return base.utf16_to_string(dom.text_content(el, context.temp_allocator), context.temp_allocator)}

@(private)
open_file :: proc(w: ^wb.Workbench, path: string) {
	if w.editors.open == nil do return
	p := w.editors.open(w.editors.data, {resource = base.uri_file(path, context.temp_allocator)}, .Active_Group)
	defer base.promise_release(p)
	_ = wb.sh_then(p, rawptr(uintptr(w.id)), proc(data: rawptr, _: ^wb.Editor_Pane, err: base.Error) {
		if w := wb.application_get_window(int(uintptr(data))); w != nil do wb.sh_report(w, err)
	})
}
