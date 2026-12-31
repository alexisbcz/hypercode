// Ported from vscode/src/vs/base/browser/ui/grid/{gridview.ts,grid.ts,gridview.css} (MIT)
//
// A tree of split views with alternating orientation: branches are split views, leaves are views. A view is added next to another one
// in a direction, so the tree stays hidden from the user of the grid. Main thread only.
package workbench

import "base:runtime"
import "core:math"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"

GRID_VIEW_CSS :: `
.monaco-grid-view {
	position: relative;
	overflow: hidden;
	width: 100%;
	height: 100%;
}

.monaco-grid-branch-node {
	width: 100%;
	height: 100%;
}
`

Grid_Size :: struct {
	width, height: f64,
}

Grid_Box :: struct {
	left, top, width, height: f64,
}

// Owned by the user of the grid, who keeps it alive until it is removed. Not movable.
Grid_View_Item :: struct {
	data:                                                       rawptr,
	element:                                                    ^dom.Element,
	minimum_width, maximum_width, minimum_height, maximum_height: f64, // fire on_did_change after changing them
	priority:                                                   base_ui.Layout_Priority,
	snap:                                                       bool,
	layout:                                                     proc(data: rawptr, box: Grid_Box),
	set_visible:                                                proc(data: rawptr, visible: bool), // optional
	on_did_change:                                              base.Emitter(Maybe(Grid_Size)), // nil: the limits; otherwise a wanted size
}

Grid_Direction :: enum u8 {
	Up,
	Down,
	Left,
	Right,
}

Grid_Sizing_Distribute :: struct {} // all siblings get the same size
Grid_Sizing_Split :: struct {} // half of the reference view
Grid_Sizing_Auto :: struct {} // Distribute if the siblings have about the same size, otherwise Split
Grid_Sizing_Invisible :: struct {cached_visible_size: f64}
Grid_Sizing :: union {
	f64,
	Grid_Sizing_Distribute,
	Grid_Sizing_Split,
	Grid_Sizing_Auto,
	Grid_Sizing_Invisible,
}

// Where to start building a grid. A node with children is a branch.
Grid_Descriptor :: struct {
	children: []Grid_Descriptor,
	view:     ^Grid_View_Item,
	size:     f64, // 0 = the same as the siblings without a size
	hidden:   bool,
}

@(private = "file")
Boundary_Sashes :: struct {
	start, end, orthogonal_start, orthogonal_end: ^base_ui.Sash,
}

@(private = "file")
Layout_Context :: struct {
	orthogonal_size, absolute_offset, absolute_orthogonal_offset, absolute_size, absolute_orthogonal_size: f64,
}

// A branch if `split` is set, otherwise a leaf.
Grid_Node :: struct {
	grid:                       ^Grid,
	parent:                     ^Grid_Node,
	orientation:                base_ui.Orientation,
	size, orthogonal_size:      f64,
	absolute_offset:            f64,
	absolute_orthogonal_offset: f64,
	absolute_orthogonal_size:   f64,
	element:                    ^dom.Element,
	on_did_change:              base.Emitter(Maybe(f64)), // for the split view of the parent
	subscription:               base.Disposable,
	boundary:                   Boundary_Sashes,

	// Branches
	split:                      ^base_ui.Split_View,
	children:                   [dynamic]^Grid_Node,
	child_context:              Layout_Context, // the split view keeps a pointer to it

	// Leaves
	view:                       ^Grid_View_Item,
	limits:                     [4]f64,
	linked_width:               ^Grid_Node,
	linked_height:              ^Grid_Node,
	last_box:                   Maybe(Grid_Box),
}

Grid :: struct {
	element:                    ^dom.Element, // retained
	root:                       ^Grid_Node,
	separator_border:           string, // owned
	proportional_layout:        bool,
	edge_snapping:              bool,
	layout_enabled:             bool,
	has_2x2:                    bool,
	maximized:                  ^Grid_Node,
	visible_before:             map[^Grid_Node]struct{},
	on_did_change:              base.Emitter(struct{}), // the limits changed
	on_did_sash_reset:          base.Emitter([]int), // borrowed: the branch, then the index of the sash
	on_did_change_maximized:    base.Emitter(bool),
}

@(private = "file")
grid_heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

@(private = "file")
flip :: proc(o: base_ui.Orientation) -> base_ui.Orientation {return .Horizontal if o == .Vertical else .Vertical}

@(private = "file")
is_branch :: proc(n: ^Grid_Node) -> bool {return n.split != nil}

// ---- limits ----

@(private = "file")
leaf_limits :: proc(n: ^Grid_Node) -> (min_w, max_w, min_h, max_h: f64) {
	v := n.view
	min_w, max_w, min_h, max_h = v.minimum_width, v.maximum_width, v.minimum_height, v.maximum_height
	if l := n.linked_width; l != nil do min_w, max_w = max(min_w, l.view.minimum_width), min(max_w, l.view.maximum_width)
	if l := n.linked_height; l != nil do min_h, max_h = max(min_h, l.view.minimum_height), min(max_h, l.view.maximum_height)
	return
}

