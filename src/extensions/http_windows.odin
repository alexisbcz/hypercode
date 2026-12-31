// The HTTPS client on WinHTTP: see src/base/http_windows.odin. One thread for each download.
package extensions

import "base:intrinsics"
import "core:thread"
import "hc:base"

@(private = "file")
CANCELLED := 1 // its address in Transfer.system says that the transfer shall stop

@(private)
transfer_start :: proc(t: ^Transfer) {
	if thread.create_and_start_with_data(t, run, self_cleanup = true, name = "download") == nil do transfer_finish(t, .Other)
}

@(private)
transfer_cancel :: proc(t: ^Transfer) {
	intrinsics.atomic_store(&t.system, rawptr(&CANCELLED))
}

@(private = "file")
is_cancelled :: proc(t: ^Transfer) -> bool {return intrinsics.atomic_load(&t.system) != nil}

@(private = "file")
run :: proc(data: rawptr) {
	t := cast(^Transfer)data
	failure := base.win_https_get({
		url     = t.url,
		accept  = t.accept,
		timeout = t.timeout,
		data    = t,
		go_on   = proc(data: rawptr) -> bool {return !is_cancelled(cast(^Transfer)data)},
		begin   = proc(data: rawptr, status: int, content_type: string, size: i64) -> bool {return transfer_begin(cast(^Transfer)data, status, content_type, size)},
		receive = proc(data: rawptr, bytes: []u8) -> bool {return transfer_receive(cast(^Transfer)data, bytes)},
	})
	result := Http_Failure.None
	switch failure {
	case .None:
	case .Not_Secure: result = .Not_Secure
	case .Timeout: result = .Timeout
	case .Offline: result = .Offline
	case .Stopped: result = .Cancelled // a reason that was recorded before counts more
	case .Other: result = .Other
	}
	transfer_finish(t, result)
}
