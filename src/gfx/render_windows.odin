// Direct3D 11 backend: uploads atlas pixels, renders opacity layers and the window from the quads built by scene.odin.
// One pipeline draws everything, as in render_darwin.odin. Without a usable GPU the software device WARP draws, which every Windows has.
//
// A device can go away at any time: driver update, crash, another graphics card, remote desktop. Then everything on it is made again. The glyph
// atlas is filled anew by the next frame, and textures keep their pixels in memory for this.
package gfx

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:slice"
import "core:strings"
import win "core:sys/windows"
import "hc:base"
import "vendor:directx/d3d11"
import "vendor:directx/d3d_common"
import "vendor:directx/dxgi"

@(private = "file") BUFFERS :: 3
@(private = "file") MAX_TEXTURE :: 16384 // of feature level 11.0

// Registers t0 to t4 of the shaders.
@(private = "file")
Buffer_Slot :: enum { Quads, Xforms, Extra, Clips, Shapes }

@(private = "file")
Frame_Buffer :: struct { buffer: ^d3d11.IBuffer, view: ^d3d11.IShaderResourceView, capacity: int }

@(private = "file")
Atlas_Texture :: struct { texture: ^d3d11.ITexture2D, view: ^d3d11.IShaderResourceView, pages: int }

@(private)
Window_Renderer :: struct {
	window:        HWND,
	swap:          ^dxgi.ISwapChain1, // made by the first frame
	target:        ^d3d11.IRenderTargetView,
	width, height: int,
	swap_width, swap_height: int,
}

@(private = "file")
Texture_Slot :: struct {
	texture: ^d3d11.ITexture2D,
	view:    ^d3d11.IShaderResourceView,
	w, h:    int, // 0: a free slot
	pixels:  []u8, // premultiplied, for a new device
}
@(private = "file")
Layer_Texture :: struct {
	texture: ^d3d11.ITexture2D,
	view:    ^d3d11.IShaderResourceView,
	target:  ^d3d11.IRenderTargetView,
	w, h:    int,
	used:    u64,
}

@(private = "file")
gpu: struct {
	device:        ^d3d11.IDevice,
	ctx:           ^d3d11.IDeviceContext,
	factory:       ^dxgi.IFactory2,
	vertex:        ^d3d11.IVertexShader,
	pixel:         ^d3d11.IPixelShader,
	blend:         ^d3d11.IBlendState,
	raster:        ^d3d11.IRasterizerState,
	sampler:       ^d3d11.ISamplerState,
	target_data, batch_data: ^d3d11.IBuffer,
	buffers:       [Buffer_Slot]Frame_Buffer,
	mask, color:   Atlas_Texture,
	blank:         ^d3d11.ITexture2D, // bound where a batch samples no image
	blank_view:    ^d3d11.IShaderResourceView,
	software:      bool,
	name:          string,

	vertex_code, pixel_code: []u8, // compiled shaders; they outlive the device
	textures:      [dynamic]Texture_Slot,
	free_textures: [dynamic]Texture,
	layers:        [dynamic]Layer_Texture,
	scene:         Scene,
}

@(private = "file")
failed :: proc(hr: HRESULT, what: string) -> bool {
	if ok_hr(hr) do return false
	fmt.eprintfln("gfx: %s failed: %x", what, u32(hr))
	return true
}

@(private = "file")
drop :: proc(object: ^^$T) {
	com_release(object^)
	object^ = nil
}

@(private)
renderer_init :: proc() -> bool {
	if !shaders_load() || !device_create() do return false
	cache_init()
	return true
}

// "NVIDIA GeForce ...", "Microsoft Basic Render Driver" for WARP. After app_init.
renderer_name :: proc() -> (name: string, software: bool) { return gpu.name, gpu.software }

// ---- Shaders

@(private = "file")
shader_compile :: proc(entry, target: cstring) -> []u8 {
	compile := d3d_compile_procedure()
	if compile == nil {
		fmt.eprintln("gfx: d3dcompiler_47.dll is missing")
		return nil
	}
	STRICT, OPTIMIZE :: u32(1 << 11), u32(1 << 15)
	code, errors: ^d3d_common.ID3DBlob
	source := string(SHADER_SOURCE)
	hr := compile(raw_data(source), uint(len(source)), "hypercode.hlsl", nil, nil, entry, target, STRICT | OPTIMIZE, 0, &code, &errors)
	defer com_release(code)
	defer com_release(errors)
	if failed(hr, "shader compilation") || code == nil {
		if errors != nil do fmt.eprintln(string(([^]u8)(errors->GetBufferPointer())[:errors->GetBufferSize()]))
		return nil
	}
	return slice.clone(([^]u8)(code->GetBufferPointer())[:code->GetBufferSize()], app.ctx.allocator)
}

