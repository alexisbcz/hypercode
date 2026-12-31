// Ported from vscode/src/vs/editor/common/tokens/lineTokens.ts (MIT)
//
// `Line_Tokens` is a small value over borrowed memory: the token array and the line text. A token is a pair of numbers: the
// offset where it ends and its encoded metadata.
//
// `IViewLineTokens` is `View_Line_Tokens`: a whole Line_Tokens or a slice of one.
package editor_common

import "base:runtime"
import "core:slice"
import "hc:base"

Line_Tokens :: struct {
	tokens:            []u32,
	text:              string16,
	language_id_codec: ^Language_Id_Codec,
}

Inserted_Token :: struct {
	offset:         int,
	text:           string16,
	token_metadata: u32,
}

LINE_TOKENS_DEFAULT_TOKEN_METADATA :: u32(
	(u32(Color_Id.Default_Foreground) << METADATA_FOREGROUND_OFFSET) |
	(u32(Color_Id.Default_Background) << METADATA_BACKGROUND_OFFSET),
)

// tokens is borrowed. The last token must end at the end of the text.
line_tokens_create :: proc(tokens: []u32, text: string16, language_id_codec: ^Language_Id_Codec) -> Line_Tokens {
	assert(len(text) == (int(tokens[len(tokens) - 2]) if len(tokens) > 1 else 0), "Token length and text length do not match!")
	return {tokens, text, language_id_codec}
}

// One token without any style. The token array is owned by the caller, see line_tokens_destroy.
line_tokens_create_empty :: proc(line_content: string16, language_id_codec: ^Language_Id_Codec, allocator := context.allocator) -> Line_Tokens {
	tokens := make([]u32, 2, allocator)
	tokens[0] = u32(len(line_content))
	tokens[1] = LINE_TOKENS_DEFAULT_TOKEN_METADATA
	return {tokens, line_content, language_id_codec}
}

Text_And_Metadata :: struct {
	text:     string16,
	metadata: u32,
}

// Tokens and text are owned by the caller; free them with line_tokens_destroy(..., true).
line_tokens_create_from_text_and_metadata :: proc(data: []Text_And_Metadata, language_id_codec: ^Language_Id_Codec, allocator := context.allocator) -> Line_Tokens {
	text := make([dynamic]u16, allocator)
	tokens := make([]u32, 2 * len(data), allocator)
	for d, i in data {
		append(&text, ..transmute([]u16)d.text)
		tokens[2 * i] = u32(len(text))
		tokens[2 * i + 1] = d.metadata
	}
	return {tokens, string16(text[:]), language_id_codec}
}

line_tokens_clone :: proc(t: Line_Tokens, allocator := context.allocator) -> Line_Tokens {
	return {slice.clone(t.tokens, allocator), base.text_clone(t.text, allocator), t.language_id_codec}
}

// Only for tokens whose memory the caller owns.
line_tokens_destroy :: proc(t: Line_Tokens, owns_text := false, allocator := context.allocator) {
	delete(t.tokens, allocator)
	if owns_text do base.text_delete_utf16(t.text, allocator)
}

// Turns an array of start offsets into one of end offsets.
line_tokens_convert_to_end_offset :: proc(tokens: []u32, line_text_length: int) {
	last := len(tokens) / 2 - 1
	if last < 0 do return
	for i in 0 ..< last do tokens[2 * i] = tokens[2 * (i + 1)]
	tokens[2 * last] = u32(line_text_length)
}

line_tokens_find_index_in_tokens_array :: proc(tokens: []u32, desired_index: int) -> int {
	if len(tokens) <= 2 do return 0
	low, high := 0, len(tokens) / 2 - 1
	for low < high {
		mid := low + (high - low) / 2
		end_offset := int(tokens[2 * mid])
		if end_offset == desired_index do return mid + 1
		if end_offset < desired_index do low = mid + 1
		else do high = mid
	}
	return low
}

line_tokens_get_text_length :: proc(t: Line_Tokens) -> int {return len(t.text)}

line_tokens_equals :: proc(a, b: Line_Tokens) -> bool {
	return line_tokens_sliced_equals(a, b, 0, line_tokens_get_count(a))
}

