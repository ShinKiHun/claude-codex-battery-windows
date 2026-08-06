param(
    [switch]$Once,
    [switch]$NoFloatingBar,
    # Plan usage windows are 5-hour / weekly, so they move slowly; a longer refresh
    # is plenty and keeps well clear of the usage endpoint's rate limit (which
    # matters more with several accounts polled each cycle).
    [int]$RefreshSeconds = 180,
    # Which side of the taskbar the bar sits on. Auto follows the taskbar's icon
    # alignment: left-aligned taskbar -> bar on the right (empty side); center-
    # aligned taskbar -> bar on the left (the right is crowded by the tray/clock).
    [ValidateSet('Auto', 'Left', 'Right')][string]$Side = 'Auto',
    [int]$LeftMargin = 160,     # gap from the left edge (sits after the Widgets button, left of search) when placed left
    [int]$RightMargin = 300,    # gap from the right edge (clears the tray + clock) when placed right
    [string]$PreviewPath,
    [switch]$PreviewDemo,
    [switch]$ShowTokenUsage
)

$ErrorActionPreference = "SilentlyContinue"

function Get-UnixNow {
    return [int64][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
}

function ConvertTo-UnixTime {
    param([object]$Value)
    if ($null -eq $Value) { return $null }

    if ($Value -is [int] -or $Value -is [long] -or $Value -is [double]) {
        return [int64]$Value
    }

    try {
        return [int64][DateTimeOffset]::Parse([string]$Value).ToUnixTimeSeconds()
    } catch {
        return $null
    }
}

function Get-Prop {
    param(
        [object]$Object,
        [string]$Name
    )

    if ($null -eq $Object) { return $null }

    $prop = $Object.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $null }
    return $prop.Value
}

function Get-FirstNumber {
    param(
        [object]$Object,
        [string[]]$Names
    )

    foreach ($name in $Names) {
        $value = Get-Prop $Object $name
        if ($null -ne $value) {
            try { return [double]$value } catch {}
        }
    }

    return $null
}

function Get-CodexExePath {
    $localRoot = Join-Path $env:LOCALAPPDATA "OpenAI\Codex\bin"
    if (Test-Path -LiteralPath $localRoot) {
        $candidate = Get-ChildItem -LiteralPath $localRoot -Recurse -File -Filter "codex.exe" -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTimeUtc -Descending |
            Select-Object -First 1
        if ($candidate) { return $candidate.FullName }
    }

    $command = Get-Command "codex.exe" -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }

    $command = Get-Command "codex" -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }

    return $null
}

function Get-NodeExePath {
    $command = Get-Command "node.exe" -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }

    $codexExe = Get-CodexExePath
    if ($codexExe) {
        $resourcesDir = Split-Path -Parent $codexExe
        if ((Split-Path -Leaf $resourcesDir) -ne "resources") {
            $resourcesDir = Split-Path -Parent $resourcesDir
        }
        $bundledNode = Join-Path $resourcesDir "cua_node\bin\node.exe"
        if (Test-Path -LiteralPath $bundledNode) { return $bundledNode }
    }

    $codexCommand = Get-Command "codex.exe" -ErrorAction SilentlyContinue
    if ($codexCommand) {
        $resourcesDir = Split-Path -Parent $codexCommand.Source
        $bundledNode = Join-Path $resourcesDir "cua_node\bin\node.exe"
        if (Test-Path -LiteralPath $bundledNode) { return $bundledNode }
    }

    $windowsAppsNode = Get-ChildItem -LiteralPath "C:\Program Files\WindowsApps" -Directory -Filter "OpenAI.Codex_*" -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTimeUtc -Descending |
        ForEach-Object {
            $candidate = Join-Path $_.FullName "app\resources\cua_node\bin\node.exe"
            if (Test-Path -LiteralPath $candidate) { $candidate }
        } |
        Select-Object -First 1

    if ($windowsAppsNode) { return $windowsAppsNode }
    return $null
}

function Invoke-CodexAppServerRequest {
    param(
        [string]$Method,
        [object]$Params = $null,
        [int]$TimeoutMs = 6500
    )

    $nodeExe = Get-NodeExePath
    $helper = Join-Path $PSScriptRoot "Query-CodexRateLimits.js"
    if (-not $nodeExe -or -not (Test-Path -LiteralPath $nodeExe) -or -not (Test-Path -LiteralPath $helper)) {
        return $null
    }

    try {
        $lines = & $nodeExe $helper 2>$null
        foreach ($line in @($lines)) {
            try {
                $message = $line | ConvertFrom-Json
                if ($message.ok -and $message.result) {
                    return $message.result
                }
            } catch {}
        }
        return $null
    } catch {
        return $null
    }
}

function Read-FileLinesShared {
    param([string]$Path)

    $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
    $stream = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
    try {
        $reader = [System.IO.StreamReader]::new($stream)
        try {
            $text = $reader.ReadToEnd()
        } finally {
            $reader.Dispose()
        }
    } finally {
        $stream.Dispose()
    }

    return $text -split "\r?\n"
}

function New-WindowState {
    param(
        [object]$Window,
        [string]$Label,
        [switch]$IsoReset
    )

    if ($null -eq $Window) { return $null }

    $used = Get-FirstNumber $Window @("utilization", "percent", "used_percent", "usedPercent")
    if ($null -eq $used) { $used = 0 }

    $resetRaw = Get-Prop $Window "resets_at"
    if ($null -eq $resetRaw) { $resetRaw = Get-Prop $Window "resetsAt" }
    $resetAt = ConvertTo-UnixTime $resetRaw
    $now = Get-UnixNow
    $stale = $false
    if ($null -ne $resetAt -and $resetAt -lt $now) {
        $stale = $true
        $used = 0
    }

    $remain = [Math]::Max(0, [Math]::Min(100, 100 - $used))

    return [pscustomobject]@{
        Label = $Label
        Used = [double]$used
        Remain = [double]$remain
        ResetsAt = $resetAt
        Stale = $stale
    }
}

function Format-Duration {
    param([nullable[int64]]$Seconds)

    if ($null -eq $Seconds) { return "" }
    if ($Seconds -le 0) { return "0m" }

    $days = [Math]::Floor($Seconds / 86400)
    $hours = [Math]::Floor(($Seconds % 86400) / 3600)
    $mins = [Math]::Floor(($Seconds % 3600) / 60)

    if ($days -gt 0) { return "{0}d {1}h" -f $days, $hours }
    if ($hours -gt 0) { return "{0}h {1}m" -f $hours, $mins }
    return "{0}m" -f $mins
}

$script:ClaudeUsageUrl   = "https://api.anthropic.com/api/oauth/usage"
$script:ClaudeProfileUrl = "https://api.anthropic.com/api/oauth/profile"
$script:ClaudeTokenUrl   = "https://platform.claude.com/v1/oauth/token"
# Public OAuth client id for "Claude Code" (from the CLI binary / profile app uuid).
$script:ClaudeClientId   = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
$script:ClaudeBeta       = "oauth-2025-04-20"

function Get-ClaudeDataDir {
    $dir = Join-Path $env:LOCALAPPDATA "ClaudeCodexBattery"
    if (-not (Test-Path -LiteralPath $dir)) {
        try { New-Item -ItemType Directory -Path $dir -Force | Out-Null } catch {}
    }
    return $dir
}

function Get-ClaudeAccountsDir {
    $dir = Join-Path (Get-ClaudeDataDir) "accounts"
    if (-not (Test-Path -LiteralPath $dir)) {
        try { New-Item -ItemType Directory -Path $dir -Force | Out-Null } catch {}
    }
    return $dir
}

function Enable-Tls12 {
    try {
        [Net.ServicePointManager]::SecurityProtocol = `
            [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    } catch {}
}

# Short display label from an email: the local-part, capped so the HUD stays sane.
function Get-EmailLabel {
    param([string]$Email)
    if (-not $Email) { return "claude" }
    $local = ($Email -split "@")[0]
    if (-not $local) { $local = $Email }
    if ($local.Length -gt 12) { $local = $local.Substring(0, 12) }
    return $local
}

# GET an OAuth-authenticated Claude endpoint (usage or profile). Null on error.
function Invoke-ClaudeApiGet {
    param([string]$Token, [string]$Url)
    Enable-Tls12
    $script:LastApiWas429 = $false
    try {
        return Invoke-RestMethod -Method Get -Uri $Url `
            -Headers @{
                "Authorization"  = "Bearer $Token"
                "anthropic-beta" = $script:ClaudeBeta
                "User-Agent"     = "claude-codex-battery-windows"
            } -TimeoutSec 12 -ErrorAction Stop
    } catch {
        $resp = $_.Exception.Response
        if ($resp -and ($resp.StatusCode.value__ -eq 429)) { $script:LastApiWas429 = $true }
        return $null
    }
}

