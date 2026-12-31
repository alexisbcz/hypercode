// Ported from vscode/src/vs/base/browser/ui/splitview/{splitview.ts,splitview.css} (MIT)
package base_ui

import "core:math"
import "core:slice"
import "hc:base"
import "hc:dom"

SPLIT_VIEW_CSS :: `
.monaco-split-view2 {
	position: relative;
	width: 100%;
	height: 100%;
}

.monaco-split-view2 > .sash-container {
	position: absolute;
	width: 100%;
	height: 100%;
	pointer-events: none;
}

.monaco-split-view2 > .sash-container > .monaco-sash {
	pointer-events: initial;
}

.monaco-split-view2 > .monaco-scrollable-element {
	width: 100%;
	height: 100%;
}

.monaco-split-view2 > .monaco-scrollable-element > .split-view-container {
	width: 100%;
	height: 100%;
	white-space: nowrap;
	position: relative;
}

.monaco-split-view2 > .monaco-scrollable-element > .split-view-container > .split-view-view {
	white-space: initial;
	position: absolute;
}

.monaco-split-view2 > .monaco-scrollable-element > .split-view-container > .split-view-view:not(.visible) {
	display: none;
}

.monaco-split-view2.vertical > .monaco-scrollable-element > .split-view-container > .split-view-view {
	width: 100%;
}

.monaco-split-view2.horizontal > .monaco-scrollable-element > .split-view-container > .split-view-view {
	height: 100%;
}

.monaco-split-view2.separator-border > .monaco-scrollable-element > .split-view-container > :where(.split-view-view.visible ~ .split-view-view.visible)::before {
	content: ' ';
	position: absolute;
	top: 0;
	left: 0;
	z-index: 5;
	pointer-events: none;
	background-color: var(--separator-border);
}

.monaco-split-view2.separator-border.horizontal > .monaco-scrollable-element > .split-view-container > :where(.split-view-view.visible ~ .split-view-view.visible)::before {
	height: 100%;
	width: 1px;
}

.monaco-split-view2.separator-border.vertical > .monaco-scrollable-element > .split-view-container > :where(.split-view-view.visible ~ .split-view-view.visible)::before {
	height: 1px;
	width: 100%;
}
`

@(init, private = "file")
register :: proc "contextless" () {register_widget_css("splitview", SPLIT_VIEW_CSS)}

// The order in which views give and take space when the container is resized: High first.
Layout_Priority :: enum u8 {
	Normal,
	Low,
	High,
}

// IView. A plain value; `data` and `element` stay owned by the user and must live until the view is removed.
Split_View_View :: struct {
	data:                    rawptr,
	element:                 ^dom.Element,
	get_minimum_size:        proc(data: rawptr) -> f64,
	get_maximum_size:        proc(data: rawptr) -> f64, // may be infinite
	get_priority:            proc(data: rawptr) -> Layout_Priority, // optional
	no_proportional_layout:  bool, // keeps its size when the container is resized (proportionalLayout: false)
	path_independent_layout: bool, // its layout depends only on the final size, so intermediate layouts can be skipped
	snap:                    bool, // hides when dragged smaller than half of its minimum size
	on_did_change:           ^base.Emitter(Maybe(f64)), // optional: the size limits changed; the value is the wanted size
	layout:                  proc(data: rawptr, size, offset: f64, layout_context: rawptr),
	set_visible:             proc(data: rawptr, visible: bool), // optional
}

Split_View_Descriptor_View :: struct {
	view:   Split_View_View,
	size:   f64, // when hidden: the size to come back with
	hidden: bool,
}

Split_View_Descriptor :: struct {
	size:  f64, // of the container
	views: []Split_View_Descriptor_View,
}

Split_View_Options :: struct {
	orientation:                    Orientation, // Vertical: views are stacked
	separator_border:               string, // CSS color; "" = none
	inverse_alt_behavior:           bool, // resizes symmetrically unless Alt is down
	no_proportional_layout:         bool,
	descriptor:                     Maybe(Split_View_Descriptor), // views to start with
	scrollbar_visibility:           base.Scrollbar_Visibility, // zero = Auto
	sash_data:                      rawptr,
	get_sash_orthogonal_size:       proc(data: rawptr, sash: ^Sash) -> f64, // optional: the length of the sashes
}

// The size of a new view, or how a removed view gives its space back.
Sizing_Distribute :: struct {} // all views get the same size
Sizing_Split :: struct {index: int} // half of that view
Sizing_Auto :: struct {index: int} // Distribute if the views have about the same size, otherwise Split
Sizing_Invisible :: struct {cached_visible_size: f64}
Sizing :: union {
	f64,
	Sizing_Distribute,
	Sizing_Split,
	Sizing_Auto,
	Sizing_Invisible,
}

@(private = "file")
View_Item :: struct {
	split_view:          ^Split_View,
	container:           ^dom.Element,
	view:                Split_View_View,
	size:                f64, // write with set_size
	cached_visible_size: Maybe(f64), // set while hidden
	squeezed_from_size:  Maybe(f64), // the size before a small container took space away
	on_did_change:       base.Disposable,
}

@(private = "file")
Sash_Item :: struct {
	split_view:  ^Split_View,
	sash:        ^Sash,
	disposables: base.Disposable_Store,
}

@(private = "file")
Snap_State :: struct {
	index:       int,
	limit_delta: f64,
	size:        f64,
}

@(private = "file")
Drag_State :: struct {
	index:                   int,
	start, current:          f64,
	sizes:                   []f64, // owned
	min_delta, max_delta:    f64,
	alt:                     bool,
	snap_before, snap_after: Maybe(Snap_State),
	key_down, key_up:        base.Disposable,
}

