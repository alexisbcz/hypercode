// Metal backend: uploads atlas pixels, renders opacity layers and the window from the quads built by scene.odin.
// One pipeline draws everything; a frame of ordinary editor text and boxes is a single instanced draw call.
package gfx

import "base:runtime"
import "core:fmt"
import NS "core:sys/darwin/Foundation"

foreign import Metal "system:Metal.framework"

@(private = "file", default_calling_convention = "c")
foreign Metal {
	MTLCreateSystemDefaultDevice :: proc() -> id ---
}

@(private = "file") MTLOrigin :: struct { x, y, z: uint }
@(private = "file") MTLSize :: struct { width, height, depth: uint }
@(private = "file") MTLClearColor :: struct { r, g, b, a: f64 }

@(private = "file") PIXEL_R8 :: uint(10)
@(private = "file") PIXEL_RGBA8 :: uint(70)
@(private = "file") PIXEL_BGRA8 :: uint(80)
@(private = "file") USAGE_READ :: uint(1)
@(private = "file") USAGE_TARGET :: uint(4)
@(private = "file") STORAGE_PRIVATE :: uint(2)
@(private = "file") SHARED_WRITE_COMBINED :: uint(1)
@(private = "file") TRIANGLE_STRIP :: uint(4)
@(private = "file") FRAMES :: 3

// Buffer indices of the shaders; the pass data (1) is set inline.
@(private = "file")
Buffer_Slot :: enum { Quads = 0, Xforms = 2, Extra = 3, Clips = 4, Shapes = 5, Staging = 6 }

@(private = "file")
Frame_Buffers :: #sparse [Buffer_Slot]struct { buffer: id, capacity: int }

@(private)
Window_Renderer :: struct {
	layer:     id, // CAMetalLayer, owned
	frames:    [FRAMES]Frame_Buffers,
	next:      int,
	semaphore: rawptr,
	completed: id, // block that signals the semaphore
	width, height: int,
}

@(private = "file")
Texture_Slot :: struct { texture: id, w, h: int }
@(private = "file")
Layer_Texture :: struct { texture: id, w, h: int, used: u64 }

@(private = "file")
Gpu :: struct {
	device, queue, pipeline: id,
	mask, color:             id, // 2D array textures
	mask_pages, color_pages: int,
	blank:                   id, // bound where a batch samples no image
	textures:                [dynamic]Texture_Slot,
	free_textures:           [dynamic]Texture,
	layers:                  [dynamic]Layer_Texture,
	scene:                   Scene,
}
@(private = "file")
gpu: Gpu

@(private = "file")
error_text :: proc(error: id) -> string {
	return string_from_ns(send(id, error, "localizedDescription")) if error != nil else "unknown error"
}

@(private)
renderer_init :: proc() -> bool {
	autorelease_pool()
	gpu.device = MTLCreateSystemDefaultDevice()
	if gpu.device == nil {
		fmt.eprintln("gfx: no Metal device")
		return false
	}
	gpu.queue = send(id, gpu.device, "newCommandQueue")
	error: id
	library := send(id, gpu.device, "newLibraryWithSource:options:error:", ns_string(SHADER_SOURCE), id(nil), &error)
	if library == nil {
		fmt.eprintln("gfx: shader compilation failed:", error_text(error))
		return false
	}
	defer release(library)
	vertex := send(id, library, "newFunctionWithName:", ns_string("quad_vertex"))
	fragment := send(id, library, "newFunctionWithName:", ns_string("quad_fragment"))
	defer release(vertex)
	defer release(fragment)
	descriptor := new_object("MTLRenderPipelineDescriptor")
	defer release(descriptor)
	send(nil, descriptor, "setVertexFunction:", vertex)
	send(nil, descriptor, "setFragmentFunction:", fragment)
	target := send(id, send(id, descriptor, "colorAttachments"), "objectAtIndexedSubscript:", uint(0))
	send(nil, target, "setPixelFormat:", PIXEL_BGRA8)
	send(nil, target, "setBlendingEnabled:", YES)
	ONE, ONE_MINUS_SOURCE_ALPHA :: uint(1), uint(5)
	send(nil, target, "setSourceRGBBlendFactor:", ONE)
	send(nil, target, "setSourceAlphaBlendFactor:", ONE)
	send(nil, target, "setDestinationRGBBlendFactor:", ONE_MINUS_SOURCE_ALPHA)
	send(nil, target, "setDestinationAlphaBlendFactor:", ONE_MINUS_SOURCE_ALPHA)
	gpu.pipeline = send(id, gpu.device, "newRenderPipelineStateWithDescriptor:error:", descriptor, &error)
	if gpu.pipeline == nil {
		fmt.eprintln("gfx: pipeline creation failed:", error_text(error))
		return false
	}
	gpu.blank = make_texture(PIXEL_BGRA8, 1, 1, USAGE_READ)
	cache_init()
	return true
}

