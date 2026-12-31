// Ported from pierre/packages/highlights/src/langs/plsql.wat (Apache-2.0)
#+private
package highlights

hl_plsql :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_PLSQL)
	h.sql_plsql = true
	hl_sql_impl(h)
}
