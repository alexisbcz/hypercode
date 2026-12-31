// What Odin's bindings of Windows lack: input methods, COM objects of dragging and of the shell, single procedures. Layouts and values from
// the Windows headers.
#+private
package gfx

import win "core:sys/windows"

BOOL :: win.BOOL
HRESULT :: win.HRESULT
GUID :: win.GUID
RECT :: win.RECT
POINT :: win.POINT
HWND :: win.HWND
IUnknown :: win.IUnknown
IStream :: win.IStream

S_OK :: HRESULT(0)
S_FALSE :: HRESULT(1)
E_NOTIMPL :: HRESULT(-2147467263)      // 0x80004001
E_NOINTERFACE :: HRESULT(-2147467262)  // 0x80004002
E_ABORT :: HRESULT(-2147467260)        // 0x80004004
E_FAIL :: HRESULT(-2147467259)         // 0x80004005
E_OUTOFMEMORY :: HRESULT(-2147024882)  // 0x8007000E
E_INVALIDARG :: HRESULT(-2147024809)   // 0x80070057
E_NOT_SUFFICIENT_BUFFER :: HRESULT(-2147024774) // 0x8007007A
DV_E_FORMATETC :: HRESULT(-2147221404) // 0x80040064
OLE_E_ADVISENOTSUPPORTED :: HRESULT(-2147221501) // 0x80040003
DRAGDROP_S_DROP :: HRESULT(0x40100)
DRAGDROP_S_CANCEL :: HRESULT(0x40101)
DRAGDROP_S_USEDEFAULTCURSORS :: HRESULT(0x40102)

foreign import user32 "system:User32.lib"
foreign import kernel32 "system:Kernel32.lib"
foreign import ole32 "system:Ole32.lib"
foreign import shell32 "system:Shell32.lib"
foreign import imm32 "system:Imm32.lib"

@(default_calling_convention = "system")
foreign user32 {
	ToUnicodeEx :: proc(key, scan: u32, state: [^]u8, text: [^]u16, size: i32, flags: u32, layout: rawptr) -> i32 ---
	MapVirtualKeyExW :: proc(code, type: u32, layout: rawptr) -> u32 ---
	GetKeyboardLayout :: proc(thread: u32) -> rawptr ---
	GetDoubleClickTime :: proc() -> u32 ---
	GetMessageTime :: proc() -> i32 ---
	TrackPopupMenuEx :: proc(menu: win.HMENU, flags: u32, x, y: i32, window: HWND, params: rawptr) -> i32 ---
	EndMenu :: proc() -> BOOL ---
}
@(default_calling_convention = "system")
foreign kernel32 {
	GetUserDefaultLocaleName :: proc(name: [^]u16, size: i32) -> i32 ---
}
@(default_calling_convention = "system")
foreign ole32 {
	OleInitialize :: proc(reserved: rawptr) -> HRESULT ---
	RegisterDragDrop :: proc(window: HWND, target: ^IDropTarget) -> HRESULT ---
	RevokeDragDrop :: proc(window: HWND) -> HRESULT ---
	DoDragDrop :: proc(data: ^IDataObject, source: ^IDropSource, allowed: u32, effect: ^u32) -> HRESULT ---
	ReleaseStgMedium :: proc(medium: ^STGMEDIUM) ---
	CreateStreamOnHGlobal :: proc(memory: rawptr, delete_on_release: BOOL, stream: ^^IStream) -> HRESULT ---
	PropVariantClear :: proc(value: ^PROPVARIANT) -> HRESULT ---
}
@(default_calling_convention = "system")
foreign shell32 {
	ILCreateFromPathW :: proc(path: win.wstring) -> rawptr ---
	ILFree :: proc(list: rawptr) ---
	SHOpenFolderAndSelectItems :: proc(folder: rawptr, count: u32, items: [^]rawptr, flags: u32) -> HRESULT ---
}

