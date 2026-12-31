# Gaps: editor/common, part 2 (`model/` and `tokens/`)

Status: type-checked only, never run. Files: the piece tree (rb_tree_base, piece_tree_base, piece_tree_text_buffer, ..._builder),
text_model, text_model_search, interval_tree, edit_stack, the bracket pairs tree (length ... bracket_pairs_tree, bracket_pairs_impl),
guides_text_model_part, indentation_guesser, line_tokens, sparse_*, text_model_tokens, tokenization_text_model_part_impl, text_file.

## Replaced by package `highlights`

- textModelTokens.ts, abstractSyntaxTokenBackend.ts, tokenizerSyntaxTokenBackend.ts are the small text_model_tokens.odin.
- contiguousMultilineTokens.ts, its builder, contiguousTokensEditing.ts and contiguousTokensStore.ts do not exist: the tokenizer
  stores its runs itself. Line_Tokens are built from them when somebody asks for a line; about 2000 lines are cached.
- Lines are tokenized in document order. Upstream guesses the tokens of visible lines far below the finished part from their
  indentation (tokenizeHeuristically). After a jump to the end of a large file those lines stay plain until the idle work gets there.
- `editor.maxTokenizationLineLength` is not read; its default, 20000, is used. Longer lines have no colours.
- A document of more than 20 MB or 300000 lines is not tokenized, as upstream.

## Behaviour that differs

- textModel.ts: flush and end-of-line events carry no text; readers ask the model. Content events are borrowed for the call.
- text_model_get_line_content and Line_Tokens are borrowed until the next edit. Line_Tokens also stay readable until control returns
  to the event loop if only colours change.
- Snapshots return the pieces as they are stored; upstream joins them into chunks of 64 KB.
- Changing the options of a decoration keeps its position in all cases; upstream uses a wrong offset for nodes whose changes are pending.
- editStack.ts: splitting an element for several files gives the undo service copies, because it owns what it gets.
- Colorized bracket decorations have empty ids, and queries for owner 0 leave them out.
- bracketPairsTree: brackets are found with a table by first character instead of a regular expression. After "set value" the tree is
  built again when somebody asks for brackets. Without a tree (more than 5 million units) getBracketPairsInRange and
  getBracketsInRange return nothing, as upstream.
- bracketPairsImpl.ts: the cancellation of a search is the parameter max_duration.
- Invalid semantic tokens are reported without their numbers.
- Undo elements are one block of memory in native byte order; they are not made for files.

## Files on disk

text_file.odin follows workbench/services/textfile/common/encoding.ts, which is outside of `editor/common`. It reads and writes
UTF-8, UTF-8 with BOM, UTF-16 LE and BE. Missing: all other encodings of `files.encoding` and guessing them
(`files.autoGuessEncoding`), which upstream leaves to iconv-lite and jschardet. A file in such an encoding opens with U+FFFD for
the invalid bytes; has_invalid_bytes says so, and the caller must warn before it saves such a file. Detecting a different encoding
needs a table per encoding; CoreFoundation has them if this is wanted.
createTextBufferFactoryFromStream is replaced by Text_File_Decoder.

## No consumer in scope, not ported

- fixBrackets.ts, textModelStringEdit.ts, textModelText.ts, tokenWithTextArray.ts, fixedArray.ts.
- annotations.ts and tokenizationFontDecorationsProvider.ts: font tokens do not exist.
- flattenLists, ArrayListAstNode, the FastTokenizer for strings and findClosingTokenText of the bracket tree (tests and fixBrackets).
- lineTokens.ts: class names, inline styles and the debug helpers. There is no CSS; use line_tokens_get_presentation and colour ids.
