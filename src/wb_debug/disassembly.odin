// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/browser/disassemblyView.ts (MIT).
// The machine code around the place where the program stands, with the lines of the source that it was made from.
package wb_debug

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dap"
import "hc:dom"
import ec "hc:editor_common"
import "hc:platform"
import "hc:platform_ui"
import wb "hc:workbench"

@(private = "file")
INPUT :: "debug.disassemblyView.input"
@(private)
DISASSEMBLY_PANE :: "workbench.debug.disassemblyView"
@(private = "file")
PAGE :: 50 // instructions
@(private = "file")
MAX_ROWS :: 10_000
@(private = "file")
MAX_SOURCE_LINES :: 30 // above one instruction

@(private = "file")
Instruction :: struct {
	reference:             string, // it was asked for with; owned by `names`
	reference_offset:      int, // bytes
	index:                 int, // instructions from there
	address:               u64,
	address_text:          string, // owned, as are the next
	bytes, text, symbol:   string,
	invalid:               bool,
	key:                   string, // uri of the source; owned
	line, end_line:        int,
	source:                bool, // its lines are above the instruction
}

@(private = "file")
Input :: struct {
	using input: wb.Editor_Input, // first field
}

@(private = "file")
Row_View :: struct {
	index:   int,
	element: ^dom.Element,
}

@(private = "file")
Pane :: struct {
	using pane:    wb.Editor_Pane, // first field
	id:            int,
	d:             Handle,
	w:             ^wb.Workbench,
	scroller:      ^dom.Element,
	content:       ^dom.Element,
	message:       ^dom.Element,
	rows:          [dynamic]Instruction,
	tops:          [dynamic]f64, // of the rows, and the end
	names:         map[string]struct{}, // references; owned
	addresses:     map[string]u64, // of references; the keys are in `names`
	files:         map[string][]string, // lines of sources by uri; owned
	views:         [dynamic]Row_View,
	current:       int, // row of the keyboard, -1 = none
	session:       Handle,
	frame:         Handle, // the last one that was shown
	generation:    int,
	loading:       bool,
	no_more:       [2]bool, // above, below
	timer:         base.Timer,
	line_height:   f64,
	width, height: f64,
	visible:       bool,
	tracker:       base_ui.Focus_Tracker,
	store:         base.Disposable_Store,
}

@(private = "file")
panes: [dynamic]^Pane
@(private = "file")
last_pane: int

@(private = "file")
pane_by_id :: proc(id: int) -> ^Pane {
	for p in panes do if p.id == id do return p
	return nil
}

@(private = "file")
pane_of :: proc(d: ^Debug) -> ^Pane {
	active := active_disassembly(d)
	if active != nil do return active
	for p in panes do if p.d == d.handle do return p
	return nil
}

@(private = "file")
active_disassembly :: proc(d: ^Debug) -> ^Pane {
	if d == nil || d.w.editors.active_pane == nil do return nil
	p := d.w.editors.active_pane(d.w.editors.data)
	return (^Pane)(p) if p != nil && p.descriptor != nil && p.descriptor.id == DISASSEMBLY_PANE else nil
}

@(private)
disassembly_is_active :: proc(d: ^Debug) -> bool {return active_disassembly(d) != nil}

@(private = "file")
input_procs := wb.Editor_Input_Procs {
	get_name = proc(_: ^wb.Editor_Input, allocator := context.allocator) -> string {return strings.clone("Disassembly", allocator)},
	get_icon = proc(_: ^wb.Editor_Input) -> base.Theme_Icon {return {id = "debug-disassembly"}},
	matches = proc(input, other: ^wb.Editor_Input) -> bool {return other != nil && input.type_id == other.type_id},
	destroy = proc(input: ^wb.Editor_Input) {free(input, heap())},
}

@(private)
disassembly_register :: proc() {
	wb.register_editor_pane({id = DISASSEMBLY_PANE, name = "Disassembly", input_types = {INPUT}, create = pane_create})
	wb.register_disposable({dispose = proc(_: rawptr, _: u64) {
		delete(panes)
		panes = {}
	}})
}

