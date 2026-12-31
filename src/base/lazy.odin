// Ported from vscode/src/vs/base/common/lazy.ts (MIT)
package base

@(private = "file")
State :: enum u8 {
	Uninitialized,
	Running,
	Completed,
}

// Computes its value on first use. An executor that can fail puts the error into T, which is then remembered as well.
Lazy :: struct($T: typeid) {
	data:     rawptr,
	executor: proc(data: rawptr) -> T,
	state:    State,
	value:    T,
}

lazy_create :: proc(data: rawptr, executor: proc(data: rawptr) -> $T) -> Lazy(T) {
	return {data = data, executor = executor}
}

lazy_has_value :: proc(l: ^Lazy($T)) -> bool {
	return l.state == .Completed
}

// Forces the evaluation if the value has not been resolved yet.
lazy_value :: proc(l: ^Lazy($T)) -> T {
	assert(l.state != .Running, "Cannot read the value of a lazy that is being initialized")
	if l.state == .Uninitialized {
		l.state = .Running
		l.value = l.executor(l.data)
		l.state = .Completed
	}
	return l.value
}

// Does not force the evaluation.
lazy_raw_value :: proc(l: ^Lazy($T)) -> Maybe(T) {
	if l.state != .Completed do return nil
	return l.value
}
