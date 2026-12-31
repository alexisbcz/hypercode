// Written for Hypercode. HTTPS with WinHTTP, for src/extensions and src/wb_language: no cookies, no cache, no credentials, and the certificate
// is always checked, by the rules of the system. The library works asynchronously; the thread that asks waits, so that it can stop at any time.
package base

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:time"
import win "core:sys/windows"

foreign import winhttp "system:Winhttp.lib"

@(private = "file")
Url_Components :: struct {
	size:         u32,
	scheme:       [^]u16,
	scheme_len:   u32,
	scheme_id:    i32,
	host:         [^]u16,
	host_len:     u32,
	port:         u16,
	user:         [^]u16,
	user_len:     u32,
	password:     [^]u16,
	password_len: u32,
	path:         [^]u16,
	path_len:     u32,
	extra:        [^]u16,
	extra_len:    u32,
}
#assert(size_of(Url_Components) == 104)

@(private = "file")
Async_Result :: struct {
	call:  uintptr,
	error: u32,
}
#assert(size_of(Async_Result) == 16)

@(private = "file")
Status_Callback :: #type proc "system" (handle: rawptr, ctx: uintptr, status: u32, information: rawptr, length: u32)

@(private = "file", default_calling_convention = "system")
foreign winhttp {
	WinHttpOpen :: proc(agent: win.wstring, access: u32, proxy, bypass: win.wstring, flags: u32) -> rawptr ---
	WinHttpCloseHandle :: proc(handle: rawptr) -> win.BOOL ---
	WinHttpSetOption :: proc(handle: rawptr, option: u32, buffer: rawptr, length: u32) -> win.BOOL ---
	WinHttpQueryOption :: proc(handle: rawptr, option: u32, buffer: rawptr, length: ^u32) -> win.BOOL ---
	WinHttpSetStatusCallback :: proc(handle: rawptr, callback: Status_Callback, flags: u32, reserved: uintptr) -> rawptr ---
	WinHttpSetTimeouts :: proc(handle: rawptr, resolve, connect, send, receive: i32) -> win.BOOL ---
	WinHttpCrackUrl :: proc(url: win.wstring, length, flags: u32, components: ^Url_Components) -> win.BOOL ---
	WinHttpConnect :: proc(session: rawptr, host: win.wstring, port: u16, reserved: u32) -> rawptr ---
	WinHttpOpenRequest :: proc(connection: rawptr, verb, object, version, referrer: win.wstring, accept: [^]win.wstring, flags: u32) -> rawptr ---
	WinHttpSendRequest :: proc(request: rawptr, headers: win.wstring, headers_len: u32, optional: rawptr, optional_len, total: u32, ctx: uintptr) -> win.BOOL ---
	WinHttpReceiveResponse :: proc(request: rawptr, reserved: rawptr) -> win.BOOL ---
	WinHttpQueryHeaders :: proc(request: rawptr, level: u32, name: win.wstring, buffer: rawptr, length, index: ^u32) -> win.BOOL ---
	WinHttpReadData :: proc(request: rawptr, buffer: rawptr, length: u32, read: ^u32) -> win.BOOL ---
}

Win_Http_Failure :: enum u8 {
	None,
	Not_Secure, // no https, or a redirect to something else
	Timeout,
	Offline,
	Stopped, // by one of the callbacks
	Other, // also a certificate that is not good
}

// The callbacks run on the thread that calls win_https_get; false = stop.
Win_Http_Request :: struct {
	url:      string,
	accept:   string, // "" = anything
	timeout:  time.Duration, // for everything
	data:     rawptr,
	go_on:    proc(data: rawptr) -> bool, // asked again and again
	begin:    proc(data: rawptr, status: int, content_type: string, size: i64) -> bool, // size -1: not known
	receive:  proc(data: rawptr, bytes: []u8) -> bool,
}

@(private = "file") OPTION_REDIRECT_POLICY :: 88
@(private = "file") OPTION_CONTEXT_VALUE :: 45
@(private = "file") OPTION_DISABLE_FEATURE :: 63
@(private = "file") OPTION_AUTOLOGON_POLICY :: 77
@(private = "file") OPTION_SECURE_PROTOCOLS :: 84
@(private = "file") OPTION_DECOMPRESSION :: 118
@(private = "file") OPTION_URL :: 34

@(private = "file") STATUS_HANDLE_CLOSING :: 0x00000800
@(private = "file") STATUS_HEADERS_AVAILABLE :: 0x00020000
@(private = "file") STATUS_READ_COMPLETE :: 0x00080000
@(private = "file") STATUS_REQUEST_ERROR :: 0x00200000
@(private = "file") STATUS_SENDREQUEST_COMPLETE :: 0x00400000

@(private = "file")
http_session: struct {
	mutex:  sync.Mutex,
	handle: rawptr, // lives as long as the process; keeps connections for a while
}

// Of one request. The system may use it until the request handle is gone.
@(private = "file")
Exchange :: struct {
	step:   win.HANDLE, // event: the step that was started is done
	closed: win.HANDLE, // event: nothing comes any more
	error:  u32,
	length: u32,
	buffer: [32 * 1024]u8,
}

