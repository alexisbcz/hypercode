// Ported from vscode/src/vs/workbench/contrib/files/common/explorerFileNestingTrie.ts (MIT)
// Which files show below another one, by the patterns of explorer.fileNesting.patterns.
package wb_files

import "core:strings"
import "hc:base"

// "*.ts": what is before and after the star
@(private = "file")
Name_Pattern :: struct {
	prefix, suffix: string,
	has_star:       bool,
}

@(private = "file")
Nesting_Rule :: struct {
	parent:   Name_Pattern,
	children: []string, // with ${capture} and the like
}

// Owns its strings.
File_Nesting :: struct {
	rules: [dynamic]Nesting_Rule,
	texts: [dynamic]string,
}

@(private = "file")
name_pattern :: proc(text: string) -> Name_Pattern {
	star := strings.index_byte(text, '*')
	return {text[:star], text[star + 1:], true} if star >= 0 else {text, "", false}
}

@(private = "file")
pattern_matches :: proc(p: Name_Pattern, name: string) -> (capture: string, ok: bool) {
	if !p.has_star do return "", name == p.prefix
	if len(name) < len(p.prefix) + len(p.suffix) || !strings.has_prefix(name, p.prefix) || !strings.has_suffix(name, p.suffix) do return
	return name[len(p.prefix):len(name) - len(p.suffix)], true
}

// `patterns` is the value of the setting: parent -> "child, child". Patterns with more than one star are not supported.
file_nesting_create :: proc(patterns: base.Js_Value) -> ^File_Nesting {
	n := new(File_Nesting, heap())
	n.rules.allocator, n.texts.allocator = heap(), heap()
	object, ok := patterns.(^base.Js_Object)
	if !ok || object == nil do return n
	keep :: proc(n: ^File_Nesting, s: string) -> string {
		own := strings.clone(s, heap())
		append(&n.texts, own)
		return own
	}
	cursor: base.Js_Map_Cursor
	for key, value in base.js_map_next(&object.props, &cursor) {
		parent := strings.trim_space(key)
		text, is_text := value.(string)
		if parent == "" || !is_text || strings.count(parent, "*") > 1 do continue
		children := make([dynamic]string, heap())
		for part in strings.split(text, ",", temp()) {
			child := strings.trim_space(part)
			if child != "" && strings.count(child, "*") <= 1 do append(&children, keep(n, child))
		}
		append(&n.rules, Nesting_Rule{name_pattern(keep(n, parent)), children[:]})
	}
	return n
}

file_nesting_destroy :: proc(n: ^File_Nesting) {
	if n == nil do return
	for rule in n.rules do delete(rule.children, heap())
	delete(n.rules)
	for text in n.texts do delete(text, heap())
	delete(n.texts)
	free(n, heap())
}

@(private = "file")
substitute :: proc(pattern, name, folder, capture: string) -> string {
	if strings.index_byte(pattern, '$') < 0 do return pattern
	dot := strings.last_index_byte(name, '.')
	base_name, extension := name, ""
	if dot >= 1 do base_name, extension = name[:dot], name[dot + 1:]
	values := [?][2]string{{"capture", capture}, {"basename", base_name}, {"dirname", folder}, {"extname", extension}}
	b := strings.builder_make(temp())
	for i := 0; i < len(pattern); {
		found := false
		if pattern[i] == '$' && i + 1 < len(pattern) && (pattern[i + 1] == '{' || pattern[i + 1] == '(') do for v in values {
			end := i + 2 + len(v[0])
			if strings.has_prefix(pattern[i + 2:], v[0]) && end < len(pattern) && (pattern[end] == '}' || pattern[end] == ')') {
				strings.write_string(&b, v[1])
				i = end + 1
				found = true
				break
			}
		}
		if found do continue
		strings.write_byte(&b, pattern[i])
		i += 1
	}
	return strings.to_string(b)
}

// For each file the index of the file that it shows below, or -1. One level: what nests in a nested file goes to the outermost one.
file_nesting_compute :: proc(n: ^File_Nesting, files: []string, folder: string, allocator := context.allocator) -> []int {
	out := make([]int, len(files), allocator)
	for &o in out do o = -1
	if n == nil || len(n.rules) == 0 do return out

	// The patterns of the children of all files, by the text before their star
	Wanted :: struct {
		suffix:   string,
		has_star: bool,
		parent:   int,
	}
	t := temp()
	wanted := make(map[string][dynamic]Wanted, t)
	longest := 0
	for file, i in files do for rule in n.rules {
		capture := pattern_matches(rule.parent, file) or_continue
		for child in rule.children {
			p := name_pattern(substitute(child, file, folder, capture))
			longest = max(longest, len(p.prefix))
			if p.prefix not_in wanted do wanted[p.prefix] = make([dynamic]Wanted, t)
			append(&wanted[p.prefix], Wanted{p.suffix, p.has_star, i})
		}
	}
	if len(wanted) == 0 do return out
	parents := make([][dynamic]int, len(files), t)
	for file, i in files {
		parents[i].allocator = t
		for size in 0 ..= min(len(file), longest) {
			candidates := wanted[file[:size]]
			for w in candidates {
				if w.parent == i do continue
				if w.has_star ? (len(file) >= size + len(w.suffix) && strings.has_suffix(file, w.suffix)) : size == len(file) do append(&parents[i], w.parent)
			}
		}
	}
	// The first outermost ancestor. Files that name each other in a circle are not nested
	root_of :: proc(parents: [][dynamic]int, seen: []int, mark, file: int) -> int {
		if seen[file] == mark do return -1
		seen[file] = mark
		if len(parents[file]) == 0 do return file
		for p in parents[file] do if root := root_of(parents, seen, mark, p); root >= 0 do return root
		return -1
	}
	seen := make([]int, len(files), t)
	for i in 0 ..< len(files) do if len(parents[i]) > 0 do out[i] = root_of(parents, seen, i + 1, i)
	return out
}
