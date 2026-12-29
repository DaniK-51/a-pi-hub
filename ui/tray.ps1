# tray.ps1 - the A-Pi-Hub Windows tray: a supervisor for the hub plus a
# settings window. PowerShell 5.1 + WinForms only (built into every Windows
# 10/11) - no Electron, no Tauri, no .NET SDK, no new runtime.
#
# The tray is the Windows replacement for the systemd user service:
#   - it starts the hub (node hub.mjs) as its child and KEEPS IT RUNNING
#     (restart on crash, with backoff);
#   - the icon shows the hub status (running / stopped / error);
#   - the menu: Open console, Restart hub, View logs, Settings..., Quit;
#   - Quit kills the whole process tree (hub + its agents), like `systemctl
#     --user stop` would - via taskkill /T /F (see kill-tree.mjs for the same
#     contract on the hub side).
#
# Settings (ui/tray-settings.ps1) edit %USERPROFILE%\.config\a-pi-hub\env -
# the same file install.sh writes on POSIX - with a 0600-equivalent ACL.
#
# Usage:
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File ui\tray.ps1
#   ... -SelfTest          run the automated self-test (no tray icon, exits)
#   ... -Port 9000         hub port (default: A_PI_HUB_PORT from the env file, 8788)
#   ... -QuitAfter 30      quit gracefully after N seconds (for automation)
#   ... -NodeExe <path>    node to use (default: node on PATH)
#   ... -HubMjs <path>     hub.mjs to run (default: next to this script's dir)

[CmdletBinding()]
param(
  [int]$Port = 0,
  [string]$NodeExe = "",
  [string]$HubMjs = "",
  [string]$EnvFile = "",
  [switch]$SelfTest,
  [int]$QuitAfter = 0
)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
. (Join-Path $PSScriptRoot "tray-settings.ps1")

# ---------------- configuration ----------------
$script:TrayPath = $MyInvocation.MyCommand.Path
if (-not $HubMjs) { $HubMjs = Join-Path (Split-Path -Parent $PSScriptRoot) "hub.mjs" }
if (-not $NodeExe) {
  $nodeCmd = Get-Command node -ErrorAction SilentlyContinue
  if ($nodeCmd) { $NodeExe = $nodeCmd.Source } else { $NodeExe = "node" }
}
if (-not $EnvFile) { $EnvFile = Get-HubEnvPath }
$script:HubMjs = $HubMjs
$script:NodeExe = $NodeExe
$script:EnvPath = $EnvFile
$script:LogsDir = Join-Path (Get-HubConfigDir) "logs"
$script:Port = $Port

function Resolve-Port {
  if ($script:Port -gt 0) { return }
  $kv = Read-HubEnv -Path $script:EnvPath
  $p = 0
  if ($kv.ContainsKey("A_PI_HUB_PORT") -and [int]::TryParse([string]$kv["A_PI_HUB_PORT"], [ref]$p)) {
    $script:Port = $p
  } elseif ($env:A_PI_HUB_PORT -and [int]::TryParse([string]$env:A_PI_HUB_PORT, [ref]$p)) {
    $script:Port = $p
  } else {
    $script:Port = 8788
  }
}
Resolve-Port

# ---------------- supervisor state ----------------
$script:hubProc = $null        # System.Diagnostics.Process we started
$script:hubStartedAt = $null
$script:adopted = $false       # a hub we did not start answers on the port
$script:failCount = 0
$script:restartAt = $null
$script:status = "stopped"     # running | stopped | error
$script:quitting = $false
$script:tunnelProc = $null
$script:notify = $null
$script:trayForm = $null
$script:icons = @{}
$script:startedAt = Get-Date
$script:SelfTestCode = 1

function Write-TrayLog {
  param([string]$Message)
  $line = "[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Message
  # Host stream: log lines must never pollute function return values.
  Write-Host $line
  try {
    if (-not (Test-Path -LiteralPath $script:LogsDir)) {
      New-Item -ItemType Directory -Path $script:LogsDir -Force | Out-Null
    }
    Add-Content -LiteralPath (Join-Path $script:LogsDir "tray.log") -Value $line
  } catch {}
}

