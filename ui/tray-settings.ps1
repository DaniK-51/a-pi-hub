# tray-settings.ps1 - the WinForms settings dialog and the env-file helpers
# for the A-Pi-Hub Windows tray (ui/tray.ps1).
#
# Stack law: Windows PowerShell 5.1 + WinForms only (built into every Windows
# 10/11 - no Electron, no Tauri, no .NET SDK, no new runtime).
#
# Dot-sourced by ui/tray.ps1. The dialog only COLLECTS and VALIDATES intent
# (port, token rotation, autostart, tunnel) and returns it as a hashtable;
# the tray applies it. Nothing is written and nothing is reset without an
# explicit confirmation: rotation asks first, Cancel discards everything.
#
# The env file is the same one install.sh writes on POSIX - %USERPROFILE%\.config\a-pi-hub\env
# (KEY=value lines). Its Windows equivalent of mode 0600 is set on every write:
# inheritance removed, only the current user may read/write (values are credentials).

Set-StrictMode -Version 2.0

function Get-HubConfigDir {
  Join-Path $env:USERPROFILE ".config\a-pi-hub"
}

function Get-HubEnvPath {
  Join-Path (Get-HubConfigDir) "env"
}

# Read the env file into a hashtable (KEY=value lines; other lines ignored).
function Read-HubEnv {
  param([string]$Path = (Get-HubEnvPath))
  $kv = @{}
  if (Test-Path -LiteralPath $Path) {
    foreach ($line in Get-Content -LiteralPath $Path) {
      if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)=(.*)$') {
        $kv[$Matches[1]] = $Matches[2]
      }
    }
  }
  return $kv
}

# Write managed keys into the env file; every other line (comments, foreign
# keys) is preserved as-is. Re-protects the file afterwards.
function Write-HubEnv {
  param([string]$Path = (Get-HubEnvPath), [hashtable]$Values)
  $lines = New-Object System.Collections.Generic.List[string]
  $seen = @{}
  if (Test-Path -LiteralPath $Path) {
    foreach ($line in Get-Content -LiteralPath $Path) {
      $m = [regex]::Match($line, '^\s*([A-Za-z_][A-Za-z0-9_]*)=')
      if ($m.Success -and $Values.ContainsKey($m.Groups[1].Value)) {
        $k = $m.Groups[1].Value
        $lines.Add("$k=$($Values[$k])")
        $seen[$k] = $true
      } else {
        $lines.Add($line)
      }
    }
  }
  foreach ($k in ($Values.Keys | Sort-Object)) {
    if (-not $seen.ContainsKey($k)) { $lines.Add("$k=$($Values[$k])") }
  }
  $dir = Split-Path -Parent $Path
  if (-not (Test-Path -LiteralPath $dir)) {
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
  }
  Set-Content -LiteralPath $Path -Value $lines -Encoding Ascii
  Set-EnvFileAcl -Path $Path
}

# Run a native command WITHOUT PowerShell pipelines. A PS 5.1 quirk: native
# stderr through 2>&1 / 2>$null under $ErrorActionPreference='Stop' can
# silently kill the script mid-run, and async stream readers add engine
# teardown crashes. A plain .NET Process with synchronous reads is boring and
# reliable. Returns @{ ExitCode; Output } (stdout + stderr).
function Invoke-NativeCapture {
  param([string]$FilePath, [string[]]$Arguments = @())
  $result = @{ ExitCode = -1; Output = "" }
  try {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = (($Arguments | ForEach-Object { if ($_ -match '[\s"]') { '"' + $_ + '"' } else { $_ } }) -join " ")
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    $result.Output = $proc.StandardOutput.ReadToEnd()
    $errText = $proc.StandardError.ReadToEnd()
    if ($errText) { $result.Output = $result.Output + "`n" + $errText }
    $proc.WaitForExit()
    $result.ExitCode = $proc.ExitCode
  } catch {}
  return $result
}

function Invoke-NativeQuiet {
  param([string]$FilePath, [string[]]$Arguments = @())
  return (Invoke-NativeCapture -FilePath $FilePath -Arguments $Arguments).ExitCode
}

