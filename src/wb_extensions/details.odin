// The details page of an extension: an editor with what it is, what can be done with it, its README, and what it adds.
// Behaviour follows vscode/src/vs/workbench/contrib/extensions/browser/{extensionEditor,extensionFeaturesTab}.ts (MIT); written for Hypercode.
package wb_extensions

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:extensions"
import "hc:platform"
import "hc:theming"
import wb "hc:workbench"

@(private)
DETAILS_INPUT :: "hypercode.input.extension"
@(private)
DETAILS_PANE :: "hypercode.extensionDetails"

@(private = "file")
MAX_README :: 2 * 1024 * 1024

@(private = "file")
Details_Input :: struct {
	using input: wb.Editor_Input, // first field
	w:           ^wb.Workbench,
	id:          string, // owned
	name:        string, // owned
	page:        ^base.Promise(^extensions.Gallery_Page), // a reference; may be nil
	gallery:     ^extensions.Gallery_Extension, // in `page`
	may_ask:     bool, // the user opened it from the gallery just now: Open VSX may be asked for more
}

@(private = "file")
Tab :: enum u8 {
	Details,
	Features,
}

// What a worker reads for the page. In its own arena.
@(private = "file")
Loaded :: struct {
	arena:    runtime.Arena,
	manifest: extensions.Manifest, // of one that is not installed
	readme:   string,
	problem:  string,
}

@(private)
Details_Pane :: struct {
	using pane: wb.Editor_Pane, // first field
	w:          ^wb.Workbench,
	input:      ^Details_Input, // a reference
	number:     int, // of the loading, so that late answers are dropped
	found:      ^base.Promise(^extensions.Gallery_Page), // a reference: the newest version on Open VSX, with everything about it
	loading:    ^base.Promise(^Loaded), // a reference
	loaded:     ^Loaded, // owned by `loading`
	installed:  string, // owned: folder of the installed version that is loaded, "" = none
	problem:    string, // owned
	tab:        Tab,
	readme:     ^Readme,
	icon, name, badge, version, publisher, numbers, text, status, note, body, readme_box, features_box, side: ^dom.Element,
	button, gear, load: ^dom.Element,
	tabs:       [Tab]^dom.Element,
	action:     Action_Kind,
	timer:      base.Timer,
	store:      base.Disposable_Store,
}

// `page` owns `gallery`; both may be nil.
@(private)
details_open :: proc(w: ^wb.Workbench, id: string, gallery: ^extensions.Gallery_Extension, page: ^base.Promise(^extensions.Gallery_Page), pinned: bool) {
	if w.editors.open_input == nil || !extensions.id_is_valid(id) do return
	i := item_of(id, gallery)
	input := input_create(w, i.id, i.name)
	defer wb.editor_input_release(input)
	x := (^Details_Input)(input)
	if gallery != nil && page != nil do x.page, x.gallery = base.promise_retain(page), gallery
	x.may_ask = true
	options: platform.Text_Editor_Options
	options.pinned = pinned
	options.preserve_focus = !pinned
	p := w.editors.open_input(w.editors.data, input, options, .Active_Group)
	defer base.promise_release(p)
	_ = wb.sh_then(p, rawptr(uintptr(w.id)), proc(data: rawptr, _: ^wb.Editor_Pane, err: base.Error) {
		if w := wb.application_get_window(int(uintptr(data))); w != nil && err != nil do wb.sh_report(w, err)
	})
}

@(private)
register_details :: proc() {
	types := [?]string{DETAILS_INPUT}
	wb.register_editor_pane({id = DETAILS_PANE, name = "Extension", input_types = types[:], create = pane_create})
	serialize :: proc(_: rawptr, _: ^wb.Workbench, input: ^wb.Editor_Input, allocator := context.allocator) -> (string, bool) {
		i := (^Details_Input)(input)
		o := base.js_object_create(context.temp_allocator)
		base.js_object_set(o, "id", base.js_string(i.id, context.temp_allocator))
		base.js_object_set(o, "name", base.js_string(i.name, context.temp_allocator))
		return base.js_value_stringify(o, false, allocator), true
	}
	deserialize :: proc(_: rawptr, w: ^wb.Workbench, text: string) -> ^wb.Editor_Input {
		o, ok := base.json_parse(text, allocator = context.temp_allocator).(^base.Js_Object)
		if !ok || !extensions.id_is_valid(text_of(o, "id")) do return nil
		return input_create(w, text_of(o, "id"), text_of(o, "name"))
	}
	wb.register_editor_serializer({type_id = DETAILS_INPUT, serialize = serialize, deserialize = deserialize})
}

