// The quick fixes of a problem: finds them, also for a file without an editor, shows a menu and applies the choice.
package wb_language

import "hc:base"
import contrib "hc:editor_contrib"
import ec "hc:editor_common"
import wb "hc:workbench"

@(private)
Fix_Request :: struct {
	w:      ^wb.Workbench,
	view:   ^Problems_View, // nil when it does not wait any more
	file:   ^wb.Text_File, // a reference: keeps the text while the menu shows
	range:  ec.Range,
	anchor: base.Anchor,
	set:    ^contrib.Code_Action_Set, // a reference
	cancel: ^base.Cancellation_Token_Source,
	tries:  int,
	timer:  base.Timer,
	waits:  bool, // for a promise that will call back
}

@(private)
fix_request_start :: proc(v: ^Problems_View, resource: base.Uri, range: ec.Range, anchor: base.Anchor) -> ^Fix_Request {
	r := wb.sh_new(Fix_Request)
	r.w, r.view, r.range, r.anchor = v.w, v, range, anchor
	r.cancel = base.cancellation_token_source_create()
	r.file = wb.text_file_acquire(wb.editors_of(v.w).files, resource)
	if r.file == nil {
		fix_free(r)
		return nil
	}
	wb.view_progress_begin(v.view)
	r.waits = true
	p := wb.text_file_resolve(r.file)
	defer base.promise_release(p)
	_ = wb.sh_then(p, r, proc(data: rawptr, _: ^wb.Text_File, err: base.Error) {
		r := cast(^Fix_Request)data
		r.waits = false
		if r.view == nil || err != nil || r.file.model == nil do fix_end_and_free(r)
		else do ask(r)
	})
	return r
}

// Another request takes its place, or the view ends.
@(private)
fix_request_end :: proc(r: ^Fix_Request) {
	base.cancellation_token_source_cancel(r.cancel)
	if r.waits {
		detach(r) // the promise frees it
		return
	}
	fix_end_and_free(r)
}

@(private = "file")
detach :: proc(r: ^Fix_Request) {
	if r.view == nil do return
	wb.view_progress_end(r.view.view)
	if r.view.fixing == r do r.view.fixing = nil
	r.view = nil
}

@(private = "file")
fix_end_and_free :: proc(r: ^Fix_Request) {
	detach(r)
	fix_free(r)
}

@(private = "file")
fix_free :: proc(r: ^Fix_Request) {
	wb.sh_clear_timer(&r.timer)
	base.cancellation_token_source_destroy(r.cancel)
	if r.set != nil do contrib.code_action_set_release(r.set)
	if r.file != nil do wb.text_file_release(r.file)
	free(r, heap())
}

@(private = "file")
ask :: proc(r: ^Fix_Request) {
	r.waits = true
	trigger := contrib.Code_Action_Trigger{type = .Invoke, trigger_action = .Problems_View, filter = {include = contrib.CODE_ACTION_KIND_QUICK_FIX}}
	selection := ec.selection_create(r.range.start_line_number, r.range.start_column, r.range.end_line_number, r.range.end_column)
	p := contrib.get_code_actions(&r.w.editor_services.language_features.code_action_provider, r.file.model, selection, trigger, base.cancellation_token_source_token(r.cancel))
	defer base.promise_release(p)
	_ = wb.sh_then(p, r, proc(data: rawptr, set: ^contrib.Code_Action_Set, err: base.Error) {
		r := cast(^Fix_Request)data
		r.waits = false
		if r.view == nil {
			fix_free(r)
			return
		}
		if err == nil && set != nil && len(set.valid_actions) > 0 {
			r.set = contrib.code_action_set_retain(set)
			show(r)
			return
		}
		// A server hears about a file that was not open only now
		r.tries += 1
		if err == nil && r.tries < 5 && r.file.refs == 1 {
			r.timer = base.set_timeout(400, r, proc(data: rawptr) {
				r := cast(^Fix_Request)data
				r.timer = 0
				ask(r)
			})
			return
		}
		show(r)
	})
}

@(private = "file")
show :: proc(r: ^Fix_Request) {
	entries := make([dynamic]Menu_Entry, context.temp_allocator)
	if r.set == nil {
		append(&entries, Menu_Entry{id = "none", label = "No quick fixes available", disabled = true})
	} else {
		for item, i in r.set.valid_actions do append(&entries, Menu_Entry{id = wb.sh_int(i), label = item.action.title})
	}
	anchor, w := r.anchor, r.w
	detach(r)
	menu_show(w, entries[:], anchor, r, proc(data: rawptr, id: string) {
		r := cast(^Fix_Request)data
		if r.set == nil do return
		index := 0
		for c in id {
			if c < '0' || c > '9' do return
			index = index * 10 + int(c - '0')
		}
		if index >= len(r.set.valid_actions) do return
		p := contrib.apply_code_action(r.w.services, r.set.valid_actions[index], .From_Problems_View)
		defer base.promise_release(p)
		// The text has to stay until the edit is in it
		Applied :: struct {
			window: int,
			file:   ^wb.Text_File, // a reference
			alone:  bool, // no editor shows it
		}
		done := wb.sh_new(Applied)
		done^ = {r.w.id, wb.text_file_retain(r.file), r.file.refs == 2}
		_ = wb.sh_then(p, done, proc(data: rawptr, _: struct{}, _: base.Error) {
			// Changes that were not saved need an editor, or they would get lost
			d := cast(^Applied)data
			w := wb.application_get_window(d.window)
			if w != nil && !w.closing && d.alone && d.file.dirty do open_at(w, d.file.resource, nil, {pinned = true, preserve_focus = true})
		}, proc(data: rawptr) {
			d := cast(^Applied)data
			// The editor opens in a later task and takes its own reference
			base.set_timeout(1000, d, proc(data: rawptr) {
				d := cast(^Applied)data
				if wb.application_get_window(d.window) != nil do wb.text_file_release(d.file)
				free(d, heap())
			})
		})
	}, proc(data: rawptr) {fix_free(cast(^Fix_Request)data)})
}
