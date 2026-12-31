// Drag and drop with OLE, in both directions.
package gfx

import "base:intrinsics"
import "base:runtime"
import "core:slice"
import win "core:sys/windows"

@(private = "file") EFFECT_COPY :: u32(1)
@(private = "file") EFFECT_MOVE :: u32(2)
@(private = "file") EFFECT_LINK :: u32(4)
@(private = "file") KEY_LEFT_BUTTON :: u32(0x01)
@(private = "file") KEY_RIGHT_BUTTON :: u32(0x02)
@(private = "file") KEY_CONTROL :: u32(0x08)

// ---- Into the window

// A COM object inside of the window: it lives as long, and RevokeDragDrop lets go of it before.
@(private)
Drop_Target :: struct {
	using object: IDropTarget,
	window:       ^Window_Impl,
}

@(private)
drop_register :: proc(w: ^Window_Impl) {
	w.drop_target.vtable = &drop_table
	w.drop_target.window = w
	_ = RegisterDragDrop(w.window, &w.drop_target.object) // without it nothing can be dropped, that is all
}

@(private)
drop_clear :: proc(w: ^Window_Impl) {
	for path in w.drop_paths do delete(path, app.ctx.allocator)
	delete(w.drop_paths, app.ctx.allocator)
	delete(w.drop_text, app.ctx.allocator)
	w.drop_paths, w.drop_text = nil, {}
}

@(private = "file")
data_bytes :: proc(data: ^IDataObject, format: u16) -> []u8 { // temp
	CONTENT :: 1
	request := FORMATETC{format = format, aspect = CONTENT, index = -1, tymed = TYMED_HGLOBAL}
	medium: STGMEDIUM
	if data->GetData(&request, &medium) != S_OK do return nil
	defer ReleaseStgMedium(&medium)
	return global_bytes(medium.handle) if medium.tymed == TYMED_HGLOBAL else nil
}

// The picture under the pointer that the source gave.
@(private = "file")
target_helper :: proc() -> ^IDropTargetHelper {
	@(static) helper: rawptr
	@(static) tried: bool
	if !tried {
		tried = true
		CLSCTX_INPROC_SERVER :: 1
		if !ok_hr(win.CoCreateInstance(&CLSID_DragDropHelper, nil, CLSCTX_INPROC_SERVER, &IID_IDropTargetHelper, &helper)) do helper = nil
	}
	return (^IDropTargetHelper)(helper)
}

// The event handler accepts by returning true from Enter, Over and Drop.
@(private = "file")
drop_dispatch :: proc(w: ^Window_Impl, phase: Drag_Phase, point: POINT) -> bool {
	p := point
	win.ScreenToClient(w.window, &p)
	return window_dispatch(w, Drag_Event{phase = phase, pos = to_points(w, {p.x, p.y}), paths = w.drop_paths, text = w.drop_text, mods = modifiers_now()})
}

// Inside of the program things are moved unless Ctrl is held, as everywhere on Windows; what comes from outside is copied.
@(private = "file")
drop_effect :: proc(allowed, keys: u32, accepted: bool) -> u32 {
	if !accepted do return 0
	if app.dragging_out && keys & KEY_CONTROL == 0 && allowed & EFFECT_MOVE != 0 do return EFFECT_MOVE
	for effect in ([3]u32{EFFECT_COPY, EFFECT_LINK, EFFECT_MOVE}) do if allowed & effect != 0 do return effect
	return 0
}

