// OpenGL 3.3 backend: uploads atlas pixels, renders opacity layers and the window from the quads built by scene.odin.
// One program draws everything; a frame of ordinary editor text and boxes is a single instanced draw call. All windows share one context.
package gfx

import "base:runtime"
import "core:fmt"
import gl "vendor:OpenGL"
import sdl "vendor:sdl3"

// Texture units; the buffer textures come first.
@(private = "file")
Unit :: enum u32 { Xforms, Extra, Clips, Shapes, Masks, Colors, Image }

@(private = "file")
Buffer_Texture :: struct { buffer, texture: u32 }

@(private)
Window_Renderer :: struct {
	window:        ^sdl.Window, // borrowed
	width, height: int,
	interval:      i32,
	backup:        Layer_Texture, // X11 without a compositor forgets what is covered: the last frame, to show it again
}

@(private = "file")
Texture_Slot :: struct { texture: u32, w, h: int }
@(private)
Layer_Texture :: struct { texture, framebuffer: u32, w, h: int, used: u64 }

@(private = "file")
Gpu :: struct {
	ctx:                     sdl.GLContext,
	hidden:                  ^sdl.Window, // keeps the context usable without any window of ours
	program, vertex_array:   u32,
	pass, flip:              i32, // uniform locations
	quads:                   u32,
	tables:                  [4]Buffer_Texture, // Xforms ..= Shapes
	mask, color:             u32, // 2D array textures
	mask_pages, color_pages: int,
	blank:                   u32, // bound where a batch samples no image
	copy_framebuffer:        u32,
	textures:                [dynamic]Texture_Slot,
	free_textures:           [dynamic]Texture,
	layers:                  [dynamic]Layer_Texture,
	scene:                   Scene,
}
@(private = "file")
gpu: Gpu

@(private = "file")
compile :: proc(kind: u32, source: string) -> (shader: u32, ok: bool) {
	shader = gl.CreateShader(kind)
	text, length := cstring(raw_data(source)), i32(len(source))
	gl.ShaderSource(shader, 1, &text, &length)
	gl.CompileShader(shader)
	status: i32
	gl.GetShaderiv(shader, gl.COMPILE_STATUS, &status)
	if status == 0 {
		message: [2048]u8
		n: i32
		gl.GetShaderInfoLog(shader, len(message), &n, &message[0])
		fmt.eprintln("gfx: shader compilation failed:", string(message[:n]))
		return shader, false
	}
	return shader, true
}

@(private)
renderer_set_attributes :: proc() {
	sdl.GL_SetAttribute(.CONTEXT_MAJOR_VERSION, 3)
	sdl.GL_SetAttribute(.CONTEXT_MINOR_VERSION, 3)
	sdl.GL_SetAttribute(.CONTEXT_PROFILE_MASK, i32(sdl.GL_CONTEXT_PROFILE_CORE))
	sdl.GL_SetAttribute(.DOUBLEBUFFER, 1)
	sdl.GL_SetAttribute(.DEPTH_SIZE, 0)
	sdl.GL_SetAttribute(.STENCIL_SIZE, 0)
	sdl.GL_SetAttribute(.RED_SIZE, 8)
	sdl.GL_SetAttribute(.GREEN_SIZE, 8)
	sdl.GL_SetAttribute(.BLUE_SIZE, 8)
	sdl.GL_SetAttribute(.ALPHA_SIZE, 0)
	sdl.GL_SetAttribute(.FRAMEBUFFER_SRGB_CAPABLE, 0) // SDL 3.4 insists on one by default, and not every X server has it
}

