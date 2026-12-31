// Written for Hypercode.
package wb_files

import "base:runtime"
import "core:strings"

// A copy in the allocator. A name is bytes on Linux: another form of it would be another file.
@(private)
name_for_editor :: proc(name: string, allocator: runtime.Allocator) -> string {
	return strings.clone(name, allocator)
}