@(private = "file")
node_min_size :: proc(n: ^Grid_Node) -> (result: f64) {
	if !is_branch(n) {
		min_w, _, min_h, _ := leaf_limits(n)
		return min_h if n.orientation == .Horizontal else min_w
	}
	for c, i in n.children do if base_ui.split_view_is_view_visible(n.split, i) do result = max(result, node_min_orthogonal_size(c))
	return
}

@(private = "file")
node_max_size :: proc(n: ^Grid_Node) -> (result: f64) {
	if !is_branch(n) {
		_, max_w, _, max_h := leaf_limits(n)
		return max_h if n.orientation == .Horizontal else max_w
	}
	result = math.INF_F64
	for c, i in n.children do if base_ui.split_view_is_view_visible(n.split, i) do result = min(result, node_max_orthogonal_size(c))
	return
}

@(private = "file")
node_min_orthogonal_size :: proc(n: ^Grid_Node) -> f64 {
	if is_branch(n) do return base_ui.split_view_minimum_size(n.split)
	min_w, _, min_h, _ := leaf_limits(n)
	return min_w if n.orientation == .Horizontal else min_h
}

@(private = "file")
node_max_orthogonal_size :: proc(n: ^Grid_Node) -> f64 {
	if is_branch(n) do return base_ui.split_view_maximum_size(n.split)
	_, max_w, _, max_h := leaf_limits(n)
	return max_w if n.orientation == .Horizontal else max_h
}

@(private = "file")
node_priority :: proc(n: ^Grid_Node) -> base_ui.Layout_Priority {
	if !is_branch(n) do return n.view.priority
	low := false
	for c in n.children {
		p := node_priority(c)
		if p == .High do return .High
		if p == .Low do low = true
	}
	return .Low if low else .Normal
}

@(private = "file")
node_box :: proc(n: ^Grid_Node) -> Grid_Box {
	if is_branch(n) {
		if n.orientation == .Horizontal do return {n.absolute_orthogonal_offset, n.absolute_offset, n.size, n.orthogonal_size}
		return {n.absolute_offset, n.absolute_orthogonal_offset, n.orthogonal_size, n.size}
	}
	if n.orientation == .Horizontal do return {n.absolute_orthogonal_offset, n.absolute_offset, n.orthogonal_size, n.size}
	return {n.absolute_offset, n.absolute_orthogonal_offset, n.size, n.orthogonal_size}
}

// ---- nodes ----

@(private = "file")
node_changed :: proc(n: ^Grid_Node, size: Maybe(f64)) {
	base.fire(&n.on_did_change, size)
	if n.parent != nil do node_changed(n.parent, nil)
	else if n.grid.root == n do base.fire(&n.grid.on_did_change, struct{}{})
}

@(private = "file")
split_view_of :: proc(n: ^Grid_Node) -> base_ui.Split_View_View {
	return {
		data = n,
		element = n.element,
		get_minimum_size = proc(data: rawptr) -> f64 {return node_min_size(cast(^Grid_Node)data)},
		get_maximum_size = proc(data: rawptr) -> f64 {return node_max_size(cast(^Grid_Node)data)},
		get_priority = proc(data: rawptr) -> base_ui.Layout_Priority {return node_priority(cast(^Grid_Node)data)},
		snap = !is_branch(n) && n.view.snap,
		on_did_change = &n.on_did_change,
		layout = proc(data: rawptr, size, offset: f64, layout_context: rawptr) {
			if layout_context != nil do node_layout(cast(^Grid_Node)data, size, offset, (cast(^Layout_Context)layout_context)^)
		},
		set_visible = proc(data: rawptr, visible: bool) {node_set_visible(cast(^Grid_Node)data, visible)},
	}
}

@(private = "file")
branch_create :: proc(g: ^Grid, orientation: base_ui.Orientation, size, orthogonal_size: f64) -> ^Grid_Node {
	n := new(Grid_Node, grid_heap())
	n.grid, n.orientation, n.size, n.orthogonal_size = g, orientation, size, orthogonal_size
	n.children.allocator = grid_heap()
	n.element = dom.node_retain(dom.create_element(g.element.doc, "div"))
	dom.set_class_name(n.element, "monaco-grid-branch-node")
	n.split = base_ui.split_view_create(n.element, {
		orientation            = orientation,
		separator_border       = g.separator_border,
		no_proportional_layout = !g.proportional_layout,
	})
	n.child_context = {orthogonal_size = orthogonal_size, absolute_size = size, absolute_orthogonal_size = orthogonal_size}
	base_ui.split_view_layout(n.split, size, &n.child_context)
	n.subscription = base.subscribe(&n.split.on_did_sash_reset, n, proc(data: rawptr, index: int) {
		node := cast(^Grid_Node)data
		location := make([dynamic]int, context.temp_allocator)
		append_location(node, &location)
		append(&location, index)
		base.fire(&node.grid.on_did_sash_reset, location[:])
	})
	return n
}

