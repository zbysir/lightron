// Loaded into the engine's browser process on macOS (DYLD_INSERT_LIBRARIES, app_darwin.go): puts the app's menus
// into the browser's menu bar, gives the Dock icon the app's menu, and takes the Dock icon's clicks. The browser has
// no API for its menus and the Go side is another process, so this is the way in; it can load because the engine is
// a re-signed copy of the browser (no hardened runtime, no library validation; internal/macengine).
//
// The menu comes from the Go side (menu_darwin.go) as JSON lines over a unix socket ($LIGHTRON_MENU_SOCK); a click
// goes back as a line ("click <n>", "action <name>") and runs there. Items whose behaviour is the browser's (Edit's
// copy / paste…, zoom, full screen, developer tools) are copies of the browser's own items, so they keep working.
//
// Links of the app's schemes (Options.Protocols) come here too: the engine copy is their handler (internal/macengine),
// so LaunchServices sends them to this process as Apple events. Running, they go to the Go side ("url <link>");
// started by LaunchServices for one (the app isn't running), this library stops the browser from starting at all and
// starts the shell with the link instead (coldStart).
//
// Built universal (arm64 + x86_64) by `make menulib` into lightronmenu.dylib, which is checked in and embedded, so
// building an app needs no C compiler.
#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>
#include <spawn.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

static int sock = -1;
static NSMenu *ours;          // the menu bar we set
static NSMenu *chromes;       // Chrome's own, the source of the items we copy
static NSArray *spec;         // the last menu the Go side sent
static id target;
static NSMenu *dockMenu;      // the Dock icon's menu (spec role "dock"); nil = only the system's items
static volatile BOOL shellQuitting; // Quit goes to Chrome now, not to the Go side (ourShouldTerminate)
static FILE *dbgf; // $LIGHTRON_MENU_LOG, for debugging (LIGHTRON_DEBUG=1)
#define dbg(...)                                                                  \
  do {                                                                            \
    if (dbgf) {                                                                   \
      fprintf(dbgf, "%s\n", [[NSString stringWithFormat:__VA_ARGS__] UTF8String]); \
      fflush(dbgf);                                                               \
    }                                                                             \
  } while (0)

static void sendLine(NSString *line) {
  if (sock < 0) return;
  NSData *d = [[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
  (void)write(sock, d.bytes, d.length);
}

// ---- links of the app's schemes ----
extern char **environ;
static NSMutableArray<NSString *> *pendingURLs; // came before the Go side connected
static NSMutableArray<NSString *> *coldURLs;    // coldStart: what LaunchServices started us for
static NSArray<NSString *> *schemes;            // $LIGHTRON_SCHEMES: this copy is made their default handler

static void stopCold(void) {
  [NSApp stop:nil];
  // stop: takes effect after the next event: post one
  [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0
                                     timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0]
           atStart:YES];
}

@interface LightronURLHandler : NSObject
@end
@implementation LightronURLHandler
- (void)getURL:(NSAppleEventDescriptor *)event withReply:(NSAppleEventDescriptor *)reply {
  NSString *u = [[event paramDescriptorForKeyword:keyDirectObject] stringValue];
  u = [[u componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] componentsJoinedByString:@""];
  if (!u.length) return;
  dbg(@"url %@", u);
  if (coldURLs) {
    [coldURLs addObject:u];
    stopCold();
  } else if (sock >= 0) {
    sendLine([@"url " stringByAppendingString:u]);
  } else {
    [pendingURLs addObject:u];
  }
}
@end

static id urlHandler;
// takeURLs: links come to us, not to Chrome (which would open them as a tab, or hand them back to macOS).
static void takeURLs(void) {
  if (!urlHandler) urlHandler = [LightronURLHandler new];
  [[NSAppleEventManager sharedAppleEventManager] setEventHandler:urlHandler
                                                     andSelector:@selector(getURL:withReply:)
                                                   forEventClass:kInternetEventClass
                                                      andEventID:kAEGetURL];
}

static void sendPendingURLs(void) {
  for (NSString *u in pendingURLs) sendLine([@"url " stringByAppendingString:u]);
  [pendingURLs removeAllObjects];
}

// claimSchemes: this copy is the default handler of the app's schemes (the app's .app doesn't claim them; an older
// install of the app, another copy of the browser, may have).
static void claimSchemes(void) {
  NSString *bid = NSBundle.mainBundle.bundleIdentifier;
  if (!bid) return;
  for (NSString *s in schemes) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    OSStatus st = LSSetDefaultHandlerForURLScheme((__bridge CFStringRef)s, (__bridge CFStringRef)bid);
#pragma clang diagnostic pop
    dbg(@"default handler of %@: %d", s, (int)st);
  }
}

