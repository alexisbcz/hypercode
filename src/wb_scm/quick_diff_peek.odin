// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/scm/browser/quickDiffWidget.ts (MIT)
// Shows one change below its lines, with buttons to stage it, to take it back and to go to the next one.
package wb_scm

import "core:fmt"
import "hc:base"
import "hc:base_ui"
import "hc:diffs"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:editor_contrib"
import "hc:platform"
import wb "hc:workbench"

@(private)
Quick_Peek :: struct {
	using peek: editor_contrib.Peek_View_Widget, // first
	owner:      ^Quick_Diff,
	index:      int,
	scroller:   ^dom.Element,
	view:       ^diffs.File_Diff_View,
	visible:    platform.Context_Key,
}

@(private = "file")
Peek_Button :: enum u8 {
	Previous,
	Next,
	Stage,
	Revert,
}

@(private)
quick_peek_show :: proc(q: ^Quick_Diff, index: int) {
	if index < 0 || index >= len(q.changes) do return
	p := q.peek
	if p == nil {
		p = create(q)
		q.peek = p
		editor_contrib.peek_view_service_add_exclusive_widget(q.editor, p)
	}
	p.index = index
	fill(p, true)
}

@(private)
quick_peek_close :: proc(q: ^Quick_Diff) {
	if q.peek != nil do editor_contrib.zone_widget_dispose(q.peek)
}

// The changes were computed again.
@(private)
quick_peek_update :: proc(q: ^Quick_Diff) {
	p := q.peek
	if len(q.changes) == 0 {
		quick_peek_close(q)
		return
	}
	// The one that is nearest to where the widget stands
	if at, ok := editor_contrib.zone_widget_get_position(p).?; ok {
		best := max(int)
		for c, i in q.changes {
			distance := abs(max(c.new_start, 1) + max(c.new_count - 1, 0) - at.line_number)
			if distance < best do best, p.index = distance, i
		}
	}
	p.index = min(p.index, len(q.changes) - 1)
	fill(p, false)
}

@(private = "file")
create :: proc(q: ^Quick_Diff) -> ^Quick_Peek {
	p := wb.sh_new(Quick_Peek)
	p.owner = q
	p.methods.dispose = proc(zone: ^editor_contrib.Zone_Widget) {
		p := cast(^Quick_Peek)zone
		if p.is_peek_disposed do return
		if p.owner != nil do p.owner.peek = nil
		platform.context_key_reset(p.visible)
		if p.view != nil {
			diffs.file_diff_view_destroy(p.view)
			wb.diff_pool_release()
			p.view = nil
		}
		editor_contrib.peek_view_widget_dispose_base(p)
		p.owner = nil // the base class frees it later
	}
	p.peek_methods = {
		fill_head = fill_head,
		fill_body = proc(peek: ^editor_contrib.Peek_View_Widget, container: ^dom.Element) {
			p := cast(^Quick_Peek)peek
			p.scroller = wb.sh_append(container, "scm-quick-diff")
		},
		do_layout_body = proc(peek: ^editor_contrib.Peek_View_Widget, height, width: f64) {
			editor_contrib.peek_view_widget_do_layout_body_base(peek, height, width)
			dom.style_set_px((cast(^Quick_Peek)peek).scroller, .Height, height)
		},
	}
	editor_contrib.peek_view_widget_init(p, q.editor.services, q.editor, {zone_options = {show_arrow = true, show_frame = true, is_accessible = true, is_resizeable = true, frame_width = 1, keep_editor_selection = true}})
	p.visible = platform.context_key_service_create_key(q.editor.context_key_service, "dirtyDiffVisible", false)
	platform.context_key_set(p.visible, true)
	o: diffs.File_Diff_View_Options
	o.disable_file_header = true
	o.diff_style = .Unified
	w := q.s.w
	o.theme_type = .Light if !platform.is_dark(platform.theme_service_get_color_theme(w.services.theme).type) else .Dark
	o.overflow = .Wrap if wb.sh_string(w, "editor.wordWrap", "off") != "off" else .Scroll
	p.view = diffs.file_diff_view_create(w.doc, o, wb.diff_pool_retain())
	style(p)
	base.store_add(&p.disposables, base.subscribe(&w.services.theme.on_did_color_theme_change, p, proc(data: rawptr, _: ^platform.Color_Theme) {style(cast(^Quick_Peek)data)}))
	editor_contrib.zone_widget_create(p)
	return p
}

@(private = "file")
style :: proc(p: ^Quick_Peek) {
	theme := platform.theme_service_get_color_theme(p.owner.s.w.services.theme)
	color :: proc(theme: ^platform.Color_Theme, id: string) -> editor_contrib.Zone_Widget_Color {
		if value, ok := platform.color_theme_get_color(theme, id).?; ok do return value
		return nil
	}
	frame: editor_contrib.Zone_Widget_Color
	if p.index < len(p.owner.changes) {
		c := p.owner.changes[p.index]
		frame = color(theme, GUTTER_ADDED if c.old_count == 0 else GUTTER_DELETED if c.new_count == 0 else GUTTER_MODIFIED)
	}
	editor_contrib.peek_view_widget_style(p, {
		zone_styles             = {frame_color = frame, arrow_color = frame},
		header_background_color = color(theme, editor_contrib.PEEK_VIEW_TITLE_BACKGROUND),
		primary_heading_color   = color(theme, editor_contrib.PEEK_VIEW_TITLE_FOREGROUND),
		secondary_heading_color = color(theme, editor_contrib.PEEK_VIEW_TITLE_INFO_FOREGROUND),
	})
}