// Views next to each other or stacked, with sashes between them. On the heap.
Split_View :: struct {
	orientation:                Orientation,
	el:                         ^dom.Element, // retained
	sash_container:             ^dom.Element,
	view_container:             ^dom.Element,
	scrollable:                 base.Scrollable,
	scrollable_element:         ^Scrollable_Element, // on_scroll is onDidScroll
	size:                       f64,
	layout_context:             rawptr,
	content_size:               f64,
	proportions:                [dynamic]Maybe(f64),
	has_proportions:            bool,
	view_items:                 [dynamic]^View_Item,
	sash_items:                 [dynamic]^Sash_Item,
	drag:                       Drag_State,
	is_dragging:                bool,
	busy:                       bool,
	inverse_alt_behavior:       bool,
	proportional_layout:        bool,
	sash_data:                  rawptr,
	get_sash_orthogonal_size:   proc(data: rawptr, sash: ^Sash) -> f64,
	orthogonal_start_sash:      ^Sash, // set these with the procedures below
	orthogonal_end_sash:        ^Sash,
	start_snapping_enabled:     bool,
	end_snapping_enabled:       bool,
	disposables:                base.Disposable_Store,
	on_did_sash_change:         base.Emitter(int), // index of the sash, at the end of a drag
	on_did_sash_reset:          base.Emitter(int), // double click
}

// ---- view items ----

@(private = "file")
is_visible :: proc(i: ^View_Item) -> bool {return i.cached_visible_size == nil}
@(private = "file")
view_min :: proc(i: ^View_Item) -> f64 {return i.view.get_minimum_size(i.view.data)}
@(private = "file")
view_max :: proc(i: ^View_Item) -> f64 {return i.view.get_maximum_size(i.view.data)}
@(private = "file")
min_size :: proc(i: ^View_Item) -> f64 {return view_min(i) if is_visible(i) else 0}
@(private = "file")
max_size :: proc(i: ^View_Item) -> f64 {return view_max(i) if is_visible(i) else 0}
@(private = "file")
priority :: proc(i: ^View_Item) -> Layout_Priority {return i.view.get_priority(i.view.data) if i.view.get_priority != nil else .Normal}
@(private = "file")
clamp_size :: proc(i: ^View_Item, size: f64) -> f64 {return min(max(size, min_size(i)), max_size(i))}

@(private = "file")
set_size :: proc(i: ^View_Item, size: f64) {
	// Any change of the size is a new size to keep; split_view_layout remembers what it squeezed after resizing the views
	if size != i.size do i.squeezed_from_size = nil
	i.size = size
}

@(private = "file")
set_item_visible :: proc(i: ^View_Item, visible: bool, size: Maybe(f64) = nil) {
	if visible == is_visible(i) do return
	i.squeezed_from_size = nil
	if visible {
		set_size(i, min(max(i.cached_visible_size.?, view_min(i)), view_max(i)))
		i.cached_visible_size = nil
	} else {
		i.cached_visible_size = size.? or_else i.size
		set_size(i, 0)
	}
	dom.toggle_class(i.container, "visible", visible)
	if i.view.set_visible != nil do i.view.set_visible(i.view.data, visible)
}

// Detaches the element of the view, which its user keeps.
@(private = "file")
item_destroy :: proc(i: ^View_Item) {
	base.dispose(&i.on_did_change)
	if i.view.element.parent == i.container do dom.remove(i.view.element)
	dom.destroy(i.container)
	free(i, ui_heap())
}

@(private = "file")
sash_item_destroy :: proc(i: ^Sash_Item) {
	base.store_destroy(&i.disposables)
	sash_destroy(i.sash)
	free(i, ui_heap())
}

// ---- index lists, in the temp allocator ----

@(private = "file")
Indexes :: [dynamic]int

// From `from` to `to` (not included), up or down.
@(private = "file")
index_range :: proc(from, to: int) -> Indexes {
	r := make(Indexes, 0, abs(to - from), context.temp_allocator)
	step := 1 if to > from else -1
	for i := from; i != to; i += step do append(&r, i)
	return r
}

@(private = "file")
with_priority :: proc(s: ^Split_View, indexes: []int, wanted: Layout_Priority) -> Indexes {
	r := make(Indexes, context.temp_allocator)
	for i in indexes do if priority(s.view_items[i]) == wanted do append(&r, i)
	return r
}

@(private = "file")
push_to_start :: proc(indexes: ^Indexes, value: int) {
	if i, found := slice.linear_search(indexes[:], value); found {
		ordered_remove(indexes, i)
		inject_at(indexes, 0, value)
	}
}
@(private = "file")
push_to_end :: proc(indexes: ^Indexes, value: int) {
	if i, found := slice.linear_search(indexes[:], value); found {
		ordered_remove(indexes, i)
		append(indexes, value)
	}
}

@(private = "file")
item_sizes :: proc(s: ^Split_View, allocator := context.temp_allocator) -> []f64 {
	r := make([]f64, len(s.view_items), allocator)
	for item, i in s.view_items do r[i] = item.size
	return r
}

@(private = "file")
sum_of_sizes :: proc(s: ^Split_View) -> (sum: f64) {
	for item in s.view_items do sum += item.size
	return
}

// ---- lifecycle ----

