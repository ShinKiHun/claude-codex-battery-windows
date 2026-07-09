# Save-ClaudeAccount.ps1
#
# Captures the Claude account that is CURRENTLY logged in to Claude Code so the
# battery HUD can keep showing its usage even after you switch the CLI to another
# account. Run this once per extra account:
#
#   1. In Claude Code:  /login  -> pick the account you also want on the HUD
#   2. Run:             powershell -ExecutionPolicy Bypass -File .\Save-ClaudeAccount.ps1
#   3. Switch Claude Code back to your main account with /login
#
# It only reads ~/.claude/.credentials.json (the token Claude Code already stored
# for you) and writes a copy under %LOCALAPPDATA%\ClaudeCodexBattery\accounts.
# No passwords, cookies, or manual token copying are involved.

$ErrorActionPreference = "Stop"

function Get-Prop { param([object]$Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p) { return $null }
    return $p.Value
}

$credPath = Join-Path $HOME ".claude\.credentials.json"
if (-not (Test-Path -LiteralPath $credPath)) {
    Write-Host "No Claude credentials found at $credPath. Log in with 'claude' first." -ForegroundColor Red
    exit 1
}

$cred = (Get-Content -LiteralPath $credPath -Raw | ConvertFrom-Json).claudeAiOauth
if ($null -eq $cred -or -not $cred.accessToken) {
    Write-Host "Credentials file has no access token. Log in with 'claude' first." -ForegroundColor Red
    exit 1
}

if (-not $cred.refreshToken) {
    Write-Host "This login has no refresh token, so it cannot be kept alive in the background." -ForegroundColor Red
    Write-Host "Re-run 'claude /login' for this account and try again." -ForegroundColor Red
    exit 1
}

# Resolve the account email so the HUD can label and de-duplicate it.
try {
    [Net.ServicePointManager]::SecurityProtocol = `
        [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {}

$email = $null
try {
    $profile = Invoke-RestMethod -Method Get -Uri "https://api.anthropic.com/api/oauth/profile" `
        -Headers @{
            "Authorization"  = "Bearer $($cred.accessToken)"
            "anthropic-beta" = "oauth-2025-04-20"
            "User-Agent"     = "claude-codex-battery-windows"
        } -TimeoutSec 12 -ErrorAction Stop
    $email = [string](Get-Prop (Get-Prop $profile "account") "email")
} catch {
    Write-Host "Could not reach the profile API (token may be expired). Log in again and retry." -ForegroundColor Red
    exit 1
}

if (-not $email) {
    Write-Host "Could not determine the account email. Aborting." -ForegroundColor Red
    exit 1
}

$dir = Join-Path $env:LOCALAPPDATA "ClaudeCodexBattery\accounts"
if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

$safe = ($email -replace '[^a-zA-Z0-9._-]', '_')
$file = Join-Path $dir ($safe + ".json")

$account = [pscustomobject]@{
    email            = $email
    accessToken      = [string]$cred.accessToken
    refreshToken     = [string]$cred.refreshToken
    expiresAt        = $cred.expiresAt
    subscriptionType = [string]$cred.subscriptionType
    savedAt          = [int64][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
}

($account | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath $file -Encoding UTF8

Write-Host "Saved account '$email'" -ForegroundColor Green
Write-Host "  -> $file"
Write-Host ""
Write-Host "The HUD will now show this account too. You can switch Claude Code back"
Write-Host "to your main account with '/login'; this saved account stays live via its"
Write-Host "refresh token."
