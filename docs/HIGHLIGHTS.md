# highlights

`src/highlights` is Hypercode's only syntax highlighter: a port of `@pierre/highlights` (`upstream/pierre/packages/highlights`
and the macros it uses from `wat-tools`). Every language is a hand-written lexer over UTF-8 bytes. There are no grammars.
It runs in the app; the 206 fixtures of upstream have not been ported yet.

1. [Interface](#interface): for whoever calls the package
2. [How it works](#how-it-works)
3. [Adding a language](#adding-a-language): for whoever ports a lexer
4. [Pitfalls](#pitfalls)

## Interface

Lines and columns are **0-based**, columns and offsets are **UTF-16 units**, ranges exclude their end. Monaco is 1-based:
convert at the call.

### Tokens

A line is a slice of `Token_Run {end, type, language}` (8 bytes). A run starts where the previous one ends, or at 0. The runs
cover the line without its terminator. An empty slice is an empty line, a line not tokenized yet, or one over `max_line_length`.

- `type` is a `Token_Type`. `token_type_name` gives the name themes use (`keyword.control`), `token_type_by_name` the reverse.
- `language` is the `Language_Id` whose lexer made the run: CSS inside HTML, the language of a Markdown fence. Neighbouring runs
  can differ in language only.
- `token_class(type)` is `.Comment`, `.String`, `.Regex` or `.Other`, for bracket matching, auto-closing and comment commands.
  `bracket_ignored_ranges(runs)` gives the joined parts to skip. `token_at(runs, column)` finds the run at a column.

Runs never contain colours. A theme is a table with one style per `Token_Type`, built once from `theming`; changing it needs
no tokenizing. This package does not import `theming`.

### Languages

`language_by_name("tsx")` accepts names and aliases in any ASCII case. `LANGUAGE_*` are the ids. `language_is_ported` is false
while a language has no lexer: its text is then one `.None` run.

### Documents under edit: `Live_Tokenizer`

```odin
t := live_tokenizer_create()
live_tokenizer_reset(t, LANGUAGE_TYPESCRIPT, model_line_count, version)

// on every change event; all edits refer to the document before the event, in any order
err := live_tokenizer_apply_edits(t, edits, new_line_count, version)

// then, and later while idle until `done`
result := live_tokenizer_run(t, source, {budget = time.Millisecond, until_line = last_visible + 1})
for r in result.changed { /* repaint lines [r.from, r.to) */ }
runs := live_tokenizer_line(t, line)
```

- **Text stays in the model.** `Text_Source.read(data, line, offset)` returns the next piece of a line from a UTF-16 offset,
  terminator included, and an empty slice at the line's end. Pieces may split surrogate pairs, so a piece tree can hand out its
  chunks as they are. A line is read once, when the tokenizer reaches it.
- **Edits** carry the replaced range and the new text. `apply_edits` tokenizes nothing: it moves lines, marks the edited ones and
  keeps other pending work. Edited lines have no runs until `run` reaches them; other lines keep their old ones.
- **`new_line_count` must be the model's.** It reveals the one case the edits do not show: a CR and an LF that become neighbours.
- **`run`** goes through pending lines in document order. After the edited lines it stops as soon as a line ends in the state it
  had before. `changed` lists the lines whose runs are new or different. Each call makes progress, even with a tiny budget. The
  clock is read about every 4 KiB, and a line longer than that is continued by the next call. Budget 0 finishes everything.
- **`live_tokenizer_pending_from`** is the first line that may be out of date.
- **`max_line_length`** (set the field) leaves long lines without runs. Their state still counts, so later lines are right.
- On an error (`Edit_Error`) nothing changes. `reset` with the current model recovers.

### Worker threads

There is no global mutable state after start-up. One tokenizer belongs to one thread at a time; different ones are independent.
To tokenize in the background:

1. The worker owns the `Live_Tokenizer`. The UI thread sends `{edits, line count, version, snapshot}`, with a snapshot that does
   not change (a piece tree root).
2. The worker calls `apply_edits`, then `run` with a budget of a few milliseconds and a `Text_Source` over **that** snapshot. It
   looks for new messages between two calls. It keeps the snapshot until the next edit or `done`: a run after an edit must read
   the document of that edit.
3. After each `run` it calls `live_tokenizer_copy(t, result.changed)`, which returns `Line_Tokens` it can give away, and sends them
   with `t.version` and the ranges.
4. The UI thread moves its stored lines when it edits. A result may be older than its document. Do not drop it: the worker will not
   report those lines again. Move its ranges through the edits made since `version`, skip lines those edits replaced (the worker
   reports them after it gets the edits), and store the rest.

For the visible lines a synchronous `run` of about a millisecond on the UI thread is the simpler design, with idle time for the rest.

### Whole texts and streams

- `highlight(h, language, text)` takes `[]u16` or a UTF-8 `string` and returns `Line_Tokens`: for hovers, previews, diffs.
- `highlight_html(h, language, text, &theme)` is "copy with syntax highlighting": `<pre><code>` with inline styles. `Html_Theme` is
  plain data: colours `0xRRGGBBAA` (0 inherits), weight, italic.
- `Stream_Tokenizer` takes text that only grows. `push` returns the lines it completes, `end` the rest. Chunks may split code points.

`Highlighter` is the reusable scratch state of `highlight` and `highlight_html`.

## How it works

| File | Content |
|---|---|
| `lexer.odin` | `Lexer`: buffer, cursor, saved state, records, checkpoints. Replaces WebAssembly globals and memory |
| `scan.odin` | byte classes, vector scans, keyword tables |
| `shared_*.odin` | code several lexers share (`common.wat`, `sig.wat`, `embed.wat`, `languages.wat`) |
| `lang_*.odin` | one per upstream `langs/*.wat` |
| `live.odin`, `live_state.odin` | incremental tokenizing; line states |
| `highlighter.odin`, `tokens.odin` | the rest of the interface |
| `*_generated.odin` | token and language tables, Unicode ranges, the registry |

A lexer reads `[h.ptr, h.end)` and calls `emit(h, token, lhs, rhs)` for each token and `emit_gap` for whitespace, which extends the
token before it. It has three ways to stop and go on:

- **Chunk end.** A live document is lexed one line per chunk. What a construct needs to go on is in `h.stream_*` fields. The lexer's
  locals are saved in `h.checkpoints.<name>`. Together with the nesting stacks in use they are the **line state**: bytes, stored once
  per distinct value, so comparing two states compares two ids.
- **Suspension** inside a long line. At the head of its main loop, a lexer past `h.live_limit` saves all its locals in `live_locals`
  and returns. Only the outermost lexer does this.
- **Embedding.** A lexer runs another one by narrowing `h.end`. `h.stream_depth` keeps the inner one from saving a checkpoint.
  `language_scope(h, LANGUAGE_X)` marks records until the calling procedure returns.

## Adding a language

One upstream file `langs/<name>.wat` becomes one file `lang_<name>.odin`. No other source file changes.

```sh
python3 -I scripts/gen/highlights_wat2odin.py <name>   # writes src/highlights/lang_<name>.odin
python3 -I scripts/gen/highlights_registry.py          # after every new or renamed lexer
sh scripts/check.sh highlights
```

The first command writes a draft: all twelve reference lexers and the `shared_*` files came from it. It overwrites the file, so
run it once, then review and edit by hand. **Reviewing means reading the draft next to the WAT file**, with the pitfalls below.
Of the reference files, `lang_go.odin` was compared line by line and `lang_javascript.odin` in large part. For all of them a script
compared each procedure's calls, tokens and state writes with the WAT.
`--stdout` prints instead. It needs no other lexer to be ported. In a scratch copy, drafts of all 174 upstream files translate and
type-check together; they are not in `src` and nobody has reviewed them.

Several agents can work at once. The registry is regenerated from what is on disk, so if two of them write it, running the script
again settles it. Never edit it by hand. It finds things by name:

| In `lang_*.odin` | Meaning |
|---|---|
| `hl_<x> :: proc(h: ^Lexer)` | entry point, matched with upstream's language table |
| `<X>_Stream :: struct #packed` | globals upstream captures in live line states; fields appear on `h` |
| `<X>_State :: struct` | other globals and memory regions; fields appear on `h` |
| `<X>_Carry :: struct #packed` | locals saved between chunks, at `h.checkpoints.<x>` |
| `<x>_init :: proc(h: ^Lexer)` | sets state that does not start at zero |
| `<x>_live_stack` | the stack a lexer publishes with `live_stack_used` |

Until a lexer exists, the registry supplies fallbacks for what others call in it: entry points give plain text, "resume" procedures
do nothing. They disappear once the real procedure is there.

### WAT to Odin

| WAT | Odin |
|---|---|
| `(global.get $ptr)`, other globals | `h.ptr`, `h.<snake_case>` |
| `(i32.load8_u p)`, wider loads | `byte_at(h, p)`, `load16/32/64/128(h, p)`; 0 past the buffer |
| `(call $xByte p)` | the lexer's own bounded read: 0 at or past `h.end` |
| `(i32.eq (i32.load p) (i32.const "text"))` | `match_at(h, p, "text")` |
| `byteset.get "..." c` | `in_set(c, {'a', 'b'})`, with `DIGITS`, `LETTERS`; add `c >= 0x80 \|\|` when the set has high bytes |
| `(i32.le_u (i32.sub c "0") 9)` | `is_digit(c)`; also `is_letter`, `is_space`, `is_hex`, ... |
| `keyword-table` | a `Keyword_Table` with an `@(init)` procedure |
| `keyword-table.value` / `.get` | `keyword_value` (value or `NONE`) / `keyword_group` (1-based, 0 if absent) |
| `memory-region` | an array in the `_State` or `_Stream` struct, indexed by element |
| `$mem.streamDelimiter`, `$mem.lexLowerScratch` | addresses `DELIMITER`, `LOWER_SCRATCH` in the source buffer |
| `enum.get $Token.x.y` | `TOKEN_X_Y` |
| `func-variant` that fixes a global | a procedure that sets the field, calls the base and restores it |
| `block`/`loop` with `br_if` | `for`, `if`, `switch`; a labelled block and `break name` where control really jumps |
| `checkpoint` code the build adds | the `_Carry`, `_Locals` and `stream_root` code at both ends of the entry point |

### Worked example

From `json.wat`: after a comma, the next string is a key again if the innermost container is an object.

```wat
(if (i32.eq (local.get $c) (i32.const ","))
  (then
    (local.set $expectKey (i32.const 0))
    (if (i32.and
          (i32.gt_u (local.get $depth) (i32.const 0))
          (i32.le_u (local.get $depth) (i32.const 1024)))
      (then
        (local.set $expectKey
          (i32.load8_u (i32.add (i32.const $mem.jsonStack-1) (local.get $depth))))))
    (global.set $ptr (i32.add (global.get $ptr) (i32.const 1)))
    (call $emitTok (enum.get $Token.punctuation.delimiter) (local.get $lhs) (global.get $ptr))
    (br $next)))
```

```odin
if c == ',' {
	expect_key = false
	if depth > 0 && depth <= 1024 {
		expect_key = h.json_stack[depth - 1]
	}
	h.ptr += 1
	emit(h, TOKEN_PUNCTUATION_DELIMITER, lhs, h.ptr)
	continue
}
```

- `$jsonStack` holds only 0 and 1, so it is `[1024]bool`, and the address `jsonStack-1 + depth` is the index `depth - 1`.
- The `depth <= 1024` check is upstream's. Without it a deeper document would index out of bounds and stop the program.
- `(br $next)` goes to the head of the main loop: `continue`.
- `depth` and `expect_key` live across chunks, so they are in `Json_Impl_Carry`. The stack is read by the next line too, so the lexer
  ends with `live_stack_used(h, LANGUAGE_JSON, depth)`.

## Pitfalls

- **Unsigned by default.** Bytes, positions and tokens are `u32`, and `c - '0' <= 9` relies on wrapping. Where WAT uses `lt_s` or
  `ge_s`, compare `i32(x)`. The usual case is `i32(kind) >= 0` for "the word is in the table".
- **0 is "no position".** Input starts at `INPUT`, never 0, so upstream's `if (local.get $close)` works. Do not turn positions into
  offsets from the start of the input.
- **Reads past the end.** `h.end` can be the end of an embedded range with more source behind it. An unguarded read sees that source.
  Keep each guard, and keep each place that has none: both decide tokens.
- **A cursor can pass `h.end`.** Scans leave such a cursor alone. Clamping it back would emit bytes twice.
- **`and`/`or` do not short-circuit in WAT.** `&&` is right only if the right side has no effect. A call that moves `h.ptr` or a
  `local.tee` must run first, in its own statement. The same goes for both arms of `select`.
- **`local.tee` inside a condition** assigns even when the condition is false.
- **Locals start at zero once per call, not per iteration.** A variable declared inside the loop loses its value; do that only if every
  path sets it before reading it.
- **Addresses become element indices.** A procedure that returns an address inside a region returns an index here: 12 bytes into a
  region of `u32` is 3. The translator got this wrong at first, and it type-checked.
- **Array bounds.** WAT writes past a full stack into padding or guards it. Odin stops the program. Every push needs its limit check.
- **A missing `_Carry` field shows up only in live documents**: whole texts are right and lines go wrong after an edit. A field that
  should not be there is harmless to output but keeps states from being equal, so edits retokenize too much.
- **Clear what a construct leaves behind.** Upstream resets fields at the end of constructs only to make states equal again. Those
  lines look useless. Keep them.
- **Entry points**: `language_scope` first; `live_enter` before anything that can call another lexer; `h.stream_depth = false` at the
  end only if `stream_root`.
- **UTF-8.** Bytes from 0x80 count as identifier bytes in most lexers. JavaScript asks `is_id_start` and `is_id_continue`.
- **File names.** Odin takes suffixes such as `_js`, `_linux` or `_arm64` as build targets and skips the file without a word. That is
  why the JavaScript lexer is `lang_javascript.odin`.
- **Names.** `len`, `context` and other Odin words get another name or a trailing `_`.
