// Ported from pierrecomputer/pierre/packages/trees/src/render/FileTreeView.tsx, render/rowAttributes.ts and render/RenameInput.tsx (Apache-2.0)
// The elements of a row and their update. Elements are created once and show another row when the tree scrolls; parts that a row
// does not need are hidden.
package trees

import "core:strings"
import "hc:base"
import "hc:dom"

@(private)
Row_Mode :: enum u8 {
	Flow,
	Sticky, // a copy above the rows
}

@(private)
Row_Action_Element :: struct {
	button: ^dom.Element,
	icon:   Icon_View,
	id:     [dynamic]u8,
	disabled: bool,
}

// A recycled row. Heap allocated: event targets find it through the nodes, and canvases refer to its icons.
@(private)
Row_Element :: struct {
	mode:                  Row_Mode,
	el:                    ^dom.Element,
	mounted, claimed:      bool,
	parked:                bool, // focused, but outside of the window
	// the row that is shown
	path:                  [dynamic]u8,
	index, depth:          int,
	kind:                  Node_Kind,
	is_ringed, is_hovered: bool,
	guide:                 int, // index of the highlighted indent guide, -1 = none
	// parts
	spacing:               ^dom.Element,
	guides:                [dynamic]^dom.Element,
	icon_section:          ^dom.Element,
	icon:                  Icon_View,
	content:               ^dom.Element,
	name:                  Overflow_Text,
	pieces_root:           ^dom.Element, // a label with highlights
	pieces:                [dynamic]^dom.Element,
	flat_root, flat_items: ^dom.Element, // a flattened path
	segments:              [dynamic]Segment_Element,
	custom:                ^dom.Element,
	custom_state:          rawptr,
	detail, load_label:    ^dom.Element,
	decoration:            Decoration_Element,
	git:                   ^dom.Element,
	git_text:              ^dom.Element,
	git_icon:              Icon_View,
	action:                ^dom.Element,
	action_icon:           Icon_View,
	actions_root:          ^dom.Element,
	actions:               [dynamic]^Row_Action_Element,
	attributes:            [dynamic]string, // names set by Row_Hooks.attributes, owned
}

@(private)
Segment_Element :: struct {
	el, separator: ^dom.Element,
	path_length:   int, // the directory is this much of the row's path
}

@(private)
Decoration_Element :: struct {
	root, box:     ^dom.Element,
	icon:          Icon_View,
	text:          ^dom.Element,
	parts:         [dynamic]^dom.Element,
}

@(private)
row_element_path :: proc(r: ^Row_Element) -> string {return string(r.path[:])}

// The directory a flattened row acts on is its last one.
@(private)
get_row_path :: proc(row: ^Visible_Row) -> string {
	if row.is_flattened do #reverse for segment in row.flattened_segments do if segment.is_terminal do return segment.path
	return row.path
}

@(private)
section :: proc(parent: ^dom.Element, name: string, tag := "div") -> ^dom.Element {
	el := dom.append_child(parent, dom.create_element(parent.doc, tag))
	dom.set_attribute(el, "data-item-section", name)
	return el
}

@(private)
row_element_create :: proc(v: ^File_Tree_View, mode: Row_Mode) -> ^Row_Element {
	r := new(Row_Element, v.allocator)
	r.mode = mode
	r.guide = -1
	r.path.allocator, r.guides.allocator, r.pieces.allocator = v.allocator, v.allocator, v.allocator
	r.segments.allocator, r.actions.allocator, r.attributes.allocator = v.allocator, v.allocator, v.allocator
	r.decoration.parts.allocator = v.allocator
	r.el = dom.create_element(v.doc, "div")
	r.el.user_data = r
	dom.set_attribute(r.el, "data-type", "item")
	if mode == .Sticky do dom.set_attribute(r.el, "data-file-tree-sticky-row", "true")
	else do dom.set_attribute(r.el, "role", "treeitem")
	r.spacing = section(r.el, "spacing")
	r.icon_section = section(r.el, "icon")
	r.content = section(r.el, "content")
	return r
}

// The nodes are freed with the view.
@(private)
row_element_destroy :: proc(v: ^File_Tree_View, r: ^Row_Element) {
	if r.custom_state != nil do v.options.rows.destroy(v.options.rows.data, r.custom_state)
	for a in r.actions {
		delete(a.id)
		free(a, v.allocator)
	}
	for name in r.attributes do delete(name, v.allocator)
	delete(r.path)
	delete(r.guides)
	delete(r.pieces)
	delete(r.segments)
	delete(r.actions)
	delete(r.attributes)
	delete(r.decoration.parts)
	free(r, v.allocator)
}

