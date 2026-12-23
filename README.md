# PreferenceLoader (tunecc fork)

A MobileSubstrate-based utility that lets tweaks add entries to the Settings app.

This repository is the **tunecc** fork of [Yves000/preferenceloader](https://github.com/Yves000/preferenceloader),
based on upstream **2.3.3**. It carries a local fix for iOS 18 Settings navigation and is the
build used on the maintainer's device.

| | |
|---|---|
| Package | `com.tune.preferenceloader` (provides `preferenceloader`) |
| Version | `2.3.3-17` (upstream 2.3.3 + the fixes below; see [CHANGELOG.md](CHANGELOG.md)) |
| Schemes | rootless, roothide, rootful |
| License | LGPL-3.0 (see `LICENSE`) |

---

## What this fork adds

### 2.3.3-17 — Tweaks deep links, a stable first frame and the static hook audit

Commits: *Re-inject reused root snapshots and open the Tweaks list from prefs:root=Tweaks*
(`53b422a`), *Keep system prefs URLs working after Tweaks deep links* (`57b802c`), *Open
system prefs pages after a Tweaks deep link in every stack state* (`0064c9e`). The
complete version history is in [CHANGELOG.md](CHANGELOG.md).

**Symptom.** After a cold launch of Settings the 「Tweaks」 row could appear and then vanish
for a moment before coming back: Settings rebuilds the root-list snapshot two to six times in
the first seconds after launch. Separately, after opening `prefs:root=Tweaks` a few times,
opening a system page such as `prefs:root=General` stopped on a black page with only the
back button.

**Cause.** The run-loop observer re-injected on the next pass, 11–72 ms after the rebuild, so
SwiftUI could read the rebuilt snapshot before the observer ran; the snapshot getter is only
the first builder, and later invalidations write `_cachedDataModel` without going through it.
For the system URL, the iOS 18.4 root is a `SwiftUI.UIKitSplitViewController` carrying three
`SwiftUI.UIKitNavigationController`s, only one of which holds the visible stack;
`PLRootListNavigationController()` walked `childViewControllers.firstObject` and returned an
empty, hidden controller, so the deep-linked pane was pushed onto a stack nothing displays.
Settings then rebuilt its navigation path from the root-list selection, which still named our
row, took the pane out and left a blank host.

**Fix.**

- `PLRootList.m`: hook the `_cachedDataModel` getter with `MSHookFunction` (the arm64e
  trampoline is called with `blraa`) and complete any snapshot that arrives without the tweak
  rows before returning it, updating `gPLInjectedInto` / `gPLInjectedCount`; the run-loop
  observer stays as the fallback. `PLRootListNavigationController()` scans every window's
  controller tree and prefers a navigation controller whose view is in a window and whose
  stack is non-empty. New `PLRootListClearSelection()` clears the root-list selection.
- `Tweak.xm`: before forwarding a non-tweak `prefs:` / `app-prefs:` URL to Settings,
  `PLDismissPaneForSystemURL()` clears the selection, takes the pane off the visible stack
  (`PLPaneEntryOnStack` also finds the SwiftUI host that carries the pane when Settings pushed
  the destination for the row itself) and sets `gPLPaneLeftAt`; when it took something off the
  stack, the scene hook hands the URL over on the next turn (`dispatch_after` 0.1 s) so
  SwiftUI's coordinator has seen the changed stack before the page is routed.
  `PLLearnFallbackChildren` no longer learns the pane's class as a fallback class (that hid
  every pane of the class after a Tweaks session). DEBUG-only fault injectors
  (`pl_fault_degrade`, `pl_fault_stale`) and in-sandbox logging cover the degrade and
  snapshot-reuse paths.
- `PLSwiftMeta.m`: `PLSwiftTypeByMangledName` caches successful lookups (32 entries; failed
  lookups are not cached).

**Verified on** iOS 18.4, iPhone SE2, roothide, release 2.3.3-17: the 「Tweaks」 row is on the
root list after every cold launch (10/10 sampled; the same injection code scored 20/20
first-frame samples in 2.3.3-16), below the account card and above the connectivity group;
`prefs:root=Tweaks` opens the Tweaks list 10/10 times from the root list, cold and while
Settings is running; `prefs:root=General` right after a Tweaks deep link renders the General
page, on a cold launch and while Settings is running (also with `prefs:root=Bluetooth`); the
snapshot-reuse, degrade and uninstall paths behave as before. `FINALPACKAGE=1` builds contain
none of the debug logging.

