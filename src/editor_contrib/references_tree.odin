// Ported from vscode/src/vs/editor/contrib/gotoSymbol/browser/peek/referencesTree.ts (MIT)
//
// The list of references next to the preview: package `trees` with row hooks. The paths of the rows are "f<group>/" and
// "f<group>/r<index>", or "r<index>" when all references are in one file.
package editor_contrib

import "core:fmt"
import "core:strconv"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"
import "hc:trees"

Reference_Open_Kind :: enum u8 {
	Show, // in the preview
	Goto,
	Side,
	Open, // only from the title and the preview
}

References_Tree_Item :: struct {
	group:     ^File_References,
	reference: ^One_Reference, // nil: the row of a file
}

References_Tree :: struct {
	services:        ^platform.Services,
	container:       ^dom.Element, // borrowed
	tree:            ^trees.File_Tree, // nil without a model
	model:           ^References_Model, // retained
	single:          bool, // one group: its references are the roots
	quiet:           int, // changes of the focus by the program
	data:            rawptr,
	on_open:         proc(data: rawptr, reference: ^One_Reference, kind: Reference_Open_Kind),
	on_did_focus:    base.Emitter(struct{}),
	is_disposed:     bool,
	focused_path:    string, // the last one that was seen
	context_keys:    ^platform.Context_Key_Service,
	can_collapse:    platform.Context_Key,
	can_expand:      platform.Context_Key,
	has_parent:      platform.Context_Key,
	has_child:       platform.Context_Key,
	has_selection:   platform.Context_Key,
	find_open:       platform.Context_Key,
	registration:    base.Disposable,
	listeners:       base.Disposable_Store,
	on_change:       base.Disposable,
	on_click:        base.Disposable,
	pending_resolve: int,
}

// Trees on screen, to recognize the one of the list service.
@(private = "file")
live_trees: map[rawptr]^References_Tree

// A tree is shown by references_tree_set_model. `defaults`: the tree uses Escape itself, so the peek view has to see it first.
references_tree_create :: proc(services: ^platform.Services, parent_keys: ^platform.Context_Key_Service, container: ^dom.Element, dispatch_escape: bool) -> ^References_Tree {
	t := new(References_Tree, lf_heap())
	t.services, t.container = services, container
	t.listeners.items.allocator = lf_heap()
	dom.set_attribute(container, "aria-label", "References")

	t.context_keys = platform.context_key_service_create_scoped(parent_keys, container)
	bind :: proc(t: ^References_Tree, key: platform.Raw_Context_Key) -> platform.Context_Key {
		return platform.raw_context_key_bind_to(key, t.context_keys)
	}
	platform.context_key_set(bind(t, pui.RAW_LIST_FOCUS_CONTEXT), true)
	platform.context_key_set(bind(t, pui.LIST_SUPPORTS_MULTI_SELECT_CONTEXT), false)
	platform.context_key_set(bind(t, pui.LIST_SELECTION_NAVIGATION_CONTEXT), true)
	platform.context_key_set(bind(t, pui.LIST_SUPPORTS_FIND_CONTEXT), true)
	t.can_collapse = bind(t, pui.TREE_ELEMENT_CAN_COLLAPSE_CONTEXT)
	t.can_expand = bind(t, pui.TREE_ELEMENT_CAN_EXPAND_CONTEXT)
	t.has_parent = bind(t, pui.TREE_ELEMENT_HAS_PARENT_CONTEXT)
	t.has_child = bind(t, pui.TREE_ELEMENT_HAS_CHILD_CONTEXT)
	t.has_selection = bind(t, pui.LIST_HAS_SELECTION_OR_FOCUS_CONTEXT)
	t.find_open = bind(t, pui.TREE_FIND_OPEN_CONTEXT)

	base.store_add(&t.listeners, dom.add_listener(container, .Focusin, t, proc(data: rawptr, _: ^dom.Event) {
		base.fire(&(cast(^References_Tree)data).on_did_focus, struct{}{})
	}))
	if lists := platform.services_get(services, pui.List_Service); lists != nil {
		t.registration = pui.list_service_register(lists, {data = t, element = container, on_did_focus = &t.on_did_focus})
	}
	base.store_add(&t.listeners, dom.add_listener(container, .Key_Down, t, on_key_down_escape if dispatch_escape else on_key_down, {capture = true}))
	if live_trees.allocator.procedure == nil do live_trees.allocator = lf_heap()
	live_trees[t] = t
	return t
}

