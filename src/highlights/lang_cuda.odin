// Ported from pierre/packages/highlights/src/langs/cuda.wat (Apache-2.0)
#+private
package highlights

// CUDA keeps C++ literals, directives, and streaming state in one lexer.
hl_cuda :: proc(h: ^Lexer) {
	language_scope(h, LANGUAGE_CUDA)
	hl_cpp_impl(h, true)
}
