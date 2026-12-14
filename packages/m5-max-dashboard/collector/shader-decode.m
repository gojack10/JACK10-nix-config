@import Foundation;
@import Darwin;
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

@interface XRGPUAPSDataProcessor : NSObject
+ (id)processorFromConfig:(NSDictionary *)config options:(unsigned)options;
- (unsigned long long)agxpsGPU;
@end

typedef void *(*create_fn)(void *, unsigned *);
typedef void *(*parse_fn)(void *, void *, unsigned long long, int, unsigned *);
typedef unsigned (*num_fn)(void *);
typedef unsigned long long (*ull_fn)(void *);
typedef int (*names_fn)(void *, const char **, unsigned long long, unsigned long long);
typedef int (*counts_fn)(void *, unsigned long long *, unsigned long long, unsigned long long);
typedef int (*values_fn)(void *, double **, unsigned long long, unsigned long long);
typedef int (*gid_fn)(void *, unsigned char *, unsigned);
typedef int (*metadata_fn)(void *, unsigned long long **, unsigned long long, unsigned long long);
typedef int (*interpolate_fn)(void *, const unsigned long long *, unsigned long long, unsigned long long *);
typedef unsigned long long (*timestamp_fn)(void *, unsigned long long);

typedef struct {
    uint32_t datatype;
    double value;
} AGXPSScalar;

static void *library(void) {
    static void *lib = NULL;
    if (!lib) {
        lib = dlopen("/Applications/Xcode.app/Contents/PlugIns/GPUDebugger.ideplugin/Contents/Frameworks/GTShaderProfiler.framework/GTShaderProfiler", RTLD_NOW);
    }
    return lib;
}

static id make_processor(const char *path) {
    library();
    NSDictionary *catalog = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:@(path)] options:0 error:NULL];
    NSDictionary *core = catalog[@"features"][@"ConstantAGX_CoreConfig"];
    if (!core) return nil;
    return [(id)NSClassFromString(@"XRGPUAPSDataProcessor") processorFromConfig:@{
        @"GPUConfigurationVariables": core,
        @"PulsePeriod": @2048,
        @"CountPeriod": @32768,
        @"SystemTimePeriod": @8192
    } options:0];
}

static NSSet *throughput_tracks(id processor) {
    void *lib = library();
    typedef unsigned long long ID;
    ID gpu = [processor agxpsGPU];
    static const char *const targets[] = {
        "Shader Core Utilization",
        "Shader Core Limiter",
        "Compute Occupancy",
        "L1 Total Occupancy",
    };
    enum { targetCount = sizeof(targets) / sizeof(targets[0]) };
    ID metrics[targetCount];
    ID (*getIdent)(ID, const char *) = (ID (*)(ID, const char *))dlsym(lib, "agxps_counter_get_ident");
    for (size_t i = 0; i < targetCount; i++) {
        metrics[i] = getIdent(gpu, targets[i]);
        if (!metrics[i]) return nil;
    }
    ID *ids = NULL, count = 0;
    BOOL ok = ((bool (*)(ID, const ID *, ID, ID **, ID *))dlsym(lib, "agxps_counter_get_raw_counters_used_by_derived_counters"))(gpu, metrics, targetCount, &ids, &count);
    if (!ok || !count || count > 4096) { free(ids); return nil; }
    NSMutableSet *names = [NSMutableSet set];
    for (ID i = 0; i < count; i++) {
        const char *name = ((const char *(*)(ID))dlsym(lib, "agxps_counter_get_name"))(ids[i]);
        if (!name) { free(ids); return nil; }
        [names addObject:@(name)];
    }
    free(ids);
    return names;
}