@(private = "file")
drop_table := IDropTarget_Vtbl{
	QueryInterface = proc "system" (this: ^IUnknown, id: ^GUID, out: ^rawptr) -> HRESULT {
		if out == nil do return E_INVALIDARG
		out^ = this if id^ == IID_IDropTarget || id^ == IID_IUnknown else nil
		return S_OK if out^ != nil else E_NOINTERFACE
	},
	AddRef = proc "system" (this: ^IUnknown) -> u32 { return 2 },
	Release = proc "system" (this: ^IUnknown) -> u32 { return 1 },
	DragEnter = proc "system" (this: ^IDropTarget, data: ^IDataObject, keys: u32, point: POINT, effect: ^u32) -> HRESULT {
		context = app.ctx
		w := (^Drop_Target)(this).window
		window_enter(w)
		defer window_leave(w)
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		drop_clear(w)
		w.drop_paths = paths_of_bytes(data_bytes(data, CF_HDROP), app.ctx.allocator)
		// A dragged file may also offer its name as text; that is not a text drop.
		if len(w.drop_paths) == 0 do w.drop_text = text_of_bytes(data_bytes(data, CF_UNICODETEXT), app.ctx.allocator)
		effect^ = drop_effect(effect^, keys, drop_dispatch(w, .Enter, point))
		at := point
		if h := target_helper(); h != nil && !w.destroyed do h->DragEnter(w.window, data, &at, effect^)
		return S_OK
	},
	DragOver = proc "system" (this: ^IDropTarget, keys: u32, point: POINT, effect: ^u32) -> HRESULT {
		context = app.ctx
		w := (^Drop_Target)(this).window
		window_enter(w)
		defer window_leave(w)
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		effect^ = drop_effect(effect^, keys, drop_dispatch(w, .Over, point))
		at := point
		if h := target_helper(); h != nil do h->DragOver(&at, effect^)
		return S_OK
	},
	DragLeave = proc "system" (this: ^IDropTarget) -> HRESULT {
		context = app.ctx
		w := (^Drop_Target)(this).window
		window_enter(w)
		defer window_leave(w)
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		p: POINT
		win.GetCursorPos(&p)
		drop_dispatch(w, .Leave, p)
		drop_clear(w)
		if h := target_helper(); h != nil do h->DragLeave()
		return S_OK
	},
	Drop = proc "system" (this: ^IDropTarget, data: ^IDataObject, keys: u32, point: POINT, effect: ^u32) -> HRESULT {
		context = app.ctx
		w := (^Drop_Target)(this).window
		window_enter(w)
		defer window_leave(w)
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		at := point
		if h := target_helper(); h != nil do h->Drop(data, &at, effect^)
		effect^ = drop_effect(effect^, keys, drop_dispatch(w, .Drop, point))
		drop_clear(w)
		return S_OK
	},
}

// ---- Out of the window

@(private = "file")
Data_Entry :: struct { format: FORMATETC, medium: STGMEDIUM } // owned

// What is dragged. Other programs may keep it after the end of the drag, so it counts its references.
@(private = "file")
Data_Object :: struct {
	using object: IDataObject,
	count:        i32,
	entries:      [dynamic]Data_Entry,
}

@(private = "file")
add_ref :: proc "contextless" (count: ^i32) -> u32 { return u32(intrinsics.atomic_add(count, 1) + 1) }

@(private = "file")
find_entry :: proc "contextless" (d: ^Data_Object, format: ^FORMATETC) -> ^Data_Entry {
	for i in 0 ..< len(d.entries) {
		e := &d.entries[i]
		if e.format.format == format.format && e.format.aspect == format.aspect && e.format.tymed & format.tymed != 0 do return e
	}
	return nil
}

// A copy that the receiver frees with ReleaseStgMedium.
@(private = "file")
copy_medium :: proc(from: STGMEDIUM) -> (to: STGMEDIUM, hr: HRESULT) {
	switch from.tymed {
	case TYMED_HGLOBAL:
		memory := global_copy(global_bytes(from.handle))
		if memory == nil do return {}, E_OUTOFMEMORY
		return {tymed = TYMED_HGLOBAL, handle = memory}, S_OK
	case TYMED_ISTREAM:
		stream := (^IUnknown)(from.handle)
		if stream == nil do return {}, E_INVALIDARG
		stream.AddRef(stream)
		return {tymed = TYMED_ISTREAM, handle = stream}, S_OK
	}
	return {}, E_NOTIMPL
}

