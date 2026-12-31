// Ported from vscode/src/vs/platform/contextkey/common/contextkey.ts (MIT)
package platform

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:regex"

// Expressions and interned keys live here until shutdown. Main thread only.
@(private = "file")
arena: virtual.Arena
@(private = "file")
arena_ready: bool
@(private = "file")
parsed: map[string]^Context_Key_Expression
@(private = "file")
interned: map[string]^string
@(private = "file")
constants: map[string]bool
@(private = "file")
raw_keys: [dynamic]Context_Key_Info

@(private = "file")
expression_allocator :: proc() -> runtime.Allocator {
	if !arena_ready {
		arena_ready = virtual.arena_init_growing(&arena) == nil
		assert(arena_ready, "out of memory")
		parsed.allocator = heap()
		interned.allocator = heap()
		raw_keys.allocator = heap()
		constants = make(map[string]bool, heap())
		constants["false"] = false
		constants["true"] = true
		constants["isMac"] = base.IS_MACINTOSH
		constants["isLinux"] = base.IS_LINUX
		constants["isWindows"] = base.IS_WINDOWS
		constants["isMacNative"] = base.IS_MACINTOSH
		// There is no browser.
		for key in ([?]string{"isChromeOS", "isWeb", "isEdge", "isFirefox", "isChrome", "isSafari"}) do constants[key] = false
	}
	return virtual.arena_allocator(&arena)
}

@(private)
contextkey_shutdown :: proc() {
	if !arena_ready do return
	virtual.arena_destroy(&arena)
	delete(parsed)
	delete(interned)
	delete(constants)
	delete(raw_keys)
	arena_ready, arena, parsed, interned, constants, raw_keys = false, {}, {}, {}, {}, {}
}

// A stable copy of a context key; the pointer allows `ptr[:1]`.
@(private)
context_key_intern :: proc(key: string) -> ^string {
	a := expression_allocator()
	if p, ok := interned[key]; ok do return p
	p := new(string, a)
	p^ = strings.clone(key, a)
	interned[p^] = p
	return p
}

// Declares a key whose value never changes, so that expressions are simplified with it. Once per key, before use.
context_key_set_constant :: proc(key: string, value: bool) {
	_ = expression_allocator()
	assert(key not_in constants, "contextkey.setConstant(k, v) invoked with already set constant `k`")
	constants[context_key_intern(key)^] = value
}

Context_Key_Expr_Type :: enum u8 {
	False          = 0,
	True           = 1,
	Defined        = 2,
	Not            = 3,
	Equals         = 4,
	Not_Equals     = 5,
	And            = 6,
	Regex          = 7,
	Not_Regex      = 8,
	Or             = 9,
	In             = 10,
	Not_In         = 11,
	Greater        = 12,
	Greater_Equals = 13,
	Smaller        = 14,
	Smaller_Equals = 15,
}

// A compiled regular expression with the text it came from.
Context_Key_Regexp :: struct {
	source:  string,
	flags:   string,
	program: ^regex.Program,
}

// Immutable and shared; freed at shutdown. A nil pointer is upstream's `undefined`: "no condition".
Context_Key_Expression :: struct {
	type:      Context_Key_Expr_Type,
	key:       string,
	value:     base.Js_Value, // Equals ... Smaller_Equals
	value_key: string, // In, Not_In
	regexp:    ^Context_Key_Regexp, // Regex, Not_Regex; nil for an invalid one
	expr:      []^Context_Key_Expression, // And, Or
	negated:   ^Context_Key_Expression, // cache of context_key_expression_negate
}

@(private = "file")
FALSE_EXPRESSION := Context_Key_Expression {
	type = .False,
}
@(private = "file")
TRUE_EXPRESSION := Context_Key_Expression {
	type = .True,
}

@(private = "file")
node :: proc(value: Context_Key_Expression) -> ^Context_Key_Expression {
	return new_clone(value, expression_allocator())
}

@(private = "file")
constant :: proc(key: string) -> (value, ok: bool) {
	_ = expression_allocator()
	return constants[key]
}

@(private = "file")
of_bool :: proc(value: bool) -> ^Context_Key_Expression {
	return &TRUE_EXPRESSION if value else &FALSE_EXPRESSION
}

// ---------------------------------------------------------------------------------------------------------------------
// Construction. Keys and values are copied.

context_key_expr_false :: proc() -> ^Context_Key_Expression {return &FALSE_EXPRESSION}

context_key_expr_true :: proc() -> ^Context_Key_Expression {return &TRUE_EXPRESSION}

context_key_expr_has :: proc(key: string) -> ^Context_Key_Expression {
	if value, ok := constant(key); ok do return of_bool(value)
	return node({type = .Defined, key = context_key_intern(key)^})
}

context_key_expr_not :: proc(key: string) -> ^Context_Key_Expression {
	if value, ok := constant(key); ok do return of_bool(!value)
	return node({type = .Not, key = context_key_intern(key)^})
}

context_key_expr_equals :: proc(key: string, value: base.Js_Value) -> ^Context_Key_Expression {
	if b, is_bool := value.(bool); is_bool do return context_key_expr_has(key) if b else context_key_expr_not(key)
	if c, ok := constant(key); ok do return of_bool(is_text(value, "true" if c else "false"))
	return node({type = .Equals, key = context_key_intern(key)^, value = base.js_value_clone(value, expression_allocator())})
}

context_key_expr_not_equals :: proc(key: string, value: base.Js_Value) -> ^Context_Key_Expression {
	if b, is_bool := value.(bool); is_bool do return context_key_expr_not(key) if b else context_key_expr_has(key)
	if c, ok := constant(key); ok do return of_bool(!is_text(value, "true" if c else "false"))
	return node({type = .Not_Equals, key = context_key_intern(key)^, value = base.js_value_clone(value, expression_allocator())})
}

