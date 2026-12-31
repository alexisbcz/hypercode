// Ported from vscode/src/vs/base/common/ime.ts (MIT)
package base

IME_Impl :: struct {
	disabled:      bool,
	on_did_change: Emitter(struct{}),
}

ime: IME_Impl

ime_is_enabled :: proc() -> bool {return !ime.disabled}

ime_enable :: proc() {
	ime.disabled = false
	fire(&ime.on_did_change, struct{}{})
}

ime_disable :: proc() {
	ime.disabled = true
	fire(&ime.on_did_change, struct{}{})
}