# Per-account cooldown: after a 429 we stop calling that account for a while and
# show its cached value instead. This keeps the widget from hammering a
# rate-limited account (which only prolongs the limit) and spares the others.
$script:AccountCooldownUntil = @{}
function Test-AccountCooling {
    param([string]$Email)
    if (-not $Email) { return $false }
    $until = $script:AccountCooldownUntil[$Email]
    return ($until -and (Get-UnixNow) -lt $until)
}
function Set-AccountCooldown {
    param([string]$Email, [int]$Seconds = 600)
    if ($Email) { $script:AccountCooldownUntil[$Email] = (Get-UnixNow) + $Seconds }
}

function Get-ClaudeProfileEmail {
    param([string]$Token)
    $p = Invoke-ClaudeApiGet $Token $script:ClaudeProfileUrl
    if ($null -eq $p) { return $null }
    return [string](Get-Prop (Get-Prop $p "account") "email")
}

# Exchanges a refresh token for a fresh access token. Only ever used for SNAPSHOT
# accounts (never the live CLI account), so the refresh-token rotation here cannot
# disturb Claude Code's own login. Returns @{AccessToken;RefreshToken;ExpiresAt} or $null.
function Invoke-ClaudeRefresh {
    param([string]$RefreshToken)
    if (-not $RefreshToken) { return $null }
    Enable-Tls12

    $r = $null
    # Most Anthropic OAuth token endpoints accept JSON; fall back to the
    # OAuth-standard form encoding if the server rejects the JSON body.
    $jsonBody = @{
        grant_type    = "refresh_token"
        refresh_token = $RefreshToken
        client_id     = $script:ClaudeClientId
    } | ConvertTo-Json -Compress
    try {
        $r = Invoke-RestMethod -Method Post -Uri $script:ClaudeTokenUrl `
            -Headers @{ "Content-Type" = "application/json"; "User-Agent" = "claude-codex-battery-windows" } `
            -Body $jsonBody -TimeoutSec 12 -ErrorAction Stop
    } catch {
        try {
            $formBody = "grant_type=refresh_token&refresh_token=$([uri]::EscapeDataString($RefreshToken))&client_id=$([uri]::EscapeDataString($script:ClaudeClientId))"
            $r = Invoke-RestMethod -Method Post -Uri $script:ClaudeTokenUrl `
                -Headers @{ "Content-Type" = "application/x-www-form-urlencoded"; "User-Agent" = "claude-codex-battery-windows" } `
                -Body $formBody -TimeoutSec 12 -ErrorAction Stop
        } catch { return $null }
    }
    if ($null -eq $r) { return $null }
    $access  = Get-Prop $r "access_token";  if (-not $access)  { $access  = Get-Prop $r "accessToken" }
    $refresh = Get-Prop $r "refresh_token"; if (-not $refresh) { $refresh = Get-Prop $r "refreshToken" }
    $expIn   = Get-FirstNumber $r @("expires_in", "expiresIn")
    if (-not $access) { return $null }
    if (-not $refresh) { $refresh = $RefreshToken }
    $expMs = if ($expIn) { [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + ([int64]$expIn * 1000) } else { 0 }
    return [pscustomobject]@{ AccessToken = [string]$access; RefreshToken = [string]$refresh; ExpiresAt = [int64]$expMs }
}

function Save-ClaudeCache {
    param([string]$Path, [string]$Email, [object]$Data, [int64]$At, [string]$Token = $null)
    try {
        ([pscustomobject]@{ fetchedAt = $At; email = $Email; token = $Token; data = $Data } | ConvertTo-Json -Depth 12 -Compress) |
            Set-Content -LiteralPath $Path -Encoding UTF8
    } catch {}
}

function Read-ClaudeCache {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json) } catch { return $null }
}

function Get-LiveClaudeCachePath { return (Join-Path (Get-ClaudeDataDir) "claude-live.json") }

function Get-AccountCachePath {
    param([string]$Email)
    $safe = ($Email -replace '[^a-zA-Z0-9._-]', '_')
    if (-not $safe) { $safe = "account" }
    return (Join-Path (Get-ClaudeDataDir) ("cache-" + $safe + ".json"))
}

# Converts a /api/oauth/usage payload (live or cached) into a provider with one
# battery per limit window. $Account becomes the group label shown on the HUD.
function ConvertFrom-ClaudeUsageJson {
    param([object]$Json, [string]$Account, [int64]$MeasuredAt, [bool]$Stale)

    $limits = @()
    $five = New-WindowState (Get-Prop $Json "five_hour") "C5"
    $week = New-WindowState (Get-Prop $Json "seven_day") "CW"
    if ($five) { $five.Stale = $five.Stale -or $Stale; $limits += $five }
    if ($week) { $week.Stale = $week.Stale -or $Stale; $limits += $week }

    $rawLimits = Get-Prop $Json "limits"
    if ($rawLimits) {
        foreach ($limit in $rawLimits) {
            $group = Get-Prop $limit "group"
            $scope = Get-Prop $limit "scope"
            $model = Get-Prop $scope "model"
            $display = Get-Prop $model "display_name"

            if ($group -eq "weekly" -and $display) {
                $used = Get-FirstNumber $limit @("percent", "utilization", "used_percent")
                if ($null -eq $used) { $used = 0 }
                $resetAt = ConvertTo-UnixTime (Get-Prop $limit "resets_at")
                $limits += [pscustomobject]@{
                    Label = "CF"
                    Used = [double]$used
                    Remain = [double]([Math]::Max(0, [Math]::Min(100, 100 - $used)))
                    ResetsAt = $resetAt
                    Stale = $Stale
                    Model = [string]$display
                }
                break
            }
        }
    }

    if ($limits.Count -eq 0) { return $null }

    return [pscustomobject]@{
        Provider = "Claude"
        Group = $Account
        Account = $Account
        Path = $script:ClaudeUsageUrl
        MeasuredAt = $MeasuredAt
        Stale = $Stale
        Limits = $limits
    }
}

# Reads the OAuth token Claude Code stored for the currently-logged-in account.
# Read-only: we never write this file, so we can't invalidate the CLI login.
function Get-LiveClaudeCredentials {
    $path = Join-Path $HOME ".claude\.credentials.json"
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try {
        $cred = (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).claudeAiOauth
        if ($null -eq $cred -or -not $cred.accessToken) { return $null }
        $expMs = [double]($cred.expiresAt)
        $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        return [pscustomobject]@{
            Token = [string]$cred.accessToken
            RefreshToken = [string]$cred.refreshToken
            ExpiresAt = $cred.expiresAt
            SubscriptionType = [string]$cred.subscriptionType
            Expired = ($expMs -gt 0 -and $expMs -lt ($nowMs + 60000))
        }
    } catch { return $null }
}