@(private = "file")
make_texture :: proc(format: uint, w, h: int, usage: uint, pages := 0, mipmapped := false) -> id {
	d := send(id, class("MTLTextureDescriptor"), "texture2DDescriptorWithPixelFormat:width:height:mipmapped:", format, uint(w), uint(h), mipmapped)
	send(nil, d, "setUsage:", usage)
	send(nil, d, "setStorageMode:", STORAGE_PRIVATE)
	if pages > 0 {
		TYPE_2D_ARRAY :: uint(3)
		send(nil, d, "setTextureType:", TYPE_2D_ARRAY)
		send(nil, d, "setArrayLength:", uint(pages))
	}
	return send(id, gpu.device, "newTextureWithDescriptor:", d)
}

// ---- Window surfaces

@(private)
surface_create :: proc() -> (r: Window_Renderer) {
	context.allocator = app.ctx.allocator
	r.layer = new_object("CAMetalLayer")
	send(nil, r.layer, "setDevice:", gpu.device)
	send(nil, r.layer, "setPixelFormat:", PIXEL_BGRA8)
	send(nil, r.layer, "setFramebufferOnly:", YES)
	send(nil, r.layer, "setMaximumDrawableCount:", uint(FRAMES))
	send(nil, r.layer, "setOpaque:", YES)
	space := CGColorSpaceCreateWithName(kCGColorSpaceSRGB)
	send(nil, r.layer, "setColorspace:", space)
	CFRelease(space)
	r.semaphore = dispatch_semaphore_create(FRAMES)
	r.completed = id(NS.Block_createGlobalWithParam(r.semaphore, proc "c" (semaphore: rawptr, _: rawptr) {
		dispatch_semaphore_signal(semaphore)
	}))
	return
}

@(private)
surface_resize :: proc(r: ^Window_Renderer, size: Vec2, scale: f32) {
	r.width, r.height = int(size.x * scale + 0.5), int(size.y * scale + 0.5)
	send(nil, r.layer, "setContentsScale:", f64(scale))
	if r.width > 0 && r.height > 0 do send(nil, r.layer, "setDrawableSize:", NSSize{f64(r.width), f64(r.height)})
}

@(private)
surface_destroy :: proc(r: ^Window_Renderer) {
	// After this no completion handler is pending. A semaphore must not be released below its initial value.
	for _ in 0 ..< FRAMES do dispatch_semaphore_wait(r.semaphore, DISPATCH_TIME_FOREVER)
	for _ in 0 ..< FRAMES do dispatch_semaphore_signal(r.semaphore)
	dispatch_release(r.semaphore)
	for &frame in r.frames do for slot in frame do release(slot.buffer)
	free(r.completed)
	release(r.layer)
	r^ = {}
}

