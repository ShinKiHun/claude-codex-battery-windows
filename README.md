# Claude/Codex Battery for Windows

A small Windows tray and floating-bar monitor inspired by
[`dennykim123/claude-codex-battery`](https://github.com/dennykim123/claude-codex-battery).

This is an unofficial Windows experiment, not affiliated with the original
project.

## Two editions

- **`ClaudeCodexBatteryTaskbar.ps1` — taskbar edition (recommended).** A
  transparent bar that sits *on* the taskbar and blends in (no gray box), Claude
  accounts only, labeled by email prefix. It auto-places itself based on your
  taskbar's icon alignment: a **center-aligned** taskbar puts the bar on the
  **left** (the right is crowded by the tray), a **left-aligned** taskbar puts it
  on the **right**. Override with `-Side Left|Right|Auto` and nudge with
  `-LeftMargin` / `-RightMargin`.
  - **Launch:** run `Install-StartMenu.ps1` once, then Start → type
    "Claude Battery" → Enter (single instance; a second launch just no-ops).
  - **Close:** right-click the bar (or its tray icon) → Exit. Reopen from Start.
- **`ClaudeCodexBattery.ps1` — original floating edition.** Gray floating bar with
  both Claude and Codex, shown above the taskbar. Start via `Start-Battery.cmd`.

Both read usage the same way:

It reads account usage from the same local sources the official tools use:

- **Claude Code:** calls `GET https://api.anthropic.com/api/oauth/usage` — the
  exact endpoint the `/usage` screen uses. This returns **server-side,
  account-wide** utilization (5-hour window, 7-day window, and scoped top-model
  weekly limit), so it reflects usage from all your devices and claude.ai, not
  just this machine's logs. The OAuth access token that Claude Code already
  stored in `%USERPROFILE%\.claude\.credentials.json` is read **read-only** to
  authenticate the call. The token file is never modified, so the CLI's login
  can't be broken. The last successful response is cached under
  `%LOCALAPPDATA%\ClaudeCodexBattery\claude-usage.json`; if the token has
  expired (it is short-lived and auto-refreshed whenever you run Claude Code),
  the cached snapshot is shown instead, dimmed as stale.
- **Codex:** asks the local Codex app-server for `account/rateLimits/read` and
  `account/usage/read`, then falls back to
  `%USERPROFILE%\.codex\sessions\**\*.jsonl`, parsing only `rate_limits`.

No passwords, browser cookies, or conversation text are read, and no token is
ever copied by hand or written back to disk.

## Multiple Claude accounts

Claude Code stores only the **one** account you are currently logged in to
(`~/.claude/.credentials.json`), and that login is global — it is the same in
every folder. This tool still shows as many accounts as you like, side by side.

**It happens automatically.** While the HUD is running, just log each account in
to Claude Code once:

```
claude        # /login  ->  account A
claude        # /login  ->  account B
...
```

Within one refresh cycle the HUD notices the logged-in account and saves a copy
of the token Claude Code already stored (under
`%LOCALAPPDATA%\ClaudeCodexBattery\accounts\`). From then on that account keeps
showing even after you log out or switch away — no manual step, no token copying.

Each account is labeled on the HUD by its email prefix (e.g. `claude.jhlee`). The
account currently logged in to the CLI is read live and never refreshed by this
tool; the others are kept alive in the background with their own refresh tokens
(valid ~30 days, auto-rotated on each poll, so the HUD only needs to run once a
month to keep them fresh). Duplicates are removed by email, so the active account
never shows twice.

If you prefer to register an account explicitly (for example without waiting for a
refresh cycle), run `Save-ClaudeAccount.ps1` while it is logged in — it does the
same capture on demand.

> Note: because the background accounts share the same refresh tokens Claude Code
> uses, in the rare event a provider rotates a token you may occasionally need to
> `/login` an account again — the HUD then re-captures it automatically.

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
- Codex batteries are shown as 5-hour and weekly windows. A monthly-credit
  battery only appears when the Codex app-server actually returns it
  (`individualLimit` / `credits.balance`). On some plans (for example `edu`) the
  app-server returns `individualLimit: null` and `credits.balance: null`, so the
  monthly `3,658 / 20,000` style figure is simply **not available from any local
  Codex source** — the data is not in the response, so it cannot be shown.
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