@(private = "file")
fill_head :: proc(peek: ^editor_contrib.Peek_View_Widget, container: ^dom.Element) {
	editor_contrib.peek_view_widget_fill_head_base(peek, container)
	p := cast(^Quick_Peek)peek
	LABELS := [Peek_Button]string{.Previous = "Show Previous Change", .Next = "Show Next Change", .Stage = "Stage Change", .Revert = "Revert Change..."}
	ICONS := [Peek_Button]string{.Previous = "arrow-up", .Next = "arrow-down", .Stage = "add", .Revert = "discard"}
	RUNS := [Peek_Button]proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
		.Previous = proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			press(cast(^Quick_Peek)data, .Previous)
			return nil
		},
		.Next = proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			press(cast(^Quick_Peek)data, .Next)
			return nil
		},
		.Stage = proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			press(cast(^Quick_Peek)data, .Stage)
			return nil
		},
		.Revert = proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
			press(cast(^Quick_Peek)data, .Revert)
			return nil
		},
	}
	actions: [Peek_Button]^base.Action
	for button in Peek_Button {
		class := base.theme_icon_as_class_name(base.Theme_Icon{id = ICONS[button]}, context.temp_allocator)
		a := base.action_create(fmt.tprintf("quickDiff.%v", button), LABELS[button], class, true, p, RUNS[button])
		base.store_add(&p.disposables, base.to_disposable(a, proc(data: rawptr) {base.action_destroy(cast(^base.Action)data)}))
		actions[button] = a
	}
	list := []^base.Action{actions[.Stage], actions[.Revert], actions[.Previous], actions[.Next]}
	base_ui.action_bar_push(p.action_bar, list, {label = false, icon = true}, 0)
}

@(private = "file")
press :: proc(p: ^Quick_Peek, button: Peek_Button) {
	q := p.owner
	if q == nil || p.index >= len(q.changes) do return
	switch button {
	case .Previous: quick_peek_show(q, (p.index + len(q.changes) - 1) %% len(q.changes))
	case .Next: quick_peek_show(q, (p.index + 1) %% len(q.changes))
	case .Stage: quick_diff_stage(q, {change_range(q.changes[p.index])})
	case .Revert: quick_diff_revert(q, {p.index})
	}
}

// For quick_diff_stage.
@(private)
change_range :: proc(c: Quick_Change) -> [2]int {
	if c.new_count == 0 do return {c.new_start + 1, c.new_start}
	return {c.new_start, c.new_start + c.new_count - 1}
}

@(private = "file")
fill :: proc(p: ^Quick_Peek, reveal: bool) {
	CONTEXT :: 3
	q := p.owner
	model := eb.code_editor_get_model(q.editor)
	if model == nil do return
	c := q.changes[p.index]
	last := ec.text_model_get_line_count(model)
	// First and last unchanged lines around the block, in the numbers of the document
	before_end := c.new_start - 1 if c.new_count > 0 else c.new_start
	before := min(CONTEXT, before_end)
	after_start := before_end + c.new_count + 1
	after := clamp(last - after_start + 1, 0, CONTEXT)
	old_end := c.old_start - 1 if c.old_count > 0 else c.old_start
	old_first, new_first := old_end - before + 1, before_end - before + 1
	old_size, new_size := before + c.old_count + after, before + c.new_count + after
	name, folder := split_path(q.path)

	patch := make([dynamic]u16, context.temp_allocator)
	add :: proc(patch: ^[dynamic]u16, text: string16) {append(patch, ..transmute([]u16)text)}
	head := fmt.tprintf("--- a/%s\n+++ b/%s\n@@ -%d,%d +%d,%d @@\n", name, name, max(old_first, 0) if old_size > 0 else 0, old_size, max(new_first, 0) if new_size > 0 else 0, new_size)
	add(&patch, base.string_to_utf16(head, context.temp_allocator))
	line :: proc(patch: ^[dynamic]u16, sign: u16, text: string16) {
		append(patch, sign)
		add(patch, text)
		append(patch, '\n')
	}
	for n in new_first ..= before_end do line(&patch, ' ', ec.text_model_get_line_content(model, clamp(n, 1, last)))
	if c.old_count > 0 {
		units := transmute([]u16)original_lines(q, c.old_start, c.old_count)
		if len(units) > 0 && units[len(units) - 1] == '\n' do units = units[:len(units) - 1]
		start := 0
		for unit, i in units do if unit == '\n' {
			line(&patch, '-', string16(units[start:i]))
			start = i + 1
		}
		line(&patch, '-', string16(units[start:]))
	}
	for n in c.new_start ..< c.new_start + c.new_count do line(&patch, '+', ec.text_model_get_line_content(model, clamp(n, 1, last)))
	for n in after_start ..< after_start + after do line(&patch, ' ', ec.text_model_get_line_content(model, clamp(n, 1, last)))

	diff, _ := diffs.process_file(string16(patch[:]))
	defer diffs.file_diff_release(diff)
	if diff != nil do diffs.file_diff_view_render(p.view, {file_diff = diff, container_wrapper = p.scroller, force_render = true})
	dom.set_scroll_top(p.scroller, 0)
	editor_contrib.peek_view_widget_set_title(p, name, folder)
	editor_contrib.peek_view_widget_set_meta_title(p, fmt.tprintf("%d of %d changes", p.index + 1, len(q.changes)))
	style(p)

	at := ec.Position{clamp(c.new_start + max(c.new_count - 1, 0), 1, last), 1}
	height := clamp(f64(before + c.old_count + c.new_count + after) + 4, 8, 24)
	if reveal {
		editor_contrib.zone_widget_show_position(p, at, height)
		eb.code_editor_reveal_line_in_center_if_outside_viewport(q.editor, at.line_number)
	} else do editor_contrib.zone_widget_update_position_and_height(p, at, height)
}