@(private = "file")
show :: proc(el: ^dom.Element, visible: bool) {if el != nil do dom.toggle_attribute(el, "hidden", !visible)}

// UTF-16 on one line, so that line breaks in names do not make extra rows. Lives until the next layout.
@(private = "file")
line_text :: proc(v: ^File_Tree_View, text: string) -> string16 {
	a := view_arena(v)
	clean := text
	if strings.index_any(text, "\r\n") >= 0 {
		clean, _ = strings.replace_all(clean, "\r\n", " ", a)
		clean, _ = strings.replace_all(clean, "\r", " ", a)
		clean, _ = strings.replace_all(clean, "\n", " ", a)
	}
	return base.string_to_utf16(clean, a)
}

// The name without decorations; a flattened row has the names of all its directories.
@(private)
get_row_name :: proc(v: ^File_Tree_View, row: ^Visible_Row) -> string {
	hooks := &v.options.rows
	if hooks.label != nil do if label, ok := hooks.label(hooks.data, row); ok do return label
	if len(row.flattened_segments) == 0 do return row.name
	b := strings.builder_make(view_arena(v))
	for segment, i in row.flattened_segments {
		if i > 0 do strings.write_byte(&b, '/')
		strings.write_string(&b, segment.name)
	}
	return strings.to_string(b)
}

