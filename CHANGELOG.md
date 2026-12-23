# Changelog

Notable changes in the **tunecc fork** of PreferenceLoader (`com.tune.preferenceloader`),
based on upstream 2.3.3. The package version is `2.3.3-N`; `N` is bumped for every build.
Detailed symptom / cause / fix notes and the verification matrix live in
[README.md](README.md#what-this-fork-adds).

## 2.3.3-17 — 2026-12-23

First public release since 2.3.3-14. It folds in the 2.3.3-15 and 2.3.3-16 development
builds (entries below), which were not published on their own, and adds this changelog
and an updated package description.

What changed since 2.3.3-14:

- The tweak entry no longer disappears after the first frame on a cold launch.
- `prefs:root=Tweaks` opens the Tweaks list directly, on a cold launch and while Settings
  is already running.
- Other system `prefs:` pages (for example `prefs:root=General`) open normally after a
  Tweaks deep link instead of stopping on a blank page.
- Swift metadata lookups are cached for the life of the process.

### Fixed

- **A system `prefs:` page opened right after a Tweaks deep link stayed on the root list.**
  The 2.3.3-16 dismissal took the pane off the stack and handed the URL to Settings in the
  same run-loop turn, before SwiftUI's navigation coordinator had seen the changed stack;
  the destination it built was dropped and the screen did not move. The URL is now handed
  over on the next turn after the stack change, and the dismissal also recognises the
  SwiftUI host that carries the pane when Settings pushed the destination for the row on
  its own. `prefs:root=General` (and other system pages) now open after a Tweaks deep link
  on a cold launch and while Settings is already running.

## 2.3.3-16 — 2026-12-23

### Fixed

- **Blank page after a Tweaks deep link followed by a system `prefs:` URL.** Before a
  non-tweak `prefs:` / `app-prefs:` URL is forwarded to Settings, the root-list selection
  is cleared and the open pane is taken off the visible stack
  (`PLDismissPaneForSystemURL`, `PLRootListClearSelection`), so Settings opens the
  requested page from a clean root list.
- **A deep-linked pane could be pushed onto a hidden navigation controller.**
  `PLRootListNavigationController()` now scans every window and prefers a
  `UINavigationController` whose view is in a window and whose stack is non-empty; the old
  first-child walk is kept as the fallback before layout.
- **A learnt fallback class could hide the open pane.** `PLLearnFallbackChildren` no
  longer learns the class of the pane an earlier open left in the host, and the appearance
  hook unlearns a class that turns out to be the pane itself.

### Changed

- Root snapshots are injected synchronously in the `_cachedDataModel` getter through an
  `MSHookFunction` stub (arm64e calls the trampoline with `blraa`); the run-loop observer
  stays as a fallback.
- `PLSwiftTypeByMangledName` caches successful Swift metadata lookups (32 entries; failed
  lookups are not cached).
- The static hook audit against the iOS 18.4 Settings binary confirmed the hook targets
  and ABI assumptions in `Tweak.xm` / `PLRootList.m`.

## 2.3.3-15 — 2026-12-23

### Fixed

- **A rebuilt root list that reuses a snapshot buffer without the tweak rows** is detected
  and re-injected instead of being recorded as done; the snapshot getter and the entry
  scan keep retrying instead of caching an early failure for the whole launch.

### Added

- `prefs:root=Tweaks` opens the Tweaks list directly, on a cold launch and while Settings
  is already running (MCP `open_url`, Shortcuts, `uiopen`).
- DEBUG-only fault injectors (`pl_fault_degrade`, `pl_fault_stale`) and in-sandbox
  logging for the degrade and snapshot-reuse paths.

## 2.3.3-14 — 2026-12-15

- Shows the tweak section on the Settings root list's first frame: the root-list observer
  is installed from `%ctor`, the `_cachedDataModel` getter is primed before SwiftUI
  evaluates it, and failed snapshot injections are retried on later rebuilds.
- Adds a one-time release `NSLog` reason when the model, ABI, getter or injection section
  stays unavailable; the root list is left untouched.

## 2.3.3-13 — 2026-12-13

- Keeps an open tweak page when a Bluetooth headphone connects or disconnects: the
  injected section keeps one payload-free, unused identity for the life of the process,
  and a stack-wide pop that would drop an open tweak pane is refused unless the user asked
  for it (back button / swipe).
- Ships as `com.tune.preferenceloader` with `Provides: preferenceloader` and
  `Conflicts` / `Replaces: preferenceloader, preferenceloader-legacy`, so it upgrades the
  original package in place.

## 2.3.3-12 — 2026-12-13

- Restores the slide-in animation for pages opened inside a tweak panel: a stack rebuild
  that grows the stack is treated as an opening and keeps the animation UIKit asked for.

## 2.3.3-11 — 2026-12-13

- Keeps tweak pages in the Settings split view on iOS 18: a live page evicted by a SwiftUI
  container rebuild is re-attached to its host, the redundant `HPSHeadphoneConfigController`
  stand-in is hidden, and navigating back through a panel no longer ends on a blank page.