# 0600-equivalent ACL: no inherited rules, only the current user - read,
# write, delete. DELETE is part of the equivalence: on POSIX a 0600 file in a
# writable directory is deletable by its owner (the directory governs
# deletion); on Windows common tools delete via the file handle, so the file
# itself must carry DELETE or its owner cannot remove it (including the
# uninstaller's "delete settings" path).
function Set-EnvFileAcl {
  param([string]$Path)
  Invoke-NativeQuiet -FilePath "icacls.exe" -Arguments @($Path, "/inheritance:r") | Out-Null
  Invoke-NativeQuiet -FilePath "icacls.exe" -Arguments @($Path, "/grant:r", "$($env:USERNAME):(R,W,D)") | Out-Null
  Invoke-NativeQuiet -FilePath "icacls.exe" -Arguments @($Path, "/remove:g", "Authenticated Users", "BUILTIN\Users", "Everyone") | Out-Null
}

# 32 random bytes as hex (64 chars) - the same shape install.sh generates.
function New-HubToken {
  $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
  try {
    $bytes = New-Object byte[] 32
    $rng.GetBytes($bytes)
  } finally {
    $rng.Dispose()
  }
  return (-join ($bytes | ForEach-Object { $_.ToString("x2") }))
}

function Test-HubTokenFormat {
  param([string]$Token)
  return ($Token -match '^[0-9a-f]{32,}$')
}

function Test-HubPort {
  param($Value)
  $n = 0
  if (-not [int]::TryParse([string]$Value, [ref]$n)) { return $false }
  return ($n -ge 1 -and $n -le 65535)
}

function Test-Autostart {
  # Present iff the Startup shortcut launches this tray script.
  param([string]$TrayPath)
  $lnk = Get-AutostartPath
  if (-not (Test-Path -LiteralPath $lnk)) { return $false }
  try {
    $wsh = New-Object -ComObject WScript.Shell
    $s = $wsh.CreateShortcut($lnk)
    return (($s.TargetPath -like "*powershell*") -and ($s.Arguments -like "*$TrayPath*"))
  } catch {
    return $false
  }
}

function Get-AutostartPath {
  $startup = [Environment]::GetFolderPath("Startup")
  Join-Path $startup "A-Pi-Hub Tray.lnk"
}

