// Ported from vscode/src/vs/base/common/ternarySearchTree.ts (MIT)
package base

import "base:intrinsics"
import "base:runtime"
import "core:strings"

@(private = "file")
Segment_Kind :: enum u8 {
	String, // single bytes (upstream: single UTF-16 units)
	Config_Keys, // separated by `.`
	Path, // separated by `/`, and `\` if `split_on_backslash`
	Uri,
}

@(private = "file")
Uri_State :: enum u8 {
	Scheme,
	Authority,
	Path,
	Query,
	Fragment,
}

Uri_Predicate :: struct {
	data: rawptr,
	call: proc(data: rawptr, uri: Uri) -> bool, // nil means never
}

// Walks over the segments of a key; replaces IKeyIterator and its four implementations.
@(private = "file")
Key_Iterator :: struct {
	kind:                      Segment_Kind,
	split_on_backslash:        bool,
	case_sensitive:            bool,
	ignore_path_casing:        Uri_Predicate,
	ignore_query_and_fragment: Uri_Predicate,
	value:                     string,
	value_len:                 int, // without trailing separators
	from, to:                  int,
	uri:                       Uri,
	states:                    [5]Uri_State,
	state_count:               int,
	state_idx:                 int,
}

@(private = "file")
reset_text :: proc(it: ^Key_Iterator, key: string) {
	it.value = key
	it.value_len = len(key)
	it.from, it.to = 0, 0
	switch it.kind {
	case .String: it.to = min(1, len(key))
	case .Config_Keys: next_segment(it)
	case .Path, .Uri:
		for it.value_len > 0 && is_separator(it, key[it.value_len - 1]) do it.value_len -= 1
		next_segment(it)
	}
}

@(private = "file")
is_separator :: proc(it: ^Key_Iterator, c: u8) -> bool {
	if it.kind == .Config_Keys do return c == '.'
	return c == '/' || it.split_on_backslash && c == '\\'
}

@(private = "file")
next_segment :: proc(it: ^Key_Iterator) {
	it.from = it.to
	just_separators := true
	for ; it.to < it.value_len; it.to += 1 {
		if !is_separator(it, it.value[it.to]) {
			just_separators = false
			continue
		}
		if !just_separators do break
		it.from += 1
	}
}

@(private = "file")
reset :: proc(it: ^Key_Iterator, key: $K) {
	when K == string {
		reset_text(it, key)
	} else {
		push :: proc(it: ^Key_Iterator, state: Uri_State) {
			it.states[it.state_count] = state
			it.state_count += 1
		}
		it.uri = key
		it.state_count, it.state_idx = 0, 0
		if key.scheme != "" do push(it, .Scheme)
		if key.authority != "" do push(it, .Authority)
		if key.path != "" {
			ignore := it.ignore_path_casing
			it.case_sensitive = ignore.call == nil || !ignore.call(ignore.data, key)
			reset_text(it, key.path)
			if it.from < it.to do push(it, .Path)
		}
		ignore := it.ignore_query_and_fragment
		if ignore.call == nil || !ignore.call(ignore.data, key) {
			if key.query != "" do push(it, .Query)
			if key.fragment != "" do push(it, .Fragment)
		}
	}
}

@(private = "file")
has_next :: proc(it: ^Key_Iterator) -> bool {
	if it.kind != .Uri do return it.to < it.value_len
	if it.state_idx < it.state_count && it.states[it.state_idx] == .Path && it.to < it.value_len do return true
	return it.state_idx < it.state_count - 1
}

@(private = "file")
next :: proc(it: ^Key_Iterator) {
	switch it.kind {
	case .String: it.from, it.to = it.to, it.to + 1
	case .Config_Keys, .Path: next_segment(it)
	case .Uri:
		if it.states[it.state_idx] == .Path && it.to < it.value_len do next_segment(it)
		else do it.state_idx += 1
	}
}

