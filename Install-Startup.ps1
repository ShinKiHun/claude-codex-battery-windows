$ErrorActionPreference = "Stop"

$scriptPath = Join-Path $PSScriptRoot "ClaudeCodexBattery.ps1"
if (-not (Test-Path -LiteralPath $scriptPath)) {
    throw "ClaudeCodexBattery.ps1 was not found next to this installer."
}

$startup = [Environment]::GetFolderPath("Startup")
$shortcutPath = Join-Path $startup "ClaudeCodexBattery.lnk"
$powershell = Join-Path $env:WINDIR "System32\WindowsPowerShell\v1.0\powershell.exe"

$shell = New-Object -ComObject WScript.Shell
$shortcut = $shell.CreateShortcut($shortcutPath)
$shortcut.TargetPath = $powershell
$shortcut.Arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $scriptPath + '"'
$shortcut.WorkingDirectory = $PSScriptRoot
$shortcut.IconLocation = $powershell
$shortcut.Description = "Claude/Codex Usage Battery"
$shortcut.Save()

Write-Host "Installed startup shortcut:"
Write-Host $shortcutPath
