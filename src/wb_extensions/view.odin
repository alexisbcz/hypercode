// The Extensions view: a search box, the installed extensions, and the results of a search on Open VSX. Nothing goes over the network before the
// user types a search or chooses a filter that needs the gallery. Behaviour follows
// vscode/src/vs/workbench/contrib/extensions/browser/{extensionsViewlet,extensionsViews,extensionsList}.ts (MIT); written for Hypercode.
package wb_extensions

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:extensions"
import "hc:platform"
import "hc:platform_ui"
import wb "hc:workbench"

@(private)
CONTAINER :: "workbench.view.extensions"
@(private)
VIEW :: "workbench.views.extensions.list"

@(private = "file")
Row :: struct {
	v:          ^Extensions_View,
	id:         string, // owned
	gallery:    ^extensions.Gallery_Extension, // borrowed from a page of the view
	el:         ^dom.Element,
	icon:       ^dom.Element,
	name:       ^dom.Element,
	version:    ^dom.Element,
	numbers:    ^dom.Element,
	text:       ^dom.Element,
	publisher:  ^dom.Element,
	status:     ^dom.Element,
	button:     ^dom.Element,
	action:     Action_Kind,
}

// What the text of the search box means.
@(private = "file")
Filter :: struct {
	local:    bool, // about the installed ones only
	enabled:  Maybe(bool),
	updates:  bool,
	id:       string,
	text:     string, // the words
	category: string,
	sort:     extensions.Gallery_Sort,
	popular:  bool,
}

@(private)
Extensions_View :: struct {
	w:        ^wb.Workbench,
	view:     ^wb.View,
	root:     ^dom.Element,
	input:    ^base_ui.Input_Box,
	message:  ^dom.Element,
	list:     ^dom.Element, // scrolls
	header:   ^dom.Element,
	rows_box: ^dom.Element,
	footer:   ^dom.Element,
	rows:     [dynamic]^Row,
	focused:  int, // -1 = none
	pages:    [dynamic]^base.Promise(^extensions.Gallery_Page), // references, of the search that shows
	total:    int,
	offset:   int, // of the next page
	is_done:  bool,
	search:   ^base.Promise(^extensions.Gallery_Page), // running, a reference
	number:   int, // of the search, so that late answers are dropped
	shown:    string, // owned; the text that the pages belong to
	problem:  string, // owned
	timer:    base.Timer, // of the typing
	progress: base.Timer,
	is_busy:  bool, // the bar shows
	store:    base.Disposable_Store,
}

@(private = "file")
views: [dynamic]^Extensions_View

@(private)
view_of :: proc(w: ^wb.Workbench) -> ^Extensions_View {
	for v in views do if v.w == w do return v
	return nil
}

@(private = "file")
RECOMMENDED :: "Search Open VSX for themes, icon themes, snippets and languages, for example \"dracula\", \"material icon theme\" or \"python snippets\". \"@popular\" lists what most people install."