@(private = "file")
fill :: proc(frame: ^Frame_Buffers, slot: Buffer_Slot, items: []$T) {
	size := len(items) * size_of(T)
	b := &frame[slot]
	if b.buffer == nil || b.capacity < size {
		release(b.buffer)
		b.capacity = max(size + size / 2, 4096)
		b.buffer = send(id, gpu.device, "newBufferWithLength:options:", uint(b.capacity), SHARED_WRITE_COMBINED)
	}
	if size > 0 do runtime.mem_copy_non_overlapping(send(rawptr, b.buffer, "contents"), raw_data(items), size)
}

@(private = "file")
copy_to_texture :: proc(blit, buffer: id, offset, stride: int, w, h: int, texture: id, page, x, y: int) {
	send(
		nil, blit,
		"copyFromBuffer:sourceOffset:sourceBytesPerRow:sourceBytesPerImage:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:",
		buffer, uint(offset), uint(stride), uint(stride * h), MTLSize{uint(w), uint(h), 1},
		texture, uint(page), uint(0), MTLOrigin{uint(x), uint(y), 0},
	)
}

@(private = "file")
upload_atlas :: proc(blit, staging: id, base: int, a: ^Atlas, texture: ^id, pages: ^int, format: uint) {
	if texture^ == nil || pages^ < len(a.pages) {
		count := max(len(a.pages), 1)
		bigger := make_texture(format, a.size, a.size, USAGE_READ, count)
		if texture^ != nil {
			send(
				nil, blit, "copyFromTexture:sourceSlice:sourceLevel:toTexture:destinationSlice:destinationLevel:sliceCount:levelCount:",
				texture^, uint(0), uint(0), bigger, uint(0), uint(0), uint(pages^), uint(1),
			)
			release(texture^) // command buffers in flight keep it alive
		}
		texture^ = bigger
		pages^ = count
	}
	for u in a.uploads do copy_to_texture(blit, staging, base + u.offset, u.w * a.bytes_per_pixel, u.w, u.h, texture^, u.page, u.x, u.y)
	atlas_uploads_done(a)
}

// A cleared texture of at least w * h pixels that no other layer of this frame uses.
@(private = "file")
layer_texture :: proc(w, h: int) -> int {
	best := -1
	for t, i in gpu.layers {
		if t.used == cache.frame || t.w < w || t.h < h do continue
		if best < 0 || t.w * t.h < gpu.layers[best].w * gpu.layers[best].h do best = i
	}
	if best < 0 {
		rw, rh := (w + 255) / 256 * 256, (h + 255) / 256 * 256
		append(&gpu.layers, Layer_Texture{make_texture(PIXEL_BGRA8, rw, rh, USAGE_READ | USAGE_TARGET), rw, rh, 0})
		best = len(gpu.layers) - 1
	}
	gpu.layers[best].used = cache.frame
	return best
}

