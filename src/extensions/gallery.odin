// The client of the gallery Open VSX (https://open-vsx.org/swagger-ui). It gets the text of a search and the ids of extensions, and nothing else.
// The *_wait procedures block and are for worker threads; the others give promises on the main thread. Written for Hypercode.
package extensions

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:time"
import "hc:base"

GALLERY_API :: "https://open-vsx.org/api"
GALLERY_PAGE :: "https://open-vsx.org/extension"
@(private = "file")
PLATFORM :: "darwin-arm64" when ODIN_OS == .Darwin && ODIN_ARCH == .arm64 else "darwin-x64" when ODIN_OS == .Darwin else "linux-arm64" when ODIN_ARCH == .arm64 else "linux-x64"
GALLERY_PAGE_SIZE :: 40

Gallery_Extension :: struct {
	id:           string, // "publisher.name"
	publisher:    string,
	name:         string,
	display_name: string, // never empty
	description:  string,
	version:      string,
	timestamp:    string, // ISO 8601
	downloads:    i64,
	rating:       f64, // 0 = none, else up to 5
	reviews:      int,
	verified:     bool, // the publisher owns the namespace
	deprecated:   bool,
	icon_url:     string, // "" = none
	// Only from gallery_find
	detailed:     bool,
	engine:       string,
	pre_release:  bool,
	platform:     string, // "universal", "darwin-arm64" ..
	download_url: string,
	manifest_url: string,
	readme_url:   string,
	sha256_url:   string,
	license:      string,
	homepage:     string,
	repository:   string,
	categories:   []string,
	dependencies: []string, // ids
	pack:         []string,
	problem:      string, // why this version cannot run here; "" = fine
}

// In its own arena; the promises own it. To keep one, keep its promise.
Gallery_Page :: struct {
	arena:  runtime.Arena,
	items:  []Gallery_Extension,
	offset: int,
	total:  int,
}

gallery_page_destroy :: proc(p: ^Gallery_Page) {
	if p == nil do return
	runtime.arena_destroy(&p.arena)
	free(p, heap())
}

Gallery_Sort :: enum u8 {
	Relevance,
	Downloads,
	Rating,
	Updated,
}

Gallery_Query :: struct {
	text:     string,
	category: string, // "" = all
	sort:     Gallery_Sort,
	offset:   int,
}

// ---- Search

gallery_search :: proc(q: Gallery_Query) -> ^base.Promise(^Gallery_Page) {
	c := new_clone(q, heap())
	c.text, c.category = strings.clone(q.text, heap()), strings.clone(q.category, heap())
	return base.promise_from_job(c, proc(data: rawptr, job: ^base.Job) -> (^Gallery_Page, base.Error) {
		state := Task_State{job = job}
		return result_of(gallery_search_wait((^Gallery_Query)(data)^, &state))
	}, proc(data: rawptr) {
		q := (^Gallery_Query)(data)
		delete(q.text, heap())
		delete(q.category, heap())
		free(q, heap())
	}, destroy_value = gallery_page_destroy)
}

// The newest version of one extension that can be used here. A page with one item.
gallery_find :: proc(id: string) -> ^base.Promise(^Gallery_Page) {
	c := new_clone(strings.clone(id, heap()), heap())
	return base.promise_from_job(c, proc(data: rawptr, job: ^base.Job) -> (^Gallery_Page, base.Error) {
		state := Task_State{job = job}
		return result_of(gallery_find_wait((^string)(data)^, &state))
	}, proc(data: rawptr) {
		delete((^string)(data)^, heap())
		free((^string)(data), heap())
	}, destroy_value = gallery_page_destroy)
}

@(private = "file")
result_of :: proc(page: ^Gallery_Page, problem: string) -> (^Gallery_Page, base.Error) {
	return page, base.error_clone(base.error_create(problem), heap()) if problem != "" else nil
}

gallery_search_wait :: proc(q: Gallery_Query, state: ^Task_State) -> (page: ^Gallery_Page, problem: string) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, GALLERY_API + "/-/search?query=")
	encode(&b, q.text[:min(len(q.text), 200)])
	if q.category != "" {
		strings.write_string(&b, "&category=")
		encode(&b, q.category[:min(len(q.category), 100)])
	}
	switch q.sort {
	case .Relevance:
	case .Downloads: strings.write_string(&b, "&sortBy=downloadCount&sortOrder=desc")
	case .Rating: strings.write_string(&b, "&sortBy=rating&sortOrder=desc")
	case .Updated: strings.write_string(&b, "&sortBy=timestamp&sortOrder=desc")
	}
	fmt.sbprintf(&b, "&size=%d&offset=%d", GALLERY_PAGE_SIZE, max(q.offset, 0))
	return fetch_page(strings.to_string(b), state)
}

