#import <Preferences/Preferences.h>
#import <substrate.h>
#import <dlfcn.h>
// jbroot(): see the note in prefs.xm. Resolves the install prefix at runtime, so the same build
// works on rootful, rootless and roothide.
#import <roothide.h>

#import "prefs.h"
#import "PLRootList.h"
#import "PLCrashLog.h"

#define DEBUG_TAG "PreferenceLoader"
#import "debug.h"

/* {{{ Imports (Preferences.framework) */
// Weak (3.2+, dlsym)
static NSString **pPSTableCellUseEtchedAppearanceKey = NULL;
/* }}} */

/* {{{ UIDevice 3.2 Additions */
@interface UIDevice (iPad)
- (BOOL)isWildcat;
@end
/* }}} */

/* {{{ Locals */
static BOOL _Firmware_lt_60 = NO;
/* }}} */

static NSMutableArray *_loadedSpecifiers = nil;
static NSInteger _extraPrefsGroupSectionID = 0;

/* {{{ iPad Hooks
   Declared as its own %group around a second %hook rather than as a %group nested inside
   one: current logos rejects the nested form. Both groups are initialised with the same
   class substitution, so they still target whichever root controller %ctor resolved. */
%group iPad
%hook PrefsListController
- (NSString *)tableView:(UITableView *)view titleForHeaderInSection:(NSInteger)section {
	if([_loadedSpecifiers count] == 0) return %orig;
	if(section == _extraPrefsGroupSectionID) return _Firmware_lt_60 ? @"Extensions" : NULL;
	return %orig;
}

- (CGFloat)tableView:(UITableView *)view heightForHeaderInSection:(NSInteger)section {
	if([_loadedSpecifiers count] == 0) return %orig;
	if(section == _extraPrefsGroupSectionID) return _Firmware_lt_60 ? 22.0f : 10.f;
	return %orig;
}
%end
%end
/* }}} */

static NSInteger PSSpecifierSort(PSSpecifier *a1, PSSpecifier *a2, void *context) {
	NSString *string1 = [a1 name];
	NSString *string2 = [a2 name];
	return [string1 localizedCaseInsensitiveCompare:string2];
}

%hook PrefsListController
- (id)specifiers {
	bool first = (MSHookIvar<id>(self, "_specifiers") == nil);
	if(first) {
		PLLog(@"initial invocation for -specifiers");
		%orig;
		[_loadedSpecifiers release];
		_loadedSpecifiers = [[NSMutableArray alloc] init];
		#if SIMULATOR
		NSString *preferencesDirectory = @"/opt/simject/PreferenceLoader/Preferences";
		#else
		NSString *preferencesDirectory = jbroot(@"/Library/PreferenceLoader/Preferences");
		#endif
		NSArray *subpaths = [[NSFileManager defaultManager] subpathsOfDirectoryAtPath:preferencesDirectory error:NULL];
		for(NSString *item in subpaths) {
			if(![[item pathExtension] isEqualToString:@"plist"]) continue;
			PLLog(@"processing %@", item);
			NSString *fullPath = [preferencesDirectory stringByAppendingPathComponent:item];
			NSDictionary *plPlist = [NSDictionary dictionaryWithContentsOfFile:fullPath];
			if(![PSSpecifier environmentPassesPreferenceLoaderFilter:[plPlist objectForKey:@"filter"] ?: [plPlist objectForKey:PLFilterKey]]) continue;

			NSDictionary *entry = [plPlist objectForKey:@"entry"];
			if(!entry) continue;
			PLLog(@"found an entry key for %@!", item);

			if(![PSSpecifier environmentPassesPreferenceLoaderFilter:[entry objectForKey:PLFilterKey]]) continue;

			NSArray *specs = [self specifiersFromEntry:entry sourcePreferenceLoaderBundlePath:[fullPath stringByDeletingLastPathComponent] title:[[item lastPathComponent] stringByDeletingPathExtension]];
			if(!specs) continue;

			// But it's possible for there to be more than one with an isController == 0 (PSBundleController) bundle.
			// so, set all the specifiers to etched mode (if necessary).
			if(pPSTableCellUseEtchedAppearanceKey && [UIDevice instancesRespondToSelector:@selector(isWildcat)] && [[UIDevice currentDevice] isWildcat])
				for(PSSpecifier *specifier in specs) {
					[specifier setProperty:[NSNumber numberWithBool:1] forKey:*pPSTableCellUseEtchedAppearanceKey];
				}

			PLLog(@"appending to the array!");
			[_loadedSpecifiers addObjectsFromArray:specs];
		}

		[_loadedSpecifiers sortUsingFunction:(NSInteger (*)(id, id, void *))&PSSpecifierSort context:NULL];

		if([_loadedSpecifiers count] > 0) {
			PLLog(@"so we gots us some specifiers! that's awesome! let's add them to the list...");
			PSSpecifier *groupSpecifier = [PSSpecifier groupSpecifierWithName:_Firmware_lt_60 ? @"Extensions" : nil];
			[_loadedSpecifiers insertObject:groupSpecifier atIndex:0];
			NSMutableArray *_specifiers = MSHookIvar<NSMutableArray *>(self, "_specifiers");
			PLLog(@"_specifiers = %@", _specifiers);
			NSInteger group, row;
			NSInteger firstindex;
			if ([self getGroup:&group row:&row ofSpecifierID:_Firmware_lt_60 ? @"General" : @"TWITTER"]) {
				firstindex = [self indexOfGroup:group] + [[self specifiersInGroup:group] count];
				PLLog(@"Adding to the end of group %ld at index %ld", (long)group, (long)firstindex);
			} else {
				firstindex = [_specifiers count];
				PLLog(@"Adding to the end of entire list");
			}
			NSIndexSet *indices = [NSIndexSet indexSetWithIndexesInRange:NSMakeRange(firstindex, [_loadedSpecifiers count])];
			[_specifiers insertObjects:_loadedSpecifiers atIndexes:indices];
			PLLog(@"getting group index");
			NSUInteger groupIndex = 0;
			for(PSSpecifier *spec in _specifiers) {
				if(MSHookIvar<NSInteger>(spec, "cellType") != PSGroupCell) continue;
				if(spec == groupSpecifier) break;
				++groupIndex;
			}
			_extraPrefsGroupSectionID = groupIndex;
			PLLog(@"group index is %ld", (long)_extraPrefsGroupSectionID);
		}
	}
	return MSHookIvar<id>(self, "_specifiers");
}
%end

/* {{{ iOS 18+ root list
   From iOS 18 the Settings root is a SwiftUI list and both classes hooked above are gone, so
   the specifier injection never runs. The entries are written into the SwiftUI model instead,
   as their own section at the bottom of the list. See PLRootList.h. */

// The fixed entry URL is handled in the scene delegate, where it arrives. On a cold launch it
// is there before the root list exists, so the open is retried until both the model and the
// injected row are ready. Implemented below, with the navigation globals in reach.
static BOOL PLDeepLinkHandleContexts(NSSet<UIOpenURLContext *> *contexts);
static BOOL PLDeepLinkHandleColdContexts(NSSet<UIOpenURLContext *> *contexts);
static NSSet<UIOpenURLContext *> *PLContextsWithoutTweakLinks(NSSet<UIOpenURLContext *> *contexts);
static NSSet<UIOpenURLContext *> *PLUnfilteredURLContexts(UISceneConnectionOptions *options);

%group RootList

%hook _TtC11SettingsApp24SettingsAppSceneDelegate

- (void)sceneDidBecomeActive:(id)scene {
	%orig;
#if DEBUG
	PLRootListNote([NSString stringWithFormat:@"[deep-link] scene did become active; delegate %@",
	                NSStringFromClass(object_getClass([(UIScene *)scene delegate]))]);
#endif
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		// The injector is installed from %ctor, and this hook exists only when the class was
		// already visible there, so this cannot be the first install. It gives an observer whose
		// creation failed at load (CFRunLoopObserverCreate returns NULL under memory pressure)
		// one retry on the first activation. PLRootListInstallInjector is idempotent.
		PLRootListInstallInjector();
	});
}

%end

%end

// A scene that is already running receives the URL here. Settings gets the original call first,
// so any prefs: page it knows still opens the way it always did; only prefs:root=Tweaks is
// followed by this tweak's own open.
//
// On iOS 18.4 (22E240) this class does not implement the method -- its superclass is NSObject --
// so %ctor leaves the group uninitialised; the running SwiftUI.AppSceneDelegate subclass
// implements it and is hooked at runtime instead; see PLHookSceneDelegateURL.
%group DeepLinkOpen

%hook _TtC11SettingsApp24SettingsAppSceneDelegate

- (void)scene:(UIScene *)scene openURLContexts:(NSSet<UIOpenURLContext *> *)URLContexts {
#if DEBUG
	for (UIOpenURLContext *context in URLContexts) {
		PLRootListNote([NSString stringWithFormat:@"[deep-link] scene openURLContexts: %@",
		                context.URL.absoluteString ?: @"(nil)"]);
	}
#endif
	%orig(scene, PLContextsWithoutTweakLinks(URLContexts));
	if (PLDeepLinkHandleContexts(URLContexts)) {
		PLRootListNote(@"[deep-link] URL opened while the scene was running");
	}
}

%end

%end

// A scene that Settings launches for the URL carries it in the connection options instead, and
// -openURLContexts: is not called for that first one.
%group DeepLinkConnect

%hook _TtC11SettingsApp24SettingsAppSceneDelegate

- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)connectionOptions {
	NSSet<UIOpenURLContext *> *contexts = PLUnfilteredURLContexts(connectionOptions);
#if DEBUG
	for (UIOpenURLContext *context in contexts) {
		PLRootListNote([NSString stringWithFormat:@"[deep-link] scene connect URL: %@",
		                context.URL.absoluteString ?: @"(nil)"]);
	}
	@try {
		NSDictionary *launchOptions = [connectionOptions valueForKey:@"_launchOptionsDictionary"];
		id value = launchOptions[@"_UISceneConnectionOptionsURLContextKey"];
		PLRootListNote([NSString stringWithFormat:@"[deep-link] launch option keys: %@; URL value %@ %@",
		                launchOptions.allKeys, [value class], value]);
	} @catch (NSException *exception) {
		PLRootListNote([NSString stringWithFormat:@"[deep-link] launch options unreadable: %@",
		                exception.reason]);
	}
#endif
	%orig;
	if (PLDeepLinkHandleColdContexts(contexts)) {
		PLRootListNote(@"[deep-link] cold-start URL seen at scene connect");
	}
}

%end

%end
/* }}} */

/* {{{ Keeping the pushed pane on screen
   Settings pushes a container for the selected row, then decides that an identifier it does not
   know leads nowhere, clears the selection and takes the container away again. These hooks
   substitute the pane into that push and refuse the removal that follows, while leaving a pop
   the user asked for alone. */
%group Navigation

// A pop the user asked for goes through the navigation bar first: the back button offers the
// item up for popping, and the interactive gesture drives the same path. Settings' own
// housekeeping calls popViewControllerAnimated: directly. Telling the two apart matters in both
// directions -- refuse too much and the pane cannot be left, refuse too little and it is taken
// away as soon as it appears.
static BOOL gPLUserAskedToPop = NO;

// When the pane was put on screen. Settings removes it almost immediately, so a removal is only
// refused for a moment afterwards.
//
// The expiry is the important half: a refusal that cannot expire would wedge navigation for good
// if a removal ever arrived by a route that does not look user-initiated, leaving rows that
// highlight and never open until Settings is restarted.
static CFTimeInterval gPLPaneShownAt = 0;
static const CFTimeInterval kPLRefusalWindow = 2.0;

// When a filled pane was last allowed off the stack. The rebuild that follows a pop arrives while
// the pane is still in -viewControllers, and the stack fallback below would put it back -- which
// would make the pane impossible to leave. The fallback is skipped for a moment after a pop for
// that reason; the selection is nil there as well, so nothing else reintroduces it.
static CFTimeInterval gPLPaneLeftAt = 0;
static const CFTimeInterval kPLPaneLeftWindow = 0.75;

// The housekeeping pop does not only follow the push. Leaving Settings with a pane open and coming
// back rebuilds the model, Settings re-resolves the destination for the selected row, still does
// not recognise the identifier, and pops -- the same removal as at push time, arriving however long
// the app spent in the background later. Measured from when the pane appeared, that pop is always
// past the window and is always allowed, which is what takes the user out of the pane on return.
//
// Returning to the foreground therefore reopens the window. It is not an extension of the window's
// length: the deadlock the expiry guards against stays bounded, because each reopening lasts the
// same two seconds. A back the user asks for is recognised by the navigation bar and the pop
// gesture, so it is unaffected either way.
static void PLReopenRefusalWindowOnForeground(void) {
	[NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillEnterForegroundNotification
	                                                object:nil
	                                                 queue:nil
	                                            usingBlock:^(NSNotification *notification) {
		gPLPaneShownAt = CACurrentMediaTime();
		PLRootListNoteForeground();
		PLRootListNote(@"[nav] foreground: reopened the refusal window");
	}];
}

#if DEBUG
// One controller with the children it hosts. SwiftUI's stack entries are hosting controllers whose
// content sits underneath them, so the class of the entry alone says nothing about which page it
// will show; the child does.
static NSString *PLDescribeControllerTree(UIViewController *controller) {
	NSMutableArray<NSString *> *children = [NSMutableArray array];
	for (UIViewController *child in controller.childViewControllers) {
		[children addObject:NSStringFromClass(child.class)];
	}
	return [NSString stringWithFormat:@"%@/%p/\"%@\"%@",
	        NSStringFromClass(controller.class), controller, controller.title ?: @"",
	        children.count ? [NSString stringWithFormat:@"{%@}", [children componentsJoinedByString:@","]] : @""];
}

