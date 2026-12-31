// Ported from vscode/src/vs/editor/contrib/folding/browser/{foldingModel.ts,hiddenRangeModel.ts,foldingDecorations.ts} (MIT)
package editor_contrib

import "core:slice"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import "hc:regex"

EDITOR_FOLD_BACKGROUND :: "editor.foldBackground"
EDITOR_FOLD_PLACEHOLDER_FOREGROUND :: "editor.foldPlaceholderForeground"

FOLDING_EXPANDED_ICON :: base.Theme_Icon{id = "folding-expanded"}
FOLDING_COLLAPSED_ICON :: base.Theme_Icon{id = "folding-collapsed"}
FOLDING_MANUAL_COLLAPSED_ICON :: base.Theme_Icon{id = "folding-manual-collapsed"}
FOLDING_MANUAL_EXPANDED_ICON :: base.Theme_Icon{id = "folding-manual-expanded"}

// ---------------------------------------------------------------------------------------------------------------------
// Decorations

Folding_Decoration_Provider :: struct {
	editor:                  ^eb.Code_Editor,
	show_folding_controls:   ec.Show_Folding_Controls,
	show_folding_highlights: bool,
}

@(private = "file")
Decoration_Kind :: enum u8 {
	Collapsed,
	Collapsed_Highlighted,
	Manually_Collapsed,
	Manually_Collapsed_Highlighted,
	No_Controls_Collapsed,
	No_Controls_Collapsed_Highlighted,
	Expanded,
	Expanded_Auto_Hide,
	Manually_Expanded,
	Manually_Expanded_Auto_Hide,
	No_Controls_Expanded,
	Hidden,
}

@(private = "file")
decorations: [Decoration_Kind]^ec.Model_Decoration_Options

@(private)
folding_decorations_register :: proc() {
	transparent := platform.color_value_transparent(platform.EDITOR_SELECTION_BACKGROUND, 0.3)
	platform.register_color(EDITOR_FOLD_BACKGROUND, platform.Color_Defaults{.Light = transparent, .Dark = transparent, .High_Contrast_Dark = nil, .High_Contrast_Light = nil}, "Background color behind folded ranges. The color must not be opaque so as not to hide underlying decorations.", true)
	platform.register_color(EDITOR_FOLD_PLACEHOLDER_FOREGROUND, platform.Color_Defaults{.Light = "#808080", .Dark = "#808080", .High_Contrast_Dark = nil, .High_Contrast_Light = nil}, "Color of the collapsed text after the first line of a folded range.")

	expanded_icon := platform.register_icon(FOLDING_EXPANDED_ICON.id, base.CODICON_CHEVRON_DOWN, "Icon for expanded ranges in the editor glyph margin.")
	collapsed_icon := platform.register_icon(FOLDING_COLLAPSED_ICON.id, base.CODICON_CHEVRON_RIGHT, "Icon for collapsed ranges in the editor glyph margin.")
	manual_collapsed_icon := platform.register_icon(FOLDING_MANUAL_COLLAPSED_ICON.id, collapsed_icon, "Icon for manually collapsed ranges in the editor glyph margin.")
	manual_expanded_icon := platform.register_icon(FOLDING_MANUAL_EXPANDED_ICON.id, expanded_icon, "Icon for manually expanded ranges in the editor glyph margin.")

	COLLAPSED :: "Click to expand the range."
	EXPANDED :: "Click to collapse the range."
	expanded_class := base.theme_icon_as_class_name(expanded_icon, context.temp_allocator)
	collapsed_class := base.theme_icon_as_class_name(collapsed_icon, context.temp_allocator)
	manual_collapsed_class := base.theme_icon_as_class_name(manual_collapsed_icon, context.temp_allocator)
	manual_expanded_class := base.theme_icon_as_class_name(manual_expanded_icon, context.temp_allocator)
	ALWAYS :: "alwaysShowFoldIcons "

	minimap := ec.Model_Decoration_Minimap_Options{color = platform.theme_color_from_id(EDITOR_FOLD_BACKGROUND), position = .Inline}
	collapsed :: proc(description, icon_class: string, minimap: ^ec.Model_Decoration_Minimap_Options) -> ^ec.Model_Decoration_Options {
		return ec.model_decoration_options_register({
			description = description,
			stickiness = .Always_Grows_When_Typing_At_Edges,
			after_content_class_name = "inline-folded",
			class_name = "folded-background" if minimap != nil else "",
			minimap = minimap,
			is_whole_line = true,
			lines_decorations_tooltip = COLLAPSED,
			first_line_decoration_class_name = icon_class,
		})
	}
	expanded :: proc(description, icon_class: string, stickiness: ec.Tracked_Range_Stickiness, tooltip := EXPANDED) -> ^ec.Model_Decoration_Options {
		return ec.model_decoration_options_register({
			description = description,
			stickiness = stickiness,
			is_whole_line = true,
			first_line_decoration_class_name = icon_class,
			lines_decorations_tooltip = tooltip,
		})
	}
	join :: proc(a, b: string) -> string {return strings.concatenate({a, b}, context.temp_allocator)}
	decorations = {
		.Collapsed = collapsed("folding-collapsed-visual-decoration", collapsed_class, nil),
		.Collapsed_Highlighted = collapsed("folding-collapsed-highlighted-visual-decoration", collapsed_class, &minimap),
		.Manually_Collapsed = collapsed("folding-manually-collapsed-visual-decoration", manual_collapsed_class, nil),
		.Manually_Collapsed_Highlighted = collapsed("folding-manually-collapsed-highlighted-visual-decoration", manual_collapsed_class, &minimap),
		.No_Controls_Collapsed = collapsed("folding-no-controls-range-decoration", "", nil),
		.No_Controls_Collapsed_Highlighted = collapsed("folding-no-controls-range-decoration", "", &minimap),
		.Expanded = expanded("folding-expanded-visual-decoration", join(ALWAYS, expanded_class), .Never_Grows_When_Typing_At_Edges),
		.Expanded_Auto_Hide = expanded("folding-expanded-auto-hide-visual-decoration", expanded_class, .Never_Grows_When_Typing_At_Edges),
		.Manually_Expanded = expanded("folding-manually-expanded-visual-decoration", join(ALWAYS, manual_expanded_class), .Always_Grows_When_Typing_At_Edges),
		.Manually_Expanded_Auto_Hide = expanded("folding-manually-expanded-auto-hide-visual-decoration", manual_expanded_class, .Always_Grows_When_Typing_At_Edges),
		.No_Controls_Expanded = expanded("folding-no-controls-range-decoration", "", .Always_Grows_When_Typing_At_Edges, ""),
		.Hidden = ec.model_decoration_options_register({description = "folding-hidden-range-decoration", stickiness = .Never_Grows_When_Typing_At_Edges}),
	}
}

