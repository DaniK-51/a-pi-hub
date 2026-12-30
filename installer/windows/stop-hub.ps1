# stop-hub.ps1 - stop the A-Pi-Hub tray and hub process tree.
#
# The normal stop is the tray's Quit (it kills its own tree). This script is
# the uninstaller's safety net (setup.iss [UninstallRun]): it kills leftover
# tray/hub processes BEFORE the installed files are removed. Kill scope is
# strict: only node/powershell processes whose command line references the
# install directory - nothing else on the machine is touched.

param(
  [string]$InstallDir = (Split-Path -Parent $MyInvocation.MyCommand.Path)
)

$pattern = "*" + $InstallDir + "*"
$procs = Get-CimInstance Win32_Process | Where-Object {
  $_.ProcessId -ne $PID -and
  $_.CommandLine -and $_.CommandLine -like $pattern -and
  ($_.Name -eq 'node.exe' -or $_.Name -eq 'powershell.exe' -or $_.Name -eq 'pwsh.exe')
}
foreach ($p in $procs) {
  $null = & taskkill.exe /PID $p.ProcessId /T /F 2>&1
  Write-Host "stopped: pid=$($p.ProcessId) $($p.Name)"
}
if (-not $procs) { Write-Host "nothing to stop" }
