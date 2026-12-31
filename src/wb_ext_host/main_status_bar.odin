// Ported from vscode/src/vs/workbench/api/browser/mainThreadStatusBar.ts and statusBarExtensionPoint.ts (MIT)
package wb_ext_host

import "core:strings"
import "hc:base"
import x "hc:ext_host"
import wb "hc:workbench"

@(private, rodata)
status_bar_methods := [?]x.Method{{"$setEntry", set_entry}, {"$disposeEntry", dispose_entry}}

// "charts.red" -> the variable of the theme.
@(private)
theme_color :: proc(v: base.Js_Value) -> string {
	if text, ok := v.(string); ok do return text
	id := x.js_text(v, "id")
	if id == "" do return ""
	name, _ := strings.replace_all(id, ".", "-", context.temp_allocator)
	return strings.concatenate({"var(--vscode-", name, ")"}, context.temp_allocator)
}

@(private)
markdown_from_js :: proc(v: base.Js_Value) -> (m: base.Markdown_String, ok: bool) {
	if x.js_get(v, "value") == nil do return
	m.value = x.js_text(v, "value")
	m.support_theme_icons = x.js_bool(v, "supportThemeIcons")
	m.support_html = x.js_bool(v, "supportHtml")
	#partial switch trusted in x.js_get(v, "isTrusted") {
	case bool: m.is_trusted = trusted
	case ^base.Js_Object:
		commands := x.js_items(trusted, "enabledCommands")
		names := make([]string, len(commands), context.temp_allocator)
		for c, i in commands do names[i] = c.(string) or_else ""
		m.is_trusted = base.Markdown_String_Trusted_Options{enabled_commands = names}
	}
	return m, true
}

// The arguments: id, statusId, extensionId, name, text, tooltip, hasTooltipProvider, command, color, backgroundColor, alignLeft, priority, accessibility
@(private = "file")
set_entry :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	command := x.call_json(call, 7)
	entry := wb.Status_Bar_Entry {
		name       = x.call_text(call, 3),
		text       = x.call_text(call, 4),
		tooltip    = x.call_text(call, 5),
		command    = x.js_text(command, "id"),
		color      = theme_color(x.call_json(call, 8)),
		aria_label = x.js_text(x.call_json(call, 12), "label"),
	}
	if m, ok := markdown_from_js(x.call_json(call, 5)); ok do entry.markdown = m
	// An entry has one argument; more than one is a gap
	if arguments := x.js_items(command, "arguments"); len(arguments) > 0 do entry.argument = arguments[0]
	switch x.js_text(x.call_json(call, 9), "id") {
	case "statusBarItem.errorBackground": entry.kind = .Error
	case "statusBarItem.warningBackground": entry.kind = .Warning
	}
	id := x.call_text(call, 0)
	if item, ok := s.status_bar[id]; ok {
		wb.status_bar_update_entry(item, entry)
		return
	}
	priority := x.call_json(call, 11).(f64) or_else 0
	s.status_bar[wb.sh_clone(id)] = wb.status_bar_add_entry(s.w, entry, x.call_text(call, 1), .Left if x.call_bool(call, 10) else .Right, priority)
}

@(private = "file")
dispose_entry :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	key, item := delete_key(&s.status_bar, x.call_text(call, 0))
	if item == nil do return
	wb.status_bar_remove_entry(item)
	delete(key, heap())
}

@(private)
status_bar_disconnect :: proc(s: ^Service) {
	// The bar is gone first when the window closes
	if s.w.status_bar != nil && !s.w.closing do for _, item in s.status_bar do wb.status_bar_remove_entry(item)
	clear_keys(&s.status_bar)
}
