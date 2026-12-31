// Ported from vscode/src/vs/workbench/contrib/terminal/browser/xterm/decorationAddon.ts (MIT)
// The menu of a command in the gutter.
package terminal_ui

import "base:runtime"
import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:gfx"
import "hc:terminal"

// Entries that the application puts at the top. `command` is borrowed for the call; the actions stay with the provider, at least
// until the next call.
Command_Menu_Provider :: struct {
	data:        rawptr,
	get_actions: proc(data: rawptr, v: ^Terminal_View, command: ^terminal.Command) -> []^base.Action,
}

@(private)
Command_Menu :: struct {
	providers: [dynamic]Command_Menu_Provider,
	run:       ^Pending_Run, // a question about a command that is not trusted
	open:      ^Open_Command_Menu, // the last one
}

// Outlives the view when that goes away under an open menu, as when the shell exits.
@(private)
Open_Command_Menu :: struct {
	view:      ^Terminal_View, // nil once the view is gone
	command:   string, // id, owned
	anchor:    base.Anchor,
	actions:   [dynamic]^base.Action, // what is shown
	owned:     [dynamic]^base.Action, // freed when the next menu opens: an action may still run after its menu is gone
	is_shown:  bool,
	allocator: runtime.Allocator,
}

@(private)
Pending_Run :: struct {
	view:      ^Terminal_View, // nil once the view is gone
	line:      string,
	allocator: runtime.Allocator,
}

view_add_command_menu_provider :: proc(v: ^Terminal_View, provider: Command_Menu_Provider) {
	append(&v.gutter.menu.providers, provider)
}

@(private)
menu_init :: proc(v: ^Terminal_View) {v.gutter.menu.providers.allocator = v.allocator}

@(private)
menu_destroy :: proc(v: ^Terminal_View) {
	m := &v.gutter.menu
	menu_drop(m)
	if m.run != nil do m.run.view = nil
	delete(m.providers)
}

@(private = "file")
menu_drop :: proc(m: ^Command_Menu) {
	menu := m.open
	if menu == nil do return
	m.open, menu.view = nil, nil
	if !menu.is_shown do menu_free(menu) // else when it closes
}

@(private = "file")
menu_free :: proc(menu: ^Open_Command_Menu) {
	for action in menu.owned do base.action_destroy(action)
	delete(menu.owned)
	delete(menu.actions)
	delete(menu.command, menu.allocator)
	free(menu, menu.allocator)
}

@(private)
menu_show :: proc(v: ^Terminal_View, id: string, anchor: ^dom.Element, with_visibility := false) {
	c := find_command(v, id)
	if c == nil || v.menus.show_context_menu == nil do return
	context.allocator = v.allocator
	m := new(Open_Command_Menu, v.allocator)
	m.view, m.command, m.allocator = v, clone_text(id, v.allocator), v.allocator
	m.actions.allocator, m.owned.allocator = v.allocator, v.allocator
	menu_drop(&v.gutter.menu)
	v.gutter.menu.open = m
	// The symbol itself may go away while the menu is open.
	box := dom.get_bounding_client_rect(anchor)
	m.anchor = {x = box.x, y = box.y, width = box.w, height = box.h}

	separate :: proc(m: ^Open_Command_Menu) {
		if len(m.actions) == 0 do return
		add_owned(m, base.separator_create())
	}
	add_owned :: proc(m: ^Open_Command_Menu, action: ^base.Action) {
		append(&m.owned, action)
		append(&m.actions, action)
	}
	Run :: proc(data: rawptr, action: ^base.Action, ctx: rawptr) -> ^base.Promise(struct{})
	add :: proc(m: ^Open_Command_Menu, id, label: string, run: Run) {
		add_owned(m, base.action_create(id, label, data = m, callback = run))
	}

	if with_visibility {
		add(m, "terminal.toggleVisibility", "Toggle Visibility", proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			view := (cast(^Open_Command_Menu)data).view
			if view == nil do return nil
			settings := view.settings
			settings.decorations = .Overview_Ruler if settings.decorations == .Both else .Never
			view_set_settings(view, settings)
			return nil
		})
	}
	for provider in v.gutter.menu.providers do for action in provider.get_actions(provider.data, v, c) do append(&m.actions, action)

	if c.command_line != "" {
		separate(m)
		add(m, "terminal.rerunCommand", "Rerun Command", proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			view := (cast(^Open_Command_Menu)data).view
			if view == nil do return nil
			rerun(view, find_command(view, (cast(^Open_Command_Menu)data).command))
			return nil
		})
		separate(m)
		add(m, "terminal.copyCommand", "Copy Command", proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			copy_command(cast(^Open_Command_Menu)data, true, false)
			return nil
		})
	}
	if terminal.command_has_output(c) {
		if c.command_line != "" {
			add(m, "terminal.copyCommandAndOutput", "Copy Command and Output", proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
				copy_command(cast(^Open_Command_Menu)data, true, true)
				return nil
			})
		} else do separate(m)
		add(m, "terminal.copyOutput", "Copy Output", proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			copy_command(cast(^Open_Command_Menu)data, false, true)
			return nil
		})
		add(m, "terminal.copyOutputAsHtml", "Copy Output as HTML", proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			view := (cast(^Open_Command_Menu)data).view
			if view == nil do return nil
			copy_output_as_html(view, find_command(view, (cast(^Open_Command_Menu)data).command))
			return nil
		})
	}
	separate(m)
	add(m, "workbench.action.terminal.runRecentCommand", "Run Recent Command", proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
		if view := (cast(^Open_Command_Menu)data).view; view != nil do send_event(view, Run_Recent_Command{})
		return nil
	})
	add(m, "workbench.action.terminal.goToRecentDirectory", "Go To Recent Directory", proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
		if view := (cast(^Open_Command_Menu)data).view; view != nil do send_event(view, Go_To_Recent_Directory{})
		return nil
	})
	separate(m)
	add(m, "terminal.learnShellIntegration", "Learn About Shell Integration", proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
		if view := (cast(^Open_Command_Menu)data).view; view != nil do send_event(view, Learn_About_Shell_Integration{})
		return nil
	})

	m.is_shown = true
	v.menus.show_context_menu(v.menus.data, {
		data        = m,
		get_anchor  = proc(data: rawptr) -> base_ui.Context_Menu_Anchor {return (cast(^Open_Command_Menu)data).anchor},
		get_actions = proc(data: rawptr) -> []^base.Action {return (cast(^Open_Command_Menu)data).actions[:]},
		on_hide     = proc(data: rawptr, _: bool) {
			menu := cast(^Open_Command_Menu)data
			menu.is_shown = false
			// Some providers run the action after this.
			if menu.view == nil do base.set_timeout(0, menu, proc(data: rawptr) {menu_free(cast(^Open_Command_Menu)data)})
		},
	})
}

