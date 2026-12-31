// Glyph and mask atlas: shelf packing, per-page least-recently-used eviction and the glyph cache.
// Nothing here touches the GPU: new pixels are queued in `uploads`, and the renderer copies them in the command buffer of
// the frame that first uses them, so frames in flight never see a page change under them.
#+private
package gfx

import "core:hash"

MASK_PAGE_SIZE :: 2048
COLOR_PAGE_SIZE :: 1024
MASK_PAGE_LIMIT :: 6 // soft limits; exceeded only when a single frame needs more
COLOR_PAGE_LIMIT :: 4
SUBPIXEL_STEPS :: 4
RASTER_MAX :: 500 // larger glyphs are rasterized smaller and stretched
PATH_TILE :: 512

// Filled by os_glyph_raster; pixels are borrowed until the next call. `left`/`top` go from the pen position (whole pixel) to
// the bitmap corner, y down. The bitmap has an empty border of at least one pixel.
Glyph_Bitmap :: struct {
	w, h, left, top: int,
	color:           bool, // premultiplied BGRA instead of 8-bit coverage
	pixels:          []u8,
	stretch:         f32, // device pixels per bitmap pixel, 1 unless the glyph is larger than RASTER_MAX
}

Shelf :: struct { y, h, x: int }
Atlas_Page :: struct {
	shelves:    [dynamic]Shelf,
	bottom:     int,
	generation: u32,
	used:       u64, // frame number
}
Atlas_Upload :: struct { page, x, y, w, h, offset: int }
Atlas :: struct {
	size, limit, bytes_per_pixel: int,
	pages:   [dynamic]Atlas_Page,
	uploads: [dynamic]Atlas_Upload,
	bytes:   [dynamic]u8,
}

Atlas_Entry :: struct {
	page:       i32, // -1 = nothing to draw
	generation: u32,
	x, y, w, h: u16,
	left, top:  i16,
	color:      bool,
	stretch:    f32,
}

Glyph_Page :: [64 * SUBPIXEL_STEPS]u32 // entry index + 1
Raster_Face :: struct {
	font:  Font,
	scale: f32,
	pages: [dynamic]^Glyph_Page,
}

Glyph_Cache :: struct {
	mask, color: Atlas,
	entries:     [dynamic]Atlas_Entry,
	faces:       [dynamic]^Raster_Face,
	face_index:  map[[2]u32]int,
	last_face:   ^Raster_Face,
	paths:       map[u64]u32, // entry index
	free_entries: [dynamic]u32,
	frame:       u64,
}

cache: Glyph_Cache

cache_init :: proc() {
	cache.mask = {size = MASK_PAGE_SIZE, limit = MASK_PAGE_LIMIT, bytes_per_pixel = 1}
	cache.color = {size = COLOR_PAGE_SIZE, limit = COLOR_PAGE_LIMIT, bytes_per_pixel = 4}
}

@(private = "file")
page_alloc :: proc(a: ^Atlas, page: ^Atlas_Page, w, h: int) -> (x, y: int, ok: bool) {
	best := -1
	for shelf, i in page.shelves {
		if shelf.h < h || shelf.x + w > a.size do continue
		if best < 0 || shelf.h < page.shelves[best].h do best = i
	}
	height := (h + 7) / 8 * 8
	fits_new := page.bottom + height <= a.size
	// Do not waste a tall shelf on a short glyph while there is room for a new one.
	if best >= 0 && (page.shelves[best].h <= height + 8 || !fits_new) {
		shelf := &page.shelves[best]
		x, y = shelf.x, shelf.y
		shelf.x += w
		return x, y, true
	}
	if !fits_new do return 0, 0, false
	append(&page.shelves, Shelf{page.bottom, height, w})
	y = page.bottom
	page.bottom += height
	return 0, y, true
}

@(private = "file")
atlas_alloc :: proc(a: ^Atlas, w, h: int) -> (page, x, y: int) {
	for &p, i in a.pages {
		if px, py, ok := page_alloc(a, &p, w, h); ok do return i, px, py
	}
	page = -1
	if len(a.pages) >= a.limit {
		oldest := cache.frame
		for p, i in a.pages do if p.used < oldest {
			oldest = p.used
			page = i
		}
	}
	if page >= 0 {
		p := &a.pages[page]
		clear(&p.shelves)
		p.bottom = 0
		p.generation += 1
	} else {
		page = len(a.pages)
		append(&a.pages, Atlas_Page{generation = 1})
	}
	x, y, _ = page_alloc(a, &a.pages[page], w, h)
	return
}

