// Ported from vscode/src/vs/workbench/services/search/common/queryBuilder.ts (MIT)
// From the boxes of the view to folders and patterns. A query is immutable while a search runs; it is made and freed on the main
// thread.
package wb_search

import "core:fmt"
import "core:os"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"
import wb "hc:workbench"
import "hc:wb_files"

// What the user asks for. Strings are borrowed.
Search_Request :: struct {
	using pattern:           Search_Pattern,
	include, exclude:        string, // comma separated globs, or paths that start with "./"
	ignore_exclude_settings: bool, // also look into what files.exclude, search.exclude and ignore files hide
	only_open_editors:       bool,
	context_lines:           int, // -1: the results have no lines
	max_results:             int, // 0: the setting
}

@(private)
Query_Root :: struct {
	path:         string, // of a folder
	include:      [dynamic]base.Parsed_Pattern, // relative to `path`
	everything:   bool, // one of the search paths was the root itself
	starts:       [dynamic]string, // folders below that are enough; none = all
	excludes:     ^wb_files.Exclude_Rules, // from the settings
	ignore_case:  bool,
	use_ignore_files, use_global_ignore_files, use_parent_ignore_files, follow_symlinks: bool,
}

// The contents of an editor that are not on disk.
@(private)
Query_Document :: struct {
	path:     string, // of the file, or the URI of an untitled document; see result_uri
	text:     string, // normalized
	is_alone: bool, // no file: searched without being found by the walk
}

@(private)
Search_Query :: struct {
	pattern:       ^Compiled_Pattern,
	roots:         [dynamic]Query_Root, // walked
	files:         [dynamic]string, // searched as well
	include:       [dynamic]base.Parsed_Pattern, // relative to the root
	exclude:       [dynamic]base.Parsed_Pattern,
	exclude_paths: [dynamic]base.Parsed_Pattern, // of absolute paths
	documents:     map[string]Query_Document, // by document_key
	context_lines: int,
	max_results:   i64,
	max_file_size: i64,
	limited_paths: bool, // the user named paths to search
}

@(private)
Path_Segments :: struct {
	paths: [dynamic]Search_Path,
	globs: [dynamic]string,
}

@(private)
Search_Path :: struct {
	path:    string, // absolute
	pattern: string, // "" = all of it
}

// Splits at commas that are not in braces or brackets, and trims. In the temp allocator.
@(private = "file")
split_patterns :: proc(text: string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	braces, brackets, start := 0, 0, 0
	for i in 0 ..= len(text) {
		if i < len(text) {
			switch text[i] {
			case '{': braces += 1
			case '}': braces = max(0, braces - 1)
			case '[': brackets += 1
			case ']': brackets = max(0, brackets - 1)
			}
			if text[i] != ',' || braces > 0 || brackets > 0 do continue
		}
		if part := strings.trim_space(text[start:i]); part != "" do append(&out, part)
		start = i + 1
	}
	return out[:]
}

@(private = "file")
is_search_path :: proc(s: string) -> bool {
	if base.path_is_absolute(s) do return true
	rest := strings.trim_prefix(s, ".")
	if rest == s do return false
	rest = strings.trim_prefix(rest, ".")
	return rest == "" || rest[0] == '/'
}

@(private = "file")
clean_glob :: proc(s: string) -> string {
	return strings.trim_right(strings.trim_prefix(s, "./"), "/")
}

