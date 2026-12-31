// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/browser/debugMemory.ts (MIT). Upstream shows the bytes in
// an extension with a hex editor; here the view is part of the package.
// The memory behind a value, in hexadecimal and as text. With an adapter that can write, typing changes it.
package wb_debug

import "core:encoding/base64"
import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "hc:base"
import "hc:dap"
import "hc:dom"
import "hc:platform"
import wb "hc:workbench"

@(private = "file")
INPUT :: "debug.memory.input"
@(private)
MEMORY_PANE :: "workbench.debug.memoryView"
@(private = "file")
CHUNK_BYTES :: 1024
@(private = "file")
STEP :: 64 * 1024 // what scrolling to an end adds
@(private = "file")
ROW :: 20.0
@(private = "file")
WIDTH :: 16 // bytes in a row

@(private = "file")
Input :: struct {
	using input: wb.Editor_Input, // first field
	session:     Handle,
	reference:   string, // owned
	name:        string, // owned
}

@(private = "file")
Chunk :: struct {
	bytes:    [CHUNK_BYTES]u8,
	count:    int, // readable
	old:      [CHUNK_BYTES]u8, // before the program ran on
	had_old:  bool,
	state:    enum u8 {
		Empty,
		Loading,
		Ready,
		Stale, // shown until the new bytes are there
	},
}