@(private = "file")
on_status :: proc "system" (_: rawptr, ctx: uintptr, status: u32, information: rawptr, length: u32) {
	x := (^Exchange)(ctx)
	if x == nil do return
	switch status {
	case STATUS_SENDREQUEST_COMPLETE, STATUS_HEADERS_AVAILABLE:
		win.SetEvent(x.step)
	case STATUS_READ_COMPLETE:
		x.length = length
		win.SetEvent(x.step)
	case STATUS_REQUEST_ERROR:
		x.error = (^Async_Result)(information).error
		if x.error == 0 do x.error = 12030
		win.SetEvent(x.step)
	case STATUS_HANDLE_CLOSING:
		win.SetEvent(x.closed)
	}
}

@(private = "file")
session_get :: proc() -> rawptr {
	sync.guard(&http_session.mutex)
	if http_session.handle != nil do return http_session.handle
	ACCESS_AUTOMATIC_PROXY :: 4
	FLAG_ASYNC :: 0x10000000
	ALL_COMPLETIONS_AND_HANDLES :: STATUS_SENDREQUEST_COMPLETE | STATUS_HEADERS_AVAILABLE | STATUS_READ_COMPLETE | STATUS_REQUEST_ERROR | 0x00000C00
	h := WinHttpOpen(win.L("Hypercode"), ACCESS_AUTOMATIC_PROXY, nil, nil, FLAG_ASYNC)
	if h == nil do return nil
	if uintptr(WinHttpSetStatusCallback(h, on_status, ALL_COMPLETIONS_AND_HANDLES, 0)) == max(uintptr) {
		WinHttpCloseHandle(h)
		return nil
	}
	TLS_1_2, TLS_1_3 :: u32(0x800), u32(0x2000)
	protocols := TLS_1_2 | TLS_1_3
	if !WinHttpSetOption(h, OPTION_SECURE_PROTOCOLS, &protocols, size_of(protocols)) {
		protocols = TLS_1_2 // Windows 10 does not know the newer one
		if !WinHttpSetOption(h, OPTION_SECURE_PROTOCOLS, &protocols, size_of(protocols)) {
			WinHttpCloseHandle(h)
			return nil
		}
	}
	unpack := u32(3) // gzip and deflate; without it servers send the plain form
	WinHttpSetOption(h, OPTION_DECOMPRESSION, &unpack, size_of(unpack))
	http_session.handle = h
	return h
}