@(private = "file")
D3D_Compile :: proc "system" (
	source: rawptr, size: uint, name: cstring, defines, include: rawptr, entry, target: cstring, flags, effect_flags: u32,
	code, errors: ^^d3d_common.ID3DBlob,
) -> HRESULT

// Not linked: the SDK has no import library for it, and it is only needed once.
@(private = "file")
d3d_compile_procedure :: proc() -> D3D_Compile { return D3D_Compile(system_procedure("d3dcompiler_47.dll", "D3DCompile")) }

// Compiling takes a good part of a second, so the result is kept in the folder of the user. A damaged file is made again.
@(private = "file")
shaders_load :: proc(use_cache := true) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	delete(gpu.vertex_code, app.ctx.allocator)
	delete(gpu.pixel_code, app.ctx.allocator)
	gpu.vertex_code, gpu.pixel_code = nil, nil
	folder := ""
	if local := base.win_environment("LOCALAPPDATA"); local != "" {
		folder = strings.concatenate({base.win_editor_path(local), "/Hypercode/shaders"}, context.temp_allocator)
	}
	one :: proc(folder: string, entry, target: cstring, use_cache: bool) -> []u8 {
		key := hash.fnv64a(transmute([]u8)string(SHADER_SOURCE))
		path := fmt.tprintf("%s/%s-%016x.cso", folder, entry, key)
		if folder != "" && use_cache {
			code, read_error := os.read_entire_file(path, app.ctx.allocator)
			if read_error == nil && len(code) > 32 && len(code) < 1 << 20 && string(code[:4]) == "DXBC" do return code
			if read_error == nil do delete(code, app.ctx.allocator)
		}
		code := shader_compile(entry, target)
		if code != nil && folder != "" && base.win_create_folders(folder) == 0 {
			temporary := fmt.tprintf("%s.%d", path, win.GetCurrentProcessId())
			if os.write_entire_file(temporary, code) == nil && os.rename(temporary, path) != nil do _ = os.remove(temporary)
		}
		return code
	}
	gpu.vertex_code = one(folder, "quad_vertex", "vs_5_0", use_cache)
	gpu.pixel_code = one(folder, "quad_fragment", "ps_5_0", use_cache)
	return gpu.vertex_code != nil && gpu.pixel_code != nil
}

// ---- Device

@(private = "file")
device_create :: proc() -> bool {
	context.allocator = app.ctx.allocator
	levels := [2]d3d11.FEATURE_LEVEL{._11_1, ._11_0}
	flags := d3d11.CREATE_DEVICE_FLAGS{.BGRA_SUPPORT, .SINGLETHREADED}
	create :: proc(type: d3d11.DRIVER_TYPE, flags: d3d11.CREATE_DEVICE_FLAGS, levels: []d3d11.FEATURE_LEVEL) -> HRESULT {
		return d3d11.CreateDevice(nil, type, nil, flags, raw_data(levels), u32(len(levels)), d3d11.SDK_VERSION, &gpu.device, nil, &gpu.ctx)
	}
	// WARP can be forced to compare the drawing of a graphics driver with it
	hr := E_FAIL
	if base.win_environment("HYPERCODE_SOFTWARE_RENDERING") != "1" do hr = create(.HARDWARE, flags, levels[:])
	gpu.software = !ok_hr(hr)
	if gpu.software do hr = create(.WARP, flags, levels[:])
	if failed(hr, "D3D11CreateDevice") do return false

	device: ^dxgi.IDevice1
	if failed(gpu.device->QueryInterface(dxgi.IDevice1_UUID, (^rawptr)(&device)), "IDXGIDevice1") {
		device_drop()
		return false
	}
	defer com_release(device)
	device->SetMaximumFrameLatency(2) // only a wish
	adapter: ^dxgi.IAdapter
	if failed(device->GetAdapter(&adapter), "IDXGIDevice::GetAdapter") {
		device_drop()
		return false
	}
	defer com_release(adapter)
	description: dxgi.ADAPTER_DESC
	if ok_hr(adapter->GetDesc(&description)) {
		length := 0
		for length < len(description.Description) && description.Description[length] != 0 do length += 1
		delete(gpu.name)
		gpu.name = utf8_of(([^]u16)(&description.Description)[:length], context.allocator)
	}
	if failed(adapter->GetParent(dxgi.IFactory2_UUID, (^rawptr)(&gpu.factory)), "IDXGIFactory2") || !pipeline_create() {
		device_drop()
		return false
	}
	for &slot in gpu.textures do if slot.w > 0 do texture_make(&slot)
	return true
}