// ---- Input

@(private = "file")
input_procs := wb.Editor_Input_Procs {
	get_name = proc(input: ^wb.Editor_Input, allocator := context.allocator) -> string {return strings.concatenate({"Extension: ", (^Details_Input)(input).name}, allocator)},
	get_description = proc(input: ^wb.Editor_Input, _: wb.Editor_Title_Verbosity, allocator := context.allocator) -> string {return strings.clone((^Details_Input)(input).id, allocator)},
	get_icon = proc(_: ^wb.Editor_Input) -> base.Theme_Icon {return base.CODICON_EXTENSIONS},
	matches = proc(input, other: ^wb.Editor_Input) -> bool {
		return input == other || other.type_id == DETAILS_INPUT && extensions.id_equal((^Details_Input)(input).id, (^Details_Input)(other).id)
	},
	copy = proc(input: ^wb.Editor_Input) -> ^wb.Editor_Input {
		i := (^Details_Input)(input)
		out := (^Details_Input)(input_create(i.w, i.id, i.name))
		if i.page != nil do out.page, out.gallery = base.promise_retain(i.page), i.gallery
		out.may_ask = i.may_ask
		return out
	},
	destroy = proc(input: ^wb.Editor_Input) {
		i := (^Details_Input)(input)
		base.promise_release(i.page)
		delete(i.id, heap())
		delete(i.name, heap())
		free(i, heap())
	},
}

@(private = "file")
input_create :: proc(w: ^wb.Workbench, id, name: string) -> ^wb.Editor_Input {
	i := wb.sh_new(Details_Input)
	wb.editor_input_init(i, DETAILS_INPUT, &input_procs, {.Readonly})
	i.w, i.id, i.name = w, strings.clone(id, heap()), strings.clone(name if name != "" else id, heap())
	return i
}

// ---- Pane

@(private = "file")
pane_procs := wb.Editor_Pane_Procs {
	set_input = proc(pane: ^wb.Editor_Pane, input: ^wb.Editor_Input, _: ^platform.Text_Editor_Options, _: base.Cancellation_Token) -> ^base.Promise(struct{}) {
		p := (^Details_Pane)(pane)
		clear_input(p)
		p.input = (^Details_Input)(wb.editor_input_retain(input))
		select_tab(p, .Details)
		dom.set_scroll_top(p.element, 0)
		load(p)
		show(p)
		return base.promise_resolved(struct{}{})
	},
	clear_input = proc(pane: ^wb.Editor_Pane) {clear_input((^Details_Pane)(pane))},
	layout = proc(pane: ^wb.Editor_Pane, width, height: f64) {
		p := (^Details_Pane)(pane)
		dom.style_set_px(p.element, .Width, width)
		dom.style_set_px(p.element, .Height, height)
		dom.toggle_class(p.element, "narrow", width < 720)
	},
	focus = proc(pane: ^wb.Editor_Pane) {dom.focus(pane.element, true)},
	destroy = proc(pane: ^wb.Editor_Pane) {
		p := (^Details_Pane)(pane)
		clear_input(p)
		wb.sh_clear_timer(&p.timer)
		base.store_destroy(&p.store)
		readme_destroy(p.readme)
		delete(p.installed, heap())
		delete(p.problem, heap())
		base.emitter_destroy(&p.on_did_change_selection)
		base.emitter_destroy(&p.on_did_change_control)
		base.emitter_destroy(&p.on_did_focus)
		wb.sh_release(&p.element)
		free(p, heap())
	},
}

