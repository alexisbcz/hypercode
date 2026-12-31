// Ported from vscode/src/vs/workbench/api/browser/mainThreadOutputService.ts and
// vscode/src/vs/workbench/contrib/output/browser/{outputServices,outputView}.ts (MIT)
// Output channels of extensions and the Output view of the panel. The host writes a channel into a file and says when there is more;
// the file is only read while the channel shows.
package wb_ext_host

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "core:unicode/utf8"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import x "hc:ext_host"
import "hc:platform"
import "hc:platform_ui"
import wb "hc:workbench"

@(private)
HOST_CHANNEL :: "extensionHost"
@(private = "file")
OUTPUT_CONTAINER :: "workbench.panel.output"
@(private = "file")
OUTPUT_VIEW :: "workbench.panel.output.view"
@(private = "file")
SHOW :: "workbench.action.showOutputChannels"
@(private = "file")
HEADER :: 30.0
@(private = "file")
MAX_LOG :: 512 * 1024 // of the host, in memory
@(private = "file")
MAX_READ :: 4 * 1024 * 1024 // the end of a file that shows at once
@(private = "file")
STEP :: 256 * 1024

@(private)
Channel :: struct {
	id, label, path: string, // owned; path "" = the log of the host
	start:           i64, // what comes before was cleared
	read:            i64, // what the view has
}

@(private)
Output :: struct {
	channels: [dynamic]^Channel, // the first is that of the host
	log:      strings.Builder, // text of the first
	active:   string, // owned id
	last_id:  int,
	view:     ^Output_View,
	timer:    base.Timer,
	stale:    bool, // the view must start again
}

@(private)
Output_View :: struct {
	s:      ^Service, // nil after the feature has ended
	view:   ^wb.View,
	root:   ^dom.Element,
	header: ^dom.Element,
	body:   ^dom.Element,
	select: ^base_ui.Select_Box,
	editor: ^eb.Code_Editor,
	model:  ^ec.Text_Model,
	shown:  bool, // as the host knows it
	store:  base.Disposable_Store,
}

@(private = "file")
CSS :: `
.extension-output-view { display: flex; flex-direction: column; width: 100%; height: 100%; overflow: hidden; }
.extension-output-view > .output-header { flex: none; display: flex; align-items: center; height: 30px; padding: 0 8px; box-sizing: border-box; }
.extension-output-view > .output-header > .output-channel { width: 260px; max-width: 100%; }
.extension-output-view > .output-body { flex: 1; min-height: 0; width: 100%; overflow: hidden; }
`

@(init, private = "file")
register_css :: proc "contextless" () {base_ui.register_widget_css("~extension-output-view", CSS)}

@(private)
register_output :: proc() {
	wb.register_view_container({id = OUTPUT_CONTAINER, title = "Output", icon = {id = "output"}, order = 1, location = .Panel, hide_if_empty = true, merge_single_view = true})
	wb.register_view({id = OUTPUT_VIEW, container_id = OUTPUT_CONTAINER, name = "Output", icon = {id = "output"}, order = 1, create = view_create})
	only := platform.context_key_expr_equals("view", OUTPUT_VIEW)
	wb.register_command({id = SHOW, title = "Show Output", category = "Output", palette = true, run = proc(_: rawptr, w: ^wb.Workbench, _: []any) -> Value_Promise {
		if s := service_of(w); s != nil do output_show(s, "", true)
		return nil
	}})
	wb.register_command({id = "workbench.output.action.clearOutput", title = "Clear Output", icon = base.Theme_Icon{id = "clear-all"}, category = "Output", palette = true, run = proc(_: rawptr, w: ^wb.Workbench, _: []any) -> Value_Promise {
		if s := service_of(w); s != nil do clear_active(s)
		return nil
	}, menus = {{id = platform.MENU_VIEW_TITLE, when_ = only, group = "navigation", order = 2}}})
}

@(private)
output_init :: proc(s: ^Service) {
	o := &s.output
	o.channels.allocator = heap()
	o.log = strings.builder_make(heap())
	host := wb.sh_new(Channel)
	host^ = {id = wb.sh_clone(HOST_CHANNEL), label = wb.sh_clone("Extension Host")}
	append(&o.channels, host)
	o.active = wb.sh_clone(HOST_CHANNEL)
}

