# Run the packaged counter on a stock Windows install with no developer tools.
#
# Written for Windows PowerShell 5.1, which ships with Windows, so the guest
# needs nothing installed: no Python, no Visual Studio, no vcpkg. Run it as
# the interactive user of a fresh Windows guest (for example the FirstLogon
# OEM hook of a disposable VM), with the release artifacts in $Artifacts:
#
#   dist\windows-unsigned\counter-<v>-windows-x64.zip
#   dist\windows-test-signed\counter-<v>-windows-x64-setup.exe
#   dist\windows-upgrade\counter-<v+1>-windows-x64-setup.exe
#   dist\test-certificate\test-signing.cer
#   build\dagda-client.exe
#
# It records what the guest has installed (developer tools, VC runtimes, any
# SDL3.dll/freetype.dll anywhere on C:), then for the portable zip, the
# test-signed installer and an in-place upgrade it runs the counter with a
# real window, drives it with a separate dagda-client process and real SDL
# input, and checks where every module of the running app was loaded from.
# Results go to $Out (summary.json, inventory.json, transcript.txt, PNGs).
# Exit code 0 only if every check passed.
param(
  [Parameter(Mandatory = $true)][string]$Artifacts,
  [Parameter(Mandatory = $true)][string]$Out,
  # A new name per run lets a later run share a guest with an earlier one
  # without touching its files (keep a space in it: paths with spaces are tested).
  [string]$WorkName = 'Dagda Stock Guest',
  [switch]$SkipDummyComparison
)
$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force -Path $Out | Out-Null
Start-Transcript -Path (Join-Path $Out 'transcript.txt') -Force | Out-Null

$summary = [ordered]@{ started = (Get-Date).ToString('o'); checks = @(); result = 'FAIL' }
function Pass($name, $detail) {
  Write-Host "PASS $name - $detail"
  $script:summary.checks += [ordered]@{ check = $name; result = 'pass'; detail = "$detail" }
}
function Fail($name, $detail) {
  $script:summary.checks += [ordered]@{ check = $name; result = 'fail'; detail = "$detail" }
  throw "FAIL $name - $detail"
}

$client = (Resolve-Path (Join-Path $Artifacts 'build\dagda-client.exe')).Path
$certFile = (Resolve-Path (Join-Path $Artifacts 'dist\test-certificate\test-signing.cer')).Path
$testThumb = (New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 $certFile).Thumbprint
$work = Join-Path $env:PUBLIC $WorkName
$installDir = Join-Path $env:LOCALAPPDATA "Programs\Dagda Test Apps\Dagda Counter"
$script:failed = $false

