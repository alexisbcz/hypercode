// Ported from vscode/src/vs/base/common/errors.ts (MIT)
package base

import "base:runtime"
import "core:fmt"
import "core:strings"

// Classes of the upstream error hierarchy that kept code tells apart.
Error_Kind :: enum u8 {
	Error,
	Cancellation,
	Not_Supported,
	Bug_Indicating,
}

Error_Info :: struct {
	kind:      Error_Kind,
	message:   string,
	code:      string, // e.g. "ENOENT"; "" when absent
	allocator: runtime.Allocator, // set only by error_clone and error_format: owns the strings
}

// nil = no error. Copies share the strings.
Error :: Maybe(Error_Info)

CANCELED_NAME :: "Canceled"

// `message` is borrowed and must outlive the error; use error_format or error_clone for dynamic text.
error_create :: proc(message: string, kind := Error_Kind.Error, code := "") -> Error {
	return Error_Info{kind = kind, message = message, code = code}
}

// The result owns its strings: free it with error_destroy.
error_format :: proc(kind: Error_Kind, format: string, args: ..any, allocator := context.allocator) -> Error {
	return Error_Info{kind = kind, message = fmt.aprintf(format, ..args, allocator = allocator), allocator = allocator}
}

// Owned by the caller.
error_clone :: proc(err: Error, allocator := context.allocator) -> Error {
	info, ok := err.?
	if !ok do return nil
	info.message = strings.clone(info.message, allocator)
	info.code = strings.clone(info.code, allocator)
	info.allocator = allocator
	return info
}

// No-op for errors with borrowed strings.
error_destroy :: proc(err: Error) {
	info, ok := err.?
	if !ok || info.allocator.procedure == nil do return
	delete(info.message, info.allocator)
	delete(info.code, info.allocator)
}

cancellation_error :: proc() -> Error {
	return error_create(CANCELED_NAME, .Cancellation)
}

is_cancellation_error :: proc(err: Error) -> bool {
	info, ok := err.?
	return ok && info.kind == .Cancellation
}

not_supported_error :: proc(message := "") -> Error {
	return error_create(message if message != "" else "NotSupported", .Not_Supported)
}

bug_indicating_error :: proc(message := "") -> Error {
	return error_create(message if message != "" else "An unexpected bug occurred.", .Bug_Indicating)
}

// With a name the result owns its message; error_destroy is right in both cases.
illegal_argument :: proc(name := "", allocator := context.allocator) -> Error {
	if name != "" do return error_format(.Error, "Illegal argument: %s", name, allocator = allocator)
	return error_create("Illegal argument")
}

illegal_state :: proc(name := "", allocator := context.allocator) -> Error {
	if name != "" do return error_format(.Error, "Illegal state: %s", name, allocator = allocator)
	return error_create("Illegal state")
}

// Borrowed from the error.
get_error_message :: proc(err: Error) -> string {
	info, ok := err.?
	if !ok || info.message == "" do return "Error"
	return info.message
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
Handler :: struct {
	data: rawptr,
	call: proc(data: rawptr, err: Error),
}

@(private = "file")
unexpected_error_handler: Handler

// The error is borrowed for the duration of the call. nil restores the default, which logs to stderr. Main thread only.
set_unexpected_error_handler :: proc(data: rawptr, call: proc(data: rawptr, err: Error)) {
	unexpected_error_handler = {data, call}
}

// Reports an error nobody handles. Cancellation is ignored.
on_unexpected_error :: proc(err: Error) {
	info, ok := err.?
	if !ok || info.kind == .Cancellation do return
	if unexpected_error_handler.call != nil do unexpected_error_handler.call(unexpected_error_handler.data, err)
	else do fmt.eprintfln("Unexpected error: %s", get_error_message(err))
}

// For errors from language servers and other external code.
on_unexpected_external_error :: proc(err: Error) {
	on_unexpected_error(err)
}