@(private = "file")
Pane :: struct {
	using pane:    wb.Editor_Pane, // first field
	id:            int,
	w:             ^wb.Workbench,
	d:             Handle,
	input:         ^Input, // a reference
	head:          ^dom.Element,
	scroller:      ^dom.Element,
	content:       ^dom.Element,
	message:       ^dom.Element,
	rows:          map[int]^dom.Element, // on the screen, by the offset of the first byte
	chunks:        map[int]^Chunk, // by offset / CHUNK_BYTES
	low, high:     int, // offsets of the reference
	ends:          bool, // nothing readable above `high`
	starts:        bool, // nothing readable below `low`
	address:       Maybe(u64), // of the reference
	cursor:        int, // offset
	low_nibble:    bool, // the second digit is next
	serial:        int, // answers to older questions are void
	timer:         base.Timer,
	width, height: f64,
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
input_procs := wb.Editor_Input_Procs {
	get_name = proc(input: ^wb.Editor_Input, allocator := context.allocator) -> string {return fmt.aprintf("Memory: %s", (^Input)(input).name, allocator = allocator)},
	get_icon = proc(_: ^wb.Editor_Input) -> base.Theme_Icon {return {id = "file-binary"}},
	matches = proc(input, other: ^wb.Editor_Input) -> bool {
		if other == nil || input.type_id != other.type_id do return false
		a, b := (^Input)(input), (^Input)(other)
		return a.session == b.session && a.reference == b.reference
	},
	destroy = proc(input: ^wb.Editor_Input) {
		i := (^Input)(input)
		wb.sh_drop(i.reference)
		wb.sh_drop(i.name)
		free(i, heap())
	},
}

@(private)
memory_register :: proc() {
	wb.register_editor_pane({id = MEMORY_PANE, name = "Memory", input_types = {INPUT}, create = pane_create})
	wb.register_disposable({dispose = proc(_: rawptr, _: u64) {
		delete(panes)
		panes = {}
	}})
}

@(private)
memory_open :: proc(d: ^Debug, e: ^Expression) {
	s := get_session(e.session)
	if s == nil || s.ended || e.memory_reference == "" || !s.caps.supports_read_memory_request || d.w.editors.open_input == nil do return
	input := wb.sh_new(Input)
	flags: wb.Editor_Input_Capabilities
	if !s.caps.supports_write_memory_request do flags = {.Readonly}
	wb.editor_input_init(input, INPUT, &input_procs, flags)
	defer wb.editor_input_release(input)
	input.session, input.reference, input.name = s.handle, wb.sh_clone(e.memory_reference), wb.sh_clone(one_line(e.name, 60))
	options: platform.Text_Editor_Options
	options.pinned, options.reveal_if_opened = true, true
	opened := d.w.editors.open_input(d.w.editors.data, input, options, .Side_Group)
	defer base.promise_release(opened)
	_ = base.promise_then(opened, to_data(d.handle), proc(data: rawptr, _: ^wb.Editor_Pane, err: base.Error) {
		if d := get_debug(to_handle(data)); d != nil && err != nil do wb.sh_report(d.w, err)
	})
}

// The adapter says that bytes changed.
@(private)
memory_invalidated :: proc(s: ^Session, reference: string, offset, count: int) {
	for p in panes do if p.input != nil && p.input.session == s.handle && p.input.reference == reference {
		for i, c in p.chunks {
			from := i * CHUNK_BYTES
			if c.state == .Ready && from < offset + count && from + CHUNK_BYTES > offset do c.state = .Stale
		}
		render_soon(p)
	}
	changed(s.d, {.Memory}, s)
}

@(private = "file")
session_of :: proc(p: ^Pane) -> ^Session {
	s := get_session(p.input.session) if p.input != nil else nil
	return s if s != nil && !s.ended else nil
}

@(private = "file")
clear_document :: proc(p: ^Pane) {
	p.serial += 1
	wb.sh_clear_timer(&p.timer)
	rows_clear(p)
	for _, c in p.chunks do free(c, heap())
	clear(&p.chunks)
	p.low, p.high, p.ends, p.starts, p.address = 0, STEP, false, false, nil
	p.cursor, p.low_nibble = 0, false
	if p.input != nil do wb.editor_input_release(p.input)
	p.input = nil
}

@(private = "file")
rows_clear :: proc(p: ^Pane) {
	for _, el in p.rows {
		_ = dom.remove(el)
		held := el
		wb.sh_release(cast(^^dom.Node)&held)
	}
	clear(&p.rows)
}

@(private = "file")
pane_procs := wb.Editor_Pane_Procs {
	set_input = proc(pane: ^wb.Editor_Pane, input: ^wb.Editor_Input, _: ^platform.Text_Editor_Options, _: base.Cancellation_Token) -> ^base.Promise(struct{}) {
		p := (^Pane)(pane)
		if p.input != (^Input)(input) {
			clear_document(p)
			p.input = (^Input)(wb.editor_input_retain(input))
			p.address = parse_address(p.input.reference)
			dom.set_scroll_top(p.scroller, 0)
		}
		render_soon(p)
		return base.promise_resolved(struct{}{})
	},
	clear_input = proc(pane: ^wb.Editor_Pane) {clear_document((^Pane)(pane))},
	layout = proc(pane: ^wb.Editor_Pane, width, height: f64) {
		p := (^Pane)(pane)
		p.width, p.height = width, height
		dom.style_set_px(p.element, .Width, width)
		dom.style_set_px(p.element, .Height, height)
		dom.style_set_px(p.scroller, .Height, max(height - 24, 0))
		render_soon(p)
	},
	focus = proc(pane: ^wb.Editor_Pane) {dom.focus((^Pane)(pane).scroller, true)},
	destroy = proc(pane: ^wb.Editor_Pane) {
		p := (^Pane)(pane)
		if i, ok := slice.linear_search(panes[:], p); ok do unordered_remove(&panes, i)
		clear_document(p)
		base.store_destroy(&p.store)
		delete(p.rows)
		delete(p.chunks)
		base.emitter_destroy(&p.on_did_change_selection)
		base.emitter_destroy(&p.on_did_change_control)
		base.emitter_destroy(&p.on_did_focus)
		wb.sh_release(cast(^^dom.Node)&p.element)
		wb.sh_free_later(p)
	},
}

@(private = "file")
parse_address :: proc(text: string) -> Maybe(u64) {
	address, ok := strconv.parse_u64_maybe_prefixed(text)
	return address if ok && text != "" else nil
}

@(private = "file")
pane_create :: proc(_: rawptr, w: ^wb.Workbench) -> ^wb.Editor_Pane {
	d := debug_of(w)
	h := heap()
	p := wb.sh_new(Pane)
	if panes.allocator.procedure == nil do panes.allocator = h
	last_pane += 1
	p.id, p.w, p.procs, p.high = last_pane, w, &pane_procs, STEP
	p.d = d.handle if d != nil else 0
	p.minimum_width, p.minimum_height = 220, 70
	p.rows.allocator, p.chunks.allocator, p.store.items.allocator = h, h, h
	append(&panes, p)
	p.element = wb.sh_element(w.doc, "memory-view")
	p.head = wb.sh_append(p.element, "memory-header")
	dom.set_text_utf8(wb.sh_append(p.head, "memory-address"), "Offset")
	cells := wb.sh_append(p.head, "memory-bytes")
	for i in 0 ..< WIDTH do dom.set_text_utf8(wb.sh_append(cells, "memory-byte", "span"), fmt.tprintf("%02X", i))
	dom.set_text_utf8(wb.sh_append(p.head, "memory-text"), "Decoded Text")
	p.scroller = wb.sh_append(p.element, "memory-scroller")
	dom.set_attribute(p.scroller, "tabindex", "0")
	dom.set_attribute(p.scroller, "role", "grid")
	dom.set_attribute(p.scroller, "aria-label", "Memory")
	p.content = wb.sh_append(p.scroller, "memory-content")
	p.message = wb.sh_append(p.scroller, "memory-message")
	font(p)
	wb.sh_listen(&p.store, p.scroller, .Scroll, p, proc(data: rawptr, _: ^dom.Event) {render((^Pane)(data))})
	wb.sh_listen(&p.store, p.scroller, .Focusin, p, proc(data: rawptr, _: ^dom.Event) {base.fire(&(^Pane)(data).on_did_focus, struct{}{})})
	wb.sh_listen(&p.store, p.scroller, .Mouse_Down, p, proc(data: rawptr, e: ^dom.Event) {
		p := (^Pane)(data)
		cell := dom.closest(e.target, "[data-offset]") if e.target != nil else nil
		if cell == nil || e.button != 0 do return
		if offset, ok := strconv.parse_int(dom.dataset_get(cell, "offset"), 10); ok do move(p, offset)
	})
	wb.sh_listen(&p.store, p.scroller, .Key_Down, p, on_key)
	base.store_add(&p.store, base.subscribe(&w.services.configuration.on_did_change_configuration, p, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		if wb.sh_affects(e, "editor") do font((^Pane)(data))
	}))
	if d == nil do return p
	base.store_add(&p.store, base.subscribe(&d.on_did_change, p, proc(data: rawptr, c: Change) {
		p := (^Pane)(data)
		if p.input == nil || c.session != p.input.session do return
		if .Call_Stack in c.kinds {
			// Everything may be different after a step
			s := session_of(p)
			if s != nil && session_state(s) == .Stopped do for _, chunk in p.chunks do if chunk.state == .Ready do chunk.state = .Stale
		}
		if c.kinds & {.Call_Stack, .State, .Memory} != {} do render_soon(p)
	}))
	return p
}

