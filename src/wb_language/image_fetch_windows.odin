// Downloads a picture over HTTPS with WinHTTP: no cookies, no cache, no credentials, a limit for the size and the time. Runs on a worker
// thread.
package wb_language

import "core:time"
import "hc:base"

@(private = "file")
Fetch :: struct {
	job:   ^base.Job,
	limit: int,
	out:   [dynamic]u8,
}

// The bytes are from the heap allocator. `job` may be cancelled.
@(private)
image_fetch :: proc(url: string, limit: int, timeout: time.Duration, job: ^base.Job) -> (bytes: []u8, ok: bool) {
	f := Fetch{job = job, limit = limit}
	f.out.allocator = heap()
	request := base.Win_Http_Request {
		url     = url,
		accept  = "image/*",
		timeout = timeout,
		data    = &f,
	}
	request.go_on = proc(data: rawptr) -> bool {
		f := cast(^Fetch)data
		return f.job == nil || !base.job_is_cancelled(f.job)
	}
	request.begin = proc(data: rawptr, status: int, _: string, size: i64) -> bool {return status == 200 && size <= i64((cast(^Fetch)data).limit)}
	request.receive = proc(data: rawptr, bytes: []u8) -> bool {
		f := cast(^Fetch)data
		if len(f.out) + len(bytes) > f.limit do return false
		append(&f.out, ..bytes)
		return true
	}
	if base.win_https_get(request) != .None || len(f.out) == 0 {
		delete(f.out)
		return
	}
	return f.out[:], true
}
