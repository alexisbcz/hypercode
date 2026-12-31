// Written for Hypercode: lets pending asynchronous work find out that the service it belongs to is gone.
package platform

import "core:strings"

@(private)
Life :: struct {
	refs: int,
	dead: bool,
}

@(private)
life_create :: proc() -> ^Life {
	l := new(Life, heap())
	l.refs = 1
	return l
}

@(private)
life_retain :: proc(l: ^Life) -> ^Life {
	l.refs += 1
	return l
}

@(private)
life_release :: proc(l: ^Life) {
	l.refs -= 1
	if l.refs == 0 do free(l, heap())
}

// Called by the owner when it is destroyed. Drops the owner's reference.
@(private)
life_end :: proc(l: ^Life) {
	l.dead = true
	life_release(l)
}

// A stable copy of a name that lives until shutdown: setting ids, context keys.
@(private)
intern :: proc(name: string) -> string {
	return context_key_intern(name)^
}

@(private)
clone :: proc(s: string) -> string {
	return strings.clone(s, heap())
}
