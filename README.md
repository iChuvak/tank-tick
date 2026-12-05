<p align="center">
  <img src="docs/icon.png" width="128" alt="Tank Tick icon">
</p>

<h1 align="center">Tank Tick</h1>

<p align="center">
  How much is left in the tank? A native macOS menu bar app showing your <b>Claude</b> (Pro/Max) and <b>ChatGPT</b> (via Codex) plan limits — with reset timers, a pace forecast and 7‑day history.
</p>

<p align="center">
  <img src="docs/screenshot.png" width="320" alt="Tank Tick menu">
</p>

## What you get

**Menu bar** — two small stacked numbers: Claude weekly limit (all models) on top, Claude weekly · Fable below. Muted green / amber / red by usage. Accounts without a Fable cap show the weekly number alone. ChatGPT is in the dropdown only.

**Dropdown**

- Claude: session (5h), week (all models), per‑model weekly caps such as week · Fable (from the API's `limits` array), extra usage — each as a progress bar with reset countdown
- ChatGPT · Codex: session (5h), week
- **Forecast** under each window: *"At current pace: ~71% at reset · fits"* or *"At current pace: 100% by ~15:05"* — recent consumption extrapolated to the end of the window. "Recent" scales with the window: the last 30 minutes for a 5‑hour window, the last 6 hours for a weekly one (so one busy half hour doesn't predict a blown week). Shows *"No recent usage · ~42% at reset"* when nothing was consumed lately and *"Forecast available in ~8 min"* until enough samples exist (15 min for 5h windows, 3 h for weekly). It extrapolates observed consumption; it does not predict what you'll do next.
- **Last 7 days** — one line with the week's peak 5‑hour usage and when it happened
- Refresh, links to the official usage pages, launch at login

**Notifications** when any window crosses 80% and 95% (once per reset window).

## Install

Requirements: macOS 12+ (launch at login needs 13+), Xcode Command Line Tools (`xcode-select --install`), and at least one of:

- [Claude Code](https://docs.claude.com/en/docs/claude-code) signed in (`claude` → `/login`)
- [Codex CLI](https://github.com/openai/codex) signed in with your ChatGPT account (`codex login`)

```bash
git clone https://github.com/iChuvak/tank-tick.git
cd tank-tick
./build.sh
cp -R build/TankTick.app /Applications/
open /Applications/TankTick.app
```

On first launch:

- macOS asks whether `security` may read the Keychain item — click **Always Allow**
- allow notifications if you want the 80/95% alerts
- click **Sign in with Claude…** in the menu once: the browser opens claude.ai, you approve, and Tank Tick keeps its own login from then on (no need to keep running `claude`)
- enable **Launch at login** from the menu (do this after copying to `/Applications`)

No Xcode project, no dependencies — `build.sh` compiles the sources with `swiftc`, assembles the `.app`, renders the icon and ad‑hoc signs it.

## How it works & caveats

**Claude** — Tank Tick signs in to claude.ai on its own (**Sign in with Claude…**): the same OAuth flow Claude Code uses (public client id, PKCE, redirect to a localhost port), asking only for the `user:profile` scope — enough to read usage, not enough to run models or create API keys. The token pair lives in the app's own Keychain item `TankTick-credentials` and is refreshed by the app 10 minutes before it expires. Until you sign in, or if that sign‑in stops working, the app falls back to Claude Code's login — which only lasts while you use `claude` regularly, because only Claude Code may refresh its own token (refresh tokens rotate; refreshing it from here would sign Claude Code out). Claude Code's credential is only ever read, never written. **Sign out of Claude (Tank Tick)** deletes the app's own login.

**ChatGPT** — reuses the Codex CLI's login. Summary of sources:

| | Credentials | Endpoint |
|---|---|---|
| Claude | own Keychain item `TankTick-credentials`; fallback: Claude Code's `Claude Code-credentials` (read‑only) | `api.anthropic.com/api/oauth/usage` |
| ChatGPT | `~/.codex/auth.json` (or `$CODEX_HOME/auth.json`) | `chatgpt.com/backend-api/wham/usage` |

Tokens are only ever sent to Anthropic / OpenAI hosts. Nothing is sent anywhere else; history and recent pace samples are local JSON files in `~/Library/Application Support/TankTick/`.

**Token refresh.** Tank Tick refreshes only tokens it owns: its own Claude sign‑in, and Codex's `auth.json` (written back so the Codex CLI keeps working). If data can't be refreshed, the section header shows *"data from HH:MM"* and the menu bar number turns into a dash after 15 minutes, so stale numbers never pass as current.

**Polling.** Every 5 minutes, doubling up to 30 minutes after a 429; also on menu open (if data is older than a minute) and right after waking from sleep. The usage endpoints rate‑limit aggressively, so the app stays conservative.

**Caveats.** These endpoints and OAuth client ids are not publicly documented (Tank Tick's own Claude sign‑in uses Claude Code's client id, as other community tools do); Anthropic or OpenAI may change or restrict them at any time, which would break this app (and the other community tools that use them). The ChatGPT numbers are the limits your ChatGPT plan grants to Codex — the app cannot read the ChatGPT web app's own counters. Use at your own discretion.

## Layout

```
Sources/
  OwnLogin.swift      Tank Tick's own Claude sign-in: browser OAuth + PKCE, localhost callback, own Keychain item, refresh
  Credentials.swift   Claude Code token: Keychain read (read-only fallback)
  UsageAPI.swift      Anthropic usage endpoint
  CodexAPI.swift      Codex auth.json, ChatGPT usage endpoint, token refresh
  History.swift       daily peak storage (30 days)
  PaceTracker.swift   recent-rate samples per quota window, persisted (forecast input)
  main.swift          status item, menu, progress bars, forecast, notifications
icon/                 app icon source + iconset
build.sh, Info.plist  .app bundle via swiftc, no Xcode project
```

Thresholds, colours and the polling interval are plain constants at the top of `main.swift`.

## Acknowledgements

The endpoint shapes and the Keychain/`auth.json` handling were worked out by reading these projects:

- [steipete/CodexBar](https://github.com/steipete/CodexBar) — Codex OAuth refresh flow and `wham/usage` models
- [nicholaspsmith/claude-usage-menubar](https://github.com/nicholaspsmith/claude-usage-menubar) — Claude OAuth refresh and the reasoning behind reading Keychain through `/usr/bin/security`
- [lautisen/claude-usage-menubar](https://github.com/lautisen/claude-usage-menubar) — Anthropic usage response format

Not affiliated with Anthropic or OpenAI. "Claude" and "ChatGPT" are trademarks of their respective owners.

## License

MIT — see [LICENSE](LICENSE).