// The stack as class names. A stack that keeps growing means the pushes land and something else
// hides them; one that never changes means the request never arrives.
static NSString *PLDescribeStack(UINavigationController *navigation) {
	NSMutableArray<NSString *> *names = [NSMutableArray array];
	for (UIViewController *controller in navigation.viewControllers) {
		[names addObject:[NSString stringWithFormat:@"%@/%p/\"%@\"",
		                  NSStringFromClass(controller.class), controller,
		                  controller.title ?: @""]];
	}
	return [NSString stringWithFormat:@"nav %p [%@]", navigation,
	        [names componentsJoinedByString:@" > "]];
}
#endif

// Defined below; hooks and helpers that run before their definitions need them here.
static UIViewController *PLRememberedPageInHost(UIViewController *host);
static UIViewController *PLPageInHost(UIViewController *host);
static void PLRememberPageInHost(UIViewController *host, UIViewController *page);
static void PLRestorePageInHost(UIViewController *host, UIViewController *page);
static void PLReattachPageInHost(UIViewController *host, UIViewController *page);
static BOOL PLIsSwiftUIObject(id object);
static UIViewController *PLPaneOnStack(UINavigationController *navigation);
static NSMutableSet<NSString *> *gPLFallbackChildClasses(void);
static void PLHookFallbackClass(NSString *className);
static void PLRememberFallbackInstance(UIViewController *controller);
static void PLNoteLegitPageClass(NSString *name);
static void PLNoteLiveStackPageClasses(UINavigationController *navigation);

static UIScrollView *PLFirstScrollViewIn(UIView *view) {
	if ([view isKindOfClass:[UIScrollView class]]) return (UIScrollView *)view;
	for (UIView *child in view.subviews) {
		UIScrollView *found = PLFirstScrollViewIn(child);
		if (found) return found;
	}
	return nil;
}

// The navigation bar decides between its scroll-edge (transparent) and standard looks from the
// scroll view of the controller on top of the stack. SwiftUI's hosting controller answers with its
// own scroll view, and once the fallback has replaced the page, that is the fallback's -- a view
// that no longer scrolls. The bar then keeps the transparent look while the restored page scrolls
// underneath it, with the rows running through the title and buttons. A host that carries the page
// again reports the page's scroll view instead, so the bar follows the page as it did before.
static UIScrollView *PLHostedPageScrollView(UIViewController *host, NSDirectionalRectEdge edge) {
	UIViewController *hosted = PLRememberedPageInHost(host);
	if (!hosted) return nil;
	// The slot holds the host without retaining it, so a dead host's address can be handed to an
	// unrelated controller. Only the page that is still a child of this host counts.
	UIViewController *page = PLPageInHost(host);
	if (!page || page != hosted) {
		PLRootListNote([NSString stringWithFormat:@"[nav] scroll slot for %@ points at %@/%p, page %@",
		                NSStringFromClass(host.class), NSStringFromClass(hosted.class), hosted, page]);
		return nil;
	}
	if (![page isViewLoaded]) return nil;
	if (![page.view isDescendantOfView:host.view]) return nil;
	// The rootful scheme deploys to iOS 14, where the edge-aware lookup does not exist yet; the
	// view walk below covers that case.
	UIScrollView *scroll = nil;
	if (@available(iOS 15.0, *)) {
		scroll = [page contentScrollViewForEdge:edge];
	}
	if (scroll) return scroll;
	return PLFirstScrollViewIn(page.view);
}

// An expanded split view fills its detail column by hosting the destination as a child view
// controller during SwiftUI's commit, so no UINavigationController method is called and none of
// the hooks below fire. The containment callback is the one UIKit event inside that commit, and
// the selection is already written by then, so reacting here swaps the column in the same frame
// rather than one frame late.
%hook UIViewController

- (void)didMoveToParentViewController:(UIViewController *)parent {
	%orig;
	if (parent) PLRootListFillDetailColumn();
}

// SwiftUI takes the page out of its host a moment before it mounts the fallback for our row in
// that host. The appearance hooks catch that when the fallback's class has already been learnt;
// this catches the removal itself, so the page is kept even when the class is new in this session.
// Only a page leaving a SwiftUI host that is still on the stack, with our pane open, qualifies --
// a page removed from a host that is being popped, or an unrelated Settings flow, is left alone.
- (void)willMoveToParentViewController:(UIViewController *)parent {
	if (parent == nil) {
		UIViewController *host = self.parentViewController;
		UINavigationController *navigation = host.navigationController;
		if (host && host != self && !PLIsSwiftUIObject(self) && PLIsSwiftUIObject(host) &&
		    navigation && [navigation.viewControllers containsObject:host] &&
		    (PLRootListPaneForCurrentSelection() || PLPaneOnStack(navigation))) {
			NSString *name = NSStringFromClass(self.class);
			if (![gPLFallbackChildClasses() containsObject:name]) {
				PLRememberPageInHost(host, self);
				PLRootListNote([NSString stringWithFormat:@"[nav] page %@ %p left host %p; kept it",
				                name, self, host]);
				PLReattachPageInHost(host, self);
			}
		}
	}
	%orig;
}

- (UIScrollView *)contentScrollViewForEdge:(NSDirectionalRectEdge)edge {
	UIScrollView *scroll = PLHostedPageScrollView(self, edge);
	if (scroll) return scroll;
	return %orig;
}

- (UIScrollView *)_contentScrollView {
	UIScrollView *scroll = PLHostedPageScrollView(self, NSDirectionalRectEdgeTop);
	if (scroll) return scroll;
	return %orig;
}

%end

// Revealing a row is what moves the root list away from where the user left it, and it is animated,
// so the first frame is already wrong by the time anything outside CoreAnimation's commit could put
// it back. The scroll is dropped instead of corrected. Both entry points are guarded by a timestamp
// comparison that is false almost always, so this costs a load and a branch on an ordinary scroll.
%hook UIScrollView

- (void)setContentOffset:(CGPoint)offset animated:(BOOL)animated {
	if (PLRootListShouldRefuseScroll(self)) return;
	%orig;
}

- (void)scrollRectToVisible:(CGRect)rect animated:(BOOL)animated {
	if (PLRootListShouldRefuseScroll(self)) return;
	%orig;
}

%end

%hook UINavigationController

- (BOOL)navigationBar:(UINavigationBar *)bar shouldPopItem:(UINavigationItem *)item {
	gPLUserAskedToPop = YES;
	return %orig;
}

// Whether an object's class comes out of the SwiftUI framework. Matched by the class's home
// image rather than by name: the coordinator classes are generic Swift types whose mangled
// names shift between releases, while the framework they live in does not.
static BOOL PLIsSwiftUIObject(id object) {
	NSString *identifier = [NSBundle bundleForClass:[object class]].bundleIdentifier;
	return [identifier hasPrefix:@"com.apple.SwiftUI"];
}

static void PLLearnFallbackChildren(UIViewController *host, UIViewController *pane);
static void PLDetachStaleFallbackChildren(UIViewController *host);

// SwiftUI drives this stack through the UINavigationController delegate: its coordinator installs
// itself there and relies on the didShow callback to reconcile its record of the stack after each
// transition. A preference pane that makes itself the delegate and never restores it leaves
// SwiftUI waiting for a callback that never comes; from then on the model keeps resolving
// destinations while the stack no longer moves, and every row highlights without opening until
// Settings is relaunched. Hush's pane does this from its viewDidLoad. A delegate change that takes
// the slot from SwiftUI is therefore refused -- the pane loses transition callbacks it cannot be
// allowed to have.
- (void)setDelegate:(id)delegate {
	if (delegate && PLIsSwiftUIObject(self.delegate) && !PLIsSwiftUIObject(delegate)) {
		PLRootListNote([NSString stringWithFormat:@"[nav] refused delegate %@ over %@",
		                NSStringFromClass([delegate class]), NSStringFromClass([self.delegate class])]);
		return;
	}
	%orig;
}

- (void)pushViewController:(UIViewController *)controller animated:(BOOL)animated {
	PLNoteLiveStackPageClasses(self);
	// Substituted rather than filled afterwards: Settings builds an empty container with a
	// placeholder title for an identifier it cannot resolve, and swapping it for the real pane
	// here means one push with the right content and title from the first frame.
	//
	// Limited to the push that leaves the root list. The selection stays set while a pane is
	// open, so otherwise the hook fires again when that pane pushes a page of its own and
	// replaces it with a second copy of itself.
	UIViewController *pane = (self.viewControllers.count == 1)
		? PLRootListPaneForCurrentSelection() : nil;
	// The deep link pushes the pane itself, with the selection already naming it. That is not the
	// empty container Settings builds for a row, and treating it as one would learn the pane's
	// own children as fallback pages and open the refusal window for a push that is not
	// Settings'. It is forwarded as the ordinary push it is.
	if (pane == controller) pane = nil;
	if (pane) {
		// UIKit raises if the same view controller is pushed twice, and an exception thrown out
		// of here lands in the middle of SwiftUI's update, leaving the stack half-changed.
		if ([self.viewControllers containsObject:pane]) {
			PLRootListNote([NSString stringWithFormat:@"[nav] pane %p is already on the stack; not substituting", pane]);
			pane = nil;
		} else {
			gPLPaneShownAt = CACurrentMediaTime();
			// A preference controller reaches its navigation stack through its root controller,
			// which in Settings is a PSRootController and therefore a navigation controller. A
			// pane built outside that hierarchy has none, and the messages it sends looking for
			// one arrive back at itself. Handing it the controller it is about to be pushed onto
			// gives it what Settings would have.
			[(PSViewController *)pane setRootController:(id)self];
			// The host SwiftUI built for this row stays off the stack, carrying the fallback page
			// SwiftUI mounted into it. Learning the class here is what lets the fallback be hidden
			// and the page restored on the way back; the page is deliberately not taken out, because
			// an emptied host cannot be recognised as the fallback's place in the rebuilds that
			// follow (that is what dropped the page below on the way back).
			PLLearnFallbackChildren(controller, pane);
			PLRootListNote([NSString stringWithFormat:@"[nav] substituting %@ %p (stack %lu)",
			                NSStringFromClass(pane.class), pane,
			                (unsigned long)self.viewControllers.count]);
		}
	}
	// SwiftUI reuses one host object for the destinations it builds. A host that served our row
	// keeps the fallback page mounted in it, and a host reused for the next ordinary destination
	// then carries both pages -- the one SwiftUI mounts and the hidden fallback -- and the screen
	// comes up blank (Battery and Bluetooth showed this). A fallback child sitting next to a real
	// page is therefore taken out; a host that carries only fallbacks is left alone, because that
	// is what a genuine headphone destination looks like. The other children are noted as real
	// pages, so a leftover of theirs is never mistaken for a fallback.
	if (!pane) {
		for (UIViewController *child in controller.childViewControllers) {
			if (PLIsSwiftUIObject(child)) continue;
			PLNoteLegitPageClass(NSStringFromClass(child.class));
		}
		PLDetachStaleFallbackChildren(controller);
		// The fallback correction hides the view of a host it takes off the stack. SwiftUI
		// reuses that host object for a later destination, and a hidden host draws nothing.
		controller.view.hidden = NO;
		controller.view.alpha = 1.0;
	}
	// Every push, not only the substituted ones: when navigation stops working, what Settings
	// still attempts is the part that cannot be seen from the tweak's own actions.
	PLRootListNote([NSString stringWithFormat:@"[nav] push %@%@ onto [%@]",
	                PLDescribeControllerTree(controller),
	                pane ? @" [substituted]" : @"",
	                PLDescribeStack(self)]);
	@try {
		%orig(pane ?: controller, animated);
	} @catch (NSException *exception) {
		PLRootListNote([NSString stringWithFormat:@"[nav] push raised %@: %@",
		                exception.name, exception.reason]);
	}
}

// The page Settings builds for our row. Our rows carry a payload identifier Apple does not know,
// and Settings resolves an identifier it cannot decode to a fallback page -- an accessory page on
// iOS 18. That page is not ours to show, and it must never enter the stack.
//
// Remembered by the class of the controller the fallback hosts rather than by its own class:
// SwiftUI wraps every destination in the same hosting controller, so the wrapper says nothing.
// Recorded the first time a rebuild tries to put it where the pane belongs, and matched by child
// class afterwards -- no class name is written down here, because the fallback page changes with
// the Settings release and with whatever identifier a pane was given.
static NSMutableSet<NSString *> *gPLFallbackChildClasses(void) {
	static NSMutableSet<NSString *> *classes;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{ classes = [NSMutableSet new]; });
	return classes;
}

// Classes seen carrying the page of a destination SwiftUI pushed on its own. A host SwiftUI reuses
// can hold such a page as a leftover when it later stands in the pane's place; that page is a real
// destination, not the fallback, and must never be learnt as one -- Battery was, and from then on
// a Battery page could be treated as the fallback.
static NSMutableSet<NSString *> *gPLLegitPageClasses(void) {
	static NSMutableSet<NSString *> *classes;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{ classes = [NSMutableSet new]; });
	return classes;
}

static void PLNoteLegitPageClass(NSString *name) {
	if (!name) return;
	if ([gPLFallbackChildClasses() containsObject:name]) return;
	[gPLLegitPageClasses() addObject:name];
}

