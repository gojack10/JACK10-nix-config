// rift-companion.m — native macOS helper for Rift window manager:
// 1. Auto-hides the macOS menu bar whenever the active Rift workspace has a
//    fullscreen window (`toggle_fullscreen`), and restores it immediately on
//    un-fullscreen or switching to a non-fullscreen workspace.
// 2. Tracks each window's Rift workspace and automatically unminimizes minimized
//    windows (e.g. Wine fullscreen games minimized on focus loss) when you
//    switch back to their workspace, plus provides an instant `unminimize`
//    rescue command (`Option+U`).
//
// Spawned by Rift (`run_on_start` and keymap `exec`) so it inherits Rift.app's
// TCC Accessibility approval without requiring a separate Privacy entry.

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreGraphics/CoreGraphics.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <signal.h>
#import <sys/event.h>
#import <sys/file.h>
#import <unistd.h>

extern AXError _AXUIElementGetWindow(AXUIElementRef element, CGWindowID *out) __attribute__((weak_import));

typedef int32_t (*SLSMainConnectionIDFn)(void);
typedef int32_t (*SLSGetMenuBarAutohideEnabledFn)(int32_t cid, uint8_t *enabled);
typedef int32_t (*SLSSetMenuBarAutohideEnabledFn)(int32_t cid, bool enabled);

static SLSMainConnectionIDFn gSLSMainConnectionID = NULL;
static SLSGetMenuBarAutohideEnabledFn gSLSGetMenuBarAutohideEnabled = NULL;
static SLSSetMenuBarAutohideEnabledFn gSLSSetMenuBarAutohideEnabled = NULL;

static FILE *gLogFile = NULL;
static BOOL gWeHidMenuBar = NO;
static BOOL gWeHidBorders = NO;
static BOOL gCompositingGuardShown = NO;
static NSPanel *gCompositingGuardPanel = nil;
static NSString *gBordersPath = nil;
static int gPidLockFd = -1;
static char gPidPath[256] = {0};
static pid_t gSubscribeChildPid = -1;

static void openLog(void) {
    NSString *logPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/rift-companion.log"];
    gLogFile = fopen(logPath.fileSystemRepresentation, "a");
    if (gLogFile) {
        setvbuf(gLogFile, NULL, _IOLBF, 0);
    }
}

static void logMsg(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void logMsg(NSString *fmt, ...) {
    if (!gLogFile) return;
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);

    time_t now = time(NULL);
    struct tm tmNow;
    localtime_r(&now, &tmNow);
    char ts[32];
    strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", &tmNow);
    fprintf(gLogFile, "[%s] [pid=%d] %s\n", ts, getpid(), msg.UTF8String);
}

static BOOL loadSkyLight(void) {
    void *handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW);
    if (!handle) {
        logMsg(@"failed to dlopen SkyLight: %s", dlerror());
        return NO;
    }
    gSLSMainConnectionID = (SLSMainConnectionIDFn)dlsym(handle, "SLSMainConnectionID");
    gSLSGetMenuBarAutohideEnabled = (SLSGetMenuBarAutohideEnabledFn)dlsym(handle, "SLSGetMenuBarAutohideEnabled");
    gSLSSetMenuBarAutohideEnabled = (SLSSetMenuBarAutohideEnabledFn)dlsym(handle, "SLSSetMenuBarAutohideEnabled");
    return gSLSMainConnectionID && gSLSGetMenuBarAutohideEnabled && gSLSSetMenuBarAutohideEnabled;
}

static BOOL getMenuBarHidden(void) {
    if (!gSLSMainConnectionID || !gSLSGetMenuBarAutohideEnabled) return NO;
    uint8_t hidden = 0;
    gSLSGetMenuBarAutohideEnabled(gSLSMainConnectionID(), &hidden);
    return hidden != 0;
}

static void setMenuBarHidden(BOOL hide) {
    if (!gSLSMainConnectionID || !gSLSSetMenuBarAutohideEnabled) return;
    CFPreferencesSetValue(
        CFSTR("_HIHideMenuBar"),
        hide ? kCFBooleanTrue : kCFBooleanFalse,
        kCFPreferencesAnyApplication,
        kCFPreferencesCurrentUser,
        kCFPreferencesAnyHost
    );
    CFPreferencesSynchronize(
        kCFPreferencesAnyApplication,
        kCFPreferencesCurrentUser,
        kCFPreferencesAnyHost
    );
    gSLSSetMenuBarAutohideEnabled(gSLSMainConnectionID(), hide ? true : false);
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDistributedCenter(),
        CFSTR("AppleInterfaceMenuBarHidingChangedNotification"),
        NULL,
        NULL,
        true
    );
}

static void activateApp(NSRunningApplication *app) {
    if (!app) return;
    if (app.isHidden) {
        [app unhide];
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [app activateWithOptions:(NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps)];
#pragma clang diagnostic pop
}

static void setBordersHidden(BOOL hide) {
    if (!gBordersPath || gBordersPath.length == 0) return;
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:gBordersPath];
    task.arguments = hide
        ? @[@"active_color=0x00000000", @"inactive_color=0x00000000"]
        : @[@"active_color=0xff6f6f6f", @"inactive_color=0xff3a3a3a"];
    task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    NSError *err = nil;
    if ([task launchAndReturnError:&err]) {
        [task waitUntilExit];
    } else {
        logMsg(@"failed to toggle borders (%s): %@", hide ? "hide" : "show", err);
    }
}

// Non-activating, click-through 2x2 corner panel placed above fullscreen
// floating windows (e.g. borderless Wine/MoltenVK games). Keeping one live
// composited layer above the window prevents macOS WindowServer from promoting
// the game's CAMetalLayer to Direct-to-Display scanout, which freezes video on
// external high-refresh displays while the game keeps running underneath.
@interface CompositingGuardPanel : NSPanel
@end
@implementation CompositingGuardPanel
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

