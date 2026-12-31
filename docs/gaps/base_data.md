# Gaps: base data (`src/base`, data part)

## Not ported (project owner's decision)

product, policy, defaultAccount, validation, hotReload*, marshallingIds, verifier, symbols, skipList, prefixTree, and every
file that `docs/monaco-files.tsv` does not list.

## Helpers skipped because Odin covers them

- **arrays**: coalesce, arrayInsert, insertInto, asArray, range, isNonEmptyArray, isFalsyOrEmpty, pushMany, tail, reverseOrder,
  compareBy, numberComparator, removeFastWithoutKeepingOrder, shuffle, sumBy, commonPrefixLength, forEachAdjacent
  (`core:slice`, `append`, `inject_at`, `unordered_remove`, a loop, or a plain comparator procedure). `CallbackIterable`
  has no `filter` and `map`; put the condition into the callback. `arrays_splice` does not return the removed items.
- **Not used by any listed file**, so also skipped: sortedDiff, delta, top, topAsync, tieBreakComparators, compareUndefinedSmallest,
  Permutation, MonotonousArray, findFirstMax, findFirstMonotonous, equalSets, diffMaps.
- **arraysFind**: findLast, findLastIdx, findMaxIdx, mapFindFirst (loops).
- **iterator**: everything (slices and `for`).
- **collections**: groupBy, groupByMap (`arrays_group_by` or a map). **map**: LinkedMap (`Js_Map`), MRUCache, CounterSet, SetMap,
  NKeyMap, mapsStrictEqualIgnoreOrder.
- **equals**: the variants that return closures. `structuralEquals` is `js_value_equals`.
- **objects**: only for `Js_Value`: clone, clone_and_change, mixin, equals, stringify with sorted keys. No deepFreeze,
  safeStringify, filter, distinct, getAllPropertyNames or proxies: these values are Odin structs.
- **types**: everything (type guards, assertions, mapped types); static types and unions do this.
- **functional**, **sequence**, **codiconsUtil** (the icons are a constant table).
- **resources**: distinctParents, toLocalResource.
- **platform**: browser and web worker flags, user agent, `setTimeout0` (use async.odin), `isLittleEndian` (`ODIN_ENDIAN`),
  process environment (`core:os`).
- **network**: FileAccess, RemoteAuthorities, COI, connection tokens, and the schemes that no ported file uses.
- **keyCodes, keybindingLabels**: Electron accelerators.

## Behaviour that differs

- `vs/nls.ts` is not ported: the modifier labels are English literals.
- `Js_Object` keeps integer-like keys in insertion order; JavaScript moves them to the front.
- `Uri` has no cached string forms, no `toJSON`/`revive`. Creation returns `ok = false` where upstream throws.
- `ternary_search_tree_for_strings` works on bytes. Lookups are the same; the order of entries can differ from upstream's UTF-16
  order for characters above U+FFFF.
- Lower-casing and `ignore_path_casing` in `ext_uri_relative_path` go by code point, upstream by UTF-16 unit.
- `to_uint32` stays positive from 2^31 on; upstream's `| 0` turns such values negative.
- `resources_dirname` corrects a relative result without upstream's console error.
- `Lazy` does not catch errors: an executor that can fail must return the error as part of its value.

## Upstream bugs kept

- Ternary search tree: deleting a node with two children loses the subtree below its successor; `delete_superstr` also drops the
  left and right siblings; `find_substr` skips falsy values.
- `vs_data_transfer_append` replaces the existing items if the mime type is not in lower case.