folding_decoration_provider_get_option :: proc(p: ^Folding_Decoration_Provider, is_collapsed, is_hidden, is_manual: bool) -> ^ec.Model_Decoration_Options {
	highlights := p.show_folding_highlights
	switch {
	case is_hidden: return decorations[.Hidden] // is inside another collapsed region
	case p.show_folding_controls == .Never:
		if !is_collapsed do return decorations[.No_Controls_Expanded]
		return decorations[.No_Controls_Collapsed_Highlighted if highlights else .No_Controls_Collapsed]
	case is_collapsed:
		if is_manual do return decorations[.Manually_Collapsed_Highlighted if highlights else .Manually_Collapsed]
		return decorations[.Collapsed_Highlighted if highlights else .Collapsed]
	case p.show_folding_controls == .Mouseover: return decorations[.Manually_Expanded_Auto_Hide if is_manual else .Expanded_Auto_Hide]
	}
	return decorations[.Manually_Expanded if is_manual else .Expanded]
}

// ---------------------------------------------------------------------------------------------------------------------
// Model

Folding_Model_Change_Event :: struct {
	model:                  ^Folding_Model,
	collapse_state_changed: []Folding_Region, // borrowed; nil when the ranges are new
}

Folding_Model :: struct {
	text_model:            ^ec.Text_Model,
	decoration_provider:   ^Folding_Decoration_Provider, // borrowed
	regions:               ^Folding_Regions, // owned, never nil
	editor_decoration_ids: []string, // by region; the slice is owned
	model_generation:      int, // of the editor
	on_did_change:         base.Emitter(Folding_Model_Change_Event),
}

// Whether the editor still shows the model. When it does not, the decorations are gone too.
folding_model_is_attached :: proc(m: ^Folding_Model) -> bool {return m.model_generation == m.decoration_provider.editor.model_generation}

folding_model_create :: proc(text_model: ^ec.Text_Model, decoration_provider: ^Folding_Decoration_Provider) -> ^Folding_Model {
	m := new(Folding_Model, editing_heap())
	m.text_model, m.decoration_provider = text_model, decoration_provider
	m.model_generation = decoration_provider.editor.model_generation
	m.regions = folding_regions_create(0)
	return m
}

folding_model_destroy :: proc(m: ^Folding_Model) {
	if m == nil do return
	if folding_model_is_attached(m) do eb.code_editor_remove_decorations(m.decoration_provider.editor, m.editor_decoration_ids)
	base.emitter_destroy(&m.on_did_change)
	delete(m.editor_decoration_ids)
	folding_regions_destroy(m.regions)
	free(m, editing_heap())
}