@(private)
view_create :: proc(_: rawptr, w: ^wb.Workbench, view: ^wb.View) -> wb.View_Content {
	context.allocator = heap()
	v := new(Extensions_View)
	v.w, v.view, v.focused = w, view, -1
	v.rows.allocator, v.pages.allocator, v.store.items.allocator = heap(), heap(), heap()
	if views.allocator.procedure == nil do views.allocator = heap()
	append(&views, v)
	v.root = dom.node_retain(wb.sh_append(view.body, "extensions-view"))
	head := wb.sh_append(v.root, "extensions-search")
	box := wb.sh_append(head, "extensions-search-input")
	v.input = base_ui.input_box_create(box, platform_ui.context_view_provider(w.services), {
		placeholder = "Search Extensions on Open VSX", aria_label = "Search extensions on Open VSX", input_box_styles = platform_ui.DEFAULT_INPUT_BOX_STYLES,
	})
	filter := button_element(head, "extensions-filter-button", v, proc(data: rawptr, e: ^dom.Event) {
		v := (^Extensions_View)(data)
		dom.prevent_default(e)
		show_menu(v.w, e.current_target, {
			{"Installed", proc(w: ^wb.Workbench, _: string) {view_search(w, "@installed ")}, false},
			{"Enabled", proc(w: ^wb.Workbench, _: string) {view_search(w, "@enabled ")}, false},
			{"Disabled", proc(w: ^wb.Workbench, _: string) {view_search(w, "@disabled ")}, false},
			{"Updates", proc(w: ^wb.Workbench, _: string) {view_search(w, "@updates ")}, false},
			{},
			{"Most Popular", proc(w: ^wb.Workbench, _: string) {view_search(w, "@popular ")}, false},
			{"Themes", proc(w: ^wb.Workbench, _: string) {view_search(w, "@category:\"Themes\" @sort:installs ")}, false},
			{"Snippets", proc(w: ^wb.Workbench, _: string) {view_search(w, "@category:\"Snippets\" @sort:installs ")}, false},
			{"Programming Languages", proc(w: ^wb.Workbench, _: string) {view_search(w, "@category:\"Programming Languages\" @sort:installs ")}, false},
			{"Recently Updated", proc(w: ^wb.Workbench, _: string) {view_search(w, "@sort:updateDate ")}, false},
			{},
			{"Clear Search Results", proc(w: ^wb.Workbench, _: string) {view_search(w, "")}, false},
		}, "")
	})
	wb.sh_icon(filter, {id = "filter"})
	dom.set_attribute(filter, "title", "Filter Extensions...")
	dom.set_attribute(filter, "aria-label", "Filter Extensions...")

	v.list = wb.sh_append(v.root, "extensions-list")
	dom.set_attribute(v.list, "tabindex", "0")
	v.header = wb.sh_append(v.list, "extensions-header")
	v.message = wb.sh_append(v.list, "extensions-message")
	v.rows_box = wb.sh_append(v.list, "extensions-rows")
	dom.set_attribute(v.rows_box, "role", "list")
	dom.set_attribute(v.rows_box, "aria-label", "Extensions")
	v.footer = wb.sh_append(v.list, "extensions-footer")

	base.store_add(&v.store, base.subscribe(&v.input.on_did_change, v, proc(data: rawptr, _: string) {
		v := (^Extensions_View)(data)
		wb.sh_clear_timer(&v.timer)
		// The gallery hears the finished word, not each letter
		v.timer = base.set_timeout(500 if !filter_of(base_ui.input_box_value(v.input)).local else 60, v, proc(data: rawptr) {
			v := (^Extensions_View)(data)
			v.timer = 0
			start(v)
		})
	}))
	wb.sh_listen(&v.store, base_ui.input_box_input_element(v.input), .Key_Down, v, proc(data: rawptr, e: ^dom.Event) {
		v := (^Extensions_View)(data)
		if e.is_composing do return
		switch e.key {
		case "Enter":
			wb.sh_clear_timer(&v.timer)
			start(v)
		case "ArrowDown":
			if len(v.rows) == 0 do return
			dom.focus(v.list, true)
			focus_row(v, max(v.focused, 0))
		case "Escape":
			if base_ui.input_box_value(v.input) == "" do return
			base_ui.input_box_set_value(v.input, "")
		case: return
		}
		base_ui.event_helper_stop(e, true)
	})
	wb.sh_listen(&v.store, v.list, .Key_Down, v, on_key)
	wb.sh_listen(&v.store, v.list, .Scroll, v, proc(data: rawptr, _: ^dom.Event) {load_more((^Extensions_View)(data))})
	base.store_add(&v.store, base.subscribe(&manager.on_did_change, v, proc(data: rawptr, _: struct{}) {show((^Extensions_View)(data))}))
	base.store_add(&v.store, base.subscribe(&on_picture, v, proc(data: rawptr, source: string) {
		v := (^Extensions_View)(data)
		for row in v.rows {
			i := item_of(row.id, row.gallery)
			if i.icon == source do icon_show(row.icon, i.icon)
		}
	}))
	base.store_add(&v.store, base.subscribe(&w.trust.management.on_did_change_trust, v, proc(data: rawptr, _: bool) {show((^Extensions_View)(data))}))
	show(v)
	return {
		data = v,
		layout = proc(data: rawptr, _, height: f64) {
			v := (^Extensions_View)(data)
			dom.style_set_px(v.root, .Height, height)
			load_more(v)
		},
		focus = proc(data: rawptr) {
			v := (^Extensions_View)(data)
			base_ui.input_box_focus(v.input)
			base_ui.input_box_select(v.input)
		},
		set_visible = proc(data: rawptr, visible: bool) {if visible do show((^Extensions_View)(data))},
		destroy = view_destroy,
	}
}

