# Cadence

<div align="center">

**A lightweight macOS menu bar app that monitors Grok Build, Codex, and Claude limits.**

[![macOS](https://img.shields.io/badge/macOS-13.0%2B-blue?logo=apple)](https://github.com/andyfraussen/cadence)
[![Architecture](https://img.shields.io/badge/architecture-Universal%20(Apple%20Silicon%20%2B%20Intel)-brightgreen)](#)
[![Swift](https://img.shields.io/badge/Swift-5.9%2B-orange?logo=swift)](https://swift.org)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

*Turns your Grok Build plan into a safe daily budget so you can pace yourself through the billing cycle.*

</div>

---

## Overview

If you use a **Grok Build** plan, included usage resets with your billing cycle. Coding intensely early in the cycle can leave you stranded on throttled speeds for the rest of it.

**Cadence** lives quietly in your macOS menu bar. It detects installed Grok Build, ChatGPT/Codex, and Claude Code clients, then checks their available limits every minute (Claude every five minutes, because its usage endpoint rate-limits aggressively). Weekly Codex and Claude limits and the Grok Build plan get a **fixed daily budget**, with optional **weekday-only pacing**. Codex cards use a purple accent and Claude cards a clay accent. Grok Build does not have to stay open: Cadence renews the saved sign-in itself. A device-bound sign-in still needs the desktop app open.

<img src="docs/dashboard.png" width="390" alt="Cadence dashboard showing quota pools with safe daily budgets">

---

## Features

- **Automatic Session Sync**: Reads your Grok Build desktop session from local storage and renews it in memory when the access token expires, so usage keeps loading after you quit the app. If Keychain access needs approval, click **Refresh** or **Settings → Retry** and choose **Always Allow** in the macOS dialog. The prompt says “Cursor Safe Storage”. Launch and background checks stay quiet. No copying tokens or pasting API keys. Cadence never writes the session back.
- **Independent Quota Pools**: Tracks the **Plan** (included Grok Build models), **Other Models** (Claude, GPT), and **Grok Bot** (weekly pool) with separate countdowns. The menu bar shows the plan as `P`.
- **Codex Limits**: Uses the Codex executable bundled with the ChatGPT desktop app when available, falling back to an installed Codex CLI. It reads the signed-in account through the local Codex app server. The weekly card tracks today's use against a fixed daily budget.
- **Claude Limits**: Shows the 5-hour session and weekly limits for the account signed in to Claude Code. Cadence reads that sign-in from the login keychain (or `~/.claude/.credentials.json`) and renews it when the access token expires, so Claude Code does not have to be running. The new refresh token is written back to the same place; use **Refresh** or **Settings → Retry** if Keychain access needs approval.
- **Automatic Provider Detection**: Grok Build, Codex, and Claude appear when their local installs are found. Each has a Settings switch to hide it; your choice is saved. Grok Bot can be switched off separately when Grok Build is enabled.
- **Smart Pacing Math**:
  - **Fixed Daily Budget**: Sets an allowance on the first successful refresh each local day and keeps it steady as you spend. Savings and overspending feed into the next day’s allowance.
  - **Today’s Progress**: Shows quota used versus today’s budget and how much is still available. The bar turns amber at 80% and red when over budget, with explicit over-budget text.
  - **Reset Countdown**: Shows days remaining, or hours and minutes when the reset is today.
  - **Workday Pacing**: Excludes weekends so you can budget for Monday–Friday workflows.
- **Native Menu Bar Presence**:
  - Monochrome Cadence C icon and/or live remaining percentages directly in your menu bar.
  - Choose between: *Logo only*, *Limits only*, or *Both*.
  - The plan appears as `P`, the Codex limit as `Cx`, and the Claude limit as `Cl` when enabled.
- **100% Private & Secure**:
  - Cursor requests go directly to Cursor's API (`https://api2.cursor.sh`); Codex requests use the signed-in local Codex CLI; Claude requests go directly to Anthropic's API (`https://api.anthropic.com`).
  - No intermediate servers, no telemetry, no tracking, and no external dependencies.
  - Automatic-only authentication follows Cursor's active desktop session; any legacy manual-mode preferences are removed on launch.
  - Codex authentication stays in Codex. Cadence sends `account/rateLimits/read` over a local app-server process and never reads or stores Codex tokens.
- **Lightweight Native Swift**:
  - Native binary (~600KB per architecture). No Electron, no Chromium, and no background Python/Node server required to run.
  - Runs on Apple Silicon and Intel Macs running macOS 13+.

---

## Installation

### Build from Source (Recommended)

Building directly from source has zero external runtime or package dependencies. Build time depends on your Mac and whether you build both architectures.

The default build uses local ad-hoc signing, not Developer ID signing or notarization. Locally built apps generally avoid download quarantine, but macOS security policy and inherited quarantine attributes can still affect launch.

#### Requirements
- macOS 13.0 or later
- Xcode Command Line Tools (`xcode-select --install`)
- For Claude limits: [Claude Code](https://claude.com/claude-code) signed in with a Claude subscription (Pro, Max, Team, or Enterprise).
- For Codex limits: the ChatGPT desktop app with Codex signed in, or an installed, signed-in [Codex CLI](https://developers.openai.com/codex/cli/). Cadence searches common install locations automatically.

#### Quick Start

```bash
# 1. Clone the repository
git clone https://github.com/andyfraussen/cadence.git
cd cadence

# 2. Build the app (Apple Silicon or Intel native)
npm run build:mac
# Or directly without Node/npm:
# bash macos/build.sh

# 3. Move to Applications and open
cp -R dist/Cadence.app /Applications/
open /Applications/Cadence.app
```

Sign in to the Grok Build desktop app. Cadence checks quietly on launch and in the background, including after you quit Grok Build. If access needs approval, click the dashboard **Refresh** button or **Settings → Retry**. When macOS asks to read “Cursor Safe Storage” or “Claude Code-credentials”, enter this Mac's login password and choose **Always Allow**. That is not your Google password. A local rebuild can require approval again because ad-hoc signing does not preserve the app's identity across different binaries.

Release notes are in [CHANGELOG.md](CHANGELOG.md).

> [!TIP]
> To verify everything before running, run the test suite:
> ```bash
> npm run test:mac
> ```

---

### Why We Recommend Building from Source

Building from reviewed source lets you inspect the code accessing your Cursor session, without third-party runtime packages. It is not a guarantee of trust or a bypass of macOS security policy.

Downloaded ad-hoc builds may be blocked by Gatekeeper. Verify the source and release checksum before opening them; a checksum detects corruption but does not establish the publisher's identity. Prefer Developer ID-signed, notarized releases when available. For a build you trust, follow the **Open Anyway** instructions in System Settings → Privacy & Security, if macOS offers them. Do not disable Gatekeeper or clear unrelated extended attributes. See `macos/SHARING.md` for distribution details.

---

## How the Pacing Math Works

The daily budget is a visual pacing guide; it does not block usage. It applies to the Grok Build plan, weekly Codex, and Claude limits. Shorter Codex windows show remaining usage and reset time without a daily budget. All displayed spending percentages are shares of your **total provider quota**, not percentages of the daily budget.

On the first successful refresh each local day, Cadence sets a budget from the starting balance divided by the days remaining until reset. That allowance stays steady for the day under the same pacing setting. Savings or overspending affect the next day’s budget.

- **All days**: Starting remaining quota ÷ calendar dates remaining.
- **Weekday mode**: Starting remaining quota ÷ weekdays remaining. Weekends are excluded from the divisor, but holidays are not.

Both modes count local calendar dates overlapping the interval up to, but not including, reset. Partial dates count as one; daylight-saving days are still one date. A reset exactly at midnight excludes that date.

For example, **2.1% used / 3.5% budget** means **1.4% available today**. Spending 4.2% against that budget shows **0.7% over today’s budget**.

- **Below 80% of the daily budget**: Neutral progress bar.
- **At least 80%, but not over budget**: Amber progress bar.
- **Over budget**: Red progress bar and explicit over-budget text.
- **Stale data**: Daily pacing is hidden until fresh usage is available. An overall balance below 10% also has a separate red warning.

Daily baselines survive app restarts. On first use or a new quota cycle, tracking starts from the first observed balance; earlier spending is not reconstructed. On subsequent days, usage since the previous observation is attributed to today, so spending while the app was closed can include earlier days. The budget is established when fresh data arrives, not by a guaranteed midnight reading.

---

## Security & Privacy

1. **Authentication**: Grok Build stores your session in `~/Library/Application Support/Cursor/User/globalStorage/state.vscdb`. The app opens this database with `SQLITE_OPEN_READONLY` and never writes to it. When the session is sealed (`cursor-safe-storage:v1:`), Cadence decrypts it with the `Cursor Safe Storage` login-keychain item. Only an explicit **Refresh** or **Retry** permits a password dialog; launch and background checks report that access needs approval instead. The storage key stays in memory for the rest of the launch and is never written to disk. Cadence does not receive your Mac login password. When the access token expires, Cadence renews it with the saved refresh token and keeps the new token in memory only. A device-bound sign-in (`session_rt_`) cannot be renewed this way; open Grok Build for that one.
2. **Network**: Ephemeral `URLSession` requests target `https://api2.cursor.sh/aiserver.v1.DashboardService/GetCurrentPeriodUsage` and `GetSandUsageStatus`. An expired sign-in is renewed with `POST https://api2.cursor.sh/oauth/token`. Daily pacing baselines and last observed usage are saved locally in UserDefaults so budgets survive restarts. Hidden Grok Bot does not refresh; visible pools publish independently.
3. **Legacy tokens**: Manual-token authentication is no longer supported. Old Cadence Keychain entries are neither read nor deleted; you may remove the `dev.fraussen.cadence` / `cursor-session` entry yourself in Keychain Access.
4. **Codex**: The optional Codex section starts the local `codex app-server --stdio` process and calls the [documented limits method](https://learn.chatgpt.com/docs/app-server). It prefers the executable bundled with ChatGPT and can use an installed CLI as a fallback. The bundled executable location may change with ChatGPT updates. No Codex credential is copied into Cadence. Only the core `codex` bucket is shown; other account or model-specific buckets are not combined into it.
5. **Claude**: The optional Claude section calls `GET https://api.anthropic.com/api/oauth/usage` with Claude Code's OAuth access token, read from the `Claude Code-credentials` keychain item or `~/.claude/.credentials.json` (`CLAUDE_CONFIG_DIR` is honored). This endpoint is what Claude Code itself uses for `/usage`, but it is undocumented and may change. When the access token is within five minutes of expiry, or the usage call returns 401, Cadence renews it with `POST https://platform.claude.com/v1/oauth/token` and writes the rotated refresh token back to the store it came from. Other fields in the credential file are left as they are. A sign-in Claude Code replaces in the meantime is not overwritten. Only the 5-hour and weekly all-model windows are shown.

---

## License & Disclaimer

This project is open-source under the [MIT License](LICENSE).

*Disclaimer: This is an independent open-source tool and is not officially affiliated with, endorsed by, or sponsored by Anysphere (Cursor) or xAI (Grok).*
