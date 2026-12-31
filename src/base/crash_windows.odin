// Says where the program crashed, on stderr. For the self-tests and for debug builds of the app; needs the .pdb beside the program.
package base

import "base:runtime"
import "core:fmt"
import "core:strings"
import win "core:sys/windows"

when ODIN_DEBUG && ODIN_ARCH == .amd64 {
	foreign import crash_kernel32 "system:Kernel32.lib"
	@(private = "file", default_calling_convention = "system")
	foreign crash_kernel32 {
		RtlLookupFunctionEntry :: proc(address: u64, image: ^u64, history: rawptr) -> rawptr ---
		RtlVirtualUnwind :: proc(kind: u32, image, address: u64, function: rawptr, registers: ^win.CONTEXT, handler_data: ^rawptr, frame: ^u64, pointers: rawptr) -> rawptr ---
	}

	@(private = "file") CODE_MODULE: win.HMODULE

	// Call it once, at the start.
	win_crash_report_install :: proc() {
		CODE_MODULE = win.GetModuleHandleW(nil)
		win.SetUnhandledExceptionFilter(on_exception)
	}

	// The thread that crashed may have no stack left, so another one does the work.
	@(private = "file")
	on_exception :: proc "system" (e: ^win.EXCEPTION_POINTERS) -> win.LONG {
		NEXT_FILTER, END_PROCESS :: 0, 1
		thread := win.CreateThread(nil, 1 << 20, report, e, 0, nil)
		if thread == nil do return NEXT_FILTER
		win.WaitForSingleObject(thread, 30_000)
		win.TerminateProcess(win.GetCurrentProcess(), e.ExceptionRecord.ExceptionCode)
		return END_PROCESS
	}

	@(private = "file")
	report :: proc "system" (data: rawptr) -> win.DWORD {
		context = runtime.default_context()
		e := (^win.EXCEPTION_POINTERS)(data)
		r := e.ExceptionRecord
		fmt.eprintfln("\nCRASH: exception %8x at %x", r.ExceptionCode, uintptr(r.ExceptionAddress))
		if r.ExceptionCode == 0xC0000005 && r.NumberParameters >= 2 {
			what := uintptr(r.ExceptionInformation[0])
			fmt.eprintfln("  %s address %x", "reading" if what == 0 else "writing" if what == 1 else "executing", uintptr(r.ExceptionInformation[1]))
		}
		process := win.GetCurrentProcess()
		win.SymSetOptions(win.SYMOPT_LOAD_LINES | win.SYMOPT_DEFERRED_LOADS)
		if !win.SymInitialize(process, nil, true) do fmt.eprintln("  no symbols:", win.GetLastError())
		registers := e.ContextRecord^
		fmt.eprintfln("  rax %x rbx %x rcx %x rdx %x r8 %x r9 %x rsp %x", registers.Rax, registers.Rbx, registers.Rcx, registers.Rdx, registers.R8, registers.R9, registers.Rsp)
		for i in 0 ..< 60 {
			if registers.Rip == 0 && i > 0 do break
			// A return address may already be in the next line, or in the next function
			describe(process, registers.Rip if i == 0 else registers.Rip - 1)
			image: u64
			if function := RtlLookupFunctionEntry(registers.Rip, &image, nil); function != nil {
				handler_data: rawptr
				frame: u64
				RtlVirtualUnwind(0, image, registers.Rip, function, &registers, &handler_data, &frame, nil)
			} else {
				// A function without a frame, or a jump to nowhere: the return address is on top of the stack
				value: u64
				n: uint
				if !win.ReadProcessMemory(process, rawptr(uintptr(registers.Rsp)), &value, size_of(value), &n) do break
				registers.Rip = value
				registers.Rsp += 8
			}
		}
		return 0
	}

	@(private = "file")
	describe :: proc(process: win.HANDLE, address: u64) {
		MAX_NAME :: 400
		Symbol :: struct { info: win.SYMBOL_INFOW, more: [MAX_NAME]u16 }
		s: Symbol
		s.info.SizeOfStruct, s.info.MaxNameLen = size_of(win.SYMBOL_INFOW), MAX_NAME
		offset: u64
		name := "?"
		if win.SymFromAddrW(process, address, &offset, &s.info) {
			units := ([^]u16)(&s.info.Name[0])[:min(s.info.NameLen, MAX_NAME)]
			name, _ = win.utf16_to_utf8(units, context.temp_allocator)
		}
		line := win.IMAGEHLP_LINE64{SizeOfStruct = size_of(win.IMAGEHLP_LINE64)}
		column: u32
		if win.SymGetLineFromAddrW64(process, address, &column, &line) {
			file, _ := win.wstring_to_utf8(cstring16(line.FileName), -1, context.temp_allocator)
			at := max(strings.last_index(file, "\\src\\"), strings.last_index(file, "\\core\\"), strings.last_index(file, "\\scripts\\"))
			fmt.eprintfln("  %s  %s:%d", name, file[at + 1:], line.LineNumber)
		} else {
			fmt.eprintfln("  %s +%x  (%x, program at %x)", name, offset, address, uintptr(CODE_MODULE))
		}
	}
} else {
	win_crash_report_install :: proc() {}
}