references_tree_destroy :: proc(t: ^References_Tree) {
	if t == nil || t.is_disposed do return
	t.is_disposed = true
	delete_key(&live_trees, rawptr(t))
	drop_tree(t)
	base.dispose(&t.registration)
	base.store_destroy(&t.listeners)
	base.emitter_destroy(&t.on_did_focus)
	platform.context_key_service_destroy(t.context_keys)
	lf_free_later(t)
}

@(private = "file")
drop_tree :: proc(t: ^References_Tree) {
	base.dispose(&t.on_change)
	base.dispose(&t.on_click)
	if t.tree != nil do trees.file_tree_destroy(t.tree)
	t.tree = nil
	references_model_release(t.model)
	t.model = nil
	lf_delete(t.focused_path)
	t.focused_path = ""
}

// `IListService.lastFocusedList?.getFocus()[0] instanceof OneReference`
references_tree_last_focused_reference :: proc(services: ^platform.Services) -> ^One_Reference {
	lists := platform.services_get(services, pui.List_Service)
	if lists == nil do return nil
	widget, ok := pui.list_service_last_focused(lists).?
	if !ok do return nil
	t, is_references := live_trees[widget.data]
	return references_tree_get_focus(t).reference if is_references else nil
}

// Keys -----------------------------------------------------------------------------------------------------------------

@(private = "file")
dispatch_key :: proc(t: ^References_Tree, e: ^dom.Event) -> bool {
	event := ui.standard_keyboard_event(e)
	return platform.keybinding_service_dispatch_event(t.services.keybindings, pui.to_keyboard_event(&event), e.target)
}

@(private = "file")
on_key_down_escape :: proc(data: rawptr, e: ^dom.Event) {
	t := cast(^References_Tree)data
	if e.key == "Escape" && !e.is_composing && !(e.ctrl_key || e.shift_key || e.alt_key || e.meta_key) && !is_finding(t) {
		// the tree will consume `Escape` and prevent the widget from closing
		if dispatch_key(t, e) do dom.prevent_default(e)
		dom.stop_propagation(e)
		return
	}
	on_key_down(data, e)
}

// Enter on a reference belongs to the commands revealReference and openReferenceToSide; the tree would use it up.
@(private = "file")
on_key_down :: proc(data: rawptr, e: ^dom.Event) {
	t := cast(^References_Tree)data
	if e.key != "Enter" || e.is_composing || is_finding(t) || references_tree_get_focus(t).reference == nil do return
	if !dispatch_key(t, e) do return
	dom.prevent_default(e)
	dom.stop_propagation(e)
}

@(private = "file")
is_finding :: proc(t: ^References_Tree) -> bool {
	return t.tree != nil && trees.file_tree_controller_is_search_open(t.tree.controller)
}

// Rows -----------------------------------------------------------------------------------------------------------------

references_tree_item_at :: proc(t: ^References_Tree, path: string) -> (item: References_Tree_Item) {
	index :: proc(s: string, prefix: u8) -> int {
		if len(s) < 2 || s[0] != prefix do return -1
		return strconv.parse_int(s[1:], 10) or_else -1
	}
	if t.model == nil do return
	rest := path
	if t.single {
		item.group = t.model.groups[0]
	} else {
		slash := strings.index_byte(path, '/')
		i := index(path[:slash] if slash >= 0 else path, 'f')
		if i < 0 || i >= len(t.model.groups) do return
		item.group = t.model.groups[i]
		rest = path[slash + 1:] if slash >= 0 else ""
	}
	if i := index(rest, 'r'); i >= 0 && i < len(item.group.children) do item.reference = item.group.children[i]
	return
}

// In the temp allocator.
@(private = "file")
path_of :: proc(t: ^References_Tree, item: References_Tree_Item) -> string {
	b := strings.builder_make(context.temp_allocator)
	if !t.single do for g, i in t.model.groups do if g == item.group do fmt.sbprintf(&b, "f%d/", i)
	if item.reference != nil do for r, i in item.group.children do if r == item.reference do fmt.sbprintf(&b, "r%d", i)
	return strings.to_string(b)
}

@(private = "file")
row_item :: proc(data: rawptr, row: ^trees.Visible_Row) -> (^References_Tree, References_Tree_Item) {
	t := cast(^References_Tree)data
	return t, references_tree_item_at(t, row.path)
}