@(private = "file")
pipeline_create :: proc() -> bool {
	d := gpu.device
	for attempt in 0 ..< 2 {
		hr := d->CreateVertexShader(raw_data(gpu.vertex_code), uint(len(gpu.vertex_code)), nil, &gpu.vertex)
		if ok_hr(hr) do hr = d->CreatePixelShader(raw_data(gpu.pixel_code), uint(len(gpu.pixel_code)), nil, &gpu.pixel)
		if ok_hr(hr) do break
		drop(&gpu.vertex)
		if attempt == 1 || !shaders_load(false) { // a damaged file in the cache
			failed(hr, "shader creation")
			return false
		}
	}
	blend: d3d11.BLEND_DESC
	blend.RenderTarget[0] = {
		BlendEnable = true, SrcBlend = .ONE, DestBlend = .INV_SRC_ALPHA, BlendOp = .ADD,
		SrcBlendAlpha = .ONE, DestBlendAlpha = .INV_SRC_ALPHA, BlendOpAlpha = .ADD, RenderTargetWriteMask = 0xF,
	}
	raster := d3d11.RASTERIZER_DESC{FillMode = .SOLID, CullMode = .NONE, DepthClipEnable = true}
	sampler := d3d11.SAMPLER_DESC{
		Filter = .MIN_MAG_MIP_LINEAR, AddressU = .CLAMP, AddressV = .CLAMP, AddressW = .CLAMP, ComparisonFunc = .NEVER, MaxLOD = max(f32),
	}
	constants := d3d11.BUFFER_DESC{ByteWidth = 16, Usage = .DEFAULT, BindFlags = {.CONSTANT_BUFFER}}
	if failed(d->CreateBlendState(&blend, &gpu.blend), "CreateBlendState") do return false
	if failed(d->CreateRasterizerState(&raster, &gpu.raster), "CreateRasterizerState") do return false
	if failed(d->CreateSamplerState(&sampler, &gpu.sampler), "CreateSamplerState") do return false
	if failed(d->CreateBuffer(&constants, nil, &gpu.target_data), "CreateBuffer") || failed(d->CreateBuffer(&constants, nil, &gpu.batch_data), "CreateBuffer") do return false
	zero: [4]u8
	gpu.blank, gpu.blank_view = make_texture(.B8G8R8A8_UNORM, 1, 1, {.SHADER_RESOURCE})
	if gpu.blank == nil do return false
	gpu.ctx->UpdateSubresource(gpu.blank, 0, nil, &zero, 4, 0)
	return true
}

// Lets go of everything that belongs to the device. The atlas forgets its pixels, so the next frame draws all glyphs again.
@(private = "file")
device_drop :: proc() {
	if gpu.ctx != nil do gpu.ctx->ClearState()
	for w in app.windows do surface_drop(&w.surface)
	for &b in gpu.buffers {
		drop(&b.view)
		drop(&b.buffer)
		b.capacity = 0
	}
	for a in ([2]^Atlas_Texture{&gpu.mask, &gpu.color}) {
		drop(&a.view)
		drop(&a.texture)
		a.pages = 0
	}
	for &slot in gpu.textures {
		drop(&slot.view)
		drop(&slot.texture)
	}
	for &l in gpu.layers do layer_drop(&l)
	clear(&gpu.layers)
	for a in ([2]^Atlas{&cache.mask, &cache.color}) {
		for &page in a.pages {
			clear(&page.shelves)
			page.bottom = 0
			page.generation += 1
		}
		atlas_uploads_done(a)
	}
	drop(&gpu.blank_view)
	drop(&gpu.blank)
	drop(&gpu.target_data)
	drop(&gpu.batch_data)
	drop(&gpu.sampler)
	drop(&gpu.raster)
	drop(&gpu.blend)
	drop(&gpu.pixel)
	drop(&gpu.vertex)
	drop(&gpu.factory)
	if gpu.ctx != nil do gpu.ctx->Flush() // swap chains are destroyed with a delay
	drop(&gpu.ctx)
	drop(&gpu.device)
}