// coldStart: LaunchServices started the engine for a link (LIGHTRON_COLD in its LSEnvironment) while the app wasn't
// running. Before the browser starts (we are in a library initializer: its main hasn't run), take the link, start the
// shell with it as an argument (the shell starts the engine its own way), and leave. Without a link in 3 s (the
// engine opened by hand), the shell is started anyway.
static void coldStart(void) {
  coldURLs = [NSMutableArray new];
  [NSApplication sharedApplication];
  [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
  takeURLs();
  [NSTimer scheduledTimerWithTimeInterval:3 repeats:NO block:^(NSTimer *t) { stopCold(); }];
  [NSApp run];
  NSString *shell = nil;
  Dl_info info;
  if (dladdr((const void *)coldStart, &info) && info.dli_fname) {
    NSString *dir = [[NSString stringWithUTF8String:info.dli_fname] stringByDeletingLastPathComponent];
    shell = [[NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"shell"] encoding:NSUTF8StringEncoding error:nil]
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  }
  dbg(@"cold start: shell %@, links %@", shell, coldURLs);
  if (shell.length) {
    unsetenv("__CFBundleIdentifier"); // LaunchServices' note that we are the engine: not the shell's
    char **argv = calloc(coldURLs.count + 2, sizeof(char *));
    argv[0] = (char *)shell.fileSystemRepresentation;
    for (NSUInteger i = 0; i < coldURLs.count; i++) argv[i + 1] = (char *)coldURLs[i].UTF8String;
    pid_t pid;
    posix_spawn(&pid, argv[0], NULL, NULL, argv, environ);
  }
  _exit(0);
}

@interface LightronMenuTarget : NSObject
@end
@implementation LightronMenuTarget
- (void)run:(NSMenuItem *)item {
  NSString *v = item.representedObject;
  if ([v hasPrefix:@"lightron "]) v = [v substringFromIndex:9];
  sendLine(v);
}
@end

// findItem: Chrome's item with this key equivalent and modifiers, anywhere in its menus.
static NSMenuItem *findItem(NSMenu *menu, NSString *key, NSEventModifierFlags mods) {
  for (NSMenuItem *it in menu.itemArray) {
    if ([it.keyEquivalent isEqualToString:key] && (it.keyEquivalentModifierMask & 0xffff0000) == mods) return it;
    if (it.submenu) {
      NSMenuItem *x = findItem(it.submenu, key, mods);
      if (x) return x;
    }
  }
  return nil;
}

// findAction: Chrome's item with this action (copy:, toggleFullScreen:…), anywhere in its menus.
static NSMenuItem *findAction(NSMenu *menu, SEL action) {
  for (NSMenuItem *it in menu.itemArray) {
    if (it.action == action) return it;
    if (it.submenu) {
      NSMenuItem *x = findAction(it.submenu, action);
      if (x) return x;
    }
  }
  return nil;
}

static NSEventModifierFlags modsOf(NSArray *mods) {
  NSEventModifierFlags m = 0;
  for (NSString *s in mods) {
    if ([s isEqualToString:@"cmd"]) m |= NSEventModifierFlagCommand;
    else if ([s isEqualToString:@"shift"]) m |= NSEventModifierFlagShift;
    else if ([s isEqualToString:@"alt"]) m |= NSEventModifierFlagOption;
    else if ([s isEqualToString:@"ctrl"]) m |= NSEventModifierFlagControl;
  }
  return m;
}

static NSMenu *build(NSString *title, NSArray *items);

static NSMenuItem *buildItem(NSDictionary *d) {
  if ([d[@"separator"] boolValue]) return [NSMenuItem separatorItem];
  NSString *title = d[@"title"] ?: @"";
  NSString *chrome = d[@"chrome"];
  if (chrome) {
    // A copy of one of Chrome's items, found by what it does or by its key; keeps Chrome's action and tag.
    NSMenuItem *src = nil;
    if ([chrome hasSuffix:@":"]) src = findAction(chromes, NSSelectorFromString(chrome));
    else {
      src = findItem(chromes, d[@"key"] ?: @"", modsOf(d[@"mods"]));
      // Zoom in is ⌘+ or ⌘= depending on the Chrome version / keyboard
      if (!src && [d[@"key"] isEqualToString:@"="]) src = findItem(chromes, @"+", modsOf(d[@"mods"]));
      if (!src && [d[@"key"] isEqualToString:@"+"]) src = findItem(chromes, @"=", modsOf(d[@"mods"]));
    }
    if (!src) return nil;
    NSMenuItem *it = [src copy];
    if (title.length) it.title = title;
    return it;
  }
  NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:d[@"key"] ?: @""];
  it.keyEquivalentModifierMask = modsOf(d[@"mods"]);
  NSString *sel = d[@"sel"];
  if (sel) {
    it.action = NSSelectorFromString(sel); // standard Cocoa actions (copy:, hide:, terminate:…), first responder
  } else if (d[@"send"]) {
    it.action = @selector(run:);
    it.target = target;
    it.representedObject = [@"lightron " stringByAppendingString:d[@"send"]];
  }
  if (d[@"items"]) it.submenu = build(title, d[@"items"]);
  return it;
}

static NSMenu *build(NSString *title, NSArray *items) {
  NSMenu *m = [[NSMenu alloc] initWithTitle:title];
  if (![items isKindOfClass:[NSArray class]]) return m; // JSON null arrives as NSNull
  for (NSDictionary *d in items) {
    NSMenuItem *it = buildItem(d);
    if (it) [m addItem:it];
  }
  return m;
}

// apply edits Chrome's own menu bar instead of replacing it: Chrome looks its items up while it runs (by tag, on window
// activation) and CHECK-crashes when they're gone, which is what setting a menu bar of our own did. So Chrome's
// menus stay, hidden, except Edit and Window (their behaviour is Chrome's and it is the right one); ours go in between.
// Our items are marked (representedObject "lightron…") so a new spec replaces them.
static BOOL isOurs(NSMenuItem *it) {
  return [it.representedObject isKindOfClass:[NSString class]] && [it.representedObject hasPrefix:@"lightron"];
}