// "" while the document is being opened.
@(private = "file")
reference_text :: proc(r: ^One_Reference) -> (text: string, highlight: [2]int, is_preview: bool) {
	preview, ok := file_references_get_preview_text(r.parent, r, context.temp_allocator)
	if ok && preview.value != "" do return preview.value, preview.highlight, true
	if r.parent.resolve == nil || r.parent.resolve.status == .Pending do return
	// this means we FAILED to resolve the document or the value is the empty string
	range := one_reference_get_range(r)
	return fmt.tprintf("%s:%d:%d", base.resources_basename(r.link.uri), range.start_line_number + 1, range.start_column + 1), {}, false
}

@(private = "file")
hook_label :: proc(data: rawptr, row: ^trees.Visible_Row) -> (string, bool) {
	t, item := row_item(data, row)
	if item.group == nil do return "", false
	if item.reference == nil do return platform.label_service_get_uri_basename_label(t.services.labels, item.group.uri, context.temp_allocator), true
	text, _, _ := reference_text(item.reference)
	return text, true
}

@(private = "file")
hook_detail :: proc(data: rawptr, row: ^trees.Visible_Row) -> string {
	t, item := row_item(data, row)
	if item.group == nil || item.reference != nil do return ""
	parent := base.resources_dirname(item.group.uri, context.temp_allocator)
	return platform.label_service_get_uri_label(t.services.labels, parent, {relative = true}, context.temp_allocator)
}

@(private = "file")
hook_tooltip :: proc(data: rawptr, row: ^trees.Visible_Row) -> string {
	t, item := row_item(data, row)
	if item.group == nil || item.reference != nil do return ""
	return platform.label_service_get_uri_label(t.services.labels, item.group.uri, {}, context.temp_allocator)
}

@(private = "file")
hook_highlights :: proc(data: rawptr, row: ^trees.Visible_Row, label: string) -> [][2]int {
	t, item := row_item(data, row)
	if t.tree != nil {
		// render the matches of the search instead of the reference
		query := trees.file_tree_controller_get_search_value(t.tree.controller)
		if query != "" {
			at := strings.index(strings.to_lower(label, context.temp_allocator), query)
			if at < 0 || at + len(query) > len(label) do return nil
			result := make([][2]int, 1, context.temp_allocator)
			result[0] = {at, at + len(query)}
			return result
		}
	}
	if item.reference == nil do return nil
	_, highlight, is_preview := reference_text(item.reference)
	if !is_preview || highlight[0] == highlight[1] do return nil
	result := make([][2]int, 1, context.temp_allocator)
	result[0] = highlight
	return result
}

@(private = "file")
hook_decoration :: proc(data: rawptr, row: ^trees.Visible_Row) -> (decoration: trees.Row_Decoration, ok: bool) {
	_, item := row_item(data, row)
	if item.group == nil || item.reference != nil do return
	count := len(item.group.children)
	return {text = fmt.tprint(count), title = fmt.tprintf("%d reference%s", count, "s" if count > 1 else "")}, true
}

@(private = "file")
hook_icon :: proc(data: rawptr, row: ^trees.Visible_Row) -> (trees.Remapped_Icon, bool) {
	_, item := row_item(data, row)
	return {}, item.reference != nil
}

@(private = "file")
hook_attributes :: proc(data: rawptr, row: ^trees.Visible_Row) -> []trees.Row_Attribute {
	_, item := row_item(data, row)
	if item.group == nil do return nil
	message: string
	if item.reference != nil do message = one_reference_get_aria_message(item.reference, context.temp_allocator)
	else do message = file_references_get_aria_message(item.group, context.temp_allocator)
	result := make([]trees.Row_Attribute, 1, context.temp_allocator)
	result[0] = {"aria-label", message}
	return result
}

@(private = "file")
hook_activate :: proc(data: rawptr, row: ^trees.Visible_Row, e: trees.Activation_Event) {
	t, item := row_item(data, row)
	if item.reference == nil do return
	switch e.kind {
	case .Click: open(t, item.reference, .Side if e.alt_key else .Show)
	case .Double_Click, .Middle_Click: open(t, item.reference, .Side if e.alt_key || e.ctrl_key || e.meta_key else .Goto)
	case .Enter: open(t, item.reference, .Side if e.ctrl_key || e.meta_key else .Goto)
	}
}

@(private = "file")
open :: proc(t: ^References_Tree, reference: ^One_Reference, kind: Reference_Open_Kind) {
	if t.on_open != nil do t.on_open(t.data, reference, kind)
}