@(private = "file")
data_table := IDataObject_Vtbl{
	QueryInterface = proc "system" (this: ^IUnknown, id: ^GUID, out: ^rawptr) -> HRESULT {
		if out == nil do return E_INVALIDARG
		out^ = nil
		if id^ != IID_IDataObject && id^ != IID_IUnknown do return E_NOINTERFACE
		out^ = this
		add_ref(&(^Data_Object)(this).count)
		return S_OK
	},
	AddRef = proc "system" (this: ^IUnknown) -> u32 { return add_ref(&(^Data_Object)(this).count) },
	Release = proc "system" (this: ^IUnknown) -> u32 {
		d := (^Data_Object)(this)
		left := intrinsics.atomic_sub(&d.count, 1) - 1
		if left == 0 {
			context = app.ctx
			for &e in d.entries do ReleaseStgMedium(&e.medium)
			delete(d.entries)
			free(d, app.ctx.allocator)
		}
		return u32(left)
	},
	GetData = proc "system" (this: ^IDataObject, format: ^FORMATETC, medium: ^STGMEDIUM) -> HRESULT {
		if format == nil || medium == nil do return E_INVALIDARG
		medium^ = {}
		e := find_entry((^Data_Object)(this), format)
		if e == nil do return DV_E_FORMATETC
		context = app.ctx
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		hr: HRESULT
		medium^, hr = copy_medium(e.medium)
		return hr
	},
	GetDataHere = proc "system" (this: ^IDataObject, format: ^FORMATETC, medium: ^STGMEDIUM) -> HRESULT { return E_NOTIMPL },
	QueryGetData = proc "system" (this: ^IDataObject, format: ^FORMATETC) -> HRESULT {
		if format == nil do return E_INVALIDARG
		return S_OK if find_entry((^Data_Object)(this), format) != nil else DV_E_FORMATETC
	},
	GetCanonicalFormatEtc = proc "system" (this: ^IDataObject, format, out: ^FORMATETC) -> HRESULT {
		if out == nil do return E_INVALIDARG
		out^ = format^ if format != nil else {}
		out.device = nil
		DATA_S_SAMEFORMATETC :: HRESULT(0x40130)
		return DATA_S_SAMEFORMATETC
	},
	// The shell stores the picture under the pointer here
	SetData = proc "system" (this: ^IDataObject, format: ^FORMATETC, medium: ^STGMEDIUM, release: BOOL) -> HRESULT {
		if format == nil || medium == nil do return E_INVALIDARG
		context = app.ctx
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		d := (^Data_Object)(this)
		stored := medium^
		if !release {
			hr: HRESULT
			stored, hr = copy_medium(medium^)
			if !ok_hr(hr) do return hr
		}
		kept := format^
		kept.device = nil
		if e := find_entry(d, &kept); e != nil {
			ReleaseStgMedium(&e.medium)
			e^ = {kept, stored}
		} else {
			append(&d.entries, Data_Entry{kept, stored})
		}
		return S_OK
	},
	EnumFormatEtc = proc "system" (this: ^IDataObject, direction: u32, out: ^^IEnumFORMATETC) -> HRESULT {
		if out == nil do return E_INVALIDARG
		out^ = nil
		GET :: 1
		if direction != GET do return E_NOTIMPL
		context = app.ctx
		formats := make([]FORMATETC, len((^Data_Object)(this).entries), app.ctx.allocator)
		for e, i in (^Data_Object)(this).entries do formats[i] = e.format
		out^ = format_list(formats, 0)
		return S_OK
	},
	DAdvise = proc "system" (this: ^IDataObject, format: ^FORMATETC, flags: u32, sink: ^IUnknown, connection: ^u32) -> HRESULT { return OLE_E_ADVISENOTSUPPORTED },
	DUnadvise = proc "system" (this: ^IDataObject, connection: u32) -> HRESULT { return OLE_E_ADVISENOTSUPPORTED },
	EnumDAdvise = proc "system" (this: ^IDataObject, out: ^^IUnknown) -> HRESULT { return OLE_E_ADVISENOTSUPPORTED },
}

@(private = "file")
Format_List :: struct {
	using object: IEnumFORMATETC,
	count:        i32,
	formats:      []FORMATETC, // owned
	next:         int,
}

// Takes over `formats`.
@(private = "file")
format_list :: proc(formats: []FORMATETC, next: int) -> ^IEnumFORMATETC {
	l := new(Format_List, app.ctx.allocator)
	l.vtable = &list_table
	l.count, l.formats, l.next = 1, formats, next
	return &l.object
}