folding_model_toggle_collapse_state :: proc(m: ^Folding_Model, toggled_regions: []Folding_Region) {
	if len(toggled_regions) == 0 || !folding_model_is_attached(m) do return
	Toggle :: struct {
		m:                     ^Folding_Model,
		regions:               []Folding_Region,
		k:                     int, // index from [0 ... regions.length]
		dirty_region_end_line: int, // end of the range where decorations need to be updated
		last_hidden_line:      int, // the end of the last hidden lines
	}
	update_decorations_until :: proc(t: ^Toggle, accessor: ^ec.Model_Decorations_Change_Accessor, index: int) {
		r := t.m.regions
		for ; t.k < index; t.k += 1 {
			end_line_number, is_collapsed := folding_regions_get_end_line_number(r, t.k), folding_regions_is_collapsed(r, t.k)
			if end_line_number <= t.dirty_region_end_line {
				option := folding_decoration_provider_get_option(t.m.decoration_provider, is_collapsed, end_line_number <= t.last_hidden_line, folding_regions_get_source(r, t.k) != .Provider)
				accessor.change_decoration_options(accessor.data, t.m.editor_decoration_ids[t.k], option)
			}
			if is_collapsed && end_line_number > t.last_hidden_line do t.last_hidden_line = end_line_number
		}
	}
	t := Toggle{m, slice.clone(toggled_regions, context.temp_allocator), 0, -1, -1}
	slice.stable_sort_by(t.regions, proc(a, b: Folding_Region) -> bool {return a.region_index < b.region_index})
	eb.code_editor_change_decorations(m.decoration_provider.editor, &t, proc(data: rawptr, accessor: ^ec.Model_Decorations_Change_Accessor) {
		t := cast(^Toggle)data
		r := t.m.regions
		processed := -1
		for region in t.regions {
			index := region.region_index
			if index == processed || index >= len(t.m.editor_decoration_ids) do continue
			processed = index
			update_decorations_until(t, accessor, index) // update all decorations up to current index using the old dirty_region_end_line
			folding_regions_set_collapsed(r, index, !folding_regions_is_collapsed(r, index))
			t.dirty_region_end_line = max(t.dirty_region_end_line, folding_regions_get_end_line_number(r, index))
		}
		update_decorations_until(t, accessor, folding_regions_length(r))
	})
	base.fire(&m.on_did_change, Folding_Model_Change_Event{m, t.regions})
}

folding_model_remove_manual_ranges :: proc(m: ^Folding_Model, ranges: []ec.Range) {
	r := m.regions
	remove := make([]bool, folding_regions_length(r), context.temp_allocator)
	remove_all := false
	for range in ranges do if ec.range_is_empty(range) {
		index := folding_regions_find_range(r, range.start_line_number)
		for index != -1 && folding_regions_get_source(r, index) == .Provider do index = folding_regions_get_parent_index(r, index)
		if index == -1 do remove_all = true
		else do remove[index] = true
	}
	intersects_selection :: proc(ranges: []ec.Range, fold_range: Fold_Range) -> bool {
		for range in ranges do if !ec.range_is_empty(range) && !(range.start_line_number > fold_range.end_line_number || fold_range.start_line_number > range.end_line_number) do return true
		return false
	}
	new_folding_ranges := make([dynamic]Fold_Range, context.temp_allocator)
	for i in 0 ..< folding_regions_length(r) {
		fold_range := folding_regions_to_fold_range(r, i)
		if fold_range.source == .Provider || (!remove_all && !remove[i] && !intersects_selection(ranges, fold_range)) do append(&new_folding_ranges, fold_range)
	}
	folding_model_update_post(m, folding_regions_from_fold_ranges(new_folding_ranges[:]))
}

// Takes over `new_regions`. `selected_lines`: see folding_selected_lines.
folding_model_update :: proc(m: ^Folding_Model, new_regions: ^Folding_Regions, selected_lines: []int = nil) {
	folded_or_manual_ranges := current_folded_or_manual_ranges(m, selected_lines)
	new_ranges := folding_regions_sanitize_and_merge(folding_regions_to_fold_ranges(new_regions), folded_or_manual_ranges, ec.text_model_get_line_count(m.text_model), selected_lines)
	folding_regions_destroy(new_regions)
	folding_model_update_post(m, folding_regions_from_fold_ranges(new_ranges))
}

