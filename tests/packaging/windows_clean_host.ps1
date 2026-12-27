# Install and run the packaged counter on a Windows runner that did not build it.
#
#   pwsh tests/packaging/windows_clean_host.ps1 -Unsigned <dir> -Signed <dir> -Upgrade <setup.exe> `
#        -Client <dagda-client.exe> -TestCert <test-signing.cer>
#
# -Unsigned  dagda-package output built with no certificate (portable zip)
# -Signed    dagda-package output signed with the throwaway test certificate
#            (installer for the manifest version)
# -Upgrade   a test-signed installer for a later version of the same app
#
# "Clean": the runner image has Visual Studio, which cannot be removed.
# This job never installs SDL3, FreeType or vcpkg packages, checks none are
# on PATH, and has the smoke assert that SDL3, FreeType and the VC runtime
# are loaded from the app's own folder and that nothing is loaded from
# vcpkg, Visual Studio or the Windows SDK. Every path used contains spaces.
#
# Signing evidence: unsigned files report NotSigned; test-signed files carry
# the test certificate as signer and are reported untrusted (its root is in
# no trust store) - the expected result for a test certificate. A trusted
# publisher signature needs the publisher's certificate and is not exercised.
#
# Cleanup touches only what this script created: its own folders under
# RUNNER_TEMP and LOCALAPPDATA, the sentinel files, the .dcounter and
# .dshared extension keys (refused if they already exist), and the app it
# installed (through the app's own uninstaller).
param(
  [Parameter(Mandatory = $true)][string]$Unsigned,
  [Parameter(Mandatory = $true)][string]$Signed,
  [Parameter(Mandatory = $true)][string]$Upgrade,
  [Parameter(Mandatory = $true)][string]$Client,
  [Parameter(Mandatory = $true)][string]$TestCert,
  [ValidateSet('dagda', 'inno')][string]$Installer = 'dagda'
)
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$smoke = Join-Path $PSScriptRoot 'packaged_counter_smoke.py'
$packager = Join-Path $repo 'scripts\dagda-package.py'
$manifest = Get-Content -Raw (Join-Path $repo 'examples\counter\package.json') | ConvertFrom-Json
$appGuid = $manifest.windows.app_id
$testThumb = (New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 (Resolve-Path $TestCert).Path).Thumbprint
$Client = (Resolve-Path $Client).Path
# Resolve tools by full path now: PATH is reduced to Windows' own
# directories before anything is installed or run (see the clean checks).
$python = (Get-Command python).Source
$powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

$work = Join-Path $env:RUNNER_TEMP "dagda clean host $Installer"
$installDir = Join-Path $env:LOCALAPPDATA 'Programs\Dagda Test Apps\Dagda Counter'
$uninstExeName = if ($Installer -eq 'dagda') { 'uninstall.exe' } else { 'unins000.exe' }
$uninstKey = if ($Installer -eq 'dagda') {
  "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\$appGuid"
} else {
  "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\$($appGuid)_is1"
}
if (Test-Path $work) { throw "$work already exists; refusing to reuse it" }
if (Test-Path $installDir) { throw "$installDir already exists; refusing to install over it" }
$dcounterKey = 'HKCU:\Software\Classes\.dcounter'
$dsharedKey = 'HKCU:\Software\Classes\.dshared'
foreach ($k in $dcounterKey, $dsharedKey) {
  if (Test-Path $k) { throw "$k already exists; refusing to change another app's association" }
}
New-Item -ItemType Directory -Path $work | Out-Null

function Fail($msg) { throw "FAIL: $msg" }