HIMC :: distinct rawptr
COMPOSITIONFORM :: struct { style: u32, pos: POINT, area: RECT }
CANDIDATEFORM :: struct { index, style: u32, pos: POINT, area: RECT }
IMECHARPOSITION :: struct { size, index: u32, pos: POINT, line_height: u32, document: RECT }
#assert(size_of(COMPOSITIONFORM) == 28)
#assert(size_of(CANDIDATEFORM) == 32)
#assert(size_of(IMECHARPOSITION) == 36)
GCS_COMPSTR :: 0x0008
GCS_COMPATTR :: 0x0010
GCS_CURSORPOS :: 0x0080
GCS_RESULTSTR :: 0x0800
@(default_calling_convention = "system")
foreign imm32 {
	ImmGetContext :: proc(window: HWND) -> HIMC ---
	ImmReleaseContext :: proc(window: HWND, ctx: HIMC) -> BOOL ---
	ImmAssociateContextEx :: proc(window: HWND, ctx: HIMC, flags: u32) -> BOOL ---
	ImmGetCompositionStringW :: proc(ctx: HIMC, what: u32, buffer: rawptr, size: u32) -> i32 ---
	ImmNotifyIME :: proc(ctx: HIMC, action, index, value: u32) -> BOOL ---
	ImmSetCompositionWindow :: proc(ctx: HIMC, form: ^COMPOSITIONFORM) -> BOOL ---
	ImmSetCandidateWindow :: proc(ctx: HIMC, form: ^CANDIDATEFORM) -> BOOL ---
}

HIGHCONTRASTW :: struct { size, flags: u32, scheme: win.LPWSTR }
#assert(size_of(HIGHCONTRASTW) == 16)

// comctl32 version 6, which only a program with a manifest gets: loaded by name.
TASKDIALOG_BUTTON :: struct #packed { id: i32, text: win.wstring }
TASKDIALOGCONFIG :: struct #packed {
	size:                 u32,
	parent:               HWND,
	instance:             rawptr,
	flags, common_buttons: u32,
	title:                win.wstring,
	main_icon:            win.wstring, // or a number
	instruction, content: win.wstring,
	button_count:         u32,
	buttons:              [^]TASKDIALOG_BUTTON,
	default_button:       i32,
	radio_count:          u32,
	radio_buttons:        rawptr,
	default_radio:        i32,
	verification:         win.wstring,
	expanded, expanded_control, collapsed_control: win.wstring,
	footer_icon, footer:  win.wstring,
	callback:             rawptr,
	callback_data:        int,
	width:                u32,
}
#assert(size_of(TASKDIALOG_BUTTON) == 12)
#assert(size_of(TASKDIALOGCONFIG) == 160)
Task_Dialog_Indirect :: proc "system" (config: ^TASKDIALOGCONFIG, button, radio: ^i32, verification: ^BOOL) -> HRESULT

CF_UNICODETEXT :: 13
CF_HDROP :: 15
TYMED_HGLOBAL :: 1
TYMED_ISTREAM :: 4
FORMATETC :: struct { format: u16, device: rawptr, aspect: u32, index: i32, tymed: u32 }
STGMEDIUM :: struct { tymed: u32, handle: rawptr, release: ^IUnknown }
DROPFILES :: struct { files: u32, point: POINT, non_client, wide: BOOL }
SHDRAGIMAGE :: struct { size: win.SIZE, offset: POINT, bitmap: win.HBITMAP, color_key: u32 }
#assert(size_of(FORMATETC) == 32)
#assert(size_of(STGMEDIUM) == 24)
#assert(size_of(DROPFILES) == 20)
#assert(size_of(SHDRAGIMAGE) == 32)

CLSID_DragDropHelper := GUID{0x4657278a, 0x411b, 0x11d2, {0x83, 0x9a, 0x00, 0xc0, 0x4f, 0xd9, 0x18, 0xd0}}
CLSID_FileOperation := GUID{0x3ad05575, 0x8857, 0x4850, {0x92, 0x77, 0x11, 0xb8, 0x5b, 0xdb, 0x8e, 0x09}}

