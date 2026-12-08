# Windows meeting audio for SIT under WSL2/WSLg, kept routed without clicks.
#
# WSLg forwards only the Windows default *input* into WSL (as the PulseAudio
# source "RDPSource"); what native Windows apps play never reaches WSL. With
# the standard (free) Voicemeeter this script builds one input that carries
# both sides of a call and keeps it the Windows default:
#
#   meeting app speaker "Voicemeeter Input" -> A1 (what you hear) + B1 (recorded)
#   your microphone (hardware input 1)      -> B1 only (you do not hear yourself)
#   Windows default input = "Voicemeeter Out B1" -> WSLg RDPSource -> SIT
#
# A1 and the Windows default output follow the first connected device from
# "headphones" in config.json, else "speakers". The default output is switched
# only when that choice changes, so a device picked by hand is left alone.
#
# With "autoRecord" enabled in config.json, the watcher also records meetings:
# when Teams, Zoom or a browser showing a Google Meet call opens the microphone,
# it starts a SIT recording of RDP Source; some seconds after the app lets go of
# the microphone it saves it as "Meetings/<App> <date> <time>" and starts the
# transcription, as Stop & Save does. It never stops a recording it did not
# start, and never starts while SIT holds an unsaved one.
#
#   sit-audio.ps1               apply once and print what was set
#   sit-audio.ps1 -Watch        keep it applied (the "SIT audio" logon task)
#   sit-audio.ps1 -ListDevices  print the audio devices as JSON (used by the installer)
#
# Installed and configured by install-sit-audio.ps1; see the README section
# "Windows meeting audio in WSL".
param(
  [switch]$Watch,
  [switch]$ListDevices,
  [string]$ConfigPath = (Join-Path $env:LOCALAPPDATA 'sit-audio\config.json'),
  [int]$IntervalSeconds = 3
)
$ErrorActionPreference = 'Stop'
$logFile = Join-Path (Split-Path $ConfigPath) 'watch.log'

