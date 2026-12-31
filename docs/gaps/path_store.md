# path_store

One engine: the struct-of-arrays tables of `path-store-wat`, with the complete `PathStore` behaviour around it. They ingest
presorted paths fastest (only the part that differs from the previous path is scanned), use about 40 bytes per node, and
handle all edits too. The JavaScript builder, node objects and `StaticPathStore` are not ported; Pierre Trees does not need them.

Left out:
- `getVisibleTreeProjection` and `createVisibleTreeProjection` (one object per row). `path_store_get_visible_tree_projection_data`
  returns the same data as arrays, which is what Trees uses.
- Benchmark instrumentation, `init(module)`, shared WASM memory and buffer transfer have no native meaning.
- `stageCompact` with workers became `Compact_Loader`: the caller feeds it, on any thread, and swaps the finished store in.
  `wait()` callbacks that yield to the browser are not needed for that reason.

Differences:
- Strings are not cached per node, so `Cleanup_Result` has no `cachedPathEntryCount` fields.
- Paths are UTF-8 bytes. Escapes (U+E000) exist only in the presorted-bytes and compact formats. JavaScript's UTF-16 order is kept.
- `File_Search` starts over when the store is edited between two steps; upstream continues on changed tables.
- Scheduler: tasks report through `scheduler_resolve`/`scheduler_reject` and `on_complete` in place of promises. A task has no
  external AbortSignal: call `scheduler_cancel`. Handles of ended tasks have no status; `on_complete` reports it.
- An event listener that is registered twice is called twice (upstream: a Set).