// Records every page the stack is showing as a real destination. A destination can be mounted
// into its host after the push has gone through the hook, so the pushed host alone does not name
// it; by the time the page is popped, the host carries it. Skipped while a row or pane of ours is
// involved -- the host then stands in for the fallback and its child may be the fallback page.
static void PLNoteLiveStackPageClasses(UINavigationController *navigation) {
	if (!navigation) return;
	if (PLRootListPaneForCurrentSelection()) return;
	if (PLPaneOnStack(navigation)) return;
	for (UIViewController *entry in navigation.viewControllers) {
		for (UIViewController *child in entry.childViewControllers) {
			if (PLIsSwiftUIObject(child)) continue;
			PLNoteLegitPageClass(NSStringFromClass(child.class));
		}
	}
}

// Records the class as the fallback page and starts watching its appearance. Refused for a class
// that has been seen as a real destination: the same host objects serve both.
static void PLLearnFallbackClass(NSString *name) {
	if (!name) return;
	if ([gPLLegitPageClasses() containsObject:name]) return;
	if ([gPLFallbackChildClasses() containsObject:name]) return;
	[gPLFallbackChildClasses() addObject:name];
	PLHookFallbackClass(name);
}

// The fallback instances this tweak has hidden. A host SwiftUI reuses can still carry one when it
// is pushed for an ordinary destination; that is what leaves the destination behind a hidden page
// and blank. Only these instances are taken out -- a genuine headphone page is a different
// controller of the same class and keeps its place.
#define kPLFallbackInstanceCount 8
static UIViewController *gPLFallbackInstances[kPLFallbackInstanceCount];
static NSUInteger gPLFallbackInstanceNext = 0;

static void PLRememberFallbackInstance(UIViewController *controller) {
	if (!controller) return;
	for (NSUInteger index = 0; index < kPLFallbackInstanceCount; index++) {
		if (gPLFallbackInstances[index] == controller) return;
	}
	gPLFallbackInstances[gPLFallbackInstanceNext++ % kPLFallbackInstanceCount] = controller;
}

static BOOL PLIsRememberedFallbackInstance(UIViewController *controller) {
	for (NSUInteger index = 0; index < kPLFallbackInstanceCount; index++) {
		if (gPLFallbackInstances[index] == controller) return YES;
	}
	return NO;
}

// The class of the page a hosting entry carries. SwiftUI wraps every destination in the same
// hosting controller, so only the child says which page is underneath.
static NSString *PLHostedChildClass(UIViewController *controller) {
	UIViewController *child = controller.childViewControllers.firstObject;
	return child ? NSStringFromClass(child.class) : nil;
}

// The fallback page is already mounted by the time a rebuild names it: SwiftUI loads the
// destination for the selected row eagerly, puts its view in the navigation host, and only then
// asks for the stack that would show it. The rebuild below takes the entry back out, but the
// view is on screen for the half second before that rebuild arrives, which is what the user sees
// as the accessory page flashing during a back transition.
//
// The entry is never hidden in place and left on the stack. Where the pane is missing the entry
// is replaced outright, so there is nothing left to show; a fallback that has already been
// mounted somewhere else is only hidden while it is being removed. Hiding without removing is
// what leaves an empty screen behind: the stack keeps a page whose view is invisible, and
// nothing draws in its place until the next rebuild, which is the black frame the first version
// of this correction showed.
//
// Only the instance found in a rebuild is touched, never the class: the same class is the real
// page for a genuine headphone row, and that one is reached without passing through here.
static void PLHideFallbackController(UIViewController *controller, NSString *childClass) {
	PLRememberFallbackInstance(controller);
	controller.view.hidden = YES;
	controller.view.alpha = 0.0;
	for (UIViewController *child in controller.childViewControllers) {
		child.view.hidden = YES;
		child.view.alpha = 0.0;
	}
	PLRootListNote([NSString stringWithFormat:@"[nav] hid fallback %@ hosted by %@",
	                childClass, NSStringFromClass(controller.class)]);
}

// Whether the class of the controller a hosting entry carries is one we have learnt to be a
// fallback. The class is learnt from the rebuild that puts it where the pane belongs; nothing is
// written down in the source, because the fallback page changes with the Settings release.
static BOOL PLIsFallbackEntry(UIViewController *controller) {
	NSString *child = PLHostedChildClass(controller);
	if (child == nil || ![gPLFallbackChildClasses() containsObject:child]) return NO;
	// A host that also carries the page we put back into it is showing that page, not the
	// fallback. Only a host whose children are all fallbacks (or SwiftUI wiring) is the fallback
	// entry -- dropping it would take the page below it off the stack.
	for (UIViewController *other in controller.childViewControllers) {
		NSString *name = NSStringFromClass(other.class);
		if ([gPLFallbackChildClasses() containsObject:name]) continue;
		if (PLIsSwiftUIObject(other)) continue;
		return NO;
	}
	return YES;
}

// The host being displaced by the pane exists only for our row, so a non-SwiftUI child it carries
// is the fallback page by construction -- unless it is a page left over from an ordinary
// destination pushed through the same host, which the legit set rules out. Nothing is taken out
// here: the fallback has to stay recognisable in the rebuilds that follow the open and the back.
//
// A host SwiftUI reuses for this row can also carry the pane an earlier open left in it -- the
// rebuilds that follow an open put the pane into the same kind of host. That pane is not the
// fallback; learning its class would hide every pane of the class whenever one of our rows is
// open, which is the blank root list seen after opening General from a session that had opened
// Tweaks before.
static void PLLearnFallbackChildren(UIViewController *host, UIViewController *pane) {
	if (!host) return;
	for (UIViewController *child in host.childViewControllers) {
		if (PLIsSwiftUIObject(child)) continue;
		if (pane && (child == pane || [child isKindOfClass:pane.class])) continue;
		PLLearnFallbackClass(NSStringFromClass(child.class));
	}
}

static void PLDetachStaleFallbackChildren(UIViewController *host) {
	if (!host) return;
	// A host carrying a page that is not a fallback is showing a real destination; a fallback
	// child next to it is the leftover that would cover that destination. A host whose children
	// are all fallbacks is left alone -- that is the shape of a genuine headphone destination.
	BOOL hasRealPage = NO;
	for (UIViewController *child in host.childViewControllers) {
		if (PLIsSwiftUIObject(child)) continue;
		if (![gPLFallbackChildClasses() containsObject:NSStringFromClass(child.class)]) {
			hasRealPage = YES;
			break;
		}
	}
	for (UIViewController *child in [host.childViewControllers copy]) {
		if (PLIsSwiftUIObject(child)) continue;
		NSString *name = NSStringFromClass(child.class);
		if (![gPLFallbackChildClasses() containsObject:name]) continue;
		if (!hasRealPage && !PLIsRememberedFallbackInstance(child)) continue;
		[child willMoveToParentViewController:nil];
		[child.view removeFromSuperview];
		[child removeFromParentViewController];
		PLRootListNote([NSString stringWithFormat:@"[nav] detached stale fallback %@ from reused host %p",
		                name, host]);
	}
}

// Whether a replacement is the stack that is already there, except that a fallback host stands in
// a place the pane (or a page opened from it) occupies on the live stack.
//
// SwiftUI emits that shape while it reconciles its path with a stack the pane was added to. It is
// not a request to change the stack -- the stack is already what we want -- but answering it hands
// SwiftUI's destination host a place, and SwiftUI then mounts its fallback into the host of the
// page below, replacing a real page with the accessory page and taking that page off the stack.
// The call is left unanswered instead; the stack that is there is the answer.
static BOOL PLRepeatsStackExceptFallback(NSArray<UIViewController *> *live,
                                         NSArray<UIViewController *> *replacement) {
	if (live.count == 0 || live.count != replacement.count) return NO;
	BOOL stoodIn = NO;
	for (NSUInteger index = 0; index < live.count; index++) {
		if (live[index] == replacement[index]) continue;
		if (!PLIsFallbackEntry(replacement[index])) return NO;
		stoodIn = YES;
	}
	return stoodIn;
}

// The pane this tweak put on the stack, wherever it currently sits.
//
// Reading the pane from the model's selection is not enough. The selection is written before the
// push, and tapping a row inside the pane can rewrite it to that row's own identifier -- one Apple
// knows, not one of ours -- before the rebuild that follows arrives. When that happens the lookup
// returns nil, the rebuild is forwarded untouched, and SwiftUI's path -- which names the root,
// a host for our row and the page that was tapped, never the pane itself -- replaces a stack that
// still had the pane in it. The pane is then gone, and the next back lands on the host for our
// row: an empty page under Settings' back button.
//
// The pane is therefore also looked up on the stack. A container the root list opened answers by
// its mark; one a host on top of PreferenceLoader opened answers by the title of the row it
// belongs to, which is on the page and only readable on Settings' own stack.
static UIViewController *PLPaneOnStack(UINavigationController *navigation) {
	NSArray<UIViewController *> *stack = navigation.viewControllers;
	for (UIViewController *controller in stack.reverseObjectEnumerator) {
		if (PLRootListIsFilledContainer(controller)) return controller;
	}

	// The unmarked case is only read on Settings' own stack -- the one SwiftUI built. A tweak's
	// internal navigation controller carries none of those entries, and its pages are not ours to
	// correct.
	BOOL swiftUIStack = NO;
	for (UIViewController *controller in stack) {
		if (PLIsSwiftUIObject(controller)) { swiftUIStack = YES; break; }
	}
	if (!swiftUIStack) return nil;

	// A pane built outside the root list -- a host on top of PreferenceLoader opens the same pages
	// through its own table, and those pages are not marked -- is still one of our entries: the
	// row's title is on the page, and the page is on the stack under it. The title is what tells
	// it apart from the pages a pane pushes, which carry titles of the tweak's own. Read from the
	// bottom, because the pane is the first entry after the root: a page deep inside a pane that
	// happened to repeat the row's title is not it.
	for (UIViewController *controller in stack) {
		if (PLIsSwiftUIObject(controller)) continue;
		if (PLIsFallbackEntry(controller)) continue;
		NSString *title = controller.title ?: controller.navigationItem.title;
		if (PLRootListHasEntryTitled(title)) return controller;
	}
	return nil;
}

// The stack as it should be once a correction has been forwarded: the root, the pane, then the
// pages opened from the pane, in the order they are already in.
//
// UIKit does not always keep the order of an animated replacement when the replacement arrives
// while a pop is still in flight. It is not the array that is wrong afterwards -- the entries are
// the same -- but their order: the page that was on top at the start of the pop can come out
// first, so a single back ends on our list instead of on the page below the one that was popped.
// SwiftUI has already delivered the right set by then; only the order has to be put back, and it
// is put back without animation so it cannot race another transition.
static void PLSettleStackSoon(UINavigationController *navigation, UIViewController *pane,
                              UIViewController *root) {
	if (!navigation || !pane) return;
	dispatch_async(dispatch_get_main_queue(), ^{
		NSArray<UIViewController *> *live = navigation.viewControllers;
		if (![live containsObject:pane]) return;

		UIViewController *first = [live containsObject:root] ? root : live.firstObject;
		if (!first || first == pane) return;

		NSMutableArray<UIViewController *> *fixed = [NSMutableArray arrayWithObjects:first, pane, nil];
		BOOL pastPane = NO;
		for (UIViewController *controller in live) {
			if (controller == pane) { pastPane = YES; continue; }
			if (!pastPane || controller == first || PLIsFallbackEntry(controller)) continue;
			[fixed addObject:controller];
		}
		if ([fixed isEqualToArray:live]) return;
#if DEBUG
		PLRootListNote([NSString stringWithFormat:@"[nav] settling the order back to [%@]",
		                PLDescribeStack(navigation)]);
#endif
		[navigation setViewControllers:fixed animated:NO];
	});
}

// Removing the fallback from a rebuilt stack is not enough on its own. SwiftUI keeps its own
// record of the path -- root, our row, the pane's pages -- and reconciles it a moment after a
// pop, on its own schedule. When it does, it builds a fresh destination for our row: a new
// fallback controller, which is mounted and actually shown for about half a second before the
// rebuild that takes it away arrives. That is the accessory page the user sees flashing while
// backing out.
//
// That controller is not placed by any stack call the hooks above can see, so the page is
// caught where every page passes through instead: its own appearance callbacks, hooked on the
// class once that class has been learnt. The view is hidden whenever the selected row is one of
// ours -- the only time this class is reached by us rather than by a real headphone row -- and
// the correction below takes it off the stack as soon as the stack can take the change.
typedef void (*PLAppearanceHook)(id, SEL, BOOL);
static PLAppearanceHook gPLFallbackViewWillAppear = NULL;
static PLAppearanceHook gPLFallbackViewDidAppear = NULL;

// The page a hosting controller was showing, kept from the moment the fallback is about to take
// its place. SwiftUI reuses one host for its current destination, and on the way back from a
// pane's page it moves the destination's fallback into that host: the page below is taken out of
// the host, the fallback is mounted and then hidden, and the host is left blank. The page itself
// survives -- the controller and its view are still usable -- so it is kept here and put back
// into the host once it has been taken out. It is kept for the life of the process, like the
// panes themselves: its view stays in the host, and a page whose controller was released under
// a live view would answer its rows with a dead delegate.
//
// This file is built without ARC, so the page is retained by hand. The host is not retained: it
// is on the navigation stack for as long as the entry can come back.
#define kPLPageSlotCount 8
static UIViewController *gPLPageHosts[kPLPageSlotCount];
static UIViewController *gPLPageSlots[kPLPageSlotCount];
static NSUInteger gPLPageSlotNext = 0;

static void PLRememberPageInHost(UIViewController *host, UIViewController *page) {
	if (!host || !page) return;
	for (NSUInteger index = 0; index < kPLPageSlotCount; index++) {
		if (gPLPageHosts[index] != host) continue;
		if (gPLPageSlots[index] != page) {
			[gPLPageSlots[index] release];
			gPLPageSlots[index] = [page retain];
		}
		return;
	}
	NSUInteger slot = gPLPageSlotNext++ % kPLPageSlotCount;
	[gPLPageSlots[slot] release];
	gPLPageHosts[slot] = host;
	gPLPageSlots[slot] = [page retain];
}

