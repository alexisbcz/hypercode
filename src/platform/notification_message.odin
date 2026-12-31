// Ported from vscode/src/vs/platform/notification/common/notificationMessage.ts (MIT)
package platform

import "core:strings"
import "hc:base"

// A message with links that only product code can create. An immutable value that owns its nodes and all their strings.
Notification_Text :: struct {
	nodes: []base.Linked_Text_Node,
}

// What concat and format accept.
Notification_Text_Part :: union {
	string,
	Notification_Text,
}

@(private = "file")
clone_node :: proc(n: base.Linked_Text_Node, allocator := context.allocator) -> base.Linked_Text_Node {
	out := n
	out.label = strings.clone(n.label, allocator)
	out.href = strings.clone(n.href, allocator)
	out.title = strings.clone(n.title, allocator)
	return out
}

notification_text_destroy :: proc(t: Notification_Text, allocator := context.allocator) {
	for n in t.nodes {
		delete(n.label, allocator)
		delete(n.href, allocator)
		delete(n.title, allocator)
	}
	delete(t.nodes, allocator)
}

notification_text_clone :: proc(t: Notification_Text, allocator := context.allocator) -> Notification_Text {
	return notification_text_concat(t, allocator = allocator)
}

notification_text_link :: proc(label, href: string, title := "", allocator := context.allocator) -> Notification_Text {
	nodes := make([]base.Linked_Text_Node, 1, allocator)
	nodes[0] = clone_node({label = label, href = href, title = title}, allocator)
	return {nodes}
}

notification_text_concat :: proc(parts: ..Notification_Text_Part, allocator := context.allocator) -> Notification_Text {
	nodes := make([dynamic]base.Linked_Text_Node, allocator)
	for part in parts do switch p in part {
	case string:
		append(&nodes, clone_node({label = p}, allocator))
	case Notification_Text:
		for n in p.nodes do append(&nodes, clone_node(n, allocator))
	}
	return {nodes[:]}
}

// Replaces {0}, {1}, ... in the template. Unknown indices stay as they are.
notification_text_format :: proc(template: string, args: ..Notification_Text_Part, allocator := context.allocator) -> Notification_Text {
	parts := make([dynamic]Notification_Text_Part, context.temp_allocator)
	index := 0
	for i := 0; i < len(template); i += 1 {
		if template[i] != '{' do continue
		end := i + 1
		n := 0
		for end < len(template) && template[end] >= '0' && template[end] <= '9' {
			n = min(n * 10 + int(template[end] - '0'), 1 << 30)
			end += 1
		}
		if end == i + 1 || end >= len(template) || template[end] != '}' do continue
		if i > index do append(&parts, template[index:i])
		if n < len(args) && args[n] != nil do append(&parts, args[n])
		else do append(&parts, template[i:end + 1])
		index = end + 1
		i = end
	}
	if index < len(template) do append(&parts, template[index:])
	return notification_text_concat(..parts[:], allocator = allocator)
}

// `map_text` returns a string from the given allocator.
notification_text_map_text :: proc(
	t: Notification_Text,
	data: rawptr,
	map_text: proc(data: rawptr, text: string, allocator := context.allocator) -> string,
	allocator := context.allocator,
) -> Notification_Text {
	out := notification_text_clone(t, allocator)
	for &n in out.nodes {
		mapped := map_text(data, n.label, allocator)
		delete(n.label, allocator)
		n.label = mapped
	}
	return out
}

notification_text_to_string :: proc(t: Notification_Text, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for n in t.nodes do strings.write_string(&b, n.label)
	return strings.to_string(b)
}