static void setCompositingGuardVisible(BOOL show, double dispX, double dispY) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (show) {
            double primaryH = CGDisplayBounds(CGMainDisplayID()).size.height;
            NSRect rect = NSMakeRect(dispX, primaryH - dispY - 2.0, 2.0, 2.0);
            if (!gCompositingGuardPanel) {
                CompositingGuardPanel *panel = [[CompositingGuardPanel alloc]
                    initWithContentRect:rect
                              styleMask:(NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel)
                                backing:NSBackingStoreBuffered
                                  defer:NO];
                panel.opaque = NO;
                panel.hasShadow = NO;
                panel.ignoresMouseEvents = YES;
                panel.alphaValue = 1.0;
                panel.backgroundColor = [NSColor colorWithSRGBRed:0.0 green:0.0 blue:0.0 alpha:0.02];
                panel.level = NSScreenSaverWindowLevel;
                panel.collectionBehavior = (NSWindowCollectionBehaviorCanJoinAllSpaces |
                                            NSWindowCollectionBehaviorStationary |
                                            NSWindowCollectionBehaviorIgnoresCycle |
                                            NSWindowCollectionBehaviorFullScreenAuxiliary);
                panel.sharingType = NSWindowSharingNone;
                panel.releasedWhenClosed = NO;
                gCompositingGuardPanel = panel;
            } else {
                [gCompositingGuardPanel setFrame:rect display:NO];
            }
            [gCompositingGuardPanel orderFrontRegardless];
            if (!gCompositingGuardShown) {
                gCompositingGuardShown = YES;
                logMsg(@"enabled compositing guard at (%.0f, %.0f) to prevent Direct-to-Display freeze", dispX, dispY);
            }
        } else {
            if (gCompositingGuardPanel) {
                [gCompositingGuardPanel orderOut:nil];
            }
            if (gCompositingGuardShown) {
                gCompositingGuardShown = NO;
                logMsg(@"disabled compositing guard");
            }
        }
    });
}

static void shutdownCleanly(NSString *reason) {
    logMsg(@"shutting down (%@)", reason);
    if (gWeHidMenuBar) {
        logMsg(@"restoring menu bar on exit");
        setMenuBarHidden(NO);
        gWeHidMenuBar = NO;
    }
    if (gWeHidBorders) {
        logMsg(@"restoring borders on exit");
        setBordersHidden(NO);
        gWeHidBorders = NO;
    }
    if (gSubscribeChildPid > 0) {
        kill(gSubscribeChildPid, SIGTERM);
        gSubscribeChildPid = -1;
    }
    if (gPidLockFd >= 0) {
        close(gPidLockFd);
        gPidLockFd = -1;
    }
    if (gPidPath[0] != '\0') {
        unlink(gPidPath);
    }
    exit(0);
}

static BOOL isWineApp(NSRunningApplication *app) {
    NSString *name = app.localizedName.lowercaseString ?: @"";
    NSString *bundle = app.bundleIdentifier.lowercaseString ?: @"";
    NSString *execPath = app.executableURL.path.lowercaseString ?: @"";
    return [name containsString:@"wine"]
        || [bundle containsString:@"wine"]
        || [execPath containsString:@"wine"]
        || [name containsString:@"crossover"]
        || [bundle containsString:@"crossover"];
}

static CGWindowID axWindowServerId(AXUIElementRef win) {
    if (_AXUIElementGetWindow == NULL) return 0;
    CGWindowID wid = 0;
    if (_AXUIElementGetWindow(win, &wid) == kAXErrorSuccess) {
        return wid;
    }
    return 0;
}

static void snapFloatingWindowToOrigin(pid_t pid, CGWindowID targetWsid, double dispX, double dispY) {
    if (pid <= 0) return;
    AXUIElementRef axApp = AXUIElementCreateApplication(pid);
    if (!axApp) return;
    CFTypeRef windowsRef = NULL;
    if (AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute, &windowsRef) == kAXErrorSuccess
        && windowsRef && CFGetTypeID(windowsRef) == CFArrayGetTypeID()) {
        NSArray *axWindows = (__bridge NSArray *)windowsRef;
        for (id winObj in axWindows) {
            AXUIElementRef win = (__bridge AXUIElementRef)winObj;
            if (targetWsid != 0 && axWindowServerId(win) != targetWsid) continue;
            CGPoint pt = CGPointMake(dispX, dispY);
            AXValueRef posVal = AXValueCreate(kAXValueCGPointType, &pt);
            if (posVal) {
                AXUIElementSetAttributeValue(win, kAXPositionAttribute, posVal);
                CFRelease(posVal);
            }
            break;
        }
    }
    if (windowsRef) CFRelease(windowsRef);
    CFRelease(axApp);
}

// Collect all candidate PIDs that might own macOS windows (including Wine
// preloaders and accessory helper processes).
static NSSet<NSNumber *> *allWindowOwnerPids(void) {
    NSMutableSet<NSNumber *> *pids = [NSMutableSet set];
    for (NSRunningApplication *app in [NSWorkspace sharedWorkspace].runningApplications) {
        if (app.processIdentifier > 0 && app.activationPolicy != NSApplicationActivationPolicyProhibited) {
            [pids addObject:@(app.processIdentifier)];
        }
    }
    CFArrayRef cgList = CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID);
    if (cgList) {
        NSArray *windows = (__bridge NSArray *)cgList;
        for (NSDictionary *entry in windows) {
            NSNumber *layer = entry[(id)kCGWindowLayer];
            NSNumber *pidNum = entry[(id)kCGWindowOwnerPID];
            if (layer && layer.intValue == 0 && pidNum && pidNum.intValue > 0) {
                [pids addObject:pidNum];
            }
        }
        CFRelease(cgList);
    }
    return pids;
}