@(private = "file")
list_table := IEnumFORMATETC_Vtbl{
	QueryInterface = proc "system" (this: ^IUnknown, id: ^GUID, out: ^rawptr) -> HRESULT {
		if out == nil do return E_INVALIDARG
		out^ = nil
		if id^ != IID_IEnumFORMATETC && id^ != IID_IUnknown do return E_NOINTERFACE
		out^ = this
		add_ref(&(^Format_List)(this).count)
		return S_OK
	},
	AddRef = proc "system" (this: ^IUnknown) -> u32 { return add_ref(&(^Format_List)(this).count) },
	Release = proc "system" (this: ^IUnknown) -> u32 {
		l := (^Format_List)(this)
		left := intrinsics.atomic_sub(&l.count, 1) - 1
		if left == 0 {
			context = app.ctx
			delete(l.formats, app.ctx.allocator)
			free(l, app.ctx.allocator)
		}
		return u32(left)
	},
	Next = proc "system" (this: ^IEnumFORMATETC, count: u32, formats: [^]FORMATETC, fetched: ^u32) -> HRESULT {
		l := (^Format_List)(this)
		n: u32
		for n < count && l.next < len(l.formats) {
			formats[n] = l.formats[l.next]
			l.next += 1
			n += 1
		}
		if fetched != nil do fetched^ = n
		return S_OK if n == count else S_FALSE
	},
	Skip = proc "system" (this: ^IEnumFORMATETC, count: u32) -> HRESULT {
		l := (^Format_List)(this)
		l.next += int(count)
		if l.next <= len(l.formats) do return S_OK
		l.next = len(l.formats)
		return S_FALSE
	},
	Reset = proc "system" (this: ^IEnumFORMATETC) -> HRESULT {
		(^Format_List)(this).next = 0
		return S_OK
	},
	Clone = proc "system" (this: ^IEnumFORMATETC, out: ^^IEnumFORMATETC) -> HRESULT {
		if out == nil do return E_INVALIDARG
		context = app.ctx
		l := (^Format_List)(this)
		out^ = format_list(slice.clone(l.formats, app.ctx.allocator), l.next)
		return S_OK
	},
}

// Only used during DoDragDrop, on the stack.
@(private = "file")
Source :: struct {
	using object: IDropSource,
	buttons:      u32, // that hold it
}

@(private = "file")
source_table := IDropSource_Vtbl{
	QueryInterface = proc "system" (this: ^IUnknown, id: ^GUID, out: ^rawptr) -> HRESULT {
		if out == nil do return E_INVALIDARG
		out^ = this if id^ == IID_IDropSource || id^ == IID_IUnknown else nil
		return S_OK if out^ != nil else E_NOINTERFACE
	},
	AddRef = proc "system" (this: ^IUnknown) -> u32 { return 2 },
	Release = proc "system" (this: ^IUnknown) -> u32 { return 1 },
	QueryContinueDrag = proc "system" (this: ^IDropSource, escape: BOOL, keys: u32) -> HRESULT {
		if escape do return DRAGDROP_S_CANCEL
		return DRAGDROP_S_DROP if keys & (^Source)(this).buttons == 0 else S_OK
	},
	GiveFeedback = proc "system" (this: ^IDropSource, effect: u32) -> HRESULT { return DRAGDROP_S_USEDEFAULTCURSORS },
}

// A picture with a line of text, as the pointer carries it; straight RGBA, temp.
@(private = "file")
label_image :: proc(label: string16, scale: f32) -> (rgba: []u8, w, h: int) {
	SIZE, PADDING, WIDEST :: 12, 6, 320
	font := font_get({families = {"system-ui"}, size = SIZE, weight = 400})
	metrics := font_metrics(font)
	run := shape(font, label, context.temp_allocator)
	w = int((min(run.width, WIDEST) + 2 * PADDING) * scale + 0.5)
	h = int((metrics.ascent + metrics.descent + PADDING) * scale + 0.5)
	mask := make([]u8, w * h, context.temp_allocator)
	text_mask(run, scale, {PADDING, PADDING / 2 + metrics.ascent} * scale, mask, w, h)
	rgba = make([]u8, w * h * 4, context.temp_allocator)
	for m, i in mask {
		v := u8(0.15 * 255 + f32(m) * 0.85)
		rgba[i * 4], rgba[i * 4 + 1], rgba[i * 4 + 2] = v, v, v
		rgba[i * 4 + 3] = max(m, 217)
	}
	return
}

@(private = "file")
attach_image :: proc(data: ^IDataObject, rgba: []u8, w, h: int, scale: f32) {
	info := win.BITMAPINFO{bmiHeader = {biSize = size_of(win.BITMAPINFOHEADER), biWidth = i32(w), biHeight = -i32(h), biPlanes = 1, biBitCount = 32}}
	memory: rawptr
	bitmap := win.CreateDIBSection(nil, &info, win.DIB_RGB_COLORS, &memory, nil, 0)
	if bitmap == nil || memory == nil do return
	pixels := ([^]u8)(memory)
	// This one wants straight alpha
	for i := 0; i < w * h * 4; i += 4 do pixels[i], pixels[i + 1], pixels[i + 2], pixels[i + 3] = rgba[i + 2], rgba[i + 1], rgba[i], rgba[i + 3]
	helper: rawptr
	CLSCTX_INPROC_SERVER :: 1
	if ok_hr(win.CoCreateInstance(&CLSID_DragDropHelper, nil, CLSCTX_INPROC_SERVER, &IID_IDragSourceHelper, &helper)) {
		h_ := (^IDragSourceHelper)(helper)
		defer com_release(h_)
		image := SHDRAGIMAGE{size = {i32(w), i32(h)}, offset = {-i32(8 * scale), -i32(8 * scale)}, bitmap = bitmap, color_key = max(u32)}
		if ok_hr(h_->InitializeFromBitmap(&image, data)) do return // it owns the bitmap now
	}
	win.DeleteObject(win.HGDIOBJ(bitmap))
}

