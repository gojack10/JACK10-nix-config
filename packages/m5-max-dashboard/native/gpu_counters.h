#ifndef GPU_COUNTERS_H
#define GPU_COUNTERS_H

/* Unprivileged Apple Silicon IOReport inflows: GPU clock/power/stats, CPU
 * per-core and cluster P-state clocks, Energy Model macro rails, NVMe
 * throttling, PPM Stats, ANS2 bandwidth/temps, and PMP0 latency/stalls/floor.
 *
 * One filtered subscription (~243 channels, ~12-15 ms/sample on M5 Max).
 * The first call only primes the baseline sample and sets fresh = 0.
 * libIOReport is loaded at run time; on failure fresh = 0 and all readings are
 * unavailable. Not thread-safe: one caller at a time. */

#include <CoreFoundation/CoreFoundation.h>

#define IOREPORT_MAX_CPU_CORES 64

typedef struct {
    double mhz;          /* residency-weighted average clock while active */
    double active;       /* active share of the interval, 0..1 */
    double watts;        /* average GPU power; negative when unavailable */
    double seconds;      /* length of the interval */
    int fresh;           /* 1 when delta is valid and seconds <= 5 */
    CFDictionaryRef delta;   /* retained delta dictionary; call ioreport_release */
    CFDictionaryRef current; /* retained instantaneous sample; call ioreport_release */
} ioreport_sample;

typedef struct {
    double mhz;
    double active_pct;
    int valid;
} ioreport_cpu_clock;

void ioreport_read(ioreport_sample *out);
void ioreport_release(ioreport_sample *sample);
int ioreport_cpu_core_clock(const ioreport_sample *sample, const char *channel_name,
                            int cluster_kind, ioreport_cpu_clock *out);

#ifdef GPU_COUNTERS_IMPLEMENTATION

#include <IOKit/IOKitLib.h>
#include <ctype.h>
#include <dlfcn.h>
#include <math.h>
#include <stdint.h>
#include <string.h>
#include <time.h>

typedef const void *ioreport_sub;

enum {
    IOREPORT_CLUSTER_GPU = 0,
    IOREPORT_CLUSTER_MCPU0 = 1,
    IOREPORT_CLUSTER_MCPU1 = 2,
    IOREPORT_CLUSTER_PCPU = 3,
};

static struct {
    int state;                     /* 0 unopened, 1 ready, -1 unavailable */
    CFDictionaryRef (*copy_group)(CFStringRef, CFStringRef, uint64_t, uint64_t, uint64_t);
    void (*merge)(CFMutableDictionaryRef, CFDictionaryRef, CFTypeRef);
    ioreport_sub (*subscribe)(const void *, CFMutableDictionaryRef, CFMutableDictionaryRef *, uint64_t, CFTypeRef);
    CFDictionaryRef (*sample)(ioreport_sub, CFMutableDictionaryRef, CFTypeRef);
    CFDictionaryRef (*delta)(CFDictionaryRef, CFDictionaryRef, CFTypeRef);
    CFStringRef (*group)(CFDictionaryRef);
    CFStringRef (*subgroup)(CFDictionaryRef);
    CFStringRef (*channel)(CFDictionaryRef);
    CFStringRef (*unit)(CFDictionaryRef);
    int (*format)(CFDictionaryRef);
    int64_t (*integer)(CFDictionaryRef, int32_t);
    int32_t (*state_count)(CFDictionaryRef);
    CFStringRef (*state_name)(CFDictionaryRef, int32_t);
    int64_t (*residency)(CFDictionaryRef, int32_t);
    ioreport_sub sub;
    CFMutableDictionaryRef subscribed;
    CFDictionaryRef previous;
    uint64_t previous_ns;
    double gpu_mhz[64];
    int n_gpu_mhz;
    double mcpu0_mhz[64];
    int n_mcpu0_mhz;
    double mcpu1_mhz[64];
    int n_mcpu1_mhz;
    double pcpu_mhz[64];
    int n_pcpu_mhz;
} g_ior;

static int ior_str(CFStringRef s, char *buf, size_t cap) {
    if (!s || !CFStringGetCString(s, buf, (CFIndex)cap, kCFStringEncodingUTF8)) {
        if (cap) buf[0] = '\0';
        return 0;
    }
    return 1;
}

static int ior_is(CFStringRef s, const char *want) {
    char buf[128];
    return ior_str(s, buf, sizeof(buf)) && strcmp(buf, want) == 0;
}