@(private = "file")
segment_value :: proc(it: ^Key_Iterator) -> string {
	if it.kind != .Uri do return it.value[it.from:it.to]
	assert(it.state_idx < it.state_count, "a uri key needs at least one component")
	switch it.states[it.state_idx] {
	case .Scheme: return it.uri.scheme
	case .Authority: return it.uri.authority
	case .Path: return it.value[it.from:it.to]
	case .Query: return it.uri.query
	case .Fragment: return it.uri.fragment
	}
	return ""
}

// Positive if the current segment of the key sorts before `a`.
@(private = "file")
compare_segment :: proc(it: ^Key_Iterator, a: string) -> int {
	segment := segment_value(it)
	switch it.kind {
	case .String:
		if len(a) == 0 || len(segment) == 0 do return 0
		return int(a[0]) - int(segment[0])
	case .Uri:
		#partial switch it.states[it.state_idx] {
		case .Scheme, .Authority: return compare_ignore_case(a, segment)
		case .Query, .Fragment: return compare(a, segment)
		}
	case .Config_Keys, .Path:
	}
	return compare(a, segment) if it.case_sensitive else compare_ignore_case(a, segment)
}

@(private = "file")
Node :: struct($K, $V: typeid) {
	height:           int,
	segment:          string,
	key:              K,
	value:            V,
	has_value:        bool,
	left, mid, right: ^Node(K, V),
}

@(private = "file")
Dir :: enum i8 {
	Left,
	Mid,
	Right,
}

@(private = "file")
Step :: struct($K, $V: typeid) {
	dir:  Dir,
	node: ^Node(K, V),
}

// Maps string or uri keys, split into segments, to values. Owns copies of its keys; values are stored bitwise and never
// destroyed. Create it with one of the ternary_search_tree_for_* procedures.
Ternary_Search_Tree :: struct($K, $V: typeid) where K == string || K == Uri {
	iter:      Key_Iterator,
	root:      ^Node(K, V),
	allocator: runtime.Allocator,
}

Ternary_Search_Tree_Entry :: struct($K, $V: typeid) {
	key:   K,
	value: V,
}

ternary_search_tree_for_uris :: proc(
	$V: typeid,
	ignore_path_casing := Uri_Predicate{},
	ignore_query_and_fragment := Uri_Predicate{},
	allocator := context.allocator,
) -> Ternary_Search_Tree(Uri, V) {
	iter := Key_Iterator {
		kind                      = .Uri,
		ignore_path_casing        = ignore_path_casing,
		ignore_query_and_fragment = ignore_query_and_fragment,
	}
	return {iter = iter, allocator = allocator}
}

ternary_search_tree_for_paths :: proc(
	$V: typeid,
	ignore_path_casing := false,
	allocator := context.allocator,
) -> Ternary_Search_Tree(string, V) {
	return {
		iter = {kind = .Path, split_on_backslash = true, case_sensitive = !ignore_path_casing},
		allocator = allocator,
	}
}

ternary_search_tree_for_strings :: proc($V: typeid, allocator := context.allocator) -> Ternary_Search_Tree(string, V) {
	return {iter = {kind = .String, case_sensitive = true}, allocator = allocator}
}

ternary_search_tree_for_config_keys :: proc($V: typeid, allocator := context.allocator) -> Ternary_Search_Tree(string, V) {
	return {iter = {kind = .Config_Keys, case_sensitive = true}, allocator = allocator}
}

@(private = "file")
clone_key :: proc(key: $K, allocator: runtime.Allocator) -> K {
	when K == string do return strings.clone(key, allocator)
	else do return uri_clone(key, allocator)
}

@(private = "file")
destroy_key :: proc(key: $K, allocator: runtime.Allocator) {
	when K == string do delete(key, allocator)
	else do uri_destroy(key, allocator)
}