static int dump_ring(int argc, char **argv, id processor, NSSet *wanted) { @autoreleasepool {
    if (argc < 4) { fprintf(stderr, "usage: aps-dump CATALOG RING OUT.json [OFFSET]\n"); return 2; }
    void *lib = library();
    if (!processor) processor = make_processor(argv[1]);
    if (!processor) return 2;
    void *descriptor = (char *)(__bridge void *)processor + 0x20;
    unsigned error = 0;
    void *parser = ((create_fn)dlsym(lib, "agxps_aps_parser_create"))(descriptor, &error);
    NSData *data = [NSData dataWithContentsOfFile:@(argv[2])];
    unsigned long long off = argc > 4 ? strtoull(argv[4], NULL, 0) : 4;
    if (!parser || !data || off >= data.length) { fprintf(stderr, "invalid parser/data/offset\n"); return 2; }
    void *profile = ((parse_fn)dlsym(lib, "agxps_aps_parser_parse"))(parser, (void *)((char *)data.bytes + off), data.length - off, 1, &error);
    if (!profile) { fprintf(stderr, "parse failed error=%u\n", error); return 1; }
    unsigned counters = ((num_fn)dlsym(lib, "agxps_aps_profile_data_get_counter_num"))(profile);
    if (!counters || counters > 4096) { fprintf(stderr, "unexpected counter count\n"); return 1; }
    const char *names[counters ?: 1];
    unsigned long long counts[counters ?: 1];
    double *values[counters ?: 1];
    int namesOK = ((names_fn)dlsym(lib, "agxps_aps_profile_data_get_counter_names"))(profile, names, 0, counters);
    int countsOK = ((counts_fn)dlsym(lib, "agxps_aps_profile_data_get_counter_values_num"))(profile, counts, 0, counters);
    int valuesOK = ((values_fn)dlsym(lib, "agxps_aps_profile_data_get_counter_values"))(profile, values, 0, counters);
    if (!namesOK || !countsOK || !valuesOK) { fprintf(stderr, "native counter export failed\n"); return 1; }
    gid_fn gidByIndex = (gid_fn)dlsym(lib, "agxps_aps_profile_data_get_counter_group_id_by_index");
    NSMutableArray *out = [NSMutableArray array];
    for (unsigned i = 0; i < counters; ++i) {
        if (wanted && ![wanted containsObject:@(names[i] ?: "")]) continue;
        if (counts[i] > 1000000 || (counts[i] && !values[i])) { fprintf(stderr, "invalid counter samples\n"); return 1; }
        NSMutableArray *v = [NSMutableArray array];
        unsigned long long *raw = (unsigned long long *)values[i];
        for (unsigned long long s = 0; s < counts[i]; ++s) [v addObject:@(raw[s])];
        unsigned char gid = 0; int gidOK = gidByIndex ? gidByIndex(profile, &gid, i) : 0;
        [out addObject:@{@"name": @(names[i] ?: ""), @"count": @(counts[i]), @"gid": @(gid), @"gid_ok": @(gidOK), @"values": v}];
    }
    unsigned long long sampleCount = ULLONG_MAX;
    for (unsigned i = 0; i < counters; ++i) sampleCount = MIN(sampleCount, counts[i]);
    NSMutableDictionary *timing = [NSMutableDictionary dictionary];
    if (namesOK && countsOK && valuesOK && sampleCount >= 2 && sampleCount <= 1000000) {
        unsigned long long *refs = NULL;
        metadata_fn metadata = (metadata_fn)dlsym(lib, "agxps_aps_profile_data_get_counter_group_metadata");
        interpolate_fn interpolate = (interpolate_fn)dlsym(lib, "agxps_aps_profile_data_get_interpolated_system_timestamps");
        timestamp_fn uscTimestamp = (timestamp_fn)dlsym(lib, "agxps_aps_profile_data_get_usc_timestamp");
        ull_fn uscCount = (ull_fn)dlsym(lib, "agxps_aps_profile_data_get_usc_timestamps_num");
        counts_fn uscTimestamps = (counts_fn)dlsym(lib, "agxps_aps_profile_data_get_usc_timestamps");
        unsigned long long *ticks = calloc(sampleCount, sizeof(*ticks));
        if (!ticks) return 2;
        BOOL ok = metadata && interpolate && uscTimestamp && uscCount && uscTimestamps &&
                  metadata(profile, &refs, 0, 1) && refs && interpolate(profile, refs, sampleCount, ticks);
        NSMutableArray *cycles = [NSMutableArray array], *seconds = [NSMutableArray array];
        NSMutableArray *references = [NSMutableArray array], *timestamps = [NSMutableArray array];
        unsigned long long prevCycles = 0, prevNs = 0, monotonicClamps = 0;
        for (unsigned long long s = 0; ok && s < sampleCount; ++s) {
            unsigned long long index = refs[s] >> 32;
            if (index >= uscCount(profile)) { ok = NO; break; }
            unsigned long long currentCycles = uscTimestamp(profile, refs[s]);
            unsigned long long byIndex = 0;
            if (!uscTimestamps(profile, &byIndex, index, 1) || currentCycles != byIndex) { ok = NO; break; }
            unsigned long long ns = (unsigned long long)((double)ticks[s] * (125.0 / 3.0));
            if (ns < prevNs) { ns = prevNs; monotonicClamps++; }
            if (currentCycles < prevCycles) { ok = NO; break; }
            [cycles addObject:@(currentCycles - prevCycles)];
            [seconds addObject:@((double)(ns - prevNs) / 1e9)];
            [references addObject:@(refs[s])];
            [timestamps addObject:@(ns)];
            prevCycles = currentCycles;
            prevNs = ns;
        }
        if (ok) {
            cycles[0] = cycles[1]; seconds[0] = seconds[1];
            [timing addEntriesFromDictionary:@{@"GPUCycles": cycles, @"DeltaSeconds": seconds,
                @"timestamp_refs": references, @"timestamps_ns": timestamps,
                @"sample_count": @(sampleCount), @"group": @0,
                @"source": @"native interpolated system timestamps + USC timestamps",
                @"system_ns_per_tick": @(125.0 / 3.0), @"monotonic_clamps": @(monotonicClamps)}];
        }
        timing[@"native_timing_ok"] = @(ok);
        free(ticks);
    }
    NSDictionary *root = @{@"error": @(error), @"counters": out, @"timing": timing,
                          @"input_offset": @(off), @"validated": @NO};
    NSData *json = [NSJSONSerialization dataWithJSONObject:root options:0 error:NULL];
    ((void (*)(void *))dlsym(lib, "agxps_aps_profile_data_destroy"))(profile);
    ((void (*)(void *))dlsym(lib, "agxps_aps_parser_destroy"))(parser);
    if (![json writeToFile:@(argv[3]) atomically:YES]) return 2;
    printf("counters=%u names_ok=%d counts_ok=%d values_ok=%d error=%u\n", counters, namesOK, countsOK, valuesOK, error);
    return 0;
} }

