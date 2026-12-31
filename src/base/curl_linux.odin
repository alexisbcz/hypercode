// Written for Hypercode. The part of libcurl that the HTTPS clients use. The library of the distribution is loaded with the first request;
// without it requests fail and everything else works.
package base

import "base:runtime"
import "core:c"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

Curl_Easy :: distinct rawptr
Curl_Multi :: distinct rawptr
Curl_List :: distinct rawptr
Curl_Code :: distinct c.int // 0 = done

CURL_UNSUPPORTED_PROTOCOL :: Curl_Code(1)
CURL_COULDNT_RESOLVE_PROXY :: Curl_Code(5)
CURL_COULDNT_RESOLVE_HOST :: Curl_Code(6)
CURL_COULDNT_CONNECT :: Curl_Code(7)
CURL_WRITE_ERROR :: Curl_Code(23)
CURL_OPERATION_TIMEDOUT :: Curl_Code(28)
CURL_ABORTED_BY_CALLBACK :: Curl_Code(42)
CURL_GOT_NOTHING :: Curl_Code(52)
CURL_SEND_ERROR :: Curl_Code(55)
CURL_RECV_ERROR :: Curl_Code(56)

Curl_Message :: struct {
	kind: c.int, // 1 = done
	easy: Curl_Easy,
	data: struct #raw_union {
		whatever: rawptr,
		result:   Curl_Code,
	},
}

