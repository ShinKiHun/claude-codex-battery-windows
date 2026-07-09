# Claude/Codex Battery for Windows

A small Windows tray and floating-bar monitor inspired by
[`dennykim123/claude-codex-battery`](https://github.com/dennykim123/claude-codex-battery).

This is an unofficial Windows experiment, not affiliated with the original
project.

It reads local usage data only:

- Claude Code: `%USERPROFILE%\.claude\MEMORY\STATE\usage-cache.json`
- Codex: first asks the local Codex app-server for `account/usage/read` and
  `account/rateLimits/read`, then falls back to
  `%USERPROFILE%\.codex\sessions\**\*.jsonl`, parsing only `rate_limits`

No credentials, auth files, browser cookies, or conversation text are read.

## Run

Double-click:

```bat
Start-Battery.cmd
```

You should see a small always-on-top bar near the upper-right of the screen,
plus a tray icon near the clock. Left-click the tray icon to show or hide the
floating bar. Right-click it for refresh and exit.

Hover over the floating bar to see what each item means. Battery-shaped items
show remaining percent for rate-limit windows or monthly credit limits.

By default it refreshes every 60 seconds. Use the tray menu's refresh command
for an immediate manual update.

## Install on login

Run in PowerShell:

```powershell
.\Install-Startup.ps1
```

To remove it from startup:

```powershell
.\Uninstall-Startup.ps1
```

## Quick data check

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\ClaudeCodexBattery.ps1 -Once
```

## Notes

- `C` means Claude and `X` means Codex.
- Claude batteries are shown as 5-hour, weekly, and scoped top-model weekly
  limits when present.
- Codex batteries are shown as monthly, 5-hour, and weekly windows when the
  local Codex app-server exposes them. Otherwise it shows the available 5-hour
  and weekly windows from local session logs.
- The number inside each battery is the remaining percent.
- Raw Codex token usage can be shown with `-ShowTokenUsage`, but it is hidden by
  default because it does not tell you how much quota remains.
- Green means 60% or more remains, yellow means under 60%, orange means under
  40%, and red means under 20%.
- Usage is read from the current Windows user's local Claude/Codex files. This
  tool does not ask for account credentials and does not switch accounts by
  itself.

## License

MIT