static void apply(void) {
  if (!spec || !NSApp) return;
  NSMenu *bar = NSApp.mainMenu;
  dbg(@"apply: bar has %ld items, spec %ld", (long)bar.numberOfItems, (long)spec.count);
  if (!bar || bar.numberOfItems < 2) return;
  if (bar != ours) ours = bar; // a new menu bar from Chrome: start over on it
  chromes = bar;

  // Ours from before: out.
  for (NSMenuItem *it in [bar.itemArray copy])
    if (isOurs(it)) [bar removeItem:it];
  NSMenu *appMenu = [bar itemAtIndex:0].submenu;
  for (NSMenuItem *it in [appMenu.itemArray copy])
    if (isOurs(it)) [appMenu removeItem:it];

  // Chrome's Edit and Window menus, found by what they hold (their titles are localized).
  NSMenuItem *edit = nil, *window = nil;
  for (NSMenuItem *it in bar.itemArray) {
    if (it.submenu && it.submenu == NSApp.windowsMenu) window = it;
    else if (it.submenu && findAction(it.submenu, @selector(copy:))) edit = it;
  }
  // Everything else of Chrome's (File, View, History, Bookmarks, People, Tab, Help, the app menu's items): hidden.
  for (NSMenuItem *it in bar.itemArray)
    if (it != [bar itemAtIndex:0]) it.hidden = (it != edit && it != window);
  for (NSMenuItem *it in appMenu.itemArray) it.hidden = YES;
  // Chrome's Window menu keeps the window items (minimize, zoom, bring to front, the window list AppKit adds) and loses
  // the browser's (downloads, extensions, task manager, show as tab, name window).
  for (NSMenuItem *it in window.submenu.itemArray) {
    SEL a = it.action;
    it.hidden = !(it.isSeparatorItem || a == @selector(performMiniaturize:) || a == @selector(performZoom:) ||
                  a == @selector(arrangeInFront:) || a == @selector(makeKeyAndOrderFront:));
  }

  // The app menu's items come first in the spec; then the bar, in order, "edit" / "window" meaning Chrome's own.
  NSInteger at = 1;
  NSInteger appAt = 0;
  for (NSDictionary *d in spec) {
    NSString *role = d[@"role"];
    if ([role isEqualToString:@"dock"]) {
      dockMenu = [d[@"none"] boolValue] ? nil : build(@"", d[@"items"] ?: @[]);
      continue;
    }
    if ([role isEqualToString:@"app"]) {
      for (NSDictionary *x in d[@"items"] ?: @[]) {
        NSMenuItem *it = buildItem(x);
        if (!it) continue;
        if (!isOurs(it)) it.representedObject = @"lightron"; // a sel / Chrome item: just the mark
        [appMenu insertItem:it atIndex:appAt++];
      }
      continue;
    }
    NSMenuItem *top = nil;
    if ([role isEqualToString:@"edit"]) top = edit;
    else if ([role isEqualToString:@"window"]) top = window;
    if (top) {
      // Chrome's own, moved to its place among ours (the same object: Chrome's references to it stay good).
      [bar removeItem:top];
      if (d[@"title"]) top.title = d[@"title"];
      if (top.submenu && d[@"title"]) top.submenu.title = d[@"title"];
    } else {
      top = [[NSMenuItem alloc] initWithTitle:d[@"title"] ?: @"" action:nil keyEquivalent:@""];
      top.submenu = build(d[@"title"] ?: @"", d[@"items"] ?: @[]);
      top.representedObject = @"lightron";
    }
    [bar insertItem:top atIndex:at++];
  }
  // Hiding items left separators next to each other (or at the ends): hide the extra ones.
  for (NSMenuItem *top in bar.itemArray) {
    BOOL prevSep = YES; // a separator first in the menu is extra too
    NSMenuItem *lastVisible = nil;
    for (NSMenuItem *it in top.submenu.itemArray) {
      if (it.isSeparatorItem) {
        it.hidden = prevSep;
        prevSep = YES;
      } else if (!it.hidden) {
        prevSep = NO;
      }
      if (!it.hidden) lastVisible = it;
    }
    if (lastVisible.isSeparatorItem) lastVisible.hidden = YES;
  }
  if (dbgf) {
    NSMenu *dm = [NSApp.delegate applicationDockMenu:NSApp];
    dbg(@"dock menu: %@", [[dm.itemArray valueForKeyPath:@"title"] componentsJoinedByString:@" / "]);
    NSMutableArray *vis = [NSMutableArray array];
    for (NSMenuItem *it in bar.itemArray)
      if (!it.hidden) [vis addObject:[NSString stringWithFormat:@"%@[%@]", it.title, [[it.submenu.itemArray filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"hidden == NO"]] valueForKeyPath:@"title"]]];
    dbg(@"visible: %@", [vis componentsJoinedByString:@" | "]);
  }
}

// ---- views: a browser window shown inside an app window (views_darwin.go) ----
//
// The Go side opens the view's window with the engine's command line, finds it by the bounds the DevTools protocol
// reports for it (`adopt`), and from then on places it over a rect of an app window (`place`): a borderless child
// window of that window, so it moves, minimizes and stacks with it (AppKit does that for child windows). The size is
// set by the Go side through Browser.setWindowBounds with the bounds `place` answers: -[NSWindow setFrame:] here was
// undone by Chrome for the width (measured). Lines in: {"view":"adopt"|"place"|"hide"|"forget", "req":n, …};
// out: "view <req> <json>".
static NSMutableDictionary<NSString *, NSWindow *> *viewWins; // view id → its window
static NSMutableDictionary<NSString *, NSWindow *> *hostWins; // app window id → its window
static NSMutableDictionary<NSString *, NSDictionary *> *viewMasks; // view id → its last mask command (holes, dpr)

static CGFloat primaryHeight(void) { return NSScreen.screens.count ? NSScreen.screens[0].frame.size.height : 0; }

// cocoaFrame: the DevTools protocol's window bounds (points, top-left of the primary screen) as an NSWindow frame.
static NSRect cocoaFrame(NSArray *b) {
  CGFloat l = [b[0] doubleValue], t = [b[1] doubleValue], w = [b[2] doubleValue], h = [b[3] doubleValue];
  return NSMakeRect(l, primaryHeight() - t - h, w, h);
}

static BOOL near(NSRect a, NSRect b) {
  return fabs(a.origin.x - b.origin.x) < 3 && fabs(a.origin.y - b.origin.y) < 3 && fabs(a.size.width - b.size.width) < 3 &&
         fabs(a.size.height - b.size.height) < 3;
}

static BOOL isView(NSWindow *w) {
  for (NSWindow *v in viewWins.allValues)
    if (v == w) return YES;
  return NO;
}

// byFrame: the newest window at frame (bounds) that isn't a view; newest, since a new window is the one looked for.
// count: how many there were.
static NSWindow *byFrameCount(NSArray *bounds, BOOL views, int *count) {
  NSRect f = cocoaFrame(bounds);
  NSWindow *best = nil;
  int n = 0;
  for (NSWindow *w in NSApp.windows) {
    if (!views && isView(w)) continue;
    if (w.frame.size.width < 50 || !near(w.frame, f)) continue;
    n++;
    if (!best || w.windowNumber > best.windowNumber) best = w;
  }
  if (count) *count = n;
  return best;
}
static NSWindow *byFrame(NSArray *bounds, BOOL views) { return byFrameCount(bounds, views, NULL); }

// veil: a view off screen as far as the person can tell (transparent, clicks go through) but still on screen for the
// browser, which then keeps painting it and running its timers: a page shown elsewhere (a screencast to a phone) or
// driven by an agent while the app's window is behind others, minimized, or showing something else. orderOut: made
// the browser count it hidden and stop painting, and the phone saw a page that never changed.
static void veil(NSWindow *w) {
  w.alphaValue = 0;
  w.ignoresMouseEvents = YES;
  if (!w.isVisible) [w orderBack:nil];
}

