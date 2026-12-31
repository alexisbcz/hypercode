// Written for Hypercode. The recycle bin of Windows, through IFileOperation.
package wb_files

import "base:intrinsics"
import "core:fmt"
import "core:strings"
import win "core:sys/windows"
import "hc:base"

// IFileOperation in the order of shobjidl_core.h. What is not used here has no type.
@(private = "file")
File_Operation :: struct {
	using vtable: ^File_Operation_Vtable,
}
@(private = "file")
File_Operation_Vtable :: struct {
	QueryInterface:          rawptr,
	AddRef:                  rawptr,
	Release:                 proc "system" (this: ^File_Operation) -> u32,
	Advise:                  proc "system" (this: ^File_Operation, sink: ^win.IFileOperationProgressSink, cookie: ^u32) -> win.HRESULT,
	Unadvise:                proc "system" (this: ^File_Operation, cookie: u32) -> win.HRESULT,
	SetOperationFlags:       proc "system" (this: ^File_Operation, flags: u32) -> win.HRESULT,
	SetProgressMessage:      rawptr,
	SetProgressDialog:       rawptr,
	SetProperties:           rawptr,
	SetOwnerWindow:          rawptr,
	ApplyPropertiesToItem:   rawptr,
	ApplyPropertiesToItems:  rawptr,
	RenameItem:              rawptr,
	RenameItems:             rawptr,
	MoveItem:                rawptr,
	MoveItems:               rawptr,
	CopyItem:                rawptr,
	CopyItems:               rawptr,
	DeleteItem:              proc "system" (this: ^File_Operation, item: ^win.IShellItem, sink: ^win.IFileOperationProgressSink) -> win.HRESULT,
	DeleteItems:             rawptr,
	NewItem:                 rawptr,
	PerformOperations:       proc "system" (this: ^File_Operation) -> win.HRESULT,
	GetAnyOperationsAborted: proc "system" (this: ^File_Operation, aborted: ^win.BOOL) -> win.HRESULT,
}
#assert(size_of(File_Operation_Vtable) == 23 * 8)

@(private = "file") E_ABORT :: win.HRESULT(-2147467260) // 0x80004004
@(private = "file") E_NOINTERFACE :: win.HRESULT(-2147467262) // 0x80004002

// Watches the one deletion. Lives on the stack of trash_item, which is longer than the operation holds it.
@(private = "file")
Sink :: struct {
	using object: win.IFileOperationProgressSink, // first
	refs:         u32,
	is_permanent: bool, // the item would have been gone for good; it was refused
	result:       win.HRESULT,
	place:        win.LPWSTR, // of the item in the bin; from CoTaskMemAlloc
}

@(rodata, private = "file")
SINK_VTABLE := win.IFileOperationProgressSinkVtbl {
	QueryInterface = proc "system" (this: ^win.IUnknown, id: win.REFIID, out: ^rawptr) -> win.HRESULT {
		UNKNOWN := win.GUID{0x00000000, 0x0000, 0x0000, {0xC0, 0, 0, 0, 0, 0, 0, 0x46}}
		SINK := win.GUID{0x04b0f1a7, 0x9490, 0x44bc, {0x96, 0xe1, 0x42, 0x96, 0xa3, 0x12, 0x52, 0xe2}}
		if id^ != UNKNOWN && id^ != SINK {
			out^ = nil
			return E_NOINTERFACE
		}
		intrinsics.atomic_add(&(^Sink)(this).refs, 1)
		out^ = this
		return 0
	},
	AddRef = proc "system" (this: ^win.IUnknown) -> win.ULONG {return win.ULONG(intrinsics.atomic_add(&(^Sink)(this).refs, 1) + 1)},
	Release = proc "system" (this: ^win.IUnknown) -> win.ULONG {return win.ULONG(intrinsics.atomic_sub(&(^Sink)(this).refs, 1) - 1)},
	StartOperations = proc "system" (_: ^win.IFileOperationProgressSink) -> win.HRESULT {return 0},
	FinishOperations = proc "system" (_: ^win.IFileOperationProgressSink, _: win.HRESULT) -> win.HRESULT {return 0},
	PreRenameItem = proc "system" (_: ^win.IFileOperationProgressSink, _: win.DWORD, _: ^win.IShellItem, _: win.LPCWSTR) -> win.HRESULT {return 0},
	PostRenameItem = proc "system" (_: ^win.IFileOperationProgressSink, _: win.DWORD, _: ^win.IShellItem, _: win.LPCWSTR, _: win.HRESULT, _: ^win.IShellItem) -> win.HRESULT {return 0},
	PreMoveItem = proc "system" (_: ^win.IFileOperationProgressSink, _: win.DWORD, _, _: ^win.IShellItem, _: win.LPCWSTR) -> win.HRESULT {return 0},
	PostMoveItem = proc "system" (_: ^win.IFileOperationProgressSink, _: win.DWORD, _, _: ^win.IShellItem, _: win.LPCWSTR, _: win.HRESULT, _: ^win.IShellItem) -> win.HRESULT {return 0},
	PreCopyItem = proc "system" (_: ^win.IFileOperationProgressSink, _: win.DWORD, _, _: ^win.IShellItem, _: win.LPCWSTR) -> win.HRESULT {return 0},
	PostCopyItem = proc "system" (_: ^win.IFileOperationProgressSink, _: win.DWORD, _, _: ^win.IShellItem, _: win.LPCWSTR, _: win.HRESULT, _: ^win.IShellItem) -> win.HRESULT {return 0},
	PreDeleteItem = proc "system" (this: ^win.IFileOperationProgressSink, flags: win.DWORD, _: ^win.IShellItem) -> win.HRESULT {
		DELETE_RECYCLE_IF_POSSIBLE :: 0x80
		if flags & DELETE_RECYCLE_IF_POSSIBLE != 0 do return 0
		(^Sink)(this).is_permanent = true
		return E_ABORT
	},
	PostDeleteItem = proc "system" (this: ^win.IFileOperationProgressSink, _: win.DWORD, _: ^win.IShellItem, result: win.HRESULT, created: ^win.IShellItem) -> win.HRESULT {
		s := (^Sink)(this)
		s.result = result
		if created != nil && s.place == nil {
			if created->GetDisplayName(.FILESYSPATH, &s.place) < 0 do s.place = nil
		}
		return 0
	},
	PreNewItem = proc "system" (_: ^win.IFileOperationProgressSink, _: win.DWORD, _: ^win.IShellItem, _: win.LPCWSTR) -> win.HRESULT {return 0},
	PostNewItem = proc "system" (_: ^win.IFileOperationProgressSink, _: win.DWORD, _: ^win.IShellItem, _, _: win.LPCWSTR, _: win.DWORD, _: win.HRESULT, _: ^win.IShellItem) -> win.HRESULT {return 0},
	UpdateProgress = proc "system" (_: ^win.IFileOperationProgressSink, _, _: win.UINT) -> win.HRESULT {return 0},
	ResetTimer = proc "system" (_: ^win.IFileOperationProgressSink) -> win.HRESULT {return 0},
	PauseTimer = proc "system" (_: ^win.IFileOperationProgressSink) -> win.HRESULT {return 0},
	ResumeTimer = proc "system" (_: ^win.IFileOperationProgressSink) -> win.HRESULT {return 0},
}

