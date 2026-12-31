// Ported from vscode/src/vs/base/common/dataTransfer.ts (MIT)
package base

import "core:strings"

Data_Transfer_File :: struct {
	id:   string,
	name: string,
	uri:  Maybe(Uri),
	data: rawptr,
	// The caller gets a promise reference.
	read: proc(data: rawptr) -> ^Promise([]u8),
}

// Owns its strings and its uri. `data` belongs to whoever created the item; `destroy_data` frees it.
Data_Transfer_Item :: struct {
	id:           Maybe(string),
	value:        Maybe(string), // the text, if it is known without waiting
	file:         Maybe(Data_Transfer_File),
	data:         rawptr,
	read_string:  proc(data: rawptr) -> ^Promise(string), // for text that is fetched on demand
	destroy_data: proc(data: rawptr),
}

create_string_data_transfer_item :: proc(value: string, id: Maybe(string) = nil, allocator := context.allocator) -> ^Data_Transfer_Item {
	item := new(Data_Transfer_Item, allocator)
	item.value = strings.clone(value, allocator)
	if s, ok := id.?; ok do item.id = strings.clone(s, allocator)
	return item
}

// For text that is not known yet. `read_string` may be called several times.
create_lazy_string_data_transfer_item :: proc(
	data: rawptr,
	read_string: proc(data: rawptr) -> ^Promise(string),
	id: Maybe(string) = nil,
	destroy_data: proc(data: rawptr) = nil,
	allocator := context.allocator,
) -> ^Data_Transfer_Item {
	item := new(Data_Transfer_Item, allocator)
	item.data, item.read_string, item.destroy_data = data, read_string, destroy_data
	if s, ok := id.?; ok do item.id = strings.clone(s, allocator)
	return item
}

create_file_data_transfer_item :: proc(
	file_name: string,
	uri: Maybe(Uri),
	data: rawptr,
	read: proc(data: rawptr) -> ^Promise([]u8),
	id: Maybe(string) = nil,
	destroy_data: proc(data: rawptr) = nil,
	allocator := context.allocator,
) -> ^Data_Transfer_Item {
	item := new(Data_Transfer_Item, allocator)
	file := Data_Transfer_File{generate_uuid(allocator), strings.clone(file_name, allocator), nil, data, read}
	if u, ok := uri.?; ok do file.uri = uri_clone(u, allocator)
	item.file, item.data, item.destroy_data = file, data, destroy_data
	if s, ok := id.?; ok do item.id = strings.clone(s, allocator)
	return item
}

data_transfer_item_destroy :: proc(item: ^Data_Transfer_Item, allocator := context.allocator) {
	if item.destroy_data != nil do item.destroy_data(item.data)
	if s, ok := item.id.?; ok do delete(s, allocator)
	if s, ok := item.value.?; ok do delete(s, allocator)
	if file, ok := item.file.?; ok {
		delete(file.id, allocator)
		delete(file.name, allocator)
		if u, has_uri := file.uri.?; has_uri do uri_destroy(u, allocator)
	}
	free(item, allocator)
}

// `asString`; "" for files. The caller gets a promise reference. The text is borrowed from the item or the promise.
data_transfer_item_as_string :: proc(item: ^Data_Transfer_Item) -> ^Promise(string) {
	if value, ok := item.value.?; ok do return promise_resolved(value)
	if item.read_string != nil do return item.read_string(item.data)
	return promise_resolved("")
}

// Maps lower-case mime types to one or more items, in insertion order. Owns the items, which must come from the same
// allocator. Iterate with js_map_next over `entries`.
VS_Data_Transfer :: struct {
	entries: Js_Map(string, [dynamic]^Data_Transfer_Item),
}

vs_data_transfer_init :: proc(t: ^VS_Data_Transfer, allocator := context.allocator) {
	js_map_init(&t.entries, allocator)
}

vs_data_transfer_destroy :: proc(t: ^VS_Data_Transfer) {
	for &e in t.entries.entries do if e.live {
		destroy_items(e.value)
		delete(e.key, e.value.allocator)
	}
	js_map_destroy(&t.entries)
}

@(private = "file")
destroy_items :: proc(items: [dynamic]^Data_Transfer_Item) {
	for item in items do data_transfer_item_destroy(item, items.allocator)
	delete(items)
}

@(private = "file")
to_key :: proc(mime_type: string) -> string {return text_to_lower_case(mime_type, context.temp_allocator)}