static UIViewController *PLRememberedPageInHost(UIViewController *host) {
	if (!host) return nil;
	for (NSUInteger index = 0; index < kPLPageSlotCount; index++) {
		if (gPLPageHosts[index] == host) return gPLPageSlots[index];
	}
	return nil;
}

// The page a host was showing before the fallback took its place: a child that is not itself a
// fallback and not one of SwiftUI's hosting entries.
static UIViewController *PLPageInHost(UIViewController *host) {
	for (UIViewController *child in host.childViewControllers) {
		if (PLIsSwiftUIObject(child)) continue;
		if (PLIsFallbackEntry(child)) continue;
		// The fallback itself may be a direct child rather than a host carrying it.
		if ([gPLFallbackChildClasses() containsObject:NSStringFromClass(child.class)]) continue;
		return child;
	}
	return nil;
}

static void PLPutPageBackInHost(UIViewController *host, UIViewController *page, BOOL ignoreOtherChild) {
	dispatch_async(dispatch_get_main_queue(), ^{
		PLRootListNote([NSString stringWithFormat:@"[nav] restore turn: host %p page %p",
		                host, page]);
		if (!host || !page || [host.childViewControllers containsObject:page]) return;
		UIViewController *showing = PLPageInHost(host);
		// The page just left this host by itself (see -willMoveToParentViewController:), so a
		// child sitting there now is the replacement SwiftUI is mounting -- the fallback, whether
		// or not its class has been learnt yet. It must not keep the page out.
		if (showing && showing != page && !ignoreOtherChild) return;
		if (page.parentViewController && page.parentViewController != host) return;
		// Being a real child again is what lets the page navigate: the navigation controller is
		// found by walking up the parent chain, and the host is the entry on the stack.
		if (page.parentViewController != host) {
			[host addChildViewController:page];
			[page didMoveToParentViewController:host];
		}
		// SwiftUI clears the host's navigation item when the fallback takes the page's place, and
		// putting the page back does not bring its title and buttons with it. They still belong to
		// the page, so the host shows them again.
		UINavigationItem *pageItem = page.navigationItem;
		UINavigationItem *hostItem = host.navigationItem;
		if (hostItem.title.length == 0) {
			hostItem.title = pageItem.title.length ? pageItem.title : page.title;
		}
		if (hostItem.rightBarButtonItems.count == 0 && pageItem.rightBarButtonItems.count > 0) {
			hostItem.rightBarButtonItems = pageItem.rightBarButtonItems;
		}
		if (hostItem.leftBarButtonItems.count == 0 && pageItem.leftBarButtonItems.count > 0) {
			hostItem.leftBarButtonItems = pageItem.leftBarButtonItems;
		}
		PLRootListNote([NSString stringWithFormat:@"[nav] items: page '%@'/'%@' right %lu | host '%@'/'%@' right %lu",
		                page.title, page.navigationItem.title,
		                (unsigned long)page.navigationItem.rightBarButtonItems.count,
		                host.title, host.navigationItem.title,
		                (unsigned long)host.navigationItem.rightBarButtonItems.count]);
		page.view.frame = host.view.bounds;
		page.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
		[host.view addSubview:page.view];
		[host.view bringSubviewToFront:page.view];
		PLRootListNote([NSString stringWithFormat:@"[nav] put page %@/%p back into host %p (nav %p)",
		                NSStringFromClass(page.class), page, host, page.navigationController]);
	});
}

static void PLRestorePageInHost(UIViewController *host, UIViewController *page) {
	PLPutPageBackInHost(host, page, NO);
}

// Used when the page was seen leaving the host: whatever else the host holds now is SwiftUI's
// replacement, not another real page of this host.
static void PLReattachPageInHost(UIViewController *host, UIViewController *page) {
	PLPutPageBackInHost(host, page, YES);
}

// The page is taken out of its host a moment after the fallback starts appearing, and the host
// is blank from then until the page is put back. Waiting for the fallback's -viewDidAppear: is
// too late -- that callback fires only once the transition that hid the page is over. The host
// is checked instead, so the page goes back within a frame or two of being taken out.
static void PLWatchHostForEviction(UIViewController *host, UIViewController *page, int turns) {
	if (!host || !page || turns <= 0) return;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.03 * NSEC_PER_SEC)),
	               dispatch_get_main_queue(), ^{
		if (![host.childViewControllers containsObject:page]) {
			PLRestorePageInHost(host, page);
			return;
		}
		PLWatchHostForEviction(host, page, turns - 1);
	});
}

// Taken off the stack as soon as it is on it. Called a turn after the appearance request rather
// than inside the callback: UIKit is in the middle of a transition by then, and replacing the
// stack under it is what makes transitions end in the wrong place.
static void PLRemoveFallbackSoon(UIViewController *controller) {
	dispatch_async(dispatch_get_main_queue(), ^{
		UINavigationController *navigation = controller.navigationController;
		if (!navigation) return;
		NSMutableArray<UIViewController *> *fixed = [navigation.viewControllers mutableCopy];
		if (![fixed containsObject:controller]) return;
		[fixed removeObject:controller];
		if (fixed.count < 2) return;
#if DEBUG
		PLRootListNote([NSString stringWithFormat:@"[nav] removing a fallback shown at the top of %@",
		                PLDescribeStack(navigation)]);
#endif
		[navigation setViewControllers:fixed animated:NO];
	});
}

static void PLFallbackAppeared(id self, SEL cmd, BOOL animated, PLAppearanceHook original) {
	UIViewController *controller = (UIViewController *)self;
	UINavigationController *navigation = controller.navigationController;
	UIViewController *selected = PLRootListPaneForCurrentSelection();
	UIViewController *onStack = navigation ? PLPaneOnStack(navigation) : nil;
	// The appearance hooks are installed per class, and a class that was learnt from a host which
	// still carried a pane for this row names a pane as well. The pane is never the fallback:
	// hiding it leaves the root list alone on screen until the next rebuild, and the class stays
	// wrong for every later open. An appearance by the pane itself is forwarded untouched, and the
	// class is taken back out of the learnt set so hosts carrying it stop being treated as
	// fallbacks.
	if (controller == selected || controller == onStack) {
		NSString *name = NSStringFromClass(controller.class);
		if ([gPLFallbackChildClasses() containsObject:name]) {
			[gPLFallbackChildClasses() removeObject:name];
			PLRootListNote([NSString stringWithFormat:
			                @"[nav] unlearnt fallback class %@: it is our pane", name]);
		}
		if (original) original(self, cmd, animated);
		return;
	}
	// The selection is one way to know a row of ours is open; the stack is the other. SettingsNest
	// opens the page through its own table, and a rebuild that follows a tap inside a pane leaves
	// the selection naming something else entirely -- the pane on the stack still says the page is
	// one of ours, and this fallback is only ever reached because a row of ours was selected.
	if (selected || onStack) {
		PLRememberFallbackInstance(controller);
		controller.view.hidden = YES;
		controller.view.alpha = 0.0;
		for (UIViewController *child in controller.childViewControllers) {
			child.view.hidden = YES;
			child.view.alpha = 0.0;
		}
		PLRootListNote([NSString stringWithFormat:@"[nav] fallback %@ %@ while our row is selected",
		                NSStringFromClass(controller.class),
		                cmd == @selector(viewWillAppear:) ? @"will appear" : @"did appear"]);
		// Before the fallback is shown the host still carries the page that was there; after it is
		// shown, that page has been taken out and the host is blank. Kept and put back in the turn
		// that follows the appearance.
		PLRootListNote(@"[nav] step: about to read the parent");
		UIViewController *host = controller.parentViewController;
		PLRootListNote([NSString stringWithFormat:@"[nav] step: parent %p", host]);
		if (cmd == @selector(viewWillAppear:)) {
			UIViewController *page = PLPageInHost(host);
			PLRootListNote([NSString stringWithFormat:@"[nav] will appear: host %p has page %p",
			                host, page]);
			if (page) {
				PLRememberPageInHost(host, page);
				PLRootListNote([NSString stringWithFormat:@"[nav] step: remembered page %p", page]);
				PLWatchHostForEviction(host, page, 60);
			}
		} else {
			PLRootListNote(@"[nav] step: about to look up the page");
			UIViewController *page = PLRememberedPageInHost(host);
			PLRootListNote([NSString stringWithFormat:@"[nav] step: looked up %p", page]);
			PLRootListNote([NSString stringWithFormat:@"[nav] did appear: host %p keeps page %p",
			                host, page]);
			if (page) {
				PLRestorePageInHost(host, page);
				PLRootListNote(@"[nav] step: restore scheduled");
			}
		}
#if DEBUG
		if (navigation) PLRootListNote([NSString stringWithFormat:@"[nav] stack there: %@",
		                               PLDescribeStack(navigation)]);
		UIViewController *parent = controller.parentViewController;
		NSMutableArray<NSString *> *kids = [NSMutableArray array];
		for (UIViewController *child in parent.childViewControllers) {
			[kids addObject:[NSString stringWithFormat:@"%@/%p hidden %d alpha %.2f frame %@ view %p super %p",
			                 NSStringFromClass(child.class), child, child.view.hidden,
			                 child.view.alpha, NSStringFromCGRect(child.view.frame),
			                 child.view, child.view.superview]];
		}
		PLRootListNote([NSString stringWithFormat:@"[nav] fallback parent %@/%p onStack %d kids [%@] hostview %p subs %lu",
		                NSStringFromClass(parent.class), parent,
		                (int)[navigation.viewControllers containsObject:parent],
		                [kids componentsJoinedByString:@" | "],
		                parent.view, (unsigned long)parent.view.subviews.count]);
#endif
		if (navigation && [navigation.viewControllers containsObject:controller]) {
			PLRemoveFallbackSoon(controller);
		}
	}
	if (original) original(self, cmd, animated);
}

static void PLFallbackWillAppear(id self, SEL cmd, BOOL animated) {
	PLFallbackAppeared(self, cmd, animated, gPLFallbackViewWillAppear);
}

static void PLFallbackDidAppear(id self, SEL cmd, BOOL animated) {
	PLFallbackAppeared(self, cmd, animated, gPLFallbackViewDidAppear);
}

// Applied once per learnt class. The hooks are class-wide, but they do nothing unless the
// selected row is ours; a genuine headphone page keeps its normal appearance.
static void PLHookFallbackClass(NSString *className) {
	static NSMutableSet<NSString *> *hooked;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{ hooked = [NSMutableSet new]; });
	if ([hooked containsObject:className]) return;
	[hooked addObject:className];

	Class cls = objc_getClass(className.UTF8String);
	if (!cls) return;
	BOOL will = class_getInstanceMethod(cls, @selector(viewWillAppear:)) != NULL;
	BOOL did = class_getInstanceMethod(cls, @selector(viewDidAppear:)) != NULL;
	if (will) {
		MSHookMessageEx(cls, @selector(viewWillAppear:), (IMP)PLFallbackWillAppear,
		                (IMP *)&gPLFallbackViewWillAppear);
	}
	if (did) {
		MSHookMessageEx(cls, @selector(viewDidAppear:), (IMP)PLFallbackDidAppear,
		                (IMP *)&gPLFallbackViewDidAppear);
	}
	PLRootListNote([NSString stringWithFormat:@"[nav] watching the appearance of fallback %@ (will %d, did %d)",
	                className, will, did]);
}

