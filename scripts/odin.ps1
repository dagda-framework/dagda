$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$compiler = Join-Path $root '.tools\odin-dev-2026-12a\odin.exe'
if (-not (Test-Path -LiteralPath $compiler -PathType Leaf)) {
    [Console]::Error.WriteLine('Pinned Odin is missing. Run: pwsh -File scripts/setup-odin.ps1')
    exit 1
}
$imgdecBuild = Join-Path $root 'dagda\sdlhost\imgdec\build_windows.ps1'
$odinArgs = @($args)
if ($odinArgs.Count -gt 0 -and $odinArgs[0] -eq 'check') {
    # Type checks do not link, so they need no imgdec library (cross-target checks cannot have one).
    $odinArgs += '-define:DAGDA_CHECK_ONLY=true'
} elseif (Test-Path -LiteralPath $imgdecBuild -PathType Leaf) {
    & $imgdecBuild
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}

& $compiler @odinArgs
exit $LASTEXITCODE
