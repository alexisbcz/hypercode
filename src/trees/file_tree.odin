// Ported from pierrecomputer/pierre/packages/trees/src/render/FileTree.ts (Apache-2.0)
// A tree with its model, styles and options. Create it, then render it into a parent; both halves are usable on their own: the
// model works before the first render and between unmount and the next one.
//
// `File_Tree.controller` takes all commands (file_tree_controller_*): items, focus, selection, search, renaming, loading.
// `File_Tree.view` is the rendered half, nil while unmounted.
package trees

import "base:runtime"
import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:dom"

// Tag of the host element.
FILE_TREE_TAG_NAME :: "file-tree-container"

@(private = "file")
instance_count: int

// `paths` are the selected paths, borrowed.
Selection_Change_Listener :: struct {
	data: rawptr,
	call: proc(data: rawptr, paths: []string),
}

// Everything is copied, except what callbacks point to.
File_Tree_Options :: struct {
	using model:          Controller_Options,
	using render:         Render_Options,
	id:                   string, // prefix of element ids; default: generated
	density:              Density,
	composition:          Composition_Options,
	git_status:           []Git_Status_Entry,
	icons:                Icon_Config,
	labels:               Labels,
	search:               bool, // shows the search input; typing a letter in the tree starts a search
	search_blur_behavior: Search_Blur_Behavior,
	search_fake_focus:    bool, // the input looks focused until it is used
	on_selection_change:  Selection_Change_Listener,
	unsafe_css:           string, // added to the shadow tree in a layer above the styles of the tree
}

File_Tree :: struct {
	allocator:            runtime.Allocator,
	controller:           ^File_Tree_Controller,
	view:                 ^File_Tree_View, // nil = not rendered
	id:                   string,
	options:              Render_Options,
	composition:          Composition_Options, // header.html is owned
	density:              Density_Preset,
	git:                  Git_Status_State,
	icons:                Icon_Resolver,
	labels:               Labels, // owned
	search_enabled:       bool,
	search_blur:          Search_Blur_Behavior,
	search_fake_focus:    bool,
	on_selection_change:  Selection_Change_Listener,
	selection_version:    int,
	subscription:         base.Disposable,
	unsafe_sheet:         ^dom.Sheet,
	slots:                Slot_Host,
	host:                 ^dom.Element,
	owns_host:            bool, // made by file_tree_render
	wrapper:              ^dom.Element,
	wrote_item_height:    bool,
	wrote_density_factor: bool,
	reserved_stream:      ^Path_Stream, // a reference; its run has space for `reserved_rows`
	reserved_rows:        int,
	reservation:          base.Disposable,
	destroyed:            bool,
}

// Owned by the caller: file_tree_destroy. Fails when paths collide or the options contradict each other.
file_tree_create :: proc(options: File_Tree_Options, allocator := context.allocator) -> (t: ^File_Tree, err: Error) {
	controller := file_tree_controller_create(options.model, allocator) or_return
	t = new(File_Tree, allocator)
	t.allocator = allocator
	t.controller = controller
	if options.id != "" do t.id = strings.clone(options.id, allocator)
	else {
		instance_count += 1
		t.id = fmt.aprintf("pst_ft_%d", instance_count, allocator = allocator)
	}
	t.options = options.render
	t.density = resolve_density(options.density, options.item_height)
	t.composition = options.composition
	t.composition.header.html = strings.clone(options.composition.header.html, allocator)
	git_status_state_init(&t.git, allocator)
	git_status_state_set(&t.git, options.git_status)
	icon_resolver_set(&t.icons, options.icons, allocator)
	t.labels = labels_clone(resolve_labels(options.labels), allocator)
	t.search_enabled = options.search
	t.search_blur = options.search_blur_behavior
	t.search_fake_focus = options.search_fake_focus
	if options.unsafe_css != "" do t.unsafe_sheet = dom.sheet_create(wrap_unsafe_css(options.unsafe_css))

	t.on_selection_change = options.on_selection_change
	t.selection_version = controller.selection_version
	if t.on_selection_change.call != nil do t.subscription = file_tree_controller_subscribe(controller, t, proc(data: rawptr, _: bool) {
		t := cast(^File_Tree)data
		version := t.controller.selection_version
		if version == t.selection_version do return
		t.selection_version = version
		t.on_selection_change.call(t.on_selection_change.data, file_tree_controller_get_selected_paths(t.controller))
	})
	return t, nil
}

// Allowed inside of the tree's own callbacks: the memory is released by a later task.
file_tree_destroy :: proc(t: ^File_Tree) {
	if t == nil || t.destroyed do return
	t.destroyed = true
	file_tree_unmount(t)
	base.dispose(&t.subscription)
	end_reservation(t)
	file_tree_controller_destroy(t.controller)
	base.main_queue_post(t, proc(data: rawptr) {
		t := cast(^File_Tree)data
		a := t.allocator
		dom.sheet_destroy(t.unsafe_sheet)
		git_status_state_destroy(&t.git)
		icon_resolver_destroy(&t.icons)
		labels_destroy(&t.labels, a)
		delete(t.composition.header.html, a)
		delete(t.id, a)
		free(t, a)
	})
}

