# regex gaps

`src/regex` is type-checked only; nothing has been run.

- `\p{Script_Extensions=...}` / `\p{scx=...}`: no source in `upstream/` has the data. Compiling one reports
  `Unsupported_Property` instead of silently using `Script`.
- `v` flag properties of strings (`RGI_Emoji`, `Basic_Emoji`, `RGI_Flag_Sequence`, ...): same reason, same error.
  `Emoji_Keycap_Sequence` works, and so do nested classes, `--`, `&&` and `\q{}`.
- Property tables are Unicode 16 (Oniguruma's); case mapping is Unicode 17 (Python's). Node 26 uses 17 for both.
- Limits that ECMAScript does not have: 250 nested groups, 32,767 captures, 4 Mi pattern units, a step budget and a backtrack
  stack limit. The last two are settings of `Matcher` and end a search with their own status, never as "no match".
- A `Chunk_Reader` must present the line endings the pattern should see. VS Code runs multi-line searches on text joined
  with `\n`; for CRLF models the reader or the caller has to do that and map the offsets back.
