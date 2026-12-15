#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <stdint.h>

static id gVirtualDisplay = nil;
static CGDirectDisplayID gTargetDisplayID = 0;

static CGDirectDisplayID activeTargetDisplay(void) {
    return (gTargetDisplayID != 0) ? gTargetDisplayID : CGMainDisplayID();
}

// Creates a native macOS virtual second display using CoreGraphics's CGVirtualDisplay API
// (loaded dynamically so no private SDK headers are required). Returns the active display index
// for GStreamer's `avfvideosrc capture-screen=true device-index=<idx>`, or -1 on fallback.
int macos_create_virtual_display(uint32_t width, uint32_t height, uint32_t fps) {
    Class descCls = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class dispCls = NSClassFromString(@"CGVirtualDisplay");
    Class settingsCls = NSClassFromString(@"CGVirtualDisplaySettings");
    Class modeCls = NSClassFromString(@"CGVirtualDisplayMode");
    if (!descCls || !dispCls || !settingsCls || !modeCls) {
        return -1;
    }

    uint32_t w = width > 0 ? width : 1920;
    uint32_t h = height > 0 ? height : 1080;
    double rate = (fps >= 15 && fps <= 120) ? (double)fps : 60.0;

    id desc = [[descCls alloc] init];
    [desc setValue:@"Smart Connect Phone" forKey:@"name"];
    [desc setValue:@(w) forKey:@"maxPixelsWide"];
    [desc setValue:@(h) forKey:@"maxPixelsHigh"];
    // Match physical aspect ratio to the phone's panel (~180mm wide foldable/tablet display).
    double mmW = 180.0;
    double mmH = (w > 0) ? (mmW * (double)h / (double)w) : 112.5;
    NSValue *sizeVal = [NSValue valueWithSize:NSMakeSize(mmW, mmH)];
    @try { [desc setValue:sizeVal forKey:@"sizeInMillimeters"]; } @catch (NSException *e) { (void)e; }
    @try { [desc setValue:@(0x1234) forKey:@"vendorID"]; } @catch (NSException *e) { (void)e; }
    @try { [desc setValue:@(0x5678) forKey:@"productID"]; } @catch (NSException *e) { (void)e; }
    @try { [desc setValue:@(0x0001) forKey:@"serialNum"]; } @catch (NSException *e) { (void)e; }
    @try { [desc setValue:dispatch_get_main_queue() forKey:@"queue"]; } @catch (NSException *e) { (void)e; }

    SEL initDescSel = NSSelectorFromString(@"initWithDescriptor:");
    if (![dispCls instancesRespondToSelector:initDescSel]) {
        return -1;
    }
    id disp = ((id (*)(id, SEL, id))objc_msgSend)([dispCls alloc], initDescSel, desc);
    if (!disp) {
        return -1;
    }

    SEL modeInitSel = NSSelectorFromString(@"initWithWidth:height:refreshRate:");
    NSMutableArray *modes = [NSMutableArray array];
    // List HiDPI 2x logical mode first (e.g. 1242x1116 @ 2x = 2484x2232 Retina), then full 1x native.
    if (w >= 1600 && h >= 900) {
        id hidpiMode = ((id (*)(id, SEL, NSUInteger, NSUInteger, double))objc_msgSend)(
            [modeCls alloc], modeInitSel, (NSUInteger)(w / 2), (NSUInteger)(h / 2), rate
        );
        if (hidpiMode) [modes addObject:hidpiMode];
    }
    id nativeMode = ((id (*)(id, SEL, NSUInteger, NSUInteger, double))objc_msgSend)(
        [modeCls alloc], modeInitSel, (NSUInteger)w, (NSUInteger)h, rate
    );
    if (nativeMode) [modes addObject:nativeMode];

    id settings = [[settingsCls alloc] init];
    [settings setValue:@(1) forKey:@"hiDPI"];
    [settings setValue:modes forKey:@"modes"];

    SEL applySel = NSSelectorFromString(@"applySettings:");
    BOOL ok = ((BOOL (*)(id, SEL, id))objc_msgSend)(disp, applySel, settings);
    if (!ok) {
        return -1;
    }

    gVirtualDisplay = disp;
    CGDirectDisplayID vdid = 0;
    @try {
        id didNum = [disp valueForKey:@"displayID"];
        if (didNum) vdid = [didNum unsignedIntValue];
    } @catch (NSException *e) { (void)e; }
    if (vdid == 0) {
        return -1;
    }
    gTargetDisplayID = vdid;

    for (int attempt = 0; attempt < 20; attempt++) {
        CGDirectDisplayID list[16];
        uint32_t count = 0;
        if (CGGetActiveDisplayList(16, list, &count) == kCGErrorSuccess) {
            for (uint32_t i = 0; i < count; i++) {
                if (list[i] == vdid) {
                    return (int)i;
                }
            }
        }
        usleep(50000);
    }
    return -1;
}