@(private = "file")
leaf_create :: proc(g: ^Grid, view: ^Grid_View_Item, orientation: base_ui.Orientation, orthogonal_size: f64, size: f64 = 0) -> ^Grid_Node {
	n := new(Grid_Node, grid_heap())
	n.grid, n.view, n.element, n.orientation, n.size, n.orthogonal_size = g, view, view.element, orientation, size, orthogonal_size
	n.limits = {view.minimum_width, view.maximum_width, view.minimum_height, view.maximum_height}
	n.subscription = base.subscribe(&view.on_did_change, n, proc(data: rawptr, event: Maybe(Grid_Size)) {
		node := cast(^Grid_Node)data
		size: Maybe(f64)
		if wanted, ok := event.?; ok {
			size = wanted.width if node.orientation == .Vertical else wanted.height
		} else {
			v := node.view
			limits := [4]f64{v.minimum_width, v.maximum_width, v.minimum_height, v.maximum_height}
			if limits == node.limits do return
			node.limits = limits
		}
		w, h := node.linked_width, node.linked_height
		node_changed(node, size)
		if w != nil do node_changed(w, size)
		if h != nil do node_changed(h, size)
	})
	return n
}

// Frees the node and what is below it; the elements of the views are only detached.
@(private = "file")
node_destroy :: proc(n: ^Grid_Node) {
	base.dispose(&n.subscription)
	if n.split != nil do _ = base_ui.split_view_remove_all_views(n.split)
	for c in n.children do node_destroy(c)
	delete(n.children)
	if n.split != nil {
		base_ui.split_view_destroy(n.split)
		dom.destroy(n.element)
		dom.node_release(n.element)
	}
	base.emitter_destroy(&n.on_did_change)
	delete_key(&n.grid.visible_before, n)
	free(n, grid_heap())
}

@(private = "file")
node_layout :: proc(n: ^Grid_Node, size, offset: f64, ctx: Layout_Context) {
	if !n.grid.layout_enabled do return
	if !is_branch(n) {
		n.size, n.orthogonal_size = size, ctx.orthogonal_size
		n.absolute_offset, n.absolute_orthogonal_offset = ctx.absolute_offset + offset, ctx.absolute_orthogonal_offset
		box := node_box(n)
		if last, ok := n.last_box.?; ok && last == box do return
		n.last_box = box
		n.view.layout(n.view.data, box)
		return
	}
	// branch nodes flip the normal/orthogonal directions
	n.size, n.orthogonal_size = ctx.orthogonal_size, size
	n.absolute_offset, n.absolute_orthogonal_offset = ctx.absolute_offset + offset, ctx.absolute_orthogonal_offset
	n.absolute_orthogonal_size = ctx.absolute_orthogonal_size
	n.child_context = {
		orthogonal_size            = size,
		absolute_offset            = n.absolute_orthogonal_offset,
		absolute_orthogonal_offset = n.absolute_offset,
		absolute_size              = ctx.absolute_orthogonal_size,
		absolute_orthogonal_size   = ctx.absolute_size,
	}
	base_ui.split_view_layout(n.split, ctx.orthogonal_size, &n.child_context)
	update_edge_snapping(n)
}

@(private = "file")
update_edge_snapping :: proc(n: ^Grid_Node) {
	base_ui.split_view_set_start_snapping_enabled(n.split, n.grid.edge_snapping || n.absolute_orthogonal_offset > 0)
	base_ui.split_view_set_end_snapping_enabled(n.split, n.grid.edge_snapping || n.absolute_orthogonal_offset + n.size < n.absolute_orthogonal_size)
}

@(private = "file")
node_set_visible :: proc(n: ^Grid_Node, visible: bool) {
	if !is_branch(n) {
		if n.view.set_visible != nil do n.view.set_visible(n.view.data, visible)
		return
	}
	for c, i in n.children do node_set_visible(c, visible && base_ui.split_view_is_view_visible(n.split, i))
}

@(private = "file")
set_boundary :: proc(n: ^Grid_Node, b: Boundary_Sashes) {
	if n.boundary == b do return
	n.boundary = b
	if !is_branch(n) do return
	base_ui.split_view_set_orthogonal_start_sash(n.split, b.orthogonal_start)
	base_ui.split_view_set_orthogonal_end_sash(n.split, b.orthogonal_end)
	update_boundaries(n)
}

@(private = "file")
update_boundaries :: proc(n: ^Grid_Node) {
	last := len(n.children) - 1
	for c, i in n.children {
		set_boundary(c, {
			start            = n.boundary.orthogonal_start,
			end              = n.boundary.orthogonal_end,
			orthogonal_start = n.boundary.start if i == 0 else base_ui.split_view_sash(n.split, i - 1),
			orthogonal_end   = n.boundary.end if i == last else base_ui.split_view_sash(n.split, i),
		})
	}
}

