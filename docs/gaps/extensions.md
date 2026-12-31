# Gaps: `src/extensions`

- ZIP64 archives, encrypted entries and compression other than stored/deflate are refused with a message.
- The SHA-256 of Open VSX is required: a version without one does not install from the gallery (a downloaded .vsix does).
  The signature (`.sigzip`) is not checked.
- Only the newest 100 versions are looked at for one that fits `engines.vscode`. A pre-release is taken when none of these is stable
  (rust-analyzer, for example); there is no switch between stable and pre-release.
- No proxy settings of its own: NSURLSession uses those of the system.
- The HTTP client exists for macOS only (`http_darwin.odin`); GET only.
