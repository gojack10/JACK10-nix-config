// Read-only AMC memory-controller counters in a fresh perfpowermetricd.
// The helper never enters its normal service main and exits when its owner closes.
#define RTLD_NOW 2
#define NULL 0
#define YES ((BOOL)1)
extern FILE *__stdoutp;
extern "C" int fflush(FILE *);
extern "C" int printf(const char *, ...);
extern "C" int usleep(unsigned int);
extern "C" int open(const char *, int, ...);
extern "C" long read(int, void *, unsigned long);
extern "C" long write(int, const void *, unsigned long);
extern "C" int close(int);
extern "C" int dup2(int, int);
extern "C" int *__error(void);
extern "C" void _exit(int);

static CFTypeRef controllerSubscription;
static CFMutableDictionaryRef controllerChannels;
static CFDictionaryRef (*controllerSample)(CFTypeRef, CFMutableDictionaryRef, CFTypeRef);
static CFDictionaryRef (*controllerDelta)(CFDictionaryRef, CFDictionaryRef, CFTypeRef);
static int64_t (*controllerValue)(CFDictionaryRef, int);
static CFStringRef (*controllerName)(CFDictionaryRef);
static CFStringRef (*controllerUnit)(CFDictionaryRef);
static int (*controllerFormat)(CFDictionaryRef);

int gpu_bridge_prepare(const char *output) {
    @autoreleasepool {
        void *library = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW);
        if (!library) return 1;
        auto channelsForGroup = (CFDictionaryRef (*)(CFStringRef, CFStringRef, uint64_t, uint64_t, uint64_t))dlsym(library, "IOReportCopyChannelsInGroup");
        auto subscribe = (CFTypeRef (*)(void *, CFMutableDictionaryRef, CFMutableDictionaryRef *, uint64_t, CFErrorRef *))dlsym(library, "IOReportCreateSubscription");
        controllerSample = (CFDictionaryRef (*)(CFTypeRef, CFMutableDictionaryRef, CFTypeRef))dlsym(library, "IOReportCreateSamples");
        controllerDelta = (CFDictionaryRef (*)(CFDictionaryRef, CFDictionaryRef, CFTypeRef))dlsym(library, "IOReportCreateSamplesDelta");
        controllerValue = (int64_t (*)(CFDictionaryRef, int))dlsym(library, "IOReportSimpleGetIntegerValue");
        controllerName = (CFStringRef (*)(CFDictionaryRef))dlsym(library, "IOReportChannelGetChannelName");
        controllerUnit = (CFStringRef (*)(CFDictionaryRef))dlsym(library, "IOReportChannelGetUnitLabel");
        controllerFormat = (int (*)(CFDictionaryRef))dlsym(library, "IOReportChannelGetFormat");
        if (!channelsForGroup || !subscribe || !controllerSample || !controllerDelta || !controllerValue || !controllerName || !controllerUnit || !controllerFormat) return 1;
        NSDictionary *channels = (__bridge_transfer NSDictionary *)channelsForGroup((__bridge CFStringRef)@"AMC Stats", NULL, 0, 0, 0);
        if (!channels) return 1;
        int foundGfx = 0;
        for (NSDictionary *channel in channels[@"IOReportChannels"]) {
            CFDictionaryRef item = (__bridge CFDictionaryRef)channel;
            NSString *name = (__bridge NSString *)controllerName(item);
            if ([name isEqualToString:@"PRIM GFX DCS RD"] || [name isEqualToString:@"PRIM GFX DCS WR"]) {
                if (controllerFormat(item) != 1 || ![(__bridge NSString *)controllerUnit(item) isEqualToString:@"B"]) return 1;
                foundGfx++;
            }
        }
        if (foundGfx != 2) return 1;
        // Subscribe to all AMC Stats channels (223 on M5 Max: AF/DCS per block, F1-F8 DRAM bins, DSID).
        NSMutableDictionary *selected = [channels mutableCopy];
        CFErrorRef error = NULL;
        controllerSubscription = subscribe(NULL, (__bridge CFMutableDictionaryRef)selected, &controllerChannels, 0, &error);
        if (!controllerSubscription || !controllerChannels) {
            printf("AMC subscription failed: %s\n", error ? [(__bridge NSError *)error description].UTF8String : "unavailable");
            if (error) CFRelease(error);
            return 2;
        }
        if (error) CFRelease(error);
        return 0;
    }
}

