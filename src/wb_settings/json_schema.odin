// Checks JSON documents against the registered schemas and finds the schemas of a place in a document. Behaviour follows
// vscode-json-languageservice (MIT), which VS Code uses for its settings files; written for Hypercode.
package wb_settings

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:platform"
import regex "hc:regex"

// A schema and the document that its "#/..." references point into.
Schema_Ref :: struct {
	schema, root: ^base.Json_Schema,
}

Json_Problem :: struct {
	offset, length: int, // UTF-16
	message:        string, // temp
	severity:       platform.Marker_Severity,
	is_deprecation: bool,
}

// What a check finds. All memory is temporary.
Json_Check :: struct {
	problems: [dynamic]Json_Problem,
	target:   ^base.Json_Node, // collect the schemas of this node
	matches:  [dynamic]Schema_Ref,
	score:    int, // how many constant properties fitted: chooses between alternatives
}

@(private = "file")
MAX_DEPTH :: 64

json_check_create :: proc(target: ^base.Json_Node = nil) -> (c: Json_Check) {
	c.target = target
	c.problems.allocator = context.temp_allocator
	c.matches.allocator = context.temp_allocator
	return
}

// The schema that a "$ref" names; nil when there is none.
@(private)
schema_resolve_ref :: proc(ref: string, root: ^base.Json_Schema) -> Schema_Ref {
	document, fragment := ref, ""
	if i := strings.index_byte(ref, '#'); i >= 0 do document, fragment = ref[:i], ref[i + 1:]
	target := root
	if document != "" && document != (root.id.? or_else "") {
		schemas := platform.json_contribution_registry_get_schema_contributions(platform.get_json_contribution_registry())
		target = base.js_map_get(schemas, strings.trim_suffix(document, "/")) or_else nil
		if target == nil do target = base.js_map_get(schemas, document) or_else nil
	}
	if target == nil do return {}
	at := target
	rest := strings.trim_prefix(fragment, "/")
	for rest != "" && at != nil {
		segment := next_segment(&rest)
		switch segment {
		case "definitions": at = base.js_map_get(&at.definitions, next_segment(&rest)) or_else nil
		case "$defs": at = base.js_map_get(&at.defs, next_segment(&rest)) or_else nil
		case "properties": at = base.js_map_get(&at.properties, next_segment(&rest)) or_else nil
		case "items": at, _ = at.items.(^base.Json_Schema)
		case "additionalProperties": at, _ = at.additional_properties.(^base.Json_Schema)
		case: at = nil
		}
	}
	return {at, target}
}

@(private = "file")
next_segment :: proc(rest: ^string) -> string {
	segment := rest^
	if i := strings.index_byte(rest^, '/'); i >= 0 do segment, rest^ = rest[:i], rest[i + 1:]
	else do rest^ = ""
	if strings.contains_rune(segment, '~') {
		segment, _ = strings.replace_all(segment, "~1", "/", context.temp_allocator)
		segment, _ = strings.replace_all(segment, "~0", "~", context.temp_allocator)
	}
	return segment
}

@(private = "file")
patterns: map[string]^regex.Program

@(private = "file")
pattern_matcher: regex.Matcher

// Whether the text matches the JavaScript pattern. A pattern that is not valid matches everything.
@(private)
pattern_matches :: proc(pattern, text: string) -> bool {
	program, known := patterns[pattern]
	if !known {
		if patterns == nil {
			patterns = make(map[string]^regex.Program, heap())
			regex.matcher_init(&pattern_matcher, heap())
		}
		err: regex.Error
		program, err = regex.compile_utf8(pattern, {.Unicode}, heap())
		if err.kind != .None do program, err = regex.compile_utf8(pattern, {}, heap())
		if err.kind != .None do program = nil
		patterns[strings.clone(pattern, heap())] = program
	}
	if program == nil do return true
	_, status := regex.exec(&pattern_matcher, program, regex.input_from_string16(to16(text)), 0, false)
	return status != .No_Match
}

@(private)
json_schema_shutdown :: proc() {
	if patterns == nil do return
	for pattern, program in patterns {
		delete(pattern, heap())
		if program != nil do regex.program_destroy(program)
	}
	delete(patterns)
	patterns = nil
	regex.matcher_destroy(&pattern_matcher)
}

