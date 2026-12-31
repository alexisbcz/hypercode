// Ported from pierre/packages/highlights/src/langs/gdshader.wat (Apache-2.0)
#+private
package highlights

hl_gdshader :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_GDSHADER)
	hl_glsl_impl(h, true)
}