# Persists the given account (the tokens Claude Code already holds) as a snapshot
# so it keeps showing on the HUD after you log out or switch the CLI to another
# account. This only COPIES the current tokens; it never calls the refresh
# endpoint, so it cannot disturb the CLI login. Mirrors Save-ClaudeAccount.ps1.
function Save-ClaudeSnapshot {
    param([string]$Email, [string]$AccessToken, [string]$RefreshToken, $ExpiresAt, [string]$SubscriptionType)
    if (-not $Email -or -not $RefreshToken) { return }
    $safe = ($Email -replace '[^a-zA-Z0-9._-]', '_')
    if (-not $safe) { return }
    $file = Join-Path (Get-ClaudeAccountsDir) ($safe + ".json")

    $savedAt = [int64][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if (Test-Path -LiteralPath $file) {
        try {
            $existing = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
            $s = Get-Prop $existing "savedAt"
            if ($s) { $savedAt = [int64]$s }
        } catch {}
    }

    $acc = [pscustomobject]@{
        email            = $Email
        accessToken      = $AccessToken
        refreshToken     = $RefreshToken
        expiresAt        = $ExpiresAt
        subscriptionType = $SubscriptionType
        savedAt          = $savedAt
        autoSaved        = $true
    }
    try { ($acc | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath $file -Encoding UTF8 } catch {}
}

# Builds one Claude provider per account: the live (logged-in) account plus every
# saved snapshot account under the accounts dir. Snapshots that resolve to the same
# email as the live account are skipped, both to avoid duplicates and to avoid
# refreshing a token the CLI is actively managing.
function Get-ClaudeProviders {
    $providers = @()
    $liveEmail = $null

    # 1) Live account (read-only; never refreshed here).
    $live = Get-LiveClaudeCredentials
    $liveCache = Get-LiveClaudeCachePath
    $liveProv = $null
    if ($live -and -not $live.Expired) {
        $usage = Invoke-ClaudeApiGet $live.Token $script:ClaudeUsageUrl
        if ($usage) {
            # Resolve the email via the profile API only when the token changed;
            # otherwise reuse the cached email to spare the rate limit.
            $lc = Read-ClaudeCache $liveCache
            $email = $null
            if ($lc -and ([string](Get-Prop $lc "token") -eq $live.Token)) { $email = [string](Get-Prop $lc "email") }
            if (-not $email) { $email = Get-ClaudeProfileEmail $live.Token }
            if (-not $email -and $lc) { $email = [string](Get-Prop $lc "email") }
            $now = Get-UnixNow
            Save-ClaudeCache $liveCache $email $usage $now $live.Token
            # Auto-register the logged-in account so it survives logout/switch.
            Save-ClaudeSnapshot $email $live.Token $live.RefreshToken $live.ExpiresAt $live.SubscriptionType
            $liveProv = ConvertFrom-ClaudeUsageJson $usage (Get-EmailLabel $email) $now $false
            $liveEmail = $email
        }
    }
    if (-not $liveProv) {
        $c = Read-ClaudeCache $liveCache
        if ($c) {
            $liveEmail = [string](Get-Prop $c "email")
            $at = Get-FirstNumber $c @("fetchedAt"); if (-not $at) { $at = Get-UnixNow }
            $liveProv = ConvertFrom-ClaudeUsageJson (Get-Prop $c "data") (Get-EmailLabel $liveEmail) ([int64]$at) $true
        }
    }
    if ($liveProv) { $providers += $liveProv }

    # 2) Snapshot accounts (refreshed by us; safe because they are not the live CLI account).
    $files = @()
    try { $files = Get-ChildItem -LiteralPath (Get-ClaudeAccountsDir) -Filter "*.json" -File -ErrorAction SilentlyContinue } catch {}
    foreach ($f in $files) {
        $acc = $null
        try { $acc = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json } catch { continue }
        if ($null -eq $acc) { continue }

        $email = [string](Get-Prop $acc "email")
        if ($email -and $liveEmail -and ($email -ieq $liveEmail)) { continue }

        $token = [string](Get-Prop $acc "accessToken")
        $expMs = [double](Get-Prop $acc "expiresAt")
        $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        if ((-not $token) -or ($expMs -gt 0 -and $expMs -lt ($nowMs + 60000))) {
            $refreshed = Invoke-ClaudeRefresh ([string](Get-Prop $acc "refreshToken"))
            if ($refreshed) {
                $token = $refreshed.AccessToken
                $acc | Add-Member NoteProperty accessToken  $refreshed.AccessToken  -Force
                $acc | Add-Member NoteProperty refreshToken $refreshed.RefreshToken -Force
                $acc | Add-Member NoteProperty expiresAt    $refreshed.ExpiresAt    -Force
                try { ($acc | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath $f.FullName -Encoding UTF8 } catch {}
            } else {
                $token = $null
            }
        }

        $cachePath = Get-AccountCachePath $email
        $prov = $null
        if ($token -and -not (Test-AccountCooling $email)) {
            # Space each extra account's call out from the previous one. The usage
            # endpoint rejects rapid back-to-back requests, which was silently
            # dropping the second account; a short gap lets every account through.
            Start-Sleep -Milliseconds 2500
            $usage = Invoke-ClaudeApiGet $token $script:ClaudeUsageUrl
            if ($usage) {
                $now = Get-UnixNow
                Save-ClaudeCache $cachePath $email $usage $now
                $prov = ConvertFrom-ClaudeUsageJson $usage (Get-EmailLabel $email) $now $false
            } elseif ($script:LastApiWas429) {
                Set-AccountCooldown $email 600
            }
        }
        if (-not $prov) {
            $c = Read-ClaudeCache $cachePath
            if ($c) {
                $at = Get-FirstNumber $c @("fetchedAt"); if (-not $at) { $at = Get-UnixNow }
                $prov = ConvertFrom-ClaudeUsageJson (Get-Prop $c "data") (Get-EmailLabel $email) ([int64]$at) $true
            }
        }
        if ($prov) { $providers += $prov }
    }

    return $providers
}

function New-SpendLimitState {
    param(
        [object]$Limit,
        [string]$Label
    )

    if ($null -eq $Limit) { return $null }

    $remain = Get-FirstNumber $Limit @("remainingPercent", "remaining_percent")
    if ($null -eq $remain) { return $null }

    $resetRaw = Get-Prop $Limit "resetsAt"
    if ($null -eq $resetRaw) { $resetRaw = Get-Prop $Limit "resets_at" }
    $resetAt = ConvertTo-UnixTime $resetRaw
    $usedCredits = Get-Prop $Limit "used"
    $creditLimit = Get-Prop $Limit "limit"

    return [pscustomobject]@{
        Label = $Label
        Used = [double](100 - $remain)
        Remain = [double]([Math]::Max(0, [Math]::Min(100, $remain)))
        ResetsAt = $resetAt
        Stale = $false
        CreditUsed = if ($null -ne $usedCredits) { [string]$usedCredits } else { $null }
        CreditLimit = if ($null -ne $creditLimit) { [string]$creditLimit } else { $null }
    }
}

function Format-TokenCount {
    param([object]$Tokens)

    if ($null -eq $Tokens) { return "" }
    try { $value = [double]$Tokens } catch { return "" }

    $absolute = [Math]::Abs($value)
    if ($absolute -ge 1000000000) { return "{0:0.0}B" -f ($value / 1000000000) }
    if ($absolute -ge 1000000) { return "{0:0.0}M" -f ($value / 1000000) }
    if ($absolute -ge 1000) { return "{0:0.0}K" -f ($value / 1000) }
    return "{0:0}" -f $value
}

function New-TokenUsageState {
    param([object]$TokenUsage)

    if ($null -eq $TokenUsage) { return $null }

    $summary = Get-Prop $TokenUsage "summary"
    $lifetime = Get-FirstNumber $summary @("lifetimeTokens", "lifetime_tokens")
    $peakDaily = Get-FirstNumber $summary @("peakDailyTokens", "peak_daily_tokens")

    $rawBuckets = Get-Prop $TokenUsage "dailyUsageBuckets"
    if ($null -eq $rawBuckets) { $rawBuckets = Get-Prop $TokenUsage "daily_usage_buckets" }

    $buckets = @()
    foreach ($bucket in @($rawBuckets)) {
        $dateRaw = Get-Prop $bucket "startDate"
        if ($null -eq $dateRaw) { $dateRaw = Get-Prop $bucket "start_date" }
        $tokens = Get-FirstNumber $bucket @("tokens")
        if ($null -eq $dateRaw -or $null -eq $tokens) { continue }

        try {
            $date = ([DateTime]::Parse([string]$dateRaw)).Date
            $buckets += [pscustomobject]@{
                Date = $date
                Tokens = [double]$tokens
            }
        } catch {}
    }

    $latest = $null
    if ($buckets.Count -gt 0) {
        $latest = $buckets | Sort-Object Date | Select-Object -Last 1
    }

    $latestTokens = $null
    $latestDate = $null
    $last30Tokens = $null
    if ($latest) {
        $latestTokens = [double]$latest.Tokens
        $latestDate = $latest.Date.ToString("yyyy-MM-dd")
        $cutoff = $latest.Date.AddDays(-29)
        $sum = ($buckets | Where-Object { $_.Date -ge $cutoff } | Measure-Object -Property Tokens -Sum).Sum
        if ($null -ne $sum) { $last30Tokens = [double]$sum }
    }

    $displayTokens = if ($null -ne $latestTokens) { $latestTokens } else { $lifetime }
    if ($null -eq $displayTokens) { return $null }

    return [pscustomobject]@{
        Label = "XT"
        Kind = "Token"
        DisplayText = (Format-TokenCount $displayTokens)
        LatestDate = $latestDate
        LatestTokens = $latestTokens
        Last30Tokens = $last30Tokens
        LifetimeTokens = $lifetime
        PeakDailyTokens = $peakDaily
        ResetsAt = $null
        Stale = $false
    }
}

function Get-CodexUsageFromAppServer {
    $result = Invoke-CodexAppServerRequest "snapshot" $null 6500
    if ($null -eq $result) { return $null }

    $limits = @()
    $tokenUsage = Get-Prop $result "tokenUsage"
    $tokenState = New-TokenUsageState $tokenUsage
    if ($ShowTokenUsage -and $tokenState) { $limits += $tokenState }

    $rateResponse = Get-Prop $result "rateLimits"
    if ($null -eq $rateResponse) { $rateResponse = $result }

    $rateLimits = Get-Prop $rateResponse "rateLimits"
    $byLimitId = Get-Prop $rateResponse "rateLimitsByLimitId"
    if ($byLimitId) {
        $codexLimit = Get-Prop $byLimitId "codex"
        if ($codexLimit) { $rateLimits = $codexLimit }
    }
    if ($null -eq $rateLimits -and ((Get-Prop $rateResponse "primary") -or (Get-Prop $rateResponse "secondary") -or (Get-Prop $rateResponse "credits"))) {
        $rateLimits = $rateResponse
    }

    if ($rateLimits) {
        $rateLimitCountBefore = $limits.Count
        $monthly = New-SpendLimitState (Get-Prop $rateLimits "individualLimit") "XM"
        $primary = New-WindowState (Get-Prop $rateLimits "primary") "X5"
        $secondary = New-WindowState (Get-Prop $rateLimits "secondary") "XW"

        if ($monthly) { $limits += $monthly }
        if ($primary) { $limits += $primary }
        if ($secondary) { $limits += $secondary }

        if (($limits.Count - $rateLimitCountBefore) -eq 0) {
            $credits = Get-Prop $rateLimits "credits"
            if ($credits) {
                $unlimited = [bool](Get-Prop $credits "unlimited")
                $hasCredits = [bool](Get-Prop $credits "hasCredits")
                if (-not $hasCredits) { $hasCredits = [bool](Get-Prop $credits "has_credits") }
                $balance = Get-FirstNumber $credits @("balance")
                $remain = 0
                if ($unlimited -or ($hasCredits -and ($null -eq $balance -or $balance -gt 0))) { $remain = 100 }
                $limits += [pscustomobject]@{
                    Label = "X"
                    Used = 100 - $remain
                    Remain = $remain
                    ResetsAt = $null
                    Stale = $false
                }
            }
        }
    }

    if ($limits.Count -eq 0) { return $null }

    return [pscustomobject]@{
        Provider = "Codex"
        Path = "codex app-server account/rateLimits/read + account/usage/read"
        MeasuredAt = Get-UnixNow
        LimitId = if ($rateLimits) { [string](Get-Prop $rateLimits "limitId") } else { "" }
        Plan = if ($rateLimits) { [string](Get-Prop $rateLimits "planType") } else { "" }
        Limits = $limits
    }
}

function Get-CodexUsage {
    $fromAppServer = Get-CodexUsageFromAppServer
    if ($fromAppServer -and @($fromAppServer.Limits).Count -gt 0) {
        return $fromAppServer
    }

    $sessions = Join-Path $HOME ".codex\sessions"
    if (-not (Test-Path -LiteralPath $sessions)) { return $null }

    $files = Get-ChildItem -LiteralPath $sessions -Recurse -File -Filter "*.jsonl" |
        Sort-Object LastWriteTimeUtc -Descending |
        Select-Object -First 12

    foreach ($file in $files) {
        try {
            $lines = Read-FileLinesShared $file.FullName
            for ($i = $lines.Length - 1; $i -ge 0; $i--) {
                $line = $lines[$i]
                if ($line -notlike "*rate_limits*") { continue }

                try { $obj = $line | ConvertFrom-Json } catch { continue }

                $payload = Get-Prop $obj "payload"
                $rl = Get-Prop $payload "rate_limits"
                if ($null -eq $rl) { $rl = Get-Prop $obj "rate_limits" }
                if ($null -eq $rl) { continue }

                $primary = Get-Prop $rl "primary"
                $secondary = Get-Prop $rl "secondary"
                $credits = Get-Prop $rl "credits"

                if ($null -eq $primary -and $null -eq $secondary -and $null -eq $credits) {
                    continue
                }

                $limits = @()
                $p = New-WindowState $primary "X5"
                $s = New-WindowState $secondary "XW"
                if ($p) { $limits += $p }
                if ($s) { $limits += $s }

                if ($limits.Count -eq 0 -and $credits) {
                    $unlimited = [bool](Get-Prop $credits "unlimited")
                    $hasCredits = [bool](Get-Prop $credits "has_credits")
                    $balance = Get-FirstNumber $credits @("balance")
                    $remain = 0
                    if ($unlimited -or ($hasCredits -and $balance -gt 0)) { $remain = 100 }
                    $limits += [pscustomobject]@{
                        Label = "X"
                        Used = 100 - $remain
                        Remain = $remain
                        ResetsAt = $null
                        Stale = $false
                    }
                }

                return [pscustomobject]@{
                    Provider = "Codex"
                    Path = $file.FullName
                    MeasuredAt = [int64](([DateTimeOffset]$file.LastWriteTimeUtc).ToUnixTimeSeconds())
                    LimitId = [string](Get-Prop $rl "limit_id")
                    Plan = [string](Get-Prop $rl "plan_type")
                    Limits = $limits
                }
            }
        } catch {}
    }

    return $null
}

function Get-UsageSnapshot {
    # Claude-only edition: Codex is intentionally not shown (its monthly credit
    # isn't reliably readable, and the token windows rarely run out here).
    $providers = @()
    foreach ($claude in @(Get-ClaudeProviders)) { if ($claude) { $providers += $claude } }

    $items = @()
    foreach ($provider in $providers) {
        $group = Get-Prop $provider "Group"
        if (-not $group) { $group = if ($provider.Provider -eq "Claude") { "C" } else { "X" } }
        foreach ($limit in @($provider.Limits)) {
            $kind = Get-Prop $limit "Kind"
            if (-not $kind) { $kind = "Percent" }
            $items += [pscustomobject]@{
                Group = $group
                Label = $limit.Label
                Kind = [string]$kind
                DisplayText = Get-Prop $limit "DisplayText"
                Remain = if ($kind -eq "Token") { $null } else { [double]$limit.Remain }
                Used = if ($kind -eq "Token") { $null } else { [double]$limit.Used }
                ResetsAt = $limit.ResetsAt
                Stale = [bool]$limit.Stale
                Provider = $provider.Provider
                Account = Get-Prop $provider "Account"
                CreditUsed = Get-Prop $limit "CreditUsed"
                CreditLimit = Get-Prop $limit "CreditLimit"
                LatestDate = Get-Prop $limit "LatestDate"
                LatestTokens = Get-Prop $limit "LatestTokens"
                Last30Tokens = Get-Prop $limit "Last30Tokens"
                LifetimeTokens = Get-Prop $limit "LifetimeTokens"
                PeakDailyTokens = Get-Prop $limit "PeakDailyTokens"
            }
        }
    }

    return [pscustomobject]@{
        Providers = $providers
        Items = $items
        CreatedAt = Get-UnixNow
    }
}

function Get-ColorForRemain {
    param([double]$Remain)

    if ($Remain -lt 20) { return [System.Drawing.Color]::FromArgb(255, 69, 58) }
    if ($Remain -lt 40) { return [System.Drawing.Color]::FromArgb(255, 149, 0) }
    if ($Remain -lt 60) { return [System.Drawing.Color]::FromArgb(255, 214, 10) }
    return [System.Drawing.Color]::FromArgb(48, 209, 88)
}

function Get-SnapshotText {
    param([object]$Snapshot)

    if ($null -eq $Snapshot -or $Snapshot.Items.Count -eq 0) {
        return "No Claude/Codex usage data found yet."
    }

    $now = Get-UnixNow
    $parts = @()
    foreach ($item in @($Snapshot.Items)) {
        if ($item.Kind -eq "Token") {
            $date = ""
            if ($item.LatestDate) { $date = " on " + $item.LatestDate }
            $parts += ("{0} {1} tokens{2}" -f $item.Label, $item.DisplayText, $date)
            continue
        }

        $reset = ""
        if ($item.Stale) {
            $reset = " reset ready"
        } elseif ($item.ResetsAt) {
            $reset = " reset " + (Format-Duration ($item.ResetsAt - $now))
        }
        $parts += ("{0} {1}% left{2}" -f $item.Label, [Math]::Round($item.Remain), $reset)
    }
    return ($parts -join " | ")
}

function Get-FriendlyLimitName {
    param([object]$Item)

    switch ($Item.Label) {
        "C5" { return "Claude 5h" }
        "CW" { return "Claude weekly" }
        "CF" { return "Claude model weekly" }
        "XT" { return "Codex tokens" }
        "XM" { return "Codex monthly" }
        "X5" { return "Codex 5h" }
        "XW" { return "Codex weekly" }
        default { return [string]$Item.Label }
    }
}

function Get-SnapshotDetailText {
    param([object]$Snapshot)

    if ($null -eq $Snapshot -or $Snapshot.Items.Count -eq 0) {
        return "No local Claude/Codex usage data found yet."
    }

    $now = Get-UnixNow
    $lines = @(
        "Groups are labeled by account (email prefix); X = Codex.",
        "Token pills show actual Codex token usage.",
        "Battery numbers show remaining percent for rate-limit windows.",
        ""
    )

    foreach ($item in @($Snapshot.Items)) {
        $acct = Get-Prop $item "Account"
        $prefix = if ($acct) { "[$acct] " } else { "" }
        if ($item.Kind -eq "Token") {
            $tokenParts = @()
            if ($item.LatestDate -and $null -ne $item.LatestTokens) {
                $tokenParts += ("latest day {0}: {1} tokens" -f $item.LatestDate, (Format-TokenCount $item.LatestTokens))
            }
            if ($null -ne $item.Last30Tokens) {
                $tokenParts += ("last 30d: {0} tokens" -f (Format-TokenCount $item.Last30Tokens))
            }
            if ($null -ne $item.LifetimeTokens) {
                $tokenParts += ("lifetime: {0} tokens" -f (Format-TokenCount $item.LifetimeTokens))
            }
            if ($tokenParts.Count -eq 0) {
                $tokenParts += ($item.DisplayText + " tokens")
            }
            $lines += ("{0}{1}: {2}" -f $prefix, (Get-FriendlyLimitName $item), ($tokenParts -join ", "))
            continue
        }

        $reset = ""
        if ($item.Stale) {
            $reset = ", reset ready"
        } elseif ($item.ResetsAt) {
            $reset = ", resets in " + (Format-Duration ($item.ResetsAt - $now))
        }

        $creditText = ""
        if ($item.CreditUsed -and $item.CreditLimit) {
            $creditText = " - " + $item.CreditUsed + "/" + $item.CreditLimit + " credits"
        }

        $lines += ("{0}{1}: {2}% left ({3}% used){4}{5}" -f $prefix, (Get-FriendlyLimitName $item), [Math]::Round($item.Remain), [Math]::Round($item.Used), $creditText, $reset)
    }

    $lines += ""
    $lines += "Source: local usage files under this Windows user profile."
    return ($lines -join [Environment]::NewLine)
}

function Get-SnapshotMenuText {
    param([object]$Snapshot)

    if ($null -eq $Snapshot -or $Snapshot.Items.Count -eq 0) {
        return "No local usage data found"
    }

    $text = Get-SnapshotText $Snapshot
    if ($text.Length -gt 95) { $text = $text.Substring(0, 95) + "..." }
    return $text
}

function Write-SnapshotOnce {
    $snapshot = Get-UsageSnapshot
    Write-Output (Get-SnapshotText $snapshot)
    foreach ($provider in @($snapshot.Providers)) {
        Write-Output ("")
        Write-Output ($provider.Provider)
        if ($provider.Error) {
            Write-Output ("  error: " + $provider.Error)
            continue
        }
        foreach ($limit in @($provider.Limits)) {
            if ((Get-Prop $limit "Kind") -eq "Token") {
                $date = Get-Prop $limit "LatestDate"
                $dateText = if ($date) { " on " + $date } else { "" }
                Write-Output ("  {0}: {1} tokens{2}" -f $limit.Label, (Get-Prop $limit "DisplayText"), $dateText)
                continue
            }

            $reset = ""
            if ($limit.Stale) {
                $reset = " reset ready"
            } elseif ($limit.ResetsAt) {
                $reset = " reset in " + (Format-Duration ($limit.ResetsAt - (Get-UnixNow)))
            }
            Write-Output ("  {0}: {1}% remaining ({2}% used){3}" -f $limit.Label, [Math]::Round($limit.Remain), [Math]::Round($limit.Used), $reset)
        }
        Write-Output ("  source: " + $provider.Path)
    }
}

if ($Once) {
    Write-SnapshotOnce
    exit 0
}

# Single instance: if the widget is already running, a second launch (e.g. from
# the Start menu) just exits instead of stacking another bar. Skipped for the
# preview render mode.
if (-not $PreviewPath) {
    $script:SingleInstance = New-Object System.Threading.Mutex($false, "ClaudeCodexBatteryTaskbar_singleton")
    $script:GotInstance = $false
    try { $script:GotInstance = $script:SingleInstance.WaitOne(0) }
    catch [System.Threading.AbandonedMutexException] { $script:GotInstance = $true }
    if (-not $script:GotInstance) { exit 0 }
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# Native helper to keep the bar above the (also-topmost) taskbar. Instead of
# polling, it installs a WinEvent hook that re-asserts our z-order only when the
# foreground window changes (i.e. when you click something) - no idle work.
if (-not ("Ccb.Native" -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
namespace Ccb {
  public static class Native {
    [DllImport("user32.dll")]
    public static extern bool SetWindowPos(IntPtr hWnd, IntPtr after, int X, int Y, int cx, int cy, uint flags);
    public delegate void WinEventDelegate(IntPtr hHook, uint ev, IntPtr hwnd, int idObject, int idChild, uint thread, uint time);
    [DllImport("user32.dll")]
    static extern IntPtr SetWinEventHook(uint min, uint max, IntPtr hmod, WinEventDelegate proc, uint pid, uint tid, uint flags);
    [DllImport("user32.dll")]
    static extern bool UnhookWinEvent(IntPtr h);

    static readonly IntPtr HWND_TOPMOST = new IntPtr(-1);
    const uint SWP_NOSIZE = 0x1, SWP_NOMOVE = 0x2, SWP_NOACTIVATE = 0x10;
    const uint EVENT_SYSTEM_FOREGROUND = 0x3, WINEVENT_OUTOFCONTEXT = 0;

    public static IntPtr Target = IntPtr.Zero;
    static WinEventDelegate _proc;
    static IntPtr _hook = IntPtr.Zero;

    public static void AssertTopmost() {
      if (Target != IntPtr.Zero)
        SetWindowPos(Target, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    }
    static void OnEvent(IntPtr hHook, uint ev, IntPtr hwnd, int o, int c, uint th, uint tm) { AssertTopmost(); }
    public static void StartHook() {
      if (_hook != IntPtr.Zero) return;
      _proc = new WinEventDelegate(OnEvent);
      _hook = SetWinEventHook(EVENT_SYSTEM_FOREGROUND, EVENT_SYSTEM_FOREGROUND, IntPtr.Zero, _proc, 0, 0, WINEVENT_OUTOFCONTEXT);
    }
    public static void StopHook() {
      if (_hook != IntPtr.Zero) { UnhookWinEvent(_hook); _hook = IntPtr.Zero; }
    }
  }
}
"@
}

function Assert-Topmost {
    param([System.IntPtr]$Handle)
    if ($Handle -eq [System.IntPtr]::Zero) { return }
    try {
        [Ccb.Native]::Target = $Handle
        [Ccb.Native]::AssertTopmost()
    } catch {}
}

$script:Snapshot = Get-UsageSnapshot
$script:ShowFloatingBar = -not $NoFloatingBar

$fontFamily = "Segoe UI"
$barFont = New-Object System.Drawing.Font($fontFamily, 8, [System.Drawing.FontStyle]::Bold)
$labelFont = New-Object System.Drawing.Font($fontFamily, 8, [System.Drawing.FontStyle]::Bold)
$groupFont = New-Object System.Drawing.Font($fontFamily, 10, [System.Drawing.FontStyle]::Bold)
$smallFont = New-Object System.Drawing.Font($fontFamily, 7, [System.Drawing.FontStyle]::Bold)

# Off-screen graphics used only to measure group-label text width for layout.
$script:MeasureGraphics = $null
try { $script:MeasureGraphics = [System.Drawing.Graphics]::FromImage((New-Object System.Drawing.Bitmap 1, 1)) } catch {}

# Group headers can be arbitrary text (account email prefixes), so we render them
# with a real font instead of the pixel glyph set (which only covers 0-9/C/X).
function Measure-GroupLabelWidth {
    param([string]$Text)
    if (-not $Text) { return 0 }
    if ($script:MeasureGraphics) {
        try { return [int][Math]::Ceiling($script:MeasureGraphics.MeasureString($Text, $groupFont).Width) } catch {}
    }
    return ($Text.Length * 8)
}

function Draw-GroupLabel {
    param([System.Drawing.Graphics]$Graphics, [string]$Text, [int]$X, [int]$Height)
    # Vertically center the label across the whole bar height (so it lines up with
    # the battery row) using a centered string format instead of a guessed Y.
    $fmt = [System.Drawing.StringFormat]::new()
    $fmt.Alignment = [System.Drawing.StringAlignment]::Near
    $fmt.LineAlignment = [System.Drawing.StringAlignment]::Center
    $shadow = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(150, 0, 0, 0))
    $white = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(236, 238, 241))
    $rect = [System.Drawing.RectangleF]::new($X, 0, 4000, $Height)
    $rectShadow = [System.Drawing.RectangleF]::new(($X + 1), 1, 4000, $Height)
    $Graphics.DrawString($Text, $groupFont, $shadow, $rectShadow, $fmt)
    $Graphics.DrawString($Text, $groupFont, $white, $rect, $fmt)
    $fmt.Dispose()
    $shadow.Dispose()
    $white.Dispose()
}

$script:TransparentColor = [System.Drawing.Color]::Fuchsia
$script:PixelGlyphs = @{
    "0" = @("111", "101", "101", "101", "111")
    "1" = @("010", "110", "010", "010", "111")
    "2" = @("111", "001", "111", "100", "111")
    "3" = @("111", "001", "111", "001", "111")
    "4" = @("101", "101", "111", "001", "001")
    "5" = @("111", "100", "111", "001", "111")
    "6" = @("111", "100", "111", "101", "111")
    "7" = @("111", "001", "010", "010", "010")
    "8" = @("111", "101", "111", "101", "111")
    "9" = @("111", "101", "111", "001", "111")
    "C" = @("111", "100", "100", "100", "111")
    "X" = @("101", "101", "010", "101", "101")
}

function New-RoundedRectanglePath {
    param(
        [System.Drawing.Rectangle]$Rectangle,
        [int]$Radius
    )

    $Radius = [Math]::Max(1, [Math]::Min($Radius, [Math]::Floor([Math]::Min($Rectangle.Width, $Rectangle.Height) / 2)))
    $diameter = $Radius * 2
    $path = [System.Drawing.Drawing2D.GraphicsPath]::new()
    $path.AddArc($Rectangle.X, $Rectangle.Y, $diameter, $diameter, 180, 90)
    $path.AddArc($Rectangle.Right - $diameter, $Rectangle.Y, $diameter, $diameter, 270, 90)
    $path.AddArc($Rectangle.Right - $diameter, $Rectangle.Bottom - $diameter, $diameter, $diameter, 0, 90)
    $path.AddArc($Rectangle.X, $Rectangle.Bottom - $diameter, $diameter, $diameter, 90, 90)
    $path.CloseFigure()
    return $path
}

# Taskbar edition: the background color is used as a transparency key so the bar
# blends into the taskbar and only the batteries/labels show. Use a near-black
# close to the Win11 dark taskbar so anti-aliased edges fade into the taskbar
# instead of leaving a colored fringe (as a bright key like magenta would).
$script:KeyColor = [System.Drawing.Color]::FromArgb(31, 31, 31)

$form = New-Object System.Windows.Forms.Form
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$form.ShowInTaskbar = $false
$form.TopMost = $true
$form.BackColor = $script:KeyColor
$form.TransparencyKey = $script:KeyColor
$form.ForeColor = [System.Drawing.Color]::White
$form.DoubleBuffered = $true
$form.Height = 40
$form.Opacity = 1.0
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual

$script:Drag = $false
$script:DragStart = $null
$form.Add_MouseDown({
    if ($_.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
        $script:Drag = $true
        $script:DragStart = $_.Location
    }
})
$form.Add_MouseMove({
    if ($script:Drag) {
        $form.Left += $_.X - $script:DragStart.X
        $form.Top += $_.Y - $script:DragStart.Y
    }
})
$form.Add_MouseUp({ $script:Drag = $false })

$pictureBox = New-Object System.Windows.Forms.PictureBox
$pictureBox.Dock = [System.Windows.Forms.DockStyle]::Fill
$pictureBox.BackColor = $script:KeyColor
$pictureBox.SizeMode = [System.Windows.Forms.PictureBoxSizeMode]::Normal
$pictureBox.Add_MouseDown({
    if ($_.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
        $script:Drag = $true
        $script:DragStart = $_.Location
    }
})
$pictureBox.Add_MouseMove({
    if ($script:Drag) {
        $form.Left += $_.X - $script:DragStart.X
        $form.Top += $_.Y - $script:DragStart.Y
    }
})
$pictureBox.Add_MouseUp({ $script:Drag = $false })
$form.Controls.Add($pictureBox)

$toolTip = New-Object System.Windows.Forms.ToolTip
$toolTip.InitialDelay = 250
$toolTip.ReshowDelay = 100
$toolTip.AutoPopDelay = 12000
$toolTip.ShowAlways = $true

function Measure-PixelText {
    param(
        [string]$Text,
        [int]$Scale = 2
    )

    $width = 0
    foreach ($ch in $Text.ToCharArray()) {
        $glyph = $script:PixelGlyphs[[string]$ch]
        if ($glyph) {
            $width += (($glyph[0].Length + 1) * $Scale)
        } else {
            $width += (2 * $Scale)
        }
    }

    if ($width -gt 0) { $width -= $Scale }
    return $width
}

function Draw-PixelText {
    param(
        [System.Drawing.Graphics]$Graphics,
        [string]$Text,
        [int]$X,
        [int]$Y,
        [System.Drawing.Color]$Color,
        [int]$Scale = 2
    )

    $brush = [System.Drawing.SolidBrush]::new($Color)
    $cx = $X
    foreach ($ch in $Text.ToCharArray()) {
        $glyph = $script:PixelGlyphs[[string]$ch]
        if ($glyph) {
            for ($row = 0; $row -lt $glyph.Count; $row++) {
                for ($col = 0; $col -lt $glyph[$row].Length; $col++) {
                    if ($glyph[$row][$col] -eq "1") {
                        $Graphics.FillRectangle($brush, $cx + ($col * $Scale), $Y + ($row * $Scale), $Scale, $Scale)
                    }
                }
            }
            $cx += (($glyph[0].Length + 1) * $Scale)
        } else {
            $cx += (2 * $Scale)
        }
    }
    $brush.Dispose()
}

function Get-TokenPillWidth {
    param([object]$Item)

    $text = [string](Get-Prop $Item "DisplayText")
    if (-not $text) { $text = "0" }
    return [Math]::Max(60, [Math]::Min(92, 20 + ($text.Length * 8)))
}

function Get-BarWidth {
    param([object]$Snapshot)

    $items = @($Snapshot.Items)
    if ($items.Count -eq 0) { return 230 }

    $width = 30
    $lastGroup = ""
    foreach ($item in $items) {
        if ($item.Group -ne $lastGroup) {
            if ($lastGroup) { $width += 20 }
            $width += (Measure-GroupLabelWidth $item.Group) + 12
            $lastGroup = $item.Group
        } else {
            $width += 8
        }
        if ($item.Kind -eq "Token") {
            $width += Get-TokenPillWidth $item
        } else {
            $width += 54
        }
    }
    return [Math]::Max(160, $width + 30)
}

# Reads the Windows 11 taskbar icon alignment: 0 = left, 1 = center (default).
function Get-TaskbarAlignment {
    try {
        $v = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' -Name 'TaskbarAl' -ErrorAction Stop).TaskbarAl
        return [int]$v
    } catch { return 1 }
}

function Set-FormPosition {
    $form.Width = Get-BarWidth $script:Snapshot

    # Sit ON the taskbar (the gap between the full screen and the working area),
    # vertically centered. Re-anchored every refresh so the bar grows/shrinks in
    # place instead of drifting.
    $full = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $work = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $tbHeight = $full.Bottom - $work.Bottom
    if ($tbHeight -le 8) { $tbHeight = 48 }              # taskbar not at bottom / hidden -> fallback
    $form.Top = $work.Bottom + [int](($tbHeight - $form.Height) / 2)

    # Choose the side. Auto matches the taskbar alignment so the bar lands in the
    # open area, not on top of the icons or crammed against the tray.
    $placement = $Side
    if ($placement -eq 'Auto') {
        $placement = if ((Get-TaskbarAlignment) -eq 0) { 'Right' } else { 'Left' }
    }
    if ($placement -eq 'Left') {
        $form.Left = $full.Left + $LeftMargin
    } else {
        $form.Left = $full.Right - $form.Width - $RightMargin
    }

    # The taskbar is topmost too; re-assert our z-order so we stay visible on it.
    if ($form.IsHandleCreated) { Assert-Topmost $form.Handle }
}

function Draw-PixelBattery {
    param(
        [System.Drawing.Graphics]$Graphics,
        [int]$X,
        [int]$Y,
        [object]$Item
    )

    $remain = [Math]::Max(0, [Math]::Min(100, [double]$Item.Remain))
    $emptyColor = [System.Drawing.Color]::FromArgb(218, 222, 226)
    $shadowBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(88, 92, 98))
    $caseBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(244, 246, 248))
    $edgeBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(196, 201, 207))
    $emptyBrush = [System.Drawing.SolidBrush]::new($emptyColor)
    $fillBrush = [System.Drawing.SolidBrush]::new((Get-ColorForRemain $remain))
    $shineBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(100, 255, 255, 255))
    $outlinePen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(135, 141, 148), 1)
    $slotPen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(154, 160, 166), 1)
    $textColor = [System.Drawing.Color]::FromArgb(15, 29, 28)
    $textLift = [System.Drawing.Color]::FromArgb(170, 255, 255, 255)

    $shadowPath = New-RoundedRectanglePath ([System.Drawing.Rectangle]::new($X + 2, $Y + 2, 43, 22)) 7
    $capShadowPath = New-RoundedRectanglePath ([System.Drawing.Rectangle]::new($X + 43, $Y + 9, 7, 8)) 3
    $bodyPath = New-RoundedRectanglePath ([System.Drawing.Rectangle]::new($X, $Y, 43, 22)) 7
    $capPath = New-RoundedRectanglePath ([System.Drawing.Rectangle]::new($X + 41, $Y + 7, 8, 8)) 3
    $Graphics.FillPath($shadowBrush, $shadowPath)
    $Graphics.FillPath($shadowBrush, $capShadowPath)
    $Graphics.FillPath($caseBrush, $bodyPath)
    $Graphics.FillPath($caseBrush, $capPath)
    $Graphics.DrawPath($outlinePen, $bodyPath)
    $Graphics.DrawPath($outlinePen, $capPath)
    $Graphics.FillRectangle($edgeBrush, $X + 41, $Y + 8, 2, 6)
    $Graphics.FillRectangle($edgeBrush, $X + 47, $Y + 9, 1, 4)

    $innerRect = [System.Drawing.Rectangle]::new($X + 5, $Y + 5, 32, 12)
    $innerPath = New-RoundedRectanglePath $innerRect 4
    $Graphics.FillPath($emptyBrush, $innerPath)

    $fillWidth = [int][Math]::Round($innerRect.Width * ($remain / 100))
    if ($fillWidth -gt 0) {
        $Graphics.SetClip($innerPath)
        $fillRect = [System.Drawing.Rectangle]::new($innerRect.X, $innerRect.Y, $fillWidth, $innerRect.Height)
        $Graphics.FillRectangle($fillBrush, $fillRect)
        $Graphics.FillRectangle($shineBrush, $innerRect.X, $innerRect.Y, $fillWidth, 3)
        $Graphics.ResetClip()
    } elseif ($remain -lt 20) {
        $Graphics.SetClip($innerPath)
        $Graphics.FillRectangle($fillBrush, $innerRect.X, $innerRect.Y, 3, $innerRect.Height)
        $Graphics.ResetClip()
    }
    $Graphics.DrawPath($slotPen, $innerPath)

    $text = [string][Math]::Round($remain)
    $textWidth = Measure-PixelText $text 2
    $textX = $X + [Math]::Floor((43 - $textWidth) / 2)
    $textY = $Y + 8
    Draw-PixelText $Graphics $text ($textX + 1) ($textY + 1) $textLift 2
    Draw-PixelText $Graphics $text $textX $textY $textColor 2

    $shadowPath.Dispose()
    $capShadowPath.Dispose()
    $bodyPath.Dispose()
    $capPath.Dispose()
    $innerPath.Dispose()
    $shadowBrush.Dispose()
    $caseBrush.Dispose()
    $edgeBrush.Dispose()
    $emptyBrush.Dispose()
    $fillBrush.Dispose()
    $shineBrush.Dispose()
    $outlinePen.Dispose()
    $slotPen.Dispose()

    return $X + 54
}

