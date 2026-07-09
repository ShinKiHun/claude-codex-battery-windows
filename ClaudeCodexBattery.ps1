param(
    [switch]$Once,
    [switch]$NoFloatingBar,
    [int]$RefreshSeconds = 120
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

    $used = Get-FirstNumber $Window @("utilization", "percent", "used_percent")
    if ($null -eq $used) { $used = 0 }

    $resetRaw = Get-Prop $Window "resets_at"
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

function Get-ClaudeUsage {
    $path = Join-Path $HOME ".claude\MEMORY\STATE\usage-cache.json"
    if (-not (Test-Path -LiteralPath $path)) { return $null }

    try {
        $json = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        $file = Get-Item -LiteralPath $path

        $limits = @()
        $five = New-WindowState (Get-Prop $json "five_hour") "C5"
        $week = New-WindowState (Get-Prop $json "seven_day") "CW"
        if ($five) { $limits += $five }
        if ($week) { $limits += $week }

        $fable = $null
        $rawLimits = Get-Prop $json "limits"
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
                    $fable = [pscustomobject]@{
                        Label = "CF"
                        Used = [double]$used
                        Remain = [double]([Math]::Max(0, [Math]::Min(100, 100 - $used)))
                        ResetsAt = $resetAt
                        Stale = $false
                        Model = [string]$display
                    }
                    break
                }
            }
        }

        if ($fable) { $limits += $fable }

        return [pscustomobject]@{
            Provider = "Claude"
            Path = $path
            MeasuredAt = [int64](([DateTimeOffset]$file.LastWriteTimeUtc).ToUnixTimeSeconds())
            Limits = $limits
        }
    } catch {
        return [pscustomobject]@{
            Provider = "Claude"
            Error = $_.Exception.Message
            Limits = @()
        }
    }
}

function Get-CodexUsage {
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
    $providers = @()
    $claude = Get-ClaudeUsage
    $codex = Get-CodexUsage
    if ($claude) { $providers += $claude }
    if ($codex) { $providers += $codex }

    $items = @()
    foreach ($provider in $providers) {
        foreach ($limit in @($provider.Limits)) {
            $items += [pscustomobject]@{
                Group = if ($provider.Provider -eq "Claude") { "C" } else { "X" }
                Label = $limit.Label
                Remain = [double]$limit.Remain
                Used = [double]$limit.Used
                ResetsAt = $limit.ResetsAt
                Stale = [bool]$limit.Stale
                Provider = $provider.Provider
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
    if ($Remain -lt 50) { return [System.Drawing.Color]::FromArgb(255, 204, 0) }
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
        $reset = ""
        if ($item.Stale) {
            $reset = " reset ready"
        } elseif ($item.ResetsAt) {
            $reset = " reset " + (Format-Duration ($item.ResetsAt - $now))
        }
        $parts += ("{0} {1}%{2}" -f $item.Label, [Math]::Round($item.Remain), $reset)
    }
    return ($parts -join " | ")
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

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:Snapshot = Get-UsageSnapshot
$script:ShowFloatingBar = -not $NoFloatingBar

$fontFamily = "Segoe UI"
$barFont = New-Object System.Drawing.Font($fontFamily, 8, [System.Drawing.FontStyle]::Bold)
$labelFont = New-Object System.Drawing.Font($fontFamily, 9, [System.Drawing.FontStyle]::Bold)
$smallFont = New-Object System.Drawing.Font($fontFamily, 7, [System.Drawing.FontStyle]::Regular)

$form = New-Object System.Windows.Forms.Form
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$form.ShowInTaskbar = $false
$form.TopMost = $true
$form.BackColor = [System.Drawing.Color]::FromArgb(30, 32, 35)
$form.ForeColor = [System.Drawing.Color]::White
$form.DoubleBuffered = $true
$form.Height = 34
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

function Get-BarWidth {
    param([object]$Snapshot)

    $items = @($Snapshot.Items)
    if ($items.Count -eq 0) { return 250 }

    $width = 12
    $lastGroup = ""
    foreach ($item in $items) {
        if ($item.Group -ne $lastGroup) {
            if ($lastGroup) { $width += 10 }
            $width += if ($item.Group -eq "C") { 54 } else { 48 }
            $lastGroup = $item.Group
        } else {
            $width += 6
        }
        $width += 56
    }
    return [Math]::Max(170, $width + 10)
}

function Set-FormPosition {
    $form.Width = Get-BarWidth $script:Snapshot
    $screen = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    if ($form.Left -le 0 -or $form.Top -le 0) {
        $form.Left = $screen.Right - $form.Width - 14
        $form.Top = $screen.Top + 10
    }
}

function Draw-Battery {
    param(
        [System.Drawing.Graphics]$Graphics,
        [int]$X,
        [int]$Y,
        [object]$Item
    )

    $remain = [Math]::Max(0, [Math]::Min(100, [double]$Item.Remain))
    $outer = New-Object System.Drawing.Rectangle($X, $Y, 50, 16)
    $inner = New-Object System.Drawing.Rectangle($X + 3, $Y + 3, 44, 10)
    $nub = New-Object System.Drawing.Rectangle($X + 51, $Y + 5, 3, 6)

    $borderPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(215, 220, 225), 1)
    $emptyBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(54, 58, 63))
    $fillBrush = New-Object System.Drawing.SolidBrush((Get-ColorForRemain $remain))
    $textBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::White)
    $shadowBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(15, 15, 15))
    $dimBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(215, 220, 225))

    $Graphics.FillRectangle($emptyBrush, $inner)
    $fillWidth = [int][Math]::Round($inner.Width * ($remain / 100))
    if ($fillWidth -gt 0) {
        $Graphics.FillRectangle($fillBrush, (New-Object System.Drawing.Rectangle($inner.X, $inner.Y, $fillWidth, $inner.Height)))
    }

    $Graphics.DrawRectangle($borderPen, $outer)
    $Graphics.FillRectangle($dimBrush, $nub)

    $limitLabel = switch ($Item.Label) {
        "C5" { "5h" }
        "CW" { "7d" }
        "CF" { "top" }
        "X5" { "5h" }
        "XW" { "7d" }
        default { [string]$Item.Label }
    }
    $text = "{0} {1}%" -f $limitLabel, [Math]::Round($remain)
    $size = $Graphics.MeasureString($text, $smallFont)
    $tx = $X + [Math]::Floor((50 - $size.Width) / 2)
    $ty = $Y + [Math]::Floor((16 - $size.Height) / 2) - 1
    $Graphics.DrawString($text, $smallFont, $shadowBrush, $tx + 1, $ty + 1)
    $Graphics.DrawString($text, $smallFont, $textBrush, $tx, $ty)

    $borderPen.Dispose()
    $emptyBrush.Dispose()
    $fillBrush.Dispose()
    $textBrush.Dispose()
    $shadowBrush.Dispose()
    $dimBrush.Dispose()

    return $X + 56
}

