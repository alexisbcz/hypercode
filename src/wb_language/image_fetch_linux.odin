// Downloads a picture over HTTPS with libcurl: no cookies, no cache, no credentials, a limit for the size and the time. Runs on a worker
// thread.
package wb_language

import "base:runtime"
import "core:c"
import "core:time"
import "hc:base"

@(private = "file")
Fetch :: struct {
	out:   [dynamic]u8,
	limit: int,
	job:   ^base.Job,
}

// The bytes are from the heap allocator. `job` may be cancelled.
@(private)
image_fetch :: proc(url: string, limit: int, timeout: time.Duration, job: ^base.Job) -> (bytes: []u8, ok: bool) {
	if len(url) == 0 do return
	curl := base.curl_load()
	if curl == nil do return
	signals := base.broken_pipe_signal_block()
	defer base.broken_pipe_signal_restore(signals)
	fetch := Fetch{limit = limit, job = job}
	fetch.out.allocator = heap()
	defer if !ok do delete(fetch.out)
	easy, headers := base.curl_request_create(curl, {
		url        = url,
		user_agent = "Hypercode",
		timeout    = timeout,
		pause      = timeout,
		data       = &fetch,
		write      = on_bytes,
		progress   = on_progress,
	})
	if easy == nil do return
	defer base.curl_request_destroy(curl, easy, headers)
	if curl.easy_perform(easy) != 0 || base.job_is_cancelled(job) do return
	status, _, _ := base.curl_response(curl, easy)
	if status != 200 || len(fetch.out) == 0 do return
	return fetch.out[:], true
}

@(private = "file")
on_bytes :: proc "c" (bytes: [^]u8, size, count: c.size_t, data: rawptr) -> c.size_t {
	context = runtime.default_context()
	f := (^Fetch)(data)
	if len(f.out) + int(size * count) > f.limit do return 0
	append(&f.out, ..bytes[:size * count])
	return size * count
}

@(private = "file")
on_progress :: proc "c" (data: rawptr, _, _, _, _: i64) -> c.int {
	context = runtime.default_context()
	return 1 if base.job_is_cancelled((^Fetch)(data).job) else 0
}
