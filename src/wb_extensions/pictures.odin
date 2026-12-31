// Pictures that come with extensions: their icons, and those in a README. Whatever the source is, the system decodes the file on a worker, and
// only a new, small PNG gets into the window: a hostile picture cannot use up the memory, and formats with scripts (SVG) do not get through.
// Written for Hypercode.
package wb_extensions

import "core:os"
import "core:strings"
import "hc:base"
import "hc:extensions"
import wb "hc:workbench"

@(private)
Picture_State :: enum u8 {
	Loading,
	Ready,
	Failed,
}

@(private = "file")
Picture :: struct {
	source: string, // owned; a URL or an absolute path
	size:   int, // the longest side that is wanted, in pixels
	state:  Picture_State,
	path:   string, // owned; of the PNG
	bytes:  []u8, // owned, between the threads
	out:    string, // owned, for the worker
	fetch:  ^base.Promise(^extensions.Http_Response), // a reference, while it runs
}

@(private = "file")
MAX_BYTES :: 16 * 1024 * 1024
@(private = "file")
pictures: map[string]^Picture // the key is the source
@(private = "file")
folder: string // owned; a temporary folder, "" before the first picture
@(private = "file")
count: int

// Fires with the source of a picture that is ready or has failed.
@(private)
on_picture: base.Emitter(string)

@(private)
ICON_SIZE :: 128
@(private)
README_SIZE :: 1600

// The path of the PNG when it is ready. Starts loading when nobody has asked before; https and files only. For icons and pictures the size
// of the first request counts.
@(private)
picture_get :: proc(source: string, size: int) -> (path: string, state: Picture_State) {
	if p := pictures[source] or_else nil; p != nil do return p.path, p.state
	if pictures.allocator.procedure == nil do pictures.allocator = heap()
	p := new_clone(Picture{source = strings.clone(source, heap()), size = size}, heap())
	pictures[p.source] = p
	if folder == "" {
		made, err := os.make_directory_temp("", "hypercode-extensions-*", heap())
		if err != nil {
			p.state = .Failed
			return "", .Failed
		}
		folder = made
	}
	count += 1
	p.out = strings.concatenate({folder, "/", wb.sh_int(count), ".png"}, heap())
	if strings.has_prefix(source, "/") {
		convert(p)
		return "", .Loading
	}
	p.fetch = extensions.http_fetch({url = source, accept = "image/*", max_size = MAX_BYTES})
	_ = base.promise_then(p.fetch, p, proc(data: rawptr, r: ^extensions.Http_Response, err: base.Error) {
		p := (^Picture)(data)
		if r == nil || r.status != 200 {
			settle(p, false)
			return
		}
		p.bytes = r.body
		r.body = nil
		convert(p)
	})
	return "", .Loading
}

// The worker owns the job, not the picture: after picture_shutdown nobody waits.
@(private = "file")
Conversion :: struct {
	source, input, out: string, // owned
	bytes:              []u8, // owned; nil = read `input`
	size:               int,
	ok:                 bool,
}

@(private = "file")
convert :: proc(p: ^Picture) {
	c := new_clone(Conversion{source = strings.clone(p.source, heap()), input = strings.clone(p.source, heap()), out = strings.clone(p.out, heap()), bytes = p.bytes, size = p.size}, heap())
	p.bytes = nil
	base.job_run(c, proc(data: rawptr, _: ^base.Job) {
		c := (^Conversion)(data)
		if c.bytes == nil {
			info, err := os.stat(c.input, context.temp_allocator)
			if err != nil || info.type != .Regular || info.size > MAX_BYTES do return
			bytes, read_err := os.read_entire_file(c.input, heap())
			c.bytes = bytes
			if read_err != nil do return
		}
		png, ok := picture_convert(c.bytes, c.size, heap())
		defer delete(png, heap())
		c.ok = ok && os.write_entire_file(c.out, png) == nil
	}, proc(data: rawptr, _: bool) {
		c := (^Conversion)(data)
		if p := pictures[c.source] or_else nil; p != nil do settle(p, c.ok)
		delete(c.source, heap())
		delete(c.input, heap())
		delete(c.out, heap())
		delete(c.bytes, heap())
		free(c, heap())
	})
}

@(private = "file")
settle :: proc(p: ^Picture, ok: bool) {
	base.promise_release(p.fetch)
	p.fetch = nil
	p.state = .Ready if ok else .Failed
	if ok do p.path = p.out
	base.fire(&on_picture, p.source)
}

@(private)
pictures_shutdown :: proc() {
	for _, p in pictures {
		if p.fetch != nil {
			// The reaction must not find a picture that is gone; what it does to this one is harmless
			base.promise_cancel(p.fetch)
			continue
		}
		delete(p.source, heap())
		delete(p.out, heap())
		free(p, heap())
	}
	delete(pictures)
	pictures = nil
	if folder != "" {
		os.remove_all(folder)
		delete(folder, heap())
		folder = ""
	}
	base.emitter_destroy(&on_picture)
}