// Copies the pixels into the upload queue. The caller fills in left, top and stretch.
atlas_add :: proc(w, h: int, pixels: []u8, color: bool) -> Atlas_Entry {
	a := &cache.color if color else &cache.mask
	page, x, y := atlas_alloc(a, w, h)
	a.pages[page].used = cache.frame
	append(&a.uploads, Atlas_Upload{page, x, y, w, h, len(a.bytes)})
	append(&a.bytes, ..pixels[:w * h * a.bytes_per_pixel])
	// Blits want offsets aligned to the pixel size, and 16 is safe for every device.
	for len(a.bytes) % 16 != 0 do append(&a.bytes, 0)
	return Atlas_Entry{
		page = i32(page), generation = a.pages[page].generation,
		x = u16(x), y = u16(y), w = u16(w), h = u16(h), color = color, stretch = 1,
	}
}

// Marks the page as used in this frame; false if it was evicted since the entry was made.
entry_touch :: proc(e: ^Atlas_Entry) -> bool {
	if e.page < 0 do return true
	a := &cache.color if e.color else &cache.mask
	p := &a.pages[e.page]
	if p.generation != e.generation do return false
	p.used = cache.frame
	return true
}

raster_face :: proc(font: Font, scale: f32) -> ^Raster_Face {
	if f := cache.last_face; f != nil && f.font == font && f.scale == scale do return f
	key := [2]u32{u32(font), transmute(u32)scale}
	index, found := cache.face_index[key]
	if !found {
		index = len(cache.faces)
		face := new(Raster_Face)
		face^ = {font = font, scale = scale}
		append(&cache.faces, face)
		cache.face_index[key] = index
	}
	cache.last_face = cache.faces[index]
	return cache.last_face
}

@(private = "file")
glyph_rasterize :: proc(face: ^Raster_Face, glyph: u32, sub: int) -> Atlas_Entry {
	bitmap := os_glyph_raster(face.font, glyph, face.scale, f32(sub) / SUBPIXEL_STEPS)
	if bitmap.w <= 0 || bitmap.h <= 0 do return Atlas_Entry{page = -1}
	e := atlas_add(bitmap.w, bitmap.h, bitmap.pixels, bitmap.color)
	e.left, e.top, e.stretch = i16(bitmap.left), i16(bitmap.top), bitmap.stretch
	return e
}

glyph_entry :: proc(face: ^Raster_Face, glyph: u32, sub: int) -> Atlas_Entry {
	page_index := int(glyph / 64)
	if page_index >= len(face.pages) do resize(&face.pages, page_index + 1)
	page := face.pages[page_index]
	if page == nil {
		page = new(Glyph_Page)
		face.pages[page_index] = page
	}
	slot := &page[int(glyph % 64) * SUBPIXEL_STEPS + sub]
	if slot^ != 0 {
		e := &cache.entries[slot^ - 1]
		if !entry_touch(e) do e^ = glyph_rasterize(face, glyph, sub)
		return e^
	}
	e := glyph_rasterize(face, glyph, sub)
	append(&cache.entries, e)
	slot^ = u32(len(cache.entries))
	return e
}

// `points` are device pixels relative to the tile's top-left corner.
path_entry :: proc(points: []Vec2, contours: []int, even_odd: bool, tile: [2]int, w, h: int) -> Atlas_Entry {
	key := hash.fnv64a(([^]u8)(raw_data(points))[:len(points) * size_of(Vec2)])
	key = hash.fnv64a(([^]u8)(raw_data(contours))[:len(contours) * size_of(int)], key)
	params := [5]int{tile.x, tile.y, w, h, int(even_odd)}
	key = hash.fnv64a(([^]u8)(&params)[:size_of(params)], key)

	index, found := cache.paths[key]
	if found {
		e := &cache.entries[index]
		if entry_touch(e) do return e^
	} else if len(cache.paths) > 4096 {
		// Animated paths leave dead entries behind: forget all masks and reuse their entries.
		for _, old in cache.paths do append(&cache.free_entries, old)
		clear(&cache.paths)
	}
	pixels := make([]u8, w * h, context.temp_allocator)
	path_mask(points, contours, even_odd, Vec2{f32(tile.x), f32(tile.y)}, w, h, pixels)
	e := atlas_add(w, h, pixels, false)
	if found {
		cache.entries[index] = e
	} else {
		slot, reused := pop_safe(&cache.free_entries)
		if reused {
			cache.entries[slot] = e
		} else {
			slot = u32(len(cache.entries))
			append(&cache.entries, e)
		}
		cache.paths[key] = slot
	}
	return e
}

atlas_uploads_done :: proc(a: ^Atlas) {
	clear(&a.uploads)
	clear(&a.bytes)
}