@(private = "file")
is_lost :: proc(hr: HRESULT) -> bool {
	switch hr {
	case HRESULT(dxgi.ERROR_DEVICE_REMOVED), HRESULT(dxgi.ERROR_DEVICE_RESET), HRESULT(dxgi.ERROR_DEVICE_HUNG), HRESULT(-2005270496) /* DRIVER_INTERNAL_ERROR 0x887A0020 */: return true
	}
	return !ok_hr(hr) && gpu.device != nil && !ok_hr(gpu.device->GetDeviceRemovedReason())
}

// `pages` 0: an ordinary texture. Both results are nil if it fails.
@(private = "file")
make_texture :: proc(format: dxgi.FORMAT, w, h: int, bind: d3d11.BIND_FLAGS, pages := 0, mipmapped := false) -> (texture: ^d3d11.ITexture2D, view: ^d3d11.IShaderResourceView) {
	d := d3d11.TEXTURE2D_DESC{
		Width = u32(w), Height = u32(h), MipLevels = 0 if mipmapped else 1, ArraySize = u32(max(pages, 1)), Format = format,
		SampleDesc = {Count = 1}, Usage = .DEFAULT, BindFlags = bind, MiscFlags = {.GENERATE_MIPS} if mipmapped else {},
	}
	if failed(gpu.device->CreateTexture2D(&d, nil, &texture), "CreateTexture2D") do return nil, nil
	v := d3d11.SHADER_RESOURCE_VIEW_DESC{Format = format, ViewDimension = .TEXTURE2D}
	if pages > 0 {
		v.ViewDimension = .TEXTURE2DARRAY
		v.Texture2DArray = {MipLevels = 1, ArraySize = u32(pages)}
	} else {
		v.Texture2D = {MipLevels = max(u32)} // all
	}
	if failed(gpu.device->CreateShaderResourceView(texture, &v, &view), "CreateShaderResourceView") {
		com_release(texture)
		return nil, nil
	}
	return
}

// ---- Window surfaces

@(private)
surface_create :: proc(window: HWND) -> Window_Renderer { return {window = window} }

@(private)
surface_resize :: proc(r: ^Window_Renderer, width, height: int) { r.width, r.height = width, height }

@(private = "file")
surface_drop :: proc(r: ^Window_Renderer) {
	drop(&r.target)
	drop(&r.swap)
	r.swap_width, r.swap_height = 0, 0
}

@(private)
surface_destroy :: proc(r: ^Window_Renderer) {
	if gpu.ctx != nil {
		gpu.ctx->ClearState()
		surface_drop(r)
		gpu.ctx->Flush() // a new swap chain for the same window would fail before the old one is really gone
	}
	r^ = {}
}

// A back buffer of the size that the window has now.
@(private = "file")
surface_prepare :: proc(r: ^Window_Renderer) -> HRESULT {
	if r.swap == nil {
		d := dxgi.SWAP_CHAIN_DESC1{
			Width = u32(r.width), Height = u32(r.height), Format = .B8G8R8A8_UNORM, SampleDesc = {Count = 1},
			BufferUsage = {.RENDER_TARGET_OUTPUT}, BufferCount = BUFFERS, Scaling = .NONE, SwapEffect = .FLIP_DISCARD, AlphaMode = .IGNORE,
		}
		hr := gpu.factory->CreateSwapChainForHwnd(gpu.device, r.window, &d, nil, nil, &r.swap)
		if failed(hr, "CreateSwapChainForHwnd") do return hr
		// Alt+Enter belongs to the editor
		_ = gpu.factory->MakeWindowAssociation(r.window, {.NO_ALT_ENTER, .NO_WINDOW_CHANGES})
		r.swap_width, r.swap_height = r.width, r.height
	} else if r.swap_width != r.width || r.swap_height != r.height {
		gpu.ctx->ClearState() // nothing may refer to the old buffers
		drop(&r.target)
		hr := r.swap->ResizeBuffers(0, u32(r.width), u32(r.height), .UNKNOWN, {})
		if failed(hr, "ResizeBuffers") {
			surface_drop(r)
			gpu.ctx->Flush()
			return hr
		}
		r.swap_width, r.swap_height = r.width, r.height
	}
	if r.target == nil {
		buffer: ^d3d11.ITexture2D
		hr := r.swap->GetBuffer(0, d3d11.ITexture2D_UUID, (^rawptr)(&buffer))
		if failed(hr, "IDXGISwapChain::GetBuffer") do return hr
		defer com_release(buffer)
		hr = gpu.device->CreateRenderTargetView(buffer, nil, &r.target)
		if failed(hr, "CreateRenderTargetView") do return hr
	}
	return S_OK
}