// Unminimize minimized AX windows for `pid`. If `allowedWsids` is non-nil, only
// windows whose CGWindowID is in `allowedWsids` (or has no CGWindowID) are restored.
static NSInteger unminimizeWindowsForPid(pid_t pid, NSSet<NSNumber *> *allowedWsids, BOOL unhideIfWine) {
    NSInteger restored = 0;
    AXUIElementRef axApp = AXUIElementCreateApplication(pid);
    if (!axApp) return 0;

    CFTypeRef windowsRef = NULL;
    AXError err = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute, &windowsRef);
    if (err == kAXErrorSuccess && windowsRef && CFGetTypeID(windowsRef) == CFArrayGetTypeID()) {
        NSArray *axWindows = (__bridge NSArray *)windowsRef;
        for (id winObj in axWindows) {
            AXUIElementRef win = (__bridge AXUIElementRef)winObj;
            if (allowedWsids != nil) {
                CGWindowID wid = axWindowServerId(win);
                if (wid != 0 && ![allowedWsids containsObject:@(wid)]) {
                    continue;
                }
            }
            CFTypeRef minRef = NULL;
            if (AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute, &minRef) == kAXErrorSuccess && minRef) {
                BOOL isMin = (CFGetTypeID(minRef) == CFBooleanGetTypeID()) && CFBooleanGetValue((CFBooleanRef)minRef);
                CFRelease(minRef);
                if (isMin) {
                    AXError setErr = AXUIElementSetAttributeValue(win, kAXMinimizedAttribute, kCFBooleanFalse);
                    if (setErr == kAXErrorSuccess) {
                        AXUIElementPerformAction(win, kAXRaiseAction);
                        restored++;
                    } else {
                        logMsg(@"failed to unminimize window for pid=%d err=%d", pid, (int)setErr);
                    }
                }
            }
        }
    }
    if (windowsRef) CFRelease(windowsRef);
    CFRelease(axApp);

    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    if (restored > 0 && app) {
        activateApp(app);
    } else if (restored == 0 && unhideIfWine && app && app.isHidden && isWineApp(app)) {
        activateApp(app);
        restored++;
    }
    return restored;
}

static NSInteger unminimizeAll(void) {
    if (!AXIsProcessTrusted()) {
        logMsg(@"unminimize: AXIsProcessTrusted() == NO");
    }
    NSInteger total = 0;
    NSSet<NSNumber *> *pids = allWindowOwnerPids();
    for (NSNumber *pidNum in pids) {
        pid_t pid = pidNum.intValue;
        if (pid == getpid()) continue;
        NSInteger n = unminimizeWindowsForPid(pid, nil, NO);
        if (n > 0) {
            NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
            logMsg(@"unminimized %ld window(s) for pid=%d (%@)", (long)n, pid, app.localizedName ?: @"?");
            total += n;
        }
    }
    if (total == 0) {
        // Fallback: if a Wine app was hidden (Cmd+H / app hide) rather than miniaturized.
        for (NSRunningApplication *app in [NSWorkspace sharedWorkspace].runningApplications) {
            if (app.isHidden && isWineApp(app)) {
                activateApp(app);
                logMsg(@"unhid Wine app pid=%d (%@)", app.processIdentifier, app.localizedName ?: @"?");
                total++;
            }
        }
    }
    return total;
}