split_view_create :: proc(container: ^dom.Element, options := Split_View_Options{}) -> ^Split_View {
	context.allocator = ui_heap()
	doc := container.doc
	s := new(Split_View)
	s.proportions.allocator, s.view_items.allocator, s.sash_items.allocator, s.disposables.items.allocator = ui_heap(), ui_heap(), ui_heap(), ui_heap()
	s.orientation = options.orientation
	s.inverse_alt_behavior = options.inverse_alt_behavior
	s.proportional_layout = !options.no_proportional_layout
	s.sash_data, s.get_sash_orthogonal_size = options.sash_data, options.get_sash_orthogonal_size
	s.start_snapping_enabled, s.end_snapping_enabled = true, true

	vertical := s.orientation == .Vertical
	s.el = dom.node_retain(append_emmet(container, ".monaco-split-view2.vertical" if vertical else ".monaco-split-view2.horizontal"))
	s.sash_container = append_emmet(s.el, ".sash-container")
	s.view_container = emmet(doc, ".split-view-container")
	base.scrollable_init(&s.scrollable, {
		force_integer_values             = true,
		smooth_scroll_duration           = 125,
		data                             = doc,
		schedule_at_next_animation_frame = scrollable_frame_scheduler,
	})
	s.scrollable_element = smooth_scrollable_element_create(s.view_container, {
		vertical   = options.scrollbar_visibility if vertical else .Hidden,
		horizontal = .Hidden if vertical else options.scrollbar_visibility,
	}, &s.scrollable)

	// https://github.com/microsoft/vscode/issues/157737
	base.store_add(&s.disposables, dom.add_listener(s.view_container, .Scroll, s, proc(data: rawptr, _: ^dom.Event) {
		self := cast(^Split_View)data
		position := scrollable_element_get_scroll_position(self.scrollable_element)
		left, top := dom.scroll_left(self.view_container), dom.scroll_top(self.view_container)
		update: base.New_Scroll_Position
		if abs(left - position.scroll_left) > 1 do update.scroll_left = left
		if abs(top - position.scroll_top) > 1 do update.scroll_top = top
		if update != {} do scrollable_element_set_scroll_position(self.scrollable_element, update)
	}))
	base.store_add(&s.disposables, base.subscribe(&s.scrollable_element.on_scroll, s, proc(data: rawptr, e: base.Scroll_Event) {
		self := cast(^Split_View)data
		if e.scroll_top_changed do dom.set_scroll_top(self.view_container, e.scroll_top)
		if e.scroll_left_changed do dom.set_scroll_left(self.view_container, e.scroll_left)
	}))
	dom.append_child(s.el, s.scrollable_element.dom_node)
	split_view_style(s, options.separator_border)

	// We have an existing set of view, add them now
	if d, ok := options.descriptor.?; ok {
		s.size = d.size
		for v, i in d.views {
			sizing: Sizing = v.size
			if v.hidden do sizing = Sizing_Invisible{v.size}
			split_view_add_view(s, v.view, sizing, i, true)
		}
		// Initialize content size and proportions for first layout
		s.content_size = sum_of_sizes(s)
		save_proportions(s)
	}
	return s
}

// The elements of the views are detached, not destroyed.
split_view_destroy :: proc(s: ^Split_View) {
	end_sash_drag(s)
	for item in s.sash_items do sash_item_destroy(item)
	for item in s.view_items do item_destroy(item)
	delete(s.sash_items)
	delete(s.view_items)
	delete(s.proportions)
	base.store_destroy(&s.disposables)
	base.emitter_destroy(&s.on_did_sash_change)
	base.emitter_destroy(&s.on_did_sash_reset)
	scrollable_element_destroy(s.scrollable_element)
	base.scrollable_destroy(&s.scrollable)
	ui_release_node(cast(^^dom.Node)&s.el)
	free(s, ui_heap())
}

// `separator_border` is a CSS color; "" or a transparent color removes the lines.
split_view_style :: proc(s: ^Split_View, separator_border: string) {
	has_border := separator_border != "" && separator_border != "transparent"
	dom.toggle_class(s.el, "separator-border", has_border)
	dom.style_set_property(s.el, "--separator-border", separator_border if has_border else "")
}

split_view_length :: proc(s: ^Split_View) -> int {return len(s.view_items)}
split_view_minimum_size :: proc(s: ^Split_View) -> (sum: f64) {
	for item in s.view_items do sum += min_size(item)
	return
}
split_view_maximum_size :: proc(s: ^Split_View) -> (sum: f64) {
	if len(s.view_items) == 0 do return math.INF_F64
	for item in s.view_items do sum += max_size(item)
	return
}
split_view_sash :: proc(s: ^Split_View, index: int) -> ^Sash {return s.sash_items[index].sash}

// Borrowed: unset them before those sashes are destroyed.
split_view_set_orthogonal_start_sash :: proc(s: ^Split_View, sash: ^Sash) {
	for item in s.sash_items do sash_set_orthogonal_start_sash(item.sash, sash)
	s.orthogonal_start_sash = sash
}
split_view_set_orthogonal_end_sash :: proc(s: ^Split_View, sash: ^Sash) {
	for item in s.sash_items do sash_set_orthogonal_end_sash(item.sash, sash)
	s.orthogonal_end_sash = sash
}
// Whether a hidden first (last) view can be dragged out of the edge.
split_view_set_start_snapping_enabled :: proc(s: ^Split_View, enabled: bool) {
	if s.start_snapping_enabled == enabled do return
	s.start_snapping_enabled = enabled
	update_sash_enablement(s)
}
split_view_set_end_snapping_enabled :: proc(s: ^Split_View, enabled: bool) {
	if s.end_snapping_enabled == enabled do return
	s.end_snapping_enabled = enabled
	update_sash_enablement(s)
}

// ---- views ----

@(private = "file")
begin :: proc(s: ^Split_View) {
	assert(!s.busy, "Cant modify splitview")
	s.busy = true
}

@(private = "file")
check_index :: proc(s: ^Split_View, index: int) {assert(index >= 0 && index < len(s.view_items), "Index out of bounds")}