// `pattern` is a JS regular expression; an invalid one never matches.
context_key_expr_regex :: proc(key, pattern: string, flags := "") -> ^Context_Key_Expression {
	r, _ := regexp_create(pattern, flags)
	return regex_expression(key, r)
}

context_key_expr_in :: proc(key, value_key: string) -> ^Context_Key_Expression {
	return node({type = .In, key = context_key_intern(key)^, value_key = context_key_intern(value_key)^})
}

context_key_expr_not_in :: proc(key, value_key: string) -> ^Context_Key_Expression {
	return node({type = .Not_In, key = context_key_intern(key)^, value_key = context_key_intern(value_key)^})
}

context_key_expr_greater :: proc(key: string, value: base.Js_Value) -> ^Context_Key_Expression {
	return comparison(.Greater, key, value)
}

context_key_expr_greater_equals :: proc(key: string, value: base.Js_Value) -> ^Context_Key_Expression {
	return comparison(.Greater_Equals, key, value)
}

context_key_expr_smaller :: proc(key: string, value: base.Js_Value) -> ^Context_Key_Expression {
	return comparison(.Smaller, key, value)
}

context_key_expr_smaller_equals :: proc(key: string, value: base.Js_Value) -> ^Context_Key_Expression {
	return comparison(.Smaller_Equals, key, value)
}

// nil operands are ignored; nil when nothing is left. The result is normalised: sorted, without duplicates or parentheses.
context_key_expr_and :: proc(expr: ..^Context_Key_Expression) -> ^Context_Key_Expression {
	return normalize_and(expr, nil, true)
}

context_key_expr_or :: proc(expr: ..^Context_Key_Expression) -> ^Context_Key_Expression {
	return normalize_or(expr, nil, true)
}

// nil for a syntax error: use context_key_parser_* or validate_when_clauses to get the errors. Cached by text.
context_key_expr_deserialize :: proc(serialized: string) -> ^Context_Key_Expression {
	a := expression_allocator()
	if e, ok := parsed[serialized]; ok do return e
	p: Context_Key_Parser
	context_key_parser_init(&p, false, context.temp_allocator)
	e := context_key_parser_parse(&p, serialized)
	parsed[strings.clone(serialized, a)] = e
	return e
}

@(private = "file")
is_text :: proc(value: base.Js_Value, text: string) -> bool {
	s, ok := value.(string)
	return ok && s == text
}

@(private = "file")
comparison :: proc(type: Context_Key_Expr_Type, key: string, value: base.Js_Value) -> ^Context_Key_Expression {
	v := value
	if s, ok := v.(string); ok {
		n := js_parse_float(s)
		if n == n do v = n
	}
	#partial switch x in v {
	case string: v = strings.clone(x, expression_allocator())
	case f64:
	case: return &FALSE_EXPRESSION
	}
	return node({type = type, key = context_key_intern(key)^, value = v})
}

@(private = "file")
regexp_create :: proc(pattern, flags: string) -> (r: ^Context_Key_Regexp, ok: bool) {
	parsed_flags, flags_err := regex.parse_flags(flags)
	if flags_err.kind != .None do return
	a := expression_allocator()
	units := transmute([]u16)base.string_to_utf16(pattern, context.temp_allocator)
	program, err := regex.compile(units, parsed_flags - {.Global, .Sticky}, a)
	if err.kind != .None do return
	r = new(Context_Key_Regexp, a)
	r^ = {source = regexp_source(pattern, a), flags = strings.clone(flags, a), program = program}
	return r, true
}

// `new RegExp(pattern).source`: slashes are escaped and an empty pattern is "(?:)".
@(private = "file")
regexp_source :: proc(pattern: string, allocator: runtime.Allocator) -> string {
	if pattern == "" do return "(?:)"
	b := strings.builder_make(allocator)
	escaped, in_class := false, false
	for c in transmute([]u8)pattern {
		if !escaped && !in_class && c == '/' do strings.write_byte(&b, '\\')
		if c == '\n' {
			strings.write_string(&b, "n" if escaped else "\\n")
			escaped = false
			continue
		}
		strings.write_byte(&b, c)
		switch {
		case escaped: escaped = false
		case c == '\\': escaped = true
		case c == '[': in_class = true
		case c == ']': in_class = false
		}
	}
	return strings.to_string(b)
}

@(private = "file")
regex_expression :: proc(key: string, r: ^Context_Key_Regexp) -> ^Context_Key_Expression {
	return node({type = .Regex, key = context_key_intern(key)^, regexp = r})
}

@(private = "file")
cmp_node :: proc(a, b: ^Context_Key_Expression) -> slice.Ordering {
	r := context_key_expression_compare(a, b)
	return .Less if r < 0 else .Greater if r > 0 else .Equal
}

@(private = "file")
sort_nodes :: proc(expr: []^Context_Key_Expression) {
	slice.stable_sort_by_cmp(expr, cmp_node)
}

@(private = "file")
remove_duplicates :: proc(expr: ^[dynamic]^Context_Key_Expression) {
	for i := 1; i < len(expr); {
		if context_key_expression_equals(expr[i - 1], expr[i]) do ordered_remove(expr, i)
		else do i += 1
	}
}

@(private = "file")
has_contradiction :: proc(expr: []^Context_Key_Expression) -> bool {
	for a, i in expr do for b in expr[i + 1:] {
		if context_key_expression_equals(context_key_expression_negate(a), b) do return true
	}
	return false
}

@(private = "file")
list_node :: proc(type: Context_Key_Expr_Type, expr: []^Context_Key_Expression, negated: ^Context_Key_Expression) -> ^Context_Key_Expression {
	return node({type = type, expr = slice.clone(expr, expression_allocator()), negated = negated})
}