@(private)
node_type :: proc(node: ^base.Json_Node) -> base.Json_Schema_Type {
	switch node.type {
	case .Object, .Property: return .Object
	case .Array: return .Array
	case .String: return .String
	case .Number:
		number := node.value.(f64) or_else 0
		return .Integer if number == f64(i64(number)) else .Number
	case .Boolean: return .Boolean
	case .Null:
	}
	return .Null
}

@(private = "file")
TYPE_NAMES := [base.Json_Schema_Type]string {
	.String = "string", .Number = "number", .Integer = "integer", .Boolean = "boolean", .Null = "null", .Array = "array", .Object = "object",
}

@(private = "file")
add :: proc(c: ^Json_Check, offset, length: int, message: string, severity := platform.Marker_Severity.Warning) {
	append(&c.problems, Json_Problem{offset, length, message, severity, false})
}

@(private)
node_length :: proc(node: ^base.Json_Node) -> int {return max(node.length, 1)}

@(private = "file")
problem :: proc(c: ^Json_Check, node: ^base.Json_Node, s: ^base.Json_Schema, message: string) {
	add(c, node.offset, node_length(node), s.error_message.? or_else message)
}

@(private)
number_text :: proc(v: f64) -> string {return base.js_number_to_string(v, context.temp_allocator)}

@(private)
json_value_text :: proc(v: base.Js_Value) -> string {return base.js_value_stringify(v, allocator = context.temp_allocator)}

// The value of a property of an object node; the last one wins.
@(private)
node_property :: proc(object: ^base.Json_Node, key: string) -> (property, value: ^base.Json_Node) {
	if object == nil || object.type != .Object do return
	for p in object.children {
		if len(p.children) == 0 do continue
		if name, ok := p.children[0].value.(string); !ok || name != key do continue
		property = p
		value = p.children[1] if len(p.children) > 1 else nil
	}
	return
}

@(private = "file")
fork :: proc(c: ^Json_Check) -> Json_Check {return json_check_create(c.target)}

@(private = "file")
merge :: proc(c: ^Json_Check, other: ^Json_Check, with_problems := true) {
	if with_problems do append(&c.problems, ..other.problems[:])
	append(&c.matches, ..other.matches[:])
	c.score += other.score
}

// Checks a node and everything below it.
json_check :: proc(c: ^Json_Check, node: ^base.Json_Node, ref: Schema_Ref, depth := 0) {
	s, root := ref.schema, ref.root
	if s == nil || node == nil || depth > MAX_DEPTH do return
	if node == c.target do append(&c.matches, ref)
	// The keys next to a reference count as well
	if target, has_ref := s.ref.?; has_ref do json_check(c, node, schema_resolve_ref(target, root), depth + 1)

	type := node_type(node)
	if s.type != {} && type not_in s.type && !(type == .Integer && .Number in s.type) {
		names := make([dynamic]string, context.temp_allocator)
		for t in base.Json_Schema_Type do if t in s.type do append(&names, TYPE_NAMES[t])
		if len(names) == 1 do problem(c, node, s, fmt.tprintf("Incorrect type. Expected \"%s\".", names[0]))
		else do problem(c, node, s, fmt.tprintf("Incorrect type. Expected one of %s.", strings.join(names[:], ", ", context.temp_allocator)))
	}

	if s.enum_ != nil || s.const_ != nil {
		value := base.json_get_node_value(node, context.temp_allocator)
		if s.enum_ != nil {
			found := false
			for v in s.enum_ do if base.js_value_equals(v, value) do found = true
			if found && type == .String do c.score += 1
			if !found {
				options := make([dynamic]string, context.temp_allocator)
				for v, i in s.enum_ {
					if i == 30 {
						append(&options, "...")
						break
					}
					append(&options, json_value_text(v))
				}
				problem(c, node, s, fmt.tprintf("Value is not accepted. Valid values: %s.", strings.join(options[:], ", ", context.temp_allocator)))
			}
		}
		if s.const_ != nil {
			if base.js_value_equals(s.const_, value) do c.score += 1
			else do problem(c, node, s, fmt.tprintf("Value must be %s.", json_value_text(s.const_)))
		}
	}

	for child in s.all_of do json_check(c, node, {child, root}, depth + 1)
	if s.not != nil {
		sub := json_check_create()
		json_check(&sub, node, {s.not, root}, depth + 1)
		if len(sub.problems) == 0 do problem(c, node, s, "Matches a schema that is not allowed.")
	}
	if len(s.any_of) > 0 do alternatives(c, node, s, root, s.any_of, false, depth)
	if len(s.one_of) > 0 do alternatives(c, node, s, root, s.one_of, true, depth)
	if s.if_ != nil {
		sub := fork(c)
		json_check(&sub, node, {s.if_, root}, depth + 1)
		// The condition itself is no description of the value
		branch := s.then_ if len(sub.problems) == 0 else s.else_
		if branch != nil do json_check(c, node, {branch, root}, depth + 1)
	}
	if message, ok := s.deprecation_message.?; ok {
		at := node.parent.children[0] if node.parent != nil && node.parent.type == .Property else node
		append(&c.problems, Json_Problem{at.offset, node_length(at), message, .Warning, true})
	}

	switch node.type {
	case .Object: check_object(c, node, s, root, depth)
	case .Array: check_array(c, node, s, root, depth)
	case .String: check_string(c, node, s)
	case .Number: check_number(c, node, s)
	case .Boolean, .Null, .Property:
	}
}