line_tokens_sliced_equals :: proc(a, b: Line_Tokens, slice_from_token_index, slice_token_count: int) -> bool {
	if len(a.tokens) != len(b.tokens) || a.text != b.text do return false
	from, to := 2 * slice_from_token_index, 2 * (slice_from_token_index + slice_token_count)
	return slice.equal(a.tokens[from:to], b.tokens[from:to])
}

line_tokens_get_line_content :: proc(t: Line_Tokens) -> string16 {return t.text}

line_tokens_get_count :: proc(t: Line_Tokens) -> int {return len(t.tokens) / 2}

line_tokens_get_start_offset :: proc(t: Line_Tokens, token_index: int) -> int {
	return int(t.tokens[2 * (token_index - 1)]) if token_index > 0 else 0
}

line_tokens_get_end_offset :: proc(t: Line_Tokens, token_index: int) -> int {return int(t.tokens[2 * token_index])}

line_tokens_get_metadata :: proc(t: Line_Tokens, token_index: int) -> u32 {return t.tokens[2 * token_index + 1]}

line_tokens_get_language_id :: proc(t: Line_Tokens, token_index: int) -> string {
	return t.language_id_codec.decode_language_id(t.language_id_codec.data, token_metadata_get_language_id(line_tokens_get_metadata(t, token_index)))
}

line_tokens_get_standard_token_type :: proc(t: Line_Tokens, token_index: int) -> Standard_Token_Type {
	return token_metadata_get_token_type(line_tokens_get_metadata(t, token_index))
}

line_tokens_get_foreground :: proc(t: Line_Tokens, token_index: int) -> Color_Id {
	return token_metadata_get_foreground(line_tokens_get_metadata(t, token_index))
}

line_tokens_get_presentation :: proc(t: Line_Tokens, token_index: int) -> Token_Presentation {
	return token_metadata_get_presentation(line_tokens_get_metadata(t, token_index))
}

// Find the token containing offset `offset`: 0-based offset; the token after it at a border.
line_tokens_find_token_index_at_offset :: proc(t: Line_Tokens, offset: int) -> int {
	return line_tokens_find_index_in_tokens_array(t.tokens, offset)
}

line_tokens_get_token_text :: proc(t: Line_Tokens, token_index: int) -> string16 {
	return t.text[line_tokens_get_start_offset(t, token_index):line_tokens_get_end_offset(t, token_index)]
}

line_tokens_inflate :: proc(t: Line_Tokens) -> View_Line_Tokens {
	return {source = t, count = line_tokens_get_count(t), end_offset = len(t.text)}
}

// Token offsets of the slice are moved by delta_offset; the text is not.
line_tokens_slice_and_inflate :: proc(t: Line_Tokens, start_offset, end_offset, delta_offset: int) -> View_Line_Tokens {
	v := View_Line_Tokens {
		source       = t,
		start_offset = start_offset,
		end_offset   = end_offset,
		delta_offset = delta_offset,
		is_slice     = true,
	}
	v.first_token_index = line_tokens_find_token_index_at_offset(t, start_offset)
	for i in v.first_token_index ..< line_tokens_get_count(t) {
		if line_tokens_get_start_offset(t, i) >= end_offset do break
		v.count += 1
	}
	return v
}

line_tokens_slice_zero_copy :: proc(t: Line_Tokens, start, end_exclusive: int) -> View_Line_Tokens {
	return line_tokens_slice_and_inflate(t, start, end_exclusive, 0)
}

// insert_tokens must be sorted by offset. The result owns its memory unless insert_tokens is empty (then it is t); an arena
// is best. Free it with line_tokens_destroy(..., true).
line_tokens_with_inserted :: proc(t: Line_Tokens, insert_tokens: []Inserted_Token, allocator := context.allocator) -> Line_Tokens {
	if len(insert_tokens) == 0 do return t
	next_original, next_insert := 0, 0
	text := make([dynamic]u16, allocator)
	new_tokens := make([dynamic]u32, allocator)
	source := transmute([]u16)t.text
	original_end_offset := 0
	count := line_tokens_get_count(t)
	for {
		next_original_end := line_tokens_get_end_offset(t, next_original) if next_original < count else -1
		if next_original_end != -1 && (next_insert == len(insert_tokens) || next_original_end <= insert_tokens[next_insert].offset) {
			// original token ends before next insert token
			append(&text, ..source[original_end_offset:next_original_end])
			append(&new_tokens, u32(len(text)), line_tokens_get_metadata(t, next_original))
			next_original += 1
			original_end_offset = next_original_end
		} else if next_insert < len(insert_tokens) {
			inserted := insert_tokens[next_insert]
			if inserted.offset > original_end_offset && next_original < count {
				// insert token is in the middle of the next token.
				append(&text, ..source[original_end_offset:inserted.offset])
				append(&new_tokens, u32(len(text)), line_tokens_get_metadata(t, next_original))
				original_end_offset = inserted.offset
			}
			append(&text, ..transmute([]u16)inserted.text)
			append(&new_tokens, u32(len(text)), inserted.token_metadata)
			next_insert += 1
		} else {
			break
		}
	}
	return {new_tokens[:], string16(text[:]), t.language_id_codec}
}