@(private = "file")
normalize_and :: proc(arr: []^Context_Key_Expression, negated: ^Context_Key_Expression, extra_redundant_check: bool) -> ^Context_Key_Expression {
	expr := make([dynamic]^Context_Key_Expression, context.temp_allocator)
	has_true := false
	for e in arr {
		if e == nil do continue
		#partial switch e.type {
		case .True: has_true = true // anything && true ==> anything
		case .False: return &FALSE_EXPRESSION // anything && false ==> false
		case .And: append(&expr, ..e.expr)
		case: append(&expr, e)
		}
	}
	if len(expr) == 0 do return &TRUE_EXPRESSION if has_true else nil
	if len(expr) == 1 do return expr[0]
	sort_nodes(expr[:])
	remove_duplicates(&expr)
	if len(expr) == 1 do return expr[0]

	// We must distribute any OR expression because we don't support parens.
	// OR expressions sort near the end, but `in` and comparison terms sort after them.
	for len(expr) > 1 {
		or_index := -1
		#reverse for e, i in expr do if e.type == .Or {
			or_index = i
			break
		}
		if or_index < 0 do break
		// take out the last OR element
		last_element := expr[or_index]
		ordered_remove(&expr, or_index)
		// pop the second to last element
		second_to_last := pop(&expr)
		is_finished := len(expr) == 0
		// distribute `last_element` over `second_to_last`
		all := make([]^Context_Key_Expression, len(last_element.expr), context.temp_allocator)
		for el, i in last_element.expr do all[i] = normalize_and({el, second_to_last}, nil, extra_redundant_check)
		result := normalize_or(all, nil, is_finished)
		if result != nil {
			if result.type == .False do return &FALSE_EXPRESSION // anything && false ==> false
			append(&expr, result)
			sort_nodes(expr[:])
		}
	}
	if len(expr) == 1 do return expr[0]

	nested := false
	for e in expr do if e.type == .And do nested = true
	if nested {
		// a distributed OR that collapsed into a single AND must not stay nested
		terms := make([dynamic]^Context_Key_Expression, context.temp_allocator)
		for e in expr {
			if e.type == .And do append(&terms, ..e.expr)
			else do append(&terms, e)
		}
		sort_nodes(terms[:])
		remove_duplicates(&terms)
		expr = terms
	}

	// resolve false AND expressions
	if extra_redundant_check {
		if has_contradiction(expr[:]) do return &FALSE_EXPRESSION // A && !A case
		if len(expr) == 1 do return expr[0]
	}
	return list_node(.And, expr[:], negated)
}

@(private = "file")
normalize_or :: proc(arr: []^Context_Key_Expression, negated: ^Context_Key_Expression, extra_redundant_check: bool) -> ^Context_Key_Expression {
	expr := make([dynamic]^Context_Key_Expression, context.temp_allocator)
	has_false := false
	for e in arr {
		if e == nil do continue
		#partial switch e.type {
		case .False: has_false = true // anything || false ==> anything
		case .True: return &TRUE_EXPRESSION // anything || true ==> true
		case .Or: append(&expr, ..e.expr)
		case: append(&expr, e)
		}
	}
	if len(expr) == 0 do return &FALSE_EXPRESSION if has_false else nil
	if len(expr) == 1 do return expr[0]
	sort_nodes(expr[:])
	remove_duplicates(&expr)
	if len(expr) == 1 do return expr[0]
	// resolve true OR expressions
	if extra_redundant_check && has_contradiction(expr[:]) do return &TRUE_EXPRESSION // A || !A case
	return list_node(.Or, expr[:], negated)
}

// ---------------------------------------------------------------------------------------------------------------------
// Operations

@(private = "file")
compare_text :: proc(a, b: string) -> int {
	return -1 if a < b else 1 if a > b else 0
}

// The order of normalised AND and OR expressions.
context_key_expression_compare :: proc(a, b: ^Context_Key_Expression) -> int {
	if a.type != b.type do return int(a.type) - int(b.type)
	switch a.type {
	case .False, .True: return 0
	case .Defined, .Not: return compare_text(a.key, b.key)
	case .Equals, .Not_Equals, .Greater, .Greater_Equals, .Smaller, .Smaller_Equals:
		if r := compare_text(a.key, b.key); r != 0 do return r
		return js_compare(a.value, b.value)
	case .In, .Not_In:
		if r := compare_text(a.key, b.key); r != 0 do return r
		return compare_text(a.value_key, b.value_key)
	case .Regex, .Not_Regex:
		if r := compare_text(a.key, b.key); r != 0 do return r
		return compare_text(a.regexp.source if a.regexp != nil else "", b.regexp.source if b.regexp != nil else "")
	case .And, .Or:
		if len(a.expr) != len(b.expr) do return -1 if len(a.expr) < len(b.expr) else 1
		for e, i in a.expr do if r := context_key_expression_compare(e, b.expr[i]); r != 0 do return r
		return 0
	}
	return 0
}

context_key_expression_equals :: proc(a, b: ^Context_Key_Expression) -> bool {
	if a == b do return true
	if a == nil || b == nil || a.type != b.type do return false
	switch a.type {
	case .False, .True: return true
	case .Defined, .Not: return a.key == b.key
	case .Equals, .Not_Equals, .Greater, .Greater_Equals, .Smaller, .Smaller_Equals:
		return a.key == b.key && js_strict_equals(a.value, b.value)
	case .In, .Not_In: return a.key == b.key && a.value_key == b.value_key
	case .Regex, .Not_Regex:
		return a.key == b.key && (a.regexp.source if a.regexp != nil else "") == (b.regexp.source if b.regexp != nil else "")
	case .And, .Or:
		if len(a.expr) != len(b.expr) do return false
		for e, i in a.expr do if !context_key_expression_equals(e, b.expr[i]) do return false
		return true
	}
	return false
}