@(private = "file")
resolve_auto :: proc(s: ^Split_View, sizing: Sizing) -> Sizing {
	auto, ok := sizing.(Sizing_Auto)
	if !ok do return sizing
	if are_views_distributed(s) do return Sizing_Distribute{}
	return Sizing_Split{auto.index}
}

// `index` nil: at the end. `sizing` nil: the minimum size.
split_view_add_view :: proc(s: ^Split_View, view: Split_View_View, sizing: Sizing, index: Maybe(int) = nil, skip_layout := false) {
	begin(s)
	defer s.busy = false
	end_sash_drag(s)
	at := index.? or_else len(s.view_items)

	item := new(View_Item, ui_heap())
	item.split_view, item.view = s, view
	item.container = emmet(s.el.doc, ".split-view-view")
	dom.insert_before(s.view_container, item.container, nil if at == len(s.view_items) else s.view_items[at].container)
	if view.on_did_change != nil do item.on_did_change = base.subscribe(view.on_did_change, item, proc(data: rawptr, size: Maybe(f64)) {
		self := cast(^View_Item)data
		on_view_change(self.split_view, self, size)
	})

	resolved := resolve_auto(s, sizing)
	switch v in resolved {
	case f64: item.size = v
	case Sizing_Split: item.size = split_view_get_view_size(s, v.index) / 2
	case Sizing_Invisible: item.cached_visible_size = v.cached_visible_size
	case Sizing_Distribute, Sizing_Auto: item.size = view.get_minimum_size(view.data)
	case: item.size = view.get_minimum_size(view.data)
	}
	if is_visible(item) do dom.add_class(item.container, "visible")
	inject_at(&s.view_items, at, item)
	if len(s.view_items) > 1 do inject_at(&s.sash_items, max(at - 1, 0), create_sash(s))
	dom.append_child(item.container, view.element)

	if skip_layout do return
	high: []int
	if split, ok := resolved.(Sizing_Split); ok {
		one := make([]int, 1, context.temp_allocator)
		one[0] = split.index
		high = one
	}
	_, distribute := resolved.(Sizing_Distribute)
	relayout(s, {at}, high, distribute)
	if distribute do split_view_distribute_view_sizes(s)
}

@(private = "file")
create_sash :: proc(s: ^Split_View) -> ^Sash_Item {
	context.allocator = ui_heap()
	item := new(Sash_Item)
	item.split_view = s
	item.disposables.items.allocator = ui_heap()
	item.sash = sash_create(s.sash_container, {
		data = item,
		get_position = proc(data: rawptr, sash: ^Sash) -> f64 {
			self := (cast(^Sash_Item)data).split_view
			position := 0.0
			for i, index in self.sash_items {
				position += self.view_items[index].size
				if i.sash == sash do return position
			}
			return 0
		},
		get_length = nil if s.get_sash_orthogonal_size == nil else proc(data: rawptr, sash: ^Sash) -> f64 {
			self := (cast(^Sash_Item)data).split_view
			return self.get_sash_orthogonal_size(self.sash_data, sash)
		},
	}, {
		orientation           = .Horizontal if s.orientation == .Vertical else .Vertical,
		orthogonal_start_sash = s.orthogonal_start_sash,
		orthogonal_end_sash   = s.orthogonal_end_sash,
	})
	add :: proc(i: ^Sash_Item, d: base.Disposable) {base.store_add(&i.disposables, d)}
	add(item, base.subscribe(&item.sash.on_did_start, item, proc(data: rawptr, e: Sash_Event) {
		i := cast(^Sash_Item)data
		on_sash_start(i.split_view, sash_index(i), e.start_y if i.split_view.orientation == .Vertical else e.start_x, e.alt_key)
	}))
	add(item, base.subscribe(&item.sash.on_did_change, item, proc(data: rawptr, e: Sash_Event) {
		i := cast(^Sash_Item)data
		on_sash_change(i.split_view, e.current_y if i.split_view.orientation == .Vertical else e.current_x)
	}))
	add(item, base.subscribe(&item.sash.on_did_end, item, proc(data: rawptr, _: struct{}) {
		i := cast(^Sash_Item)data
		s := i.split_view
		if !s.is_dragging do return
		index := sash_index(i)
		// Upstream ends the drag after the event; here the listener may change the views.
		end_sash_drag(s)
		save_proportions(s)
		base.fire(&s.on_did_sash_change, index)
	}))
	add(item, base.subscribe(&item.sash.on_did_reset, item, proc(data: rawptr, _: struct{}) {
		i := cast(^Sash_Item)data
		s := i.split_view
		index := sash_index(i)
		up, down := index_range(index, -1), index_range(index + 1, len(s.view_items))
		if before := find_first_snap_index(s, up[:]); before >= 0 && !is_visible(s.view_items[before]) do return
		if after := find_first_snap_index(s, down[:]); after >= 0 && !is_visible(s.view_items[after]) do return
		base.fire(&s.on_did_sash_reset, index)
	}))
	return item
}

@(private = "file")
sash_index :: proc(item: ^Sash_Item) -> int {
	index, found := slice.linear_search(item.split_view.sash_items[:], item)
	return index if found else -1
}

