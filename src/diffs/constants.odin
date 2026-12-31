// Ported from pierre/packages/diffs/src/{constants.ts,i18n/I18n.ts} (Apache-2.0)
package diffs

import "core:fmt"
import "core:strings"

DIFFS_TAG_NAME :: "diffs-container"

HEADER_PREFIX_SLOT_ID :: "header-prefix"
HEADER_FILENAME_SUFFIX_SLOT_ID :: "header-filename-suffix"
HEADER_METADATA_SLOT_ID :: "header-metadata"
CUSTOM_HEADER_SLOT_ID :: "header-custom"

DEFAULT_THEMES :: Themes_Type{dark = "pierre-dark", light = "pierre-light"}

THEME_CSS_ATTRIBUTE :: "data-theme-css"
UNSAFE_CSS_ATTRIBUTE :: "data-unsafe-css"
CORE_CSS_ATTRIBUTE :: "data-core-css"
DIFFS_SCROLLBAR_MEASURE_ATTRIBUTE :: "data-diffs-scrollbar-measure"
CODE_VIEW_HEADER_ATTRIBUTE :: "data-diffs-code-view-header"
CODE_VIEW_FOOTER_ATTRIBUTE :: "data-diffs-code-view-footer"
DIFFS_SCROLLBAR_GUTTER_MEASURED_PROPERTY :: "--diffs-scrollbar-gutter-measured"

DEFAULT_COLLAPSED_CONTEXT_THRESHOLD :: 1
DEFAULT_TOKENIZE_MAX_LENGTH :: 100_000
DEFAULT_TOKENIZE_MAX_LINE_LENGTH :: 1000
DEFAULT_MAX_LINE_DIFF_LENGTH :: 1000
DEFAULT_EXPANSION_LINE_COUNT :: 100

// Stands for Infinity in Render_Range.total_lines and other line counts. Adding a line index to it does not overflow.
INFINITE_LINES :: max(int) / 2

DEFAULT_VIRTUAL_FILE_METRICS :: Virtual_File_Metrics {
	hunk_line_count    = 50,
	line_height        = 20,
	diff_header_height = 44,
	spacing            = 8,
}

DEFAULT_CODE_VIEW_FILE_METRICS :: Virtual_File_Metrics {
	hunk_line_count    = 1,
	line_height        = 20,
	diff_header_height = 44,
	spacing            = 8,
}

DEFAULT_CODE_VIEW_LAYOUT :: Code_View_Layout{padding_top = 8, padding_bottom = 8, gap = 8}

DEFAULT_SMOOTH_SCROLL_SETTINGS :: Smooth_Scroll_Settings {
	omega            = 0.015,
	position_epsilon = 0.5,
	velocity_epsilon = 0.05,
}

DEFAULT_EXPANDED_REGION :: Hunk_Expansion_Region{}
DEFAULT_RENDER_RANGE :: Render_Range{total_lines = INFINITE_LINES}

// ---------------------------------------------------------------------------------------------------------------------
// User-visible text, English only

MESSAGE_UNKNOWN_UNMODIFIED_LINES :: "More unchanged context may be available"
MESSAGE_LOADING_UNCHANGED_LINES :: "Loading lines…"
MESSAGE_FAILED_TO_LOAD_UNCHANGED_LINES :: "Failed to load lines"
MESSAGE_EXPAND_ALL :: "Expand all"
MESSAGE_EXPAND_LINE :: "Show full line"
MESSAGE_NO_NEWLINE_AT_END_OF_FILE :: "No newline at end of file"
MESSAGE_ACCEPT_CURRENT_CHANGE :: "Accept current change"
MESSAGE_ACCEPT_INCOMING_CHANGE :: "Accept incoming change"
MESSAGE_ACCEPT_BOTH :: "Accept both"
MESSAGE_SEARCH_PLACEHOLDER :: "Search"
MESSAGE_REPLACE_PLACEHOLDER :: "Replace"
MESSAGE_NO_SEARCH_RESULTS :: "0/0"
MESSAGE_SEARCHING :: "Searching…"
MESSAGE_MATCH_CASE :: "Match Case"
MESSAGE_WHOLE_WORD :: "Whole Word"
MESSAGE_REGULAR_EXPRESSION :: "Regexp"
MESSAGE_REPLACE_MATCH :: "Replace"
MESSAGE_REPLACE_ALL_MATCHES :: "Replace All"
MESSAGE_PREVIOUS_MATCH :: "Previous"
MESSAGE_NEXT_MATCH :: "Next"
MESSAGE_CLOSE_SEARCH :: "Close"
MESSAGE_TOGGLE_REPLACE :: "Toggle Replace"

// "1 unmodified line", "1,234 unmodified lines"
message_unmodified_lines :: proc(count: int, allocator := context.allocator) -> string {
	number := format_number(count, context.temp_allocator)
	return fmt.aprintf("%s unmodified %s", number, "line" if count == 1 else "lines", allocator = allocator)
}

// "1 result", "12 results"
message_search_result_count :: proc(count: int, allocator := context.allocator) -> string {
	number := format_number(count, context.temp_allocator)
	return fmt.aprintf("%s %s", number, "result" if count == 1 else "results", allocator = allocator)
}

// `index` is 1-based.
message_search_result_position :: proc(index, count: int, allocator := context.allocator) -> string {
	return fmt.aprintf("%s/%s", format_number(index, context.temp_allocator), format_number(count, context.temp_allocator), allocator = allocator)
}

// With thousands separators, as Intl.NumberFormat('en') writes integers.
format_number :: proc(value: int, allocator := context.allocator) -> string {
	digits := fmt.tprintf("%d", abs(value))
	b := strings.builder_make(allocator)
	if value < 0 do strings.write_byte(&b, '-')
	for i in 0 ..< len(digits) {
		if i > 0 && (len(digits) - i) % 3 == 0 do strings.write_byte(&b, ',')
		strings.write_byte(&b, digits[i])
	}
	return strings.to_string(b)
}