// nil in, nil out. The result can also be nil.
context_key_expression_substitute_constants :: proc(e: ^Context_Key_Expression) -> ^Context_Key_Expression {
	if e == nil do return nil
	#partial switch e.type {
	case .Defined: if c, ok := constant(e.key); ok do return of_bool(c)
	case .Not: if c, ok := constant(e.key); ok do return of_bool(!c)
	case .Equals: if c, ok := constant(e.key); ok do return of_bool(is_text(e.value, "true" if c else "false"))
	case .Not_Equals: if c, ok := constant(e.key); ok do return of_bool(!is_text(e.value, "true" if c else "false"))
	case .And, .Or:
		changed := false
		arr := make([]^Context_Key_Expression, len(e.expr), context.temp_allocator)
		for x, i in e.expr {
			arr[i] = context_key_expression_substitute_constants(x)
			if arr[i] != x do changed = true
		}
		if !changed do return e
		return normalize_and(arr, e.negated, false) if e.type == .And else normalize_or(arr, e.negated, false)
	}
	return e
}

// The values that an expression is evaluated against. The zero value has no values. See context_key_context_from_object for
// other sources.
Context_Key_Context :: struct {
	data:      rawptr,
	get_value: proc(data: rawptr, key: string) -> base.Js_Value, // borrowed; nil is `undefined`
}

context_key_context_get_value :: proc(ctx: Context_Key_Context, key: string) -> base.Js_Value {
	return nil if ctx.get_value == nil else ctx.get_value(ctx.data, key)
}

// Borrows the object.
context_key_context_from_object :: proc(o: ^base.Js_Object) -> Context_Key_Context {
	return {o, proc(data: rawptr, key: string) -> base.Js_Value {return base.js_object_get(cast(^base.Js_Object)data, key)}}
}

// A nil expression matches.
context_key_expression_evaluate :: proc(e: ^Context_Key_Expression, ctx: Context_Key_Context) -> bool {
	if e == nil do return true
	switch e.type {
	case .False: return false
	case .True: return true
	case .Defined: return !base.js_value_is_falsy(context_key_context_get_value(ctx, e.key))
	case .Not: return base.js_value_is_falsy(context_key_context_get_value(ctx, e.key))
	case .Equals: return js_loose_equals(context_key_context_get_value(ctx, e.key), e.value) // intentional ==
	case .Not_Equals: return !js_loose_equals(context_key_context_get_value(ctx, e.key), e.value) // intentional !=
	case .And:
		for x in e.expr do if !context_key_expression_evaluate(x, ctx) do return false
		return true
	case .Or:
		for x in e.expr do if context_key_expression_evaluate(x, ctx) do return true
		return false
	case .Regex: return matches_regexp(e, ctx)
	case .Not_Regex: return !matches_regexp(e, ctx)
	case .In: return is_in(e, ctx)
	case .Not_In: return !is_in(e, ctx)
	case .Greater, .Greater_Equals, .Smaller, .Smaller_Equals:
		limit, is_number := e.value.(f64)
		if !is_number do return false
		value := js_parse_float(js_to_string(context_key_context_get_value(ctx, e.key), context.temp_allocator))
		#partial switch e.type {
		case .Greater: return value > limit
		case .Greater_Equals: return value >= limit
		case .Smaller: return value < limit
		case: return value <= limit
		}
	}
	return false
}

@(private = "file")
matches_regexp :: proc(e: ^Context_Key_Expression, ctx: Context_Key_Context) -> bool {
	if e.regexp == nil do return false
	value := context_key_context_get_value(ctx, e.key)
	text := value.(string) or_else js_to_string(value, context.temp_allocator)
	units := make([dynamic]u16, 0, len(text), context.temp_allocator)
	base.text_append_utf8_to_utf16(&units, text)
	m: regex.Matcher
	regex.matcher_init(&m, heap())
	defer regex.matcher_destroy(&m)
	return regex.test(&m, e.regexp.program, regex.input(units[:]))
}

@(private = "file")
is_in :: proc(e: ^Context_Key_Expression, ctx: Context_Key_Context) -> bool {
	source := context_key_context_get_value(ctx, e.value_key)
	item := context_key_context_get_value(ctx, e.key)
	text, is_string := item.(string)
	// On Windows, file paths are case-insensitive so file URI comparisons must be done in a case-insensitive manner.
	ignore_case := base.IS_WINDOWS && is_string && strings.has_prefix(text, "file:///")
	#partial switch s in source {
	case ^base.Js_Array:
		for v in s.items do if js_strict_equals(v, item) do return true
		if ignore_case {
			lower := base.text_to_lower_case(text, context.temp_allocator)
			for v in s.items do if x, ok := v.(string); ok && base.text_to_lower_case(x, context.temp_allocator) == lower do return true
		}
	case ^base.Js_Object:
		if !is_string do return false
		if base.js_object_has(s, text) do return true
		if ignore_case {
			lower := base.text_to_lower_case(text, context.temp_allocator)
			cursor: base.Js_Map_Cursor
			for key, _ in base.js_map_next(&s.props, &cursor) do if base.text_to_lower_case(key, context.temp_allocator) == lower do return true
		}
	}
	return false
}

// Owned by the caller. "" for nil.
context_key_expression_serialize :: proc(e: ^Context_Key_Expression, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	write_expression(&b, e)
	return strings.to_string(b)
}

