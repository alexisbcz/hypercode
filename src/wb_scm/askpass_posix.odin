#+build darwin, linux
// Written for Hypercode; behaviour follows vscode/extensions/git/src/askpass.ts (MIT)
// git and ssh ask for user names, passwords and passphrases by running a program. Ours is a small script in a folder that only the
// user can read. It hands the question to the editor through one named pipe and prints the answer that comes back through another.
// An answer is only ever in memory and in the pipe: it is not stored, not logged and not an argument of a process. What should be
// remembered is up to git's credential helpers and the ssh agent.
package wb_scm

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"

@(private = "file")
SCRIPT :: `#!/bin/sh
d="$HYPERCODE_ASKPASS_DIR"
[ -n "$d" ] && [ -p "$d/question" ] || exit 1
until mkdir "$d/lock" 2>/dev/null; do [ -d "$d" ] || exit 1; sleep 0.2; done
trap 'rmdir "$d/lock" 2>/dev/null' EXIT
printf '%s\n%s\0' "${SSH_ASKPASS_PROMPT:-}" "$1" > "$d/question" || exit 1
IFS= read -r a < "$d/answer" || exit 1
case "$a" in
1*) printf '%s\n' "${a#1}" ;;
*) exit 1 ;;
esac
`

// One per git process that may ask.
@(private)
Askpass :: struct {
	flow:      ^Flow,
	directory: string,
	questions: posix.FD,
	answers:   posix.FD,
	pending:   [dynamic]u8,
}

@(private = "file")
path_c :: proc(directory, name: string, allocator: runtime.Allocator) -> cstring {
	return fmt.caprintf("%s/%s", directory, name, allocator = allocator)
}

// nil when the folder cannot be made; then git runs without a way to ask. End it with askpass_destroy.
@(private)
askpass_create :: proc(f: ^Flow) -> ^Askpass {
	base_directory := string(posix.getenv("TMPDIR"))
	if base_directory == "" do base_directory = "/tmp"
	template := strings.clone_to_cstring(fmt.tprintf("%s/hypercode-askpass-XXXXXX", strings.trim_right(base_directory, "/")), context.temp_allocator)
	made := posix.mkdtemp(cast([^]u8)template) // only for the user: 0700
	if made == nil do return nil
	a := new(Askpass, f.allocator)
	a.flow = f
	a.directory = strings.clone_from_cstring(made, f.allocator)
	a.pending.allocator = f.allocator

	script := path_c(a.directory, "askpass.sh", context.temp_allocator)
	fd := posix.open(script, {.WRONLY, .CREAT, .EXCL, .CLOEXEC}, posix.mode_t{.IRUSR, .IWUSR, .IXUSR})
	ok := fd >= 0
	if ok {
		text := SCRIPT
		ok = posix.write(fd, raw_data(text), len(text)) == len(text)
		posix.close(fd)
	}
	for name, i in ([2]string{"question", "answer"}) {
		if !ok do break
		pipe := path_c(a.directory, name, context.temp_allocator)
		ok = posix.mkfifo(pipe, {.IRUSR, .IWUSR}) == .OK
		if !ok do break
		// Both ends, so that neither side ever sees the end of the stream or waits for the other to open it
		end := posix.open(pipe, {.RDWR, .NONBLOCK, .CLOEXEC})
		ok = end >= 0
		if ok do (&a.questions if i == 0 else &a.answers)^ = end
	}
	if !ok {
		askpass_destroy(a)
		return nil
	}
	return a
}

@(private)
askpass_destroy :: proc(a: ^Askpass) {
	if a == nil do return
	drain(a.answers)
	if a.questions > 0 do posix.close(a.questions)
	if a.answers > 0 do posix.close(a.answers)
	for name in ([3]string{"askpass.sh", "question", "answer"}) do posix.unlink(path_c(a.directory, name, context.temp_allocator))
	posix.rmdir(path_c(a.directory, "lock", context.temp_allocator))
	posix.rmdir(strings.clone_to_cstring(a.directory, context.temp_allocator))
}

// The variables that make git and ssh ask us, appended to `environment`.
@(private)
askpass_environment :: proc(a: ^Askpass, environment: ^[dynamic]string) {
	if a == nil {
		// Nobody is there to answer: fail at once
		append(environment, "GIT_ASKPASS=/usr/bin/false", "SSH_ASKPASS=/usr/bin/false", "SSH_ASKPASS_REQUIRE=force")
		return
	}
	script := fmt.aprintf("%s/askpass.sh", a.directory, allocator = a.flow.allocator)
	append(
		environment,
		fmt.aprintf("GIT_ASKPASS=%s", script, allocator = a.flow.allocator),
		fmt.aprintf("SSH_ASKPASS=%s", script, allocator = a.flow.allocator),
		"SSH_ASKPASS_REQUIRE=force",
		fmt.aprintf("HYPERCODE_ASKPASS_DIR=%s", a.directory, allocator = a.flow.allocator),
	)
}

// Throws away an answer that nobody has read.
@(private = "file")
drain :: proc(fd: posix.FD) {
	if fd <= 0 do return
	buffer: [512]u8
	for posix.read(fd, &buffer[0], len(buffer)) > 0 {}
	mem.zero_explicit(&buffer[0], len(buffer))
}

// Reads what the script has written and answers a complete question.
@(private)
askpass_poll :: proc(a: ^Askpass, control: ^Process_Control) {
	buffer: [2048]u8
	for {
		n := posix.read(a.questions, &buffer[0], len(buffer))
		if n <= 0 do break
		append(&a.pending, ..buffer[:n])
	}
	end := strings.index_byte(string(a.pending[:]), 0)
	if end < 0 do return
	question := strings.clone(string(a.pending[:end]), a.flow.allocator)
	remove_range(&a.pending, 0, end + 1)
	hint, _, prompt := strings.partition(question, "\n")
	drain(a.answers)
	if process_is_cancelled(control) do return

	answer, ok := flow_ask_secret(a.flow, hint, prompt)
	defer if len(answer) > 0 {
		mem.zero_explicit(raw_data(answer), len(answer))
		delete(answer, runtime.heap_allocator())
	}
	// A line break would end the answer early
	if strings.index_any(string(answer), "\n\r\x00") >= 0 do ok = false
	if !ok {
		refusal := "0\n"
		posix.write(a.answers, raw_data(refusal), len(refusal))
		return
	}
	reply := make([]u8, len(answer) + 2, runtime.heap_allocator())
	defer {
		mem.zero_explicit(raw_data(reply), len(reply))
		delete(reply, runtime.heap_allocator())
	}
	reply[0] = '1'
	copy(reply[1:], answer)
	reply[len(reply) - 1] = '\n'
	posix.write(a.answers, raw_data(reply), c.size_t(len(reply)))
}