// cut: the view's window shows through nothing in the holes (rects in CSS px from the view's top-left, the app page's
// devicePixelRatio for its zoom), so the app's own menus / dialogs under them show, live page all around. The window
// becomes non-opaque with a clear background and its content view's layer gets an even-odd mask. The clicks there are
// sent through by passThrough below: the transparent pixels alone don't do it.
static void cut(NSWindow *v, NSDictionary *c) {
  NSArray *holes = c[@"holes"];
  NSView *cv = v.contentView;
  cv.wantsLayer = YES;
  if (holes.count == 0) {
    cv.layer.mask = nil;
    return;
  }
  v.opaque = NO;
  v.backgroundColor = NSColor.clearColor;
  CGFloat zoom = [c[@"dpr"] doubleValue] / (v.backingScaleFactor ?: 1);
  if (zoom <= 0) zoom = 1;
  CGRect b = cv.layer.bounds;
  CGMutablePathRef p = CGPathCreateMutable();
  CGPathAddRect(p, NULL, b);
  for (NSArray *h in holes) {
    if (h.count < 4) continue;
    CGFloat x = [h[0] doubleValue] * zoom, y = [h[1] doubleValue] * zoom, w = [h[2] doubleValue] * zoom, hh = [h[3] doubleValue] * zoom;
    // a 5th number: the corner radius (CSS px), so a rounded menu leaves no page-less corners
    CGFloat r = h.count > 4 ? MIN([h[4] doubleValue] * zoom, MIN(w, hh) / 2) : 0;
    if (!cv.layer.geometryFlipped && !cv.isFlipped) y = b.size.height - y - hh;
    if (r > 0) CGPathAddRoundedRect(p, NULL, CGRectMake(x, y, w, hh), r, r);
    else CGPathAddRect(p, NULL, CGRectMake(x, y, w, hh));
  }
  CAShapeLayer *m = [CAShapeLayer layer];
  m.frame = b;
  m.path = p;
  m.fillRule = kCAFillRuleEvenOdd;
  CGPathRelease(p);
  cv.layer.mask = m;
}

// ---- clicks in the holes ----
// A transparent pixel doesn't send the click through: the window server hit-tests Chrome's window by its frame, not
// by the layer mask (seen: the app's menu showed in the hole but its items took no clicks). So the decision is ours,
// per pointer position: inside a hole the view's window ignores the mouse (the click lands on the app's window
// below), outside it takes it again. Checked on every mouse event of this process (both windows are ours), when a
// mask changes (a menu opens under a pointer that doesn't move) and every 50 ms while holes exist (the pointer
// coming from another app sends us nothing). A press that still reached the view inside a hole is handed to the
// window below.
static id mouseMonitor;
static NSTimer *holeTimer;

// holeAt: a view whose hole has the screen point p (veiled views have none: they ignore the mouse anyway).
static BOOL inHole(NSString *vid, NSWindow *v, NSPoint p) {
  NSDictionary *c = viewMasks[vid];
  NSArray *holes = c[@"holes"];
  if (!holes.count || v.alphaValue == 0 || !v.isVisible) return NO;
  CGFloat zoom = [c[@"dpr"] doubleValue] / (v.backingScaleFactor ?: 1);
  if (zoom <= 0) zoom = 1;
  NSRect cr = [v contentRectForFrameRect:v.frame];
  for (NSArray *h in holes) {
    if (h.count < 4) continue;
    CGFloat x = [h[0] doubleValue] * zoom, y = [h[1] doubleValue] * zoom, w = [h[2] doubleValue] * zoom, hh = [h[3] doubleValue] * zoom;
    CGFloat r = h.count > 4 ? MIN([h[4] doubleValue] * zoom, MIN(w, hh) / 2) : 0;
    NSRect hr = NSMakeRect(cr.origin.x + x, cr.origin.y + cr.size.height - y - hh, w, hh);
    if ([[NSBezierPath bezierPathWithRoundedRect:hr xRadius:r yRadius:r] containsPoint:p]) return YES;
  }
  return NO;
}

static void passThrough(void) {
  NSPoint p = [NSEvent mouseLocation];
  BOOL any = NO;
  for (NSString *vid in viewMasks.allKeys) {
    NSWindow *v = viewWins[vid];
    if (!v || v.alphaValue == 0) continue; // veiled: ignores the mouse already
    if ([viewMasks[vid][@"holes"] count]) any = YES;
    BOOL hole = inHole(vid, v, p);
    if (v.ignoresMouseEvents != hole) v.ignoresMouseEvents = hole;
  }
  if (any && !holeTimer) {
    holeTimer = [NSTimer scheduledTimerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *t) { passThrough(); }];
  } else if (!any && holeTimer) {
    [holeTimer invalidate];
    holeTimer = nil;
  }
}

// unhook: an app window is about to be minimized. AppKit takes its child windows off screen with it, and the browser
// then counts a view's page hidden: no more frames for a phone watching it (measured: "hidden", the screencast
// stopping). Its views come off it first, veiled, still on screen for the browser; the app's page places them again
// when the window is back.
static void watchMinimize(void) {
  static BOOL watching;
  if (watching) return;
  watching = YES;
  [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowWillMiniaturizeNotification object:nil queue:nil
                                                usingBlock:^(NSNotification *n) {
                                                  NSWindow *h = n.object;
                                                  for (NSWindow *v in viewWins.allValues) {
                                                    if (v.parentWindow != h) continue;
                                                    [h removeChildWindow:v];
                                                    veil(v);
                                                  }
                                                }];
}

// takeKeyBack: a press on the app's window while one of its views is the key window. The view shares the app
// window's key state (shareKey), so AppKit counts the click as inside the key window group and doesn't make the app's
// window key: the keys stayed with the page and the app's own inputs took no focus (seen: no text box of the app
// could be clicked into after using the page). Made key here before the press goes on.
static BOOL keyGoingBack; // giveKey: the views stop sharing the key state for a moment (shareKey)

// giveKey: make an app window key while one of its views is. With the view sharing its key state, AppKit kept the keys
// on the view (measured: makeKeyWindow alone did nothing), so the sharing is off for that call.
static void giveKey(NSWindow *w) {
  keyGoingBack = YES;
  [w makeKeyWindow];
  keyGoingBack = NO;
}
// keysByClick: a view takes the keys only from a press in it. Any other way it became key went back to its app window:
// the app reactivated (another app's panel closing, Raycast's "Paste to Gerdr") gave the keys to the view, as AppKit
// does for a child that shares its parent's key state, and the paste landed in the page instead of the app's text box
// the person had clicked last.
static NSWindow *pressedIn;
static NSTimeInterval pressedAt;
static void keysByClick(void) {
  static BOOL watching;
  if (watching) return;
  watching = YES;
  [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowDidBecomeKeyNotification object:nil queue:nil
                                                usingBlock:^(NSNotification *n) {
                                                  NSWindow *v = n.object;
                                                  if (!isView(v) || !v.parentWindow.isVisible) return;
                                                  if (pressedIn == v && NSProcessInfo.processInfo.systemUptime - pressedAt < 2) return;
                                                  giveKey(v.parentWindow);
                                                }];
}

