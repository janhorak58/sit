# Installs the SIT meeting-audio watcher for Windows + WSL2 (see sit-audio.ps1).
# Per-user, no administrator rights. Run from Windows PowerShell, or from WSL:
#
#   powershell.exe -ExecutionPolicy Bypass -File "$(wslpath -w scripts/windows/install-sit-audio.ps1)" \
#     -Headphones 'WH-1000XM5,AirPods' -ConfigureTeams
#
# -Headphones    name parts of headphones to prefer, in order, when connected
#                (comma-separated)
# -Speakers      name part of the output used when no headphones are connected
#                (default: the current Windows default output)
# -Microphone    name part of the microphone to record (default: the current
#                Windows default input)
# -ConfigureTeams  also point new Teams at "Voicemeeter Input" / the microphone
#                (closes and restarts Teams; refused while a microphone is in use)
# -AutoRecord on|off  record Teams, Zoom and Google Meet calls in SIT by themselves
#                (off unless turned on; further settings under "autoRecord" in config.json)
# -Uninstall     stop the watcher and remove the task and its files
#
# Re-running keeps the values of a previous install that are not given again.
param(
  [string[]]$Headphones,
  [string]$Speakers,
  [string]$Microphone,
  [switch]$ConfigureTeams,
  [ValidateSet('on', 'off')][string]$AutoRecord,
  [switch]$Uninstall
)
$ErrorActionPreference = 'Stop'
$installDir = Join-Path $env:LOCALAPPDATA 'sit-audio'
$configPath = Join-Path $installDir 'config.json'
$taskName = 'SIT audio'

function Stop-Watcher {
  Get-CimInstance Win32_Process |
    Where-Object { $_.Name -eq 'powershell.exe' -and $_.ProcessId -ne $PID -and $_.CommandLine -like '*\sit-audio.ps1*-Watch*' } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

if ($Uninstall) {
  if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
    Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
  }
  Stop-Watcher
  if (Test-Path $installDir) { Remove-Item $installDir -Recurse -Force }
  'SIT audio watcher removed. Voicemeeter and your default devices are unchanged:'
  'pick the default input and output again in Settings > System > Sound if needed.'
  return
}

$vmDll = @('C:\Program Files (x86)\VB\Voicemeeter', 'C:\Program Files\VB\Voicemeeter') |
  ForEach-Object { Join-Path $_ 'VoicemeeterRemote64.dll' } | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $vmDll) {
  Write-Host 'Voicemeeter (the standard, free edition) is not installed. Install it, restart Windows, then run this again:'
  Write-Host '  winget install --id VB-Audio.Voicemeeter --exact'
  Write-Host 'If winget stalls on the download, take the installer from https://vb-audio.com/Voicemeeter/ instead.'
  exit 1
}

New-Item -ItemType Directory -Force -Path $installDir | Out-Null
Copy-Item (Join-Path $PSScriptRoot 'sit-audio.ps1') (Join-Path $installDir 'sit-audio.ps1') -Force
$watcher = Join-Path $installDir 'sit-audio.ps1'
$devices = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $watcher -ListDevices | ConvertFrom-Json

$old = if (Test-Path $configPath) { Get-Content $configPath -Raw -Encoding UTF8 | ConvertFrom-Json } else { $null }
$notVirtual = { $_.name -notlike 'Voicemeeter*' -and $_.name -notlike '*Hands-Free*' }