static void ior_load_table(io_object_t entry, CFStringRef prop, int skip_first,
                           double *dest, int *count, int max_count) {
    if (*count > 0) return;
    CFTypeRef data = IORegistryEntryCreateCFProperty(entry, prop, kCFAllocatorDefault, 0);
    if (data && CFGetTypeID(data) == CFDataGetTypeID()) {
        const CFIndex len = CFDataGetLength(data);
        const uint8_t *p = CFDataGetBytePtr(data);
        for (CFIndex i = skip_first; i < len / 8 && *count < max_count; i++) {
            uint32_t raw = 0;
            memcpy(&raw, p + i * 8, 4);
            /* GPU voltage-states9 stores Hz (e.g. 1620000000); M5 CPU -sram stores kHz (e.g. 4608000). */
            double mhz = raw > 10000000U ? raw / 1e6 : raw > 10000U ? raw / 1e3 : (double)raw;
            if (mhz > 0) dest[(*count)++] = mhz;
        }
    }
    if (data) CFRelease(data);
}

static int ior_load_clock_tables(void) {
    io_iterator_t it;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleARMIODevice"), &it))
        return 0;
    io_object_t entry;
    while ((entry = IOIteratorNext(it))) {
        io_name_t name;
        if (IORegistryEntryGetName(entry, name) == KERN_SUCCESS &&
            (!strcmp(name, "pmgr") || !strcmp(name, "pmgr-child"))) {
            ior_load_table(entry, CFSTR("voltage-states9"), 1, g_ior.gpu_mhz, &g_ior.n_gpu_mhz, 64);
            ior_load_table(entry, CFSTR("voltage-states22-sram"), 0, g_ior.mcpu0_mhz, &g_ior.n_mcpu0_mhz, 64);
            ior_load_table(entry, CFSTR("voltage-states23-sram"), 0, g_ior.mcpu1_mhz, &g_ior.n_mcpu1_mhz, 64);
            ior_load_table(entry, CFSTR("voltage-states5-sram"), 0, g_ior.pcpu_mhz, &g_ior.n_pcpu_mhz, 64);
        }
        IOObjectRelease(entry);
    }
    IOObjectRelease(it);
    return g_ior.n_gpu_mhz > 0;
}

typedef int (*ior_filter_fn)(const char *subgroup, const char *channel);

static int filter_gpu_stats(const char *sg, const char *ch) {
    (void)ch;
    return !strcmp(sg, "GPU Performance States") ||
           !strcmp(sg, "CLTM-induced GPU Performance States") ||
           !strcmp(sg, "GPU Power Controller States") ||
           !strcmp(sg, "PMU Loop Lost Performance Reason Code States") ||
           !strcmp(sg, "PPM Target as % of Max GPU Power") ||
           !strcmp(sg, "AFR Performance States") ||
           !strcmp(sg, "GPU Throttler Counters") ||
           !strcmp(sg, "CS Throttler Counters") ||
           !strcmp(sg, "Issue Counts") ||
           !strcmp(sg, "UV Warn State");
}

static int filter_cpu_stats(const char *sg, const char *ch) {
    (void)ch;
    return !strcmp(sg, "CPU Core Performance States") ||
           !strcmp(sg, "CPU Complex Performance States");
}

static int filter_energy_model(const char *sg, const char *ch) {
    (void)sg;
    return strstr(ch, "DTL") == NULL;
}

static int filter_all(const char *sg, const char *ch) {
    (void)sg; (void)ch;
    return 1;
}

static int filter_ans2(const char *sg, const char *ch) {
    (void)ch;
    return !strcmp(sg, "BW Monitor") ||
           !strcmp(sg, "MSP0") || !strcmp(sg, "MSP1") ||
           !strcmp(sg, "MSP2") || !strcmp(sg, "MSP3");
}

static int filter_pmp0(const char *sg, const char *ch) {
    (void)ch;
    return !strcmp(sg, "AGX") ||
           !strcmp(sg, "MACC0") || !strcmp(sg, "MACC1") || !strcmp(sg, "PACC") ||
           !strcmp(sg, "PMC DCS Floor") ||
           !strcmp(sg, "Fast-Die CE") ||
           !strcmp(sg, "DSID Stats");
}

