// Ported from vscode/src/vs/base/common/jsonEdit.ts (MIT)
package base

import "base:runtime"
import "core:slice"

// Chooses the index at which a new property is inserted.
Json_Get_Insertion_Index :: struct {
	data: rawptr,
	call: proc(data: rawptr, properties: []string) -> int,
}

json_remove_property :: proc(
	text: string16,
	path: Json_Path,
	formatting_options: Json_Formatting_Options,
	allocator := context.allocator,
) -> (
	edits: []Json_Edit,
	ok: bool,
) {
	return json_set_property(text, path, nil, formatting_options, allocator = allocator)
}

// The edits that set the value at `path`, creating missing parents, or that remove it if `value` is nil. Fails where
// upstream throws: the parent has the wrong type, or an index is out of range. Free with json_edits_destroy.
json_set_property :: proc(
	text: string16,
	original_path: Json_Path,
	value: Js_Value,
	formatting_options: Json_Formatting_Options,
	get_insertion_index := Json_Get_Insertion_Index{},
	allocator := context.allocator,
) -> (
	edits: []Json_Edit,
	ok: bool,
) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	temp := context.temp_allocator
	tree: Json_Tree
	json_parse_tree(&tree, text)
	defer json_tree_destroy(&tree)

	is_delete := value == nil
	content := js_value_stringify(value, allocator = temp)
	concat :: proc(parts: ..string) -> string {return text_concat_utf8(context.temp_allocator, ..parts)}
	quote :: proc(key: string) -> string {return js_value_stringify(key, allocator = context.temp_allocator)}
	utf16 :: proc(s: string) -> string16 {return string_to_utf16(s, context.temp_allocator)}

	path := original_path
	parent: ^Json_Node
	last_segment: Json_Segment
	for len(path) > 0 {
		last_segment = path[len(path) - 1]
		path = path[:len(path) - 1]
		parent = json_find_node_at_location(tree.root, path)
		if parent != nil || is_delete do break
		// Wrap the value into the missing parent
		if key, is_key := last_segment.(string); is_key do content = concat("{", quote(key), ":", content, "}")
		else do content = concat("[", content, "]")
	}

	if parent == nil {
		// empty document
		if is_delete do return nil, true // property does not exist, nothing to do
		edit := Json_Edit{content = utf16(content)}
		if tree.root != nil do edit.offset, edit.length = tree.root.offset, tree.root.length
		return json_with_formatting(text, edit, formatting_options, allocator), true
	}

	key, is_key := last_segment.(string)
	index, is_index := last_segment.(int)
	children := parent.children[:]
	edit: Json_Edit
	switch {
	case parent.type == .Object && is_key:
		existing := json_find_node_at_location(parent, {last_segment})
		if existing != nil {
			if !is_delete {
				// set value of existing property
				edit = {existing.offset, existing.length, utf16(content)}
				break
			}
			if existing.parent == nil do return nil, false // Malformed AST
			property_index, _ := slice.linear_search(children, existing.parent)
			remove_begin: int
			remove_end := existing.parent.offset + existing.parent.length
			if property_index > 0 {
				// remove the comma of the previous node
				previous := children[property_index - 1]
				remove_begin = previous.offset + previous.length
			} else {
				remove_begin = parent.offset + 1
				if len(children) > 1 {
					// remove the comma of the next node
					remove_end = children[1].offset
				} else {
					// remove the trailing comma of the only node
					scanner := json_scanner_create(text, true, temp)
					json_scanner_set_position(&scanner, remove_end)
					if json_scanner_scan(&scanner) == .Comma_Token do remove_end = scanner.pos
				}
			}
			edit = {remove_begin, remove_end - remove_begin, ""}
		} else {
			if is_delete do return nil, true // property does not exist, nothing to do
			new_property := concat(quote(key), ": ", content)
			at := len(children)
			if get_insertion_index.call != nil {
				names := make([]string, len(children), temp)
				for p, i in children do names[i] = p.children[0].value.(string) or_else ""
				at = get_insertion_index.call(get_insertion_index.data, names)
			}
			if at > len(children) do return nil, false
			if at > 0 {
				previous := children[at - 1]
				edit = {previous.offset + previous.length, 0, utf16(concat(",", new_property))}
			} else if len(children) == 0 {
				edit = {parent.offset + 1, 0, utf16(new_property)}
			} else {
				edit = {parent.offset + 1, 0, utf16(concat(new_property, ","))}
			}
		}
	case parent.type == .Array && is_index:
		if !is_delete {
			// Insert
			if len(children) == 0 || index == 0 {
				edit = {parent.offset + 1, 0, utf16(content if len(children) == 0 else concat(content, ","))}
			} else {
				at := len(children) if index == -1 || index > len(children) else index
				if at < 1 do return nil, false
				previous := children[at - 1]
				edit = {previous.offset + previous.length, 0, utf16(concat(",", content))}
			}
		} else if len(children) == 1 {
			// only item
			edit = {parent.offset + 1, parent.length - 2, ""}
		} else if index >= 0 && index == len(children) - 1 {
			// last item
			previous := children[index - 1]
			offset := previous.offset + previous.length
			edit = {offset, parent.offset + parent.length - 1 - offset, ""}
		} else {
			if index < 0 || index >= len(children) do return nil, false
			edit = {children[index].offset, children[index + 1].offset - children[index].offset, ""}
		}
	case:
		return nil, false // Can not add index/property to parent of this type
	}
	return json_with_formatting(text, edit, formatting_options, allocator), true
}