gallery_find_wait :: proc(id: string, state: ^Task_State) -> (page: ^Gallery_Page, problem: string) {
	if !id_is_valid(id) do return nil, "The id of the extension is not valid."
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, GALLERY_API + "/v2/-/query?extensionId=")
	encode(&b, id)
	latest, unread := fetch_page(strings.to_string(b), state)
	if unread != "" do return nil, unread
	defer if page != latest do gallery_page_destroy(latest)
	best: ^Gallery_Extension
	for want in ([?]string{PLATFORM, "universal"}) do for &e in latest.items do if best == nil && id_equal(e.id, id) && e.platform == want do best = &e
	if best == nil {
		if len(latest.items) == 0 do return nil, joined("The extension '", id, "' is not on Open VSX.")
		return nil, joined("The extension '", id, "' is not available for this kind of computer.")
	}
	if !best.pre_release && best.problem == "" do return only(latest, best), ""

	// The newest is a trial version, or too new: look for an older one
	platform := best.platform
	fmt.sbprintf(&b, "&targetPlatform=%s&includeAllVersions=true&size=100", platform)
	older, failed := fetch_page(strings.to_string(b), state)
	if failed != "" do return nil, failed
	stable, trial: ^Gallery_Extension
	for &e in older.items {
		if !id_equal(e.id, id) || e.platform != platform || e.problem != "" do continue
		slot := &trial if e.pre_release else &stable
		if slot^ == nil || version_compare(slot^.version, e.version) < 0 do slot^ = &e
	}
	if stable != nil || trial != nil do return only(older, stable if stable != nil else trial), ""
	gallery_page_destroy(older)
	return only(latest, best), "" // its `problem` says why it cannot be used
}

@(private = "file")
only :: proc(p: ^Gallery_Page, e: ^Gallery_Extension) -> ^Gallery_Page {
	p.items = ([^]Gallery_Extension)(e)[:1]
	p.total = 1
	return p
}

// The package.json of a version that gallery_find found, for a look at it before the download. In `allocator`.
gallery_manifest_wait :: proc(e: ^Gallery_Extension, state: ^Task_State, allocator := context.allocator) -> (m: Manifest, problem: string) {
	r, failure := http_fetch_wait({url = e.manifest_url, max_size = MAX_MANIFEST}, state)
	defer http_response_destroy(r)
	if failure != .None do return {}, http_failure_text(failure)
	if r.status != 200 do return {}, status_text(r.status)
	m, problem = manifest_parse(string(r.body), "", allocator)
	if problem == "" && (!id_equal(m.id, e.id) || m.version != e.version) do problem = "The gallery gave the description of another extension."
	return
}

// The .vsix, with its SHA-256 compared. The bytes are of the heap; give them to vsix_open.
gallery_download_wait :: proc(e: ^Gallery_Extension, state: ^Task_State) -> (bytes: []u8, problem: string) {
	if e.sha256_url == "" do return nil, "The gallery has no checksum for this extension, so the download cannot be tested."
	expected: string
	{
		r, failure := http_fetch_wait({url = e.sha256_url, max_size = 4096}, state)
		defer http_response_destroy(r)
		if failure != .None do return nil, http_failure_text(failure)
		if r.status != 200 do return nil, status_text(r.status)
		expected = strings.clone(string(r.body), context.temp_allocator)
	}
	r, failure := http_fetch_wait({url = e.download_url, max_size = MAX_ARCHIVE, timeout = 20 * time.Minute}, state)
	defer http_response_destroy(r)
	if failure != .None do return nil, http_failure_text(failure)
	if r.status != 200 do return nil, status_text(r.status)
	if !sha256_matches(r.body, expected) do return nil, "The download is damaged: its checksum is not the one of the gallery."
	bytes = r.body
	r.body = nil
	return bytes, ""
}

// ---- Reading the answers

@(private = "file")
status_text :: proc(status: int) -> string {
	switch status {
	case 404: return "It was not found on Open VSX."
	case 429: return "Open VSX got too many requests. Try again later."
	case 500 ..= 599: return "Open VSX has a problem at the moment. Try again later."
	}
	return fmt.tprintf("Open VSX answered with the error %d.", status)
}

@(private = "file")
fetch_page :: proc(url: string, state: ^Task_State) -> (page: ^Gallery_Page, problem: string) {
	r, failure := http_fetch_wait({url = url, accept = "application/json", max_size = 32 * 1024 * 1024}, state)
	defer http_response_destroy(r)
	if failure != .None do return nil, http_failure_text(failure)
	if r.status != 200 && r.status != 404 do return nil, status_text(r.status)
	return gallery_page_parse(string(r.body))
}