@(private = "file")
view_destroy :: proc(data: rawptr) {
	v := (^Extensions_View)(data)
	for other, i in views do if other == v {
		unordered_remove(&views, i)
		break
	}
	wb.sh_clear_timer(&v.timer)
	wb.sh_clear_timer(&v.progress)
	base.store_destroy(&v.store)
	forget_search(v)
	rows_clear(v)
	delete(v.rows)
	delete(v.pages)
	delete(v.shown, heap())
	delete(v.problem, heap())
	base_ui.input_box_destroy(v.input)
	wb.sh_release(&v.root)
	free(v, heap())
}

// Opens the view with this text in the search box.
@(private)
view_search :: proc(w: ^wb.Workbench, text: string) {
	wb.views_open_view(w, VIEW, true)
	v := view_of(w)
	if v == nil do return
	base_ui.input_box_set_value(v.input, text)
	wb.sh_clear_timer(&v.timer)
	base_ui.input_box_focus(v.input)
	n := len(base.string_to_utf16(text, context.temp_allocator))
	base_ui.input_box_select(v.input, base_ui.Input_Range{n, n})
	start(v)
}

// ---- What to show

@(private = "file")
filter_of :: proc(text: string) -> (f: Filter) {
	words := make([dynamic]string, context.temp_allocator)
	rest := strings.trim_space(text)
	if rest == "" do return {local = true}
	for rest != "" {
		end, quoted := 0, false
		for end < len(rest) && (quoted || rest[end] != ' ') {
			if rest[end] == '"' do quoted = !quoted
			end += 1
		}
		word := rest[:end]
		rest = strings.trim_left_space(rest[end:])
		value :: proc(word: string) -> string {return strings.trim(word[strings.index_byte(word, ':') + 1:], "\"")}
		switch {
		case word == "@installed": f.local = true
		case word == "@enabled": f.local, f.enabled = true, true
		case word == "@disabled": f.local, f.enabled = true, false
		case word == "@updates" || word == "@outdated": f.local, f.updates = true, true
		case word == "@popular": f.sort, f.popular = .Downloads, true
		case strings.has_prefix(word, "@category:"): f.category = value(word)
		case strings.has_prefix(word, "@id:"): f.id = value(word)
		case strings.has_prefix(word, "@sort:"):
			switch value(word) {
			case "installs": f.sort = .Downloads
			case "rating": f.sort = .Rating
			case "updateDate", "publishedDate": f.sort = .Updated
			}
		case word[0] == '@' && !strings.contains_rune(word, ':'): // not finished, or not known
		case: append(&words, word)
		}
	}
	f.text = strings.join(words[:], " ", context.temp_allocator)
	return
}

@(private = "file")
forget_search :: proc(v: ^Extensions_View) {
	v.number += 1
	if v.search != nil {
		base.promise_cancel(v.search)
		base.promise_release(v.search)
		v.search = nil
	}
	for p in v.pages do base.promise_release(p)
	clear(&v.pages)
	v.total, v.offset, v.is_done = 0, 0, false
	wb.sh_assign(&v.problem, "")
}

// The text of the box has changed, or Enter was pressed.
@(private = "file")
start :: proc(v: ^Extensions_View) {
	text := base_ui.input_box_value(v.input)
	f := filter_of(text)
	if text != v.shown || v.problem != "" {
		rows_clear(v) // they point into the pages
		forget_search(v)
		wb.sh_assign(&v.shown, text)
		dom.set_scroll_top(v.list, 0)
		if !f.local do request(v, f)
	}
	show(v)
}