// Takes over `new_regions`.
folding_model_update_post :: proc(m: ^Folding_Model, new_regions: ^Folding_Regions) {
	Update :: struct {
		m:           ^Folding_Model,
		decorations: []ec.Model_Delta_Decoration,
	}
	update := Update{m, make([]ec.Model_Delta_Decoration, folding_regions_length(new_regions), editing_heap())}
	defer delete(update.decorations, editing_heap())
	last_hidden_line := -1
	for &decoration, index in update.decorations {
		start_line_number := folding_regions_get_start_line_number(new_regions, index)
		end_line_number := folding_regions_get_end_line_number(new_regions, index)
		is_collapsed := folding_regions_is_collapsed(new_regions, index)
		is_manual := folding_regions_get_source(new_regions, index) != .Provider
		decoration = {
			range = {start_line_number, ec.text_model_get_line_max_column(m.text_model, start_line_number), end_line_number, ec.text_model_get_line_max_column(m.text_model, end_line_number) + 1},
			options = folding_decoration_provider_get_option(m.decoration_provider, is_collapsed, end_line_number <= last_hidden_line, is_manual),
		}
		if is_collapsed && end_line_number > last_hidden_line do last_hidden_line = end_line_number
	}
	eb.code_editor_change_decorations(m.decoration_provider.editor, &update, proc(data: rawptr, accessor: ^ec.Model_Decorations_Change_Accessor) {
		update := cast(^Update)data
		old := update.m.editor_decoration_ids
		update.m.editor_decoration_ids = accessor.delta_decorations(accessor.data, old, update.decorations)
		delete(old)
	})
	folding_regions_destroy(m.regions)
	m.regions = new_regions
	base.fire(&m.on_did_change, Folding_Model_Change_Event{model = m})
}

// In temporary memory.
@(private = "file")
current_folded_or_manual_ranges :: proc(m: ^Folding_Model, selected_lines: []int = nil) -> []Fold_Range {
	folded_ranges := make([dynamic]Fold_Range, context.temp_allocator)
	for i in 0 ..< min(folding_regions_length(m.regions), len(m.editor_decoration_ids)) {
		is_collapsed, source := folding_regions_is_collapsed(m.regions, i), folding_regions_get_source(m.regions, i)
		if !is_collapsed && source == .Provider do continue
		range, ok := ec.text_model_get_decoration_range(m.text_model, m.editor_decoration_ids[i])
		if !ok do continue
		// uncollapse is the range is blocked
		if is_collapsed && folding_selection_starts_inside(selected_lines, range.start_line_number + 1, range.end_line_number) do is_collapsed = false
		append(&folded_ranges, Fold_Range{range.start_line_number, range.end_line_number, folding_regions_get_type(m.regions, i), is_collapsed, source})
	}
	return folded_ranges[:]
}

// Collapse state memento, for persistence only. nil: there is nothing to remember.
folding_model_get_memento :: proc(m: ^Folding_Model, allocator := context.allocator) -> base.Js_Value {
	result: ^base.Js_Array
	max_line_number := ec.text_model_get_line_count(m.text_model)
	for range in current_folded_or_manual_ranges(m) {
		if range.start_line_number >= range.end_line_number || range.start_line_number < 1 || range.end_line_number > max_line_number do continue
		if result == nil do result = base.js_array_create(allocator)
		entry := base.js_object_create(allocator)
		base.js_object_set(entry, "startLineNumber", f64(range.start_line_number))
		base.js_object_set(entry, "endLineNumber", f64(range.end_line_number))
		base.js_object_set(entry, "isCollapsed", range.is_collapsed)
		base.js_object_set(entry, "source", f64(range.source))
		base.js_object_set(entry, "checksum", f64(lines_checksum(m, range.start_line_number + 1, range.end_line_number)))
		append(&result.items, entry)
	}
	if result == nil do return nil
	return result
}

// Apply persisted state, for persistence only
folding_model_apply_memento :: proc(m: ^Folding_Model, state: base.Js_Value) {
	entries, is_array := state.(^base.Js_Array)
	if !is_array do return
	ranges_to_restore := make([dynamic]Fold_Range, context.temp_allocator)
	max_line_number := ec.text_model_get_line_count(m.text_model)
	for entry in entries.items {
		start, has_start := editing_args_number(entry, "startLineNumber").?
		end, has_end := editing_args_number(entry, "endLineNumber").?
		if !has_start || !has_end || start >= end || start < 1 || end > max_line_number do continue
		checksum := editing_args_number(entry, "checksum").? or_else 0
		if checksum != 0 && checksum != lines_checksum(m, start + 1, end) do continue
		source := editing_args_number(entry, "source").? or_else 0
		append(&ranges_to_restore, Fold_Range {
			start_line_number = start,
			end_line_number   = end,
			is_collapsed      = editing_args_bool(entry, "isCollapsed").? or_else true,
			source            = Fold_Source(source) if source >= 0 && source <= int(max(Fold_Source)) else .Provider,
		})
	}
	new_ranges := folding_regions_sanitize_and_merge(folding_regions_to_fold_ranges(m.regions), ranges_to_restore[:], max_line_number)
	folding_model_update_post(m, folding_regions_from_fold_ranges(new_ranges))
}