// Shows the code at a reference of the adapter; without one, where the focused frame stands.
@(private)
disassembly_open :: proc(d: ^Debug, preserve_focus: bool, reference := "", offset := 0) {
	if d.w.editors.open_input == nil do return
	input := wb.sh_new(Input)
	wb.editor_input_init(input, INPUT, &input_procs, {.Readonly, .Singleton})
	defer wb.editor_input_release(input)
	options: platform.Text_Editor_Options
	options.preserve_focus, options.pinned, options.reveal_if_opened = preserve_focus, true, true
	Opened :: struct {
		d:         Handle,
		reference: string, // owned
		offset:    int,
		focus:     bool,
	}
	o := wb.sh_new(Opened)
	o^ = {d.handle, wb.sh_clone(reference), offset, !preserve_focus}
	opened := d.w.editors.open_input(d.w.editors.data, input, options, .Active_Group)
	defer base.promise_release(opened)
	_ = wb.sh_then(opened, o, proc(data: rawptr, pane: ^wb.Editor_Pane, err: base.Error) {
		o := (^Opened)(data)
		d := get_debug(o.d)
		if d == nil do return
		if err != nil do wb.sh_report(d.w, err)
		if err != nil || pane == nil || pane.descriptor.id != DISASSEMBLY_PANE do return
		p := (^Pane)(pane)
		if o.reference != "" do go_to(p, o.reference, o.offset, o.focus)
		else do follow(p, o.focus)
	}, proc(data: rawptr) {
		wb.sh_drop((^Opened)(data).reference)
		free(data, heap())
	})
}

@(private = "file")
pane_procs := wb.Editor_Pane_Procs {
	set_input = proc(pane: ^wb.Editor_Pane, _: ^wb.Editor_Input, _: ^platform.Text_Editor_Options, _: base.Cancellation_Token) -> ^base.Promise(struct{}) {
		p := (^Pane)(pane)
		if len(p.rows) == 0 do follow(p, false)
		return base.promise_resolved(struct{}{})
	},
	layout = proc(pane: ^wb.Editor_Pane, width, height: f64) {
		p := (^Pane)(pane)
		p.width, p.height = width, height
		dom.style_set_px(p.element, .Width, width)
		dom.style_set_px(p.element, .Height, height)
		dom.style_set_px(p.scroller, .Height, max(height - 24, 0))
		render_soon(p)
	},
	focus = proc(pane: ^wb.Editor_Pane) {dom.focus((^Pane)(pane).scroller, true)},
	set_visible = proc(pane: ^wb.Editor_Pane, visible: bool) {
		p := (^Pane)(pane)
		p.visible = visible
		if visible do render_soon(p)
	},
	destroy = proc(pane: ^wb.Editor_Pane) {
		p := (^Pane)(pane)
		if i, ok := slice.linear_search(panes[:], p); ok do unordered_remove(&panes, i)
		if d := get_debug(p.d); d != nil && p.tracker.has_focus do put(d, .Disassembly_Focus, false)
		wb.sh_clear_timer(&p.timer)
		base.store_destroy(&p.store)
		base_ui.focus_tracker_destroy(&p.tracker)
		clear_rows(p)
		delete(p.rows)
		delete(p.tops)
		delete(p.views)
		delete(p.addresses)
		delete(p.names)
		for key, lines in p.files {
			delete(key, heap())
			lines_free(lines)
		}
		delete(p.files)
		base.emitter_destroy(&p.on_did_change_selection)
		base.emitter_destroy(&p.on_did_change_control)
		base.emitter_destroy(&p.on_did_focus)
		wb.sh_release(cast(^^dom.Node)&p.element)
		wb.sh_free_later(p)
	},
}

@(private = "file")
lines_free :: proc(lines: []string) {
	for line in lines do delete(line, heap())
	delete(lines, heap())
}

