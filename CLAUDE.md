# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

TouchStats is a macOS menu-less agent app that parks a live stats widget in the
Touch Bar. It draws system stats — CPU%, RAM%, network up/down, CPU temp + fan RPM
(CPU/RAM/temp each with a neon progress bar) — followed by a **Claude Code usage
card**: an app badge, the most recently used model, a status dot, and two budget
meters (spend in the last 5 hours and last 7 days). Requires a Touch Bar Intel Mac;
temperature and fans come from the Intel-only AppleSMC.

By default it lives in the **Control Strip** (right of the bar) as a collapsed CPU
glyph. Tapping the glyph presents the full strip as a **centered system-modal Touch
Bar with an X close button**; tapping X collapses back to the glyph. This leaves the
frontmost app's own Touch Bar controls alone until you ask for the widget.

## Build & run

Swift Package Manager, macOS 12+, one executable target (`TouchStats`). Use the
Makefile — plain `swift run` will **not** work (see "hard constraints").

```
make run     # stop + build release + bundle + open the .app
make app     # build release + bundle into build/TouchStats.app (no launch)
make build   # swift build -c release only
make stop    # pkill -x TouchStats
make clean   # rm -rf .build build
```

There are no tests, linter, or logging. Verifying a change means `make run` on
Touch Bar hardware and looking at the bar. The `.vscode/launch.json` Debug/Release
configs launch the **bare binary**, so the tray item never appears (see "hard
constraints"). They're useful only for stepping through sampler code.

Environment overrides:

- `TOUCHSTATS_CONTROLSTRIP=0` — squat the **app region** (next to esc) with the
  full strip always shown, instead of the default tap-to-expand Control Strip
  glyph. This covers the frontmost app's Touch Bar controls (that's the trade-off).
- `TOUCHSTATS_BUDGET_5H`, `TOUCHSTATS_BUDGET_WK` — dollar budgets the Claude card's
  two meters fall back to (defaults `30` and `300`). Only used when the real plan
  limits aren't available; see "Claude usage" below.
- `TOUCHSTATS_PLACEMENT` — only in app-region mode: `1` (default) takes the app
  region; `0` claims the full bar width including the Control Strip.

## Hard constraints (learned the hard way — do not "fix")

- **Must run from a real `.app` bundle**, not the bare `.build/release` binary —
  the Touch Bar system tray silently ignores unbundled binaries. `Scripts/bundle.sh`
  assembles it from the binary + `Resources/Info.plist`.
- **The bundle must stay unsigned.** An ad-hoc `codesign --sign -` makes the
  system tray reject the item. Verified by bisection. The comment in the body of
  `bundle.sh` explains it; its header comment still says "code-signed", which is
  stale. Trust the body.
- **Launch `.regular`, then demote to `.accessory`.** An app that registers its
  tray item while `.accessory` gets the item dropped. `main.swift` sets `.regular`;
  `AppDelegate.hideDockIconIfItemSurvives()` flips to `.accessory` ~1s later. There
  is deliberately no `LSUIElement` in `Info.plist`.
- **A pinned Control-Strip popover won't auto-expand.** `NSPopoverTouchBarItem`
  pinned via the private `setControlStripPresence` shows its collapsed image but
  never presents its popover on tap — so the glyph is a plain button that drives a
  system modal itself (`toggleExpanded`/`presentModal`).
- **Presenting the modal consumes the pinned glyph** as its anchor; dismissing
  doesn't restore it, so `collapse()` re-adds + re-pins the tray item or the
  Control Strip is left empty with no way to reopen.
- Quit via the menu-bar status item (the `▊`) — there is no Dock icon.

## Architecture

`main.swift` → `AppDelegate` (orchestrator) → samplers (data) → `StatsRenderer`
(pixels). One-way data flow; no bindings.

- **`AppDelegate.swift`** owns everything: two `Timer`s (1s `tick()` for
  CPU/RAM/network, 15s `refreshClaude()`), all samplers, the `Snapshot`, and the
  Touch Bar presentation. SMC is polled only every 3rd tick (I/O round-trip per
  key). Each cycle mutates `snapshot`, then `redraw()` rebuilds the NSImage (and, in
  Control Strip mode, the collapsed glyph). Two modes are chosen at launch by
  `useControlStrip`:
  - **Control Strip** (default, `installControlStripButton`): a compact CPU glyph
    is pinned in the strip; its button action toggles a centered system-modal Touch
    Bar holding `[flexibleSpace, widget, flexibleSpace, close]`. The close item is a
    gray `xmark.circle.fill` button. `collapse()` re-pins the glyph.
  - **App-region** (`installAppRegionModal`): the full strip presented as a
    system-modal and **re-presented on every `NSWorkspace.didActivateApplication`**
    — another app going frontmost knocks ours out (`observeAppSwitches`).