// Takes over the alternative that fits best; several that fit equally well all describe the value.
@(private = "file")
alternatives :: proc(c: ^Json_Check, node: ^base.Json_Node, s, root: ^base.Json_Schema, list: []^base.Json_Schema, only_one: bool, depth: int) {
	best := make([dynamic]Json_Check, context.temp_allocator)
	valid := 0
	for child in list {
		sub := fork(c)
		json_check(&sub, node, {child, root}, depth + 1)
		errors := error_count(&sub)
		if errors == 0 do valid += 1
		if len(best) > 0 {
			old := error_count(&best[0])
			if (errors == 0) != (old == 0) {
				if errors != 0 do continue
				clear(&best)
			} else if errors != 0 && sub.score != best[0].score {
				if sub.score < best[0].score do continue
				clear(&best)
			} else if errors != old {
				if errors > old do continue
				clear(&best)
			}
		}
		append(&best, sub)
	}
	if only_one && valid > 1 do add(c, node.offset, 1, "Matches multiple schemas when only one must validate.")
	for &sub, i in best do merge(c, &sub, i == 0)
}

@(private = "file")
error_count :: proc(c: ^Json_Check) -> (n: int) {
	for p in c.problems do if !p.is_deprecation do n += 1
	return
}

@(private = "file")
check_object :: proc(c: ^Json_Check, node: ^base.Json_Node, s, root: ^base.Json_Schema, depth: int) {
	for name in s.required do if property, _ := node_property(node, name); property == nil {
		at, length := node.offset, 1
		if node.parent != nil && node.parent.type == .Property do at, length = node.parent.children[0].offset, node_length(node.parent.children[0])
		add(c, at, length, s.error_message.? or_else fmt.tprintf("Missing property \"%s\".", name))
	}
	count := 0
	for property in node.children {
		if len(property.children) == 0 do continue
		count += 1
		key := property.children[0]
		name := key.value.(string) or_else ""
		value := property.children[1] if len(property.children) > 1 else nil
		found := false
		if child, ok := base.js_map_get(&s.properties, name); ok {
			found = true
			json_check(c, value, {child, root}, depth + 1)
		}
		if s.property_names != nil do json_check(c, key, {s.property_names, root}, depth + 1)
		if !found || base.js_map_len(&s.properties) == 0 {
			cursor: base.Js_Map_Cursor
			for pattern, child in base.js_map_next(&s.pattern_properties, &cursor) {
				if !pattern_matches(pattern, name) do continue
				found = true
				json_check(c, value, {child, root}, depth + 1)
			}
		}
		if found do continue
		switch extra in s.additional_properties {
		case ^base.Json_Schema: json_check(c, value, {extra, root}, depth + 1)
		case bool:
			if !extra do add(c, key.offset, node_length(key), s.error_message.? or_else fmt.tprintf("Property %s is not allowed.", name))
		}
	}
	if limit, ok := s.max_properties.?; ok && count > limit do problem(c, node, s, fmt.tprintf("Object has more properties than limit of %d.", limit))
	if limit, ok := s.min_properties.?; ok && count < limit do problem(c, node, s, fmt.tprintf("Object has fewer properties than the required number of %d", limit))
	cursor: base.Js_Map_Cursor
	for name, dependency in base.js_map_next(&s.dependencies, &cursor) {
		property, _ := node_property(node, name)
		if property == nil do continue
		switch d in dependency {
		case []string: needs(c, node, name, d)
		case ^base.Json_Schema: json_check(c, node, {d, root}, depth + 1)
		}
	}
	cursor = {}
	for name, list in base.js_map_next(&s.dependent_required, &cursor) do if property, _ := node_property(node, name); property != nil do needs(c, node, name, list)
	cursor = {}
	for name, child in base.js_map_next(&s.dependent_schemas, &cursor) do if property, _ := node_property(node, name); property != nil do json_check(c, node, {child, root}, depth + 1)
}

