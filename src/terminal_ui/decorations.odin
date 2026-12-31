// Ported from vscode/src/vs/workbench/contrib/terminal/browser/xterm/{decorationAddon,decorationStyles,markNavigationAddon}.ts (MIT)
// Also the date helpers of vscode/src/vs/base/common/date.ts (MIT).
// Shell integration in the gutter: a symbol beside each command, and the way from command to command.
package terminal_ui

import "core:fmt"
import "core:math"
import "core:strings"
import "core:time"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:terminal"

@(private)
Gutter_Kind :: enum u8 {
	Running, // or not known how it ended
	Success,
	Error,
	Mark,
}

@(private)
Gutter_Item :: struct {
	view:     ^Terminal_View,
	el:       ^dom.Element,
	command:  string, // id, owned; "" = a mark
	kind:     Gutter_Kind,
	row:      int, // of the viewport
	used:     bool,
	hover:    base.Disposable,
	click:    base.Disposable,
	menu:     base.Disposable,
	text:     string, // of the hover, owned
}

@(private)
Gutter :: struct {
	container: ^dom.Element,
	items:     [dynamic]^Gutter_Item,
	menu:      Command_Menu,
}

@(private)
gutter_init :: proc(v: ^Terminal_View) {
	g := &v.gutter
	g.items.allocator = v.allocator
	g.container = child(v.root, "div", "terminal-gutter")
	menu_init(v)
}

@(private)
gutter_destroy :: proc(v: ^Terminal_View) {
	gutter_clear(v)
	menu_destroy(v)
	delete(v.gutter.items)
}

@(private)
gutter_clear :: proc(v: ^Terminal_View) {
	for item in v.gutter.items do item_destroy(item)
	clear(&v.gutter.items)
}

@(private = "file")
item_destroy :: proc(item: ^Gutter_Item) {
	allocator := item.view.allocator
	base.dispose(&item.hover)
	base.dispose(&item.click)
	base.dispose(&item.menu)
	dom.destroy(item.el)
	delete(item.command, allocator)
	delete(item.text, allocator)
	free(item, allocator)
}

// Puts a symbol beside every command that starts in the viewport.
@(private)
gutter_update :: proc(v: ^Terminal_View) {
	g := &v.gutter
	s := v.session
	for item in g.items do item.used = false
	shown := v.settings.decorations == .Both || v.settings.decorations == .Gutter
	if shown && !terminal.grid_is_alternate(s) {
		top := v.renderer.offset
		bottom := top + len(v.renderer.rows)
		if c := s.commands.current; c != nil do place_command(v, c, top, bottom, false)
		#reverse for c in terminal.commands_list(s) {
			line, ok := terminal.marker_line(c.start)
			if ok && line < top do break
			place_command(v, c, top, bottom, true)
		}
		for mark in s.marks {
			if mark.hidden do continue
			line := terminal.marker_line(mark.marker) or_continue
			if line >= top && line < bottom do place_item(v, "", .Mark, line - top)
		}
	}
	#reverse for item, i in g.items do if !item.used {
		item_destroy(item)
		ordered_remove(&g.items, i)
	}
}

@(private = "file")
place_command :: proc(v: ^Terminal_View, c: ^terminal.Command, top, bottom: int, finished: bool) {
	line, ok := terminal.marker_line(c.start)
	if !ok || line < top || line >= bottom do return
	kind := Gutter_Kind.Running
	if code, has := c.exit_code.?; has && finished do kind = .Success if code == 0 else .Error
	place_item(v, c.id, kind, line - top)
}

