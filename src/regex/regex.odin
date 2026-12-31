// Written for Hypercode. ECMAScript regular expressions over UTF-16 text.
//
// compile() turns a pattern into an immutable Program that any number of threads may use at once. A Matcher holds the
// scratch memory of one thread (backtrack stack, registers, captures) and is reused from search to search, so that a
// search allocates only when that memory has to grow. All offsets are UTF-16 code units, 0-based.
package hc_regex

import "base:runtime"

Flag :: enum u8 {
	Global,       // g
	Ignore_Case,  // i
	Multiline,    // m
	Dot_All,      // s
	Unicode,      // u
	Unicode_Sets, // v
	Sticky,       // y
	Has_Indices,  // d; accepted, captures always carry their indices
}
Flags :: bit_set[Flag;u8]

Error_Kind :: enum u8 {
	None,
	Invalid_Flags,
	Pattern_Too_Large,
	Too_Many_Captures,
	Nested_Too_Deeply,
	Out_Of_Memory,
	Unterminated_Group,
	Unmatched_Paren,
	Invalid_Group,
	Nothing_To_Repeat,
	Incomplete_Quantifier,
	Lone_Quantifier_Brackets,
	Quantifier_Out_Of_Order,
	Trailing_Backslash,
	Invalid_Escape,
	Invalid_Unicode_Escape,
	Invalid_Class_Escape,
	Invalid_Decimal_Escape,
	Invalid_Property_Name,
	Unsupported_Property,
	Unterminated_Class,
	Class_Range_Out_Of_Order,
	Invalid_Character_Class,
	Invalid_Class_Set_Operation,
	Invalid_Class_Set_Character,
	Negated_Class_With_Strings,
	Invalid_Capture_Group_Name,
	Duplicate_Capture_Group_Name,
	Invalid_Named_Reference,
	Invalid_Named_Capture_Referenced,
	Repeated_Modifier,
	Empty_Pattern,
}

// offset and length locate the problem in the pattern, in UTF-16 units. For Invalid_Flags they locate it in the flags.
Error :: struct {
	kind:   Error_Kind,
	offset: int,
	length: int,
}

// A static string, worded like the messages of V8 where it has one.
error_message :: proc(kind: Error_Kind) -> string {
	switch kind {
	case .None:
		return ""
	case .Invalid_Flags:
		return "Invalid regular expression flags"
	case .Pattern_Too_Large:
		return "Regular expression too large"
	case .Too_Many_Captures:
		return "Too many captures"
	case .Nested_Too_Deeply:
		return "Regular expression nested too deeply"
	case .Out_Of_Memory:
		return "Out of memory"
	case .Unterminated_Group:
		return "Unterminated group"
	case .Unmatched_Paren:
		return "Unmatched ')'"
	case .Invalid_Group:
		return "Invalid group"
	case .Nothing_To_Repeat:
		return "Nothing to repeat"
	case .Incomplete_Quantifier:
		return "Incomplete quantifier"
	case .Lone_Quantifier_Brackets:
		return "Lone quantifier brackets"
	case .Quantifier_Out_Of_Order:
		return "Numbers out of order in {} quantifier"
	case .Trailing_Backslash:
		return "\\ at end of pattern"
	case .Invalid_Escape:
		return "Invalid escape"
	case .Invalid_Unicode_Escape:
		return "Invalid Unicode escape"
	case .Invalid_Class_Escape:
		return "Invalid class escape"
	case .Invalid_Decimal_Escape:
		return "Invalid decimal escape"
	case .Invalid_Property_Name:
		return "Invalid property name"
	case .Unsupported_Property:
		return "This Unicode property is not supported"
	case .Unterminated_Class:
		return "Unterminated character class"
	case .Class_Range_Out_Of_Order:
		return "Range out of order in character class"
	case .Invalid_Character_Class:
		return "Invalid character class"
	case .Invalid_Class_Set_Operation:
		return "Invalid set operation in character class"
	case .Invalid_Class_Set_Character:
		return "Invalid character in character class"
	case .Negated_Class_With_Strings:
		return "Negated character class may contain strings"
	case .Invalid_Capture_Group_Name:
		return "Invalid capture group name"
	case .Duplicate_Capture_Group_Name:
		return "Duplicate capture group name"
	case .Invalid_Named_Reference:
		return "Invalid named reference"
	case .Invalid_Named_Capture_Referenced:
		return "Invalid named capture referenced"
	case .Repeated_Modifier:
		return "Repeated flag in flag group"
	case .Empty_Pattern:
		return "Cannot create regex from empty string"
	}
	return ""
}

