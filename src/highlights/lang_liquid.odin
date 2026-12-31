// Ported from pierre/packages/highlights/src/langs/liquid.wat (Apache-2.0)
#+private
package highlights

hl_liquid :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_LIQUID)
	hl_jinja_impl(h, 2)
}