static void takeKeyBack(NSEvent *e) {
  NSEventType t = e.type;
  if (t != NSEventTypeLeftMouseDown && t != NSEventTypeRightMouseDown && t != NSEventTypeOtherMouseDown) return;
  pressedIn = e.window;
  pressedAt = NSProcessInfo.processInfo.systemUptime;
  NSWindow *w = e.window, *k = NSApp.keyWindow;
  if (!w || w == k || isView(w) || !isView(k)) return;
  giveKey(w);
}

static void watchMouse(void) {
  if (mouseMonitor) return;
  NSEventMask mask = NSEventMaskMouseMoved | NSEventMaskLeftMouseDragged | NSEventMaskRightMouseDragged | NSEventMaskMouseEntered |
                     NSEventMaskMouseExited | NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskLeftMouseUp |
                     NSEventMaskRightMouseUp | NSEventMaskScrollWheel;
  mouseMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:mask
                                                       handler:^NSEvent *(NSEvent *e) {
                                                         passThrough();
                                                         takeKeyBack(e);
                                                         NSWindow *w = e.window;
                                                         NSEventType t = e.type;
                                                         BOOL press = t == NSEventTypeLeftMouseDown || t == NSEventTypeLeftMouseUp || t == NSEventTypeRightMouseDown ||
                                                                      t == NSEventTypeRightMouseUp || t == NSEventTypeLeftMouseDragged;
                                                         if (!w || !press) return e;
                                                         for (NSString *vid in viewMasks.allKeys) {
                                                           if (viewWins[vid] != w || !w.parentWindow) continue;
                                                           NSPoint p = [w convertPointToScreen:e.locationInWindow];
                                                           if (!inHole(vid, w, p)) break;
                                                           // reached the view inside a hole: it's the window below's
                                                           NSWindow *h = w.parentWindow;
                                                           NSPoint hp = [h convertPointFromScreen:p];
                                                           NSEvent *moved = [NSEvent mouseEventWithType:e.type location:hp modifierFlags:e.modifierFlags
                                                                                              timestamp:e.timestamp windowNumber:h.windowNumber
                                                                                                context:nil eventNumber:e.eventNumber
                                                                                             clickCount:e.clickCount pressure:e.pressure];
                                                           // the keys too: a text box of the app's under the hole (a rename
                                                           // dialog) took no typing while the view kept them
                                                           if (t == NSEventTypeLeftMouseDown || t == NSEventTypeRightMouseDown) giveKey(h);
                                                           if (moved) [h sendEvent:moved];
                                                           return nil;
                                                         }
                                                         return e;
                                                       }];
}

// shareKey: a click in a view made its window the key window and the app's window looked inactive (title bar greyed,
// as if the app went to the back) while the person was working in it. A view's window instead shares its parent's key
// state: AppKit's own notion for child windows (the private _sharesParentKeyState, as popovers use), so the parent
// keeps its key and active look while the view takes the keys (TestE2EView "key state"; without it both were off).
// Swapped in on the window's class, answering YES for views only: giving the one window a subclass of its own (as KVO
// does) crashed Chrome at once. Chrome still makes the view's window main whatever canBecomeMainWindow says (measured),
// which doesn't change the look.
static BOOL isView(NSWindow *w);
static IMP origShares;
static BOOL ourShares(id self, SEL _cmd) {
  if (isView(self) && !keyGoingBack) return YES;
  return origShares ? ((BOOL(*)(id, SEL))origShares)(self, _cmd) : NO;
}
// A view's window can't be resized by hand: Chrome sets its window's style mask again after adopt made it borderless,
// putting Resizable back (measured: styleMask 8 after placing), and the person could drag the page's edges loose from
// its pane (seen: resize cursors on all four sides). Resizable is taken out of whatever Chrome sets on a view; the
// view's size comes from the app (place) through the protocol, which doesn't need it.
static IMP origSetStyleMask;
static void ourSetStyleMask(id self, SEL _cmd, NSWindowStyleMask m) {
  if (isView(self)) m &= ~NSWindowStyleMaskResizable;
  if (origSetStyleMask) ((void (*)(id, SEL, NSWindowStyleMask))origSetStyleMask)(self, _cmd, m);
}

static void shareKey(NSWindow *w) {
  static NSMutableSet *done;
  if (!done) done = [NSMutableSet set];
  Class c = object_getClass(w);
  NSString *name = NSStringFromClass(c);
  if ([done containsObject:name]) return;
  [done addObject:name];
  SEL sel = sel_registerName("_sharesParentKeyState");
  Method m = class_getInstanceMethod(c, sel);
  IMP prev = m ? method_getImplementation(m) : NULL;
  // added on this class (overriding the inherited one) or replaced in place; the previous one answers for other windows
  if (!class_addMethod(c, sel, (IMP)ourShares, "B@:")) prev = class_replaceMethod(c, sel, (IMP)ourShares, "B@:");
  if (!origShares) origShares = prev;
  SEL ss = @selector(setStyleMask:);
  Method sm = class_getInstanceMethod(c, ss);
  IMP sprev = sm ? method_getImplementation(sm) : NULL;
  const char *types = sm ? method_getTypeEncoding(sm) : "v@:Q";
  if (!class_addMethod(c, ss, (IMP)ourSetStyleMask, types)) sprev = class_replaceMethod(c, ss, (IMP)ourSetStyleMask, types);
  if (!origSetStyleMask) origSetStyleMask = sprev;
}