// Parses "gimsuyvd". u and v exclude each other and no flag may repeat.
parse_flags :: proc(text: string) -> (flags: Flags, err: Error) {
	for c, i in transmute([]u8)text {
		f: Flag
		switch c {
		case 'g':
			f = .Global
		case 'i':
			f = .Ignore_Case
		case 'm':
			f = .Multiline
		case 's':
			f = .Dot_All
		case 'u':
			f = .Unicode
		case 'v':
			f = .Unicode_Sets
		case 'y':
			f = .Sticky
		case 'd':
			f = .Has_Indices
		case:
			return {}, {.Invalid_Flags, i, 1}
		}
		if f in flags || (f == .Unicode && .Unicode_Sets in flags) || (f == .Unicode_Sets && .Unicode in flags) {
			return {}, {.Invalid_Flags, i, 1}
		}
		flags += {f}
	}
	return flags, {}
}

// A named group. A name occurs several times when it names groups of different alternatives.
Group_Name :: struct {
	name:  string16,
	index: int,
}

// A compiled pattern. Immutable: share it freely between threads, and destroy it when no search uses it any more.
Program :: struct {
	source:      string16, // the pattern, owned
	flags:       Flags,
	group_count: int, // capture groups including group 0, the whole match
	names:       []Group_Name, // in pattern order, owned
	using code:  Code,
	allocator:   runtime.Allocator,
}

// Compiles a pattern. The caller owns the program (program_destroy); it is nil when there is an error.
compile_units :: proc(pattern: []u16, flags: Flags = {}, allocator := context.allocator) -> (program: ^Program, err: Error) {
	if .Unicode in flags && .Unicode_Sets in flags {
		return nil, {.Invalid_Flags, 0, 0}
	}
	if len(pattern) > MAX_PATTERN_LENGTH {
		return nil, {.Pattern_Too_Large, 0, len(pattern)}
	}
	arena: runtime.Arena
	if runtime.arena_init(&arena, 0, allocator) != nil {
		return nil, {.Out_Of_Memory, 0, 0}
	}
	defer runtime.arena_destroy(&arena)
	context.allocator = runtime.arena_allocator(&arena)

	p: Parser
	root, ok := parse_pattern(&p, pattern, flags)
	if !ok {
		return nil, p.err
	}
	return generate(&p, root, pattern, flags, allocator)
}

compile_string16 :: proc(pattern: string16, flags: Flags = {}, allocator := context.allocator) -> (^Program, Error) {
	return compile_units(transmute([]u16)pattern, flags, allocator)
}

// For patterns kept as UTF-8, such as language configurations. Error offsets are still UTF-16 units.
compile_utf8 :: proc(pattern: string, flags: Flags = {}, allocator := context.allocator) -> (^Program, Error) {
	units := make([dynamic]u16, 0, len(pattern), allocator)
	defer delete(units)
	for r in pattern {
		append_code_point(&units, u32(r))
	}
	return compile_units(units[:], flags, allocator)
}

compile :: proc {
	compile_units,
	compile_string16,
	compile_utf8,
}

program_destroy :: proc(p: ^Program) {
	if p == nil {
		return
	}
	a := p.allocator
	delete(transmute([]u16)p.source, a)
	for n in p.names {
		delete(transmute([]u16)n.name, a)
	}
	delete(p.names, a)
	delete(p.insts, a)
	delete(p.units, a)
	delete(p.classes, a)
	delete(p.ranges, a)
	delete(p.elems, a)
	delete(p.loops, a)
	delete(p.prefilter.literal, a)
	free(p, a)
}

@(private)
append_code_point :: proc(out: ^[dynamic]u16, cp: u32) {
	if cp < 0x10000 {
		append(out, u16(cp))
	} else {
		append(out, high_surrogate(cp), low_surrogate(cp))
	}
}

@(private)
high_surrogate :: #force_inline proc "contextless" (cp: u32) -> u16 {return u16(0xD800 + (cp - 0x10000) >> 10)}
@(private)
low_surrogate :: #force_inline proc "contextless" (cp: u32) -> u16 {return u16(0xDC00 + (cp - 0x10000) & 0x3FF)}
@(private)
is_high :: #force_inline proc "contextless" (u: u16) -> bool {return u & 0xFC00 == 0xD800}
@(private)
is_low :: #force_inline proc "contextless" (u: u16) -> bool {return u & 0xFC00 == 0xDC00}
@(private)
join_surrogates :: #force_inline proc "contextless" (hi, lo: u16) -> u32 {
	return (u32(hi) - 0xD800) << 10 + (u32(lo) - 0xDC00) + 0x10000
}