@(private = "file")
pane_create :: proc(_: rawptr, w: ^wb.Workbench) -> ^wb.Editor_Pane {
	d := debug_of(w)
	h := heap()
	p := wb.sh_new(Pane)
	if panes.allocator.procedure == nil do panes.allocator = h
	last_pane += 1
	p.id, p.w, p.procs, p.current = last_pane, w, &pane_procs, -1
	p.d = d.handle if d != nil else 0
	p.minimum_width, p.minimum_height, p.visible = 220, 70, true
	p.rows.allocator, p.tops.allocator, p.views.allocator, p.store.items.allocator = h, h, h, h
	p.names.allocator, p.addresses.allocator, p.files.allocator = h, h, h
	append(&panes, p)
	p.element = wb.sh_element(w.doc, "disassembly-view")
	head := wb.sh_append(p.element, "disassembly-header")
	wb.sh_append(head, "disassembly-breakpoint")
	for title in ([?][2]string{{"address", "Address"}, {"bytes", "Bytes"}, {"instruction", "Instruction"}}) {
		dom.set_text_utf8(wb.sh_append(head, strings.concatenate({"disassembly-", title[0]}, context.temp_allocator)), title[1])
	}
	p.scroller = wb.sh_append(p.element, "disassembly-scroller")
	dom.set_attribute(p.scroller, "tabindex", "0")
	dom.set_attribute(p.scroller, "role", "table")
	dom.set_attribute(p.scroller, "aria-label", "Disassembly View")
	p.content = wb.sh_append(p.scroller, "disassembly-content")
	p.message = wb.sh_append(p.scroller, "disassembly-message")
	dom.set_text_utf8(p.message, "Disassembly not available.")
	font(p)
	wb.sh_listen(&p.store, p.scroller, .Scroll, p, proc(data: rawptr, _: ^dom.Event) {
		p := (^Pane)(data)
		render(p)
		load_more(p)
	})
	wb.sh_listen(&p.store, p.scroller, .Mouse_Down, p, on_mouse_down)
	wb.sh_listen(&p.store, p.scroller, .Dblclick, p, proc(data: rawptr, _: ^dom.Event) {open_source_of((^Pane)(data))})
	wb.sh_listen(&p.store, p.scroller, .Contextmenu, p, proc(data: rawptr, e: ^dom.Event) {
		p := (^Pane)(data)
		dom.prevent_default(e)
		dom.stop_propagation(e)
		if i := row_at(p, e.client_y); i >= 0 do select(p, i)
		wb.popup_menu_show(p.w, {menu = platform.MENU_DEBUG_DISASSEMBLY_CONTEXT, anchor = base.Anchor{x = e.client_x, y = e.client_y}})
	})
	wb.sh_listen(&p.store, p.scroller, .Key_Down, p, on_key)
	base_ui.focus_tracker_init(&p.tracker, p.element)
	base.store_add(&p.store, base.subscribe(&p.tracker.on_did_focus, p, proc(data: rawptr, _: struct{}) {
		p := (^Pane)(data)
		if d := get_debug(p.d); d != nil do put(d, .Disassembly_Focus, true)
		base.fire(&p.on_did_focus, struct{}{})
	}))
	base.store_add(&p.store, base.subscribe(&p.tracker.on_did_blur, p, proc(data: rawptr, _: struct{}) {
		if d := get_debug((^Pane)(data).d); d != nil do put(d, .Disassembly_Focus, false)
	}))
	base.store_add(&p.store, base.subscribe(&w.services.configuration.on_did_change_configuration, p, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		p := (^Pane)(data)
		if !wb.sh_affects(e, "debug.disassemblyView", "editor") do return
		font(p)
		measure(p)
		render_soon(p)
	}))
	if d == nil do return p
	base.store_add(&p.store, base.subscribe(&d.on_did_change, p, proc(data: rawptr, c: Change) {
		p := (^Pane)(data)
		d := get_debug(p.d)
		if c.kinds & {.Focus, .Breakpoints, .State, .Call_Stack} == {} do return
		render_soon(p)
		if .State in c.kinds && len(live_sessions(d)) == 0 && d.starting == 0 && wb.sh_bool(d.w, "debug.disassemblyView.closeOnEnd", true) {
			base.set_timeout(0, rawptr(uintptr(p.id)), proc(data: rawptr) {
				p := pane_by_id(int(uintptr(data)))
				d := get_debug(p.d) if p != nil else nil
				if d == nil || len(live_sessions(d)) > 0 || d.w.closing do return
				for input in d.w.editors.all_inputs(d.w.editors.data, context.temp_allocator) do if input.type_id == INPUT {
					base.promise_release(d.w.editors.close_input(d.w.editors.data, input))
					return
				}
			})
			return
		}
		f := focused_frame(d)
		if f != nil && f.instruction != "" && f.handle != p.frame do follow(p, false)
	}))
	return p
}

@(private = "file")
font :: proc(p: ^Pane) {
	size := clamp(wb.sh_number(p.w, "editor.fontSize", 12), 6, 100)
	line := wb.sh_number(p.w, "editor.lineHeight", 0)
	if line <= 0 do line = size * 1.5
	else if line < 8 do line *= size
	p.line_height = max(f64(int(line + 0.5)), 8)
	dom.style_set_px(p.element, .Font_Size, size)
	dom.style_set_px(p.element, .Line_Height, p.line_height)
	dom.style_set(p.scroller, .Font_Family, wb.sh_string(p.w, "editor.fontFamily", "Menlo, Monaco, monospace"))
}