static int dashboard_capture_controller(const char *output) {
    @autoreleasepool {
        // Each requested interval gets its own baseline, excluding time paused.
        CFDictionaryRef baseline = controllerSample(controllerSubscription, controllerChannels, NULL);
        double before = NSProcessInfo.processInfo.systemUptime;
        if (!baseline) return 1;
        usleep(1000000);
        CFDictionaryRef latest = controllerSample(controllerSubscription, controllerChannels, NULL);
        double seconds = NSProcessInfo.processInfo.systemUptime - before;
        CFDictionaryRef diff = latest ? controllerDelta(baseline, latest, NULL) : NULL;
        CFRelease(baseline);
        if (latest) CFRelease(latest);
        if (!diff) return 1;
        NSMutableDictionary *amcBytes = [NSMutableDictionary dictionary];
        NSMutableDictionary *amcCounters = [NSMutableDictionary dictionary];
        NSNumber *readBytes = NULL, *writeBytes = NULL;
        for (NSDictionary *channel in ((__bridge NSDictionary *)diff)[@"IOReportChannels"]) {
            CFDictionaryRef item = (__bridge CFDictionaryRef)channel;
            if (controllerFormat(item) != 1) continue;
            NSString *name = (__bridge NSString *)controllerName(item);
            if (!name.length) continue;
            NSString *unit = (__bridge NSString *)controllerUnit(item);
            int64_t val = controllerValue(item, 0);
            if ([unit isEqualToString:@"B"]) {
                if ([name isEqualToString:@"PRIM GFX DCS RD"]) readBytes = @(val);
                if ([name isEqualToString:@"PRIM GFX DCS WR"]) writeBytes = @(val);
                if (val > 0 || [name isEqualToString:@"PRIM GFX DCS RD"] || [name isEqualToString:@"PRIM GFX DCS WR"])
                    amcBytes[name] = @(val);
            } else if (val > 0) {
                amcCounters[name] = @(val);
            }
        }
        CFRelease(diff);
        if (!readBytes || !writeBytes || readBytes.longLongValue < 0 || writeBytes.longLongValue < 0 || seconds <= 0 || seconds > 10) return 1;
        NSDictionary *result = @{
            @"read_bytes": readBytes,
            @"write_bytes": writeBytes,
            @"seconds": @(seconds),
            @"timestamp": @(NSDate.date.timeIntervalSince1970),
            @"amc_bytes": amcBytes,
            @"amc_counters": amcCounters,
        };
        NSData *data = [NSJSONSerialization dataWithJSONObject:result options:0 error:NULL];
        NSString *path = [@(output) stringByAppendingPathComponent:@"controller.json"];
        return data && [data writeToFile:path atomically:YES] ? 0 : 1;
    }
}

int gpu_bridge_stream(const char *output, const char *control, const char *response) {
    int input = open(control, 0), resultFD = open(response, 1);
    if (input < 0 || resultFD < 0) _exit(1);
    int nullFD = open("/dev/null", 1);
    if (nullFD < 0) _exit(1);
    dup2(nullFD, 1); dup2(nullFD, 2); close(nullFD);
    for (;;) {
        char command = 0;
        long received = read(input, &command, 1);
        if (received < 0 && *__error() == 4) continue;
        if (received != 1 || command == 'q') break;
        if (command != 's') break;
        char result = (char)('0' + dashboard_capture_controller(output));
        if (write(resultFD, &result, 1) != 1) break;
    }
    CFRelease(controllerChannels);
    CFRelease(controllerSubscription);
    close(input); close(resultFD);
    _exit(0);
}
