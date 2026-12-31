// Ported from pierrecomputer/pierre/packages/trees/src/utils/fileTreeLabels.ts (Apache-2.0)
package trees

import "core:strings"

DEFAULT_LABELS := Labels {
	folder_loading = "Loading…",
	folder_load_error = "Load failed",
	search_placeholder = "Search…",
	search_aria_label = "Search files",
	context_menu_trigger = "Options",
	rename_item = "Rename %s",
	git_status_titles = {
		.None = "",
		.Added = "Git status: added",
		.Deleted = "Git status: deleted",
		.Ignored = "Git status: ignored",
		.Modified = "Git status: modified",
		.Renamed = "Git status: renamed",
		.Untracked = "Git status: untracked",
	},
	contains_git_status_title = "Contains git status items",
}

// Fills in the default of every empty label.
resolve_labels :: proc(labels: Labels) -> Labels {
	pick :: proc(values: ..string) -> string {
		for value in values do if value != "" do return value
		return ""
	}
	d := &DEFAULT_LABELS
	out := Labels {
		folder_loading            = pick(labels.folder_loading, d.folder_loading),
		folder_load_error         = pick(labels.folder_load_error, d.folder_load_error),
		search_placeholder        = pick(labels.search_placeholder, d.search_placeholder),
		search_aria_label         = pick(labels.search_aria_label, labels.search_placeholder, d.search_aria_label),
		context_menu_trigger      = pick(labels.context_menu_trigger, d.context_menu_trigger),
		rename_item               = pick(labels.rename_item, d.rename_item),
		contains_git_status_title = pick(labels.contains_git_status_title, d.contains_git_status_title),
	}
	for title, status in labels.git_status_titles do out.git_status_titles[status] = pick(title, d.git_status_titles[status])
	return out
}

// The strings are owned by the caller: labels_destroy.
@(private)
labels_clone :: proc(labels: Labels, allocator := context.allocator) -> Labels {
	out := labels
	for field in label_fields(&out) do field^ = strings.clone(field^, allocator)
	return out
}

@(private)
labels_destroy :: proc(labels: ^Labels, allocator := context.allocator) {
	for field in label_fields(labels) do delete(field^, allocator)
	labels^ = {}
}

@(private = "file")
label_fields :: proc(l: ^Labels) -> (out: [7 + len(Git_Status)]^string) {
	out = {
		0 = &l.folder_loading,
		1 = &l.folder_load_error,
		2 = &l.search_placeholder,
		3 = &l.search_aria_label,
		4 = &l.context_menu_trigger,
		5 = &l.rename_item,
		6 = &l.contains_git_status_title,
		7 ..< 7 + len(Git_Status) = nil,
	}
	for &title, status in l.git_status_titles do out[7 + int(status)] = &title
	return
}

@(private)
rename_label :: proc(labels: ^Labels, name: string, allocator := context.temp_allocator) -> string {
	text, _ := strings.replace(labels.rename_item, "%s", name, 1, allocator)
	return text
}
