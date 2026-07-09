# Claude/Codex Battery for Windows

A small Windows tray and floating-bar monitor inspired by
[`dennykim123/claude-codex-battery`](https://github.com/dennykim123/claude-codex-battery).

This is an unofficial Windows experiment, not affiliated with the original
project.

It reads local usage files only:

- Claude Code: `%USERPROFILE%\.claude\MEMORY\STATE\usage-cache.json`
- Codex: `%USERPROFILE%\.codex\sessions\**\*.jsonl`, parsing only `rate_limits`

No credentials, auth files, browser cookies, or conversation text are read.

## Run

Double-click:

```bat
Start-Battery.cmd
```

You should see a small always-on-top bar near the upper-right of the screen,
plus a tray icon near the clock. Left-click the tray icon to show or hide the
floating bar. Right-click it for refresh and exit.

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
- Codex batteries are shown as 5-hour and weekly windows.
- The number inside each battery is the remaining percent.
- Green means 50% or more remains, yellow means under 50%, red means under 20%.

## License

MIT
