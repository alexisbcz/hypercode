# Gaps: UI half of platform (`src/platform_ui`)

Status: type-checked only, never run.

## Unfinished

- **Trees**: `src/trees` is a file tree, not a general object tree. WorkbenchObjectTree and its data, async and compressible variants, the
  quick tree (`quickinput/browser/tree/*`) and sticky separators in the quick pick are not ported. Nothing in scope opens a quick tree.
- **WorkbenchTable** (listService.ts) is not ported.
- **Quick input in an auxiliary window** closes with its window. Upstream moves it to another one, but a `dom` node cannot change documents.
- **Zoom levels** are ignored in the action list (zoom = 1).
- **Sorting** that upstream does with localeCompare is approximate: there is no ICU.
- **Touch gestures**: `dom` has no touch events.

## Done elsewhere (one library per job)

- Toasts and notification center, the dialog queue (native macOS sheets or `base_ui`'s modal dialog, setting `window.dialogStyle`), file
  dialogs and progress: `src/workbench` implements the service interfaces of `platform`. Upstream has them in vs/workbench too.
- clipboard/browser, layout/browser and the formats of dnd/browser: `platform`.

## Not ported by scope

- actionWidgetDropdown, multiSelectDropdown, tabbedActionListWidget and quickPickPin are not in `docs/monaco-files.tsv`.
- Ids of accessible views of features that are out of scope.
- Options `title` and `description` of the action list: only for the action sheet on phones.

## Different behaviour

- **Context menus** are native by default. They have no initial selection and no radio marks.
- **No top layer**: popovers use `position: fixed`.
- **Native hovers** show only a title. The last hover of a widget that is gone loses its callbacks.
- **Paged lists** set no context keys for focus and selection (as upstream).
- **Quick input styles** are not computed again on a theme change; the CSS variables in them follow the theme.
- **Accessibility**: the system setting "reduce transparency" is never reported.
- **Action list**: the toggle icon of a section is computed when rendered. When the popup is closed from outside, `on_hide` gets
  `did_cancel = false`.
