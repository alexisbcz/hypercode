// Ported from pierre/packages/diffs/src/components/CodeView.ts (Apache-2.0)
// A scrolling list of files and diffs. Only the items and lines near the viewport have elements, so lists of any length
// scroll at the same cost.
//
// Every item has a height before it is rendered: an estimate from its line count, corrected by measuring its rows once they
// were on screen. The items on screen sit in one sticky element behind a spacer (`sticky_offset`), and the container has the
// height of the whole list. Corrections above the viewport would move the text under the reader's eyes, so every render
// remembers a line or item on screen (the anchor) and scrolls to keep it in place.
//
// Positions: `item.top` counts from the first item. Logical scroll positions add the padding and the header. Very long lists
// live in a container of limited height; `scroll_page_offset` is what the element's own scroll position is short of.
//
// Editing is not part of it: `on_open_in_editor` asks the host to show a line in the real editor. The host's callbacks may
// change items, but must not destroy the Code_View.
package diffs

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:math"
import "core:math/rand"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:dom"

@(private = "file")
OVERSCROLL_SIZE :: 200.0
@(private = "file")
SCROLL_INTERACTION_RESTORE_DELAY_MS :: 120
@(private = "file")
SUB_PIXEL_TOLERANCE :: 1.0

// Text on layers with very large offsets loses precision, so long lists scroll inside a container of this height. When the
// position gets close to either end of it, the content is shifted and the position jumps back towards the middle.
@(private = "file")
REBASE_CONTAINER_HEIGHT :: 12_000_000.0
@(private = "file")
REBASE_TRIGGER_TOP :: 1_000_000.0 // scrolling up past this jumps down to REBASE_TARGET_BOTTOM
@(private = "file")
REBASE_TARGET_TOP :: 2_000_000.0 // where a jump lands after scrolling down past REBASE_THRESHOLD
@(private = "file")
REBASE_TARGET_BOTTOM :: REBASE_CONTAINER_HEIGHT - REBASE_TARGET_TOP
@(private = "file")
REBASE_THRESHOLD :: REBASE_CONTAINER_HEIGHT - REBASE_TRIGGER_TOP

// Overrides of DEFAULT_CODE_VIEW_FILE_METRICS. They must match the stylesheet, or items jump when they are measured.
Code_View_Item_Metrics :: struct {
	hunk_line_count:       Maybe(int),
	line_height:           Maybe(f64),
	diff_header_height:    Maybe(f64),
	hunk_separator_height: Maybe(f64),
	spacing:               Maybe(f64),
	padding_top:           Maybe(f64),
	padding_bottom:        Maybe(f64),
}

Code_View_Line_Selection :: struct {
	id:    string,
	range: Selected_Line_Range,
}

Code_View_Scroll_Anchor_Type :: enum u8 {
	Position,
	Item,
	Line,
}

// A place in the list that survives changes of heights: which item or line sits how far below the top of the viewport.
Code_View_Scroll_Anchor :: struct {
	type:            Code_View_Scroll_Anchor_Type,
	position:        f64, // .Position
	id:              string, // .Item, .Line
	line_number:     int, // .Line
	side:            Maybe(Selection_Side),
	viewport_offset: f64, // .Item, .Line
}

// What a render callback is asked for: the file or diff on screen, which can be older than the item's while the new one is
// highlighted.
Code_View_Subject :: struct {
	file: ^File_Contents, // files
	diff: ^File_Diff_Metadata, // diffs
}

Code_View_Search_Options :: struct {
	render_search_panel: Search_Panel_Renderer, // `call` nil: the built-in panel
	disable_shortcuts:   bool, // the host binds cmd+F itself; escape and find-again keep working while the panel is open
	scroll_behavior:     Code_View_Scroll_Behavior, // how the view moves to a match
	defaults:            Search_Option_Defaults, // what a new panel starts with
}

Code_View_Open_Search_Options :: struct {
	mode:  Search_Panel_Mode, // custom panels only: nothing can be replaced here
	query: Maybe(string16), // nil: an open panel keeps its query, a new one starts with the selected text
}

// Every callback gets `data`. Elements a callback returns belong to the component, which destroys them when they are no
// longer shown, unless the host retained them. Strings must stay valid until other options are set.
Code_View_Options :: struct {
	using diff:                             Base_Diff_Options, // `collapsed` and `sticky_header` are not used; no .Custom separators
	line_hover_highlight:                   Line_Hover_Highlight,
	enable_token_interactions_on_whitespace: bool,
	enable_gutter_utility:                  bool,
	enable_line_selection:                  bool,
	controlled_selection:                   bool, // the host applies selections itself, with code_view_set_selected_lines
	item_metrics:                           Code_View_Item_Metrics,
	initial_scroll:                         Maybe(Code_View_Scroll_Anchor), // read once, on creation; waits until it can be reached
	pointer_events_on_scroll:               bool, // by default the code ignores the pointer while scrolling, which is faster
	smooth_scroll_settings:                 Maybe(Smooth_Scroll_Settings),
	sticky_headers:                         bool,
	layout:                                 Maybe(Code_View_Layout),
	search_options:                         Code_View_Search_Options,

	data:                                   rawptr,
	on_selected_lines_change:               proc(data: rawptr, selection: Maybe(Code_View_Line_Selection)),
	on_search_state_change:                 proc(data: rawptr, state: Maybe(Search_Panel_State)), // nil state: the panel closed
	// Find opened a collapsed item. `next_item` is already applied, with a new version: an owner that keeps its own items
	// records the change, or its next list collapses the item again.
	on_item_collapsed_change:               proc(data: rawptr, item, next_item: Code_View_Item),
	render_code_view_header:                proc(data: rawptr) -> ^dom.Element, // scrolls with the content, before the first item
	render_code_view_footer:                proc(data: rawptr) -> ^dom.Element,
	on_open_in_editor:                      proc(data: rawptr, target: Editor_Target, item: ^Code_View_Context_Item),

	render_custom_header:                   proc(data: rawptr, subject: Code_View_Subject, item: ^Code_View_Context_Item) -> ^dom.Node,
	render_header_prefix:                   proc(data: rawptr, subject: Code_View_Subject, item: ^Code_View_Context_Item) -> ^dom.Node,
	render_header_filename_suffix:          proc(data: rawptr, subject: Code_View_Subject, item: ^Code_View_Context_Item) -> ^dom.Node,
	render_header_metadata:                 proc(data: rawptr, subject: Code_View_Subject, item: ^Code_View_Context_Item) -> ^dom.Node,
	// Annotations of files have the side .Additions.
	render_annotation:                      proc(data: rawptr, annotation: Diff_Line_Annotation, subject: Code_View_Subject, item: ^Code_View_Context_Item) -> ^dom.Element,
	render_gutter_utility:                  proc(data: rawptr, item: ^Code_View_Context_Item) -> ^dom.Element,
	on_post_render:                         proc(data: rawptr, node: ^dom.Element, phase: Post_Render_Phase, item: ^Code_View_Context_Item),
	on_gutter_utility_click:                proc(data: rawptr, range: Selected_Line_Range, item: ^Code_View_Context_Item),
	on_line_click:                          proc(data: rawptr, props: Line_Event_Base_Props, event: ^dom.Event, item: ^Code_View_Context_Item),
	on_line_number_click:                   proc(data: rawptr, props: Line_Event_Base_Props, event: ^dom.Event, item: ^Code_View_Context_Item),
	on_line_enter:                          proc(data: rawptr, props: Line_Event_Base_Props, event: ^dom.Event, item: ^Code_View_Context_Item),
	on_line_leave:                          proc(data: rawptr, props: Line_Event_Base_Props, event: ^dom.Event, item: ^Code_View_Context_Item),
	on_token_click:                         proc(data: rawptr, props: Token_Event_Base, event: ^dom.Event, item: ^Code_View_Context_Item),
	on_token_enter:                         proc(data: rawptr, props: Token_Event_Base, event: ^dom.Event, item: ^Code_View_Context_Item),
	on_token_leave:                         proc(data: rawptr, props: Token_Event_Base, event: ^dom.Event, item: ^Code_View_Context_Item),
	on_line_selected:                       proc(data: rawptr, range: Maybe(Selected_Line_Range), item: ^Code_View_Context_Item),
	on_line_selection_start:                proc(data: rawptr, range: Maybe(Selected_Line_Range), item: ^Code_View_Context_Item),
	on_line_selection_change:               proc(data: rawptr, range: Maybe(Selected_Line_Range), item: ^Code_View_Context_Item),
	on_line_selection_end:                  proc(data: rawptr, range: Maybe(Selected_Line_Range), item: ^Code_View_Context_Item),
}

// One item of the list with its component. Valid until the item is removed.
Code_View_Context_Item :: struct {
	view:                      ^Code_View,
	item:                      Code_View_Item, // the view's own copy; read-only
	index:                     int,
	top:                       f64, // from the first item
	height:                    f64,
	element:                   ^dom.Element, // retained; nil while the item is off screen
	element_generation:        int,
	rendered_options_revision: int,
	updated:                   bool, // rendered in the current pass
	file:                      ^Virtualized_File, // one of the two
	diff:                      ^Virtualized_File_Diff,
}

@(private = "file")
Host_Element :: struct {
	element: ^dom.Element, // retained; nil without a callback
	render:  proc(data: rawptr) -> ^dom.Element, // what filled it last
	height:  f64,
}

@(private)
Pending_Scroll_Kind :: enum u8 {
	Anchor,
	Position,
	Line,
	Range,
	Item,
}

// Stays until the view has reached it: the destination is worked out again in every frame, because measuring moves it.
@(private)
Pending_Scroll_Target :: struct {
	kind:         Pending_Scroll_Kind,
	anchor:       Code_View_Scroll_Anchor,
	position:     f64,
	id:           string,
	line_number:  int,
	side:         Maybe(Selection_Side),
	range:        Selected_Line_Range,
	align:        Scroll_Align,
	offset:       f64,
	behavior:     Code_View_Scroll_Behavior,
	search_match: bool,
}

@(private = "file")
Scroll_Animation :: struct {
	position:       f64,
	velocity:       f64, // px/ms
	last_timestamp: f64,
}

@(private)
Code_View_Render_State :: struct {
	scroll_top:           f64, // -1: nothing rendered yet
	viewport_height:      f64,
	first_index:          int, // -1: no items rendered
	last_index:           int,
	sticky_height:        f64,
	sticky_top:           f64,
	sticky_bottom:        f64,
	// A render could not measure its rows because the root lost its layout. The next one measures everything rendered.
	measurements_pending: bool,
}

@(private = "file")
INITIAL_RENDER_STATE :: Code_View_Render_State {
	scroll_top    = -1,
	first_index   = -1,
	last_index    = -1,
	sticky_top    = -1,
	sticky_bottom = -1,
}

Code_View :: struct {
	doc:                      ^dom.Document,
	options:                  Code_View_Options, // read-only, see code_view_set_options
	pool:                     ^Worker_Pool_Manager, // may be nil
	items:                    [dynamic]^Code_View_Context_Item, // read-only
	id_to_item:               map[string]^Code_View_Context_Item,
	ids:                      map[string]string, // every id there ever was, owned: matches and anchors borrow them
	on_scroll:                base.Emitter(f64), // the scroll position, when the user or the view scrolled
	selected_lines:           Maybe(Code_View_Line_Selection),
	mounted_items:            base.Js_Set(^Code_View_Context_Item),
	layout_dirty_index:       Maybe(int),
	pending_layout_reset:     Maybe(Pending_Code_View_Layout_Reset),
	render_options_revision:  int,
	scroll_height:            f64, // of all items
	container_height:         f64, // -1: not set
	scroll_top:               f64,
	scroll_page_offset:       f64,
	scroll_dirty:             bool,
	height:                   f64,
	height_dirty:             bool,
	interaction_timer:        base.Timer,
	pointer_events_disabled:  bool,
	root_has_box:             Maybe(bool), // nil: unknown
	window_specs:             Virtual_Window_Specs,
	render_state:             Code_View_Render_State,
	item_metrics:             Virtual_File_Metrics,
	pending_scroll_target:    Maybe(Pending_Scroll_Target),
	pending_scroll_done:      Scroll_Done,
	pending_initial_scroll:   Maybe(Code_View_Scroll_Anchor),
	pending_layout_anchor:    Maybe(Code_View_Scroll_Anchor),
	should_fix_focus:         bool,
	scroll_animation:         Maybe(Scroll_Animation),
	root:                     ^dom.Element, // the scrolling element, retained; nil before setup
	resize_observer:          rawptr, // of dom, which does not export the type
	listeners:                [6]base.Disposable,
	search:                   Code_View_Search_Manager,
	container:                ^dom.Element, // these three are retained and live as long as the view
	sticky_container:         ^dom.Element,
	sticky_offset:            ^dom.Element,
	header:                   Host_Element,
	footer:                   Host_Element,
	element_pool:             [dynamic]^dom.Element, // retained containers of released items, with their style elements
	element_generation:       int, // containers of older generations have outdated styles
}

