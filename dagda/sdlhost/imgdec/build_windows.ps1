$ErrorActionPreference = 'Stop'

# Build the vendored C image-decoder static library (#344) into .tools/imgdec/windows-amd64/.
# Idempotent: skips compilation when dagda_imgdec.lib is already newer than its sources.

$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)))
$srcDir = Join-Path $root 'dagda\sdlhost\imgdec'
$outDir = Join-Path $root '.tools\imgdec\windows-amd64'
$outLib = Join-Path $outDir 'dagda_imgdec.lib'

$sources = @(
    (Join-Path $srcDir 'dagda_imgdec.c'),
    (Join-Path $srcDir 'simplewebp.h'),
    (Join-Path $srcDir 'stb_image.h'),
    (Join-Path $srcDir 'nanosvg.h'),
    (Join-Path $srcDir 'nanosvgrast.h')
)

$needsBuild = -not (Test-Path -LiteralPath $outLib -PathType Leaf)
if (-not $needsBuild) {
    $libTime = (Get-Item -LiteralPath $outLib).LastWriteTimeUtc
    foreach ($f in $sources) {
        if ((Get-Item -LiteralPath $f).LastWriteTimeUtc -gt $libTime) {
            $needsBuild = $true
            break
        }
    }
}

if (-not $needsBuild) {
    exit 0
}

New-Item -ItemType Directory -Path $outDir -Force | Out-Null
$srcC = Join-Path $srcDir 'dagda_imgdec.c'
$objPath = Join-Path $outDir 'dagda_imgdec.obj'

$cl = Get-Command cl.exe -ErrorAction SilentlyContinue
$libExe = Get-Command lib.exe -ErrorAction SilentlyContinue
if ($cl -and $libExe) {
    & $cl.Source -nologo -MT -TC -O2 -c $srcC "-Fo$objPath"
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    & $libExe.Source -nologo $objPath "-out:$outLib"
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    Remove-Item -LiteralPath $objPath -Force -ErrorAction SilentlyContinue
    Write-Host "Built $outLib"
    exit 0
}

$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
if (-not (Test-Path -LiteralPath $vswhere -PathType Leaf)) {
    [Console]::Error.WriteLine('dagda_imgdec: MSVC cl.exe not on PATH and vswhere.exe not found.')
    exit 1
}

$vsInstall = & $vswhere -latest -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if (-not $vsInstall) {
    [Console]::Error.WriteLine('dagda_imgdec: Visual Studio C++ build tools not found.')
    exit 1
}

$vcvars = Join-Path $vsInstall 'VC\Auxiliary\Build\vcvars64.bat'
if (-not (Test-Path -LiteralPath $vcvars -PathType Leaf)) {
    [Console]::Error.WriteLine("dagda_imgdec: vcvars64.bat not found at $vcvars")
    exit 1
}

$cmd = "call `"$vcvars`" >nul && cl -nologo -MT -TC -O2 -c `"$srcC`" `"-Fo$objPath`" && lib -nologo `"$objPath`" `"-out:$outLib`""
& cmd.exe /c $cmd
if ($LASTEXITCODE -ne 0) {
    exit $LASTEXITCODE
}
Remove-Item -LiteralPath $objPath -Force -ErrorAction SilentlyContinue
Write-Host "Built $outLib"
