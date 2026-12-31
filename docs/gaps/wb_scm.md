# Gaps: `src/wb_scm`

- No Git output log channel.
- The askpass answer is never stored or logged, but copies inside the shared quick input widget are not wiped (a "secret" mode in
  `platform_ui`'s quick input would do it).
- Files that go through git filters, such as LFS, get no change bars. Blame skips files over 50,000 lines and unsaved UTF-16 files.
- Different: `git.inputValidation` is on by default. Force push needs `git.allowForcePush`, always uses a lease and always asks.
  Background fetch only with `git.autofetch`.

## Linux

- git and ssh ask through a script in `$TMPDIR` or `/tmp`. Where that is mounted with `noexec` the question fails and git reports that it could
  not authenticate; set `TMPDIR` to another folder.
- git runs with `LC_ALL=en_US.UTF-8`. Where that locale is not installed its hooks and filters see the `C` locale.

## Windows

- Type-checked only. The test covers the helper for passwords, not `git` itself.
- git comes from the PATH or the folders of Git for Windows; Git inside of WSL is not used.
- One command gets at most 20,000 bytes of paths, because a command line may have 32,767 characters.