// The JSON of a search or a query. An answer that only has "error" counts as empty.
gallery_page_parse :: proc(text: string) -> (page: ^Gallery_Page, problem: string) {
	root := parse_object(text)
	if root == nil do return nil, "The answer of Open VSX cannot be read."
	page = new(Gallery_Page, heap())
	page.arena.backing_allocator = heap()
	a := runtime.arena_allocator(&page.arena)
	items := make([dynamic]Gallery_Extension, a)
	for v in list_of(root, "extensions") do if o, ok := v.(^base.Js_Object); ok {
		if e, valid := extension_parse(o, a); valid do append(&items, e)
	}
	page.items = items[:]
	page.offset, page.total = int(number_of(root, "offset")), int(number_of(root, "totalSize"))
	return page, ""
}

@(private = "file")
number_of :: proc(o: ^base.Js_Object, key: string) -> f64 {
	n := base.js_object_get(o, key).(f64) or_else 0
	return clamp(n, 0, 1e15) if n == n else 0
}

@(private = "file")
extension_parse :: proc(o: ^base.Js_Object, a: runtime.Allocator) -> (e: Gallery_Extension, ok: bool) {
	copy_text :: proc(o: ^base.Js_Object, key: string, a: runtime.Allocator) -> string {return strings.clone(text_of(o, key), a)}
	// Files only from the gallery itself; it sends them on to its own storage
	url :: proc(o: ^base.Js_Object, key: string, a: runtime.Allocator) -> string {
		text := text_of(o, key)
		return strings.clone(text, a) if strings.has_prefix(text, GALLERY_API + "/") else ""
	}
	ids :: proc(o: ^base.Js_Object, key: string, a: runtime.Allocator) -> []string {
		out := make([dynamic]string, a)
		for v in list_of(o, key) do if x, is_object := v.(^base.Js_Object); is_object {
			id := strings.concatenate({text_of(x, "namespace"), ".", text_of(x, "extension")}, a)
			if id_is_valid(id) do append(&out, id)
		}
		return out[:]
	}
	e.publisher, e.name, e.version = copy_text(o, "namespace", a), copy_text(o, "name", a), copy_text(o, "version", a)
	e.id = strings.concatenate({e.publisher, ".", e.name}, a)
	if strings.contains_rune(e.publisher, '.') || !id_is_valid(e.id) || plain_version(e.version) == "" do return
	e.display_name = copy_text(o, "displayName", a)
	if e.display_name == "" do e.display_name = e.name
	e.description, e.timestamp = copy_text(o, "description", a), copy_text(o, "timestamp", a)
	e.downloads, e.reviews, e.rating = i64(number_of(o, "downloadCount")), int(number_of(o, "reviewCount")), min(number_of(o, "averageRating"), 5)
	e.verified, e.deprecated = base.js_object_get(o, "verified").(bool) or_else false, base.js_object_get(o, "deprecated").(bool) or_else false
	files := object_of(o, "files")
	e.icon_url, e.download_url, e.sha256_url = url(files, "icon", a), url(files, "download", a), url(files, "sha256", a)
	e.manifest_url, e.readme_url = url(files, "manifest", a), url(files, "readme", a)
	e.platform = copy_text(o, "targetPlatform", a)
	if e.platform == "" do return e, true
	e.detailed = true
	e.engine = copy_text(object_of(o, "engines"), "vscode", a)
	e.problem = strings.clone(engine_problem(e.engine), a)
	if e.problem == "" && (e.download_url == "" || e.manifest_url == "") do e.problem = "The gallery does not offer it for download."
	e.pre_release = base.js_object_get(o, "preRelease").(bool) or_else false
	e.license, e.homepage, e.repository = copy_text(o, "license", a), copy_text(o, "homepage", a), copy_text(o, "repository", a)
	e.categories = texts_of(o, "categories", a)
	e.dependencies, e.pack = ids(o, "dependencies", a), ids(o, "bundledExtensions", a)
	return e, true
}

@(private = "file")
encode :: proc(b: ^strings.Builder, text: string) {
	HEX := "0123456789ABCDEF"
	for i in 0 ..< len(text) {
		c := text[i]
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_', '.', '~': strings.write_byte(b, c)
		case:
			strings.write_byte(b, '%')
			strings.write_byte(b, HEX[c >> 4])
			strings.write_byte(b, HEX[c & 15])
		}
	}
}
