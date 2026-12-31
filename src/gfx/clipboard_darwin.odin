// General and find pasteboards, plus the pasteboard reading and writing shared with drag and drop.
package gfx

import "core:slice"

@(private = "file")
general :: proc() -> id { return send(id, class("NSPasteboard"), "generalPasteboard") }

// One item carries all formats of the text; files follow as one item each.
@(private)
pasteboard_items :: proc(content: Clipboard_Content) -> id { // autoreleased array of NSPasteboardItem
	items := send(id, class("NSMutableArray"), "array")
	new_item :: proc(items: id) -> id {
		item := new_object("NSPasteboardItem")
		send(nil, items, "addObject:", item)
		release(item)
		return item
	}
	if len(content.text) > 0 || content.html != "" || len(content.custom) > 0 {
		item := new_item(items)
		if len(content.text) > 0 do send(bool, item, "setString:forType:", ns_string16(content.text), NSPasteboardTypeString)
		if content.html != "" do send(bool, item, "setString:forType:", ns_string(content.html), NSPasteboardTypeHTML)
		for c in content.custom do send(bool, item, "setData:forType:", ns_data(c.data), ns_string(c.format))
	}
	for path in content.paths {
		send(bool, new_item(items), "setString:forType:", send(id, ns_file_url(path), "absoluteString"), NSPasteboardTypeFileURL)
	}
	return items
}

@(private)
pasteboard_paths :: proc(board: id, allocator := context.temp_allocator) -> []string {
	options := ns_dictionary()
	ns_set(options, NSPasteboardURLReadingFileURLsOnlyKey, ns_bool(true))
	urls := send(id, board, "readObjectsForClasses:options:", ns_array(class("NSURL")), options)
	return paths_from_urls(urls, allocator)
}

@(private)
pasteboard_text :: proc(board: id, allocator := context.temp_allocator) -> string16 {
	return string16_from_ns(send(id, board, "stringForType:", NSPasteboardTypeString), allocator)
}

clipboard_read_text :: proc(allocator := context.allocator) -> string16 {
	autorelease_pool()
	return pasteboard_text(general(), allocator)
}

clipboard_write_text :: proc(text: string16) {
	autorelease_pool()
	send(int, general(), "clearContents")
	send(bool, general(), "setString:forType:", ns_string16(text), NSPasteboardTypeString)
}

// Replaces the clipboard with all given formats.
clipboard_write :: proc(content: Clipboard_Content) {
	autorelease_pool()
	send(int, general(), "clearContents")
	items := pasteboard_items(content)
	if ns_count(items) > 0 do send(bool, general(), "writeObjects:", items)
}

clipboard_read_html :: proc(allocator := context.allocator) -> string {
	autorelease_pool()
	return string_from_ns(send(id, general(), "stringForType:", NSPasteboardTypeHTML), allocator)
}

// Copied files. The caller owns the slice and the strings.
clipboard_read_paths :: proc(allocator := context.allocator) -> []string {
	autorelease_pool()
	return pasteboard_paths(general(), allocator)
}

// A Clipboard_Custom format; nil if absent.
clipboard_read_custom :: proc(format: string, allocator := context.allocator) -> []u8 {
	autorelease_pool()
	data := send(id, general(), "dataForType:", ns_string(format))
	if data == nil do return nil
	return slice.clone(send([^]u8, data, "bytes")[:send(uint, data, "length")], allocator)
}

// Changes whenever any application writes to the clipboard.
clipboard_change_count :: proc() -> int { return send(int, general(), "changeCount") }

@(private = "file")
find_board :: proc() -> id { return send(id, class("NSPasteboard"), "pasteboardWithName:", NSPasteboardNameFind) }

// The search text that macOS applications share (editor.find.globalFindClipboard).
clipboard_read_find_text :: proc(allocator := context.allocator) -> string16 {
	autorelease_pool()
	return pasteboard_text(find_board(), allocator)
}
clipboard_write_find_text :: proc(text: string16) {
	autorelease_pool()
	send(int, find_board(), "clearContents")
	send(bool, find_board(), "setString:forType:", ns_string16(text), NSPasteboardTypeString)
}