static BOOL is_excluded_derived(const char *name) {
    // These 4 *Influence (External) counters SIGSEGV without extra GPUConfigurationVariables.
    return strstr(name, "Influence (External)") != NULL;
}

// Compute all cleanly evaluable APS_USC derived counters across all 40 rings directly in C/ObjC,
// avoiding serializing/parsing millions of raw counter samples through disk JSON.
static int derive_directory(const char *catalogPath, const char *captureDir, const char *outFile, unsigned long long off) { @autoreleasepool {
    void *lib = library();
    if (!lib) return 2;
    id processor = make_processor(catalogPath);
    if (!processor) return 2;

    typedef void *(*desc_create_fn)(uint32_t, uint32_t, void *, uint64_t, void *, uint64_t, void *, uint64_t);
    typedef bool (*init_fn)(void **, uint64_t, void *, uint64_t);
    typedef void *(*gpu_create_fn)(uint32_t, uint32_t, uint32_t, uint32_t);
    typedef void (*gpu_destroy_fn)(void *);
    typedef uint64_t (*ident_fn)(void *, const char *);
    typedef bool (*valid_fn)(uint64_t);
    typedef bool (*flag_fn)(uint64_t);
    typedef const char *(*name_fn)(uint64_t);
    typedef bool (*deps_fn)(void *, const uint64_t *, uint64_t, uint64_t **, uint64_t *);
    typedef void *(*ts_create_fn)(uint32_t, uint64_t);
    typedef void *(*ts_data_fn)(void *);
    typedef uint64_t (*ts_len_fn)(void *);
    typedef uint32_t (*ts_dtype_fn)(void *);
    typedef void (*ts_destroy_fn)(void *);
    typedef bool (*compute_fn)(void *, void **, uint64_t *, uint64_t,
                               AGXPSScalar *, const char **, uint64_t,
                               uint64_t *, uint64_t, void ***, uint32_t *);

    desc_create_fn descCreate = (desc_create_fn)dlsym(lib, "agxps_derived_counter_gpu_descriptor_create");
    init_fn agxInit = (init_fn)dlsym(lib, "agxps_initialize");
    gpu_create_fn gpuCreate = (gpu_create_fn)dlsym(lib, "agxps_gpu_create");
    gpu_destroy_fn gpuDestroy = (gpu_destroy_fn)dlsym(lib, "agxps_gpu_destroy");
    ident_fn getIdent = (ident_fn)dlsym(lib, "agxps_counter_get_ident");
    valid_fn isValid = (valid_fn)dlsym(lib, "agxps_counter_is_valid");
    flag_fn isDerived = (flag_fn)dlsym(lib, "agxps_counter_is_derived");
    flag_fn isNormalized = (flag_fn)dlsym(lib, "agxps_counter_is_normalized");
    name_fn getName = (name_fn)dlsym(lib, "agxps_counter_get_name");
    deps_fn getDeps = (deps_fn)dlsym(lib, "agxps_counter_get_raw_counters_used_by_derived_counters");
    ts_create_fn tsCreate = (ts_create_fn)dlsym(lib, "agxps_timeseries_create");
    ts_data_fn tsData = (ts_data_fn)dlsym(lib, "agxps_timeseries_get_data");
    ts_len_fn tsLen = (ts_len_fn)dlsym(lib, "agxps_timeseries_get_length");
    ts_dtype_fn tsDtype = (ts_dtype_fn)dlsym(lib, "agxps_timeseries_get_datatype");
    ts_destroy_fn tsDestroy = (ts_destroy_fn)dlsym(lib, "agxps_timeseries_destroy");
    compute_fn computeDerived = (compute_fn)dlsym(lib, "agxps_counter_compute_derived_counters");
    const char **numCoresConstPtr = (const char **)dlsym(lib, "kAGXPSCounterConstantNumCores");

    create_fn parserCreate = (create_fn)dlsym(lib, "agxps_aps_parser_create");
    parse_fn parserParse = (parse_fn)dlsym(lib, "agxps_aps_parser_parse");
    void (*profileDestroy)(void *) = (void (*)(void *))dlsym(lib, "agxps_aps_profile_data_destroy");
    void (*parserDestroy)(void *) = (void (*)(void *))dlsym(lib, "agxps_aps_parser_destroy");
    num_fn getCounterNum = (num_fn)dlsym(lib, "agxps_aps_profile_data_get_counter_num");
    names_fn getCounterNames = (names_fn)dlsym(lib, "agxps_aps_profile_data_get_counter_names");
    counts_fn getCounterCounts = (counts_fn)dlsym(lib, "agxps_aps_profile_data_get_counter_values_num");
    values_fn getCounterValues = (values_fn)dlsym(lib, "agxps_aps_profile_data_get_counter_values");
    metadata_fn getMetadata = (metadata_fn)dlsym(lib, "agxps_aps_profile_data_get_counter_group_metadata");
    interpolate_fn interpolate = (interpolate_fn)dlsym(lib, "agxps_aps_profile_data_get_interpolated_system_timestamps");
    timestamp_fn uscTimestamp = (timestamp_fn)dlsym(lib, "agxps_aps_profile_data_get_usc_timestamp");
    ull_fn uscCount = (ull_fn)dlsym(lib, "agxps_aps_profile_data_get_usc_timestamps_num");
    counts_fn uscTimestamps = (counts_fn)dlsym(lib, "agxps_aps_profile_data_get_usc_timestamps");

    if (!descCreate || !agxInit || !gpuCreate || !gpuDestroy || !getIdent || !isValid ||
        !isDerived || !isNormalized || !getName || !getDeps || !tsCreate || !tsData ||
        !tsLen || !tsDtype || !tsDestroy || !computeDerived || !numCoresConstPtr) return 2;

    void *gpuDesc = descCreate(17, 4, NULL, 0, NULL, 0, NULL, 0);
    if (!gpuDesc || !agxInit(&gpuDesc, 1, NULL, 0)) return 2;
    void *gpu = gpuCreate(17, 6, 4, 0);
    if (!gpu) return 2;

    uint64_t gpuCyclesID = getIdent(gpu, "GPUCycles");
    uint64_t deltaSecID = getIdent(gpu, "DeltaSeconds");
    if (!isValid(gpuCyclesID) || !isValid(deltaSecID)) { gpuDestroy(gpu); return 2; }

    void *descriptor = (char *)(__bridge void *)processor + 0x20;
    NSMutableArray *metricNames = nil;
    NSMutableArray *metricNormalized = nil;
    uint64_t *metricIDs = NULL;
    size_t metricCount = 0;

    NSMutableArray *coreResults = [NSMutableArray arrayWithCapacity:40];
    int failed = 0;

    for (unsigned ringIdx = 0; ringIdx < 40; ++ringIdx) { @autoreleasepool {
        NSString *input = [@(captureDir) stringByAppendingPathComponent:[NSString stringWithFormat:@"ring-%u.bin", ringIdx]];
        NSData *data = [NSData dataWithContentsOfFile:input];
        if (!data || data.length == 0) {
            [coreResults addObject:@"quiet"];
            continue;
        }
        if (off >= data.length) {
            [coreResults addObject:[NSNull null]];
            failed = 1;
            continue;
        }
        unsigned error = 0;
        void *parser = parserCreate(descriptor, &error);
        if (!parser) { [coreResults addObject:[NSNull null]]; failed = 1; continue; }
        void *profile = parserParse(parser, (void *)((char *)data.bytes + off), data.length - off, 1, &error);
        if (!profile || error != 0) {
            if (profile) profileDestroy(profile);
            parserDestroy(parser);
            [coreResults addObject:[NSNull null]];
            failed = 1;
            continue;
        }
        unsigned counters = getCounterNum(profile);
        if (!counters || counters > 4096) {
            profileDestroy(profile); parserDestroy(parser);
            [coreResults addObject:[NSNull null]];
            failed = 1;
            continue;
        }
        const char **names = calloc(counters, sizeof(const char *));
        unsigned long long *counts = calloc(counters, sizeof(unsigned long long));
        double **values = calloc(counters, sizeof(double *));
        int okRead = names && counts && values &&
                     getCounterNames(profile, names, 0, counters) &&
                     getCounterCounts(profile, counts, 0, counters) &&
                     getCounterValues(profile, values, 0, counters);

        unsigned long long maxCount = 0, sampleCount = ULLONG_MAX;
        if (okRead) {
            for (unsigned i = 0; i < counters; ++i) {
                if (counts[i] > maxCount) maxCount = counts[i];
                if (counts[i] < sampleCount) sampleCount = counts[i];
            }
        }
        if (!okRead) {
            free(names); free(counts); free(values);
            profileDestroy(profile); parserDestroy(parser);
            [coreResults addObject:[NSNull null]];
            failed = 1;
            continue;
        }

        // Lazily discover all safe derived counters supported by the captured APS_USC tracks once,
        // even on a quiet 1-sample ring so idle snapshots still advertise all 121 counters as 0.
        if (!metricNames) {
            NSMutableSet *captured = [NSMutableSet setWithCapacity:counters + 2];
            for (unsigned i = 0; i < counters; ++i) {
                if (names[i]) [captured addObject:@(names[i])];
            }
            [captured addObject:@"GPUCycles"];
            [captured addObject:@"DeltaSeconds"];

            metricNames = [NSMutableArray array];
            metricNormalized = [NSMutableArray array];
            size_t cap = 256;
            metricIDs = calloc(cap, sizeof(uint64_t));
            for (uint64_t cid = 0; isValid(cid); ++cid) {
                const char *cname = getName(cid);
                if (!cname || !cname[0]) continue;
                if (getIdent(gpu, cname) != cid || !isDerived(cid)) continue;
                if (is_excluded_derived(cname)) continue;
                uint64_t *rawIDs = NULL, rawCount = 0;
                if (!getDeps(gpu, &cid, 1, &rawIDs, &rawCount)) continue;
                BOOL allPresent = (rawCount > 0);
                for (uint64_t j = 0; j < rawCount && allPresent; ++j) {
                    const char *rn = getName(rawIDs[j]);
                    if (!rn || ![captured containsObject:@(rn)]) allPresent = NO;
                }
                free(rawIDs);
                if (!allPresent) continue;
                if (metricCount == cap) {
                    cap *= 2;
                    metricIDs = realloc(metricIDs, cap * sizeof(uint64_t));
                }
                metricIDs[metricCount++] = cid;
                [metricNames addObject:@(cname)];
                [metricNormalized addObject:@(isNormalized(cid) ? YES : NO)];
            }
        }

        if (maxCount <= 1) {
            free(names); free(counts); free(values);
            profileDestroy(profile); parserDestroy(parser);
            [coreResults addObject:@"quiet"];
            continue;
        }

        // Recover native timing (GPUCycles + DeltaSeconds).
        BOOL timingOK = (sampleCount >= 2 && sampleCount <= 1000000);
        uint64_t *cyclesArr = NULL;
        double *secondsArr = NULL;
        if (timingOK) {
            unsigned long long *refs = NULL;
            unsigned long long *ticks = calloc(sampleCount, sizeof(*ticks));
            cyclesArr = calloc(sampleCount, sizeof(*cyclesArr));
            secondsArr = calloc(sampleCount, sizeof(*secondsArr));
            timingOK = ticks && cyclesArr && secondsArr &&
                       getMetadata && interpolate && uscTimestamp && uscCount && uscTimestamps &&
                       getMetadata(profile, &refs, 0, 1) && refs && interpolate(profile, refs, sampleCount, ticks);
            unsigned long long prevCycles = 0, prevNs = 0;
            for (unsigned long long s = 0; timingOK && s < sampleCount; ++s) {
                unsigned long long idx = refs[s] >> 32;
                if (idx >= uscCount(profile)) { timingOK = NO; break; }
                unsigned long long curCycles = uscTimestamp(profile, refs[s]);
                unsigned long long byIdx = 0;
                if (!uscTimestamps(profile, &byIdx, idx, 1) || curCycles != byIdx) { timingOK = NO; break; }
                unsigned long long ns = (unsigned long long)((double)ticks[s] * (125.0 / 3.0));
                if (ns < prevNs) ns = prevNs;
                if (curCycles < prevCycles) { timingOK = NO; break; }
                cyclesArr[s] = curCycles - prevCycles;
                secondsArr[s] = (double)(ns - prevNs) / 1e9;
                prevCycles = curCycles;
                prevNs = ns;
            }
            if (timingOK) {
                cyclesArr[0] = cyclesArr[1];
                secondsArr[0] = secondsArr[1];
                for (unsigned long long s = 0; s < sampleCount; ++s) {
                    if (cyclesArr[s] == 0 || !(secondsArr[s] > 0.0)) { timingOK = NO; break; }
                }
            }
            free(ticks);
        }

        if (!timingOK || metricCount == 0) {
            free(cyclesArr); free(secondsArr);
            free(names); free(counts); free(values);
            profileDestroy(profile); parserDestroy(parser);
            [coreResults addObject:[NSNull null]];
            failed = 1;
            continue;
        }

        // Build input timeseries directly from raw buffers.
        size_t inCap = counters + 2;
        void **inHandles = calloc(inCap, sizeof(void *));
        uint64_t *inIDs = calloc(inCap, sizeof(uint64_t));
        size_t inCount = 0;
        BOOL inputsOK = (inHandles && inIDs);
        for (unsigned i = 0; inputsOK && i < counters; ++i) {
            if (!names[i] || !values[i] || counts[i] < sampleCount) continue;
            uint64_t cid = getIdent(gpu, names[i]);
            if (!isValid(cid)) continue;
            void *ts = tsCreate(1, sampleCount);
            if (!ts) { inputsOK = NO; break; }
            memcpy(tsData(ts), values[i], sampleCount * sizeof(uint64_t));
            inHandles[inCount] = ts;
            inIDs[inCount++] = cid;
        }
        if (inputsOK) {
            void *tsC = tsCreate(1, sampleCount);
            void *tsD = tsCreate(0, sampleCount);
            if (!tsC || !tsD) {
                if (tsC) tsDestroy(tsC);
                if (tsD) tsDestroy(tsD);
                inputsOK = NO;
            } else {
                memcpy(tsData(tsC), cyclesArr, sampleCount * sizeof(uint64_t));
                memcpy(tsData(tsD), secondsArr, sampleCount * sizeof(double));
                inHandles[inCount] = tsC; inIDs[inCount++] = gpuCyclesID;
                inHandles[inCount] = tsD; inIDs[inCount++] = deltaSecID;
            }
        }

        void **outSeries = NULL;
        uint32_t compErr = 0;
        AGXPSScalar numCores = {0, 1.0};
        const char *constName = *numCoresConstPtr;
        bool compOK = inputsOK && computeDerived(gpu, inHandles, inIDs, inCount,
                                                 &numCores, &constName, 1,
                                                 metricIDs, metricCount, &outSeries, &compErr);

        if (compOK && compErr == 0 && outSeries) {
            double dtSum = 0.0;
            for (unsigned long long s = 1; s < sampleCount; ++s) dtSum += secondsArr[s];
            NSMutableArray *means = [NSMutableArray arrayWithCapacity:metricCount];
            NSMutableArray *peaks = [NSMutableArray arrayWithCapacity:metricCount];
            NSMutableArray *mins = [NSMutableArray arrayWithCapacity:metricCount];
            NSMutableArray *maxs = [NSMutableArray arrayWithCapacity:metricCount];
            for (size_t m = 0; m < metricCount; ++m) {
                void *series = outSeries[m];
                if (!series) {
                    [means addObject:[NSNull null]]; [peaks addObject:[NSNull null]];
                    [mins addObject:[NSNull null]]; [maxs addObject:[NSNull null]];
                    continue;
                }
                uint64_t slen = tsLen(series);
                uint32_t dtype = tsDtype(series);
                BOOL okSeries = (slen == sampleCount && slen > 1 && dtSum > 0.0 && (dtype == 0 || dtype == 1));
                double wsum = 0.0, peak = -INFINITY, vmin = INFINITY, vmax = -INFINITY;
                if (okSeries) {
                    if (dtype == 0) {
                        const double *arr = (const double *)tsData(series);
                        for (uint64_t s = 0; s < slen; ++s) {
                            double v = arr[s];
                            if (!isfinite(v)) { okSeries = NO; break; }
                            if (v < vmin) vmin = v;
                            if (v > vmax) vmax = v;
                            if (s > 0) {
                                wsum += v * secondsArr[s];
                                if (v > peak) peak = v;
                            }
                        }
                    } else {
                        const uint64_t *arr = (const uint64_t *)tsData(series);
                        for (uint64_t s = 0; s < slen; ++s) {
                            double v = (double)arr[s];
                            if (v < vmin) vmin = v;
                            if (v > vmax) vmax = v;
                            if (s > 0) {
                                wsum += v * secondsArr[s];
                                if (v > peak) peak = v;
                            }
                        }
                    }
                }
                tsDestroy(series);
                if (okSeries && isfinite(wsum / dtSum) && isfinite(peak)) {
                    [means addObject:@(wsum / dtSum)];
                    [peaks addObject:@(peak)];
                    [mins addObject:@(vmin)];
                    [maxs addObject:@(vmax)];
                } else {
                    [means addObject:[NSNull null]]; [peaks addObject:[NSNull null]];
                    [mins addObject:[NSNull null]]; [maxs addObject:[NSNull null]];
                }
            }
            free(outSeries);
            [coreResults addObject:@{@"means": means, @"peaks": peaks, @"mins": mins, @"maxs": maxs}];
        } else {
            if (outSeries) {
                for (size_t m = 0; m < metricCount; ++m) if (outSeries[m]) tsDestroy(outSeries[m]);
                free(outSeries);
            }
            [coreResults addObject:[NSNull null]];
            failed = 1;
        }

        for (size_t i = 0; i < inCount; ++i) tsDestroy(inHandles[i]);
        free(inHandles); free(inIDs);
        free(cyclesArr); free(secondsArr);
        free(names); free(counts); free(values);
        profileDestroy(profile);
        parserDestroy(parser);
    } }

    free(metricIDs);
    gpuDestroy(gpu);

    NSDictionary *root = @{
        @"metrics": metricNames ?: @[],
        @"normalized": metricNormalized ?: @[],
        @"cores": coreResults,
    };
    NSData *json = [NSJSONSerialization dataWithJSONObject:root options:0 error:NULL];
    if (!json || ![json writeToFile:@(outFile) atomically:YES]) return 2;
    return failed;
} }