static void ior_merge_filtered(CFMutableDictionaryRef *merged, CFStringRef group, ior_filter_fn pred) {
    CFDictionaryRef raw = g_ior.copy_group(group, NULL, 0, 0, 0);
    if (!raw) return;
    CFArrayRef items = CFDictionaryGetValue(raw, CFSTR("IOReportChannels"));
    if (items) {
        CFMutableArrayRef keep = CFArrayCreateMutable(kCFAllocatorDefault, 0, &kCFTypeArrayCallBacks);
        const CFIndex n = CFArrayGetCount(items);
        for (CFIndex i = 0; i < n; i++) {
            CFDictionaryRef item = CFArrayGetValueAtIndex(items, i);
            char sg[128] = "", ch[128] = "";
            ior_str(g_ior.subgroup(item), sg, sizeof(sg));
            ior_str(g_ior.channel(item), ch, sizeof(ch));
            if (pred(sg, ch)) CFArrayAppendValue(keep, item);
        }
        if (CFArrayGetCount(keep) > 0) {
            CFMutableDictionaryRef part = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, raw);
            CFDictionarySetValue(part, CFSTR("IOReportChannels"), keep);
            if (!*merged) {
                *merged = part;
            } else {
                g_ior.merge(*merged, part, NULL);
                CFRelease(part);
            }
        }
        CFRelease(keep);
    }
    CFRelease(raw);
}

static int ior_open(void) {
    void *lib = dlopen("/usr/lib/libIOReport.dylib", RTLD_LAZY | RTLD_LOCAL);
    if (!lib) return 0;
#define IOR_SYM(field, name) \
    if (!(*(void **)&g_ior.field = dlsym(lib, name))) return 0;
    IOR_SYM(copy_group, "IOReportCopyChannelsInGroup")
    IOR_SYM(merge, "IOReportMergeChannels")
    IOR_SYM(subscribe, "IOReportCreateSubscription")
    IOR_SYM(sample, "IOReportCreateSamples")
    IOR_SYM(delta, "IOReportCreateSamplesDelta")
    IOR_SYM(group, "IOReportChannelGetGroup")
    IOR_SYM(subgroup, "IOReportChannelGetSubGroup")
    IOR_SYM(channel, "IOReportChannelGetChannelName")
    IOR_SYM(unit, "IOReportChannelGetUnitLabel")
    IOR_SYM(format, "IOReportChannelGetFormat")
    IOR_SYM(integer, "IOReportSimpleGetIntegerValue")
    IOR_SYM(state_count, "IOReportStateGetCount")
    IOR_SYM(state_name, "IOReportStateGetNameForIndex")
    IOR_SYM(residency, "IOReportStateGetResidency")
#undef IOR_SYM
    if (!ior_load_clock_tables()) return 0;
    CFMutableDictionaryRef channels = NULL;
    ior_merge_filtered(&channels, CFSTR("GPU Stats"), filter_gpu_stats);
    ior_merge_filtered(&channels, CFSTR("CPU Stats"), filter_cpu_stats);
    ior_merge_filtered(&channels, CFSTR("Energy Model"), filter_energy_model);
    ior_merge_filtered(&channels, CFSTR("NVMe"), filter_all);
    ior_merge_filtered(&channels, CFSTR("PPM Stats"), filter_all);
    ior_merge_filtered(&channels, CFSTR("ANS2"), filter_ans2);
    ior_merge_filtered(&channels, CFSTR("PMP0"), filter_pmp0);
    if (!channels) return 0;
    g_ior.sub = g_ior.subscribe(NULL, channels, &g_ior.subscribed, 0, NULL);
    CFRelease(channels);
    return g_ior.sub && g_ior.subscribed;
}

static int ior_is_inactive_state(const char *name) {
    return !strcmp(name, "OFF") || !strcmp(name, "IDLE") || !strcmp(name, "DOWN");
}

static int ior_eval_pstates(CFDictionaryRef item, const double *table, int table_len,
                            double *out_mhz, double *out_active_ratio) {
    const int count = g_ior.state_count(item);
    int first = -1;
    for (int s = 0; s < count; s++) {
        char nm[64] = "";
        ior_str(g_ior.state_name(item, s), nm, sizeof(nm));
        if (!ior_is_inactive_state(nm)) { first = s; break; }
    }
    if (first < 0) first = 0;
    double weighted = 0, active = 0, total = 0;
    for (int s = 0; s < count; s++) {
        const double r = (double)g_ior.residency(item, s);
        if (r < 0) continue;
        total += r;
        if (s >= first && s - first < table_len) {
            active += r;
            weighted += r * table[s - first];
        }
    }
    if (total <= 0) return 0;
    *out_active_ratio = active / total;
    *out_mhz = active > 0 ? weighted / active : 0;
    return 1;
}

