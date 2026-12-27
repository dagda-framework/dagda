# Inno Setup -> Dagda installer takeover (#428), on a Windows runner.
#
#   pwsh tests/packaging/windows_inno_takeover.ps1 -Zip <portable zip of an older version> -Dagda <later dagda setup.exe>
#
# Inno Setup support is gone from the packager (#429), but apps installed
# by its Inno installers (v0.29.0 and earlier) are still out there, so the
# takeover stays tested. This lays out what such an install left behind,
# with no Inno Setup on the runner: the app folder (from the portable zip),
# the .dagda-installed-files list those installers wrote, Inno's
# uninstaller files (unins000.exe, unins000.dat; stand-ins, never run) and
# its per-user Apps & features key Uninstall\<app_id>_is1 with the values
# Inno writes. Those are everything the takeover reads or removes
# (dagda/installer read_inno_state, plan_install). The Inno installers also
# wrote the file associations and the Start menu entry, under the same
# names the Dagda installer writes, so the upgrade rewrites them anyway.
#
# Then it runs the Dagda setup.exe for a later version with no folder given.
# It must find the install by its key, upgrade it in place and, once that
# succeeded, remove Inno's uninstaller files and its key. Then the app
# starts, and its own uninstall.exe removes it.
#
# Touches only what it creates: the install folder, the app's Apps &
# features entries and Start menu shortcut, removed by the app's uninstaller.
param(
  [Parameter(Mandatory = $true)][string]$Zip,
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

Write-Host '== an Inno Setup install (per user), as the v0.29.0 installers left it'
$unpack = Join-Path $work 'zip'
Expand-Archive -Path $Zip -DestinationPath $unpack
$top = Get-ChildItem -Directory $unpack | Select-Object -First 1
if (-not $top -or -not ($top.Name -match '-(\d+\.\d+\.\d+)-windows-x64$')) { Fail "unexpected zip layout in $Zip" }
$oldVer = $Matches[1]
New-Item -ItemType Directory -Path $installDir | Out-Null
Copy-Item -Path (Join-Path $top.FullName '*') -Destination $installDir -Recurse
# Inno's uninstaller files. Stand-ins: the takeover deletes them and never runs them.
Set-Content -Path (Join-Path $installDir 'unins000.exe') -Value 'stand-in for the Inno Setup uninstaller'
Set-Content -Path (Join-Path $installDir 'unins000.dat') -Value 'stand-in for the Inno Setup uninstall log'
# The list the Inno installers wrote: every file of that version, itself
# included, with Windows separators and CRLF line ends.
$owned = @(Get-ChildItem -Recurse -File $installDir | ForEach-Object { $_.FullName.Substring($installDir.Length + 1) } |
  Where-Object { $_ -notlike 'unins000.*' }) + '.dagda-installed-files' | Sort-Object -Unique
[IO.File]::WriteAllText((Join-Path $installDir '.dagda-installed-files'), (($owned -join "`r`n") + "`r`n"))
# The values Inno Setup writes under HKCU for a per-user install.
New-Item -Path $innoKey -Force | Out-Null
$uninstaller = Join-Path $installDir 'unins000.exe'
foreach ($v in @(
    @('DisplayName', "$($manifest.name) $oldVer"), @('DisplayVersion', $oldVer), @('Publisher', $manifest.publisher),
    @('InstallLocation', "$installDir\"), @('Inno Setup: App Path', $installDir),
    @('Inno Setup: Setup Version', '6.4.3'), @('UninstallString', "`"$uninstaller`""),
    @('QuietUninstallString', "`"$uninstaller`" /SILENT"), @('DisplayIcon', (Join-Path $installDir 'counter.ico')))) {
  New-ItemProperty -Path $innoKey -Name $v[0] -Value $v[1] -PropertyType String -Force | Out-Null
}
foreach ($f in 'counter.exe', 'unins000.exe', 'unins000.dat', '.dagda-installed-files') {
  if (-not (Test-Path (Join-Path $installDir $f))) { Fail "the Inno install has no $f" }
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