@(private = "file")
needs :: proc(c: ^Json_Check, node: ^base.Json_Node, name: string, list: []string) {
	for other in list do if property, _ := node_property(node, other); property == nil {
		add(c, node.offset, 1, fmt.tprintf("Object is missing property %s required by property %s.", other, name))
	}
}

@(private = "file")
check_array :: proc(c: ^Json_Check, node: ^base.Json_Node, s, root: ^base.Json_Schema, depth: int) {
	count := len(node.children)
	prefix := s.prefix_items
	if list, ok := s.items.([]^base.Json_Schema); ok do prefix = list
	for child, i in node.children {
		if i < len(prefix) {
			json_check(c, child, {prefix[i], root}, depth + 1)
			continue
		}
		if item, ok := s.items.(^base.Json_Schema); ok do json_check(c, child, {item, root}, depth + 1)
		else if len(prefix) > 0 do switch extra in s.additional_items {
		case ^base.Json_Schema: json_check(c, child, {extra, root}, depth + 1)
		case bool: if !extra && i == len(prefix) do problem(c, node, s, fmt.tprintf("Array has too many items according to schema. Expected %d or fewer.", len(prefix)))
		}
	}
	if s.contains != nil {
		found := false
		for child in node.children {
			sub := json_check_create()
			json_check(&sub, child, {s.contains, root}, depth + 1)
			if len(sub.problems) == 0 do found = true
		}
		if !found do problem(c, node, s, "Array does not contain required item.")
	}
	if limit, ok := s.min_items.?; ok && count < limit do problem(c, node, s, fmt.tprintf("Array has too few items. Expected %d or more.", limit))
	if limit, ok := s.max_items.?; ok && count > limit do problem(c, node, s, fmt.tprintf("Array has too many items. Expected %d or fewer.", limit))
	if s.unique_items.? or_else false {
		texts := make([]string, count, context.temp_allocator)
		for child, i in node.children do texts[i] = json_value_text(base.json_get_node_value(child, context.temp_allocator))
		slice.sort(texts)
		for i in 1 ..< len(texts) do if texts[i] == texts[i - 1] {
			problem(c, node, s, "Array has duplicate items.")
			break
		}
	}
}

@(private = "file")
check_string :: proc(c: ^Json_Check, node: ^base.Json_Node, s: ^base.Json_Schema) {
	text := node.value.(string) or_else ""
	length := base.utf16_length(text)
	if limit, ok := s.min_length.?; ok && length < limit do problem(c, node, s, fmt.tprintf("String is shorter than the minimum length of %d.", limit))
	if limit, ok := s.max_length.?; ok && length > limit do problem(c, node, s, fmt.tprintf("String is longer than the maximum length of %d.", limit))
	if pattern, ok := s.pattern.?; ok && !pattern_matches(pattern, text) {
		add(c, node.offset, node_length(node), s.pattern_error_message.? or_else (s.error_message.? or_else fmt.tprintf("String does not match the pattern of \"%s\".", pattern)))
	}
	if format, ok := s.format.?; ok {
		switch format {
		case "color", "color-hex":
			if !is_hex_color(text) do problem(c, node, s, "Invalid color format. Use #RGB, #RGBA, #RRGGBB or #RRGGBBAA.")
		case "uri":
			if uri, valid := base.uri_parse(text, allocator = context.temp_allocator); text == "" || !valid || uri.scheme == "" do problem(c, node, s, "String is not a URI: URI with a scheme is expected.")
		}
	}
}