// The error is for the user. All in the temp allocator.
@(private = "file")
parse_segments :: proc(w: ^wb.Workbench, text: string) -> (out: Path_Segments, error: string) {
	t := context.temp_allocator
	out.paths.allocator, out.globs.allocator = t, t
	for part in split_patterns(text) {
		s := part
		if base.IS_WINDOWS do s, _ = strings.replace_all(s, "\\", "/", t)
		if s == "~" || strings.has_prefix(s, "~/") do s = strings.concatenate({base.home_folder(t), s[1:]}, t)
		if !is_search_path(s) {
			s = strings.trim_right(s, "/")
			if s == "" do continue
			if s[0] == '.' do s = strings.concatenate({"*", s}, t) // ".js"
			for form in ([2]string{"**/%s/**", "**/%s"}) {
				glob, _ := strings.replace_all(fmt.tprintf(form, s), "**/**", "**", t)
				append(&out.globs, glob)
			}
			continue
		}
		// Split off the glob
		path, glob := s, ""
		if at := strings.index_any(s, "*{}()[]?"); at >= 0 {
			slash := strings.last_index_byte(s[:at], '/')
			if slash >= 0 do path, glob = s[:slash + 1], clean_glob(s[slash + 1:])
		}
		add :: proc(out: ^Path_Segments, path, first, second: string) {
			pattern := first if second == "" else second if first == "" else fmt.tprintf("%s/%s", first, second)
			append(&out.paths, Search_Path{path, pattern})
		}
		folders := w.workspace.folders
		switch {
		case base.path_is_absolute(path):
			full := trim_slash(base.path_normalize(path, t))
			// Below a workspace folder, its settings and ignore files count
			best := ""
			for folder in folders {
				root := trim_slash(base.uri_fs_path(folder.uri, t))
				if is_below(full, root) && len(root) > len(best) do best = root
			}
			if best != "" do add(&out, best, strings.trim_prefix(full[len(best):], "/"), glob)
			else do add(&out, full, glob, "")
		case len(folders) == 0:
		case len(folders) == 1:
			root := base.uri_fs_path(folders[0].uri, t)
			if path == ".." || strings.has_prefix(path, "../") do add(&out, trim_slash(base.path_resolve(root, path, allocator = t)), glob, "")
			else do add(&out, trim_slash(root), clean_glob("" if path == "." else path), glob)
		case:
			rest := strings.trim_prefix(strings.trim_prefix(path, "."), "/")
			if clean_glob(rest) == "" do continue // means nothing with several folders
			found := false
			for folder in folders {
				if !strings.has_prefix(rest, folder.name) do continue
				tail := rest[len(folder.name):]
				if tail != "" && tail[0] != '/' do continue
				found = true
				add(&out, trim_slash(base.uri_fs_path(folder.uri, t)), clean_glob(strings.trim_prefix(tail, "/")), glob)
			}
			if !found do return out, fmt.tprintf("Workspace folder does not exist: %s", clean_glob(rest))
		}
	}
	return
}

@(private)
trim_slash :: proc(path: string) -> string {
	if base.IS_WINDOWS && len(path) == 3 && path[1] == ':' do return path // "c:/"
	return path[:len(path) - 1] if len(path) > 1 && path[len(path) - 1] == '/' else path
}

// Also true for the folder itself.
@(private)
is_below :: proc(path, folder: string) -> bool {
	return strings.has_prefix(path, folder) && (len(path) == len(folder) || strings.has_suffix(folder, "/") || path[len(folder)] == '/')
}

// So that a path matches itself.
@(private)
escape_glob :: proc(path: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for r in path {
		switch r {
		case '?', '*', '[', ']', '{', '}':
			strings.write_byte(&b, '[')
			strings.write_rune(&b, r)
			strings.write_byte(&b, ']')
		case: strings.write_rune(&b, r)
		}
	}
	return strings.to_string(b)
}

@(private = "file")
add_glob :: proc(list: ^[dynamic]base.Parsed_Pattern, glob: string, ignore_case: bool) {
	context.allocator = heap()
	append(list, base.glob_parse_pattern(glob, {ignore_case = ignore_case}))
}

@(private = "file")
add_path_glob :: proc(list: ^[dynamic]base.Parsed_Pattern, glob: string, ignore_case: bool) {
	add_glob(list, glob, ignore_case)
	if !strings.has_suffix(glob, "**") do add_glob(list, fmt.tprintf("%s/**", glob), ignore_case)
}

@(private)
matches_any :: proc(patterns: []base.Parsed_Pattern, path, name: string) -> bool {
	for p in patterns do if base.parsed_pattern_matches(p, path, name) do return true
	return false
}

// `relative` is the path below the root. Runs on any thread.
@(private)
query_accepts_file :: proc(q: ^Search_Query, root: ^Query_Root, relative: string) -> bool {
	name := relative[strings.last_index_byte(relative, '/') + 1:]
	if matches_any(q.exclude[:], relative, name) do return false
	if len(q.exclude_paths) > 0 {
		full := strings.concatenate({root.path, "/", relative}, context.temp_allocator)
		if matches_any(q.exclude_paths[:], full, name) do return false
	}
	if len(q.include) == 0 && (root.everything || len(root.include) == 0) do return true
	return matches_any(q.include[:], relative, name) || matches_any(root.include[:], relative, name)
}