// Returns the view; its element is detached. `sizing` nil: the last views take the space.
split_view_remove_view :: proc(s: ^Split_View, index: int, sizing: Sizing = nil) -> Split_View_View {
	check_index(s, index)
	begin(s)
	defer s.busy = false
	end_sash_drag(s)
	resolved := resolve_auto(s, sizing)
	reference: ^View_Item // in case of `split` sizing
	if split, ok := resolved.(Sizing_Split); ok do reference = s.view_items[split.index]
	item := s.view_items[index]
	ordered_remove(&s.view_items, index)
	if reference != nil && reference != item do set_size(reference, reference.size + item.size)
	if len(s.view_items) >= 1 {
		at := max(index - 1, 0)
		sash_item := s.sash_items[at]
		ordered_remove(&s.sash_items, at)
		sash_item_destroy(sash_item)
	}
	_, distribute := resolved.(Sizing_Distribute)
	relayout(s, nil, nil, distribute)
	if distribute do split_view_distribute_view_sizes(s)
	view := item.view
	item_destroy(item)
	return view
}

// The views in the temp allocator; their elements are detached.
split_view_remove_all_views :: proc(s: ^Split_View) -> []Split_View_View {
	begin(s)
	defer s.busy = false
	end_sash_drag(s)
	views := make([]Split_View_View, len(s.view_items), context.temp_allocator)
	for item, i in s.view_items {
		views[i] = item.view
		item_destroy(item)
	}
	for item in s.sash_items do sash_item_destroy(item)
	clear(&s.view_items)
	clear(&s.sash_items)
	relayout(s)
	return views
}

split_view_move_view :: proc(s: ^Split_View, from, to: int) {
	sizing: Sizing = split_view_get_view_size(s, from)
	if size, hidden := split_view_get_view_cached_visible_size(s, from).?; hidden do sizing = Sizing_Invisible{size}
	view := split_view_remove_view(s, from)
	split_view_add_view(s, view, sizing, to)
}

split_view_swap_views :: proc(s: ^Split_View, from, to: int) {
	low, high := min(from, to), max(from, to)
	low_size, high_size := split_view_get_view_size(s, low), split_view_get_view_size(s, high)
	high_view := split_view_remove_view(s, high)
	low_view := split_view_remove_view(s, low)
	split_view_add_view(s, high_view, low_size, low)
	split_view_add_view(s, low_view, high_size, high)
}

split_view_is_view_visible :: proc(s: ^Split_View, index: int) -> bool {
	check_index(s, index)
	return is_visible(s.view_items[index])
}

split_view_set_view_visible :: proc(s: ^Split_View, index: int, visible: bool) {
	check_index(s, index)
	set_item_visible(s.view_items[index], visible)
	distribute_empty_space(s, index)
	layout_views(s)
	save_proportions(s)
}

// The size to come back with; nil for a visible view.
split_view_get_view_cached_visible_size :: proc(s: ^Split_View, index: int) -> Maybe(f64) {
	check_index(s, index)
	return s.view_items[index].cached_visible_size
}

// -1 for an index that does not exist.
split_view_get_view_size :: proc(s: ^Split_View, index: int) -> f64 {
	return s.view_items[index].size if index >= 0 && index < len(s.view_items) else -1
}

// ---- layout ----

// `size` is that of the container along the views. `layout_context` is passed to the views.
split_view_layout :: proc(s: ^Split_View, size: f64, layout_context: rawptr = nil) {
	previous_size := max(s.size, s.content_size)
	s.size, s.layout_context = size, layout_context
	previous_sizes := item_sizes(s)
	squeezed := make([]Maybe(f64), len(s.view_items), context.temp_allocator)
	for item, i in s.view_items do squeezed[i] = item.squeezed_from_size

	by_priority := !s.has_proportions
	if by_priority {
		indexes := index_range(0, len(s.view_items))
		low, high := with_priority(s, indexes[:], .Low), with_priority(s, indexes[:], .High)
		delta := size - previous_size
		if delta > 0 do delta = restore_squeezed_views(s, delta, low[:], squeezed)
		resize_views(s, len(s.view_items) - 1, delta, nil, low[:], high[:])
	} else {
		total, rest := 0.0, size
		for item, i in s.view_items {
			if p, ok := s.proportions[i].?; ok {
				total += p
			} else {
				// A view that keeps its size still keeps within its bounds, such as one restored at a size out of them
				set_size(item, clamp_size(item, item.size))
				rest -= item.size
			}
		}
		for item, i in s.view_items {
			if p, ok := s.proportions[i].?; ok && total > 0 do set_size(item, clamp_size(item, js_round(p * rest / total)))
		}
	}
	distribute_empty_space(s)
	if by_priority {
		for item, i in s.view_items {
			from := squeezed[i].? or_else previous_sizes[i]
			// A view can change its priority, such as the chat part filling the editor area
			item.squeezed_from_size = nil
			if priority(item) == .Low && item.size < from do item.squeezed_from_size = from
		}
	}
	layout_views(s)
}

@(private = "file")
js_round :: proc(x: f64) -> f64 {return math.floor(x + 0.5)}

// Growing gives low priority views back what shrinking took from them, before other views grow.
@(private = "file")
restore_squeezed_views :: proc(s: ^Split_View, delta: f64, low: []int, squeezed: []Maybe(f64)) -> f64 {
	rest := delta
	#reverse for index in low {
		if rest <= 0 do break
		item := s.view_items[index]
		from := squeezed[index].? or_continue
		size := max(item.size, min(item.size + rest, clamp_size(item, from)))
		rest -= size - item.size
		set_size(item, size)
	}
	return rest
}

@(private = "file")
save_proportions :: proc(s: ^Split_View) {
	if !s.proportional_layout || s.content_size <= 0 do return
	s.has_proportions = true
	clear(&s.proportions)
	for item in s.view_items {
		p: Maybe(f64)
		if !item.view.no_proportional_layout && is_visible(item) do p = item.size / s.content_size
		append(&s.proportions, p)
	}
}

// ---- sashes ----

@(private = "file")
set_items_enabled :: proc(s: ^Split_View, enabled: bool) {
	for item in s.view_items do dom.style_set(item.container, .Pointer_Events, "" if enabled else "none")
}

