// Ported from pierre/packages/highlights/src/langs/twig.wat (Apache-2.0)
#+private
package highlights

hl_twig :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_TWIG)
	hl_jinja_impl(h, 1)
}
