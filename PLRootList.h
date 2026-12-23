#import <UIKit/UIKit.h>

// Puts the PreferenceLoader entries into the Settings root list on iOS 18 and later.
//
// From iOS 18 the root is a SwiftUI list driven by SettingsApp.PrimarySettingsListModel.
// PSUIPrefsListController and PrefsListController are gone, so the specifier injection in
// Tweak.xm has nothing left to hook. The entries are written into that model instead, as
// their own section at the bottom of the list -- where they also sit on iOS 17 and earlier.
//
// Offsets and enum tags are resolved through the Swift runtime rather than written down, so
// a layout change in a future release fails to resolve instead of corrupting the model. See
// PLSwiftMeta.h.

#ifdef __cplusplus
extern "C" {
#endif

// Installs a runloop observer that appends the section to each snapshot Apple publishes.
//
// The model is rebuilt several times while Settings launches, and every rebuild is published
// through the observation machinery that makes SwiftUI evaluate the list. Injecting into a new
// snapshot before that evaluation needs no redraw trigger of its own; injecting afterwards
// would need a way to make SwiftUI look again, and there is none reachable from here.
void PLRootListInstallInjector(void);

// Appends the section to the current snapshot. Called by the observer. Nothing is written to
// disk and nothing survives a relaunch of Settings.
//
// Returns YES when the snapshot is finished with (the section was written, or there is nothing to
// write). Returns NO when the snapshot was not ready yet, so the observer can retry a later one.
BOOL PLRootListInjectTweakSection(void);

// The pane for the row selected right now, or nil if the selection is not one of ours.
//
// Read at the moment Settings pushes rather than prepared in advance: the push happens in the
// same pass as the tap, while the runloop observer only sees the selection afterwards.
UIViewController *PLRootListPaneForCurrentSelection(void);

// The pane for one of our rows, by the title that row carries, or nil if no entry has that title.
//
// Used where the selection no longer names the row but the pane is still on the stack: a host on
// top of PreferenceLoader opens the same pane through its own table, and a rebuild that arrives
// after a row inside the pane is tapped reads a selection that now names that row.
UIViewController *PLRootListPaneForTitle(NSString *title);

// Whether one of our root-list rows carries this title. Read-only; never builds a pane.
//
// The navigation hooks use it to recognise a pane that is on the stack without the model's
// selection: a host on top of PreferenceLoader opens the same pages through its own table, and the
// page it opens keeps the row's title.
BOOL PLRootListHasEntryTitled(NSString *title);

// Opens one of the root list's rows by the title it carries, the way a tap would: selects the row
// and shows its pane, pushing it on a phone or filling the split view's detail column on an
// expanded iPad. Returns YES when the pane is on screen, or already was; returns NO when the row
// has not been injected yet, so a caller that arrived early can try again.
//
// Used by the `prefs:root=Tweaks` deep link. The URL is not one Settings resolves on its own --
// Apple's `prefs:root=` names only system pages -- so the scene delegate catches it and opens the
// entry here.
BOOL PLRootListOpenEntryTitled(NSString *title);

// Whether this is a pane the tweak built. Lets the navigation hooks tell Settings' own
// housekeeping apart from the user leaving a pane.
BOOL PLRootListIsFilledContainer(UIViewController *controller);

// Puts the selected tweak's pane in the split view's detail column, or restores SwiftUI's own
// detail host once the selection is no longer one of ours.
//
// Does nothing unless the split view is expanded. A collapsed one -- any phone, and an iPad in
// a Stage Manager or resized window -- receives its panes by push instead, and filling its
// off-screen secondary column would take the pane back out of the pushed stack.
//
// Called from the runloop observer and from the containment hook in Tweak.xm; the hook exists
// because the observer alone is one frame late on the first selection, where Apple's own
// destination would flash.
void PLRootListFillDetailColumn(void);

// Takes the root list's current scroll position and holds it for a moment.
//
// Called wherever returning from the background costs the list its position: on a phone, SwiftUI
// records the pop it asked for even though it was refused, and rebuilding the root list scrolls it
// to the top; on an expanded split view, Settings selects a row of its own near the top and
// SwiftUI scrolls there to reveal it. A hold already running keeps its original offset.
void PLRootListHoldRootScroll(void);

// Whether a programmatic scroll of this view should be dropped, because it would move the root
// list away from a position being held. Only ever true for the root list's own scroll view.
BOOL PLRootListShouldRefuseScroll(UIScrollView *scroll);

// The root list's scroll view, or nil. Exposed for the navigation trace.
UIScrollView *PLRootListRootScrollView(void);

// The navigation controller the root list was pushed onto, or nil.
UINavigationController *PLRootListNavigationController(void);

// Clears the root list's selection back to none. Returns YES when a selection was cleared.
//
// Used when a system prefs: URL arrives while one of our rows is selected: Settings opens the page
// by rebuilding SwiftUI's navigation path, and a path built from our row -- an identifier Apple
// cannot resolve -- leaves the page the URL asked for on the floor.
BOOL PLRootListClearSelection(void);

// Records that the app has just returned to the foreground.
//
// Settings rewrites its selection on the way back in. On an expanded split view that would
// otherwise deselect an open tweak pane and put an Apple page in its place, so for a moment
// afterwards the selection is put back rather than followed.
void PLRootListNoteForeground(void);

// Appends a line to the tweak's log. DEBUG builds only: NSLog is not readable from a shell on
// the device, so PLRootLog also writes to /var/mobile/pl/rootlist.log. In release builds this
// expands to nothing, which drops the arguments at each call site as well.
#if DEBUG
void PLRootListNote(NSString *message);
#else
// Variadic so a call whose argument contains commas -- +stringWithFormat: with parameters, as
// most of them are -- still parses once this expands to nothing.
#define PLRootListNote(...) ((void)0)
#endif

#ifdef __cplusplus
}
#endif