// Moves a file, folder or link to the recycle bin; a link itself, not what it points to. What would be deleted for good, because it is too
// large or on a drive without a bin, is refused. Any thread. `trashed` is where it is now, `message` why it failed; both in the allocator.
@(private)
trash_item :: proc(path: string, allocator := context.allocator) -> (trashed, message: string, ok: bool) {
	SILENT_NO_QUESTIONS :: 0x4 | 0x10 | 0x200 | 0x400
	ALLOW_UNDO :: 0x40
	RECYCLE_ON_DELETE :: 0x00080000
	EARLY_FAILURE :: 0x00100000
	INPROC_SERVER_OR_LOCAL :: 0x1 | 0x4
	FILE_OPERATION_CLASS := win.GUID{0x3ad05575, 0x8857, 0x4850, {0x92, 0x77, 0x11, 0xb8, 0x5b, 0xdb, 0x8e, 0x09}}
	FILE_OPERATION := win.GUID{0x947aab5f, 0x0a5c, 0x4c13, {0xb4, 0xd6, 0x4b, 0xf7, 0x83, 0x6f, 0xc9, 0xf8}}
	SHELL_ITEM := win.GUID{0x43826d1e, 0xe718, 0x42ee, {0xbc, 0x55, 0xa1, 0xe2, 0x61, 0xc3, 0x7b, 0xfe}}
	failure :: proc(result: win.HRESULT, allocator := context.allocator) -> string {
		return fmt.aprintf("%s (0x%08x)", base.win_error_text(base.Win_Error(transmute(u32)i32(result))), transmute(u32)i32(result), allocator = allocator)
	}

	if _, error := base.win_stat(path, false); error != 0 do return "", base.win_error_text(error, allocator), false
	initialized := win.CoInitializeEx(nil, .APARTMENTTHREADED)
	defer if initialized >= 0 do win.CoUninitialize()

	operation: ^File_Operation
	result := win.CoCreateInstance(&FILE_OPERATION_CLASS, nil, INPROC_SERVER_OR_LOCAL, &FILE_OPERATION, cast(^rawptr)&operation)
	if result < 0 do return "", failure(result, allocator), false
	defer operation->Release()
	item: ^win.IShellItem
	// The shell does not take the prefix for long paths
	result = win.SHCreateItemFromParsingName(base.win_path(path, prefix = false), nil, &SHELL_ITEM, cast(^rawptr)&item)
	if result < 0 do return "", failure(result, allocator), false
	defer item->Release()

	sink := Sink{refs = 1}
	sink.Vtbl = &SINK_VTABLE
	defer if sink.place != nil do win.CoTaskMemFree(rawptr(sink.place))
	result = operation->SetOperationFlags(SILENT_NO_QUESTIONS | ALLOW_UNDO | RECYCLE_ON_DELETE | EARLY_FAILURE)
	if result >= 0 do result = operation->DeleteItem(item, &sink)
	if result >= 0 do result = operation->PerformOperations()
	if sink.is_permanent do return "", strings.clone("It would be deleted permanently", allocator), false
	if result >= 0 do result = sink.result
	if result < 0 do return "", failure(result, allocator), false
	aborted: win.BOOL
	if operation->GetAnyOperationsAborted(&aborted) >= 0 && aborted do return "", strings.clone("The system stopped the operation", allocator), false
	if _, error := base.win_stat(path, false); error == 0 do return "", strings.clone("The recycle bin did not take it", allocator), false
	if sink.place != nil {
		wide := cast([^]u16)rawptr(sink.place)
		length := 0
		for wide[length] != 0 do length += 1
		trashed = base.win_from_wide(wide[:length], allocator)
	}
	return trashed, "", true
}