// SwiftUI rebuilds the whole stack from its own record of the path whenever a page opened from a
// pane pushes one of its own -- and on a few other occasions as well. That rebuild does not come
// through -pushViewController:; it arrives here, with a destination for every row on the path.
// The destination for our row is the one Settings builds from the identifier that marks it as
// ours -- an identifier Apple does not know, which it resolves to the fallback page anyway. The
// substituted push only covers the first push, so without this the rebuilt stack carries that
// page at the pane's depth, and it is what the user lands on when backing out of it.
//
// It arrives in two shapes. Where the pane belongs, the fallback sits in the pane's place and is
// replaced by the pane. On the way back, SwiftUI keeps the pane and appends the fallback for the
// row that is still selected, so the accessory page ends up on top of the pane; an appended entry
// is dropped instead. The pane's own pages keep the places SwiftUI built for them.
//
// The corrected array is applied without animation. The call arrives while SwiftUI's own
// transition is running; an animated replacement with a different set makes UIKit animate entries
// that are already on their way out and leaves the screen empty in between, which is the black
// frame the first version of this correction showed.
- (void)setViewControllers:(NSArray<UIViewController *> *)controllers animated:(BOOL)animated {
	NSMutableArray<UIViewController *> *rebuilt = [controllers mutableCopy];
	BOOL changed = NO;

	// A URL that Settings handled itself appends the tweak's page as its own SwiftUI host on top
	// of the entry it reserved for the selected row, and that reserved entry renders nothing:
	// backing out of the page lands on an empty screen. The page is recognised by the controller
	// it hosts -- the same class, and the same title, as one of this tweak's panes -- and the
	// stack is collapsed to the root and the pane itself. Entries above the page are pages opened
	// from it and keep their places.
	UIViewController *linkedPane = nil;
	NSInteger linkedIndex = NSNotFound;
	for (NSInteger index = 1; index < (NSInteger)rebuilt.count; index++) {
		UIViewController *host = rebuilt[(NSUInteger)index];
		UIViewController *child = host.childViewControllers.firstObject;
		if (!child || !child.title.length) continue;
		if (!PLRootListHasEntryTitled(child.title)) continue;
		UIViewController *candidate = PLRootListPaneForTitle(child.title);
		if (!candidate || ![child isKindOfClass:candidate.class]) continue;
		linkedPane = candidate;
		linkedIndex = index;
		break;
	}
	if (linkedPane && (linkedIndex != 1 || rebuilt.count != 2)) {
		NSMutableArray<UIViewController *> *collapsed =
			[NSMutableArray arrayWithObjects:rebuilt.firstObject, linkedPane, nil];
		for (NSInteger index = linkedIndex + 1; index < (NSInteger)rebuilt.count; index++) {
			[collapsed addObject:rebuilt[(NSUInteger)index]];
		}
		PLRootListNote([NSString stringWithFormat:
		                @"[nav] deep-link stack collapsed to the root and %@ (host at index %ld of %lu)",
		                linkedPane.title ?: @"the pane", (long)linkedIndex,
		                (unsigned long)rebuilt.count]);
		rebuilt = collapsed;
		changed = YES;
	}

	UIViewController *pane = linkedPane;
	if (!pane && rebuilt.count >= 2) {
		pane = PLRootListPaneForCurrentSelection();
		// The selection stops naming our row as soon as a row inside the pane is tapped, and it
		// can be rewritten by Settings at other times as well. The pane that is already on the
		// stack is the same page either way, and the rebuild that arrives afterwards is one that
		// would drop it, so it is looked for there too.
		if (!pane) {
			// Not while the pane is being left: the rebuild that follows a pop still carries it
			// for a moment, and putting it back would make it impossible to leave.
			if (CACurrentMediaTime() - gPLPaneLeftAt > kPLPaneLeftWindow) {
				pane = PLPaneOnStack(self);
#if DEBUG
				if (pane) {
					PLRootListNote([NSString stringWithFormat:@"[nav] pane %p taken from the stack (%@)",
					                pane, NSStringFromClass(pane.class)]);
				}
#endif
			}
		}
	}
#if DEBUG
	{
		NSMutableArray<NSString *> *incoming = [NSMutableArray array];
		for (UIViewController *controller in controllers) {
			[incoming addObject:PLDescribeControllerTree(controller)];
		}
		PLRootListNote([NSString stringWithFormat:@"[nav] setViewControllers [%@] -> [%@] pane %p",
		                PLDescribeStack(self), [incoming componentsJoinedByString:@" > "], pane]);
	}
#endif
	if (pane && PLRepeatsStackExceptFallback(self.viewControllers, rebuilt)) {
		PLRootListNote(@"[nav] rebuild only repeated the stack with a fallback; not applied");
		return;
	}
	if (pane) {
		NSInteger paneIndex = NSNotFound;
		for (NSInteger index = 0; index < (NSInteger)rebuilt.count; index++) {
			if (rebuilt[(NSUInteger)index] == pane) { paneIndex = index; break; }
		}

		// A pane at the root of Settings' own stack is one the previous rebuild pushed down. It
		// belongs directly after the root, and while it sits at index 0 every back leaves the
		// screen empty. Only that stack is reordered: in the split view's detail column the pane
		// *is* the root, the pages it pushes follow it there by design, and none of Settings' own
		// hosting entries are on that stack.
		BOOL settingsStack = NO;
		for (UIViewController *controller in rebuilt) {
			if (PLIsSwiftUIObject(controller)) { settingsStack = YES; break; }
		}
		if (paneIndex == 0 && settingsStack && rebuilt.count >= 2) {
			// Restored around the root: the entry at index 0 is the pane only because the previous
			// rebuild dropped the root; pushing the pane behind it puts back what SwiftUI meant.
			[rebuilt removeObjectAtIndex:0];
			[rebuilt insertObject:pane atIndex:(rebuilt.count > 0 ? 1 : 0)];
			paneIndex = [rebuilt indexOfObject:pane];
			changed = YES;
			PLRootListNote([NSString stringWithFormat:@"[nav] pane %p moved back behind the root",
			                pane]);
		}

		// Where the pane is missing, the fallback occupies its depth, and the entries above carry
		// the pages opened from it. Reading the replacement slot from -controllers[1] instead of
		// the array as it is now would name a page that merely moved down when a fallback above it
		// was dropped, and later rebuilds would then delete that page.
		if (paneIndex == NSNotFound) {
			NSInteger slot = NSNotFound;
			for (NSInteger index = 1; index < (NSInteger)rebuilt.count; index++) {
				if (PLIsFallbackEntry(rebuilt[(NSUInteger)index])) { slot = index; break; }
			}
			if (slot == NSNotFound) {
				// The entry in the pane's place is the fallback, and this is where its class is
				// learnt. Recorded only while the pane is actually there, so a rebuild that is
				// already past the pane cannot teach us the wrong class.
				slot = 1;
				NSString *replaced = PLHostedChildClass(rebuilt[1]);
				BOOL paneInPlace = self.viewControllers.count >= 2 && self.viewControllers[1] == pane;
				if (replaced && paneInPlace) {
					// From now on the class can arrive on its own schedule, so it is watched
					// rather than only filtered out when a rebuild happens to mention it. The
					// learner refuses a class already seen as a real destination.
					PLLearnFallbackClass(replaced);
				}
			}
			// The displaced entry is replaced before the set is applied, so it is never shown;
			// hiding the host here would outlive it -- SwiftUI reuses the host for the next
			// destination and that page then comes up hidden.
#if DEBUG
			NSString *displaced = PLHostedChildClass(rebuilt[(NSUInteger)slot]);
			UIViewController *displacedController = rebuilt[(NSUInteger)slot];
			NSString *displacedTitle = displacedController.title ? displacedController.title : @"";
			NSString *displacedChild = displaced ? displaced : @"-";
			PLRootListNote([NSString stringWithFormat:@"[nav] pane %p put back at index %ld (was %@/%p/\"%@\" child %@)",
			                pane, (long)slot, NSStringFromClass(displacedController.class),
			                displacedController, displacedTitle, displacedChild]);
#endif
			rebuilt[(NSUInteger)slot] = pane;
			paneIndex = slot;
			changed = YES;
			[(PSViewController *)pane setRootController:(id)self];
		}

		// Drop a fallback that SwiftUI appended above the pane. Never at or below the pane's own
		// place, and never the last remaining entry: a stack that has become a single entry is
		// Settings leaving the pane, and an empty stack is no stack at all.
		for (NSInteger index = (NSInteger)rebuilt.count - 1; index > paneIndex; index--) {
			UIViewController *entry = rebuilt[(NSUInteger)index];
			if (PLIsFallbackEntry(entry)) {
				NSString *child = PLHostedChildClass(entry);
				PLHideFallbackController(entry, child);
				PLRootListNote([NSString stringWithFormat:@"[nav] dropped fallback %@ at index %ld",
				                child, (long)index]);
				[rebuilt removeObjectAtIndex:(NSUInteger)index];
				changed = YES;
			}
		}
	}
	if (changed) {
		// A rebuild that grows the stack is Settings opening a page, not a correction of the
		// pane sitting in it: SwiftUI re-emits the whole path whenever a page is added, so the
		// array carries one more entry than the live stack. Forwarding that without animation is
		// what made pages opened inside a pane appear instantly -- the push was applied as a
		// non-animated replacement. It is an opening, so it keeps the animation UIKit was asked
		// for. A rebuild that replaces or removes entries is the back direction, where an
		// animated replacement leaves an empty screen between the two stacks.
		BOOL opening = rebuilt.count > self.viewControllers.count;
		PLRootListNote([NSString stringWithFormat:@"[nav] forwarding the corrected set%@: [%@]",
		                (opening && animated) ? @" with animation" : @" without animation",
		                [rebuilt componentsJoinedByString:@" > "]]);
		%orig(rebuilt, (opening && animated) ? YES : NO);
		PLSettleStackSoon(self, pane, rebuilt.firstObject);
	} else {
		%orig(controllers, animated);
	}
#if DEBUG
	PLRootListNote([NSString stringWithFormat:@"[nav] after setViewControllers: %@",
	                PLDescribeStack(self)]);
#endif
}

- (UIViewController *)popViewControllerAnimated:(BOOL)animated {
	PLNoteLiveStackPageClasses(self);
	PLRootListNote([NSString stringWithFormat:@"[nav] pop (ours %d) from [%@]",
	                PLRootListIsFilledContainer(self.topViewController),
	                PLDescribeStack(self)]);
	// A pane this tweak did not build is not refused: refusing is what keeps the root list's own
	// pane open, and there is nothing to keep here. When the page being popped is the pane itself,
	// the rebuild that follows is noted so it is not put back -- only then; a page the pane pushed
	// leaves the pane on the stack, and a rebuild that arrives for that pop must still be able to
	// find it.
	BOOL paneAtTop = PLRootListIsFilledContainer(self.topViewController);
	if (!paneAtTop && self.viewControllers.count >= 2) {
		UIViewController *onStack = PLPaneOnStack(self);
		paneAtTop = onStack != nil && onStack == self.topViewController;
	}
	if (!PLRootListIsFilledContainer(self.topViewController)) {
		if (paneAtTop) gPLPaneLeftAt = CACurrentMediaTime();
		return %orig;
	}

	BOOL interactive = self.interactivePopGestureRecognizer.state == UIGestureRecognizerStateBegan ||
	                   self.interactivePopGestureRecognizer.state == UIGestureRecognizerStateChanged;
	BOOL expired = CACurrentMediaTime() - gPLPaneShownAt > kPLRefusalWindow;
	if (gPLUserAskedToPop || interactive || expired) {
		// Noted so the rebuild that still lists the pane on its way out is not corrected back
		// into the stack: the fallback in -setViewControllers: is skipped for a moment after a
		// pop is allowed, and this is that moment. The expiry is Settings removing the pane on
		// its own; the other two are the user leaving it, and both have to stick.
		gPLPaneLeftAt = CACurrentMediaTime();
		gPLUserAskedToPop = NO;
		// The pane is not released here: that would run the tweak's own teardown, which not
		// every tweak survives. Panes are kept for the life of the process instead.
		return %orig;
	}

	PLRootListNote(@"[nav] refused to drop the filled pane");
	// SwiftUI treats the pop as done regardless, and rebuilding the root list scrolls it back to
	// the top. Taken here, while the list is still behind the pane, and written back over the next
	// few turns.
	PLRootListHoldRootScroll();
	return nil;
}

// SwiftUI drops the whole path through these when it cannot resolve one of its elements, so the
// page is gone without any of the hooks above seeing it. Our rows are such an element: their
// identifier carries a string rather than a device, so Settings cannot map it when a root list
// update makes it re-resolve the path -- headphones connecting is the update users hit -- and
// the whole stack above the root list is popped. That call comes from Settings, not from the
// user: leaving a pane goes through the back button or the swipe, which pop one controller at a
// time. A pop that would take the pane off the stack is therefore refused, the way
// -popViewControllerAnimated: refuses the housekeeping pop that follows a push.
//
// A pane at the root of its own stack (the split view's detail column) is unaffected: popping to
// it keeps it, so the index test below lets the pop through.
static BOOL PLPopWouldDropPane(UINavigationController *navigation, UIViewController *target) {
	UIViewController *pane = PLPaneOnStack(navigation);
	if (!pane) return NO;
	NSArray<UIViewController *> *stack = navigation.viewControllers;
	NSUInteger paneIndex = [stack indexOfObject:pane];
	if (paneIndex == NSNotFound) return NO;
	// The pop keeps its target and everything below it. The pane survives when it sits at or
	// below the target; anything above the target is removed with the pop.
	NSUInteger targetIndex = target ? [stack indexOfObject:target] : NSNotFound;
	if (targetIndex != NSNotFound && targetIndex >= paneIndex) return NO;
	UIGestureRecognizerState state = navigation.interactivePopGestureRecognizer.state;
	if (gPLUserAskedToPop ||
	    state == UIGestureRecognizerStateBegan || state == UIGestureRecognizerStateChanged) {
		return NO;
	}
	return YES;
}

- (NSArray<UIViewController *> *)popToRootViewControllerAnimated:(BOOL)animated {
#if DEBUG
	PLRootListNote([NSString stringWithFormat:@"[nav] popToRoot (animated %d) from [%@]",
	                animated, PLDescribeStack(self)]);
#endif
	if (PLPopWouldDropPane(self, self.viewControllers.firstObject)) {
		PLRootListNote(@"[nav] refused to drop the path to the root while a pane is open");
		PLRootListHoldRootScroll();
		return @[];
	}
	NSArray<UIViewController *> *popped = %orig;
#if DEBUG
	PLRootListNote([NSString stringWithFormat:@"[nav] after popToRoot: [%@]", PLDescribeStack(self)]);
#endif
	return popped;
}

- (NSArray<UIViewController *> *)popToViewController:(UIViewController *)viewController animated:(BOOL)animated {
#if DEBUG
	PLRootListNote([NSString stringWithFormat:@"[nav] popToViewController %@/%p (animated %d) from [%@]",
	                NSStringFromClass(viewController.class), viewController, animated,
	                PLDescribeStack(self)]);
#endif
	if (PLPopWouldDropPane(self, viewController)) {
		PLRootListNote([NSString stringWithFormat:
		                @"[nav] refused to pop to %@/%p while a pane is open",
		                NSStringFromClass(viewController.class), viewController]);
		PLRootListHoldRootScroll();
		return @[];
	}
	NSArray<UIViewController *> *popped = %orig;
#if DEBUG
	PLRootListNote([NSString stringWithFormat:@"[nav] after popToViewController: [%@]", PLDescribeStack(self)]);
#endif
	return popped;
}