// `!value` of JavaScript, which upstream applies to stored values.
@(private = "file")
is_falsy :: proc(v: $V) -> bool {
	when V == Js_Value do return js_value_is_falsy(v)
	else when intrinsics.type_is_boolean(V) do return !v
	else when intrinsics.type_is_string(V) do return len(v) == 0
	else when intrinsics.type_is_numeric(V) do return v == 0 || v != v
	else when intrinsics.type_is_pointer(V) || intrinsics.type_is_union(V) do return v == nil
	else do return false
}

@(private = "file")
node_create :: proc(t: ^Ternary_Search_Tree($K, $V)) -> ^Node(K, V) {
	n := new(Node(K, V), t.allocator)
	n.height = 1
	n.segment = strings.clone(segment_value(&t.iter), t.allocator)
	return n
}

@(private = "file")
node_free :: proc(t: ^Ternary_Search_Tree($K, $V), n: ^Node(K, V)) {
	delete(n.segment, t.allocator)
	if n.has_value do destroy_key(n.key, t.allocator)
	free(n, t.allocator)
}

@(private = "file")
subtree_free :: proc(t: ^Ternary_Search_Tree($K, $V), n: ^Node(K, V)) {
	if n == nil do return
	subtree_free(t, n.left)
	subtree_free(t, n.mid)
	subtree_free(t, n.right)
	node_free(t, n)
}

@(private = "file")
update_height :: proc(n: ^Node($K, $V)) {
	n.height = 1 + max(n.left.height if n.left != nil else 0, n.right.height if n.right != nil else 0)
}

@(private = "file")
balance_factor :: proc(n: ^Node($K, $V)) -> int {
	return (n.right.height if n.right != nil else 0) - (n.left.height if n.left != nil else 0)
}

@(private = "file")
rotate_left :: proc(n: ^Node($K, $V)) -> ^Node(K, V) {
	tmp := n.right
	n.right = tmp.left
	tmp.left = n
	update_height(n)
	update_height(tmp)
	return tmp
}

@(private = "file")
rotate_right :: proc(n: ^Node($K, $V)) -> ^Node(K, V) {
	tmp := n.left
	n.left = tmp.right
	tmp.right = n
	update_height(n)
	update_height(tmp)
	return tmp
}

@(private = "file")
set_child :: proc(step: Step($K, $V), child: ^Node(K, V)) {
	switch step.dir {
	case .Left: step.node.left = child
	case .Mid: step.node.mid = child
	case .Right: step.node.right = child
	}
}

ternary_search_tree_clear :: proc(t: ^Ternary_Search_Tree($K, $V)) {
	subtree_free(t, t.root)
	t.root = nil
}

ternary_search_tree_destroy :: proc(t: ^Ternary_Search_Tree($K, $V)) {
	ternary_search_tree_clear(t)
}

// Returns the value that was replaced.
ternary_search_tree_set :: proc(t: ^Ternary_Search_Tree($K, $V), key: K, element: V) -> Maybe(V) {
	iter := &t.iter
	reset(iter, key)
	if t.root == nil do t.root = node_create(t)
	stack := make([dynamic]Step(K, V), 0, 16, context.temp_allocator)

	// find insert_node
	node := t.root
	for {
		val := compare_segment(iter, node.segment)
		if val > 0 {
			if node.left == nil do node.left = node_create(t)
			append(&stack, Step(K, V){.Left, node})
			node = node.left
		} else if val < 0 {
			if node.right == nil do node.right = node_create(t)
			append(&stack, Step(K, V){.Right, node})
			node = node.right
		} else if has_next(iter) {
			next(iter)
			if node.mid == nil do node.mid = node_create(t)
			append(&stack, Step(K, V){.Mid, node})
			node = node.mid
		} else {
			break
		}
	}

	// set value
	old: Maybe(V)
	old_key := node.key
	if node.has_value do old = node.value
	node.key = clone_key(key, t.allocator)
	if node.has_value do destroy_key(old_key, t.allocator)
	node.value = element
	node.has_value = true

	// balance
	#reverse for &step, i in stack {
		n := step.node
		update_height(n)
		bf := balance_factor(n)
		if bf >= -1 && bf <= 1 do continue
		d1, d2 := step.dir, stack[i + 1].dir
		switch {
		case d1 == .Right && d2 == .Right:
			step.node = rotate_left(n)
		case d1 == .Left && d2 == .Left:
			step.node = rotate_right(n)
		case d1 == .Right && d2 == .Left:
			stack[i + 1].node = rotate_right(stack[i + 1].node)
			n.right = stack[i + 1].node
			step.node = rotate_left(n)
		case d1 == .Left && d2 == .Right:
			stack[i + 1].node = rotate_left(stack[i + 1].node)
			n.left = stack[i + 1].node
			step.node = rotate_right(n)
		case:
			assert(false)
		}
		// patch path to parent
		if i > 0 do set_child(stack[i - 1], step.node)
		else do t.root = step.node
	}
	return old
}