@(private = "file")
pane_create :: proc(_: rawptr, w: ^wb.Workbench) -> ^wb.Editor_Pane {
	p := wb.sh_new(Details_Pane)
	p.w, p.procs = w, &pane_procs
	p.minimum_width, p.minimum_height = 260, 70
	p.store.items.allocator = heap()
	p.element = wb.sh_element(w.doc, "extension-details")
	dom.set_attribute(p.element, "tabindex", "0")
	head := wb.sh_append(p.element, "extension-head")
	p.icon = wb.sh_append(head, "extension-icon")
	about := wb.sh_append(head, "extension-about")
	title := wb.sh_append(about, "extension-title")
	p.name = wb.sh_append(title, "extension-name", "span")
	p.badge = wb.sh_append(title, "extension-badge", "span")
	line := wb.sh_append(about, "extension-line")
	p.publisher = wb.sh_append(line, "extension-publisher", "span")
	p.version = wb.sh_append(line, "extension-version", "span")
	p.numbers = wb.sh_append(line, "extension-numbers", "span")
	p.text = wb.sh_append(about, "extension-text")
	actions := wb.sh_append(about, "extension-actions")
	p.button = button_element(actions, "extension-button", p, proc(data: rawptr, _: ^dom.Event) {
		p := (^Details_Pane)(data)
		if p.input != nil do action_run(p.w, p.action, strings.clone(p.input.id, context.temp_allocator))
	})
	p.load = button_element(actions, "extension-button secondary", p, proc(data: rawptr, _: ^dom.Event) {
		p := (^Details_Pane)(data)
		if p.input == nil do return
		p.input.may_ask = true
		load(p)
		show(p)
	})
	dom.set_text_utf8(p.load, "Load from Open VSX")
	p.gear = button_element(actions, "extension-gear", p, proc(data: rawptr, e: ^dom.Event) {
		p := (^Details_Pane)(data)
		if p.input == nil do return
		i := pane_item(p)
		show_item_menu(p.w, e.current_target, &i)
	})
	wb.sh_icon(p.gear, base.CODICON_GEAR)
	dom.set_attribute(p.gear, "title", "Manage")
	dom.set_attribute(p.gear, "aria-label", "Manage")
	p.status = wb.sh_append(actions, "extension-status", "span")
	p.note = wb.sh_append(p.element, "extension-note")

	tabs := wb.sh_append(p.element, "extension-tabs")
	dom.set_attribute(tabs, "role", "tablist")
	p.tabs[.Details] = button_element(tabs, "extension-tab", p, proc(data: rawptr, _: ^dom.Event) {select_tab((^Details_Pane)(data), .Details)})
	p.tabs[.Features] = button_element(tabs, "extension-tab", p, proc(data: rawptr, _: ^dom.Event) {select_tab((^Details_Pane)(data), .Features)})
	dom.set_text_utf8(p.tabs[.Details], "Details")
	dom.set_text_utf8(p.tabs[.Features], "Features")
	for tab in p.tabs do dom.set_attribute(tab, "role", "tab")

	p.body = wb.sh_append(p.element, "extension-page")
	main := wb.sh_append(p.body, "extension-main")
	p.readme_box = wb.sh_append(main, "extension-readme")
	p.features_box = wb.sh_append(main, "extension-features")
	p.side = wb.sh_append(p.body, "extension-side")
	p.readme = readme_create(p, p.readme_box)

	wb.sh_listen(&p.store, p.element, .Focusin, p, proc(data: rawptr, _: ^dom.Event) {base.fire(&(^Details_Pane)(data).on_did_focus, struct{}{})})
	base.store_add(&p.store, base.subscribe(&manager.on_did_change, p, proc(data: rawptr, _: struct{}) {
		p := (^Details_Pane)(data)
		if p.input == nil do return
		// Another version is on the disk
		e := installed_find(p.input.id)
		if (e.folder if e != nil else "") != p.installed do load(p)
		show(p)
	}))
	base.store_add(&p.store, base.subscribe(&on_picture, p, proc(data: rawptr, source: string) {
		p := (^Details_Pane)(data)
		if p.input == nil do return
		i := pane_item(p)
		if i.icon == source do icon_show(p.icon, i.icon)
		readme_picture(p.readme, source)
	}))
	base.store_add(&p.store, base.subscribe(&w.trust.management.on_did_change_trust, p, proc(data: rawptr, _: bool) {
		p := (^Details_Pane)(data)
		if p.input != nil do show(p)
	}))
	base.store_add(&p.store, base.subscribe(&wb.application().themes.on_did_change, p, proc(data: rawptr, _: ^theming.Theme) {readme_theme((^Details_Pane)(data).readme)}))
	return p
}

