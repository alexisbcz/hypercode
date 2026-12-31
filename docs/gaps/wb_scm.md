# Gaps: `src/wb_scm`

- No Git output log channel.
- The askpass answer is never stored or logged, but copies inside the shared quick input widget are not wiped (a "secret" mode in
  `platform_ui`'s quick input would do it).
- Files that go through git filters, such as LFS, get no change bars. Blame skips files over 50,000 lines and unsaved UTF-16 files.
- Different: `git.inputValidation` is on by default. Force push needs `git.allowForcePush`, always uses a lease and always asks.
  Background fetch only with `git.autofetch`.
