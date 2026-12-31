// Written for Hypercode.
package wb_files

import "base:runtime"
import "core:c"
import "core:strings"
import cf "core:sys/darwin/CoreFoundation"

foreign import walk_Core_Foundation "system:CoreFoundation.framework"

@(private = "file")
@(default_calling_convention = "c")
foreign walk_Core_Foundation {
	@(link_name = "CFStringCreateWithBytes")
	string_create :: proc(allocator: rawptr, bytes: [^]u8, count: c.long, encoding: u32, external: b8) -> rawptr ---
	@(link_name = "CFStringCreateMutableCopy")
	string_mutable_copy :: proc(allocator: rawptr, max_length: c.long, s: rawptr) -> rawptr ---
	@(link_name = "CFStringNormalize")
	string_normalize :: proc(s: rawptr, form: c.long) ---
	@(link_name = "CFStringGetLength")
	string_length :: proc(s: rawptr) -> c.long ---
	@(link_name = "CFRelease")
	object_release :: proc(o: rawptr) ---
}

@(private = "file") UTF8 :: 0x08000100

// NFC, a copy in the allocator.
@(private)
name_for_editor :: proc(name: string, allocator: runtime.Allocator) -> string {
	ascii := true
	for b in transmute([]u8)name do ascii &&= b < 0x80
	if ascii do return strings.clone(name, allocator)
	s := string_create(nil, raw_data(name), c.long(len(name)), UTF8, false)
	if s == nil do return strings.clone(name, allocator)
	defer object_release(s)
	m := string_mutable_copy(nil, 0, s)
	defer object_release(m)
	string_normalize(m, 2) // form C
	size := cf.StringGetMaximumSizeForEncoding(cf.Index(string_length(m)), UTF8) + 1
	buffer := make([]u8, size, allocator)
	if !cf.StringGetCString(cf.String(m), raw_data(buffer), size, UTF8) do return strings.clone(name, allocator)
	return string(cstring(raw_data(buffer)))
}