@(private)
output_destroy :: proc(s: ^Service) {
	o := &s.output
	wb.sh_clear_timer(&o.timer)
	if o.view != nil do o.view.s = nil
	o.view = nil
	for c in o.channels do channel_free(c)
	delete(o.channels)
	strings.builder_destroy(&o.log)
	wb.sh_drop(o.active)
}

@(private = "file")
channel_free :: proc(c: ^Channel) {
	wb.sh_drop(c.id)
	wb.sh_drop(c.label)
	wb.sh_drop(c.path)
	free(c, heap())
}

@(private = "file")
channel :: proc(s: ^Service, id: string) -> ^Channel {
	for c in s.output.channels do if c.id == id do return c
	return nil
}

// ---- From the host

@(private, rodata)
output_methods := [?]x.Method {
	{"$register", register_channel},
	{"$update", update_channel},
	{"$reveal", proc(data: rawptr, call: ^x.Call) {output_show((^Service)(data), x.call_text(call, 0), !x.call_bool(call, 1))}},
	{"$close", proc(data: rawptr, call: ^x.Call) {
		s := (^Service)(data)
		if s.output.active == x.call_text(call, 0) && wb.views_is_view_visible(s.w, OUTPUT_VIEW) do wb.views_close_container(s.w, OUTPUT_CONTAINER)
	}},
	{"$dispose", proc(data: rawptr, call: ^x.Call) {remove_channel((^Service)(data), x.call_text(call, 0))}},
}

@(private)
output_connect :: proc(s: ^Service) {
	v := s.output.view
	if v != nil do v.shown = false
	tell_visible(s)
}

@(private)
output_disconnect :: proc(s: ^Service) {
	// The text of a crashed host is worth reading, but its files get new names: only the log stays
	if s.closing do return
	for i := len(s.output.channels) - 1; i > 0; i -= 1 do remove_channel(s, s.output.channels[i].id)
}

@(private = "file")
register_channel :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	uri, ok := x.uri_of(x.call_json(call, 1))
	if !ok || uri.scheme != base.SCHEMAS_FILE {
		x.call_error(call, "Invalid file for an output channel")
		return
	}
	s.output.last_id += 1
	c := wb.sh_new(Channel)
	label := x.call_text(call, 0)
	c^ = {id = fmt.aprintf("extension-output-%s-#%d-%s", x.call_text(call, 3), s.output.last_id, label, allocator = heap()), label = wb.sh_clone(label), path = base.uri_fs_path(uri, heap())}
	append(&s.output.channels, c)
	update_select(s)
	x.call_reply(call, x.rpc_json(c.id))
}

@(private = "file")
remove_channel :: proc(s: ^Service, id: string) {
	for c, i in s.output.channels do if i > 0 && c.id == id {
		ordered_remove(&s.output.channels, i)
		if s.output.active == id do activate_channel(s, HOST_CHANNEL)
		channel_free(c)
		update_select(s)
		return
	}
}

// Append 1, replace 2 and clear 3; `till` is the size of the file at that moment.
@(private = "file")
update_channel :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	c := channel(s, x.call_text(call, 0))
	if c == nil do return
	if mode := x.call_int(call, 1); mode != 1 {
		if till, ok := x.call_json(call, 2).(f64); ok do c.start = i64(till)
		if s.output.active == c.id do s.output.stale = true
	}
	if s.output.active == c.id do schedule(s)
}

@(private)
output_log :: proc(s: ^Service, level: x.Log_Level, text: string) {
	b := &s.output.log
	if strings.builder_len(b^) + len(text) > MAX_LOG {
		rest := strings.to_string(b^)
		rest = rest[len(rest) / 2:]
		if at := strings.index_byte(rest, '\n'); at >= 0 do rest = rest[at + 1:]
		kept := strings.clone(rest, context.temp_allocator)
		strings.builder_reset(b)
		strings.write_string(b, kept)
		s.output.stale = true
	}
	names := [x.Log_Level]string{.Trace = "trace", .Debug = "debug", .Info = "info", .Warning = "warning", .Error = "error"}
	seconds := posix.time_t(time.to_unix_seconds(time.now()))
	now: posix.tm
	posix.localtime_r(&seconds, &now)
	fmt.sbprintf(b, "%02d:%02d:%02d [%s] %s\n", now.tm_hour, now.tm_min, now.tm_sec, names[level], strings.trim_right_space(text))
	if s.output.active == HOST_CHANNEL do schedule(s)
}

