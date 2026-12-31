// Ported from pierre/packages/highlights/src/langs/splunk.wat (Apache-2.0)
#+private
package highlights

hl_splunk :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_SPLUNK)
	hl_kusto_impl(h, true)
}