// Fills the element with a row. `row` lives in the arena of the view.
@(private)
row_element_update :: proc(v: ^File_Tree_View, r: ^Row_Element, row: ^Visible_Row) {
	hooks := &v.options.rows
	path := get_row_path(row)
	sticky := r.mode == .Sticky
	clear(&r.path)
	append(&r.path, path)
	r.index, r.depth, r.kind = row.index, row.depth, row.kind
	el := r.el

	status := Git_Status.None
	has_changes := false
	if v.has_git {
		status = git_status_state_get(v.git, path)
		if status == .None && git_status_state_is_in_ignored_directory(v.git, path) do status = .Ignored
		has_changes = row.kind == .Directory && git_status_state_has_changes_below(v.git, path)
	}
	decoration: Row_Decoration
	has_decoration := false
	if hooks.decoration != nil do decoration, has_decoration = hooks.decoration(hooks.data, row)
	load_label := ""
	#partial switch row.load_state {
	case .Loading: load_label = v.labels.folder_loading
	case .Error: load_label = v.labels.folder_load_error
	}
	name := get_row_name(v, row)

	// Attributes. Paths are not among them, see file_tree_view_path_of.
	LOAD_STATES := #partial [Directory_Load_State]string{.Unloaded = "unloaded", .Loading = "loading", .Error = "error"}
	set_or_remove_attribute(el, "data-item-load-state", LOAD_STATES[row.load_state])
	dom.set_attribute(el, "data-item-type", "folder" if row.kind == .Directory else "file")
	dom.set_attribute(el, "aria-label", accessible_name(v, name, load_label, decoration, status, has_changes))
	set_or_remove_attribute(el, "data-item-selected", "true" if row.is_selected else "")
	set_or_remove_attribute(el, "data-item-git-status", GIT_STATUS_NAME[status])
	set_or_remove_attribute(el, "data-item-contains-git-change", "true" if has_changes else "")
	set_or_remove_attribute(el, "aria-haspopup", "menu" if v.menu_enabled else "")
	if !sticky {
		set_or_remove_attribute(el, "aria-busy", "true" if row.load_state == .Loading else "")
		if row.kind == .Directory do dom.set_aria_bool(el, "aria-expanded", row.is_expanded)
		else do dom.remove_attribute(el, "aria-expanded")
		dom.set_aria_int(el, "aria-level", row.level + 1)
		dom.set_aria_int(el, "aria-posinset", row.pos_in_set + 1)
		dom.set_aria_int(el, "aria-setsize", row.set_size)
		dom.set_aria_bool(el, "aria-selected", row.is_selected)
		dom.set_attribute(el, "tabindex", "0" if row.is_focused else "-1")
		dom.set_id(el, v.focused_row_id if row.is_focused else "")
	}
	session, dragging := file_tree_controller_get_drag_session(v.controller)
	target := view_drop_target(v)
	is_dragged := false
	if dragging do for dragged in session.dragged_paths do if dragged == path do is_dragged = true
	set_or_remove_attribute(el, "data-item-dragging", "true" if is_dragged else "")
	is_target := target.directory_path != "" && target.kind == .Directory && target.directory_path == path
	set_or_remove_attribute(el, "data-item-drag-target", "true" if is_target else "")
	is_renaming := !sticky && v.controller.renaming_path != "" && v.controller.renaming_path == path
	draggable := !is_renaming && file_tree_controller_is_drag_and_drop_enabled(v.controller)
	set_or_remove_attribute(el, "draggable", "true" if draggable else "")
	tooltip := hooks.tooltip(hooks.data, row) if hooks.tooltip != nil else ""
	set_or_remove_attribute(el, "title", tooltip)
	update_custom_attributes(v, r, row)

	// Indentation
	for len(r.guides) < row.depth {
		guide := section(r.spacing, "spacing-item")
		append(&r.guides, guide)
	}
	for guide, i in r.guides do show(guide, i < row.depth)
	show(r.spacing, row.depth > 0)

	// Icon
	icon: Resolved_Icon
	custom_icon := false
	if hooks.icon != nil {
		if named, ok := hooks.icon(hooks.data, row); ok {
			icon = resolve_custom_icon(v.icons, named)
			custom_icon = true
		}
	}
	if !custom_icon do icon = resolve_folder_icon(v.icons, path, row.is_expanded) if row.kind == .Directory else resolve_file_icon(v.icons, path)
	icon_view_update(&r.icon, r.icon_section, icon)
	show(r.icon_section, icon.drawing != .None || icon.width > 0 || !custom_icon)

	update_label(v, r, row, name, is_renaming, target)
	detail := hooks.detail(hooks.data, row) if hooks.detail != nil && !is_renaming else ""
	set_section_text(v, r, &r.detail, "detail", detail)
	set_section_text(v, r, &r.load_label, "load-label", load_label if !is_renaming else "")

	action_lane := v.has_menu_button
	if has_decoration || v.has_git || action_lane {
		if r.decoration.root == nil {
			r.decoration.root = section(r.content, "decoration")
			r.decoration.box = dom.append_child(r.decoration.root, dom.create_element(v.doc, "span"))
		}
		show(r.decoration.root, true)
		update_decoration(v, &r.decoration, decoration, has_decoration)
	} else do show(r.decoration.root, false)

	update_git_lane(v, r, status, has_changes)
	if action_lane && r.action == nil {
		r.action = section(r.el, "action")
		if r.actions_root != nil do dom.insert_before(r.el, r.action, r.actions_root)
		box := dom.append_child(r.action, dom.create_element(v.doc, "span"))
		dom.set_attribute(box, "aria-hidden", "true")
		dom.set_attribute(box, "data-item-action-affordance", "decorative")
	}
	show(r.action, action_lane)
	if action_lane {
		box := r.action.first
		decorative := v.composition.context_menu.button_visibility == .Always
		show(box, decorative)
		if decorative do icon_view_update(&r.action_icon, box, resolve_slot(v.icons, .Ellipsis))
	}
	update_actions(v, r, row, is_renaming)
}

// The visible name followed by what the decorations mean: "index.ts, Git status: modified".
@(private = "file")
accessible_name :: proc(v: ^File_Tree_View, name, load_label: string, decoration: Row_Decoration, status: Git_Status, has_changes: bool) -> string {
	b := strings.builder_make(view_arena(v))
	strings.write_string(&b, name)
	add :: proc(b: ^strings.Builder, text: string) {
		if text == "" do return
		strings.write_string(b, ", ")
		strings.write_string(b, text)
	}
	add(&b, load_label)
	add(&b, decoration_accessible_text(decoration))
	add(&b, v.labels.git_status_titles[status])
	// An ignored folder has no status letter that would take precedence over the dot.
	if has_changes && (status == .None || status == .Ignored) do add(&b, v.labels.contains_git_status_title)
	return strings.to_string(b)
}

@(private = "file")
decoration_accessible_text :: proc(decoration: Row_Decoration) -> string {
	title := base.text_trim(decoration.title)
	return title if title != "" else base.text_trim(decoration.text)
}

@(private = "file")
is_custom_attribute :: proc(name: string) -> bool {
	if len(name) < 6 || !strings.has_prefix(name, "data-") || name[5] == '-' do return false
	for c in transmute([]u8)name[5:] do switch c {
	case 'a' ..= 'z', '0' ..= '9', '-':
	case: return false
	}
	for reserved in ([?]string{"data-file-tree-", "data-icon-", "data-item-", "data-truncate-"}) do if strings.has_prefix(name, reserved) do return false
	return name != "data-type" && name != "data-flattened-truncation"
}