@(private)
is_hex_color :: proc(text: string) -> bool {
	if len(text) == 0 || text[0] != '#' do return false
	switch len(text) {
	case 4, 5, 7, 9:
	case: return false
	}
	for ch in transmute([]u8)text[1:] do switch ch {
	case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F':
	case: return false
	}
	return true
}

@(private = "file")
check_number :: proc(c: ^Json_Check, node: ^base.Json_Node, s: ^base.Json_Schema) {
	if message := number_problem(node.value.(f64) or_else 0, s); message != "" do problem(c, node, s, message)
}

// "" when the number is inside of the limits. Shared with the settings editor.
@(private)
number_problem :: proc(value: f64, s: ^base.Json_Schema) -> string {
	if m, ok := s.multiple_of.?; ok && m != 0 {
		ratio := value / m
		if abs(ratio - f64(i64(ratio + (0.5 if ratio >= 0 else -0.5)))) > 1e-9 do return fmt.tprintf("Value is not divisible by %s.", number_text(m))
	}
	// The draft 4 form: a boolean that makes the limit exclusive
	low_excluded := s.exclusive_minimum.(bool) or_else false
	high_excluded := s.exclusive_maximum.(bool) or_else false
	if limit, ok := s.minimum.?; ok {
		if low_excluded && value <= limit do return fmt.tprintf("Value is below the exclusive minimum of %s.", number_text(limit))
		if value < limit do return fmt.tprintf("Value is below the minimum of %s.", number_text(limit))
	}
	if limit, ok := s.maximum.?; ok {
		if high_excluded && value >= limit do return fmt.tprintf("Value is above the exclusive maximum of %s.", number_text(limit))
		if value > limit do return fmt.tprintf("Value is above the maximum of %s.", number_text(limit))
	}
	if limit, ok := s.exclusive_minimum.(f64); ok && value <= limit do return fmt.tprintf("Value is below the exclusive minimum of %s.", number_text(limit))
	if limit, ok := s.exclusive_maximum.(f64); ok && value >= limit do return fmt.tprintf("Value is above the exclusive maximum of %s.", number_text(limit))
	return ""
}

// ---------------------------------------------------------------------------------------------------------------------
// Schemas of a place

// Every schema that describes the node, through references and alternatives.
json_schemas_of :: proc(root_node, node: ^base.Json_Node, schema: ^base.Json_Schema) -> []Schema_Ref {
	c := json_check_create(node)
	json_check(&c, root_node, {schema, schema})
	return c.matches[:]
}

// The schema with everything that it is made of when there is no value yet: references and all alternatives.
schema_expand :: proc(ref: Schema_Ref, out: ^[dynamic]Schema_Ref, depth := 0) {
	if ref.schema == nil || depth > 16 do return
	for seen in out do if seen == ref do return
	append(out, ref)
	s := ref.schema
	if target, ok := s.ref.?; ok do schema_expand(schema_resolve_ref(target, ref.root), out, depth + 1)
	for child in s.all_of do schema_expand({child, ref.root}, out, depth + 1)
	for child in s.any_of do schema_expand({child, ref.root}, out, depth + 1)
	for child in s.one_of do schema_expand({child, ref.root}, out, depth + 1)
	if s.then_ != nil do schema_expand({s.then_, ref.root}, out, depth + 1)
	if s.else_ != nil do schema_expand({s.else_, ref.root}, out, depth + 1)
}

// The deepest node that contains the offset; an end counts as inside. nil outside of everything.
json_node_at :: proc(node: ^base.Json_Node, offset: int, text_length: int) -> ^base.Json_Node {
	if node == nil || offset < node.offset || offset > node_end(node, text_length) do return nil
	for child in node.children do if found := json_node_at(child, offset, text_length); found != nil do return found
	return node
}

// A node that never ended reaches to the end of the text.
@(private)
node_end :: proc(node: ^base.Json_Node, text_length: int) -> int {
	return node.offset + node.length if node.length >= 0 else text_length
}