static id runRiftQueryJSON(NSString *riftCliPath, NSArray<NSString *> *args) {
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:riftCliPath];
    task.arguments = args;
    NSPipe *outPipe = [NSPipe pipe];
    NSPipe *errPipe = [NSPipe pipe];
    task.standardOutput = outPipe;
    task.standardError = errPipe;

    NSError *launchErr = nil;
    if (![task launchAndReturnError:&launchErr]) {
        logMsg(@"failed to launch %@ %@: %@", riftCliPath, args, launchErr);
        return nil;
    }
    NSData *data = [outPipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    if (task.terminationStatus != 0 || data.length == 0) {
        return nil;
    }
    return [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
}

static BOOL containerTreeHasFullscreen(NSDictionary *node) {
    if (![node isKindOfClass:[NSDictionary class]]) return NO;
    NSNumber *isFs = node[@"is_fullscreen"];
    if ([isFs isKindOfClass:[NSNumber class]] && isFs.boolValue) {
        return YES;
    }
    NSArray *children = node[@"children"];
    if ([children isKindOfClass:[NSArray class]]) {
        for (id child in children) {
            if ([child isKindOfClass:[NSDictionary class]] && containerTreeHasFullscreen(child)) {
                return YES;
            }
        }
    }
    return NO;
}

typedef struct {
    BOOL isFullscreen;
    BOOL isFloatingFullscreen;
    BOOL needsSnap;
    pid_t snapPid;
    CGWindowID snapWsid;
    double dispX;
    double dispY;
    double snapX;
    double snapY;
} FullscreenEval;

static CGRect fullDisplayBoundsForRiftDisplay(NSDictionary *d) {
    NSNumber *sidNum = d[@"screen_id"];
    if ([sidNum isKindOfClass:[NSNumber class]] && sidNum.unsignedIntValue != 0) {
        CGRect b = CGDisplayBounds((CGDirectDisplayID)sidNum.unsignedIntValue);
        if (b.size.width > 0 && b.size.height > 0) {
            return b;
        }
    }
    NSDictionary *org = d[@"frame"][@"origin"];
    NSDictionary *sz = d[@"frame"][@"size"];
    return CGRectMake([org[@"x"] doubleValue], [org[@"y"] doubleValue],
                      [sz[@"width"] doubleValue], [sz[@"height"] doubleValue]);
}

static NSDictionary *pickDisplayForWindow(NSArray *displays, double cx, double cy) {
    if (![displays isKindOfClass:[NSArray class]] || displays.count == 0) return nil;
    for (NSDictionary *d in displays) {
        if (![d isKindOfClass:[NSDictionary class]]) continue;
        CGRect b = fullDisplayBoundsForRiftDisplay(d);
        if (CGRectContainsPoint(b, CGPointMake(cx, cy))) {
            return d;
        }
    }
    for (NSDictionary *d in displays) {
        if ([d isKindOfClass:[NSDictionary class]] && [d[@"is_active_context"] boolValue]) {
            return d;
        }
    }
    for (NSDictionary *d in displays) {
        if ([d isKindOfClass:[NSDictionary class]] && [d[@"is_active_space"] boolValue]) {
            return d;
        }
    }
    return displays[0];
}

static BOOL windowMatchesIdList(NSDictionary *win, NSArray *idList) {
    NSDictionary *wid = win[@"id"];
    if (![wid isKindOfClass:[NSDictionary class]]) return NO;
    NSNumber *pid = wid[@"pid"];
    NSNumber *idx = wid[@"idx"];
    if (![pid isKindOfClass:[NSNumber class]] || ![idx isKindOfClass:[NSNumber class]]) return NO;
    for (id item in idList) {
        if ([item isKindOfClass:[NSDictionary class]]) {
            if ([item[@"pid"] isEqual:pid] && [item[@"idx"] isEqual:idx]) {
                return YES;
            }
        }
    }
    return NO;
}

static FullscreenEval evaluateLayoutFullscreen(NSDictionary *layout, NSString *riftCliPath) {
    FullscreenEval eval = { NO, NO, NO, 0, 0, 0.0, 0.0, 0.0, 0.0 };
    if (![layout isKindOfClass:[NSDictionary class]]) return eval;
    if (containerTreeHasFullscreen(layout[@"container_tree"])) {
        eval.isFullscreen = YES;
        return eval;
    }
    NSArray *floating = layout[@"floating_windows"];
    if ([floating isKindOfClass:[NSArray class]] && floating.count > 0) {
        // Rift's layout snapshot lists floating window IDs without fullscreen flags;
        // check whether any floating window in THIS workspace fills its display.
        NSArray *displays = runRiftQueryJSON(riftCliPath, @[@"query", @"displays"]);
        NSArray *windows = runRiftQueryJSON(riftCliPath, @[@"query", @"windows"]);
        if ([displays isKindOfClass:[NSArray class]] && [windows isKindOfClass:[NSArray class]]) {
            for (NSDictionary *w in windows) {
                if (![w isKindOfClass:[NSDictionary class]]) continue;
                if (![w[@"is_floating"] boolValue]) continue;
                if (!windowMatchesIdList(w, floating)) continue;

                NSDictionary *org = w[@"frame"][@"origin"];
                NSDictionary *sz = w[@"frame"][@"size"];
                double wx = [org[@"x"] doubleValue];
                double wy = [org[@"y"] doubleValue];
                double ww = [sz[@"width"] doubleValue];
                double wh = [sz[@"height"] doubleValue];

                NSDictionary *disp = pickDisplayForWindow(displays, wx + ww * 0.5, wy + wh * 0.5);
                if (!disp) continue;
                CGRect fullBounds = fullDisplayBoundsForRiftDisplay(disp);
                double fullX = fullBounds.origin.x;
                double fullY = fullBounds.origin.y;
                double fullW = fullBounds.size.width;
                double fullH = fullBounds.size.height;
                double usableH = [disp[@"frame"][@"size"][@"height"] doubleValue];
                double minH = (usableH > 0.0 && usableH < fullH) ? usableH : fullH;

                if (fullW > 0 && fullH > 0 && ww >= fullW - 4.0 && wh >= minH - 4.0) {
                    eval.isFullscreen = YES;
                    eval.isFloatingFullscreen = YES;
                    eval.dispX = fullX;
                    eval.dispY = fullY;
                    // Snap to true full display origin (e.g. y=0, not menu-bar-cropped y=31)
                    // once the menu bar is hidden so borderless games sit pixel-flush.
                    if (fabs(wx - fullX) > 1.0 || fabs(wy - fullY) > 1.0) {
                        eval.needsSnap = YES;
                        eval.snapPid = [w[@"id"][@"pid"] intValue];
                        eval.snapWsid = (CGWindowID)[w[@"window_server_id"] unsignedIntValue];
                        eval.snapX = fullX;
                        eval.snapY = fullY;
                    }
                    return eval;
                }
            }
        }
    }
    return eval;
}

static BOOL runRiftCommand(NSString *riftCliPath, NSArray<NSString *> *args) {
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:riftCliPath];
    task.arguments = args;
    task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    NSError *err = nil;
    if (![task launchAndReturnError:&err]) {
        logMsg(@"failed to run %@ %@: %@", riftCliPath, args, err);
        return NO;
    }
    [task waitUntilExit];
    return task.terminationStatus == 0;
}

static BOOL isGameWindowDict(NSDictionary *win) {
    if (![win isKindOfClass:[NSDictionary class]]) return NO;
    NSDictionary *sz = win[@"frame"][@"size"];
    double ww = [sz[@"width"] doubleValue];
    double wh = [sz[@"height"] doubleValue];
    if (ww < 400.0 || wh < 300.0) return NO;

    NSString *appName = [win[@"app_name"] isKindOfClass:[NSString class]]
        ? [win[@"app_name"] lowercaseString] : @"";
    NSString *bundleId = [win[@"bundle_id"] isKindOfClass:[NSString class]]
        ? [win[@"bundle_id"] lowercaseString] : @"";
    if ([appName containsString:@"wine"] || [appName containsString:@"crossover"]
        || [bundleId containsString:@"wine"] || [bundleId containsString:@"crossover"]
        || [appName containsString:@"gzdoom"] || [bundleId containsString:@"gzdoom"]
        || [appName containsString:@"zomboid"] || [bundleId containsString:@"zomboid"]
        || [appName isEqualToString:@"csgo_osx64"] || [appName isEqualToString:@"cs2"]) {
        return YES;
    }
    pid_t pid = [win[@"id"][@"pid"] intValue];
    if (pid > 0) {
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        if (app && isWineApp(app)) return YES;
    }
    return NO;
}