// ---- Instructions

@(private = "file")
row_free :: proc(r: Instruction) {
	for s in ([?]string{r.address_text, r.bytes, r.text, r.symbol, r.key}) do delete(s, heap())
}

@(private = "file")
clear_rows :: proc(p: ^Pane) {
	for r in p.rows do row_free(r)
	clear(&p.rows)
	clear(&p.tops)
	clear(&p.addresses)
	for name in p.names do delete(name, heap())
	clear(&p.names)
	p.current, p.no_more = -1, {}
	views_clear(p)
}

@(private = "file")
address_of :: proc(p: ^Pane, reference: string) -> (address: u64, ok: bool) {
	if a, known := p.addresses[reference]; known do return a, true
	// Most adapters use the address itself
	return parse_address(reference)
}

@(private = "file")
parse_address :: proc(text: string) -> (u64, bool) {
	if text == "" do return 0, false
	return strconv.parse_u64_maybe_prefixed(text)
}

@(private = "file")
row_of_address :: proc(p: ^Pane, address: u64) -> (index: int, exact: bool) {
	lo, hi := 0, len(p.rows)
	for lo < hi {
		mid := (lo + hi) / 2
		if p.rows[mid].address < address do lo = mid + 1
		else do hi = mid
	}
	return lo, lo < len(p.rows) && p.rows[lo].address == address
}

@(private = "file")
follow :: proc(p: ^Pane, focus_it: bool) {
	d := get_debug(p.d)
	f := focused_frame(d) if d != nil else nil
	if f == nil || f.instruction == "" {
		render_soon(p)
		return
	}
	p.frame = f.handle
	go_to(p, f.instruction, 0, focus_it)
}

@(private = "file")
Wait :: struct {
	pane, generation: int,
	reference:        string, // owned
	offset:           int, // of the reference, bytes
	first:            int, // instructions
	target:           int, // bytes; where to go afterwards
	go, focus:        bool,
	above:            bool,
}

@(private = "file")
go_to :: proc(p: ^Pane, reference: string, offset: int, focus_it: bool) {
	d := get_debug(p.d)
	s := focused_session(d) if d != nil else nil
	if s == nil || !s.caps.supports_disassemble_request || s.ended do return
	p.generation += 1
	p.loading = false
	if p.session != s.handle {
		clear_rows(p)
		p.session = s.handle
	}
	if a, ok := address_of(p, reference); ok && len(p.rows) > 0 {
		if i, exact := row_of_address(p, a + u64(offset)); exact {
			show(p, i, focus_it)
			return
		}
	}
	load(p, s, {reference = reference, first = -PAGE, target = offset, go = true, focus = focus_it}, PAGE * 2)
}

@(private = "file")
load :: proc(p: ^Pane, s: ^Session, what: Wait, count: int) {
	wait := wb.sh_new(Wait)
	wait^ = what
	wait.pane, wait.generation, wait.reference = p.id, p.generation, wb.sh_clone(what.reference)
	p.loading = true
	ask(s, dap.DISASSEMBLE, dap.Disassemble_Arguments{memory_reference = what.reference, offset = what.offset, instruction_offset = what.first, instruction_count = count, resolve_symbols = true}, wait, proc(data: rawptr, body: ^dap.Disassemble_Response_Body, err: base.Error) {
		wait := (^Wait)(data)
		defer {
			wb.sh_drop(wait.reference)
			free(wait, heap())
		}
		p := pane_by_id(wait.pane)
		if p == nil || p.generation != wait.generation do return
		p.loading = false
		if err != nil {
			p.no_more = {true, true}
			dom.set_text_utf8(p.message, fmt.tprintf("Disassembly not available. %s", one_line(base.get_error_message(err), 300)))
			render_soon(p)
			return
		}
		insert(p, wait, body.instructions)
	})
}