static NSDictionary *viewCommand(NSDictionary *c) {
  if (!viewWins) {
    viewWins = [NSMutableDictionary dictionary];
    hostWins = [NSMutableDictionary dictionary];
  }
  NSString *op = c[@"view"], *vid = c[@"id"];
  if ([op isEqual:@"adopt"]) {
    NSWindow *w = byFrame(c[@"frame"], NO);
    if (!w) return @{@"ok" : @NO, @"error" : @"no window at those bounds"};
    w.styleMask = NSWindowStyleMaskBorderless;
    w.hasShadow = NO;
    shareKey(w);
    veil(w);
    viewWins[vid] = w;
    return @{@"ok" : @YES, @"n" : @(w.windowNumber)};
  }
  NSWindow *v = viewWins[vid];
  if ([op isEqual:@"forget"]) {
    [viewMasks removeObjectForKey:vid];
    passThrough();
    [v.parentWindow removeChildWindow:v];
    [viewWins removeObjectForKey:vid];
    return @{@"ok" : @YES};
  }
  if (!v) return @{@"ok" : @NO, @"error" : @"no such view"};
  if (!viewMasks) viewMasks = [NSMutableDictionary dictionary];
  if ([op isEqual:@"probe"]) {
    // for tests (TestE2EView): put the pointer at a point of the view (CSS px from its top-left) and say whether the
    // view's window lets the mouse through there
    CGFloat zoom = [c[@"dpr"] doubleValue] / (v.backingScaleFactor ?: 1);
    NSRect cr = [v contentRectForFrameRect:v.frame];
    NSPoint p = NSMakePoint(cr.origin.x + [c[@"x"] doubleValue] * zoom, cr.origin.y + cr.size.height - [c[@"y"] doubleValue] * zoom);
    CGWarpMouseCursorPosition(CGPointMake(p.x, primaryHeight() - p.y));
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
      passThrough();
    });
    return @{@"ok" : @YES};
  }
  if ([op isEqual:@"through"]) return @{@"ok" : @(v.ignoresMouseEvents)};
  if ([op isEqual:@"clickhost"]) { // for tests: a press and release on the app's window at its content's (10, 10)
    NSWindow *h = v.parentWindow;
    if (!h) return @{@"ok" : @NO, @"error" : @"not placed"};
    NSRect cr = [h contentRectForFrameRect:h.frame];
    NSPoint p = [h convertPointFromScreen:NSMakePoint(cr.origin.x + 10, cr.origin.y + cr.size.height - 10)];
    for (NSNumber *type in @[ @(NSEventTypeLeftMouseDown), @(NSEventTypeLeftMouseUp) ]) {
      NSEvent *ev = [NSEvent mouseEventWithType:type.unsignedIntegerValue location:p modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime
                                   windowNumber:h.windowNumber context:nil eventNumber:0 clickCount:1 pressure:1];
      [NSApp postEvent:ev atStart:NO];
    }
    return @{@"ok" : @YES};
  }
  if ([op isEqual:@"forgethosts"]) { // for tests: look the app windows up again
    [hostWins removeAllObjects];
    return @{@"ok" : @YES};
  }
  if ([op isEqual:@"clickview"]) { // for tests: bring the view's app window to the front, then press inside the view
    NSWindow *h = v.parentWindow;
    if (!h) return @{@"ok" : @NO, @"error" : @"not placed"};
    giveKey(h);
    [h orderFront:nil];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
      NSPoint p = NSMakePoint(30, v.frame.size.height - 30);
      for (NSNumber *type in @[ @(NSEventTypeLeftMouseDown), @(NSEventTypeLeftMouseUp) ]) {
        NSEvent *ev = [NSEvent mouseEventWithType:type.unsignedIntegerValue location:p modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime
                                     windowNumber:v.windowNumber context:nil eventNumber:0 clickCount:1 pressure:1];
        [NSApp postEvent:ev atStart:NO];
      }
    });
    return @{@"ok" : @YES, @"host" : @(h.windowNumber)};
  }
  if ([op isEqual:@"order"]) { // for tests: the app's windows front to back
    NSMutableArray *o = [NSMutableArray array];
    for (NSWindow *w in NSApp.orderedWindows) {
      if (!w.isVisible || w.frame.size.width < 50) continue;
      [o addObject:[NSString stringWithFormat:@"%ld%@%@%@", (long)w.windowNumber, isView(w) ? @"v" : @"", w.isKeyWindow ? @"k" : @"", w.isMainWindow ? @"m" : @""]];
    }
    return @{@"ok" : @YES, @"order" : o, @"host" : @(v.parentWindow.windowNumber)};
  }
  if ([op isEqual:@"keystate"]) { // for tests: make the view key and say how its app window looks
    if ([c[@"make"] boolValue]) { // as a press in the view does
      [NSApp activateIgnoringOtherApps:YES];
      pressedIn = v;
      pressedAt = NSProcessInfo.processInfo.systemUptime;
      [v makeKeyAndOrderFront:nil];
    }
    if ([c[@"steal"] boolValue]) { // made key without a press (the app reactivated)
      if (v.parentWindow) giveKey(v.parentWindow);
      pressedIn = nil;
      [v makeKeyWindow];
    }
    NSWindow *h = v.parentWindow;
    BOOL (*f)(id, SEL) = (void *)objc_msgSend;
    SEL ka = sel_registerName("_hasKeyAppearance");
    return @{@"ok" : @YES, @"viewKey" : @(v.isKeyWindow), @"mask" : @(v.styleMask), @"hostKey" : @(v.parentWindow.isKeyWindow), @"viewMain" : @(v.isMainWindow), @"hostMain" : @(h.isMainWindow),
             @"hostKeyLook" : @(h && [h respondsToSelector:ka] ? f(h, ka) : NO),
             @"hostActiveLook" : @(h ? f(h, sel_registerName("_hasActiveAppearance")) : NO)};
  }
  if ([op isEqual:@"minihost"]) { // for tests: minimize / restore the window the view is on
    NSWindow *h = hostWins[c[@"host"]];
    if ([c[@"restore"] boolValue]) [h deminiaturize:nil];
    else [h miniaturize:nil];
    return @{@"ok" : @(h != nil)};
  }
  if ([op isEqual:@"mask"]) {
    viewMasks[vid] = c;
    cut(v, c);
    // something of the app's opened over the page (a dialog, a menu): it takes the keys, not the page under it
    if ([c[@"holes"] count] && v.isKeyWindow && v.parentWindow) giveKey(v.parentWindow);
    watchMouse();
    passThrough(); // a menu opening under a pointer that doesn't move
    return @{@"ok" : @YES, @"opaque" : @(v.opaque), @"layer" : NSStringFromClass(v.contentView.layer.class),
             @"masked" : @(v.contentView.layer.mask != nil)};
  }
  if ([op isEqual:@"hide"]) {
    // Off its parent first (the parent going to the front or minimizing takes its children with it), then veiled
    NSWindow *parent = v.parentWindow;
    BOOL wasKey = v.isKeyWindow;
    [parent removeChildWindow:v];
    veil(v);
    if (wasKey && parent.isVisible) giveKey(parent); // the keys go back to the app, not to an invisible page
    return @{@"ok" : @YES};
  }
  if ([op isEqual:@"place"]) {
    NSString *hid = c[@"host"];
    NSWindow *h = hostWins[hid];
    if (!h || !h.isVisible || ![NSApp.windows containsObject:h]) {
      // Found by its bounds. Two app windows at the same bounds (a new window opens where the last one is) made the
      // view the child of the wrong one: it looked right, and a click in it brought the other window to the front.
      // The Go side then gives this one a title of its own for a moment and asks again by it.
      NSString *title = c[@"hostTitle"];
      if (title.length) {
        h = nil;
        for (NSWindow *w in NSApp.windows)
          if (!isView(w) && [w.title isEqualToString:title]) h = w;
        if (!h) return @{@"ok" : @NO, @"error" : @"no app window with that title"};
      } else {
        int n = 0;
        h = byFrameCount(c[@"hostFrame"], NO, &n);
        if (!h) return @{@"ok" : @NO, @"error" : @"no app window at those bounds"};
        if (n > 1) return @{@"ok" : @NO, @"error" : @"ambiguous"};
      }
      hostWins[hid] = h;
    }
    NSArray *r = c[@"rect"];
    CGFloat zoom = [c[@"dpr"] doubleValue] / (h.backingScaleFactor ?: 1);
    if (zoom <= 0) zoom = 1;
    NSRect content = [h contentRectForFrameRect:h.frame];
    CGFloat x = content.origin.x + [r[0] doubleValue] * zoom, w = [r[2] doubleValue] * zoom, hh = [r[3] doubleValue] * zoom;
    CGFloat y = content.origin.y + content.size.height - ([r[1] doubleValue] * zoom) - hh;
    watchMinimize();
    watchMouse();
    keysByClick();
    if (v.parentWindow != h) {
      [v.parentWindow removeChildWindow:v];
      [h addChildWindow:v ordered:NSWindowAbove];
    }
    v.alphaValue = 1;
    v.ignoresMouseEvents = NO;
    if (v.styleMask & NSWindowStyleMaskResizable) v.styleMask &= ~NSWindowStyleMaskResizable; // set again some other way
    passThrough();
    if (viewMasks[vid]) {
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        cut(v, viewMasks[vid]); // the window's new size comes from the Go side right after this
      });
    }
    if (!h.isMiniaturized && h.isVisible) [v orderWindow:NSWindowAbove relativeTo:h.windowNumber];
    // back in the protocol's coordinates for Browser.setWindowBounds
    return @{@"ok" : @YES, @"bounds" : @[ @(round(x)), @(round(primaryHeight() - y - hh)), @(round(w)), @(round(hh)) ]};
  }
  return @{@"ok" : @NO, @"error" : @"unknown view command"};
}