if (-not $PSBoundParameters.ContainsKey('Headphones')) { $Headphones = if ($old) { @($old.headphones) } else { @() } }
# powershell.exe -File passes 'A','B' as the single string "A,B": split it.
$Headphones = @($Headphones | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
if (-not $Speakers) {
  $Speakers = if ($old) { $old.speakers }
  elseif ($devices.defaultOutput -and $devices.defaultOutput -notlike 'Voicemeeter*' -and
          -not ($Headphones | Where-Object { $devices.defaultOutput -like "*$_*" })) { $devices.defaultOutput }
  else { ($devices.outputs | Where-Object $notVirtual | Where-Object { $n = $_.name; -not ($Headphones | Where-Object { $n -like "*$_*" }) } | Select-Object -First 1).name }
}
if (-not $Microphone) {
  $Microphone = if ($old) { $old.microphone }
  elseif ($devices.defaultInput -and $devices.defaultInput -notlike 'Voicemeeter*') { $devices.defaultInput }
  else { ($devices.inputs | Where-Object $notVirtual | Where-Object { $_.name -notlike 'Headset*' } | Select-Object -First 1).name }
}
if (-not $Speakers -or -not $Microphone) { throw 'Could not detect speakers and microphone; pass -Speakers and -Microphone.' }

# Auto-recording settings: kept from a previous install (with any edits made there),
# defaults otherwise; -AutoRecord only switches it on or off.
$autoCfg = if ($old -and $old.autoRecord) { $old.autoRecord } else {
  [pscustomobject]@{ enabled = $false; language = ''; folder = 'Meetings'; stopAfterSeconds = 30 }
}
if ($AutoRecord) { $autoCfg.enabled = ($AutoRecord -eq 'on') }

[pscustomobject]@{
  headphones  = @($Headphones)
  speakers    = $Speakers
  microphone  = $Microphone
  recordInput = 'Voicemeeter Out B1'
  autoRecord  = $autoCfg
} | ConvertTo-Json -Depth 6 | Set-Content $configPath -Encoding UTF8
"Configuration: $configPath"
"  headphones: $(if ($Headphones) { $Headphones -join ', ' } else { '(none)' })"
"  speakers:   $Speakers"
"  microphone: $Microphone"
"  meeting auto-recording: $(if ($autoCfg.enabled) { "on (folder '$($autoCfg.folder)')" } else { 'off' })"

# The watcher runs hidden at logon; conhost --headless avoids a console flash.
Stop-Watcher
$action = New-ScheduledTaskAction -Execute "$env:WINDIR\System32\conhost.exe" `
  -Argument "--headless `"$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe`" -NoProfile -ExecutionPolicy Bypass -File `"$watcher`" -Watch"
$user = "$env:USERDOMAIN\$env:USERNAME"
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
  -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName $taskName -Force `
  -Description 'SIT: keeps Voicemeeter routing for WSL recording (default input = Voicemeeter Out B1).' `
  -Action $action -Trigger (New-ScheduledTaskTrigger -AtLogOn -User $user) -Settings $settings `
  -Principal (New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited) | Out-Null
Start-ScheduledTask -TaskName $taskName
"Scheduled task '$taskName' registered and started; log: $(Join-Path $installDir 'watch.log')"

if ($ConfigureTeams) {
  # New Teams keeps call devices as Windows endpoint ids in cmd_settings.json, read at
  # start and rewritten at exit, so Teams must be closed while it is edited.
  $teamsDir = Join-Path $env:LOCALAPPDATA 'Packages\MSTeams_8wekyb3d8bbwe\LocalCache\Microsoft\MSTeams'
  $file = Join-Path $teamsDir 'cmd_settings.json'
  $speakerId = ($devices.outputs | Where-Object { $_.name -like 'Voicemeeter Input*' } | Select-Object -First 1).id
  $micId = ($devices.inputs | Where-Object { $_.name -like "*$Microphone*" } | Select-Object -First 1).id
  $consent = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone'
  $micBusy = Get-ChildItem $consent -Recurse -ErrorAction SilentlyContinue |
    Where-Object { $p = Get-ItemProperty $_.PSPath; $p.LastUsedTimeStart -gt 0 -and $p.LastUsedTimeStop -eq 0 }
  if (-not (Test-Path $file)) {
    'Teams: new Teams settings not found; in Teams pick Speaker "Voicemeeter Input" and your microphone by hand.'
  } elseif ($micBusy) {
    'Teams: not changed, a microphone is in use (a call?). Run again with -ConfigureTeams afterwards.'
  } elseif (-not $speakerId -or -not $micId) {
    'Teams: Voicemeeter Input or the microphone was not found; set them in Teams by hand.'
  } else {
    $wasRunning = [bool](Get-Process ms-teams -ErrorAction SilentlyContinue)
    Get-Process ms-teams -ErrorAction SilentlyContinue | Stop-Process -Force
    for ($i = 0; $i -lt 20 -and (Get-Process ms-teams -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 500 }
    Copy-Item $file "$file.before-sit-audio" -Force
    # Replace the ids textually: re-serializing would reformat the rest of the file.
    $text = [IO.File]::ReadAllText($file)
    $new = [regex]::Replace($text, '("Speaker"\s*:\s*")[^"]*(")', "`${1}$speakerId`${2}")
    $new = [regex]::Replace($new, '("Microphone"\s*:\s*")[^"]*(")', "`${1}$micId`${2}")
    if ($new -eq $text -and $text -notmatch [regex]::Escape($speakerId)) {
      'Teams: no saved device choice yet; in Teams pick Speaker "Voicemeeter Input" and your microphone once by hand.'
    } else {
      [IO.File]::WriteAllText($file, $new, (New-Object Text.UTF8Encoding($false)))
      "Teams: speaker 'Voicemeeter Input', microphone '$Microphone' (backup: cmd_settings.json.before-sit-audio)"
    }
    if ($wasRunning) { Start-Process explorer.exe 'shell:AppsFolder\MSTeams_8wekyb3d8bbwe!MSTeams' }
  }
} else {
  'Meeting app: set its speaker to "Voicemeeter Input" and its microphone to your microphone (not "Default").'
}
'Voicemeeter: enable Menu > "System Tray (Run as Icon)" once, so it runs without a window.'