@(private = "file")
write_expression :: proc(b: ^strings.Builder, e: ^Context_Key_Expression) {
	if e == nil do return
	value :: proc(e: ^Context_Key_Expression) -> string {return js_to_string(e.value, context.temp_allocator)}
	switch e.type {
	case .False: strings.write_string(b, "false")
	case .True: strings.write_string(b, "true")
	case .Defined: strings.write_string(b, e.key)
	case .Not: fmt.sbprintf(b, "!%s", e.key)
	case .Equals: fmt.sbprintf(b, "%s == '%s'", e.key, value(e))
	case .Not_Equals: fmt.sbprintf(b, "%s != '%s'", e.key, value(e))
	case .In: fmt.sbprintf(b, "%s in '%s'", e.key, e.value_key)
	case .Not_In: fmt.sbprintf(b, "%s not in '%s'", e.key, e.value_key)
	case .Greater: fmt.sbprintf(b, "%s > %s", e.key, value(e))
	case .Greater_Equals: fmt.sbprintf(b, "%s >= %s", e.key, value(e))
	case .Smaller: fmt.sbprintf(b, "%s < %s", e.key, value(e))
	case .Smaller_Equals: fmt.sbprintf(b, "%s <= %s", e.key, value(e))
	case .Regex, .Not_Regex:
		if e.type == .Not_Regex do strings.write_string(b, "!(")
		if e.regexp != nil do fmt.sbprintf(b, "%s =~ /%s/%s", e.key, e.regexp.source, e.regexp.flags)
		else do fmt.sbprintf(b, "%s =~ /invalid/", e.key)
		if e.type == .Not_Regex do strings.write_byte(b, ')')
	case .And, .Or:
		for x, i in e.expr {
			if i > 0 do strings.write_string(b, " && " if e.type == .And else " || ")
			write_expression(b, x)
		}
	}
}

// The slice is owned by the caller, the keys live until shutdown. A key can occur several times.
context_key_expression_keys :: proc(e: ^Context_Key_Expression, allocator := context.allocator) -> []string {
	add :: proc(e: ^Context_Key_Expression, out: ^[dynamic]string) {
		if e == nil do return
		#partial switch e.type {
		case .False, .True:
		case .In, .Not_In: append(out, e.key, e.value_key)
		case .And, .Or: for x in e.expr do add(x, out)
		case: append(out, e.key)
		}
	}
	out := make([dynamic]string, allocator)
	add(e, &out)
	return out[:]
}

// Rebuilds an expression. Each procedure receives the original leaf; use its key and value fields. For the Regex and In
// kinds the result must have the same type.
Context_Key_Expr_Mapper :: struct {
	data: rawptr,
	map_: proc(data: rawptr, leaf: ^Context_Key_Expression) -> ^Context_Key_Expression,
}

// Like upstream the AND and OR nodes of the result are not normalised again.
context_key_expression_map :: proc(e: ^Context_Key_Expression, mapper: Context_Key_Expr_Mapper) -> ^Context_Key_Expression {
	if e == nil do return nil
	#partial switch e.type {
	case .False, .True: return e
	case .And, .Or:
		out := make([]^Context_Key_Expression, len(e.expr), context.temp_allocator)
		for x, i in e.expr do out[i] = context_key_expression_map(x, mapper)
		return list_node(e.type, out, nil)
	case .Not_Regex:
		return context_key_expression_negate(mapper.map_(mapper.data, context_key_expression_negate(e)))
	}
	return mapper.map_(mapper.data, e)
}

@(private = "file")
terminals :: proc(e: ^^Context_Key_Expression) -> []^Context_Key_Expression {
	return e^.expr if e^.type == .Or else slice.from_ptr(e, 1)
}

// nil in, nil out.
context_key_expression_negate :: proc(e: ^Context_Key_Expression) -> ^Context_Key_Expression {
	if e == nil do return nil
	if e.negated != nil do return e.negated
	twin :: proc(e: ^Context_Key_Expression, type: Context_Key_Expr_Type) -> ^Context_Key_Expression {
		return node({type = type, key = e.key, value = e.value, value_key = e.value_key, regexp = e.regexp, negated = e})
	}
	switch e.type {
	case .False: return &TRUE_EXPRESSION
	case .True: return &FALSE_EXPRESSION
	case .Defined: // a constant that was declared after `e` was created
		c, ok := constant(e.key)
		e.negated = of_bool(!c) if ok else twin(e, .Not)
	case .Not:
		c, ok := constant(e.key)
		e.negated = of_bool(c) if ok else twin(e, .Defined)
	case .Equals: e.negated = twin(e, .Not_Equals)
	case .Not_Equals: e.negated = twin(e, .Equals)
	case .Regex: e.negated = twin(e, .Not_Regex)
	case .Not_Regex: e.negated = twin(e, .Regex)
	case .In: e.negated = twin(e, .Not_In)
	case .Not_In: e.negated = twin(e, .In)
	case .Greater: e.negated = twin(e, .Smaller_Equals)
	case .Greater_Equals: e.negated = twin(e, .Smaller)
	case .Smaller: e.negated = twin(e, .Greater_Equals)
	case .Smaller_Equals: e.negated = twin(e, .Greater)
	case .And:
		result := make([]^Context_Key_Expression, len(e.expr), context.temp_allocator)
		for x, i in e.expr do result[i] = context_key_expression_negate(x)
		e.negated = normalize_or(result, e, true)
	case .Or:
		// We don't support parens, so here we distribute the AND over the OR terminals.
		// We always take the first 2 AND pairs and distribute them.
		left := context_key_expression_negate(e.expr[0])
		for x in e.expr[1:] {
			right := context_key_expression_negate(x)
			all := make([dynamic]^Context_Key_Expression, context.temp_allocator)
			for l in terminals(&left) do for r in terminals(&right) do append(&all, normalize_and({l, r}, nil, false))
			left = normalize_or(all[:], nil, false)
		}
		e.negated = normalize_or({left}, e, true)
	}
	return e.negated
}