@(private = "file")
clear_loaded :: proc(p: ^Details_Pane) {
	p.number += 1
	p.loaded = nil
	if p.loading != nil {
		base.promise_cancel(p.loading)
		base.promise_release(p.loading)
		p.loading = nil
	}
	if p.found != nil {
		base.promise_cancel(p.found)
		base.promise_release(p.found)
		p.found = nil
	}
	wb.sh_assign(&p.problem, "")
	wb.sh_assign(&p.installed, "")
}

@(private = "file")
clear_input :: proc(p: ^Details_Pane) {
	clear_loaded(p)
	readme_clear(p.readme)
	dom.clear_children(p.features_box)
	dom.clear_children(p.side)
	if p.input != nil do wb.editor_input_release(p.input)
	p.input = nil
}

@(private = "file")
select_tab :: proc(p: ^Details_Pane, tab: Tab) {
	p.tab = tab
	for el, t in p.tabs {
		dom.toggle_class(el, "active", t == tab)
		dom.set_attribute(el, "aria-selected", "true" if t == tab else "false")
	}
	wb.sh_show(p.readme_box, tab == .Details)
	wb.sh_show(p.features_box, tab == .Features)
}

// The best that is known about it in the gallery.
@(private = "file")
gallery_of :: proc(p: ^Details_Pane) -> ^extensions.Gallery_Extension {
	if p.found != nil && p.found.status == .Resolved do return &p.found.value.items[0]
	return p.input.gallery
}

@(private = "file")
pane_item :: proc(p: ^Details_Pane) -> Item {
	i := item_of(p.input.id, gallery_of(p))
	if i.gallery == nil && i.installed == nil do i.name = p.input.name
	return i
}

@(private = "file")
manifest_of :: proc(p: ^Details_Pane) -> ^extensions.Manifest {
	if e := installed_find(p.input.id); e != nil do return &e.manifest
	return &p.loaded.manifest if p.loaded != nil && p.loaded.manifest.root != nil else nil
}

// ---- Loading

@(private = "file")
loaded_destroy :: proc(l: ^Loaded) {
	if l == nil do return
	runtime.arena_destroy(&l.arena)
	free(l, heap())
}

@(private = "file")
Pending :: struct {
	window, number: int,
	pane:           ^Details_Pane,
}

// Whether the pane still waits for this answer. The pane may be gone: it is looked up.
@(private = "file")
panes: [dynamic]^Details_Pane

@(private = "file")
pending_pane :: proc(data: rawptr) -> ^Details_Pane {
	x := (^Pending)(data)
	for p in panes do if p == x.pane && p.number == x.number do return p
	return nil
}