# ---------------- node / hub ----------------
function Get-NodeVersion {
  # Returns [version] of the configured node, or $null when it is missing.
  $r = Invoke-NativeCapture -FilePath $script:NodeExe -Arguments @("--version")
  if ($r.ExitCode -eq 0 -and $r.Output -match 'v?(\d+)\.(\d+)\.(\d+)') {
    return [version]("{0}.{1}.{2}" -f [int]$Matches[1], [int]$Matches[2], [int]$Matches[3])
  }
  return $null
}

function Test-HubHealthy {
  try {
    $r = Invoke-WebRequest -UseBasicParsing -Uri ("http://127.0.0.1:{0}/health" -f $script:Port) -TimeoutSec 2
    return ($r.StatusCode -eq 200)
  } catch {
    return $false
  }
}

function Start-Hub {
  if ($script:hubProc -ne $null -and -not $script:hubProc.HasExited) { return $true }
  if (Test-HubHealthy) {
    # Something already serves the port (an external/older hub): adopt it,
    # never spawn a second hub onto the same port.
    if (-not $script:adopted) {
      $script:adopted = $true
      Write-TrayLog ("adopted an already-running hub on port {0} (not started by this tray)" -f $script:Port)
    }
    return $true
  }
  $script:adopted = $false
  $nodeVersion = Get-NodeVersion
  if ($null -eq $nodeVersion) {
    Write-TrayLog ("ERROR: node not found ({0}) - cannot start the hub" -f $script:NodeExe)
    return $false
  }
  if ($nodeVersion -lt [version]"22.19") {
    Write-TrayLog ("WARNING: node {0} is older than the required 22.19 (a-pi's floor) - hub-created sessions will fail" -f $nodeVersion)
  }
  if (-not (Test-Path -LiteralPath $script:HubMjs)) {
    Write-TrayLog ("ERROR: hub.mjs not found at {0}" -f $script:HubMjs)
    return $false
  }
  if (-not (Test-Path -LiteralPath $script:LogsDir)) {
    New-Item -ItemType Directory -Path $script:LogsDir -Force | Out-Null
  }
  # The env file is the hub's configuration (tokens, port, ...) - same
  # contract as the systemd unit's EnvironmentFile= on POSIX. It is injected
  # via the process environment for the duration of the spawn.
  $kv = Read-HubEnv -Path $script:EnvPath
  $kv["A_PI_HUB_PORT"] = [string]$script:Port
  if (-not $kv.ContainsKey("A_PI_HUB_HOST")) { $kv["A_PI_HUB_HOST"] = "127.0.0.1" }
  $saved = @{}
  foreach ($k in $kv.Keys) {
    $saved[$k] = [Environment]::GetEnvironmentVariable($k, "Process")
    [Environment]::SetEnvironmentVariable($k, [string]$kv[$k], "Process")
  }
  try {
    # Start-Process with file redirection: the OS writes the logs, no
    # PowerShell stream readers (PS 5.1 engine quirk, see Invoke-NativeCapture).
    $p = Start-Process -FilePath $script:NodeExe `
      -ArgumentList ('"{0}"' -f $script:HubMjs) `
      -WorkingDirectory (Split-Path -Parent $script:HubMjs) `
      -WindowStyle Hidden `
      -RedirectStandardOutput (Join-Path $script:LogsDir "hub.log") `
      -RedirectStandardError (Join-Path $script:LogsDir "hub-error.log") `
      -PassThru
  } catch {
    Write-TrayLog ("ERROR: could not start the hub: {0}" -f $_.Exception.Message)
    return $false
  } finally {
    foreach ($k in $saved.Keys) {
      [Environment]::SetEnvironmentVariable($k, $saved[$k], "Process")
    }
  }
  $script:hubProc = $p
  $script:hubStartedAt = Get-Date
  Write-TrayLog ("hub started: pid {0}, port {1}" -f $p.Id, $script:Port)
  return $true
}