// The node of `key`. If given, `candidate` receives the last value found on the way to it that is not falsy.
@(private = "file")
get_node :: proc(t: ^Ternary_Search_Tree($K, $V), key: K, candidate: ^Maybe(V) = nil) -> ^Node(K, V) {
	iter := &t.iter
	reset(iter, key)
	node := t.root
	for node != nil {
		val := compare_segment(iter, node.segment)
		if val > 0 {
			node = node.left
		} else if val < 0 {
			node = node.right
		} else if has_next(iter) {
			next(iter)
			if candidate != nil && node.has_value && !is_falsy(node.value) do candidate^ = node.value
			node = node.mid
		} else {
			break
		}
	}
	return node
}

ternary_search_tree_get :: proc(t: ^Ternary_Search_Tree($K, $V), key: K) -> (value: V, ok: bool) #optional_ok {
	node := get_node(t, key)
	if node == nil || !node.has_value do return
	return node.value, true
}

// Whether there is an element for the key or for a longer key.
ternary_search_tree_has :: proc(t: ^Ternary_Search_Tree($K, $V), key: K) -> bool {
	node := get_node(t, key)
	return node != nil && (node.has_value || node.mid != nil)
}

ternary_search_tree_delete :: proc(t: ^Ternary_Search_Tree($K, $V), key: K) {
	delete_node(t, key, false)
}

// Deletes the elements of all longer keys.
ternary_search_tree_delete_superstr :: proc(t: ^Ternary_Search_Tree($K, $V), key: K) {
	delete_node(t, key, true)
}

@(private = "file")
delete_node :: proc(t: ^Ternary_Search_Tree($K, $V), key: K, super_str: bool) {
	iter := &t.iter
	reset(iter, key)
	stack := make([dynamic]Step(K, V), 0, 16, context.temp_allocator)
	node := t.root

	// find node
	for node != nil {
		val := compare_segment(iter, node.segment)
		if val > 0 {
			append(&stack, Step(K, V){.Left, node})
			node = node.left
		} else if val < 0 {
			append(&stack, Step(K, V){.Right, node})
			node = node.right
		} else if has_next(iter) {
			next(iter)
			append(&stack, Step(K, V){.Mid, node})
			node = node.mid
		} else {
			break
		}
	}
	if node == nil do return

	if super_str {
		// Removing children, reset height. Like upstream this also drops the siblings that hang below the node.
		subtree_free(t, node.left)
		subtree_free(t, node.mid)
		subtree_free(t, node.right)
		node.left, node.mid, node.right = nil, nil, nil
		node.height = 1
	} else if node.has_value {
		destroy_key(node.key, t.allocator)
		node.key, node.value, node.has_value = {}, {}, false
	}

	// BST node removal
	if node.mid == nil && (!node.has_value || is_falsy(node.value)) {
		if node.left != nil && node.right != nil {
			// Full node: replace it with the min-node of the right branch. If there is no true min-node leave things as they are.
			stack2 := make([dynamic]Step(K, V), 0, 16, context.temp_allocator)
			append(&stack2, Step(K, V){.Right, node})
			min_node := node.right
			for min_node.left != nil {
				append(&stack2, Step(K, V){.Left, min_node})
				min_node = min_node.left
			}
			has_key := min_node.has_value
			when K == string do has_key &&= len(min_node.key) > 0
			if has_key {
				delete(node.segment, t.allocator)
				node.key, node.value, node.segment = min_node.key, min_node.value, min_node.segment
				node.has_value = true

				// Remove the min-node (it can only have a right child).
				if len(stack2) > 1 do stack2[len(stack2) - 1].node.left = min_node.right
				else do node.right = min_node.right
				subtree_free(t, min_node.mid) // upstream loses this subtree, see docs/gaps/base_data.md
				free(min_node, t.allocator)

				// balance right branch and update parent pointer for stack
				balanced := balance_by_stack(stack2[:])
				if len(stack) > 0 do set_child(stack[len(stack) - 1], balanced)
				else do t.root = balanced
			}
		} else {
			// empty or half empty
			child := node.left if node.left != nil else node.right
			if len(stack) > 0 do set_child(stack[len(stack) - 1], child)
			else do t.root = child
			node_free(t, node)
		}
	}

	// AVL balance
	if root := balance_by_stack(stack[:]); root != nil do t.root = root
}

