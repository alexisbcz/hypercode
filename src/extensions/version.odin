// Ported from vscode/src/vs/platform/extensions/common/extensionValidator.ts (MIT)
package extensions

import "core:fmt"
import "core:strconv"
import "core:strings"

// The API that Hypercode offers to extensions: that of the VS Code sources that the host script is built from (docs/EXTENSIONS.md).
HOST_VERSION :: "1.152.0"
@(private = "file")
HOST_DATE :: 2026_12_30_03_51 // of these sources, for "engines" such as "^1.150.0-20261201"

// Semantic versions: -1, 0 or 1. Texts that are no version count as 0.0.0; "+build" does not count.
version_compare :: proc(a, b: string) -> int {
	x, x_pre := split_version(a)
	y, y_pre := split_version(b)
	for i in 0 ..< 3 do if x[i] != y[i] do return -1 if x[i] < y[i] else 1
	if x_pre == y_pre do return 0
	if x_pre == "" do return 1
	if y_pre == "" do return -1
	for {
		p, has_p := strings.split_iterator(&x_pre, ".")
		q, has_q := strings.split_iterator(&y_pre, ".")
		if !has_p && !has_q do return 0
		if !has_p do return -1
		if !has_q do return 1
		if p == q do continue
		n, n_ok := strconv.parse_u64_of_base(p, 10)
		m, m_ok := strconv.parse_u64_of_base(q, 10)
		if n_ok && m_ok do return -1 if n < m else 1
		if n_ok != m_ok do return -1 if n_ok else 1
		return -1 if p < q else 1
	}
}

@(private = "file")
split_version :: proc(text: string) -> (numbers: [3]u64, pre: string) {
	rest := strings.trim_space(text)
	if i := strings.index_byte(rest, '+'); i >= 0 do rest = rest[:i]
	if i := strings.index_byte(rest, '-'); i >= 0 do rest, pre = rest[:i], rest[i + 1:]
	i := 0
	for part in strings.split_iterator(&rest, ".") {
		if i == 3 do break
		numbers[i], _ = strconv.parse_u64_of_base(part, 10)
		i += 1
	}
	return
}

@(private = "file")
Range :: struct {
	base:       [3]int,
	must_equal: [3]bool,
	minimum:    bool, // ">="
	not_before: int, // like HOST_DATE
}

@(private = "file")
range_parse :: proc(text: string) -> (r: Range, ok: bool) {
	rest := strings.trim_space(text)
	if rest == "*" do return {}, true
	caret := strings.has_prefix(rest, "^")
	r.minimum = strings.has_prefix(rest, ">=")
	rest = rest[1 if caret else 2 if r.minimum else 0:]
	pre := ""
	if i := strings.index_byte(rest, '-'); i >= 0 do rest, pre = rest[:i], rest[i + 1:]
	parts := strings.split(rest, ".", context.temp_allocator)
	if len(parts) != 3 do return
	for part, i in parts {
		if part == "x" do continue
		if part == "" || len(part) > 9 do return
		for c in part do if c < '0' || c > '9' do return
		r.base[i], _ = strconv.parse_int(part, 10)
		r.must_equal[i] = true
	}
	if caret {
		r.must_equal[2] = false
		if r.base[0] != 0 do r.must_equal[1] = false
	}
	if len(pre) == 8 || len(pre) == 10 || len(pre) == 12 {
		if date, is_date := strconv.parse_int(pre, 10); is_date {
			for _ in 0 ..< (12 - len(pre)) / 2 do date *= 100
			r.not_before = date
		}
	}
	return r, true
}

// Whether an extension with this "engines.vscode" can run here. `problem` is for people, in the temp allocator.
engine_problem :: proc(engine: string, version := HOST_VERSION) -> (problem: string) {
	if engine == "*" do return ""
	wanted, ok := range_parse(engine)
	if !ok do return fmt.tprintf("Its \"engines.vscode\" value '%s' cannot be read.", engine)
	if !wanted.must_equal[0] || wanted.base[0] == 0 && !wanted.must_equal[1] do return fmt.tprintf("Its \"engines.vscode\" value '%s' is not specific enough.", engine)
	host, _ := range_parse(version)
	if !accepts(host.base, wanted) do return fmt.tprintf("It needs VS Code %s, and Hypercode offers the features of version %s.", engine, version)
	return ""
}

@(private = "file")
accepts :: proc(host: [3]int, range: Range) -> bool {
	r := range
	is_old := HOST_DATE < r.not_before
	if r.minimum {
		for i in 0 ..< 2 do if host[i] != r.base[i] do return host[i] > r.base[i]
		return !is_old && host[2] >= r.base[2]
	}
	// Anything below 1.0.0 fits to 1.x, except exact matches
	if host[0] == 1 && r.base[0] == 0 && r.must_equal != {true, true, true} do r.base, r.must_equal = {1, 0, 0}, {true, false, false}
	for i in 0 ..< 3 do if host[i] != r.base[i] do return host[i] > r.base[i] && !r.must_equal[i]
	return !is_old
}
