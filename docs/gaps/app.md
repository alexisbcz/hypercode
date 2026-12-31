# app

- The bundle is for the processor of this Mac: libghostty-vt is built for one architecture.
- The signature is ad hoc, without the hardened runtime. Another Mac refuses the app until it is signed and notarised.
- `assets/app/licenses.md` is written by `scripts/gen/licenses.py`. It needs the clones in `upstream/` and the uucode package that
  `scripts/build_ghostty.sh` downloads. That package names a license of Bjoern Hoehrmann (MIT, UTF-8 decoder) without its text; the page credits
  the author.
- The icon is `assets/app/Hypercode.icon` (Icon Composer); `assets/app/icon.sh` compiles it, `assets/app/icon_render.py` renders its H with Blender.
- `hc`, the command for terminals (`assets/app/hc`, `src/workbench/shell_command_darwin.odin`), is only installed on macOS. It has no `--wait` and `--diff` yet,
  so it can't be Git's editor.
- Closing a window does not run `code_lens_cache_destroy`, `inlay_hints_cache_destroy` and `default_color_provider_destroy` of `editor_contrib`:
  `window_destroy` in `src/workbench/window.odin` has no hook after the editors and before `destroy_editor_services`.

## Linux

- The external terminal of the debugger is chosen by a list of known names, first those of the desktop in use; there is no setting for it. The
  terminal does not tell the process id, so that "stop" goes through the debug adapter only.

## Windows

- The external terminal is a console window. A PowerShell in it starts the program and waits for Enter at the end. Type-checked only.
