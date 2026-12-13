// Navigation trace, DEBUG builds only.
//
// The Makefile adds this file to the target under the DEBUG schema alone, so nothing here
// reaches a release package. It is a separate file rather than an #if inside Tweak.xm because
// logos generates its hook registration ahead of the C preprocessor: a %hook cannot be
// conditionally compiled out of a file that is being built.
//
// Nothing here alters behaviour. SwiftUI does not always navigate by pushing -- it sometimes
// replaces the whole set of view controllers -- so a trace watching only pushes would show
// nothing at all for those transitions.

#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#import "PLRootList.h"


// --- scroll position watch ----------------------------------------------------------------
//
// The root list jumps back to the top after a background cycle, and the events that could cause
// it -- Apple's rebuild, our injection into it, the refused pop, the user's own back -- all land
// within a few runloop turns of each other. Sampling the offset every turn and reporting it when
// it moves puts it in order with the rest of the log, which is what tells them apart.

static void PLSampleScrollOffset(CFRunLoopObserverRef observer, CFRunLoopActivity activity, void *info) {
	static CGFloat last = -1;
	UIScrollView *scroll = PLRootListRootScrollView();
	if (!scroll) return;
	CGFloat offset = scroll.contentOffset.y;
	// Ordinary scrolling would otherwise fill the log; only a jump is worth a line.
	if (fabs(offset - last) < 200) return;
	last = offset;
	PLRootListNote([NSString stringWithFormat:@"[scroll] root list at y=%.0f", offset]);
}

static void PLWatchScrollOffset(void) {
	CFRunLoopObserverRef observer =
		CFRunLoopObserverCreate(kCFAllocatorDefault, kCFRunLoopBeforeWaiting, true, 3000000,
		                        PLSampleScrollOffset, NULL);
	if (observer) CFRunLoopAddObserver(CFRunLoopGetMain(), observer, kCFRunLoopCommonModes);
}

%group Trace

// The set of view controllers is logged by the navigation hook in Tweak.xm itself, where it can
// report the array it actually forwards as well as the one it received. A second hook here would
// wrap that one and print the same call twice, with one of the two printing a stack that is
// already mid-rebuild -- which reads as an out-of-order stack that never existed.

%end

%ctor {
	// The same gate the navigation hooks in Tweak.xm use: only the SwiftUI root list is worth
	// tracing.
	if (objc_getClass("_TtC11SettingsApp24SettingsAppSceneDelegate")) {
		%init(Trace);
		PLWatchScrollOffset();
	}
}