### 2.3.3-14 — show the tweak section on the Settings root list's first frame

Commit: *Show the root list tweak section on Settings' first frame* (`cb84655`)

**Symptom.** On iOS 18, opening Settings shows the account card and the connectivity group first,
and the 「插件」 row only appears a moment later. Once shown it should stay there.

**Cause.** The root-list run loop observer was installed in `sceneDidBecomeActive:`, after the
first root-list snapshot could already have been evaluated. More fundamentally, the first
`_cachedDataModel` snapshot is built lazily inside the SwiftUI body's getter, so an observer that
only reads the model always lands one frame late. A snapshot that could not be injected (for
example because the link template section had not arrived yet) was also recorded as injected and
never retried.

**Fix.**

- `Tweak.xm`: install the root-list observer from `%ctor` when the iOS 18 scene delegate class is
  present; keep the `sceneDidBecomeActive:` call as an idempotent fallback.
- `PLRootList.m`: make `PLRootListInjectTweakSection` return whether the snapshot was finished
  with, and track failed snapshots separately so a later rebuild is retried. In the observer,
  locate the Preferences `_cachedDataModel` getter at runtime and call it through a small assembly
  trampoline to build the snapshot before SwiftUI evaluates it, so the tweak section is injected
  into the first frame.
- `PLRootList.m`: add a one-time release `NSLog` reason when the model, ABI, getter, or injection
  section stays unavailable; the root list is left untouched in those cases.

**Verified on** iOS 18.4, iPhone SE2, roothide, release 2.3.3-14: the first visible Settings root
frame already contains 「插件」 below the account card and above the connectivity group; the row
stays in place while staying, scrolling, returning from the plugin list, and reopening Settings.
The plugin list, search, plugin panel and back navigation still work, the root page has no
duplicate Bluetooth accessory group, and no new Preferences crash reports appear.
`FINALPACKAGE=1` builds contain none of the debug logging.

### 2.3.3-13 — keep an open tweak page when an accessory connects

Commit: *Keep the open plugin page when the accessory list refreshes* (`db24045`)

**Symptom.** On iOS 18, while any tweak page is open — including a deeper page inside the panel,
such as NiceBarX → Net Speed Settings — connecting or disconnecting a Bluetooth headphone sends
Settings back to the root list. Every tweak page behaves the same. The process stays alive: no
crash, no watchdog, no respring.

**Cause.** Settings rebuilds the SwiftUI root list when an accessory appears or disappears. Our
injected row's identifier is `connectedHeadphone("PLTweak:<label>")` — a string carried inside a
case meant for a real device. The rebuild re-resolves the detail path, cannot map that identifier
back to a connected device (`Could not find connected headphone item for identifier`), and drops
the whole detail stack through `-[UINavigationController popToViewController:animated:]`. That is
not the one-step back the user makes; it removes every page above the root list at once.

A second, related instability: the injected section's identity used to be chosen again on each
rebuild. `connectedHeadphones` is the template's own case, and Settings takes it for its accessory
section the moment headphones connect, so the injected copy moved to another free case (tag 10)
and could move back later. SwiftUI keys navigation state by section identity, so that flip alone
can dismantle the open destination.

**Fix.**

- `PLRootList.m`: `PLSectionIdentityTag` now picks one payload-free, unused section-identifier
  case on first use — preferring `supervisedDevice` — and keeps it for the life of the process.
  It is revalidated against each snapshot and only replaced if another section starts using it.
- `Tweak.xm`: `PLPopWouldDropPane` plus hooks on `popToRootViewControllerAnimated:` and
  `popToViewController:animated:`. A stack-wide pop that would remove an open tweak pane is
  refused unless the user initiated it (the back button sets `gPLUserAskedToPop`; the swipe is
  recognised through the interactive pop gesture state). Single-step pops, the back button, the
  swipe, and background/foreground transitions are unchanged.

