// Written for Hypercode. The Trash of macOS.
package wb_files

import "base:intrinsics"
import "core:c"
import "core:strings"

foreign import trash_objc {
	"system:objc",
	"system:Foundation.framework",
}

@(private = "file")
@(default_calling_convention = "c")
foreign trash_objc {
	objc_getClass :: proc(name: cstring) -> rawptr ---
	sel_registerName :: proc(name: cstring) -> ^intrinsics.objc_selector ---
	objc_msgSend :: proc(self: ^intrinsics.objc_object, op: ^intrinsics.objc_selector, #c_vararg args: ..any) --- // as base:runtime declares it
	objc_autoreleasePoolPush :: proc() -> rawptr ---
	objc_autoreleasePoolPop :: proc(pool: rawptr) ---
}

@(private = "file")
Get :: #type proc "c" (object, selector: rawptr) -> rawptr
@(private = "file")
Get_Text :: #type proc "c" (object, selector: rawptr) -> cstring
@(private = "file")
From_Path :: #type proc "c" (object, selector: rawptr, text: cstring, is_directory: b8, base: rawptr) -> rawptr
@(private = "file")
Trash_Item :: #type proc "c" (object, selector: rawptr, url: rawptr, resulting, error: ^rawptr) -> c.bool

// Moves a file, folder or link to the Trash; a link itself, not what it points to. Any thread. `trashed` is where it is now, `message` why
// it failed; both in the allocator.
@(private)
trash_item :: proc(path: string, allocator := context.allocator) -> (trashed, message: string, ok: bool) {
	pool := objc_autoreleasePoolPush()
	defer objc_autoreleasePoolPop(pool)
	send := rawptr(objc_msgSend)
	selector :: proc(name: cstring) -> rawptr {return rawptr(sel_registerName(name))}

	manager := (Get)(send)(objc_getClass("NSFileManager"), selector("defaultManager"))
	// With `is_directory` false nothing looks at the disk, and no slash is added
	url := (From_Path)(send)(objc_getClass("NSURL"), selector("fileURLWithFileSystemRepresentation:isDirectory:relativeToURL:"), strings.clone_to_cstring(path, context.temp_allocator), false, nil)
	if manager == nil || url == nil do return "", strings.clone("The path is not valid", allocator), false
	result, error: rawptr
	if !(Trash_Item)(send)(manager, selector("trashItemAtURL:resultingItemURL:error:"), url, &result, &error) {
		text: cstring
		if error != nil {
			if description := (Get)(send)(error, selector("localizedDescription")); description != nil do text = (Get_Text)(send)(description, selector("UTF8String"))
		}
		return "", strings.clone(string(text) if text != nil else "The Trash is not available", allocator), false
	}
	if result != nil {
		if place := (Get_Text)(send)(result, selector("fileSystemRepresentation")); place != nil do trashed = strings.clone(string(place), allocator)
	}
	return trashed, "", true
}