@(private = "file")
add_root :: proc(q: ^Search_Query, w: ^wb.Workbench, path: string, r: ^Search_Request) -> ^Query_Root {
	for &root in q.roots do if root.path == path do return &root
	h := heap()
	root := Query_Root{path = strings.clone(path, h)}
	root.include.allocator, root.starts.allocator = h, h
	folder := base.uri_file(path, context.temp_allocator)
	flag :: proc(w: ^wb.Workbench, key: string, default: bool, folder: base.Uri) -> bool {
		return platform.configuration_service_get_bool(w.services.configuration, key, default, {resource = folder})
	}
	root.ignore_case = !platform.file_service_has_capability(w.services.files, folder, .Path_Case_Sensitive)
	if !r.ignore_exclude_settings {
		root.excludes = wb_files.exclude_rules_for_folder(w, folder, "files.exclude", "search.exclude")
		root.use_ignore_files = flag(w, "search.useIgnoreFiles", true, folder)
		root.use_global_ignore_files = root.use_ignore_files && flag(w, "search.useGlobalIgnoreFiles", false, folder)
		root.use_parent_ignore_files = root.use_ignore_files && flag(w, "search.useParentIgnoreFiles", false, folder)
	}
	root.follow_symlinks = flag(w, "search.followSymlinks", true, folder)
	append(&q.roots, root)
	return &q.roots[len(q.roots) - 1]
}

// Consider it case sensitive if it contains an uppercase letter, for a regular expression one that is not escaped.
@(private = "file")
has_uppercase :: proc(p: Search_Pattern) -> bool {
	escaped := false
	for r in p.text {
		if p.is_regex && r == '\\' && !escaped {
			escaped = true
			continue
		}
		if !escaped && strings.to_upper(fmt.tprint(r), context.temp_allocator) == fmt.tprint(r) && strings.to_lower(fmt.tprint(r), context.temp_allocator) != fmt.tprint(r) do return true
		escaped = false
	}
	return false
}

// Paths that differ only in case may be the same file; then the text of the editor must win.
@(private)
document_key :: proc(path: string, allocator := context.temp_allocator) -> string {
	return strings.to_lower(path, allocator)
}

