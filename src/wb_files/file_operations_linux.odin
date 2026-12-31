// Written for Hypercode. The trash of the desktop.
package wb_files

import "hc:base"

// Moves a file, folder or link to the trash; a link itself, not what it points to. Any thread. `trashed` is where it is now, `message` why
// it failed; both in the allocator.
@(private)
trash_item :: proc(path: string, allocator := context.allocator) -> (trashed, message: string, ok: bool) {
	return base.trash_move(path, allocator)
}
