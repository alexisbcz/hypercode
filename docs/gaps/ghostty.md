# Gaps: ghostty

Status: type-checked only. libghostty-vt was never built (zig is not installed), so nothing was linked or run.
`scripts/build_ghostty.sh` passed a shell syntax check and nothing more.

- `wasm.h` is not bound (browser only).
- The `*_MAX_VALUE` sentinels of the C enums are left out; the Odin enums have an explicit `i32` backing instead.
- Struct sizes and offsets are asserted for 64-bit targets only.
- The bindings are generated from commit 96e0008: run `scripts/gen/gen_ghostty_bindings.py` again after an update of upstream.