// Pick the next n+1 available empty workspace on `displayUuid` (first empty
// workspace after the highest-indexed occupied workspace, falling back to the
// first empty workspace if the last workspace is occupied).
static NSInteger pickNextAvailableWorkspaceIndex(NSArray *workspaces, NSString *displayUuid, NSDictionary **outTargetWs) {
    NSInteger maxOccupied = -1;
    NSMutableArray<NSDictionary *> *displayWorkspaces = [NSMutableArray array];
    for (NSDictionary *ws in workspaces) {
        if (![ws isKindOfClass:[NSDictionary class]]) continue;
        if (displayUuid.length > 0 && [ws[@"display_uuid"] isKindOfClass:[NSString class]]
            && ![ws[@"display_uuid"] isEqualToString:displayUuid]) {
            continue;
        }
        [displayWorkspaces addObject:ws];
        NSInteger idx = [ws[@"index"] integerValue];
        NSInteger count = [ws[@"window_count"] integerValue];
        if (count > 0 && idx > maxOccupied) {
            maxOccupied = idx;
        }
    }
    [displayWorkspaces sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSInteger ia = [a[@"index"] integerValue];
        NSInteger ib = [b[@"index"] integerValue];
        if (ia < ib) return NSOrderedAscending;
        if (ia > ib) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    for (NSDictionary *ws in displayWorkspaces) {
        NSInteger idx = [ws[@"index"] integerValue];
        NSInteger count = [ws[@"window_count"] integerValue];
        if (count == 0 && idx > maxOccupied) {
            if (outTargetWs) *outTargetWs = ws;
            return idx;
        }
    }
    for (NSDictionary *ws in displayWorkspaces) {
        NSInteger idx = [ws[@"index"] integerValue];
        NSInteger count = [ws[@"window_count"] integerValue];
        if (count == 0) {
            if (outTargetWs) *outTargetWs = ws;
            return idx;
        }
    }
    return -1;
}

@interface CompanionDaemon : NSObject
@property (nonatomic, copy) NSString *riftCliPath;
@property (nonatomic, strong) dispatch_queue_t workQueue;
// Exact window tracking: CGWindowID -> @{ @"pid": NSNumber, @"ws": NSString }
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSDictionary *> *wsidRecords;
// Fallback for apps whose windows were never managed by Rift (e.g. Wine fullscreen).
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSString *> *unmanagedPidToWorkspace;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *managedPids;
// Game auto-routing state (route each new game window once to next n+1 empty workspace).
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *routedGameWsids;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *gamePidToWorkspaceIdx;
@property (nonatomic, assign) BOOL hasSeededGameWindows;
@property (nonatomic, copy) NSString *activeWorkspaceName;
@end

@implementation CompanionDaemon

- (instancetype)initWithRiftCliPath:(NSString *)path {
    self = [super init];
    if (self) {
        _riftCliPath = [path copy];
        _workQueue = dispatch_queue_create("com.jack.rift-companion.work", DISPATCH_QUEUE_SERIAL);
        _wsidRecords = [NSMutableDictionary dictionary];
        _unmanagedPidToWorkspace = [NSMutableDictionary dictionary];
        _managedPids = [NSMutableSet set];
        _routedGameWsids = [NSMutableDictionary dictionary];
        _gamePidToWorkspaceIdx = [NSMutableDictionary dictionary];
        _hasSeededGameWindows = NO;
    }
    return self;
}

- (void)applyMenuBarDesiredHidden:(BOOL)shouldHide {
    BOOL currentlyHidden = getMenuBarHidden();
    if (shouldHide) {
        if (!currentlyHidden) {
            setMenuBarHidden(YES);
            gWeHidMenuBar = YES;
            logMsg(@"hid menu bar (workspace=%@ fullscreen=YES)", self.activeWorkspaceName ?: @"?");
        }
        if (!gWeHidBorders) {
            setBordersHidden(YES);
            gWeHidBorders = YES;
            logMsg(@"hid borders (workspace=%@ fullscreen=YES)", self.activeWorkspaceName ?: @"?");
        }
    } else {
        if (gWeHidMenuBar && currentlyHidden) {
            setMenuBarHidden(NO);
            gWeHidMenuBar = NO;
            logMsg(@"restored menu bar (workspace=%@ fullscreen=NO)", self.activeWorkspaceName ?: @"?");
        } else if (!currentlyHidden) {
            gWeHidMenuBar = NO;
        }
        if (gWeHidBorders) {
            setBordersHidden(NO);
            gWeHidBorders = NO;
            logMsg(@"restored borders (workspace=%@ fullscreen=NO)", self.activeWorkspaceName ?: @"?");
        }
    }
}

- (void)syncMenuBarWithLayout:(NSDictionary *)layoutOrNil {
    NSDictionary *layout = layoutOrNil;
    if (![layout isKindOfClass:[NSDictionary class]]) {
        layout = runRiftQueryJSON(self.riftCliPath, @[@"query", @"layout"]);
    }
    if (![layout isKindOfClass:[NSDictionary class]]) return;
    if (layout[@"is_active_workspace"] && ![layout[@"is_active_workspace"] boolValue]) {
        return;
    }
    FullscreenEval eval = evaluateLayoutFullscreen(layout, self.riftCliPath);
    [self applyMenuBarDesiredHidden:eval.isFullscreen];
    setCompositingGuardVisible(eval.isFloatingFullscreen, eval.dispX, eval.dispY);
    if (eval.isFullscreen && eval.needsSnap && eval.snapPid > 0) {
        snapFloatingWindowToOrigin(eval.snapPid, eval.snapWsid, eval.snapX, eval.snapY);
        logMsg(@"snapped fullscreen floating pid=%d wsid=%u to (%.0f, %.0f)",
               eval.snapPid, eval.snapWsid, eval.snapX, eval.snapY);
        // Re-snap briefly after menu-bar auto-hide finishes animating in case
        // WindowServer clamped the initial AXPosition below the menu bar.
        NSString *targetWs = [self.activeWorkspaceName copy];
        pid_t snapPid = eval.snapPid;
        CGWindowID snapWsid = eval.snapWsid;
        double snapX = eval.snapX;
        double snapY = eval.snapY;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(150 * NSEC_PER_MSEC)), self.workQueue, ^{
            if (gWeHidMenuBar && (!targetWs || [self.activeWorkspaceName isEqualToString:targetWs])) {
                snapFloatingWindowToOrigin(snapPid, snapWsid, snapX, snapY);
            }
        });
    }
}