// ---- The view

// `id` "" = the channel that showed last.
@(private)
output_show :: proc(s: ^Service, id: string, focus: bool) {
	if id != "" && channel(s, id) != nil do activate_channel(s, id)
	wb.views_open_view(s.w, OUTPUT_VIEW, focus)
}

@(private = "file")
activate_channel :: proc(s: ^Service, id: string) {
	if s.output.active == id do return
	wb.sh_assign(&s.output.active, id)
	s.output.stale = true
	update_select(s)
	if v := s.output.view; v != nil do v.shown = false
	tell_visible(s)
	schedule(s)
}

@(private = "file")
clear_active :: proc(s: ^Service) {
	c := channel(s, s.output.active)
	if c == nil do return
	if c.path == "" do strings.builder_reset(&s.output.log)
	else do c.start = file_size(c.path)
	s.output.stale = true
	schedule(s)
}

@(private = "file")
file_size :: proc(path: string) -> i64 {
	info, err := os.stat(path, context.temp_allocator)
	return info.size if err == nil else 0
}

@(private = "file")
tell_visible :: proc(s: ^Service) {
	v := s.output.view
	visible := v != nil && v.view.visible
	if v == nil || visible == v.shown do return
	v.shown = visible
	notify(s, .Ext_Output_Service, "$setVisibleChannel", s.output.active if visible else NULL)
}

@(private = "file")
schedule :: proc(s: ^Service) {
	v := s.output.view
	if v == nil || !v.view.visible || s.output.timer != 0 do return
	s.output.timer = base.set_timeout(30, s, proc(data: rawptr) {
		s := (^Service)(data)
		s.output.timer = 0
		refresh(s)
	})
}

@(private = "file")
refresh :: proc(s: ^Service) {
	v := s.output.view
	c := channel(s, s.output.active)
	if v == nil || c == nil || !v.view.visible do return
	replace := s.output.stale
	s.output.stale = false
	text: string
	if c.path == "" {
		all := strings.to_string(s.output.log)
		if replace do c.read = 0
		text = all[clamp(int(c.read), 0, len(all)):]
		c.read = i64(len(all))
	} else {
		size := file_size(c.path)
		if replace || size < c.read do c.read, replace = max(c.start, size - MAX_READ), true
		text = read_part(c, size, MAX_READ if replace else STEP)
		if c.read < size && len(text) > 0 do schedule(s)
	}
	show_text(v, text, replace)
}

// Moves `read` on, but not into the middle of a character.
@(private = "file")
read_part :: proc(c: ^Channel, size: i64, limit: int) -> string {
	length := min(int(size - c.read), limit)
	if length <= 0 do return ""
	f, err := os.open(c.path)
	if err != nil do return ""
	defer os.close(f)
	bytes := make([]u8, length, context.temp_allocator)
	n, _ := os.read_at(f, bytes, c.read)
	end := max(n, 0)
	for back in 1 ..= min(3, end) {
		b := bytes[end - back]
		if b < 0x80 do break
		if b >= 0xC0 {
			_, width := utf8.decode_rune(bytes[end - back:end])
			if width < back || (width == 1 && back < 4 && !utf8.full_rune(bytes[end - back:end])) do end -= back
			break
		}
	}
	c.read += i64(end)
	return string(bytes[:end])
}

@(private = "file")
show_text :: proc(v: ^Output_View, text: string, replace: bool) {
	MAX_LINES :: 50_000
	if replace {
		ec.text_model_set_value(v.model, utf16(text))
		eb.code_editor_reveal_line(v.editor, ec.text_model_get_line_count(v.model), .Immediate)
		return
	}
	if text == "" do return
	last := ec.text_model_get_line_count(v.model)
	// Follows the end while the end is on the screen
	layout := eb.code_editor_get_layout_info(v.editor)
	follow := eb.code_editor_get_scroll_top(v.editor) + f64(layout.height) >= eb.code_editor_get_scroll_height(v.editor) - 40
	edits := make([dynamic]ec.Identified_Single_Edit_Operation, context.temp_allocator)
	if last > MAX_LINES do append(&edits, ec.Identified_Single_Edit_Operation{operation = {range = {1, 1, last - MAX_LINES * 3 / 4, 1}}})
	column := ec.text_model_get_line_max_column(v.model, last)
	append(&edits, ec.Identified_Single_Edit_Operation{operation = {range = {last, column, last, column}, text = utf16(text)}})
	_ = ec.text_model_apply_edits(v.model, edits[:], allocator = context.temp_allocator)
	if follow do eb.code_editor_reveal_line(v.editor, ec.text_model_get_line_count(v.model), .Immediate)
}