// A navigation controller that appears without any of the calls above is a new stack, not a
// rebuilt one -- the shape a scene rebuilt from scratch takes.
- (void)viewDidAppear:(BOOL)animated {
#if DEBUG
	PLRootListNote([NSString stringWithFormat:@"[nav] appeared [%@]", PLDescribeStack(self)]);
#endif
	%orig;
}

%end

// Logos registers hooks ahead of the preprocessor, so the hook itself cannot sit under #if
// DEBUG: the body is compiled out instead, and the registration stays harmless in release.
%hook UIWindow

- (void)setRootViewController:(UIViewController *)rootViewController {
#if DEBUG
	UIViewController *previous = self.rootViewController;
	%orig;
	PLRootListNote([NSString stringWithFormat:@"[nav] window %p root %@/%p -> %@/%p",
	                self, NSStringFromClass(previous.class), previous,
	                NSStringFromClass(rootViewController.class), rootViewController]);
#else
	%orig;
#endif
}

%end

%end
/* }}} */

/* {{{ The fixed entry URL
   prefs:root=Tweaks opens the Tweaks list. Settings resolves prefs:root= for Apple's own pages
   only, so the URL is caught at the scene and the row's pane is opened through the root list.
   The same URL is what MCP open_url, Shortcuts and uiopen hand to the device. */
static NSString *const kPLDeepLinkTweaksTitle = @"Tweaks";

// The title the URL asks for, or nil when the URL is not prefs:root=Tweaks.
//
// prefs:root=Tweaks is the current shape, and prefs://root=Tweaks is accepted as well: the URL is
// meant to be typed into automation tools, and either spelling reaches the scene. Only that exact
// root is claimed -- every other prefs: URL keeps the behaviour Settings gives it.
static NSString *PLDeepLinkTitleForURL(NSURL *url) {
	if (![url isKindOfClass:NSURL.class]) return nil;
	if (![url.scheme.lowercaseString isEqualToString:@"prefs"]) return nil;

	NSString *rest = url.absoluteString;
	NSRange colon = [rest rangeOfString:@":"];
	if (colon.location == NSNotFound) return nil;
	rest = [rest substringFromIndex:colon.location + 1];
	if ([rest hasPrefix:@"//"]) rest = [rest substringFromIndex:2];
	NSRange question = [rest rangeOfString:@"?"];
	if (question.location != NSNotFound) rest = [rest substringFromIndex:question.location + 1];

	for (NSString *pair in [rest componentsSeparatedByString:@"&"]) {
		NSRange equals = [pair rangeOfString:@"="];
		if (equals.location == NSNotFound) continue;
		NSString *name = [pair substringToIndex:equals.location];
		if (![name.lowercaseString isEqualToString:@"root"]) continue;
		NSString *value = [pair substringFromIndex:equals.location + 1];
		value = [value stringByRemovingPercentEncoding] ?: value;
		if ([value caseInsensitiveCompare:kPLDeepLinkTweaksTitle] == NSOrderedSame) {
			return kPLDeepLinkTweaksTitle;
		}
	}
	return nil;
}

static void PLDeepLinkAttempt(NSString *title, NSInteger attempt) {
	if (PLRootListOpenEntryTitled(title)) {
		// The pane went on screen without going through the push substitution, so the window the
		// housekeeping pop is refused in has not been opened by that path. Open it here, the same
		// way a substituted push does.
		gPLPaneShownAt = CACurrentMediaTime();
		PLRootListNote([NSString stringWithFormat:@"[deep-link] opened %@ on attempt %ld",
		                title, (long)attempt + 1]);
		return;
	}
	// A cold launch arrives before the scene has a window or the model has a snapshot, and the row
	// itself waits for the injector. Both settle within a few seconds; the attempt is repeated
	// rather than dropped, because this URL is the one thing an automation tool cannot retry by
	// tapping through the list.
	if (attempt >= 40) {
		PLRootListNote([NSString stringWithFormat:@"[deep-link] gave up opening %@ after %ld attempts",
		                title, (long)attempt + 1]);
		return;
	}
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
	               dispatch_get_main_queue(), ^{
		PLDeepLinkAttempt(title, attempt + 1);
	});
}

static BOOL PLDeepLinkHandleContexts(NSSet<UIOpenURLContext *> *contexts) {
	BOOL handled = NO;
	for (UIOpenURLContext *context in contexts) {
		NSString *title = PLDeepLinkTitleForURL(context.URL);
		if (!title) continue;
		handled = YES;
		PLDeepLinkAttempt(title, 0);
	}
	return handled;
}

// The first moments of a cold launch are spent building and rebuilding the navigation stacks.
// Opening the row inside that window leaves a push whose transition never completes, and the
// page is a snapshot of a table that had not read its rows yet. The URL is applied only after
// the launch has settled, which is the same path a tap on the row takes.
static BOOL PLDeepLinkHandleColdContexts(NSSet<UIOpenURLContext *> *contexts) {
	BOOL handled = NO;
	for (UIOpenURLContext *context in contexts) {
		NSString *title = PLDeepLinkTitleForURL(context.URL);
		if (!title) continue;
		handled = YES;
		PLRootListNote([NSString stringWithFormat:
		                @"[deep-link] cold URL deferred until the launch settles: %@", title]);
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
		               dispatch_get_main_queue(), ^{
			PLDeepLinkAttempt(title, 0);
		});
	}
	return handled;
}

// The same set without the URL this tweak owns. Settings' own handling of prefs:root=Tweaks
// builds a second, empty page for the row and leaves an empty entry under it, so the URL is
// taken out of what the original implementation sees and only this tweak's own open runs.
static NSSet<UIOpenURLContext *> *PLContextsWithoutTweakLinks(NSSet<UIOpenURLContext *> *contexts) {
	if (!contexts.count) return contexts;
	NSMutableSet<UIOpenURLContext *> *kept = [NSMutableSet set];
	for (UIOpenURLContext *context in contexts) {
		if (!PLDeepLinkTitleForURL(context.URL)) [kept addObject:context];
	}
	return kept.count == contexts.count ? contexts : kept;
}

// The URL contexts a cold launch carries are rebuilt by UISceneConnectionOptions from its
// launch options every time they are read, and the property itself is readonly. The getter is
// what every reader -- Settings, SwiftUI and this tweak -- goes through, so the tweak's own URL
// is filtered there. Our own handler asks the original getter for the unfiltered value.
typedef NSSet<UIOpenURLContext *> *(*PLURLContextsGetterIMP)(id, SEL);
static PLURLContextsGetterIMP gPLURLContextsGetter = NULL;
typedef NSDictionary *(*PLLaunchOptionsGetterIMP)(id, SEL);
static PLLaunchOptionsGetterIMP gPLLaunchOptionsGetter = NULL;

static NSSet<UIOpenURLContext *> *PLURLContextsGetterReplacement(id self, SEL _cmd) {
	NSSet *contexts = gPLURLContextsGetter ? gPLURLContextsGetter(self, _cmd) : nil;
	return PLContextsWithoutTweakLinks(contexts);
}

// The URL contexts are also stored in the launch options dictionary, under a private key, and
// that dictionary is what the getter above rebuilds them from. Settings reads the dictionary
// itself on a cold launch, so the same URL is taken out of there as well.
static NSDictionary *PLLaunchOptionsGetterReplacement(id self, SEL _cmd) {
	NSDictionary *dictionary = gPLLaunchOptionsGetter ? gPLLaunchOptionsGetter(self, _cmd) : nil;
	if (!dictionary.count) return dictionary;

	id contexts = dictionary[@"_UISceneConnectionOptionsURLContextKey"];
	NSSet *filtered = PLContextsWithoutTweakLinks(contexts);
	if (filtered == contexts) return dictionary;

	NSMutableDictionary *copy = [dictionary mutableCopy];
	if (filtered.count) {
		copy[@"_UISceneConnectionOptionsURLContextKey"] = filtered;
	} else {
		[copy removeObjectForKey:@"_UISceneConnectionOptionsURLContextKey"];
	}
	return copy;
}

// The value our own handler needs, read past both filters.
static NSSet<UIOpenURLContext *> *PLUnfilteredURLContexts(UISceneConnectionOptions *options) {
	if (gPLLaunchOptionsGetter) {
		NSDictionary *dictionary =
			gPLLaunchOptionsGetter(options, @selector(_launchOptionsDictionary));
		id contexts = dictionary[@"_UISceneConnectionOptionsURLContextKey"];
		if ([contexts isKindOfClass:[NSSet class]]) return contexts;
		if ([contexts isKindOfClass:[NSArray class]]) return [NSSet setWithArray:contexts];
	}
	if (gPLURLContextsGetter) return gPLURLContextsGetter(options, @selector(URLContexts));
	return options.URLContexts;
}

static void PLHookConnectionOptionsURLContexts(void) {
	Class cls = objc_getClass("UISceneConnectionOptions");
	if (!cls || gPLURLContextsGetter) return;

	SEL launchOptionsSelector = @selector(_launchOptionsDictionary);
	Method launchOptionsMethod = class_getInstanceMethod(cls, launchOptionsSelector);
	if (launchOptionsMethod) {
		IMP original = NULL;
		MSHookMessageEx(cls, launchOptionsSelector, (IMP)PLLaunchOptionsGetterReplacement, &original);
		gPLLaunchOptionsGetter = (PLLaunchOptionsGetterIMP)original;
	}

	SEL selector = @selector(URLContexts);
	Method method = class_getInstanceMethod(cls, selector);
	if (method) {
		IMP original = NULL;
		MSHookMessageEx(cls, selector, (IMP)PLURLContextsGetterReplacement, &original);
		gPLURLContextsGetter = (PLURLContextsGetterIMP)original;
	}
	PLRootListNote(@"[deep-link] connection options URL getters filtered");
}

// Whether the URL names one of Settings' own prefs: pages. The tweak's own URL is not one of
// them: it is the only prefs: link this tweak claims, and everything else is Settings' to open.
static BOOL PLURLIsSystemPrefs(NSURL *url) {
	if (![url isKindOfClass:NSURL.class]) return NO;
	if (PLDeepLinkTitleForURL(url)) return NO;
	NSString *scheme = url.scheme.lowercaseString;
	return [scheme isEqualToString:@"prefs"] || [scheme isEqualToString:@"app-prefs"];
}

// Whether the set carries a page Settings opens itself. The tweak's own URL has already been
// taken out by PLContextsWithoutTweakLinks, so any prefs: link left here names an Apple page.
static BOOL PLContextsCarrySystemPrefsURL(NSSet<UIOpenURLContext *> *contexts) {
	for (UIOpenURLContext *context in contexts) {
		if (PLURLIsSystemPrefs(context.URL)) return YES;
	}
	return NO;
}

// The stack entry that shows our pane: the pane itself, or the SwiftUI host that carries it when
// Settings pushed the destination for our row on its own (the warm path -- a host whose child is
// the pane). Taking the pane off such a stack means taking the host that holds it.
static UIViewController *PLPaneEntryOnStack(UINavigationController *navigation) {
	NSArray<UIViewController *> *stack = navigation.viewControllers;
	for (UIViewController *controller in stack.reverseObjectEnumerator) {
		if (PLRootListIsFilledContainer(controller)) return controller;
		if (!PLIsSwiftUIObject(controller)) continue;
		for (UIViewController *child in controller.childViewControllers) {
			if (PLRootListIsFilledContainer(child)) return controller;
		}
	}
	return nil;
}

// A system prefs: URL arriving while one of our panes owns the stack.
//
// Settings opens a prefs: page by rebuilding SwiftUI's navigation path, and the path it builds
// comes from the root list's selection. While the selection names one of our rows, the rebuild
// spends it on a destination Apple cannot resolve: with our pane on the stack the rebuild takes
// the pane out first and the screen is left on a blank host -- a General link after a Tweaks
// session ends on an empty page instead of Settings' own page.
//
// So the pane is taken off the stack and the selection cleared before the URL reaches Settings,
// which then opens the page from the root list a fresh launch would have shown it. gPLPaneLeftAt
// keeps a rebuild that still lists the pane from putting it back while the replacement settles.
//
// Returns YES when a pane (or the host carrying it) was taken off the stack.
static BOOL PLDismissPaneForSystemURL(void) {
	BOOL cleared = PLRootListClearSelection();
	UINavigationController *navigation = PLRootListNavigationController();
	if (!navigation) {
		PLRootListNote(@"[deep-link] dismiss: no navigation controller");
		return NO;
	}

	UIViewController *entry = PLPaneEntryOnStack(navigation);
	PLRootListNote([NSString stringWithFormat:
	                @"[deep-link] dismiss: cleared %d nav %p (%@) stack %lu pane %p",
	                cleared, navigation, NSStringFromClass(object_getClass(navigation)),
	                (unsigned long)navigation.viewControllers.count, entry]);
	if (!entry) return NO;

	NSArray<UIViewController *> *stack = navigation.viewControllers;
	if (![stack containsObject:entry]) return NO;

	gPLPaneLeftAt = CACurrentMediaTime();
	NSMutableArray<UIViewController *> *kept = [NSMutableArray arrayWithCapacity:stack.count];
	for (UIViewController *controller in stack) {
		if (controller == entry) break;
		[kept addObject:controller];
	}
	PLRootListNote([NSString stringWithFormat:
	                @"[deep-link] system URL: taking the pane off the stack (selection cleared %d)",
	                cleared]);
	(void)cleared;
	[navigation setViewControllers:kept animated:NO];
	return YES;
}

/* {{{ The scene delegate that actually receives the URL
   Settings' own scene delegate is the superclass in the scene's delegate chain on iOS 18:
   the running delegate is SwiftUI.AppSceneDelegate, which inherits -willConnectToSession:
   from that class but implements -openURLContexts: itself. A %hook on the superclass sees
   the cold launch and never sees a URL that arrives while the scene is running. The running
   class is looked up by name at runtime -- it carries a module dot that a compile-time
   %hook cannot spell -- and its method is hooked once. */
