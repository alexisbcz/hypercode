#!/usr/bin/env python3
"""Generates assets/app/licenses.md: what Hypercode is made of, with the license texts of the authors.

Every text is copied from the clones in upstream/ and from assets/codicons. The licenses of uucode, whose tables are in
libghostty-vt, come from the package that scripts/build_ghostty.sh has downloaded into build/ghostty-cache. Equal texts
are printed once.

Run: python3 -I scripts/gen/licenses.py
"""
import pathlib
import re
import subprocess
import sys
import tarfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
UPSTREAM = ROOT / "upstream"
OUT = ROOT / "assets/app/licenses.md"

# name, address, clone for the revision, what it is used for, license id, files with the texts
PARTS = [
    ("Visual Studio Code (Code - OSS) and Monaco Editor", "https://github.com/microsoft/vscode", "vscode",
     "The text model, cursors, view, editor features, widgets, keybindings, settings, menus and services are ports to Odin. The "
     "workbench, the Git, Markdown, search, terminal and debug features follow its behavior. The shell integration scripts of the "
     "terminal are copies.", "MIT", ["vscode/LICENSE.txt"]),
    ("Visual Studio Code: extension host", "https://github.com/microsoft/vscode", "vscode",
     "The script that runs extensions in Node.js, bundled from its sources with the packages it uses.", "MIT and others",
     ["@assets/ext_host/licenses.txt"]),
    ("Monaco Editor: language definitions and language server client", "https://github.com/microsoft/monaco-editor", "monaco-editor",
     "Language configurations as data; the language server client is a port.", "MIT", ["monaco-editor/LICENSE.txt"]),
    ("Codicons", "https://github.com/microsoft/vscode-codicons", None,
     "The icon font of the user interface, by Microsoft, version 0.0.46-62, unchanged.", "CC BY 4.0", ["@assets/codicons/LICENSE"]),
    ("Pierre: diffs, trees, path-store, patches, highlights, words, theming", "https://github.com/pierrecomputer/pierre", "pierre",
     "Diff view, file trees, patches, syntax highlighting, Markdown and theme handling, translated to Odin and changed on the way.",
     "Apache 2.0",
     ["pierre/LICENSE.md", "pierre/packages/patches/NOTICE.md", "pierre/packages/path-store/NOTICE.md",
      "pierre/packages/trees/NOTICE.md", "pierre/packages/words/NOTICE.md"]),
    ("Pierre Theme", "https://github.com/pierrecomputer/theme", "pierre-theme",
     "The color themes.", "MIT, Apache 2.0", ["pierre-theme/LICENSE", "pierre/packages/theme/LICENSE", "pierre/packages/theme/NOTICE.md"]),
    ("Pierre Icons", "https://github.com/pierrecomputer/icons", "pierre-icons",
     "Icons of the diff view and the file tree, converted to a binary table.", "Apache 2.0", ["pierre-icons/LICENSE"]),
    ("Pierre VS Code Icons", "https://github.com/pierrecomputer/vscode-icons", "pierre-vscode-icons",
     "The file icons, converted to a binary table.", "MIT", ["pierre-vscode-icons/LICENSE.md"]),
    ("Ghostty (libghostty-vt)", "https://github.com/ghostty-org/ghostty", "ghostty",
     "The terminal emulation, linked as a library.", "MIT", ["ghostty/LICENSE"]),
    ("uucode", "https://github.com/jacobsandlund/uucode", None,
     "Unicode tables inside of libghostty-vt. Its UTF-8 decoder, like the one of Ghostty, follows the work of Bjoern Hoehrmann (MIT).", "MIT, Unicode 3.0", ["#uucode"]),
    ("xterm.js", "https://github.com/xtermjs/xterm.js", "xterm.js",
     "Search, drawing and accessibility of the terminal view follow it.", "MIT", ["xterm.js/LICENSE"]),
    ("vscode-textmate", "https://github.com/microsoft/vscode-textmate", "vscode-textmate",
     "The rules that match theme colors to tokens.", "MIT", ["vscode-textmate/LICENSE.md"]),
    ("Shiki", "https://github.com/shikijs/shiki", "shiki",
     "The normalization of color themes.", "MIT", ["shiki/LICENSE"]),
    ("Oniguruma", "https://github.com/kkos/oniguruma", "oniguruma",
     "Unicode property tables for regular expressions, converted.", "BSD 2-Clause", ["oniguruma/COPYING"]),
    ("Unicode Character Database", "https://www.unicode.org/ucd/", None,
     "Case mapping, categories, widths and decompositions, converted to tables.", "Unicode 3.0", ["#unicode"]),
]