@(private = "file")
request :: proc(v: ^Extensions_View, f: Filter) {
	Asked :: struct {
		window, number: int,
	}
	if f.id != "" do v.search = extensions.gallery_find(f.id)
	else do v.search = extensions.gallery_search({text = f.text, category = f.category, sort = f.sort, offset = v.offset})
	_ = wb.sh_then(v.search, new_clone(Asked{v.w.id, v.number}, heap()), proc(data: rawptr, page: ^extensions.Gallery_Page, err: base.Error) {
		asked := (^Asked)(data)
		w := wb.application_get_window(asked.window)
		v := view_of(w) if w != nil else nil
		if v == nil || v.number != asked.number do return
		if page == nil {
			base.promise_release(v.search)
			v.search = nil
			v.is_done = true
			wb.sh_assign(&v.problem, base.get_error_message(err))
		} else {
			append(&v.pages, v.search) // the reference goes along
			v.search = nil
			v.total = page.total
			v.offset += extensions.GALLERY_PAGE_SIZE
			v.is_done = v.offset >= v.total || len(page.items) == 0
		}
		show(v)
		load_more(v)
	}, proc(data: rawptr) {free(data, heap())})
	update_bar(v)
}

@(private = "file")
load_more :: proc(v: ^Extensions_View) {
	if v.search != nil || v.is_done || len(v.pages) == 0 || !v.view.visible do return
	if dom.scroll_height(v.list) - dom.scroll_top(v.list) - dom.client_height(v.list) > 600 do return
	request(v, filter_of(v.shown))
	show(v)
}

@(private = "file")
update_bar :: proc(v: ^Extensions_View) {
	is_busy := v.search != nil || manager.checking
	if is_busy == v.is_busy do return
	v.is_busy = is_busy
	if is_busy do wb.view_progress_begin(v.view)
	else do wb.view_progress_end(v.view)
}

@(private = "file")
Wanted :: struct {
	id:      string,
	gallery: ^extensions.Gallery_Extension,
}

@(private = "file")
show :: proc(v: ^Extensions_View) {
	f := filter_of(v.shown)
	wanted := make([dynamic]Wanted, context.temp_allocator)
	header, message := "", ""
	if f.local {
		words := strings.to_lower(f.text, context.temp_allocator)
		for e in installed_all() {
			if want, has := f.enabled.?; has && want != e.enabled do continue
			if f.updates && update_of(e) == nil do continue
			if f.category != "" && !has_category(e.categories, f.category) do continue
			if words != "" && !strings.contains(strings.to_lower(joined(e.display_name, " ", e.id, " ", e.description), context.temp_allocator), words) do continue
			append(&wanted, Wanted{id = e.id})
		}
		// What is on its way
		if !f.updates && f.enabled == nil && words == "" do for x in manager.work do if x.kind == .Installing && installed_find(x.id) == nil do append(&wanted, Wanted{id = x.id})
		header = "Updates" if f.updates else "Disabled" if f.enabled == false else "Enabled" if f.enabled == true else "Installed"
		if len(wanted) == 0 {
			message = "No updates are known. \"Check for Extension Updates\" asks Open VSX." if f.updates else "No extensions found." if v.shown != "" else "No extensions are installed."
		}
		if strings.trim_space(v.shown) == "" do message = joined(message, "\n\n" if message != "" else "", RECOMMENDED)
	} else {
		seen := make(map[string]bool, context.temp_allocator)
		for p in v.pages do for &g in p.value.items {
			key := strings.to_lower(g.id, context.temp_allocator)
			if key in seen do continue // the ranking may change between two pages
			seen[key] = true
			append(&wanted, Wanted{g.id, &g})
		}
		header = "Most Popular" if f.popular && f.text == "" else "Open VSX"
		if v.problem != "" do message = v.problem
		else if len(wanted) == 0 && v.search == nil do message = "No extensions found."
		else if len(wanted) == 0 do message = "Searching..."
	}
	dom.set_text_utf8(v.header, fmt.tprintf("%s (%d)", header, len(wanted) if f.local else v.total) if len(wanted) > 0 else header)
	dom.set_text_utf8(v.message, message)
	wb.sh_show(v.message, message != "")
	dom.toggle_class(v.message, "after", f.local && len(wanted) > 0) // the hint comes below the rows then
	dom.set_text_utf8(v.footer, "Loading more..." if v.search != nil && len(wanted) > 0 else "")

	same := len(wanted) == len(v.rows)
	if same do for x, i in wanted do if v.rows[i].id != x.id do same = false
	if !same {
		keep := strings.clone(v.rows[v.focused].id, context.temp_allocator) if v.focused >= 0 && v.focused < len(v.rows) else ""
		// More of the same: the rows that are there stay
		common := 0
		for common < len(v.rows) && common < len(wanted) && v.rows[common].id == wanted[common].id do common += 1
		for len(v.rows) > common do row_destroy(pop(&v.rows))
		for x in wanted[common:] do append(&v.rows, row_create(v, x))
		v.focused = -1
		for row, i in v.rows do if keep != "" && row.id == keep do v.focused = i
	}
	for x, i in wanted {
		v.rows[i].gallery = x.gallery
		row_update(v.rows[i], i == v.focused)
	}
	update_bar(v)

	// The percentages
	if len(manager.work) > 0 && v.progress == 0 do v.progress = base.set_timeout(200, v, proc(data: rawptr) {
		v := (^Extensions_View)(data)
		v.progress = 0
		if !v.view.visible && len(manager.work) > 0 {
			v.progress = 0
			return
		}
		show(v)
	})
	count := updates_count()
	badge: Maybe(wb.View_Badge)
	if count > 0 do badge = wb.View_Badge{kind = .Number, count = count, tooltip = plural(count, "extension update", "extension updates")}
	wb.view_set_badge(v.view, badge)
}

