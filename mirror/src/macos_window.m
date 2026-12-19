#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <stdint.h>

typedef void (*macos_nav_cb)(uint32_t win_id, int action);

// Lock-free / non-blocking metrics & open-state cache so `macos-gst-threa` NEVER calls
// `dispatch_sync(dispatch_get_main_queue(), ...)` on hot paths (poll_dead, poll_resize,
// on_navigation), eliminating the 2-thread Cocoa <-> GStreamer deadlock.
#define MAX_CACHED_WINDOWS 32

typedef struct {
    uint32_t win_id;
    int open;
    uint32_t w;
    uint32_t h;
    double scale;
} SCWinCacheEntry;

static os_unfair_lock gCacheLock = OS_UNFAIR_LOCK_INIT;
static SCWinCacheEntry gWinCache[MAX_CACHED_WINDOWS];
static double gCachedMainScale = 2.0;

static void cache_update(uint32_t win_id, int open, uint32_t w, uint32_t h, double scale) {
    if (win_id == 0) return;
    os_unfair_lock_lock(&gCacheLock);
    int empty = -1;
    for (int i = 0; i < MAX_CACHED_WINDOWS; i++) {
        if (gWinCache[i].win_id == win_id) {
            gWinCache[i].open = open;
            if (w > 0) gWinCache[i].w = w;
            if (h > 0) gWinCache[i].h = h;
            if (scale > 0.0) gWinCache[i].scale = scale;
            os_unfair_lock_unlock(&gCacheLock);
            return;
        }
        if (empty < 0 && gWinCache[i].win_id == 0) {
            empty = i;
        }
    }
    if (empty >= 0) {
        gWinCache[empty].win_id = win_id;
        gWinCache[empty].open = open;
        gWinCache[empty].w = w;
        gWinCache[empty].h = h;
        gWinCache[empty].scale = scale > 0.0 ? scale : 2.0;
    }
    os_unfair_lock_unlock(&gCacheLock);
}

static void cache_mark_closed(uint32_t win_id) {
    if (win_id == 0) return;
    os_unfair_lock_lock(&gCacheLock);
    for (int i = 0; i < MAX_CACHED_WINDOWS; i++) {
        if (gWinCache[i].win_id == win_id) {
            gWinCache[i].open = 0;
            break;
        }
    }
    os_unfair_lock_unlock(&gCacheLock);
}

static void cache_remove(uint32_t win_id) {
    if (win_id == 0) return;
    os_unfair_lock_lock(&gCacheLock);
    for (int i = 0; i < MAX_CACHED_WINDOWS; i++) {
        if (gWinCache[i].win_id == win_id) {
            gWinCache[i].win_id = 0;
            gWinCache[i].open = 0;
            break;
        }
    }
    os_unfair_lock_unlock(&gCacheLock);
}

static void snapshot_window_to_cache(NSWindow *w) {
    if (!w) return;
    uint32_t num = (uint32_t)w.windowNumber;
    if (num == 0) return;
    NSSize sz = w.contentView ? w.contentView.bounds.size : NSZeroSize;
    uint32_t bw = (uint32_t)(sz.width > 0 ? sz.width : 0);
    uint32_t bh = (uint32_t)(sz.height > 0 ? sz.height : 0);
    double sc = w.backingScaleFactor > 0.0 ? (double)w.backingScaleFactor : 2.0;
    cache_update(num, 1, bw, bh, sc);
}

// Runs a block on the main thread with a short timeout so `macos-gst-threa` can NEVER deadlock
// against `com.apple.main-thread` if AppKit is currently blocked inside a GStreamer callback.
static BOOL run_on_main_timed(int64_t timeout_ms, void (^work)(void)) {
    if ([NSThread isMainThread]) {
        work();
        return YES;
    }
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{
        work();
        dispatch_semaphore_signal(sem);
    });
    return dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, timeout_ms * NSEC_PER_MSEC)) == 0;
}

@interface SCTitlebarTarget : NSObject
@property (nonatomic, assign) uint32_t winId;
@property (nonatomic, assign) macos_nav_cb callback;
@property (nonatomic, weak) NSWindow *window;
@property (nonatomic, weak) NSButton *pinButton;
@end