// Destroy it with code_view_destroy. Show it with code_view_setup. Pass one pool to all views; without one, highlighting
// blocks the main thread.
code_view_create :: proc(doc: ^dom.Document, options: Code_View_Options, pool: ^Worker_Pool_Manager = nil) -> ^Code_View {
	assert(options.hunk_separators != .Custom, "Code_View: custom hunk separators are not supported")
	heap := runtime.heap_allocator()
	cv := new(Code_View, heap)
	cv.doc, cv.options, cv.pool = doc, options, pool
	cv.items.allocator = heap
	cv.id_to_item.allocator = heap
	cv.ids.allocator = heap
	cv.element_pool.allocator = heap
	base.js_set_init(&cv.mounted_items, heap)
	cv.container_height = -1
	cv.scroll_dirty, cv.height_dirty = true, true
	cv.render_state = INITIAL_RENDER_STATE
	cv.item_metrics = resolve_metrics(options.item_metrics)
	if initial, ok := options.initial_scroll.?; ok do cv.pending_initial_scroll = own_anchor(cv, initial)
	code_view_search_manager_init(&cv.search, cv)

	cv.container = dom.node_retain(dom.create_element(doc, "div"))
	dom.style_set(cv.container, .Contain, "layout style")
	cv.sticky_offset = dom.node_retain(dom.create_element(doc, "div"))
	dom.style_set(cv.sticky_offset, .Contain, "layout size")
	cv.sticky_container = dom.node_retain(dom.create_element(doc, "div"))
	dom.style_set_css_text(cv.sticky_container, "position: sticky; width: 100%; contain: layout style inline-size; isolation: isolate; display: flex; flex-direction: column")
	dom.append_child(cv.container, cv.sticky_offset)
	dom.append_child(cv.container, cv.sticky_container)
	return cv
}

code_view_destroy :: proc(cv: ^Code_View) {
	if cv == nil do return
	code_view_clean_up(cv)
	code_view_search_manager_destroy(&cv.search)
	base.emitter_destroy(&cv.on_scroll)
	base.js_set_destroy(&cv.mounted_items)
	for el in ([?]^dom.Element{cv.sticky_offset, cv.sticky_container, cv.container}) {
		if el.parent != nil do dom.remove(el)
		dom.node_release(el)
	}
	heap := runtime.heap_allocator()
	for _, id in cv.ids do delete(id, heap)
	delete(cv.ids)
	delete(cv.id_to_item)
	delete(cv.items)
	delete(cv.element_pool)
	free(cv, heap)
}

@(private = "file")
resolve_metrics :: proc(m: Code_View_Item_Metrics) -> Virtual_File_Metrics {
	d := DEFAULT_CODE_VIEW_FILE_METRICS
	return {
		hunk_line_count = m.hunk_line_count.? or_else d.hunk_line_count,
		line_height = m.line_height.? or_else d.line_height,
		diff_header_height = m.diff_header_height.? or_else d.diff_header_height,
		hunk_separator_height = m.hunk_separator_height,
		spacing = m.spacing.? or_else d.spacing,
		padding_top = m.padding_top,
		padding_bottom = m.padding_bottom,
	}
}

@(private = "file")
intern_id :: proc(cv: ^Code_View, id: string) -> string {
	if known, ok := cv.ids[id]; ok do return known
	owned := strings.clone(id, runtime.heap_allocator())
	cv.ids[owned] = owned
	return owned
}

@(private = "file")
own_anchor :: proc(cv: ^Code_View, anchor: Code_View_Scroll_Anchor) -> Code_View_Scroll_Anchor {
	next := anchor
	next.id = anchor.type == .Position ? "" : intern_id(cv, anchor.id)
	return next
}

@(private = "file")
get_layout :: proc(cv: ^Code_View) -> Code_View_Layout {
	return cv.options.layout.? or_else DEFAULT_CODE_VIEW_LAYOUT
}

// From the top of the scrolled content to the first item.
@(private)
code_view_item_top_offset :: proc(cv: ^Code_View) -> f64 {
	return get_layout(cv).padding_top + cv.header.height
}

@(private = "file")
to_pixel :: proc(cv: ^Code_View, value: f64) -> f64 {return round_to_device_pixel(value, f64(cv.doc.scale))}

// ---------------------------------------------------------------------------------------------------------------------
// The component of an item

@(private = "file")
instance_height :: proc(ctx: ^Code_View_Context_Item) -> f64 {
	return ctx.diff != nil ? ctx.diff.height : ctx.file.height
}

@(private = "file")
instance_clean_up :: proc(ctx: ^Code_View_Context_Item, recycle: bool) {
	if ctx.diff != nil do file_diff_view_clean_up(&ctx.diff.view, recycle)
	else do file_view_clean_up(&ctx.file.view, recycle)
}

@(private = "file")
instance_set_selected_lines :: proc(ctx: ^Code_View_Context_Item, range: Maybe(Selected_Line_Range), options: Selection_Write_Options) {
	if ctx.diff != nil do file_diff_view_set_selected_lines(&ctx.diff.view, range, options)
	else do file_view_set_selected_lines(&ctx.file.view, range, options)
}

@(private = "file")
instance_update_layout :: proc(ctx: ^Code_View_Context_Item, reset: Maybe(Pending_Code_View_Layout_Reset)) -> f64 {
	if ctx.diff != nil do return virtualized_file_diff_update_code_view_layout(ctx.diff, ctx.item.file_diff, ctx.top, reset, ctx.item.diff_annotations)
	return virtualized_file_update_code_view_layout(ctx.file, ctx.item.file, ctx.top, reset, ctx.item.file_annotations)
}

@(private = "file")
instance_sticky_specs :: proc(ctx: ^Code_View_Context_Item, window: Maybe(Virtual_Window_Specs)) -> (Sticky_Specs, bool) {
	if ctx.diff != nil do return virtualized_file_diff_get_advanced_sticky_specs(ctx.diff, window)
	return virtualized_file_get_advanced_sticky_specs(ctx.file, window)
}

@(private = "file")
instance_line_position :: proc(ctx: ^Code_View_Context_Item, line_number: int, side: Maybe(Selection_Side)) -> (top, height: f64, ok: bool) {
	if ctx.diff != nil do return virtualized_file_diff_get_line_position(ctx.diff, line_number, side.? or_else .Additions)
	return virtualized_file_get_line_position(ctx.file, line_number)
}

@(private = "file")
instance_render :: proc(ctx: ^Code_View_Context_Item, container: ^dom.Element, force: bool) -> bool {
	if ctx.diff != nil {
		return virtualized_file_diff_render(ctx.diff, {defer_managers = true, container = container, file_diff = ctx.item.file_diff, force_render = force, line_annotations = ctx.item.diff_annotations})
	}
	return virtualized_file_render(ctx.file, {defer_managers = true, container = container, file = ctx.item.file, force_render = force, line_annotations = ctx.item.file_annotations})
}

@(private = "file")
context_of :: proc(instance: Virtualized_Instance) -> ^Code_View_Context_Item {
	data: rawptr
	switch i in instance {
	case ^Virtualized_File: data = i.options.data
	case ^Virtualized_File_Diff: data = i.options.data
	}
	return (^Code_View_Context_Item)(data)
}

@(private = "file")
Range_Proc :: proc(data: rawptr, range: Maybe(Selected_Line_Range), item: ^Code_View_Context_Item)

// The items' options are the view's, with callbacks that add the item.
@(private = "file")
item_interaction_options :: proc(ctx: ^Code_View_Context_Item) -> Interaction_Options {
	Item :: ^Code_View_Context_Item
	o := &ctx.view.options
	i := Interaction_Options {
		line_hover_highlight                    = o.line_hover_highlight,
		enable_token_interactions_on_whitespace = o.enable_token_interactions_on_whitespace,
		enable_gutter_utility                   = o.enable_gutter_utility,
		enable_line_selection                   = o.enable_line_selection,
		controlled_selection                    = o.controlled_selection,
		data                                    = ctx,
		on_line_selected                        = proc(data: rawptr, range: Maybe(Selected_Line_Range)) {report_selection(Item(data), range, Item(data).view.options.on_line_selected)},
		on_line_selection_start                 = proc(data: rawptr, range: Maybe(Selected_Line_Range)) {report_selection(Item(data), range, Item(data).view.options.on_line_selection_start)},
		on_line_selection_change                = proc(data: rawptr, range: Maybe(Selected_Line_Range)) {report_selection(Item(data), range, Item(data).view.options.on_line_selection_change)},
		on_line_selection_end                   = proc(data: rawptr, range: Maybe(Selected_Line_Range)) {report_selection(Item(data), range, Item(data).view.options.on_line_selection_end)},
	}
	if o.on_gutter_utility_click != nil do i.on_gutter_utility_click = proc(data: rawptr, range: Selected_Line_Range) {
		view_options := &Item(data).view.options
		view_options.on_gutter_utility_click(view_options.data, range, Item(data))
	}
	if o.on_line_click != nil do i.on_line_click = proc(data: rawptr, props: Line_Event_Base_Props, event: ^dom.Event) {
		view_options := &Item(data).view.options
		view_options.on_line_click(view_options.data, props, event, Item(data))
	}
	if o.on_line_number_click != nil do i.on_line_number_click = proc(data: rawptr, props: Line_Event_Base_Props, event: ^dom.Event) {
		view_options := &Item(data).view.options
		view_options.on_line_number_click(view_options.data, props, event, Item(data))
	}
	if o.on_line_enter != nil do i.on_line_enter = proc(data: rawptr, props: Line_Event_Base_Props, event: ^dom.Event) {
		view_options := &Item(data).view.options
		view_options.on_line_enter(view_options.data, props, event, Item(data))
	}
	if o.on_line_leave != nil do i.on_line_leave = proc(data: rawptr, props: Line_Event_Base_Props, event: ^dom.Event) {
		view_options := &Item(data).view.options
		view_options.on_line_leave(view_options.data, props, event, Item(data))
	}
	if o.on_token_click != nil do i.on_token_click = proc(data: rawptr, props: Token_Event_Base, event: ^dom.Event) {
		view_options := &Item(data).view.options
		view_options.on_token_click(view_options.data, props, event, Item(data))
	}
	if o.on_token_enter != nil do i.on_token_enter = proc(data: rawptr, props: Token_Event_Base, event: ^dom.Event) {
		view_options := &Item(data).view.options
		view_options.on_token_enter(view_options.data, props, event, Item(data))
	}
	if o.on_token_leave != nil do i.on_token_leave = proc(data: rawptr, props: Token_Event_Base, event: ^dom.Event) {
		view_options := &Item(data).view.options
		view_options.on_token_leave(view_options.data, props, event, Item(data))
	}
	return i
}

@(private = "file")
report_selection :: proc(ctx: ^Code_View_Context_Item, range: Maybe(Selected_Line_Range), callback: Range_Proc) {
	cv := ctx.view
	selection: Maybe(Code_View_Line_Selection)
	if r, ok := range.?; ok do selection = Code_View_Line_Selection{ctx.item.id, r}
	if !cv.options.controlled_selection {
		current, selected := cv.selected_lines.?
		if selection != nil || selected && current.id == ctx.item.id do code_view_set_selected_lines(cv, selection, {silent = true})
	}
	if cv.options.on_selected_lines_change != nil do cv.options.on_selected_lines_change(cv.options.data, selection)
	if callback != nil do callback(cv.options.data, range, ctx)
}

@(private = "file")
Header_Proc :: proc(data: rawptr, subject: Code_View_Subject, item: ^Code_View_Context_Item) -> ^dom.Node