IEnumFORMATETC :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IEnumFORMATETC_Vtbl }
IEnumFORMATETC_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	Next: proc "system" (this: ^IEnumFORMATETC, count: u32, formats: [^]FORMATETC, fetched: ^u32) -> HRESULT,
	Skip: proc "system" (this: ^IEnumFORMATETC, count: u32) -> HRESULT,
	Reset: proc "system" (this: ^IEnumFORMATETC) -> HRESULT,
	Clone: proc "system" (this: ^IEnumFORMATETC, out: ^^IEnumFORMATETC) -> HRESULT,
}
#assert(size_of(IEnumFORMATETC_Vtbl) == 7 * size_of(rawptr))

IDataObject :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IDataObject_Vtbl }
IDataObject_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	GetData: proc "system" (this: ^IDataObject, format: ^FORMATETC, medium: ^STGMEDIUM) -> HRESULT,
	GetDataHere: proc "system" (this: ^IDataObject, format: ^FORMATETC, medium: ^STGMEDIUM) -> HRESULT,
	QueryGetData: proc "system" (this: ^IDataObject, format: ^FORMATETC) -> HRESULT,
	GetCanonicalFormatEtc: proc "system" (this: ^IDataObject, format, out: ^FORMATETC) -> HRESULT,
	SetData: proc "system" (this: ^IDataObject, format: ^FORMATETC, medium: ^STGMEDIUM, release: BOOL) -> HRESULT,
	EnumFormatEtc: proc "system" (this: ^IDataObject, direction: u32, out: ^^IEnumFORMATETC) -> HRESULT,
	DAdvise: proc "system" (this: ^IDataObject, format: ^FORMATETC, flags: u32, sink: ^IUnknown, connection: ^u32) -> HRESULT,
	DUnadvise: proc "system" (this: ^IDataObject, connection: u32) -> HRESULT,
	EnumDAdvise: proc "system" (this: ^IDataObject, out: ^^IUnknown) -> HRESULT,
}
#assert(size_of(IDataObject_Vtbl) == 12 * size_of(rawptr))

IDropSource :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IDropSource_Vtbl }
IDropSource_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	QueryContinueDrag: proc "system" (this: ^IDropSource, escape: BOOL, keys: u32) -> HRESULT,
	GiveFeedback: proc "system" (this: ^IDropSource, effect: u32) -> HRESULT,
}
#assert(size_of(IDropSource_Vtbl) == 5 * size_of(rawptr))

IDropTarget :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IDropTarget_Vtbl }
IDropTarget_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	DragEnter: proc "system" (this: ^IDropTarget, data: ^IDataObject, keys: u32, point: POINT, effect: ^u32) -> HRESULT,
	DragOver: proc "system" (this: ^IDropTarget, keys: u32, point: POINT, effect: ^u32) -> HRESULT,
	DragLeave: proc "system" (this: ^IDropTarget) -> HRESULT,
	Drop: proc "system" (this: ^IDropTarget, data: ^IDataObject, keys: u32, point: POINT, effect: ^u32) -> HRESULT,
}
#assert(size_of(IDropTarget_Vtbl) == 7 * size_of(rawptr))

IDragSourceHelper :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IDragSourceHelper_Vtbl }
IDragSourceHelper_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	InitializeFromBitmap: proc "system" (this: ^IDragSourceHelper, image: ^SHDRAGIMAGE, data: ^IDataObject) -> HRESULT,
	InitializeFromWindow: rawptr,
}
#assert(size_of(IDragSourceHelper_Vtbl) == 5 * size_of(rawptr))

IDropTargetHelper :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IDropTargetHelper_Vtbl }
IDropTargetHelper_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	DragEnter: proc "system" (this: ^IDropTargetHelper, window: HWND, data: ^IDataObject, point: ^POINT, effect: u32) -> HRESULT,
	DragLeave: proc "system" (this: ^IDropTargetHelper) -> HRESULT,
	DragOver: proc "system" (this: ^IDropTargetHelper, point: ^POINT, effect: u32) -> HRESULT,
	Drop: proc "system" (this: ^IDropTargetHelper, data: ^IDataObject, point: ^POINT, effect: u32) -> HRESULT,
	Show: proc "system" (this: ^IDropTargetHelper, show: BOOL) -> HRESULT,
}
#assert(size_of(IDropTargetHelper_Vtbl) == 8 * size_of(rawptr))