@(private)
renderer_init :: proc() -> bool {
	renderer_set_attributes()
	gpu.hidden = sdl.CreateWindow("", 16, 16, {.OPENGL, .HIDDEN, .UTILITY})
	if gpu.hidden != nil do gpu.ctx = sdl.GL_CreateContext(gpu.hidden)
	if gpu.ctx == nil {
		fmt.eprintln("gfx: no OpenGL 3.3:", sdl.GetError())
		return false
	}
	gl.load_up_to(3, 3, proc(p: rawptr, name: cstring) {(^rawptr)(p)^ = rawptr(sdl.GL_GetProcAddress(name))})
	if gl.CreateShader == nil || gl.TexBuffer == nil || gl.VertexAttribDivisor == nil do return false

	vertex := compile(gl.VERTEX_SHADER, VERTEX_SOURCE) or_return
	fragment := compile(gl.FRAGMENT_SHADER, FRAGMENT_SOURCE) or_return
	gpu.program = gl.CreateProgram()
	gl.AttachShader(gpu.program, vertex)
	gl.AttachShader(gpu.program, fragment)
	gl.LinkProgram(gpu.program)
	gl.DeleteShader(vertex)
	gl.DeleteShader(fragment)
	status: i32
	gl.GetProgramiv(gpu.program, gl.LINK_STATUS, &status)
	if status == 0 {
		message: [2048]u8
		n: i32
		gl.GetProgramInfoLog(gpu.program, len(message), &n, &message[0])
		fmt.eprintln("gfx: shader linking failed:", string(message[:n]))
		return false
	}
	gl.UseProgram(gpu.program)
	names := [Unit]cstring{.Xforms = "u_xforms", .Extra = "u_extra", .Clips = "u_clips", .Shapes = "u_shapes", .Masks = "u_masks", .Colors = "u_colors", .Image = "u_image"}
	for name, unit in names do gl.Uniform1i(gl.GetUniformLocation(gpu.program, name), i32(unit))
	gpu.pass = gl.GetUniformLocation(gpu.program, "u_pass")
	gpu.flip = gl.GetUniformLocation(gpu.program, "u_flip")

	gl.GenVertexArrays(1, &gpu.vertex_array)
	gl.BindVertexArray(gpu.vertex_array)
	gl.GenBuffers(1, &gpu.quads)
	for i in u32(0) ..< 4 {
		gl.EnableVertexAttribArray(i)
		gl.VertexAttribDivisor(i, 1)
	}
	for &table in gpu.tables {
		gl.GenBuffers(1, &table.buffer)
		gl.GenTextures(1, &table.texture)
	}
	gl.GenFramebuffers(1, &gpu.copy_framebuffer)
	gl.PixelStorei(gl.UNPACK_ALIGNMENT, 1)
	gpu.blank = make_texture(1, 1)
	cache_init()
	return true
}

@(private)
renderer_destroy :: proc() {
	if gpu.ctx != nil do sdl.GL_DestroyContext(gpu.ctx)
	if gpu.hidden != nil do sdl.DestroyWindow(gpu.hidden)
	gpu.ctx, gpu.hidden = nil, nil
}