@(private = "file")
balance_by_stack :: proc(stack: []Step($K, $V)) -> ^Node(K, V) {
	#reverse for &step, i in stack {
		n := step.node
		update_height(n)
		bf := balance_factor(n)
		if bf > 1 {
			// right heavy; right, left needs a double rotation
			if balance_factor(n.right) < 0 do n.right = rotate_right(n.right)
			step.node = rotate_left(n)
		} else if bf < -1 {
			// left heavy; left, right needs a double rotation
			if balance_factor(n.left) > 0 do n.left = rotate_left(n.left)
			step.node = rotate_right(n)
		}
		if i > 0 do set_child(stack[i - 1], step.node)
	}
	return stack[0].node if len(stack) > 0 else nil
}

// The value of the longest key that is equal to `key` or a prefix of it, by segments. Skips falsy values, as upstream does.
ternary_search_tree_find_substr :: proc(t: ^Ternary_Search_Tree($K, $V), key: K) -> (value: V, ok: bool) #optional_ok {
	candidate: Maybe(V)
	node := get_node(t, key, &candidate)
	if node != nil && node.has_value && !is_falsy(node.value) do return node.value, true
	return candidate.?
}

// The elements of all keys that are longer than `key`; empty if there are none. The slice is owned by the caller, its keys
// are borrowed until they are replaced or deleted.
ternary_search_tree_find_superstr :: proc(
	t: ^Ternary_Search_Tree($K, $V),
	key: K,
	allocator := context.allocator,
) -> []Ternary_Search_Tree_Entry(K, V) {
	node := get_node(t, key)
	bucket := make([dynamic]Ternary_Search_Tree_Entry(K, V), allocator)
	if node != nil do collect_entries(node.mid, &bucket)
	return bucket[:]
}

ternary_search_tree_has_element_or_subtree :: proc(t: ^Ternary_Search_Tree($K, $V), key: K) -> bool {
	return ternary_search_tree_has(t, key)
}

// All elements in key order. Ownership as for ternary_search_tree_find_superstr.
ternary_search_tree_entries :: proc(
	t: ^Ternary_Search_Tree($K, $V),
	allocator := context.allocator,
) -> []Ternary_Search_Tree_Entry(K, V) {
	bucket := make([dynamic]Ternary_Search_Tree_Entry(K, V), allocator)
	collect_entries(t.root, &bucket)
	return bucket[:]
}

@(private = "file")
collect_entries :: proc(node: ^Node($K, $V), bucket: ^[dynamic]Ternary_Search_Tree_Entry(K, V)) {
	if node == nil do return
	collect_entries(node.left, bucket)
	if node.has_value do append(bucket, Ternary_Search_Tree_Entry(K, V){node.key, node.value})
	collect_entries(node.mid, bucket)
	collect_entries(node.right, bucket)
}