- (void)pruneDeadPids {
    NSArray<NSNumber *> *wsids = self.wsidRecords.allKeys;
    for (NSNumber *wsid in wsids) {
        NSNumber *pidNum = self.wsidRecords[wsid][@"pid"];
        if (!pidNum || (kill(pidNum.intValue, 0) != 0 && errno == ESRCH)) {
            [self.wsidRecords removeObjectForKey:wsid];
        }
    }
    NSArray<NSNumber *> *unmanaged = self.unmanagedPidToWorkspace.allKeys;
    for (NSNumber *pidNum in unmanaged) {
        if (kill(pidNum.intValue, 0) != 0 && errno == ESRCH) {
            [self.unmanagedPidToWorkspace removeObjectForKey:pidNum];
        }
    }
    NSMutableSet<NSNumber *> *deadManaged = [NSMutableSet set];
    for (NSNumber *pidNum in self.managedPids) {
        if (kill(pidNum.intValue, 0) != 0 && errno == ESRCH) {
            [deadManaged addObject:pidNum];
        }
    }
    [self.managedPids minusSet:deadManaged];
    for (NSNumber *wsid in self.routedGameWsids.allKeys) {
        NSNumber *pidNum = self.routedGameWsids[wsid];
        if (!pidNum || (kill(pidNum.intValue, 0) != 0 && errno == ESRCH)) {
            [self.routedGameWsids removeObjectForKey:wsid];
        }
    }
    for (NSNumber *pidNum in self.gamePidToWorkspaceIdx.allKeys) {
        if (kill(pidNum.intValue, 0) != 0 && errno == ESRCH) {
            [self.gamePidToWorkspaceIdx removeObjectForKey:pidNum];
        }
    }
}

- (void)refreshWorkspaceMap {
    NSArray *workspaces = runRiftQueryJSON(self.riftCliPath, @[@"query", @"workspaces"]);
    if (![workspaces isKindOfClass:[NSArray class]]) return;

    [self pruneDeadPids];

    NSMutableArray<NSDictionary *> *newGameEntries = [NSMutableArray array];

    for (NSDictionary *ws in workspaces) {
        NSString *wsName = ws[@"name"];
        if (![wsName isKindOfClass:[NSString class]]) continue;
        if ([ws[@"is_active"] boolValue] && [ws[@"is_focused"] boolValue]) {
            self.activeWorkspaceName = wsName;
        }
        NSArray *windows = ws[@"windows"];
        if ([windows isKindOfClass:[NSArray class]]) {
            for (NSDictionary *win in windows) {
                NSNumber *pidNum = win[@"id"][@"pid"];
                NSNumber *wsidNum = win[@"window_server_id"];
                if ([pidNum isKindOfClass:[NSNumber class]] && pidNum.intValue > 0) {
                    [self.managedPids addObject:pidNum];
                    [self.unmanagedPidToWorkspace removeObjectForKey:pidNum];
                    if ([wsidNum isKindOfClass:[NSNumber class]] && wsidNum.unsignedIntValue > 0) {
                        self.wsidRecords[wsidNum] = @{ @"pid": pidNum, @"ws": wsName };
                        if (isGameWindowDict(win) && !self.routedGameWsids[wsidNum]) {
                            self.routedGameWsids[wsidNum] = pidNum;
                            if (!self.hasSeededGameWindows) {
                                // Daemon just started; record existing games without moving them.
                                if (!self.gamePidToWorkspaceIdx[pidNum] && [ws[@"index"] isKindOfClass:[NSNumber class]]) {
                                    self.gamePidToWorkspaceIdx[pidNum] = ws[@"index"];
                                }
                            } else {
                                [newGameEntries addObject:@{ @"ws": ws, @"win": win }];
                            }
                        }
                    }
                }
            }
        }
    }
    self.hasSeededGameWindows = YES;

    for (NSDictionary *entry in newGameEntries) {
        NSDictionary *ws = entry[@"ws"];
        NSDictionary *win = entry[@"win"];
        NSNumber *pidNum = win[@"id"][@"pid"];
        NSNumber *wsidNum = win[@"window_server_id"];
        NSInteger curIdx = [ws[@"index"] integerValue];
        NSString *curName = ws[@"name"] ?: @"?";
        NSString *dispUuid = [ws[@"display_uuid"] isKindOfClass:[NSString class]] ? ws[@"display_uuid"] : @"";

        NSNumber *existingPidWs = self.gamePidToWorkspaceIdx[pidNum];
        NSInteger targetIdx = -1;
        NSDictionary *targetWs = nil;

        if (existingPidWs != nil) {
            // Secondary/transition window for a game process already assigned a workspace
            // (e.g. BF2 boot window -> borderless window): keep it on the same workspace.
            targetIdx = existingPidWs.integerValue;
            for (NSDictionary *cand in workspaces) {
                if ([cand isKindOfClass:[NSDictionary class]]
                    && [cand[@"index"] integerValue] == targetIdx
                    && (dispUuid.length == 0 || [cand[@"display_uuid"] isEqualToString:dispUuid])) {
                    targetWs = cand;
                    break;
                }
            }
        } else {
            // Check whether other non-game windows share this workspace.
            NSInteger otherCount = 0;
            NSArray *curWins = ws[@"windows"];
            if ([curWins isKindOfClass:[NSArray class]]) {
                for (NSDictionary *w in curWins) {
                    NSNumber *otherPid = w[@"id"][@"pid"];
                    if (![otherPid isEqual:pidNum]) {
                        otherCount++;
                    }
                }
            }
            if (otherCount == 0) {
                // Already launched onto an empty workspace; keep it here.
                self.gamePidToWorkspaceIdx[pidNum] = @(curIdx);
                continue;
            }
            targetIdx = pickNextAvailableWorkspaceIndex(workspaces, dispUuid, &targetWs);
            if (targetIdx >= 0) {
                self.gamePidToWorkspaceIdx[pidNum] = @(targetIdx);
            } else {
                self.gamePidToWorkspaceIdx[pidNum] = @(curIdx);
                logMsg(@"no empty workspace available for game pid=%d wsid=%u (%@); keeping on workspace %@",
                       pidNum.intValue, wsidNum.unsignedIntValue, win[@"app_name"] ?: @"?", curName);
                continue;
            }
        }

        if (targetIdx >= 0 && targetIdx != curIdx) {
            NSString *targetName = targetWs[@"name"] ?: [NSString stringWithFormat:@"%ld", (long)(targetIdx + 1)];
            BOOL ok = runRiftCommand(self.riftCliPath, @[
                @"execute", @"workspace", @"move-window", @"--follow",
                [NSString stringWithFormat:@"%ld", (long)targetIdx],
                [NSString stringWithFormat:@"%u", wsidNum.unsignedIntValue],
            ]);
            if (ok) {
                self.activeWorkspaceName = targetName;
                self.wsidRecords[wsidNum] = @{ @"pid": pidNum, @"ws": targetName };
                logMsg(@"routed game pid=%d wsid=%u (%@) from workspace %@ -> %@ (idx=%ld)",
                       pidNum.intValue, wsidNum.unsignedIntValue, win[@"app_name"] ?: @"?",
                       curName, targetName, (long)targetIdx);
            } else {
                logMsg(@"failed to route game pid=%d wsid=%u (%@) to workspace %@ (idx=%ld)",
                       pidNum.intValue, wsidNum.unsignedIntValue, win[@"app_name"] ?: @"?",
                       targetName, (long)targetIdx);
            }
        }
    }
}

