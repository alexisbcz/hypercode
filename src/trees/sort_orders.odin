// Written for Hypercode after vscode/src/vs/workbench/contrib/files/browser/views/explorerViewer.ts, FileSorter (MIT).
// The sort orders of the VS Code explorer (explorer.sortOrder, explorer.sortOrderLexicographicOptions) as comparators for trees. Names are compared with the natural order of
// the path store, which ignores case, not with a locale's collation.
package trees

import "base:runtime"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
import "hc:base"
import "hc:path_store"

Explorer_Sort_Order :: enum u8 {
	Default, // folders before files, by name
	Mixed, // by name, files interwoven with folders
	Files_First, // files before folders, by name
	Type, // folders before files, by extension, then by name
	Modified, // folders before files, by modification date, newest first
	Folders_Nests_Files, // folders, then files with nested files, then other files; by name
}

Explorer_Lexicographic_Option :: enum u8 {
	Default, // natural order without case
	Upper, // names that start with an upper-case letter first
	Lower, // names that start with a lower-case letter first
	Unicode, // by code units; 'Z' before 'a'
}

// Must outlive the trees that use its comparator. Call file_tree_controller_set_sort after changing it.
Explorer_Sorter :: struct {
	order:         Explorer_Sort_Order,
	lexicographic: Explorer_Lexicographic_Option,
	reverse:       bool, // explorer.sortOrderReverse
	data:          rawptr,
	// Modification time of a path in any unit; 0 = unknown. Required by Modified.
	modified_time: proc(data: rawptr, path: string) -> i64,
	// Whether a file has nested files. Used by Folders_Nests_Files.
	has_nests:     proc(data: rawptr, path: string) -> bool,
}

// The default order with default options returns the zero comparator, which selects the fast path of the path store.
explorer_sort_comparator :: proc(s: ^Explorer_Sorter) -> Sort_Comparator {
	if s.order == .Default && s.lexicographic == .Default && !s.reverse do return {}
	return {s, compare_explorer_entries}
}

// Restores the order in which the caller lists the keys: for outlines, search results and other trees with an order of their
// own. `rank` must be defined for every key, including directories.
Rank_Sorter :: struct {
	data: rawptr,
	rank: proc(data: rawptr, path: string) -> int,
}

rank_sort_comparator :: proc(s: ^Rank_Sorter) -> Sort_Comparator {
	return {s, proc(data: rawptr, left, right: ^Sort_Entry) -> int {
		sorter := cast(^Rank_Sorter)data
		a, b, siblings := entries_at_common_depth(left, right)
		if !siblings do return len(left.segments) - len(right.segments)
		if order := sorter.rank(sorter.data, a) - sorter.rank(sorter.data, b); order != 0 do return order
		return path_store.compare_segment_values(get_base_name(a), get_base_name(b))
	}}
}

// The entries, or the ancestors of them that are siblings, as slices of the paths. Comparators see whole paths when a list is
// sorted, and siblings when one item is inserted. siblings = false when one path contains the other or both are the same.
@(private = "file")
entries_at_common_depth :: proc(left, right: ^Sort_Entry) -> (a, b: string, siblings: bool) {
	shared := 0
	at := 0
	n := min(len(left.segments), len(right.segments))
	for shared < n && left.segments[shared] == right.segments[shared] {
		at += len(left.segments[shared]) + 1
		shared += 1
	}
	if shared == n do return left.path, right.path, false
	a = left.path[:min(at + len(left.segments[shared]) + 1, len(left.path))]
	b = right.path[:min(at + len(right.segments[shared]) + 1, len(right.path))]
	return a, b, true
}

@(private = "file")
compare_explorer_entries :: proc(data: rawptr, left, right: ^Sort_Entry) -> int {
	s := cast(^Explorer_Sorter)data
	a, b, siblings := entries_at_common_depth(left, right)
	if !siblings do return len(left.segments) - len(right.segments)
	if s.reverse do a, b = b, a

	a_folder, b_folder := is_directory_path(a), is_directory_path(b)
	name_a, name_b := get_base_name(a), get_base_name(b)
	if a_folder != b_folder && s.order != .Mixed do return -1 if a_folder != (s.order == .Files_First) else 1
	#partial switch s.order {
	case .Type:
		if a_folder do break
		if order := compare_extensions(name_a, name_b, s.lexicographic); order != 0 do return order
	case .Modified:
		if s.modified_time == nil do break
		time_a, time_b := s.modified_time(s.data, a), s.modified_time(s.data, b)
		if time_a != time_b do return -1 if time_a > time_b else 1
	case .Folders_Nests_Files:
		if a_folder || s.has_nests == nil do break
		nests_a, nests_b := s.has_nests(s.data, a), s.has_nests(s.data, b)
		if nests_a != nests_b do return -1 if nests_a else 1
	}
	return compare_names(name_a, name_b, s.lexicographic)
}

// Without the dot; "" for dotfiles like ".gitignore".
@(private = "file")
extension :: proc(name: string) -> string {
	if len(name) == 0 || name[0] == '.' do return ""
	i := strings.last_index_byte(name, '.')
	return "" if i <= 0 else name[i + 1:]
}

// Without case.
@(private = "file")
compare_extensions :: proc(a, b: string, option: Explorer_Lexicographic_Option) -> int {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	x := base.text_to_lower_case(extension(a), context.temp_allocator)
	y := base.text_to_lower_case(extension(b), context.temp_allocator)
	if x == y do return 0
	if option == .Unicode do return -1 if base.text_less(x, y) else 1
	return path_store.compare_segment_values(x, y)
}

@(private = "file")
compare_names :: proc(a, b: string, option: Explorer_Lexicographic_Option) -> int {
	if a == b do return 0
	#partial switch option {
	case .Unicode: return -1 if base.text_less(a, b) else 1
	case .Upper, .Lower:
		first_a, _ := utf8.decode_rune_in_string(a)
		first_b, _ := utf8.decode_rune_in_string(b)
		if unicode.is_upper(first_a) && unicode.is_lower(first_b) do return -1 if option == .Upper else 1
		if unicode.is_lower(first_a) && unicode.is_upper(first_b) do return 1 if option == .Upper else -1
	}
	return path_store.compare_segment_values(a, b)
}

// Sorts a tree anew. Expansion, selection, focus, search and the load state of folders are kept; running loads are cancelled.
file_tree_controller_set_sort :: proc(c: ^File_Tree_Controller, sort: Sort_Comparator) -> Error {
	expanded := file_tree_controller_get_expanded_paths(c, c.allocator)
	defer delete_strings(expanded, c.allocator)
	unloaded := make([dynamic]string, c.allocator)
	defer delete(unloaded)
	for directory in known_directories(c) {
		state, err := file_tree_controller_get_directory_load_state(c, directory)
		base.error_destroy(err)
		if err == nil && state != .Loaded do append(&unloaded, directory)
	}
	previous, was_presorted := c.options.sort, c.options.presorted
	c.options.sort, c.options.presorted = sort, false
	err := file_tree_controller_reset_paths(c, {paths = listed_paths(c), unloaded_directories = unloaded[:], initial_expanded_paths = expanded})
	if err != nil {
		c.options.sort, c.options.presorted = previous, was_presorted
		return err
	}
	// A tree that starts expanded has opened the folders that were closed.
	if c.options.initial_expansion != 0 && !c.destroyed do file_tree_controller_set_expanded_paths(c, expanded)
	return nil
}