@implementation SCTitlebarTarget
- (void)onBack:(id)sender {
    (void)sender;
    if (self.callback) self.callback(self.winId, 1);
}
- (void)onHome:(id)sender {
    (void)sender;
    if (self.callback) self.callback(self.winId, 2);
}
- (void)onRecents:(id)sender {
    (void)sender;
    if (self.callback) self.callback(self.winId, 3);
}
- (void)onTogglePin:(id)sender {
    (void)sender;
    NSWindow *w = self.window;
    if (!w) return;
    BOOL pinned = (w.level == NSFloatingWindowLevel);
    w.level = pinned ? NSNormalWindowLevel : NSFloatingWindowLevel;
    if (@available(macOS 11.0, *)) {
        NSImage *img = [NSImage imageWithSystemSymbolName:(pinned ? @"pin" : @"pin.fill")
                                 accessibilityDescription:@"Always on Top"];
        self.pinButton.image = img;
    }
    self.pinButton.contentTintColor = pinned ? nil : [NSColor controlAccentColor];
}
@end

static NSMutableDictionary<NSNumber *, SCTitlebarTarget *> *gTitlebarTargets = nil;
static NSMutableDictionary<NSNumber *, NSArray *> *gWindowObservers = nil;

static NSButton *makeTitlebarButton(NSString *symbol, NSString *tooltip, id target, SEL action) {
    NSButton *btn = [NSButton buttonWithTitle:@"" target:target action:action];
    btn.bordered = NO;
    btn.bezelStyle = NSBezelStyleAccessoryBarAction;
    btn.toolTip = tooltip;
    btn.frame = NSMakeRect(0, 0, 24, 22);
    if (@available(macOS 11.0, *)) {
        NSImage *img = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:tooltip];
        NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:12 weight:NSFontWeightMedium];
        btn.image = [img imageWithSymbolConfiguration:cfg];
    }
    return btn;
}

static NSWindow *findWindowByNumber(uint32_t win_id) {
    for (NSWindow *w in [NSApp windows]) {
        if ((uint32_t)w.windowNumber == win_id) {
            return w;
        }
    }
    return nil;
}

static void removeObserversForWindow(uint32_t win_id) {
    NSArray *list = gWindowObservers[@(win_id)];
    if (list) {
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        for (id obs in list) {
            [nc removeObserver:obs];
        }
        [gWindowObservers removeObjectForKey:@(win_id)];
    }
}