@(private = "file")
call_header :: proc(data: rawptr, render: Header_Proc, subject: Code_View_Subject) -> ^dom.Node {
	ctx := (^Code_View_Context_Item)(data)
	return render(ctx.view.options.data, subject, ctx)
}

@(private = "file")
render_gutter_utility :: proc(data: rawptr) -> ^dom.Element {
	ctx := (^Code_View_Context_Item)(data)
	return ctx.view.options.render_gutter_utility(ctx.view.options.data, ctx)
}

@(private = "file")
report_post_render :: proc(data: rawptr, node: ^dom.Element, phase: Post_Render_Phase) {
	ctx := (^Code_View_Context_Item)(data)
	ctx.view.options.on_post_render(ctx.view.options.data, node, phase, ctx)
}

@(private = "file")
open_in_editor :: proc(data: rawptr, target: Editor_Target) {
	ctx := (^Code_View_Context_Item)(data)
	ctx.view.options.on_open_in_editor(ctx.view.options.data, target, ctx)
}

@(private = "file")
file_options :: proc(ctx: ^Code_View_Context_Item) -> File_View_Options {
	Item :: ^Code_View_Context_Item
	o := &ctx.view.options
	f := File_View_Options {
		code        = o.code,
		interaction = item_interaction_options(ctx),
	}
	f.collapsed, f.sticky_header = ctx.item.collapsed, o.sticky_headers
	if o.render_custom_header != nil do f.render_custom_header = proc(data: rawptr, file: ^File_Contents) -> ^dom.Node {return call_header(data, Item(data).view.options.render_custom_header, {file = file})}
	if o.render_header_prefix != nil do f.render_header_prefix = proc(data: rawptr, file: ^File_Contents) -> ^dom.Node {return call_header(data, Item(data).view.options.render_header_prefix, {file = file})}
	if o.render_header_filename_suffix != nil do f.render_header_filename_suffix = proc(data: rawptr, file: ^File_Contents) -> ^dom.Node {return call_header(data, Item(data).view.options.render_header_filename_suffix, {file = file})}
	if o.render_header_metadata != nil do f.render_header_metadata = proc(data: rawptr, file: ^File_Contents) -> ^dom.Node {return call_header(data, Item(data).view.options.render_header_metadata, {file = file})}
	if o.render_annotation != nil do f.render_annotation = proc(data: rawptr, annotation: Line_Annotation, file: ^File_Contents) -> ^dom.Element {
		view_options := &Item(data).view.options
		return view_options.render_annotation(view_options.data, {side = .Additions, line_number = annotation.line_number, metadata = annotation.metadata}, {file = file}, Item(data))
	}
	if o.render_gutter_utility != nil do f.render_gutter_utility = render_gutter_utility
	if o.on_post_render != nil do f.on_post_render = report_post_render
	if o.on_open_in_editor != nil do f.on_open_in_editor = open_in_editor
	return f
}

@(private = "file")
diff_options :: proc(ctx: ^Code_View_Context_Item) -> File_Diff_View_Options {
	Item :: ^Code_View_Context_Item
	o := &ctx.view.options
	d := File_Diff_View_Options {
		diff        = o.diff,
		interaction = item_interaction_options(ctx),
	}
	d.collapsed, d.sticky_header = ctx.item.collapsed, o.sticky_headers
	if o.render_custom_header != nil do d.render_custom_header = proc(data: rawptr, diff: ^File_Diff_Metadata) -> ^dom.Node {return call_header(data, Item(data).view.options.render_custom_header, {diff = diff})}
	if o.render_header_prefix != nil do d.render_header_prefix = proc(data: rawptr, diff: ^File_Diff_Metadata) -> ^dom.Node {return call_header(data, Item(data).view.options.render_header_prefix, {diff = diff})}
	if o.render_header_filename_suffix != nil do d.render_header_filename_suffix = proc(data: rawptr, diff: ^File_Diff_Metadata) -> ^dom.Node {return call_header(data, Item(data).view.options.render_header_filename_suffix, {diff = diff})}
	if o.render_header_metadata != nil do d.render_header_metadata = proc(data: rawptr, diff: ^File_Diff_Metadata) -> ^dom.Node {return call_header(data, Item(data).view.options.render_header_metadata, {diff = diff})}
	if o.render_annotation != nil do d.render_annotation = proc(data: rawptr, annotation: Diff_Line_Annotation, diff: ^File_Diff_Metadata) -> ^dom.Element {
		view_options := &Item(data).view.options
		return view_options.render_annotation(view_options.data, annotation, {diff = diff}, Item(data))
	}
	if o.render_gutter_utility != nil do d.render_gutter_utility = render_gutter_utility
	if o.on_post_render != nil do d.on_post_render = report_post_render
	if o.on_open_in_editor != nil do d.on_open_in_editor = open_in_editor
	return d
}

@(private = "file")
sync_item_options :: proc(ctx: ^Code_View_Context_Item) {
	if ctx.diff != nil do file_diff_view_store_options(&ctx.diff.view, diff_options(ctx))
	else do file_view_store_options(&ctx.file.view, file_options(ctx))
}

@(private = "file")
set_item :: proc(ctx: ^Code_View_Context_Item, input: Code_View_Item) {
	heap := runtime.heap_allocator()
	assert(input.type == .File ? input.file != nil : input.file_diff != nil, "Code_View: an item needs a file or a diff")
	old := ctx.item
	ctx.item = input
	ctx.item.id = intern_id(ctx.view, input.id)
	ctx.item.file = file_contents_retain(input.file)
	ctx.item.file_diff = file_diff_retain(input.file_diff)
	ctx.item.file_annotations = slice.clone(input.file_annotations, heap)
	ctx.item.diff_annotations = slice.clone(input.diff_annotations, heap)
	free_item(old)
}

@(private = "file")
free_item :: proc(item: Code_View_Item) {
	heap := runtime.heap_allocator()
	file_contents_release(item.file)
	file_diff_release(item.file_diff)
	delete(item.file_annotations, heap)
	delete(item.diff_annotations, heap)
}

@(private = "file")
create_item :: proc(cv: ^Code_View, input: Code_View_Item, index: int, top: f64) -> ^Code_View_Context_Item {
	ctx := new(Code_View_Context_Item, runtime.heap_allocator())
	ctx.view = cv
	ctx.index, ctx.top = index, top
	ctx.rendered_options_revision = cv.render_options_revision
	set_item(ctx, input)
	if input.type == .Diff do ctx.diff = virtualized_file_diff_create(cv.doc, diff_options(ctx), {advanced = cv}, cv.item_metrics, cv.pool)
	else do ctx.file = virtualized_file_create(cv.doc, file_options(ctx), {advanced = cv}, cv.item_metrics, cv.pool)
	return ctx
}