**Verified on** iOS 18.4, iPhone SE2, roothide, release 2.3.3-13 (connect/disconnect evidence
captured with the DEBUG build of the same source): an open Net Speed Settings page stays when
headphones connect (`refused to pop ... while a pane is open`), an open Time Settings page stays
when they disconnect (`refused to drop the filled pane`), the same holds on Hello KeyboardPort,
the page survives Home/return, and back navigation still walks down through the panel, the tweak
list and the root page. The injected section keeps `supervisedDevice (tag 2)` throughout; the root
page has a single accessory group. `FINALPACKAGE=1` builds contain none of the debug logging.

### 2.3.3-12 — keep the open-page animation inside a tweak panel

**Symptom.** With 2.3.3-11 installed, pages opened *inside* a tweak panel — a subpage of NiceBarX,
Atria, AppData, and so on — appear instantly instead of sliding in, as if opened without animation.
The same happens whether or not a Bluetooth accessory is connected.

**Cause.** The 2.3.3-11 fix corrects the navigation stack whenever SwiftUI rebuilds the path, but
it forwarded every corrected stack with `animated:NO`. SwiftUI re-emits the whole path whenever a
page is added, so opening a deeper page inside a panel also arrives as a "correction" — one entry
longer than the live stack. That one was applied without animation, which is what cancelled the
slide.

**Fix** (`Tweak.xm`, `setViewControllers:animated:`): treat a rebuild that *grows* the stack as an
opening and keep the animation UIKit asked for; a rebuild that replaces or removes entries is the
back direction and stays unanimated, as before. The back path is unchanged, so the 2.3.3-11
navigation fix (no `HPSHeadphoneConfigController` stand-in, no blank page) still holds.

**Verified on** iOS 18.4, iPhone SE2, roothide: entering subpages of NiceBarX, Atria and AppData
shows the transition frame and the slide-in, and returning through the panel, the tweak list and the
Settings root is still clean — no stand-in page, no blank screen. `FINALPACKAGE=1` builds contain
none of the debug logging or navigation trace.

### 2.3.3-11 — keep tweak pages in the Settings split view on iOS 18

Commit: *Keep tweak pages in the Settings split view on iOS 18* (`10d4175`)

**Symptom.** On iOS 18, open a tweak panel, go a few pages deeper, then press Back twice. Settings
can end up on `HPSHeadphoneConfigController` — the "These headphones could not be verified as
genuine Beats" screen — followed by a blank or out-of-place page. The same thing happens on many
tweak pages, not just one tweak.

**Cause.** The iOS 18 Settings split view hosts a tweak's page inside a SwiftUI container and
rebuilds that container on the way back. The rebuild can take the live page out of its hosting
controller (`willMoveToParentViewController:nil`), leaving the detail column empty and its
navigation items gone. The next row selection then falls back to a stand-in controller; for a
tweak row that stand-in is `HPSHeadphoneConfigController`.

The earlier 2.3.3 work fixed the root-list side of iOS 18 (the injected section used the system's
`connectedHeadphones` identity, so SwiftUI rendered a duplicate accessory group). This fix covers
the detail column, which 2.3.3 did not.

**Fix** (mostly `Tweak.xm`, with small helpers in `PLRootList.m`):

- remember every tweak page together with the host it belongs to;
- notice when a page that is still needed is removed from a host that is still on screen, and put
  it back with its navigation item;
- keep the host view visible while a page is pushed, so the container is not reused while hidden;
- watch the scroll view and re-attach at a 30 ms cadence before the page can be evicted;
- identify redundant fallback controller instances and hide them.

**Verified on** iOS 18.4, iPhone SE2, roothide, with Bluetooth accessories connected and
disconnected: the full reproduction path (tweak list → panel → deeper page → back → back) and a
second tweak both return to the correct page, the root list keeps a single accessory group, and
there are no new Preferences crash reports, watchdog terminations, or userspace panics.
`FINALPACKAGE=1` builds contain none of the debug logging or navigation trace.

---

## Building

