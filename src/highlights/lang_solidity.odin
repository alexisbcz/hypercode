// Ported from pierre/packages/highlights/src/langs/solidity.wat (Apache-2.0)
#+private
package highlights

solidity_words := Keyword_Table{groups = {
	{TOKEN_KEYWORD_DECLARATION + 256, "function modifier event error"},
	{TOKEN_KEYWORD_DECLARATION + 512, "contract interface library struct enum type"},
	{TOKEN_KEYWORD_DECLARATION, "constructor fallback receive let"},
	{TOKEN_KEYWORD_CONTROL,
		"if else for while do break continue return returns try catch revert emit throw switch " +
		"case default leave"},
	{TOKEN_KEYWORD_IMPORT, "import from as using"},
	{TOKEN_KEYWORD,
		"pragma abstract is public private internal external view pure payable immutable memory " +
		"storage calldata transient virtual override anonymous indexed new delete unchecked " +
		"assembly global"},
	{TOKEN_TYPE_BUILTIN, "address bool string bytes byte int uint fixed ufixed mapping"},
	{TOKEN_BOOLEAN, "true false"},
	{TOKEN_VARIABLE_SPECIAL, "this super msg block tx abi"},
	{TOKEN_CONSTANT_BUILTIN, "wei gwei ether seconds minutes hours days weeks"},
	{TOKEN_FUNCTION,
		"assert keccak256 sha256 ripemd160 ecrecover addmod mulmod selfdestruct gasleft blockhash " +
		"blobhash sload sstore mload mstore calldataload calldatacopy returndatacopy " +
		"returndatasize delegatecall staticcall"},
}}

@(init, private = "file")
solidity_words_init :: proc "contextless" () {
	keyword_table_init(&solidity_words)
}

// Saved when a chunk ends and loaded when the next one starts.
Solidity_Carry :: struct #packed {
	expect: u32,
	member: bool,
}

// Saved when the main loop stops inside a long line.
Solidity_Locals :: struct #packed {
	expect: u32,
	member, stream_root: bool,
}

// Declarations retain the next name's kind across comments and line breaks.
hl_solidity :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_SOLIDITY)
	expect: u32
	member, stream_root: bool
	live_root := live_enter(h)
	if h.live_suspended {
		h.live_suspended = false
		saved := live_locals(h, Solidity_Locals)^
		expect = saved.expect
		member = saved.member
		stream_root = saved.stream_root
	} else {
		lex_emit_leading_continuation(h)
		stream_root = checkpoint_begin(h)
		if stream_root && !h.stream_reset {
			saved := h.checkpoints.solidity
			expect = saved.expect
			member = saved.member
		}
	}
	for {
		if live_root && h.ptr >= h.live_limit {
			live_locals(h, Solidity_Locals)^ = {expect = expect, member = member, stream_root = stream_root}
			h.live_suspended = true
			return
		}
		lhs := h.ptr
		scan_whitespace(h)
		emit_gap(h, lhs, h.ptr)
		if h.ptr >= h.end {
			break
		}
		lhs = h.ptr
		c := byte_at(h, lhs)
		c2 := byte_in_range(h, lhs + 1)
		if c == '/' && c2 == '/' {
			lex_line_comment(h, 2, TOKEN_COMMENT_DOC if byte_in_range(h, lhs + 2) == '/' else TOKEN_COMMENT)
			continue
		}
		if c == '/' && c2 == '*' {
			lex_block_comment(h, 2, TOKEN_COMMENT_DOC if byte_in_range(h, lhs + 2) == '*' else TOKEN_COMMENT)
			continue
		}
		if c == '"' || c == '\'' {
			lex_string(h, c, false, TOKEN_STRING)
			continue
		}
		hl: u32
		if is_ident_start(c) {
			lex_scan_ident(h)
			rhs := h.ptr
			n := rhs - lhs
			c2 = byte_in_range(h, rhs)
			// Prefixes belong to the following string, including Unicode text.
			if (c2 == '"' || c2 == '\'') && (n == 3 && match_at(h, lhs, "hex") ||
				n == 7 && match_at(h, lhs, "unicode")) {
				emit(h, TOKEN_STRING, lhs, rhs)
				lex_string(h, c2, false, TOKEN_STRING)
				continue
			}
			kind := keyword_value(h, &solidity_words, lhs, rhs)
			// These words collide under the table's prefix/suffix hash.
			if n == 8 && match_at(h, lhs, "constant") {
				kind = TOKEN_KEYWORD
			}
			if n == 7 && match_at(h, lhs, "require") {
				kind = TOKEN_FUNCTION
			}
			// Sized integer and byte types avoid dozens of keyword entries.
			p := lhs
			if n > 3 && match_at(h, lhs, "int") {
				p = lhs + 3
			}
			if n > 4 && match_at(h, lhs, "uint") {
				p = lhs + 4
			}
			if n > 5 && match_at(h, lhs, "bytes") {
				p = lhs + 5
			}
			if p != lhs && rhs - p <= 3 && byte_at(h, p) != '0' {
				c2 = u32(p - lhs == 5)
				hl = 0
				for p < rhs {
					if !is_digit(byte_at(h, p)) {
						break
					}
					hl = hl * 10 + (byte_at(h, p) - '0')
					p += 1
				}
				// bytes1..32; int/uint widths are 8..256 in multiples of eight.
				if p == rhs && (hl <= 32 if c2 != 0 else hl <= 256 && (hl & 7) == 0) {
					kind = TOKEN_TYPE_BUILTIN
				}
			}
			p = lex_skip_space_at(h, rhs)
			hl = TOKEN_VARIABLE
			if member {
				hl = TOKEN_FUNCTION_METHOD if byte_in_range(h, p) == '(' else TOKEN_PROPERTY
			} else if i32(kind) >= 0 {
				hl = kind & 255
				if kind == TOKEN_KEYWORD_IMPORT && n == 4 && match_at(h, lhs, "from") {
					c2 = byte_in_range(h, p)
					if c2 != '"' && c2 != '\'' {
						hl = TOKEN_VARIABLE
					}
				}
				if (kind >> 8) != 0 {
					expect = kind >> 8
				}
			} else if expect != 0 {
				hl = TOKEN_FUNCTION_DEFINITION if expect == 1 else TOKEN_TYPE
				expect = 0
			} else if byte_in_range(h, p) == '(' {
				hl = TOKEN_FUNCTION
			} else if is_upper(c) {
				hl = TOKEN_CONSTANT if lex_is_const_case(h, lhs, rhs) else TOKEN_TYPE
			}
			emit(h, hl, lhs, rhs)
			member = false
			continue
		}
		if is_digit(c) || c == '.' && is_digit(c2) {
			lex_scan_number(h)
			emit(h, TOKEN_NUMBER, lhs, h.ptr)
			continue
		}
		h.ptr = utf8_span_end(h, lhs + 1, h.end)
		hl = TOKEN_NONE
		if in_set(c, {'(', ')', '[', ']', '{', '}'}) {
			hl = TOKEN_PUNCTUATION_BRACKET
			expect = 0
		}
		if in_set(c, {',', '.', ':', ';'}) {
			hl = TOKEN_PUNCTUATION_DELIMITER
		}
		if in_set(c, {'!', '%', '&', '*', '+', '-', '/', '<', '=', '>', '?', '^', '|', '~'}) {
			hl = TOKEN_OPERATOR
		}
		member = c == '.'
		emit(h, hl, lhs, h.ptr)
	}
	if stream_root {
		checkpoint_save(h, &h.checkpoints.solidity, Solidity_Carry{expect = expect, member = member})
		h.stream_depth = false
	}
}