void macos_set_app_icon(const char *path) {
    NSString *nsPath = (path && path[0] != '\0') ? [NSString stringWithUTF8String:path] : nil;
    void (^work)(void) = ^{
        if (!nsPath) {
            [NSApp setApplicationIconImage:nil];
            return;
        }
        NSImage *src = [[NSImage alloc] initWithContentsOfFile:nsPath];
        if (!src || src.size.width <= 0 || src.size.height <= 0) {
            [NSApp setApplicationIconImage:nil];
            return;
        }
        NSSize canvas = NSMakeSize(512, 512);
        NSRect iconRect = NSMakeRect(48, 48, 416, 416);
        NSImage *styled = [NSImage imageWithSize:canvas flipped:NO drawingHandler:^BOOL(NSRect dstRect) {
            (void)dstRect;
            [NSGraphicsContext saveGraphicsState];
            NSBezierPath *clip = [NSBezierPath bezierPathWithRoundedRect:iconRect xRadius:94 yRadius:94];
            [clip addClip];
            [src drawInRect:iconRect fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
            [NSGraphicsContext restoreGraphicsState];
            return YES;
        }];
        [NSApp setApplicationIconImage:styled];
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

void macos_set_dock_visible(int visible) {
    void (^work)(void) = ^{
        NSApplicationActivationPolicy policy = visible
            ? NSApplicationActivationPolicyRegular
            : NSApplicationActivationPolicyAccessory;
        if ([NSApp activationPolicy] != policy) {
            [NSApp setActivationPolicy:policy];
        }
        if (visible) {
            [NSApp activateIgnoringOtherApps:YES];
        }
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

// Suppresses the macOS NSBeep() ("plonk") alert sound on every keypress inside GstGLNSWindow:
// GstGLNSView handles keyDown: (forwarding it into GStreamer's GstNavigation pipeline for Android)
// and then bubbles the event up to GstGLNSWindow, whose default NSWindow/NSResponder handler beeps.
static void silence_window_key_beep_once(Class winClass) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if (!winClass) return;

        SEL keyDownSel = @selector(keyDown:);
        Method keyDownM = class_getInstanceMethod(winClass, keyDownSel);
        const char *keyDownTypes = keyDownM ? method_getTypeEncoding(keyDownM) : "v@:@";
        IMP swallowKeyDown = imp_implementationWithBlock(^(id selfObj, NSEvent *event) {
            (void)selfObj;
            (void)event;
            // Intentionally do nothing: GstGLNSView already delivered the key to GStreamer.
        });
        class_replaceMethod(winClass, keyDownSel, swallowKeyDown, keyDownTypes);

        SEL noRespSel = @selector(noResponderFor:);
        IMP origNoResp = class_getMethodImplementation(winClass, noRespSel);
        Method noRespM = class_getInstanceMethod(winClass, noRespSel);
        const char *noRespTypes = noRespM ? method_getTypeEncoding(noRespM) : "v@::";
        IMP silentNoResp = imp_implementationWithBlock(^(id selfObj, SEL eventSelector) {
            if (eventSelector == @selector(keyDown:)) {
                return;
            }
            if (origNoResp) {
                ((void (*)(id, SEL, SEL))origNoResp)(selfObj, noRespSel, eventSelector);
            }
        });
        class_replaceMethod(winClass, noRespSel, silentNoResp, noRespTypes);
    });
}

uint32_t macos_claim_window(const char *title, const uint32_t *claimed_ids, size_t claimed_count) {
    __block uint32_t found = 0;
    NSString *nsTitle = title ? [NSString stringWithUTF8String:title] : @"Smart Connect";
    // Copy claimed_ids into an Objective-C array so it's safe even if the timed wait returns early.
    NSMutableSet<NSNumber *> *claimedSet = [NSMutableSet setWithCapacity:claimed_count];
    for (size_t i = 0; i < claimed_count; i++) {
        [claimedSet addObject:@(claimed_ids[i])];
    }
    BOOL done = run_on_main_timed(200, ^{
        NSScreen *ms = [NSScreen mainScreen];
        if (ms && ms.backingScaleFactor > 0.0) {
            gCachedMainScale = (double)ms.backingScaleFactor;
        }
        for (NSWindow *w in [NSApp windows]) {
            if (!w.isVisible) continue;
            uint32_t num = (uint32_t)w.windowNumber;
            if ([claimedSet containsObject:@(num)]) continue;
            silence_window_key_beep_once(w.class);
            w.title = nsTitle;
            if ([NSApp activationPolicy] != NSApplicationActivationPolicyRegular) {
                [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
            }
            [NSApp activateIgnoringOtherApps:YES];
            [w makeKeyAndOrderFront:nil];
            snapshot_window_to_cache(w);
            found = num;
            break;
        }
    });
    return done ? found : 0;
}

void macos_set_window_title(uint32_t win_id, const char *title) {
    if (!title || win_id == 0) return;
    NSString *nsTitle = [NSString stringWithUTF8String:title];
    dispatch_async(dispatch_get_main_queue(), ^{
        NSWindow *w = findWindowByNumber(win_id);
        if (w) {
            w.title = nsTitle;
        }
    });
}

void macos_raise_window(uint32_t win_id) {
    if (win_id == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSWindow *w = findWindowByNumber(win_id);
        if (w) {
            if ([NSApp activationPolicy] != NSApplicationActivationPolicyRegular) {
                [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
            }
            [NSApp activateIgnoringOtherApps:YES];
            if (w.isMiniaturized) {
                [w deminiaturize:nil];
            }
            [w makeKeyAndOrderFront:nil];
            snapshot_window_to_cache(w);
        }
    });
}

void macos_close_window(uint32_t win_id) {
    if (win_id == 0) return;
    cache_remove(win_id);
    dispatch_async(dispatch_get_main_queue(), ^{
        [gTitlebarTargets removeObjectForKey:@(win_id)];
        removeObserversForWindow(win_id);
        NSWindow *w = findWindowByNumber(win_id);
        if (w && w.isVisible) {
            [w orderOut:nil];
        }
    });
}

void macos_window_watch_close(uint32_t win_id, macos_nav_cb cb) {
    if (win_id == 0 || !cb) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSWindow *w = findWindowByNumber(win_id);
        if (!w) {
            cache_mark_closed(win_id);
            cb(win_id, 99);
            return;
        }
        snapshot_window_to_cache(w);
        if (!gWindowObservers) {
            gWindowObservers = [NSMutableDictionary dictionary];
        }
        if (gWindowObservers[@(win_id)] != nil) return;
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        __weak NSWindow *weakWin = w;
        id closeObs = [nc addObserverForName:NSWindowWillCloseNotification
                                      object:w
                                       queue:[NSOperationQueue mainQueue]
                                  usingBlock:^(NSNotification *note) {
                                      (void)note;
                                      cache_mark_closed(win_id);
                                      removeObserversForWindow(win_id);
                                      [gTitlebarTargets removeObjectForKey:@(win_id)];
                                      cb(win_id, 99);
                                  }];
        id resizeObs = [nc addObserverForName:NSWindowDidResizeNotification
                                       object:w
                                        queue:[NSOperationQueue mainQueue]
                                   usingBlock:^(NSNotification *note) {
                                       (void)note;
                                       snapshot_window_to_cache(weakWin);
                                   }];
        id scaleObs = [nc addObserverForName:NSWindowDidChangeBackingPropertiesNotification
                                      object:w
                                       queue:[NSOperationQueue mainQueue]
                                  usingBlock:^(NSNotification *note) {
                                      (void)note;
                                      snapshot_window_to_cache(weakWin);
                                  }];
        gWindowObservers[@(win_id)] = @[closeObs, resizeObs, scaleObs];
    });
}

// Completely non-blocking (no dispatch_sync): reads directly from the cache updated by NSWindow notifications.
int macos_window_is_open(uint32_t win_id) {
    if (win_id == 0) return 0;
    int open = 1;
    os_unfair_lock_lock(&gCacheLock);
    for (int i = 0; i < MAX_CACHED_WINDOWS; i++) {
        if (gWinCache[i].win_id == win_id) {
            open = gWinCache[i].open;
            break;
        }
    }
    os_unfair_lock_unlock(&gCacheLock);
    return open;
}

int macos_install_titlebar_controls(uint32_t win_id, const char *autosave_key, macos_nav_cb cb) {
    if (win_id == 0) return 0;
    NSString *saveKey = (autosave_key && autosave_key[0] != '\0')
        ? [NSString stringWithUTF8String:autosave_key]
        : nil;
    __block int restoredSavedFrame = 0;
    run_on_main_timed(250, ^{
        NSWindow *w = findWindowByNumber(win_id);
        if (!w) return;
        if (!gTitlebarTargets) {
            gTitlebarTargets = [NSMutableDictionary dictionary];
        }
        if (gTitlebarTargets[@(win_id)] == nil) {
            SCTitlebarTarget *tgt = [[SCTitlebarTarget alloc] init];
            tgt.winId = win_id;
            tgt.callback = cb;
            tgt.window = w;

            NSButton *backBtn = makeTitlebarButton(@"chevron.backward", @"Android Back (Esc)", tgt, @selector(onBack:));
            NSButton *homeBtn = makeTitlebarButton(@"house", @"Android Home (⌃⌥H)", tgt, @selector(onHome:));
            NSButton *recentsBtn = makeTitlebarButton(@"square.on.square", @"Android Recents (⌃⌥R)", tgt, @selector(onRecents:));
            NSButton *pinBtn = makeTitlebarButton(@"pin", @"Keep Window Always on Top", tgt, @selector(onTogglePin:));
            tgt.pinButton = pinBtn;

            NSStackView *stack = [NSStackView stackViewWithViews:@[backBtn, homeBtn, recentsBtn, pinBtn]];
            stack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
            stack.spacing = 4.0;
            stack.edgeInsets = NSEdgeInsetsMake(0, 4, 0, 8);
            stack.frame = NSMakeRect(0, 0, 120, 24);

            NSTitlebarAccessoryViewController *acc = [[NSTitlebarAccessoryViewController alloc] init];
            acc.view = stack;
            acc.layoutAttribute = NSLayoutAttributeRight;
            [w addTitlebarAccessoryViewController:acc];
            gTitlebarTargets[@(win_id)] = tgt;
        }
        if (saveKey) {
            BOOL hadSaved = [[NSUserDefaults standardUserDefaults] objectForKey:[@"NSWindow Frame " stringByAppendingString:saveKey]] != nil;
            [w setFrameAutosaveName:saveKey];
            if (hadSaved) {
                restoredSavedFrame = 1;
            }
        }
        snapshot_window_to_cache(w);
    });
    return restoredSavedFrame;
}

void macos_enter_fullscreen(uint32_t win_id) {
    if (win_id == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSWindow *w = findWindowByNumber(win_id);
        if (!w) return;
        w.collectionBehavior |= NSWindowCollectionBehaviorFullScreenPrimary;
        if (!(w.styleMask & NSWindowStyleMaskFullScreen)) {
            [w toggleFullScreen:nil];
        }
    });
}