# Kill the hub and everything it spawned - the Windows tree kill. The POSIX
# hub uses process groups for this; on Windows taskkill /T /F is the built-in
# equivalent (same contract as kill-tree.mjs in the hub).
function Stop-HubTree {
  param($Proc = $script:hubProc)
  if ($null -eq $Proc) { return }
  try {
    if (-not $Proc.HasExited) {
      Invoke-NativeQuiet -FilePath "taskkill.exe" -Arguments @("/PID", "$($Proc.Id)", "/T", "/F") | Out-Null
      [void]$Proc.WaitForExit(5000)
    }
    Write-TrayLog ("hub stopped: pid {0} (whole tree)" -f $Proc.Id)
  } catch {
    Write-TrayLog ("WARNING: stopping the hub tree: {0}" -f $_.Exception.Message)
  }
  if ($Proc -eq $script:hubProc) { $script:hubProc = $null }
}

function Restart-Hub {
  Write-TrayLog "restarting the hub (menu action / settings change)"
  Stop-HubTree
  $script:restartAt = $null
  $script:failCount = 0
  Start-Hub | Out-Null
}

# ---------------- tunnel (cloudflared) ----------------
function Start-Tunnel {
  if ($script:tunnelProc -ne $null -and -not $script:tunnelProc.HasExited) { return $true }
  $cf = Get-CloudflaredPath
  if (-not $cf) {
    Write-TrayLog "tunnel: cloudflared.exe not found (see TUNNEL.md)"
    return $false
  }
  try {
    $p = Start-Process -FilePath $cf -ArgumentList "tunnel run" `
      -WindowStyle Hidden `
      -RedirectStandardOutput (Join-Path $script:LogsDir "tunnel.log") `
      -RedirectStandardError (Join-Path $script:LogsDir "tunnel-error.log") `
      -PassThru
  } catch {
    Write-TrayLog ("tunnel: could not start cloudflared: {0}" -f $_.Exception.Message)
    return $false
  }
  $script:tunnelProc = $p
  Write-TrayLog ("tunnel started: cloudflared pid {0}" -f $p.Id)
  return $true
}

function Stop-Tunnel {
  $p = $script:tunnelProc
  if ($null -eq $p) { return }
  try {
    if (-not $p.HasExited) {
      Invoke-NativeQuiet -FilePath "taskkill.exe" -Arguments @("/PID", "$($p.Id)", "/T", "/F") | Out-Null
      [void]$p.WaitForExit(5000)
    }
    Write-TrayLog ("tunnel stopped: cloudflared pid {0}" -f $p.Id)
  } catch {}
  $script:tunnelProc = $null
}

# The remembered tunnel choice: A_PI_HUB_TUNNEL=on in the env file (the tray
# Settings toggle writes it) brings cloudflared up at tray start - the
# systemctl --user enable equivalent (documented in TUNNEL.md).
function Start-TunnelIfEnabled {
  $kv = Read-HubEnv -Path $script:EnvPath
  if ([string]$kv["A_PI_HUB_TUNNEL"] -ne "on") { return $false }
  if (-not (Get-CloudflaredPath)) {
    Write-TrayLog "tunnel: A_PI_HUB_TUNNEL=on but cloudflared.exe is not installed (see TUNNEL.md)"
    return $false
  }
  return (Start-Tunnel)
}

# ---------------- status & icons ----------------
function New-StatusIcon {
  param([System.Drawing.Color]$Color)
  # Built at runtime from a filled circle - no .ico files to ship/lose.
  $bmp = New-Object System.Drawing.Bitmap 16, 16
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  try {
    $g.SmoothingMode = "AntiAlias"
    $brush = New-Object System.Drawing.SolidBrush $Color
    try { $g.FillEllipse($brush, 1, 1, 13, 13) } finally { $brush.Dispose() }
    $hicon = $bmp.GetHicon()
    # Icon.FromHandle does not own the handle; three icons live for the whole
    # tray lifetime, so the handles are stable (no per-tick churn).
    return [System.Drawing.Icon]::FromHandle($hicon)
  } finally {
    $g.Dispose()
    $bmp.Dispose()
  }
}