@(private = "file")
on_sash_start :: proc(s: ^Split_View, index: int, start: f64, alt: bool) {
	end_sash_drag(s)
	set_items_enabled(s, false)
	s.is_dragging = true
	s.drag = {index = index}
	// This way, we can press Alt while we resize a sash, macOS style!
	body := s.el.doc.body
	s.drag.key_down = dom.add_listener(body, .Key_Down, s, proc(data: rawptr, e: ^dom.Event) {
		self := cast(^Split_View)data
		reset_sash_drag_state(self, self.drag.current, e.alt_key)
	})
	s.drag.key_up = dom.add_listener(body, .Key_Up, s, proc(data: rawptr, _: ^dom.Event) {
		self := cast(^Split_View)data
		reset_sash_drag_state(self, self.drag.current, false)
	})
	reset_sash_drag_state(s, start, alt)
}

@(private = "file")
reset_sash_drag_state :: proc(s: ^Split_View, start: f64, alt_key: bool) {
	d := &s.drag
	delete(d.sizes, ui_heap())
	d.sizes = item_sizes(s, ui_heap())
	d.start, d.current = start, start
	d.min_delta, d.max_delta = -math.INF_F64, math.INF_F64
	d.snap_before, d.snap_after = nil, nil
	d.alt = alt_key != s.inverse_alt_behavior
	if d.alt {
		// When we're using the last sash with Alt, we're resizing
		// the view to the left/up, instead of right/down as usual
		// Thus, we must do the inverse of the usual
		if d.index == len(s.sash_items) - 1 {
			item := s.view_items[d.index]
			d.min_delta, d.max_delta = (min_size(item) - item.size) / 2, (max_size(item) - item.size) / 2
		} else {
			item := s.view_items[d.index + 1]
			d.min_delta, d.max_delta = (item.size - max_size(item)) / 2, (item.size - min_size(item)) / 2
		}
		return
	}
	up, down := index_range(d.index, -1), index_range(d.index + 1, len(s.view_items))
	min_up, max_up, max_down, min_down: f64
	for i in up {
		min_up += min_size(s.view_items[i]) - d.sizes[i]
		max_up += view_max(s.view_items[i]) - d.sizes[i]
	}
	for i in down {
		max_down += d.sizes[i] - min_size(s.view_items[i])
		min_down += d.sizes[i] - view_max(s.view_items[i])
	}
	if len(down) == 0 do max_down, min_down = math.INF_F64, -math.INF_F64
	min_delta, max_delta := max(min_up, min_down), min(max_down, max_up)
	if i := find_first_snap_index(s, up[:]); i >= 0 {
		item := s.view_items[i]
		half := math.floor(view_min(item) / 2)
		d.snap_before = Snap_State{i, min_delta - half if is_visible(item) else min_delta + half, item.size}
	}
	if i := find_first_snap_index(s, down[:]); i >= 0 {
		item := s.view_items[i]
		half := math.floor(view_min(item) / 2)
		d.snap_after = Snap_State{i, max_delta + half if is_visible(item) else max_delta - half, item.size}
	}
}

@(private = "file")
on_sash_change :: proc(s: ^Split_View, current: f64) {
	if !s.is_dragging do return
	d := &s.drag
	d.current = current
	new_delta := resize_views(s, d.index, current - d.start, d.sizes, nil, nil, d.min_delta, d.max_delta, d.snap_before, d.snap_after)
	if d.alt {
		is_last := d.index == len(s.sash_items) - 1
		new_sizes := item_sizes(s)
		item := s.view_items[d.index if is_last else d.index + 1]
		resize_views(
			s, d.index - 1 if is_last else d.index + 1, -new_delta, new_sizes, nil, nil,
			item.size - max_size(item), item.size - min_size(item),
		)
	}
	distribute_empty_space(s)
	layout_views(s)
}

@(private = "file")
end_sash_drag :: proc(s: ^Split_View) {
	if !s.is_dragging do return
	s.is_dragging = false
	base.dispose(&s.drag.key_down)
	base.dispose(&s.drag.key_up)
	delete(s.drag.sizes, ui_heap())
	s.drag = {}
	set_items_enabled(s, true)
}

// ---- resizing ----

// Low: those with low priority, and then `index`. High: those with high priority. Both without `index` itself.
@(private = "file")
priorities_around :: proc(s: ^Split_View, index: int) -> (low, high: []int) {
	others := index_range(0, len(s.view_items))
	ordered_remove(&others, index)
	low_indexes, high_indexes := with_priority(s, others[:], .Low), with_priority(s, others[:], .High)
	append(&low_indexes, index)
	return low_indexes[:], high_indexes[:]
}

@(private = "file")
on_view_change :: proc(s: ^Split_View, item: ^View_Item, wanted: Maybe(f64)) {
	index, found := slice.linear_search(s.view_items[:], item)
	if !found do return
	size := clamp_size(item, wanted.? or_else item.size)
	if s.inverse_alt_behavior && index > 0 {
		// In this case, we want the view to grow or shrink both sides equally
		// so we just resize the "left" side by half and let `resize` do the clamping magic
		resize_views(s, index - 1, math.floor((item.size - size) / 2))
		distribute_empty_space(s)
		layout_views(s)
	} else {
		set_size(item, size)
		// Absorb the change by layout priority, like split_view_resize_view does, so a neighbour with a size of its own is not
		// squeezed (see #334167)
		low, high := priorities_around(s, index)
		relayout(s, low, high)
	}
}