function Draw-TokenPill {
    param(
        [System.Drawing.Graphics]$Graphics,
        [int]$X,
        [int]$Y,
        [object]$Item
    )

    $text = [string](Get-Prop $Item "DisplayText")
    if (-not $text) { $text = "0" }
    $pillWidth = Get-TokenPillWidth $Item

    $shadowBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(88, 92, 98))
    $caseBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(244, 246, 248))
    $emptyBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(218, 222, 226))
    $accentBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(10, 132, 255))
    $shineBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(110, 255, 255, 255))
    $textBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(15, 29, 28))
    $textLiftBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(180, 255, 255, 255))
    $outlinePen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(135, 141, 148), 1)
    $slotPen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(154, 160, 166), 1)

    $shadowPath = New-RoundedRectanglePath ([System.Drawing.Rectangle]::new($X + 2, $Y + 2, $pillWidth, 22)) 7
    $bodyPath = New-RoundedRectanglePath ([System.Drawing.Rectangle]::new($X, $Y, $pillWidth, 22)) 7
    $Graphics.FillPath($shadowBrush, $shadowPath)
    $Graphics.FillPath($caseBrush, $bodyPath)
    $Graphics.DrawPath($outlinePen, $bodyPath)

    $innerRect = [System.Drawing.Rectangle]::new($X + 5, $Y + 5, $pillWidth - 10, 12)
    $innerPath = New-RoundedRectanglePath $innerRect 4
    $Graphics.FillPath($emptyBrush, $innerPath)
    $Graphics.SetClip($innerPath)
    $Graphics.FillRectangle($accentBrush, $innerRect.X, $innerRect.Y, [Math]::Min(8, $innerRect.Width), $innerRect.Height)
    $Graphics.FillRectangle($shineBrush, $innerRect.X, $innerRect.Y, $innerRect.Width, 3)
    $Graphics.ResetClip()
    $Graphics.DrawPath($slotPen, $innerPath)

    $format = [System.Drawing.StringFormat]::new()
    $format.Alignment = [System.Drawing.StringAlignment]::Center
    $format.LineAlignment = [System.Drawing.StringAlignment]::Center
    $textRect = [System.Drawing.RectangleF]::new($X + 8, $Y + 3, $pillWidth - 11, 17)
    $liftRect = [System.Drawing.RectangleF]::new($textRect.X + 1, $textRect.Y + 1, $textRect.Width, $textRect.Height)
    $Graphics.DrawString($text, $smallFont, $textLiftBrush, $liftRect, $format)
    $Graphics.DrawString($text, $smallFont, $textBrush, $textRect, $format)

    $format.Dispose()
    $shadowPath.Dispose()
    $bodyPath.Dispose()
    $innerPath.Dispose()
    $shadowBrush.Dispose()
    $caseBrush.Dispose()
    $emptyBrush.Dispose()
    $accentBrush.Dispose()
    $shineBrush.Dispose()
    $textBrush.Dispose()
    $textLiftBrush.Dispose()
    $outlinePen.Dispose()
    $slotPen.Dispose()

    return $X + $pillWidth
}

