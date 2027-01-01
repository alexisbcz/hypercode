<p align="center">
  <img alt="The icon of Hypercode: a white H on blue" src="assets/app/Hypercode.png" width="128" height="128">
</p>

# ![Hypercode, a native code editor written in Odin](docs/images/banner.png)

<p align="center">
  <b>The editor you know, without the browser inside.</b><br>
  A VS Code-like editor for macOS, Linux and Windows, written in <a href="https://odin-lang.org">Odin</a>. No Electron, no web view.
</p>

<p align="center">
  <a href="LICENSE"><img alt="MIT License" src="https://shieldcn.dev/badge/license-MIT.svg?size=xs&amp;variant=secondary"></a>
  <a href="#build-it"><img alt="macOS 13 or later, Linux, Windows" src="https://shieldcn.dev/badge/platform-macOS_13%2B_%7C_Linux_%7C_Windows.svg?size=xs&amp;variant=secondary"></a>
  <a href="https://odin-lang.org"><img alt="Written in Odin" src="https://shieldcn.dev/badge/written_in-Odin.svg?size=xs&amp;variant=secondary"></a>
  <a href="#good-to-know"><img alt="Status: early" src="https://shieldcn.dev/badge/status-early.svg?size=xs&amp;variant=secondary"></a>
  <a href="CONTRIBUTING.md"><img alt="Pull requests welcome" src="https://shieldcn.dev/badge/PRs-welcome.svg?size=xs&amp;variant=secondary"></a>
</p>

<p align="center">
  <a href="https://x.com/alexisbouchez"><img alt="Follow @alexisbouchez on X" src="https://shieldcn.dev/badge/Follow_%40alexisbouchez-000000.svg?size=xs&amp;logoColor=fff&amp;logo=x"></a>
  <a href="https://alexisbouchez.com"><img alt="Visit alexisbouchez.com" src="https://shieldcn.dev/badge/alexisbouchez.com-0A5AE0.svg?size=xs&amp;logoColor=fff"></a>
  <a href="https://github.com/alexisbcz/hypercode"><img alt="Star on GitHub" src="https://shieldcn.dev/badge/Star_on_GitHub-1F883D.svg?size=xs&amp;logoColor=fff&amp;logo=github"></a>
</p>

<p align="center">
  <a href="#whats-in-it">What's in it</a> ·
  <a href="#build-it">Build it</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="#good-to-know">Good to know</a> ·
  <a href="#docs">Docs</a> ·
  <a href="CONTRIBUTING.md">Contribute</a>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/editor-dark.png">
  <img alt="Hypercode with its own source code open: file tree, editor, minimap and terminal" src="docs/images/editor-light.png">
</picture>

## What's in it