# Autostart = a Startup shortcut to this very tray (the tray supervises the
# hub, so starting the tray at logon IS starting the hub; schtasks /create is
# an alternative for the same effect - see README "Windows").
function Set-Autostart {
  param([bool]$Enable, [string]$TrayPath)
  $lnkPath = Get-AutostartPath
  if ($Enable) {
    $wsh = New-Object -ComObject WScript.Shell
    $lnk = $wsh.CreateShortcut($lnkPath)
    $lnk.TargetPath = "powershell.exe"
    $lnk.Arguments = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$TrayPath`""
    $lnk.WorkingDirectory = Split-Path -Parent $TrayPath
    $lnk.Description = "A-Pi-Hub tray (supervises the hub)"
    $lnk.Save()
    return $true
  }
  if (Test-Path -LiteralPath $lnkPath) { Remove-Item -LiteralPath $lnkPath -Force }
  return $true
}

function Get-CloudflaredPath {
  $cmd = Get-Command cloudflared.exe -ErrorAction SilentlyContinue
  if (-not $cmd) { $cmd = Get-Command cloudflared -ErrorAction SilentlyContinue }
  if ($cmd) { return $cmd.Source }
  $local = Join-Path $env:USERPROFILE ".local\bin\cloudflared.exe"
  if (Test-Path -LiteralPath $local) { return $local }
  return $null
}

# Read-only picture of the pi/a-pi data world (the dialog shows it as status).
function Get-DataWorldStatus {
  $result = @()
  $piDir = Join-Path $env:USERPROFILE ".pi\agent"
  $aPiDir = Join-Path $env:USERPROFILE ".a-pi\agent"
  foreach ($entry in @(@("pi", $piDir), @("a-pi", $aPiDir))) {
    $name = $entry[0]
    $dir = $entry[1]
    if (-not (Test-Path -LiteralPath $dir)) {
      $result += "${name}: $dir (missing)"
      continue
    }
    $note = "present"
    $item = Get-Item -LiteralPath $dir -ErrorAction SilentlyContinue
    if ($item -and $item.LinkType) { $note = "link -> $($item.Target)" }
    $sessDir = Join-Path $dir "sessions"
    $count = 0
    if (Test-Path -LiteralPath $sessDir) {
      $count = @(Get-ChildItem -LiteralPath $sessDir -Filter *.jsonl -ErrorAction SilentlyContinue).Count
    }
    $result += "${name}: $dir ($note, $count session file(s))"
  }
  return $result
}

# ---------------------------------------------------------------------------
# The settings dialog. New-SettingsForm builds it (no side effects),
# Test-SettingsForm validates the field values, Get-SettingsResult returns the
# confirmed intent after OK ($null after Cancel).
# ---------------------------------------------------------------------------

function New-SettingsForm {
  param([hashtable]$Config)

  $ui = @{
    Form        = $null
    Port        = $null
    ApiBox      = $null
    SpokeBox    = $null
    ShowCheck   = $null
    AutoCheck   = $null
    TunnelCheck = $null
    Result      = $null
    ApiValue    = [string]$Config.ApiToken
    SpokeValue  = [string]$Config.SpokeToken
  }

  $form = New-Object System.Windows.Forms.Form
  $form.Text = "A-Pi-Hub Settings"
  $form.FormBorderStyle = "FixedDialog"
  $form.MaximizeBox = $false
  $form.MinimizeBox = $false
  $form.StartPosition = "CenterScreen"
  $form.ClientSize = New-Object System.Drawing.Size(420, 470)
  $ui.Form = $form

  # --- hub ---
  $gbHub = New-Object System.Windows.Forms.GroupBox
  $gbHub.Text = "Hub"
  $gbHub.Location = New-Object System.Drawing.Point(10, 10)
  $gbHub.Size = New-Object System.Drawing.Size(400, 60)
  $form.Controls.Add($gbHub)

  $lblPort = New-Object System.Windows.Forms.Label
  $lblPort.Text = "Port (127.0.0.1):"
  $lblPort.Location = New-Object System.Drawing.Point(10, 25)
  $lblPort.AutoSize = $true
  $gbHub.Controls.Add($lblPort)

  $nudPort = New-Object System.Windows.Forms.NumericUpDown
  $nudPort.Minimum = 1
  $nudPort.Maximum = 65535
  $nudPort.Value = [Math]::Min(65535, [Math]::Max(1, [int]$Config.Port))
  $nudPort.Location = New-Object System.Drawing.Point(120, 22)
  $nudPort.Width = 80
  $gbHub.Controls.Add($nudPort)
  $ui.Port = $nudPort

  $lblStatus = New-Object System.Windows.Forms.Label
  $lblStatus.Text = "Status: " + [string]$Config.StatusText
  $lblStatus.Location = New-Object System.Drawing.Point(215, 25)
  $lblStatus.AutoSize = $true
  $gbHub.Controls.Add($lblStatus)

  # --- tokens ---
  $gbTok = New-Object System.Windows.Forms.GroupBox
  $gbTok.Text = "Tokens  (~\.config\a-pi-hub\env, current user only)"
  $gbTok.Location = New-Object System.Drawing.Point(10, 78)
  $gbTok.Size = New-Object System.Drawing.Size(400, 150)
  $form.Controls.Add($gbTok)

  $lblApi = New-Object System.Windows.Forms.Label
  $lblApi.Text = "API token:"
  $lblApi.Location = New-Object System.Drawing.Point(10, 25)
  $lblApi.AutoSize = $true
  $gbTok.Controls.Add($lblApi)

  $tbApi = New-Object System.Windows.Forms.TextBox
  $tbApi.Location = New-Object System.Drawing.Point(10, 45)
  $tbApi.Width = 280
  $tbApi.ReadOnly = $true
  $tbApi.UseSystemPasswordChar = $true
  $tbApi.Text = $ui.ApiValue
  $gbTok.Controls.Add($tbApi)
  $ui.ApiBox = $tbApi

  $btnCopyApi = New-Object System.Windows.Forms.Button
  $btnCopyApi.Text = "Copy"
  $btnCopyApi.Location = New-Object System.Drawing.Point(300, 43)
  $btnCopyApi.Width = 85
  $gbTok.Controls.Add($btnCopyApi)

  $btnRotApi = New-Object System.Windows.Forms.Button
  $btnRotApi.Text = "Rotate..."
  $btnRotApi.Location = New-Object System.Drawing.Point(300, 70)
  $btnRotApi.Width = 85
  $gbTok.Controls.Add($btnRotApi)

  $lblSpoke = New-Object System.Windows.Forms.Label
  $lblSpoke.Text = "Spoke token:"
  $lblSpoke.Location = New-Object System.Drawing.Point(10, 78)
  $lblSpoke.AutoSize = $true
  $gbTok.Controls.Add($lblSpoke)

  $tbSpoke = New-Object System.Windows.Forms.TextBox
  $tbSpoke.Location = New-Object System.Drawing.Point(10, 98)
  $tbSpoke.Width = 280
  $tbSpoke.ReadOnly = $true
  $tbSpoke.UseSystemPasswordChar = $true
  $tbSpoke.Text = $ui.SpokeValue
  $gbTok.Controls.Add($tbSpoke)
  $ui.SpokeBox = $tbSpoke

  $btnCopySpoke = New-Object System.Windows.Forms.Button
  $btnCopySpoke.Text = "Copy"
  $btnCopySpoke.Location = New-Object System.Drawing.Point(300, 96)
  $btnCopySpoke.Width = 85
  $gbTok.Controls.Add($btnCopySpoke)

  $btnRotSpoke = New-Object System.Windows.Forms.Button
  $btnRotSpoke.Text = "Rotate..."
  $btnRotSpoke.Location = New-Object System.Drawing.Point(300, 123)
  $btnRotSpoke.Width = 85
  $gbTok.Controls.Add($btnRotSpoke)

  $chkShow = New-Object System.Windows.Forms.CheckBox
  $chkShow.Text = "Show tokens"
  $chkShow.Location = New-Object System.Drawing.Point(10, 125)
  $chkShow.AutoSize = $true
  $gbTok.Controls.Add($chkShow)
  $ui.ShowCheck = $chkShow

  # --- windows ---
  $gbWin = New-Object System.Windows.Forms.GroupBox
  $gbWin.Text = "Windows"
  $gbWin.Location = New-Object System.Drawing.Point(10, 236)
  $gbWin.Size = New-Object System.Drawing.Size(400, 82)
  $form.Controls.Add($gbWin)

  $chkAuto = New-Object System.Windows.Forms.CheckBox
  $chkAuto.Text = "Start the tray (and the hub) when I sign in"
  $chkAuto.Location = New-Object System.Drawing.Point(10, 22)
  $chkAuto.AutoSize = $true
  $chkAuto.Checked = [bool]$Config.Autostart
  $gbWin.Controls.Add($chkAuto)
  $ui.AutoCheck = $chkAuto

  $chkTunnel = New-Object System.Windows.Forms.CheckBox
  $chkTunnel.Text = "Tunnel (cloudflared on/off)"
  $chkTunnel.Location = New-Object System.Drawing.Point(10, 48)
  $chkTunnel.AutoSize = $true
  $chkTunnel.Checked = ([string]$Config.Tunnel -eq "on")
  $chkTunnel.Enabled = ($null -ne (Get-CloudflaredPath))
  if (-not $chkTunnel.Enabled) {
    $chkTunnel.Text = "Tunnel (cloudflared.exe not found - see TUNNEL.md)"
  }
  $gbWin.Controls.Add($chkTunnel)
  $ui.TunnelCheck = $chkTunnel

  # --- pi / a-pi data world (read-only status) ---
  $gbData = New-Object System.Windows.Forms.GroupBox
  $gbData.Text = "pi / a-pi data world"
  $gbData.Location = New-Object System.Drawing.Point(10, 326)
  $gbData.Size = New-Object System.Drawing.Size(400, 92)
  $form.Controls.Add($gbData)

  $tbData = New-Object System.Windows.Forms.TextBox
  $tbData.Location = New-Object System.Drawing.Point(10, 20)
  $tbData.Width = 380
  $tbData.Height = 62
  $tbData.Multiline = $true
  $tbData.ReadOnly = $true
  $tbData.ScrollBars = "Vertical"
  $tbData.Text = (@($Config.DataStatus) -join "`r`n")
  $gbData.Controls.Add($tbData)

  # --- OK / Cancel ---
  $btnOk = New-Object System.Windows.Forms.Button
  $btnOk.Text = "OK"
  $btnOk.Location = New-Object System.Drawing.Point(230, 430)
  $btnOk.Width = 85
  $form.Controls.Add($btnOk)

  $btnCancel = New-Object System.Windows.Forms.Button
  $btnCancel.Text = "Cancel"
  $btnCancel.Location = New-Object System.Drawing.Point(325, 430)
  $btnCancel.Width = 85
  $btnCancel.DialogResult = "Cancel"
  $form.Controls.Add($btnCancel)

  $form.AcceptButton = $btnOk
  $form.CancelButton = $btnCancel

  # --- handlers (intent only; the tray applies it) ---
  $chkShow.Add_CheckedChanged({
    $ui.ApiBox.UseSystemPasswordChar = (-not $ui.ShowCheck.Checked)
    $ui.SpokeBox.UseSystemPasswordChar = (-not $ui.ShowCheck.Checked)
  }.GetNewClosure())

  $btnCopyApi.Add_Click({
    Set-Clipboard -Value $ui.ApiValue
  }.GetNewClosure())

  $btnCopySpoke.Add_Click({
    Set-Clipboard -Value $ui.SpokeValue
  }.GetNewClosure())

  $btnRotApi.Add_Click({
    $answer = [System.Windows.Forms.MessageBox]::Show(
      "Rotate the API token?`r`n`r`nClients using the old token (console, scripts, MCP) will be rejected until they use the new one. Nothing is written until you press OK.",
      "Rotate API token", "YesNo", "Warning")
    if ($answer -ne "Yes") { return }
    $ui.ApiValue = New-HubToken
    $ui.ApiBox.Text = $ui.ApiValue
  }.GetNewClosure())

  $btnRotSpoke.Add_Click({
    $answer = [System.Windows.Forms.MessageBox]::Show(
      "Rotate the spoke token?`r`n`r`nManually launched spokes must use the new token. Nothing is written until you press OK.",
      "Rotate spoke token", "YesNo", "Warning")
    if ($answer -ne "Yes") { return }
    $ui.SpokeValue = New-HubToken
    $ui.SpokeBox.Text = $ui.SpokeValue
  }.GetNewClosure())

  $btnOk.Add_Click({
    $err = Test-SettingsForm -Ui $ui -Config $Config
    if ($err) {
      [System.Windows.Forms.MessageBox]::Show($err, "A-Pi-Hub Settings", "OK", "Warning") | Out-Null
      return
    }
    $ui.Result = @{
      ok        = $true
      port      = [int]$ui.Port.Value
      apiToken  = $ui.ApiValue
      spokeToken = $ui.SpokeValue
      rotateApi   = ($ui.ApiValue -ne [string]$Config.ApiToken)
      rotateSpoke = ($ui.SpokeValue -ne [string]$Config.SpokeToken)
      autostart = [bool]$ui.AutoCheck.Checked
      tunnel    = $ui.TunnelCheck.Checked
    }
    $ui.Form.DialogResult = "OK"
    $ui.Form.Close()
  }.GetNewClosure())

  return $ui
}

# Validation before OK is accepted. Returns $null when everything is fine,
# otherwise the (human) error to show.
function Test-SettingsForm {
  param($Ui, [hashtable]$Config)
  if (-not (Test-HubPort $Ui.Port.Value)) {
    return "Port must be an integer between 1 and 65535."
  }
  if (-not (Test-HubTokenFormat $Ui.ApiValue)) {
    return "The API token is malformed (expected hex) - use 'Rotate...' to generate a new one."
  }
  if (-not (Test-HubTokenFormat $Ui.SpokeValue)) {
    return "The spoke token is malformed (expected hex) - use 'Rotate...' to generate a new one."
  }
  return $null
}

# Show the dialog modally; returns the confirmed intent hashtable (ok=$true)
# or $null when the user cancelled (nothing to apply).
function Get-SettingsResult {
  param($Ui)
  if ($Ui.Form.ShowDialog() -eq "OK" -and $Ui.Result) {
    return $Ui.Result
  }
  return $null
}