// Owned by the caller; free it with token_array_destroy.
line_tokens_get_tokens_in_range :: proc(t: Line_Tokens, start, end_exclusive: int, allocator := context.allocator) -> ^Token_Array {
	tokens := make([dynamic]Token_Info, allocator)
	first := line_tokens_find_token_index_at_offset(t, start)
	last := line_tokens_find_token_index_at_offset(t, end_exclusive)
	for i in first ..= last {
		if i >= line_tokens_get_count(t) do break
		length := min(line_tokens_get_end_offset(t, i), end_exclusive) - max(line_tokens_get_start_offset(t, i), start)
		if length > 0 do append(&tokens, Token_Info{length, line_tokens_get_metadata(t, i)})
	}
	return token_array_from_dynamic(tokens, allocator)
}

// #region View line tokens

View_Line_Tokens :: struct {
	source:            Line_Tokens,
	first_token_index: int,
	count:             int,
	start_offset:      int,
	end_offset:        int,
	delta_offset:      int,
	is_slice:          bool,
}

// Copies the tokens and the text.
view_line_tokens_clone :: proc(t: View_Line_Tokens, allocator := context.allocator) -> View_Line_Tokens {
	out := t
	out.source = line_tokens_clone(t.source, allocator)
	return out
}

// Only for clones.
view_line_tokens_destroy :: proc(t: View_Line_Tokens, allocator := context.allocator) {
	line_tokens_destroy(t.source, true, allocator)
}

view_line_tokens_equals :: proc(a, b: View_Line_Tokens) -> bool {
	return a.is_slice == b.is_slice &&
	       a.start_offset == b.start_offset &&
	       a.end_offset == b.end_offset &&
	       a.delta_offset == b.delta_offset &&
	       a.count == b.count &&
	       line_tokens_sliced_equals(a.source, b.source, a.first_token_index, a.count)
}

view_line_tokens_get_count :: proc(t: View_Line_Tokens) -> int {return t.count}

view_line_tokens_get_metadata :: proc(t: View_Line_Tokens, token_index: int) -> u32 {
	return line_tokens_get_metadata(t.source, t.first_token_index + token_index)
}

view_line_tokens_get_language_id :: proc(t: View_Line_Tokens, token_index: int) -> string {
	return line_tokens_get_language_id(t.source, t.first_token_index + token_index)
}

view_line_tokens_get_standard_token_type :: proc(t: View_Line_Tokens, token_index: int) -> Standard_Token_Type {
	return line_tokens_get_standard_token_type(t.source, t.first_token_index + token_index)
}

view_line_tokens_get_foreground :: proc(t: View_Line_Tokens, token_index: int) -> Color_Id {
	return line_tokens_get_foreground(t.source, t.first_token_index + token_index)
}

view_line_tokens_get_presentation :: proc(t: View_Line_Tokens, token_index: int) -> Token_Presentation {
	return line_tokens_get_presentation(t.source, t.first_token_index + token_index)
}

view_line_tokens_get_line_content :: proc(t: View_Line_Tokens) -> string16 {
	return t.source.text[t.start_offset:t.end_offset]
}

view_line_tokens_get_end_offset :: proc(t: View_Line_Tokens, token_index: int) -> int {
	end := line_tokens_get_end_offset(t.source, t.first_token_index + token_index)
	return min(t.end_offset, end) - t.start_offset + t.delta_offset
}