- **The Monaco editor, as native code.** Multiple cursors, folding, minimap, find and replace, snippets, suggestions, sticky scroll.
- **A real terminal.** Splits, tabs and `vim`, on [libghostty](https://github.com/ghostty-org/ghostty).
- **Git.** Stage by file or by hunk, commit, and read diffs side by side.
- **Search.** Quick open, command palette, and find and replace across files.
- **Highlighting without grammars.** Hand-written lexers ported from [Pierre Highlights](https://github.com/pierrecomputer/pierre), for more than 150 languages.
- **Language servers and debuggers.** C and C++, TypeScript, Python, Go, Odin, CSS, HTML and JSON; debugging with lldb, debugpy, Delve and js-debug. You install the servers yourself.
- **VS Code extensions, a first part.** Install from [Open VSX](https://open-vsx.org). Themes, icons, snippets and languages work natively; code runs in your own Node.js. [What works](#good-to-know).
- **From the terminal.** `hc .` opens a folder, `hc -g file:10` a line. On macOS, run "Shell Command: Install 'hc' command in PATH" once from the command palette.
- **Your habits.** The same shortcuts, `settings.json` and `keybindings.json` format, and themes in VS Code's format.

## Build it

There is no download yet. You need a Mac with Xcode's command line tools, [Odin](https://odin-lang.org/docs/install/) `dev-2026-09` and [Zig](https://ziglang.org/download/) `0.17` (only to compile libghostty).

```sh
git clone https://github.com/alexisbcz/hypercode && cd hypercode

# libghostty, at the commit Hypercode is written against
git init -q upstream/ghostty
git -C upstream/ghostty fetch --depth 1 https://github.com/ghostty-org/ghostty 96e0008d8cd84f4e7ee15378ac2d2d8a2036ec9d
git -C upstream/ghostty checkout -q FETCH_HEAD
scripts/build_ghostty.sh

# the app
scripts/build.sh release
open build/Hypercode.app
```

The result is one 35 MB program with its fonts, icons and themes inside.

**On Linux** you need Odin, Zig, clang and the development packages of SDL3, FreeType, HarfBuzz, fontconfig, OpenGL and libcurl. Fetch libghostty as above, then:

```sh
TARGET=linux_amd64 scripts/build_ghostty.sh   # or linux_arm64
scripts/build_linux.sh release                # makes build/linux/Hypercode
```

**On Windows** you need Odin, Zig, Git and Visual Studio's C++ build tools. In Git Bash, after fetching libghostty:

```sh
TARGET=windows_amd64 scripts/build_ghostty.sh
powershell -ExecutionPolicy Bypass -File scripts/build_windows.ps1 release   # makes build\windows\Hypercode.exe
```

## How it works

Hypercode doesn't wrap a web editor. It ports the libraries to Odin and draws everything itself, with Metal and CoreText on macOS, OpenGL, FreeType and HarfBuzz on Linux, and Direct3D 11 and DirectWrite on Windows.

| Job | Comes from |
| --- | --- |
| Text model, cursors, editor view and features | [Monaco](https://github.com/microsoft/vscode) |
| Highlighting, diffs, file tree, Markdown, themes, icons | [Pierre](https://pierre.computer) |
| Terminal emulation | [libghostty](https://github.com/ghostty-org/ghostty), linked as a library |
| Windows, GPU drawing, layout, regular expressions, processes | Written for Hypercode |

Monaco's view code expects a browser, so there is a small one underneath: `dom`, a native document tree with the part of CSS that the editor needs. That is what lets the original code be ported almost line by line.

```
base → gfx → dom → base_ui → platform → editor_common → editor_browser → editor_contrib → workbench → wb_* → app
```

It comes to 38 packages and about 538,000 lines of Odin, tables of data included. The only JavaScript is VS Code's extension host, and it runs only if you install an extension with code. One library per job: [what was chosen, and what was dropped](docs/LIBRARIES.md).

## Good to know

It's early. The basics work, and we use scripted input to check them. Not there yet:

- **It's young.** Unsaved work came back after quitting, a crash and a reload in our tests, but keep your work in Git.
- **It hasn't had a security review.** Don't open folders you don't trust.
- **VS Code extensions** with code need Node.js 22.15 or newer. Vim and Sort Lines work. Extensions that add completions, hovers, side bar views, web pages, debuggers or source control don't yet: [the list](docs/gaps/wb_ext_host.md).
- **Linux** is new. It was tried on X11 and Wayland in an ARM virtual machine, not yet on a real graphics card or under GNOME or KDE. The x86-64 version builds, but nobody has run it. [What's missing](docs/gaps/gfx_linux.md).
- **Windows** is the newest. It passes its tests on GitHub's Windows Server 2025 machines: editing, Git, search, PowerShell, extensions. Nobody has tried it on Windows 10 or 11, or with a real graphics card. [What's missing](docs/gaps/gfx_windows.md).
- **VoiceOver** has what it needs to read the editor, but nobody has listened to it yet. Linux and Windows have no screen reader support.

[Known bugs](docs/BUGS.md) · [Differences from the originals, package by package](docs/gaps)

## Docs

[Library choices](docs/LIBRARIES.md) · [Porting rules](docs/PORTING.md) · [Workbench and features](docs/WORKBENCH.md) · [Editor API](docs/EDITOR_API.md) · [DOM and CSS](docs/DOM.md) · [Highlighting](docs/HIGHLIGHTS.md)

## Contributing

Bug reports, fixes and missing features are all welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md), and report security problems [privately](SECURITY.md).

## License

[MIT](LICENSE) for Hypercode's own code. The ported libraries, fonts and data keep [their own terms](THIRD-PARTY.md), and it wouldn't exist without them.

Hypercode is an independent project. It isn't affiliated with Microsoft, Pierre or Ghostty.

Made by [Alexis Bouchez](https://alexisbouchez.com) · [@alexisbouchez](https://x.com/alexisbouchez)
