// Ported from pierre/packages/highlights/src/langs/apex.wat (Apache-2.0)
#+private
package highlights

hl_apex :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_APEX)
	h.java_apex = true
	hl_java_impl(h)
}
