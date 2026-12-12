#import <AppKit/AppKit.h>
#import <stdint.h>

typedef void (*macos_nav_cb)(uint32_t win_id, int action);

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
static NSMutableDictionary<NSNumber *, id> *gCloseObservers = nil;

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
        // Render into a 512x512 macOS-style rounded icon with standard Dock padding.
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

uint32_t macos_claim_window(const char *title, const uint32_t *claimed_ids, size_t claimed_count) {
    __block uint32_t found = 0;
    NSString *nsTitle = title ? [NSString stringWithUTF8String:title] : @"Smart Connect";
    void (^work)(void) = ^{
        for (NSWindow *w in [NSApp windows]) {
            if (!w.isVisible) continue;
            uint32_t num = (uint32_t)w.windowNumber;
            BOOL already = NO;
            for (size_t i = 0; i < claimed_count; i++) {
                if (claimed_ids[i] == num) { already = YES; break; }
            }
            if (already) continue;
            w.title = nsTitle;
            if ([NSApp activationPolicy] != NSApplicationActivationPolicyRegular) {
                [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
            }
            [NSApp activateIgnoringOtherApps:YES];
            [w makeKeyAndOrderFront:nil];
            found = num;
            break;
        }
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_sync(dispatch_get_main_queue(), work);
    }
    return found;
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
        }
    });
}

void macos_close_window(uint32_t win_id) {
    if (win_id == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [gTitlebarTargets removeObjectForKey:@(win_id)];
        id obs = gCloseObservers[@(win_id)];
        if (obs) {
            [[NSNotificationCenter defaultCenter] removeObserver:obs];
            [gCloseObservers removeObjectForKey:@(win_id)];
        }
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
            cb(win_id, 99);
            return;
        }
        if (!gCloseObservers) {
            gCloseObservers = [NSMutableDictionary dictionary];
        }
        if (gCloseObservers[@(win_id)] != nil) return;
        id obs = [[NSNotificationCenter defaultCenter]
            addObserverForName:NSWindowWillCloseNotification
                        object:w
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
                        (void)note;
                        id old = gCloseObservers[@(win_id)];
                        if (old) {
                            [[NSNotificationCenter defaultCenter] removeObserver:old];
                            [gCloseObservers removeObjectForKey:@(win_id)];
                        }
                        [gTitlebarTargets removeObjectForKey:@(win_id)];
                        cb(win_id, 99);
                    }];
        gCloseObservers[@(win_id)] = obs;
    });
}

int macos_window_is_open(uint32_t win_id) {
    if (win_id == 0) return 0;
    __block int open = 0;
    void (^work)(void) = ^{
        NSWindow *w = findWindowByNumber(win_id);
        open = (w != nil) ? 1 : 0;
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_sync(dispatch_get_main_queue(), work);
    }
    return open;
}

int macos_install_titlebar_controls(uint32_t win_id, const char *autosave_key, macos_nav_cb cb) {
    if (win_id == 0) return 0;
    NSString *saveKey = (autosave_key && autosave_key[0] != '\0')
        ? [NSString stringWithUTF8String:autosave_key]
        : nil;
    __block int restoredSavedFrame = 0;
    void (^work)(void) = ^{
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
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_sync(dispatch_get_main_queue(), work);
    }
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

        // Keep aspect ratio and clamp to comfortable desktop bounds.
        NSScreen *screen = w.screen ?: [NSScreen mainScreen];
        NSRect vis = screen ? screen.visibleFrame : NSMakeRect(0, 0, 1440, 900);
        CGFloat maxW = vis.size.width * 0.82;
        CGFloat maxH = vis.size.height * 0.82;
        if (targetW > maxW || targetH > maxH) {
            CGFloat k = MIN(maxW / targetW, maxH / targetH);
            targetW *= k;
            targetH *= k;
        }
        // Ensure a readable minimum width for narrow portrait phone apps.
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
    });
}

int macos_window_metrics(uint32_t win_id, uint32_t *out_w, uint32_t *out_h, double *out_scale) {
    if (win_id == 0) return 0;
    __block int ok = 0;
    __block uint32_t bw = 0;
    __block uint32_t bh = 0;
    __block double bscale = 1.0;
    void (^work)(void) = ^{
        NSWindow *w = findWindowByNumber(win_id);
        if (w && w.contentView) {
            NSSize sz = w.contentView.bounds.size;
            bw = (uint32_t)(sz.width > 0 ? sz.width : 0);
            bh = (uint32_t)(sz.height > 0 ? sz.height : 0);
            bscale = w.backingScaleFactor > 0.0 ? (double)w.backingScaleFactor : 1.0;
            ok = 1;
        }
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_sync(dispatch_get_main_queue(), work);
    }
    if (ok) {
        if (out_w) *out_w = bw;
        if (out_h) *out_h = bh;
        if (out_scale) *out_scale = bscale;
    }
    return ok;
}

double macos_main_backing_scale(void) {
    __block double scale = 2.0;
    void (^work)(void) = ^{
        NSScreen *s = [NSScreen mainScreen];
        if (s && s.backingScaleFactor > 0.0) {
            scale = (double)s.backingScaleFactor;
        }
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_sync(dispatch_get_main_queue(), work);
    }
    return scale;
}
