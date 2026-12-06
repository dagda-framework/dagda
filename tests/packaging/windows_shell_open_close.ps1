# Opens a .dcounter file through the shell (ShellExecute, as a double-click
# does), waits for the installed counter's own visible top-level SDL window,
# posts WM_CLOSE to that exact HWND, and requires a normal exit.
# Run on a disposable machine: it installs the test-signed counter per user.
param(
  [Parameter(Mandatory = $true)][string]$Artifacts,
  [Parameter(Mandatory = $true)][string]$Out
)
$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force -Path $Out | Out-Null
$result = [ordered]@{ result = 'FAIL' }
function Done($code) { $result | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $Out 'shell-open-close.json') -Encoding UTF8; exit $code }
function Fail($msg) { Write-Host "FAIL $msg"; $result.failure = $msg; Done 1 }

Add-Type @'
using System; using System.Text; using System.Runtime.InteropServices; using System.Collections.Generic;
public static class W32 {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc f, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr h, uint cmd);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
  public static List<IntPtr> TopLevel(uint pid) {
    var r = new List<IntPtr>();
    EnumWindows((h, l) => { uint p; GetWindowThreadProcessId(h, out p);
      if (p == pid && IsWindowVisible(h) && GetWindow(h, 4) == IntPtr.Zero) r.Add(h); return true; }, IntPtr.Zero);
    return r;
  }
  public static string Cls(IntPtr h) { var s = new StringBuilder(256); GetClassName(h, s, 256); return s.ToString(); }
  public static string Title(IntPtr h) { var s = new StringBuilder(256); GetWindowText(h, s, 256); return s.ToString(); }
}
'@

$installDir = Join-Path $env:LOCALAPPDATA 'Programs\Dagda Test Apps\Dagda Counter'
$exe = Join-Path $installDir 'counter.exe'
$setup = (Get-ChildItem (Join-Path $Artifacts 'dist\windows-test-signed') -Filter '*-setup.exe' | Select-Object -First 1).FullName
$result.installer = $setup
$result.installer_sha256 = (Get-FileHash $setup -Algorithm SHA256).Hash.ToLower()
$sig = Get-AuthenticodeSignature $setup
$result.installer_signer = "$($sig.SignerCertificate.Subject) ($($sig.Status))"
$p = Start-Process -FilePath $setup -Wait -PassThru -ArgumentList @(
  '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/CURRENTUSER', "/DIR=`"$installDir`"", "/LOG=`"$(Join-Path $Out 'install.log')`"")
if ($p.ExitCode -ne 0 -or -not (Test-Path $exe)) { Fail "install exit $($p.ExitCode)" }
$result.counter_sha256 = (Get-FileHash $exe -Algorithm SHA256).Hash.ToLower()
$result.open_command = (Get-ItemProperty 'HKCU:\Software\Classes\dev.dagda.Counter.dcounter\shell\open\command').'(default)'

$docDir = Join-Path $env:PUBLIC 'Dagda Shell Open\Docs With Spaces'
New-Item -ItemType Directory -Force -Path $docDir | Out-Null
$doc = Join-Path $docDir 'sample document.dcounter'
Set-Content -Path $doc -Value 'dagda counter document'
$before = @(Get-Process counter -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
Start-Process -FilePath $doc   # ShellExecute "open"
$watch = [Diagnostics.Stopwatch]::StartNew()
$proc = $null
while (-not $proc -and $watch.Elapsed.TotalSeconds -lt 30) {
  Start-Sleep -Milliseconds 100
  $proc = Get-Process counter -ErrorAction SilentlyContinue | Where-Object { $before -notcontains $_.Id -and $_.Path -ieq $exe } | Select-Object -First 1
}
if (-not $proc) { Fail "no new $exe process after opening $doc" }
$null = $proc.Handle   # hold a handle now so the exit code stays readable
$procId = [uint32]$proc.Id
$result.pid = $proc.Id
$result.process_found_after_s = [math]::Round($watch.Elapsed.TotalSeconds, 2)
$result.command_line = (Get-CimInstance Win32_Process -Filter "ProcessId=$procId").CommandLine

$hwnd = [IntPtr]::Zero
while ($watch.Elapsed.TotalSeconds -lt 60) {
  $wins = [W32]::TopLevel($procId)
  $sdl = @($wins | Where-Object { [W32]::Cls($_) -like 'SDL*' })
  if ($sdl.Count) { $hwnd = $sdl[0]; break }
  Start-Sleep -Milliseconds 100
}
$result.all_visible_top_level = @([W32]::TopLevel($procId) | ForEach-Object { "0x{0:X} class={1} title={2}" -f $_.ToInt64(), [W32]::Cls($_), [W32]::Title($_) })
if ($hwnd -eq [IntPtr]::Zero) { $proc.Kill(); Fail "no visible top-level SDL window owned by pid $procId within 60 s" }
$result.window_found_after_s = [math]::Round($watch.Elapsed.TotalSeconds, 2)
$result.hwnd = '0x{0:X}' -f $hwnd.ToInt64()
$result.window_class = [W32]::Cls($hwnd)
$result.window_title = [W32]::Title($hwnd)
$owner = [uint32]0; $null = [W32]::GetWindowThreadProcessId($hwnd, [ref]$owner)
$result.window_owner_pid = $owner
if ($owner -ne $procId) { $proc.Kill(); Fail "window owner $owner is not pid $procId" }
Start-Sleep -Milliseconds 500   # let the first frame settle before closing

$closeWatch = [Diagnostics.Stopwatch]::StartNew()
$posted = [W32]::PostMessage($hwnd, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)   # WM_CLOSE
$result.wm_close_posted = $posted
if (-not $posted) { $proc.Kill(); Fail 'PostMessage(WM_CLOSE) failed' }
if (-not $proc.WaitForExit(15000)) {
  $result.threads = ($proc.Threads | ForEach-Object { "$($_.Id):$($_.ThreadState)" }) -join ' '
  $proc.Kill(); Fail "pid $procId still running 15 s after WM_CLOSE"
}
$proc.WaitForExit()
$result.exit_after_close_s = [math]::Round($closeWatch.Elapsed.TotalSeconds, 2)
$result.exit_code = $proc.ExitCode
if ($proc.ExitCode -ne 0) { Fail "exit code $($proc.ExitCode) after WM_CLOSE" }
$result.result = 'PASS'
Write-Host ($result | ConvertTo-Json -Depth 4)
Done 0