function Initialize-Icons {
  $script:icons["running"] = New-StatusIcon -Color ([System.Drawing.Color]::FromArgb(46, 204, 64))
  $script:icons["error"] = New-StatusIcon -Color ([System.Drawing.Color]::FromArgb(255, 165, 0))
  $script:icons["stopped"] = New-StatusIcon -Color ([System.Drawing.Color]::FromArgb(200, 50, 50))
}

function Update-TrayIcon {
  if ($null -eq $script:notify) { return }
  $key = $script:status
  if (-not $script:icons.ContainsKey($key)) { $key = "stopped" }
  $script:notify.Icon = $script:icons[$key]
  $text = "A-Pi-Hub: {0} (port {1})" -f $script:status, $script:Port
  if ($text.Length -gt 63) { $text = $text.Substring(0, 63) }
  $script:notify.Text = $text
}

# One supervision tick: observe the hub, schedule/start restarts, set status.
function Update-Supervisor {
  if ($script:quitting) { return }
  $healthy = Test-HubHealthy
  if ($script:hubProc -ne $null -and -not $script:hubProc.HasExited) {
    if ($healthy) {
      $script:status = "running"
      if ($null -ne $script:hubStartedAt -and ((Get-Date) - $script:hubStartedAt).TotalSeconds -gt 60) {
        $script:failCount = 0
      }
    } else {
      $script:status = "error"
    }
  } elseif ($script:adopted) {
    if ($healthy) {
      $script:status = "running"
    } else {
      # The adopted hub is gone - take over supervision and start our own.
      Write-TrayLog "the adopted hub stopped answering - starting a supervised one"
      $script:adopted = $false
      Start-Hub | Out-Null
    }
  } else {
    # No process: it crashed (or never started). Restart with backoff - the
    # systemd Restart=on-failure equivalent.
    if ($null -eq $script:restartAt) {
      $script:failCount = [Math]::Min(6, $script:failCount + 1)
      $delay = [Math]::Min(30, [Math]::Pow(2, $script:failCount - 1))
      $script:restartAt = (Get-Date).AddSeconds($delay)
      Write-TrayLog ("hub is not running - restart #{0} in {1}s" -f $script:failCount, $delay)
      $script:status = "error"
    } elseif ((Get-Date) -ge $script:restartAt) {
      $script:restartAt = $null
      if (-not (Start-Hub)) { $script:status = "error" }
    }
    if ($script:restartAt -ne $null) { $script:status = "error" }
    if ($script:failCount -eq 0) { $script:status = "stopped" }
  }
  Update-TrayIcon
}