function New-HudBitmap {
    param([object]$Snapshot)

    $width = Get-BarWidth $Snapshot
    $height = 40
    $bmp = [System.Drawing.Bitmap]::new($width, $height)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::Half
    # Grayscale anti-aliasing gives smooth label text without the colored fringes
    # ClearType would leave against the transparent color-key background.
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit

    # Transparent background: fill with the color key so the taskbar shows through
    # and only the batteries/labels remain. No gray bar.
    $g.Clear($script:KeyColor)

    # Center the 22px battery row inside the taller taskbar-height bitmap.
    $rowY = [int](($height - 22) / 2)
    $labelY = $rowY + 3

    $items = @($Snapshot.Items)
    $x = 30
    $lastGroup = ""

    if ($items.Count -eq 0) {
        $dimBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(210, 210, 210))
        $g.DrawString("Claude usage not found", $labelFont, $dimBrush, 36, $labelY)
        $dimBrush.Dispose()
    } else {
        foreach ($item in $items) {
            if ($item.Group -ne $lastGroup) {
                if ($lastGroup) { $x += 20 }
                Draw-GroupLabel $g $item.Group $x $height
                $x += (Measure-GroupLabelWidth $item.Group) + 12
                $lastGroup = $item.Group
            } else {
                $x += 8
            }
            if ($item.Kind -eq "Token") {
                $x = Draw-TokenPill $g $x $rowY $item
            } else {
                $x = Draw-PixelBattery $g $x $rowY $item
            }
        }
    }

    $g.Dispose()
    return $bmp
}

