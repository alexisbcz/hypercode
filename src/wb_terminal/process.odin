// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/terminal/browser/terminalProcessManager.ts (MIT)
// Processes whose output this package reads itself, for tasks: the session only shows what comes in.
package wb_terminal

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:platform"
import "hc:pty"
import "hc:terminal"
import wb "hc:workbench"

@(private)
Piped_Process :: struct {
	pty: ^pty.Pty,
}

// The window and the instance as one word, so that late notices of a background thread point to no memory.
@(private = "file")
notice_pack :: proc(i: ^Instance) -> rawptr {return rawptr(uintptr(u64(i.t.w.id) << 32 | u64(u32(i.id))))}

@(private = "file")
piped_noticed :: proc(data: rawptr) {
	word := u64(uintptr(data))
	w := wb.application_get_window(int(word >> 32))
	if w == nil do return
	if i := instance_from_id(terminals_of(w), int(u32(word))); i != nil do piped_drain(i)
}

@(private)
piped_start :: proc(i: ^Instance, o: terminal.Options) -> pty.Error {
	piped_stop(i)
	p, err := pty.spawn({
		shell = o.shell, args = o.args, login = o.login, cwd = o.cwd, env = o.env, size = piped_size(i), program = "hypercode", version = o.version,
		notify_data = notice_pack(i),
		notify = proc(data: rawptr) {
			base.main_queue_post(data, piped_noticed)
		},
	}, wb.sh_heap())
	if err != .None do return err
	i.process = wb.sh_new(Piped_Process)
	i.process.pty = p
	i.shell_pid = pty.shell_pid(p)
	return .None
}

// Ends the process. No exit is reported.
@(private)
piped_stop :: proc(i: ^Instance) {
	if i.process == nil do return
	pty.destroy(i.process.pty)
	free(i.process, wb.sh_heap())
	i.process = nil
}

@(private = "file")
piped_size :: proc(i: ^Instance) -> pty.Size {
	if i.session == nil do return {cols = 80, rows = 24}
	s := i.session
	return {u16(s.cols), u16(s.rows), u16(min(s.cols * s.metrics.cell_width, 65535)), u16(min(s.rows * s.metrics.cell_height, 65535))}
}

@(private)
piped_resize :: proc(i: ^Instance) {
	if i.process != nil do pty.resize(i.process.pty, piped_size(i))
}

@(private)
piped_input :: proc(data: rawptr, bytes: []u8) {
	i := (^Instance)(data)
	if i.process != nil && !i.exited do pty.write(i.process.pty, bytes)
}

// Reads what is there, but lets the window draw in between.
@(private = "file")
piped_drain :: proc(i: ^Instance) {
	buffer := make([]u8, 64 * 1024, wb.sh_heap())
	defer delete(buffer, wb.sh_heap())
	process := i.process
	if process == nil do return
	for _ in 0 ..< 16 {
		n := pty.read(process.pty, buffer)
		if n == 0 {
			// Only now: the exit counts once all output is read, and output and exit may share one notice
			if status, ended := pty.exit_status(process.pty); ended {
				piped_stop(i)
				instance_process_ended(i, status.code, status.signal)
			}
			return
		}
		if i.session != nil do terminal.session_feed(i.session, buffer[:n])
		if hook := i.launch.hook; hook.on_output != nil do hook.on_output(hook.data, i, buffer[:n])
		// The listeners may have closed the terminal or started another process
		if i.disposed || i.process != process do return
	}
	base.main_queue_post(notice_pack(i), piped_noticed)
}

// ---------------------------------------------------------------------------------------------------------------------
// Clipboard. The session asks from inside the parser and needs the answer at once, so a question to the user comes too late for the
// request itself: a write is then done afterwards, a read works from the next request on.

@(private = "file")
is_text :: proc(mime: string) -> bool {return mime == "" || strings.has_prefix(mime, "text/plain") || mime == "UTF8_STRING" || mime == "STRING"}

