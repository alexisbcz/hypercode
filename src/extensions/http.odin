// A small HTTPS client: the whole answer in memory, with a limit for its size. No cookies, no cache, no credentials, and nothing about the
// user or the machine in the request. The part of the system is in http_darwin.odin. Written for Hypercode.
package extensions

import "base:intrinsics"
import "core:strings"
import "core:sync"
import "core:time"
import "hc:base"

Http_Request :: struct {
	url:      string, // https only, also after redirects
	accept:   string, // "" = anything
	max_size: int, // of the answer, unpacked; 0 = 8 MB
	timeout:  time.Duration, // for the whole request; 0 = 30 s
}

// Owned by the promise, or by the caller of http_fetch_wait: http_response_destroy.
Http_Response :: struct {
	status:       int,
	content_type: string,
	body:         []u8,
}

HTTP_USER_AGENT :: "Hypercode"
@(private = "file")
DEFAULT_MAX_SIZE :: 8 * 1024 * 1024
@(private = "file")
DEFAULT_TIMEOUT :: 30 * time.Second

// Shared by any number of threads, so it can show the progress and end the work.
Task_State :: struct {
	cancelled: bool, // atomic
	received:  i64, // atomic: bytes of the running download
	total:     i64, // atomic: 0 = not known
	job:       ^base.Job, // optional: ends with it
}

task_cancel :: proc(s: ^Task_State) {intrinsics.atomic_store(&s.cancelled, true)}
task_is_cancelled :: proc(s: ^Task_State) -> bool {
	return s != nil && (intrinsics.atomic_load(&s.cancelled) || s.job != nil && base.job_is_cancelled(s.job))
}

Http_Failure :: enum u8 {
	None,
	Not_Secure, // no https, or a redirect to something else
	Too_Large,
	Timeout,
	Offline,
	Cancelled,
	Other,
}

// One request on its way. The caller and the system hold a reference each.
@(private)
Transfer :: struct {
	refs:         int, // atomic
	url, accept:  string, // owned
	max_size:     int,
	timeout:      time.Duration,
	start:        time.Tick,
	system:       rawptr, // of the platform file
	mutex:        sync.Mutex,
	cond:         sync.Cond,
	state:        ^Task_State, // of a caller that waits; nil after it has left
	failure:      Http_Failure,
	status:       int,
	content_type: string,
	body:         [dynamic]u8,
	finished:     bool,
	out:          ^base.Promise(^Http_Response), // a reference, main thread only; nil for a caller that waits
}

@(private = "file")
transfer_create :: proc(r: Http_Request) -> ^Transfer {
	t := new(Transfer, heap())
	t.refs = 1
	t.url, t.accept = strings.clone(r.url, heap()), strings.clone(r.accept, heap())
	t.max_size = r.max_size if r.max_size > 0 else DEFAULT_MAX_SIZE
	t.timeout = r.timeout if r.timeout > 0 else DEFAULT_TIMEOUT
	t.body.allocator = heap()
	t.start = time.tick_now()
	return t
}

@(private)
transfer_retain :: proc(t: ^Transfer) {intrinsics.atomic_add(&t.refs, 1)}

@(private)
transfer_release :: proc(t: ^Transfer) {
	if intrinsics.atomic_sub(&t.refs, 1) != 1 do return
	delete(t.url, heap())
	delete(t.accept, heap())
	delete(t.content_type, heap())
	delete(t.body)
	free(t, heap())
}

// Called by the platform file, on any thread, at most once for each transfer. The reference of the system ends here.
@(private)
transfer_finish :: proc(t: ^Transfer, failure: Http_Failure) {
	sync.lock(&t.mutex)
	if t.failure == .None do t.failure = failure // else it stopped the transfer itself, and knows better
	t.finished = true
	sync.cond_broadcast(&t.cond)
	has_promise := t.out != nil
	sync.unlock(&t.mutex)
	if !has_promise {
		transfer_release(t)
		return
	}
	base.main_queue_post(t, proc(data: rawptr) {
		t := (^Transfer)(data)
		out := t.out
		t.out = nil
		out.cancel = nil
		if t.failure == .None do base.promise_resolve(out, response_take(t))
		else if t.failure == .Cancelled do base.promise_reject(out, base.cancellation_error())
		else {
			err := base.error_create(http_failure_text(t.failure))
			base.promise_reject(out, err)
			base.error_destroy(err)
		}
		base.promise_release(out)
		transfer_release(t) // of the caller
		transfer_release(t) // of the system
	})
}