static const double *ior_clock_table(int cluster_kind, int *out_len) {
    switch (cluster_kind) {
        case IOREPORT_CLUSTER_GPU: *out_len = g_ior.n_gpu_mhz; return g_ior.gpu_mhz;
        case IOREPORT_CLUSTER_MCPU0: *out_len = g_ior.n_mcpu0_mhz; return g_ior.mcpu0_mhz;
        case IOREPORT_CLUSTER_MCPU1: *out_len = g_ior.n_mcpu1_mhz; return g_ior.mcpu1_mhz;
        case IOREPORT_CLUSTER_PCPU: *out_len = g_ior.n_pcpu_mhz; return g_ior.pcpu_mhz;
        default: *out_len = 0; return NULL;
    }
}

void ioreport_read(ioreport_sample *out) {
    memset(out, 0, sizeof(*out));
    out->watts = -1;
    if (!g_ior.state) g_ior.state = ior_open() ? 1 : -1;
    if (g_ior.state < 0) return;
    CFDictionaryRef now = g_ior.sample(g_ior.sub, g_ior.subscribed, NULL);
    const uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (!now) return;
    CFDictionaryRef prev = g_ior.previous;
    const uint64_t prev_ns = g_ior.previous_ns;
    g_ior.previous = now;
    g_ior.previous_ns = now_ns;
    if (!prev) return;
    CFDictionaryRef d = g_ior.delta(prev, now, NULL);
    CFRelease(prev);
    if (!d) return;

    const double seconds = (now_ns - prev_ns) / 1e9;
    out->seconds = seconds;
    if (seconds <= 0 || seconds > 5.0) {
        CFRelease(d);
        return;
    }
    out->delta = d;
    out->current = (CFDictionaryRef)CFRetain(now);
    out->fresh = 1;

    double joules = -1;
    CFArrayRef items = CFDictionaryGetValue(d, CFSTR("IOReportChannels"));
    const CFIndex n = items ? CFArrayGetCount(items) : 0;
    for (CFIndex i = 0; i < n; i++) {
        CFDictionaryRef item = CFArrayGetValueAtIndex(items, i);
        CFStringRef channel = g_ior.channel(item);
        if (ior_is(channel, "GPUPH") && ior_is(g_ior.subgroup(item), "GPU Performance States")) {
            double mhz = 0, active = 0;
            if (ior_eval_pstates(item, g_ior.gpu_mhz, g_ior.n_gpu_mhz, &mhz, &active)) {
                out->mhz = mhz;
                out->active = active;
            }
        } else if (ior_is(channel, "GPU Energy") && ior_is(g_ior.group(item), "Energy Model")) {
            const double v = (double)g_ior.integer(item, 0);
            CFStringRef unit = g_ior.unit(item);
            const double scale = ior_is(unit, "mJ") ? 1e-3 :
                                 ior_is(unit, "uJ") ? 1e-6 :
                                 ior_is(unit, "nJ") ? 1e-9 : 0;
            if (scale) joules = (joules < 0 ? 0 : joules) + v * scale;
        }
    }
    out->watts = joules >= 0 ? joules / seconds : -1;
}

void ioreport_release(ioreport_sample *sample) {
    if (sample && sample->delta) {
        CFRelease(sample->delta);
        sample->delta = NULL;
    }
    if (sample && sample->current) {
        CFRelease(sample->current);
        sample->current = NULL;
    }
}

int ioreport_cpu_core_clock(const ioreport_sample *sample, const char *channel_name,
                            int cluster_kind, ioreport_cpu_clock *out) {
    memset(out, 0, sizeof(*out));
    if (!sample || !sample->fresh || !sample->delta || !channel_name || !channel_name[0]) return 0;
    int tlen = 0;
    const double *table = ior_clock_table(cluster_kind, &tlen);
    if (!table || tlen <= 0) return 0;
    CFArrayRef items = CFDictionaryGetValue(sample->delta, CFSTR("IOReportChannels"));
    const CFIndex n = items ? CFArrayGetCount(items) : 0;
    for (CFIndex i = 0; i < n; i++) {
        CFDictionaryRef item = CFArrayGetValueAtIndex(items, i);
        if (ior_is(g_ior.subgroup(item), "CPU Core Performance States") &&
            ior_is(g_ior.channel(item), channel_name)) {
            double mhz = 0, active = 0;
            if (ior_eval_pstates(item, table, tlen, &mhz, &active)) {
                out->mhz = mhz;
                out->active_pct = active * 100.0;
                out->valid = 1;
                return 1;
            }
        }
    }
    return 0;
}

#endif /* GPU_COUNTERS_IMPLEMENTATION */
#endif
