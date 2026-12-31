# app

- The bundle is for the processor of this Mac: libghostty-vt is built for one architecture.
- The signature is ad hoc, without the hardened runtime. Another Mac refuses the app until it is signed and notarised.
- `assets/app/licenses.md` is written by `scripts/gen/licenses.py`. It needs the clones in `upstream/` and the uucode package that
  `scripts/build_ghostty.sh` downloads. That package names a license of Bjoern Hoehrmann (MIT, UTF-8 decoder) without its text; the page credits
  the author.
- The icon is `assets/app/Hypercode.icon` (Icon Composer); `assets/app/icon.sh` compiles it.
- Closing a window does not run `code_lens_cache_destroy`, `inlay_hints_cache_destroy` and `default_color_provider_destroy` of `editor_contrib`:
  `window_destroy` in `src/workbench/window.odin` has no hook after the editors and before `destroy_editor_services`.