@(private = "file")
insert :: proc(p: ^Pane, wait: ^Wait, list: []dap.Disassembled_Instruction) {
	s := get_session(p.session)
	if s == nil do return
	// References are opaque and may be far from each other: never two in one list
	if len(p.rows) > 0 && p.rows[0].reference != wait.reference do clear_rows(p)
	if wait.reference not_in p.names do p.names[strings.clone(wait.reference, heap())] = {}
	reference := ""
	for name in p.names do if name == wait.reference do reference = name
	fresh := make([dynamic]Instruction, context.temp_allocator)
	key := ""
	line, end_line := 0, 0
	for x, i in list {
		if where_, ok := x.location.?; ok {
			key = uri_key(session_source(s, where_).uri)
			line, end_line = 0, 0
		}
		if n, ok := x.line.?; ok do line, end_line = n, max(x.end_line.? or_else n, n)
		address, ok := parse_address(x.address)
		// "-1" and the like stand for nothing
		if !ok || address == max(u64) do continue
		if wait.offset == 0 && wait.first + i == 0 do p.addresses[reference] = address
		append(&fresh, Instruction{
			reference = reference, reference_offset = wait.offset, index = wait.first + i, address = address, address_text = clipped(x.address, 40),
			bytes = one_line(x.instruction_bytes, 200), text = one_line(x.instruction, 1000), symbol = one_line(x.symbol, 500),
			invalid = x.presentation_hint == .Invalid, key = key, line = line, end_line = end_line,
		})
	}
	slice.stable_sort_by(fresh[:], proc(a, b: Instruction) -> bool {return a.address < b.address})
	count := 0
	for row in fresh {
		if count > 0 && fresh[count - 1].address == row.address do continue
		fresh[count] = row
		count += 1
	}
	resize(&fresh, count)
	added := count
	if count > 0 {
		start, _ := row_of_address(p, fresh[0].address)
		last, exact := row_of_address(p, fresh[count - 1].address)
		end := last + 1 if exact else last
		current: Maybe(u64)
		if p.current >= 0 do current = p.rows[p.current].address
		top_row := row_at_offset(p, dom.scroll_top(p.scroller))
		top_address: Maybe(u64)
		inside := 0.0
		if top_row >= 0 do top_address, inside = p.rows[top_row].address, dom.scroll_top(p.scroller) - p.tops[top_row]
		for r in p.rows[start:end] do row_free(r)
		remove_range(&p.rows, start, end)
		for &row in fresh {
			row.address_text, row.bytes, row.text = strings.clone(row.address_text, heap()), strings.clone(row.bytes, heap()), strings.clone(row.text, heap())
			row.symbol, row.key = strings.clone(row.symbol, heap()), strings.clone(row.key, heap())
		}
		inject_at(&p.rows, start, ..fresh[:])
		added -= end - start
		if len(p.rows) > MAX_ROWS {
			extra := len(p.rows) - MAX_ROWS
			from := len(p.rows) - extra if wait.above else 0
			for r in p.rows[from:from + extra] do row_free(r)
			remove_range(&p.rows, from, from + extra)
			p.no_more[1 if wait.above else 0] = false
		}
		// The source is above the first instruction of a line
		for &row, i in p.rows {
			row.source = false
			if row.key == "" || row.line < 1 do continue
			before := i - 1
			for before >= 0 && (p.rows[before].key == "" || p.rows[before].line < 1) do before -= 1
			row.source = before < 0 || p.rows[before].key != row.key || p.rows[before].line != row.line
		}
		if a, ok := current.?; ok {
			i, found := row_of_address(p, a)
			p.current = i if found else -1
		}
		measure(p)
		dom.style_set_px(p.content, .Height, p.tops[len(p.rows)])
		if a, ok := top_address.?; ok && !wait.go {
			if i, found := row_of_address(p, a); found do dom.set_scroll_top(p.scroller, p.tops[i] + inside)
		}
	}
	if !wait.go {
		if added <= 0 do p.no_more[0 if wait.above else 1] = true
		render_soon(p)
		return
	}
	address, known := address_of(p, wait.reference)
	if !known && wait.first != 0 && count > 0 {
		// Which of them is the one with the reference is only told when the answer starts with it
		if d := get_debug(p.d); d != nil do load(p, s, {reference = wait.reference, target = wait.target, go = true, focus = wait.focus}, PAGE)
		return
	}
	if len(p.rows) == 0 {
		dom.set_text_utf8(p.message, "Disassembly not available.")
		render_soon(p)
		return
	}
	i := len(p.rows) / 2
	if known do i, _ = row_of_address(p, address + u64(wait.target))
	show(p, min(i, len(p.rows) - 1), wait.focus)
}