@(private = "file")
place_item :: proc(v: ^Terminal_View, command: string, kind: Gutter_Kind, row: int) {
	g := &v.gutter
	for item in g.items do if !item.used && item.command == command && item.kind == kind && (command != "" || item.row == row) {
		item.used = true
		if item.row != row {
			item.row = row
			item_layout(item)
		}
		return
	}
	item := new(Gutter_Item, v.allocator)
	item^ = {view = v, command = clone_text(command, v.allocator), kind = kind, row = row, used = true}
	icon := base.CODICON_TERMINAL_DECORATION_INCOMPLETE
	name := "default"
	switch kind {
	case .Running:
	case .Success: icon, name = base.CODICON_TERMINAL_DECORATION_SUCCESS, "success"
	case .Error:   icon, name = base.CODICON_TERMINAL_DECORATION_ERROR, "error"
	case .Mark:    icon, name = base.CODICON_TERMINAL_DECORATION_MARK, "default"
	}
	classes := fmt.tprintf("terminal-command-decoration %s %s", name, base.theme_icon_as_class_name(icon, context.temp_allocator))
	item.el = child(g.container, "div", classes)
	append(&g.items, item)
	item_layout(item)
	if kind != .Success && kind != .Error do return

	dom.set_attribute(item.el, "role", "button")
	dom.set_attribute(item.el, "aria-label", "Show Command Actions")
	item.click = dom.add_listener(item.el, .Mouse_Down, item, proc(data: rawptr, e: ^dom.Event) {
		it := cast(^Gutter_Item)data
		dom.prevent_default(e)
		dom.stop_propagation(e)
		if e.button != 0 do return
		if hover := base_ui.get_base_layer_hover_delegate(); hover.hide_hover != nil do hover.hide_hover(hover.data, true)
		menu_show(it.view, it.command, it.el)
	})
	item.menu = dom.add_listener(item.el, .Contextmenu, item, proc(data: rawptr, e: ^dom.Event) {
		it := cast(^Gutter_Item)data
		dom.prevent_default(e)
		dom.stop_propagation(e)
		menu_show(it.view, it.command, it.el, with_visibility = true)
	})
	if hover := base_ui.get_base_layer_hover_delegate(); hover.setup_delayed_hover != nil {
		item.hover = hover.setup_delayed_hover(hover.data, item.el, {data = item, create = item_hover}, {group_id = "terminal-command-decoration"})
	}
}

@(private = "file")
item_layout :: proc(item: ^Gutter_Item) {
	v := item.view
	size := min(f64(v.fonts.options.size) / f64(default_font_options().size), 1) * 16
	dom.style_set_px(item.el, .Top, v.renderer.top + f64(item.row) * row_height(v))
	dom.style_set_px(item.el, .Left, GUTTER_WIDTH - 17)
	dom.style_set_px(item.el, .Width, size)
	dom.style_set_px(item.el, .Height, row_height(v))
	dom.style_set_px(item.el, .Line_Height, row_height(v))
	dom.style_set_px(item.el, .Font_Size, size)
}

@(private = "file")
item_hover :: proc(data: rawptr) -> (options: base_ui.Hover_Options) {
	item := cast(^Gutter_Item)data
	v := item.view
	c := find_command(v, item.command)
	if c == nil do return
	text := fmt.tprintf("Show Command Actions\n\n---\n\n%s", command_hover_text(c, time.now()))
	delete(item.text, v.allocator)
	item.text = clone_text(text, v.allocator)
	options.content = base.Markdown_String{value = item.text}
	return
}

// Commands come and go, so elements and menus keep the id.
@(private)
find_command :: proc(v: ^Terminal_View, id: string) -> ^terminal.Command {
	if v.session == nil || id == "" do return nil
	#reverse for c in terminal.commands_list(v.session) do if c.id == id do return c
	if c := v.session.commands.current; c != nil && c.id == id do return c
	return nil
}

@(private)
command_hover_text :: proc(c: ^terminal.Command, now: time.Time) -> string {
	ago := from_now(now, c.timestamp)
	failed, code_text := false, ""
	if code, ok := c.exit_code.?; ok && code != 0 {
		failed = true
		if code != -1 do code_text = fmt.tprintf(" (Exit Code %d)", code)
	}
	if c.duration > 0 {
		took := duration_string(c.duration)
		if failed do return fmt.tprintf("Command executed %s, took %s and failed%s", ago, took, code_text)
		return fmt.tprintf("Command executed %s and took %s", ago, took)
	}
	if failed do return fmt.tprintf("Command executed %s and failed%s", ago, code_text)
	return fmt.tprintf("Command executed %s", ago)
}

@(private)
from_now :: proc(now, then: time.Time, append_ago := true) -> string {
	seconds := int(math.round(time.duration_seconds(time.diff(then, now))))
	if seconds < -30 do return fmt.tprintf("in %s", from_now(then, now, false))
	if seconds < 30 do return "now"
	Unit :: struct {
		limit, size: int,
		one, many:   string,
	}
	MINUTE :: 60
	HOUR :: 60 * MINUTE
	DAY :: 24 * HOUR
	units := [?]Unit {
		{MINUTE, 1, "sec", "secs"},
		{HOUR, MINUTE, "min", "mins"},
		{DAY, HOUR, "hr", "hrs"},
		{7 * DAY, DAY, "day", "days"},
		{30 * DAY, 7 * DAY, "wk", "wks"},
		{365 * DAY, 30 * DAY, "mo", "mos"},
		{max(int), 365 * DAY, "yr", "yrs"},
	}
	for u in units do if seconds < u.limit {
		value := (seconds + u.size / 2) / u.size
		return fmt.tprintf("%d %s%s", value, u.one if value == 1 else u.many, " ago" if append_ago else "")
	}
	return ""
}

