// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/common/replModel.ts (MIT).
// What the debug console of a session holds. The view keeps the numbers of items, never pointers: old items go when there are too many.
package wb_debug

import "core:strings"
import "hc:base"
import wb "hc:workbench"

@(private = "file")
MAX_ITEM_BYTES :: 256 * 1024 // a longer line continues in another item
@(private = "file")
MAX_ITEM_LINES :: 100
@(private = "file")
MAX_BYTES :: 64 * 1024 * 1024 // of a console
@(private = "file")
MAX_DEPTH :: 64 // of groups

@(private)
Console_Kind :: enum u8 {
	Output,
	Group,
	Values, // output with an expression that has the children
	Input, // what the user wrote
	Result, // of it
}

// A place in the source, by the uri of the source.
@(private)
Console_Place :: struct {
	key:          string,
	line, column: int,
}

@(private)
Console_Item :: struct {
	id:         int,
	kind:       Console_Kind,
	severity:   base.Severity,
	cleared:    bool, // the note about a cleared console
	text:       strings.Builder,
	style:      Ansi_Style, // in which the text starts
	count:      int, // the same text so many times
	place:      Console_Place, // key owned
	expression: ^Expression,
	parent:     int, // id of the group, 0 = none
	depth:      int,
	open:       bool,
	version:    int, // grows with each change
}

@(private)
Console :: struct {
	d:       ^Debug,
	refs:    int,
	items:   [dynamic]^Console_Item, // in the order of the output; the items of a group come after it
	by_id:   map[int]^Console_Item,
	next:    int,
	group:   int, // the open one
	bytes:   int,
	version: int,
}

@(private)
console_create :: proc(d: ^Debug) -> ^Console {
	c := wb.sh_new(Console)
	c.d, c.refs, c.next = d, 1, 1
	c.items.allocator, c.by_id.allocator = heap(), heap()
	return c
}

@(private)
console_release :: proc(c: ^Console) {
	if c == nil do return
	c.refs -= 1
	if c.refs > 0 do return
	for item in c.items do item_destroy(item)
	delete(c.items)
	delete(c.by_id)
	wb.sh_free_later(c)
}

@(private = "file")
item_destroy :: proc(item: ^Console_Item) {
	strings.builder_destroy(&item.text)
	wb.sh_drop(item.place.key)
	expression_destroy(item.expression)
	free(item, heap())
}

@(private)
console_item :: proc(c: ^Console, id: int) -> ^Console_Item {return c.by_id[id] if c != nil else nil}

@(private = "file")
console_changed :: proc(c: ^Console) {
	c.version += 1
	changed(c.d, {.Console})
}

@(private)
console_clear :: proc(c: ^Console) {
	for item in c.items do item_destroy(item)
	clear(&c.items)
	clear(&c.by_id)
	c.group, c.bytes = 0, 0
	console_changed(c)
}

@(private = "file")
add_item :: proc(c: ^Console, kind: Console_Kind, text: string, severity: base.Severity, place: Console_Place) -> ^Console_Item {
	most := max(int(wb.sh_number(c.d.w, "debug.console.maximumLines", 10_000)), 100)
	if len(c.items) >= most || c.bytes > MAX_BYTES {
		// Many at once, so that a loud program does not move the list with every line
		n := min(len(c.items), max(most / 10, len(c.items) - most + 1))
		for item in c.items[:n] {
			if item.id == c.group do c.group = 0
			delete_key(&c.by_id, item.id)
			c.bytes -= strings.builder_len(item.text)
			item_destroy(item)
		}
		remove_range(&c.items, 0, n)
	}
	item := wb.sh_new(Console_Item)
	item.id, item.kind, item.severity, item.count, item.version = c.next, kind, severity, 1, 1
	c.next += 1
	item.text = strings.builder_make(heap())
	strings.write_string(&item.text, text)
	c.bytes += len(text)
	item.place = {wb.sh_clone(place.key), place.line, place.column}
	if group := console_item(c, c.group); group != nil do item.parent, item.depth = group.id, group.depth + 1
	append(&c.items, item)
	c.by_id[item.id] = item
	return item
}

@(private = "file")
last_line_is_open :: proc(item: ^Console_Item) -> bool {
	return !strings.has_suffix(strings.to_string(item.text), "\n")
}