// Mounting -------------------------------------------------------------------------------------------------------------

// Renders into `parent`, or into a `host` that exists already; one of them is required. Returns the host. The tree fills it, so
// the parent has to give it a height. When the tree is rendered already, this moves it to `parent` and renders the header again.
file_tree_render :: proc(t: ^File_Tree, parent: ^dom.Element, host: ^dom.Element = nil) -> ^dom.Element {
	assert(!t.destroyed, "FileTree has been destroyed")
	if host != nil && t.host != nil && host != t.host do file_tree_unmount(t)
	if t.host == nil {
		assert(parent != nil || host != nil, "FileTree needs a parent or a host")
		t.owns_host = host == nil
		t.host = host if host != nil else dom.create_element(parent.doc, FILE_TREE_TAG_NAME)
	}
	if parent != nil && t.host.parent != parent do dom.append_child(parent, t.host)
	t.slots.host = t.host
	if t.view != nil {
		sync_header(t)
		view_invalidate(t.view)
		return t.host
	}

	shadow := dom.attach_shadow(t.host)
	dom.add_sheet(shadow, get_tree_sheet())
	if t.unsafe_sheet != nil do dom.add_sheet(shadow, t.unsafe_sheet)
	dom.set_attribute(t.host, "data-file-tree-virtualized", "true")
	dom.style_set(t.host, .Display, "flex")
	// Values of the application win.
	if dom.style_get_property(t.host, "--trees-item-height") == "" {
		dom.style_set_property(t.host, "--trees-item-height", fmt.tprintf("%vpx", t.density.item_height))
		t.wrote_item_height = true
	}
	if dom.style_get_property(t.host, "--trees-density-override") == "" {
		dom.style_set_property(t.host, "--trees-density-override", fmt.tprint(t.density.factor))
		t.wrote_density_factor = true
	}
	t.wrapper = dom.append_child(shadow, dom.create_element(t.host.doc, "div"))
	dom.set_attribute(t.wrapper, "data-file-tree-id", t.id)
	dom.set_attribute(t.wrapper, "data-file-tree-virtualized-wrapper", "true")
	sync_header(t)

	v := view_create(t.controller, t.host.doc, t.allocator)
	t.view = v
	v.options = t.options
	v.composition = t.composition
	v.item_height = t.density.item_height
	v.overscan = max(0, t.options.overscan.? or_else DEFAULT_OVERSCAN)
	rows, has_rows := t.options.initial_visible_row_count.?
	v.initial_viewport_height = max(0, rows) * v.item_height if has_rows else DEFAULT_VIEWPORT_HEIGHT
	v.git, v.has_git = &t.git, has_git_status(t)
	v.icons = &t.icons
	v.labels = &t.labels
	v.slots = &t.slots
	v.search_enabled = t.search_enabled
	v.search_blur = t.search_blur
	v.fake_search_focus = t.search_fake_focus
	v.estimated_rows = t.reserved_rows
	view_mount(v, shadow, t.wrapper, t.id)
	return t.host
}

// Removes the elements. The model keeps its state for the next file_tree_render.
file_tree_unmount :: proc(t: ^File_Tree) {
	if t.view != nil {
		v := t.view
		t.view = nil
		view_destroy(v)
	}
	if t.host == nil do return
	slot_host_clear(&t.slots)
	t.slots.host = nil
	host := t.host
	t.host = nil
	if t.owns_host do dom.destroy(host)
	else {
		// Exactly what file_tree_render has put there.
		dom.destroy(t.wrapper)
		shadow := dom.shadow_root(host)
		dom.remove_sheet(shadow, get_tree_sheet())
		if t.unsafe_sheet != nil do dom.remove_sheet(shadow, t.unsafe_sheet)
		dom.remove_attribute(host, "data-file-tree-virtualized")
		if t.wrote_item_height do dom.style_remove_property(host, "--trees-item-height")
		if t.wrote_density_factor do dom.style_remove_property(host, "--trees-density-override")
	}
	t.wrapper = nil
	t.owns_host, t.wrote_item_height, t.wrote_density_factor = false, false, false
}

@(private = "file")
sync_header :: proc(t: ^File_Tree) {
	header := &t.composition.header
	if header.render != nil do slot_host_set_content(&t.slots, .Header, header.render(header.data, t.host.doc))
	else do slot_host_set_html(&t.slots, .Header, header.html)
}

@(private = "file")
has_git_status :: proc(t: ^File_Tree) -> bool {return base.js_map_len(&t.git.status_by_path) > 0}