- (void)unminimizeForWorkspace:(NSString *)workspaceName {
    if (!workspaceName) return;
    [self pruneDeadPids];

    // Group managed window IDs belonging to `workspaceName` by PID.
    NSMutableDictionary<NSNumber *, NSMutableSet<NSNumber *> *> *pidToWsids = [NSMutableDictionary dictionary];
    for (NSNumber *wsid in self.wsidRecords.allKeys) {
        NSDictionary *rec = self.wsidRecords[wsid];
        if ([rec[@"ws"] isEqualToString:workspaceName]) {
            NSNumber *pidNum = rec[@"pid"];
            if (!pidToWsids[pidNum]) {
                pidToWsids[pidNum] = [NSMutableSet set];
            }
            [pidToWsids[pidNum] addObject:wsid];
        }
    }

    for (NSNumber *pidNum in pidToWsids.allKeys) {
        pid_t pid = pidNum.intValue;
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        // Wine fullscreen transitions can replace the backing CGWindowID; restore any
        // minimized window on a Wine process assigned to this workspace.
        NSSet<NSNumber *> *allowed = (app && isWineApp(app)) ? nil : pidToWsids[pidNum];
        NSInteger n = unminimizeWindowsForPid(pid, allowed, YES);
        if (n > 0) {
            logMsg(@"auto-restored %ld minimized window(s) for pid=%d (%@) on workspace %@",
                   (long)n, pid, app.localizedName ?: @"?", workspaceName);
        }
    }

    // Also restore any unmanaged app (e.g. Wine exclusive-fullscreen game) last seen on `workspaceName`.
    for (NSNumber *pidNum in self.unmanagedPidToWorkspace.allKeys) {
        if ([self.unmanagedPidToWorkspace[pidNum] isEqualToString:workspaceName]) {
            pid_t pid = pidNum.intValue;
            NSInteger n = unminimizeWindowsForPid(pid, nil, YES);
            if (n > 0) {
                NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
                logMsg(@"auto-restored %ld unmanaged minimized window(s) for pid=%d (%@) on workspace %@",
                       (long)n, pid, app.localizedName ?: @"?", workspaceName);
            }
        }
    }
}

- (void)handleRiftEvent:(NSDictionary *)event {
    NSString *type = event[@"type"];
    if (![type isKindOfClass:[NSString class]]) return;

    if ([type isEqualToString:@"workspace_changed"]) {
        NSString *wsName = event[@"workspace_name"];
        if ([wsName isKindOfClass:[NSString class]]) {
            self.activeWorkspaceName = wsName;
        }
        [self syncMenuBarWithLayout:nil];
        [self refreshWorkspaceMap];
        NSString *targetWs = [self.activeWorkspaceName copy];
        // Wait briefly for Rift's workspace switch unpark to settle so
        // deminiaturized windows land cleanly on and hold focus in targetWs.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(80 * NSEC_PER_MSEC)), self.workQueue, ^{
            if (targetWs && [self.activeWorkspaceName isEqualToString:targetWs]) {
                [self unminimizeForWorkspace:targetWs];
            }
        });
    } else if ([type isEqualToString:@"layout_changed"]) {
        NSDictionary *layout = event[@"layout"];
        [self syncMenuBarWithLayout:layout];
    } else if ([type isEqualToString:@"windows_changed"]) {
        [self refreshWorkspaceMap];
        [self syncMenuBarWithLayout:nil];
    } else if ([type isEqualToString:@"focused_window_changed"]) {
        [self refreshWorkspaceMap];
    }
}

- (void)startWorkspaceActivationObserver {
    [[NSWorkspace sharedWorkspace].notificationCenter
        addObserverForName:NSWorkspaceDidActivateApplicationNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *note) {
                    NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
                    if (!app || app.processIdentifier <= 0) return;
                    pid_t pid = app.processIdentifier;
                    dispatch_async(self.workQueue, ^{
                        // Only record apps not already managed by Rift (e.g. unmanaged
                        // Wine fullscreen windows), so activating Chrome on another
                        // workspace never overwrites Chrome's real workspace.
                        if (self.activeWorkspaceName
                            && ![self.managedPids containsObject:@(pid)]
                            && !self.unmanagedPidToWorkspace[@(pid)]) {
                            self.unmanagedPidToWorkspace[@(pid)] = self.activeWorkspaceName;
                        }
                    });
                }];
}

