# Gaps in `gfx` on Linux

SDL 3 (windows, input, clipboard), OpenGL 3.3, FreeType, HarfBuzz and fontconfig. How it is built: docs/PLATFORMS.md.

**Keys and input methods**

- No key event for a dead key, nor for keys that the input method takes: SDL keeps them to itself. The text arrives; the "Process" key of
  browsers does not.
- SDL makes no text on a Wayland desktop without `text-input-v3` (weston). There it comes from the key events: no dead keys, no input method.
- Input methods see only the composition, not the document around the caret (as on macOS).
- There is no emoji panel to open and no beep.

**Windows**

- Wayland tells no program where its windows are and does not let it place them: positions of the last session are kept but not applied there.
- Windows without a system title bar have no shadow and no rounded corners; resizing works from 4 points at the edges, 14 at the corners.
- A press in the title area reaches the content as one press and release: SDL gives such presses to the window manager.
- SDL 3.4 sends a click twice on X11 when press and release arrive together; the second one is dropped if it follows within 3 ms.
- The menu of the window manager (right click on a title bar) is not offered.
- High contrast and reduced motion of the desktop are not read, only light and dark.
- No momentum after a touchpad scroll: SDL reports only the movements themselves.
- Cursors without a counterpart in SDL (grab, copy, alias, zoom) use the nearest one.

**Clipboard and dragging**

- Nothing can be dragged out of the window: SDL has no drag source. Inside of it dragging works as everywhere.
- While files are dragged over the window their names are not known; they come with the drop.
- The primary selection (middle click pastes) is not used. The text of the search field is shared only inside of the program.

**Dialogs and menus**

- File panels come from the desktop portal or zenity. They take files or folders, not both at once; without portal and zenity there are none.
- Message boxes, context menus and the menu bar are drawn by us (`title_menus.odin`), whatever `window.dialogStyle` says.
- "Open Containing Folder" needs a file manager that knows `org.freedesktop.FileManager1`; others get the folder without a selection.

**Text**

- Bidirectional text follows UAX #9 without explicit embeddings and isolates, and without the rule for bracket pairs.
- Colour fonts: bitmaps, COLR v0 and v1. Blend modes of hue, saturation, colour and luminosity are drawn as normal ones, and the entry
  "colour of the text" is black.
- No subpixel antialiasing: grey only, as on macOS.

**Pictures**

- PNG, JPEG, GIF (first image), BMP, ICO, ICNS, QOI, TGA and Netpbm. Not: WebP, AVIF, HEIC and TIFF.
- PNG (`base/png.odin`) and JPEG (`jpeg.odin`, used by `dom` on every system) are our own: `core:image` ends the program on some damaged JPEGs, has no progressive ones,
  and a damaged PNG lets it run forever while it fills the memory. Colour profiles and gamma are not applied.
- `terminal/frame.odin` (Kitty graphics, all systems) and the pictures of `dom` still read PNG with `core:image`: that fault is open there.
  `base.png_decode` can take its place.

**Accessibility**: nothing (AT-SPI); `accessibility_other.odin` has the empty procedures.

**Not tried**: a real GPU (all tests ran on Mesa's software renderer, where each blink of the caret costs about 150 ms of processor time),
GNOME and KDE sessions, several screens with different scales, touchpads, dropping files, the desktop portal (only zenity), x86-64.
