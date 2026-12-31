// One extension as the view and the details page show it: what is known from the disk and from Open VSX together, its state, and what the
// user can do with it. Behaviour follows vscode/src/vs/workbench/contrib/extensions/browser/extensionsActions.ts (MIT); written for Hypercode.
package wb_extensions

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:extensions"
import "hc:platform"
import wb "hc:workbench"

@(private)
Item :: struct {
	id:           string,
	name:         string,
	publisher:    string,
	version:      string,
	description:  string,
	icon:         string, // a source for picture_get; "" = none
	downloads:    i64, // -1 = not known
	rating:       f64,
	reviews:      int,
	verified:     bool,
	deprecated:   bool,
	installed:    ^extensions.Extension, // nil when it is not
	gallery:      ^extensions.Gallery_Extension, // nil when nobody has asked
}

// Borrows from both.
@(private)
item_of :: proc(id: string, gallery: ^extensions.Gallery_Extension) -> (i: Item) {
	e, g := installed_find(id), gallery
	i = {id = id, name = id, downloads = -1, installed = e, gallery = g}
	if g != nil {
		i.id, i.name, i.publisher, i.version, i.description, i.icon = g.id, g.display_name, g.publisher, g.version, g.description, g.icon_url
		i.downloads, i.rating, i.reviews, i.verified, i.deprecated = g.downloads, g.rating, g.reviews, g.verified, g.deprecated
	}
	if e != nil {
		i.id, i.name, i.publisher, i.version, i.description = e.id, e.display_name, e.publisher, e.version, e.description
		i.icon = joined(e.folder, "/", e.icon) if e.icon != "" else ""
	}
	return
}

@(private)
Action_Kind :: enum u8 {
	None,
	Install,
	Update,
	Cancel,
	Enable,
	Reload,
}

// The most useful thing to do, for the button.
@(private)
main_action :: proc(w: ^wb.Workbench, i: ^Item) -> Action_Kind {
	if x := work_find(i.id); x != nil do return .Cancel if x.task != nil && !extensions.task_is_cancelled(&x.task.state) else .None
	if i.installed == nil do return .Install
	if update_of(i.installed) != nil do return .Update
	if !i.installed.enabled do return .Enable
	if extensions.manifest_has_code(&i.installed.manifest) && host_needs_restart(w) do return .Reload
	return .None
}

@(private)
action_label :: proc(a: Action_Kind) -> string {
	switch a {
	case .None: return ""
	case .Install: return "Install"
	case .Update: return "Update"
	case .Cancel: return "Cancel"
	case .Enable: return "Enable"
	case .Reload: return "Reload Window"
	}
	return ""
}

@(private)
action_run :: proc(w: ^wb.Workbench, a: Action_Kind, id: string) {
	switch a {
	case .None:
	case .Install: install(w, {id})
	case .Update: install(w, {id}, true)
	case .Cancel: cancel_work(id)
	case .Enable: set_enabled(w, {id}, true)
	case .Reload: platform.command_service_run(w.services.commands, "workbench.action.reloadWindow")
	}
}

@(private)
Status :: struct {
	text:       string, // may be ""
	is_warning: bool,
	tooltip:    string,
}

// What to say about its state in one line. In the temp allocator.
@(private)
status_of :: proc(w: ^wb.Workbench, i: ^Item) -> Status {
	if x := work_find(i.id); x != nil do return {text = work_text(x)}
	e := i.installed
	if e == nil do return {}
	if !e.enabled do return {text = "Disabled"}
	if e.problem != "" do return {"Not supported", true, e.problem}
	if !extensions.manifest_has_code(&e.manifest) do return {}
	s := host_status(w, e.id)
	if s.state != .Missing && !wb.workspace_is_trusted(w) && e.untrusted != .Supported do s.state = .Restricted
	return {short_state(s.state), s.state == .Missing || s.state == .No_Node || s.state == .Failed || s.state == .Restricted, strings.clone(s.message if s.message != "" else long_state(s.state), context.temp_allocator)}
}

@(private = "file")
short_state :: proc(s: Host_State) -> string {
	switch s {
	case .Missing: return "Needs the extension host"
	case .No_Node: return "Needs Node.js"
	case .Restricted: return "Off in Restricted Mode"
	case .Inactive: return ""
	case .Starting: return "Starting"
	case .Running: return "Running"
	case .Failed: return "Failed"
	}
	return ""
}

@(private)
long_state :: proc(s: Host_State) -> string {
	switch s {
	case .Missing: return "This extension has code, which needs the extension host. The host does not run, so only the parts without code work: themes, snippets, languages, keybindings and settings."
	case .No_Node: return "This extension has code, and Node.js runs it. Hypercode found no Node.js on this computer. The parts without code work."
	case .Restricted: return "The code of this extension does not run, because this folder is not trusted. The parts without code work."
	case .Inactive: return "The code of this extension starts when it is needed."
	case .Starting: return "The code of this extension is starting."
	case .Running: return "The code of this extension is running."
	case .Failed: return "The code of this extension could not be started."
	}
	return ""
}