@(private = "file")
font :: proc(p: ^Pane) {
	dom.style_set_px(p.element, .Font_Size, clamp(wb.sh_number(p.w, "editor.fontSize", 12), 6, 16))
	dom.style_set(p.element, .Font_Family, wb.sh_string(p.w, "editor.fontFamily", "Menlo, Monaco, monospace"))
}

// ---- Bytes

@(private = "file")
floor_div :: proc(a, b: int) -> int {return (a - (a %% b)) / b}

@(private = "file")
byte_at :: proc(p: ^Pane, offset: int) -> (value: u8, known, changed_: bool) {
	i := floor_div(offset, CHUNK_BYTES)
	c := p.chunks[i]
	at := offset - i * CHUNK_BYTES
	if c == nil || c.state == .Empty || at >= c.count do return
	if c.state == .Loading && !c.had_old do return
	return c.bytes[at], true, c.had_old && c.state == .Ready && c.old[at] != c.bytes[at]
}

@(private = "file")
request :: proc(p: ^Pane, index: int) {
	s := session_of(p)
	if s == nil do return
	c := p.chunks[index]
	if c == nil {
		c = wb.sh_new(Chunk)
		p.chunks[index] = c
	}
	if c.state == .Ready || c.state == .Loading do return
	if c.state == .Stale do c.old, c.had_old = c.bytes, true
	c.state = .Loading
	Wait :: struct {
		pane, serial, index: int,
	}
	wait := wb.sh_new(Wait)
	wait^ = {p.id, p.serial, index}
	ask(s, dap.READ_MEMORY, dap.Read_Memory_Arguments{memory_reference = p.input.reference, offset = index * CHUNK_BYTES, count = CHUNK_BYTES}, wait, proc(data: rawptr, body: ^dap.Read_Memory_Response_Body, err: base.Error) {
		wait := (^Wait)(data)^
		free(data, heap())
		p := pane_by_id(wait.pane)
		if p == nil || p.serial != wait.serial do return
		c := p.chunks[wait.index]
		if c == nil do return
		count := 0
		if err == nil && len(body.data) <= CHUNK_BYTES * 2 {
			bytes, decode_err := base64.decode(body.data, allocator = context.temp_allocator)
			if decode_err == nil do count = copy(c.bytes[:], bytes)
			if address, ok := parse_address(body.address).?; ok && count > 0 do p.address = address - u64(wait.index * CHUNK_BYTES)
		}
		if c.had_old && c.count != count do c.had_old = false
		c.count, c.state = count, .Ready
		from := wait.index * CHUNK_BYTES
		if count < CHUNK_BYTES && from >= 0 {
			p.high, p.ends = min(p.high, max(from + (count + WIDTH - 1) / WIDTH * WIDTH, 0)), true
		}
		if count == 0 && from < 0 do set_low(p, max(p.low, from + CHUNK_BYTES), true)
		if err != nil && len(p.chunks) == 1 do dom.set_text_utf8(p.message, one_line(base.get_error_message(err), 500))
		render_soon(p)
	})
}

