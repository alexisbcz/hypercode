# Gaps: platform (non-UI half)

Status: type-checked only, never run.

## Not ported by scope decision

telemetry, user data profiles, policy, managedSettings, experiment, extensions, agentHost, agentsWindow, chat and notebook parts, web embedding.
With them: menu ids of chat, agents and notebooks (`scripts/gen/gen_platform_menus.py` lists the prefixes), dnd transfers of chat, notebook
cells and web file handles, window types of agent windows, Electron window configuration.

## Not ported: nothing to port to

- registry/common/platform.ts: typed globals filled by `register_*` procedures. instantiation: the `Services` struct.
- webWorker/*: jobs of `base`.
- files/browser/htmlFileSystemProvider.ts, webFileSystemAccess.ts: only for browsers.
- defaultAccount: a Microsoft/GitHub account.
- clipboardService.ts: the WebKit workarounds and triggerPaste. Find text and resources use the system pasteboards.
- Electron accelerators of resolved keybindings, also in the debug dump: `base.Resolved_Keybinding` has none. A native menu must build its
  key equivalents from `get_chords`, and call `keybinding_service_dispatch_by_user_settings_label`.

## Left for others

- UI agent: accessibility/browser (accessibilityService, accessibleView, registry), actionWidget/browser, actions/browser (toolbar, menu
  entries, actionViewItemService), contextview, hover, list, opener/browser/link, quickinput (common and browser).
- theme/browser/defaultStyles.ts: needs the style structs of `base_ui`.
- history: ContextScopedHistoryInputBox, ContextScopedFindInput and ContextScopedReplaceInput need `base_ui`. Give their input to
  `history_navigation_context_create`. Focus changes come through `history_navigation_context_set_focused`, not through events.
- Interfaces without an implementation here (the application sets them in `Services`): notification, dialog, file_dialog, progress,
  editor_progress, layout, accessibility, workspace, workspace_trust, trust_enablement, trust_requests.
- Context key targets and focus: `platform` does not import `dom`. Install `set_context_key_target_hooks`.
- System-wide keybindings (`system_wide`) are parsed and kept, but nothing registers global hot keys with macOS.
- keybindingEditing.ts (changing keybindings.json from a UI) is in vs/workbench and not ported; `base` has the JSON editing it needs.

## Unfinished

- windowsKeyboardMapper.ts, the Wayland keymap setting
  and the layout detection from key presses (keyboardLayoutOfKeyPress.ts) are not ported.
- The ISO/ANSI swap of the keys left of "1" and "Z" is not handled in the keyboard layout reader; `gfx` reports the same codes, so both agree.
- Label formatters that upstream caches between sessions for remote extensions (`registerCachedFormatter`) are not ported.
- files: getCompressedContent.
- window: IPartsSplash.
- storage: optimize, logging and switching of profiles.
- keybindings: dynamic keybindings of StandaloneKeybindingService that override the user's; rules can be added to the registry at run time.
- Drag and drop: the caller supplies the drag's data and formats through `Drag_Data`.

## Different behaviour

- **Storage** is one JSON file, not SQLite. Application-shared state is part of the Application scope.
- **File watching** uses FSEvents instead of parcel-watcher and fs.watch. When the system drops events, the folder is scanned again. The polling
  option is not supported; requests for paths that do not exist yet are always polled.
- **Files**: the errors for "too large" and "not modified since" carry no size or stat.
- **Uri identity**: upstream compares a uri with itself when it normalises casing; here the cached keys are dropped when the casing rule of a
  provider changes.
- **Settings** with several types: without a declared default, the first of boolean, number, string, array, object decides it.
- **Default settings** are copied on write, and the cache of merged overrides is cleared on every change.
- **Context keys**: offsets in errors of the scanner and parser are bytes, not UTF-16 units.
- **Context key expressions** and interned names live until shutdown, so every new `when` in a changed keybindings.json stays in memory.
- **Keybindings**: resolved keybindings live as long as the service, with one mapper for each keyboard layout that was active.
- A rejected command that was cancelled shows no notification.
- **Command palette ids without descriptions**: `getAllUnboundCommands` finds editor actions through the command registry, so those with
  arguments are left out.
- **Hidden menu items**: one change event for all menus.
- Shutdown order matters: dispose registrations before `platform_shutdown`.
- Messages are English only.

## Linux

- Files: a copy keeps mode, extended attributes and access lists, not the times. The creation time is shown where the file system has one and
  is not set.
- Watching (inotify): the limit of the system (`fs.inotify.max_user_watches`) is reported once, and folders beyond it are not watched.
  Renaming a folder above the watched one is not noticed. Network file systems report only changes made on this machine. After an overflow
  of the queue everything is compared with the disk and only differences are reported.
- Files that are found in a folder that has just been made are reported one by one; macOS often reports the folder only.
- The keyboard layout comes from SDL and has no name: the keyboard shortcuts editor cannot say which one is in use.

## Windows

- Checked on Windows Server 2025 by `scripts/windows_sys_test`.
- `ReadDirectoryChangesW` drops events when its buffer overflows. The watcher then fires an error ("Events were dropped …") and does not guess which files changed.
- The watcher looks every 5 seconds whether the watched folder itself is still there.
- Creating symbolic links needs the developer mode or an administrator. Copying a folder with links fails without it.
- What the recycle bin would delete for good (too large, or a drive without a bin) is refused with an error.
- Paths are compared with their letters as they are, except where upstream ignores case. Drive letters are always small, and paths of the command line get the letters that the disk has.
- Keyboard layout: only keys that `ToUnicodeEx` explains; the names come from the registry.