expressions_are_equal_with_constant_substitution :: proc(a, b: ^Context_Key_Expression) -> bool {
	return context_key_expression_equals(context_key_expression_substitute_constants(a), context_key_expression_substitute_constants(b))
}

// True when `q` is true in every context in which `p` is true. Both must be normalised and not nil.
context_key_expression_implies :: proc(p, q: ^Context_Key_Expression) -> bool {
	all_elements_included :: proc(p, q: []^Context_Key_Expression) -> bool {
		i, j := 0, 0
		for i < len(p) && j < len(q) {
			r := context_key_expression_compare(p[i], q[j])
			if r < 0 do return false // an element from `p` is missing from `q`
			if r == 0 do i += 1
			j += 1
		}
		return i == len(p)
	}
	if p.type == .False || q.type == .True do return true // false implies anything, anything implies true
	if p.type == .Or {
		// `a || b || c` can only imply something like `a || b || c || d`
		return q.type == .Or && all_elements_included(p.expr, q.expr)
	}
	if q.type == .Or {
		for element in q.expr do if context_key_expression_implies(p, element) do return true
		return false
	}
	if p.type == .And {
		if q.type == .And do return all_elements_included(q.expr, p.expr) // `a && b && c` implies `a && c`
		for element in p.expr do if context_key_expression_implies(element, q) do return true
		return false
	}
	return context_key_expression_equals(p, q)
}

// ---------------------------------------------------------------------------------------------------------------------
// Parser
//
//	expression ::= or
//	or ::= and { '||' and }*
//	and ::= term { '&&' term }*
//	term ::= '!' (KEY | true | false | parenthesized) | primary
//	primary ::= 'true' | 'false' | parenthesized | KEY '=~' REGEX
//	          | KEY [ ('==' | '!=' | '<' | '<=' | '>' | '>=' | 'not' 'in' | 'in') value ]
//	parenthesized ::= '(' expression ')'
//	value ::= 'true' | 'false' | 'in' | VALUE | SINGLE_QUOTED_STR | EMPTY_STR   (EMPTY_STR allows "foo == ")

Context_Key_Parsing_Error :: struct {
	message:         string, // from the parser's allocator
	offset:          int, // bytes
	lexeme:          string,
	additional_info: string,
}

// It does not produce an exact syntax tree but a normalised one. Everything is allocated with the allocator given to
// context_key_parser_init, except the expressions.
Context_Key_Parser :: struct {
	regex_parsing_with_error_recovery: bool,
	scanner:                           Context_Key_Scanner,
	current:                           int,
	parsing_errors:                    [dynamic]Context_Key_Parsing_Error,
}

context_key_parser_init :: proc(p: ^Context_Key_Parser, regex_parsing_with_error_recovery := true, allocator := context.allocator) {
	p^ = {regex_parsing_with_error_recovery = regex_parsing_with_error_recovery}
	context_key_scanner_init(&p.scanner, allocator)
	p.parsing_errors.allocator = allocator
}

context_key_parser_destroy :: proc(p: ^Context_Key_Parser) {
	clear_parsing_errors(p)
	delete(p.parsing_errors)
	context_key_scanner_destroy(&p.scanner)
	p^ = {}
}

@(private = "file")
clear_parsing_errors :: proc(p: ^Context_Key_Parser) {
	for e in p.parsing_errors do delete(e.message, p.parsing_errors.allocator)
	clear(&p.parsing_errors)
}

// nil when there are parsing errors. Read p.scanner.errors and p.parsing_errors afterwards; they borrow from the input.
context_key_parser_parse :: proc(p: ^Context_Key_Parser, input: string) -> ^Context_Key_Expression {
	if input == "" {
		add_error(p, "Empty context key expression", {}, "Did you forget to write an expression? You can also put 'false' or 'true' to always evaluate to false or true, respectively.")
		return nil
	}
	context_key_scanner_reset(&p.scanner, input)
	context_key_scanner_scan(&p.scanner)
	// We do not stop parsing if there are lexing errors to be able to reconstruct regexes with unescaped slashes.
	p.current = 0
	clear_parsing_errors(p)
	expr, ok := parse_or(p)
	if !ok do return nil
	if peek(p).type != .Eof {
		add_error(p, "Unexpected token", peek(p), "Did you forget to put && or || before the token?" if peek(p).type == .Str else "")
		return nil
	}
	return expr
}

@(private = "file")
add_error :: proc(p: ^Context_Key_Parser, message: string, got: Context_Key_Token, info := "") {
	lexeme := "" if got == {} || got.type == .Eof && message != "Unexpected token" else context_key_token_get_lexeme(got)
	append(&p.parsing_errors, Context_Key_Parsing_Error{strings.clone(message, p.parsing_errors.allocator), got.offset, lexeme, info})
}

@(private = "file")
fail_expected :: proc(p: ^Context_Key_Parser, expected: string, got: Context_Key_Token) {
	lexeme := context_key_token_get_lexeme(got)
	message := fmt.aprintf("Expected: %s\nReceived: '%s'.", expected, lexeme, allocator = p.parsing_errors.allocator)
	append(&p.parsing_errors, Context_Key_Parsing_Error{message, got.offset, lexeme, ""})
}

@(private = "file")
peek :: proc(p: ^Context_Key_Parser) -> Context_Key_Token {
	return p.scanner.tokens[p.current]
}

@(private = "file")
advance :: proc(p: ^Context_Key_Parser) {
	if peek(p).type != .Eof do p.current += 1
}

@(private = "file")
match_one :: proc(p: ^Context_Key_Parser, type: Context_Key_Token_Type) -> bool {
	if peek(p).type != type do return false
	advance(p)
	return true
}

@(private = "file")
consume :: proc(p: ^Context_Key_Parser, type: Context_Key_Token_Type, message: string) -> bool {
	if match_one(p, type) do return true
	fail_expected(p, message, peek(p))
	return false
}

