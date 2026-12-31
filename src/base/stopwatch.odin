// Ported from vscode/src/vs/base/common/stopwatch.ts (MIT)
package base

import "core:time"

// Milliseconds as f64, on the monotonic clock.
Stop_Watch :: struct {
	start_time: time.Tick,
	stop_time:  time.Tick,
	is_stopped: bool,
}

stop_watch_create :: proc() -> Stop_Watch {
	return {start_time = time.tick_now()}
}

stop_watch_stop :: proc(w: ^Stop_Watch) {
	w.stop_time = time.tick_now()
	w.is_stopped = true
}

stop_watch_reset :: proc(w: ^Stop_Watch) {
	w^ = stop_watch_create()
}

stop_watch_elapsed :: proc(w: Stop_Watch) -> f64 {
	end := w.stop_time if w.is_stopped else time.tick_now()
	return time.duration_milliseconds(time.tick_diff(w.start_time, end))
}