// Blocks; for a thread.
win_https_get :: proc(r: Win_Http_Request) -> Win_Http_Failure {
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	context.temp_allocator = runtime.arena_allocator(&arena)
	temp := context.temp_allocator

	if strings.index_byte(r.url, 0) >= 0 do return .Other
	url := r.url
	if at := strings.index_byte(url, '#'); at >= 0 do url = url[:at] // a fragment is not for the server
	parts := Url_Components{size = size_of(Url_Components)}
	// Lengths that are not 0 ask for pointers into the text
	parts.scheme_len, parts.host_len, parts.user_len, parts.path_len, parts.extra_len = 1, 1, 1, 1, 1
	url_wide := win.utf8_to_wstring(url, temp)
	if !WinHttpCrackUrl(url_wide, 0, 0, &parts) do return .Other
	SCHEME_HTTPS :: 2
	if parts.scheme_id != SCHEME_HTTPS do return .Not_Secure
	if parts.host_len == 0 || parts.user_len != 0 do return .Other

	session := session_get()
	if session == nil do return .Other
	part :: proc(text: [^]u16, length: u32, allocator: runtime.Allocator) -> win.wstring {
		out := make([]u16, length + 1, allocator)
		copy(out, text[:length])
		return win.wstring(raw_data(out))
	}
	connection := WinHttpConnect(session, part(parts.host, parts.host_len, temp), parts.port, 0)
	if connection == nil do return .Other
	defer WinHttpCloseHandle(connection)
	object := part(parts.path, parts.path_len + parts.extra_len, temp) // the query follows the path in the text
	FLAG_SECURE :: 0x00800000
	FLAG_REFRESH :: 0x00000100
	request := WinHttpOpenRequest(connection, win.L("GET"), object, nil, nil, nil, FLAG_SECURE | FLAG_REFRESH)
	if request == nil do return .Other

	x := new(Exchange, runtime.heap_allocator())
	x.step = win.CreateEventW(nil, false, false, nil)
	x.closed = win.CreateEventW(nil, true, false, nil)
	defer {
		win.CloseHandle(x.step)
		win.CloseHandle(x.closed)
		free(x, runtime.heap_allocator())
	}
	ctx := uintptr(x)
	if x.step == nil || x.closed == nil || !WinHttpSetOption(request, OPTION_CONTEXT_VALUE, &ctx, size_of(ctx)) {
		WinHttpCloseHandle(request) // it does not know `x` yet
		return .Other
	}
	defer {
		WinHttpCloseHandle(request) // stops what is under way
		win.WaitForSingleObject(x.closed, win.INFINITE)
	}

	set :: proc(handle: rawptr, option, value: u32) -> bool {
		value := value
		return bool(WinHttpSetOption(handle, option, &value, size_of(value)))
	}
	DISABLE_COOKIES :: 0x1
	NEVER_LOG_ON :: 2 // no Windows account for servers that ask
	NOT_FROM_HTTPS_TO_HTTP :: 1
	if !set(request, OPTION_DISABLE_FEATURE, DISABLE_COOKIES) || !set(request, OPTION_AUTOLOGON_POLICY, NEVER_LOG_ON) || !set(request, OPTION_REDIRECT_POLICY, NOT_FROM_HTTPS_TO_HTTP) do return .Other
	pause := i32(clamp(r.timeout, time.Second, 60 * time.Second) / time.Millisecond)
	WinHttpSetTimeouts(request, pause, pause, pause, pause)

	start := time.tick_now()
	// Waits for the step under way
	step :: proc(x: ^Exchange, r: Win_Http_Request, start: time.Tick) -> Win_Http_Failure {
		for {
			if r.go_on != nil && !r.go_on(r.data) do return .Stopped
			if time.tick_since(start) > r.timeout do return .Timeout
			if win.WaitForSingleObject(x.step, 50) == 0 do return failure_of(x.error)
		}
	}

	accept := r.accept if r.accept != "" else "*/*"
	if strings.contains_any(accept, "\r\n") do return .Other
	headers := win.utf8_to_utf16(strings.concatenate({"Accept: ", accept, "\r\nAccept-Language: en\r\n"}, temp), temp)
	if !WinHttpSendRequest(request, part(raw_data(headers), u32(len(headers)), temp), u32(len(headers)), nil, 0, 0, ctx) do return failure_of(win.GetLastError())
	if f := step(x, r, start); f != .None do return f
	if !WinHttpReceiveResponse(request, nil) do return failure_of(win.GetLastError())
	if f := step(x, r, start); f != .None do return f

	header :: proc(request: rawptr, which: u32, allocator: runtime.Allocator) -> string {
		size: u32
		WinHttpQueryHeaders(request, which, nil, nil, &size, nil)
		if size == 0 || size > 1 << 16 do return ""
		buffer := make([]u16, size / 2 + 1, allocator)
		if !WinHttpQueryHeaders(request, which, nil, raw_data(buffer), &size, nil) do return ""
		text, _ := win.utf16_to_utf8(buffer[:size / 2], allocator)
		return strings.trim_space(text)
	}
	QUERY_STATUS_CODE_AS_NUMBER :: 19 | 0x20000000
	QUERY_CONTENT_TYPE :: 1
	QUERY_CONTENT_LENGTH :: 5
	QUERY_CONTENT_ENCODING :: 29
	QUERY_LOCATION :: 33
	status: u32
	size := u32(size_of(status))
	if !WinHttpQueryHeaders(request, QUERY_STATUS_CODE_AS_NUMBER, nil, &status, &size, nil) do return .Other
	// The library does not follow a redirect that leaves https: it hands over the answer itself
	if status >= 300 && status < 400 {
		location := header(request, QUERY_LOCATION, temp)
		if at := strings.index(location, "://"); at >= 0 && !strings.equal_fold(location[:at], "https") do return .Not_Secure
	}
	// Whatever came before the redirects ended, the address of the answer counts
	address := make([]u16, 8192, temp)
	size = u32(len(address) * 2)
	if !WinHttpQueryOption(request, OPTION_URL, raw_data(address), &size) do return .Not_Secure
	final, _ := win.utf16_to_utf8(address[:min(int(size) / 2, len(address))], temp)
	if len(final) < 8 || !strings.equal_fold(final[:8], "https://") do return .Not_Secure

	length := i64(-1)
	if text := header(request, QUERY_CONTENT_LENGTH, temp); text != "" && header(request, QUERY_CONTENT_ENCODING, temp) == "" {
		length = 0
		for c in transmute([]u8)text {
			if c < '0' || c > '9' || length > 1 << 50 {
				length = -1
				break
			}
			length = length * 10 + i64(c - '0')
		}
	}
	content_type := header(request, QUERY_CONTENT_TYPE, temp)
	if at := strings.index_byte(content_type, ';'); at >= 0 do content_type = strings.trim_space(content_type[:at])
	if r.begin != nil && !r.begin(r.data, int(status), strings.to_lower(content_type, temp), length) do return .Stopped

	for {
		x.length = 0
		if !WinHttpReadData(request, &x.buffer[0], len(x.buffer), nil) do return failure_of(win.GetLastError())
		if f := step(x, r, start); f != .None do return f
		if x.length == 0 do return .None
		if !r.receive(r.data, x.buffer[:min(int(x.length), len(x.buffer))]) do return .Stopped
	}
}

@(private = "file")
failure_of :: proc(error: u32) -> Win_Http_Failure {
	switch error {
	case 0: return .None
	case 12002: return .Timeout
	case 12007, 12029, 12030: return .Offline // name not resolved, cannot connect, connection lost
	}
	return .Other
}