@(private = "file")
load_more :: proc(p: ^Pane) {
	s := get_session(p.session)
	if p.loading || s == nil || s.ended || len(p.rows) == 0 || p.height <= 0 do return
	d := get_debug(p.d)
	t := focused_thread(d)
	if t == nil || !t.stopped do return
	top := dom.scroll_top(p.scroller)
	if top < p.height && !p.no_more[0] {
		first := p.rows[0]
		load(p, s, {reference = first.reference, offset = first.reference_offset, first = first.index - PAGE, above = true}, PAGE)
	} else if top + p.height * 2 > p.tops[len(p.rows)] && !p.no_more[1] {
		last := p.rows[len(p.rows) - 1]
		load(p, s, {reference = last.reference, offset = last.reference_offset, first = last.index + 1}, PAGE)
	}
}

// ---- Sources

// The lines of a source; read once. nil when they are not at hand.
@(private = "file")
source_lines :: proc(p: ^Pane, key: string) -> []string {
	if lines, ok := p.files[key]; ok do return lines
	out: []string
	uri, ok := base.uri_parse(key, allocator = context.temp_allocator)
	if ok && uri.scheme == "file" {
		// The path comes from the adapter: only files of a sensible size, and nothing that could block
		path := base.uri_fs_path(uri, context.temp_allocator)
		info, err := os.stat(path, context.temp_allocator)
		if err == nil && info.type == .Regular && info.size < 8 * 1024 * 1024 {
			bytes, read_err := os.read_entire_file(path, context.temp_allocator)
			if read_err == nil {
				parts := strings.split_lines(string(bytes), context.temp_allocator)
				out = make([]string, len(parts), heap())
				for part, i in parts do out[i] = wb.sh_clone(clipped(part, 1000))
			}
		}
	} else if ok {
		d := get_debug(p.d)
		file := wb.text_files_get(wb.editors_of(p.w).files, uri) if d != nil else nil
		if file == nil || file.model == nil do return nil // perhaps later
		count := ec.text_model_get_line_count(file.model)
		out = make([]string, count, heap())
		for i in 0 ..< count do out[i] = wb.sh_clone(clipped(base.utf16_to_string(ec.text_model_get_line_content(file.model, i + 1), context.temp_allocator), 1000))
	}
	p.files[strings.clone(key, heap())] = out
	return out
}

@(private = "file")
source_rows :: proc(p: ^Pane, r: ^Instruction) -> int {
	if !r.source || !wb.sh_bool(p.w, "debug.disassemblyView.showSourceCode", true) do return 0
	return clamp(r.end_line - r.line + 1, 1, MAX_SOURCE_LINES)
}

@(private = "file")
measure :: proc(p: ^Pane) {
	resize(&p.tops, len(p.rows) + 1)
	y := 0.0
	for &r, i in p.rows {
		p.tops[i] = y
		y += p.line_height * f64(1 + source_rows(p, &r))
	}
	p.tops[len(p.rows)] = y
}

// ---- Drawing

@(private = "file")
row_at_offset :: proc(p: ^Pane, y: f64) -> int {
	if len(p.rows) == 0 || y < 0 || y >= p.tops[len(p.rows)] do return -1
	lo, hi := 0, len(p.rows)
	for lo + 1 < hi {
		mid := (lo + hi) / 2
		if p.tops[mid] <= y do lo = mid
		else do hi = mid
	}
	return lo
}

@(private = "file")
row_at :: proc(p: ^Pane, client_y: f64) -> int {
	return row_at_offset(p, client_y - dom.get_bounding_client_rect(p.scroller).y + dom.scroll_top(p.scroller))
}

@(private = "file")
views_clear :: proc(p: ^Pane) {
	for v in p.views {
		_ = dom.remove(v.element)
		el := v.element
		wb.sh_release(cast(^^dom.Node)&el)
	}
	clear(&p.views)
}

@(private = "file")
render_soon :: proc(p: ^Pane) {
	if p.timer != {} do return
	p.timer = base.set_timeout(10, p, proc(data: rawptr) {
		p := (^Pane)(data)
		p.timer = {}
		views_clear(p)
		render(p)
		load_more(p)
	})
}