@(private = "file")
update_custom_attributes :: proc(v: ^File_Tree_View, r: ^Row_Element, row: ^Visible_Row) {
	hooks := &v.options.rows
	if hooks.attributes == nil do return
	list := hooks.attributes(hooks.data, row)
	#reverse for name, i in r.attributes {
		kept := false
		for attribute in list do if attribute.name == name do kept = true
		if kept do continue
		dom.remove_attribute(r.el, name)
		delete(name, v.allocator)
		unordered_remove(&r.attributes, i)
	}
	next: for attribute in list {
		if !is_custom_attribute(attribute.name) do continue
		dom.set_attribute(r.el, attribute.name, attribute.value)
		for name in r.attributes do if name == attribute.name do continue next
		append(&r.attributes, strings.clone(attribute.name, v.allocator))
	}
}

// An optional text after the label.
@(private = "file")
set_section_text :: proc(v: ^File_Tree_View, r: ^Row_Element, el: ^^dom.Element, name, text: string) {
	if text != "" {
		if el^ == nil {
			el^ = section(r.content, name, "span")
			// The order is label, detail, load label, decoration.
			if name == "detail" && r.load_label != nil do dom.insert_before(r.content, el^, r.load_label)
			else if r.decoration.root != nil do dom.insert_before(r.content, el^, r.decoration.root)
		}
		dom.set_text(el^, line_text(v, text))
	}
	show(el^, text != "")
}

@(private = "file")
add_label :: proc(r: ^Row_Element, el: ^dom.Element) -> ^dom.Element {
	dom.set_attribute(el, "data-item-label", "")
	return dom.prepend_child(r.content, el)
}

@(private = "file")
update_label :: proc(v: ^File_Tree_View, r: ^Row_Element, row: ^Visible_Row, name: string, is_renaming: bool, target: Drop_Target) {
	hooks := &v.options.rows
	set_or_remove_attribute(r.content, "data-renaming", "true" if is_renaming else "")
	flattened := row.is_flattened && len(row.flattened_segments) > 0

	custom := false
	if hooks.create != nil && !is_renaming {
		if r.custom == nil {
			r.custom = add_label(r, dom.create_element(v.doc, "div"))
			dom.set_attribute(r.custom, "data-item-custom", "")
			r.custom_state = hooks.create(hooks.data, r.custom)
		}
		custom = hooks.update(hooks.data, r.custom_state, r.custom, row)
	}
	show(r.custom, custom)

	has_label := false
	if hooks.label != nil do _, has_label = hooks.label(hooks.data, row)
	highlights: [][2]int
	if !custom && !is_renaming && hooks.highlights != nil do highlights = hooks.highlights(hooks.data, row, name)
	show_flat := !custom && flattened && !has_label && len(highlights) == 0
	show_pieces := !custom && len(highlights) > 0
	show_name := !custom && !show_flat && !show_pieces && !is_renaming

	if show_name {
		if r.name.root == nil {
			r.name = overflow_text_create(v.doc)
			add_label(r, r.name.root)
		}
		priority := Truncate_Priority.Start if v.options.name_truncation_priority == .Start else .End
		overflow_text_set(&r.name, line_text(v, name), {split = .Extension, minimum_length = 5, priority = priority})
	}
	if r.name.root != nil do show(r.name.root, show_name)
	if show_flat do update_flattened(v, r, row, is_renaming, target)
	show(r.flat_root, show_flat)
	if show_pieces do update_pieces(v, r, name, highlights)
	show(r.pieces_root, show_pieces)

	if is_renaming {
		input := view_rename_input(v)
		parent := r.content
		if show_flat do parent = r.segments[len(row.flattened_segments) - 1].el
		if input.parent != parent do dom.prepend_child(parent, input)
		dom.toggle_attribute(input, "data-item-label", parent == r.content)
		dom.set_attribute(input, "aria-label", rename_label(v.labels, name, view_arena(v)))
		sync_input_value(input, v.controller.renaming_value)
		v.rename_row = r
	} else if v.rename_row == r {
		v.rename_row = nil
		dom.remove(v.rename_input)
	}
}

// Leaves the caret alone while the user types.
@(private)
sync_input_value :: proc(input: ^dom.Element, value: string) {
	if base.utf16_to_string(dom.control_value(input), context.temp_allocator) != value {
		dom.control_set_value(input, base.string_to_utf16(value, context.temp_allocator))
	}
}

