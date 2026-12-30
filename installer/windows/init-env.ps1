# init-env.ps1 - create the A-Pi-Hub token file on Windows (idempotent).
#
# Same contract as install.sh on POSIX: %USERPROFILE%\.config\a-pi-hub\env
# with A_PI_HUB_API_TOKEN / A_PI_HUB_SPOKE_TOKEN (64 hex chars, never
# printed), protected with the 0600-equivalent ACL. Re-running keeps any
# existing tokens and only fills in what is missing or malformed.
#
# Used by the installer (setup.iss [Run]); safe to run by hand at any time.
# The helpers live in ui\tray-settings.ps1 (the same code the tray uses).

param(
  [string]$InstallDir = (Split-Path -Parent $MyInvocation.MyCommand.Path)
)

$ErrorActionPreference = "Stop"
. (Join-Path (Join-Path $InstallDir "ui") "tray-settings.ps1")

$envPath = Get-HubEnvPath
$kv = Read-HubEnv -Path $envPath
$writes = @{}
if (-not $kv.ContainsKey("A_PI_HUB_API_TOKEN") -or -not (Test-HubTokenFormat $kv["A_PI_HUB_API_TOKEN"])) {
  $writes["A_PI_HUB_API_TOKEN"] = New-HubToken
}
if (-not $kv.ContainsKey("A_PI_HUB_SPOKE_TOKEN") -or -not (Test-HubTokenFormat $kv["A_PI_HUB_SPOKE_TOKEN"])) {
  $writes["A_PI_HUB_SPOKE_TOKEN"] = New-HubToken
}
if ($writes.Count -gt 0) {
  Write-HubEnv -Path $envPath -Values $writes
  Write-Host "generated hub tokens -> $envPath (current user only, values never printed)"
} else {
  Set-EnvFileAcl -Path $envPath
  Write-Host "hub tokens already present -> $envPath (kept)"
}