$form.Add_Paint({
    $g = $_.Graphics
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::ClearTypeGridFit

    $bg = New-Object System.Drawing.SolidBrush($form.BackColor)
    $g.FillRectangle($bg, 0, 0, $form.Width, $form.Height)
    $bg.Dispose()

    $items = @($script:Snapshot.Items)
    $x = 9
    $lastGroup = ""
    $labelBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(238, 238, 238))
    $dimBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(170, 178, 186))

    if ($items.Count -eq 0) {
        $g.DrawString("Claude/Codex usage not found", $labelFont, $dimBrush, 11, 8)
    } else {
        foreach ($item in $items) {
            if ($item.Group -ne $lastGroup) {
                if ($lastGroup) { $x += 7 }
                $groupText = if ($item.Group -eq "C") { "Claude" } else { "Codex" }
                $g.DrawString($groupText, $labelFont, $labelBrush, $x, 7)
                $x += if ($item.Group -eq "C") { 54 } else { 48 }
                $lastGroup = $item.Group
            } else {
                $x += 6
            }
            $x = Draw-Battery $g $x 9 $item
        }
    }

    $labelBrush.Dispose()
    $dimBrush.Dispose()
})

function New-TrayIconBitmap {
    param([object]$Snapshot)

    $bmp = New-Object System.Drawing.Bitmap(32, 32)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear([System.Drawing.Color]::Transparent)

    $items = @($Snapshot.Items)
    $minRemain = 100
    if ($items.Count -gt 0) {
        $minRemain = ($items | Measure-Object -Property Remain -Minimum).Minimum
    }

    $brush = New-Object System.Drawing.SolidBrush((Get-ColorForRemain $minRemain))
    $border = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(250, 250, 250), 2)
    $rect = New-Object System.Drawing.Rectangle(4, 7, 22, 16)
    $nub = New-Object System.Drawing.Rectangle(26, 12, 3, 6)
    $g.DrawRectangle($border, $rect)
    $g.FillRectangle($brush, $nub)
    $fill = [int][Math]::Round(18 * ($minRemain / 100))
    if ($fill -gt 0) {
        $g.FillRectangle($brush, (New-Object System.Drawing.Rectangle(6, 9, $fill, 12)))
    }

    $g.Dispose()
    $brush.Dispose()
    $border.Dispose()
    return $bmp
}

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$refreshItem = $menu.Items.Add("Refresh now")
$toggleItem = $menu.Items.Add("Hide floating bar")
$menu.Items.Add("-") | Out-Null
$openClaudeItem = $menu.Items.Add("Open Claude usage folder")
$openCodexItem = $menu.Items.Add("Open Codex sessions folder")
$menu.Items.Add("-") | Out-Null
$exitItem = $menu.Items.Add("Exit")

$notify = New-Object System.Windows.Forms.NotifyIcon
$notify.Text = "Claude/Codex Usage Battery"
$notify.Visible = $true
$notify.ContextMenuStrip = $menu

function Update-Ui {
    $script:Snapshot = Get-UsageSnapshot
    Set-FormPosition
    $form.Invalidate()

    $text = Get-SnapshotText $script:Snapshot
    if ($text.Length -gt 60) { $text = $text.Substring(0, 60) + "..." }
    $notify.Text = $text

    $bmp = New-TrayIconBitmap $script:Snapshot
    $oldIcon = $notify.Icon
    $notify.Icon = [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
    if ($oldIcon) { $oldIcon.Dispose() }
    $bmp.Dispose()

    if ($script:ShowFloatingBar) {
        if (-not $form.Visible) { $form.Show() }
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
    $path = Join-Path $HOME ".claude\MEMORY\STATE"
    if (Test-Path -LiteralPath $path) { Start-Process explorer.exe $path }
})
$openCodexItem.Add_Click({
    $path = Join-Path $HOME ".codex\sessions"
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

Update-Ui
[System.Windows.Forms.Application]::Run()