Requires [Theos](https://github.com/theos/theos) and a working iOS toolchain. The Makefile supports
three bootstrap schemes, selected with `SCHEME`:

```sh
export THEOS=/path/to/theos

make package                       # rootless (default)
make package SCHEME=roothide       # roothide (what this fork is tested with)
make package SCHEME=rootful        # rootful
make package SCHEME=roothide FINALPACKAGE=1   # release: no DEBUG schema, logging, or trace
```

Notes:

- `PL_PRIVATE_SDK` points at a Theos SDK that still contains
  `PrivateFrameworks/Preferences.framework` (the current Xcode SDK does not). It defaults to the
  newest `iPhoneOS1x.sdk` under `$THEOS/sdks`; set it explicitly if that directory is elsewhere:
  `make package SCHEME=roothide PL_PRIVATE_SDK=/path/to/iPhoneOS16.5.sdk`.
- `PreferenceLoader` links `libprefs` from the same build. If you build the two targets
  separately, pass `-L$(THEOS_OBJ_DIR)` / `-undefined dynamic_lookup` as the upstream Makefile
  comments describe.
- `PLNavigationTrace.xm` is compiled into DEBUG builds only; it is deliberately absent from
  release packages.

A single-scheme build leaves its artifact at `packages/preferenceloader_<version>_iphoneos-<arch>.deb`.

### Release builds (all three schemes)

`scripts/build_packages.sh` produces the full release matrix in one run — one native `make package`
per scheme, then package-content checks (layout, ownership, modes, compression) before the artifacts
are copied to `out/`:

```sh
export THEOS=/path/to/roothide-capable/theos
scripts/build_packages.sh                 # writes out/, logs to stdout
```

It expects `$THEOS/vendor/mod/roothide` (roothide Theos) and a private-SDK shim containing
`PrivateFrameworks/Preferences.framework/Preferences.tbd`; pass it as
`PL_PRIVATE_SDK=/path/to/pl-sdkshim` (default: `PL_PRIVATE_SDK` from the environment). Each scheme is
built from a clean tree with `FINALPACKAGE=1`, its own `THEOS_PACKAGE_DIR`, and compression level 6.
The result:

| Scheme | Artifact | Architecture field | Slices |
|---|---|---|---|
| rootful | `out/PreferenceLoader_<version>_rootful_arm.deb` | `iphoneos-arm` | `arm64 arm64e` |
| rootless | `out/PreferenceLoader_<version>_rootless_arm64.deb` | `iphoneos-arm64` | `arm64 arm64e` |
| roothide | `out/PreferenceLoader_<version>_roothide_arm64e.deb` | `iphoneos-arm64e` | `arm64e` |

The script refuses to continue on a missing/extra `.deb`, a wrong install root (`var/jb` only in the
rootless package), any file mode other than 644/755, non-numeric `root:root` ownership, host
metadata such as `.DS_Store`/`._*`, or a data archive compressed with a dictionary other than 8 MiB.
It writes `out/BUILD-INFO.txt` with the Theos commit, Xcode/SDK versions and the artifact hashes.

Note: rootful targets iOS 14, where `-[UIViewController contentScrollViewForEdge:]` (iOS 15+) does
not exist; the call in `Tweak.xm` is guarded with `@available(iOS 15.0, *)` and falls back to a view
walk. Do not remove the guard or the rootful scheme stops compiling.

## Installing and rolling back

```sh
# install (device or SSH); pick the artifact matching your bootstrap
dpkg -i PreferenceLoader_2.3.3-13_roothide_arm64e.deb   # or ..._rootless_arm64.deb / ..._rootful_arm.deb
killall -9 Preferences

# roll back to the upstream build
dpkg -r com.tune.preferenceloader
dpkg -i preferenceloader_2.3.3_iphoneos-arm64e.deb
```

The package is a drop-in replacement for PreferenceLoader: it declares `Provides: preferenceloader`
and `Conflicts`/`Replaces` the original package, so installing it upgrades an existing
`preferenceloader` installation and dependents (SettingsNest) stay satisfied. No companion tweak
changes are needed, and `SettingsNest` 0.1.4 keeps working unchanged against it.

## Maintaining the iOS 18 navigation fix

Three invariants keep the detail column alive. Break one and the old symptoms come back.

1. **The injected section identity is fixed per process.** It must be chosen before the first
   frame, be payload-free, and not move while a pane is open. It may only be replaced when another
   section in the same snapshot starts using it.
2. **A stack-wide pop is refused only when it would drop an open tweak pane and the user did not
   ask for it.** Do not block single-step pops, the back button or the swipe.
3. **A refused pop does not release the pane.** Some tweaks do not survive their own teardown;
   panes are kept for the life of the process.

### Where the behaviour lives

| Area | Code |
|---|---|
| Section identity | `PLRootList.m`: `kPLSectionIdentityCases`, `gPLSectionIdentityTag`, `PLSectionIdentityTag` |
| Template / placement | `PLRootList.m`: `PLTemplateSection`, `PLSectionInsertIndex`, `PLSectionTagInUse` |
| Pop guard | `Tweak.xm`: `PLPopWouldDropPane`, hooks on `popToRootViewControllerAnimated:` and `popToViewController:animated:` |
| User intent | `Tweak.xm`: `gPLUserAskedToPop` (set by `navigationBar:shouldPopItem:`), interactive pop gesture state, `kPLRefusalWindow` for the housekeeping pop after a push |
| Debug logs | `PLRootList.m`: `PLRootListNote` (DEBUG only) writes to syslog and to `plnav.log` in the process's temporary directory; `PLNavigationTrace.xm` is DEBUG-only |

### Adapting to a new iOS release

1. Re-dump `PrimarySettingsListSectionIdentifier` (`PLSwiftEnumCaseCount`, `PLSwiftEnumCaseName`,
   `PLSwiftEnumTagNamed`, `PLSwiftEnumCaseHasPayload`). Case order and tags move between releases;
   never hardcode a tag. Confirm the preferred empty cases still exist and still have no payload.
2. Confirm the row carrier case is still `connectedHeadphone` and that SettingsNest can still find
   rows by the `PLTweak:` prefix. Changing the carrier case breaks the organizer's lookup.
3. Connect an accessory while a tweak deep page is open and read the syslog. The failure signature
   is `Could not find connected headphone item for identifier` followed by a `popToViewController`
   call whose target is the root list hosting controller.
4. Check which pop selectors Settings now uses. Hook only the calls that actually drop the stack;
   a one-step `popViewControllerAnimated:` should stay untouched.
5. Re-run the matrix: connected deep page, disconnected deep page, a second tweak, Home and return,
   step-by-step back to the root page, root-page group count and identity tag.
6. Reproduce with a DEBUG build first; finish with `FINALPACKAGE=1` and a release smoke test.

### Boundaries

- The guard covers panes that PreferenceLoader opened, not Settings' own pages.
- It depends on private Swift metadata and on Settings continuing to use `UINavigationController`
  for the detail column. Both need re-checking on a major iOS update.
- The section-identity fix uses empty cases of a private enum. If a release removes all of them,
  `PLSectionIdentityTag` returns `UINT32_MAX` and the injected copy keeps the template identity —
  the previous degradation path, not a crash.

## Keeping up with upstream

```sh
git fetch upstream
git rebase upstream/master      # or merge, if you prefer
```

`upstream` is the original repository; `origin` is this fork. Local commits are kept on top of
upstream so the fix can be rebased when upstream changes.

## Layout

| Path | Purpose |
|---|---|
| `Tweak.xm` | Core loader hooks, iOS 18 host re-attachment, and the stack-pop guard for open panes |
| `PLRootList.h/.m` | Root-list injection helpers (stable section identity, template selection, placement, jbroot paths) |
| `PLSwiftMeta.*`, `PLSwiftString.swift`, `PLSwiftToggle.swift` | Swift metadata / string / toggle helpers |
| `PLHeap.*` | Heap inspection helpers |
| `PLCrashLog.*` | Crash handlers (DEBUG builds) |
| `PLNavigationTrace.xm` | Navigation trace (DEBUG builds only) |
| `prefs.xm`, `prefs.h` | `libprefs` |
| `control`, `Makefile` | Packaging |
| `scripts/build_packages.sh` | Release build for all three schemes into `out/` |

## Upstream history

> This is a drop-in replacement for Thomas Moore's PreferenceLoader project. The original
> implementation hooked `+[NSData initWithContentsOfFile:]`, `-[NSBundle pathForResource:ofType:]`
> and `-[PSSpecifier setupIconImageWithPath:]`, hardcoded root plist filenames, and did not work on
> iPad / iPhoneOS 3.2. This replacement offers source availability, error recovery, a cleaner
> design, and iPad compatibility.

## License

PreferenceLoader is made available under the provisions of the GNU Lesser General Public License
(LGPL), version 3.