@(private = "file")
fill :: proc(slot: Buffer_Slot, items: []$T) -> HRESULT {
	size := len(items) * size_of(T)
	b := &gpu.buffers[slot]
	if b.buffer == nil || b.capacity < size {
		drop(&b.view)
		drop(&b.buffer)
		count := max(len(items) + len(items) / 2, 256)
		b.capacity = 0
		d := d3d11.BUFFER_DESC{
			ByteWidth = u32(count * size_of(T)), Usage = .DYNAMIC, BindFlags = {.SHADER_RESOURCE}, CPUAccessFlags = {.WRITE},
			MiscFlags = {.BUFFER_STRUCTURED}, StructureByteStride = size_of(T),
		}
		if hr := gpu.device->CreateBuffer(&d, nil, &b.buffer); failed(hr, "CreateBuffer") do return hr
		if hr := gpu.device->CreateShaderResourceView(b.buffer, nil, &b.view); failed(hr, "CreateShaderResourceView") do return hr
		b.capacity = count * size_of(T)
	}
	if size == 0 do return S_OK
	mapped: d3d11.MAPPED_SUBRESOURCE
	if hr := gpu.ctx->Map(b.buffer, 0, .WRITE_DISCARD, {}, &mapped); failed(hr, "ID3D11DeviceContext::Map") do return hr
	runtime.mem_copy_non_overlapping(mapped.pData, raw_data(items), size)
	gpu.ctx->Unmap(b.buffer, 0)
	return S_OK
}

@(private = "file")
upload_atlas :: proc(a: ^Atlas, t: ^Atlas_Texture, format: dxgi.FORMAT) -> HRESULT {
	if t.texture == nil || t.pages < len(a.pages) {
		count := max(len(a.pages), 1)
		texture, view := make_texture(format, a.size, a.size, {.SHADER_RESOURCE}, count)
		if texture == nil do return E_OUTOFMEMORY
		for page in 0 ..< t.pages do gpu.ctx->CopySubresourceRegion(texture, u32(page), 0, 0, 0, t.texture, u32(page), nil)
		drop(&t.view)
		drop(&t.texture)
		t^ = {texture, view, count}
	}
	for u in a.uploads {
		box := d3d11.BOX{left = u32(u.x), top = u32(u.y), right = u32(u.x + u.w), bottom = u32(u.y + u.h), back = 1}
		gpu.ctx->UpdateSubresource(t.texture, u32(u.page), &box, &a.bytes[u.offset], u32(u.w * a.bytes_per_pixel), 0)
	}
	atlas_uploads_done(a)
	return S_OK
}

@(private = "file")
layer_drop :: proc(l: ^Layer_Texture) {
	drop(&l.target)
	drop(&l.view)
	drop(&l.texture)
}

// A texture of at least w * h pixels that no other layer of this frame uses; -1 if there is none.
@(private = "file")
layer_texture :: proc(w, h: int) -> int {
	best := -1
	for t, i in gpu.layers {
		if t.used == cache.frame || t.w < w || t.h < h do continue
		if best < 0 || t.w * t.h < gpu.layers[best].w * gpu.layers[best].h do best = i
	}
	if best < 0 {
		l := Layer_Texture{w = min((w + 255) / 256 * 256, MAX_TEXTURE), h = min((h + 255) / 256 * 256, MAX_TEXTURE)}
		l.texture, l.view = make_texture(.B8G8R8A8_UNORM, l.w, l.h, {.SHADER_RESOURCE, .RENDER_TARGET})
		if l.texture == nil do return -1
		if failed(gpu.device->CreateRenderTargetView(l.texture, nil, &l.target), "CreateRenderTargetView") {
			layer_drop(&l)
			return -1
		}
		append(&gpu.layers, l)
		best = len(gpu.layers) - 1
	}
	gpu.layers[best].used = cache.frame
	return best
}