// Rows above move everything down: the same bytes stay under the eyes.
@(private = "file")
set_low :: proc(p: ^Pane, low: int, final: bool) {
	if final do p.starts = true
	if low == p.low do return
	top := dom.scroll_top(p.scroller) + f64(p.low - low) / WIDTH * ROW
	p.low = low
	rows_clear(p)
	dom.style_set_px(p.content, .Height, f64((p.high - p.low) / WIDTH) * ROW)
	dom.set_scroll_top(p.scroller, max(top, 0))
}

// ---- Drawing

@(private = "file")
render_soon :: proc(p: ^Pane) {
	if p.timer != {} do return
	p.timer = base.set_timeout(10, p, proc(data: rawptr) {
		p := (^Pane)(data)
		p.timer = {}
		rows_clear(p)
		render(p)
	})
}

@(private = "file")
render :: proc(p: ^Pane) {
	if p.input == nil do return
	alive := session_of(p) != nil
	dom.toggle_class(p.element, "ended", !alive)
	empty := p.high <= p.low
	wb.sh_show(p.message, empty)
	wb.sh_show(p.content, !empty)
	if empty do return
	total := (p.high - p.low) / WIDTH
	dom.style_set_px(p.content, .Height, f64(total) * ROW)
	top := dom.scroll_top(p.scroller)
	first := clamp(int(top / ROW) - 5, 0, total - 1)
	last := clamp(int((top + p.height) / ROW) + 5, 0, total - 1)
	gone := make([dynamic]int, context.temp_allocator)
	for offset in p.rows do if offset < p.low + first * WIDTH || offset > p.low + last * WIDTH do append(&gone, offset)
	for offset in gone {
		el := p.rows[offset]
		delete_key(&p.rows, offset)
		_ = dom.remove(el)
		wb.sh_release(cast(^^dom.Node)&el)
	}
	for i in first ..= last {
		offset := p.low + i * WIDTH
		if offset not_in p.rows do p.rows[offset] = row_create(p, offset)
	}
	if !alive do return
	for i in floor_div(p.low + first * WIDTH, CHUNK_BYTES) ..= floor_div(p.low + last * WIDTH, CHUNK_BYTES) do request(p, i)
	// More at the ends
	if !p.ends && last == total - 1 {
		p.high += STEP
		render_soon(p)
	}
}

@(private = "file")
row_create :: proc(p: ^Pane, offset: int) -> ^dom.Element {
	el := wb.sh_element(p.w.doc, "memory-row")
	dom.set_attribute(el, "role", "row")
	dom.style_set_px(el, .Top, f64((offset - p.low) / WIDTH) * ROW)
	label := wb.sh_append(el, "memory-address")
	if address, ok := p.address.?; ok do dom.set_text_utf8(label, fmt.tprintf("%016X", address + u64(offset)))
	else do dom.set_text_utf8(label, fmt.tprintf("-%X" if offset < 0 else "+%X", abs(offset)))
	cells, text := wb.sh_append(el, "memory-bytes"), wb.sh_append(el, "memory-text")
	for i in 0 ..< WIDTH {
		at := offset + i
		value, known, is_new := byte_at(p, at)
		for parent, k in ([?]^dom.Element{cells, text}) {
			cell := wb.sh_append(parent, "memory-byte" if k == 0 else "memory-character", "span")
			dom.dataset_set(cell, "offset", fmt.tprint(at))
			if at == p.cursor do dom.add_class(cell, "selected")
			if is_new do dom.add_class(cell, "changed")
			if k == 0 do dom.set_text_utf8(cell, fmt.tprintf("%02X", value) if known else "··")
			else if known && value >= 0x20 && value < 0x7f do dom.set_text_utf8(cell, fmt.tprintf("%c", rune(value)))
			else {
				dom.set_text_utf8(cell, "." if known else " ")
				dom.add_class(cell, "unprintable")
			}
		}
	}
	dom.append_child(p.content, el)
	return el
}