@(private = "file")
draw_layer :: proc(commands: id, frame: ^Frame_Buffers, scene: ^Scene, index: int, target: id, x, y, w, h: int, clear_color: [4]f32, sources: []id) {
	LOAD_CLEAR, STORE :: uint(2), uint(1)
	pass := send(id, class("MTLRenderPassDescriptor"), "renderPassDescriptor")
	attachment := send(id, send(id, pass, "colorAttachments"), "objectAtIndexedSubscript:", uint(0))
	send(nil, attachment, "setTexture:", target)
	send(nil, attachment, "setLoadAction:", LOAD_CLEAR)
	send(nil, attachment, "setStoreAction:", STORE)
	send(nil, attachment, "setClearColor:", MTLClearColor{f64(clear_color.r), f64(clear_color.g), f64(clear_color.b), f64(clear_color.a)})
	encoder := send(id, commands, "renderCommandEncoderWithDescriptor:", pass)
	send(nil, encoder, "setRenderPipelineState:", gpu.pipeline)
	data := [4]f32{f32(x), f32(y), f32(w), f32(h)}
	send(nil, encoder, "setVertexBytes:length:atIndex:", rawptr(&data), uint(size_of(data)), uint(1))
	send(nil, encoder, "setFragmentBytes:length:atIndex:", rawptr(&data), uint(size_of(data)), uint(1))
	for slot in ([3]Buffer_Slot{.Quads, .Xforms, .Extra}) {
		send(nil, encoder, "setVertexBuffer:offset:atIndex:", frame[slot].buffer, uint(0), uint(slot))
	}
	for slot in ([4]Buffer_Slot{.Quads, .Extra, .Clips, .Shapes}) {
		send(nil, encoder, "setFragmentBuffer:offset:atIndex:", frame[slot].buffer, uint(0), uint(slot))
	}
	send(nil, encoder, "setFragmentTexture:atIndex:", gpu.mask, uint(0))
	send(nil, encoder, "setFragmentTexture:atIndex:", gpu.color, uint(1))
	bound: id
	for b in scene.layers[index].batches {
		image := gpu.blank
		if b.layer >= 0 {
			image = sources[b.layer]
		} else if slot := texture_slot(b.texture); slot != nil {
			image = slot.texture
		}
		if image != bound {
			send(nil, encoder, "setFragmentTexture:atIndex:", image, uint(2))
			bound = image
		}
		send(
			nil, encoder, "drawPrimitives:vertexStart:vertexCount:instanceCount:baseInstance:",
			TRIANGLE_STRIP, uint(0), uint(4), uint(b.count), uint(b.first),
		)
	}
	send(nil, encoder, "endEncoding")
}

// Draws and presents one frame. `synchronous` ties it to the current Core Animation transaction (live resize).
// Returns false if there was nothing to draw into; the caller should try again on a later frame.
@(private)
surface_present :: proc(r: ^Window_Renderer, commands: []Command, scale: f32, clear_color: Color, synchronous: bool) -> bool {
	context.allocator = app.ctx.allocator
	if r.width <= 0 || r.height <= 0 do return true
	autorelease_pool()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	dispatch_semaphore_wait(r.semaphore, DISPATCH_TIME_FOREVER)
	drawable := send(id, r.layer, "nextDrawable")
	if drawable == nil {
		dispatch_semaphore_signal(r.semaphore)
		return false
	}
	target := send(id, drawable, "texture")
	// The drawable can lag behind a resize by one frame; draw for the size it really has.
	width, height := int(send(uint, target, "width")), int(send(uint, target, "height"))

	cache.frame += 1
	scene := &gpu.scene
	scene_build(scene, commands, scale, width, height)

	frame := &r.frames[r.next]
	r.next = (r.next + 1) % FRAMES
	fill(frame, .Quads, scene.quads[:])
	fill(frame, .Xforms, scene.xforms[:])
	fill(frame, .Extra, scene.extra[:])
	fill(frame, .Clips, scene.clips[:])
	fill(frame, .Shapes, scene.shapes[:])

	buffer := send(id, gpu.queue, "commandBuffer")
	send(nil, buffer, "addCompletedHandler:", r.completed)

	mask, color := &cache.mask, &cache.color
	if len(mask.uploads) + len(color.uploads) > 0 || gpu.mask == nil || gpu.color == nil {
		color_base := len(mask.bytes) // a multiple of 16
		append(&mask.bytes, ..color.bytes[:])
		fill(frame, .Staging, mask.bytes[:])
		blit := send(id, buffer, "blitCommandEncoder")
		staging := frame[.Staging].buffer
		upload_atlas(blit, staging, 0, mask, &gpu.mask, &gpu.mask_pages, PIXEL_R8)
		upload_atlas(blit, staging, color_base, color, &gpu.color, &gpu.color_pages, PIXEL_BGRA8)
		send(nil, blit, "endEncoding")
	}

	sources := make([]id, scene.layer_count, context.temp_allocator)
	for index in scene.order {
		l := &scene.layers[index]
		slot := layer_texture(l.w, l.h) // first: it may grow the list, which the index expression would have read already
		t := gpu.layers[slot]
		sources[index] = t.texture
		draw_layer(buffer, frame, scene, index, t.texture, l.x, l.y, t.w, t.h, {}, sources)
	}
	a := clear_color.a
	draw_layer(buffer, frame, scene, 0, target, 0, 0, width, height, {clear_color.r * a, clear_color.g * a, clear_color.b * a, a}, sources)

	if synchronous {
		send(nil, buffer, "commit")
		send(nil, buffer, "waitUntilScheduled")
		send(nil, drawable, "present")
	} else {
		send(nil, buffer, "presentDrawable:", drawable)
		send(nil, buffer, "commit")
	}

	// Drop layer textures that were not needed for a second or two.
	for i := 0; i < len(gpu.layers); {
		if gpu.layers[i].used + 240 < cache.frame {
			release(gpu.layers[i].texture)
			unordered_remove(&gpu.layers, i)
		} else {
			i += 1
		}
	}
	return true
}