- **`DFR.swift`** is the private-API surface: `DFRFoundation` symbols resolved via
  `dlopen`/`dlsym`, plus `NSTouchBar`/`NSTouchBarItem` private selectors reached
  through the ObjC runtime (`presentSystemModal...`, `addSystemTrayItem:`). Every
  call degrades to a no-op if the symbol is missing, so a future macOS fails soft.
- **`StatsView.swift`** — `Snapshot` (the data struct) and `StatsRenderer`.
  Everything is hand-drawn into a 30pt-tall `NSImage`; a live `NSView` lays out at
  zero width in the tray. `image.isTemplate = false` is required or the colors get
  flattened to a mono mask. Cells are `Cell(metric:caption:width:)`; the `compact`
  flag swaps the full row for a single CPU cell (the collapsed glyph). `drawBarCell`
  draws caption · value · progress bar (CPU/RAM/TMP); `drawClaudeCard` draws the
  badge · name · status dot · model pill · 5h/Wk meters (`drawMeter`). Bar fills get
  a same-colour `NSShadow` glow (`drawGlowing`) for the neon look. Colors
  (green/amber/red thresholds) and budgets live here.
- **`Metrics/`** — self-contained samplers, no shared state:
  - `SystemSamplers.swift`: `CPUSampler` (`host_processor_info` tick deltas),
    `MemorySampler` (`host_statistics64`, active+wired+compressed like Activity
    Monitor), `NetworkSampler` (`getifaddrs` byte-counter deltas). Rate samplers
    need a throwaway first sample — `AppDelegate` primes CPU and network before the
    timers start.
  - `SMC.swift`: read-only IOKit client for `AppleSMC`. The `SMCParamStruct` ABI
    layout must match the kernel's exactly — **field order and padding are
    load-bearing, do not reorder**. Tries a list of CPU-temp FourCC keys since
    Intel Macs populate different ones.
  - `ClaudeUsage.swift`: two sources, see "Claude usage" below. The estimate tails
    the JSONL transcripts under `~/.claude/projects`. The card needs **rolling
    windows**, so each billable turn is kept as an `Entry` (timestamp + cost +
    tokens + model) and the 5h / 7d sums are recomputed every refresh; entries older
    than 7 days are pruned. Tracks per-file byte offsets so long sessions aren't
    re-parsed; dedupes by `requestId`; prices per-model from a substring table
    (opus/sonnet/haiku — anything unlisted prices at $0), with cache writes at 1.25×
    input and cache reads at 0.1× input. `displayModel` turns a raw model id into a
    card label ("Opus 4.8").

## Claude usage: two sources, and why

The card's 5h/Wk meters prefer the **plan's own limit percentages** and fall back to
a **locally priced estimate**. They are different numbers and the meters silently
switch between them:

- **Plan limits (real).** Claude Code's statusLine payload carries
  `rate_limits.{five_hour,seven_day}.{used_percentage,resets_at}` — the same figures
  `/usage` shows. That payload is **pushed to a hook and never exposed for reading**:
  there is no `claude usage --json`, no state file, no local DB. So a statusLine
  script has to mirror it out — [claude-code-statusline](https://github.com/Max2535/claude-code-statusline)
  does, writing `~/.claude/statusline-state.json` atomically from its `export_state()`.
  `ClaudeUsageSampler.readPlanLimits()` reads that file and overlays `fiveHourLimit` /
  `weekLimit` onto the estimate. Subscribers only — API-key users get no
  `rate_limits` at all, and the file is then never written.
- **Estimate (fallback).** Cost priced from the transcripts against the dollar
  budgets. Fictional on a subscription: the author's real 5h usage of 30% priced out
  at $84 against a $30 budget, i.e. a meter pegged red at 285%.

Staleness is judged by **`resets_at`, not by how old the file is** — the percentage
doesn't decay while Claude Code is closed, it only stops meaning anything once its
window resets. Each window expires independently. A missing, truncated, or expired
file just falls back, so the widget still works with no statusLine configured.

The file's contract (what `readPlanLimits()` parses):
`{"five_hour": {"used_percentage": 30.0, "resets_at": <epoch s>}, "seven_day": {...}}`.
The keys sit at the top level, not under `rate_limits`. `used_percentage` is 0–100
and is divided by 100 into the meter's fraction. Both fields must be JSON numbers,
because the code casts them as `Double`. The writer also emits `updated_at`, which
is ignored. If you change this shape, change the statusline project too.

To add a system metric: add a field to `Snapshot`, populate it in
`AppDelegate.tick()`, add a `Cell` to `StatsRenderer.fullCells` and a `case` in
`draw(cell:...)`. Adjust widths so `totalWidth` still fits the bar.
