// Ported from vscode/src/vs/base/common/errorMessage.ts (MIT)
package base

// A human readable message for the user. Borrowed from the error.
to_error_message :: proc(err: Error) -> string {
	info, ok := err.?
	if !ok || info.message == "" do return "An unknown error occurred. Please consult the log for more details."
	return info.message
}
