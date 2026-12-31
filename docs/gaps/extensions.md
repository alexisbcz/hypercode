# Gaps: `src/extensions`

- ZIP64 archives, encrypted entries and compression other than stored/deflate are refused with a message.
- The SHA-256 of Open VSX is required: a version without one does not install from the gallery (a downloaded .vsix does).
  The signature (`.sigzip`) is not checked.
- Only the newest 100 versions are looked at for one that fits `engines.vscode`. A pre-release is taken when none of these is stable
  (rust-analyzer, for example); there is no switch between stable and pre-release.
- No proxy settings of its own: NSURLSession uses those of the system.
- The HTTP client does GET only.

## Linux

- Downloads need `libcurl.so.4` (loaded at runtime) and its certificates. Proxies are those of the `https_proxy` and `no_proxy` variables, not
  the settings of the desktop.

## Windows

- Searching, installing and https were seen to work on Windows Server 2025 (`scripts/windows_app_test`).
- Packages with names that Windows cannot store (devices such as `con`, a dot at the end, `<>"|?*`) are refused.
- Replacing an extension fails while a program has a file of it open; the old version stays.