@(private = "file")
lines_checksum :: proc(m: ^Folding_Model, line_number_1, line_number_2: int) -> int {
	text := editing_concat(ec.text_model_get_line_content(m.text_model, line_number_1), ec.text_model_get_line_content(m.text_model, line_number_2))
	return int(base.string_hash(text, 0) % 1000000) // 6 digits is plenty
}

// All of these return regions in temporary memory.

// `level` counts from 1, the innermost.
folding_model_get_all_regions_at_line :: proc(m: ^Folding_Model, line_number: int, data: rawptr = nil, filter: proc(data: rawptr, r: Folding_Region, level: int) -> bool = nil) -> []Folding_Region {
	result := make([dynamic]Folding_Region, context.temp_allocator)
	level := 1
	for index := folding_regions_find_range(m.regions, line_number); index >= 0; level += 1 {
		current := folding_regions_to_region(m.regions, index)
		if filter == nil || filter(data, current, level) do append(&result, current)
		index = current.parent_index
	}
	return result[:]
}

folding_model_get_region_at_line :: proc(m: ^Folding_Model, line_number: int) -> (region: Folding_Region, ok: bool) #optional_ok {
	index := folding_regions_find_range(m.regions, line_number)
	if index < 0 do return
	return folding_regions_to_region(m.regions, index), true
}

// nil: in the document. `level` counts from 1, the outermost.
folding_model_get_regions_inside :: proc(m: ^Folding_Model, region: Maybe(Folding_Region), data: rawptr = nil, filter: proc(data: rawptr, r: Folding_Region, level: int) -> bool = nil) -> []Folding_Region {
	result := make([dynamic]Folding_Region, context.temp_allocator)
	index, end_line_number := 0, max(int)
	if r, ok := region.?; ok do index, end_line_number = r.region_index + 1, r.end_line_number
	level_stack := make([dynamic]Folding_Region, context.temp_allocator)
	for i in index ..< folding_regions_length(m.regions) {
		current := folding_regions_to_region(m.regions, i)
		if current.start_line_number >= end_line_number do break
		for len(level_stack) > 0 && !folding_region_contained_by(current, level_stack[len(level_stack) - 1]) do pop(&level_stack)
		append(&level_stack, current)
		if filter == nil || filter(data, current, len(level_stack)) do append(&result, current)
	}
	return result[:]
}

// ---------------------------------------------------------------------------------------------------------------------
// Operations on the model

FOLDING_ALL_LEVELS :: max(int)

@(private = "file")
Level_Filter :: struct {
	do_collapse:   bool,
	levels:        int,
	blocked_lines: []int,
	regions:       []Folding_Region,
}

@(private = "file")
below_levels :: proc(data: rawptr, r: Folding_Region, level: int) -> bool {
	f := cast(^Level_Filter)data
	return r.is_collapsed != f.do_collapse && level < f.levels
}

// Collapse or expand the regions at the given locations, and `levels - 1` levels inside of them.
folding_toggle_collapse_state :: proc(m: ^Folding_Model, levels: int, line_numbers: []int) {
	to_toggle := make([dynamic]Folding_Region, context.temp_allocator)
	for line_number in line_numbers {
		region := folding_model_get_region_at_line(m, line_number) or_continue
		append(&to_toggle, region)
		filter := Level_Filter{do_collapse = !region.is_collapsed, levels = levels}
		if levels > 1 do append(&to_toggle, ..folding_model_get_regions_inside(m, region, &filter, below_levels))
	}
	folding_model_toggle_collapse_state(m, to_toggle[:])
}

// Collapse or expand the regions at the given locations including all children. Without locations: all regions.
folding_set_collapse_state_levels_down :: proc(m: ^Folding_Model, do_collapse: bool, levels := FOLDING_ALL_LEVELS, line_numbers: []int = nil) {
	to_toggle := make([dynamic]Folding_Region, context.temp_allocator)
	filter := Level_Filter{do_collapse = do_collapse, levels = levels}
	for line_number in line_numbers {
		region := folding_model_get_region_at_line(m, line_number) or_continue
		if region.is_collapsed != do_collapse do append(&to_toggle, region)
		if levels > 1 do append(&to_toggle, ..folding_model_get_regions_inside(m, region, &filter, below_levels))
	}
	if len(line_numbers) == 0 do append(&to_toggle, ..folding_model_get_regions_inside(m, nil, &filter, below_levels))
	folding_model_toggle_collapse_state(m, to_toggle[:])
}

// Collapse or expand the regions at the given locations including all parents.
folding_set_collapse_state_levels_up :: proc(m: ^Folding_Model, do_collapse: bool, levels: int, line_numbers: []int) {
	to_toggle := make([dynamic]Folding_Region, context.temp_allocator)
	filter := Level_Filter{do_collapse = do_collapse, levels = levels}
	for line_number in line_numbers {
		append(&to_toggle, ..folding_model_get_all_regions_at_line(m, line_number, &filter, proc(data: rawptr, r: Folding_Region, level: int) -> bool {
			f := cast(^Level_Filter)data
			return r.is_collapsed != f.do_collapse && level <= f.levels
		}))
	}
	folding_model_toggle_collapse_state(m, to_toggle[:])
}