split_view_resize_view :: proc(s: ^Split_View, index: int, size: f64) {
	if index < 0 || index >= len(s.view_items) do return
	begin(s)
	defer s.busy = false
	low, high := priorities_around(s, index)
	item := s.view_items[index]
	set_size(item, min(max(js_round(size), min_size(item)), min(max_size(item), s.size)))
	relayout(s, low, high)
}

// Moves one sash, changing only the two views next to it.
split_view_resize_sash :: proc(s: ^Split_View, index: int, delta: f64) {
	if index < 0 || index >= len(s.view_items) - 1 || math.is_nan(delta) || math.is_inf(delta) do return
	begin(s)
	defer s.busy = false
	before, after := s.view_items[index], s.view_items[index + 1]
	min_delta := max(min_size(before) - before.size, after.size - max_size(after))
	max_delta := min(max_size(before) - before.size, after.size - min_size(after))
	resize_views(s, index, js_round(delta), nil, nil, nil, min_delta, max_delta)
	layout_views(s)
	save_proportions(s)
}

// Whether all other views have their minimum size.
split_view_is_view_expanded :: proc(s: ^Split_View, index: int) -> bool {
	if index < 0 || index >= len(s.view_items) do return false
	for item, i in s.view_items do if i != index && item.size > min_size(item) do return false
	return true
}

// Scrolls the view into the viewport.
split_view_reveal_view :: proc(s: ^Split_View, index: int) {
	if index < 0 || index >= len(s.view_items) || s.size <= 0 do return
	start := 0.0
	for item in s.view_items[:index] do start += item.size
	end := start + s.view_items[index].size
	position := scrollable_element_get_scroll_position(s.scrollable_element)
	old := position.scroll_top if s.orientation == .Vertical else position.scroll_left
	new_position := old
	if start < old || end - start > s.size do new_position = start
	else if end > old + s.size do new_position = end - s.size
	if new_position == old do return
	update: base.New_Scroll_Position
	if s.orientation == .Vertical do update.scroll_top = new_position
	else do update.scroll_left = new_position
	scrollable_element_set_scroll_position(s.scrollable_element, update)
}

// Gives all flexible views the same size, as far as their limits allow.
split_view_distribute_view_sizes :: proc(s: ^Split_View) {
	flexible := make([dynamic]^View_Item, context.temp_allocator)
	flexible_size := 0.0
	for item in s.view_items do if max_size(item) - min_size(item) > 0 {
		append(&flexible, item)
		flexible_size += item.size
	}
	if len(flexible) > 0 {
		size := math.floor(flexible_size / f64(len(flexible)))
		delta, constrained := flexible_size, false
		for item in flexible {
			set_size(item, clamp_size(item, size))
			delta -= item.size
			constrained |= item.size != size
		}
		// Leave rounding alone, but share the cost of a constraint among peers in resize priority order.
		if constrained do for wanted in ([3]Layout_Priority{.High, .Normal, .Low}) {
			if delta == 0 do break
			peers := make([dynamic]^View_Item, context.temp_allocator)
			for item in flexible do if priority(item) == wanted do append(&peers, item)
			delta = distribute_size_delta(peers[:], delta)
		}
	}
	indexes := index_range(0, len(s.view_items))
	low, high := with_priority(s, indexes[:], .Low), with_priority(s, indexes[:], .High)
	relayout(s, low[:], high[:])
}

@(private = "file")
distribute_size_delta :: proc(peers: []^View_Item, delta: f64) -> f64 {
	rest, items := delta, peers
	for rest != 0 {
		// Each pass pins at least one more view at the limit that prevents it from resizing.
		kept := make([dynamic]^View_Item, 0, len(items), context.temp_allocator)
		total := rest
		for item in items do if item.size > min_size(item) if rest < 0 else item.size < max_size(item) {
			append(&kept, item)
			total += item.size
		}
		items = kept[:]
		if len(items) == 0 do break
		size := math.floor(total / f64(len(items)))
		remainder := total - size * f64(len(items))
		rest = 0
		#reverse for item in items {
			extra := min(1, remainder)
			remainder -= extra
			share := size + extra
			set_size(item, clamp_size(item, share))
			rest += share - item.size
		}
	}
	return rest
}

@(private = "file")
relayout :: proc(s: ^Split_View, low: []int = nil, high: []int = nil, skip_layout := false) {
	resize_views(s, len(s.view_items) - 1, s.size - sum_of_sizes(s), nil, low, high)
	distribute_empty_space(s)
	// The caller lays the views out again, unless a view depends on this intermediate layout.
	skip := skip_layout
	if skip do for item in s.view_items do if !item.view.path_independent_layout do skip = false
	if skip do return
	layout_views(s)
	save_proportions(s)
}

