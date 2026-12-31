// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/terminal/browser/{terminalGroup,terminalGroupService}.ts (MIT)
// The tabs of the panel. The panes of a tab are side by side, or stacked when the panel is at a side of the window.
package wb_terminal

import "core:math"
import "core:slice"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"
import tui "hc:terminal_ui"
import wb "hc:workbench"

@(private = "file")
MINIMUM_PANE :: 80.0

// An empty group at the given place, or at the end. Give it an instance at once.
@(private)
group_create :: proc(t: ^Terminals, index := -1) -> ^Group {
	g := wb.sh_new(Group)
	g.t = t
	g.instances.allocator, g.sizes.allocator = wb.sh_heap(), wb.sh_heap()
	g.element = wb.sh_element(t.w.doc, "terminal-group")
	dom.style_set(g.element, .Display, "none")
	g.vertical = panes_are_stacked(t)
	split_build(g)
	inject_at(&t.groups, index if index >= 0 && index <= len(t.groups) else len(t.groups), g)
	if t.panel != nil do panel_adopt_group(t.panel, g)
	return g
}

@(private = "file")
split_build :: proc(g: ^Group) {
	g.split = base_ui.split_view_create(g.element, {orientation = .Vertical if g.vertical else .Horizontal, separator_border = "var(--vscode-terminal-border, var(--vscode-surface-border, transparent))"})
	base.subscribe(&g.split.on_did_sash_reset, g, proc(data: rawptr, _: int) {base_ui.split_view_distribute_view_sizes((^Group)(data).split)})
}

@(private)
panes_are_stacked :: proc(t: ^Terminals) -> bool {
	if t.w.views == nil do return false
	view := wb.views_get_view(t.w, VIEW_ID)
	if view == nil || view.container == nil do return false
	if view.container.location != .Panel do return true
	position := platform.context_key_service_get_context_key_value(t.w.services.context_keys, "panelPosition").(string) or_else "bottom"
	return position == "left" || position == "right"
}

@(private = "file")
pane_view :: proc(i: ^Instance) -> base_ui.Split_View_View {
	return {
		data = i, element = i.element,
		get_minimum_size = proc(data: rawptr) -> f64 {return MINIMUM_PANE},
		get_maximum_size = proc(data: rawptr) -> f64 {return math.INF_F64},
		layout = proc(data: rawptr, size, offset: f64, layout_context: rawptr) {
			i := (^Instance)(data)
			if i.fixed_cols > 0 || i.fixed_rows > 0 do instance_layout_fixed(i)
		},
	}
}

// Puts an instance that is nowhere into the group.
@(private)
group_add :: proc(g: ^Group, i: ^Instance, index := -1) {
	at := index if index >= 0 && index <= len(g.instances) else len(g.instances)
	inject_at(&g.instances, at, i)
	i.group = g
	sizing: base_ui.Sizing = base_ui.Sizing_Distribute{}
	base_ui.split_view_add_view(g.split, pane_view(i), sizing, at)
	if g.active == nil do g.active = i
	instance_apply_theme(i)
	group_layout(g, g.width, g.height)
	groups_mark(g.t)
}

// Takes an instance out; the group goes with its last one. The instance stays alive.
@(private)
group_remove :: proc(g: ^Group, i: ^Instance) {
	index, ok := slice.linear_search(g.instances[:], i)
	if !ok do return
	t := g.t
	_ = base_ui.split_view_remove_view(g.split, index, base_ui.Sizing_Distribute{})
	ordered_remove(&g.instances, index)
	i.group = nil
	if g.active == i do g.active = g.instances[min(index, len(g.instances) - 1)] if len(g.instances) > 0 else nil
	if len(g.instances) == 0 {
		at, _ := slice.linear_search(t.groups[:], g)
		ordered_remove(&t.groups, at)
		if t.active_group == g {
			t.active_group = nil
			if len(t.groups) > 0 do group_activate(t.groups[min(at, len(t.groups) - 1)])
		}
		group_free(g)
	}
	groups_mark(t)
}

@(private)
group_free :: proc(g: ^Group) {
	base_ui.split_view_destroy(g.split)
	if g.element.parent != nil do dom.remove(g.element)
	wb.sh_release(&g.element)
	delete(g.instances)
	delete(g.sizes)
	free(g, wb.sh_heap())
}