@(private = "file")
response_take :: proc(t: ^Transfer) -> ^Http_Response {
	r := new_clone(Http_Response{t.status, t.content_type, t.body[:]}, heap())
	t.content_type, t.body = "", {}
	t.body.allocator = heap()
	return r
}

http_response_destroy :: proc(r: ^Http_Response) {
	if r == nil do return
	delete(r.content_type, heap())
	delete(r.body, heap())
	free(r, heap())
}

http_failure_text :: proc(f: Http_Failure) -> string {
	switch f {
	case .None: return ""
	case .Not_Secure: return "The address is not secure (HTTPS)."
	case .Too_Large: return "The answer is too large."
	case .Timeout: return "The server took too long to answer."
	case .Offline: return "The server cannot be reached. Check the internet connection."
	case .Cancelled: return "It was cancelled."
	case .Other:
	}
	return "The connection to the server failed."
}

@(private = "file")
is_secure :: proc(url: string) -> bool {return len(url) > 8 && strings.equal_fold(url[:8], "https://")}

// Main thread. Resolves also for answers such as 404: look at `status`. base.promise_cancel ends the transfer.
http_fetch :: proc(r: Http_Request) -> ^base.Promise(^Http_Response) {
	if !is_secure(r.url) {
		err := base.error_create(http_failure_text(.Not_Secure))
		defer base.error_destroy(err)
		return base.promise_rejected(^Http_Response, err)
	}
	t := transfer_create(r)
	out := base.promise_create(^Http_Response, http_response_destroy)
	t.out = base.promise_retain(out)
	out.cancel_data = t
	out.cancel = proc(data: rawptr) {transfer_cancel((^Transfer)(data))} // `t` lives until the promise has settled
	transfer_retain(t)
	transfer_start(t)
	return out
}

// Blocks; for a thread. nil after a failure. `state` is optional.
http_fetch_wait :: proc(r: Http_Request, state: ^Task_State = nil) -> (response: ^Http_Response, failure: Http_Failure) {
	if !is_secure(r.url) do return nil, .Not_Secure
	if task_is_cancelled(state) do return nil, .Cancelled
	t := transfer_create(r)
	defer transfer_release(t)
	t.state = state
	if state != nil {
		intrinsics.atomic_store(&state.received, 0)
		intrinsics.atomic_store(&state.total, 0)
	}
	transfer_retain(t)
	transfer_start(t)
	sync.guard(&t.mutex)
	for !t.finished {
		sync.cond_wait_with_timeout(&t.cond, &t.mutex, 100 * time.Millisecond)
		if t.finished || !task_is_cancelled(state) do continue
		t.failure, t.state = .Cancelled, nil
		transfer_cancel(t)
		return nil, .Cancelled
	}
	t.state = nil
	if t.failure != .None do return nil, t.failure
	return response_take(t), .None
}

// Called by the platform file for each piece. false = stop.
@(private)
transfer_receive :: proc(t: ^Transfer, bytes: []u8) -> bool {
	sync.guard(&t.mutex)
	if t.failure != .None do return false
	if len(t.body) + len(bytes) > t.max_size {
		t.failure = .Too_Large
		return false
	}
	if time.tick_since(t.start) > t.timeout { // the system itself only looks for pauses
		t.failure = .Timeout
		return false
	}
	append(&t.body, ..bytes)
	if t.state != nil do intrinsics.atomic_store(&t.state.received, i64(len(t.body)))
	return true
}

// Called by the platform file with the head of the answer. `size` is -1 when it is not known. false = stop.
@(private)
transfer_begin :: proc(t: ^Transfer, status: int, content_type: string, size: i64) -> bool {
	sync.guard(&t.mutex)
	if t.failure != .None do return false
	t.status = status
	delete(t.content_type, heap())
	t.content_type = strings.clone(content_type, heap())
	if size > i64(t.max_size) {
		t.failure = .Too_Large
		return false
	}
	if t.state != nil do intrinsics.atomic_store(&t.state.total, max(size, 0))
	return true
}

@(private)
transfer_fail :: proc(t: ^Transfer, failure: Http_Failure) {
	sync.guard(&t.mutex)
	if t.failure == .None do t.failure = failure
}