# Each stage runs on its own: a failure is recorded and the next stage still runs.
function Stage($name, [scriptblock]$body) {
  Write-Host "== $name"
  try { & $body } catch {
    $script:failed = $true
    Write-Host "stage '$name' stopped: $_"
    $script:summary.checks += [ordered]@{ check = "$name (stage)"; result = 'fail'; detail = "stopped: $_" }
  }
}
$sysRoot = $env:SystemRoot.TrimEnd('\') + '\'

function Get-Inventory {
  $os = Get-CimInstance Win32_OperatingSystem
  $uninstall = @('HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
                 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
                 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*')
  $programs = Get-ItemProperty $uninstall -ErrorAction SilentlyContinue |
    Where-Object { $_.DisplayName } | ForEach-Object { "$($_.DisplayName) $($_.DisplayVersion)".Trim() } | Sort-Object -Unique
  $devPaths = @('C:\Program Files\Microsoft Visual Studio', 'C:\Program Files (x86)\Microsoft Visual Studio',
                'C:\Program Files (x86)\Windows Kits', 'C:\Program Files\Windows Kits', 'C:\vcpkg',
                'C:\hostedtoolcache', 'C:\msys64', 'C:\Program Files\Git', 'C:\Python312', 'C:\Python313')
  $tools = foreach ($t in 'cl', 'link', 'odin', 'python', 'python3', 'git', 'pwsh', 'vcpkg', 'signtool', 'iscc') {
    $c = Get-Command $t -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { [ordered]@{ name = $t; path = $c.Source } }
  }
  # Every copy of the libraries the app bundles, anywhere on C:, outside this test's own files.
  $copies = Get-ChildItem -Path 'C:\' -Recurse -Force -File -ErrorAction SilentlyContinue `
      -Include 'SDL3.dll', 'freetype.dll', 'vcruntime140.dll', 'vcruntime140_1.dll' |
    Where-Object { $_.FullName -notlike 'C:\OEM\*' -and $_.FullName -notlike "$env:PUBLIC\Dagda Stock Guest*" -and
                   $_.FullName -notlike "$env:LOCALAPPDATA\Programs\Dagda Test Apps\*" } |
    ForEach-Object { $_.FullName }
  [ordered]@{
    os = "$($os.Caption) $($os.Version) build $($os.BuildNumber)"
    user = "$env:USERDOMAIN\$env:USERNAME"
    path = $env:PATH -split ';' | Where-Object { $_ }
    developer_paths_present = @($devPaths | Where-Object { Test-Path -LiteralPath $_ })
    tools_on_path = @($tools)
    installed_programs = @($programs)
    vc_redistributables = @($programs | Where-Object { $_ -match 'Visual C\+\+' })
    bundled_library_copies_on_disk = @($copies)
  }
}

function Read-Line($proc, $what, $ms) {
  $t = $proc.StandardOutput.ReadLineAsync()
  if (-not $t.Wait($ms)) { Fail $what "no output line within $ms ms" }
  return $t.Result
}

function Invoke-Client {
  param([string]$Sock, [string[]]$ClientArgs)
  $o = & $client $Sock @ClientArgs 2>&1 | Out-String
  $last = ($o.Trim() -split "`r?`n")[-1]
  try { return $last | ConvertFrom-Json } catch { Fail 'client' "dagda-client $($ClientArgs -join ' ') printed: $o" }
}

function Wait-Value($sock, $want, $what) {
  $deadline = (Get-Date).AddSeconds(10)
  do {
    $v = Invoke-Client $sock @('inspect', 'counter.value')
    if ($v.ok -and $v.elements[0].text -eq $want) { return }
    Start-Sleep -Milliseconds 50
  } while ((Get-Date) -lt $deadline)
  Fail $what "counter.value never became $want (last: $($v | ConvertTo-Json -Compress -Depth 5))"
}

function Invoke-Smoke($exe, $label, [switch]$Dummy) {
  $appDir = (Split-Path -Parent $exe).TrimEnd('\') + '\'
  $sockDir = Join-Path $env:TEMP ('dagda-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
  New-Item -ItemType Directory -Path $sockDir | Out-Null
  $sock = Join-Path $sockDir 'c.sock'
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $exe
  $psi.Arguments = "--socket `"$sock`" --control-stdin"
  $psi.UseShellExecute = $false
  $psi.RedirectStandardInput = $true
  $psi.RedirectStandardOutput = $true
  if ($Dummy) { $psi.EnvironmentVariables['SDL_VIDEODRIVER'] = 'dummy' }
  $p = [System.Diagnostics.Process]::Start($psi)
  try {
    $ready = Read-Line $p "$label startup" 30000
    if ($ready -ne "Listening $sock") { Fail "$label startup" "unexpected first line: $ready" }
    Pass "$label start" $ready

    $v = Invoke-Client $sock @('inspect', 'counter.value')
    if (-not $v.ok -or $v.elements[0].text -ne '0') { Fail "$label inspect" ($v | ConvertTo-Json -Compress -Depth 5) }
    $b = (Invoke-Client $sock @('inspect', 'counter.increment')).elements[0]
    if ($b.kind -ne 'button' -or $b.actions -notcontains 'activate') { Fail "$label inspect" ($b | ConvertTo-Json -Compress) }
    Pass "$label client inspect" "counter.value=0, counter.increment id=$($b.id)"

    $x = [math]::Round($b.bounds.x + $b.bounds.width / 2, 1); $y = [math]::Round($b.bounds.y + $b.bounds.height / 2, 1)
    $p.StandardInput.WriteLine(("click {0} {1}" -f $x.ToString([Globalization.CultureInfo]::InvariantCulture), $y.ToString([Globalization.CultureInfo]::InvariantCulture)))
    $r = Read-Line $p "$label click" 15000
    if (-not $r.StartsWith('CONTROL_OK')) { Fail "$label click" $r }
    Wait-Value $sock '1' "$label click"
    Pass "$label SDL click" 'counter.value=1'

    $r = Invoke-Client $sock @('invoke', "$($b.id)", 'activate')
    if (-not $r.ok) { Fail "$label invoke" ($r | ConvertTo-Json -Compress) }
    Wait-Value $sock '2' "$label invoke"
    Pass "$label client invoke" 'counter.value=2'

    $png = Join-Path $Out "$label.png"
    $p.StandardInput.WriteLine("screenshot $png")
    $r = Read-Line $p "$label screenshot" 15000
    if (-not $r.StartsWith('CONTROL_OK')) { Fail "$label screenshot" $r }
    $deadline = (Get-Date).AddSeconds(10)
    while (-not (Test-Path $png) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 100 }
    Start-Sleep -Milliseconds 300
    Add-Type -AssemblyName System.Drawing
    $bmp = New-Object System.Drawing.Bitmap $png
    $colours = @{}
    for ($i = 0; $i -lt $bmp.Width; $i += 2) { for ($j = 0; $j -lt $bmp.Height; $j += 2) { $colours[$bmp.GetPixel($i, $j).ToArgb()] = 1 } }
    $w = $bmp.Width; $h = $bmp.Height; $bmp.Dispose()
    if ($colours.Count -lt 8) { Fail "$label screenshot" "$w x $h with only $($colours.Count) colours" }
    Pass "$label screenshot" "$w x $h, $($colours.Count) distinct colours"

    $mods = @((Get-Process -Id $p.Id).Modules | ForEach-Object { $_.FileName })
    $modFile = Join-Path $Out "$label-modules.txt"
    $mods | Sort-Object | Set-Content -Path $modFile -Encoding UTF8
    foreach ($dll in 'SDL3.dll', 'freetype.dll', 'vcruntime140.dll') {
      $hit = @($mods | Where-Object { [IO.Path]::GetFileName($_) -ieq $dll })
      if ($hit.Count -ne 1) { Fail "$label loaded $dll" "found $($hit.Count): $($hit -join '; ')" }
      if (-not $hit[0].StartsWith($appDir, [StringComparison]::OrdinalIgnoreCase)) { Fail "$label loaded $dll" "from $($hit[0]), not $appDir" }
      Pass "$label loaded $dll" $hit[0]
    }
    $foreign = @($mods | Where-Object { -not $_.StartsWith($appDir, [StringComparison]::OrdinalIgnoreCase) -and
                                        -not $_.StartsWith($sysRoot, [StringComparison]::OrdinalIgnoreCase) })
    if ($foreign.Count) { Fail "$label module origins" "outside the app folder and Windows: $($foreign -join '; ')" }
    Pass "$label module origins" "$($mods.Count) modules, each from $appDir or $sysRoot"

    # Quit, draining stdout the whole time (an undrained pipe can block a
    # writer), and record every line and how long the exit takes.
    $after = New-Object System.Collections.Generic.List[string]
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $p.StandardInput.WriteLine('quit')
    $p.StandardInput.Flush()
    $pending = $null; $eof = $false
    while (-not $p.HasExited -and $watch.Elapsed.TotalSeconds -lt 60) {
      if (-not $eof) {
        if (-not $pending) { $pending = $p.StandardOutput.ReadLineAsync() }
        if ($pending.Wait(250)) {
          if ($pending.Result -eq $null) { $eof = $true; $after.Add('<stdout closed>') } else { $after.Add($pending.Result) }
          $pending = $null
        }
      } else { Start-Sleep -Milliseconds 250 }
    }
    $quitSecs = [math]::Round($watch.Elapsed.TotalSeconds, 1)
    $closeNote = ''
    if (-not $p.HasExited) {
      $threads = ($p.Threads | ForEach-Object { if ("$($_.ThreadState)" -eq 'Wait') { "$($_.Id):Wait/$($_.WaitReason)" } else { "$($_.Id):$($_.ThreadState)" } }) -join ' '
      $closed = $p.CloseMainWindow()
      $exitedOnClose = $p.WaitForExit(30000)
      $closeNote = "still running $quitSecs s after quit (threads $threads); CloseMainWindow sent=$closed, exited within 30 s=$exitedOnClose"
    }
    $after | Set-Content -Path (Join-Path $Out "$label-after-quit-stdout.txt") -Encoding UTF8
    $ackd = ($after -contains 'CONTROL_OK quit')
    if ($closeNote) { Fail "$label quit" "acknowledged=$ackd; $closeNote; stdout after quit: $($after -join ' | ')" }
    $p.WaitForExit()
    if ($p.ExitCode -ne 0) { Fail "$label quit" "exit $($p.ExitCode) after $quitSecs s" }
    Pass "$label quit" "acknowledged=$ackd, exit 0 after $quitSecs s"
  } finally {
    if (-not $p.HasExited) { $p.Kill() }
    Remove-Item -Recurse -Force $sockDir -ErrorAction SilentlyContinue
  }
}

function Get-DcounterAssociation {
  [ordered]@{
    user   = (Get-ItemProperty 'HKCU:\Software\Classes\.dcounter' -ErrorAction SilentlyContinue).'(default)'
    merged = (Get-ItemProperty 'Registry::HKEY_CLASSES_ROOT\.dcounter' -ErrorAction SilentlyContinue).'(default)'
  }
}

function Assert-Association($name) {
  $exe = Join-Path $installDir 'counter.exe'
  $ext = Get-ItemProperty 'HKCU:\Software\Classes\.dcounter' -ErrorAction SilentlyContinue
  if ($ext.'(default)' -ne 'dev.dagda.Counter.dcounter') { Fail $name "HKCU .dcounter default is '$($ext.'(default)')'" }
  $owp = Get-ItemProperty 'HKCU:\Software\Classes\.dcounter\OpenWithProgids' -ErrorAction SilentlyContinue
  if (-not $owp -or ($owp.PSObject.Properties.Name -notcontains 'dev.dagda.Counter.dcounter')) { Fail $name 'OpenWithProgids lacks dev.dagda.Counter.dcounter' }
  $cmd = (Get-ItemProperty 'HKCU:\Software\Classes\dev.dagda.Counter.dcounter\shell\open\command' -ErrorAction SilentlyContinue).'(default)'
  if ($cmd -ne "`"$exe`"") { Fail $name "open command is '$cmd', expected `"$exe`"" }
  $merged = (Get-DcounterAssociation).merged
  Pass $name "HKCU .dcounter -> dev.dagda.Counter.dcounter, in OpenWithProgids, open command $cmd (merged HKCR view: '$merged')"
}

function Assert-Signer($file) {
  $sig = Get-AuthenticodeSignature -FilePath $file
  if (-not $sig.SignerCertificate) { Fail 'signature' "$file is not signed" }
  if ($sig.SignerCertificate.Thumbprint -ne $testThumb) { Fail 'signature' "$file signer $($sig.SignerCertificate.Thumbprint)" }
  if ($sig.Status -eq 'Valid') { Fail 'signature' "$file trusted, but the test certificate is not in any trust store" }
  Pass 'signature' "$([IO.Path]::GetFileName($file)): test certificate, status $($sig.Status) (untrusted, expected)"
}

function Install($setup, $label) {
  $log = Join-Path $Out "install-$label.log"
  $p = Start-Process -FilePath $setup -Wait -PassThru -ArgumentList @(
    '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/CURRENTUSER', "/DIR=`"$installDir`"", "/LOG=`"$log`"")
  if ($p.ExitCode -ne 0) { Fail "$label install" "exit $($p.ExitCode); see $log" }
  Pass "$label install" "into $installDir"
}

if (Test-Path $work) { throw "$work already exists; give this run a new -WorkName" }
# The installer's folder is fixed. An earlier run's uninstall leaves only its own
# user-sentinel.dll there; refuse only if an app is still installed.
if (Test-Path (Join-Path $installDir 'counter.exe')) { throw "an app is still installed in $installDir; uninstall it first" }
New-Item -ItemType Directory -Path $work | Out-Null
$portableExe = $null
# The client runs from a path with spaces as well.
$clientDir = Join-Path $work 'Dagda Client'
New-Item -ItemType Directory -Path $clientDir | Out-Null
Copy-Item $client (Join-Path $clientDir 'dagda-client.exe')
$client = Join-Path $clientDir 'dagda-client.exe'
Write-Host "dagda-client: $client"

Stage 'stock guest inventory' {
  $inv = Get-Inventory
  $inv | ConvertTo-Json -Depth 5 | Set-Content -Path (Join-Path $Out 'inventory.json') -Encoding UTF8
  $script:summary.inventory = $inv
  $sdlft = @($inv.bundled_library_copies_on_disk | Where-Object { $_ -match '\\(SDL3|freetype)\.dll$' })
  if ($sdlft.Count) { Fail 'stock guest' "SDL3/FreeType already on disk: $($sdlft -join '; ')" }
  if ($inv.developer_paths_present.Count) { Fail 'stock guest' "developer tools installed: $($inv.developer_paths_present -join '; ')" }
  Pass 'stock guest' "$($inv.os); no SDL3.dll or freetype.dll on C: outside this test's own folders, no developer tool directories; VC runtime copies on disk: $($inv.bundled_library_copies_on_disk.Count)"
}

Stage 'unsigned portable zip, path with spaces, real window' {
  $zip = Get-ChildItem (Join-Path $Artifacts 'dist\windows-unsigned') -Filter '*-windows-x64.zip' | Select-Object -First 1
  $portable = Join-Path $work 'Portable Apps'
  Expand-Archive -Path $zip.FullName -DestinationPath $portable
  $script:portableExe = (Get-ChildItem -Recurse -Filter 'counter.exe' $portable | Select-Object -First 1).FullName
  $st = (Get-AuthenticodeSignature $script:portableExe).Status
  if ($st -ne 'NotSigned') { Fail 'portable signature' "unsigned build reports $st" }
  Pass 'portable signature' 'NotSigned, as built'
  Invoke-Smoke $script:portableExe 'portable'
}

if (-not $SkipDummyComparison) {
  Stage 'portable again with SDL_VIDEODRIVER=dummy (comparison for the quit path)' {
    if (-not $script:portableExe) { Fail 'portable-dummy' 'no portable app' }
    Invoke-Smoke $script:portableExe 'portable-dummy' -Dummy
  }
}

Stage 'test-signed installer' {
  $setup = (Get-ChildItem (Join-Path $Artifacts 'dist\windows-test-signed') -Filter '*-setup.exe' | Select-Object -First 1).FullName
  Assert-Signer $setup
  Install $setup 'signed'
  foreach ($f in 'counter.exe', 'SDL3.dll', 'freetype.dll', 'unins000.exe') { Assert-Signer (Join-Path $installDir $f) }
  $vc = Get-AuthenticodeSignature (Join-Path $installDir 'vcruntime140.dll')
  if ($vc.Status -ne 'Valid' -or $vc.SignerCertificate.Subject -notmatch 'Microsoft') { Fail 'vcruntime signature' "$($vc.Status) $($vc.SignerCertificate.Subject)" }
  Pass 'vcruntime signature' "Microsoft, $($vc.Status)"
}

Stage 'file association and Start menu entry, read back as the installing user' {
  Assert-Association 'association'
  $lnk = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Dagda Counter.lnk'
  if (-not (Test-Path $lnk)) { Fail 'start menu' "$lnk missing" }
  $target = (New-Object -ComObject WScript.Shell).CreateShortcut($lnk).TargetPath
  Pass 'start menu' "$lnk -> $target"
}

Stage 'opening a .dcounter file through the shell starts the installed app' {
  $docDir = Join-Path $work 'Docs With Spaces'
  New-Item -ItemType Directory -Force -Path $docDir | Out-Null
  $doc = Join-Path $docDir 'sample document.dcounter'
  Set-Content -Path $doc -Value 'dagda counter document'
  $exe = Join-Path $installDir 'counter.exe'
  $before = @(Get-Process counter -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
  Start-Process -FilePath $doc        # ShellExecute "open", as a double-click does
  $proc = $null
  $deadline = (Get-Date).AddSeconds(20)
  while (-not $proc -and (Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 250
    $proc = Get-Process counter -ErrorAction SilentlyContinue |
      Where-Object { $before -notcontains $_.Id -and $_.Path -ieq $exe } | Select-Object -First 1
  }
  if (-not $proc) { Fail 'shell open' "no new $exe process after opening $doc" }
  $path = $proc.Path
  if (-not $proc.CloseMainWindow() -or -not $proc.WaitForExit(15000)) { $proc.Kill(); $note = 'killed after the check' } else { $note = 'closed through its window' }
  Pass 'shell open' "opening '$doc' started $path (pid $($proc.Id)); $note"
}

Stage 'installed app runtime: client inspect 0, SDL click 1, client invoke 2, screenshot, modules, quit' {
  Invoke-Smoke (Join-Path $installDir 'counter.exe') 'installed'
}

Stage 'upgrade in place' {
  $sentinel = Join-Path $installDir 'user-sentinel.dll'
  Set-Content -Path $sentinel -Value 'not installed by the app'
  $upgrade = (Get-ChildItem (Join-Path $Artifacts 'dist\windows-upgrade') -Filter '*-setup.exe' | Select-Object -First 1).FullName
  Assert-Signer $upgrade
  Install $upgrade 'upgrade'
  $ver = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
          Where-Object { $_.DisplayName -eq 'Dagda Counter' }).DisplayVersion
  if (-not (Test-Path $sentinel)) { Fail 'upgrade' 'removed a file the app did not install' }
  Pass 'upgrade' "Apps & features now lists $ver; unrelated user-sentinel.dll kept"
  Assert-Association 'association after upgrade'
}

Stage 'upgraded app runtime: client inspect 0, SDL click 1, client invoke 2, screenshot, modules, quit' {
  Invoke-Smoke (Join-Path $installDir 'counter.exe') 'upgraded'
}

Stage 'uninstall' {
  $sentinel = Join-Path $installDir 'user-sentinel.dll'
  $p = Start-Process -FilePath (Join-Path $installDir 'unins000.exe') -Wait -PassThru -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART'
  $deadline = (Get-Date).AddSeconds(30)
  while ((Test-Path (Join-Path $installDir 'counter.exe')) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 250 }
  if (Test-Path (Join-Path $installDir 'counter.exe')) { Fail 'uninstall' 'counter.exe still present' }
  if (Test-Path 'HKCU:\Software\Classes\dev.dagda.Counter.dcounter') { Fail 'uninstall' 'ProgID still registered' }
  if ((Get-DcounterAssociation).merged -eq 'dev.dagda.Counter.dcounter') { Fail 'uninstall' '.dcounter still points at the app' }
  if (Test-Path (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Dagda Counter.lnk')) { Fail 'uninstall' 'Start menu entry still present' }
  if (-not (Test-Path $sentinel)) { Fail 'uninstall' 'removed user-sentinel.dll' }
  Pass 'uninstall' 'app files, ProgID and Start menu entry removed; user-sentinel.dll kept'
}

if (-not $script:failed) { $summary.result = 'PASS'; Write-Host 'WINDOWS STOCK GUEST: PASS' } else { Write-Host 'WINDOWS STOCK GUEST: FAIL (see summary.json)' }
$summary.finished = (Get-Date).ToString('o')
$summary | ConvertTo-Json -Depth 6 | Set-Content -Path (Join-Path $Out 'summary.json') -Encoding UTF8
Stop-Transcript | Out-Null
if ($summary.result -ne 'PASS') { exit 1 }
exit 0