@(private = "file")
has_category :: proc(list: []string, name: string) -> bool {
	for c in list do if strings.equal_fold(c, name) do return true
	return false
}

// ---- Rows

@(private = "file")
row_create :: proc(v: ^Extensions_View, x: Wanted) -> ^Row {
	row := new_clone(Row{v = v, id = strings.clone(x.id, heap()), gallery = x.gallery}, heap())
	row.el = dom.node_retain(wb.sh_append(v.rows_box, "extension-row"))
	dom.set_attribute(row.el, "role", "listitem")
	row.icon = wb.sh_append(row.el, "extension-icon")
	body := wb.sh_append(row.el, "extension-body")
	top := wb.sh_append(body, "extension-top")
	row.name = wb.sh_append(top, "extension-name", "span")
	row.version = wb.sh_append(top, "extension-version", "span")
	row.numbers = wb.sh_append(top, "extension-numbers", "span")
	row.text = wb.sh_append(body, "extension-text")
	bottom := wb.sh_append(body, "extension-bottom")
	row.publisher = wb.sh_append(bottom, "extension-publisher", "span")
	row.status = wb.sh_append(bottom, "extension-status", "span")
	row.button = button_element(bottom, "extension-button", row, proc(data: rawptr, e: ^dom.Event) {
		row := (^Row)(data)
		base_ui.event_helper_stop(e, true)
		action_run(row.v.w, row.action, strings.clone(row.id, context.temp_allocator))
	})
	gear := button_element(bottom, "extension-gear", row, proc(data: rawptr, e: ^dom.Event) {
		row := (^Row)(data)
		base_ui.event_helper_stop(e, true)
		i := item_of(row.id, row.gallery)
		show_item_menu(row.v.w, e.current_target, &i)
	})
	wb.sh_icon(gear, base.CODICON_GEAR)
	dom.set_attribute(gear, "title", "Manage")
	dom.set_attribute(gear, "aria-label", "Manage")
	_ = dom.add_listener(row.el, .Click, row, proc(data: rawptr, _: ^dom.Event) {
		row := (^Row)(data)
		row_open(row, false)
	})
	_ = dom.add_listener(row.el, .Dblclick, row, proc(data: rawptr, _: ^dom.Event) {row_open((^Row)(data), true)})
	_ = dom.add_listener(row.el, .Contextmenu, row, proc(data: rawptr, e: ^dom.Event) {
		row := (^Row)(data)
		base_ui.event_helper_stop(e, true)
		focus_row(row.v, row_index(row))
		i := item_of(row.id, row.gallery)
		show_item_menu(row.v.w, base.Anchor{x = e.client_x, y = e.client_y}, &i)
	})
	return row
}

@(private = "file")
row_index :: proc(row: ^Row) -> int {
	i, _ := slice.linear_search(row.v.rows[:], row)
	return i
}

@(private = "file")
row_open :: proc(row: ^Row, pinned: bool) {
	focus_row(row.v, row_index(row))
	page: ^base.Promise(^extensions.Gallery_Page)
	for p in row.v.pages do for &g in p.value.items do if &g == row.gallery do page = p
	details_open(row.v.w, row.id, row.gallery, page, pinned)
}