static void readLoop(void) {
  NSMutableData *buf = [NSMutableData data];
  char chunk[65536];
  for (;;) {
    ssize_t n = read(sock, chunk, sizeof chunk);
    if (n <= 0) break;
    [buf appendBytes:chunk length:n];
    for (;;) {
      const char *b = buf.bytes;
      const char *nl = memchr(b, '\n', buf.length);
      if (!nl) break;
      NSData *line = [buf subdataWithRange:NSMakeRange(0, nl - b)];
      [buf replaceBytesInRange:NSMakeRange(0, nl - b + 1) withBytes:NULL length:0];
      id v = [NSJSONSerialization JSONObjectWithData:line options:0 error:nil];
      dbg(@"got a line of %lu bytes", (unsigned long)line.length);
      NSString *text = [[NSString alloc] initWithData:line encoding:NSUTF8StringEncoding];
      if ([text isEqualToString:@"quitting"]) { // the Go side is closing the browser: let Quit through (ourShouldTerminate)
        shellQuitting = YES;
        // Out of the Dock and ⌘Tab now: Chrome's shutdown (saving its state) can take seconds, and an icon still there
        // looks like the app didn't quit (a click on it would only ask for a window that isn't coming)
        dispatch_async(dispatch_get_main_queue(), ^{
          [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
        });
        continue;
      }
      if ([text isEqualToString:@"activate"]) {
        // The Go side bringing the app forward (a notification clicked, the app opened again). From inside: `open`
        // on the app sends it a reopen, and Chrome answers a reopen with a new-tab window.
        dispatch_async(dispatch_get_main_queue(), ^{
          if (@available(macOS 14.0, *)) [NSApp activate];
          else [NSApp activateIgnoringOtherApps:YES];
        });
        continue;
      }
      if ([v isKindOfClass:[NSDictionary class]] && v[@"view"]) {
        NSDictionary *cmd = v;
        dispatch_async(dispatch_get_main_queue(), ^{
          NSDictionary *out;
          @try {
            out = viewCommand(cmd);
          } @catch (NSException *e) {
            out = @{@"ok" : @NO, @"error" : e.reason ?: @"exception"};
          }
          NSData *j = [NSJSONSerialization dataWithJSONObject:out options:0 error:nil];
          sendLine([NSString stringWithFormat:@"view %@ %@", cmd[@"req"], [[NSString alloc] initWithData:j encoding:NSUTF8StringEncoding]]);
        });
        continue;
      }
      if ([v isKindOfClass:[NSArray class]]) {
        dispatch_async(dispatch_get_main_queue(), ^{
          spec = v;
          apply();
        });
      }
    }
  }
  close(sock);
  sock = -1;
  // The Go side is gone (quit, crashed, killed): nobody drives this browser any more, and an app in the Dock that
  // nothing answers for is worse than none. Quit with it.
  dbg(@"shell gone: quitting");
  dispatch_async(dispatch_get_main_queue(), ^{
    [NSApp terminate:nil];
  });
}

static void connectShell(NSString *path) {
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
    for (int i = 0; i < 100 && sock < 0; i++) {
      int fd = socket(AF_UNIX, SOCK_STREAM, 0);
      struct sockaddr_un a = {.sun_family = AF_UNIX};
      strlcpy(a.sun_path, path.fileSystemRepresentation, sizeof a.sun_path);
      if (connect(fd, (struct sockaddr *)&a, sizeof a) == 0) {
        dbg(@"connected");
        sock = fd;
        dispatch_async(dispatch_get_main_queue(), ^{
          sendPendingURLs();
        });
        break;
      }
      close(fd);
      usleep(200 * 1000);
    }
    if (sock >= 0) {
      readLoop();
      return;
    }
    // The Go side never answered (it died before we were up): nobody will drive or close this browser. Quit.
    dbg(@"no shell: quitting");
    dispatch_async(dispatch_get_main_queue(), ^{
      [NSApp terminate:nil];
    });
  });
}

