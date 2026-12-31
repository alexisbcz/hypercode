// The HTTPS client on libcurl. One thread serves all requests and lives as long as the process.
package extensions

import "base:runtime"
import "core:c"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "hc:base"

// The reference of the system.
@(private = "file")
Curl_Transfer :: struct {
	transfer:  ^Transfer,
	easy:      base.Curl_Easy, // of the thread
	headers:   base.Curl_List,
	begun:     bool, // the head has been handed over
	cancelled: bool, // guarded by `shared.mutex`
}

@(private = "file")
shared: struct {
	mutex:     sync.Mutex,
	curl:      ^base.Curl, // nil until the thread runs
	multi:     base.Curl_Multi,
	waiting:   [dynamic]^Curl_Transfer, // on their way to the thread
	running:   [dynamic]^Curl_Transfer, // changed by the thread only
	cancelled: bool, // one of them was
}

// With `shared.mutex`.
@(private = "file")
start_thread :: proc() -> bool {
	if shared.curl != nil do return true
	curl := base.curl_load()
	if curl == nil do return false
	shared.waiting.allocator = heap()
	shared.running.allocator = heap()
	if shared.multi == nil {
		shared.multi = curl.multi_init()
		if shared.multi == nil do return false
		MAX_HOST_CONNECTIONS :: 7
		curl.multi_setopt(shared.multi, MAX_HOST_CONNECTIONS, c.long(4))
	}
	shared.curl = curl
	if thread.create_and_start(transfer_thread, self_cleanup = true, name = "https") == nil do shared.curl = nil
	return shared.curl != nil
}

@(private)
transfer_start :: proc(t: ^Transfer) {
	sync.lock(&shared.mutex)
	started := start_thread()
	if started {
		r := new_clone(Curl_Transfer{transfer = t}, heap())
		t.system = r
		append(&shared.waiting, r)
		shared.curl.multi_wakeup(shared.multi)
	}
	sync.unlock(&shared.mutex)
	if !started do transfer_finish(t, .Other)
}

@(private)
transfer_cancel :: proc(t: ^Transfer) {
	sync.guard(&shared.mutex)
	if t.system == nil do return
	(^Curl_Transfer)(t.system).cancelled = true
	shared.cancelled = true
	shared.curl.multi_wakeup(shared.multi)
}

@(private = "file")
transfer_thread :: proc() {
	base.thread_block_broken_pipe_signal() // curl leaves that to us
	curl, multi := shared.curl, shared.multi
	for {
		free_all(context.temp_allocator)
		sync.lock(&shared.mutex)
		added := make([]^Curl_Transfer, len(shared.waiting), context.temp_allocator)
		copy(added, shared.waiting[:])
		clear(&shared.waiting)
		append(&shared.running, ..added)
		stopped := make([dynamic]^Curl_Transfer, context.temp_allocator)
		if shared.cancelled do for r in shared.running do if r.cancelled do append(&stopped, r)
		shared.cancelled = false
		sync.unlock(&shared.mutex)

		for r in added {
			t := r.transfer
			r.easy, r.headers = base.curl_request_create(curl, {
				url        = t.url,
				accept     = t.accept,
				user_agent = HTTP_USER_AGENT,
				timeout    = t.timeout,
				pause      = min(t.timeout, 60 * time.Second),
				data       = r,
				write      = on_data,
			})
			if r.easy == nil || curl.multi_add_handle(multi, r.easy) != 0 do finish(r, .Other)
		}
		for r in stopped do if is_running(r) do finish(r, .Cancelled)

		running: c.int
		curl.multi_perform(multi, &running)
		for {
			left: c.int
			message := curl.multi_info_read(multi, &left)
			if message == nil do break
			DONE :: 1
			if message.kind != DONE do continue
			easy, result := message.easy, message.data.result // gone with the handle
			for r in shared.running do if r.easy == easy {
				finish(r, failure_of(r, result))
				break
			}
		}
		if curl.multi_poll(multi, nil, 0, 1000 if len(shared.running) > 0 else 60_000, nil) != 0 do time.sleep(50 * time.Millisecond)
	}
}

@(private = "file")
is_running :: proc(r: ^Curl_Transfer) -> bool {
	for other in shared.running do if other == r do return true
	return false
}

@(private = "file")
failure_of :: proc(r: ^Curl_Transfer, result: base.Curl_Code) -> Http_Failure {
	switch result {
	case 0:
		if !r.begun do begin(r) // an empty answer
		return .None
	case base.CURL_UNSUPPORTED_PROTOCOL: return .Not_Secure // a redirect away from https
	case base.CURL_OPERATION_TIMEDOUT: return .Timeout
	case base.CURL_COULDNT_RESOLVE_PROXY, base.CURL_COULDNT_RESOLVE_HOST, base.CURL_COULDNT_CONNECT, base.CURL_GOT_NOTHING, base.CURL_SEND_ERROR, base.CURL_RECV_ERROR:
		return .Offline
	}
	return .Other
}

// The thread is done with it.
@(private = "file")
finish :: proc(r: ^Curl_Transfer, failure: Http_Failure) {
	curl := shared.curl
	if r.easy != nil do curl.multi_remove_handle(shared.multi, r.easy)
	base.curl_request_destroy(curl, r.easy, r.headers)
	sync.lock(&shared.mutex)
	for other, i in shared.running do if other == r {
		unordered_remove(&shared.running, i)
		break
	}
	t := r.transfer
	t.system = nil
	sync.unlock(&shared.mutex)
	free(r, heap())
	transfer_finish(t, failure)
}

// curl follows redirects itself, so this is the head of the final answer.
@(private = "file")
begin :: proc(r: ^Curl_Transfer) -> bool {
	r.begun = true
	status, content_type, size := base.curl_response(shared.curl, r.easy)
	if end := strings.index_byte(content_type, ';'); end >= 0 do content_type = content_type[:end]
	return transfer_begin(r.transfer, status, strings.to_lower(strings.trim_space(content_type), context.temp_allocator), size)
}

@(private = "file")
on_data :: proc "c" (bytes: [^]u8, size, count: c.size_t, data: rawptr) -> c.size_t {
	context = runtime.default_context()
	r := (^Curl_Transfer)(data)
	STOP :: 0
	if size * count == 0 do return 0
	if !r.begun && !begin(r) do return STOP
	return size * count if transfer_receive(r.transfer, bytes[:size * count]) else STOP
}