// ---- Images

@(private = "file")
texture_slot :: proc(t: Texture) -> ^Texture_Slot {
	if t == 0 || int(t) > len(gpu.textures) do return nil
	slot := &gpu.textures[t - 1]
	return slot if slot.texture != nil else nil
}

@(private = "file")
texture_upload :: proc(slot: ^Texture_Slot, x, y, w, h: int, rgba: []u8) {
	autorelease_pool()
	size := w * h * 4
	staging := send(id, gpu.device, "newBufferWithLength:options:", uint(size), uint(0))
	if staging == nil do return
	defer release(staging) // the command buffer retains it
	pixels := send([^]u8, staging, "contents")[:size]
	if len(rgba) < size {
		runtime.mem_zero(raw_data(pixels), size)
	} else {
		for i := 0; i < size; i += 4 {
			a := u32(rgba[i + 3])
			for c in 0 ..< 3 do pixels[i + c] = u8((u32(rgba[i + c]) * a + 127) / 255)
			pixels[i + 3] = u8(a)
		}
	}
	buffer := send(id, gpu.queue, "commandBuffer")
	blit := send(id, buffer, "blitCommandEncoder")
	copy_to_texture(blit, staging, 0, w * 4, w, h, slot.texture, 0, x, y)
	if send(uint, slot.texture, "mipmapLevelCount") > 1 do send(nil, blit, "generateMipmapsForTexture:", slot.texture)
	send(nil, blit, "endEncoding")
	send(nil, buffer, "commit")
}

// `rgba` holds w * h * 4 bytes of straight-alpha sRGB, or nil for a transparent texture. Copied. 0 = failure.
texture_create :: proc(w, h: int, rgba: []u8) -> Texture {
	context.allocator = app.ctx.allocator
	if w <= 0 || h <= 0 || w > 16384 || h > 16384 || (rgba != nil && len(rgba) < w * h * 4) do return 0
	autorelease_pool()
	texture := make_texture(PIXEL_RGBA8, w, h, USAGE_READ | USAGE_TARGET, 0, w > 1 || h > 1)
	if texture == nil do return 0
	t, reused := pop_safe(&gpu.free_textures)
	if !reused {
		append(&gpu.textures, Texture_Slot{})
		t = Texture(len(gpu.textures))
	}
	slot := &gpu.textures[t - 1]
	slot^ = {texture, w, h}
	texture_upload(slot, 0, 0, w, h, rgba)
	return t
}

// Replaces a rectangle of the texture. Frames that were already presented keep the old pixels.
texture_update :: proc(t: Texture, x, y, w, h: int, rgba: []u8) {
	slot := texture_slot(t)
	if slot == nil || x < 0 || y < 0 || w <= 0 || h <= 0 || x + w > slot.w || y + h > slot.h || len(rgba) < w * h * 4 do return
	texture_upload(slot, x, y, w, h, rgba)
}

texture_destroy :: proc(t: Texture) {
	context.allocator = app.ctx.allocator
	slot := texture_slot(t)
	if slot == nil do return
	release(slot.texture)
	slot^ = {}
	append(&gpu.free_textures, t)
}
