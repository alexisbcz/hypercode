// Ported from pierre/packages/highlights/src/langs/handlebars.wat (Apache-2.0)
#+private
package highlights

hl_handlebars :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_HANDLEBARS)
	hl_jinja_impl(h, 3)
}
