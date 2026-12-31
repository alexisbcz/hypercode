# Gaps: base text (`src/base`, text part)

Status: type-checked only, never run.

## Dropped by scope decision

diff/diff.ts, diff/diffChange.ts, tfIdf.ts, marshalling.ts, jsonErrorMessages.ts, search.ts. Of jsonSchema.ts only the data types
exist; `TypeFromJsonSchema` and `getCompressedContent` do not.

## Owned by package `regex`

createRegExp, regExpLeadsToEndlessLoop, escapeRegExpCharacters.

## Skipped: no caller among the files of docs/monaco-files.tsv

- strings.ts: format2, count, truncate, truncateMiddle, truncateLongLines, joinStrings, splitLinesIncludeSeparators, indexOfPattern,
  getIndentationLength, replaceAsync, charCount, escapeControlAndFormatCharacters, lcut, rcut, forAnsiStringParts, removeAnsiEscapeCodes,
  removeAnsiEscapeCodesFromPrompt, stripUTF8BOM, fuzzyContains, uppercaseFirstLetter, getNLines, multibyteAwareBtoa, Ellipsis.
  convertSimple2RegExpPattern: its only caller (filters) matches `*` by hand.
- path.ts: format, parse, toNamespacedPath, delimiter.
- extpath.ts: isUNC, isValidBasename, isEqual, sanitizeFilePath, removeTrailingPathSeparator, isRootOrDriveLetter, getDriveLetter,
  indexOfPath, parseLineAndColumnAware, randomPath.
- glob.ts: getEmptyExpression, isEmptyPattern, isRelativePattern, getBasenameTerms, getPathTerms, patternsEquals, the
  "exclude exception" helpers. GLOBSTAR, GLOB_SPLIT and splitGlobAware are private.
- json.ts: getLocation, getNodePath, contains, findNodeAtOffset. setObjectProperty is `js_object_set`.
- filters.ts: matchesStrictPrefix, fuzzyScoreGraceful. matchesCamelCase, matchesContiguousSubString, matchesSubString and isPatternInWord are private.
- fuzzyScorer.ts: scoreFuzzy, scoreItemFuzzy, compareItemsByFuzzyScore, createItemsByFuzzyScoreComparator. Quick open of files in the
  app will probably want them.
- comparers.ts: every compareFileNames* and compareFileExtensions* variant except compareFileNames, comparePaths. A file explorer
  with VS Code's sort orders would want them.
- labels.ts: getPathLabel, tildify, untildify, shorten, template, mnemonicMenuLabel, unmnemonicLabel, splitRecentLabel.
- date.ts: getExpirationTime, isExpired, getRemainingTimeInSeconds, fromNow, fromNowByDay, getDurationString, toLocalISOString,
  safeIntl.DateTimeFormat, safeIntl.Locale. safeIntl.NumberFormat exists only as `intl_default_locale`.
- htmlContent.ts: escapeUntrustedMarkdown, escapeMarkdownLinkLabel, appendEscapedMarkdownInlineCode, escapeDoubleQuotes,
  removeMarkdownEscapes, parseHrefAndDimensions, resolveWithBaseUri, createMarkdownLink, createMarkdownCommandLink, isPortableLinkTarget,
  isPortableMarkdownTarget. isMarkdownString is a JavaScript type test.
- hash.ts: isStringInSample, hashAsync. iconLabels.ts: markdownEscapeEscapedIcons. normalization.ts: normalizeNFC. uuid.ts: isUUID.
- mime.ts: getMediaOrTextMime, getMediaMime, getExtensionForMimeType, normalizeMimeType, isTextStreamMime.
- numbers.ts: formatTokenCount, rot, Counter, randomChance.

## Different behaviour

- Intl: only the word segmenter exists; `intl_segmenter_segment` returns all segments at once.
- glob: sibling clauses are checked synchronously; the variant that returns a Promise is missing.
- UTF-8 cannot hold a lone surrogate. Where upstream would produce one in a `string` (JSON escapes, conversions), it becomes U+FFFD.
- Markdown_String: `undefined` and false are the same, and equal command lists are equal (upstream: the same object). This only
  avoids needless updates in `markdown_string_equal`.
- filters: matches_fuzzy matches `*` by backtracking, like the JS expression, without a time limit.
- unicode_data.odin comes from Python's Unicode 17.0.0 tables, not from upstream, because JS engines have these tables built in.

## Linux

- Dates, collation and word segmentation use ICU, loaded at runtime (version 50 to 99). Without it, or with `HYPERCODE_NO_ICU=1`, there are
  simple rules: letters without their accents, numbers by value, no words for languages without spaces (Japanese: one segment a character),
  and dates in English form.
- The locale is the first of `LC_ALL`, `LC_MESSAGES` and `LANG`; `LANGUAGE` and `LC_TIME` are not read. `C` and `POSIX` count as `en`.
- `core:sys/posix` (dev-2026-09) has the x86 values of `O_NOFOLLOW` and `O_DIRECTORY` for arm64 too, where they mean something else: `.NOFOLLOW`
  is silently ignored there. Use `base.file_no_follow()`. Its `WIFSIGNALED` says yes for the exit
  code 0 on Linux: use `base.process_ended_by_signal`.
- `base.spawn_process` needs glibc 2.34 (`posix_spawn_file_actions_addclosefrom_np`): Ubuntu 22.04, Debian 12, RHEL 9 or newer. No musl.
- The trash is that of freedesktop.org. A volume where neither `.Trash/$uid` nor `.Trash-$uid` can be made has none: the user is asked to
  delete for good. The cache `directorysizes` is not written; file managers then compute the sizes.

## Windows

- Type-checked only. `scripts/windows_sys_test` checks collation and dates on a real system.
- Collation is `CompareStringEx` with the language of the user, not ICU: the order of signs and of rare scripts can differ from macOS.
- Word segments and the IANA name of the time zone come from the `icu.dll` of Windows 10 1903 and later. Without it words are split by a simple rule for letters, spaces
  and signs, and the time zone is "UTC".