@(private = "file")
render :: proc(p: ^Pane) {
	wb.sh_show(p.message, len(p.rows) == 0)
	wb.sh_show(p.content, len(p.rows) > 0)
	if len(p.rows) == 0 || !p.visible do return
	dom.style_set_px(p.content, .Height, p.tops[len(p.rows)])
	top := dom.scroll_top(p.scroller)
	first := max(row_at_offset(p, max(top - 200, 0)), 0)
	last := row_at_offset(p, top + p.height + 200)
	if last < 0 do last = len(p.rows) - 1
	#reverse for v, i in p.views do if v.index < first || v.index > last {
		_ = dom.remove(v.element)
		el := v.element
		wb.sh_release(cast(^^dom.Node)&el)
		unordered_remove(&p.views, i)
	}
	next: for i in first ..= last {
		for v in p.views do if v.index == i do continue next
		append(&p.views, Row_View{i, row_create(p, i)})
	}
}

@(private = "file")
row_create :: proc(p: ^Pane, i: int) -> ^dom.Element {
	d := get_debug(p.d)
	r := &p.rows[i]
	el := wb.sh_element(p.w.doc, "disassembly-row")
	dom.set_attribute(el, "role", "row")
	dom.style_set_px(el, .Top, p.tops[i])
	if i == p.current do dom.add_class(el, "focused")
	if r.invalid do dom.add_class(el, "invalid")
	if count := source_rows(p, r); count > 0 {
		lines := source_lines(p, r.key)
		for n in 0 ..< count {
			line := wb.sh_append(el, "disassembly-source")
			text := lines[r.line + n - 1] if r.line + n - 1 < len(lines) else ""
			if lines == nil {
				uri, _ := base.uri_parse(r.key, allocator = context.temp_allocator)
				text = base_name(uri)
			}
			tabs, _ := strings.replace_all(text, "\t", "    ", context.temp_allocator)
			dom.set_text_utf8(line, fmt.tprintf("%d: %s", r.line + n, tabs))
		}
	}
	code_row := wb.sh_append(el, "disassembly-code")
	gutter := wb.sh_append(code_row, "disassembly-breakpoint")
	dom.set_attribute(gutter, "role", "button")
	icons := make([dynamic]string, context.temp_allocator)
	if d != nil {
		focused := focused_frame(d)
		marks: for s in live_sessions(d) do for t in s.threads do if t.stopped do for f, k in t.frames {
			if f.instruction == "" || (k > 0 && f != focused) do continue
			a, ok := address_of(p, f.instruction)
			if !ok || a != r.address do continue
			dom.add_class(code_row, "debug-top-stack-frame-line" if k == 0 else "debug-focused-stack-frame-line")
			append(&icons, "debug-stackframe" if k == 0 else "debug-stackframe-focused")
			break marks
		}
		for b in d.breakpoints do if b.kind == .Instruction && b.resolved == r.address {
			icon, message := breakpoint_look(d, b)
			append(&icons, icon.id)
			dom.set_attribute(gutter, "title", clipped(message, 1000))
		}
	}
	if len(icons) == 0 do append(&icons, "debug-hint")
	for icon in icons do wb.sh_icon(gutter, {id = icon})
	dom.set_text_utf8(wb.sh_append(code_row, "disassembly-address"), r.address_text)
	dom.set_text_utf8(wb.sh_append(code_row, "disassembly-bytes"), r.bytes)
	text := wb.sh_append(code_row, "disassembly-instruction")
	if r.symbol != "" {
		dom.set_text_utf8(wb.sh_append(text, "disassembly-symbol", "span"), fmt.tprintf("%s: ", r.symbol))
	}
	dom.set_text_utf8(wb.sh_append(text, "", "span"), r.text)
	dom.append_child(p.content, el)
	return el
}

@(private = "file")
show :: proc(p: ^Pane, i: int, focus_it: bool) {
	if i < 0 || i >= len(p.rows) do return
	p.current = i
	dom.style_set_px(p.content, .Height, p.tops[len(p.rows)])
	wb.sh_show(p.content, true)
	top := dom.scroll_top(p.scroller)
	view := max(p.height - 24, p.line_height)
	if p.tops[i] < top || p.tops[i + 1] > top + view do dom.set_scroll_top(p.scroller, max(p.tops[i] - view / 2, 0))
	if focus_it do dom.focus(p.scroller, true)
	render_soon(p)
}