typedef void (*PLSceneOpenURLContextsIMP)(id, SEL, UIScene *, NSSet<UIOpenURLContext *> *);
static PLSceneOpenURLContextsIMP gPLSceneOpenURLContexts = NULL;
static Class gPLSceneOpenURLContextsClass = Nil;

static void PLSceneOpenURLContextsReplacement(id self, SEL _cmd, UIScene *scene,
                                              NSSet<UIOpenURLContext *> *contexts) {
#if DEBUG
	for (UIOpenURLContext *context in contexts) {
		PLRootListNote([NSString stringWithFormat:@"[deep-link] %@ openURLContexts: %@",
		                NSStringFromClass(object_getClass(self)),
		                context.URL.absoluteString ?: @"(nil)"]);
	}
#endif
	NSSet<UIOpenURLContext *> *forwarded = PLContextsWithoutTweakLinks(contexts);
	BOOL dismissed = NO;
	if (PLContextsCarrySystemPrefsURL(forwarded)) dismissed = PLDismissPaneForSystemURL();
	if (dismissed) {
		// Taking the pane off the stack changes it outside SwiftUI's own navigation path. The
		// coordinator only learns about that from the next update, and a URL routed before it
		// does is computed against the stack it still remembers -- the destination is built and
		// then dropped, and the screen stays where it was. The URL is therefore handed over on
		// the next turn, after the coordinator has seen the stack as it now is.
		PLRootListNote(@"[deep-link] system URL: forwarding after the stack change settles");
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)),
		               dispatch_get_main_queue(), ^{
			if (gPLSceneOpenURLContexts) gPLSceneOpenURLContexts(self, _cmd, scene, forwarded);
		});
	} else if (gPLSceneOpenURLContexts) {
		gPLSceneOpenURLContexts(self, _cmd, scene, forwarded);
	}
	if (PLDeepLinkHandleContexts(contexts)) {
		PLRootListNote(@"[deep-link] URL opened while the scene was running");
	}
}

static void PLHookSceneDelegateURL(void) {
	Class cls = objc_getClass("SwiftUI.AppSceneDelegate");
	if (!cls) return;
	if (cls == gPLSceneOpenURLContextsClass) return;

	SEL selector = @selector(scene:openURLContexts:);
	Method method = class_getInstanceMethod(cls, selector);
#if DEBUG
	PLRootListNote([NSString stringWithFormat:@"[deep-link] %@; %@ scene:openURLContexts:",
	                NSStringFromClass(cls), method ? @"implements" : @"does not implement"]);
#endif
	if (!method) return;
	if (gPLSceneOpenURLContextsClass) {
		PLRootListNote(@"[deep-link] a second scene delegate class appeared; not hooking it");
		return;
	}

	IMP original = NULL;
	MSHookMessageEx(cls, selector, (IMP)PLSceneOpenURLContextsReplacement, &original);
	gPLSceneOpenURLContexts = (PLSceneOpenURLContextsIMP)original;
	gPLSceneOpenURLContextsClass = cls;
	PLRootListNote([NSString stringWithFormat:@"[deep-link] scene delegate URL hook installed on %@",
	                NSStringFromClass(cls)]);
}
/* }}} */

/* {{{ The application delegate's URL entry
   A URL handed to Settings while it is already running does not always travel through the
   scene delegate: prefs:root= URLs are also delivered to the application delegate, and that
   is where Settings' own prefs: handling lives. The delegate is a Swift class the tweak
   cannot name at compile time, so it is found from the running application and its method is
   hooked once, shortly after launch. Only a URL for this tweak is claimed; everything else
   still sees the original implementation and its own behaviour. */
typedef BOOL (*PLAppDelegateOpenURLIMP)(id, SEL, UIApplication *, NSURL *, NSDictionary *);
static PLAppDelegateOpenURLIMP gPLAppDelegateOpenURL = NULL;
static Class gPLAppDelegateURLClass = Nil;

static BOOL PLAppDelegateOpenURLReplacement(id self, SEL _cmd, UIApplication *application,
                                            NSURL *url, NSDictionary *options) {
#if DEBUG
	PLRootListNote([NSString stringWithFormat:@"[deep-link] app delegate %@ received %@",
	                NSStringFromClass(object_getClass(self)), url.absoluteString ?: @"(nil)"]);
#endif
	if (PLURLIsSystemPrefs(url)) (void)PLDismissPaneForSystemURL();
	BOOL result = gPLAppDelegateOpenURL
		? gPLAppDelegateOpenURL(self, _cmd, application, url, options) : NO;
	if (PLDeepLinkTitleForURL(url)) {
		PLRootListNote(@"[deep-link] the URL belongs to the tweak; opening Tweaks");
		PLDeepLinkAttempt(kPLDeepLinkTweaksTitle, 0);
	}
	return result;
}

static void PLHookApplicationDelegateURL(void) {
	Class applicationClass = objc_getClass("UIApplication");
	if (!applicationClass || ![applicationClass respondsToSelector:@selector(sharedApplication)]) return;

	UIApplication *application = [(id)applicationClass sharedApplication];
	id delegate = application.delegate;
	Class cls = object_getClass(delegate);
	if (!cls || cls == gPLAppDelegateURLClass) return;

	SEL selector = @selector(application:openURL:options:);
	Method method = class_getInstanceMethod(cls, selector);
#if DEBUG
	PLRootListNote([NSString stringWithFormat:@"[deep-link] app delegate is %@; %@ application:openURL:options:",
	                NSStringFromClass(cls), method ? @"implements" : @"does not implement"]);
#endif
	if (!method) return;
	if (gPLAppDelegateURLClass) {
		// Hooking a second class with the one saved original would forward the new class's calls
		// to the old class's implementation. The delegate class does not change during a launch;
		// if it ever does, leave the new one alone rather than risk that.
		PLRootListNote(@"[deep-link] a second application delegate class appeared; not hooking it");
		return;
	}

	IMP original = NULL;
	MSHookMessageEx(cls, selector, (IMP)PLAppDelegateOpenURLReplacement, &original);
	gPLAppDelegateOpenURL = (PLAppDelegateOpenURLIMP)original;
	gPLAppDelegateURLClass = cls;
	PLRootListNote([NSString stringWithFormat:@"[deep-link] app delegate URL hook installed on %@",
	                NSStringFromClass(cls)]);
}

#if DEBUG
// Which URL-related methods actually exist on the classes that can receive one. A warm URL is
// delivered through one of these; printing them narrows the search without a debugger.
static void PLDumpMethodsContaining(NSString *label, Class cls, NSArray<NSString *> *needles) {
	if (!cls) {
		PLRootListNote([NSString stringWithFormat:@"[urlroute] %@: class missing", label]);
		return;
	}
	NSUInteger found = 0;
	unsigned int count = 0;
	Method *methods = class_copyMethodList(cls, &count);
	for (unsigned int i = 0; methods && i < count; i++) {
		NSString *name = @(sel_getName(method_getName(methods[i])));
		for (NSString *needle in needles) {
			if ([name rangeOfString:needle].location == NSNotFound) continue;
			PLRootListNote([NSString stringWithFormat:@"[urlroute] %@ -%@ %s", label, name,
			                method_getTypeEncoding(methods[i])]);
			found++;
			break;
		}
	}
	free(methods);
	PLRootListNote([NSString stringWithFormat:@"[urlroute] %@: %lu method(s)", label, (unsigned long)found]);
}

static void PLDumpControllerTree(UIViewController *controller, NSInteger depth) {
	if (!controller || depth > 5) return;
	NSMutableString *indent = [NSMutableString string];
	for (NSInteger i = 0; i < depth; i++) [indent appendString:@"  "];
	NSString *detail = @"";
	if ([controller isKindOfClass:[UINavigationController class]]) {
		NSMutableArray<NSString *> *names = [NSMutableArray array];
		for (UIViewController *entry in ((UINavigationController *)controller).viewControllers) {
			[names addObject:[NSString stringWithFormat:@"%@/\"%@\"",
			                  NSStringFromClass(entry.class), entry.title ?: @""]];
		}
		detail = [NSString stringWithFormat:@" stack [%@]", [names componentsJoinedByString:@" > "]];
	} else if ([controller isKindOfClass:[UISplitViewController class]]) {
		UISplitViewController *split = (UISplitViewController *)controller;
		detail = [NSString stringWithFormat:@" collapsed %d displayMode %ld",
		          split.isCollapsed, (long)split.displayMode];
	}
	PLRootListNote([NSString stringWithFormat:@"[structure] %@%@/%p/\"%@\"%@", indent,
	                NSStringFromClass(controller.class), controller, controller.title ?: @"", detail]);
	for (UIViewController *child in controller.childViewControllers) {
		PLDumpControllerTree(child, depth + 1);
	}
	PLDumpControllerTree(controller.presentedViewController, depth + 1);
}

static void PLDumpViewStructure(void) {
	for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
		if (![scene isKindOfClass:[UIWindowScene class]]) continue;
		UIWindowScene *windowScene = (UIWindowScene *)scene;
		for (UIWindow *window in windowScene.windows) {
			PLRootListNote([NSString stringWithFormat:
			                @"[structure] scene %p active %ld window %p key %d",
			                scene, (long)windowScene.activationState, window, window.isKeyWindow]);
			PLDumpControllerTree(window.rootViewController, 0);
		}
	}
}

// Settings' own prefs: URL router. Every class from the Settings/Preferences modules is scanned
// for selectors that could take a URL, so the handler the cold launch uses can be named.
static void PLDumpSettingsURLSelectors(void) {
	int count = objc_getClassList(NULL, 0);
	if (count <= 0) return;
	Class *classes = (Class *)malloc(sizeof(Class) * (NSUInteger)count);
	if (!classes) return;
	count = objc_getClassList(classes, count);
	NSUInteger classesMatched = 0;
	NSUInteger selectorsFound = 0;
	for (int i = 0; i < count; i++) {
		const char *className = class_getName(classes[i]);
		if (!strstr(className, "Settings") && !strstr(className, "Preferences") &&
		    !strstr(className, "Prefs")) continue;
		classesMatched++;

		BOOL wholeClass = strstr(className, "SettingsAppNavigationModel") ||
			strstr(className, "SettingsService") || strstr(className, "URLRouting") ||
			strstr(className, "URLRoute");
		unsigned int methodCount = 0;
		Method *methods = class_copyMethodList(classes[i], &methodCount);
		for (unsigned int j = 0; methods && j < methodCount; j++) {
			const char *selector = sel_getName(method_getName(methods[j]));
			BOOL interesting = strstr(selector, "URL") || strstr(selector, "url") ||
				strstr(selector, "prefs") || strstr(selector, "Prefs") ||
				strstr(selector, "root=");
			if (!wholeClass && !interesting) continue;
			PLRootListNote([NSString stringWithFormat:@"[urlroute] %s -%s %s", className, selector,
			                method_getTypeEncoding(methods[j])]);
			selectorsFound++;
		}
		free(methods);
	}
	free(classes);
	PLRootListNote([NSString stringWithFormat:@"[urlroute] settings classes %lu, URL selectors %lu",
	                (unsigned long)classesMatched, (unsigned long)selectorsFound]);
}

static void PLDumpURLRouting(void) {
	NSArray<NSString *> *needles = @[@"URL", @"url", @"Open", @"open", @"connect", @"continue"];
	Class applicationClass = objc_getClass("UIApplication");
	Class sceneClass = objc_getClass("UIScene");
	Class windowSceneClass = objc_getClass("UIWindowScene");
	Class appDelegateClass = objc_getClass("SwiftUI.AppDelegate");
	Class settingsDelegateClass = objc_getClass("_TtC11SettingsApp24SettingsAppSceneDelegate");

	PLDumpMethodsContaining(@"scene delegate", settingsDelegateClass, needles);
	PLDumpMethodsContaining(@"app delegate", appDelegateClass, needles);
	PLDumpMethodsContaining(@"UIApplication", applicationClass, needles);
	PLDumpMethodsContaining(@"UIScene", sceneClass, needles);
	PLDumpMethodsContaining(@"UIWindowScene", windowSceneClass, needles);

	Class optionsClass = objc_getClass("UISceneConnectionOptions");
	unsigned int ivarCount = 0;
	Ivar *ivars = optionsClass ? class_copyIvarList(optionsClass, &ivarCount) : NULL;
	for (unsigned int i = 0; ivars && i < ivarCount; i++) {
		PLRootListNote([NSString stringWithFormat:@"[urlroute] UISceneConnectionOptions ivar %s %s",
		                ivar_getName(ivars[i]), ivar_getTypeEncoding(ivars[i])]);
	}
	free(ivars);
	PLDumpMethodsContaining(@"UISceneConnectionOptions", optionsClass,
	                        @[@"URL", @"url", @"ptions", @"ontext"]);

	UIApplication *application = [(id)applicationClass sharedApplication];
	PLRootListNote([NSString stringWithFormat:@"[urlroute] running delegate %@",
	                NSStringFromClass(object_getClass(application.delegate))]);
	for (UIScene *scene in application.connectedScenes) {
		PLRootListNote([NSString stringWithFormat:@"[urlroute] running scene %@ delegate %@",
		                NSStringFromClass(scene.class), NSStringFromClass(object_getClass(scene.delegate))]);
		for (Class cls = object_getClass(scene.delegate); cls; cls = class_getSuperclass(cls)) {
			PLRootListNote([NSString stringWithFormat:@"[urlroute]   delegate chain %@",
			                NSStringFromClass(cls)]);
		}
		PLDumpMethodsContaining(@"running scene delegate", object_getClass(scene.delegate), needles);
	}
}
#endif
/* }}} */

