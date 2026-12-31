// The HTTPS client on NSURLSession. The session keeps nothing: no cookies, no cache, no credentials.
package extensions

import "base:intrinsics"
import "base:runtime"
import NS "core:sys/darwin/Foundation"
import "core:sync"
import "core:time"

foreign import libobjc "system:objc"
@(require) foreign import Foundation "system:Foundation.framework"

@(private = "file")
send :: intrinsics.objc_send

@(objc_class = "NSObject", private = "file")
Obj :: struct {
	using _: intrinsics.objc_object,
}
@(private = "file")
id :: ^Obj

@(private = "file", default_calling_convention = "c")
foreign libobjc {
	objc_autoreleasePoolPush :: proc() -> rawptr ---
	objc_autoreleasePoolPop :: proc(pool: rawptr) ---
	objc_lookUpClass :: proc(name: cstring) -> id ---
	objc_getProtocol :: proc(name: cstring) -> rawptr ---
	objc_allocateClassPair :: proc(superclass: id, name: cstring, extra: uint) -> id ---
	objc_registerClassPair :: proc(class: id) ---
	class_addMethod :: proc(class: id, name: NS.SEL, imp: rawptr, types: cstring) -> bool ---
	class_addProtocol :: proc(class: id, protocol: rawptr) -> bool ---
	sel_registerName :: proc(name: cstring) -> NS.SEL ---
}

@(private = "file")
shared: struct {
	mutex:     sync.Mutex,
	session:   id,
	transfers: map[uint]^Transfer, // by the number of the task; the reference of the system
}

// The start of every Objective-C block
@(private = "file")
Block :: struct {
	isa:             rawptr,
	flags, reserved: i32,
	invoke:          rawptr,
}

@(private = "file")
text :: proc "contextless" (s: string) -> id {
	UTF8 :: uint(4)
	object := send(id, send(id, objc_lookUpClass("NSString"), "alloc"), "initWithBytes:length:encoding:", rawptr(raw_data(s)), uint(len(s)), UTF8)
	if object == nil do return send(id, objc_lookUpClass("NSString"), "string")
	return send(id, object, "autorelease")
}

@(private = "file")
from_text :: proc "contextless" (s: id) -> string {
	if s == nil do return ""
	out := send(cstring, s, "UTF8String")
	return string(out) if out != nil else ""
}

// With `shared.mutex`.
@(private = "file")
session_get :: proc() -> id {
	if shared.session != nil do return shared.session
	shared.transfers.allocator = heap()
	class := objc_allocateClassPair(objc_lookUpClass("NSObject"), "HypercodeHttpDelegate", 0)
	class_addProtocol(class, objc_getProtocol("NSURLSessionDataDelegate"))
	class_addMethod(class, sel_registerName("URLSession:task:willPerformHTTPRedirection:newRequest:completionHandler:"), rawptr(on_redirect), "v@:@@@@@?")
	class_addMethod(class, sel_registerName("URLSession:dataTask:didReceiveResponse:completionHandler:"), rawptr(on_response), "v@:@@@@?")
	class_addMethod(class, sel_registerName("URLSession:dataTask:didReceiveData:"), rawptr(on_data), "v@:@@@")
	class_addMethod(class, sel_registerName("URLSession:task:didCompleteWithError:"), rawptr(on_complete), "v@:@@@")
	objc_registerClassPair(class)
	delegate := send(id, send(id, class, "alloc"), "init") // lives as long as the process

	c := send(id, objc_lookUpClass("NSURLSessionConfiguration"), "ephemeralSessionConfiguration")
	NEVER :: uint(1)
	send(nil, c, "setHTTPCookieStorage:", id(nil))
	send(nil, c, "setHTTPShouldSetCookies:", NS.BOOL(false))
	send(nil, c, "setHTTPCookieAcceptPolicy:", NEVER)
	send(nil, c, "setURLCache:", id(nil))
	send(nil, c, "setURLCredentialStorage:", id(nil))
	send(nil, c, "setHTTPMaximumConnectionsPerHost:", int(4))
	// Queue nil: the session makes one that runs one callback after the other
	shared.session = send(id, send(id, objc_lookUpClass("NSURLSession"), "sessionWithConfiguration:delegate:delegateQueue:", c, delegate, id(nil)), "retain")
	return shared.session
}