// Sashes die with their split view items, so nobody may hold them while children come and go.
@(private = "file")
clear_boundaries :: proc(n: ^Grid_Node) {
	for c in n.children do set_boundary(c, {})
}

@(private = "file")
add_child :: proc(n, child: ^Grid_Node, sizing: base_ui.Sizing, index: int, skip_layout := false) {
	clear_boundaries(n)
	child.parent = n
	child.last_box = nil
	inject_at(&n.children, index, child)
	base_ui.split_view_add_view(n.split, split_view_of(child), sizing, index, skip_layout)
	update_boundaries(n)
	node_changed(n, nil)
}

@(private = "file")
remove_child :: proc(n: ^Grid_Node, index: int, sizing: base_ui.Sizing = nil) -> ^Grid_Node {
	clear_boundaries(n)
	child := n.children[index]
	base_ui.split_view_remove_view(n.split, index, sizing)
	ordered_remove(&n.children, index)
	child.parent = nil
	child.last_box = nil
	update_boundaries(n)
	node_changed(n, nil)
	return child
}

@(private = "file")
child_visible :: proc(n: ^Grid_Node, index: int) -> bool {return base_ui.split_view_is_view_visible(n.split, index)}

@(private = "file")
set_child_visible :: proc(n: ^Grid_Node, index: int, visible: bool) {
	if child_visible(n, index) == visible do return
	were_all_hidden := n.split.content_size == 0
	base_ui.split_view_set_view_visible(n.split, index, visible)
	are_all_hidden := n.split.content_size == 0
	// If all children are hidden then the parent hides the entire split view, and shows it again with its first child
	if n.parent != nil && ((visible && were_all_hidden) || (!visible && are_all_hidden)) do set_child_visible(n.parent, index_of(n), visible)
}

@(private = "file")
index_of :: proc(n: ^Grid_Node) -> int {
	for c, i in n.parent.children do if c == n do return i
	unreachable()
}

@(private = "file")
append_location :: proc(n: ^Grid_Node, out: ^[dynamic]int) {
	if n.parent == nil do return
	append_location(n.parent, out)
	append(out, index_of(n))
}

@(private = "file")
find_leaf :: proc(n: ^Grid_Node, view: ^Grid_View_Item) -> ^Grid_Node {
	if !is_branch(n) do return n if n.view == view else nil
	for c in n.children do if found := find_leaf(c, view); found != nil do return found
	return nil
}

@(private = "file")
flip_node :: proc(n: ^Grid_Node, size, orthogonal_size: f64) -> ^Grid_Node {
	if !is_branch(n) {
		result := leaf_create(n.grid, n.view, flip(n.orientation), orthogonal_size)
		node_destroy(n)
		return result
	}
	result := branch_create(n.grid, flip(n.orientation), size, orthogonal_size)
	total := 0.0
	n.grid.layout_enabled = false // the sizes of the nodes stay as they are while they move
	for i := len(n.children) - 1; i >= 0; i -= 1 {
		child := n.children[i]
		child_size := child.orthogonal_size if is_branch(child) else child.size
		new_size := 0.0 if n.size == 0 else math.round(size * child_size / n.size)
		total += new_size
		// The last view to add adjusts to rounding errors
		if i == 0 do new_size += size - total
		remove_child(n, i)
		add_child(result, flip_node(child, orthogonal_size, new_size), new_size, 0, true)
	}
	node_destroy(n)
	return result
}

// ---- two by two: four views that share both sashes ----

@(private = "file")
clear_2x2 :: proc(g: ^Grid) {
	if !g.has_2x2 do return
	g.has_2x2 = false
	for branch in g.root.children {
		if !is_branch(branch) do continue
		for i in 0 ..< len(branch.children) - 1 do base_ui.split_view_sash(branch.split, i).linked_sash = nil
		for leaf in branch.children do leaf.linked_width, leaf.linked_height = nil, nil
	}
}

@(private = "file")
try_set_2x2 :: proc(g: ^Grid) {
	clear_2x2(g)
	if len(g.root.children) != 2 do return
	a, b := g.root.children[0], g.root.children[1]
	if !is_branch(a) || !is_branch(b) || len(a.children) != 2 || len(b.children) != 2 do return
	if base_ui.split_view_get_view_size(a.split, 0) != base_ui.split_view_get_view_size(b.split, 0) do return
	for n in ([]^Grid_Node{a.children[0], a.children[1], b.children[0], b.children[1]}) do if is_branch(n) do return
	for i in 0 ..< 2 {
		first, second := a.children[i], b.children[i]
		mate, other_mate := a.children[1 - i], b.children[1 - i]
		if a.orientation == .Vertical {
			first.linked_width, second.linked_width = mate, other_mate
			first.linked_height, second.linked_height = second, first
		} else {
			first.linked_height, second.linked_height = mate, other_mate
			first.linked_width, second.linked_width = second, first
		}
	}
	mine, other := base_ui.split_view_sash(a.split, 0), base_ui.split_view_sash(b.split, 0)
	mine.linked_sash, other.linked_sash = other, mine
	g.has_2x2 = true
	node_changed(a, nil)
	node_changed(b, nil)
}