// What the search looks at: the text of the row.
@(private = "file")
search_text :: proc(data: rawptr, path: string) -> string {
	t := cast(^References_Tree)data
	item := references_tree_item_at(t, path)
	if item.group == nil do return ""
	if item.reference != nil {
		if preview, ok := file_references_get_preview_text(item.group, item.reference, context.temp_allocator); ok do return preview.value
	}
	return base.resources_basename(item.group.uri)
}

@(private = "file")
REFERENCES_TREE_CSS :: `
[data-file-tree-search-container]:not([data-open='true']) {
	display: none;
}
[data-item-highlight] {
	font-weight: inherit;
	color: var(--vscode-peekViewResult-fileForeground);
	background-color: var(--vscode-peekViewResult-matchHighlightBackground);
	border: var(--ref-tree-highlight-border, none);
	box-sizing: border-box;
}
[data-item-type='folder']:not([data-item-selected='true']) {
	color: var(--vscode-peekViewResult-fileForeground);
}
[data-item-type='folder'] {
	font-weight: var(--ref-tree-file-font-weight, inherit);
}
[data-item-type='folder'] > [data-item-section='decoration'] > span {
	padding: 3px 5px;
	border-radius: 11px;
	font-size: 11px;
	min-width: 18px;
	min-height: 18px;
	line-height: 11px;
	font-weight: normal;
	justify-content: center;
	box-sizing: border-box;
	margin-right: 12px;
	background-color: var(--vscode-badge-background);
	color: var(--vscode-badge-foreground);
}
`

// Model ----------------------------------------------------------------------------------------------------------------

// Shows the references; nil shows nothing.
references_tree_set_model :: proc(t: ^References_Tree, model: ^References_Model) {
	drop_tree(t)
	if model == nil || references_model_is_empty(model) do return
	t.model = references_model_retain(model)
	t.single = len(model.groups) == 1

	paths := make([dynamic]string, 0, len(model.references), context.temp_allocator)
	for g, i in model.groups do for _, j in g.children {
		append(&paths, fmt.tprintf("r%d", j) if t.single else fmt.tprintf("f%d/r%d", i, j))
	}
	drag_and_drop_1 := trees.Drag_And_Drop_Config {
		data          = t,
		can_drop      = proc(_: rawptr, _: trees.Drop_Context) -> bool {return false},
		on_drag_start = on_drag_start,
	}
	tree, err := trees.file_tree_create({
		model = {
			paths = paths[:],
			flatten_empty_directories = false,
			search_mode = .Hide_Non_Matches,
			search_text = {t, search_text},
			on_expanded_change = {t, proc(data: rawptr, path: string, expanded: bool) {
				t := cast(^References_Tree)data
				if !expanded || t.model == nil do return
				if group := references_tree_item_at(t, path).group; group != nil do resolve_group(t, group)
			}},
			drag_and_drop = drag_and_drop_1,
		},
		render = {
			aria_label = "References",
			item_height = 23,
			single_selection = true,
			rows = {
				data        = t,
				label       = hook_label,
				detail      = hook_detail,
				tooltip     = hook_tooltip,
				highlights  = hook_highlights,
				decoration  = hook_decoration,
				icon        = hook_icon,
				attributes  = hook_attributes,
				on_activate = hook_activate,
			},
		},
		search = true,
		search_blur_behavior = .Keep,
		unsafe_css = REFERENCES_TREE_CSS,
	}, lf_heap())
	if err != nil {
		base.on_unexpected_error(err)
		references_model_release(t.model)
		t.model = nil
		return
	}
	t.tree = tree
	host := trees.file_tree_render(tree, t.container)
	dom.style_set(host, .Height, "100%")
	dom.style_set(host, .Width, "100%")
	if t.single do resolve_group(t, model.groups[0])
	t.on_change = trees.file_tree_controller_subscribe(tree.controller, t, on_tree_change)
	// Opens to the side: the tree itself does nothing for a click with Ctrl or Cmd.
	t.on_click = dom.add_listener(tree.view.root, .Click, t, proc(data: rawptr, e: ^dom.Event) {
		t := cast(^References_Tree)data
		if t.tree == nil || !(e.ctrl_key || e.meta_key) || e.shift_key do return
		item := references_tree_item_at(t, trees.file_tree_view_path_of(t.tree.view, e.target))
		if item.reference != nil do open(t, item.reference, .Side)
	})
}

@(private = "file")
Group_Resolve :: struct {
	t:     ^References_Tree, // compared with live_trees: it may be gone
	model: ^References_Model, // retained
}