@(private)
group_layout :: proc(g: ^Group, width, height: f64) {
	g.width, g.height = width, height
	if width <= 0 || height <= 0 do return
	if stacked := panes_are_stacked(g.t); stacked != g.vertical {
		g.vertical = stacked
		removed := base_ui.split_view_remove_all_views(g.split)
		delete(removed)
		base_ui.split_view_destroy(g.split)
		split_build(g)
		for i, index in g.instances do base_ui.split_view_add_view(g.split, pane_view(i), base_ui.Sizing_Distribute{}, index)
	}
	length := height if g.vertical else width
	base_ui.split_view_layout(g.split, length)
	if len(g.sizes) == len(g.instances) && len(g.sizes) > 1 {
		for share, index in g.sizes[:len(g.sizes) - 1] do base_ui.split_view_resize_view(g.split, index, share * length)
		clear(&g.sizes)
	}
}

// The share of each pane, for the next session.
@(private)
group_shares :: proc(g: ^Group, allocator := context.temp_allocator) -> []f64 {
	out := make([]f64, len(g.instances), allocator)
	total := 0.0
	for _, i in out {
		out[i] = base_ui.split_view_get_view_size(g.split, i)
		total += out[i]
	}
	if len(g.sizes) == len(out) do for share, i in g.sizes do out[i] = share
	else do for &share in out do share = share / total if total > 0 else 1 / f64(len(out))
	return out
}

@(private)
group_resize_pane :: proc(g: ^Group, direction: enum {Left, Right, Up, Down}) {
	along := direction == .Up || direction == .Down
	if along != g.vertical {
		// Across the panes: the whole panel grows, which takes the space from the editors
		if along do wb.run_command_by_id(g.t.w, A + "decreaseViewHeight" if direction == .Up else A + "increaseViewHeight")
		else {
			position := platform.context_key_service_get_context_key_value(g.t.w.services.context_keys, "panelPosition").(string) or_else "right"
			grows := (direction == .Left) != (position == "left")
			wb.run_command_by_id(g.t.w, A + "decreaseViewWidth" if grows else A + "increaseViewWidth")
		}
		return
	}
	index, ok := slice.linear_search(g.instances[:], g.active)
	if !ok || len(g.instances) < 2 do return
	font := g.t.settings.font
	step := f64(font.size * font.line_height) * (2 if along else 4)
	grow := direction == .Right || direction == .Down
	// The border after the pane moves; for the last pane the one before it
	if index == len(g.instances) - 1 do index -= 1
	base_ui.split_view_resize_view(g.split, index, base_ui.split_view_get_view_size(g.split, index) + (step if grow else -step))
}

@(private)
group_index :: proc(g: ^Group) -> int {
	index, ok := slice.linear_search(g.t.groups[:], g)
	return index if ok else -1
}

// Shows the group in the panel, without the focus.
@(private)
group_activate :: proc(g: ^Group) {
	t := g.t
	if t.active_group == g do return
	t.active_group = g
	if g.active != nil && (t.active == nil || t.active.editor == nil || !t.active.view.focused) do t.active = g.active
	groups_mark(t)
	if t.panel != nil do panel_show_group(t.panel)
	context_keys_update(t)
	fire_change(t)
}

// Marks the pane that has or would get the focus.
@(private)
groups_mark :: proc(t: ^Terminals) {
	for g in t.groups do for i in g.instances {
		i.is_active_pane = i == g.active
		dom.toggle_class(i.element, "active", i.is_active_pane)
		dom.toggle_class(i.element, "split-pane", len(g.instances) > 1)
	}
}

// The user works in this terminal now.
@(private)
set_active :: proc(i: ^Instance) {
	t := i.t
	changed := t.active != i
	t.active = i
	if i.editor != nil do t.last_editor = i
	if i.group != nil {
		changed ||= i.group.active != i
		i.group.active = i
		if t.active_group != i.group do group_activate(i.group)
	}
	if !changed do return
	groups_mark(t)
	context_keys_update(t)
	fire_change(t)
}

@(private)
focus_pane :: proc(t: ^Terminals, delta: int) {
	g := t.active_group
	if g == nil || len(g.instances) < 2 do return
	index, _ := slice.linear_search(g.instances[:], g.active)
	next := (index + delta + len(g.instances)) % len(g.instances)
	set_active(g.instances[next])
	tui.view_focus(g.instances[next].view)
}

@(private)
focus_group :: proc(t: ^Terminals, delta: int) {
	if len(t.groups) == 0 do return
	index := group_index(t.active_group) if t.active_group != nil else 0
	g := t.groups[(index + delta + len(t.groups)) % len(t.groups)]
	group_activate(g)
	instance_show(g.active, true)
}

@(private)
split_move :: proc(g: ^Group, from, to: int) {base_ui.split_view_move_view(g.split, from, to)}

@(private)
dom_remove :: proc(i: ^Instance) {dom.remove(i.element)}