@(private = "file")
draw_layer :: proc(scene: ^Scene, index: int, target: ^d3d11.IRenderTargetView, x, y, w, h: int, clear_color: [4]f32, sources: []^d3d11.IShaderResourceView) {
	IMAGE_SLOT :: 7
	c := gpu.ctx
	// The new target may still be bound as an image from the last frame
	bound := gpu.blank_view
	c->PSSetShaderResources(IMAGE_SLOT, 1, &bound)
	targets := target
	c->OMSetRenderTargets(1, &targets, nil)
	color := clear_color
	c->ClearRenderTargetView(target, &color)
	viewport := d3d11.VIEWPORT{0, 0, f32(w), f32(h), 0, 1}
	c->RSSetViewports(1, &viewport)
	data := [4]f32{f32(x), f32(y), f32(w), f32(h)}
	c->UpdateSubresource(gpu.target_data, 0, nil, &data, 0, 0)
	for b in scene.layers[index].batches {
		image := gpu.blank_view
		if b.layer >= 0 {
			if sources[b.layer] != nil do image = sources[b.layer]
		} else if slot := texture_slot(b.texture); slot != nil && slot.view != nil {
			image = slot.view
		}
		if image != bound {
			c->PSSetShaderResources(IMAGE_SLOT, 1, &image)
			bound = image
		}
		// SV_InstanceID always starts at 0
		first := [4]u32{u32(b.first), 0, 0, 0}
		c->UpdateSubresource(gpu.batch_data, 0, nil, &first, 0, 0)
		c->DrawInstanced(4, u32(b.count), 0, 0)
	}
}

@(private = "file")
set_pipeline :: proc() {
	c := gpu.ctx
	c->IASetInputLayout(nil)
	c->IASetPrimitiveTopology(.TRIANGLESTRIP)
	c->VSSetShader(gpu.vertex, nil, 0)
	c->PSSetShader(gpu.pixel, nil, 0)
	c->RSSetState(gpu.raster)
	c->OMSetBlendState(gpu.blend, nil, max(u32))
	c->PSSetSamplers(0, 1, &gpu.sampler)
	constants := [2]^d3d11.IBuffer{gpu.target_data, gpu.batch_data}
	c->VSSetConstantBuffers(0, 2, &constants[0])
	c->PSSetConstantBuffers(0, 2, &constants[0])
	views: [7]^d3d11.IShaderResourceView
	for b, slot in gpu.buffers do views[int(slot)] = b.view
	views[5], views[6] = gpu.mask.view, gpu.color.view
	c->VSSetShaderResources(0, 5, &views[0])
	c->PSSetShaderResources(0, 7, &views[0])
}

// Draws everything into `target`, which has width * height pixels.
@(private = "file")
render :: proc(target: ^d3d11.IRenderTargetView, commands: []Command, scale: f32, width, height: int, clear_color: Color) -> HRESULT {
	cache.frame += 1
	scene := &gpu.scene
	scene_build(scene, commands, scale, width, height)
	if hr := fill(.Quads, scene.quads[:]); !ok_hr(hr) do return hr
	if hr := fill(.Xforms, scene.xforms[:]); !ok_hr(hr) do return hr
	if hr := fill(.Extra, scene.extra[:]); !ok_hr(hr) do return hr
	if hr := fill(.Clips, scene.clips[:]); !ok_hr(hr) do return hr
	if hr := fill(.Shapes, scene.shapes[:]); !ok_hr(hr) do return hr
	if hr := upload_atlas(&cache.mask, &gpu.mask, .R8_UNORM); !ok_hr(hr) do return hr
	if hr := upload_atlas(&cache.color, &gpu.color, .B8G8R8A8_UNORM); !ok_hr(hr) do return hr
	set_pipeline()

	sources := make([]^d3d11.IShaderResourceView, scene.layer_count, context.temp_allocator)
	for index in scene.order {
		l := &scene.layers[index]
		if l.w <= 0 || l.h <= 0 do continue
		slot := layer_texture(l.w, l.h) // first: it may grow the list, which the index expression would have read already
		if slot < 0 do continue
		t := gpu.layers[slot]
		sources[index] = t.view
		draw_layer(scene, index, t.target, l.x, l.y, t.w, t.h, {}, sources)
	}
	a := clear_color.a
	draw_layer(scene, 0, target, 0, 0, width, height, {clear_color.r * a, clear_color.g * a, clear_color.b * a, a}, sources)

	// Drop layer textures that were not needed for a second or two.
	for i := 0; i < len(gpu.layers); {
		if gpu.layers[i].used + 240 < cache.frame {
			layer_drop(&gpu.layers[i])
			unordered_remove(&gpu.layers, i)
		} else {
			i += 1
		}
	}
	return S_OK
}