@(private = "file")
resolve_group :: proc(t: ^References_Tree, group: ^File_References) {
	if group.resolve != nil do return
	p := file_references_resolve(group, platform.services_get(t.services, ec.Text_Model_Service))
	r := new(Group_Resolve, lf_heap())
	r^ = {t, references_model_retain(t.model)}
	drop :: proc(data: rawptr) {
		r := cast(^Group_Resolve)data
		references_model_release(r.model)
		free(r, lf_heap())
	}
	base.promise_then(p, r, proc(data: rawptr, _: struct{}, _: base.Error) {
		r := cast(^Group_Resolve)data
		if t, ok := live_trees[r.t]; ok && t.model == r.model do references_tree_refresh(t)
		drop(r)
	}, drop)
	base.promise_release(p)
}

// Renders the rows again.
references_tree_refresh :: proc(t: ^References_Tree) {
	if t.tree != nil do trees.file_tree_refresh_rows(t.tree)
}

@(private = "file")
on_tree_change :: proc(data: rawptr, _: bool) {
	t := cast(^References_Tree)data
	if t.tree == nil do return
	c := t.tree.controller
	focused := trees.file_tree_controller_get_focused_path(c)
	item := references_tree_item_at(t, focused)
	is_file := focused != "" && item.group != nil && item.reference == nil
	is_expanded := is_file && trees.item_is_expanded({c, focused, true})
	platform.context_key_set(t.can_collapse, is_expanded)
	platform.context_key_set(t.can_expand, is_file && !is_expanded)
	platform.context_key_set(t.has_child, is_file)
	platform.context_key_set(t.has_parent, !t.single && item.reference != nil)
	platform.context_key_set(t.has_selection, focused != "")
	platform.context_key_set(t.find_open, trees.file_tree_controller_is_search_open(c))

	if focused == t.focused_path do return
	lf_assign(&t.focused_path, focused)
	if t.quiet > 0 || focused == "" do return
	// The selection follows the focus, and the preview follows the selection.
	t.quiet += 1
	trees.file_tree_controller_select_only_path(c, strings.clone(focused, context.temp_allocator))
	t.quiet -= 1
	if item.reference != nil do open(t, item.reference, .Show)
}

references_tree_get_focus :: proc(t: ^References_Tree) -> References_Tree_Item {
	if t == nil || t.tree == nil do return {}
	path := trees.file_tree_controller_get_focused_path(t.tree.controller)
	return references_tree_item_at(t, path) if path != "" else {}
}

// Opens the file and scrolls to the reference. `select` also moves the selection and the focus there, without opening it.
references_tree_reveal :: proc(t: ^References_Tree, reference: ^One_Reference, select: bool) {
	if t.tree == nil || reference.parent.parent != t.model do return
	t.quiet += 1
	trees.file_tree_controller_reveal_path(t.tree.controller, path_of(t, {reference.parent, reference}), .Nearest, select, select)
	t.quiet -= 1
}

references_tree_focus :: proc(t: ^References_Tree) {
	if t.tree != nil do trees.file_tree_focus(t.tree)
}

// Dragging into other views and applications
@(private = "file")
on_drag_start :: proc(data: rawptr, transfer: ^dom.Data_Transfer, paths: []string) {
	t := cast(^References_Tree)data
	resources := make([dynamic]string, context.temp_allocator)
	labels := make([dynamic]string, context.temp_allocator)
	list := base.js_array_create(context.temp_allocator)
	for path in paths {
		item := references_tree_item_at(t, path)
		if item.group == nil do continue
		uri := item.group.uri
		if item.reference != nil do uri = platform.with_selection(uri, lf_editor_selection(one_reference_get_range(item.reference)), context.temp_allocator)
		text := base.uri_to_string(uri, allocator = context.temp_allocator)
		append(&resources, text)
		append(&list.items, base.Js_Value(text))
		append(&labels, platform.label_service_get_uri_basename_label(t.services.labels, item.group.uri, context.temp_allocator))
	}
	if len(resources) == 0 do return
	// Apply resources as resource-list
	dom.transfer_set_data(transfer, ui.DATA_TRANSFERS_RESOURCES, base.js_value_stringify(list, allocator = context.temp_allocator))
	// Also add as plain text for outside consumers
	dom.transfer_set_data(transfer, ui.DATA_TRANSFERS_TEXT, strings.join(resources[:], "\n", context.temp_allocator))
	dom.transfer_set_drag_label(transfer, base.string_to_utf16(strings.join(labels[:], ", ", context.temp_allocator), context.temp_allocator))
	transfer.effect_allowed = {} // all
}