IFileOperation :: struct #raw_union { #subtype IUnknown: IUnknown, using vtable: ^IFileOperation_Vtbl }
IFileOperation_Vtbl :: struct {
	using IUnknown_VTable: win.IUnknown_VTable,
	Advise, Unadvise: rawptr,
	SetOperationFlags: proc "system" (this: ^IFileOperation, flags: u32) -> HRESULT,
	SetProgressMessage, SetProgressDialog, SetProperties, SetOwnerWindow, ApplyPropertiesToItem, ApplyPropertiesToItems, RenameItem,
	RenameItems, MoveItem, MoveItems, CopyItem, CopyItems: rawptr,
	DeleteItem: proc "system" (this: ^IFileOperation, item: ^win.IShellItem, sink: ^win.IFileOperationProgressSink) -> HRESULT,
	DeleteItems, NewItem: rawptr,
	PerformOperations: proc "system" (this: ^IFileOperation) -> HRESULT,
	GetAnyOperationsAborted: proc "system" (this: ^IFileOperation, aborted: ^BOOL) -> HRESULT,
}
#assert(size_of(IFileOperation_Vtbl) == 23 * size_of(rawptr))

IID_IDataObject := GUID{0x0000010e, 0x0000, 0x0000, {0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}
IID_IDropTarget := GUID{0x00000122, 0x0000, 0x0000, {0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}
IID_IDropSource := GUID{0x00000121, 0x0000, 0x0000, {0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}
IID_IEnumFORMATETC := GUID{0x00000103, 0x0000, 0x0000, {0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}
IID_IDragSourceHelper := GUID{0xde5bf786, 0x477a, 0x11d2, {0x83, 0x9d, 0x00, 0xc0, 0x4f, 0xd9, 0x18, 0xd0}}
IID_IDropTargetHelper := GUID{0x4657278b, 0x411b, 0x11d2, {0x83, 0x9a, 0x00, 0xc0, 0x4f, 0xd9, 0x18, 0xd0}}
IID_IFileOperationProgressSink := GUID{0x04b0f1a7, 0x9490, 0x44bc, {0x96, 0xe1, 0x42, 0x96, 0xa3, 0x12, 0x52, 0xe2}}
IID_IFileOperation := GUID{0x947aab5f, 0x0a5c, 0x4c13, {0xb4, 0xd6, 0x4b, 0xf7, 0x83, 0x6f, 0xc9, 0xf8}}

// ---- Helpers

wide :: proc(text: string, allocator := context.temp_allocator) -> win.wstring { return win.utf8_to_wstring(text, allocator) if text != "" else win.wstring(&empty_wide) }
@(private = "file")
empty_wide: u16

// Text in UTF-16 with a zero at the end, which is not part of the slice.
wide16 :: proc(text: string16, allocator := context.temp_allocator) -> []u16 {
	out := make([]u16, len(text) + 1, allocator)
	copy(out, transmute([]u16)text)
	return out[:len(text)]
}

utf8_of :: proc(text: []u16, allocator := context.temp_allocator) -> string {
	out, _ := win.utf16_to_utf8(text, allocator)
	return out
}

low_i16 :: #force_inline proc "contextless" (v: int) -> i32 { return i32(i16(u16(v & 0xFFFF))) }
high_i16 :: #force_inline proc "contextless" (v: int) -> i32 { return i32(i16(u16(v >> 16 & 0xFFFF))) }

// A procedure of a system library, never of one next to the program or in the current folder.
system_procedure :: proc(library: string, name: cstring) -> rawptr {
	module := win.LoadLibraryExW(wide(library), nil, {.LOAD_LIBRARY_SEARCH_SYSTEM32})
	return rawptr(win.GetProcAddress(module, name)) if module != nil else nil
}

IID_IUnknown := GUID{0x00000000, 0x0000, 0x0000, {0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}