@(private)
console_append :: proc(s: ^Session, text: string, severity: base.Severity, place := Console_Place{}) {
	c := s.console
	if c == nil do return
	text := text
	CLEAR :: "\x1b[2J"
	if at := strings.last_index(text, CLEAR); at >= 0 {
		console_clear(c)
		add_item(c, .Output, "Console was cleared", .Ignore, {}).cleared = true
		text = text[at + len(CLEAR):]
	}
	if text == "" {
		console_changed(c)
		return
	}
	last := c.items[len(c.items) - 1] if len(c.items) > 0 else nil
	joins := last != nil && last.kind == .Output && last.severity == severity && !last.cleared && last.parent == c.group
	if joins && last.count == 1 && last_line_is_open(last) && strings.builder_len(last.text) + len(text) <= MAX_ITEM_BYTES {
		// The rest of a line that came in pieces
		end := strings.index_byte(text, '\n')
		piece := text if end < 0 else text[:end + 1]
		strings.write_string(&last.text, piece)
		c.bytes += len(piece)
		last.version += 1
		text = text[len(piece):]
		if text == "" {
			console_changed(c)
			return
		}
	} else if joins && last.place.key == place.key && last.place.line == place.line && !last_line_is_open(last) && strings.to_string(last.text) == text && wb.sh_bool(c.d.w, "debug.console.collapseIdenticalLines", true) {
		last.count += 1
		last.version += 1
		console_changed(c)
		return
	}
	style: Ansi_Style
	for text != "" {
		// Long output becomes several rows, for a row is drawn as a whole
		end, lines := 0, 0
		for end < len(text) && lines < MAX_ITEM_LINES {
			next := strings.index_byte(text[end:], '\n')
			stop := len(text) if next < 0 else end + next + 1
			if stop > MAX_ITEM_BYTES && end > 0 do break
			end = stop
			lines += 1
		}
		if end > MAX_ITEM_BYTES {
			end = MAX_ITEM_BYTES
			for end > 0 && text[end] & 0xc0 == 0x80 do end -= 1
			if end == 0 do end = MAX_ITEM_BYTES
		}
		item := add_item(c, .Output, text[:end], severity, place)
		item.style = style
		if end < len(text) do style = ansi_after(text[:end], style)
		text = text[end:]
	}
	console_changed(c)
}

// Output with values below it.
@(private)
console_append_values :: proc(s: ^Session, text: string, reference: int, severity: base.Severity, place := Console_Place{}) {
	if s.console == nil do return
	item := add_item(s.console, .Values, clipped(text, MAX_ITEM_BYTES), severity, place)
	e := expression_create(s.d, .Result, "", s.handle)
	e.reference, e.available = reference, true
	item.expression = e
	if text == "" {
		// The values stand for the text
		item.open = true
		expression_load(e)
	}
	console_changed(s.console)
}

@(private)
console_start_group :: proc(s: ^Session, text: string, expanded: bool, place := Console_Place{}) {
	c := s.console
	if c == nil do return
	item := add_item(c, .Group, clipped(text, MAX_ITEM_BYTES), .Info, place)
	item.open = expanded
	if item.depth < MAX_DEPTH do c.group = item.id
	console_changed(c)
}

@(private)
console_end_group :: proc(s: ^Session) {
	if s.console == nil do return
	group := console_item(s.console, s.console.group)
	s.console.group = group.parent if group != nil else 0
}

@(private)
console_error :: proc(s: ^Session, text: string) {
	console_append(s, text if strings.has_suffix(text, "\n") else strings.concatenate({text, "\n"}, context.temp_allocator), .Error)
}

// Evaluates what the user wrote, in the focused stack frame.
@(private)
console_evaluate :: proc(s: ^Session, text: string) {
	if s.console == nil do return
	s.console.group = 0
	add_item(s.console, .Input, text, .Info, {})
	item := add_item(s.console, .Result, "", .Info, {})
	item.expression = expression_create(s.d, .Result, text, s.handle)
	f := focused_frame(s.d)
	if f != nil && f.thread.session != s do f = nil
	console_changed(s.console)
	expression_evaluate(item.expression, s, f, "repl")
}

@(private)
item_text :: proc(item: ^Console_Item) -> string {
	if item.kind == .Result do return item.expression.value
	return strings.to_string(item.text)
}

// All that the console holds, as plain text.
@(private)
console_text :: proc(c: ^Console, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	for item in c.items {
		text := ansi_plain(item_text(item))
		for _ in 0 ..< item.count {
			strings.write_string(&b, text)
			if !strings.has_suffix(text, "\n") do strings.write_byte(&b, '\n')
		}
	}
	return strings.to_string(b)
}
