param(
    [Parameter(Position = 0)]
    [string]$ArchivePath
)

$ErrorActionPreference = 'Stop'

$arch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture
$platformKey = switch ($arch) {
    ([System.Runtime.InteropServices.Architecture]::X64)   { 'windows-amd64' }
    ([System.Runtime.InteropServices.Architecture]::Arm64) { 'windows-arm64' }
    default {
        [Console]::Error.WriteLine("The current Windows PDFium pin supports x64 and arm64 only (found $arch).")
        exit 1
    }
}

$root = Split-Path -Parent $PSScriptRoot
$lockPath = Join-Path $root 'dagda-pdf.lock'
$lock = Get-Content -Path $lockPath -Raw | ConvertFrom-Json
$pin = $lock.platforms.$platformKey
if ($null -eq $pin) {
    [Console]::Error.WriteLine("Missing $platformKey entry in dagda-pdf.lock.")
    exit 1
}

$toolsDir = Join-Path $root '.tools'
$destination = Join-Path $toolsDir ("pdfium-" + $pin.version)
$installedDll = Join-Path $destination 'bin\pdfium.dll'
$installedLib = Join-Path $destination 'lib\pdfium.dll.lib'
$installedHdr = Join-Path $destination 'include\fpdfview.h'

if ((Test-Path -LiteralPath $installedDll -PathType Leaf) -and
    (Test-Path -LiteralPath $installedLib -PathType Leaf) -and
    (Test-Path -LiteralPath $installedHdr -PathType Leaf)) {
    Write-Host "PDFium $($pin.version) already installed at $destination"
    exit 0
}

New-Item -ItemType Directory -Path $toolsDir -Force | Out-Null
$stage = Join-Path $toolsDir ("pdfium-install." + [System.Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $stage -Force | Out-Null

try {
    $archive = Join-Path $stage 'pdfium.tgz'
    if ($ArchivePath) {
        Copy-Item -LiteralPath $ArchivePath -Destination $archive -Force
    } else {
        $downloaded = $false
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            try {
                Invoke-WebRequest -Uri $pin.url -OutFile $archive -UseBasicParsing
                $downloaded = $true
                break
            } catch {
                if ($attempt -eq 3) {
                    throw
                }
                Start-Sleep -Seconds 2
            }
        }
        if (-not $downloaded) {
            throw "Failed to download $($pin.url)"
        }
    }

    $actual = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
    $expected = $pin.sha256.ToLowerInvariant()
    if ($actual -ne $expected) {
        [Console]::Error.WriteLine("PDFium release checksum mismatch; nothing installed.")
        exit 1
    }

    $unpacked = Join-Path $stage 'unpacked'
    New-Item -ItemType Directory -Path $unpacked -Force | Out-Null
    $tarExe = Join-Path $env:SystemRoot 'System32\tar.exe'
    if (-not (Test-Path -LiteralPath $tarExe -PathType Leaf)) {
        $tarExe = 'tar'
    }
    & $tarExe -xzf $archive -C $unpacked
    if ($LASTEXITCODE -ne 0) {
        [Console]::Error.WriteLine("Failed to unpack verified PDFium archive.")
        exit $LASTEXITCODE
    }

    if (-not (Test-Path -LiteralPath (Join-Path $unpacked 'bin\pdfium.dll') -PathType Leaf) -or
        -not (Test-Path -LiteralPath (Join-Path $unpacked 'lib\pdfium.dll.lib') -PathType Leaf) -or
        -not (Test-Path -LiteralPath (Join-Path $unpacked 'include\fpdfview.h') -PathType Leaf)) {
        [Console]::Error.WriteLine("Verified archive is missing bin\pdfium.dll, lib\pdfium.dll.lib, or include\fpdfview.h; nothing installed.")
        exit 1
    }

    if (Test-Path -LiteralPath $destination) {
        Remove-Item -LiteralPath $destination -Recurse -Force
    }
    Move-Item -LiteralPath $unpacked -Destination $destination
    Write-Host "Installed PDFium $($pin.version) at $destination"
} finally {
    if (Test-Path -LiteralPath $stage) {
        Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
    }
}
