// Ported from vscode/src/vs/editor/common/model/prefixSumComputer.ts (MIT)
package editor_common

import "core:slice"

Prefix_Sum_Index_Of_Result :: struct {
	index:     int,
	remainder: int,
}

// Index of the first element of sums that is greater than sum, or len(sums).
@(private = "file")
upper_bound :: proc(sums: []u32, sum: int) -> int {
	low, high := 0, len(sums)
	for low < high {
		mid := low + (high - low) / 2
		if int(sums[mid]) > sum do high = mid
		else do low = mid + 1
	}
	return low
}

// Values and their prefix sums, brought up to date when they are read. The zero value is empty and ready to use.
Prefix_Sum_Computer :: struct {
	values:                 [dynamic]u32,
	prefix_sum:             [dynamic]u32, // prefix_sum[i] = values[0] + ... + values[i]
	prefix_sum_valid_count: int, // this many entries of prefix_sum are up to date
}

// Copies values.
prefix_sum_computer_init :: proc(c: ^Prefix_Sum_Computer, values: []u32, allocator := context.allocator) {
	c^ = {}
	c.values = slice.clone_to_dynamic(values, allocator)
	c.prefix_sum = make([dynamic]u32, len(values), allocator)
}

prefix_sum_computer_destroy :: proc(c: ^Prefix_Sum_Computer) {
	delete(c.values)
	delete(c.prefix_sum)
	c^ = {}
}

prefix_sum_computer_get_count :: proc(c: ^Prefix_Sum_Computer) -> int {return len(c.values)}

prefix_sum_computer_insert_values :: proc(c: ^Prefix_Sum_Computer, insert_index: int, insert_values: []u32) -> bool {
	if len(insert_values) == 0 do return false
	at := min(insert_index, len(c.values))
	inject_at(&c.values, at, ..insert_values)
	resize(&c.prefix_sum, len(c.values))
	c.prefix_sum_valid_count = min(c.prefix_sum_valid_count, at)
	return true
}

prefix_sum_computer_set_value :: proc(c: ^Prefix_Sum_Computer, index: int, value: u32) -> bool {
	if c.values[index] == value do return false
	c.values[index] = value
	c.prefix_sum_valid_count = min(c.prefix_sum_valid_count, index)
	return true
}

prefix_sum_computer_remove_values :: proc(c: ^Prefix_Sum_Computer, start_index, max_count: int) -> bool {
	if start_index >= len(c.values) do return false
	count := min(max_count, len(c.values) - start_index)
	if count == 0 do return false
	remove_range(&c.values, start_index, start_index + count)
	resize(&c.prefix_sum, len(c.values))
	c.prefix_sum_valid_count = min(c.prefix_sum_valid_count, start_index)
	return true
}

prefix_sum_computer_get_total_sum :: proc(c: ^Prefix_Sum_Computer) -> int {
	return prefix_sum_computer_get_prefix_sum(c, len(c.values) - 1)
}

// The sum of the values up to and including index.
prefix_sum_computer_get_prefix_sum :: proc(c: ^Prefix_Sum_Computer, raw_index: int) -> int {
	index := min(raw_index, len(c.values) - 1)
	if index < 0 do return 0
	for i := c.prefix_sum_valid_count; i <= index; i += 1 {
		c.prefix_sum[i] = c.values[i] + (c.prefix_sum[i - 1] if i > 0 else 0)
	}
	c.prefix_sum_valid_count = max(c.prefix_sum_valid_count, index + 1)
	return int(c.prefix_sum[index])
}

prefix_sum_computer_get_index_of :: proc(c: ^Prefix_Sum_Computer, sum: int) -> Prefix_Sum_Index_Of_Result {
	if len(c.values) == 0 do return {0, sum}
	prefix_sum_computer_get_total_sum(c)
	index := min(upper_bound(c.prefix_sum[:], sum), len(c.values) - 1)
	return {index, sum - int(c.prefix_sum[index] - c.values[index])}
}

// Upstream also keeps an array with one entry for each unit of the total, which makes get_index_of constant time but
// costs a rebuild with every edit. Here get_index_of is a binary search.
Constant_Time_Prefix_Sum_Computer :: struct {
	using computer: Prefix_Sum_Computer,
}

constant_time_prefix_sum_computer_init :: proc(c: ^Constant_Time_Prefix_Sum_Computer, values: []u32, allocator := context.allocator) {
	prefix_sum_computer_init(c, values, allocator)
}

constant_time_prefix_sum_computer_destroy :: proc(c: ^Constant_Time_Prefix_Sum_Computer) {
	prefix_sum_computer_destroy(c)
}

constant_time_prefix_sum_computer_get_total_sum :: proc(c: ^Constant_Time_Prefix_Sum_Computer) -> int {
	return prefix_sum_computer_get_total_sum(c)
}

// The sum of the first count values.
constant_time_prefix_sum_computer_get_prefix_sum :: proc(c: ^Constant_Time_Prefix_Sum_Computer, count: int) -> int {
	return prefix_sum_computer_get_prefix_sum(c, count - 1)
}

constant_time_prefix_sum_computer_get_index_of :: proc(c: ^Constant_Time_Prefix_Sum_Computer, sum: int) -> Prefix_Sum_Index_Of_Result {
	return prefix_sum_computer_get_index_of(c, sum)
}

constant_time_prefix_sum_computer_remove_values :: proc(c: ^Constant_Time_Prefix_Sum_Computer, start, delete_count: int) {
	prefix_sum_computer_remove_values(c, start, delete_count)
}

constant_time_prefix_sum_computer_insert_values :: proc(c: ^Constant_Time_Prefix_Sum_Computer, insert_index: int, insert_arr: []u32) {
	prefix_sum_computer_insert_values(c, insert_index, insert_arr)
}

constant_time_prefix_sum_computer_set_value :: proc(c: ^Constant_Time_Prefix_Sum_Computer, index: int, value: u32) {
	prefix_sum_computer_set_value(c, index, value)
}