// Gives the keyboard to the tree.
file_tree_focus :: proc(t: ^File_Tree) {
	if t.view == nil || !view_enter(t.view) do return
	v := t.view
	defer view_leave(v)
	// Pending changes come first, so that the row of the focused item exists.
	view_flush(v)
	if !v.destroyed do view_focus(v)
}

// Whether the DOM focus is in the tree, including its inputs.
file_tree_has_focus :: proc(t: ^File_Tree) -> bool {
	return t.view != nil && dom.active_element_in(t.view.shadow) != nil
}

// Options --------------------------------------------------------------------------------------------------------------

// Renders again even when nothing differs: the callbacks may return something else now.
file_tree_set_composition :: proc(t: ^File_Tree, composition: Composition_Options) {
	html := strings.clone(composition.header.html, t.allocator)
	delete(t.composition.header.html, t.allocator)
	t.composition = composition
	t.composition.header.html = html
	if t.view == nil || !view_enter(t.view) do return
	v := t.view
	defer view_leave(v)
	// An open menu belongs to the previous callbacks.
	view_close_menu(v)
	if v.destroyed do return
	v.composition = t.composition
	sync_header(t)
	view_options_changed(v)
}

// Replaces all entries.
file_tree_set_git_status :: proc(t: ^File_Tree, entries: []Git_Status_Entry) {
	if git_status_state_set(&t.git, entries) do git_status_changed(t)
}

file_tree_apply_git_status_patch :: proc(t: ^File_Tree, patch: Git_Status_Patch) {
	if git_status_state_patch(&t.git, patch) do git_status_changed(t)
}

@(private = "file")
git_status_changed :: proc(t: ^File_Tree) {
	if t.view == nil do return
	t.view.has_git = has_git_status(t)
	view_options_changed(t.view)
}

file_tree_set_icons :: proc(t: ^File_Tree, icons: Icon_Config) {
	icon_resolver_set(&t.icons, icons, t.allocator)
	if t.view != nil do view_options_changed(t.view)
}

// Replaces every label. Empty ones become the English default.
file_tree_set_labels :: proc(t: ^File_Tree, labels: Labels) {
	next := labels_clone(resolve_labels(labels), t.allocator)
	labels_destroy(&t.labels, t.allocator)
	t.labels = next
	if t.view != nil do view_options_changed(t.view)
}

// Call this when Row_Hooks return something else than before.
file_tree_refresh_rows :: proc(t: ^File_Tree) {
	if t.view != nil do view_invalidate(t.view)
}

// Streams --------------------------------------------------------------------------------------------------------------

// file_tree_controller_stream_paths, with space for options.estimated_visible_row_count while it runs. Returns a reference.
file_tree_stream_paths :: proc(t: ^File_Tree, source: Path_Source, options := Path_Stream_Options{}) -> (stream: ^Path_Stream, err: Error) {
	check_row_estimate(options.estimated_visible_row_count) or_return
	stream = file_tree_controller_stream_paths(t.controller, source, options) or_return
	reserve_rows(t, stream, options.estimated_visible_row_count)
	return
}

// file_tree_controller_load_compact_paths, with space for the final rows while it runs. Returns a reference.
file_tree_load_compact_paths :: proc(t: ^File_Tree, source: Compact_Source, listing: Compact_Listing, estimated_visible_row_count: Maybe(int) = nil) -> (stream: ^Path_Stream, err: Error) {
	check_row_estimate(estimated_visible_row_count) or_return
	stream = file_tree_controller_load_compact_paths(t.controller, source, listing) or_return
	reserve_rows(t, stream, estimated_visible_row_count)
	return
}

@(private = "file")
check_row_estimate :: proc(estimate: Maybe(int)) -> Error {
	if (estimate.? or_else 0) < 0 do return base.error_create("Expected a non-negative visible row count")
	return nil
}

// Only the scroll area grows. Items, selection and keyboard work with the committed paths.
@(private = "file")
reserve_rows :: proc(t: ^File_Tree, stream: ^Path_Stream, estimate: Maybe(int)) {
	rows, ok := estimate.?
	if !ok do return
	end_reservation(t)
	stream.refs += 1
	t.reserved_stream, t.reserved_rows = stream, rows
	t.reservation = base.promise_finally(stream.done, t, proc(data: rawptr) {
		t := cast(^File_Tree)data
		t.reservation = {}
		end_reservation(t)
	})
	if t.view != nil {
		t.view.estimated_rows = rows
		view_invalidate(t.view)
	}
}

@(private = "file")
end_reservation :: proc(t: ^File_Tree) {
	base.dispose(&t.reservation)
	stream := t.reserved_stream
	if stream == nil do return
	t.reserved_stream, t.reserved_rows = nil, 0
	path_stream_release(stream)
	if t.view != nil {
		t.view.estimated_rows = 0
		view_invalidate(t.view)
	}
}