@(private = "file")
load :: proc(p: ^Details_Pane) {
	clear_loaded(p)
	known := false
	for other in panes do known |= other == p
	if !known {
		if panes.allocator.procedure == nil do panes.allocator = heap()
		append(&panes, p)
		base.store_add(&p.store, base.Disposable{data = p, dispose = proc(data: rawptr, _: u64) {
			for other, i in panes do if other == (^Details_Pane)(data) {
				unordered_remove(&panes, i)
				break
			}
		}})
	}
	if e := installed_find(p.input.id); e != nil {
		wb.sh_assign(&p.installed, e.folder)
		p.loading = base.promise_from_job(new_clone(strings.clone(e.readme, heap()), heap()), proc(data: rawptr, _: ^base.Job) -> (^Loaded, base.Error) {
			l := new(Loaded, heap())
			l.arena.backing_allocator = heap()
			path := (^string)(data)^
			if path == "" do return l, nil
			info, err := os.stat(path, context.temp_allocator)
			if err != nil || info.type != .Regular || info.size > MAX_README do return l, nil
			bytes, _ := os.read_entire_file(path, runtime.arena_allocator(&l.arena))
			l.readme = string(bytes)
			return l, nil
		}, proc(data: rawptr) {
			delete((^string)(data)^, heap())
			free((^string)(data), heap())
		}, destroy_value = loaded_destroy)
		wait(p)
		return
	}
	if !p.input.may_ask do return
	p.found = extensions.gallery_find(p.input.id)
	_ = wb.sh_then(p.found, new_clone(Pending{p.w.id, p.number, p}, heap()), proc(data: rawptr, page: ^extensions.Gallery_Page, err: base.Error) {
		p := pending_pane(data)
		if p == nil do return
		if page == nil {
			if !base.is_cancellation_error(err) do wb.sh_assign(&p.problem, base.get_error_message(err))
			show(p)
			return
		}
		g := &page.items[0]
		wb.sh_assign(&p.input.name, g.display_name)
		base.fire(&p.input.on_did_change_label, struct{}{})
		// `page` lives as long as the promise, which the job gets a reference to
		Ask :: struct {
			page: ^base.Promise(^extensions.Gallery_Page),
			item: ^extensions.Gallery_Extension,
		}
		p.loading = base.promise_from_job(new_clone(Ask{base.promise_retain(p.found), g}, heap()), proc(data: rawptr, job: ^base.Job) -> (^Loaded, base.Error) {
			g := (^Ask)(data).item
			l := new(Loaded, heap())
			l.arena.backing_allocator = heap()
			a := runtime.arena_allocator(&l.arena)
			state := extensions.Task_State{job = job}
			problem: string
			l.manifest, problem = extensions.gallery_manifest_wait(g, &state, a)
			if problem != "" do l.manifest = {}
			l.problem = strings.clone(problem, a)
			if g.readme_url == "" do return l, nil
			r, failure := extensions.http_fetch_wait({url = g.readme_url, max_size = MAX_README}, &state)
			defer extensions.http_response_destroy(r)
			if failure == .None && r.status == 200 do l.readme = strings.clone(string(r.body), a)
			else if l.problem == "" do l.problem = "The README could not be loaded."
			return l, nil
		}, proc(data: rawptr) {
			base.promise_release((^Ask)(data).page)
			free(data, heap())
		}, destroy_value = loaded_destroy)
		wait(p)
		show(p)
	}, proc(data: rawptr) {free(data, heap())})
}

@(private = "file")
wait :: proc(p: ^Details_Pane) {
	_ = wb.sh_then(p.loading, new_clone(Pending{p.w.id, p.number, p}, heap()), proc(data: rawptr, l: ^Loaded, err: base.Error) {
		p := pending_pane(data)
		if p == nil || l == nil do return
		p.loaded = l
		wb.sh_assign(&p.problem, l.problem)
		e := installed_find(p.input.id)
		readme_set(p.readme, l.readme, e.folder if e != nil else "")
		show(p)
	}, proc(data: rawptr) {free(data, heap())})
}

// ---- Showing