// The menu of the gear and of a right click.
@(private)
show_item_menu :: proc(w: ^wb.Workbench, anchor: base_ui.Context_Menu_Anchor, i: ^Item) {
	entries := make([dynamic]Menu_Entry, context.temp_allocator)
	busy := work_find(i.id) != nil
	if e := i.installed; e != nil {
		if update_of(e) != nil do append(&entries, Menu_Entry{"Update", proc(w: ^wb.Workbench, id: string) {install(w, {id}, true)}, busy})
		if e.enabled do append(&entries, Menu_Entry{"Disable", proc(w: ^wb.Workbench, id: string) {set_enabled(w, {id}, false)}, busy})
		else do append(&entries, Menu_Entry{"Enable", proc(w: ^wb.Workbench, id: string) {set_enabled(w, {id}, true)}, busy})
		append(&entries, Menu_Entry{"Uninstall", uninstall, busy}, Menu_Entry{})
		if len(list_of(e.contributes, "themes")) + len(list_of(e.contributes, "iconThemes")) > 0 {
			append(&entries, Menu_Entry{"Set Theme...", proc(w: ^wb.Workbench, id: string) {offer_themes(w, {id}, "Set Theme")}, !e.enabled})
		}
		if base.js_object_get(e.contributes, "configuration") != nil if e.contributes != nil else false {
			append(&entries, Menu_Entry{"Extension Settings", proc(w: ^wb.Workbench, id: string) {
				platform.command_service_run(w.services.commands, "workbench.action.openSettings", base.Js_Value(joined("@ext:", id)))
			}, !e.enabled})
		}
		append(&entries, Menu_Entry{platform.REVEAL_LABEL, proc(w: ^wb.Workbench, id: string) {
			if e := installed_find(id); e != nil do platform.command_service_run(w.services.commands, "revealFileInOS", base.uri_file(e.folder, context.temp_allocator))
		}, false})
	} else do append(&entries, Menu_Entry{"Install", proc(w: ^wb.Workbench, id: string) {install(w, {id})}, busy})
	append(&entries, Menu_Entry{}, Menu_Entry{"Copy", proc(w: ^wb.Workbench, id: string) {
		text := id
		if e := installed_find(id); e != nil do text = fmt.tprintf("Name: %s\nId: %s\nDescription: %s\nVersion: %s\nPublisher: %s", e.display_name, e.id, e.description, e.version, e.publisher)
		platform.clipboard_service_write_text(w.services.clipboard, base.string_to_utf16(text, context.temp_allocator))
	}, false})
	append(&entries, Menu_Entry{"Copy Extension ID", proc(w: ^wb.Workbench, id: string) {
		platform.clipboard_service_write_text(w.services.clipboard, base.string_to_utf16(id, context.temp_allocator))
	}, false})
	show_menu(w, anchor, entries[:], i.id)
}

// ---- Elements

@(private)
Button_Place :: struct {
	data: rawptr,
	run:  proc(data: rawptr, e: ^dom.Event),
}

@(private)
button_element :: proc(parent: ^dom.Node, classes: string, data: rawptr, run: proc(data: rawptr, e: ^dom.Event)) -> ^dom.Element {
	el := wb.sh_append(parent, classes, "a")
	dom.set_attribute(el, "role", "button")
	dom.set_attribute(el, "tabindex", "0")
	_ = dom.add_listener(el, .Click, data, run)
	_ = dom.add_listener(el, .Key_Down, nil, proc(_: rawptr, e: ^dom.Event) {
		if e.key != "Enter" && e.key != " " do return
		base_ui.event_helper_stop(e, true)
		dom.click(e.current_target)
	})
	return el
}

// Fills the box of an icon: the picture, or the sign for extensions as long as there is none.
@(private)
icon_show :: proc(box: ^dom.Element, source: string) {
	path := ""
	if source != "" do path, _ = picture_get(source, ICON_SIZE)
	shown := dom.get_attribute(box, "data-icon")
	wanted := path if path != "" else "none"
	if shown == wanted do return
	dom.set_attribute(box, "data-icon", wanted)
	dom.clear_children(box)
	if path == "" {
		wb.sh_icon(box, base.CODICON_EXTENSIONS)
		return
	}
	img := wb.sh_append(box, "", "img")
	dom.set_attribute(img, "alt", "")
	dom.set_attribute(img, "src", base.file_url(path, context.temp_allocator))
}

// Downloads, rating and the sign of a verified publisher. Empty parts are left out.
@(private)
numbers_show :: proc(box: ^dom.Element, i: ^Item) {
	dom.clear_children(box)
	if i.downloads >= 0 {
		part := wb.sh_append(box, "extension-number", "span")
		wb.sh_icon(part, base.CODICON_CLOUD_DOWNLOAD)
		text_element(part, "", short_number(i.downloads), "span")
		dom.set_attribute(part, "title", fmt.tprintf("%d downloads on Open VSX", i.downloads))
	}
	if i.rating > 0 {
		part := wb.sh_append(box, "extension-number", "span")
		wb.sh_icon(part, base.CODICON_STAR_FULL)
		text_element(part, "", fmt.tprintf("%.1f", i.rating), "span")
		dom.set_attribute(part, "title", fmt.tprintf("Rated %.1f out of 5 by %s", i.rating, plural(max(i.reviews, 1), "person", "people")))
	}
}