@(private = "file")
update_select :: proc(s: ^Service) {
	v := s.output.view
	if v == nil do return
	options := make([]base_ui.Select_Option_Item, len(s.output.channels), context.temp_allocator)
	selected := 0
	for c, i in s.output.channels {
		options[i].text = c.label
		if c.id == s.output.active do selected = i
	}
	base_ui.select_box_set_options(v.select, options, selected)
}

@(private = "file")
view_create :: proc(_: rawptr, w: ^wb.Workbench, view: ^wb.View) -> wb.View_Content {
	context.allocator = heap()
	v := wb.sh_new(Output_View)
	v.view = view
	v.store.items.allocator = heap()
	v.root = dom.node_retain(wb.sh_append(view.body, "extension-output-view"))
	v.header = wb.sh_append(v.root, "output-header")
	v.body = wb.sh_append(v.root, "output-body")
	v.select = base_ui.select_box_create(w.doc, nil, 0, platform_ui.context_view_provider(w.services), platform_ui.DEFAULT_SELECT_BOX_STYLES, {aria_label = "Output Channels"})
	base_ui.select_box_render(v.select, wb.sh_append(v.header, "output-channel"))
	base.store_add(&v.store, base_ui.select_box_on_did_select(v.select, v, proc(data: rawptr, e: base_ui.Select_Data) {
		v := (^Output_View)(data)
		if v.s != nil && e.index >= 0 && e.index < len(v.s.output.channels) do activate_channel(v.s, v.s.output.channels[e.index].id)
	}))

	v.model = ec.model_service_create_model(w.editor_services.models, string16{}, nil, base.Uri{scheme = "output", path = fmt.tprintf("/extensions-%d", w.id)}, true)
	options: eb.Editor_Construction_Options
	options.values[.Read_Only] = true
	options.values[.Line_Numbers] = "off"
	options.values[.Folding] = false
	options.values[.Glyph_Margin] = false
	options.values[.Word_Wrap] = "on"
	options.values[.Render_Line_Highlight] = "none"
	options.values[.Scroll_Beyond_Last_Line] = false
	options.values[.Line_Decorations_Width] = 8.0
	options.values[.Aria_Label] = "Output"
	minimap := base.js_object_create(context.temp_allocator)
	base.js_object_set(minimap, "enabled", false)
	options.values[.Minimap] = minimap
	v.editor = eb.code_editor_create(w.services, v.body, &options, {context_keys = view.context_keys, is_simple_widget = true})
	eb.code_editor_set_model(v.editor, v.model)

	base.store_add(&v.store, base.subscribe(&view.on_did_change_visibility, v, proc(data: rawptr, _: bool) {
		v := (^Output_View)(data)
		if v.s == nil do return
		tell_visible(v.s)
		v.s.output.stale = true
		schedule(v.s)
	}))
	if s := service_of(w); s != nil {
		v.s, s.output.view, s.output.stale = s, v, true
		update_select(s)
		tell_visible(s)
		schedule(s)
	}
	return {
		data = v,
		layout = proc(data: rawptr, width, height: f64) {
			v := (^Output_View)(data)
			eb.code_editor_layout(v.editor, ec.Dimension{width, max(height - HEADER, 0)})
			if v.s != nil {
				tell_visible(v.s)
				schedule(v.s)
			}
		},
		focus = proc(data: rawptr) {eb.code_editor_focus((^Output_View)(data).editor)},
		destroy = view_destroy,
	}
}

@(private = "file")
view_destroy :: proc(data: rawptr) {
	v := (^Output_View)(data)
	if v.s != nil {
		wb.sh_clear_timer(&v.s.output.timer)
		v.s.output.view = nil
		notify(v.s, .Ext_Output_Service, "$setVisibleChannel", NULL)
	}
	base.store_destroy(&v.store)
	base_ui.select_box_destroy(v.select)
	eb.code_editor_destroy(v.editor)
	ec.text_model_destroy(v.model)
	wb.sh_release(&v.root)
	wb.sh_free_later(v)
}