@(private)
transfer_start :: proc(t: ^Transfer) {
	pool := objc_autoreleasePoolPush()
	defer objc_autoreleasePoolPop(pool)
	url := send(id, objc_lookUpClass("NSURL"), "URLWithString:", text(t.url))
	if url == nil {
		transfer_finish(t, .Other)
		return
	}
	RELOAD_IGNORING_CACHE :: uint(1)
	request := send(id, objc_lookUpClass("NSMutableURLRequest"), "requestWithURL:cachePolicy:timeoutInterval:", url, RELOAD_IGNORING_CACHE, time.duration_seconds(min(t.timeout, 60 * time.Second)))
	send(nil, request, "setHTTPShouldHandleCookies:", NS.BOOL(false))
	send(nil, request, "setValue:forHTTPHeaderField:", text(HTTP_USER_AGENT), text("User-Agent"))
	// Else the system sends the languages of the user
	send(nil, request, "setValue:forHTTPHeaderField:", text("en"), text("Accept-Language"))
	send(nil, request, "setValue:forHTTPHeaderField:", text(t.accept if t.accept != "" else "*/*"), text("Accept"))
	sync.lock(&shared.mutex)
	task := send(id, send(id, session_get(), "dataTaskWithRequest:", request), "retain")
	shared.transfers[send(uint, task, "taskIdentifier")] = t
	t.system = task
	sync.unlock(&shared.mutex)
	send(nil, task, "resume")
}

@(private)
transfer_cancel :: proc(t: ^Transfer) {
	sync.guard(&shared.mutex)
	if t.system != nil do send(nil, id(t.system), "cancel")
}

@(private = "file")
transfer_of :: proc(task: id, remove := false) -> ^Transfer {
	sync.guard(&shared.mutex)
	number := send(uint, task, "taskIdentifier")
	t := shared.transfers[number] or_else nil
	if remove && t != nil {
		delete_key(&shared.transfers, number)
		send(nil, id(t.system), "release")
		t.system = nil
	}
	return t
}

@(private = "file")
on_redirect :: proc "c" (_: id, _: NS.SEL, _, task, _, request: id, done: ^Block) {
	context = runtime.default_context()
	answer := request
	if from_text(send(id, send(id, send(id, request, "URL"), "scheme"), "lowercaseString")) != "https" {
		if t := transfer_of(task); t != nil do transfer_fail(t, .Not_Secure)
		answer = nil
	}
	(cast(proc "c" (block: ^Block, request: id))done.invoke)(done, answer)
}

@(private = "file")
on_response :: proc "c" (_: id, _: NS.SEL, _, task, response: id, done: ^Block) {
	context = runtime.default_context()
	go_on := false
	if t := transfer_of(task); t != nil {
		// Whatever came before the redirect ended, the address of the answer counts
		scheme := from_text(send(id, send(id, send(id, response, "URL"), "scheme"), "lowercaseString"))
		if scheme != "https" do transfer_fail(t, .Not_Secure)
		else do go_on = transfer_begin(t, send(int, response, "statusCode"), from_text(send(id, response, "MIMEType")), send(i64, response, "expectedContentLength"))
	}
	(cast(proc "c" (block: ^Block, disposition: int))done.invoke)(done, 1 if go_on else 0)
}

@(private = "file")
on_data :: proc "c" (_: id, _: NS.SEL, _, task, data: id) {
	context = runtime.default_context()
	t := transfer_of(task)
	if t == nil do return
	// Data may be in several pieces; `bytes` joins them
	bytes := send([^]u8, data, "bytes")
	if !transfer_receive(t, bytes[:send(uint, data, "length")]) do send(nil, task, "cancel")
}

@(private = "file")
on_complete :: proc "c" (_: id, _: NS.SEL, _, task, error: id) {
	context = runtime.default_context()
	t := transfer_of(task, true)
	if t == nil do return
	failure := Http_Failure.None
	if error != nil do switch send(int, error, "code") {
	case -999: failure = .Cancelled
	case -1001: failure = .Timeout
	case -1003, -1004, -1005, -1006, -1009: failure = .Offline
	case -1022: failure = .Not_Secure
	case: failure = .Other
	}
	transfer_finish(t, failure)
}