function Log([string]$msg) {
  if (-not $Watch) { $msg; return }
  if ((Test-Path $logFile) -and (Get-Item $logFile).Length -gt 512KB) { Move-Item $logFile "$logFile.1" -Force }
  Add-Content -Path $logFile -Value ('{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $msg) -Encoding UTF8
}

# --- Windows Core Audio: list endpoints, read and set the default device ----
Add-Type -TypeDefinition @'
using System; using System.Collections.Generic; using System.Runtime.InteropServices;
namespace SitAudio {
  [StructLayout(LayoutKind.Sequential)] public struct PropertyKey { public Guid fmtid; public int pid; }
  [StructLayout(LayoutKind.Explicit)] public struct PropVariant { [FieldOffset(0)] public short vt; [FieldOffset(8)] public IntPtr p; [FieldOffset(16)] public IntPtr p2; }

  [Guid("886d8eeb-8cf2-4446-8d02-cdba1dbdcf99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IPropertyStore {
    int GetCount(out int c); int GetAt(int i, out PropertyKey k);
    int GetValue(ref PropertyKey k, out PropVariant v);
  }
  [Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IMMDevice {
    int Activate(ref Guid iid, int ctx, IntPtr p, [MarshalAs(UnmanagedType.IUnknown)] out object o);
    int OpenPropertyStore(int access, out IPropertyStore store);
    int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
    int GetState(out int state);
  }
  [Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IMMDeviceCollection { int GetCount(out int c); int Item(int i, out IMMDevice d); }
  [Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IMMDeviceEnumerator {
    int EnumAudioEndpoints(int flow, int mask, out IMMDeviceCollection devices);
    int GetDefaultAudioEndpoint(int flow, int role, out IMMDevice device);
  }
  [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")] class MMDeviceEnumerator { }

  // Undocumented but stable since Windows 7; every default-device switcher uses it.
  [Guid("f8679f50-850a-41cf-9c72-430f290290c8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IPolicyConfig {
    int GetMixFormat(); int GetDeviceFormat(); int ResetDeviceFormat(); int SetDeviceFormat();
    int GetProcessingPeriod(); int SetProcessingPeriod(); int GetShareMode(); int SetShareMode();
    int GetPropertyValue(); int SetPropertyValue();
    int SetDefaultEndpoint([MarshalAs(UnmanagedType.LPWStr)] string id, int role);
  }
  [ComImport, Guid("870af99c-171d-4f9e-af0d-e63df40c2bc9")] class PolicyConfigClient { }

  public class Endpoint { public string Id; public string Name; }

  public static class Devices {
    [DllImport("ole32.dll")] static extern int PropVariantClear(ref PropVariant v);
    static PropertyKey FriendlyName = new PropertyKey { fmtid = new Guid("a45c254e-df1c-4efd-8020-67d146a850e0"), pid = 14 };
    static string NameOf(IMMDevice d) {
      IPropertyStore s; d.OpenPropertyStore(0, out s);
      PropVariant v; s.GetValue(ref FriendlyName, out v);
      string name = v.vt == 31 ? Marshal.PtrToStringUni(v.p) : null;
      PropVariantClear(ref v);
      return name;
    }
    // flow: 0 = render (outputs), 1 = capture (inputs). Active endpoints only.
    public static List<Endpoint> Active(int flow) {
      var e = (IMMDeviceEnumerator)new MMDeviceEnumerator();
      IMMDeviceCollection c; e.EnumAudioEndpoints(flow, 1, out c);
      int n; c.GetCount(out n);
      var list = new List<Endpoint>();
      for (int i = 0; i < n; i++) {
        IMMDevice d; c.Item(i, out d); string id; d.GetId(out id);
        list.Add(new Endpoint { Id = id, Name = NameOf(d) });
      }
      return list;
    }
    // role: 0 = console, 1 = multimedia, 2 = communications.
    public static Endpoint Default(int flow, int role) {
      var e = (IMMDeviceEnumerator)new MMDeviceEnumerator();
      IMMDevice d; if (e.GetDefaultAudioEndpoint(flow, role, out d) != 0 || d == null) return null;
      string id; d.GetId(out id); return new Endpoint { Id = id, Name = NameOf(d) };
    }
    public static void SetDefault(string id, int role) {
      var p = (IPolicyConfig)new PolicyConfigClient();
      Marshal.ThrowExceptionForHR(p.SetDefaultEndpoint(id, role));
    }
  }

  // Audio sessions (what the volume mixer shows): which processes are capturing
  // from an input right now. Documented API; used to see that a call is running.
  [Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IAudioSessionManager2 {
    int GetAudioSessionControl(IntPtr guid, int flags, out IntPtr control);
    int GetSimpleAudioVolume(IntPtr guid, int flags, out IntPtr volume);
    int GetSessionEnumerator(out IAudioSessionEnumerator sessions);
  }
  [Guid("E2F5BB11-0570-40CA-ACDD-3AA01277DEE8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IAudioSessionEnumerator {
    int GetCount(out int count);
    int GetSession(int i, [MarshalAs(UnmanagedType.IUnknown)] out object session);
  }
  [Guid("bfb7ff88-7239-4fc9-8fa2-07c950be9c6d"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IAudioSessionControl2 {
    int GetState(out int state);   // 0 inactive, 1 active, 2 expired
    int GetDisplayName(out IntPtr s); int SetDisplayName(IntPtr s, IntPtr ctx);
    int GetIconPath(out IntPtr s); int SetIconPath(IntPtr s, IntPtr ctx);
    int GetGroupingParam(out Guid g); int SetGroupingParam(ref Guid g, IntPtr ctx);
    int RegisterAudioSessionNotification(IntPtr n); int UnregisterAudioSessionNotification(IntPtr n);
    int GetSessionIdentifier(out IntPtr s); int GetSessionInstanceIdentifier(out IntPtr s);
    int GetProcessId(out int pid);
  }

  public static class Capture {
    // Process ids with an active capture session on any active input.
    public static List<int> ActivePids() {
      var pids = new List<int>();
      var e = (IMMDeviceEnumerator)new MMDeviceEnumerator();
      IMMDeviceCollection c; e.EnumAudioEndpoints(1, 1, out c);
      int n; c.GetCount(out n);
      var iid = typeof(IAudioSessionManager2).GUID;
      for (int i = 0; i < n; i++) {
        IMMDevice d; c.Item(i, out d);
        object o; if (d.Activate(ref iid, 23, IntPtr.Zero, out o) != 0) continue;   // CLSCTX_ALL
        IAudioSessionEnumerator sessions; ((IAudioSessionManager2)o).GetSessionEnumerator(out sessions);
        int count; sessions.GetCount(out count);
        for (int j = 0; j < count; j++) {
          object s; sessions.GetSession(j, out s);
          var sc = s as IAudioSessionControl2; if (sc == null) continue;
          int state, pid; sc.GetState(out state); sc.GetProcessId(out pid);
          if (state == 1 && pid != 0 && !pids.Contains(pid)) pids.Add(pid);
        }
      }
      return pids;
    }
  }

  // Titles of the visible top-level windows of some processes: a browser's
  // windows all belong to one process, whose MainWindowTitle shows only one.
  public static class Windows {
    delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr l);
    [DllImport("user32.dll")] static extern int GetWindowThreadProcessId(IntPtr h, out int pid);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, System.Text.StringBuilder s, int n);
    public static List<string> Titles(int[] pids) {
      var wanted = new HashSet<int>(pids); var titles = new List<string>();
      EnumWindows((h, l) => {
        int pid; GetWindowThreadProcessId(h, out pid);
        if (wanted.Contains(pid) && IsWindowVisible(h)) {
          var s = new System.Text.StringBuilder(512); GetWindowText(h, s, 512);
          if (s.Length > 0) titles.Add(s.ToString());
        }
        return true;
      }, IntPtr.Zero);
      return titles;
    }
  }
}
'@

if ($ListDevices) {
  [pscustomobject]@{
    outputs       = @([SitAudio.Devices]::Active(0) | ForEach-Object { [pscustomobject]@{ name = $_.Name; id = $_.Id } })
    inputs        = @([SitAudio.Devices]::Active(1) | ForEach-Object { [pscustomobject]@{ name = $_.Name; id = $_.Id } })
    defaultOutput = ([SitAudio.Devices]::Default(0, 0)).Name
    defaultInput  = ([SitAudio.Devices]::Default(1, 0)).Name
  } | ConvertTo-Json -Compress -Depth 4
  return
}

# --- Configuration ------------------------------------------------------------
if (-not (Test-Path $ConfigPath)) { throw "No configuration at $ConfigPath; run install-sit-audio.ps1 first." }
$cfg = Get-Content $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
$Headphones = @($cfg.headphones | Where-Object { $_ })
$Speakers = $cfg.speakers
$Microphone = $cfg.microphone
$RecordInput = if ($cfg.recordInput) { $cfg.recordInput } else { 'Voicemeeter Out B1' }
if (-not $Speakers -or -not $Microphone) { throw "config.json needs 'speakers' and 'microphone'." }

# Meeting auto-recording. "match": process names (without .exe) of the app; a
# capturing process matches when it or one of its parents has such a name, since
# browsers and WebView2 apps capture in a helper process. "title": a window title
# one of the app's windows must show when the recording starts.
$auto = $cfg.autoRecord
$AutoRecord = [bool]($auto -and $auto.enabled)
$AutoLanguage = if ($auto -and $null -ne $auto.language) { [string]$auto.language } else { '' }   # '' = detect
$AutoFolder = if ($auto -and $auto.folder) { $auto.folder } else { 'Meetings' }
$AutoStopAfter = if ($auto -and $auto.stopAfterSeconds) { [int]$auto.stopAfterSeconds } else { 30 }
$AutoMic = if ($auto -and $auto.microphone) { $auto.microphone } else { 'RDPSource' }
$SitUrl = if ($auto -and $auto.sitUrl) { $auto.sitUrl.TrimEnd('/') } else { 'http://127.0.0.1:47831' }
$MeetingApps = if ($auto -and $auto.apps) { @($auto.apps) } else { @(
  [pscustomobject]@{ name = 'Teams'; match = @('ms-teams', 'Teams') },
  [pscustomobject]@{ name = 'Zoom'; match = @('Zoom') },
  [pscustomobject]@{ name = 'Meet'; match = @('chrome', 'msedge', 'firefox', 'brave')
                     title = @('Meet - *', "Meet $([char]0x2013) *", 'Google Meet - *') }
) }

# --- Voicemeeter Remote API --------------------------------------------------
$vmDir = @('C:\Program Files (x86)\VB\Voicemeeter', 'C:\Program Files\VB\Voicemeeter') |
  Where-Object { Test-Path (Join-Path $_ 'VoicemeeterRemote64.dll') } | Select-Object -First 1
if (-not $vmDir) { throw 'Voicemeeter is not installed (VoicemeeterRemote64.dll not found).' }
$vmExe = Join-Path $vmDir 'voicemeeter_x64.exe'
$dll = Join-Path $vmDir 'VoicemeeterRemote64.dll'

Add-Type -TypeDefinition @"
using System; using System.Text; using System.Runtime.InteropServices;
public static class SitVmr {
  [DllImport(@"$dll")] public static extern int VBVMR_Login();
  [DllImport(@"$dll")] public static extern int VBVMR_Logout();
  [DllImport(@"$dll")] public static extern int VBVMR_IsParametersDirty();
  [DllImport(@"$dll")] public static extern int VBVMR_GetVoicemeeterType(out int type);
  [DllImport(@"$dll", CharSet = CharSet.Unicode)] public static extern int VBVMR_SetParametersW(string script);
  [DllImport(@"$dll")] public static extern int VBVMR_GetParameterStringW([MarshalAs(UnmanagedType.LPStr)] string name, [Out] byte[] value);
  [DllImport(@"$dll")] public static extern int VBVMR_Output_GetDeviceNumber();
  [DllImport(@"$dll")] public static extern int VBVMR_Output_GetDeviceDescW(int i, out int type, [MarshalAs(UnmanagedType.LPWStr)] StringBuilder name, [MarshalAs(UnmanagedType.LPWStr)] StringBuilder hwid);
  [DllImport(@"$dll")] public static extern int VBVMR_Input_GetDeviceNumber();
  [DllImport(@"$dll")] public static extern int VBVMR_Input_GetDeviceDescW(int i, out int type, [MarshalAs(UnmanagedType.LPWStr)] StringBuilder name, [MarshalAs(UnmanagedType.LPWStr)] StringBuilder hwid);

  public static string GetString(string name) {
    byte[] buf = new byte[1024];
    if (VBVMR_GetParameterStringW(name, buf) != 0) return null;
    return Encoding.Unicode.GetString(buf).TrimEnd('\0');
  }
}
"@

# WDM devices (type 3) exactly as Voicemeeter names them; it only accepts those names.
function VmDevices([bool]$outputs) {
  $count = if ($outputs) { [SitVmr]::VBVMR_Output_GetDeviceNumber() } else { [SitVmr]::VBVMR_Input_GetDeviceNumber() }
  for ($i = 0; $i -lt $count; $i++) {
    $t = 0; $n = New-Object Text.StringBuilder 512; $h = New-Object Text.StringBuilder 512
    if ($outputs) { [void][SitVmr]::VBVMR_Output_GetDeviceDescW($i, [ref]$t, $n, $h) }
    else { [void][SitVmr]::VBVMR_Input_GetDeviceDescW($i, [ref]$t, $n, $h) }
    if ($t -eq 3 -and $n.ToString() -notmatch 'Voicemeeter|Hands-Free') { $n.ToString() }
  }
}

function EngineReady {
  if (-not (Get-Process voicemeeter* -ErrorAction SilentlyContinue)) {
    Log 'Voicemeeter not running; starting it.'
    # Via explorer: the shell becomes its parent, so it is not in the scheduled
    # task's job object and survives the watcher ending (the job is killed whole).
    Start-Process explorer.exe -ArgumentList "`"$vmExe`""
  }
  # Login succeeds before the engine is up; poll until it reports its type.
  $type = 0
  for ($i = 0; $i -lt 30 -and $type -eq 0; $i++) {
    [void][SitVmr]::VBVMR_IsParametersDirty()
    [void][SitVmr]::VBVMR_GetVoicemeeterType([ref]$type)
    if ($type -eq 0) { Start-Sleep -Milliseconds 500 }
  }
  # Strip and bus numbers below are those of the standard edition.
  if ($type -ne 1) { throw "Needs the standard Voicemeeter (type 1); found type $type." }
}

# One pass. Changes only what differs; returns a one-line summary.
function Sync {
  EngineReady
  # Real outputs only: never Voicemeeter's own devices or a Bluetooth Hands-Free endpoint.
  $windowsOuts = @([SitAudio.Devices]::Active(0) | Where-Object { $_.Name -notlike 'Voicemeeter*' -and $_.Name -notlike '*Hands-Free*' })
  $vmOuts = @(VmDevices $true)
  $out = $null; $winOut = $null
  foreach ($p in $Headphones) {
    $winOut = $windowsOuts | Where-Object { $_.Name -like "*$p*" } | Select-Object -First 1
    if ($winOut) {
      $out = $vmOuts | Where-Object { $_ -like "*$p*" } | Select-Object -First 1
      if (-not $out) { return "waiting: Voicemeeter has not listed $p yet" }
      break
    }
  }
  if (-not $out) {
    $out = $vmOuts | Where-Object { $_ -like "*$Speakers*" } | Select-Object -First 1
    $winOut = $windowsOuts | Where-Object { $_.Name -like "*$Speakers*" } | Select-Object -First 1
  }
  if (-not $out) { throw "Output '$Speakers' not found. Voicemeeter sees: $($vmOuts -join '; ')" }
  # A Bluetooth headset's own mic would switch it to the narrowband Hands-Free
  # profile, so the recorded mic is the configured one, never the headset's.
  $mic = VmDevices $false | Where-Object { $_ -like "*$Microphone*" } | Select-Object -First 1
  if (-not $mic) { throw "Microphone '$Microphone' not found." }

  [void][SitVmr]::VBVMR_IsParametersDirty()
  $curOut = [SitVmr]::GetString('Bus[0].device.name')
  $curMic = [SitVmr]::GetString('Strip[0].device.name')
  if ($curOut -ne $out -or $curMic -ne $mic -or -not $script:routed) {
    $cmd = @(
      "Strip[0].device.wdm = `"$mic`";",
      'Strip[0].A1 = 0; Strip[0].B1 = 1; Strip[0].Mute = 0; Strip[0].Gain = 0;',
      'Strip[1].A1 = 0; Strip[1].B1 = 0;',
      'Strip[2].A1 = 1; Strip[2].B1 = 1; Strip[2].Mute = 0; Strip[2].Gain = 0;',
      "Bus[0].device.wdm = `"$out`";",
      'Bus[0].Mute = 0; Bus[1].Mute = 0;'
    ) -join ' '
    $r = [SitVmr]::VBVMR_SetParametersW($cmd)
    if ($r -ne 0) { throw "SetParameters returned $r" }
    $script:routed = $true
    Log "A1 -> $out | mic -> $mic"
  }

  # Default input (console + multimedia) is held on B1: Windows moves it to a newly
  # connected Bluetooth headset. The communications role is left alone, so a meeting
  # app whose mic is "Default communications device" never picks up the call mix.
  $rec = [SitAudio.Devices]::Active(1) | Where-Object { $_.Name -like "$RecordInput*" } | Select-Object -First 1
  if (-not $rec) { throw "Input '$RecordInput' not found." }
  foreach ($role in 0, 1) {
    $d = [SitAudio.Devices]::Default(1, $role)
    if (-not $d -or $d.Id -ne $rec.Id) {
      [SitAudio.Devices]::SetDefault($rec.Id, $role)
      Log "Default input (role $role): $($d.Name) -> $($rec.Name)"
    }
  }

  # Default output follows the same choice as A1, switched only when it changes.
  if ($winOut -and $winOut.Id -ne $script:lastWinOut) {
    foreach ($role in 0, 1, 2) {
      $d = [SitAudio.Devices]::Default(0, $role)
      if (-not $d -or $d.Id -ne $winOut.Id) {
        [SitAudio.Devices]::SetDefault($winOut.Id, $role)
        Log "Default output (role $role): $($d.Name) -> $($winOut.Name)"
      }
    }
    $script:lastWinOut = $winOut.Id
  }
  "A1=$out; mic=$mic; default input=$($rec.Name); default output=$($winOut.Name)"
}

# --- Meeting auto-recording ----------------------------------------------------
function Toast([string]$title, [string]$text) {
  try {
    [void][Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
    [void][Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
    $esc = { param($s) [Security.SecurityElement]::Escape($s) }
    $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
    $xml.LoadXml("<toast><visual><binding template='ToastGeneric'><text>$(& $esc $title)</text><text>$(& $esc $text)</text></binding></visual></toast>")
    $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
    [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show(
      [Windows.UI.Notifications.ToastNotification]::new($xml))
  } catch { Log "Notification failed: $($_.Exception.Message)" }
}

function Sit([string]$path, $body) {
  if ($null -eq $body) { return Invoke-RestMethod -Uri "$SitUrl$path" -TimeoutSec 15 }
  Invoke-RestMethod -Uri "$SitUrl$path" -Method Post -TimeoutSec 60 -ContentType 'application/json' `
    -Body ([Text.Encoding]::UTF8.GetBytes(($body | ConvertTo-Json -Compress)))
}

# For each process capturing audio now: its name and its parents' names.
function Capturers {
  $pids = @([SitAudio.Capture]::ActivePids())
  if (-not $pids) { return }
  $procs = @{}; Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, Name |
    ForEach-Object { $procs[[int]$_.ProcessId] = $_ }
  foreach ($id in $pids) {
    $names = @(); $seen = @{}
    while ($procs.ContainsKey($id) -and -not $seen[$id]) {
      $seen[$id] = $true; $p = $procs[$id]
      $names += [IO.Path]::GetFileNameWithoutExtension($p.Name)
      $id = [int]$p.ParentProcessId
    }
    , $names
  }
}

# Name of the meeting app capturing audio, or $null. $continuing names the app
# already being recorded: its window-title check (Meet) applies only at start.
function MeetingApp([string]$continuing) {
  $capturers = @(Capturers)
  foreach ($app in $MeetingApps) {
    $exes = @($capturers | ForEach-Object { $chain = $_; $app.match | Where-Object { $chain -contains $_ } } | Select-Object -Unique)
    if (-not $exes) { continue }
    if (-not $app.title -or $app.name -eq $continuing) { return $app.name }
    $pids = @(Get-Process -Name $exes -ErrorAction SilentlyContinue | ForEach-Object Id)
    if ($pids -and @([SitAudio.Windows]::Titles([int[]]$pids) | Where-Object { $t = $_; @($app.title | Where-Object { $t -like $_ }).Count }).Count) {
      return $app.name
    }
  }
  $null
}

function SaveOurs([string]$why) {
  $name = $script:rec.name
  $saved = Sit '/stop' @{ folder = "$AutoFolder/$name"; filename = $name }
  Log "Saved $($saved.path) ($why)."
  $script:rec = $null
  $script:pending = @{ path = $saved.path; since = Get-Date }
  Toast 'SIT saved the meeting' "$name - transcribing now."
}

# One pass of the recording state machine; returns nothing.
function AutoRecordPass {
  # A saved recording whose transcription could not start yet (another job ran).
  if ($script:pending) {
    try {
      [void](Sit '/transcribe' @{ path = $script:pending.path; language = $AutoLanguage; num_speakers = $null })
      Log "Transcribing $($script:pending.path)."; $script:pending = $null
    } catch {
      if (((Get-Date) - $script:pending.since).TotalMinutes -gt 30) {
        Log "Gave up starting the transcription of $($script:pending.path): $($_.Exception.Message)"; $script:pending = $null
      }
    }
  }
  $app = MeetingApp $(if ($script:rec) { $script:rec.app } else { '' })
  $status = Sit '/recording/status' $null

  if ($script:rec) {
    if (-not $status.recording) {
      # Ended outside the watcher: at SIT's time limit (still unsaved), or by the user.
      if ($status.available) { SaveOurs 'SIT stopped at its time limit' }
      else { Log 'Recording was stopped in SIT; leaving it to the user.'; $script:rec = $null }
      return
    }
    if ($app) { $script:rec.lastSeen = Get-Date; return }
    if (((Get-Date) - $script:rec.lastSeen).TotalSeconds -ge $AutoStopAfter) { SaveOurs "$($script:rec.app) released the microphone" }
    return
  }

  if (-not $app) { $script:skipped = $null; return }
  if ($status.recording) { return }                  # the user's own recording: not ours
  if ($status.available) {                           # an unsaved recording would be overwritten
    if ($script:skipped -ne $app) {
      Log "Not recording the $app meeting: SIT holds an unsaved recording."
      Toast 'SIT is not recording this meeting' 'Save or discard the previous recording in SIT first.'
      $script:skipped = $app
    }
    return
  }
  $name = '{0} {1:yyyy-MM-dd HH-mm}' -f $app, (Get-Date)
  [void](Sit '/start' @{ language = $AutoLanguage; live = $false; microphone = $AutoMic; output = ''; screen = $false })
  $script:rec = @{ app = $app; name = $name; lastSeen = Get-Date }
  Log "Recording the $app meeting as '$name'."
  Toast "SIT is recording your $app meeting" 'Let the other participants know they are being recorded.'
}

if ([SitVmr]::VBVMR_Login() -lt 0) { throw 'Voicemeeter Remote login failed.' }
$script:routed = $false
$script:lastWinOut = $null
try {
  if (-not $Watch) { Sync; return }
  $mutex = New-Object Threading.Mutex($false, 'Local\SitAudioWatch')
  if (-not $mutex.WaitOne(0)) { return }   # another watcher is running
  Log "Watcher started$(if ($AutoRecord) { ' (meeting auto-recording on)' })."
  $lastErr = $null; $lastAutoErr = $null
  $script:rec = $null; $script:pending = $null; $script:skipped = $null
  while ($true) {
    try { [void](Sync); $lastErr = $null }
    catch {
      $m = $_.Exception.Message
      if ($m -ne $lastErr) { Log "Error: $m"; $lastErr = $m }
    }
    if ($AutoRecord) {
      try { AutoRecordPass; $lastAutoErr = $null }
      catch {
        $m = $_.Exception.Message
        if ($m -ne $lastAutoErr) { Log "Auto-record error: $m"; $lastAutoErr = $m }
      }
    }
    Start-Sleep -Seconds $IntervalSeconds
  }
} finally { [void][SitVmr]::VBVMR_Logout() }