function New-TrayIconBitmap {
    param([object]$Snapshot)

    $bmp = [System.Drawing.Bitmap]::new(32, 32)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear([System.Drawing.Color]::Transparent)

    $items = @($Snapshot.Items)
    $minRemain = 100
    $percentItems = @($items | Where-Object { $_.Kind -ne "Token" })
    if ($percentItems.Count -gt 0) {
        $minRemain = ($percentItems | Measure-Object -Property Remain -Minimum).Minimum
    }

    $brush = [System.Drawing.SolidBrush]::new((Get-ColorForRemain $minRemain))
    $border = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(250, 250, 250), 2)
    $rect = [System.Drawing.Rectangle]::new(4, 7, 22, 16)
    $nub = [System.Drawing.Rectangle]::new(26, 12, 3, 6)
    $g.DrawRectangle($border, $rect)
    $g.FillRectangle($brush, $nub)
    $fill = [int][Math]::Round(18 * ($minRemain / 100))
    if ($fill -gt 0) {
        $g.FillRectangle($brush, ([System.Drawing.Rectangle]::new(6, 9, $fill, 12)))
    }

    $g.Dispose()
    $brush.Dispose()
    $border.Dispose()
    return $bmp
}

if ($PreviewPath) {
    $previewSnapshot = if ($PreviewDemo) {
        [pscustomobject]@{
            Providers = @()
            Items = @(
                [pscustomobject]@{ Group = "X"; Label = "XM"; Kind = "Percent"; Remain = 86; Used = 14; ResetsAt = $null; Stale = $false; Provider = "Demo" },
                [pscustomobject]@{ Group = "X"; Label = "X5"; Kind = "Percent"; Remain = 0; Used = 100; ResetsAt = $null; Stale = $false; Provider = "Demo" },
                [pscustomobject]@{ Group = "X"; Label = "XW"; Kind = "Percent"; Remain = 45; Used = 55; ResetsAt = $null; Stale = $false; Provider = "Demo" }
            )
            CreatedAt = Get-UnixNow
        }
    } else {
        Get-UsageSnapshot
    }
    $previewBitmap = New-HudBitmap $previewSnapshot
    $previewBitmap.Save($PreviewPath, [System.Drawing.Imaging.ImageFormat]::Png)
    $previewBitmap.Dispose()
    Write-Output ("Saved preview: " + $PreviewPath)
    exit 0
}

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$detailsItem = $menu.Items.Add("Usage details")
$detailsItem.Enabled = $false
$menu.Items.Add("-") | Out-Null
$refreshItem = $menu.Items.Add("Refresh now")
$toggleItem = $menu.Items.Add("Hide floating bar")
$menu.Items.Add("-") | Out-Null
$openClaudeItem = $menu.Items.Add("Open accounts folder")
$menu.Items.Add("-") | Out-Null
$exitItem = $menu.Items.Add("Exit")