// "src/main/java": every directory is a drop target of its own.
@(private = "file")
update_flattened :: proc(v: ^File_Tree_View, r: ^Row_Element, row: ^Visible_Row, is_renaming: bool, target: Drop_Target) {
	if r.flat_root == nil {
		r.flat_root = add_label(r, dom.create_element(v.doc, "span"))
		dom.set_attribute(r.flat_root, "data-item-flattened-path", "")
		r.flat_items = dom.append_child(r.flat_root, dom.create_element(v.doc, "span"))
		dom.set_attribute(r.flat_items, "data-item-flattened-subitems", "")
	}
	count := len(row.flattened_segments)
	for len(r.segments) < count {
		s: Segment_Element
		s.separator = dom.append_child(r.flat_items, dom.create_element(v.doc, "span"))
		dom.set_attribute(s.separator, "data-item-flattened-separator", "")
		dom.set_text_utf8(s.separator, "/")
		s.el = dom.append_child(r.flat_items, dom.create_element(v.doc, "span"))
		dom.set_attribute(s.el, "data-item-flattened-subitem", "")
		append(&r.segments, s)
	}
	set_or_remove_attribute(r.flat_items, "data-segments", "13" if count >= 13 else "7" if count >= 7 else "4" if count >= 4 else "")
	dom.toggle_attribute(r.flat_items, "data-renaming", is_renaming)
	for &s, i in r.segments {
		show(s.separator, i > 0 && i < count)
		show(s.el, i < count)
		if i >= count do continue
		segment := row.flattened_segments[i]
		is_last := i == count - 1
		s.path_length = len(segment.path)
		dom.toggle_attribute(s.el, "data-last", is_last)
		dom.toggle_attribute(s.el, "data-renaming", is_last && is_renaming)
		is_target := target.flattened_segment_path != "" && target.flattened_segment_path == segment.path
		set_or_remove_attribute(s.el, "data-item-flattened-subitem-drag-target", "true" if is_target else "")
		if is_last && is_renaming {
			// The input takes the place of the text.
			if s.el.first != nil && s.el.first.kind == .Text do dom.clear_children(s.el)
		} else {
			if s.el.first != nil && s.el.first == v.rename_input do dom.remove(v.rename_input)
			dom.set_text(s.el, line_text(v, segment.name))
		}
	}
}

@(private = "file")
update_pieces :: proc(v: ^File_Tree_View, r: ^Row_Element, name: string, highlights: [][2]int) {
	if r.pieces_root == nil {
		r.pieces_root = add_label(r, dom.create_element(v.doc, "span"))
		dom.set_attribute(r.pieces_root, "data-truncate-container", "truncate")
	}
	count := 0
	add :: proc(v: ^File_Tree_View, r: ^Row_Element, count: ^int, text: string, highlighted: bool) {
		if text == "" do return
		if count^ == len(r.pieces) do append(&r.pieces, dom.append_child(r.pieces_root, dom.create_element(v.doc, "span")))
		piece := r.pieces[count^]
		dom.set_text(piece, line_text(v, text))
		dom.toggle_attribute(piece, "data-item-highlight", highlighted)
		show(piece, true)
		count^ += 1
	}
	at := 0
	for range in highlights {
		start, end := clamp(range[0], at, len(name)), clamp(range[1], at, len(name))
		if end <= start do continue
		add(v, r, &count, name[at:start], false)
		add(v, r, &count, name[start:end], true)
		at = end
	}
	add(v, r, &count, name[at:], false)
	for piece in r.pieces[count:] do show(piece, false)
}

@(private = "file")
update_decoration :: proc(v: ^File_Tree_View, d: ^Decoration_Element, decoration: Row_Decoration, visible: bool) {
	show(d.box, visible)
	if !visible do return
	set_or_remove_attribute(d.box, "title", decoration.title)
	// The accessible name of the row has the text already.
	set_or_remove_attribute(d.box, "aria-hidden", "true" if decoration_accessible_text(decoration) != "" else "")
	icon := decoration.icon if decoration.icon != {} else decoration.leading_icon
	icon_view_update(&d.icon, d.box, resolve_custom_icon(v.icons, icon), d.box.first)

	text := decoration.text if decoration.icon == {} && len(decoration.parts) == 0 else ""
	if text != "" {
		if d.text == nil do d.text = dom.append_child(d.box, dom.create_element(v.doc, "span"))
		dom.set_text(d.text, line_text(v, text))
	}
	show(d.text, text != "")
	parts := decoration.parts if decoration.icon == {} else nil
	for len(d.parts) < len(parts) do append(&d.parts, dom.append_child(d.box, dom.create_element(v.doc, "span")))
	for el, i in d.parts {
		show(el, i < len(parts))
		if i >= len(parts) do continue
		dom.set_text(el, line_text(v, parts[i].text))
		if parts[i].color != "" do dom.style_set(el, .Color, parts[i].color)
		else do dom.style_remove(el, .Color)
	}
}

