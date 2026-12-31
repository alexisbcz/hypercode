// Ported from pierre/packages/highlights/src/langs/hack.wat (Apache-2.0)
#+private
package highlights

// Saved when a chunk ends and loaded when the next one starts.
Hack_Carry :: struct #packed {
	xhp: u32,
}

// Hack is PHP code without a `<?php` opener or `?>` closer, so the whole
// range is code; a legacy `<?hh` header is lexed inside it.
hl_hack :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_HACK)
	xhp: u32
	stream_root: bool
	h.live_entering = false
	h.php_hack = true
	lex_emit_leading_continuation(h)
	stream_root = checkpoint_begin(h)
	if stream_root && !h.stream_reset {
		saved := h.checkpoints.hack
		xhp = saved.xhp
	}
	h.php_xhp = xhp
	php_code(h, h.streaming && h.php_streaming_code == 1)
	xhp = h.php_xhp
	h.php_xhp = 0
	h.php_streaming_code = 1
	h.php_hack = false
	if stream_root {
		checkpoint_save(h, &h.checkpoints.hack, Hack_Carry{xhp = xhp})
		h.stream_depth = false
	}
}

// Resume a heredoc, nowdoc, or string the previous chunk of Hack code left open.
hack_stream_resume :: proc(h: ^Lexer) -> bool {
	done: bool
	h.php_hack = true
	if h.stream_mode == 14 {
		done = php_heredoc_resume(h)
	}
	if h.stream_mode == 15 {
		if php_single_body(h, h.ptr) {
			h.stream_mode = 0
		} else {
			done = true
		}
	}
	h.php_hack = false
	return done
}
