$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$compiler = Join-Path $root '.tools\odin-dev-2026-12\odin.exe'
if (-not (Test-Path -LiteralPath $compiler -PathType Leaf)) {
    [Console]::Error.WriteLine('Pinned Odin is missing. Run: pwsh -File scripts/setup-odin.ps1')
    exit 1
}
$imgdecBuild = Join-Path $root 'dagda\sdlhost\imgdec\build_windows.ps1'
if (Test-Path -LiteralPath $imgdecBuild -PathType Leaf) {
    & $imgdecBuild
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}

& $compiler @args
exit $LASTEXITCODE