@(private)
clipboard_write :: proc(data: rawptr, request: terminal.Clipboard_Request, items: []terminal.Clipboard_Item) -> terminal.Clipboard_Answer {
	i := (^Instance)(data)
	w := i.t.w
	mode := wb.sh_string(w, PREFIX + "clipboardWrite", "allow")
	if mode == "deny" || request.location != .Standard do return {}
	text := ""
	for item in items do if is_text(item.mime) do text = string(item.data)
	if text == "" do return {}
	if mode == "allow" {
		platform.clipboard_service_write_text(w.services.clipboard, text16(text))
		return {allowed = true}
	}
	Write :: struct {
		window: int,
		text:   string,
	}
	q := wb.sh_new(Write)
	q^ = {w.id, wb.sh_clone(text)}
	// The dialog must not open from inside the parser
	base.set_timeout(0, q, proc(data: rawptr) {
		write := (^Write)(data)
		window := wb.application_get_window(write.window)
		if window == nil {
			free_write(write)
			return
		}
		preview := write.text
		if len(preview) > 200 {
			end := 200
			for end > 0 && preview[end] & 0xC0 == 0x80 do end -= 1
			preview = strings.concatenate({preview[:end], "…"}, context.temp_allocator)
		}
		p := window.services.dialog.confirm(window.services.dialog.data, {
			type = .Warning, message = "Allow a program in the terminal to write to the clipboard?", detail = preview, primary_button = "Allow",
		})
		defer base.promise_release(p)
		_ = wb.sh_then(p, write, proc(data: rawptr, answer: platform.Confirmation_Result, err: base.Error) {
			asked := (^Write)(data)
			target := wb.application_get_window(asked.window)
			if err == nil && answer.confirmed && target != nil do platform.clipboard_service_write_text(target.services.clipboard, text16(asked.text))
		}, proc(data: rawptr) {free_write((^Write)(data))})
	})
	free_write :: proc(q: ^Write) {
		wb.sh_drop(q.text)
		free(q, wb.sh_heap())
	}
	return {}
}

@(private)
clipboard_read :: proc(data: rawptr, request: terminal.Clipboard_Request, mimes: []string, list: bool) -> terminal.Clipboard_Answer {
	i := (^Instance)(data)
	w := i.t.w
	if request.location != .Standard || wb.sh_string(w, PREFIX + "clipboardRead", "ask") != "ask" || !wb.workspace_is_trusted(w) do return {}
	if !i.clipboard_read {
		if i.clipboard_asked do return {}
		i.clipboard_asked = true
		base.set_timeout(0, instance_ref(i), proc(data: rawptr) {
			instance := instance_resolve((^Instance_Ref)(data))
			if instance == nil {
				free_ref(data)
				return
			}
			dialog := instance.t.w.services.dialog
			p := dialog.confirm(dialog.data, {
				type = .Warning, message = fmt.tprintf("Allow programs in the terminal \"%s\" to read the clipboard?", instance.title),
				detail = "A program asked for the contents of the clipboard, which can include passwords. The permission ends with this terminal; the program has to ask again.",
				primary_button = "Allow",
			})
			defer base.promise_release(p)
			_ = wb.sh_then(p, data, proc(data: rawptr, answer: platform.Confirmation_Result, err: base.Error) {
				if asked := instance_resolve((^Instance_Ref)(data)); asked != nil do asked.clipboard_read = err == nil && answer.confirmed
			}, free_ref)
		})
		return {}
	}
	answer := terminal.Clipboard_Answer{allowed = true}
	if list {
		types := make([]string, 1, context.allocator)
		types[0] = "text/plain"
		answer.types = types
	}
	items := make([dynamic]terminal.Clipboard_Item, context.allocator)
	for mime in mimes do if is_text(mime) {
		text := platform.clipboard_service_read_text(w.services.clipboard, "", context.temp_allocator)
		append(&items, terminal.Clipboard_Item{mime, transmute([]u8)base.utf16_to_string(text, context.allocator)})
	}
	answer.items = items[:]
	return answer
}
