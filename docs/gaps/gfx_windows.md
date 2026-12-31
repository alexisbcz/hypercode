# Gaps in `gfx` on Windows

Seen to run on Windows Server 2025 (build 26100) in the runners of `.github/workflows/ports.yml`, without a graphics card, at 96 dpi, with an English keyboard:

- `scripts/windows_gfx_test` checks pixels, text, clipboard, keys (also French, with a dead key) and window states.
- `scripts/windows_app_test` drives the real app with keys and the mouse and takes pictures: menus, light and dark, quick open, typing and saving, search, git,
  a PowerShell terminal, the title bar buttons, an extension from Open VSX, and closing with unsaved changes.
- `scripts/windows_sys_test` checks the parts without a UI.

Not tried anywhere: a real graphics card, scales other than 100 %, several monitors, input methods, dragging, file dialogs, a lost device, and whether the snap layouts
open: the hit test answers what they need, but the server shows none. Windows 10 and 11 themselves have not been tried.

Needs Windows 10 1809 or newer.

## Drawing and text

- **Text antialiasing** is grayscale, without the gamma and contrast that Windows applies. Text can look thinner than in other programs, mostly dark on light.
- **Colour emoji** come from fonts with layers (COLR 0, `Segoe UI Emoji`) and with PNG pictures. SVG glyphs and COLR 1 gradients are drawn as plain outlines.
- **Textures** also stay in main memory, so that they can be made again after the graphics device was lost.
- **Pictures**: colour profiles are ignored. WebP, HEIC and AVIF need the codec from the Microsoft Store, WebP is part of newer versions of Windows.

## Windows

- **Buttons in the title bar** are drawn by the app. The backend expects three of 46 × 35 points at the upper right for the hit test that opens the snap layouts;
  `window_set_controls_position` tells another place.
- **`visible` in `Window_State`** only knows minimised windows. A window that is fully covered goes on drawing when it asks for frames.
- **`window_set_edited`** and **`window_set_document_path`** do nothing: Windows has no place for them.
- **System menu**: Alt+Space opens it, a right click on the title bar does not.
- On Windows 10 the upper border of a window can show a thin line in the colour of the content.
- **`on_open` and `on_reopen`** are never called. Files come through the command line and the pipe of the first instance. No file types are registered.

## Input

- **Input methods** use IMM32, which also serves those written for TSF. There is no reconversion of committed text, and they do not see the text around the caret.
- **Keys handed back by an input method** are recognised by a second message with the same scan code that already waits.
- **The emoji panel** opens by pressing Win+`.` for the user, the only public way.
- **Touchpads**: Windows does not tell them from wheels. Steps that are not whole notches count as precise. There is never `momentum`. Touch and pen arrive as a mouse.
- **Cursors**: `Grab` is the hand, `Grabbing` and `Move` the four arrows, `Vertical_Text` the text cursor.

## Menus, dialogs, dragging

- **Native popup menus** are light in the dark mode too; the app draws its own menus. `menu_set_bar` keeps only the handler, because the app draws the menu bar.
- **File dialogs** show either files or folders. Asked for both, the dialog is for folders. `message` replaces a missing title.
- **Message dialogs** need the manifest of `scripts/build_windows.ps1`. Without it a box with "OK" and "Cancel" appears, which knows only the first button and the one
  for Escape, and no checkbox. They follow the light mode.
- **`shell_open_url`** refuses files on other computers.
- **`shell_trash`** fails where there is no Recycle Bin (network drives, some removable ones) instead of deleting for good.
- **File promises** (mails from Outlook, files inside of a ZIP window) cannot be dropped.
- **The search text** is not shared with other programs.
- **Accessibility**: nothing yet, see `gfx.md`.

## Single instance

The first instance holds `main.lock` open in the data folder and listens at a named pipe whose random name is in `main.pipe` there. If the folder cannot be written,
every start is a first one.
