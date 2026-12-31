// Ported from vscode/src/vs/editor/contrib/links/browser/getLinks.ts (MIT)
package editor_contrib

import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

// A link and who found it. Lives as long as its list.
Found_Link :: struct {
	using link: ec.Link, // borrowed from the answer of the provider
	list:       ^Found_Links,
	provider:   ^ec.Link_Provider,
	resolved:   ^base.Promise(Maybe(ec.Link)), // has the texts of `link` once it is resolved
}

// The links of a document, in order and without duplicates. Reference counted.
Found_Links :: struct {
	refs:    int,
	links:   []Found_Link,
	answers: [dynamic]^base.Promise(Maybe(ec.Links_List)), // have the texts of the links
}

found_links_retain :: proc(l: ^Found_Links) -> ^Found_Links {
	l.refs += 1
	return l
}

found_links_release :: proc(l: ^Found_Links) {
	if l == nil do return
	l.refs -= 1
	if l.refs > 0 do return
	for &link in l.links do if link.resolved != nil do base.promise_release(link.resolved)
	delete(l.links, lf_heap())
	for answer in l.answers {
		if list, ok := answer.value.?; ok do ec.result_dispose(list.disposer)
		base.promise_release(answer)
	}
	delete(l.answers)
	free(l, lf_heap())
}

// Fills in `url`, or fails with "missing". The caller owns the promise and keeps the list.
found_link_resolve :: proc(link: ^Found_Link, token: base.Cancellation_Token) -> ^base.Promise(struct{}) {
	if link.url != nil do return lf_done()
	answer := link.provider.resolve_link(link.provider.data, &link.link, token) if link.provider.resolve_link != nil else nil
	if answer == nil do return base.promise_rejected(struct{}, base.error_create("missing"))

	Resolving :: struct {
		link:   ^Found_Link, // its list is retained
		answer: ^base.Promise(Maybe(ec.Link)),
		out:    ^base.Promise(struct{}),
	}
	r := new_clone(Resolving{link, answer, base.promise_create(struct{})}, lf_heap())
	found_links_retain(link.list)
	out := base.promise_retain(r.out)
	drop :: proc(data: rawptr) {
		r := cast(^Resolving)data
		if r.answer != nil do base.promise_release(r.answer)
		base.promise_release(r.out)
		found_links_release(r.link.list)
		free(r, lf_heap())
	}
	base.promise_then(answer, r, proc(data: rawptr, value: Maybe(ec.Link), err: base.Error) {
		r := cast(^Resolving)data
		defer drop(r)
		if err != nil {
			base.promise_reject(r.out, err)
			return
		}
		if link, ok := value.?; ok && r.link.url == nil {
			old := r.link.resolved
			r.link.link, r.link.resolved = link, r.answer
			r.answer = nil
			if old != nil do base.promise_release(old)
		}
		if r.link.url != nil do base.promise_resolve(r.out, struct{}{})
		else do base.promise_reject(r.out, base.error_create("missing"))
	}, drop)
	return out
}

// Reunites old with new links and removes duplicates. Temp allocator.
@(private = "file")
merge :: proc(old, new_links: []Found_Link) -> []Found_Link {
	result := make([dynamic]Found_Link, 0, len(old) + len(new_links), context.temp_allocator)
	i, j := 0, 0
	for i < len(old) && j < len(new_links) {
		if ec.range_are_intersecting_or_touching(old[i].range, new_links[j].range) {
			i += 1 // remove the old link
		} else if ec.range_compare_ranges_using_starts(old[i].range, new_links[j].range) < 0 {
			append(&result, old[i])
			i += 1
		} else {
			append(&result, new_links[j])
			j += 1
		}
	}
	append(&result, ..old[i:])
	append(&result, ..new_links[j:])
	return result[:]
}