// Command line, output, or both with a line between them. Temporary.
@(private)
command_text :: proc(v: ^Terminal_View, c: ^terminal.Command, line, output: bool) -> string {
	text := strings.builder_make(context.temp_allocator)
	if line do strings.write_string(&text, c.command_line)
	if output do if out, ok := terminal.command_output(v.session, c, context.temp_allocator); ok {
		if strings.builder_len(text) > 0 do strings.write_byte(&text, '\n')
		strings.write_string(&text, out)
	}
	return strings.to_string(text)
}

@(private = "file")
copy_command :: proc(menu: ^Open_Command_Menu, line, output: bool) {
	v := menu.view
	if v == nil do return
	c := find_command(v, menu.command)
	if c == nil do return
	if text := command_text(v, c, line, output); text != "" do write_clipboard(v, text)
}

@(private = "file")
copy_output_as_html :: proc(v: ^Terminal_View, c: ^terminal.Command) {
	if c == nil do return
	s := v.session
	// Only a selection can be formatted: borrow it.
	r, rectangle, had := terminal.session_selection_range(s)
	v.input.selecting = true // so that it is not copied by itself
	if terminal.session_select_command(s, c, true) {
		text := terminal.session_selected_text(s, allocator = context.temp_allocator)
		html := terminal.session_selected_text(s, .Html, context.temp_allocator)
		if text != "" do write_clipboard(v, text, html)
	}
	if had do terminal.session_select_range(s, r, rectangle)
	else do terminal.session_clear_selection(s)
	v.input.selecting = false
}

@(private = "file")
rerun :: proc(v: ^Terminal_View, c: ^terminal.Command) {
	if c == nil || c.command_line == "" do return
	if c.is_trusted {
		run_line(v, c.command_line)
		return
	}
	// Output can fake a command: show what would run.
	m := &v.gutter.menu
	if m.run != nil do return
	run := new(Pending_Run, v.allocator)
	run^ = {v, clone_text(c.command_line, v.allocator), v.allocator}
	m.run = run
	buttons := [2]string{"Yes", "No"}
	asked := ask(v, gfx.Message_Options{kind = .Info, message = fmt.tprintf("Do you want to run the command: %s", c.command_line), buttons = buttons[:], cancel = 1}, run, proc(data: rawptr, button: int, _: bool) {
		p := cast(^Pending_Run)data
		allocator := p.allocator
		if view := p.view; view != nil {
			view.gutter.menu.run = nil
			if button == 0 && view.session != nil do run_line(view, p.line)
		}
		delete(p.line, allocator)
		free(p, allocator)
	})
	if !asked {
		m.run = nil
		delete(run.line, v.allocator)
		free(run, v.allocator)
	}
}

@(private = "file")
run_line :: proc(v: ^Terminal_View, line: string) {
	terminal.session_send_text(v.session, line, true, strings.contains_rune(line, '\n'))
	terminal.session_scroll_to_bottom(v.session)
	view_focus(v)
}