// Collapse or expand a region at the given locations. If the inner most region is already collapsed/expanded, uses the first
// parent instead.
folding_set_collapse_state_up :: proc(m: ^Folding_Model, do_collapse: bool, line_numbers: []int) {
	to_toggle := make([dynamic]Folding_Region, context.temp_allocator)
	filter := Level_Filter{do_collapse = do_collapse}
	for line_number in line_numbers {
		regions := folding_model_get_all_regions_at_line(m, line_number, &filter, proc(data: rawptr, r: Folding_Region, _: int) -> bool {
			return r.is_collapsed != (cast(^Level_Filter)data).do_collapse
		})
		if len(regions) > 0 do append(&to_toggle, regions[0])
	}
	folding_model_toggle_collapse_state(m, to_toggle[:])
}

// Folds or unfolds all regions that have a given level, except if they contain one of the blocked lines.
folding_set_collapse_state_at_level :: proc(m: ^Folding_Model, fold_level: int, do_collapse: bool, blocked_line_numbers: []int) {
	filter := Level_Filter{do_collapse = do_collapse, levels = fold_level, blocked_lines = blocked_line_numbers}
	folding_model_toggle_collapse_state(m, folding_model_get_regions_inside(m, nil, &filter, proc(data: rawptr, r: Folding_Region, level: int) -> bool {
		f := cast(^Level_Filter)data
		if level != f.levels || r.is_collapsed == f.do_collapse do return false
		for line in f.blocked_lines do if folding_region_contains_line(r, line) do return false
		return true
	}))
}

// Folds or unfolds all regions, except if they contain or are contained by a region of one of the blocked lines.
folding_set_collapse_state_for_rest :: proc(m: ^Folding_Model, do_collapse: bool, blocked_line_numbers: []int) {
	filtered_regions := make([dynamic]Folding_Region, context.temp_allocator)
	for line_number in blocked_line_numbers do if region, ok := folding_model_get_region_at_line(m, line_number); ok do append(&filtered_regions, region)
	filter := Level_Filter{do_collapse = do_collapse, regions = filtered_regions[:]}
	folding_model_toggle_collapse_state(m, folding_model_get_regions_inside(m, nil, &filter, proc(data: rawptr, r: Folding_Region, _: int) -> bool {
		f := cast(^Level_Filter)data
		for region in f.regions do if folding_region_contained_by(region, r) || folding_region_contained_by(r, region) do return false
		return r.is_collapsed != f.do_collapse
	}))
}

// Folds all regions for which the lines start with a given regex
folding_set_collapse_state_for_matching_lines :: proc(m: ^Folding_Model, program: ^regex.Program, do_collapse: bool) {
	if program == nil do return
	to_toggle := make([dynamic]Folding_Region, context.temp_allocator)
	matcher: regex.Matcher
	regex.matcher_init(&matcher)
	defer regex.matcher_destroy(&matcher)
	for i := folding_regions_length(m.regions) - 1; i >= 0; i -= 1 {
		if do_collapse == folding_regions_is_collapsed(m.regions, i) do continue
		line := ec.text_model_get_line_content(m.text_model, folding_regions_get_start_line_number(m.regions, i))
		if regex.test(&matcher, program, {units = transmute([]u16)line}) do append(&to_toggle, folding_regions_to_region(m.regions, i))
	}
	folding_model_toggle_collapse_state(m, to_toggle[:])
}

// Folds all regions of the given type
folding_set_collapse_state_for_type :: proc(m: ^Folding_Model, type: string, do_collapse: bool) {
	to_toggle := make([dynamic]Folding_Region, context.temp_allocator)
	for i := folding_regions_length(m.regions) - 1; i >= 0; i -= 1 {
		if do_collapse != folding_regions_is_collapsed(m.regions, i) && type == folding_regions_get_type(m.regions, i) do append(&to_toggle, folding_regions_to_region(m.regions, i))
	}
	folding_model_toggle_collapse_state(m, to_toggle[:])
}

// Get line to go to for parent fold of current line
folding_get_parent_fold_line :: proc(line_number: int, m: ^Folding_Model) -> Maybe(int) {
	region, found := folding_model_get_region_at_line(m, line_number)
	if !found do return nil
	// If current line is not the start of the current fold, go to top line of current fold. If not, go to parent fold
	if line_number != region.start_line_number do return region.start_line_number
	if region.parent_index == -1 do return nil
	return folding_regions_get_start_line_number(m.regions, region.parent_index)
}