// Applies the edit, formats the lines it touches, and returns one edit with all changes.
json_with_formatting :: proc(
	text: string16,
	edit: Json_Edit,
	formatting_options: Json_Formatting_Options,
	allocator := context.allocator,
) -> []Json_Edit {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	// apply the edit
	new_text := json_apply_edit(text, edit, context.temp_allocator)

	// format the new text
	begin := edit.offset
	end := edit.offset + len(edit.content)
	if edit.length == 0 || len(edit.content) == 0 { 	// insert or remove
		for begin > 0 && !json_is_eol(new_text, begin - 1) do begin -= 1
		for end < len(new_text) && !json_is_eol(new_text, end) do end += 1
	}
	edits := json_format(new_text, Json_Range{begin, end - begin}, formatting_options, context.temp_allocator)

	// apply the formatting edits and track the begin and end offsets of the changes
	#reverse for curr in edits {
		new_text = json_apply_edit(new_text, curr, context.temp_allocator)
		begin = min(begin, curr.offset)
		end = max(end, curr.offset + curr.length)
		end += len(curr.content) - curr.length
	}
	// create a single edit with all changes
	edit_length := len(text) - (len(new_text) - end) - begin
	result := make([]Json_Edit, 1, allocator)
	result[0] = {begin, edit_length, text_clone_utf16(new_text[begin:min(end, len(new_text))], allocator)}
	return result
}

// Owned by the caller.
json_apply_edit :: proc(text: string16, edit: Json_Edit, allocator := context.allocator) -> string16 {
	n := len(text)
	return text_concat_utf16(
		allocator,
		text[:clamp(edit.offset, 0, n)],
		edit.content,
		text[clamp(edit.offset + edit.length, 0, n):],
	)
}

// Owned by the caller. Fails for edits that overlap or leave the text, where upstream throws.
json_apply_edits :: proc(
	text: string16,
	edits: []Json_Edit,
	allocator := context.allocator,
) -> (
	result: string16,
	ok: bool,
) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	sorted := slice.clone(edits, context.temp_allocator)
	slice.stable_sort_by(sorted, proc(a, b: Json_Edit) -> bool {
		return a.offset < b.offset || (a.offset == b.offset && a.length < b.length)
	})
	buf := text_buffer(u16, len(text), allocator)
	last := 0
	for e in sorted {
		if e.offset < last || e.offset + e.length > len(text) {
			delete(buf)
			return "", false
		}
		text_append(&buf, text[last:e.offset])
		text_append(&buf, e.content)
		last = e.offset + e.length
	}
	text_append(&buf, text[last:])
	return text_finish(buf), true
}
