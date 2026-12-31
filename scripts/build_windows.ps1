# Builds Hypercode on Windows: build\windows\Hypercode.exe, with an icon, a manifest and a version inside. The debug build goes to
# build\windows\debug and says on stderr where it crashed.
# Usage: powershell -ExecutionPolicy Bypass -File scripts\build_windows.ps1 [debug|release] [-NoCheck]      (default: release)
#
# Needs odin and Visual Studio or its Build Tools with the C++ tools and a Windows SDK (link.exe, rc.exe), and libghostty-vt from
# scripts/build_ghostty.sh. Fonts, icons, themes and languages are inside of the program (#load). Nothing is installed, signed or uploaded,
# and nothing outside of build\ is written.
param(
	[ValidateSet('debug', 'release')][string]$What = 'release',
	[switch]$NoCheck
)
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$build = Join-Path $root $(if ($What -eq 'debug') { 'build\windows\debug' } else { 'build\windows' })
$assets = Join-Path $root 'assets\app'

function Die([string]$message) {
	[Console]::Error.WriteLine("build: $message")
	exit 1
}

if ($env:OS -ne 'Windows_NT') { Die 'this script is for Windows; use scripts/build.sh on macOS and scripts/build_linux.sh on Linux' }
if (-not (Get-Command odin -ErrorAction SilentlyContinue)) { Die 'odin not found' }
if (-not (Test-Path (Join-Path $root 'build\ghostty-windows_amd64\lib\ghostty-vt.lib'))) { Die 'libghostty-vt is missing; run scripts/build_ghostty.sh first' }
foreach ($file in 'Hypercode.ico', 'Hypercode.manifest', 'licenses.md') {
	if (-not (Test-Path (Join-Path $assets $file))) { Die "$assets\$file is missing" }
}
$source = Get-Content -Raw -Encoding UTF8 (Join-Path $root 'src\workbench\application.odin')
if ($source -notmatch '(?m)^APPLICATION_VERSION :: "(\d+)\.(\d+)\.(\d+)([^"]*)"') { Die 'cannot read APPLICATION_VERSION from src\workbench\application.odin' }
$numbers = "$($Matches[1]),$($Matches[2]),$($Matches[3]),0"
$version = "$($Matches[1]).$($Matches[2]).$($Matches[3])$($Matches[4])"

$collection = "-collection:hc=$(Join-Path $root 'src')"
if (-not $NoCheck) {
	odin check (Join-Path $root 'src\app') $collection -vet-shadowing
	if ($LASTEXITCODE -ne 0) { Die 'type errors, nothing was built' }
}

New-Item -ItemType Directory -Force $build | Out-Null
# The resource compiler reads a backslash as an escape
$icon = (Join-Path $assets 'Hypercode.ico') -replace '\\', '/'
$manifest = (Join-Path $assets 'Hypercode.manifest') -replace '\\', '/'
$resources = Join-Path $build 'Hypercode.rc'
@"
#pragma code_page(65001)
1 ICON "$icon"
1 24 "$manifest"
1 VERSIONINFO
FILEVERSION $numbers
PRODUCTVERSION $numbers
FILEOS 0x40004
FILETYPE 1
{
	BLOCK "StringFileInfo"
	{
		BLOCK "040904B0"
		{
			VALUE "FileDescription", "Hypercode"
			VALUE "FileVersion", "$version"
			VALUE "InternalName", "Hypercode"
			VALUE "OriginalFilename", "Hypercode.exe"
			VALUE "ProductName", "Hypercode"
			VALUE "ProductVersion", "$version"
		}
	}
	BLOCK "VarFileInfo"
	{
		VALUE "Translation", 0x409, 1200
	}
}
"@ | ForEach-Object { [IO.File]::WriteAllText($resources, $_, (New-Object Text.UTF8Encoding $false)) }

$program = Join-Path $build 'Hypercode.exe'
# One module per package: see scripts/build.sh
$options = if ($What -eq 'debug') { '-debug', '-o:none' } else { '-o:speed', '-use-separate-modules' }
Write-Output "building $What"
# The manifest is a resource; the linker must not add one of its own
odin build (Join-Path $root 'src\app') $collection "-out:$program" '-subsystem:windows' "-resource:$resources" '-extra-linker-flags:/MANIFEST:NO' '-define:DEFAULT_TEMP_ALLOCATOR_BACKING_SIZE=262144' @options
if ($LASTEXITCODE -ne 0) { Die 'the program was not built' }
Copy-Item (Join-Path $assets 'licenses.md') $build
Write-Output "made $program ($What, version $version)"