def fail(message):
    sys.exit(f"licenses: {message}")


def read(path):
    if not path.is_file():
        fail(f"{path} is missing")
    return path.read_text(encoding="utf-8-sig")


def uucode():
    folder = ROOT / "build/ghostty-cache/global/p"
    archives = sorted(folder.glob("uucode-*.tar.gz"))
    if len(archives) != 1:
        fail(f"expected one uucode package in {folder}; run scripts/build_ghostty.sh first")
    texts = []
    with tarfile.open(archives[0]) as archive:
        for member in sorted(archive.getmembers(), key=lambda m: m.name):
            name = member.name.split("/", 1)[-1]
            if member.isfile() and (name.startswith("LICENSE") or name.startswith("licenses/")):
                texts.append((f"uucode: {name}", archive.extractfile(member).read().decode("utf-8")))
    if not texts:
        fail("the uucode package has no license file")
    return texts


def unicode_license():
    text = read(UPSTREAM / "vscode/cli/ThirdPartyNotices.txt").replace("\r\n", "\n")
    found = re.search(r"^UNICODE LICENSE V3\n.*?^authorization of the copyright holder\.$", text, re.S | re.M)
    if not found:
        fail("the Unicode license is not in upstream/vscode/cli/ThirdPartyNotices.txt")
    return found.group(0)


def texts_of(source):
    if source == "#uucode":
        return uucode()
    if source == "#unicode":
        return [("vscode/cli/ThirdPartyNotices.txt", unicode_license())]
    if source.startswith("@"):
        return [(source[1:], read(ROOT / source[1:]))]
    return [(source, read(UPSTREAM / source))]


def revision(clone):
    done = subprocess.run(["git", "-C", str(UPSTREAM / clone), "rev-parse", "--short=10", "HEAD"], capture_output=True, text=True)
    if done.returncode != 0:
        fail(f"cannot read the revision of upstream/{clone}")
    return done.stdout.strip()


def main():
    texts = []  # (title, text), equal texts once
    numbers = {}
    lines = [
        "# Open Source Licenses",
        "",
        "Hypercode is built on the work below. The people and companies named here did not make Hypercode and do not endorse it.",
        "",
    ]
    for name, url, clone, use, license_id, sources in PARTS:
        refs = []
        for source in sources:
            for title, text in texts_of(source):
                text = "\n".join(line.rstrip() for line in text.replace("\r\n", "\n").strip("\n").split("\n"))
                key = re.sub(r"\s+", " ", text)
                if key not in numbers:
                    texts.append((title, text))
                    numbers[key] = len(texts)
                if numbers[key] not in refs:
                    refs.append(numbers[key])
        lines += [f"## {name}", "", use, "", f"- License: {license_id}, " + ", ".join(f"[text {n}](#text-{n})" for n in refs), f"- Source: <{url}>"]
        if clone:
            lines.append(f"- Revision: `{revision(clone)}`")
        lines.append("")
    lines += ["# License Texts", ""]
    for number, (title, text) in enumerate(texts, 1):
        fence = "`" * max(4, max((len(run) for run in re.findall(r"`+", text)), default=0) + 1)
        lines += [f"## Text {number}", "", f"From `{title}`.", "", f"{fence}text", text, fence, ""]
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text("\n".join(lines), encoding="utf-8")
    print(f"{OUT.relative_to(ROOT)}: {len(PARTS)} parts, {len(texts)} texts, {OUT.stat().st_size} bytes")


main()