void macos_destroy_virtual_display(void) {
    gTargetDisplayID = 0;
    gVirtualDisplay = nil;
}

void macos_display_bounds(double *out_x, double *out_y, double *out_w, double *out_h) {
    CGRect b = CGDisplayBounds(activeTargetDisplay());
    if (out_x) *out_x = (double)b.origin.x;
    if (out_y) *out_y = (double)b.origin.y;
    if (out_w) *out_w = (double)b.size.width;
    if (out_h) *out_h = (double)b.size.height;
}

void macos_inject_mouse_abs(double x, double y, int kind, int button) {
    // kind: 0 = move, 1 = down, 2 = up, 3 = drag
    // button: 0 = left, 1 = right, 2 = center
    CGPoint pt = CGPointMake(x, y);
    CGEventType evType = kCGEventMouseMoved;
    CGMouseButton cgBtn = kCGMouseButtonLeft;
    if (button == 1) cgBtn = kCGMouseButtonRight;
    else if (button == 2) cgBtn = kCGMouseButtonCenter;

    if (kind == 1) {
        evType = (button == 1) ? kCGEventRightMouseDown : (button == 2 ? kCGEventOtherMouseDown : kCGEventLeftMouseDown);
    } else if (kind == 2) {
        evType = (button == 1) ? kCGEventRightMouseUp : (button == 2 ? kCGEventOtherMouseUp : kCGEventLeftMouseUp);
    } else if (kind == 3) {
        evType = (button == 1) ? kCGEventRightMouseDragged : (button == 2 ? kCGEventOtherMouseDragged : kCGEventLeftMouseDragged);
    }
    CGEventRef ev = CGEventCreateMouseEvent(NULL, evType, pt, cgBtn);
    if (ev) {
        CGEventPost(kCGHIDEventTap, ev);
        CFRelease(ev);
    }
}

void macos_inject_mouse_rel(double dx, double dy, int kind, int button) {
    CGEventRef cur = CGEventCreate(NULL);
    CGPoint pos = cur ? CGEventGetLocation(cur) : CGPointZero;
    if (cur) CFRelease(cur);
    CGRect b = CGDisplayBounds(activeTargetDisplay());
    double nx = pos.x + dx;
    double ny = pos.y + dy;
    if (nx < b.origin.x) nx = b.origin.x;
    if (ny < b.origin.y) ny = b.origin.y;
    if (nx > b.origin.x + b.size.width - 1.0) nx = b.origin.x + b.size.width - 1.0;
    if (ny > b.origin.y + b.size.height - 1.0) ny = b.origin.y + b.size.height - 1.0;
    macos_inject_mouse_abs(nx, ny, kind, button);
}

void macos_inject_scroll(double delta_y) {
    int32_t lines = (int32_t)(delta_y * 3.0);
    if (lines == 0) lines = (delta_y > 0) ? 1 : -1;
    CGEventRef ev = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitLine, 1, lines);
    if (ev) {
        CGEventPost(kCGHIDEventTap, ev);
        CFRelease(ev);
    }
}

void macos_inject_key(uint16_t mac_keycode, int down) {
    CGEventRef ev = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)mac_keycode, down != 0);
    if (ev) {
        CGEventPost(kCGHIDEventTap, ev);
        CFRelease(ev);
    }
}
