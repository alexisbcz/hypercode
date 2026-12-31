# Gaps: ghostty

`TARGET=linux_arm64|linux_amd64|windows_amd64 scripts/build_ghostty.sh` cross-compiles the library for the other systems.

- `wasm.h` is not bound (browser only).
- The `*_MAX_VALUE` sentinels of the C enums are left out; the Odin enums have an explicit `i32` backing instead.
- Struct sizes and offsets are asserted for 64-bit targets only.
- The bindings are generated from commit 96e0008: run `scripts/gen/gen_ghostty_bindings.py` again after an update of upstream.

## Linux

- Built with zig on macOS for glibc; the library uses only libc. No build on Linux itself has been tried.
