# Gaps: `src/wb_settings`

- Lists in the settings UI reorder with Move Up/Down, not by dragging.
- `.tmTheme` themes and ZIP64 archives are refused with a message.
- Import leaves out settings and commands that Hypercode does not have, and says how many before writing.
- The font command sets only `editor.fontFamily`.
- Installing a theme package replaces other versions of the same package without asking.
- Elsewhere: `workspace_update_setting` falls back to the first folder's file with a generic error; the `settings.*` colours are not
  registered, so the CSS uses its fallbacks.