@(private = "file")
set_sampling :: proc(target: u32, mipmapped := false) {
	gl.TexParameteri(target, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR if mipmapped else gl.LINEAR)
	gl.TexParameteri(target, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
	gl.TexParameteri(target, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
	gl.TexParameteri(target, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
	if !mipmapped do gl.TexParameteri(target, gl.TEXTURE_MAX_LEVEL, 0)
}

// Leaves the texture bound at the image unit.
@(private = "file")
make_texture :: proc(w, h: int, mipmapped := false) -> u32 {
	texture: u32
	gl.GenTextures(1, &texture)
	gl.ActiveTexture(gl.TEXTURE0 + u32(Unit.Image))
	gl.BindTexture(gl.TEXTURE_2D, texture)
	gl.TexImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, i32(w), i32(h), 0, gl.RGBA, gl.UNSIGNED_BYTE, nil)
	set_sampling(gl.TEXTURE_2D, mipmapped)
	return texture
}

@(private = "file")
make_current :: proc(window: ^sdl.Window = nil) -> bool {
	target := window if window != nil else gpu.hidden
	if sdl.GL_GetCurrentContext() == gpu.ctx && (window == nil || sdl.GL_GetCurrentWindow() == target) do return true
	return sdl.GL_MakeCurrent(target, gpu.ctx)
}

// ---- Window surfaces

@(private)
surface_create :: proc(window: ^sdl.Window) -> Window_Renderer { return {window = window, interval = -2} }

@(private)
surface_resize :: proc(r: ^Window_Renderer, width, height: int) { r.width, r.height = width, height }

@(private)
surface_destroy :: proc(r: ^Window_Renderer) {
	// A context must not stay current on a window that goes away
	if gpu.ctx != nil && sdl.GL_GetCurrentWindow() == r.window do sdl.GL_MakeCurrent(gpu.hidden, gpu.ctx)
	backup_free(r)
	r^ = {}
}

@(private = "file")
backup_free :: proc(r: ^Window_Renderer) {
	if r.backup.texture == 0 || !make_current() do return
	gl.DeleteFramebuffers(1, &r.backup.framebuffer)
	gl.DeleteTextures(1, &r.backup.texture)
	r.backup = {}
}

// Copies the frame that is about to be shown.
@(private = "file")
backup_store :: proc(r: ^Window_Renderer) {
	if r.backup.w != r.width || r.backup.h != r.height {
		backup_free(r)
		r.backup = new_layer(r.width, r.height)
	}
	gl.BindFramebuffer(gl.READ_FRAMEBUFFER, 0)
	gl.BindFramebuffer(gl.DRAW_FRAMEBUFFER, r.backup.framebuffer)
	gl.BlitFramebuffer(0, 0, i32(r.width), i32(r.height), 0, 0, i32(r.width), i32(r.height), gl.COLOR_BUFFER_BIT, gl.NEAREST)
	gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
}

// Shows the last frame again.
@(private)
surface_repair :: proc(r: ^Window_Renderer) {
	if r.backup.texture == 0 || r.backup.w != r.width || r.backup.h != r.height || !make_current(r.window) do return
	gl.BindFramebuffer(gl.READ_FRAMEBUFFER, r.backup.framebuffer)
	gl.BindFramebuffer(gl.DRAW_FRAMEBUFFER, 0)
	gl.BlitFramebuffer(0, 0, i32(r.width), i32(r.height), 0, 0, i32(r.width), i32(r.height), gl.COLOR_BUFFER_BIT, gl.NEAREST)
	gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
	sdl.GL_SwapWindow(r.window)
}

@(private = "file")
fill :: proc(unit: Unit, format: u32, items: []$T) {
	table := &gpu.tables[unit]
	gl.BindBuffer(gl.TEXTURE_BUFFER, table.buffer)
	gl.BufferData(gl.TEXTURE_BUFFER, max(len(items) * size_of(T), 16), raw_data(items), gl.STREAM_DRAW)
	gl.ActiveTexture(gl.TEXTURE0 + u32(unit))
	gl.BindTexture(gl.TEXTURE_BUFFER, table.texture)
	gl.TexBuffer(gl.TEXTURE_BUFFER, format, table.buffer)
}

@(private = "file")
upload_atlas :: proc(a: ^Atlas, texture: ^u32, pages: ^int, unit: Unit, internal: i32, format: u32) {
	gl.ActiveTexture(gl.TEXTURE0 + u32(unit))
	gl.BindTexture(gl.TEXTURE_2D_ARRAY, texture^)
	if texture^ == 0 || pages^ < len(a.pages) {
		count := max(len(a.pages), 1)
		bigger: u32
		gl.GenTextures(1, &bigger)
		gl.BindTexture(gl.TEXTURE_2D_ARRAY, bigger)
		gl.TexImage3D(gl.TEXTURE_2D_ARRAY, 0, internal, i32(a.size), i32(a.size), i32(count), 0, format, gl.UNSIGNED_BYTE, nil)
		set_sampling(gl.TEXTURE_2D_ARRAY)
		if texture^ != 0 {
			gl.BindFramebuffer(gl.READ_FRAMEBUFFER, gpu.copy_framebuffer)
			for page in 0 ..< pages^ {
				gl.FramebufferTextureLayer(gl.READ_FRAMEBUFFER, gl.COLOR_ATTACHMENT0, texture^, 0, i32(page))
				gl.CopyTexSubImage3D(gl.TEXTURE_2D_ARRAY, 0, 0, 0, i32(page), 0, 0, i32(a.size), i32(a.size))
			}
			gl.FramebufferTextureLayer(gl.READ_FRAMEBUFFER, gl.COLOR_ATTACHMENT0, 0, 0, 0)
			gl.BindFramebuffer(gl.READ_FRAMEBUFFER, 0)
			gl.DeleteTextures(1, texture)
		}
		texture^ = bigger
		pages^ = count
	}
	for u in a.uploads {
		gl.TexSubImage3D(gl.TEXTURE_2D_ARRAY, 0, i32(u.x), i32(u.y), i32(u.page), i32(u.w), i32(u.h), 1, format, gl.UNSIGNED_BYTE, raw_data(a.bytes[u.offset:]))
	}
	atlas_uploads_done(a)
}

@(private = "file")
new_layer :: proc(w, h: int) -> Layer_Texture {
	t := Layer_Texture{texture = make_texture(w, h), w = w, h = h}
	gl.GenFramebuffers(1, &t.framebuffer)
	gl.BindFramebuffer(gl.FRAMEBUFFER, t.framebuffer)
	gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, t.texture, 0)
	return t
}

// A texture of at least w * h pixels that no other layer of this frame uses.
@(private = "file")
layer_texture :: proc(w, h: int) -> int {
	best := -1
	for t, i in gpu.layers {
		if t.used == cache.frame || t.w < w || t.h < h do continue
		if best < 0 || t.w * t.h < gpu.layers[best].w * gpu.layers[best].h do best = i
	}
	if best < 0 {
		rw, rh := (w + 255) / 256 * 256, (h + 255) / 256 * 256
		append(&gpu.layers, new_layer(rw, rh))
		best = len(gpu.layers) - 1
	}
	gpu.layers[best].used = cache.frame
	return best
}

@(private = "file")
draw_layer :: proc(scene: ^Scene, index: int, framebuffer: u32, x, y, w, h: int, clear_color: [4]f32, sources: []u32) {
	gl.BindFramebuffer(gl.FRAMEBUFFER, framebuffer)
	gl.Viewport(0, 0, i32(w), i32(h))
	gl.ClearColor(clear_color.r, clear_color.g, clear_color.b, clear_color.a)
	gl.Clear(gl.COLOR_BUFFER_BIT)
	gl.Uniform4f(gpu.pass, f32(x), f32(y), f32(w), f32(h))
	gl.Uniform1f(gpu.flip, 1 if framebuffer == 0 else -1)
	gl.ActiveTexture(gl.TEXTURE0 + u32(Unit.Image))
	bound := max(u32)
	for b in scene.layers[index].batches {
		image := gpu.blank
		if b.layer >= 0 {
			image = sources[b.layer]
		} else if slot := texture_slot(b.texture); slot != nil {
			image = slot.texture
		}
		if image != bound {
			gl.BindTexture(gl.TEXTURE_2D, image)
			bound = image
		}
		// OpenGL 3.3 has no base instance: the attributes start at the first quad of the batch instead
		base := uintptr(b.first * size_of(Quad))
		gl.VertexAttribPointer(0, 4, gl.FLOAT, false, size_of(Quad), base + offset_of(Quad, rect))
		gl.VertexAttribPointer(1, 4, gl.FLOAT, false, size_of(Quad), base + offset_of(Quad, uv))
		gl.VertexAttribPointer(2, 4, gl.FLOAT, false, size_of(Quad), base + offset_of(Quad, color))
		gl.VertexAttribIPointer(3, 4, gl.UNSIGNED_INT, size_of(Quad), base + offset_of(Quad, kind))
		gl.DrawArraysInstanced(gl.TRIANGLE_STRIP, 0, 4, i32(b.count))
	}
}

// Draws and presents one frame. `wait` ties it to the refresh of the display.
// Returns false if there was nothing to draw into; the caller should try again on a later frame.
@(private)
surface_present :: proc(r: ^Window_Renderer, commands: []Command, scale: f32, clear_color: Color, wait: bool) -> bool {
	context.allocator = app.ctx.allocator
	if r.width <= 0 || r.height <= 0 do return true
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if !make_current(r.window) do return false
	interval: i32 = 1 if wait else 0
	if r.interval != interval {
		sdl.GL_SetSwapInterval(interval)
		r.interval = interval
	}

	cache.frame += 1
	scene := &gpu.scene
	scene_build(scene, commands, scale, r.width, r.height)

	gl.UseProgram(gpu.program)
	gl.BindVertexArray(gpu.vertex_array)
	gl.Disable(gl.DEPTH_TEST)
	gl.Disable(gl.SCISSOR_TEST)
	gl.Disable(gl.CULL_FACE)
	gl.Disable(gl.DITHER)
	gl.Enable(gl.BLEND)
	gl.BlendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA)
	fill(.Xforms, gl.RGBA32F, scene.xforms[:])
	fill(.Extra, gl.RGBA32F, scene.extra[:])
	fill(.Clips, gl.RGBA32UI, scene.clips[:])
	fill(.Shapes, gl.RGBA32UI, scene.shapes[:])
	gl.BindBuffer(gl.ARRAY_BUFFER, gpu.quads)
	gl.BufferData(gl.ARRAY_BUFFER, len(scene.quads) * size_of(Quad), raw_data(scene.quads), gl.STREAM_DRAW)
	upload_atlas(&cache.mask, &gpu.mask, &gpu.mask_pages, .Masks, gl.R8, gl.RED)
	upload_atlas(&cache.color, &gpu.color, &gpu.color_pages, .Colors, gl.RGBA8, gl.BGRA)

	sources := make([]u32, scene.layer_count, context.temp_allocator)
	for index in scene.order {
		l := &scene.layers[index]
		slot := layer_texture(l.w, l.h) // first: it may grow the list, which the index expression would have read already
		t := gpu.layers[slot]
		sources[index] = t.texture
		draw_layer(scene, index, t.framebuffer, l.x, l.y, t.w, t.h, {}, sources)
	}
	a := clear_color.a
	draw_layer(scene, 0, 0, 0, 0, r.width, r.height, {clear_color.r * a, clear_color.g * a, clear_color.b * a, a}, sources)
	if app.x11 do backup_store(r)
	sdl.GL_SwapWindow(r.window)

	// Drop layer textures that were not needed for a second or two.
	for i := 0; i < len(gpu.layers); {
		if gpu.layers[i].used + 240 < cache.frame {
			gl.DeleteFramebuffers(1, &gpu.layers[i].framebuffer)
			gl.DeleteTextures(1, &gpu.layers[i].texture)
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
	return slot if slot.texture != 0 else nil
}

@(private = "file")
texture_upload :: proc(slot: ^Texture_Slot, x, y, w, h: int, rgba: []u8) {
	size := w * h * 4
	pixels := make([]u8, size, app.ctx.allocator)
	defer delete(pixels, app.ctx.allocator)
	if len(rgba) >= size do for i := 0; i < size; i += 4 {
		a := u32(rgba[i + 3])
		for c in 0 ..< 3 do pixels[i + c] = u8((u32(rgba[i + c]) * a + 127) / 255)
		pixels[i + 3] = u8(a)
	}
	gl.ActiveTexture(gl.TEXTURE0 + u32(Unit.Image))
	gl.BindTexture(gl.TEXTURE_2D, slot.texture)
	gl.TexSubImage2D(gl.TEXTURE_2D, 0, i32(x), i32(y), i32(w), i32(h), gl.RGBA, gl.UNSIGNED_BYTE, raw_data(pixels))
	if slot.w > 1 || slot.h > 1 do gl.GenerateMipmap(gl.TEXTURE_2D)
}

// `rgba` holds w * h * 4 bytes of straight-alpha sRGB, or nil for a transparent texture. Copied. 0 = failure.
texture_create :: proc(w, h: int, rgba: []u8) -> Texture {
	context.allocator = app.ctx.allocator
	if w <= 0 || h <= 0 || w > 16384 || h > 16384 || (rgba != nil && len(rgba) < w * h * 4) do return 0
	if !make_current() do return 0
	for gl.GetError() != gl.NO_ERROR {}
	texture := make_texture(w, h, w > 1 || h > 1)
	if gl.GetError() != gl.NO_ERROR { // too large for this GPU, or out of memory
		gl.DeleteTextures(1, &texture)
		return 0
	}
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
	if make_current() do texture_upload(slot, x, y, w, h, rgba)
}

texture_destroy :: proc(t: Texture) {
	context.allocator = app.ctx.allocator
	slot := texture_slot(t)
	if slot == nil do return
	if make_current() do gl.DeleteTextures(1, &slot.texture)
	slot^ = {}
	append(&gpu.free_textures, t)
}

