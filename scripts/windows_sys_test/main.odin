// Self-test of the Windows side of everything without a UI: paths, dates, programs and their arguments, pipes, sockets, files, the watcher,
// saving, the recycle bin, pseudo-consoles, the shell integration, https and the extension host. Needs the network for https.
//
//   odin run scripts/windows_sys_test -collection:hc=src
//
// Prints a line for each check. Exit code: 0 = all passed, 1 = some failed, 2 = it could not start, 3 = it hung. The program also starts
// itself with an argument that begins with "--child-": those are the programs that the checks talk to.
package windows_sys_test

import "core:fmt"
import "core:net"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:thread"
import "core:time"
import "core:unicode/utf16"
import "hc:base"
import "hc:dap"
import ec "hc:editor_common"
import "hc:ext_host"
import "hc:extensions"
import "hc:lsp"
import "hc:platform"
import "hc:pty"
import "hc:terminal"
import "hc:wb_scm"
import wb "hc:workbench"

failed, passed, skipped: int
exe: string // this program
folder: string // everything is written below it
environment: []string

check :: proc(name: string, ok: bool, detail := "") {
	if ok do passed += 1
	else do failed += 1
	fmt.printfln("%s  %s%s%s", "ok  " if ok else "FAIL", name, ": " if detail != "" else "", detail)
}

skip :: proc(name, why: string) {
	skipped += 1
	fmt.printfln("skip  %s: %s", name, why)
}

join :: proc(parts: ..string) -> string {return strings.concatenate(parts, context.temp_allocator)}

// Runs the main queue until `done` says yes. false = it took too long.
wait_for :: proc(data: rawptr, done: proc(data: rawptr) -> bool, limit := 20 * time.Second) -> bool {
	start := time.tick_now()
	for !done(data) {
		if time.tick_since(start) > limit do return false
		base.main_queue_drain()
		time.sleep(5 * time.Millisecond)
	}
	return true
}

pump :: proc(d: time.Duration) {
	never := false
	wait_for(&never, proc(data: rawptr) -> bool {return (^bool)(data)^}, d)
}

main :: proc() {
	base.win_crash_report_install()
	base.win_read_arguments()
	if len(os.args) > 1 && strings.has_prefix(os.args[1], "--child-") do os.exit(child(os.args[1][len("--child-"):], os.args[2:]))
	if is_helper, code := wb_scm.askpass_run_as_helper(); is_helper do os.exit(code)

	thread.create_and_start(proc() {
		time.sleep(5 * time.Minute)
		fmt.println("FAIL  the test hangs")
		os.exit(3)
	})
	buffer: [32768]u16
	n := win.GetModuleFileNameW(nil, win.LPWSTR(raw_data(buffer[:])), len(buffer))
	exe = base.win_from_wide(buffer[:n], context.allocator)
	// The name has everything that breaks careless code
	folder = strings.clone(join(base.win_editor_path(base.win_environment("TEMP")), "/hypercode test é & 100% (", fmt.tprint(win.GetCurrentProcessId()), ")"))
	if error := base.win_create_folders(folder); error != 0 {
		fmt.eprintfln("cannot create %s: %s", folder, base.win_error_text(error))
		os.exit(2)
	}
	environment, _ = os.environ(context.allocator)
	base.main_queue_init(nil, nil)

	groups := [?]struct {
		name: string,
		run:  proc(),
	} {
		{"paths", test_paths}, {"dates and text", test_text}, {"arguments", test_arguments}, {"processes", test_processes},
		{"files", test_files}, {"watcher", test_watcher}, {"saving", test_saving}, {"sockets", test_sockets}, {"askpass", test_askpass},
		{"pseudo-console", test_pty}, {"shell integration", test_integration}, {"https", test_https}, {"extension host", test_host},
	}
	for g in groups {
		if len(os.args) > 1 && !slice.contains(os.args[1:], g.name) do continue
		fmt.printfln("-- %s", g.name)
		g.run()
		free_all(context.temp_allocator)
	}
	if error := base.win_remove_recursively(folder); error != 0 do fmt.printfln("note: %s stays: %s", folder, base.win_error_text(error))
	fmt.printfln("%d passed, %d failed, %d skipped", passed, failed, skipped)
	os.exit(1 if failed > 0 else 0)
}

// ---------------------------------------------------------------------------------------------------------------------
// The programs that the checks start

child :: proc(what: string, args: []string) -> int {
	number :: proc(args: []string) -> int {return strconv.parse_int(args[0]) or_else 0 if len(args) > 0 else 0}
	switch what {
	case "arguments":
		for a in args do os.write_string(os.stdout, join(hex(a), "\n"))
	case "copy": // stdin to stdout, until the end
		buffer: [8192]u8
		for {
			n, err := os.read(os.stdin, buffer[:])
			if n <= 0 || err != nil do break
			os.write(os.stdout, buffer[:n])
		}
	case "flood":
		line := strings.repeat("x", 99, context.temp_allocator)
		for i in 0 ..< number(args) do os.write_string(os.stdout, join(line, "\n"))
		os.write_string(os.stdout, "END-OF-FLOOD\n")
	case "exit":
		os.write_string(os.stderr, "to stderr")
		return number(args)
	case "sleep": // writes its number into a file first
		if len(args) > 0 do _ = os.write_entire_file(args[0], fmt.tprint(win.GetCurrentProcessId()))
		time.sleep(2 * time.Minute)
	case "parent": // starts another one that sleeps
		p, err := os.process_start({command = {os.args[0], "--child-sleep", args[0]}})
		if err != nil do return 1
		_, _ = os.process_wait(p)
	case "variable":
		os.write_string(os.stdout, base.win_environment(args[0]))
	}
	return 0
}

hex :: proc(text: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '=')
	for c in transmute([]u8)text do fmt.sbprintf(&b, "%02x", c)
	return strings.to_string(b)
}