// The git status has a lane of its own, so that custom decorations can stand next to it.
@(private = "file")
update_git_lane :: proc(v: ^File_Tree_View, r: ^Row_Element, status: Git_Status, has_changes: bool) {
	if v.has_git && r.git == nil {
		r.git = section(r.el, "git")
		if next := r.action if r.action != nil else r.actions_root; next != nil do dom.insert_before(r.el, r.git, next)
		box := dom.append_child(r.git, dom.create_element(v.doc, "span"))
		r.git_text = dom.append_child(box, dom.create_element(v.doc, "span"))
	}
	show(r.git, v.has_git)
	if !v.has_git do return
	box := r.git.first
	letter := GIT_STATUS_LABEL[status]
	dot := letter == "" && has_changes
	show(r.git_text, letter != "")
	if letter != "" do dom.set_text_utf8(r.git_text, letter)
	set_or_remove_attribute(box, "title", v.labels.git_status_titles[status] if letter != "" else v.labels.contains_git_status_title if dot else "")
	if dot || r.git_icon.canvas != nil || r.git_icon.glyph != nil {
		icon: Resolved_Icon
		if dot {
			icon = resolve_slot(v.icons, .Dot)
			icon.width, icon.height = 6, 6
		}
		icon_view_update(&r.git_icon, box, icon)
	}
}

@(private = "file")
update_actions :: proc(v: ^File_Tree_View, r: ^Row_Element, row: ^Visible_Row, is_renaming: bool) {
	hooks := &v.options.rows
	list: []Row_Action
	if hooks.actions != nil && !is_renaming do list = hooks.actions(hooks.data, row)
	if len(list) > 0 && r.actions_root == nil do r.actions_root = section(r.el, "actions")
	show(r.actions_root, len(list) > 0)
	for len(r.actions) < len(list) {
		a := new(Row_Action_Element, v.allocator)
		a.id.allocator = v.allocator
		a.button = dom.append_child(r.actions_root, dom.create_element(v.doc, "div"))
		dom.set_attribute(a.button, "role", "button")
		dom.set_attribute(a.button, "data-item-action", "")
		append(&r.actions, a)
	}
	for a, i in r.actions {
		show(a.button, i < len(list))
		if i >= len(list) do continue
		action := list[i]
		clear(&a.id)
		append(&a.id, action.id)
		a.disabled = action.disabled
		dom.set_attribute(a.button, "title", action.label)
		dom.set_attribute(a.button, "aria-label", action.label)
		set_or_remove_attribute(a.button, "aria-disabled", "true" if action.disabled else "")
		icon_view_update(&a.icon, a.button, resolve_custom_icon(v.icons, action.icon))
	}
}

// Parts that depend on the state of the view, not on the row.
@(private)
row_element_update_state :: proc(v: ^File_Tree_View, r: ^Row_Element, ring_path, hover_path, guide_path: string, guide_depth: int) {
	path := row_element_path(r)
	ringed := ring_path != "" && ring_path == path
	if r.is_ringed != ringed {
		r.is_ringed = ringed
		set_or_remove_attribute(r.el, "data-item-focused", "true" if ringed else "")
	}
	hovered := hover_path != "" && hover_path == path
	if r.is_hovered != hovered {
		r.is_hovered = hovered
		set_or_remove_attribute(r.el, "data-item-context-hover", "true" if hovered else "")
	}
	guide := guide_depth if guide_path != "" && len(path) > len(guide_path) && strings.has_prefix(path, guide_path) else -1
	if guide >= r.depth do guide = -1
	if r.guide != guide {
		if r.guide >= 0 && r.guide < len(r.guides) do dom.remove_attribute(r.guides[r.guide], "data-item-active-guide")
		if guide >= 0 do dom.set_attribute(r.guides[guide], "data-item-active-guide", "")
		r.guide = guide
	}
}