@(private = "file")
parse_or :: proc(p: ^Context_Key_Parser) -> (e: ^Context_Key_Expression, ok: bool) {
	expr := make([dynamic]^Context_Key_Expression, context.temp_allocator)
	append(&expr, parse_and(p) or_return)
	for match_one(p, .Or) do append(&expr, parse_and(p) or_return)
	return expr[0] if len(expr) == 1 else context_key_expr_or(..expr[:]), true
}

@(private = "file")
parse_and :: proc(p: ^Context_Key_Parser) -> (e: ^Context_Key_Expression, ok: bool) {
	expr := make([dynamic]^Context_Key_Expression, context.temp_allocator)
	append(&expr, parse_term(p) or_return)
	for match_one(p, .And) do append(&expr, parse_term(p) or_return)
	return expr[0] if len(expr) == 1 else context_key_expr_and(..expr[:]), true
}

@(private = "file")
parse_term :: proc(p: ^Context_Key_Parser) -> (e: ^Context_Key_Expression, ok: bool) {
	if !match_one(p, .Neg) do return parse_primary(p)
	token := peek(p)
	#partial switch token.type {
	case .True:
		advance(p)
		return &FALSE_EXPRESSION, true
	case .False:
		advance(p)
		return &TRUE_EXPRESSION, true
	case .L_Paren:
		advance(p)
		inner := parse_or(p) or_return
		consume(p, .R_Paren, "closing parenthesis ')'") or_return
		return context_key_expression_negate(inner), true
	case .Str:
		advance(p)
		return context_key_expr_not(token.lexeme), true
	}
	fail_expected(p, "KEY | true | false | '(' expression ')'", token)
	return
}

@(private = "file")
parse_primary :: proc(p: ^Context_Key_Parser) -> (e: ^Context_Key_Expression, ok: bool) {
	token := peek(p)
	#partial switch token.type {
	case .True:
		advance(p)
		return &TRUE_EXPRESSION, true
	case .False:
		advance(p)
		return &FALSE_EXPRESSION, true
	case .L_Paren:
		advance(p)
		inner := parse_or(p) or_return
		consume(p, .R_Paren, "closing parenthesis ')'") or_return
		return inner, true
	case .Str:
	case .Eof:
		add_error(p, "Unexpected end of expression", token, "Did you forget to put a context key?")
		return
	case:
		fail_expected(p, "true | false | KEY \n\t| KEY '=~' REGEX \n\t| KEY ('==' | '!=' | '<' | '<=' | '>' | '>=' | 'in' | 'not' 'in') value", token)
		return
	}

	key := token.lexeme
	advance(p)
	if match_one(p, .Regex_Op) do return parse_regex(p, key)
	if match_one(p, .Not) { // [ 'not' 'in' value ]
		consume(p, .In, "'in' after 'not'.") or_return
		return context_key_expr_not_in(key, parse_value(p)), true
	}
	op := peek(p).type
	#partial switch op {
	case .Eq, .Not_Eq:
		advance(p)
		right := parse_value(p)
		// to preserve old parser behavior: "foo == 'true'" is preserved as "foo == 'true'", but "foo == true" is optimized as "foo"
		quoted := p.scanner.tokens[p.current - 1].type == .Quoted_Str
		if !quoted && (right == "true" || right == "false") {
			return context_key_expr_has(key) if (right == "true") == (op == .Eq) else context_key_expr_not(key), true
		}
		return context_key_expr_equals(key, right) if op == .Eq else context_key_expr_not_equals(key, right), true
	case .Lt:
		advance(p)
		return context_key_expr_smaller(key, parse_value(p)), true
	case .Lt_Eq:
		advance(p)
		return context_key_expr_smaller_equals(key, parse_value(p)), true
	case .Gt:
		advance(p)
		return context_key_expr_greater(key, parse_value(p)), true
	case .Gt_Eq:
		advance(p)
		return context_key_expr_greater_equals(key, parse_value(p)), true
	case .In:
		advance(p)
		return context_key_expr_in(key, parse_value(p)), true
	}
	return context_key_expr_has(key), true
}

// Compiles "/source/flags".
@(private = "file")
regexp_from_lexeme :: proc(lexeme: string) -> (r: ^Context_Key_Regexp, ok: bool) {
	closing := strings.last_index_byte(lexeme, '/')
	flags := make([dynamic]u8, context.temp_allocator)
	for c in transmute([]u8)lexeme[closing + 1:] do if c != 'g' && c != 'y' do append(&flags, c)
	return regexp_create(lexeme[min(1, closing):closing] if closing > 0 else "", string(flags[:]))
}