$notify = New-Object System.Windows.Forms.NotifyIcon
$notify.Text = "Claude Usage Battery"
$notify.Visible = $true
$notify.ContextMenuStrip = $menu
$form.ContextMenuStrip = $menu
$pictureBox.ContextMenuStrip = $menu

function Update-Ui {
    $script:Snapshot = Get-UsageSnapshot
    Set-FormPosition
    $newImage = New-HudBitmap $script:Snapshot
    $oldImage = $pictureBox.Image
    $pictureBox.Image = $newImage
    if ($oldImage) { $oldImage.Dispose() }

    $text = Get-SnapshotText $script:Snapshot
    if ($text.Length -gt 60) { $text = $text.Substring(0, 60) + "..." }
    $notify.Text = $text
    $detailsItem.Text = Get-SnapshotMenuText $script:Snapshot

    $detailText = Get-SnapshotDetailText $script:Snapshot
    $toolTip.SetToolTip($form, $detailText)
    $toolTip.SetToolTip($pictureBox, $detailText)

    $bmp = New-TrayIconBitmap $script:Snapshot
    $oldIcon = $notify.Icon
    $notify.Icon = [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
    if ($oldIcon) { $oldIcon.Dispose() }
    $bmp.Dispose()

    if ($script:ShowFloatingBar) {
        if (-not $form.Visible) { $form.Show() }
        # Handle exists once shown; register it as the hook target and lift above the taskbar.
        Assert-Topmost $form.Handle
    } else {
        if ($form.Visible) { $form.Hide() }
    }
}

$refreshItem.Add_Click({ Update-Ui })
$toggleItem.Add_Click({
    $script:ShowFloatingBar = -not $script:ShowFloatingBar
    $toggleItem.Text = if ($script:ShowFloatingBar) { "Hide floating bar" } else { "Show floating bar" }
    Update-Ui
})
$openClaudeItem.Add_Click({
    $path = Get-ClaudeAccountsDir
    if (Test-Path -LiteralPath $path) { Start-Process explorer.exe $path }
})
$exitItem.Add_Click({
    $notify.Visible = $false
    $notify.Dispose()
    $form.Close()
    [System.Windows.Forms.Application]::Exit()
})
$notify.Add_MouseClick({
    if ($_.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
        $script:ShowFloatingBar = -not $script:ShowFloatingBar
        $toggleItem.Text = if ($script:ShowFloatingBar) { "Hide floating bar" } else { "Show floating bar" }
        Update-Ui
    }
})

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = [Math]::Max(15, $RefreshSeconds) * 1000
$timer.Add_Tick({ Update-Ui })
$timer.Start()

# The taskbar is also a topmost window. Two things keep our bar on top of it:
#  - a WinEvent hook re-asserts z-order instantly when the foreground changes
#    (clicking an app/window), and
#  - a light timer re-asserts a few times a second, which is what actually wins
#    the race when you click the EMPTY taskbar (it re-raises itself right after a
#    single re-assert, so one-shot event handling alone loses). The call is a
#    no-op when we are already on top, so idle cost is negligible.
[Ccb.Native]::StartHook()

$zorderTimer = New-Object System.Windows.Forms.Timer
$zorderTimer.Interval = 500
$zorderTimer.Add_Tick({
    if ($script:ShowFloatingBar -and $form.Visible -and $form.IsHandleCreated) {
        Assert-Topmost $form.Handle
    }
})
$zorderTimer.Start()

Update-Ui
[System.Windows.Forms.Application]::Run()
[Ccb.Native]::StopHook()