// Get line to go to for previous fold at the same level of current line
folding_get_previous_fold_line :: proc(line_number: int, m: ^Folding_Model) -> Maybe(int) {
	r := m.regions
	region, found := folding_model_get_region_at_line(m, line_number)
	// If on the folding range start line, go to previous sibling.
	if found && region.start_line_number == line_number {
		// Find min line number to stay within parent.
		min_line_number := folding_regions_get_start_line_number(r, region.parent_index) if region.parent_index != -1 else 0
		// Find fold at same level.
		for i := region.region_index - 1; i >= 0; i -= 1 {
			start := folding_regions_get_start_line_number(r, i)
			if start <= min_line_number do return nil // Keep at same level.
			if folding_regions_get_parent_index(r, i) == region.parent_index do return start
		}
		return nil
	}
	// Go to last fold that's before the current line.
	for i := folding_regions_length(r) - 1; i >= 0; i -= 1 {
		if start := folding_regions_get_start_line_number(r, i); start < line_number do return start
	}
	return nil
}

// Get line to go to for next fold at the same level of current line. Unlike upstream it does not read past the last region.
folding_get_next_fold_line :: proc(line_number: int, m: ^Folding_Model) -> Maybe(int) {
	r := m.regions
	count := folding_regions_length(r)
	region, found := folding_model_get_region_at_line(m, line_number)
	// If on the folding range start line, go to next sibling.
	if found && region.start_line_number == line_number {
		// Find max line number to stay within parent.
		max_line_number := folding_regions_get_end_line_number(r, region.parent_index if region.parent_index != -1 else count - 1)
		// Find fold at same level.
		for i in region.region_index + 1 ..< count {
			start := folding_regions_get_start_line_number(r, i)
			if start >= max_line_number do return nil // Keep at same level.
			if folding_regions_get_parent_index(r, i) == region.parent_index do return start
		}
		return nil
	}
	// Go to first fold that's after the current line.
	for i in 0 ..< count do if start := folding_regions_get_start_line_number(r, i); start > line_number do return start
	return nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Hidden ranges

Hidden_Range_Model :: struct {
	folding_model:    ^Folding_Model,
	hidden_ranges:    [dynamic]ec.Range,
	listener:         base.Disposable,
	on_did_change:    base.Emitter([]ec.Range), // borrowed
	has_line_changes: bool,
}

hidden_range_model_create :: proc(model: ^Folding_Model) -> ^Hidden_Range_Model {
	h := new(Hidden_Range_Model, editing_heap())
	h.folding_model = model
	h.hidden_ranges.allocator = editing_heap()
	h.listener = base.subscribe(&model.on_did_change, h, proc(data: rawptr, _: Folding_Model_Change_Event) {update_hidden_ranges(cast(^Hidden_Range_Model)data)})
	if folding_regions_length(model.regions) > 0 do update_hidden_ranges(h)
	return h
}

// Fires on_did_change without ranges if there were some. Call it before folding_model_destroy.
hidden_range_model_destroy :: proc(h: ^Hidden_Range_Model) {
	if h == nil do return
	if len(h.hidden_ranges) > 0 {
		clear(&h.hidden_ranges)
		base.fire(&h.on_did_change, h.hidden_ranges[:])
	}
	base.dispose(&h.listener)
	base.emitter_destroy(&h.on_did_change)
	delete(h.hidden_ranges)
	free(h, editing_heap())
}

hidden_range_model_notify_change_model_content :: proc(h: ^Hidden_Range_Model, e: ^ec.Model_Content_Changed_Event) {
	if len(h.hidden_ranges) == 0 || h.has_line_changes do return
	for change in e.changes {
		if change.range.end_line_number != change.range.start_line_number {
			h.has_line_changes = true
			return
		}
		if count, _, _, _ := ec.count_eol(change.text); count != 0 {
			h.has_line_changes = true
			return
		}
	}
}

@(private = "file")
update_hidden_ranges :: proc(h: ^Hidden_Range_Model) {
	new_hidden_areas := make([dynamic]ec.Range, context.temp_allocator)
	last_collapsed_start, last_collapsed_end := max(int), -1
	r := h.folding_model.regions
	for i in 0 ..< folding_regions_length(r) {
		if !folding_regions_is_collapsed(r, i) do continue
		start_line_number := folding_regions_get_start_line_number(r, i) + 1 // the first line is not hidden
		end_line_number := folding_regions_get_end_line_number(r, i)
		// ignore ranges contained in collapsed regions
		if last_collapsed_start <= start_line_number && end_line_number <= last_collapsed_end do continue
		append(&new_hidden_areas, ec.Range{start_line_number, 1, end_line_number, 1})
		last_collapsed_start, last_collapsed_end = start_line_number, end_line_number
	}
	if !h.has_line_changes && slice.equal(new_hidden_areas[:], h.hidden_ranges[:]) do return
	clear(&h.hidden_ranges)
	append(&h.hidden_ranges, ..new_hidden_areas[:])
	h.has_line_changes = false
	base.fire(&h.on_did_change, h.hidden_ranges[:])
}

hidden_range_model_has_ranges :: proc(h: ^Hidden_Range_Model) -> bool {return len(h.hidden_ranges) > 0}

@(private = "file")
find_hidden_range :: proc(h: ^Hidden_Range_Model, line: int) -> (range: ec.Range, ok: bool) {
	line := line
	i := base.find_first_idx_monotonous_or_arr_len(h.hidden_ranges[:], &line, proc(data: rawptr, r: ec.Range) -> bool {return (cast(^int)data)^ < r.start_line_number}) - 1
	if i < 0 || h.hidden_ranges[i].end_line_number < line do return
	return h.hidden_ranges[i], true
}

hidden_range_model_is_hidden :: proc(h: ^Hidden_Range_Model, line: int) -> bool {
	_, hidden := find_hidden_range(h, line)
	return hidden
}

// Changes `selections` in place.
hidden_range_model_adjust_selections :: proc(h: ^Hidden_Range_Model, selections: []ec.Selection) -> (has_changes: bool) {
	model := h.folding_model.text_model
	for &selection in selections {
		if range, hidden := find_hidden_range(h, selection.start_line_number); hidden && range.start_line_number > 1 {
			line := range.start_line_number - 1
			selection = ec.selection_set_start_position(selection, line, ec.text_model_get_line_max_column(model, line))
			has_changes = true
		}
		if range, hidden := find_hidden_range(h, selection.end_line_number); hidden && range.start_line_number > 1 {
			line := range.start_line_number - 1
			selection = ec.selection_set_end_position(selection, line, ec.text_model_get_line_max_column(model, line))
			has_changes = true
		}
	}
	return
}

// ---------------------------------------------------------------------------------------------------------------------

@(init, private = "file")
register_css :: proc "contextless" () {ui.register_widget_css("editor-contrib-folding", CSS)}

@(private = "file")
CSS :: `
.monaco-editor .margin-view-overlays .codicon-folding-manual-collapsed,
.monaco-editor .margin-view-overlays .codicon-folding-manual-expanded,
.monaco-editor .margin-view-overlays .codicon-folding-expanded,
.monaco-editor .margin-view-overlays .codicon-folding-collapsed {
	cursor: pointer;
	opacity: 0;
	transition: opacity 0.5s;
	display: flex;
	align-items: center;
	justify-content: center;
	font-size: 140%;
	margin-left: 2px;
	/* Only the chevron (see ::after) takes clicks, so that clicks next to it place the cursor */
	pointer-events: none;
}

/* The chevrons are at most 10/16 of the icon wide */
.monaco-editor .margin-view-overlays .codicon-folding-manual-collapsed::after,
.monaco-editor .margin-view-overlays .codicon-folding-manual-expanded::after,
.monaco-editor .margin-view-overlays .codicon-folding-expanded::after,
.monaco-editor .margin-view-overlays .codicon-folding-collapsed::after {
	content: '';
	position: absolute;
	inset: 0;
	width: 0.625em;
	margin: 0 auto;
	pointer-events: auto;
}

.monaco-reduce-motion .monaco-editor .margin-view-overlays .codicon-folding-manual-collapsed,
.monaco-reduce-motion .monaco-editor .margin-view-overlays .codicon-folding-manual-expanded,
.monaco-reduce-motion .monaco-editor .margin-view-overlays .codicon-folding-expanded,
.monaco-reduce-motion .monaco-editor .margin-view-overlays .codicon-folding-collapsed {
	transition: initial;
}

.monaco-editor .margin-view-overlays:hover .codicon,
.monaco-editor .margin-view-overlays .codicon.codicon-folding-collapsed,
.monaco-editor .margin-view-overlays .codicon.codicon-folding-manual-collapsed,
.monaco-editor .margin-view-overlays .codicon.alwaysShowFoldIcons {
	opacity: 1;
}

.monaco-editor .inline-folded:after {
	color: var(--vscode-editor-foldPlaceholderForeground);
	margin: 0.1em 0.2em 0 0.2em;
	content: "\22EF"; /* ellipses unicode character */
	display: inline;
	line-height: 1em;
	cursor: pointer;
}

.monaco-editor .folded-background {
	background-color: var(--vscode-editor-foldBackground);
}

.monaco-editor .cldr.codicon.codicon-folding-expanded,
.monaco-editor .cldr.codicon.codicon-folding-collapsed,
.monaco-editor .cldr.codicon.codicon-folding-manual-expanded,
.monaco-editor .cldr.codicon.codicon-folding-manual-collapsed {
	color: var(--vscode-editorGutter-foldingControlForeground) !important;
}
`