@(private = "file")
parse_regex :: proc(p: ^Context_Key_Parser, key: string) -> (e: ^Context_Key_Expression, ok: bool) {
	expr := peek(p)
	if !p.regex_parsing_with_error_recovery {
		advance(p)
		r: ^Context_Key_Regexp
		valid := expr.type == .Regex_Str
		if valid do r, valid = regexp_from_lexeme(expr.lexeme)
		if !valid {
			fail_expected(p, "REGEX", expr)
			return
		}
		return regex_expression(key, r), true
	}

	count_parens :: proc(balance: ^int, text: string) {
		for c in transmute([]u8)text {
			if c == '(' do balance^ += 1
			else if c == ')' do balance^ -= 1
		}
	}
	#partial switch expr.type {
	case .Regex_Str, .Error: // also handle an Error token in case of something such as /(/file)/
		lexeme := strings.builder_make(context.temp_allocator)
		strings.write_string(&lexeme, expr.lexeme)
		advance(p)
		balance := 0
		count_parens(&balance, expr.lexeme)
		following: for {
			token := peek(p)
			#partial switch token.type {
			case .Eof, .And, .Or: break following
			case .L_Paren: balance += 1
			case .R_Paren: balance -= 1
			case .Regex_Str, .Quoted_Str:
				// Like upstream: closing parentheses are looked up in the first token.
				for i in 0 ..< len(token.lexeme) {
					if token.lexeme[i] == '(' do balance += 1
					else if i < len(expr.lexeme) && expr.lexeme[i] == ')' do balance -= 1
				}
			}
			if balance < 0 do break
			strings.write_string(&lexeme, context_key_token_get_lexeme(token))
			advance(p)
		}
		r, valid := regexp_from_lexeme(strings.to_string(lexeme))
		if !valid {
			fail_expected(p, "REGEX", expr)
			return
		}
		return regex_expression(key, r), true
	case .Quoted_Str:
		advance(p)
		// replicate old regex parsing behavior
		value := expr.lexeme
		start, end := strings.index_byte(value, '/'), strings.last_index_byte(value, '/')
		if start >= 0 && start != end {
			ignore_case := end + 1 < len(value) && value[end + 1] == 'i'
			if r, valid := regexp_create(value[start + 1:end], "i" if ignore_case else ""); valid do return regex_expression(key, r), true
		}
		fail_expected(p, "REGEX", expr)
		return
	}
	fail_expected(p, "REGEX", expr)
	return
}

@(private = "file")
parse_value :: proc(p: ^Context_Key_Parser) -> string {
	token := peek(p)
	#partial switch token.type {
	case .Str, .Quoted_Str, .True, .False, .In: // `in` as a value, e.g., "when": "languageId == in"
		advance(p)
		return context_key_token_get_lexeme(token)
	}
	// This allows "when": "foo == ". On purpose nothing is consumed.
	return ""
}

When_Clause_Error :: struct {
	error_message: string,
	offset:        int, // UTF-16 units
	length:        int,
}

// The errors of one `when` clause, empty for a valid one. Free with when_clause_errors_destroy.
validate_when_clause :: proc(when_clause: string, allocator := context.allocator) -> []When_Clause_Error {
	p: Context_Key_Parser
	context_key_parser_init(&p, false, context.temp_allocator) // no recovery, to guide users to use correct regexes
	context_key_parser_parse(&p, when_clause)
	out := make([dynamic]When_Clause_Error, allocator)
	if len(p.scanner.errors) > 0 {
		for e in p.scanner.errors {
			append(&out, When_Clause_Error{context_key_lexing_error_message(e, allocator), context_key_utf16_offset(when_clause, e.offset), base.utf16_length(e.lexeme)})
		}
		return out[:]
	}
	for e in p.parsing_errors {
		message := fmt.aprintf("%s. %s", e.message, e.additional_info, allocator = allocator) if e.additional_info != "" else strings.clone(e.message, allocator)
		append(&out, When_Clause_Error{message, context_key_utf16_offset(when_clause, e.offset), base.utf16_length(e.lexeme)})
	}
	return out[:]
}

when_clause_errors_destroy :: proc(errors: []When_Clause_Error, allocator := context.allocator) {
	for e in errors do delete(e.error_message, allocator)
	delete(errors, allocator)
}

// ---------------------------------------------------------------------------------------------------------------------
// Raw context keys

Context_Key_Info :: struct {
	key:         string,
	type:        string, // "" when unknown
	description: string,
}

// The declaration of a context key; usually a package-level variable. Upstream lists every key that is constructed: here call
// register_raw_context_keys once at startup. A nil default means the key starts undefined.
Raw_Context_Key :: struct {
	key:           string,
	default_value: base.Js_Value, // static or owned by the declaring package
	description:   string,
	type:          string, // only to override the type of the default value
	hide:          bool, // not listed in raw_context_key_all
}

// The keys must be static.
register_raw_context_keys :: proc(keys: ..^Raw_Context_Key) {
	_ = expression_allocator()
	for k in keys {
		if k.hide do continue
		type := k.type
		if type == "" do switch _ in k.default_value {
		case bool: type = "boolean"
		case f64: type = "number"
		case string: type = "string"
		case ^base.Js_Array, ^base.Js_Object: type = "object"
		case base.Js_Null, nil:
		}
		append(&raw_keys, Context_Key_Info{k.key, type, k.description})
	}
}

// Borrowed, in the order of registration.
raw_context_key_all :: proc() -> []Context_Key_Info {
	return raw_keys[:]
}

raw_context_key_bind_to :: proc(k: Raw_Context_Key, target: ^Context_Key_Service) -> Context_Key {
	return context_key_service_create_key(target, k.key, k.default_value)
}

// Borrowed until the key changes.
raw_context_key_get_value :: proc(k: Raw_Context_Key, target: ^Context_Key_Service) -> base.Js_Value {
	return context_key_service_get_context_key_value(target, k.key)
}

// The expression "the key is truthy". Unlike context_key_expr_has it ignores constants, like upstream's class.
raw_context_key_expr :: proc(k: Raw_Context_Key) -> ^Context_Key_Expression {
	return node({type = .Defined, key = context_key_intern(k.key)^})
}

raw_context_key_to_negated :: proc(k: Raw_Context_Key) -> ^Context_Key_Expression {
	return context_key_expression_negate(raw_context_key_expr(k))
}

raw_context_key_is_equal_to :: proc(k: Raw_Context_Key, value: base.Js_Value) -> ^Context_Key_Expression {
	return context_key_expr_equals(k.key, value)
}

raw_context_key_not_equals_to :: proc(k: Raw_Context_Key, value: base.Js_Value) -> ^Context_Key_Expression {
	return context_key_expr_not_equals(k.key, value)
}

raw_context_key_greater :: proc(k: Raw_Context_Key, value: base.Js_Value) -> ^Context_Key_Expression {
	return context_key_expr_greater(k.key, value)
}