view_line_tokens_find_token_index_at_offset :: proc(t: View_Line_Tokens, offset: int) -> int {
	return line_tokens_find_token_index_at_offset(t.source, offset + t.start_offset - t.delta_offset) - t.first_token_index
}

view_line_tokens_get_token_text :: proc(t: View_Line_Tokens, token_index: int) -> string16 {
	i := t.first_token_index + token_index
	start := max(line_tokens_get_start_offset(t.source, i), t.start_offset)
	end := min(line_tokens_get_end_offset(t.source, i), t.end_offset)
	return t.source.text[start:end] if start < end else ""
}

// #endregion

// ok is false if the line would be expensive to tokenize.
get_standard_token_type_at_position :: proc(model: ^Text_Model, position: Position) -> (type: Standard_Token_Type, ok: bool) #optional_ok {
	if !tokenization_text_model_part_is_cheap_to_tokenize(model.tokenization, position.line_number) do return
	tokenization_text_model_part_force_tokenization(model.tokenization, position.line_number)
	line_tokens := tokenization_text_model_part_get_line_tokens(model.tokenization, position.line_number)
	return line_tokens_get_standard_token_type(line_tokens, line_tokens_find_token_index_at_offset(line_tokens, position.column - 1)), true
}

// #region Token array

Token_Info :: struct {
	length:   int,
	metadata: u32,
}

// This class represents a sequence of tokens. Conceptually, each token has a length and a metadata number. A token array
// might be used to annotate a string with metadata. Immutable.
Token_Array :: struct {
	token_info: []Token_Info,
	allocator:  runtime.Allocator,
}

// Copies token_info. Owned by the caller; free it with token_array_destroy.
token_array_create :: proc(token_info: []Token_Info, allocator := context.allocator) -> ^Token_Array {
	a := new(Token_Array, allocator)
	a^ = {slice.clone(token_info, allocator), allocator}
	return a
}

@(private = "file")
token_array_from_dynamic :: proc(tokens: [dynamic]Token_Info, allocator: runtime.Allocator) -> ^Token_Array {
	tokens := tokens
	shrink(&tokens)
	a := new(Token_Array, allocator)
	a^ = {tokens[:], allocator}
	return a
}

token_array_destroy :: proc(a: ^Token_Array) {
	if a == nil do return
	delete(a.token_info, a.allocator)
	free(a, a.allocator)
}

token_array_from_line_tokens :: proc(t: Line_Tokens, allocator := context.allocator) -> ^Token_Array {
	a := new(Token_Array, allocator)
	a^ = {make([]Token_Info, line_tokens_get_count(t), allocator), allocator}
	for &info, i in a.token_info {
		info = {line_tokens_get_end_offset(t, i) - line_tokens_get_start_offset(t, i), line_tokens_get_metadata(t, i)}
	}
	return a
}

// The text is borrowed, the tokens are owned by the caller.
token_array_to_line_tokens :: proc(a: ^Token_Array, line_content: string16, language_id_codec: ^Language_Id_Codec, allocator := context.allocator) -> Line_Tokens {
	tokens := make([]u32, 2 * len(a.token_info), allocator)
	end := 0
	for info, i in a.token_info {
		end += info.length
		tokens[2 * i] = u32(min(end, len(line_content)))
		tokens[2 * i + 1] = info.metadata
	}
	return {tokens, line_content[:min(end, len(line_content))], language_id_codec}
}

// Owned by the caller.
token_array_slice :: proc(a: ^Token_Array, start, end_exclusive: int, allocator := context.allocator) -> ^Token_Array {
	result := make([dynamic]Token_Info, allocator)
	length_sum := 0
	for info in a.token_info {
		token_start, token_end := length_sum, length_sum + info.length
		if token_end > start {
			if token_start >= end_exclusive do break
			delta_before := max(0, start - token_start)
			delta_after := max(0, token_end - end_exclusive)
			append(&result, Token_Info{info.length - delta_before - delta_after, info.metadata})
		}
		length_sum += info.length
	}
	return token_array_from_dynamic(result, allocator)
}

// Owned by the caller.
token_array_append :: proc(a, other: ^Token_Array, allocator := context.allocator) -> ^Token_Array {
	r := new(Token_Array, allocator)
	r^ = {slice.concatenate([][]Token_Info{a.token_info, other.token_info}, allocator), allocator}
	return r
}

// #endregion