// The other windows have lost their pictures with the device. A size that differs a little and then the right one make them draw everything.
@(private = "file")
repaint_later :: proc(w: ^Window_Impl) {
	app_post(w, proc(data: rawptr) {
		w := (^Window_Impl)(data)
		if !window_alive(w) do return
		window_enter(w)
		defer window_leave(w)
		window_dispatch(w, Resize_Event{w.size, w.scale * 1.001})
		window_dispatch(w, Resize_Event{w.size, w.scale})
		if !w.destroyed do window_request_frame(&w.base)
	})
}

// Draws and presents one frame. `synchronous`: inside of a live resize, where the picture must not lag behind the frame.
// Returns false if there was nothing to draw into; the caller should try again on a later frame.
@(private)
surface_present :: proc(r: ^Window_Renderer, commands: []Command, scale: f32, clear_color: Color, synchronous: bool) -> bool {
	context.allocator = app.ctx.allocator
	if r.width <= 0 || r.height <= 0 do return true
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	for _ in 0 ..< 2 {
		if gpu.device == nil && !device_create() do return false
		hr := surface_prepare(r)
		if ok_hr(hr) do hr = render(r.target, commands, scale, r.width, r.height, clear_color)
		if ok_hr(hr) do hr = r.swap->Present(0 if synchronous else 1, {})
		if ok_hr(hr) do return true
		if !is_lost(hr) {
			failed(hr, "drawing")
			return false
		}
		fmt.eprintln("gfx: the graphics device was lost and is made again")
		device_drop()
		for w in app.windows do if &w.surface != r do repaint_later(w)
	}
	return false
}

// Draws the commands into a picture instead of a window: straight RGBA, w * h * 4 bytes. `w` and `h` are device pixels.
renderer_capture :: proc(commands: []Command, w, h: int, scale: f32, clear_color: Color, allocator := context.allocator) -> (rgba: []u8, ok: bool) {
	if w <= 0 || h <= 0 || w > MAX_TEXTURE || h > MAX_TEXTURE do return
	out_allocator := allocator
	context.allocator = app.ctx.allocator
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = out_allocator == context.temp_allocator)
	if gpu.device == nil && !device_create() do return
	texture, view := make_texture(.B8G8R8A8_UNORM, w, h, {.RENDER_TARGET, .SHADER_RESOURCE})
	if texture == nil do return
	defer com_release(texture)
	defer com_release(view)
	target: ^d3d11.IRenderTargetView
	if failed(gpu.device->CreateRenderTargetView(texture, nil, &target), "CreateRenderTargetView") do return
	defer com_release(target)
	if failed(render(target, commands, scale, w, h, clear_color), "drawing") do return

	d := d3d11.TEXTURE2D_DESC{
		Width = u32(w), Height = u32(h), MipLevels = 1, ArraySize = 1, Format = .B8G8R8A8_UNORM, SampleDesc = {Count = 1}, Usage = .STAGING, CPUAccessFlags = {.READ},
	}
	staging: ^d3d11.ITexture2D
	if failed(gpu.device->CreateTexture2D(&d, nil, &staging), "CreateTexture2D") do return
	defer com_release(staging)
	gpu.ctx->CopyResource(staging, texture)
	mapped: d3d11.MAPPED_SUBRESOURCE
	if failed(gpu.ctx->Map(staging, 0, .READ, {}, &mapped), "ID3D11DeviceContext::Map") do return
	defer gpu.ctx->Unmap(staging, 0)
	rgba = make([]u8, w * h * 4, out_allocator)
	for y in 0 ..< h {
		row := ([^]u8)(mapped.pData)[y * int(mapped.RowPitch):][:w * 4]
		for x in 0 ..< w {
			from, to := row[x * 4:][:4], rgba[(y * w + x) * 4:][:4]
			a := u32(from[3])
			to[3] = u8(a)
			if a == 0 do continue
			for c in 0 ..< 3 do to[c] = u8(min(255, (u32(from[2 - c]) * 255 + a / 2) / a))
		}
	}
	return rgba, true
}

