// Ported from vscode/src/vs/base/common/linkedList.ts (MIT)
package base

// Iterate with: for n := list.first; n != nil; n = n.next { n.element }
Linked_List_Node :: struct($T: typeid) {
	element:    T,
	next, prev: ^Linked_List_Node(T),
}

// The zero value is ready to use. The list owns its nodes, not what the elements point to.
Linked_List :: struct($T: typeid) {
	first, last: ^Linked_List_Node(T),
	size:        int,
}

linked_list_is_empty :: proc(l: ^Linked_List($T)) -> bool {
	return l.first == nil
}

linked_list_clear :: proc(l: ^Linked_List($T)) {
	node := l.first
	l^ = {}
	for node != nil {
		next := node.next
		free(node, async_heap())
		node = next
	}
}

// Inserts at the front. The node is valid until it is removed, by whatever means.
linked_list_unshift :: proc(l: ^Linked_List($T), element: T) -> ^Linked_List_Node(T) {
	node := new(Linked_List_Node(T), async_heap())
	node.element = element
	node.next = l.first
	if l.first != nil do l.first.prev = node
	else do l.last = node
	l.first = node
	l.size += 1
	return node
}

// Inserts at the end. The node is valid until it is removed, by whatever means.
linked_list_push :: proc(l: ^Linked_List($T), element: T) -> ^Linked_List_Node(T) {
	node := new(Linked_List_Node(T), async_heap())
	node.element = element
	node.prev = l.last
	if l.last != nil do l.last.next = node
	else do l.first = node
	l.last = node
	l.size += 1
	return node
}

// Upstream returns a remove function from push and unshift instead. Call at most once for each node.
linked_list_remove :: proc(l: ^Linked_List($T), node: ^Linked_List_Node(T)) {
	if node.prev != nil do node.prev.next = node.next
	else do l.first = node.next
	if node.next != nil do node.next.prev = node.prev
	else do l.last = node.prev
	l.size -= 1
	free(node, async_heap())
}

linked_list_shift :: proc(l: ^Linked_List($T)) -> (element: T, ok: bool) {
	if l.first == nil do return
	element = l.first.element
	linked_list_remove(l, l.first)
	return element, true
}

linked_list_pop :: proc(l: ^Linked_List($T)) -> (element: T, ok: bool) {
	if l.last == nil do return
	element = l.last.element
	linked_list_remove(l, l.last)
	return element, true
}

// The element at the front.
linked_list_first :: proc(l: ^Linked_List($T)) -> (element: T, ok: bool) {
	if l.first == nil do return
	return l.first.element, true
}

// The last element.
linked_list_peek :: proc(l: ^Linked_List($T)) -> (element: T, ok: bool) {
	if l.last == nil do return
	return l.last.element, true
}
