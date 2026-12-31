// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/browser/debugProgress.ts (MIT).
// Long work that an adapter reports, as a notification with a button to cancel it.
package wb_debug

import "hc:base"
import "hc:dap"
import "hc:platform"
import wb "hc:workbench"

@(private)
Progress :: struct {
	d:          Handle,
	s:          Handle,
	id:         string, // owned
	title:      string, // owned
	source:     string, // owned
	reporter:   platform.Progress_Reporter,
	done:       ^base.Promise(struct{}),
	percentage: f64,
	refs:       int, // of the list and of the notification
}

@(private = "file")
release :: proc(p: ^Progress) {
	p.refs -= 1
	if p.refs > 0 do return
	wb.sh_drop(p.id)
	wb.sh_drop(p.title)
	wb.sh_drop(p.source)
	base.promise_release(p.done)
	free(p, heap())
}

@(private)
progress_start :: proc(s: ^Session, body: ^dap.Progress_Start_Event_Body) {
	d := s.d
	service := d.w.services.progress
	if service == nil || service.with_progress == nil || body.progress_id == "" do return
	progress_end(s, body.progress_id, "")
	// An adapter must not fill the window with notifications
	if len(d.progress) >= 20 do return
	p := wb.sh_new(Progress)
	p.d, p.s, p.refs = d.handle, s.handle, 2
	p.id, p.title, p.source = wb.sh_clone(body.progress_id), wb.sh_clone(one_line(body.title, 300)), wb.sh_clone(session_label(s))
	p.done = base.promise_create(struct{})
	append(&d.progress, p)
	shown := service.with_progress(service.data, {
		location = .Notification, title = p.title, source = platform.Notification_Source{id = "debug", label = p.source}, cancellable = body.cancellable.? or_else false, delay = 500,
	}, p, proc(data: rawptr, reporter: platform.Progress_Reporter) -> ^base.Promise(struct{}) {
		p := (^Progress)(data)
		p.reporter = reporter
		return base.promise_retain(p.done)
	}, proc(data: rawptr, _: Maybe(int)) {
		p := (^Progress)(data)
		if s := get_session(p.s); s != nil && s.connection != nil do dap.connection_cancel_progress(s.connection, p.id)
	})
	defer base.promise_release(shown)
	_ = wb.sh_finally(shown, p, proc(data: rawptr) {}, proc(data: rawptr) {release((^Progress)(data))})
	progress_update(s, body.progress_id, body.message, body.percentage)
}

@(private = "file")
index_of :: proc(s: ^Session, id: string) -> int {
	for p, i in s.d.progress do if p.s == s.handle && p.id == id do return i
	return -1
}

@(private)
progress_update :: proc(s: ^Session, id, message: string, percentage: Maybe(f64)) {
	i := index_of(s, id)
	if i < 0 do return
	p := s.d.progress[i]
	step := platform.Progress_Step{message = one_line(message, 300)}
	if value, ok := percentage.?; ok {
		value = clamp(value, 0, 100)
		step.increment, step.total = max(value - p.percentage, 0), 100
		p.percentage = max(value, p.percentage)
	}
	platform.progress_reporter_report(p.reporter, step)
}

@(private)
progress_end :: proc(s: ^Session, id, message: string) {
	i := index_of(s, id)
	if i < 0 do return
	if message != "" do progress_update(s, id, message, nil)
	end(s.d, i)
}

@(private = "file")
end :: proc(d: ^Debug, i: int) {
	p := d.progress[i]
	unordered_remove(&d.progress, i)
	p.reporter = {}
	base.promise_resolve(p.done, struct{}{})
	release(p)
}

@(private)
progress_end_all :: proc(s: ^Session) {
	#reverse for p, i in s.d.progress do if p.s == s.handle do end(s.d, i)
}
