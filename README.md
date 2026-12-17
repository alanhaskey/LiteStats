# LiteStats

<img src="docs/images/icon.png" width="110" align="right" alt="LiteStats icon" />

![Platform](https://img.shields.io/badge/platform-macOS%2014%2B-black)
![Version](https://img.shields.io/badge/version-2.2.0-blue)
![License](https://img.shields.io/badge/license-MIT-green)

**A lightweight system monitor that lives in the MacBook notch.**

Hover the notch and a panel drops down with CPU, GPU, memory, network, disk, temperature and fans.
Move away and it tucks itself back in — no menu bar space, no Dock icon.

*[中文说明 →](README.zh-CN.md)*

![Panel](docs/images/panel.png)

## Features

- **Hidden in the notch** — the collapsed state blends into the notch itself, pixel by pixel
- **Hover to open** — pause for about 0.3 seconds, or click to open and pin immediately. Passing through or dragging won’t open the panel
- **Everything at a glance** — CPU (total + per core), GPU, memory, network, disk, temperature, fans
- **Optional indicators** — show one metric on each side of the notch while collapsed
- **External displays too** — screens without a notch get a small always-visible pill at the top center
- **Local history** — a calendar of past days, hourly load and per-app usage, stored only on your Mac
- **Light on resources** — roughly 0.1% CPU and 16 MB of memory at idle
- **English / 简体中文** — follows the system language, switchable in Settings
- **No dependencies** — pure Swift and system frameworks

| Indicators | Collapsed pill (external display) | History |
| --- | --- | --- |
| ![Indicators](docs/images/indicators.png) | ![Pill](docs/images/slot.png) | ![History](docs/images/history.png) |

## Requirements

macOS 14 or later, Apple Silicon.

## Install

1. Download `LiteStats-2.2.0.dmg` from [Releases](https://github.com/alanhaskey/LiteStats/releases)
2. Open it and drag **LiteStats** into *Applications*
3. Launch it — the app runs in the background with no Dock icon

> The app is not code-signed or notarized, so on first launch macOS asks you to confirm:
> **right-click the app → Open**, or run
> `xattr -d com.apple.quarantine /Applications/LiteStats.app`

## Usage

| Action | Result |
| --- | --- |
| Pause over the notch or an indicator | Panel expands; data refreshes every second |
| Move the pointer onto the panel | It stays open while you read |
| Move the pointer away | Panel collapses and sampling slows down |
| Click the notch or the panel | Pins it open (click again to unpin) |
| Hover over uptime on the Monitor tab | See the last boot date and time. Uptime includes sleep; recorded activity does not. |
| Menu bar icon | History (⌘H) · Activity Monitor · Settings (⌘,) · Quit (⌘Q) |

**Settings** let you choose which metric (if any) sits on each side of the notch, how wide those
sides are, how often data refreshes, which display the panel uses, and whether to launch at login. On notched displays, adjust Indicator height in one-pixel steps in the panel settings. Reset returns both sides to the automatic height.

**History** switches between Top apps, Load events and AI usage without losing the selected dates. Click the date header or Custom dates. Select one day and apply, or choose a second date for an inclusive range across months or years. Both fields are editable. The sidebar offers Today, Yesterday, Last 7/30 days, This month and This year. System comparisons use completed, recorded hours shared with the previous equal-length period, falling back to matched days for archived data.

- In Last 7 days or This month, click a day and then an hour to see which processes used resources. Choose Full day to clear the filter.
- App rows show CPU time, sampled peak memory and total traffic. Per-app history is kept for 7 days by hour and 40 days by day. Missing hourly data is never estimated from daily totals.
- Refresh with ⌘R or clear history at any time. Data stays on your Mac.

### AI monitoring (optional, off by default)

Enable **Settings → AI monitoring** and add Codex and/or DSH NEXT. Each tool gets a row you can rename, hide or reorder. Click a row for model details, comparisons and adaptive charts, including a rolling hour in five-minute bins. Today compares with yesterday up to the same local time. Month and year compare with the same point in the previous month or year.

- **Local tokens**: imports supported JSONL and Zstandard sessions from `~/.codex/sessions`, `~/.codex/archived_sessions` and/or `~/.dsh/sessions`, then watches for writes and checks every 30 seconds as a fallback. No CC Switch, proxy or key required. Only add tools whose logs you agree to read. Logs may be incomplete; switching accounts within one tool mixes their usage.
- **Optional balances**: for Codex, verify the HTTPS relay URL, select USD or CNY, and supply your own key in the app. It stays in Keychain. LiteStats reads `balance` from a Bearer GET to `{baseUrl}/user/balance` once a minute by default (also 30 seconds or 5 minutes). DSH NEXT can use an official API key for the same account at `https://api.deepseek.com/user/balance` without a plugin. Alternatively, use the [optional Host bridge](tools/dsh-balance/README.md) for minute updates with your DSH login. Both display the paid balance excluding grants. Plugin snapshots expire after 15 minutes. Disable the bridge separately inside DSH to stop it.
- **Costs**: The panel estimates local usage at the currently configured rates per million new input, cached and output tokens. Enter a model name or `*` as fallback. Selected DeepSeek CNY [reference prices](https://api-docs.deepseek.com/zh-cn/quick_start/pricing/) are included as of Dec 17, 2026, without holiday adjustments. If rates are missing, the panel sums decreases between consecutive balance snapshots. Increases are ignored; other devices may contribute and simultaneous top-ups can mask spending. Neither is an itemized bill. A dash means insufficient data.
- **Privacy**: usage, timestamps, model names, deduplication IDs, file checkpoints and balance samples are stored locally in `~/Library/Application Support/LiteStats/AI/` without additional encryption. No chat contents or code are retained. Hiding a row continues collection; disabling monitoring pauses it. Remove the account to delete LiteStats data and saved key for that tool. Source logs are not deleted and can be reimported. System history is cleared separately.

### Load events

Go to **History → Events**. Orange dots mark days or hours with events. Select a bar to narrow the list, then open an event and hover over its timeline to inspect individual samples and process peaks.

An event requires 5 seconds of sustained CPU ≥ 85%, GPU or memory ≥ 90%, combined traffic ≥ 20 MB/s, or serious/critical system thermal pressure. High load does not necessarily indicate a fault. The busiest processes are observations, not a causal diagnosis. Missing measurements are shown explicitly.

Recording starts with this build, not retroactively. Up to 64 events are kept locally for 30 days and removed by Clear history.

[Event list](docs/images/events.png) · [Timeline](docs/images/event-detail.png) (simulated data)

### Notch tools

- **Panel**: icon-only navigation. In Settings → Panel, adjust the expanded panel from 75% to 150% or reset to 100%. The collapsed notch and indicators retain their size.
- **Shelf**: when nonempty, this is the default tab on hover or click. Newly saved macOS screenshots (⌘⇧3, ⌘⇧4) are automatically staged as references without changing the clipboard. Disable this in Settings → Tools. Open LiteStats settings or restart after changing the screenshot folder. The red Clear action immediately removes references, never the original files. Drag Finder files or folders toward the notch. Regular local files and folders use persistent bookmarks. Drag individual rows, a selection, or all items out. Hold and drag **Drag ZIP** until the archive is ready to send a selection (or everything if nothing is selected) as one file. Directories and repeated names are supported. A successful external drop removes the references only; cancellation keeps them. Use ZIP when the receiving app may accept only some files: drag results are per session, not per file. The shelf and clipboard show image and video previews. Files from private app containers or temporary folders are automatically copied on drop, so they can be dragged out after the source disappears. Temporary storage is not an archive: drop into Finder for a permanent copy. Missing originals or disconnected volumes may make references unavailable.
- **Clipboard**: opt in once on the Clipboard tab. Pause and resume in Settings → Tools → Clipboard. Stores 100 recent items plus favorites, including text, code, links, PNG/TIFF images and file references. Click to copy, drag to reuse or send files to the shelf. A single supported image file offers both image data and a file URL. Option-click to copy just the image. Groups, oversized or unsupported files keep their file representation. Data is local and not separately encrypted. Explicitly marked sensitive and transient items are skipped, but unmarked secrets may still be recorded. Pause before copying private content.
- **Fan control (experimental)**: open the fan tab in the notch panel to see measured and target RPM. Choose Boost or Fixed RPM. Select Use system to release control. Manual modes default to no timer, with optional 5-, 10- or 30-minute timers. Boost waits for macOS to start each fan, then adds a percentage of its system target at takeover (e.g. 3,200 RPM + 25% → 4,000 RPM), capped at the hardware maximum. It does not track a changing system target or compound the boost. Fixed RPM uses 100 RPM steps and can start stopped fans. With no timer, reapplying the same mode updates its target without releasing the fans first. “Adjusting speed” means measured RPM has not yet reached the target. Switching tabs, collapsing the panel and display sleep do not stop control. System sleep releases the fans. On wake, an untimed plan resumes only after confirmed release, valid authorization and renewed safety checks.
  - Boost: at a peak chip temperature of 90°C, the target is at least 90% of each fan’s maximum. At 95°C or serious thermal pressure, Boost requests maximum speed. Higher levels take effect immediately; lower levels require five seconds. These are app policies, not measured fan speeds.
  - Critical thermal pressure temporarily returns control to macOS without resetting the timer. After five seconds out of critical pressure, Boost uses the new system targets and current temperature.
  - Fixed RPM stops at 90°C or serious or critical pressure. From 80°C it also stops if the requested RPM is below the system target at takeover. Expired timers, manual stops, hardware faults and app restarts do not trigger automatic takeover.

Install & apply asks for administrator approval to install an on-demand helper. Reuse is limited to the same user and signed build. Updating or re-signing may require approval again. Restore system control and use the … button on the fan tab to uninstall the service with administrator approval.

Experimental fan profiles cover 32 single- and dual-fan MacBook Pro model identifiers from M1 to M6, including listed Pro and Max variants. Not all firmware versions have been tested. Intel, MacBook Air and unknown models remain read-only. A read-only check of fan count, modes, RPM limits and chip temperature runs before requesting installation privileges. Quit other fan utilities first. Never run the main app as root. Recovery cannot be guaranteed if the helper is killed or firmware rejects a write. If restoration is unconfirmed, retry system control; shut down if that fails. Installation, hardware writes and restoration still require an authorized test.

## Build from source

Only SwiftPM is required; there is no Xcode project.

```bash
git clone https://github.com/alanhaskey/LiteStats.git
cd LiteStats
./scripts/build-app.sh release
open "dist/LiteStats.app"
```

Useful scripts: `./scripts/run.sh` (run in the foreground), `./scripts/test.sh` (unit tests),
`./scripts/run.sh --selftest` (headless self-check).

## Learn more

Implementation notes, measured numbers and the pitfalls found along the way live in
[docs/architecture.md](docs/architecture.md).

## License

[MIT](LICENSE) © 2026 alanhaskey

Temperature and fan readings rely on undocumented Apple HID sensors. They are optional — if the
system does not report them, LiteStats simply shows nothing.