@(private = "file")
show :: proc(p: ^Details_Pane) {
	if p.input == nil do return
	i := pane_item(p)
	e, g, m := i.installed, i.gallery, manifest_of(p)
	icon_show(p.icon, i.icon)
	dom.set_text_utf8(p.name, i.name)
	badge := "Deprecated" if i.deprecated else "Pre-Release" if e == nil && g != nil && g.pre_release else "Preview" if m != nil && m.preview else ""
	dom.set_text_utf8(p.badge, badge)
	wb.sh_show(p.badge, badge != "")
	dom.set_text_utf8(p.publisher, i.publisher)
	dom.toggle_class(p.publisher, "verified", i.verified)
	dom.set_attribute(p.publisher, "title", "The publisher owns this name on Open VSX" if i.verified else "")
	version := joined("v", i.version) if i.version != "" else ""
	if e != nil do if new := update_of(e); new != nil do version = joined(version, " \u2192 v", new.version)
	dom.set_text_utf8(p.version, version)
	numbers_show(p.numbers, &i)
	dom.set_text_utf8(p.text, i.description)

	status := status_of(p.w, &i)
	dom.set_text_utf8(p.status, status.text)
	dom.toggle_class(p.status, "warning", status.is_warning)
	p.action = main_action(p.w, &i)
	nothing_known := e == nil && g == nil
	if nothing_known || e == nil && g != nil && g.detailed && g.problem != "" do p.action = .None
	dom.set_text_utf8(p.button, action_label(p.action))
	wb.sh_show(p.button, p.action != .None)
	dom.toggle_class(p.button, "secondary", p.action == .Cancel || p.action == .Enable)
	is_loading := p.found != nil && p.found.status == .Pending || p.loading != nil && p.loading.status == .Pending
	wb.sh_show(p.load, e == nil && !is_loading && (nothing_known || p.problem != ""))

	// One sentence about what the user should know first
	note, is_warning := p.problem, true
	switch {
	case note != "":
	case nothing_known && is_loading: note, is_warning = "Loading...", false
	case nothing_known: note, is_warning = "This extension is not installed.", false
	case e == nil && g != nil && g.problem != "": note = g.problem
	case e != nil && e.problem != "": note = e.problem
	case m != nil && extensions.manifest_has_code(m):
		if e == nil do note = joined("This extension brings code of \"", i.publisher, "\". It would run with all your rights: it could read and change your files, start programs and use the network.")
		else if e.enabled do note, is_warning = status.tooltip, status.is_warning
	case m != nil && only_grammars(m): note = "This extension only brings a TextMate grammar. Hypercode colours code with its own highlighter, so its colours are not used."
	}
	dom.set_text_utf8(p.note, note)
	wb.sh_show(p.note, note != "")
	dom.toggle_class(p.note, "warning", is_warning)

	readme_message(p.readme, "Loading..." if is_loading else "" if nothing_known else "This extension has no README.")
	dom.clear_children(p.features_box)
	if m != nil do features_show(p.features_box, m)
	else do text_element(p.features_box, "extension-empty", "Loading..." if is_loading else "Nothing is known about it.")
	side_show(p, &i, m)

	if work_find(p.input.id) != nil && p.timer == 0 do p.timer = base.set_timeout(200, p, proc(data: rawptr) {
		p := (^Details_Pane)(data)
		p.timer = 0
		if p.input == nil do return
		if x := work_find(p.input.id); x != nil {
			dom.set_text_utf8(p.status, work_text(x))
			p.timer = base.set_timeout(200, p, proc(data: rawptr) {
				p := (^Details_Pane)(data)
				p.timer = 0
				show(p)
			})
		}
	})
}

@(private = "file")
side_show :: proc(p: ^Details_Pane, i: ^Item, m: ^extensions.Manifest) {
	dom.clear_children(p.side)
	g := i.gallery
	row :: proc(p: ^Details_Pane, title, value: string) {
		if value == "" do return
		line := wb.sh_append(p.side, "extension-fact")
		text_element(line, "extension-fact-title", title)
		text_element(line, "extension-fact-value", value)
	}
	text_element(p.side, "extension-side-title", "Information")
	row(p, "Identifier", i.id)
	row(p, "Version", i.version)
	if g != nil && len(g.timestamp) >= 10 do row(p, "Last released", g.timestamp[:10])
	license, homepage, repository, engine := "", "", "", ""
	categories: []string
	if m != nil do license, homepage, repository, engine, categories = m.license, m.homepage, m.repository, m.engine, m.categories
	if g != nil && g.detailed {
		if license == "" do license = g.license
		if homepage == "" do homepage = g.homepage
		if repository == "" do repository = g.repository
	}
	row(p, "License", license)
	row(p, "VS Code version", engine)
	row(p, "Categories", strings.join(categories, ", ", context.temp_allocator))
	if m != nil {
		row(p, "Needs", strings.join(m.dependencies, ", ", context.temp_allocator))
		row(p, "Brings along", strings.join(m.pack, ", ", context.temp_allocator))
	}
	text_element(p.side, "extension-side-title", "Resources")
	link :: proc(p: ^Details_Pane, title, url: string) {
		target, _ := strings.replace(url, "git+", "", 1, context.temp_allocator)
		if strings.has_prefix(target, "github:") do target = joined("https://github.com/", target[len("github:"):])
		if !strings.has_prefix(target, "https://") && !strings.has_prefix(target, "http://") do return
		el := button_element(p.side, "extension-link", p, proc(data: rawptr, e: ^dom.Event) {
			confirm_external((^Details_Pane)(data).w, dom.get_attribute(e.current_target, "data-url"))
		})
		dom.set_text_utf8(el, title)
		dom.set_attribute(el, "data-url", target)
		dom.set_attribute(el, "title", target)
	}
	link(p, "Open VSX", joined(extensions.GALLERY_PAGE, "/", i.publisher, "/", i.id[strings.index_byte(i.id, '.') + 1:]))
	link(p, "Repository", repository)
	link(p, "Homepage", homepage)
}