// Ends an item that is no longer in the list. A callback of the item can be what removed it, so its memory goes later.
@(private = "file")
discard_item :: proc(ctx: ^Code_View_Context_Item) {
	instance_clean_up(ctx, false)
	base.queue_microtask(ctx, proc(data: rawptr) {
		item := (^Code_View_Context_Item)(data)
		if item.diff != nil do virtualized_file_diff_destroy(item.diff)
		else do virtualized_file_destroy(item.file)
		free_item(item.item)
		free(item, runtime.heap_allocator())
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Header and footer

// Creates, fills or removes a host element to match its callback. True when its content changed, so that it is measured.
@(private = "file")
reconcile_host :: proc(cv: ^Code_View, host: ^Host_Element, render: proc(data: rawptr) -> ^dom.Element, header: bool) -> bool {
	if cv.root == nil do return false
	if render == nil {
		if host.element == nil do return false
		drop_host(cv, host)
		return false
	}
	if host.element != nil && host.render == render do return false
	if host.element == nil {
		host.element = dom.node_retain(create_div(cv.doc, header ? CODE_VIEW_HEADER_ATTRIBUTE : CODE_VIEW_FOOTER_ATTRIBUTE))
		// Margins of the content must not collapse through the host, or its measured height would miss them.
		dom.style_set(host.element, .Display, "flow-root")
		if header do dom.insert_before(cv.container.parent, host.element, cv.container)
		else do dom.insert_after(cv.container, host.element)
		if cv.resize_observer != nil do dom.resize_observe(auto_cast cv.resize_observer, host.element, true)
	}
	if content := render(cv.options.data); content != nil do dom.replace_children(host.element, content)
	else do dom.clear_children(host.element)
	host.render = render
	return true
}

@(private = "file")
drop_host :: proc(cv: ^Code_View, host: ^Host_Element) {
	if host.element == nil do return
	if cv.resize_observer != nil do dom.resize_unobserve(auto_cast cv.resize_observer, host.element)
	if host.element.parent != nil do dom.remove(host.element)
	dom.node_release(host.element)
	host.element, host.render = nil, nil
	set_host_height(cv, host, 0)
}

@(private = "file")
set_host_height :: proc(cv: ^Code_View, host: ^Host_Element, height: f64) {
	if host.height == height do return
	host.height = height
	cv.scroll_dirty = true
}

// The element that holds the host's header, or nil.
code_view_get_header_element :: proc(cv: ^Code_View) -> ^dom.Element {return cv.header.element}
code_view_get_footer_element :: proc(cv: ^Code_View) -> ^dom.Element {return cv.footer.element}

// ---------------------------------------------------------------------------------------------------------------------
// Setup

// Shows the view in `root`, a scrolling element of the host.
code_view_setup :: proc(cv: ^Code_View, root: ^dom.Element) {
	assert(cv.root == nil, "Code_View: already set up")
	if cv.pool != nil do worker_pool_manager_subscribe_to_theme_changes(cv.pool, {cv, handle_theme_change})
	cv.root = dom.node_retain(root)
	if !dom.has_attribute(root, "tabindex") do dom.set_attribute(root, "tabindex", "-1")
	sync_layout(cv)
	dom.append_child(root, cv.container)
	cv.scroll_dirty, cv.height_dirty = true, true

	cv.resize_observer = dom.resize_observer_create(cv.doc, cv, handle_resize)
	dom.resize_observe(auto_cast cv.resize_observer, cv.sticky_container)
	dom.resize_observe(auto_cast cv.resize_observer, root, true)
	cv.listeners = {
		dom.add_listener(root, .Scroll, cv, handle_scroll, {passive = true}),
		// Any scrolling by the user ends a programmatic scroll. The pointer covers the scrollbar.
		dom.add_listener(root, .Wheel, cv, handle_user_input, {passive = true}),
		dom.add_listener(root, .Pointer_Down, cv, handle_user_input, {passive = true}),
		dom.add_listener(root, .Key_Down, &cv.search, code_view_search_manager_handle_key_down, {capture = true}),
		dom.add_listener(root, .Key_Down, cv, handle_user_input, {passive = true}),
		{},
	}
	code_view_render(cv, true)
}

@(private = "file")
sync_layout :: proc(cv: ^Code_View) {
	layout := get_layout(cv)
	dom.style_set_px(cv.sticky_container, .Gap, layout.gap)
	dom.style_set_px(cv.container, .Margin_Top, layout.padding_top)
	dom.style_set_px(cv.container, .Margin_Bottom, layout.padding_bottom)
}

// Removes all items and forgets the scroll position and the selection.
code_view_reset :: proc(cv: ^Code_View) {
	dequeue_render(cv, compute_and_render)
	cancel_theme_wait(cv)
	code_view_search_manager_close_in_place(&cv.search)
	restore_scroll_interactions(cv)
	release_all_items(cv)
	cv.selected_lines = nil
	discarded := cv.items
	cv.items = make([dynamic]^Code_View_Context_Item, runtime.heap_allocator())
	clear(&cv.id_to_item)
	for ctx in discarded do discard_item(ctx)
	delete(discarded)
	cv.layout_dirty_index = nil
	cv.pending_layout_reset = nil
	dom.clear_children(cv.sticky_container)
	dom.style_remove(cv.sticky_offset, .Height)
	dom.style_remove(cv.container, .Height)
	cv.container_height = -1
	cv.window_specs = {}
	cv.pending_layout_anchor = nil
	code_view_cancel_scroll(cv)
	cv.should_fix_focus = false
	cv.height, cv.scroll_top, cv.scroll_page_offset, cv.scroll_height = 0, 0, 0, 0
	cv.scroll_dirty, cv.height_dirty = true, true
	cv.render_state = INITIAL_RENDER_STATE
}

// Resets the view and takes it out of its root. It can be set up again.
code_view_clean_up :: proc(cv: ^Code_View) {
	code_view_reset(cv)
	dequeue_render(cv, compute_and_render)
	clear_element_pool(cv)
	restore_scroll_interactions(cv)
	if cv.pool != nil do worker_pool_manager_unsubscribe_to_theme_changes(cv.pool, cv)
	drop_host(cv, &cv.header)
	drop_host(cv, &cv.footer)
	if cv.resize_observer != nil do dom.resize_observer_destroy(auto_cast cv.resize_observer)
	cv.resize_observer = nil
	cv.root_has_box = nil
	for &l in cv.listeners do base.dispose(&l)
	if cv.container.parent != nil do dom.remove(cv.container)
	if cv.root != nil do dom.node_release(cv.root)
	cv.root = nil
	code_view_search_manager_clear_theme(&cv.search)
}

// ---------------------------------------------------------------------------------------------------------------------
// Elements of items

@(private = "file")
element_pool_limit :: proc(cv: ^Code_View) -> int {
	// About as many as fit on screen when all files are collapsed.
	viewport := code_view_get_height(cv) + OVERSCROLL_SIZE * 2
	return max(8, int(math.ceil(viewport / max(cv.item_metrics.diff_header_height, 10))) + 1)
}

@(private = "file")
clear_element_pool :: proc(cv: ^Code_View) {
	for el in cv.element_pool do dom.node_release(el)
	clear(&cv.element_pool)
}

@(private = "file")
invalidate_element_pool :: proc(cv: ^Code_View) {
	cv.element_generation += 1
	clear_element_pool(cv)
}

@(private = "file")
release_all_items :: proc(cv: ^Code_View) {
	cursor: base.Js_Map_Cursor
	for ctx in base.js_set_next(&cv.mounted_items, &cursor) do release_rendered_item(ctx)
}

// Takes an item off the screen. Its container goes to the pool with the style elements, which are the same for all items.
@(private = "file")
release_rendered_item :: proc(ctx: ^Code_View_Context_Item) {
	cv := ctx.view
	el := ctx.element
	if el != nil && dom.contains_composed(el, dom.active_element(cv.doc)) do cv.should_fix_focus = true
	instance_clean_up(ctx, true)
	if el == nil do return
	ctx.element = nil
	base.js_set_delete(&cv.mounted_items, ctx)
	if el.parent != nil do dom.remove(el)
	if root := dom.shadow_root(el); root != nil {
		for child := root.first; child != nil; {
			next := child.next
			keep := child.kind == .Element && (is_tag(child, "svg") || is_tag(child, "style"))
			if !keep do dom.destroy(child)
			child = next
		}
	}
	dom.clear_children(el)
	if ctx.element_generation == cv.element_generation && len(cv.element_pool) < element_pool_limit(cv) do append(&cv.element_pool, el)
	else do dom.node_release(el)
}

// Keeps the keyboard in the view when the element that had the focus was released.
@(private = "file")
fix_container_focus :: proc(cv: ^Code_View) {
	if !cv.should_fix_focus do return
	cv.should_fix_focus = false
	if cv.root != nil do dom.focus(cv.root, prevent_scroll = true)
}

// ---------------------------------------------------------------------------------------------------------------------
// Items

// nil when there is no such item.
code_view_get_item :: proc(cv: ^Code_View, id: string) -> ^Code_View_Context_Item {
	return cv.id_to_item[id]
}

// The items that have elements, in order.
code_view_get_rendered_items :: proc(cv: ^Code_View, allocator := context.allocator) -> []^Code_View_Context_Item {
	rendered := make([dynamic]^Code_View_Context_Item, allocator)
	s := &cv.render_state
	if s.first_index >= 0 do for i in s.first_index ..= min(s.last_index, len(cv.items) - 1) do if cv.items[i].element != nil do append(&rendered, cv.items[i])
	return rendered[:]
}

// Replaces the item with the same id. Nothing happens unless its version differs, so change the version with the content.
code_view_update_item :: proc(cv: ^Code_View, input: Code_View_Item) -> bool {
	ctx := cv.id_to_item[input.id]
	if ctx == nil {
		log.errorf("Code_View: cannot update the unknown item %q", input.id)
		return false
	}
	if !sync_item(ctx, input) do return false
	mark_item_layout_dirty(ctx)
	cv.scroll_dirty = true
	code_view_render(cv)
	sync_selection(cv)
	code_view_search_manager_rescan_item(&cv.search, ctx.item.id)
	return true
}

code_view_update_item_id :: proc(cv: ^Code_View, old_id, new_id: string) -> bool {
	if old_id == new_id do return true
	ctx := cv.id_to_item[old_id]
	if ctx == nil {
		log.errorf("Code_View: cannot rename the unknown item %q", old_id)
		return false
	}
	if new_id in cv.id_to_item {
		log.errorf("Code_View: there is already an item %q", new_id)
		return false
	}
	previous, next := ctx.item.id, intern_id(cv, new_id)
	delete_key(&cv.id_to_item, previous)
	ctx.item.id = next
	cv.id_to_item[next] = ctx
	if selection, ok := &cv.selected_lines.?; ok && selection.id == previous {
		selection.id = next
		if cv.options.on_selected_lines_change != nil do cv.options.on_selected_lines_change(cv.options.data, cv.selected_lines)
	}
	if target, ok := &cv.pending_scroll_target.?; ok {
		if target.id == previous do target.id = next
		if target.anchor.id == previous do target.anchor.id = next
	}
	if anchor, ok := &cv.pending_initial_scroll.?; ok && anchor.id == previous do anchor.id = next
	if anchor, ok := &cv.pending_layout_anchor.?; ok && anchor.id == previous do anchor.id = next
	code_view_search_manager_rename_item(&cv.search, previous, next)
	code_view_render(cv)
	return true
}

code_view_add_item :: proc(cv: ^Code_View, input: Code_View_Item) {
	inputs := [1]Code_View_Item{input}
	code_view_add_items(cv, inputs[:])
}

// Appends items. The view keeps references to their files and diffs, which must be managed (storage.odin), and copies the
// rest. Ids must be unique.
code_view_add_items :: proc(cv: ^Code_View, inputs: []Code_View_Item) {
	append_items(cv, inputs, true)
	sync_selection(cv)
	code_view_search_manager_add_items(&cv.search, len(inputs))
}

code_view_remove_item :: proc(cv: ^Code_View, id: string) -> bool {
	ctx := cv.id_to_item[id]
	if ctx == nil {
		log.errorf("Code_View: cannot remove the unknown item %q", id)
		return false
	}
	next := make([dynamic]Code_View_Item, 0, len(cv.items), context.temp_allocator)
	for item in cv.items do if item != ctx do append(&next, item.item)
	code_view_search_manager_remove_item(&cv.search, ctx.item.id)
	replace_items(cv, next[:])
	return true
}

// Replaces the list. Items that stay keep their components; one with a new version is updated.
code_view_set_items :: proc(cv: ^Code_View, items: []Code_View_Item) {
	code_view_search_manager_invalidate_scan(&cv.search)
	replace_items(cv, items)
}

@(private = "file")
replace_items :: proc(cv: ^Code_View, items: []Code_View_Item) {
	if len(cv.items) == 0 do append_items(cv, items, true)
	else if !try_append_items(cv, items) do reconcile_items(cv, items)
	sync_selection(cv)
	code_view_search_manager_mark_matches_dirty(&cv.search)
}

@(private = "file")
append_items :: proc(cv: ^Code_View, inputs: []Code_View_Item, render: bool) {
	if len(inputs) == 0 do return
	gap := get_layout(cv).gap
	next_top := len(cv.items) == 0 ? 0 : cv.scroll_height + gap
	appended_top := next_top
	for input in inputs {
		assert(input.id not_in cv.id_to_item, "Code_View: duplicate item id")
		ctx := create_item(cv, input, len(cv.items), next_top)
		append(&cv.items, ctx)
		cv.id_to_item[ctx.item.id] = ctx
		instance_clean_up(ctx, true)
		ctx.height = instance_update_layout(ctx, nil)
		next_top += ctx.height + gap
	}
	cv.scroll_height = next_top - gap
	cv.scroll_dirty = true
	if !render do return
	if can_skip_render_for_append(cv, appended_top) do sync_container_height(cv)
	else do code_view_render(cv)
}

@(private = "file")
can_skip_render_for_append :: proc(cv: ^Code_View, appended_top: f64) -> bool {
	_, has_initial := ready_initial_scroll(cv)
	return(
		cv.root != nil &&
		cv.render_state.first_index != -1 &&
		!has_initial &&
		cv.pending_scroll_target == nil &&
		cv.scroll_animation == nil &&
		cv.layout_dirty_index == nil &&
		appended_top > cv.window_specs.bottom \
	)
}

// Handles the common case of a new list that only continues the old one.
@(private = "file")
try_append_items :: proc(cv: ^Code_View, items: []Code_View_Item) -> bool {
	if len(items) <= len(cv.items) do return false
	for ctx, i in cv.items do if ctx.item.id != items[i].id || ctx.item.type != items[i].type do return false
	for ctx, i in cv.items do if sync_item(ctx, items[i]) do mark_layout_dirty(cv, i)
	append_items(cv, items[len(cv.items):], false)
	cv.scroll_dirty = true
	code_view_render(cv)
	return true
}

@(private = "file")
reconcile_items :: proc(cv: ^Code_View, items: []Code_View_Item) {
	heap := runtime.heap_allocator()
	next_items := make([dynamic]^Code_View_Context_Item, 0, len(items), heap)
	next_ids := make(map[string]^Code_View_Context_Item, heap)
	first_dirty: Maybe(int)
	mark :: proc(first: ^Maybe(int), index: int) {first^ = min(first.? or_else index, index)}
	kept := 0
	for input, index in items {
		assert(input.id not_in next_ids, "Code_View: duplicate item id")
		ctx := cv.id_to_item[input.id]
		if ctx != nil && ctx.item.type == input.type {
			kept += 1
			if sync_item(ctx, input) do mark(&first_dirty, index)
		} else {
			ctx = create_item(cv, input, index, 0)
			mark(&first_dirty, index)
		}
		if index >= len(cv.items) || cv.items[index] != ctx do mark(&first_dirty, index)
		append(&next_items, ctx)
		next_ids[ctx.item.id] = ctx
	}
	removed_any := kept < len(cv.items)
	if first_dirty == nil && !removed_any {
		delete(next_items)
		delete(next_ids)
		return
	}
	// While the old order still holds: anchors can pass over the items that go.
	capture_pending_layout_anchor(cv, &next_ids)

	removed := make([dynamic]^Code_View_Context_Item, context.temp_allocator)
	for ctx in cv.items do if next_ids[ctx.item.id] != ctx {
		append(&removed, ctx)
		release_rendered_item(ctx)
	}
	if removed_any do mark(&first_dirty, max(len(next_items) - 1, 0))
	delete(cv.items)
	delete(cv.id_to_item)
	cv.items, cv.id_to_item = next_items, next_ids
	for ctx, index in cv.items do ctx.index = index
	if cv.render_state.first_index >= len(cv.items) do cv.render_state = INITIAL_RENDER_STATE
	else if cv.render_state.last_index >= len(cv.items) do cv.render_state.last_index = len(cv.items) - 1

	mark_layout_dirty(cv, first_dirty.?)
	cv.scroll_dirty = true
	code_view_render(cv)
	for ctx in removed do discard_item(ctx)
}

// Takes over the input when its version differs. The same version keeps the item as it is, so that changes made here stay
// until the owner publishes a newer version.
@(private = "file")
sync_item :: proc(ctx: ^Code_View_Context_Item, input: Code_View_Item) -> bool {
	assert(ctx.item.type == input.type, "Code_View: an item cannot change its type")
	if ctx.item.version == input.version do return false
	collapsed := ctx.item.collapsed
	set_item(ctx, input)
	if collapsed != input.collapsed do sync_item_options(ctx)
	ctx.rendered_options_revision = -1
	return true
}

@(private = "file")
mark_layout_dirty :: proc(cv: ^Code_View, index: int) {
	cv.layout_dirty_index = min(cv.layout_dirty_index.? or_else index, index)
}

@(private = "file")
mark_item_layout_dirty :: proc(ctx: ^Code_View_Context_Item) {
	assert(ctx.index < len(ctx.view.items) && ctx.view.items[ctx.index] == ctx, "Code_View: the item is not in the list")
	mark_layout_dirty(ctx.view, ctx.index)
}

// A component changed by itself: its highlight arrived, a hunk was expanded or its files were loaded.
@(private)
code_view_instance_changed :: proc(cv: ^Code_View, instance: Virtualized_Instance, layout_dirty: bool) {
	ctx := context_of(instance)
	if layout_dirty do mark_item_layout_dirty(ctx)
	code_view_search_manager_rescan_item(&cv.search, ctx.item.id)
	code_view_render(cv)
}

@(private)
code_view_get_window_specs :: proc(cv: ^Code_View) -> Virtual_Window_Specs {return cv.window_specs}

@(private)
code_view_get_local_top_for_instance :: proc(cv: ^Code_View, instance: Virtualized_Instance) -> f64 {return context_of(instance).top}

// ---------------------------------------------------------------------------------------------------------------------
// Options and theme

@(private = "file")
handle_theme_change :: proc(data: rawptr) {
	cv := (^Code_View)(data)
	invalidate_element_pool(cv)
	code_view_search_manager_invalidate_theme(&cv.search)
	cv.render_options_revision += 1
	code_view_render(cv)
}

// The pool's theme goes before the option.
@(private)
code_view_get_theme :: proc(cv: ^Code_View) -> Themes_Type {
	return effective_theme(cv.pool != nil ? worker_pool_manager_get_render_options(cv.pool).theme : cv.options.theme)
}

code_view_set_options :: proc(cv: ^Code_View, options: Code_View_Options) {
	assert(options.hunk_separators != .Custom, "Code_View: custom hunk separators are not supported")
	capture_pending_layout_anchor(cv)
	previous := cv.options
	previous_layout, previous_metrics := get_layout(cv), cv.item_metrics
	theme_changed := !are_themes_equal(effective_theme(previous.theme), effective_theme(options.theme)) || previous.theme_type != options.theme_type
	if theme_changed do code_view_search_manager_invalidate_theme(&cv.search)
	if theme_changed || previous.unsafe_css != options.unsafe_css do invalidate_element_pool(cv)
	cv.options = options
	cv.item_metrics = resolve_metrics(options.item_metrics)
	metrics_changed := previous_metrics != cv.item_metrics
	layout_changed := previous_layout != get_layout(cv)
	if layout_changed do sync_layout(cv)

	estimate_changed :=
		previous.disable_file_header != options.disable_file_header ||
		previous.hunk_separators != options.hunk_separators ||
		previous.expand_unchanged != options.expand_unchanged ||
		(previous.collapsed_context_threshold.? or_else DEFAULT_COLLAPSED_CONTEXT_THRESHOLD) != (options.collapsed_context_threshold.? or_else DEFAULT_COLLAPSED_CONTEXT_THRESHOLD)
	item_layout_changed :=
		metrics_changed ||
		estimate_changed ||
		previous.overflow != options.overflow ||
		previous.disable_line_numbers != options.disable_line_numbers ||
		previous.unsafe_css != options.unsafe_css ||
		previous.diff_style != options.diff_style ||
		previous.diff_indicators != options.diff_indicators
	if item_layout_changed {
		pending := cv.pending_layout_reset.? or_else {}
		cv.pending_layout_reset = Pending_Code_View_Layout_Reset {
			metrics                        = metrics_changed ? cv.item_metrics : pending.metrics,
			reset_file_layout_cache        = true,
			reset_diff_layout_cache        = true,
			includes_estimated_diff_heights = pending.includes_estimated_diff_heights || metrics_changed || estimate_changed,
		}
	}
	if layout_changed || item_layout_changed {
		mark_layout_dirty(cv, 0)
		cv.scroll_dirty = true
	}
	if previous != options {
		cv.render_options_revision += 1
		for ctx in cv.items do sync_item_options(ctx)
	}
	// An empty view can still have a panel, header or footer to update.
	hosts_changed := previous.render_code_view_header != options.render_code_view_header || previous.render_code_view_footer != options.render_code_view_footer
	if len(cv.items) > 0 || hosts_changed || theme_changed do code_view_render(cv)
	code_view_search_manager_options_changed(&cv.search, &previous, &cv.options)
}

// ---------------------------------------------------------------------------------------------------------------------
// Selection and search

// Selects lines of one item, or nothing.
code_view_set_selected_lines :: proc(cv: ^Code_View, selection: Maybe(Code_View_Line_Selection), options := Selection_Write_Options{}) {
	previous, had := cv.selected_lines.?
	next, has := selection.?
	if had == has && (!has || previous == next) do return
	// Another item's selection goes first; the same item replaces its own.
	if had && (!has || previous.id != next.id) do if ctx := cv.id_to_item[previous.id]; ctx != nil do instance_set_selected_lines(ctx, nil, {silent = true})
	if !has {
		cv.selected_lines = nil
		return
	}
	next.id = intern_id(cv, next.id)
	cv.selected_lines = next
	if ctx := cv.id_to_item[next.id]; ctx != nil do instance_set_selected_lines(ctx, next.range, options)
}

code_view_get_selected_lines :: proc(cv: ^Code_View) -> Maybe(Code_View_Line_Selection) {return cv.selected_lines}

code_view_clear_selected_lines :: proc(cv: ^Code_View, options := Selection_Write_Options{}) {code_view_set_selected_lines(cv, nil, options)}

@(private = "file")
sync_selection :: proc(cv: ^Code_View) {
	selection, ok := cv.selected_lines.?
	if !ok do return
	if ctx := cv.id_to_item[selection.id]; ctx != nil {
		instance_set_selected_lines(ctx, selection.range, {silent = true})
		return
	}
	cv.selected_lines = nil
	if cv.options.on_selected_lines_change != nil do cv.options.on_selected_lines_change(cv.options.data, nil)
}

// Opens the find panel, or focuses an open one, as cmd+F does.
code_view_open_search :: proc(cv: ^Code_View, options := Code_View_Open_Search_Options{}) {code_view_search_manager_open(&cv.search, options)}
code_view_close_search :: proc(cv: ^Code_View) {code_view_search_manager_close(&cv.search)}
code_view_is_search_open :: proc(cv: ^Code_View) -> bool {return code_view_search_manager_is_open(&cv.search)}
code_view_navigate_search :: proc(cv: ^Code_View, direction: Search_Direction) {code_view_search_manager_navigate(&cv.search, direction)}

// ---------------------------------------------------------------------------------------------------------------------
// Scrolling: what the host asks for

code_view_scroll_to :: proc(cv: ^Code_View, target: Code_View_Scroll_Target) {
	code_view_search_manager_keep_view(&cv.search)
	pending: Pending_Scroll_Target
	switch t in target {
	case Code_View_Position_Scroll_Target: pending = {kind = .Position, position = t.position, behavior = t.behavior.? or_else .Instant}
	case Code_View_Line_Scroll_Target:
		pending = {kind = .Line, id = t.id, line_number = t.line_number, side = t.side, align = t.align.? or_else .Start, offset = t.offset, behavior = t.behavior.? or_else .Instant}
	case Code_View_Range_Scroll_Target: pending = {kind = .Range, id = t.id, range = t.range, align = t.align.? or_else .Start, offset = t.offset, behavior = t.behavior.? or_else .Instant}
	case Code_View_Item_Scroll_Target: pending = {kind = .Item, id = t.id, align = t.align.? or_else .Start, offset = t.offset, behavior = t.behavior.? or_else .Instant}
	case: return
	}
	code_view_request_scroll(cv, pending)
}

@(private)
code_view_scroll_to_instance_line :: proc(cv: ^Code_View, instance: Virtualized_Instance, line_number: int, side: Maybe(Selection_Side), align: Scroll_Align, done: Scroll_Done) {
	code_view_request_scroll(cv, {kind = .Line, id = context_of(instance).item.id, line_number = line_number, side = side, align = align}, done)
}

// The newest request replaces any scroll still under way. `done` is called once.
@(private)
code_view_request_scroll :: proc(cv: ^Code_View, target: Pending_Scroll_Target, done := Scroll_Done{}) {
	if cv.root == nil do return
	cv.pending_initial_scroll = nil
	// The observer's last report can be a frame behind.
	box := dom.get_bounding_client_rect(cv.root)
	if box.w == 0 && box.h == 0 {
		log.error("Code_View: the root has no layout, scroll request ignored")
		if done.call != nil do done.call(done.data, .Cancelled)
		return
	}
	set_root_has_box(cv, true)
	refresh_scroll_top(cv)
	// The new request is in place before the old one hears about it, so a callback that asks again replaces it in turn.
	replaced := cv.pending_scroll_done
	cv.pending_scroll_done = {}
	install_scroll_request(cv, target, done)
	if replaced.call != nil do replaced.call(replaced.data, .Cancelled)
}

@(private = "file")
install_scroll_request :: proc(cv: ^Code_View, input: Pending_Scroll_Target, done: Scroll_Done) {
	target := input
	if target.kind != .Anchor && target.kind != .Position do target.id = intern_id(cv, target.id)
	normalized := target.kind == .Anchor || target.kind == .Position || target.align != .Nearest || normalize_nearest(cv, &target)
	destination, resolved := 0.0, false
	if normalized do destination, resolved = resolve_scroll_target_top(cv, target)
	if !resolved {
		cv.pending_scroll_target = nil
		cv.scroll_animation = nil
		if done.call != nil do done.call(done.data, .Cancelled)
		return
	}
	cv.pending_scroll_done = done
	// Start highlighting where the scroll goes.
	if ctx := cv.id_to_item[target.kind == .Anchor ? target.anchor.id : target.id]; ctx != nil {
		if ctx.diff != nil do file_diff_view_prime_highlight_cache(&ctx.diff.view)
		else do file_view_prime_highlight_cache(&ctx.file.view)
	}
	smooth := !cv.doc.reduced_motion && target.behavior != .Instant
	if smooth && target.behavior == .Smooth_Auto do smooth = abs(destination - code_view_get_scroll_top(cv)) <= code_view_get_height(cv) * 10
	needs_scroll := to_pixel(cv, destination) != to_pixel(cv, code_view_get_scroll_top(cv))
	if !smooth || !needs_scroll {
		cv.scroll_animation = nil
	} else if cv.scroll_animation == nil {
		// An animation under way continues to the new target instead.
		cv.scroll_animation = Scroll_Animation{code_view_get_scroll_top(cv), 0, dom.now_ms(cv.doc)}
	}
	if needs_scroll do suspend_scroll_interactions(cv)
	cv.pending_layout_anchor = nil
	cv.pending_scroll_target = target
	code_view_render(cv)
}

// Ends a scroll under way and tells its request. With `only`, only while that request is the pending one.
code_view_cancel_scroll :: proc(cv: ^Code_View, only: Maybe(Scroll_Done) = nil) {
	if o, ok := only.?; ok && cv.pending_scroll_done != o do return
	cv.pending_initial_scroll = nil
	cv.pending_scroll_target = nil
	cv.scroll_animation = nil
	finish_pending_scroll(cv, .Cancelled)
}

@(private = "file")
finish_pending_scroll :: proc(cv: ^Code_View, result: Scroll_Request_Result) {
	done := cv.pending_scroll_done
	cv.pending_scroll_done = {}
	if done.call != nil do done.call(done.data, result)
}

// The scroll position at which an item starts.
code_view_get_top_for_item :: proc(cv: ^Code_View, id: string) -> (top: f64, ok: bool) {
	ctx := cv.id_to_item[id]
	if ctx == nil do return
	return ctx.top + code_view_item_top_offset(cv), true
}

// Where the view is, even while it is hidden, to come back to with code_view_scroll_to_anchor or `initial_scroll`. The id is
// borrowed and valid as long as the view.
code_view_capture_scroll_anchor :: proc(cv: ^Code_View) -> Code_View_Scroll_Anchor {
	position := cv.render_state.scroll_top
	// A shorter list can invalidate the rendered indexes before the next render.
	if anchor, ok := cv.pending_layout_anchor.?; ok && position == -1 do return anchor
	if position <= 0 do return {}
	if anchor, ok := code_view_get_scroll_anchor(cv, position, nil, cv.render_state.viewport_height); ok do return anchor
	return {type = .Position, position = position}
}

code_view_scroll_to_anchor :: proc(cv: ^Code_View, anchor: Code_View_Scroll_Anchor, behavior := Code_View_Scroll_Behavior.Instant) {
	if anchor.type != .Position && anchor.id not_in cv.id_to_item do return
	code_view_request_scroll(cv, {kind = .Anchor, anchor = restore_anchor(cv, own_anchor(cv, anchor)), behavior = behavior})
}

code_view_is_at_scroll_anchor :: proc(cv: ^Code_View, anchor: Code_View_Scroll_Anchor) -> bool {
	top, ok := resolve_anchored_scroll_top(cv, restore_anchor(cv, anchor))
	return ok && abs(top - code_view_get_scroll_top(cv)) < 1
}

// ---------------------------------------------------------------------------------------------------------------------
// The scroll range and its pages

@(private = "file")
max_scroll_top_for_height :: proc(cv: ^Code_View, scroll_height: f64) -> f64 {
	layout := get_layout(cv)
	return max(layout.padding_top + cv.header.height + scroll_height + cv.footer.height + layout.padding_bottom - code_view_get_height(cv), 0)
}

@(private = "file")
max_scroll_top :: proc(cv: ^Code_View) -> f64 {return max_scroll_top_for_height(cv, cv.scroll_height)}

@(private = "file")
should_rebase :: proc(cv: ^Code_View) -> bool {return max_scroll_top(cv) > REBASE_THRESHOLD}

@(private = "file")
paged_scroll_height :: proc(cv: ^Code_View) -> f64 {
	return should_rebase(cv) ? min(cv.scroll_height, REBASE_CONTAINER_HEIGHT) : cv.scroll_height
}

@(private = "file")
clamp_paged :: proc(cv: ^Code_View, value: f64) -> f64 {return clamp(value, 0, max_scroll_top_for_height(cv, paged_scroll_height(cv)))}

@(private = "file")
clamp_scroll_top :: proc(cv: ^Code_View, value: f64) -> f64 {return clamp(value, 0, max_scroll_top(cv))}

@(private = "file")
max_page_offset :: proc(cv: ^Code_View) -> f64 {
	return max(max_scroll_top(cv) - max_scroll_top_for_height(cv, paged_scroll_height(cv)), 0)
}

// Splits a logical position into the element's own position and the page offset. Changes nothing.
@(private = "file")
resolve_paged_position :: proc(cv: ^Code_View, scroll_top: f64) -> (paged, page_offset: f64) {
	if !should_rebase(cv) do return clamp_paged(cv, scroll_top), 0
	max_offset := max_page_offset(cv)
	current := clamp(cv.scroll_page_offset, 0, max_offset)
	paged = scroll_top - current
	max_paged := max_scroll_top_for_height(cv, paged_scroll_height(cv))
	move_down := paged > REBASE_THRESHOLD && current < max_offset
	move_up := paged < REBASE_TRIGGER_TOP && current > 0
	if paged < 0 || paged > max_paged || move_down || move_up {
		preferred := move_up ? min(REBASE_TARGET_BOTTOM, max_paged) : REBASE_TARGET_TOP
		paged = to_pixel(cv, clamp_paged(cv, preferred))
		page_offset = clamp(scroll_top - paged, 0, max_offset)
		paged = to_pixel(cv, clamp_paged(cv, scroll_top - page_offset))
		return paged, clamp(scroll_top - paged, 0, max_offset)
	}
	return to_pixel(cv, clamp_paged(cv, paged)), current
}

@(private = "file")
needs_page_update :: proc(cv: ^Code_View, scroll_top: f64) -> bool {
	_, page_offset := resolve_paged_position(cv, to_pixel(cv, clamp_scroll_top(cv, scroll_top)))
	return page_offset != cv.scroll_page_offset
}

@(private = "file")
paged_layout_top :: proc(cv: ^Code_View, top: f64) -> f64 {
	return should_rebase(cv) ? max(top - cv.scroll_page_offset, 0) : top
}

code_view_get_scroll_top :: proc(cv: ^Code_View) -> f64 {
	if cv.scroll_dirty do refresh_scroll_top(cv)
	return cv.scroll_top
}

@(private = "file")
refresh_scroll_top :: proc(cv: ^Code_View) {
	cv.scroll_dirty = false
	cv.scroll_top = clamp_scroll_top(cv, (cv.root != nil ? dom.scroll_top(cv.root) : 0) + cv.scroll_page_offset)
}

// The height of the viewport.
code_view_get_height :: proc(cv: ^Code_View) -> f64 {
	if cv.height_dirty {
		cv.height_dirty = false
		cv.height = cv.root != nil ? dom.client_height(cv.root) : 0
	}
	return cv.height
}

// The height of all items, without padding, header and footer.
code_view_get_scroll_height :: proc(cv: ^Code_View) -> f64 {return cv.scroll_height}

// ---------------------------------------------------------------------------------------------------------------------
// Scroll targets

@(private)
code_view_sticky_header_offset :: proc(cv: ^Code_View) -> f64 {
	return cv.options.sticky_headers && !cv.options.disable_file_header ? cv.item_metrics.diff_header_height : 0
}

// Where a line, range or item is, from the first item. Not for anchors and positions.
@(private)
code_view_scroll_target_rect :: proc(cv: ^Code_View, target: Pending_Scroll_Target) -> (top, height: f64, ok: bool) {
	ctx := cv.id_to_item[target.id]
	if ctx == nil {
		log.warnf("Code_View: cannot scroll to the unknown item %q", target.id)
		return
	}
	#partial switch target.kind {
	case .Item: return ctx.top, ctx.height, true
	case .Range:
		r := target.range
		start_top, start_height, has_start := instance_line_position(ctx, r.start, r.side)
		end_top, end_height, has_end := instance_line_position(ctx, r.end, r.end_side != nil ? r.end_side : r.side)
		if !has_start || !has_end {
			log.warnf("Code_View: item %q has no lines %s", target.id, format_range(r))
			return
		}
		top = min(start_top, end_top)
		return ctx.top + top, max(start_top + start_height, end_top + end_height) - top, true
	}
	if position, measured := cv.search.current_position.?; measured && target.search_match do return ctx.top + position.top, position.height, true
	line_top, line_height, found := instance_line_position(ctx, target.line_number, target.side)
	if !found {
		log.warnf("Code_View: item %q has no line %d", target.id, target.line_number)
		return
	}
	return ctx.top + line_top, line_height, true
}

@(private = "file")
format_range :: proc(r: Selected_Line_Range) -> string {
	point :: proc(line: int, side: Maybe(Selection_Side)) -> string {
		s, ok := side.?
		return fmt.tprintf("%s%d", !ok ? "" : s == .Deletions ? "D" : "A", line)
	}
	start, end := point(r.start, r.side), point(r.end, r.end_side != nil ? r.end_side : r.side)
	return start == end ? start : fmt.tprintf("%s-%s", start, end)
}

// Decides once where "nearest" is, so that the view does not bounce while heights change.
@(private = "file")
normalize_nearest :: proc(cv: ^Code_View, target: ^Pending_Scroll_Target) -> bool {
	top, height := code_view_scroll_target_rect(cv, target^) or_return
	target_top := code_view_item_top_offset(cv) + top
	target_bottom := target_top + height
	current := code_view_get_scroll_top(cv)
	visible_top := current + (target.kind == .Item ? 0 : code_view_sticky_header_offset(cv))
	visible_bottom := current + code_view_get_height(cv)
	covers := target_top - target.offset <= visible_top && target_bottom + target.offset >= visible_bottom
	switch {
	case !covers && target_top - target.offset < visible_top: target.align = .Start
	case !covers && target_bottom + target.offset > visible_bottom: target.align = .End
	case:
		// It is in view: hold it where it is.
		target.align = .Start
		target.offset = target_top - visible_top
	}
	return true
}

// The scroll position a target asks for with the current heights.
@(private = "file")
resolve_scroll_target_top :: proc(cv: ^Code_View, target: Pending_Scroll_Target) -> (position: f64, ok: bool) {
	#partial switch target.kind {
	case .Anchor: return resolve_anchored_scroll_top(cv, target.anchor)
	case .Position:
		clamped := clamp_scroll_top(cv, target.position)
		if clamped != target.position do return clamped, true
		return clamp_scroll_top(cv, target.position - code_view_sticky_header_offset(cv)), true
	}
	top, height := code_view_scroll_target_rect(cv, target) or_return
	top += code_view_item_top_offset(cv)
	viewport := code_view_get_height(cv)
	switch {
	// A target that does not fit is shown from its start.
	case target.align == .Center && height + target.offset < viewport: position = top - (viewport - height) / 2 + target.offset
	case target.align == .End: position = top - (viewport - height) + target.offset
	case: position = top - (target.kind == .Item ? 0 : code_view_sticky_header_offset(cv)) - target.offset
	}
	return clamp_scroll_top(cv, position), true
}

@(private = "file")
is_target_settled :: proc(cv: ^Code_View, target: Pending_Scroll_Target) -> bool {
	top, ok := resolve_scroll_target_top(cv, target)
	return !ok || to_pixel(cv, code_view_get_scroll_top(cv)) == to_pixel(cv, top)
}

@(private = "file")
settle_scroll_target :: proc(cv: ^Code_View) {
	target, ok := cv.pending_scroll_target.?
	if !ok || !is_target_settled(cv, target) do return
	cv.pending_scroll_target = nil
	cv.scroll_animation = nil
}

// A step of a critically damped spring, solved exactly, so gaps between frames cannot make it unstable.
@(private = "file")
spring_step :: proc(cv: ^Code_View, a: Scroll_Animation, destination, timestamp: f64) -> (position, velocity: f64) {
	settings := cv.options.smooth_scroll_settings.? or_else DEFAULT_SMOOTH_SCROLL_SETTINGS
	dt := max(0, timestamp - a.last_timestamp)
	omega := settings.omega
	decay := math.exp(-omega * dt)
	displacement := a.position - destination
	coefficient := a.velocity + omega * displacement
	return destination + (displacement + coefficient * dt) * decay, (coefficient * (1 - omega * dt) - omega * displacement) * decay
}

// Where this frame should be on the way to the pending target.
@(private = "file")
target_scroll_top_for_frame :: proc(cv: ^Code_View, scroll_top, timestamp: f64) -> f64 {
	target, pending := cv.pending_scroll_target.?
	if !pending do return scroll_top
	destination, ok := resolve_scroll_target_top(cv, target)
	if !ok do return scroll_top
	animation, animated := cv.scroll_animation.?
	if !animated do return destination
	position, _ := spring_step(cv, animation, destination, timestamp)
	return position
}

// Moves the animation to this frame. `anchor_delta` is how far the content moved while it rendered.
@(private = "file")
advance_scroll_animation :: proc(cv: ^Code_View, timestamp, anchor_delta: f64) -> (position: f64, ok: bool) {
	target := cv.pending_scroll_target.? or_return
	destination, resolved := resolve_scroll_target_top(cv, target)
	if !resolved {
		cv.pending_scroll_target = nil
		cv.scroll_animation = nil
		finish_pending_scroll(cv, .Cancelled)
		return
	}
	animation, animated := &cv.scroll_animation.?
	if !animated do return destination, true
	animation.position += anchor_delta
	animation.position, animation.velocity = spring_step(cv, animation^, destination, timestamp)
	animation.last_timestamp = timestamp
	settings := cv.options.smooth_scroll_settings.? or_else DEFAULT_SMOOTH_SCROLL_SETTINGS
	if abs(destination - animation.position) <= settings.position_epsilon && abs(animation.velocity) <= settings.velocity_epsilon {
		cv.scroll_animation = nil
		return destination, true
	}
	return animation.position, true
}

// ---------------------------------------------------------------------------------------------------------------------
// Anchors

@(private = "file")
capture_pending_layout_anchor :: proc(cv: ^Code_View, next_ids: ^map[string]^Code_View_Context_Item = nil) {
	if cv.root == nil || len(cv.items) == 0 || cv.pending_scroll_target != nil do return
	hidden := cv.root_has_box == false
	viewport: Maybe(f64)
	if hidden do viewport = cv.render_state.viewport_height
	anchor, ok := code_view_get_scroll_anchor(cv, hidden ? cv.render_state.scroll_top : code_view_get_scroll_top(cv), next_ids, viewport)
	cv.pending_layout_anchor = nil
	if ok do cv.pending_layout_anchor = anchor
}

// The first item or line that is completely in the viewport. `available`: only items in this map count.
@(private)
code_view_get_scroll_anchor :: proc(
	cv: ^Code_View,
	scroll_top: f64,
	available: ^map[string]^Code_View_Context_Item = nil,
	viewport_height: Maybe(f64) = nil,
) -> (
	anchor: Code_View_Scroll_Anchor,
	ok: bool,
) {
	ids := available != nil ? available : &cv.id_to_item
	skipped: ^Code_View_Context_Item
	if pending, has_pending := cv.pending_layout_anchor.?; has_pending {
		if ctx := cv.id_to_item[pending.id]; ctx != nil {
			if ids[pending.id] == ctx do return pending, true
			skipped = ctx
		}
	}
	// At the very top nothing is held in place, so that content added there is seen.
	if scroll_top <= 0 do return
	s := &cv.render_state
	if s.first_index == -1 || s.last_index == -1 || s.sticky_top == -1 || s.sticky_bottom == -1 do return
	viewport := viewport_height.? or_else code_view_get_height(cv)
	offset := code_view_item_top_offset(cv)
	for index in s.first_index ..= min(s.last_index, len(cv.items) - 1) {
		ctx := cv.items[index]
		item_top := offset + ctx.top
		if item_top + ctx.height <= scroll_top do continue
		if item_top >= scroll_top + viewport do break
		if ids[ctx.item.id] != ctx {
			if skipped == nil do skipped = ctx
			continue
		}
		if item_top >= scroll_top do return {type = .Item, id = ctx.item.id, viewport_offset = item_top - scroll_top}, true
		// Lines under the sticky header are not in view.
		local_top := scroll_top + code_view_sticky_header_offset(cv) - item_top
		line: Numeric_Scroll_Line_Anchor
		found: bool
		if ctx.diff != nil do line, found = virtualized_file_diff_get_numeric_scroll_anchor(ctx.diff, local_top)
		else do line, found = virtualized_file_get_numeric_scroll_anchor(ctx.file, local_top)
		if found do return {type = .Line, id = ctx.item.id, line_number = line.line_number, side = line.side, viewport_offset = item_top + line.top - scroll_top}, true
	}
	// What was in view goes away: the item after it takes its place.
	if skipped != nil do for ctx in cv.items[skipped.index + 1:] do if ids[ctx.item.id] == ctx do return {type = .Item, id = ctx.item.id}, true
	return
}

// The scroll position that puts an anchor back in its place.
@(private = "file")
resolve_anchored_scroll_top :: proc(cv: ^Code_View, anchor: Code_View_Scroll_Anchor) -> (position: f64, ok: bool) {
	if anchor.type == .Position do return clamp_scroll_top(cv, anchor.position), true
	ctx := cv.id_to_item[anchor.id]
	if ctx == nil do return
	top := code_view_item_top_offset(cv) + ctx.top
	if anchor.type == .Line {
		line_top, _ := instance_line_position(ctx, anchor.line_number, anchor.side) or_return
		top += line_top
	}
	return clamp_scroll_top(cv, top - anchor.viewport_offset), true
}

// A line that is gone or collapsed should still lead to its file.
@(private = "file")
restore_anchor :: proc(cv: ^Code_View, anchor: Code_View_Scroll_Anchor) -> Code_View_Scroll_Anchor {
	if anchor.type != .Line do return anchor
	ctx := cv.id_to_item[anchor.id]
	_, resolved := resolve_anchored_scroll_top(cv, anchor)
	if resolved && !(ctx != nil && ctx.item.collapsed) do return anchor
	return {type = .Item, id = anchor.id, viewport_offset = anchor.viewport_offset}
}

// The initial position once it can be reached: positions wait for enough content, lines and items for their item.
@(private = "file")
ready_initial_scroll :: proc(cv: ^Code_View) -> (anchor: Code_View_Scroll_Anchor, ok: bool) {
	anchor = cv.pending_initial_scroll.? or_return
	if anchor.type == .Position do return anchor, anchor.position <= max_scroll_top(cv)
	return anchor, anchor.id in cv.id_to_item
}

// ---------------------------------------------------------------------------------------------------------------------
// Input

@(private = "file")
suspend_scroll_interactions :: proc(cv: ^Code_View) {
	base.clear_timeout(cv.interaction_timer)
	if !cv.options.pointer_events_on_scroll && !cv.pointer_events_disabled {
		dom.style_set(cv.sticky_container, .Pointer_Events, "none")
		cv.pointer_events_disabled = true
	}
	cv.interaction_timer = base.set_timeout(SCROLL_INTERACTION_RESTORE_DELAY_MS, cv, proc(data: rawptr) {
		view := (^Code_View)(data)
		view.interaction_timer = 0
		restore_scroll_interactions(view)
	})
}

@(private = "file")
restore_scroll_interactions :: proc(cv: ^Code_View) {
	base.clear_timeout(cv.interaction_timer)
	cv.interaction_timer = 0
	if !cv.pointer_events_disabled do return
	dom.style_remove(cv.sticky_container, .Pointer_Events)
	cv.pointer_events_disabled = false
}

@(private = "file")
handle_scroll :: proc(data: rawptr, e: ^dom.Event) {
	cv := (^Code_View)(data)
	// The view records its own scrolls. Anything else is the user, whose scroll must not be undone by the initial one.
	if cv.pending_initial_scroll != nil && cv.render_state.scroll_top >= 0 && abs(dom.scroll_top(cv.root) + cv.scroll_page_offset - cv.render_state.scroll_top) >= 1 {
		cv.pending_initial_scroll = nil
	}
	suspend_scroll_interactions(cv)
	cv.scroll_dirty = true
	if cv.on_scroll.state != nil do base.fire(&cv.on_scroll, code_view_get_scroll_top(cv))
	code_view_render(cv)
}

@(private = "file")
handle_user_input :: proc(data: rawptr, e: ^dom.Event) {
	cv := (^Code_View)(data)
	// Typing and pressing in the find panel does not scroll the view. A wheel over it does.
	if !is_user_scroll_input(e) || e.type != .Wheel && code_view_search_manager_owns_event(&cv.search, e) do return
	code_view_search_manager_user_scrolled(&cv.search)
	code_view_clear_pending_scroll(cv)
}

@(private)
code_view_clear_pending_scroll :: proc(cv: ^Code_View) {
	cv.pending_layout_anchor = nil
	code_view_cancel_scroll(cv)
}

@(private = "file")
set_root_has_box :: proc(cv: ^Code_View, has_box: bool) {
	cv.root_has_box = has_box
	if !has_box do cv.render_state.measurements_pending = true
}

@(private = "file")
has_layout :: proc(cv: ^Code_View) -> bool {
	known, ok := cv.root_has_box.?
	if ok && !known do return false
	// Before restoring a position, look for a hidden root that was not reported yet.
	if ok && cv.pending_initial_scroll == nil do return true
	if cv.root == nil do return false
	box := dom.get_bounding_client_rect(cv.root)
	return box.w > 0 || box.h > 0
}

// Keeps the content in place while `change` moves it.
@(private = "file")
hold_position :: proc(cv: ^Code_View, height: f64, change: proc(cv: ^Code_View, height: f64)) {
	current := code_view_get_scroll_top(cv)
	anchor, anchored := code_view_get_scroll_anchor(cv, current)
	change(cv, height)
	if anchored do if top, ok := resolve_anchored_scroll_top(cv, anchor); ok {
		apply_scroll_fix(cv, top, current, cv.window_specs)
		if animation, animated := &cv.scroll_animation.?; animated do animation.position += top - current
	}
	settle_scroll_target(cv)
}

@(private = "file")
handle_resize :: proc(data: rawptr, entries: []dom.Resize_Entry) {
	cv := (^Code_View)(data)
	render := false
	// The root's size tells whether the other sizes are real or just the collapse to zero.
	for entry in entries do if entry.target == cv.root {
		set_root_has_box(cv, entry.border_width > 0 || entry.border_height > 0)
		cv.scroll_dirty, cv.height_dirty = true, true
		render = true
	}
	if !has_layout(cv) do return
	for entry in entries {
		height := entry.border_height
		if entry.target == cv.sticky_container && abs(height - cv.render_state.sticky_height) >= SUB_PIXEL_TOLERANCE {
			// An annotation or a wrapped line changed its height.
			hold_position(cv, height, proc(view: ^Code_View, _: f64) {
				reconcile_rendered_items(view, true)
				update_sticky_positioning(view)
			})
			render = true
		} else if cv.header.element != nil && entry.target == cv.header.element && height != cv.header.height {
			hold_position(cv, height, proc(view: ^Code_View, h: f64) {set_host_height(view, &view.header, h)})
			render = true
		} else if cv.footer.element != nil && entry.target == cv.footer.element && height != cv.footer.height {
			hold_position(cv, height, proc(view: ^Code_View, h: f64) {set_host_height(view, &view.footer, h)})
			render = true
		}
	}
	// At once, so that a correction is not seen.
	if render do code_view_render(cv, true)
}

// ---------------------------------------------------------------------------------------------------------------------
// Rendering

// Renders in the next frame, or at once.
code_view_render :: proc(cv: ^Code_View, immediate := false) {
	if !immediate {
		queue_render(cv.doc, cv, compute_and_render)
		return
	}
	dequeue_render(cv, compute_and_render)
	compute_and_render(cv, dom.now_ms(cv.doc))
}

@(private = "file")
is_theme_ready :: proc(cv: ^Code_View) -> bool {
	theme := code_view_get_theme(cv)
	if are_themes_loaded(theme) {
		cancel_theme_wait(cv)
		return true
	}
	wait_for_theme(cv, theme, proc(owner: rawptr) {code_view_render((^Code_View)(owner), true)})
	return false
}

@(private = "file")
compute_and_render :: proc(data: rawptr, timestamp: f64) {
	cv := (^Code_View)(data)
	if cv.root == nil do return
	if cv.pool != nil do worker_pool_manager_initialize(cv.pool)
	if !is_theme_ready(cv) do return
	if !has_layout(cv) {
		// A short hide and show can go unreported. Look again in the next frame.
		if cv.root_has_box == true {
			cv.root_has_box = nil
			code_view_render(cv)
		}
		return
	}
	cv.root_has_box = true

	// Read before anything changes, and take an anchor that survives the new layout.
	viewport_height := code_view_get_height(cv)
	initial_scroll_top := code_view_get_scroll_top(cv)
	scroll_top := initial_scroll_top
	correct_scroll := cv.pending_layout_anchor != nil
	anchor, anchored := code_view_get_scroll_anchor(cv, scroll_top)

	if index, dirty := cv.layout_dirty_index.?; dirty {
		recompute_layout(cv, index, cv.pending_layout_reset)
		cv.layout_dirty_index = nil
		cv.pending_layout_reset = nil
		correct_scroll = true
	}
	if initial, ready := ready_initial_scroll(cv); ready {
		cv.pending_initial_scroll = nil
		cv.pending_layout_anchor = nil
		anchor, anchored = restore_anchor(cv, initial), true
		correct_scroll = true
	}
	if correct_scroll && anchored do if top, ok := resolve_anchored_scroll_top(cv, anchor); ok {
		if animation, animated := &cv.scroll_animation.?; animated do animation.position += top - scroll_top
		scroll_top = top
	}
	// The range can have become smaller, for example when items collapse.
	if correct_scroll {
		scroll_top = clamp_scroll_top(cv, scroll_top)
		sync_container_height(cv)
	}
	code_view_search_manager_flush_matches(&cv.search)

	target_scroll_top := target_scroll_top_for_frame(cv, scroll_top, timestamp)
	// After a big jump only what is on screen renders, for a fast first frame; the next frame fills in the rest. Not after a
	// correction, which mostly shows the same elements again.
	fit_perfectly := !correct_scroll && (cv.render_state.scroll_top == -1 || abs(target_scroll_top - cv.render_state.scroll_top) > viewport_height + OVERSCROLL_SIZE * 2)
	if fit_perfectly do anchored = false // all new content: nothing to hold

	cv.window_specs = create_window_from_scroll_position(
		{
			scroll_top = target_scroll_top - cv.header.height,
			height = viewport_height,
			scroll_height = cv.scroll_height,
			fit_perfectly = fit_perfectly,
			// Rendering rounds to whole items, so the gaps around one that fits have to be covered.
			fit_perfectly_overscroll = get_layout(cv).gap + cv.item_metrics.diff_header_height,
			overscroll_size = OVERSCROLL_SIZE,
		},
	)
	synced_scroll_top := initial_scroll_top
	if cv.pending_scroll_target != nil && target_scroll_top != synced_scroll_top || needs_page_update(cv, target_scroll_top) {
		apply_scroll_fix(cv, target_scroll_top, synced_scroll_top, cv.window_specs)
		synced_scroll_top = target_scroll_top
	}

	// Elements
	top, bottom := cv.window_specs.top, cv.window_specs.bottom
	cursor: base.Js_Map_Cursor
	for ctx in base.js_set_next(&cv.mounted_items, &cursor) do if !(ctx.top > top - ctx.height && ctx.top <= bottom) do release_rendered_item(ctx)
	header_changed := reconcile_host(cv, &cv.header, cv.options.render_code_view_header, true)
	footer_changed := reconcile_host(cv, &cv.footer, cv.options.render_code_view_footer, false)
	updated := make([dynamic]^Code_View_Context_Item, context.temp_allocator)
	previous: ^dom.Element
	first_index, last_index := first_visible_index(cv, top), last_visible_index(cv, bottom)
	for index := first_index; index <= last_index && index < len(cv.items); index += 1 {
		ctx := cv.items[index]
		fresh := ctx.element == nil
		if fresh {
			ctx.element = len(cv.element_pool) > 0 ? pop(&cv.element_pool) : dom.node_retain(dom.create_element(cv.doc, DIFFS_TAG_NAME))
			ctx.element_generation = cv.element_generation
			base.js_set_add(&cv.mounted_items, ctx)
		}
		el := ctx.element
		place_element(cv.sticky_container, el, previous)
		if fresh {
			if ctx.diff != nil do file_diff_view_virtualized_setup(&ctx.diff.view)
			else do file_view_virtualized_setup(&ctx.file.view)
		}
		force := !fresh && ctx.rendered_options_revision != cv.render_options_revision
		if instance_render(ctx, fresh ? el : nil, force) {
			ctx.rendered_options_revision = cv.render_options_revision
			ctx.updated = true
			append(&updated, ctx)
		}
		previous = el
	}
	cv.render_state.first_index = first_index <= last_index ? first_index : -1
	cv.render_state.last_index = last_index
	code_view_search_manager_flush_pending_theme(&cv.search)
	for ctx in updated {
		if ctx.diff != nil do file_diff_view_flush_managers(&ctx.diff.view)
		else do file_view_flush_managers(&ctx.file.view)
	}

	// Measurements, all in one layout
	measurements_pending := cv.render_state.measurements_pending
	if header_changed || footer_changed || measurements_pending {
		if cv.header.element != nil do set_host_height(cv, &cv.header, layout_height(cv.header.element))
		if cv.footer.element != nil do set_host_height(cv, &cv.footer, layout_height(cv.footer.element))
	}
	measured := reconcile_rendered_items(cv, measurements_pending)
	for ctx in updated do ctx.updated = false
	cv.render_state.measurements_pending = !measured
	sync_container_height(cv)
	update_sticky_positioning(cv)

	// The rows may differ from their estimates: hold the anchor, or follow the target, with the real heights.
	anchored_top, has_anchored_top := 0.0, false
	if anchored {
		anchored_top, has_anchored_top = resolve_anchored_scroll_top(cv, anchor)
		if pending, ok := cv.pending_layout_anchor.?; ok && pending == anchor do cv.pending_layout_anchor = nil
	}
	anchor_delta := has_anchored_top ? anchored_top - scroll_top : 0
	code_view_search_manager_paint_highlights(&cv.search)
	if target, ok := cv.pending_scroll_target.?; ok && target.search_match do code_view_search_manager_measure_current_match(&cv.search)

	final_scroll_top := has_anchored_top ? anchored_top : target_scroll_top
	check_settled := false
	if cv.pending_scroll_target != nil do final_scroll_top, check_settled = advance_or(cv, timestamp, anchor_delta, scroll_top)
	if final_scroll_top != synced_scroll_top {
		apply_scroll_fix(cv, final_scroll_top, synced_scroll_top, cv.window_specs)
		synced_scroll_top = final_scroll_top
	}
	if check_settled && measured do settle_scroll_target(cv)
	cv.render_state.scroll_top = to_pixel(cv, synced_scroll_top)
	cv.render_state.viewport_height = viewport_height
	// A correction positions the sticky element for its window; the elements are those of the window before it.
	update_sticky_positioning(cv)
	fix_container_focus(cv)

	if cv.pending_scroll_target == nil do finish_pending_scroll(cv, .Settled)
	initial, has_initial := ready_initial_scroll(cv)
	if fit_perfectly || has_initial && initial.type == .Position || cv.scroll_animation != nil || cv.render_state.measurements_pending do code_view_render(cv)
}

@(private = "file")
advance_or :: proc(cv: ^Code_View, timestamp, anchor_delta, fallback: f64) -> (position: f64, ok: bool) {
	position, ok = advance_scroll_animation(cv, timestamp, anchor_delta)
	if !ok do position = fallback
	return
}

// Keeps the elements in the order of the items.
@(private = "file")
place_element :: proc(container, el, previous: ^dom.Element) {
	if previous == nil {
		if container.first != el do dom.prepend_child(container, el)
	} else if previous.next != el {
		dom.insert_after(previous, el)
	}
}

@(private = "file")
sync_container_height :: proc(cv: ^Code_View) {
	height := paged_scroll_height(cv)
	if cv.container_height == height do return
	dom.style_set_px(cv.container, .Height, height)
	cv.container_height = height
}

// Where the rendered rows start and end: those on screen, or those a window will show.
@(private = "file")
sticky_bounds :: proc(cv: ^Code_View, window: Maybe(Virtual_Window_Specs) = nil) -> (top, bottom: f64, ok: bool) {
	first, last := cv.render_state.first_index, cv.render_state.last_index
	if w, has_window := window.?; has_window do first, last = first_visible_index(cv, w.top), last_visible_index(cv, w.bottom)
	if first < 0 || last < 0 || first > last || last >= len(cv.items) do return
	first_specs := instance_sticky_specs(cv.items[first], window) or_return
	last_specs := instance_sticky_specs(cv.items[last], window) or_return
	return paged_layout_top(cv, max(first_specs.top_offset, 0)), paged_layout_top(cv, last_specs.top_offset + last_specs.height), true
}

@(private = "file")
apply_sticky_positioning :: proc(cv: ^Code_View, top, bottom: f64) {
	height := bottom - top
	cv.render_state.sticky_height = height
	cv.render_state.sticky_top = top
	cv.render_state.sticky_bottom = bottom
	dom.style_set_px(cv.sticky_offset, .Height, top)
	// While the scrollbar is dragged quickly, the random part keeps rows that lag behind from lining up exactly.
	jitter := -math.floor(rand.float64() * cv.item_metrics.line_height)
	sticky := code_view_get_height(cv) - max(height + jitter, 0)
	dom.style_set_px(cv.sticky_container, .Top, sticky)
	dom.style_set_px(cv.sticky_container, .Bottom, sticky + cv.item_metrics.diff_header_height)
}

@(private = "file")
update_sticky_positioning :: proc(cv: ^Code_View) {
	top, bottom, ok := sticky_bounds(cv)
	s := &cv.render_state
	if !ok {
		// Without rows the spacer must not keep the space of the last ones.
		if s.first_index == -1 do dom.style_remove(cv.sticky_offset, .Height)
		return
	}
	if bottom - top == s.sticky_height && top == s.sticky_top && bottom == s.sticky_bottom do return
	apply_sticky_positioning(cv, top, bottom)
}

// Measures the items rendered in this pass, or all on screen, and moves the ones after an item whose height changed. False
// when a row has no layout.
@(private = "file")
reconcile_rendered_items :: proc(cv: ^Code_View, all: bool) -> (measured: bool) {
	measured = true
	first, last := cv.render_state.first_index, cv.render_state.last_index
	if first == -1 || first >= len(cv.items) do return
	gap := get_layout(cv).gap
	top := cv.items[first].top
	changed := false
	for index in first ..< len(cv.items) {
		if !changed && index > last do break
		ctx := cv.items[index]
		if ctx.top != top {
			ctx.top = top
			if ctx.diff != nil do virtualized_file_diff_sync_virtualized_top(ctx.diff)
			else do virtualized_file_sync_virtualized_top(ctx.file)
			changed = true
		}
		if all ? index <= last : ctx.updated {
			resized := ctx.diff != nil ? virtualized_file_diff_reconcile_heights(ctx.diff) : virtualized_file_reconcile_heights(ctx.file)
			if resized {
				changed = true
				ctx.height = instance_height(ctx)
			}
			if ctx.diff != nil ? ctx.diff.unmeasured : ctx.file.unmeasured do measured = false
		}
		top += instance_height(ctx)
		if index < len(cv.items) - 1 do top += gap
	}
	if changed {
		cv.scroll_dirty = true
		cv.scroll_height = top
	}
	return
}

// Writes a scroll position, rounded to device pixels, and moves the page when it has to.
@(private = "file")
apply_scroll_fix :: proc(cv: ^Code_View, target, synced: f64, window: Virtual_Window_Specs) {
	if cv.root == nil do return
	rounded_target := to_pixel(cv, clamp_scroll_top(cv, target))
	rounded_synced := to_pixel(cv, synced)
	previous_offset := cv.scroll_page_offset
	synced_paged := to_pixel(cv, clamp_paged(cv, rounded_synced - previous_offset))
	target_paged, page_offset := resolve_paged_position(cv, rounded_target)
	rebased := previous_offset != page_offset
	if rounded_target == cv.render_state.scroll_top && rounded_target == rounded_synced && target_paged == synced_paged && !rebased do return

	suspend_scroll_interactions(cv)
	if target_paged != synced_paged || rebased {
		cv.scroll_page_offset = page_offset
		sync_container_height(cv)
		if top, bottom, ok := sticky_bounds(cv, window); ok do apply_sticky_positioning(cv, top, bottom)
		else do dom.style_set_px(cv.sticky_offset, .Height, paged_layout_top(cv, window.top))
	}
	if target_paged != synced_paged do dom.set_scroll_top(cv.root, target_paged)
	cv.render_state.scroll_top = rounded_target
	cv.scroll_top = rounded_target
	cv.scroll_dirty = false
}

// The first item that ends below `top`; len(items) when there is none.
@(private = "file")
first_visible_index :: proc(cv: ^Code_View, top: f64) -> int {
	low, high := 0, len(cv.items)
	for low < high {
		middle := (low + high) / 2
		if cv.items[middle].top + cv.items[middle].height > top do high = middle
		else do low = middle + 1
	}
	return low
}

// The last item that starts at or above `bottom`; -1 when there is none.
@(private = "file")
last_visible_index :: proc(cv: ^Code_View, bottom: f64) -> int {
	low, high := 0, len(cv.items)
	for low < high {
		middle := (low + high) / 2
		if cv.items[middle].top <= bottom do low = middle + 1
		else do high = middle
	}
	return low - 1
}

// Works out positions and heights again from the first changed item on.
@(private = "file")
recompute_layout :: proc(cv: ^Code_View, start_index: int, reset: Maybe(Pending_Code_View_Layout_Reset)) {
	if len(cv.items) == 0 {
		cv.scroll_height = 0
		return
	}
	gap := get_layout(cv).gap
	top := 0.0
	if start_index > 0 do top = cv.items[start_index - 1].top + cv.items[start_index - 1].height + gap
	for index in start_index ..< len(cv.items) {
		ctx := cv.items[index]
		ctx.top = top
		ctx.height = instance_update_layout(ctx, reset)
		top += ctx.height
		if index < len(cv.items) - 1 do top += gap
	}
	if top != cv.scroll_height do cv.scroll_dirty = true
	cv.scroll_height = top
}