// ---- grid ----

// The root starts empty: add the first view with grid_add_first_view, or use grid_create_from.
grid_create :: proc(doc: ^dom.Document, separator_border := "", orientation := base_ui.Orientation.Horizontal, proportional_layout := true) -> ^Grid {
	context.allocator = grid_heap()
	g := new(Grid)
	g.element = dom.node_retain(dom.create_element(doc, "div"))
	dom.set_class_name(g.element, "monaco-grid-view")
	g.separator_border = strings.clone(separator_border, grid_heap())
	g.proportional_layout = proportional_layout
	g.visible_before.allocator = grid_heap()
	set_root(g, branch_create(g, orientation, 0, 0))
	return g
}

// The views stay with their owner.
grid_destroy :: proc(g: ^Grid) {
	clear_2x2(g)
	root := g.root
	g.root = nil
	node_destroy(root)
	base.emitter_destroy(&g.on_did_change)
	base.emitter_destroy(&g.on_did_sash_reset)
	base.emitter_destroy(&g.on_did_change_maximized)
	delete(g.visible_before)
	delete(g.separator_border, grid_heap())
	dom.destroy(g.element)
	dom.node_release(g.element)
	free(g, grid_heap())
}

@(private = "file")
set_root :: proc(g: ^Grid, root: ^Grid_Node) {
	old := g.root
	g.root = root
	if old != nil {
		dom.remove(old.element)
		node_destroy(old)
	}
	dom.append_child(g.element, root.element)
}

grid_style :: proc(g: ^Grid, separator_border: string) {
	apply :: proc(n: ^Grid_Node, color: string) {
		if !is_branch(n) do return
		base_ui.split_view_style(n.split, color)
		for c in n.children do apply(c, color)
	}
	old := g.separator_border
	g.separator_border = strings.clone(separator_border, grid_heap())
	apply(g.root, g.separator_border)
	delete(old, grid_heap())
}

grid_layout :: proc(g: ^Grid, width, height: f64) {
	g.layout_enabled = true
	size, orthogonal := width, height
	if g.root.orientation == .Horizontal do size, orthogonal = height, width
	node_layout(g.root, size, 0, {orthogonal_size = orthogonal, absolute_size = size, absolute_orthogonal_size = orthogonal})
}

grid_size :: proc(g: ^Grid) -> Grid_Size {
	b := node_box(g.root)
	return {b.width, b.height}
}

grid_minimum_size :: proc(g: ^Grid) -> Grid_Size {
	along, across := node_min_orthogonal_size(g.root), node_min_size(g.root)
	return {along, across} if g.root.orientation == .Horizontal else {across, along}
}

grid_maximum_size :: proc(g: ^Grid) -> Grid_Size {
	along, across := node_max_orthogonal_size(g.root), node_max_size(g.root)
	return {along, across} if g.root.orientation == .Horizontal else {across, along}
}

grid_orientation :: proc(g: ^Grid) -> base_ui.Orientation {return g.root.orientation}

grid_set_orientation :: proc(g: ^Grid, orientation: base_ui.Orientation) {
	if g.root.orientation == orientation do return
	grid_exit_maximized(g)
	clear_2x2(g)
	old := g.root
	size, orthogonal, offset, orthogonal_offset := old.size, old.orthogonal_size, old.absolute_offset, old.absolute_orthogonal_offset
	dom.remove(old.element)
	g.root = nil
	set_root(g, flip_node(old, orthogonal, size))
	g.layout_enabled = true
	node_layout(g.root, size, 0, {orthogonal, orthogonal_offset, offset, size, orthogonal})
	try_set_2x2(g)
}

grid_add_first_view :: proc(g: ^Grid, view: ^Grid_View_Item) {
	assert(len(g.root.children) == 0, "The grid already has views")
	add_child(g.root, leaf_create(g, view, flip(g.root.orientation), g.root.orthogonal_size), base_ui.Sizing_Distribute{}, 0)
}

@(private = "file")
direction_orientation :: proc(d: Grid_Direction) -> base_ui.Orientation {return .Vertical if d == .Up || d == .Down else .Horizontal}