@(private = "file")
row_destroy :: proc(row: ^Row) {
	dom.remove(row.el)
	dom.node_release(row.el)
	delete(row.id, heap())
	wb.sh_free_later(row) // a listener of it may be running
}

@(private = "file")
rows_clear :: proc(v: ^Extensions_View) {
	for row in v.rows do row_destroy(row)
	clear(&v.rows)
	v.focused = -1
}

@(private = "file")
row_update :: proc(row: ^Row, is_focused: bool) {
	w := row.v.w
	i := item_of(row.id, row.gallery)
	icon_show(row.icon, i.icon)
	set :: proc(el: ^dom.Element, text: string) {
		if element_text(el) != text do dom.set_text_utf8(el, text)
	}
	set(row.name, i.name)
	version := i.version
	if i.installed != nil do if g := update_of(i.installed); g != nil do version = joined(i.version, " \u2192 ", g.version)
	set(row.version, version)
	set(row.text, i.description)
	if row.numbers.child_count == 0 do numbers_show(row.numbers, &i)
	set(row.publisher, i.publisher)
	dom.toggle_class(row.publisher, "verified", i.verified)
	status := status_of(w, &i)
	if status.text == "" && i.installed != nil && row.gallery != nil do status.text = "Installed"
	if status.text == "" && i.deprecated do status = {"Deprecated", true, "The publisher does not maintain this extension any more."}
	set(row.status, status.text)
	dom.toggle_class(row.status, "warning", status.is_warning)
	dom.set_attribute(row.status, "title", status.tooltip)
	row.action = main_action(w, &i)
	set(row.button, action_label(row.action))
	wb.sh_show(row.button, row.action != .None)
	dom.toggle_class(row.button, "secondary", row.action == .Cancel || row.action == .Enable)
	dom.set_attribute(row.button, "aria-label", joined(action_label(row.action), " ", i.name))
	dom.toggle_class(row.el, "disabled", i.installed != nil && !i.installed.enabled)
	dom.toggle_class(row.el, "focused", is_focused)
	dom.set_attribute(row.el, "aria-label", joined(i.name, ", ", i.publisher, ", ", i.version, ", ", status.text, ", ", i.description))
}

@(private = "file")
focus_row :: proc(v: ^Extensions_View, index: int) {
	if len(v.rows) == 0 do return
	if v.focused >= 0 && v.focused < len(v.rows) do dom.remove_class(v.rows[v.focused].el, "focused")
	v.focused = clamp(index, 0, len(v.rows) - 1)
	el := v.rows[v.focused].el
	dom.add_class(el, "focused")
	list, row := dom.get_bounding_client_rect(v.list), dom.get_bounding_client_rect(el)
	if row.y < list.y do dom.set_scroll_top(v.list, dom.scroll_top(v.list) + row.y - list.y)
	else if row.y + row.h > list.y + list.h do dom.set_scroll_top(v.list, dom.scroll_top(v.list) + row.y + row.h - list.y - list.h)
}

@(private = "file")
on_key :: proc(data: rawptr, e: ^dom.Event) {
	v := (^Extensions_View)(data)
	if len(v.rows) == 0 || e.meta_key || e.ctrl_key || e.alt_key do return
	page := max(int(dom.client_height(v.list) / 76), 1)
	switch e.key {
	case "ArrowDown": focus_row(v, v.focused + 1)
	case "ArrowUp":
		if v.focused <= 0 do base_ui.input_box_focus(v.input)
		else do focus_row(v, v.focused - 1)
	case "Home": focus_row(v, 0)
	case "End": focus_row(v, len(v.rows) - 1)
	case "PageDown": focus_row(v, v.focused + page)
	case "PageUp": focus_row(v, v.focused - page)
	case "Enter": if v.focused >= 0 do row_open(v.rows[v.focused], true)
	case "ContextMenu", "F10":
		if e.key == "F10" && !e.shift_key || v.focused < 0 do return
		row := v.rows[v.focused]
		i := item_of(row.id, row.gallery)
		show_item_menu(v.w, row.el, &i)
	case: return
	}
	base_ui.event_helper_stop(e, true)
}