int main(int argc, char **argv) { @autoreleasepool {
    if (argc > 5 && strcmp(argv[5], "--derived") == 0) {
        unsigned long long off = strtoull(argv[4], NULL, 0);
        return derive_directory(argv[1], argv[2], argv[3], off);
    }
    BOOL directory = NO;
    if (argc < 4 || ![[NSFileManager defaultManager] fileExistsAtPath:@(argv[2]) isDirectory:&directory] || !directory)
        return dump_ring(argc, argv, nil, nil);
    if (![[NSFileManager defaultManager] createDirectoryAtPath:@(argv[3]) withIntermediateDirectories:YES attributes:nil error:NULL]) return 2;
    id processor = make_processor(argv[1]);
    if (!processor) return 2;
    BOOL minimal = argc > 5 && strcmp(argv[5], "--throughput") == 0;
    NSSet *wanted = minimal ? throughput_tracks(processor) : nil;
    if (minimal && !wanted.count) return 2;
    int failed = 0;
    for (unsigned i = 0; i < 40; i++) { @autoreleasepool {
        NSString *input = [@(argv[2]) stringByAppendingPathComponent:[NSString stringWithFormat:@"ring-%u.bin", i]];
        NSString *output = [@(argv[3]) stringByAppendingPathComponent:[NSString stringWithFormat:@"profile-%u.json", i]];
        if ([[NSData dataWithContentsOfFile:input] length] == 0) continue;
        char *args[] = {argv[0], argv[1], (char *)input.UTF8String, (char *)output.UTF8String, argc > 4 ? argv[4] : (char *)"0"};
        if (dump_ring(5, args, processor, wanted)) failed = 1;
    } }
    return failed;
} }