process_is_alive :: proc(pid: u32) -> bool {
	handle := win.OpenProcess(win.SYNCHRONIZE, false, pid)
	if handle == nil do return false
	defer win.CloseHandle(handle)
	return !base.win_is_signalled(handle)
}

// The number that a sleeping child wrote. 0 = it did not start.
pid_in_file :: proc(path: string) -> u32 {
	start := time.tick_now()
	for time.tick_since(start) < 15 * time.Second {
		if bytes, err := os.read_entire_file(path, context.temp_allocator); err == nil && len(bytes) > 0 do return u32(strconv.parse_int(string(bytes)) or_else 0)
		base.main_queue_drain()
		time.sleep(20 * time.Millisecond)
	}
	return 0
}

ends_within :: proc(pid: u32, limit: time.Duration) -> bool {
	start := time.tick_now()
	for process_is_alive(pid) {
		if time.tick_since(start) > limit do return false
		base.main_queue_drain()
		time.sleep(20 * time.Millisecond)
	}
	return true
}

// ---------------------------------------------------------------------------------------------------------------------

test_paths :: proc() {
	t := context.temp_allocator
	same :: proc(name, got, want: string) {check(name, got == want, join(got, " / ", want) if got != want else "")}
	same("normalize", base.path_normalize("C:\\a\\..\\b/c", t), "c:/b/c")
	same("join", base.path_join("c:/a", "../x.txt", allocator = t), "c:/x.txt")
	same("dirname of a drive", base.path_dirname("c:/a"), "c:/")
	same("basename", base.path_basename("c:\\a\\b.txt"), "b.txt")
	check("absolute", base.path_is_absolute("c:/a") && base.path_is_absolute("\\\\server\\share\\a") && !base.path_is_absolute("a/b"))
	same("share", base.win_native_path("//server/share/a b"), "\\\\server\\share\\a b")
	uri := base.uri_file("C:\\a b\\c#d.txt", t)
	same("uri and back", base.uri_fs_path(uri, t), "c:/a b/c#d.txt")
	same("uri of a share", base.uri_file("\\\\server\\share\\a", t).authority, "server")
	home := base.home_folder(t)
	check("home folder", base.path_is_absolute(home) && os.is_directory(home), home)
	same("a drive alone is its root", base.win_native_path("c:"), "c:\\")
}

test_text :: proc() {
	a := base.local_time(0)
	check("local time", a.year == 1970 || a.year == 1969, fmt.tprint(a))
	now := time.now()
	b := base.local_time(time.to_unix_seconds(now))
	utc_hour, _, _ := time.clock_from_time(now)
	check("offset of the local time", (b.hour * 3600 - b.offset - utc_hour * 3600) %% 3600 == 0 && abs(b.offset) <= 14 * 3600, fmt.tprint(b))
	zone := base.time_zone_name()
	check("time zone has an IANA name", zone == "UTC" || strings.contains(zone, "/"), zone)
	check("language", base.intl_default_locale(context.temp_allocator) != "", base.intl_default_locale(context.temp_allocator))

	compare :: proc(c: base.Intl_Collator, x, y: string) -> int {
		t := context.temp_allocator
		return base.intl_collator_compare(c, base.string_to_utf16(x, t), base.string_to_utf16(y, t))
	}
	c := base.intl_collator_create({numeric = true})
	defer base.intl_collator_destroy(&c)
	check("collation: numbers", compare(c, "file9", "file10") < 0)
	check("collation: accents sort with their letter", compare(c, "é", "f") < 0 && compare(c, "e", "é") < 0)
	check("collation: equal", compare(c, "same", "same") == 0)
	check("collation: empty", compare(c, "", "a") < 0 && compare(c, "", "") == 0)

	segmenter := base.intl_segmenter_create()
	defer base.intl_segmenter_destroy(&segmenter)
	words := base.intl_segmenter_segment(segmenter, base.string_to_utf16("two words", context.temp_allocator), context.temp_allocator)
	check("word segments", len(words) == 3, fmt.tprint(len(words)))
}

// ---------------------------------------------------------------------------------------------------------------------
// Programs

// What a program wrote, with the lsp package.
Output :: struct {
	mutex:    sync.Mutex,
	out, err: [dynamic]u8,
	exits:    int,
	status:   lsp.Process_Exit,
}

run_lsp :: proc(o: ^Output, command: string, arguments: []string, env: []string = nil, directory := "") -> (^lsp.Process, lsp.Process_Error) {
	options := lsp.Process_Options {
		command           = command,
		arguments         = arguments,
		working_directory = directory,
		environment       = env if env != nil else environment,
		data              = o,
	}
	options.on_output = proc(data: rawptr, bytes: []u8) {
		o := (^Output)(data)
		sync.guard(&o.mutex)
		append(&o.out, ..bytes)
	}
	options.on_error_output = proc(data: rawptr, bytes: []u8) {
		o := (^Output)(data)
		sync.guard(&o.mutex)
		append(&o.err, ..bytes)
	}
	options.on_exit = proc(data: rawptr, status: lsp.Process_Exit) {
		o := (^Output)(data)
		sync.guard(&o.mutex)
		o.status = status
		o.exits += 1
	}
	return lsp.process_spawn(options)
}

has_ended :: proc(data: rawptr) -> bool {
	o := (^Output)(data)
	sync.guard(&o.mutex)
	return o.exits > 0
}

output_free :: proc(o: ^Output) {
	delete(o.out)
	delete(o.err)
}