# ---------------- settings (apply the dialog's intent) ----------------
function Invoke-SettingsDialog {
  $kv = Read-HubEnv -Path $script:EnvPath
  $cfg = @{
    Port       = $script:Port
    ApiToken   = [string]$kv["A_PI_HUB_API_TOKEN"]
    SpokeToken = [string]$kv["A_PI_HUB_SPOKE_TOKEN"]
    Tunnel     = [string]$kv["A_PI_HUB_TUNNEL"]
    Autostart  = Test-Autostart -TrayPath $script:TrayPath
    StatusText = $script:status
    DataStatus = Get-DataWorldStatus
  }
  $ui = New-SettingsForm -Config $cfg
  $res = Get-SettingsResult -Ui $ui
  if ($null -eq $res) {
    Write-TrayLog "settings: cancelled - nothing applied, nothing reset"
    return
  }
  $writes = @{}
  $needRestart = $false
  if ([int]$res.port -ne [int]$script:Port) {
    $writes["A_PI_HUB_PORT"] = [string]$res.port
    $needRestart = $true
  }
  if ($res.rotateApi) {
    $writes["A_PI_HUB_API_TOKEN"] = [string]$res.apiToken
    $needRestart = $true
  }
  if ($res.rotateSpoke) {
    $writes["A_PI_HUB_SPOKE_TOKEN"] = [string]$res.spokeToken
    $needRestart = $true
  }
  $tunnelWas = ([string]$kv["A_PI_HUB_TUNNEL"] -eq "on")
  if ([bool]$res.tunnel -ne $tunnelWas) {
    $writes["A_PI_HUB_TUNNEL"] = $(if ([bool]$res.tunnel) { "on" } else { "off" })
  }
  if ($writes.Count -gt 0) {
    Write-HubEnv -Path $script:EnvPath -Values $writes
    Write-TrayLog ("settings: env file updated ({0})" -f (($writes.Keys | Sort-Object) -join ", "))
  }
  if ([bool]$res.autostart -ne [bool]$cfg.Autostart) {
    Set-Autostart -Enable ([bool]$res.autostart) -TrayPath $script:TrayPath | Out-Null
    Write-TrayLog ("settings: autostart {0}" -f $(if ($res.autostart) { "enabled" } else { "disabled" }))
  }
  if ([bool]$res.tunnel -ne $tunnelWas) {
    if ([bool]$res.tunnel) { Start-Tunnel | Out-Null } else { Stop-Tunnel }
  }
  if ($needRestart) {
    $script:Port = [int]$res.port
    Restart-Hub
    Write-TrayLog ("settings: hub restarted on port {0}" -f $script:Port)
  }
}

function Open-Console {
  Start-Process ("http://127.0.0.1:{0}/" -f $script:Port)
}

function Invoke-Quit {
  if ($script:quitting) { return }
  $script:quitting = $true
  Write-TrayLog "quit: stopping tunnel and the whole hub tree"
  Stop-Tunnel
  Stop-HubTree
  if ($null -ne $script:notify) { $script:notify.Visible = $false }
  if ($null -ne $script:trayForm) { $script:trayForm.Close() }
}

# ---------------- the tray itself ----------------
function Start-Tray {
  Initialize-Icons

  $menu = New-Object System.Windows.Forms.ContextMenuStrip
  $miOpen = New-Object System.Windows.Forms.ToolStripMenuItem("Open console")
  $miRestart = New-Object System.Windows.Forms.ToolStripMenuItem("Restart hub")
  $miLogs = New-Object System.Windows.Forms.ToolStripMenuItem("View logs")
  $miSettings = New-Object System.Windows.Forms.ToolStripMenuItem("Settings...")
  $miQuit = New-Object System.Windows.Forms.ToolStripMenuItem("Quit")
  $menu.Items.Add($miOpen) | Out-Null
  $menu.Items.Add($miRestart) | Out-Null
  $menu.Items.Add($miLogs) | Out-Null
  $menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
  $menu.Items.Add($miSettings) | Out-Null
  $menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
  $menu.Items.Add($miQuit) | Out-Null

  $script:notify = New-Object System.Windows.Forms.NotifyIcon
  $script:notify.ContextMenuStrip = $menu
  $script:notify.Visible = $true
  Update-TrayIcon

  $miOpen.Add_Click({ Open-Console }.GetNewClosure())
  $miRestart.Add_Click({ Restart-Hub }.GetNewClosure())
  $miLogs.Add_Click({
    if (-not (Test-Path -LiteralPath $logsDir)) {
      New-Item -ItemType Directory -Path $logsDir -Force | Out-Null
    }
    Start-Process explorer.exe $logsDir
  }.GetNewClosure())
  $miSettings.Add_Click({ Invoke-SettingsDialog }.GetNewClosure())
  $miQuit.Add_Click({ Invoke-Quit }.GetNewClosure())
  $script:notify.Add_DoubleClick({ Open-Console }.GetNewClosure())

  # The message loop runs on a hidden form: no window, but WinForms timers
  # and menu events keep working (the tray stays alive in the background).
  # NOTE: inside GetNewClosure() scriptblocks $script: scope refers to the
  # closure module, not this script - handlers capture LOCAL variables ($form,
  # $logsDir, $startAt) and call functions for everything else.
  $logsDir = $script:LogsDir
  $startAt = Get-Date
  $form = New-Object System.Windows.Forms.Form
  $form.ShowInTaskbar = $false
  $form.WindowState = "Minimized"
  $form.Text = "A-Pi-Hub Tray"
  $form.Add_Shown({ $form.Hide() }.GetNewClosure())
  $script:trayForm = $form

  $timer = New-Object System.Windows.Forms.Timer
  $timer.Interval = 2000
  $timer.Add_Tick({
    Update-Supervisor
    if ($QuitAfter -gt 0 -and ((Get-Date) - $startAt).TotalSeconds -ge $QuitAfter) {
      Invoke-Quit
    }
  }.GetNewClosure())
  $timer.Start()

  Start-Hub | Out-Null
  Start-TunnelIfEnabled | Out-Null
  Update-Supervisor
  Write-TrayLog ("tray up: port {0}, hub {1}" -f $script:Port, $script:HubMjs)
  [System.Windows.Forms.Application]::Run($form)
  $timer.Stop()
  $script:notify.Visible = $false
  $script:notify.Dispose()
  Write-TrayLog "tray exit"
}

