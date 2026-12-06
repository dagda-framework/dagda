# Windows appearance helper for #170 acceptance (verification only).
#   get                 -> JSON: Personalize AppsUseLightTheme / SystemUsesLightTheme
#   set dark|light      -> write both values for this user, broadcast WM_SETTINGCHANGE "ImmersiveColorSet"
#   restore <json>      -> write back the values from a previous `get` (deleting ones that were absent)
#   font                -> JSON: SPI_GETNONCLIENTMETRICS message font face (the UI font) and its file
#   shot <path>         -> full-screen PNG
param([string]$Cmd, [string]$Arg)
$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class Appear {
  [DllImport("user32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
  public static extern IntPtr SendMessageTimeoutW(IntPtr h, uint msg, UIntPtr w, string l, uint flags, uint ms, out UIntPtr res);
  [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
  public struct LOGFONTW { public int lfHeight, lfWidth, lfEscapement, lfOrientation, lfWeight;
    public byte lfItalic, lfUnderline, lfStrikeOut, lfCharSet, lfOutPrecision, lfClipPrecision, lfQuality, lfPitchAndFamily;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string lfFaceName; }
  [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
  public struct NONCLIENTMETRICSW { public uint cbSize; public int iBorderWidth, iScrollWidth, iScrollHeight, iCaptionWidth, iCaptionHeight;
    public LOGFONTW lfCaptionFont; public int iSmCaptionWidth, iSmCaptionHeight; public LOGFONTW lfSmCaptionFont;
    public int iMenuWidth, iMenuHeight; public LOGFONTW lfMenuFont, lfStatusFont, lfMessageFont; public int iPaddedBorderWidth; }
  [DllImport("user32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
  public static extern bool SystemParametersInfoW(uint a, uint b, ref NONCLIENTMETRICSW m, uint c);
  [DllImport("user32.dll", SetLastError=true)]
  public static extern bool SystemParametersInfoW(uint a, uint b, ref int v, uint c);
  public static int ClientAreaAnimation() { int v = -1; SystemParametersInfoW(0x1042, 0, ref v, 0); return v; }
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc f, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr h, out RECT r);
  [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }
  [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr h, ref POINT p);
  [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr h);
  public static string Client(uint want) {
    string res = null;
    EnumWindows((h, l) => { uint p; GetWindowThreadProcessId(h, out p);
      if (p == want && IsWindowVisible(h)) { RECT r; GetClientRect(h, out r); var o = new POINT();
        ClientToScreen(h, ref o);
        if (r.R > 100) { res = o.X + " " + o.Y + " " + r.R + " " + r.B + " " + GetDpiForWindow(h); return false; } }
      return true; }, IntPtr.Zero);
    return res; }
  public static NONCLIENTMETRICSW Metrics() { var m = new NONCLIENTMETRICSW(); m.cbSize = (uint)Marshal.SizeOf(m);
    if (!SystemParametersInfoW(0x29, m.cbSize, ref m, 0)) throw new Exception("SPI_GETNONCLIENTMETRICS " + Marshal.GetLastWin32Error()); return m; }
}
'@
$key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
function Get-State {
  $p = Get-ItemProperty -Path $key -ErrorAction SilentlyContinue
  $anim = [Appear]::ClientAreaAnimation()
  [ordered]@{ AppsUseLightTheme = $p.AppsUseLightTheme; SystemUsesLightTheme = $p.SystemUsesLightTheme;
              SPI_GETCLIENTAREAANIMATION = $anim; reduced_motion = ($anim -eq 0);
              scheme = $(if ($p.AppsUseLightTheme -eq 0) { 'dark' } else { 'light' }) }
}
function Broadcast {
  $r = [UIntPtr]::Zero
  [void][Appear]::SendMessageTimeoutW([IntPtr]0xffff, 0x001A, [UIntPtr]::Zero, 'ImmersiveColorSet', 2, 5000, [ref]$r)
}
switch ($Cmd) {
  'get' { Get-State | ConvertTo-Json -Compress }
  'set' {
    if (-not (Test-Path $key)) { New-Item -Path $key -Force | Out-Null }
    $v = $(if ($Arg -eq 'dark') { 0 } else { 1 })
    Set-ItemProperty -Path $key -Name AppsUseLightTheme -Value $v -Type DWord
    Set-ItemProperty -Path $key -Name SystemUsesLightTheme -Value $v -Type DWord
    Broadcast
    [ordered]@{ route = 'HKCU Personalize + WM_SETTINGCHANGE ImmersiveColorSet'; requested = $Arg } | ConvertTo-Json -Compress
  }
  'restore' {
    $o = $Arg | ConvertFrom-Json
    foreach ($n in 'AppsUseLightTheme', 'SystemUsesLightTheme') {
      if ($null -eq $o.$n) { Remove-ItemProperty -Path $key -Name $n -ErrorAction SilentlyContinue }
      else { Set-ItemProperty -Path $key -Name $n -Value ([int]$o.$n) -Type DWord }
    }
    Broadcast
    Get-State | ConvertTo-Json -Compress
  }
  'font' {
    $m = [Appear]::Metrics(); $f = $m.lfMessageFont
    $reg = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts'
    $entry = $reg.PSObject.Properties | Where-Object { $_.Name -match ('^' + [regex]::Escape($f.lfFaceName) + ' \(') } | Select-Object -First 1
    $file = $(if ($entry) { $(if ([IO.Path]::IsPathRooted($entry.Value)) { $entry.Value } else { Join-Path $env:WINDIR ('Fonts\' + $entry.Value) }) } else { '' })
    [ordered]@{ source = 'SPI_GETNONCLIENTMETRICS lfMessageFont'; family = $f.lfFaceName; weight = $f.lfWeight;
                height = $f.lfHeight; registry_entry = $(if ($entry) { $entry.Name } else { '' }); file = $file } | ConvertTo-Json -Compress
  }
  'window' {
    $c = [Appear]::Client([uint32]$Arg)
    if (-not $c) { '{"none":true}' } else { $f = $c.Split(' ')
      [ordered]@{ x = [int]$f[0]; y = [int]$f[1]; w = [int]$f[2]; h = [int]$f[3]; dpi = [int]$f[4]; scale = 1; title_bar = 0; client = $true } | ConvertTo-Json -Compress }
  }
  'shot' {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $b = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $bmp = New-Object System.Drawing.Bitmap $b.Width, $b.Height
    $g = [System.Drawing.Graphics]::FromImage($bmp); $g.CopyFromScreen($b.Left, $b.Top, 0, 0, $bmp.Size)
    $bmp.Save($Arg, [System.Drawing.Imaging.ImageFormat]::Png); "shot $Arg"
  }
  default { throw "usage: get|set dark|light|restore <json>|font|shot <path>" }
}