@(private = "file")
select :: proc(p: ^Pane, i: int) {
	if i < 0 || i >= len(p.rows) do return
	p.current = i
	top := dom.scroll_top(p.scroller)
	view := max(p.height - 24, p.line_height)
	if p.tops[i] < top do dom.set_scroll_top(p.scroller, p.tops[i])
	else if p.tops[i + 1] > top + view do dom.set_scroll_top(p.scroller, p.tops[i + 1] - view)
	dom.announce(p.w.doc, fmt.tprintf("Address: %s, Instruction: %s", p.rows[i].address_text, p.rows[i].text))
	render_soon(p)
}

// ---- Input

@(private = "file")
on_mouse_down :: proc(data: rawptr, e: ^dom.Event) {
	p := (^Pane)(data)
	i := row_at(p, e.client_y)
	if i < 0 || e.button != 0 do return
	select(p, i)
	target := dom.closest(e.target, ".disassembly-breakpoint")
	if target != nil do toggle(p)
}

@(private = "file")
on_key :: proc(data: rawptr, e: ^dom.Event) {
	p := (^Pane)(data)
	if e.meta_key || e.ctrl_key || e.alt_key || len(p.rows) == 0 do return
	page := max(int(p.height / p.line_height) - 2, 1)
	to := p.current
	switch e.key {
	case "ArrowDown": to += 1
	case "ArrowUp": to -= 1
	case "PageDown": to += page
	case "PageUp": to -= page
	case "Home": to = 0
	case "End": to = len(p.rows) - 1
	case "Enter":
		open_source_of(p)
		dom.prevent_default(e)
		return
	case: return
	}
	dom.prevent_default(e)
	dom.stop_propagation(e)
	select(p, clamp(to, 0, len(p.rows) - 1))
}

@(private = "file")
open_source_of :: proc(p: ^Pane) {
	s := get_session(p.session)
	if p.current < 0 || s == nil do return
	r := p.rows[p.current]
	if source, ok := s.sources[r.key]; ok && r.line > 0 do open_source(s.d, source, ec.Range{r.line, 1, r.line, 1})
}

@(private = "file")
toggle :: proc(p: ^Pane) {
	d := get_debug(p.d)
	if d == nil || p.current < 0 do return
	s := get_session(p.session)
	if s == nil || !s.caps.supports_instruction_breakpoints {
		notify(d.w, .Info, "Instruction breakpoints are not supported by this debug type")
		return
	}
	r := p.rows[p.current]
	if r.invalid do return
	if a, ok := p.addresses[r.reference]; ok do breakpoint_toggle_instruction(d, r.reference, int(r.address - a), r.address)
	else do breakpoint_toggle_instruction(d, r.address_text, 0, r.address)
}

@(private)
disassembly_toggle_breakpoint :: proc(d: ^Debug) {
	if p := active_disassembly(d); p != nil do toggle(p)
}

@(private)
disassembly_copy_address :: proc(d: ^Debug) {
	if p := active_disassembly(d); p != nil && p.current >= 0 do copy_text(d.w, p.rows[p.current].address_text)
}

// The instruction of the keyboard, for "Run to Cursor" and "Jump to Cursor".
@(private)
disassembly_current_source :: proc(d: ^Debug) -> (uri: base.Uri, line: int, ok: bool) {
	p := active_disassembly(d)
	if p == nil || p.current < 0 do return
	r := p.rows[p.current]
	s := get_session(p.session)
	if s == nil || r.line < 1 do return
	source, known := s.sources[r.key]
	if !known do return
	return source.uri, r.line, true
}

@(private)
disassembly_ask_address :: proc(d: ^Debug) {
	input_show(d.w, {
		prompt = "Go to Address", placeholder = "Enter a memory address (e.g. 0x1000 or 1000)",
		validate = proc(_: rawptr, value: string) -> ^base.Promise(platform_ui.Quick_Input_Validation) {
			problem: platform_ui.Quick_Input_Validation
			if _, ok := parse_address(strings.trim_space(value)); !ok do problem = {"Invalid address format. Use hex (0x1000) or decimal (1000)", .Error}
			return base.promise_resolved(problem)
		},
	}, 0, proc(w: ^wb.Workbench, _: int, value: Maybe(string)) {
		d := debug_of(w)
		text, given := value.?
		if d == nil || !given do return
		address, ok := parse_address(strings.trim_space(text))
		p := pane_of(d)
		if !ok do return
		if p == nil do disassembly_open(d, false, fmt.tprintf("0x%x", address))
		else do go_to(p, fmt.tprintf("0x%x", address), 0, true)
	})
}
