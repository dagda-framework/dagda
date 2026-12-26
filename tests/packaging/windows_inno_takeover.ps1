# Inno Setup -> Dagda installer takeover (#428), on a Windows runner.
#
#   pwsh tests/packaging/windows_inno_takeover.ps1 -Inno <inno setup.exe> -Dagda <later dagda setup.exe>
#
# Installs the counter for the current user with the Inno Setup setup.exe,
# then runs the Dagda setup.exe for a later version with no folder given.
# It must find the Inno install by its Apps & features key
# (Uninstall\<app_id>_is1), upgrade it in place and, once that succeeded,
# remove Inno's uninstaller (unins000.exe, unins000.dat) and its key. Then
# the app starts, and its own uninstall.exe removes it.
#
# Touches only what it creates: the install folder, the app's Apps &
# features entries and Start menu shortcut, removed by the app's uninstaller.
param(
  [Parameter(Mandatory = $true)][string]$Inno,
  [Parameter(Mandatory = $true)][string]$Dagda
)
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$manifest = Get-Content -Raw (Join-Path $repo 'examples\counter\package.json') | ConvertFrom-Json
$appGuid = $manifest.windows.app_id
$uninstRoot = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall'
$dagdaKey = "$uninstRoot\$appGuid"
$innoKey = "$uninstRoot\$($appGuid)_is1"
$installDir = Join-Path $env:LOCALAPPDATA 'Programs\Dagda Counter Takeover'
$work = Join-Path ([IO.Path]::GetTempPath()) ("dagda takeover " + [guid]::NewGuid().ToString('N').Substring(0, 8))
$exe = Join-Path $installDir 'counter.exe'

function Fail($msg) { throw "FAIL: $msg" }
function Wait-Gone($path, $seconds) {
  $deadline = (Get-Date).AddSeconds($seconds)
  while ((Test-Path $path) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 250 }
  if (Test-Path $path) { Fail "$path still exists after $seconds s" }
}

foreach ($k in $dagdaKey, $innoKey) { if (Test-Path $k) { throw "$k already exists; refusing to change another install" } }
if (Test-Path $installDir) { throw "$installDir already exists; refusing to install over it" }
New-Item -ItemType Directory -Path $work | Out-Null

Write-Host '== Inno Setup install (per user)'
$log = Join-Path $work 'inno.log'
$p = Start-Process -FilePath $Inno -Wait -PassThru -ArgumentList @(
  '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/CURRENTUSER', "/DIR=`"$installDir`"", "/LOG=`"$log`"")
if ($p.ExitCode -ne 0) { Get-Content $log -ErrorAction SilentlyContinue | Select-Object -Last 30; Fail "Inno setup exited $($p.ExitCode)" }
foreach ($f in 'counter.exe', 'unins000.exe', 'unins000.dat', '.dagda-installed-files') {
  if (-not (Test-Path (Join-Path $installDir $f))) { Fail "Inno did not install $f" }
}
$innoVer = (Get-ItemProperty $innoKey).DisplayVersion
Write-Host "  Inno install of $innoVer in $installDir"
# An extra file the old version owned: the takeover upgrade must remove it,
# as it would for any upgrade (the .dagda-installed-files semantics).
$obsolete = Join-Path $installDir 'obsolete-from-inno.dll'
$sentinel = Join-Path $installDir 'user-sentinel.txt'
Set-Content -Path $obsolete -Value 'shipped by the Inno version only'
Set-Content -Path $sentinel -Value 'not part of the app'
Add-Content -Path (Join-Path $installDir '.dagda-installed-files') -Value 'obsolete-from-inno.dll'

Write-Host '== Dagda installer, no folder given'
$log = Join-Path $work 'dagda.log'
$p = Start-Process -FilePath $Dagda -Wait -PassThru -ArgumentList @('--silent', '--log', "`"$log`"")
Get-Content $log | ForEach-Object { Write-Host "  log: $_" }
if ($p.ExitCode -ne 0) { Fail "Dagda setup exited $($p.ExitCode)" }
if (-not (Select-String -Path $log -Pattern 'Taking over the Inno Setup install' -Quiet)) { Fail 'the log does not mention the takeover' }

if (-not (Test-Path $dagdaKey)) { Fail "no Dagda Apps & features entry at $dagdaKey" }
$entry = Get-ItemProperty $dagdaKey
if ($entry.InstallLocation.TrimEnd('\') -ne $installDir) { Fail "Dagda entry InstallLocation is '$($entry.InstallLocation)', expected '$installDir'" }
if ($entry.DisplayVersion -eq $innoVer) { Fail "version still $innoVer" }
foreach ($f in 'unins000.exe', 'unins000.dat') {
  if (Test-Path (Join-Path $installDir $f)) { Fail "$f survived the takeover" }
}
if (Test-Path $innoKey) { Fail "the Inno Setup key survived the takeover: $innoKey" }
if (-not (Test-Path (Join-Path $installDir 'uninstall.exe'))) { Fail 'no uninstall.exe' }
if (Test-Path $obsolete) { Fail 'the file only the Inno version owned survived the upgrade' }
if (-not (Test-Path $sentinel)) { Fail 'the takeover deleted a file the app does not own' }
Write-Host "  same folder; $innoVer -> $($entry.DisplayVersion); unins000.exe, unins000.dat and $($appGuid)_is1 gone; obsolete file removed, user file kept"

Write-Host '== the app starts'
$snap = Join-Path $work 'counter.png'
$env:SDL_VIDEODRIVER = 'dummy'; $env:SDL_AUDIODRIVER = 'dummy'
$p = Start-Process -FilePath $exe -Wait -PassThru -ArgumentList @('--snap', "`"$snap`"")
if ($p.ExitCode -ne 0 -or -not (Test-Path $snap)) { Fail "counter.exe --snap exited $($p.ExitCode)" }
Write-Host "  counter.exe rendered its first frame ($((Get-Item $snap).Length) bytes)"

Write-Host '== uninstall with the Dagda uninstaller'
$p = Start-Process -FilePath (Join-Path $installDir 'uninstall.exe') -Wait -PassThru -ArgumentList '--silent'
Wait-Gone $exe 60
$deadline = (Get-Date).AddSeconds(30)
while ((Test-Path $dagdaKey) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 250 }
if (Test-Path $dagdaKey) { Fail 'Dagda entry left behind' }
Remove-Item -Force $sentinel
# The uninstaller may be removing the emptied folder at the same moment.
try { if (Test-Path $installDir) { Remove-Item -Force $installDir -ErrorAction Stop } } catch { Write-Host "  install folder: $($_.Exception.Message)" }
Remove-Item -Recurse -Force $work
Write-Host 'INNO TAKEOVER: PASS'