@(private)
duration_string :: proc(d: time.Duration) -> string {
	ms := time.duration_milliseconds(d)
	switch {
	case ms < 1000:       return fmt.tprintf("%dms", int(math.round(ms)))
	case ms < 60_000:
		text := fmt.tprintf("%.3f", math.round(ms) / 1000)
		return fmt.tprintf("%ss", strings.trim_right(strings.trim_right(text, "0"), "."))
	case ms < 3_600_000:  return fmt.tprintf("%d mins", int(math.round(ms / 60_000)))
	case ms < 86_400_000: return fmt.tprintf("%d hrs", int(math.round(ms / 3_600_000)))
	}
	return fmt.tprintf("%d days", int(math.round(ms / 86_400_000)))
}

// ---------------------------------------------------------------------------------------------------------------------
// From command to command

// A row that keeps its meaning while the scrollback moves: the prompt of a command, or a mark that a program set.
@(private)
Place :: struct {
	command: string, // id, owned; "" = a mark
	mark:    terminal.Marker, // borrowed; only compared with the marks of the session
}

@(private = "file")
place_row :: proc(v: ^Terminal_View, place: Place) -> (y: int, ok: bool) {
	if v.session == nil do return
	if place.command != "" {
		c := find_command(v, place.command)
		if c == nil do return
		return command_top(v, c)
	}
	for mark in v.session.marks do if mark.marker == place.mark do return terminal.marker_line(mark.marker)
	return
}

@(private = "file")
command_top :: proc(v: ^Terminal_View, c: ^terminal.Command) -> (y: int, ok: bool) {
	start := terminal.marker_line(c.start) or_return
	return max(0, start - terminal.command_prompt_row_count(v.session, c) + 1), true
}

@(private = "file")
command_rows :: proc(v: ^Terminal_View, c: ^terminal.Command) -> int {
	return terminal.command_prompt_row_count(v.session, c) + terminal.command_row_count(c) - 1
}

@(private = "file")
place_clone :: proc(v: ^Terminal_View, place: Place) -> Place {return {clone_text(place.command, v.allocator), place.mark}}

@(private)
Navigation :: struct {
	active:       bool,
	place:        Place,
	rows:         int,
	select_from:  Maybe(Place), // where a selection by commands began; nil = the end of the buffer
	selecting:    bool,
	bar, outline: ^dom.Element,
	outline_timer: base.Timeout_Timer,
}

@(private)
navigation_clear :: proc(v: ^Terminal_View) {
	navigation_leave(v)
	navigation_end_selection(v)
	navigation_hide(v)
}

@(private = "file")
navigation_leave :: proc(v: ^Terminal_View) {
	n := &v.navigation
	if n.active do delete(n.place.command, v.allocator)
	n.active, n.place = false, {}
}

@(private = "file")
navigation_end_selection :: proc(v: ^Terminal_View) {
	n := &v.navigation
	if place, ok := n.select_from.?; ok do delete(place.command, v.allocator)
	n.select_from, n.selecting = nil, false
}

@(private = "file")
navigation_hide :: proc(v: ^Terminal_View) {
	n := &v.navigation
	base.timeout_timer_cancel(&n.outline_timer)
	if n.bar != nil do dom.destroy(n.bar)
	if n.outline != nil do dom.destroy(n.outline)
	n.bar, n.outline = nil, nil
}

@(private)
navigation_row :: proc(v: ^Terminal_View) -> (y: int, ok: bool) {
	if !v.navigation.active do return
	return place_row(v, v.navigation.place)
}

// Shows a place at row y and the `rows` that belong to it, with a bar beside them until the next key.
@(private = "file")
reveal :: proc(v: ^Terminal_View, place: Place, y, rows: int) {
	n := &v.navigation
	s := v.session
	next := place_clone(v, place)
	navigation_leave(v)
	navigation_hide(v)
	n.active, n.place, n.rows = true, next, max(rows, 1)
	position := terminal.session_scroll_position(s)
	if y < position.offset || y >= position.offset + position.rows {
		terminal.session_scroll_to_row(s, clamp(y - position.rows / 4, 0, max(0, position.total - position.rows)))
	}
	n.bar = child(v.root, "div", "terminal-scroll-highlight")
	n.outline = child(v.root, "div", "terminal-scroll-highlight-outline")
	base.timeout_timer_cancel_and_set(&n.outline_timer, v, proc(data: rawptr) {
		view := cast(^Terminal_View)data
		if view.navigation.outline != nil do dom.destroy(view.navigation.outline)
		view.navigation.outline = nil
	}, 350)
	schedule_frame(v)
}