void macos_fit_retina_window(uint32_t win_id, uint32_t vid_w, uint32_t vid_h, double divisor) {
    if (win_id == 0 || vid_w == 0 || vid_h == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSWindow *w = findWindowByNumber(win_id);
        if (!w) return;
        CGFloat fallbackScale = w.backingScaleFactor > 0.0 ? w.backingScaleFactor : 2.0;
        CGFloat scale = divisor > 0.0 ? (CGFloat)divisor : fallbackScale;
        CGFloat targetW = (CGFloat)vid_w / scale;
        CGFloat targetH = (CGFloat)vid_h / scale;

        NSScreen *screen = w.screen ?: [NSScreen mainScreen];
        NSRect vis = screen ? screen.visibleFrame : NSMakeRect(0, 0, 1440, 900);
        CGFloat maxW = vis.size.width * 0.82;
        CGFloat maxH = vis.size.height * 0.82;
        if (targetW > maxW || targetH > maxH) {
            CGFloat k = MIN(maxW / targetW, maxH / targetH);
            targetW *= k;
            targetH *= k;
        }
        CGFloat minW = 380.0;
        if (targetW < minW && (CGFloat)vid_w >= minW) {
            CGFloat k = minW / targetW;
            if (targetH * k <= maxH) {
                targetW *= k;
                targetH *= k;
            }
        }
        [w setContentSize:NSMakeSize(round(targetW), round(targetH))];
        [w center];
        snapshot_window_to_cache(w);
    });
}

