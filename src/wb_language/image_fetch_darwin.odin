// Downloads a picture over HTTPS with CFNetwork: no cookies, no cache, no credentials, a limit for the size and the time. Runs on a
// worker thread.
package wb_language

import "core:c"
import "core:time"
import "hc:base"

foreign import CoreFoundation "system:CoreFoundation.framework"
foreign import CFNetwork "system:CFNetwork.framework"

@(private = "file", default_calling_convention = "c")
foreign CoreFoundation {
	kCFBooleanTrue: rawptr
	CFRelease :: proc(object: rawptr) ---
	CFStringCreateWithBytes :: proc(allocator: rawptr, bytes: [^]u8, length: c.long, encoding: u32, external: b8) -> rawptr ---
	CFURLCreateWithBytes :: proc(allocator: rawptr, bytes: rawptr, length: int, encoding: u32, base_url: rawptr) -> rawptr ---
	CFReadStreamOpen :: proc(stream: rawptr) -> bool ---
	CFReadStreamClose :: proc(stream: rawptr) ---
	CFReadStreamGetStatus :: proc(stream: rawptr) -> int ---
	CFReadStreamHasBytesAvailable :: proc(stream: rawptr) -> bool ---
	CFReadStreamRead :: proc(stream: rawptr, buffer: [^]u8, length: int) -> int ---
	CFReadStreamCopyProperty :: proc(stream: rawptr, name: rawptr) -> rawptr ---
	CFReadStreamSetProperty :: proc(stream: rawptr, name, value: rawptr) -> bool ---
}

@(private = "file", default_calling_convention = "c")
foreign CFNetwork {
	kCFHTTPVersion1_1: rawptr
	kCFStreamPropertyHTTPResponseHeader: rawptr
	kCFStreamPropertyHTTPShouldAutoredirect: rawptr
	CFHTTPMessageCreateRequest :: proc(allocator, method, url, version: rawptr) -> rawptr ---
	CFHTTPMessageGetResponseStatusCode :: proc(response: rawptr) -> int ---
	CFReadStreamCreateForHTTPRequest :: proc(allocator, request: rawptr) -> rawptr ---
}

@(private = "file")
UTF8 :: 0x08000100
@(private = "file")
STATUS_AT_END :: 5 // and above: closed, error

// The bytes are from the heap allocator. `job` may be cancelled.
@(private)
image_fetch :: proc(url: string, limit: int, timeout: time.Duration, job: ^base.Job) -> (bytes: []u8, ok: bool) {
	if len(url) == 0 do return
	address := CFURLCreateWithBytes(nil, raw_data(url), len(url), UTF8, nil)
	if address == nil do return
	defer CFRelease(address)
	GET := "GET"
	method := CFStringCreateWithBytes(nil, raw_data(GET), c.long(len(GET)), UTF8, false)
	defer CFRelease(method)
	request := CFHTTPMessageCreateRequest(nil, method, address, kCFHTTPVersion1_1)
	if request == nil do return
	defer CFRelease(request)
	stream := CFReadStreamCreateForHTTPRequest(nil, request)
	if stream == nil do return
	defer CFRelease(stream)
	CFReadStreamSetProperty(stream, kCFStreamPropertyHTTPShouldAutoredirect, kCFBooleanTrue)
	if !CFReadStreamOpen(stream) do return
	defer CFReadStreamClose(stream)

	out := make([dynamic]u8, heap())
	defer if !ok do delete(out)
	start := time.tick_now()
	buffer: [16 * 1024]u8
	for {
		if base.job_is_cancelled(job) || time.tick_since(start) > timeout do return
		if !CFReadStreamHasBytesAvailable(stream) {
			if CFReadStreamGetStatus(stream) >= STATUS_AT_END do break
			time.sleep(10 * time.Millisecond)
			continue
		}
		count := CFReadStreamRead(stream, raw_data(buffer[:]), len(buffer))
		if count < 0 || len(out) + count > limit do return
		if count == 0 do break
		append(&out, ..buffer[:count])
	}
	if CFReadStreamGetStatus(stream) > STATUS_AT_END do return
	response := CFReadStreamCopyProperty(stream, kCFStreamPropertyHTTPResponseHeader)
	if response == nil do return
	defer CFRelease(response)
	if CFHTTPMessageGetResponseStatusCode(response) != 200 || len(out) == 0 do return
	return out[:], true
}