// Shows the prompt and the command line of a command.
@(private)
reveal_command :: proc(v: ^Terminal_View, c: ^terminal.Command) {
	if y, ok := command_top(v, c); ok do reveal(v, {command = c.id}, y, command_rows(v, c))
}

@(private)
navigation_update :: proc(v: ^Terminal_View) {
	n := &v.navigation
	if !n.active do return
	y, ok := navigation_row(v)
	if !ok || terminal.grid_is_alternate(v.session) {
		navigation_clear(v)
		return
	}
	row := y - v.renderer.offset
	first, last := max(row, 0), min(row + n.rows, len(v.renderer.rows))
	for el, i in ([2]^dom.Element{n.bar, n.outline}) {
		if el == nil do continue
		dom.style_set(el, .Display, "block" if last > first else "none")
		if last <= first do continue
		dom.style_set_px(el, .Left, 0)
		dom.style_set_px(el, .Top, v.renderer.top + f64(first) * row_height(v))
		dom.style_set_px(el, .Height, f64(last - first) * row_height(v))
		if i == 1 do dom.style_set_px(el, .Right, SCROLLBAR_WIDTH)
	}
}

@(private = "file")
Stop :: struct {
	place:   Place, // borrowed
	y, rows: int,
}

@(private = "file")
navigation_stops :: proc(v: ^Terminal_View) -> []Stop {
	s := v.session
	stops := make([dynamic]Stop, context.temp_allocator)
	for mark in s.marks {
		if y, ok := terminal.marker_line(mark.marker); ok do append(&stops, Stop{{mark = mark.marker}, y, 1})
	}
	if len(stops) > 0 do return stops[:] // programs that set marks want these
	add :: proc(v: ^Terminal_View, stops: ^[dynamic]Stop, c: ^terminal.Command) {
		if y, ok := command_top(v, c); ok do append(stops, Stop{{command = c.id}, y, command_rows(v, c)})
	}
	for c in terminal.commands_list(s) do if c.exit_code != nil do add(v, &stops, c) // empty lines have none
	if c := terminal.commands_executing(s); c != nil do add(v, &stops, c)
	return stops[:]
}

// To the previous (-1) or next (1) command. `extend` selects from where it began.
@(private)
navigate :: proc(v: ^Terminal_View, direction: int, extend: bool) -> bool {
	s := v.session
	n := &v.navigation
	if terminal.grid_is_alternate(s) do return false
	stops := navigation_stops(v)
	if len(stops) == 0 {
		_, ok := terminal.session_scroll_to_command(s, direction)
		return ok
	}
	if !extend do navigation_end_selection(v)
	else if !n.selecting {
		n.selecting = true
		if n.active do n.select_from = place_clone(v, n.place)
	}

	position := terminal.session_scroll_position(s)
	current, has_current := navigation_row(v)
	if has_current && (current < position.offset || current >= position.offset + position.rows) do has_current = false // scrolled away
	at_bottom := position.offset + position.rows >= position.total
	target := -1
	if direction < 0 {
		limit := current if has_current else max(int) if at_bottom else position.offset
		for stop, i in stops do if stop.y < limit && (target < 0 || stop.y >= stops[target].y) do target = i
	} else {
		limit := current if has_current else max(int) if at_bottom else position.offset
		for stop, i in stops do if stop.y > limit && (target < 0 || stop.y < stops[target].y) do target = i
	}

	y := 0
	if target >= 0 {
		y = stops[target].y
		reveal(v, stops[target].place, y, stops[target].rows)
	} else {
		navigation_leave(v)
		navigation_hide(v)
		if direction < 0 do terminal.session_scroll_to_top(s)
		else {
			y = position.total
			terminal.session_scroll_to_bottom(s)
		}
	}
	if extend {
		from := position.total
		if place, ok := n.select_from.?; ok do from = place_row(v, place) or_else 0
		first, last := min(from, y), max(from, y) - 1 // without the row of the next prompt
		if last >= first do terminal.session_select_range(s, {{0, first}, {s.cols - 1, last}})
		else do terminal.session_clear_selection(s)
	}
	return true
}
