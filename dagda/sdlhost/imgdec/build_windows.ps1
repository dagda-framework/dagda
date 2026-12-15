$ErrorActionPreference = 'Stop'

# Build the vendored C image-decoder static library (#344) into .tools/imgdec/windows-amd64/.
# Uses a SHA-256 content stamp over all C sources and this build script so
# checkouts or C edits never leave a stale library behind.

$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)))
$srcDir = Join-Path $root 'dagda\sdlhost\imgdec'
$outDir = Join-Path $root '.tools\imgdec\windows-amd64'
$outLib = Join-Path $outDir 'dagda_imgdec.lib'
$outStamp = Join-Path $outDir 'dagda_imgdec.lib.sha256'

$sources = @(
    (Join-Path $srcDir 'dagda_imgdec.c'),
    (Join-Path $srcDir 'simplewebp.h'),
    (Join-Path $srcDir 'stb_image.h'),
    (Join-Path $srcDir 'nanosvg.h'),
    (Join-Path $srcDir 'nanosvgrast.h'),
    (Join-Path $srcDir 'build_windows.ps1')
)

$hashLines = foreach ($f in $sources) {
    (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash.ToLowerInvariant()
}
$joinedBytes = [System.Text.Encoding]::UTF8.GetBytes(($hashLines -join "`n"))
$sha = [System.Security.Cryptography.SHA256]::Create()
try {
    $wantStamp = 'windows-amd64:' + ([System.BitConverter]::ToString($sha.ComputeHash($joinedBytes)).Replace('-', '').ToLowerInvariant())
} finally {
    $sha.Dispose()
}

if ((Test-Path -LiteralPath $outLib -PathType Leaf) -and (Test-Path -LiteralPath $outStamp -PathType Leaf)) {
    $haveStamp = (Get-Content -LiteralPath $outStamp -Raw).Trim()
    if ($haveStamp -eq $wantStamp) {
        exit 0
    }
}

New-Item -ItemType Directory -Path $outDir -Force | Out-Null
$srcC = Join-Path $srcDir 'dagda_imgdec.c'
$pidTag = [System.Guid]::NewGuid().ToString('N').Substring(0, 8)
$objPath = Join-Path $outDir ("dagda_imgdec.$pidTag.obj")
$tmpLib = Join-Path $outDir ("dagda_imgdec.$pidTag.lib")

try {
    $cl = Get-Command cl.exe -ErrorAction SilentlyContinue
    $libExe = Get-Command lib.exe -ErrorAction SilentlyContinue
    if ($cl -and $libExe) {
        & $cl.Source -nologo -MT -TC -O2 -c $srcC "-Fo$objPath"
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
        & $libExe.Source -nologo $objPath "-out:$tmpLib"
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    } else {
        $pf86 = ${env:ProgramFiles(x86)}
        if (-not $pf86) { $pf86 = 'C:\Program Files (x86)' }
        $vswhere = Join-Path $pf86 'Microsoft Visual Studio\Installer\vswhere.exe'
        if (-not (Test-Path -LiteralPath $vswhere -PathType Leaf)) {
            [Console]::Error.WriteLine('dagda_imgdec: MSVC cl.exe not on PATH and vswhere.exe not found.')
            exit 1
        }
        $vsInstall = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
        if (-not $vsInstall) {
            [Console]::Error.WriteLine('dagda_imgdec: Visual Studio C++ build tools not found.')
            exit 1
        }
        $vcvars = Join-Path $vsInstall 'VC\Auxiliary\Build\vcvars64.bat'
        if (-not (Test-Path -LiteralPath $vcvars -PathType Leaf)) {
            [Console]::Error.WriteLine("dagda_imgdec: vcvars64.bat not found at $vcvars")
            exit 1
        }
        $cmd = "call `"$vcvars`" >nul && cl -nologo -MT -TC -O2 -c `"$srcC`" `"-Fo$objPath`" && lib -nologo `"$objPath`" `"-out:$tmpLib`""
        & cmd.exe /c $cmd
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    }

    Move-Item -LiteralPath $tmpLib -Destination $outLib -Force
    Set-Content -LiteralPath $outStamp -Value $wantStamp -NoNewline
    Write-Host "Built $outLib"
} finally {
    Remove-Item -LiteralPath $objPath -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $tmpLib -Force -ErrorAction SilentlyContinue
}