Curl :: struct {
	global_init:      proc "c" (flags: c.long) -> Curl_Code,
	easy_init:        proc "c" () -> Curl_Easy,
	easy_setopt:      proc "c" (easy: Curl_Easy, option: c.int, #c_vararg value: ..any) -> Curl_Code,
	easy_getinfo:     proc "c" (easy: Curl_Easy, info: c.int, #c_vararg value: ..any) -> Curl_Code,
	easy_perform:     proc "c" (easy: Curl_Easy) -> Curl_Code,
	easy_cleanup:     proc "c" (easy: Curl_Easy),
	slist_append:     proc "c" (list: Curl_List, text: cstring) -> Curl_List,
	slist_free_all:   proc "c" (list: Curl_List),
	multi_init:       proc "c" () -> Curl_Multi,
	multi_setopt:     proc "c" (multi: Curl_Multi, option: c.int, #c_vararg value: ..any) -> c.int,
	multi_add_handle: proc "c" (multi: Curl_Multi, easy: Curl_Easy) -> c.int,
	multi_remove_handle: proc "c" (multi: Curl_Multi, easy: Curl_Easy) -> c.int,
	multi_perform:    proc "c" (multi: Curl_Multi, running: ^c.int) -> c.int,
	multi_poll:       proc "c" (multi: Curl_Multi, extra: rawptr, extra_count: c.uint, timeout: c.int, ready: ^c.int) -> c.int, // 7.66
	multi_wakeup:     proc "c" (multi: Curl_Multi) -> c.int, // 7.68
	multi_info_read:  proc "c" (multi: Curl_Multi, left: ^c.int) -> ^Curl_Message,
}

@(private = "file")
curl_library: Curl
@(private = "file")
curl_once: sync.Once
@(private = "file")
curl_found: bool

// nil when it is not installed. Any thread.
curl_load :: proc() -> ^Curl {
	sync.once_do(&curl_once, proc() {
		for name in ([?]cstring{"libcurl.so.4", "libcurl-gnutls.so.4", "libcurl-nss.so.4"}) {
			library := posix.dlopen(name, {.LAZY})
			if library == nil do continue
			find :: proc(library: posix.Symbol_Table, name: cstring, target: ^$T) -> bool {
				symbol := posix.dlsym(library, name)
				target^ = cast(T)symbol
				return symbol != nil
			}
			curl := &curl_library
			GLOBAL_ALL :: 3
			curl_found =
				find(library, "curl_global_init", &curl.global_init) &&
				find(library, "curl_easy_init", &curl.easy_init) &&
				find(library, "curl_easy_setopt", &curl.easy_setopt) &&
				find(library, "curl_easy_getinfo", &curl.easy_getinfo) &&
				find(library, "curl_easy_perform", &curl.easy_perform) &&
				find(library, "curl_easy_cleanup", &curl.easy_cleanup) &&
				find(library, "curl_slist_append", &curl.slist_append) &&
				find(library, "curl_slist_free_all", &curl.slist_free_all) &&
				find(library, "curl_multi_init", &curl.multi_init) &&
				find(library, "curl_multi_setopt", &curl.multi_setopt) &&
				find(library, "curl_multi_add_handle", &curl.multi_add_handle) &&
				find(library, "curl_multi_remove_handle", &curl.multi_remove_handle) &&
				find(library, "curl_multi_perform", &curl.multi_perform) &&
				find(library, "curl_multi_poll", &curl.multi_poll) &&
				find(library, "curl_multi_wakeup", &curl.multi_wakeup) &&
				find(library, "curl_multi_info_read", &curl.multi_info_read) &&
				curl.global_init(GLOBAL_ALL) == 0
			if curl_found do return // it stays
			posix.dlclose(library)
		}
	})
	return &curl_library if curl_found else nil
}

Curl_Write :: #type proc "c" (bytes: [^]u8, size, count: c.size_t, data: rawptr) -> c.size_t // fewer than size * count: stop
Curl_Progress :: #type proc "c" (data: rawptr, download_total, downloaded, upload_total, uploaded: i64) -> c.int // not 0: stop

Curl_Request :: struct {
	url, accept, user_agent: string,
	timeout: time.Duration, // of the whole request
	pause:   time.Duration, // without any data
	data:    rawptr,
	write:   Curl_Write,
	progress: Curl_Progress, // optional: called at least once a second
}

// A handle for one GET over HTTPS, also after redirects; certificates are checked. No cookies, no cache, no credentials, and nothing about
// the user or the machine. nil when something of that cannot be had. End it with curl_request_destroy.
curl_request_create :: proc(curl: ^Curl, r: Curl_Request) -> (easy: Curl_Easy, headers: Curl_List) {
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	scratch := runtime.arena_allocator(&arena)

	WRITEDATA :: 10001
	URL :: 10002
	USERAGENT :: 10018
	LOW_SPEED_LIMIT :: 19
	LOW_SPEED_TIME :: 20
	HTTPHEADER :: 10023
	NOPROGRESS :: 43
	NETRC :: 51
	FOLLOWLOCATION :: 52
	XFERINFODATA :: 10057
	SSL_VERIFYPEER :: 64
	MAXREDIRS :: 68
	SSL_VERIFYHOST :: 81
	HTTPGET :: 80
	NOSIGNAL :: 99
	ACCEPT_ENCODING :: 10102
	TIMEOUT_MS :: 155
	CONNECTTIMEOUT_MS :: 156
	SSLVERSION :: 32
	PROTOCOLS :: 181
	REDIR_PROTOCOLS :: 182
	WRITEFUNCTION :: 20011
	XFERINFOFUNCTION :: 20219
	HTTPS :: 2
	TLS_1_2 :: 6

	easy = curl.easy_init()
	if easy == nil do return
	set :: proc(curl: ^Curl, easy: Curl_Easy, option: c.int, value: $T) -> bool {return curl.easy_setopt(easy, option, value) == 0}
	text :: proc(s: string, allocator: runtime.Allocator) -> cstring {return strings.clone_to_cstring(s, allocator)} // curl makes copies
	ok := strings.index_byte(r.url, 0) < 0
	// Without these it would not be safe
	ok = ok && set(curl, easy, PROTOCOLS, c.long(HTTPS)) && set(curl, easy, REDIR_PROTOCOLS, c.long(HTTPS))
	ok = ok && set(curl, easy, SSL_VERIFYPEER, c.long(1)) && set(curl, easy, SSL_VERIFYHOST, c.long(2)) && set(curl, easy, SSLVERSION, c.long(TLS_1_2))
	ok = ok && set(curl, easy, NETRC, c.long(0)) && set(curl, easy, NOSIGNAL, c.long(1)) && set(curl, easy, HTTPGET, c.long(1))
	ok = ok && set(curl, easy, URL, text(r.url, scratch))
	ok = ok && set(curl, easy, FOLLOWLOCATION, c.long(1)) && set(curl, easy, MAXREDIRS, c.long(16))
	ok = ok && set(curl, easy, WRITEFUNCTION, r.write) && set(curl, easy, WRITEDATA, r.data)
	set(curl, easy, USERAGENT, text(r.user_agent, scratch))
	set(curl, easy, ACCEPT_ENCODING, cstring("")) // whatever it can unpack
	set(curl, easy, TIMEOUT_MS, c.long(r.timeout / time.Millisecond))
	set(curl, easy, CONNECTTIMEOUT_MS, c.long(min(r.pause, r.timeout) / time.Millisecond))
	set(curl, easy, LOW_SPEED_LIMIT, c.long(1))
	set(curl, easy, LOW_SPEED_TIME, c.long(max(r.pause / time.Second, 1)))
	if r.progress != nil {
		set(curl, easy, XFERINFOFUNCTION, r.progress)
		set(curl, easy, XFERINFODATA, r.data)
		set(curl, easy, NOPROGRESS, c.long(0))
	}
	accept := strings.concatenate({"Accept: ", r.accept if r.accept != "" else "*/*"}, scratch)
	for header in ([?]string{accept, "Accept-Language: en"}) {
		if longer := curl.slist_append(headers, text(header, scratch)); longer != nil do headers = longer
	}
	ok = ok && set(curl, easy, HTTPHEADER, headers)
	if !ok {
		curl_request_destroy(curl, easy, headers)
		return nil, nil
	}
	return
}

// Accepts nil.
curl_request_destroy :: proc(curl: ^Curl, easy: Curl_Easy, headers: Curl_List) {
	if easy != nil do curl.easy_cleanup(easy)
	if headers != nil do curl.slist_free_all(headers)
}

// Of an answer whose head is there. `content_type` is borrowed from the handle; `size` is -1 when it is not known.
curl_response :: proc "contextless" (curl: ^Curl, easy: Curl_Easy) -> (status: int, content_type: string, size: i64) {
	context = runtime.default_context()
	RESPONSE_CODE :: 0x200002
	CONTENT_TYPE :: 0x100012
	CONTENT_LENGTH_DOWNLOAD_T :: 0x60000F
	code: c.long
	curl.easy_getinfo(easy, RESPONSE_CODE, &code)
	type: cstring
	curl.easy_getinfo(easy, CONTENT_TYPE, &type)
	size = -1
	curl.easy_getinfo(easy, CONTENT_LENGTH_DOWNLOAD_T, &size)
	return int(code), string(type), size
}