- (void)runSubscribeLoop {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        while (YES) {
            @autoreleasepool {
                NSTask *task = [[NSTask alloc] init];
                task.executableURL = [NSURL fileURLWithPath:self.riftCliPath];
                task.arguments = @[@"subscribe", @"mach", @"*"];
                NSPipe *outPipe = [NSPipe pipe];
                NSPipe *errPipe = [NSPipe pipe];
                task.standardOutput = outPipe;
                task.standardError = errPipe;

                NSError *launchErr = nil;
                if (![task launchAndReturnError:&launchErr]) {
                    logMsg(@"failed to start rift-cli subscribe: %@", launchErr);
                    usleep(500000);
                    continue;
                }
                gSubscribeChildPid = task.processIdentifier;
                logMsg(@"subscribed to rift mach events (child pid=%d)", gSubscribeChildPid);

                // Initial state sync right after connecting.
                dispatch_async(self.workQueue, ^{
                    [self refreshWorkspaceMap];
                    [self syncMenuBarWithLayout:nil];
                });

                int fd = outPipe.fileHandleForReading.fileDescriptor;
                FILE *stream = fdopen(dup(fd), "r");
                if (stream) {
                    char *line = NULL;
                    size_t cap = 0;
                    ssize_t len = 0;
                    while ((len = getline(&line, &cap, stream)) > 0) {
                        @autoreleasepool {
                            NSData *lineData = [NSData dataWithBytes:line length:(NSUInteger)len];
                            id obj = [NSJSONSerialization JSONObjectWithData:lineData options:0 error:nil];
                            if ([obj isKindOfClass:[NSDictionary class]]) {
                                dispatch_async(self.workQueue, ^{
                                    [self handleRiftEvent:obj];
                                });
                            }
                        }
                    }
                    free(line);
                    fclose(stream);
                }

                [task waitUntilExit];
                int status = task.terminationStatus;
                gSubscribeChildPid = -1;
                logMsg(@"rift-cli subscribe exited (status=%d)", status);

                if (getppid() <= 1) {
                    dispatch_async(self.workQueue, ^{
                        shutdownCleanly(@"parent exited");
                    });
                    return;
                }
                usleep(500000);
            }
        }
    });
}

@end

static void acquireSingletonPidFile(void) {
    snprintf(gPidPath, sizeof(gPidPath), "/tmp/rift-companion-%u.pid", (unsigned)getuid());

    FILE *existing = fopen(gPidPath, "r");
    if (existing) {
        int oldPid = 0;
        if (fscanf(existing, "%d", &oldPid) == 1 && oldPid > 1 && oldPid != getpid()) {
            if (kill(oldPid, 0) == 0) {
                kill(oldPid, SIGTERM);
                for (int i = 0; i < 20; i++) {
                    if (kill(oldPid, 0) != 0) break;
                    usleep(25000);
                }
            }
        }
        fclose(existing);
    }

    gPidLockFd = open(gPidPath, O_RDWR | O_CREAT, 0600);
    if (gPidLockFd >= 0) {
        if (flock(gPidLockFd, LOCK_EX | LOCK_NB) == 0) {
            ftruncate(gPidLockFd, 0);
            dprintf(gPidLockFd, "%d\n", getpid());
        }
    }
}

static void setupSignalHandlers(dispatch_queue_t queue) {
    static dispatch_source_t sources[3];
    int sigs[3] = { SIGTERM, SIGINT, SIGHUP };
    for (int i = 0; i < 3; i++) {
        signal(sigs[i], SIG_IGN);
        dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, (uintptr_t)sigs[i], 0, queue);
        int sig = sigs[i];
        dispatch_source_set_event_handler(src, ^{
            shutdownCleanly([NSString stringWithFormat:@"signal %d", sig]);
        });
        dispatch_resume(src);
        sources[i] = src;
    }
    signal(SIGPIPE, SIG_IGN);
}

static void watchParentExit(pid_t ppid, dispatch_queue_t queue) {
    if (ppid <= 1) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        int kq = kqueue();
        if (kq < 0) return;
        struct kevent ev;
        EV_SET(&ev, ppid, EVFILT_PROC, EV_ADD | EV_ENABLE | EV_ONESHOT, NOTE_EXIT, 0, NULL);
        if (kevent(kq, &ev, 1, &ev, 1, NULL) > 0) {
            dispatch_async(queue, ^{
                shutdownCleanly([NSString stringWithFormat:@"parent Rift pid=%d exited", ppid]);
            });
        }
        close(kq);
    });
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        openLog();

        if (argc >= 2 && strcmp(argv[1], "unminimize") == 0) {
            NSInteger count = unminimizeAll();
            logMsg(@"unminimize command restored %ld window(s)", (long)count);
            return 0;
        }

        if (argc >= 3 && strcmp(argv[1], "daemon") == 0) {
            // Detach inherited stdout/stderr pipes so Rift's startup command thread
            // does not stay blocked reading pipes; all logs go to ~/Library/Logs.
            int devnull = open("/dev/null", O_RDWR);
            if (devnull >= 0) {
                dup2(devnull, STDIN_FILENO);
                dup2(devnull, STDOUT_FILENO);
                dup2(devnull, STDERR_FILENO);
                if (devnull > 2) close(devnull);
            }

            if (!loadSkyLight()) {
                logMsg(@"SkyLight unavailable; menu bar auto-hide disabled");
            }

            acquireSingletonPidFile();

            pid_t parentPid = getppid();
            NSString *riftCliPath = [NSString stringWithUTF8String:argv[2]];
            if (argc >= 4 && argv[3][0] != '\0') {
                gBordersPath = [NSString stringWithUTF8String:argv[3]];
            }
            CompanionDaemon *daemon = [[CompanionDaemon alloc] initWithRiftCliPath:riftCliPath];

            setupSignalHandlers(daemon.workQueue);
            watchParentExit(parentPid, daemon.workQueue);

            logMsg(@"daemon starting (parent=%d axTrusted=%s)",
                   parentPid, AXIsProcessTrusted() ? "YES" : "NO");

            // Ensure AppKit workspace notifications deliver on the main run loop.
            [NSApplication sharedApplication];
            [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];

            [daemon startWorkspaceActivationObserver];
            [daemon runSubscribeLoop];

            [[NSRunLoop mainRunLoop] run];
            shutdownCleanly(@"run loop exited");
        }

        fprintf(stderr, "Usage:\n  rift-companion daemon <path-to-rift-cli>\n  rift-companion unminimize\n");
        return 2;
    }
}