grid_add_view :: proc(g: ^Grid, view: ^Grid_View_Item, sizing: Grid_Sizing, reference: ^Grid_View_Item, direction: Grid_Direction) {
	assert(find_leaf(g.root, view) == nil, "Can't add same view twice")
	grid_exit_maximized(g)
	clear_2x2(g)
	leaf := find_leaf(g.root, reference)
	assert(leaf != nil, "View not found")
	parent := leaf.parent
	index := index_of(leaf)
	after := direction == .Right || direction == .Down

	convert :: proc(sizing: Grid_Sizing, index: int) -> base_ui.Sizing {
		switch s in sizing {
		case f64: return s
		case Grid_Sizing_Split: return base_ui.Sizing_Split{index}
		case Grid_Sizing_Auto: return base_ui.Sizing_Auto{index}
		case Grid_Sizing_Invisible: return base_ui.Sizing_Invisible{s.cached_visible_size}
		case Grid_Sizing_Distribute:
		}
		return base_ui.Sizing_Distribute{}
	}

	if parent.orientation == direction_orientation(direction) {
		add_child(parent, leaf_create(g, view, flip(parent.orientation), parent.orthogonal_size), convert(sizing, index), index + 1 if after else index)
	} else {
		// The reference becomes a branch with two leaves
		sibling_sizing: base_ui.Sizing = 0.0
		if cached, hidden := base_ui.split_view_get_view_cached_visible_size(parent.split, index).?; hidden {
			sibling_sizing = base_ui.Sizing_Invisible{cached}
		}
		size, orthogonal := leaf.size, leaf.orthogonal_size
		remove_child(parent, index)
		node_destroy(leaf)
		branch := branch_create(g, flip(parent.orientation), orthogonal, size)
		add_child(parent, branch, size, index)
		add_child(branch, leaf_create(g, reference, parent.orientation, size), sibling_sizing, 0)
		add_child(branch, leaf_create(g, view, parent.orientation, size), convert(sizing, 0), 1 if after else 0)
	}
	try_set_2x2(g)
}

// The last view of a grid cannot be removed.
grid_remove_view :: proc(g: ^Grid, view: ^Grid_View_Item, sizing: Grid_Sizing = nil) {
	grid_exit_maximized(g)
	clear_2x2(g)
	leaf := find_leaf(g.root, view)
	assert(leaf != nil && grid_view_count(g) > 1, "Can't remove this view")
	parent := leaf.parent
	index := index_of(leaf)
	split_sizing: base_ui.Sizing
	#partial switch _ in sizing {
	case Grid_Sizing_Distribute: split_sizing = base_ui.Sizing_Distribute{}
	case Grid_Sizing_Auto: split_sizing = base_ui.Sizing_Auto{1 if index == 0 else index - 1}
	}
	remove_child(parent, index, split_sizing)
	node_destroy(leaf)
	if len(parent.children) > 1 {
		try_set_2x2(g)
		return
	}

	if parent.parent == nil {
		sibling := parent.children[0]
		if !is_branch(sibling) do return
		// promote the sibling to be the new root
		remove_child(parent, 0)
		set_root(g, sibling)
		set_boundary(sibling, {})
		try_set_2x2(g)
		return
	}

	grand := parent.parent
	parent_index := index_of(parent)
	was_visible := child_visible(parent, 0)
	sibling := remove_child(parent, 0)
	sizes := make([dynamic]f64, context.temp_allocator)
	for i in 0 ..< len(grand.children) do append(&sizes, base_ui.split_view_get_view_size(grand.split, i))
	remove_child(grand, parent_index)
	node_destroy(parent)
	if is_branch(sibling) {
		// Its children move up
		ordered_remove(&sizes, parent_index)
		wanted := make([]base_ui.Sizing, len(sibling.children), context.temp_allocator)
		for i in 0 ..< len(sibling.children) {
			size := base_ui.split_view_get_view_size(sibling.split, i)
			inject_at(&sizes, parent_index + i, size)
			cached, hidden := base_ui.split_view_get_view_cached_visible_size(sibling.split, i).?
			wanted[i] = base_ui.Sizing_Invisible{cached} if hidden else base_ui.Sizing(size)
		}
		for size, i in wanted do add_child(grand, remove_child(sibling, 0), size, parent_index + i)
	} else {
		size: base_ui.Sizing = sibling.orthogonal_size if was_visible else base_ui.Sizing(base_ui.Sizing_Invisible{sibling.orthogonal_size})
		add_child(grand, leaf_create(g, sibling.view, flip(sibling.orientation), sibling.size), size, parent_index)
	}
	node_destroy(sibling)
	for size, i in sizes do base_ui.split_view_resize_view(grand.split, i, size)
	try_set_2x2(g)
}

// Without effect when the view already is there.
grid_move_view :: proc(g: ^Grid, view: ^Grid_View_Item, sizing: Grid_Sizing, reference: ^Grid_View_Item, direction: Grid_Direction) {
	if view == reference do return
	leaf, target := find_leaf(g.root, view), find_leaf(g.root, reference)
	assert(leaf != nil && target != nil, "View not found")
	if leaf.parent == target.parent && leaf.parent.orientation == direction_orientation(direction) {
		grid_exit_maximized(g)
		clear_2x2(g)
		parent := leaf.parent
		from, to := index_of(leaf), index_of(target)
		if direction == .Right || direction == .Down do to += 1
		if from < to do to -= 1
		if from == to do return
		clear_boundaries(parent)
		base_ui.split_view_move_view(parent.split, from, to)
		ordered_remove(&parent.children, from)
		inject_at(&parent.children, to, leaf)
		update_boundaries(parent)
		node_changed(parent, nil)
		try_set_2x2(g)
		return
	}
	grid_remove_view(g, view, sizing if _is_distribute(sizing) else nil)
	grid_add_view(g, view, sizing, reference, direction)
}