// The Dock icon's menu comes from the app delegate's applicationDockMenu:, where Chrome answers New Window / New
// Incognito Window (and profiles). Ours answers instead; AppKit adds the window list, Options, Hide and Quit itself.
static NSMenu *ourDockMenu(id self, SEL _cmd, NSApplication *app) {
  return dockMenu;
}

// A click on the Dock icon is a "reopen": the delegate's applicationShouldHandleReopen:hasVisibleWindows:, where Chrome
// opens a new-tab window when it has no browser window (our --app windows don't count). The Go side closed that window
// and brought ours up, but it showed for a moment: a box flashing on every click. Ours tells the Go side instead (it
// brings a window up, or opens one) and has AppKit do nothing more. Whether a window is visible goes along: with one,
// AppKit's activation has already brought the app forward with its windows in their order, and the Go side leaves them.
static BOOL ourReopen(id self, SEL _cmd, NSApplication *app, BOOL visible) {
  sendLine(visible ? @"action reopen visible" : @"action reopen");
  return NO;
}

static void takeReopen(void) {
  Class c = [NSApp.delegate class];
  if (!c) return;
  SEL sel = @selector(applicationShouldHandleReopen:hasVisibleWindows:);
  Method m = class_getInstanceMethod(c, sel);
  if (m) method_setImplementation(m, (IMP)ourReopen);
  else class_addMethod(c, sel, (IMP)ourReopen, "c@:@c");
  dbg(@"reopen taken from %@", NSStringFromClass(c));
}

// Quit (⌘Q, the Dock menu's Quit, a quit Apple event) reaches the delegate's applicationShouldTerminate:. Chrome then
// closes its windows, but its process stays up (it was started for a debugging pipe, with no startup window), so the
// Go side saw only "no window left" — with KeepRunning, the app stayed in the Dock with nothing to show. Ours tells the
// Go side to quit instead (it closes the browser over CDP). The Go side says "quitting" when it closes the browser
// itself, and with no Go side at all Chrome's own answer goes through: Chrome's shutdown path may come back here.
static IMP chromeShouldTerminate;
static NSApplicationTerminateReply ourShouldTerminate(id self, SEL _cmd, NSApplication *app) {
  if (sock >= 0 && !shellQuitting) {
    shellQuitting = YES; // a second Quit before the Go side closes the browser goes to Chrome
    dbg(@"quit: asking the shell");
    sendLine(@"action quit");
    return NSTerminateCancel;
  }
  if (chromeShouldTerminate) return ((NSApplicationTerminateReply(*)(id, SEL, NSApplication *))chromeShouldTerminate)(self, _cmd, app);
  return NSTerminateNow;
}

static void takeTerminate(void) {
  Class c = [NSApp.delegate class];
  if (!c) return;
  SEL sel = @selector(applicationShouldTerminate:);
  Method m = class_getInstanceMethod(c, sel);
  if (m) chromeShouldTerminate = method_setImplementation(m, (IMP)ourShouldTerminate);
  else class_addMethod(c, sel, (IMP)ourShouldTerminate, "Q@:@");
  dbg(@"terminate taken from %@", NSStringFromClass(c));
}

static void takeDockMenu(void) {
  Class c = [NSApp.delegate class];
  if (!c) return;
  SEL sel = @selector(applicationDockMenu:);
  Method m = class_getInstanceMethod(c, sel);
  if (m) method_setImplementation(m, (IMP)ourDockMenu);
  else class_addMethod(c, sel, (IMP)ourDockMenu, "@@:@");
  dbg(@"dock menu taken from %@", NSStringFromClass(c));
}

__attribute__((constructor)) static void start(void) {
  const char *p = getenv("LIGHTRON_MENU_SOCK");
  BOOL cold = getenv("LIGHTRON_COLD") != NULL; // from the copy's LSEnvironment: started by LaunchServices
  const char *sch = getenv("LIGHTRON_SCHEMES");
  // Not for the processes Chrome starts: its helpers are Google-signed with library validation, and would be killed
  // for loading this ad hoc signed library.
  unsetenv("DYLD_INSERT_LIBRARIES");
  unsetenv("LIGHTRON_COLD");
  unsetenv("LIGHTRON_SCHEMES");
  if (getenv("LIGHTRON_MENU_LOG")) dbgf = fopen(getenv("LIGHTRON_MENU_LOG"), "a");
  unsetenv("LIGHTRON_MENU_LOG");
  if (!p) {
    if (cold) coldStart();
    return;
  }
  NSString *path = [NSString stringWithUTF8String:p];
  dbg(@"loaded");
  unsetenv("LIGHTRON_MENU_SOCK");
  pendingURLs = [NSMutableArray new];
  if (sch && *sch) schemes = [[NSString stringWithUTF8String:sch] componentsSeparatedByString:@","];
  target = [LightronMenuTarget new];
  [[NSNotificationCenter defaultCenter] addObserverForName:NSApplicationDidFinishLaunchingNotification object:nil queue:nil
                                                usingBlock:^(NSNotification *n) {
                                                  dbg(@"did finish launching");
                                                  takeDockMenu();
                                                  takeReopen();
                                                  takeTerminate();
                                                  if (schemes.count) {
                                                    takeURLs();
                                                    claimSchemes();
                                                    // Chrome may set its own handler later: take it back once more
                                                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                                                                   dispatch_get_main_queue(), ^{
                                                                     takeURLs();
                                                                   });
                                                  }
                                                  connectShell(path);
                                                  // Chrome may set its menu again later (a locale or profile change):
                                                  // put ours back.
                                                  [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) {
                                                    if (spec && NSApp.mainMenu != ours) apply();
                                                  }];
                                                }];
}