HOSTILE := [?]string {
	"plain", "", " ", "a b", "a\tb", `"`, `""`, `a"b`, `"quoted"`, `\`, `\\`, `a\`, `a b\`, `a b\\`, `\"`, `a\"b c\\"`, `C:\Program Files\x\`,
	"&", "a&whoami", `"&whoami&"`, "|more", ">out.txt", "<in", "^", "^&", "%PATH%", "%", "%%", "100%", "!PATH!", "(", ")", "a;b,c=d", "'", "`$(x)`", "*", "?.txt",
	"@file", "-option", "/c", "é ü 漢字 😀", "~", "#", "{}[]",
}

test_arguments :: proc() {
	round_trip :: proc(name, program: string, first: []string, arguments: []string) {
		all := make([dynamic]string, context.temp_allocator)
		append(&all, ..first)
		append(&all, ..arguments)
		want := strings.builder_make(context.temp_allocator)
		for a in arguments do fmt.sbprintf(&want, "%s\n", hex(a))
		o: Output
		defer output_free(&o)
		p, err := run_lsp(&o, program, all[:], directory = folder)
		if err != .None {
			check(name, false, fmt.tprint(err))
			return
		}
		ended := wait_for(&o, has_ended)
		lsp.process_destroy(p)
		got, _ := strings.replace_all(string(o.out[:]), "\r", "", context.temp_allocator)
		check(name, ended && o.status.code == 0 && got == strings.to_string(want), join("got ", got, " wanted ", strings.to_string(want)) if got != strings.to_string(want) else "")
		if !ended do pump(4 * time.Second) // the callbacks use `o`
	}
	round_trip("all hostile arguments at once", exe, {"--child-arguments"}, HOSTILE[:])
	for a in HOSTILE do round_trip(fmt.tprintf("argument %q", a), exe, {"--child-arguments"}, {a})

	// The same through a batch file, where cmd.exe reads them first
	// A percent sign in the path of the batch file itself cannot be passed on
	in_percent := join(folder, "/arguments.cmd")
	_ = os.write_entire_file(in_percent, "@echo off\r\n")
	refused: Output
	_, refused_error := run_lsp(&refused, in_percent, {})
	check("batch file: a percent sign in its path is refused", refused_error != .None)
	place := join(base.win_editor_path(base.win_environment("TEMP")), "/hypercode batch é & (", fmt.tprint(win.GetCurrentProcessId()), ")")
	_ = base.win_create_folders(place)
	defer base.win_remove_recursively(place)
	batch := join(place, "/arguments & more.cmd")
	native, _ := strings.replace_all(base.win_native_path(exe), "%", "%%", context.temp_allocator)
	_ = os.write_entire_file(batch, fmt.tprintf("@echo off\r\n\"%s\" --child-arguments %%*\r\n", native))
	for a in HOSTILE do round_trip(fmt.tprintf("batch file, argument %q", a), batch, nil, {a})
	o: Output
	_, err := run_lsp(&o, batch, {"a\r\nwhoami"})
	check("batch file: a line break is refused", err != .None)
	_, err = run_lsp(&o, "cmd.exe", {"/c", "exit"})
	check("a program without a path is refused", err != .None)
	check("nothing was written by a redirection", !base.win_exists(join(folder, "/out.txt")))

	// The current folder is never searched
	planted := join(folder, "/hypercode_planted.exe")
	_ = os.write_entire_file(planted, "MZ")
	old, _ := os.get_working_directory(context.temp_allocator)
	_ = os.set_working_directory(folder)
	path := base.win_environment("PATH")
	check("a program in the current folder is not found", base.win_find_program("hypercode_planted", path) == "" && base.win_find_program("hypercode_planted", join(".;", path)) == "")
	_ = os.set_working_directory(old)
	check("a program in PATH is found", base.win_find_program("cmd", path) != "", base.win_find_program("cmd", path))
}

test_processes :: proc() {
	{ // much input and output at the same time
		o: Output
		defer output_free(&o)
		p, err := run_lsp(&o, exe, {"--child-copy"})
		check("start", err == .None, fmt.tprint(err))
		if err == .None {
			big := make([]u8, 5_000_000, context.temp_allocator)
			for &b, i in big do b = u8(i * 31 >> 3)
			check("write", lsp.process_write(p, big))
			lsp.process_close_input(p)
			ended := wait_for(&o, has_ended, 60 * time.Second)
			check("5 MB through stdin and stdout", ended && slice.equal(o.out[:], big), fmt.tprintf("%d bytes", len(o.out)))
			lsp.process_destroy(p)
		}
	}
	{
		o: Output
		defer output_free(&o)
		p, err := run_lsp(&o, exe, {"--child-exit", "7"})
		check("exit code and stderr", err == .None && wait_for(&o, has_ended) && o.status.code == 7 && string(o.err[:]) == "to stderr", fmt.tprint(o.status))
		pump(300 * time.Millisecond)
		check("one exit is told once", o.exits == 1)
		if p != nil do check("nothing can be written after the end", !lsp.process_write(p, transmute([]u8)string("x")))
		lsp.process_destroy(p)
	}
	{ // a program that starts another one: both end
		o: Output
		defer output_free(&o)
		file := join(folder, "/child pid")
		p, err := run_lsp(&o, exe, {"--child-parent", file})
		pid := pid_in_file(file) if err == .None else 0
		check("a grandchild runs", pid != 0 && process_is_alive(pid))
		lsp.process_destroy(p)
		check("it ends with the program", pid != 0 && ends_within(pid, 10 * time.Second) && wait_for(&o, has_ended))
	}
	{
		o: Output
		defer output_free(&o)
		env := lsp.build_environment({{"path", "changed"}, {"HC_TEST", "é=1"}}, context.temp_allocator)
		check("names of variables have no case", lsp.environment_get(env, "PATH") == "changed")
		p, err := run_lsp(&o, exe, {"--child-variable", "HC_TEST"}, env)
		check("environment", err == .None && wait_for(&o, has_ended) && string(o.out[:]) == "é=1", string(o.out[:]))
		lsp.process_destroy(p)
	}
	o: Output
	_, err := run_lsp(&o, join(folder, "/missing.exe"), nil)
	check("a missing program", err == .Not_Found, fmt.tprint(err))
	_, err = run_lsp(&o, exe, nil, directory = join(folder, "/missing"))
	check("a missing folder", err == .Working_Directory, fmt.tprint(err))
}

// ---------------------------------------------------------------------------------------------------------------------
// Files

test_files :: proc() {
	context.allocator = context.temp_allocator
	p := platform.disk_file_system_provider_create()
	defer platform.disk_file_system_provider_destroy(p)
	root := join(folder, "/files")
	at :: proc(parts: ..string) -> base.Uri {return base.uri_file(strings.concatenate(parts, context.temp_allocator), context.temp_allocator)}
	check("mkdir", p.mkdir(p.data, at(root)) == nil)
	text := transmute([]u8)string("one\r\ntwo\n")
	check("write", p.write_file(p.data, at(root, "/a.txt"), text, {create = true, overwrite = true}) == nil)
	got, err := p.read_file(p.data, at(root, "/A.TXT"), false, nil)
	check("read, with another case; line ends stay", err == nil && slice.equal(got, text))
	on_disk := base.win_path_as_on_disk(join(strings.to_upper(root, context.temp_allocator), "/A.TXT/None"))
	check("a path as on the disk", strings.has_suffix(on_disk, "/files/a.txt/None"), on_disk)
	check("atomic write", p.write_file(p.data, at(root, "/a.txt"), text[:3], {create = true, overwrite = true, atomic_postfix = ".tmp"}) == nil)
	got, err = p.read_file(p.data, at(root, "/a.txt"), false, nil)
	check("read after it", err == nil && string(got) == "one")
	stat, stat_error := p.stat(p.data, at(root, "/a.txt"))
	check("stat", stat_error == nil && stat.size == 3 && stat.mtime > 0, fmt.tprint(stat))
	_, stat_error = p.stat(p.data, at(root, "/missing"))
	check("stat of nothing", stat_error != nil)
	entries, read_error := p.readdir(p.data, at(root), nil)
	check("readdir", read_error == nil && len(entries) == 1 && entries[0].name == "a.txt", fmt.tprint(entries))
	check("rename to another case", p.rename(p.data, at(root, "/a.txt"), at(root, "/A2.txt"), false) == nil && p.rename(p.data, at(root, "/A2.txt"), at(root, "/a2.TXT"), false) == nil)
	entries, _ = p.readdir(p.data, at(root), nil)
	check("the case is there", len(entries) == 1 && entries[0].name == "a2.TXT", fmt.tprint(entries))
	check("copy a folder", p.copy(p.data, at(root), at(folder, "/files copy"), false) == nil && base.win_exists(join(folder, "/files copy/a2.TXT")))

	// More than 260 characters
	deep := root
	for _ in 0 ..< 8 do deep = join(deep, "/", strings.repeat("long", 12, context.temp_allocator))
	check("a long folder", base.win_create_folders(deep) == 0, fmt.tprint(len(deep)))
	check("write and read there", p.write_file(p.data, at(deep, "/x"), text, {create = true}) == nil && base.win_exists(join(deep, "/x")))

	// Links: a junction works without rights
	junction := join(root, "/junction")
	made := base.win_create_link(junction, join(folder, "/files copy"), true)
	if made == 0 {
		target, _, link_error := base.win_read_link(junction)
		check("read a link", link_error == 0 && strings.contains(target, "files copy"), target)
		real, real_ok := base.real_path(join(junction, "/a2.TXT"))
		check("real path", real_ok && strings.has_suffix(real, "/files copy/a2.TXT"), real)
		check("a removed link leaves its target", p.delete(p.data, at(junction), {recursive = true}) == nil && !base.win_exists(junction) && base.win_exists(join(folder, "/files copy/a2.TXT")))
	} else {
		skip("links", base.win_error_text(made)) // they need the developer mode
	}
	check("delete a folder", p.delete(p.data, at(root), {recursive = true}) == nil && !base.win_exists(root))

	trashed := join(folder, "/for the bin.txt")
	_ = os.write_entire_file(trashed, "bin")
	trash_error := p.delete(p.data, at(trashed), {use_trash = true})
	check("recycle bin", trash_error == nil && !base.win_exists(trashed), fmt.tprint(trash_error))

	private := join(folder, "/private")
	check("a private folder", base.win_private_folder(private) == 0 && os.write_entire_file(join(private, "/x"), "x") == nil)
}

Seen :: struct {
	changes: [dynamic]string, // "Added c:/..."
	errors:  int,
}

test_watcher :: proc() {
	p := platform.disk_file_system_provider_create()
	root := join(folder, "/watched")
	_ = base.win_create_folders(join(root, "/sub"))
	seen: Seen
	changes := base.subscribe(&p.on_did_change_file, &seen, proc(data: rawptr, changes: []platform.File_Change) {
		s := (^Seen)(data)
		for c in changes do append(&s.changes, fmt.aprintf("%v %s", c.type, base.uri_fs_path(c.resource, context.temp_allocator)))
	})
	errors := base.subscribe(&p.on_did_watch_error, &seen, proc(data: rawptr, message: string) {
		(^Seen)(data).errors += 1
		fmt.printfln("note: watcher: %s", message)
	})
	watch := p.watch(p.data, base.uri_file(root, context.temp_allocator), {recursive = true, excludes = {"**/ignored/**"}})
	defer {
		base.dispose(&watch)
		base.dispose(&changes)
		base.dispose(&errors)
		platform.disk_file_system_provider_destroy(p)
	}
	pump(1500 * time.Millisecond) // it starts a little later

	expect :: proc(seen: ^Seen, name, type, suffix: string) {
		Wanted :: struct {
			seen:         ^Seen,
			type, suffix: string,
		}
		w := Wanted{seen, type, suffix}
		ok := wait_for(&w, proc(data: rawptr) -> bool {
			w := (^Wanted)(data)
			for c in w.seen.changes do if strings.has_prefix(c, w.type) && strings.has_suffix(c, w.suffix) do return true
			return false
		}, 10 * time.Second)
		check(name, ok, fmt.tprint(seen.changes[:]) if !ok else "")
		pump(200 * time.Millisecond)
		clear(&seen.changes)
	}
	_ = os.write_entire_file(join(root, "/sub/new é.txt"), "1")
	expect(&seen, "a new file", "Added", "/sub/new é.txt")
	_ = os.write_entire_file(join(root, "/sub/new é.txt"), "12")
	expect(&seen, "a changed file", "Updated", "/sub/new é.txt")
	_ = base.win_move(join(root, "/sub/new é.txt"), join(root, "/sub/other.txt"), false)
	expect(&seen, "a renamed file", "Added", "/sub/other.txt")
	_ = os.remove(join(root, "/sub/other.txt"))
	expect(&seen, "a deleted file", "Deleted", "/sub/other.txt")
	_ = base.win_create_folders(join(root, "/ignored"))
	pump(500 * time.Millisecond)
	clear(&seen.changes)
	_ = os.write_entire_file(join(root, "/ignored/x"), "1")
	pump(time.Second)
	ignored := true
	for c in seen.changes do if strings.has_suffix(c, "/ignored/x") do ignored = false
	check("an excluded folder is silent", ignored)

	// Many changes while nobody reads: all of them, or an error that says that some are missing
	clear(&seen.changes)
	seen.errors = 0
	_ = base.win_create_folders(join(root, "/many"))
	for i in 0 ..< 3000 do _ = os.write_entire_file(fmt.tprintf("%s/many/%s %d", root, "a long name so that the buffer of the system fills up", i), "x")
	All :: struct {
		seen: ^Seen,
	}
	all := All{&seen}
	complete := wait_for(&all, proc(data: rawptr) -> bool {
		s := (^All)(data).seen
		n := 0
		for c in s.changes do if strings.contains(c, "/many/a long") do n += 1
		return n >= 3000 || s.errors > 0
	}, 30 * time.Second)
	check("3000 files are told, or an overflow", complete, fmt.tprintf("%d changes, %d errors", len(seen.changes), seen.errors))
}

// ---------------------------------------------------------------------------------------------------------------------
// Saving from the editor

Saved :: struct {
	done:  bool,
	kind:  wb.Text_File_Error_Kind,
	stamp: wb.File_Stamp,
}

save :: proc(path, text: string, expected: wb.File_Stamp, unlock := false) -> Saved {
	One :: struct {
		text: string16,
		done: bool,
	}
	one := new_clone(One{text = base.string_to_utf16(text)})
	kept := new_clone(One{text = one.text})
	read :: proc(data: rawptr) -> (string16, bool) {
		o := (^One)(data)
		if o.done do return "", false
		o.done = true
		return o.text, true
	}
	saved: Saved
	request := wb.Text_File_Write {
		path     = path,
		snapshot = {
			data = one,
		},
		expected = expected,
		unlock   = unlock,
		data     = &saved,
		// Used when the file can only be written in place
		recovery_path = join(folder, "/recovery/", base.path_basename(path)),
		recovery = {data = kept},
	}
	request.snapshot.read, request.recovery.read = read, read
	request.done = proc(data: rawptr, w: ^wb.Text_File_Write) {
		s := (^Saved)(data)
		s.done, s.kind, s.stamp = true, w.error.kind, w.stamp
		if w.error.kind != .None do fmt.printfln("note: saving: %s", w.error.message)
	}
	wb.text_file_write(request)
	wait_for(&saved, proc(data: rawptr) -> bool {return (^Saved)(data).done})
	return saved
}

content_is :: proc(path, text: string) -> bool {
	bytes, err := os.read_entire_file(path, context.temp_allocator)
	return err == nil && string(bytes) == text
}

test_saving :: proc() {
	place := join(folder, "/saving")
	_ = base.win_create_folders(place)
	path := join(place, "/text.txt")
	first := save(path, "one\r\n", {})
	check("a new file", first.done && first.kind == .None && content_is(path, "one\r\n"), fmt.tprint(first.kind))

	HIDDEN :: 0x2
	win.SetFileAttributesW(base.win_path(path), HIDDEN)
	reference := save(path, "two", first.stamp)
	check("replaced", reference.kind == .None && content_is(path, "two"), fmt.tprint(reference.kind))
	check("the attributes stay", win.GetFileAttributesW(base.win_path(path)) & HIDDEN != 0)
	win.SetFileAttributesW(base.win_path(path), win.FILE_ATTRIBUTE_NORMAL)

	icacls := join(base.win_system_folder(), "/icacls.exe")
	list_of :: proc(icacls, path: string) -> string {
		o: Output
		defer output_free(&o)
		p, err := run_lsp(&o, icacls, {base.win_native_path(path)})
		if err != .None do return ""
		wait_for(&o, has_ended)
		lsp.process_destroy(p)
		return strings.clone(string(o.out[:]), context.temp_allocator)
	}
	{
		o: Output
		defer output_free(&o)
		p, err := run_lsp(&o, icacls, {base.win_native_path(path), "/grant", "*S-1-5-32-546:(R)"}) // the guests
		if err == .None do wait_for(&o, has_ended)
		lsp.process_destroy(p)
	}
	before := list_of(icacls, path)
	stamp := save(path, "three", {}, false)
	check("a file that nobody expected is not overwritten", stamp.kind == .Modified_Since && content_is(path, "two"), fmt.tprint(stamp.kind))
	_ = os.write_entire_file(path, "changed outside")
	stale := save(path, "four", reference.stamp)
	check("a file that changed outside is not overwritten", stale.kind == .Modified_Since && content_is(path, "changed outside"), fmt.tprint(stale.kind))
	after := list_of(icacls, path)
	check("the test can read access lists", before != "" && before == after)

	second := join(place, "/second.txt")
	made := save(second, "1", {})
	{
		o: Output
		defer output_free(&o)
		p, err := run_lsp(&o, icacls, {base.win_native_path(second), "/grant", "*S-1-5-32-546:(R)"})
		if err == .None do wait_for(&o, has_ended)
		lsp.process_destroy(p)
	}
	before = list_of(icacls, second)
	again := save(second, "2", made.stamp)
	if again.kind == .Modified_Since do skip("the access list stays", "the new list counts as a change")
	else do check("the access list stays", again.kind == .None && content_is(second, "2") && list_of(icacls, second) == before)

	third := join(place, "/open.txt")
	made = save(third, "1", {})
	open := win.CreateFileW(base.win_path(third), win.GENERIC_READ, win.FILE_SHARE_READ | win.FILE_SHARE_WRITE, nil, win.OPEN_EXISTING, 0, nil)
	again = save(third, "22", made.stamp)
	check("a file that another program has open", open != win.INVALID_HANDLE_VALUE && again.kind == .None && content_is(third, "22"), fmt.tprint(again.kind))
	win.CloseHandle(open)

	win.SetFileAttributesW(base.win_path(third), win.FILE_ATTRIBUTE_READONLY)
	locked := save(third, "333", again.stamp)
	check("a read-only file", locked.kind == .Write_Locked, fmt.tprint(locked.kind))
	locked = save(third, "333", again.stamp, true)
	check("a read-only file, unlocked", locked.kind == .None && content_is(third, "333"), fmt.tprint(locked.kind))

	entries, _ := base.win_read_folder(place)
	check("nothing is left over", len(entries) == 3, fmt.tprint(entries))
}

// ---------------------------------------------------------------------------------------------------------------------
// Sockets and pipes: servers that send everything back

Conversation :: struct {
	connected, closed: bool,
	failed:            bool, // no connection
	answer:            string,
}

talk :: proc(name: string, endpoint: dap.Endpoint, limit: f64 = 5000) {
	c: Conversation
	t, err := dap.transport_start({endpoint = endpoint, connect_time_ms = limit}, &c, proc(data: rawptr, event: dap.Transport_Event) {
		c := (^Conversation)(data)
		#partial switch e in event {
		case dap.Transport_Connected: c.connected = true
		case dap.Transport_Closed: c.closed, c.failed = true, e.connect_failed
		case ^dap.Message: c.answer = "message"
		case dap.Protocol_Problem: c.answer = "problem"
		}
		dap.transport_event_destroy(event)
	})
	if err != .None {
		check(name, false, fmt.tprint(err))
		return
	}
	dap.transport_send(t, `{"seq":1,"type":"event","event":"x"}`)
	ok := wait_for(&c, proc(data: rawptr) -> bool {
		c := (^Conversation)(data)
		return c.answer != "" || c.closed
	})
	if name == "" do check("nobody listens", ok && c.failed)
	else do check(name, ok && c.connected && c.answer == "message", fmt.tprint(c))
	dap.transport_destroy(t)
	pump(200 * time.Millisecond)
}

test_sockets :: proc() {
	listener, err := net.listen_tcp({net.IP4_Loopback, 0})
	if err != nil {
		check("a server for the test", false, fmt.tprint(err))
		return
	}
	bound, _ := net.bound_endpoint(listener)
	thread.create_and_start_with_poly_data(listener, proc(listener: net.TCP_Socket) {
		socket, _, err := net.accept_tcp(listener)
		if err != nil do return
		defer net.close(socket)
		buffer: [4096]u8
		for {
			n, read_error := net.recv_tcp(socket, buffer[:])
			if n <= 0 || read_error != nil do return
			net.send_tcp(socket, buffer[:n])
		}
	})
	talk("TCP", dap.Tcp_Endpoint{"127.0.0.1", bound.port})

	@(static) pipe: win.HANDLE
	name := base.win_pipe_name(context.allocator)
	pipe_error: base.Win_Error
	pipe, pipe_error = base.win_pipe_create(name, true, true)
	check("a private pipe", pipe_error == 0, base.win_error_text(pipe_error) if pipe_error != 0 else "")
	if pipe_error == 0 {
		_, second_error := base.win_pipe_create(name, true, true)
		check("nobody else can take its name", second_error != 0)
		thread.create_and_start(proc() {
			reader: base.Win_Reader
			writer: base.Win_Writer
			if !base.win_reader_init(&reader, pipe, shared = true) || !base.win_writer_init(&writer, pipe, shared = true) do return
			defer base.win_reader_destroy(&reader)
			defer base.win_writer_destroy(&writer)
			connected := win.OVERLAPPED{hEvent = win.CreateEventW(nil, true, false, nil)}
			n: u32
			if !win.ConnectNamedPipe(pipe, &connected) && win.GetLastError() == win.ERROR_IO_PENDING do win.GetOverlappedResult(pipe, &connected, &n, true)
			win.CloseHandle(connected.hEvent)
			start := time.tick_now()
			for time.tick_since(start) < 10 * time.Second {
				if !base.win_reader_begin(&reader) do break
				bytes, open := base.win_reader_finish(&reader)
				for len(bytes) > 0 && open {
					taken, still := base.win_writer_begin(&writer, bytes)
					bytes, open = bytes[taken:], still
					if open do open = base.win_writer_finish(&writer)
				}
				time.sleep(5 * time.Millisecond)
			}
		})
		talk("a named pipe", dap.Unix_Endpoint{name})
	}
	talk("", dap.Tcp_Endpoint{"127.0.0.1", 1}, 700)
}

// This program is the one that git starts for a password. The server here plays the editor.
test_askpass :: proc() {
	@(static) pipe: win.HANDLE
	@(static) question: [512]u8
	@(static) length: u32
	name := strings.concatenate({base.PIPE_PREFIX, "hypercode-test-", fmt.tprint(win.GetCurrentProcessId())})
	pipe = win.CreateNamedPipeW(base.win_path(name), win.PIPE_ACCESS_DUPLEX, win.PIPE_TYPE_BYTE | win.PIPE_WAIT, 1, 4096, 4096, 0, nil)
	if pipe == win.INVALID_HANDLE_VALUE {
		check("askpass: a pipe", false, base.win_error_text(win.GetLastError()))
		return
	}
	server := thread.create_and_start(proc() {
		win.ConnectNamedPipe(pipe, nil)
		win.ReadFile(pipe, &question[0], len(question), &length, nil)
		answer := "1secret é\n"
		_ = base.win_write_all(pipe, transmute([]u8)answer)
		win.FlushFileBuffers(pipe)
	})
	env := lsp.build_environment({{"HYPERCODE_ASKPASS_PIPE", name}, {"SSH_ASKPASS_PROMPT", nil}}, context.temp_allocator)
	o: Output
	defer output_free(&o)
	p, err := run_lsp(&o, exe, {"Password for 'https://x':"}, env)
	ended := err == .None && wait_for(&o, has_ended)
	check("askpass: the answer reaches git", ended && o.status.code == 0 && string(o.out[:]) == "secret é\n", fmt.tprintf("%v %q", o.status, string(o.out[:])))
	check("askpass: the question reaches the editor", strings.contains(string(question[:length]), "Password for 'https://x':"), string(question[:length]))
	lsp.process_destroy(p)
	if ended do thread.join(server)

	env = lsp.build_environment({{"HYPERCODE_ASKPASS_PIPE", `\\server\pipe\hypercode-x`}}, context.temp_allocator)
	other: Output
	defer output_free(&other)
	p, err = run_lsp(&other, exe, {"Password:"}, env)
	check("askpass: a pipe of another computer is refused", err == .None && wait_for(&other, has_ended) && other.status.code == 1, fmt.tprint(other.status))
	lsp.process_destroy(p)
}

// ---------------------------------------------------------------------------------------------------------------------
// Pseudo-consoles

Screen :: struct {
	p:      ^pty.Pty,
	text:   [dynamic]u8,
	wanted: string,
}

screen_has :: proc(data: rawptr) -> bool {
	s := (^Screen)(data)
	buffer: [65536]u8
	for {
		n := pty.read(s.p, buffer[:])
		if n == 0 do break
		append(&s.text, ..buffer[:n])
	}
	return s.wanted != "" && strings.contains(string(s.text[:]), s.wanted)
}

screen_ended :: proc(data: rawptr) -> bool {
	s := (^Screen)(data)
	screen_has(s)
	_, ended := pty.exit_status(s.p)
	return ended
}

tail :: proc(s: ^Screen) -> string {return fmt.tprintf("%q", string(s.text[max(0, len(s.text) - 400):]))}

open_screen :: proc(s: ^Screen, name, shell: string, args: ..string) -> bool {
	err: pty.Error
	s.p, err = pty.spawn({shell = shell, args = args, cwd = folder, size = {cols = 120, rows = 30}, program = "hypercode"})
	check(name, err == .None, fmt.tprint(err) if err != .None else "")
	return err == .None
}

test_pty :: proc() {
	{ // cmd, by hand
		s: Screen
		if open_screen(&s, "cmd starts", "cmd.exe", "/d") {
			pty.write(s.p, transmute([]u8)string("echo ok-%OS%-%TERM_PROGRAM%\r"))
			s.wanted = "ok-Windows_NT-hypercode"
			check("cmd answers", wait_for(&s, screen_has), tail(&s))
			check("resize", pty.resize(s.p, {cols = 90, rows = 20}))
			pty.write(s.p, transmute([]u8)string("mode con\r"))
			s.wanted = "90"
			check("the program sees the new size", wait_for(&s, screen_has), tail(&s))
			pty.write(s.p, transmute([]u8)string("exit 5\r"))
			ended := wait_for(&s, screen_ended)
			status, _ := pty.exit_status(s.p)
			check("cmd ends with its code", ended && status.code == 5, fmt.tprint(status))
			check("nothing can be written after the end", !pty.write(s.p, transmute([]u8)string("x")))
			pty.destroy(s.p)
		}
	}
	{
		s: Screen
		if open_screen(&s, "PowerShell starts", "powershell.exe", "-NoLogo", "-NoProfile") {
			pty.write(s.p, transmute([]u8)string("'sum ' + (20 + 22) + ' é'\r"))
			s.wanted = "sum 42 é"
			check("PowerShell answers", wait_for(&s, screen_has, 60 * time.Second), tail(&s))
			pty.write(s.p, transmute([]u8)string("Start-Sleep 100\r"))
			pump(time.Second)
			check("Ctrl+C is sent", pty.signal(s.p, .Interrupt))
			pump(2 * time.Second) // PowerShell throws away what is typed until it is back
			clear(&s.text)
			pty.write(s.p, transmute([]u8)string("'after ' + (1 + 1)\r"))
			s.wanted = "after 2"
			check("Ctrl+C interrupts", wait_for(&s, screen_has), tail(&s))
			pty.destroy(s.p)
		}
	}
	{
		s: Screen
		if open_screen(&s, "a program with much output", exe, "--child-flood", "50000") {
			s.wanted = "END-OF-FLOOD"
			check("the last line arrives", wait_for(&s, screen_has, 60 * time.Second), fmt.tprintf("%d bytes", len(s.text)))
			check("then it ends", wait_for(&s, screen_ended))
			pty.destroy(s.p)
		}
	}
	{ // nobody reads: the program waits, and the memory does not grow without end
		s: Screen
		if open_screen(&s, "output that nobody reads", exe, "--child-flood", "200000") {
			time.sleep(2 * time.Second)
			check("it is limited", pty.unread_length(s.p) <= 2 * pty.HIGH_WATER, fmt.tprint(pty.unread_length(s.p)))
			pty.destroy(s.p)
		}
	}
	{
		s: Screen
		if open_screen(&s, "a program that ends at once", exe, "--child-exit", "3") {
			s.wanted = "to stderr"
			ended := wait_for(&s, screen_ended)
			status, _ := pty.exit_status(s.p)
			check("its code and its text", ended && status.code == 3 && strings.contains(string(s.text[:]), "to stderr"), fmt.tprint(status, tail(&s)))
			pty.destroy(s.p)
		}
	}
	{ // closing the terminal ends what runs in it
		s: Screen
		file := join(folder, "/pty pid")
		if open_screen(&s, "a program that starts another one", exe, "--child-parent", file) {
			pid := pid_in_file(file)
			check("both run", pid != 0 && process_is_alive(pid))
			check("the terminal is busy", pty.is_busy(s.p))
			pty.destroy(s.p)
			check("closing ends both", pid != 0 && ends_within(pid, 12 * time.Second))
		}
	}
	_, err := pty.spawn({shell = "hypercode-no-such-shell", cwd = folder})
	check("a missing shell", err == .Shell_Not_Found, fmt.tprint(err))
	_, err = pty.spawn({shell = "cmd.exe", cwd = join(folder, "/missing")})
	check("a missing folder", err == .Working_Directory, fmt.tprint(err))
}

// One may have short names such as RUNNER~1.
same_folder :: proc(a, b: string) -> bool {
	first, first_error := base.win_real_path(a)
	second, second_error := base.win_real_path(b)
	return first_error == 0 && second_error == 0 && strings.equal_fold(first, second)
}

test_integration :: proc() {
	for shell in ([?]string{"powershell.exe", "pwsh.exe"}) {
		if base.win_find_program(shell, base.win_environment("PATH")) == "" {
			skip(shell, "not installed")
			continue
		}
		s, err := terminal.session_create({shell = shell, cwd = folder, version = "1.0.0"})
		if err != nil {
			check(shell, false, fmt.tprint(err))
			continue
		}
		check(join(shell, ": gets the script"), s.integration_failure == .None, fmt.tprint(s.integration_failure))
		check(join(shell, ": reports its folder"), wait_for(s, proc(data: rawptr) -> bool {return (^terminal.Session)(data).cwd.cwd != ""}, 60 * time.Second), fmt.tprint(s.integration_status))
		check(join(shell, ": the folder is right and trusted"), same_folder(s.cwd.cwd, folder) && s.cwd.is_trusted, fmt.tprint(s.cwd.cwd, s.cwd.is_trusted))
		terminal.session_send_text(s, "cmd /c exit 3", true)
		found := wait_for(s, proc(data: rawptr) -> bool {
			for c in terminal.commands_list((^terminal.Session)(data)) do if c.exit_code != nil && c.exit_code.? != 0 do return true // the script tells only whether it failed
			return false
		})
		check(join(shell, ": a command and its exit code"), found)
		terminal.session_destroy(s)
	}
}

// ---------------------------------------------------------------------------------------------------------------------

test_https :: proc() {
	fetch :: proc(url: string, max_size := 0) -> (failure: extensions.Http_Failure, status, size: int) {
		response: ^extensions.Http_Response
		response, failure = extensions.http_fetch_wait({url = url, max_size = max_size, timeout = 20 * time.Second})
		if response != nil {
			status, size = response.status, len(response.body)
			extensions.http_response_destroy(response)
		}
		return
	}
	failure, status, size := fetch("https://example.com/")
	online := failure == .None
	if !online {
		check("https", false, fmt.tprint(failure))
		return
	}
	check("https", status == 200 && size > 100, fmt.tprint(status, size))
	failure, _, _ = fetch("http://example.com/")
	check("http is refused", failure == .Not_Secure, fmt.tprint(failure))
	failure, _, _ = fetch("https://example.com/", 100)
	check("a limit for the size", failure == .Too_Large, fmt.tprint(failure))
	failure, _, _ = fetch("https://no-such-name.invalid/")
	check("a name that does not exist", failure != .None, fmt.tprint(failure))
	for host in ([?]string{"expired", "wrong.host", "self-signed", "untrusted-root"}) {
		failure, status, _ = fetch(join("https://", host, ".badssl.com/"))
		if failure == .Timeout || failure == .Offline {
			skip(join("bad certificate: ", host), "the server does not answer")
			continue
		}
		check(join("bad certificate: ", host), failure != .None && status == 0, fmt.tprint(failure, status))
	}
}

test_host :: proc() {
	if base.win_find_program("node", base.win_environment("PATH")) == "" {
		skip("extension host", "Node is not installed")
		return
	}
	options := ext_host.Host_Options {
		environment       = environment,
		script_folder     = join(folder, "/host"),
		logs_folder       = join(folder, "/logs"),
		global_storage    = join(folder, "/global"),
		workspace_storage = join(folder, "/workspace"),
		app_name          = "Hypercode",
	}
	options.on_log = proc(data: rawptr, level: ext_host.Log_Level, text: string) {
		if level >= .Warning do fmt.printfln("note: host: %s", text)
	}
	for f in ([?]string{options.script_folder, options.logs_folder, options.global_storage, options.workspace_storage}) do _ = base.win_create_folders(f)
	h := ext_host.host_create(options, true)
	ext_host.host_start(h)
	wait_for(h, proc(data: rawptr) -> bool {
		h := (^ext_host.Host)(data)
		return h.state == .Running || h.state == .Failed
	}, 70 * time.Second)
	check("Node connects through its pipe and answers", h.state == .Running, h.failure_text)
	pid := u32(ext_host.host_process_id(h))
	stopped := ext_host.host_stop(h)
	base.promise_release(stopped)
	check("it ends", pid != 0 && ends_within(pid, 15 * time.Second))
	ext_host.host_destroy(h)
	pump(200 * time.Millisecond)
}