function Invoke-Smoke($exe, $label) {
  $sockDir = Join-Path $env:RUNNER_TEMP ("dagda-sock-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
  New-Item -ItemType Directory -Path $sockDir | Out-Null
  $capture = Join-Path $work "capture $label"
  New-Item -ItemType Directory -Force -Path $capture | Out-Null
  $listCmd = "`"$powershell`" -NoProfile -Command `"(Get-Process -Id {pid}).Modules | ForEach-Object FileName`""
  $env:SDL_VIDEODRIVER = 'dummy'; $env:SDL_AUDIODRIVER = 'dummy'
  & $python $smoke --client $Client --socket (Join-Path $sockDir 'c.sock') --capture-dir $capture `
    --loaded-libs $listCmd --bundled sdl3 --bundled freetype --bundled vcruntime140 `
    --expect-lib-root ((Split-Path $exe) + '\') `
    --forbid-prefix 'C:\vcpkg' `
    --forbid-prefix 'C:\hostedtoolcache' `
    --forbid-prefix 'C:\Program Files\Microsoft Visual Studio' `
    --forbid-prefix 'C:\Program Files (x86)\Microsoft Visual Studio' `
    --forbid-prefix 'C:\Program Files (x86)\Windows Kits' `
    -- $exe
  if ($LASTEXITCODE -ne 0) { Fail "smoke failed for $label" }
  Remove-Item -Recurse -Force $sockDir
}

function Assert-Signer($file, $thumb) {
  $sig = Get-AuthenticodeSignature -FilePath $file
  if (-not $sig.SignerCertificate) { Fail "$file is not signed" }
  if ($sig.SignerCertificate.Thumbprint -ne $thumb) { Fail "$file signed by $($sig.SignerCertificate.Thumbprint), expected $thumb" }
  if ($sig.Status -eq 'Valid') { Fail "$file reports a trusted signature from the untrusted test certificate" }
  Write-Host "  $([IO.Path]::GetFileName($file)): signer = test certificate, status = $($sig.Status) (untrusted root, expected)"
}

function Wait-Gone($path, $seconds) {
  $deadline = (Get-Date).AddSeconds($seconds)
  while ((Test-Path $path) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 250 }
  if (Test-Path $path) { Fail "$path still exists after $seconds s" }
}

function Install($setup, $label) {
  $log = Join-Path $work "install $label.log"
  $p = Start-Process -FilePath $setup -Wait -PassThru -ArgumentList @(
    '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/CURRENTUSER', "/DIR=`"$installDir`"", "/LOG=`"$log`"")
  if ($p.ExitCode -ne 0) { Get-Content $log -ErrorAction SilentlyContinue | Select-Object -Last 30; Fail "$label installer exited $($p.ExitCode)" }
  return $log
}

Write-Host '== clean host checks'
[System.Environment]::OSVersion | Format-List
# Hosted runners put toolchains on PATH, and some ship their own copies of
# these DLLs (Temurin's JDK carries freetype.dll). Record them, then give
# this script and every process it starts - installer, app, uninstaller -
# a PATH of Windows' own directories only. Only this process's environment
# changes; nothing machine-wide is touched.
foreach ($dir in ($env:PATH -split ';' | Where-Object { $_ })) {
  foreach ($dll in 'SDL3.dll', 'freetype.dll') {
    $hit = Join-Path $dir $dll
    if (Test-Path -LiteralPath $hit) { Write-Host "  on the runner PATH, excluded from the app's environment: $hit" }
  }
}
$cleanPath = @(
  (Join-Path $env:SystemRoot 'System32'),
  $env:SystemRoot,
  (Join-Path $env:SystemRoot 'System32\Wbem'),
  (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0')
)
$env:PATH = $cleanPath -join ';'
Write-Host "  PATH for the rest of this run: $env:PATH"
foreach ($dir in $cleanPath) {
  foreach ($dll in 'SDL3.dll', 'freetype.dll') {
    if (Test-Path -LiteralPath (Join-Path $dir $dll)) { Fail "$dll is reachable in $dir" }
  }
}
foreach ($f in 'C:\vcpkg\installed\x64-windows\bin\SDL3.dll', 'C:\vcpkg\installed\x64-windows\bin\freetype.dll') {
  if (Test-Path $f) { Fail "$f exists on this runner" }
}
Write-Host '  SDL3.dll and freetype.dll are not reachable through PATH or System32, and not in vcpkg'

Write-Host '== unsigned portable zip, unpacked to a path with spaces'
$zip = Get-ChildItem -Path $Unsigned -Filter '*-windows-x64.zip' | Select-Object -First 1
if (-not $zip) { Fail "no zip in $Unsigned" }
$portable = Join-Path $work 'Portable Apps'
Expand-Archive -Path $zip.FullName -DestinationPath $portable
$pdir = (Get-ChildItem -Directory $portable | Select-Object -First 1).FullName
& $python $packager check-windows $pdir
if ($LASTEXITCODE -ne 0) { Fail 'unsigned folder has unresolved imports' }
$st = (Get-AuthenticodeSignature (Join-Path $pdir 'counter.exe')).Status
if ($st -ne 'NotSigned') { Fail "unsigned build's counter.exe reports $st" }
Write-Host "  counter.exe: $st (unsigned build, as built)"
Invoke-Smoke (Join-Path $pdir 'counter.exe') 'portable'

Write-Host '== test-signed installer'
# .dshared is open_with_only. Pretend an earlier version made the app its
# default: installing this version must give that default up.
New-Item -Path $dsharedKey -Force | Out-Null
Set-ItemProperty -Path $dsharedKey -Name '(default)' -Value 'dev.dagda.Counter.dshared'
Set-ItemProperty -Path $dsharedKey -Name 'Content Type' -Value 'application/x-dagda-shared'
$setup = Get-ChildItem -Path $Signed -Filter '*-windows-x64-setup.exe' | Select-Object -First 1
if (-not $setup) { Fail "no installer in $Signed" }
Assert-Signer $setup.FullName $testThumb
Install $setup.FullName 'first' | Out-Null
$exe = Join-Path $installDir 'counter.exe'
if (-not (Test-Path $exe)) { Fail "$exe was not installed" }
& $python $packager check-windows $installDir
if ($LASTEXITCODE -ne 0) { Fail 'installed folder has unresolved imports' }
Assert-Signer $exe $testThumb
Assert-Signer (Join-Path $installDir 'SDL3.dll') $testThumb
Assert-Signer (Join-Path $installDir $uninstExeName) $testThumb
$vc = Get-AuthenticodeSignature (Join-Path $installDir 'vcruntime140.dll')
if ($vc.Status -ne 'Valid' -or $vc.SignerCertificate.Subject -notmatch 'Microsoft') { Fail "vcruntime140.dll: $($vc.Status) $($vc.SignerCertificate.Subject)" }
Write-Host "  vcruntime140.dll: Microsoft signature kept, status Valid"

$ext = Get-ItemProperty 'HKCU:\Software\Classes\.dcounter'
if ($ext.'(default)' -ne 'dev.dagda.Counter.dcounter') { Fail ".dcounter maps to '$($ext.'(default)')'" }
$cmd = (Get-ItemProperty 'HKCU:\Software\Classes\dev.dagda.Counter.dcounter\shell\open\command').'(default)'
if ($cmd -ne "`"$exe`"") { Fail "open command is '$cmd'" }
Write-Host "  .dcounter -> dev.dagda.Counter.dcounter, open command $cmd"
$shared = Get-ItemProperty $dsharedKey
if ($null -ne $shared.'(default)') { Fail ".dshared (open_with_only) still maps to '$($shared.'(default)')'" }
if ($null -ne $shared.'Content Type') { Fail ".dshared (open_with_only) still has Content Type '$($shared.'Content Type')'" }
$owp = Get-ItemProperty "$dsharedKey\OpenWithProgids"
if ($null -eq $owp.'dev.dagda.Counter.dshared') { Fail '.dshared\OpenWithProgids does not list dev.dagda.Counter.dshared' }
$cmd = (Get-ItemProperty 'HKCU:\Software\Classes\dev.dagda.Counter.dshared\shell\open\command').'(default)'
if ($cmd -ne "`"$exe`"") { Fail ".dshared open command is '$cmd'" }
Write-Host '  .dshared: in Open with only (no default, no Content Type; the earlier default was released)'
# Another app becomes the .dshared default; nothing below may change that.
Set-ItemProperty -Path $dsharedKey -Name '(default)' -Value 'Other.App.dshared'
$lnk = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Dagda Counter.lnk'
if (-not (Test-Path $lnk)) { Fail 'no Start menu shortcut' }
$ver1 = (Get-ItemProperty $uninstKey).DisplayVersion
Write-Host "  Start menu shortcut present; Apps & features ($Installer) lists version $ver1"
if ($Installer -eq 'dagda') {
  $aumidKey = 'HKCU:\Software\Classes\AppUserModelId\dev.dagda.Counter'
  if (-not (Test-Path $aumidKey)) { Fail "AUMID key missing: $aumidKey" }
}
Invoke-Smoke $exe 'installed'

Write-Host '== upgrade in place keeps unrelated files and removes only files the old version owned'
$sentinel = Join-Path $installDir 'user-sentinel.dll'
$obsolete = Join-Path $installDir 'obsolete-from-previous.dll'
Set-Content -Path $sentinel -Value 'not part of the app'
Set-Content -Path $obsolete -Value 'shipped by the previous version only'
# The previous version's owned list now names the obsolete file, as an older
# release that shipped it would have.
Add-Content -Path (Join-Path $installDir '.dagda-installed-files') -Value 'obsolete-from-previous.dll'
Assert-Signer $Upgrade $testThumb
$log = Install $Upgrade 'upgrade'
if (Test-Path $obsolete) { Fail 'the previous version''s obsolete file survived the upgrade' }
if (-not (Test-Path $sentinel)) { Fail 'the upgrade deleted an unrelated file' }
$ver2 = (Get-ItemProperty $uninstKey).DisplayVersion
if ($ver2 -eq $ver1) { Fail "version still $ver1 after upgrade" }
Select-String -Path $log -Pattern 'Removed file from the previous version' | ForEach-Object { Write-Host "  log: $($_.Line.Trim())" }
Write-Host "  upgraded $ver1 -> $ver2; obsolete file removed; user-sentinel.dll kept"
Invoke-Smoke $exe 'upgraded'

Write-Host '== uninstall'
if ((Get-ItemProperty $dsharedKey).'(default)' -ne 'Other.App.dshared') { Fail 'the upgrade changed the .dshared default another app set' }
# Another app takes .dcounter over after install: uninstall must leave its
# default and Content Type alone.
Set-ItemProperty -Path $dcounterKey -Name '(default)' -Value 'Other.App.dcounter'
$p = Start-Process -FilePath (Join-Path $installDir $uninstExeName) -Wait -PassThru `
  -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART'
Wait-Gone $exe 60
Wait-Gone (Join-Path $installDir 'SDL3.dll') 10
if (Test-Path 'HKCU:\Software\Classes\dev.dagda.Counter.dcounter') { Fail 'ProgID left behind' }
if (Test-Path 'HKCU:\Software\Classes\dev.dagda.Counter.dshared') { Fail '.dshared ProgID left behind' }
$ext = Get-ItemProperty $dcounterKey
if ($ext.'(default)' -ne 'Other.App.dcounter') { Fail "uninstall changed the .dcounter default another app set to '$($ext.'(default)')'" }
if ($ext.'Content Type' -ne 'application/x-dagda-counter') { Fail 'uninstall removed .dcounter Content Type while another app owns the type' }
if ((Get-ItemProperty $dsharedKey).'(default)' -ne 'Other.App.dshared') { Fail 'uninstall changed the .dshared default another app set' }
foreach ($k in "$dcounterKey\OpenWithProgids", "$dsharedKey\OpenWithProgids") {
  $names = if (Test-Path $k) { (Get-Item $k).Property } else { @() }
  if ($names -match '^dev\.dagda\.Counter\.') { Fail "$k still lists the app" }
}
Write-Host '  both ProgIDs and Open with entries removed; another app''s .dcounter and .dshared defaults kept'
if (Test-Path $uninstKey) { Fail 'uninstall entry left behind' }
if ($Installer -eq 'dagda' -and (Test-Path 'HKCU:\Software\Classes\AppUserModelId\dev.dagda.Counter')) { Fail 'AUMID key left behind' }
if (Test-Path $lnk) { Fail 'Start menu shortcut left behind' }
if (-not (Test-Path $sentinel)) { Fail 'uninstall deleted an unrelated file' }
Write-Host '  app files, ProgID, uninstall entry and shortcut removed; user-sentinel.dll kept'

# Remove only what this script created.
Remove-Item -Force $sentinel
Remove-Item -Force $installDir -ErrorAction SilentlyContinue   # empty by now; fails safely if not
Remove-Item -Recurse -Force $dcounterKey, $dsharedKey
Remove-Item -Recurse -Force $work
Write-Host 'WINDOWS CLEAN HOST: PASS'