# ---------------- self-test (no tray icon; proves the real logic) ----------------
function Assert-True {
  param([bool]$Cond, [string]$Name)
  if ($Cond) {
    Write-Output ("ok - " + $Name)
  } else {
    Write-Output ("fail - " + $Name)
    throw ("assertion failed: " + $Name)
  }
}

function Invoke-SelfTest {
  $ErrorActionPreference = "Stop"
  # The real env file is NEVER touched: the test gets its own temp file.
  $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("a-pi-hub-tray-test-" + [System.IO.Path]::GetRandomFileName())
  New-Item -ItemType Directory -Path $tmp -Force | Out-Null
  $script:EnvPath = Join-Path $tmp "env"
  $script:LogsDir = Join-Path $tmp "logs"
  try {
    Write-Output ("# tray self-test: port {0}, node {1}, hub {2}" -f $script:Port, $script:NodeExe, $script:HubMjs)

    # 1. env file helpers: write/read, unknown lines preserved, token format.
    Write-HubEnv -Path $script:EnvPath -Values @{ "A_PI_HUB_API_TOKEN" = (New-HubToken); "A_PI_HUB_SPOKE_TOKEN" = (New-HubToken) }
    Add-Content -LiteralPath $script:EnvPath -Value "# comment kept"
    $kv = Read-HubEnv -Path $script:EnvPath
    Assert-True ($kv.ContainsKey("A_PI_HUB_API_TOKEN") -and (Test-HubTokenFormat $kv["A_PI_HUB_API_TOKEN"])) "env file: API token written and well-formed (64 hex)"
    Assert-True ($kv.ContainsKey("A_PI_HUB_SPOKE_TOKEN") -and (Test-HubTokenFormat $kv["A_PI_HUB_SPOKE_TOKEN"])) "env file: spoke token written and well-formed (64 hex)"
    Write-HubEnv -Path $script:EnvPath -Values @{ "A_PI_HUB_PORT" = "8791" }
    $kv = Read-HubEnv -Path $script:EnvPath
    Assert-True ($kv["A_PI_HUB_PORT"] -eq "8791") "env file: selective update keeps the other keys"
    Assert-True (@(Get-Content -LiteralPath $script:EnvPath | Where-Object { $_ -eq "# comment kept" }).Count -eq 1) "env file: foreign lines preserved"

    # 2. the 0600-equivalent ACL really landed.
    $icaclsOut = (Invoke-NativeCapture -FilePath "icacls.exe" -Arguments @($script:EnvPath)).Output
    Write-Output ("# icacls: " + ($icaclsOut -replace "`r`n", " | "))
    Assert-True ($icaclsOut -match [regex]::Escape($env:USERNAME)) "env file ACL: current user present"
    Assert-True (($icaclsOut -notmatch "Everyone") -and ($icaclsOut -notmatch "BUILTIN\\Users")) "env file ACL: no group access (0600 equivalent)"
    # The 0600 equivalence includes DELETION by the owner (POSIX deletes via
    # the directory; Windows tools open the file with DELETE) - without it the
    # uninstaller's "delete settings" path would fail. Regression test:
    Write-HubEnv -Path (Join-Path $tmp "deleteme") -Values @{ "A_PI_HUB_API_TOKEN" = (New-HubToken) }
    Remove-Item -LiteralPath (Join-Path $tmp "deleteme") -Force
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $tmp "deleteme"))) "env file ACL: the owner can delete the protected file"

    # 3. field validation.
    Assert-True ((Test-HubPort 8788) -and (Test-HubPort 1) -and (Test-HubPort 65535)) "validation: valid ports accepted"
    Assert-True ((-not (Test-HubPort 0)) -and (-not (Test-HubPort 70000)) -and (-not (Test-HubPort "abc"))) "validation: invalid ports rejected"
    Assert-True ((-not (Test-HubTokenFormat "short")) -and (-not (Test-HubTokenFormat "zzzz"))) "validation: malformed tokens rejected"

    # 4. the settings form builds and its fields validate (no dialog shown).
    $cfg = @{
      Port = $script:Port; ApiToken = $kv["A_PI_HUB_API_TOKEN"]; SpokeToken = $kv["A_PI_HUB_SPOKE_TOKEN"]
      Tunnel = "off"; Autostart = $false; StatusText = "self-test"; DataStatus = Get-DataWorldStatus
    }
    $ui = New-SettingsForm -Config $cfg
    Assert-True ($null -ne $ui.Form) "settings dialog: form builds"
    Assert-True (([int]$ui.Port.Value -eq [int]$cfg.Port)) "settings dialog: port field carries the current value"
    Assert-True ((Test-SettingsForm -Ui $ui -Config $cfg) -eq $null) "settings dialog: current values pass validation"
    $ui.Port.Value = 1
    $ui.Port.Value = 65535
    Assert-True ((Test-SettingsForm -Ui $ui -Config $cfg) -eq $null) "settings dialog: boundary ports pass validation"
    $ui.Form.Dispose()

    # 5. icons build (GDI path).
    Initialize-Icons
    Assert-True (($script:icons.Count -eq 3) -and ($null -ne $script:icons["running"])) "status icons: running/error/stopped built"

    # 5b. tunnel toggle (TUNNEL.md: A_PI_HUB_TUNNEL=on brings cloudflared up
    # at tray start; off stops/does not start it). A stand-in cloudflared.exe
    # (a compiled sleeper - csc.exe ships with the .NET Framework) on a PATH
    # prefix exercises the real start/stop code.
    $csc = Join-Path $env:WINDIR "Microsoft.NET\Framework64\v4.0.30319\csc.exe"
    if (-not (Test-Path -LiteralPath $csc)) {
      $csc = Join-Path $env:WINDIR "Microsoft.NET\Framework\v4.0.30319\csc.exe"
    }
    if (Test-Path -LiteralPath $csc) {
      $fakeBin = Join-Path $tmp "fakebin"
      New-Item -ItemType Directory -Path $fakeBin -Force | Out-Null
      $csFile = Join-Path $fakeBin "sleeper.cs"
      Set-Content -LiteralPath $csFile -Value "using System.Threading; class T { static void Main() { Thread.Sleep(60000); } }"
      Invoke-NativeQuiet -FilePath $csc -Arguments @("/nologo", ("/out:" + (Join-Path $fakeBin "cloudflared.exe")), $csFile) | Out-Null
      Assert-True (Test-Path -LiteralPath (Join-Path $fakeBin "cloudflared.exe")) "tunnel: stand-in cloudflared.exe built"
      $oldPath = $env:PATH
      $env:PATH = $fakeBin + ";" + $oldPath
      try {
        Write-HubEnv -Path $script:EnvPath -Values @{ "A_PI_HUB_TUNNEL" = "off" }
        Assert-True (-not (Start-TunnelIfEnabled)) "tunnel: A_PI_HUB_TUNNEL=off does not start cloudflared"
        Write-HubEnv -Path $script:EnvPath -Values @{ "A_PI_HUB_TUNNEL" = "on" }
        Assert-True ([bool](Start-TunnelIfEnabled)) "tunnel: A_PI_HUB_TUNNEL=on starts cloudflared at tray start"
        Assert-True (($null -ne $script:tunnelProc) -and (-not $script:tunnelProc.HasExited)) "tunnel: cloudflared process is running"
        Stop-Tunnel
        Assert-True ($null -eq $script:tunnelProc) "tunnel: Stop-Tunnel stops cloudflared (the toggle-off path)"
        Write-HubEnv -Path $script:EnvPath -Values @{ "A_PI_HUB_TUNNEL" = "off" }
      } finally {
        $env:PATH = $oldPath
        if ($null -ne $script:tunnelProc) { Stop-Tunnel }
      }
    } else {
      Write-Output "ok - tunnel toggle: skipped (csc.exe not available for the stand-in)"
    }

    # 6. the supervisor: start -> running, crash -> auto-restart -> running.
    Assert-True (Start-Hub) "supervisor: hub starts"
    $firstPid = $script:hubProc.Id
    $healthy = $false
    for ($i = 0; $i -lt 50; $i++) {
      Start-Sleep -Milliseconds 200
      if (Test-HubHealthy) { $healthy = $true; break }
    }
    Assert-True $healthy "supervisor: /health answers (status running)"
    Update-Supervisor
    Assert-True ($script:status -eq "running") "supervisor: status is running"

    # simulated crash: kill the whole tree (like a hub crash), then let the
    # supervisor notice and bring it back.
    Invoke-NativeQuiet -FilePath "taskkill.exe" -Arguments @("/PID", "$firstPid", "/T", "/F") | Out-Null
    Start-Sleep -Seconds 3
    Update-Supervisor
    $back = $false
    for ($i = 0; $i -lt 60; $i++) {
      Start-Sleep -Milliseconds 250
      Update-Supervisor
      if ($script:hubProc -ne $null -and -not $script:hubProc.HasExited -and (Test-HubHealthy)) { $back = $true; break }
    }
    Assert-True $back "supervisor: restarted the hub after a crash"
    Assert-True ($script:hubProc.Id -ne $firstPid) "supervisor: restart produced a new process"
    Update-Supervisor
    Assert-True ($script:status -eq "running") "supervisor: status back to running"

    # 7. restart action (the menu path) swaps the process.
    Restart-Hub
    $healthy = $false
    for ($i = 0; $i -lt 50; $i++) {
      Start-Sleep -Milliseconds 200
      if (Test-HubHealthy) { $healthy = $true; break }
    }
    Assert-True $healthy "menu action: Restart hub leaves a healthy hub"

    # 8. quit path: the whole tree goes down.
    Invoke-Quit
    Start-Sleep -Seconds 1
    Assert-True ($script:hubProc -eq $null) "quit: hub process released"
    Assert-True (-not (Test-HubHealthy)) "quit: /health stops answering"

    Write-Output "ALL TRAY SELF-TESTS PASSED"
    $script:SelfTestCode = 0
  } catch {
    Write-Output ("fail - " + $_.Exception.Message)
    Write-Output "TRAY SELF-TEST FAILED"
    $script:SelfTestCode = 1
  } finally {
    try { Invoke-Quit } catch {}
    try { Remove-Item -LiteralPath $tmp -Recurse -Force } catch {}
  }
}

# ---------------- main ----------------
if ($SelfTest) {
  Invoke-SelfTest
  exit $script:SelfTestCode
}
Start-Tray