// Moves the border after view `index` by `delta`, as far as the limits allow, and returns that distance. `sizes` nil: the current ones.
@(private = "file")
resize_views :: proc(
	s: ^Split_View,
	index: int,
	delta: f64,
	from_sizes: []f64 = nil,
	low: []int = nil,
	high: []int = nil,
	overload_min_delta: f64 = -math.INF_F64,
	overload_max_delta: f64 = math.INF_F64,
	snap_before: Maybe(Snap_State) = nil,
	snap_after: Maybe(Snap_State) = nil,
) -> f64 {
	if index < 0 || index >= len(s.view_items) do return 0
	sizes := from_sizes if from_sizes != nil else item_sizes(s)
	up, down := index_range(index, -1), index_range(index + 1, len(s.view_items))
	for i in high {
		push_to_start(&up, i)
		push_to_start(&down, i)
	}
	for i in low {
		push_to_end(&up, i)
		push_to_end(&down, i)
	}
	min_up, max_up, max_down, min_down: f64
	for i in up {
		min_up += min_size(s.view_items[i]) - sizes[i]
		max_up += max_size(s.view_items[i]) - sizes[i]
	}
	for i in down {
		max_down += sizes[i] - min_size(s.view_items[i])
		min_down += sizes[i] - max_size(s.view_items[i])
	}
	if len(down) == 0 do max_down, min_down = math.INF_F64, -math.INF_F64
	min_delta := max(min_up, min_down, overload_min_delta)
	max_delta := min(max_down, max_up, overload_max_delta)

	snapped := false
	if snap, ok := snap_before.?; ok {
		item := s.view_items[snap.index]
		visible := delta >= snap.limit_delta
		snapped = visible != is_visible(item)
		set_item_visible(item, visible, snap.size)
	}
	if snap, ok := snap_after.?; ok && !snapped {
		item := s.view_items[snap.index]
		visible := delta < snap.limit_delta
		snapped = visible != is_visible(item)
		set_item_visible(item, visible, snap.size)
	}
	if snapped do return resize_views(s, index, delta, sizes, low, high, overload_min_delta, overload_max_delta)

	d := min(max(delta, min_delta), max_delta)
	rest := d
	for i in up {
		size := clamp_size(s.view_items[i], sizes[i] + rest)
		rest -= size - sizes[i]
		set_size(s.view_items[i], size)
	}
	rest = d
	for i in down {
		size := clamp_size(s.view_items[i], sizes[i] - rest)
		rest += size - sizes[i]
		set_size(s.view_items[i], size)
	}
	return d
}

@(private = "file")
distribute_empty_space :: proc(s: ^Split_View, low_priority_index := -1) {
	empty := s.size - sum_of_sizes(s)
	indexes := index_range(len(s.view_items) - 1, -1)
	low, high := with_priority(s, indexes[:], .Low), with_priority(s, indexes[:], .High)
	for i in high do push_to_start(&indexes, i)
	for i in low do push_to_end(&indexes, i)
	if low_priority_index >= 0 do push_to_end(&indexes, low_priority_index)
	for i in indexes {
		if empty == 0 do break
		item := s.view_items[i]
		size := clamp_size(item, item.size + empty)
		empty -= size - item.size
		set_size(item, size)
	}
}

@(private = "file")
layout_views :: proc(s: ^Split_View) {
	s.content_size = sum_of_sizes(s)
	vertical := s.orientation == .Vertical
	offset := 0.0
	for item in slice.clone(s.view_items[:], context.temp_allocator) {
		dom.style_set_px(item.container, .Top if vertical else .Left, offset)
		dom.style_set_px(item.container, .Height if vertical else .Width, item.size)
		size := item.size
		item.view.layout(item.view.data, size, offset, s.layout_context)
		offset += size
	}
	for item in s.sash_items do sash_layout(item.sash)
	update_sash_enablement(s)
	dimensions := base.New_Scroll_Dimensions{height = s.size, scroll_height = s.content_size}
	if !vertical do dimensions = {width = s.size, scroll_width = s.content_size}
	scrollable_element_set_scroll_dimensions(s.scrollable_element, dimensions)
}

@(private = "file")
update_sash_enablement :: proc(s: ^Split_View) {
	n := len(s.view_items)
	// Whether some view up to (from) each index can shrink or grow
	collapses_down, expands_down := make([]bool, n, context.temp_allocator), make([]bool, n, context.temp_allocator)
	collapses_up, expands_up := make([]bool, n, context.temp_allocator), make([]bool, n, context.temp_allocator)
	collapses, expands := false, false
	for item, i in s.view_items {
		collapses |= item.size - min_size(item) > 0
		expands |= max_size(item) - item.size > 0
		collapses_down[i], expands_down[i] = collapses, expands
	}
	collapses, expands = false, false
	#reverse for item, i in s.view_items {
		collapses |= item.size - min_size(item) > 0
		expands |= max_size(item) - item.size > 0
		collapses_up[i], expands_up[i] = collapses, expands
	}

	position := 0.0
	for sash_item, index in s.sash_items {
		position += s.view_items[index].size
		at_min := !(collapses_down[index] && expands_up[index + 1])
		at_max := !(expands_down[index] && collapses_up[index + 1])
		state := Sash_State.Enabled
		switch {
		case at_min && at_max:
			up, down := index_range(index, -1), index_range(index + 1, n)
			before, after := find_first_snap_index(s, up[:]), find_first_snap_index(s, down[:])
			snapped_before := before >= 0 && !is_visible(s.view_items[before])
			snapped_after := after >= 0 && !is_visible(s.view_items[after])
			switch {
			case snapped_before && collapses_up[index] && (position > 0 || s.start_snapping_enabled): state = .At_Minimum
			case snapped_after && collapses_down[index] && (position < s.content_size || s.end_snapping_enabled): state = .At_Maximum
			case: state = .Disabled
			}
		case at_min: state = .At_Minimum
		case at_max: state = .At_Maximum
		}
		sash_set_state(sash_item.sash, state)
	}
}

// -1 = none
@(private = "file")
find_first_snap_index :: proc(s: ^Split_View, indexes: []int) -> int {
	// visible views first
	for i in indexes do if is_visible(s.view_items[i]) && s.view_items[i].view.snap do return i
	// then, hidden views
	for i in indexes {
		item := s.view_items[i]
		if is_visible(item) && max_size(item) - min_size(item) > 0 do return -1
		if !is_visible(item) && item.view.snap do return i
	}
	return -1
}

@(private = "file")
are_views_distributed :: proc(s: ^Split_View) -> bool {
	smallest, largest := math.INF_F64, -math.INF_F64
	for item in s.view_items {
		smallest, largest = min(smallest, item.size), max(largest, item.size)
		if largest - smallest > 2 do return false
	}
	return true
}