// Asks all providers for links in parallel; those that fail are left out. Empty when the token is cancelled. The caller owns the
// promise.
get_links :: proc(registry: ^ec.Language_Feature_Registry(ec.Link_Provider), model: ^ec.Text_Model, token: base.Cancellation_Token) -> ^base.Promise(^Found_Links) {
	Request :: struct {
		token:     base.Cancellation_Token,
		providers: []^ec.Link_Provider,
		answers:   []^base.Promise(Maybe(ec.Links_List)), // nil when there is none
		pending:   int,
		out:       ^base.Promise(^Found_Links),
	}
	Part :: struct {
		request: ^Request,
		index:   int,
	}
	r := new(Request, lf_heap())
	r.token = base.cancellation_token_retain(token)
	r.providers = ec.language_feature_registry_ordered(registry, model, false, lf_heap())
	for i in 0 ..< len(r.providers) / 2 {
		other := len(r.providers) - 1 - i
		r.providers[i], r.providers[other] = r.providers[other], r.providers[i]
	}
	r.answers = make([]^base.Promise(Maybe(ec.Links_List)), len(r.providers), lf_heap())
	r.pending = 1
	r.out = base.promise_create(^Found_Links, found_links_release)
	out := base.promise_retain(r.out)

	done :: proc(r: ^Request) {
		r.pending -= 1
		if r.pending > 0 do return
		list := new(Found_Links, lf_heap())
		list.refs = 1
		list.answers.allocator = lf_heap()
		links: []Found_Link
		cancelled := base.cancellation_token_is_cancellation_requested(r.token)
		for answer, i in r.answers {
			if answer == nil do continue
			append(&list.answers, answer) // takes it over
			found := (answer.value.? or_continue).links
			if cancelled do continue
			more := make([]Found_Link, len(found), context.temp_allocator)
			for link, k in found do more[k] = {link = link, list = list, provider = r.providers[i]}
			links = merge(links, more)
		}
		list.links = make([]Found_Link, len(links), lf_heap())
		copy(list.links, links)
		base.promise_resolve(r.out, list)
		base.promise_release(r.out)
		base.cancellation_token_release(r.token)
		delete(r.providers, lf_heap())
		delete(r.answers, lf_heap())
		free(r, lf_heap())
	}
	for provider, i in r.providers {
		p := provider.provide_links(provider.data, model, token)
		if p == nil do continue
		r.answers[i] = p
		r.pending += 1
		drop :: proc(data: rawptr) {
			part := cast(^Part)data
			r := part.request
			free(part, lf_heap())
			done(r)
		}
		base.promise_then(p, new_clone(Part{r, i}, lf_heap()), proc(data: rawptr, _: Maybe(ec.Links_List), err: base.Error) {
			part := cast(^Part)data
			if err != nil {
				base.on_unexpected_external_error(err)
				base.promise_release(part.request.answers[part.index])
				part.request.answers[part.index] = nil
			}
			drop(part)
		}, drop)
	}
	done(r)
	return out
}

// `_executeLinkProvider`: (uri, how many links to resolve) -> {range, url, tooltip}[]
@(private = "file")
execute_link_provider :: proc(_: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
	uri, ok := lf_arg_uri(args, 0)
	if !ok do return lf_command_error("Unexpected type")
	Command :: struct {
		resolve_count: int,
		list:          ^Found_Links,
		out:           ^base.Promise(base.Js_Value),
	}
	model := ec.model_service_get_model(platform.services_get(services, ec.Model_Service), uri)
	if model == nil {
		p := platform.command_result_create()
		base.promise_resolve(p, base.js_array_create(lf_heap()))
		return p
	}
	c := new(Command, lf_heap())
	if len(args) > 1 {
		switch v in args[1] {
		case int: c.resolve_count = v
		case f64: c.resolve_count = int(v)
		case base.Js_Value: if number, is_number := v.(f64); is_number do c.resolve_count = int(number)
		}
	}
	c.out = platform.command_result_create()
	out := base.promise_retain(c.out)
	drop :: proc(data: rawptr) {
		c := cast(^Command)data
		found_links_release(c.list)
		base.promise_release(c.out)
		free(c, lf_heap())
	}
	resolve_next :: proc(c: ^Command, index: int) {
		Step :: struct {
			c:     ^Command,
			index: int,
		}
		if index < min(c.resolve_count, len(c.list.links)) {
			p := found_link_resolve(&c.list.links[index], nil)
			base.promise_then(p, new_clone(Step{c, index}, lf_heap()), proc(data: rawptr, _: struct{}, err: base.Error) {
				step := cast(^Step)data
				c, index := step.c, step.index
				free(step, lf_heap())
				if err != nil {
					base.promise_reject(c.out, err)
					drop(c)
					return
				}
				resolve_next(c, index + 1)
			}, proc(data: rawptr) {
				step := cast(^Step)data
				drop(step.c)
				free(step, lf_heap())
			})
			base.promise_release(p)
			return
		}
		context.allocator = lf_heap()
		result := base.js_array_create()
		for link in c.list.links {
			o := lf_js_object()
			base.js_object_set(o, "range", lf_js_range(link.range))
			switch url in link.url {
			case string: base.js_object_set(o, "url", base.js_string(url))
			case base.Uri: base.js_object_set(o, "url", lf_js_uri(url))
			}
			if link.tooltip != "" do base.js_object_set(o, "tooltip", base.js_string(link.tooltip))
			append(&result.items, base.Js_Value(o))
		}
		base.promise_resolve(c.out, result)
		drop(c)
	}
	links := get_links(&lf_features(services).link_provider, model, nil)
	base.promise_then(links, c, proc(data: rawptr, list: ^Found_Links, err: base.Error) {
		c := cast(^Command)data
		if err != nil {
			base.promise_reject(c.out, err)
			drop(c)
			return
		}
		c.list = found_links_retain(list)
		resolve_next(c, 0)
	}, drop)
	base.promise_release(links)
	return out
}

@(private)
register_get_links :: proc() {
	platform.commands_registry_register_command("_executeLinkProvider", nil, execute_link_provider)
}