// The number of different mime types.
vs_data_transfer_size :: proc(t: ^VS_Data_Transfer) -> int {return js_map_len(&t.entries)}

// Matches exactly, without wildcards.
vs_data_transfer_has :: proc(t: ^VS_Data_Transfer, mime_type: string) -> bool {
	return js_map_has(&t.entries, to_key(mime_type))
}

// Allows wildcards such as `image/*`. The special mime type `files` matches any file in the data transfer.
vs_data_transfer_matches :: proc(t: ^VS_Data_Transfer, pattern: string) -> bool {
	mimes := make([dynamic]string, context.temp_allocator)
	has_file := false
	cursor: Js_Map_Cursor
	for mime, items in js_map_next(&t.entries, &cursor) {
		append(&mimes, mime)
		for item in items do if item.file != nil do has_file = true
	}
	if has_file do append(&mimes, "files")
	return matches_normalized(to_key(pattern), mimes[:])
}

// The first item for `mime_type`, borrowed; nil if there is none.
vs_data_transfer_get :: proc(t: ^VS_Data_Transfer, mime_type: string) -> ^Data_Transfer_Item {
	items := js_map_get(&t.entries, to_key(mime_type)) or_else nil
	return items[0] if len(items) > 0 else nil
}

// Adds an item and keeps the existing ones for `mime_type`. Like upstream, it only finds them if `mime_type` is in lower
// case; otherwise it acts like vs_data_transfer_replace.
vs_data_transfer_append :: proc(t: ^VS_Data_Transfer, mime_type: string, value: ^Data_Transfer_Item) {
	if existing := js_map_get_ptr(&t.entries, mime_type); existing != nil do append(existing, value)
	else do vs_data_transfer_replace(t, mime_type, value)
}

// Replaces all items for `mime_type`.
vs_data_transfer_replace :: proc(t: ^VS_Data_Transfer, mime_type: string, value: ^Data_Transfer_Item) {
	if t.entries.entries.allocator.procedure == nil do vs_data_transfer_init(t)
	allocator := t.entries.entries.allocator
	key := to_key(mime_type)
	items := make([dynamic]^Data_Transfer_Item, 0, 1, allocator)
	append(&items, value)
	if existing := js_map_get_ptr(&t.entries, key); existing != nil {
		destroy_items(existing^)
		existing^ = items
		return
	}
	js_map_set(&t.entries, strings.clone(key, allocator), items)
}

vs_data_transfer_delete :: proc(t: ^VS_Data_Transfer, mime_type: string) {
	key := to_key(mime_type)
	for &e in t.entries.entries do if e.live && e.key == key {
		owned := e.key
		items := js_map_delete(&t.entries, key) or_else nil
		delete(owned, items.allocator)
		destroy_items(items)
		return
	}
}

matches_mime_type :: proc(pattern: string, mime_types: []string) -> bool {
	normalized := make([]string, len(mime_types), context.temp_allocator)
	for mime, i in mime_types do normalized[i] = to_key(mime)
	return matches_normalized(to_key(pattern), normalized)
}

@(private = "file")
matches_normalized :: proc(pattern: string, mime_types: []string) -> bool {
	if pattern == "*/*" do return len(mime_types) > 0
	for mime in mime_types do if mime == pattern do return true
	// Wildcard, such as `image/*`: ^([a-z]+)\/\*$
	if !strings.has_suffix(pattern, "/*") || len(pattern) < 3 do return false
	for c in transmute([]u8)pattern[:len(pattern) - 2] do if c < 'a' || c > 'z' do return false
	for mime in mime_types do if strings.has_prefix(mime, pattern[:len(pattern) - 1]) do return true
	return false
}

// http://amundsen.com/hypermedia/urilist/. Joins the entries without duplicates.
uri_list_create :: proc(entries: []Uri, allocator := context.allocator) -> string {
	seen: Js_Set(string)
	js_set_init(&seen, context.temp_allocator)
	for uri in entries do js_set_add(&seen, uri_to_string(uri, false, context.temp_allocator))
	return strings.join(js_set_items(&seen, context.temp_allocator), "\r\n", allocator)
}

// The entries without comment lines. They borrow from `str`; the slice is owned by the caller.
uri_list_parse :: proc(str: string, allocator := context.allocator) -> []string {
	out := make([dynamic]string, allocator)
	for line in text_split(str, "\r\n", context.temp_allocator) {
		if !strings.has_prefix(line, "#") do append(&out, line)
	}
	return out[:]
}