// Both URL entries are installed together: the scene delegate receives a URL while the scene
// is running, the application delegate receives one when the platform delivers it there.
static void PLInstallURLHooks(void) {
	PLHookSceneDelegateURL();
	PLHookApplicationDelegateURL();
}

#if DEBUG
// Which of UIApplication's inbound URL methods the launch URL actually goes through. Both are
// void-returning private methods; the original is always called, this only records the call.
static void (*gPLOrigApplicationOpenURLPayload)(id, SEL, id, id);
static void (*gPLOrigApplicationOpenURLAction)(id, SEL, id, id, id);
static void (*gPLOrigApplicationOpenURL)(id, SEL, id);

static void PLApplicationOpenURLPayload(id self, SEL _cmd, id url, id payload) {
	NSString *description = [payload description] ?: @"(nil)";
	if (description.length > 500) description = [description substringToIndex:500];
	PLRootListNote([NSString stringWithFormat:@"[urlroute] _applicationOpenURL:payload: %@ | %@",
	                url, description]);
	if (gPLOrigApplicationOpenURLPayload) gPLOrigApplicationOpenURLPayload(self, _cmd, url, payload);
}

static void PLApplicationOpenURLAction(id self, SEL _cmd, id action, id payload, id origin) {
	NSString *description = [payload description] ?: @"(nil)";
	if (description.length > 500) description = [description substringToIndex:500];
	PLRootListNote([NSString stringWithFormat:
	                @"[urlroute] _applicationOpenURLAction:payload:origin: %@ | %@ | %@",
	                action, description, origin]);
	if (gPLOrigApplicationOpenURLAction) gPLOrigApplicationOpenURLAction(self, _cmd, action, payload, origin);
}

static void PLApplicationOpenURL(id self, SEL _cmd, id url) {
	PLRootListNote([NSString stringWithFormat:@"[urlroute] applicationOpenURL: %@", url]);
	if (gPLOrigApplicationOpenURL) gPLOrigApplicationOpenURL(self, _cmd, url);
}

static void PLInstallApplicationURLDiagnostics(void) {
	Class cls = objc_getClass("UIApplication");
	if (!cls) return;

	SEL payloadSelector = @selector(_applicationOpenURL:payload:);
	if (class_getInstanceMethod(cls, payloadSelector)) {
		MSHookMessageEx(cls, payloadSelector, (IMP)PLApplicationOpenURLPayload,
		                (IMP *)&gPLOrigApplicationOpenURLPayload);
	}
	SEL actionSelector = @selector(_applicationOpenURLAction:payload:origin:);
	if (class_getInstanceMethod(cls, actionSelector)) {
		MSHookMessageEx(cls, actionSelector, (IMP)PLApplicationOpenURLAction,
		                (IMP *)&gPLOrigApplicationOpenURLAction);
	}
	SEL openSelector = @selector(applicationOpenURL:);
	if (class_getInstanceMethod(cls, openSelector)) {
		MSHookMessageEx(cls, openSelector, (IMP)PLApplicationOpenURL,
		                (IMP *)&gPLOrigApplicationOpenURL);
	}
}
#endif

#if DEBUG
// Which navigation-related methods SwiftUI's hosting controllers override themselves. A call that
// lands on a subclass override never reaches the UINavigationController hooks below, so this is
// how a pop or a stack reset that bypasses them is identified.
static void PLDumpNavigationStackOverrides(void) {
	int count = objc_getClassList(NULL, 0);
	if (count <= 0) return;
	Class *classes = (Class *)malloc(sizeof(Class) * (NSUInteger)count);
	if (!classes) return;
	count = objc_getClassList(classes, count);
	NSUInteger matched = 0;
	NSUInteger named = 0;
	for (int i = 0; i < count; i++) {
		Class cls = classes[i];
		BOOL isNavigation = NO;
		for (Class parent = class_getSuperclass(cls); parent; parent = class_getSuperclass(parent)) {
			if (parent == [UINavigationController class]) { isNavigation = YES; break; }
		}
		const char *name = class_getName(cls);
		if (strstr(name, "NavigationStack")) {
			named++;
			Class parent = class_getSuperclass(cls);
			PLRootListNote([NSString stringWithFormat:@"[navdump] %s isa %s",
			                name, parent ? class_getName(parent) : "(none)"]);
		}
		if (!isNavigation || !strstr(name, "NavigationStackHostingController")) continue;
		matched++;

		unsigned int methodCount = 0;
		Method *methods = class_copyMethodList(cls, &methodCount);
		NSMutableArray<NSString *> *names = [NSMutableArray array];
		for (unsigned int j = 0; methods && j < methodCount; j++) {
			const char *selector = sel_getName(method_getName(methods[j]));
			if (!strstr(selector, "op") && !strstr(selector, "iew") && !strstr(selector, "ath") &&
			    !strstr(selector, "tack") && !strstr(selector, "eset")) continue;
			[names addObject:@(selector)];
		}
		if (methods) free(methods);
		PLRootListNote([NSString stringWithFormat:@"[navdump] %s overrides [%@]",
		                name, [names componentsJoinedByString:@", "]]);
	}
	free(classes);
	PLRootListNote([NSString stringWithFormat:@"[navdump] %lu NavigationStackHostingController class(es), %lu named NavigationStack, %d scanned",
	                (unsigned long)matched, (unsigned long)named, count]);
}

// The stack can change without any of the public entry points firing: SwiftUI rewrites it
// through private selectors when it reconciles a path it can no longer resolve. They are listed
// here, and the private replacement used by Settings' navigation controller is wrapped for the
// trace, so a stack that changes without a public call can still be followed.
static void PLDumpNavigationPrivates(void);

typedef void (*PLPrivateStackRewriteIMP)(id, SEL, NSArray<UIViewController *> *, BOOL);
static PLPrivateStackRewriteIMP gPLPrivateStackRewrite;

static void PLPrivateStackRewrite(id self, SEL cmd, NSArray<UIViewController *> *controllers, BOOL animated) {
	NSMutableArray<NSString *> *names = [NSMutableArray array];
	for (UIViewController *controller in controllers) {
		[names addObject:PLDescribeControllerTree(controller)];
	}
	PLRootListNote([NSString stringWithFormat:@"[nav] %@ animated %d -> [%@]",
	                NSStringFromSelector(cmd), animated, [names componentsJoinedByString:@" > "]]);
	if (gPLPrivateStackRewrite) gPLPrivateStackRewrite(self, cmd, controllers, animated);
}

static void PLDumpNavigationPrivates(void) {
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		NSMutableArray<NSString *> *classes = [NSMutableArray arrayWithObject:@"UINavigationController"];
		for (NSString *name in @[@"SwiftUI.UIKitNavigationController",
		                         @"_TtC7SwiftUI25UIKitNavigationController"]) {
			if (NSClassFromString(name)) [classes addObject:name];
		}
		for (NSString *name in classes) {
			Class cls = NSClassFromString(name);
			if (!cls) continue;
			unsigned int count = 0;
			Method *methods = class_copyMethodList(cls, &count);
			NSMutableArray<NSString *> *names = [NSMutableArray array];
			for (unsigned int i = 0; methods && i < count; i++) {
				const char *selector = sel_getName(method_getName(methods[i]));
				if (!strstr(selector, "iewControllers") && !strstr(selector, "op")) continue;
				[names addObject:@(selector)];
			}
			if (methods) free(methods);
			PLRootListNote([NSString stringWithFormat:@"[navsel] %@: [%@]", name,
			                [names componentsJoinedByString:@", "]]);
		}
		SEL privateRewrite = NSSelectorFromString(@"_setViewControllers:animated:");
		Class nav = [UINavigationController class];
		if (privateRewrite && class_getInstanceMethod(nav, privateRewrite)) {
			gPLPrivateStackRewrite = NULL;
			MSHookMessageEx(nav, privateRewrite, (IMP)PLPrivateStackRewrite,
			                (IMP *)&gPLPrivateStackRewrite);
			PLRootListNote(@"[navsel] _setViewControllers:animated: wrapped");
		} else {
			PLRootListNote(@"[navsel] _setViewControllers:animated: absent");
		}
	});
}
#endif

%ctor {
	PLCrashLogInstall();
	PLRootListNote([NSString stringWithFormat:@"ctor in %@", NSBundle.mainBundle.bundleIdentifier]);
#if DEBUG
	{
		NSString *probePath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"plnav.log"];
		NSError *probeError = nil;
		BOOL probeOK = [@"probe\n" writeToFile:probePath atomically:NO
		                              encoding:NSUTF8StringEncoding error:&probeError];
		PLLog(@"[note] note file %@ (write %d, error %@)", probePath, probeOK, probeError);
		PLLog(@"[probe] build marker navsel-19 present");
	}
#endif

	// Before any scene connects: the getter is how every reader of a cold launch's URL contexts
	// gets them, so the tweak's own URL is filtered out from the first read on.
	PLHookConnectionOptionsURLContexts();
#if DEBUG
	PLInstallApplicationURLDiagnostics();
#endif

	// Only the two real root list controllers. Upstream also falls back to PSGGeneralController,
	// which on iOS 18 and later is every launch, and puts the entries inside General; the root
	// list injector places them at the bottom of the base Settings list instead.
	Class targetRootClass = objc_getClass("PSUIPrefsListController");
	if (targetRootClass == Nil) {
		targetRootClass = objc_getClass("PrefsListController");
	}
	PLLog(@"targetRootClass = %s", targetRootClass ? class_getName(targetRootClass) : "(none)");
	// Nothing to substitute when the class is gone, and %init on Nil would register hooks that
	// can never fire.
	if (targetRootClass != Nil) {
		%init(PrefsListController = targetRootClass);
	}

	// Gated on the class rather than on a version number: a version check cannot notice Apple
	// moving or renaming the scene delegate, an objc_getClass probe can.
	PLRootListNote([NSString stringWithFormat:@"targetRootClass = %s",
	               targetRootClass ? class_getName(targetRootClass) : "(none)"]);
	Class sceneDelegate = objc_getClass("_TtC11SettingsApp24SettingsAppSceneDelegate");
	if (sceneDelegate) {
		%init(RootList);
		%init(Navigation);
		// Only the URL callbacks the class actually implements are hooked. An inherited optional
		// scene-delegate method can be absent, and a hook over a missing original has nothing to
		// forward to.
		BOOL hasOpenURLContexts =
			class_getInstanceMethod(sceneDelegate, @selector(scene:openURLContexts:)) != NULL;
		BOOL hasWillConnect =
			class_getInstanceMethod(sceneDelegate, @selector(scene:willConnectToSession:options:)) != NULL;
		if (hasOpenURLContexts) {
			%init(DeepLinkOpen);
		}
		if (hasWillConnect) {
			%init(DeepLinkConnect);
		}
#if DEBUG
		PLRootListNote([NSString stringWithFormat:
		                @"[deep-link] scene delegate: openURLContexts %d, willConnect %d",
		                hasOpenURLContexts, hasWillConnect]);
#endif
		PLReopenRefusalWindowOnForeground();
		// Install at load rather than waiting for sceneDidBecomeActive: the first root-list
		// snapshot can be published and evaluated before the scene becomes active, and an
		// injection after that evaluation is not seen by SwiftUI until Settings rebuilds again.
		// The observer is cheap until the model exists, and sceneDidBecomeActive below stays as
		// an idempotent fallback.
		PLRootListInstallInjector();
		PLRootListNote(@"root list injector installed");
#if DEBUG
		// SwiftUI registers its hosting controller specialisations when it first builds one, so
		// the dump is taken a few moments after launch rather than here, and again later in case
		// the first one ran before the class existed.
		for (NSNumber *delay in @[@3.0, @9.0]) {
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
			                             (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
			               dispatch_get_main_queue(), ^{
				PLDumpNavigationStackOverrides();
				PLDumpNavigationPrivates();
			});
		}
		for (NSNumber *delay in @[@1.5, @6.0]) {
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
			                             (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
			               dispatch_get_main_queue(), ^{
				PLDumpURLRouting();
				PLDumpViewStructure();
			});
		}
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
		               dispatch_get_main_queue(), ^{
			PLDumpSettingsURLSelectors();
		});
#endif
	}

	// The application delegate exists only after the app has started, and its Swift class is not
	// available to a compile-time %hook. It is looked up on the main queue a few moments later,
	// and again on every activation, so a delegate created late is still caught.
	if (objc_getClass("UIApplication")) {
		for (NSNumber *delay in @[@0.5, @2.0, @5.0]) {
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
			                             (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
			               dispatch_get_main_queue(), ^{
				PLInstallURLHooks();
			});
		}
		[NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
		                                                object:nil
		                                                 queue:nil
		                                            usingBlock:^(NSNotification *notification) {
			PLInstallURLHooks();
		}];
	}

	_Firmware_lt_60 = kCFCoreFoundationVersionNumber < 793.00;
	if(targetRootClass != Nil && [UIDevice instancesRespondToSelector:@selector(isWildcat)] && [[UIDevice currentDevice] isWildcat])
		%init(iPad, PrefsListController = targetRootClass);

	void *preferencesHandle = dlopen("/System/Library/PrivateFrameworks/Preferences.framework/Preferences", RTLD_LAZY | RTLD_NOLOAD);
	if(preferencesHandle) {
		pPSTableCellUseEtchedAppearanceKey = (NSString **)dlsym(preferencesHandle, "PSTableCellUseEtchedAppearanceKey");
		dlclose(preferencesHandle);
	}
}