// The error is for the user, in the temp allocator.
@(private)
query_create :: proc(w: ^wb.Workbench, request: Search_Request) -> (q: ^Search_Query, error: string) {
	h, t := heap(), context.temp_allocator
	r := request
	if !r.match_case && wb.sh_bool(w, "search.smartCase", false) do r.match_case = has_uppercase(r.pattern)
	pattern: ^Compiled_Pattern
	if pattern, error = pattern_compile(r.pattern); error != "" do return nil, error
	includes, excludes: Path_Segments
	if includes, error = parse_segments(w, r.include); error != "" {
		pattern_release(pattern)
		return nil, error
	}
	if excludes, error = parse_segments(w, r.exclude); error != "" {
		pattern_release(pattern)
		return nil, error
	}

	q = new(Search_Query, h)
	q.pattern, q.context_lines = pattern, r.context_lines
	for list in ([?]^[dynamic]base.Parsed_Pattern{&q.include, &q.exclude, &q.exclude_paths}) do list.allocator = h
	q.roots.allocator, q.files.allocator, q.documents.allocator = h, h, h
	limit := r.max_results if r.max_results > 0 else int(wb.sh_number(w, "search.maxResults", DEFAULT_MAX_RESULTS))
	q.max_results = i64(limit) if limit > 0 else DEFAULT_MAX_RESULTS
	q.max_file_size = i64(clamp(wb.sh_number(w, "search.maxFileSize", DEFAULT_MAX_FILE_SIZE), 1, 1024) * 1024 * 1024)

	folders := make([dynamic]string, t)
	for f in w.workspace.folders do if f.uri.scheme == "file" do append(&folders, trim_slash(base.uri_fs_path(f.uri, t)))
	// Upper and lower case count only when the disk of the first folder says so
	ignore_case := len(folders) == 0 || !platform.file_service_has_capability(w.services.files, base.uri_file(folders[0], t), .Path_Case_Sensitive)
	for glob in includes.globs do add_glob(&q.include, glob, ignore_case)
	for glob in excludes.globs do add_glob(&q.exclude, glob, ignore_case)
	for p in excludes.paths do add_path_glob(&q.exclude_paths, strings.concatenate({escape_glob(p.path), "/", p.pattern}, t) if p.pattern != "" else escape_glob(p.path), ignore_case)

	q.limited_paths = len(includes.paths) > 0
	seen := make(map[string]bool, t)
	add_file :: proc(q: ^Search_Query, seen: ^map[string]bool, path: string) {
		key := document_key(path)
		if seen[key] do return
		seen[key] = true
		append(&q.files, strings.clone(path, heap()))
	}
	if q.limited_paths {
		for p in includes.paths {
			if p.pattern == "" && os.is_file(p.path) {
				add_file(q, &seen, p.path)
				continue
			}
			root := add_root(q, w, p.path, &r)
			if p.pattern == "" {
				root.everything = true
				continue
			}
			add_path_glob(&root.include, p.pattern, ignore_case)
			// The folders down to the first glob need no search around them
			end := strings.index_any(p.pattern, "*{}()[]?")
			start := p.pattern
			if end >= 0 do start = p.pattern[:max(0, strings.last_index_byte(p.pattern[:end], '/'))]
			append(&root.starts, strings.clone(start, h))
		}
	} else {
		for folder in folders {
			// A folder inside of another one is found from there
			nested := false
			for other in folders do if len(other) < len(folder) && is_below(folder, other) do nested = true
			if !nested do add_root(q, w, folder, &r)
		}
	}
	for &root in q.roots do narrow_starts(&root, len(q.include) > 0)

	// Open editors: only they, or in addition those that are in no folder
	open := make([dynamic]string, t)
	for input in w.editors.all_inputs(w.editors.data, t) {
		if uri, ok := input.resource.?; ok && uri.scheme == "file" do append(&open, base.uri_fs_path(uri, t))
	}
	accepts_open :: proc(q: ^Search_Query, path: string) -> bool {
		best: ^Query_Root
		for &root in q.roots do if is_below(path, root.path) && (best == nil || len(root.path) > len(best.path)) do best = &root
		if best != nil do return query_accepts_file(q, best, strings.trim_prefix(path[len(best.path):], "/"))
		if q.limited_paths do return false
		folder := Query_Root{path = trim_slash(base.path_dirname(path))}
		return query_accepts_file(q, &folder, base.path_basename(path))
	}
	for path in open {
		if !accepts_open(q, path) do continue
		in_folder := false
		for folder in folders do in_folder ||= is_below(path, folder)
		if r.only_open_editors || !in_folder do add_file(q, &seen, path)
	}

	for f in wb.editors_of(w).files.list {
		if f.model == nil || f.kind == .Virtual || f.for_edit || !f.dirty && f.kind != .Untitled do continue
		path := f.path
		if f.kind == .Untitled {
			path = base.uri_to_string(f.resource, allocator = t)
			shown := Query_Root{path = "/"}
			if q.limited_paths || !query_accepts_file(q, &shown, strings.trim_prefix(f.resource.path, "/")) do continue
		}
		key := document_key(path, h)
		if key in q.documents {
			delete(key, h)
			continue
		}
		value := ec.text_model_get_value(f.model, .LF, false, t)
		is_alone := f.kind == .Untitled || f.orphaned && accepts_open(q, path)
		q.documents[key] = {strings.clone(path, h), base.utf16_to_string(value, h), is_alone}
	}
	if r.only_open_editors do roots_clear(q)
	return
}

@(private)
DEFAULT_MAX_RESULTS :: 20000
@(private)
DEFAULT_MAX_FILE_SIZE :: 64 // MB

// Removes folders that are in another one, and all of them when they are not enough.
@(private = "file")
narrow_starts :: proc(root: ^Query_Root, has_globs: bool) {
	useless := root.everything || has_globs
	for s in root.starts do if s == "" do useless = true
	#reverse for s, i in root.starts {
		covered := useless
		for other, j in root.starts do if i != j && is_below(s, other) && (len(other) < len(s) || j < i) do covered = true
		if covered {
			delete(s, heap())
			ordered_remove(&root.starts, i)
		}
	}
}

@(private = "file")
roots_clear :: proc(q: ^Search_Query) {
	context.allocator = heap()
	for &root in q.roots {
		delete(root.path)
		patterns_destroy(&root.include)
		for s in root.starts do delete(s)
		delete(root.starts)
		wb_files.exclude_rules_release(root.excludes)
	}
	clear(&q.roots)
}

@(private = "file")
patterns_destroy :: proc(list: ^[dynamic]base.Parsed_Pattern) {
	for &p in list do base.parsed_pattern_destroy(&p)
	delete(list^)
}

@(private)
query_destroy :: proc(q: ^Search_Query) {
	if q == nil do return
	context.allocator = heap()
	pattern_release(q.pattern)
	roots_clear(q)
	delete(q.roots)
	for f in q.files do delete(f)
	delete(q.files)
	patterns_destroy(&q.include)
	patterns_destroy(&q.exclude)
	patterns_destroy(&q.exclude_paths)
	for key, d in q.documents {
		delete(key)
		delete(d.path)
		delete(d.text)
	}
	delete(q.documents)
	free(q)
}
