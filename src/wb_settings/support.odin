// Helpers of this package: dialogs, text conversion, memory of answers to the editor. Written for Hypercode.
package wb_settings

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"
import "hc:platform"
import wb "hc:workbench"

@(private)
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

@(private)
temp :: proc() -> runtime.Allocator {return context.temp_allocator}

@(private)
to16 :: proc(s: string) -> string16 {return base.string_to_utf16(s, context.temp_allocator)}

@(private)
to8 :: proc(s: string16) -> string {return base.utf16_to_string(s, context.temp_allocator)}

@(private)
joined :: proc(parts: ..string) -> string {return strings.concatenate(parts, context.temp_allocator)}

@(private)
Ask_Done :: proc(data: rawptr, w: ^wb.Workbench, choice: int)

@(private = "file")
Question :: struct {
	window: int,
	data:   rawptr,
	done:   Ask_Done,
	told:   bool,
}

// A dialog with buttons and "Cancel". Calls back exactly once, later, with the index of the button; -1 = cancelled, or no window any
// more (`w` is nil then). The strings are borrowed for the call.
@(private)
ask :: proc(w: ^wb.Workbench, type: platform.Dialog_Type, message, detail: string, buttons: []string, data: rawptr, done: Ask_Done) {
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

// Opens a file or a virtual document. `selection` nil leaves the cursor where it was.
@(private)
open_resource :: proc(w: ^wb.Workbench, resource: base.Uri, selection: Maybe(platform.Text_Editor_Selection) = nil, target := wb.Open_Editor_Target.Active_Group, label := "") {
	if w.editors.open == nil do return
	untyped := platform.Untyped_Editor_Input{resource = resource, label = label}
	untyped.options.pinned = true
	untyped.options.reveal_if_opened = true
	untyped.options.selection = selection
	p := w.editors.open(w.editors.data, untyped, target)
	if p == nil do return
	defer base.promise_release(p)
	_ = wb.sh_then(p, rawptr(uintptr(w.id)), proc(data: rawptr, _: ^wb.Editor_Pane, err: base.Error) {
		if window := wb.application_get_window(int(uintptr(data))); window != nil do wb.sh_report(window, err)
	})
}

// Creates the file with `text` if there is none, then opens it.
@(private)
open_or_create :: proc(w: ^wb.Workbench, resource: base.Uri, text: string, selection: Maybe(platform.Text_Editor_Selection) = nil, target := wb.Open_Editor_Target.Active_Group) {
	Opening :: struct {
		window:    int,
		resource:  base.Uri,
		text:      string,
		selection: Maybe(platform.Text_Editor_Selection),
		target:    wb.Open_Editor_Target,
		waiting:   bool,
	}
	o := new_clone(Opening{w.id, base.uri_clone(resource, heap()), strings.clone(text, heap()), selection, target, false}, heap())
	end :: proc(data: rawptr) {
		o := (^Opening)(data)
		base.uri_destroy(o.resource, heap())
		delete(o.text, heap())
		free(o, heap())
	}
	p := platform.file_service_exists(w.services.files, resource)
	defer base.promise_release(p)
	_ = wb.sh_then(p, o, proc(data: rawptr, exists: bool, err: base.Error) {
		o := (^Opening)(data)
		w := wb.application_get_window(o.window)
		if w == nil do return
		if err != nil || exists {
			wb.sh_report(w, err)
			open_resource(w, o.resource, o.selection, o.target)
			return
		}
		o.waiting = true
		created := platform.file_service_write_file(w.services.files, o.resource, transmute([]u8)o.text)
		defer base.promise_release(created)
		_ = wb.sh_then(created, o, proc(data: rawptr, _: platform.File_Stat, err: base.Error) {
			o := (^Opening)(data)
			w := wb.application_get_window(o.window)
			if w == nil do return
			if err != nil do wb.sh_report(w, err)
			else do open_resource(w, o.resource, o.selection, o.target)
		}, end)
	}, proc(data: rawptr) {
		if !(^Opening)(data).waiting do end(data)
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Answers of language feature providers: everything lives in one arena that ends with the answer.

@(private)
Answer_Arena :: struct {
	arena: virtual.Arena,
}

@(private)
answer_arena_create :: proc() -> ^Answer_Arena {
	a := new(Answer_Arena, heap())
	err := virtual.arena_init_growing(&a.arena)
	assert(err == nil, "out of memory")
	return a
}

@(private)
answer_arena_allocator :: proc(a: ^Answer_Arena) -> runtime.Allocator {return virtual.arena_allocator(&a.arena)}

@(private)
answer_arena_destroy :: proc(data: rawptr) {
	a := (^Answer_Arena)(data)
	virtual.arena_destroy(&a.arena)
	free(a, heap())
}

@(private)
completion_answer :: proc(a: ^Answer_Arena, items: []ec.Completion_Item, incomplete := false) -> ^base.Promise(Maybe(ec.Completion_List)) {
	// The receiver has nothing to call: the arena ends with the promise, also when nobody wanted the answer any more
	list := ec.Completion_List{suggestions = items, incomplete = incomplete, disposer = {a, nil}}
	return base.promise_resolved(Maybe(ec.Completion_List)(list), proc(value: Maybe(ec.Completion_List)) {
		if l, ok := value.?; ok do answer_arena_destroy(l.disposer.data)
	})
}

// The text goes through Markdown_String of the heap, which the promise frees.
@(private)
hover_answer :: proc(markdown: string, range: ec.Range) -> ^base.Promise(Maybe(ec.Hover)) {
	contents := make([]base.Markdown_String, 1, heap())
	base.markdown_string_init(&contents[0], markdown, {}, heap())
	return base.promise_resolved(Maybe(ec.Hover)(ec.Hover{contents = contents, range = range}), proc(value: Maybe(ec.Hover)) {
		h, ok := value.?
		if !ok do return
		for &m in h.contents do base.markdown_string_destroy(&m)
		delete(h.contents, heap())
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Elements

@(private)
text_element :: proc(parent: ^dom.Node, classes, text: string, tag := "div") -> ^dom.Element {
	el := wb.sh_append(parent, classes, tag)
	dom.set_text_utf8(el, text)
	return el
}

// A small button with only an icon. It works with the mouse, Enter and Space, and has a name for screen readers.
@(private)
icon_button :: proc(parent: ^dom.Node, icon: base.Theme_Icon, title: string, data: rawptr, run: proc(data: rawptr, e: ^dom.Event)) -> ^dom.Element {
	Button :: struct {
		data: rawptr,
		run:  proc(data: rawptr, e: ^dom.Event),
	}
	el := wb.sh_append(parent, "settings-icon-button")
	wb.sh_icon(el, icon)
	dom.set_attribute(el, "role", "button")
	dom.set_attribute(el, "tabindex", "0")
	dom.set_attribute(el, "aria-label", title)
	dom.set_attribute(el, "title", title)
	_ = dom.add_listener(el, .Click, data, run)
	_ = dom.add_listener(el, .Key_Down, nil, proc(_: rawptr, e: ^dom.Event) {
		if e.key != "Enter" && e.key != " " do return
		base_ui.event_helper_stop(e, true)
		dom.click(e.current_target)
	})
	return el
}

@(private)
plural :: proc(n: int, one, many: string) -> string {
	return fmt.tprintf("%d %s", n, one if n == 1 else many)
}

// Whether the text contains the needle; both are folded to lower case by the caller.
@(private)
has :: proc(text, needle: string) -> bool {return strings.contains(text, needle)}
