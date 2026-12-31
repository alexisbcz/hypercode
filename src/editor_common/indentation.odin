// Ported from vscode/src/vs/editor/common/core/misc/indentation.ts (MIT)
package editor_common

import "hc:base"

// Rewrites the leading white space with tabs or spaces. Always a new string, owned by the caller.
normalize_indentation :: proc(str: string16, indent_size: int, insert_spaces: bool, allocator := context.allocator) -> string16 {
	first := base.first_non_whitespace_index(str)
	if first == -1 do first = len(str)
	units := base.text_units(str)

	spaces := 0
	for u in units[:first] {
		if u == '\t' do spaces = cursor_columns_next_indent_tab_stop(spaces, indent_size)
		else do spaces += 1
	}
	tabs := 0
	if !insert_spaces {
		tabs = spaces / indent_size
		spaces %= indent_size
	}
	out := make([dynamic]u16, 0, tabs + spaces + len(units) - first, allocator)
	for _ in 0 ..< tabs do append(&out, '\t')
	for _ in 0 ..< spaces do append(&out, ' ')
	append(&out, ..units[first:])
	return string16(out[:])
}