@(private = "file")
_is_distribute :: proc(s: Grid_Sizing) -> bool {
	_, ok := s.(Grid_Sizing_Distribute)
	return ok
}

grid_view_count :: proc(g: ^Grid) -> int {
	count :: proc(n: ^Grid_Node) -> (total: int) {
		if !is_branch(n) do return 1
		for c in n.children do total += count(c)
		return
	}
	return count(g.root)
}

// From the first to the last, in the order of the grid.
grid_views :: proc(g: ^Grid, allocator := context.temp_allocator) -> []^Grid_View_Item {
	collect :: proc(n: ^Grid_Node, out: ^[dynamic]^Grid_View_Item) {
		if !is_branch(n) do append(out, n.view)
		for c in n.children do collect(c, out)
	}
	out := make([dynamic]^Grid_View_Item, allocator)
	collect(g.root, &out)
	return out[:]
}

grid_view_box :: proc(g: ^Grid, view: ^Grid_View_Item) -> Grid_Box {
	leaf := find_leaf(g.root, view)
	return node_box(leaf) if leaf != nil else {}
}

// Zero keeps that side.
grid_resize_view :: proc(g: ^Grid, view: ^Grid_View_Item, size: Grid_Size) {
	grid_exit_maximized(g)
	leaf := find_leaf(g.root, view)
	assert(leaf != nil, "View not found")
	parent := leaf.parent
	along, across := size.height, size.width
	if parent.orientation == .Horizontal do along, across = size.width, size.height
	if across > 0 && parent.parent != nil do base_ui.split_view_resize_view(parent.parent.split, index_of(parent), across)
	if along > 0 do base_ui.split_view_resize_view(parent.split, index_of(leaf), along)
	try_set_2x2(g)
}

// Gives the view as much space as the others allow.
grid_expand_view :: proc(g: ^Grid, view: ^Grid_View_Item) {
	grid_exit_maximized(g)
	path := make([dynamic]^Grid_Node, context.temp_allocator)
	for n := find_leaf(g.root, view); n != nil && n.parent != nil; n = n.parent do append(&path, n)
	#reverse for n in path do base_ui.split_view_resize_view(n.parent.split, index_of(n), math.INF_F64)
}

grid_is_view_expanded :: proc(g: ^Grid, view: ^Grid_View_Item) -> bool {
	if g.maximized != nil do return false
	for n := find_leaf(g.root, view); n != nil && n.parent != nil; n = n.parent {
		if !base_ui.split_view_is_view_expanded(n.parent.split, index_of(n)) do return false
	}
	return true
}

grid_distribute_view_sizes :: proc(g: ^Grid) {
	run :: proc(n: ^Grid_Node) {
		if !is_branch(n) do return
		base_ui.split_view_distribute_view_sizes(n.split)
		for c in n.children do run(c)
	}
	grid_exit_maximized(g)
	run(g.root)
	try_set_2x2(g)
}

// The event value of on_did_sash_reset: distributes the views of that branch only.
grid_distribute_at_sash :: proc(g: ^Grid, location: []int) {
	grid_exit_maximized(g)
	n := g.root
	for index in location[:len(location) - 1] do n = n.children[index]
	base_ui.split_view_distribute_view_sizes(n.split)
	try_set_2x2(g)
}

grid_is_view_visible :: proc(g: ^Grid, view: ^Grid_View_Item) -> bool {
	for n := find_leaf(g.root, view); n != nil && n.parent != nil; n = n.parent do if !child_visible(n.parent, index_of(n)) do return false
	return true
}

grid_set_view_visible :: proc(g: ^Grid, view: ^Grid_View_Item, visible: bool) {
	grid_exit_maximized(g)
	leaf := find_leaf(g.root, view)
	assert(leaf != nil, "View not found")
	set_child_visible(leaf.parent, index_of(leaf), visible)
}

grid_has_maximized_view :: proc(g: ^Grid) -> bool {return g.maximized != nil}
grid_is_view_maximized :: proc(g: ^Grid, view: ^Grid_View_Item) -> bool {return g.maximized != nil && g.maximized.view == view}

// Hides all the others until something changes the grid.
grid_maximize_view :: proc(g: ^Grid, view: ^Grid_View_Item) {
	leaf := find_leaf(g.root, view)
	assert(leaf != nil, "View not found")
	if g.maximized == leaf do return
	grid_exit_maximized(g)
	remember :: proc(n: ^Grid_Node) {
		for c, i in n.children {
			if child_visible(n, i) do n.grid.visible_before[c] = {}
			remember(c)
		}
	}
	hide :: proc(n, keep: ^Grid_Node) {
		for c, i in n.children {
			if is_branch(c) do hide(c, keep)
			else if c != keep do set_child_visible(n, i, false)
		}
	}
	clear(&g.visible_before)
	remember(g.root)
	hide(g.root, leaf)
	g.maximized = leaf
	base.fire(&g.on_did_change_maximized, true)
}