@(private = "file")
External :: struct {
	window: int,
	link:   string, // owned
}

// Every address of an extension is somebody else's: the user sees it before the browser does.
@(private)
confirm_external :: proc(w: ^wb.Workbench, link: string) {
	x := new_clone(External{w.id, strings.clone(link, heap())}, heap())
	p := w.services.dialog.confirm(w.services.dialog.data, {
		base_options = {type = .Info, message = "Do you want Hypercode to open the external website?" if !strings.has_prefix(link, "mailto:") else "Do you want Hypercode to open your mail program?", detail = link},
		primary_button = "&&Open",
	})
	defer base.promise_release(p)
	_ = wb.sh_then(p, x, proc(data: rawptr, r: platform.Confirmation_Result, err: base.Error) {
		x := (^External)(data)
		w := wb.application_get_window(x.window)
		if w == nil || err != nil || !r.confirmed do return
		base.promise_release(platform.opener_service_open(w.services.opener, x.link, {from_user_gesture = true, open_external = true, skip_validation = true}))
	}, proc(data: rawptr) {
		x := (^External)(data)
		delete(x.link, heap())
		free(x, heap())
	})
}

// ---- What it adds

@(private = "file")
only_grammars :: proc(m: ^extensions.Manifest) -> bool {
	if m.contributes == nil || len(list_of(m.contributes, "grammars")) == 0 || extensions.manifest_has_code(m) do return false
	cursor: base.Js_Map_Cursor
	for key in base.js_map_next(&m.contributes.props, &cursor) do if key != "grammars" && key != "languages" do return false
	for v in list_of(m.contributes, "languages") do if o, ok := v.(^base.Js_Object); ok && text_of(o, "configuration") != "" do return false
	return true
}

@(private = "file")
MAX_LINES :: 200 // of one table