// ---- Keyboard

@(private = "file")
move :: proc(p: ^Pane, offset: int) {
	if !p.starts && offset < p.low do set_low(p, p.low - CHUNK_BYTES, false)
	p.cursor = clamp(offset, p.low, max(p.high - 1, p.low))
	p.low_nibble = false
	y := f64((p.cursor - p.low) / WIDTH) * ROW
	top := dom.scroll_top(p.scroller)
	view := max(p.height - 24, ROW)
	if y < top do dom.set_scroll_top(p.scroller, y)
	else if y + ROW > top + view do dom.set_scroll_top(p.scroller, y + ROW - view)
	render_soon(p)
}

@(private = "file")
on_key :: proc(data: rawptr, e: ^dom.Event) {
	p := (^Pane)(data)
	if p.input == nil || e.ctrl_key || e.alt_key do return
	if e.meta_key {
		if e.key != "c" do return
		// The row of the cursor
		row := p.low + (p.cursor - p.low) / WIDTH * WIDTH
		b := strings.builder_make(context.temp_allocator)
		for i in 0 ..< WIDTH {
			value, known, _ := byte_at(p, row + i)
			if !known do break
			fmt.sbprintf(&b, " %02X" if i > 0 else "%02X", value)
		}
		copy_text(p.w, strings.to_string(b))
		dom.prevent_default(e)
		dom.stop_propagation(e)
		return
	}
	page := max(int((p.height - 24) / ROW) - 1, 1) * WIDTH
	switch e.key {
	case "ArrowLeft": move(p, p.cursor - 1)
	case "ArrowRight": move(p, p.cursor + 1)
	case "ArrowUp": move(p, p.cursor - WIDTH)
	case "ArrowDown": move(p, p.cursor + WIDTH)
	case "PageUp": move(p, p.cursor - page)
	case "PageDown": move(p, p.cursor + page)
	case "Home": move(p, 0)
	case:
		if len(e.key) != 1 do return
		digit, ok := strconv.parse_int(e.key, 16)
		if !ok do return
		write(p, u8(digit))
	}
	dom.prevent_default(e)
	dom.stop_propagation(e)
}

@(private = "file")
write :: proc(p: ^Pane, digit: u8) {
	s := session_of(p)
	if s == nil || !s.caps.supports_write_memory_request do return
	old, known, _ := byte_at(p, p.cursor)
	if !known do return
	index := floor_div(p.cursor, CHUNK_BYTES)
	value := old & 0x0f | digit << 4
	if p.low_nibble do value = old & 0xf0 | digit
	c := p.chunks[index]
	at := p.cursor - index * CHUNK_BYTES
	c.bytes[at] = value
	was_low := p.low_nibble
	Written :: struct {
		s:           Handle,
		pane, index: int,
		serial:      int,
	}
	written := wb.sh_new(Written)
	written^ = {s.handle, p.id, index, p.serial}
	bytes := [1]u8{value}
	encoded, _ := base64.encode(bytes[:], allocator = context.temp_allocator)
	ask(s, dap.WRITE_MEMORY, dap.Write_Memory_Arguments{memory_reference = p.input.reference, offset = p.cursor, data = encoded}, written, proc(data: rawptr, _: ^dap.Write_Memory_Response_Body, err: base.Error) {
		written := (^Written)(data)^
		free(data, heap())
		s := get_session(written.s)
		if s != nil && err != nil do wb.sh_report(s.d.w, err)
		p := pane_by_id(written.pane)
		if p != nil && p.serial == written.serial {
			// What is really there now
			if chunk := p.chunks[written.index]; chunk != nil && chunk.state == .Ready do chunk.state = .Stale
			render_soon(p)
		}
		// Variables may show the same bytes
		if s != nil && err == nil do reload_values(s.d)
	})
	if was_low do move(p, p.cursor + 1)
	else {
		p.low_nibble = true
		render_soon(p)
	}
}
