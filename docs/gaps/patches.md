# patches

Port of `@pierre/patches` 100% native, plus the operations that Pierre Diffs took from jsdiff.

Left out:
- jsdiff kinds that nothing in scope calls: words without whitespace, sentences, CSS, JSON, trimmed lines, and the DMP/XML converters.
- Asynchronous (callback) diffs. Run a diff on a worker with `base.job_run`; the workspace is per thread.
- `parsePatch`. Pierre Diffs has its own patch parser (`parsePatchFiles`), which belongs to `diffs`. `Structured_Patch` holds no
  Git extended headers (rename, mode, index).
- `init(module)`, WASM loading and the checks for unsupported options have no native meaning.

Differences:
- `set_memory_limit` limits what each thread keeps between calls, not a WASM memory.
- File names are UTF-8; a malformed byte becomes U+FFFD in a UTF-16 patch.
- The `Index:` line is not quoted, as in jsdiff 9.0.0 and upstream `patches`.