@(private = "file")
features_show :: proc(box: ^dom.Element, m: ^extensions.Manifest) {
	c := m.contributes
	count := 0
	section :: proc(box: ^dom.Element, count: ^int, title, note: string) -> ^dom.Element {
		count^ += 1
		el := wb.sh_append(box, "extension-feature")
		text_element(el, "extension-feature-title", title, "h3")
		if note != "" do text_element(el, "extension-feature-note", note)
		return wb.sh_append(el, "extension-feature-rows")
	}
	line :: proc(rows: ^dom.Element, name, text: string, code := false) {
		el := wb.sh_append(rows, "extension-feature-row")
		text_element(el, "extension-feature-name code" if code else "extension-feature-name", name, "span")
		// The translations are in another file of the package: without it, a key says nothing
		is_key := len(text) > 2 && text[0] == '%' && text[len(text) - 1] == '%'
		text_element(el, "extension-feature-text", text if !is_key else "", "span")
	}
	Point :: struct {
		key, title, name, detail, note: string,
	}
	points := [?]Point {
		{"themes", "Color Themes", "label", "uiTheme", ""},
		{"iconThemes", "File Icon Themes", "label", "id", ""},
		{"languages", "Languages", "id", "", ""},
		{"snippets", "Snippets", "language", "path", ""},
		{"grammars", "Grammars", "scopeName", "language", "Hypercode colours code with its own highlighter. TextMate grammars are not used."},
	}
	for point in points {
		list := list_of(c, point.key)
		if len(list) == 0 do continue
		rows := section(box, &count, fmt.tprintf("%s (%d)", point.title, len(list)), point.note)
		for v, i in list {
			if i >= MAX_LINES do break
			o := v.(^base.Js_Object) or_continue
			name, detail := text_of(o, point.name), text_of(o, point.detail) if point.detail != "" else ""
			switch point.key {
			case "themes": detail = "light" if detail == "vs" || detail == "hc-light" else "dark"
			case "languages":
				detail = strings.join(texts_of(o, "extensions", context.temp_allocator), " ", context.temp_allocator)
				if text_of(o, "configuration") != "" do detail = joined(detail, " (brackets, comments and indentation)")
			}
			if name == "" do name = text_of(o, "id")
			if name == "" do name = "all languages"
			line(rows, name, detail)
		}
	}
	// Settings: one object, or a list of them
	settings := make([dynamic]^base.Js_Object, context.temp_allocator)
	if one := object_of(c, "configuration"); one != nil do append(&settings, one)
	for v in list_of(c, "configuration") do if o, ok := v.(^base.Js_Object); ok do append(&settings, o)
	rows: ^dom.Element
	shown := 0
	for o in settings {
		properties := object_of(o, "properties")
		if properties == nil do continue
		cursor: base.Js_Map_Cursor
		for key, v in base.js_map_next(&properties.props, &cursor) {
			if shown >= MAX_LINES do break
			property := v.(^base.Js_Object) or_continue
			if rows == nil do rows = section(box, &count, "Settings", "")
			text := text_of(property, "markdownDescription")
			if text == "" do text = text_of(property, "description")
			line(rows, key, text, true)
			shown += 1
		}
	}
	if defaults := object_of(c, "configurationDefaults"); defaults != nil && base.js_map_len(&defaults.props) > 0 {
		rows = section(box, &count, "Other Defaults for Settings", "Defaults for settings that need a trusted folder, or belong to the whole application, are ignored.")
		cursor: base.Js_Map_Cursor
		for key, v in base.js_map_next(&defaults.props, &cursor) do line(rows, key, base.js_value_stringify(v, allocator = context.temp_allocator), true)
	}
	keys := list_of(c, "keybindings")
	if one := object_of(c, "keybindings"); one != nil {
		only := make([]base.Js_Value, 1, context.temp_allocator)
		only[0] = one
		keys = only
	}
	if len(keys) > 0 {
		rows = section(box, &count, fmt.tprintf("Keyboard Shortcuts (%d)", len(keys)), "")
		for v, i in keys {
			if i >= MAX_LINES do break
			o := v.(^base.Js_Object) or_continue
			key := text_of(o, "mac") if ODIN_OS == .Darwin else ""
			if key == "" do key = text_of(o, "key")
			line(rows, key, text_of(o, "command"), true)
		}
	}
	if commands := list_of(c, "commands"); len(commands) > 0 {
		rows = section(box, &count, fmt.tprintf("Commands (%d)", len(commands)), "Commands are code: they need the extension host.")
		for v, i in commands {
			if i >= MAX_LINES do break
			o := v.(^base.Js_Object) or_continue
			title := text_of(o, "title")
			if category := text_of(o, "category"); category != "" do title = joined(category, ": ", title)
			line(rows, text_of(o, "command"), title, true)
		}
	}
	if c != nil {
		others := make([dynamic]string, context.temp_allocator)
		cursor: base.Js_Map_Cursor
		for key in base.js_map_next(&c.props, &cursor) do switch key {
		case "themes", "iconThemes", "languages", "snippets", "grammars", "configuration", "configurationDefaults", "keybindings", "commands":
		case: append(&others, key)
		}
		if len(others) > 0 {
			rows = section(box, &count, "Other Contributions", "Hypercode itself does not use these. Some may work with the extension host.")
			line(rows, strings.join(others[:], ", ", context.temp_allocator), "", true)
		}
	}
	if count == 0 do text_element(box, "extension-empty", "This extension adds nothing by data." if extensions.manifest_has_code(m) else "This extension adds nothing.")
}
