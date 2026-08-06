# Install-StartMenu.ps1
#
# Creates a "Claude Battery" shortcut in the Start Menu so you can launch the
# taskbar widget the normal way: press Start, type "Claude Battery", Enter.
#
# Close it any time from its tray icon (right-click -> Exit) or by right-clicking
# the bar itself. To reopen, launch it from Start again. Run this installer once.

$ErrorActionPreference = "Stop"

$script = Join-Path $PSScriptRoot "ClaudeCodexBatteryTaskbar.ps1"
if (-not (Test-Path -LiteralPath $script)) {
    Write-Host "Cannot find ClaudeCodexBatteryTaskbar.ps1 next to this installer." -ForegroundColor Red
    exit 1
}

$programs = [Environment]::GetFolderPath("Programs")
$lnkPath = Join-Path $programs "Claude Battery.lnk"
$ps = (Get-Command powershell.exe).Source

$wsh = New-Object -ComObject WScript.Shell
$sc = $wsh.CreateShortcut($lnkPath)
$sc.TargetPath = $ps
$sc.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`""
$sc.WorkingDirectory = $PSScriptRoot
$sc.WindowStyle = 7          # run minimized (no console window)
$sc.IconLocation = "$ps,0"
$sc.Description = "Claude usage battery on the taskbar"
$sc.Save()

Write-Host "Created Start Menu shortcut:" -ForegroundColor Green
Write-Host "  $lnkPath"
Write-Host ""
Write-Host "Launch it:  Start -> type 'Claude Battery' -> Enter"
Write-Host "Close it:   right-click the bar (or its tray icon) -> Exit"
Write-Host "Optional:   right-click the Start result -> Pin to Start / Pin to taskbar"
