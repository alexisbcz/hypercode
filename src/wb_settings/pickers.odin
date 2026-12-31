// Questions with a list of answers. Written for Hypercode.
package wb_settings

import "core:strings"
import "hc:base"
import "hc:platform_ui"
import wb "hc:workbench"

@(private)
Choice :: struct {
	label, description, detail: string,
	picked:                     bool,
	is_group:                   bool, // a line with a title, not a choice
}

@(private)
Choice_Options :: struct {
	title, placeholder: string,
	many:               bool,
}

@(private = "file")
Choosing :: struct {
	window: int,
	data:   rawptr,
	done:   proc(data: rawptr, w: ^wb.Workbench, chosen: []int, ok: bool),
	arena:  ^Answer_Arena,
	items:  []^platform_ui.Quick_Pick_Item,
	told:   bool,
}

// Calls back once, later: `chosen` are indexes into the choices; `ok` is false when the user cancelled or the window is gone (`w` is nil
// then). The strings are borrowed for the call.
@(private)
choose_from :: proc(w: ^wb.Workbench, choices: []Choice, options: Choice_Options, data: rawptr, done: proc(data: rawptr, w: ^wb.Workbench, chosen: []int, ok: bool)) {
	c := new_clone(Choosing{window = w.id, data = data, done = done, arena = answer_arena_create()}, heap())
	a := answer_arena_allocator(c.arena)
	c.items = make([]^platform_ui.Quick_Pick_Item, len(choices), a)
	for choice, i in choices {
		c.items[i] = new_clone(platform_ui.Quick_Pick_Item{
			type = .Separator if choice.is_group else .Item, id = strings.clone(wb.sh_int(i), a), ignore_icons = true, picked = choice.picked,
			label = base.string_to_utf16(choice.label, a), description = base.string_to_utf16(choice.description, a), detail = base.string_to_utf16(choice.detail, a),
			data = rawptr(uintptr(i)),
		}, a)
	}
	items := base.promise_resolved(c.items)
	defer base.promise_release(items)
	p := platform_ui.quick_input_service_pick(w.ui.quick_input, items, {
		title = options.title, placeholder = options.placeholder, can_pick_many = options.many, match_on_description = true, match_on_detail = true,
		sort_by_label = false, ignore_focus_lost = options.many,
	})
	defer base.promise_release(p)
	_ = wb.sh_then(p, c, proc(data: rawptr, result: platform_ui.Quick_Pick_Result, err: base.Error) {
		c := (^Choosing)(data)
		c.told = true
		chosen := make([dynamic]int, context.temp_allocator)
		if err == nil && result.accepted do for item in result.items do append(&chosen, int(uintptr(item.data)))
		window := wb.application_get_window(c.window)
		c.done(c.data, window, chosen[:], window != nil && err == nil && result.accepted)
	}, proc(data: rawptr) {
		c := (^Choosing)(data)
		if !c.told do c.done(c.data, wb.application_get_window(c.window), nil, false)
		answer_arena_destroy(c.arena)
		free(c, heap())
	})
}

@(private = "file")
Folder_Question :: struct {
	data: rawptr,
	run:  proc(data: rawptr, w: ^wb.Workbench, folder: base.Uri),
}

// One of the open folders; without a question if there is only one. Never calls back when there is none, or the user cancels.
@(private)
ask_for_folder :: proc(w: ^wb.Workbench, data: rawptr, run: proc(data: rawptr, w: ^wb.Workbench, folder: base.Uri)) {
	folders := w.workspace.folders
	if len(folders) == 0 do return
	if len(folders) == 1 {
		run(data, w, folders[0].uri)
		return
	}
	choices := make([]Choice, len(folders), context.temp_allocator)
	for f, i in folders do choices[i] = {label = f.name, description = base.uri_fs_path(f.uri, context.temp_allocator)}
	choose_from(w, choices, {placeholder = "Select workspace folder"}, new_clone(Folder_Question{data, run}, heap()), proc(data: rawptr, window: ^wb.Workbench, chosen: []int, ok: bool) {
		q := (^Folder_Question)(data)
		if ok && len(chosen) > 0 && chosen[0] < len(window.workspace.folders) do q.run(q.data, window, window.workspace.folders[chosen[0]].uri)
		free(q, heap())
	})
}
