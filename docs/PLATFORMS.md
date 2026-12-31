# macOS, Linux and Windows

macOS is the reference: it runs and is tested. Linux and Windows are ports behind the same procedures (2026-12-31). `docs/PORTING.md` applies, except for its
"no testing" phase, which is over: run what you write wherever you can, and say exactly what you ran and what you did not.

## What each system uses

| Job | macOS | Linux | Windows |
|---|---|---|---|
| Windows, input, input methods, clipboard, dragging, file dialogs | AppKit | SDL3 (`vendor:sdl3`, shared library of the distribution): Wayland and X11 | Win32, OLE, TSF or IMM32 |
| Drawing | Metal | OpenGL 3.3 core, context from SDL | Direct3D 11, HLSL compiled at the first start (`d3dcompiler_47`) |
| Text | CoreText | FreeType, HarfBuzz, fontconfig | DirectWrite |
| Menus | native | drawn by the app (`workbench/menu_bar.odin` has a menu bar) | drawn by the app |
| File watching | FSEvents | inotify | `ReadDirectoryChangesW` |
| Terminal device | `posix_openpt` | the same | ConPTY |
| Sockets for the extension host and debuggers | Unix domain sockets | the same | named pipes for the host, TCP for debuggers |
| HTTPS | NSURLSession | libcurl (shared library) | WinHTTP |
| Collation, dates | CoreFoundation | ICU if it is there (`dlopen`), else a fallback that is written down | `CompareStringEx`, `GetDateFormatEx` |

Windows needs nothing installed. Linux needs the shared libraries SDL3, FreeType, HarfBuzz, fontconfig and OpenGL, which every desktop distribution has or packages.
No other library without asking the owner.

## Files

- One `<name>_linux.odin` and `<name>_windows.odin` for each `<name>_darwin.odin`, same procedures, same signatures and same promises. Read the comments of the
  macOS file: they are the contract.
- Code that macOS and Linux share word for word may move from `<name>_darwin.odin` to `<name>_posix.odin` with `#+build darwin, linux`. The macOS build must stay the same.
- Shared files change only where macOS leaks into them. Keep such edits small and run `scripts/check.sh` for macOS afterwards.
- Shortcuts, labels and folders already ask `base.IS_MACINTOSH`, `IS_WINDOWS`, `IS_LINUX` as upstream does. Folders: `$XDG_CONFIG_HOME/Hypercode` (else `~/.config`),
  `%APPDATA%\Hypercode`.
- `hidden_titlebar` on Linux and Windows: the content reaches the top edge and the app draws the buttons for minimise, maximise and close, as VS Code does. The backend
  makes the title bar draggable and the edges resizable.
- Paths inside the editor use `/`, as `base.Uri` does; the Windows files convert at the border. A path is UTF-8, turned into UTF-16 for the `W` calls, and long paths work.

## Security

The macOS files carry checks that matter: no shell in between when a program starts, arguments quoted by the rules of the system, private modes for files and sockets
(Windows: an ACL for the current user only), no following of links where the macOS file refuses them, certificates always checked, limits for sizes. Keep every one.
On Windows never start `.bat` or `.cmd` files with arguments that come from a folder without the escaping that `cmd.exe` needs, and never look for a program in the current folder.

## Checking

- Types: `scripts/check.sh` takes `TARGET=linux_arm64`, `linux_amd64` or `windows_amd64`.
- Linux runs for real in a local machine; Windows and Linux on x86-64 in GitHub Actions (`.github/workflows/ports.yml`).