grid_exit_maximized :: proc(g: ^Grid) {
	if g.maximized == nil do return
	g.maximized = nil
	// In reverse order, which also restores the sizes
	restore :: proc(n: ^Grid_Node) {
		for i := len(n.children) - 1; i >= 0; i -= 1 {
			c := n.children[i]
			restore(c)
			set_child_visible(n, i, c in n.grid.visible_before)
		}
	}
	restore(g.root)
	clear(&g.visible_before)
	base.fire(&g.on_did_change_maximized, false)
}

// The views that touch `view` on that side. With `wrap`, those at the other end when there is none.
grid_neighbors :: proc(g: ^Grid, view: ^Grid_View_Item, direction: Grid_Direction, wrap := false, allocator := context.temp_allocator) -> []^Grid_View_Item {
	edge :: proc(b: Grid_Box, d: Grid_Direction) -> (offset, start, end: f64) {
		switch d {
		case .Up: return b.top, b.left, b.left + b.width
		case .Down: return b.top + b.height, b.left, b.left + b.width
		case .Left: return b.left, b.top, b.top + b.height
		case .Right: return b.left + b.width, b.top, b.top + b.height
		}
		return
	}
	opposite :: proc(d: Grid_Direction) -> Grid_Direction {
		switch d {
		case .Up: return .Down
		case .Down: return .Up
		case .Left: return .Right
		case .Right: return .Left
		}
		return .Up
	}
	out := make([dynamic]^Grid_View_Item, allocator)
	offset, start, end := edge(grid_view_box(g, view), direction)
	collect :: proc(g: ^Grid, view: ^Grid_View_Item, d: Grid_Direction, offset, start, end: f64, out: ^[dynamic]^Grid_View_Item) {
		for other in grid_views(g) {
			if other == view || !grid_is_view_visible(g, other) do continue
			o, s, e := edge(grid_view_box(g, other), d)
			if o == offset && s < end && start < e do append(out, other)
		}
	}
	collect(g, view, opposite(direction), offset, start, end, &out)
	if len(out) == 0 && wrap {
		far, _, _ := edge(node_box(g.root), opposite(direction))
		collect(g, view, opposite(direction), far, start, end, &out)
	}
	return out[:]
}

// ---- layouts that survive a restart ----

// Takes all views out, which stay alive.
grid_clear :: proc(g: ^Grid) {
	grid_exit_maximized(g)
	clear_2x2(g)
	set_root(g, branch_create(g, g.root.orientation, g.root.size, g.root.orthogonal_size))
}

// Replaces the content of an empty grid. `width` and `height` are those that the sizes were measured with; grid_layout then scales.
grid_build :: proc(g: ^Grid, root: Grid_Descriptor, orientation: base_ui.Orientation, width, height: f64) {
	assert(len(g.root.children) == 0)
	fill :: proc(n: ^Grid_Node, d: Grid_Descriptor) {
		given, unknown := 0.0, 0
		for c in d.children {
			if c.size > 0 do given += c.size
			else do unknown += 1
		}
		share := max(0, n.size - given) / f64(unknown) if unknown > 0 else 0
		for c, i in d.children {
			size := c.size if c.size > 0 else share
			sizing: base_ui.Sizing = base_ui.Sizing_Invisible{size} if c.hidden else base_ui.Sizing(size)
			child: ^Grid_Node
			if len(c.children) > 0 {
				child = branch_create(n.grid, flip(n.orientation), n.orthogonal_size, size)
				fill(child, c)
			} else {
				child = leaf_create(n.grid, c.view, flip(n.orientation), n.orthogonal_size, size)
			}
			add_child(n, child, sizing, i)
		}
	}
	g.layout_enabled = false
	size, orthogonal := width, height
	if orientation == .Vertical do size, orthogonal = height, width
	set_root(g, branch_create(g, orientation, size, orthogonal))
	fill(g.root, root)
	for d, i in root.children do if d.size > 0 && !d.hidden do base_ui.split_view_resize_view(g.root.split, i, d.size)
	try_set_2x2(g)
}

// Describes the tree; sizes are those that hidden views come back with. In `allocator`.
grid_describe :: proc(g: ^Grid, allocator := context.temp_allocator) -> Grid_Descriptor {
	describe :: proc(n: ^Grid_Node, allocator: runtime.Allocator) -> (d: Grid_Descriptor) {
		d.view = n.view
		if !is_branch(n) do return
		d.children = make([]Grid_Descriptor, len(n.children), allocator)
		for c, i in n.children {
			d.children[i] = describe(c, allocator)
			cached, hidden := base_ui.split_view_get_view_cached_visible_size(n.split, i).?
			d.children[i].hidden = hidden
			d.children[i].size = cached if hidden else base_ui.split_view_get_view_size(n.split, i)
		}
		return
	}
	return describe(g.root, allocator)
}