@(private = "file")
Session :: struct {
	window:  ^Window_Impl,
	data:    ^IDataObject,
	allowed: u32,
	user:    rawptr,
	done:    proc(data: rawptr, operation: Drag_Operation),
}

// Starts a system drag session. Call it from the Mouse_Event(Move) that crossed the drag threshold, while the button is down.
// The session takes over the mouse: no further mouse events arrive until it ends, then the pending Mouse_Event(Up) is
// delivered, followed by source.on_end. Drops on our own windows arrive as Drag_Events. False if no button is down.
window_start_drag :: proc(w: ^Window, source: Drag_Source) -> bool {
	context.allocator = app.ctx.allocator
	i := impl(w)
	if i.buttons == {} || i.destroyed || app.dragging_out do return false
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	formats := content_formats(source.content)
	if len(formats) == 0 do return false
	d := new(Data_Object)
	d.vtable = &data_table
	d.count = 1
	d.entries.allocator = context.allocator
	for f in formats {
		memory := global_copy(f.bytes)
		if memory == nil do continue
		CONTENT :: 1
		append(&d.entries, Data_Entry{{format = f.format, aspect = CONTENT, index = -1, tymed = TYMED_HGLOBAL}, {tymed = TYMED_HGLOBAL, handle = memory}})
	}

	if source.image_w > 0 && source.image_h > 0 && len(source.image) >= source.image_w * source.image_h * 4 {
		attach_image(d, source.image, source.image_w, source.image_h, i.scale)
	} else {
		label := source.label
		if label == "" && len(source.content.paths) > 0 {
			path := source.content.paths[0]
			for c, at in path do if c == '/' && at + 1 < len(path) do label = path[at + 1:]
		}
		text_ := transmute([]u16)source.content.text
		units := win.utf8_to_utf16(label, context.temp_allocator) if label != "" else text_[:min(len(text_), 80)]
		line := make([dynamic]u16, context.temp_allocator)
		for u in units do append(&line, u if u >= 0x20 else ' ')
		if len(line) == 0 do append(&line, 0x2026)
		rgba, width, height := label_image(transmute(string16)line[:], i.scale)
		attach_image(d, rgba, width, height, i.scale)
	}

	s := new(Session)
	s^ = {window = i, data = d, user = source.data, done = source.on_end}
	if .Copy in source.allowed do s.allowed |= EFFECT_COPY
	if .Move in source.allowed do s.allowed |= EFFECT_MOVE
	if .Link in source.allowed do s.allowed |= EFFECT_LINK
	if s.allowed == 0 do s.allowed = EFFECT_COPY
	app.dragging_out = true
	app_post(s, session_run) // it has its own message loop, which must not run inside of the caller
	return true
}

@(private = "file")
session_run :: proc(data: rawptr) {
	s := (^Session)(data)
	defer {
		app.dragging_out = false
		com_release(s.data)
		free(s, app.ctx.allocator)
	}
	w := s.window
	if !window_alive(w) do return
	window_enter(w)
	defer window_leave(w)
	effect: u32
	source := Source{buttons = (KEY_LEFT_BUTTON if .Left in w.buttons else 0) | (KEY_RIGHT_BUTTON if .Right in w.buttons else 0)}
	source.vtable = &source_table
	result := E_FAIL
	if source.buttons != 0 { // not released in the meantime
		w.capture_moves = true
		result = DoDragDrop(s.data, &source.object, s.allowed, &effect)
		w.capture_moves = false
	}
	if w.destroyed do return
	sync_buttons(w)
	if w.destroyed || s.done == nil do return
	operation := Drag_Operation.None
	if result == DRAGDROP_S_DROP {
		if effect & EFFECT_MOVE != 0 do operation = .Move
		else if effect & EFFECT_LINK != 0 do operation = .Link
		else if effect & EFFECT_COPY != 0 do operation = .Copy
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	s.done(s.user, operation)
}