// ---- Images

@(private = "file")
texture_slot :: proc(t: Texture) -> ^Texture_Slot {
	if t == 0 || int(t) > len(gpu.textures) do return nil
	slot := &gpu.textures[t - 1]
	return slot if slot.w > 0 else nil
}

@(private = "file")
texture_make :: proc(slot: ^Texture_Slot) -> bool {
	slot.texture, slot.view = make_texture(.R8G8B8A8_UNORM, slot.w, slot.h, {.SHADER_RESOURCE, .RENDER_TARGET}, 0, slot.w > 1 || slot.h > 1)
	if slot.texture == nil do return false
	texture_upload(slot, 0, 0, slot.w, slot.h)
	return true
}

// From the copy in memory.
@(private = "file")
texture_upload :: proc(slot: ^Texture_Slot, x, y, w, h: int) {
	if slot.texture == nil do return
	box := d3d11.BOX{left = u32(x), top = u32(y), right = u32(x + w), bottom = u32(y + h), back = 1}
	gpu.ctx->UpdateSubresource(slot.texture, 0, &box, &slot.pixels[(y * slot.w + x) * 4], u32(slot.w * 4), 0)
	if slot.w > 1 || slot.h > 1 do gpu.ctx->GenerateMips(slot.view)
}

@(private = "file")
texture_store :: proc(slot: ^Texture_Slot, x, y, w, h: int, rgba: []u8) {
	for row in 0 ..< h {
		from, to := rgba[row * w * 4:][:w * 4], slot.pixels[((y + row) * slot.w + x) * 4:][:w * 4]
		for i := 0; i < len(from); i += 4 {
			a := u32(from[i + 3])
			for c in 0 ..< 3 do to[i + c] = u8((u32(from[i + c]) * a + 127) / 255)
			to[i + 3] = u8(a)
		}
	}
}

// `rgba` holds w * h * 4 bytes of straight-alpha sRGB, or nil for a transparent texture. Copied. 0 = failure.
texture_create :: proc(w, h: int, rgba: []u8) -> Texture {
	context.allocator = app.ctx.allocator
	if w <= 0 || h <= 0 || w > MAX_TEXTURE || h > MAX_TEXTURE || (rgba != nil && len(rgba) < w * h * 4) do return 0
	slot := Texture_Slot{w = w, h = h}
	pixels, pixels_error := make([]u8, w * h * 4)
	if pixels_error != nil do return 0
	slot.pixels = pixels
	if rgba != nil do texture_store(&slot, 0, 0, w, h, rgba)
	if gpu.device != nil && !texture_make(&slot) { // without a device: the next one makes it
		delete(pixels)
		return 0
	}
	t, reused := pop_safe(&gpu.free_textures)
	if !reused {
		append(&gpu.textures, Texture_Slot{})
		t = Texture(len(gpu.textures))
	}
	gpu.textures[t - 1] = slot
	return t
}

// Replaces a rectangle of the texture. Frames that were already presented keep the old pixels.
texture_update :: proc(t: Texture, x, y, w, h: int, rgba: []u8) {
	slot := texture_slot(t)
	if slot == nil || x < 0 || y < 0 || w <= 0 || h <= 0 || x + w > slot.w || y + h > slot.h || len(rgba) < w * h * 4 do return
	texture_store(slot, x, y, w, h, rgba)
	texture_upload(slot, x, y, w, h)
}

texture_destroy :: proc(t: Texture) {
	context.allocator = app.ctx.allocator
	slot := texture_slot(t)
	if slot == nil do return
	drop(&slot.view)
	drop(&slot.texture)
	delete(slot.pixels)
	slot^ = {}
	append(&gpu.free_textures, t)
}