// Completely non-blocking (no dispatch_sync): reads directly from the cache updated by NSWindow notifications.
int macos_window_metrics(uint32_t win_id, uint32_t *out_w, uint32_t *out_h, double *out_scale) {
    if (win_id == 0) return 0;
    int ok = 0;
    uint32_t bw = 0;
    uint32_t bh = 0;
    double bscale = 2.0;
    os_unfair_lock_lock(&gCacheLock);
    for (int i = 0; i < MAX_CACHED_WINDOWS; i++) {
        if (gWinCache[i].win_id == win_id && gWinCache[i].w > 0 && gWinCache[i].h > 0) {
            bw = gWinCache[i].w;
            bh = gWinCache[i].h;
            bscale = gWinCache[i].scale;
            ok = 1;
            break;
        }
    }
    os_unfair_lock_unlock(&gCacheLock);
    if (ok) {
        if (out_w) *out_w = bw;
        if (out_h) *out_h = bh;
        if (out_scale) *out_scale = bscale;
    }
    return ok;
}

double macos_main_backing_scale(void) {
    if ([NSThread isMainThread]) {
        NSScreen *s = [NSScreen mainScreen];
        if (s && s.backingScaleFactor > 0.0) {
            gCachedMainScale = (double)s.backingScaleFactor;
        }
    }
    return gCachedMainScale;
}

// Thread-safe live macOS modifier bitmask (bit 0 = Shift, bit 1 = Ctrl, bit 2 = Alt/Option, bit 3 = CapsLock).
// Needed because Cocoa delivers modifier keys via flagsChanged: rather than keyDown:/keyUp:,
// so GstGLNSView never emits Shift_L/Control_L/Alt_L navigation events.
uint32_t macos_modifier_flags(void) {
    CGEventFlags f = CGEventSourceFlagsState(kCGEventSourceStateHIDSystemState);
    uint32_t mask = 0;
    if (f & kCGEventFlagMaskShift) mask |= 1u;
    if (f & kCGEventFlagMaskControl) mask |= 2u;
    if (f & kCGEventFlagMaskAlternate) mask |= 4u;
    if (f & kCGEventFlagMaskAlphaShift) mask |= 8u;
    return mask;
}
