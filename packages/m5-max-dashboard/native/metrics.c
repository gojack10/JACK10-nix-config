// Read-only Apple Silicon metrics. Mach + IOKit + IOReport + SMC, no root required.
// Top memory comes from the optional root reader's socket when it is installed.
#include "metrics.h"
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/ps/IOPowerSources.h>
#include <IOKit/ps/IOPSKeys.h>
#include <libproc.h>
#include <mach/mach.h>
#include <mach/host_info.h>
#include <mach/mach_time.h>
#include <mach/vm_statistics.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/un.h>
#include <ctype.h>
#include <math.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define GPU_COUNTERS_IMPLEMENTATION
#include "gpu_counters.h"

static const double gib = 1024.0 * 1024.0 * 1024.0;
static const double mib = 1024.0 * 1024.0;
// Heuristic, not a measurement or attribution to ML. Kept in this one core.
static const double kernel_wired_baseline_gb = 3.4;

typedef struct { char *data; int capacity; int length; } JSON;

static void append(JSON *out, const char *format, ...) {
    if (out->length >= out->capacity - 1) return;
    va_list args;
    va_start(args, format);
    int length = vsnprintf(out->data + out->length, out->capacity - out->length, format, args);
    va_end(args);
    if (length > 0) out->length += length;
}

static void string(JSON *out, const char *value) {
    append(out, "\"");
    for (const unsigned char *p = (const unsigned char *)value; *p; p++) {
        if (*p == '"' || *p == '\\') append(out, "\\%c", *p);
        else if (*p < 32) append(out, "\\u%04x", *p);
        else append(out, "%c", *p);
    }
    append(out, "\"");
}

static void number(JSON *out, double value) {
    if (isfinite(value)) append(out, "%.3f", value);
    else append(out, "null");
}

static void trimmed_copy(const char *src, char *dst, size_t cap) {
    if (!cap) return;
    while (*src && isspace((unsigned char)*src)) src++;
    size_t len = strlen(src);
    while (len > 0 && isspace((unsigned char)src[len - 1])) len--;
    if (len >= cap) len = cap - 1;
    memcpy(dst, src, len);
    dst[len] = '\0';
}

static double dictionary_number(CFDictionaryRef dictionary, CFStringRef key) {
    if (!dictionary) return NAN;
    CFTypeRef value = CFDictionaryGetValue(dictionary, key);
    double result = NAN;
    if (value && CFGetTypeID(value) == CFNumberGetTypeID())
        CFNumberGetValue(value, kCFNumberDoubleType, &result);
    return result;
}

static int dictionary_bool(CFDictionaryRef dictionary, CFStringRef key, int *ok) {
    if (ok) *ok = 0;
    if (!dictionary) return 0;
    CFTypeRef value = CFDictionaryGetValue(dictionary, key);
    if (value && CFGetTypeID(value) == CFBooleanGetTypeID()) {
        if (ok) *ok = 1;
        return CFBooleanGetValue((CFBooleanRef)value) ? 1 : 0;
    }
    return 0;
}

static void field(JSON *out, const char *key, double value) {
    append(out, "\"%s\":", key);
    number(out, value);
}

// For readings whose source resolution is coarser than three decimals.
static void rounded(JSON *out, const char *key, double value, int places) {
    append(out, "\"%s\":", key);
    if (isfinite(value)) append(out, "%.*f", places, value);
    else append(out, "null");
}

static double mach_ticks_to_ns_scale(void) {
    static double scale = 0;
    if (scale == 0) {
        mach_timebase_info_data_t info = {0, 0};
        if (mach_timebase_info(&info) == KERN_SUCCESS && info.denom)
            scale = (double)info.numer / (double)info.denom;
        else
            scale = 125.0 / 3.0;
    }
    return scale;
}

static void append_rusage_v6(JSON *out, int pid) {
    struct rusage_info_v6 ru;
    memset(&ru, 0, sizeof(ru));
    if (proc_pid_rusage(pid, RUSAGE_INFO_V6, (rusage_info_t *)&ru) != 0) return;
    const double tick_ns = mach_ticks_to_ns_scale();
    const double user_s = ru.ri_user_time * tick_ns / 1e9;
    const double sys_s = ru.ri_system_time * tick_ns / 1e9;
    const double total_t = (double)ru.ri_user_time + (double)ru.ri_system_time;
    const double p_t = (double)ru.ri_user_ptime + (double)ru.ri_system_ptime;
    const double ipc = ru.ri_cycles > 0 ? (double)ru.ri_instructions / (double)ru.ri_cycles : NAN;

    append(out, ",\"rusage\":{");
    field(out, "phys_footprint_gb", ru.ri_phys_footprint / gib);
    append(out, ","); field(out, "resident_gb", ru.ri_resident_size / gib);
    append(out, ","); field(out, "wired_gb", ru.ri_wired_size / gib);
    append(out, ","); field(out, "max_footprint_gb", ru.ri_lifetime_max_phys_footprint / gib);
    append(out, ","); rounded(out, "user_s", user_s, 2);
    append(out, ","); rounded(out, "sys_s", sys_s, 2);
    append(out, ","); rounded(out, "runnable_ms", ru.ri_runnable_time * tick_ns / 1e6, 1);
    append(out, ","); field(out, "p_time_share", total_t > 0 ? p_t / total_t : NAN);
    append(out, ","); field(out, "ipc", ipc);
    append(out, ",\"instructions\":%llu,\"cycles\":%llu",
           (unsigned long long)ru.ri_instructions, (unsigned long long)ru.ri_cycles);
    append(out, ",\"pinstructions\":%llu,\"pcycles\":%llu",
           (unsigned long long)ru.ri_pinstructions, (unsigned long long)ru.ri_pcycles);
    append(out, ","); rounded(out, "disk_read_mb", ru.ri_diskio_bytesread / mib, 2);
    append(out, ","); rounded(out, "disk_write_mb", ru.ri_diskio_byteswritten / mib, 2);
    append(out, ","); rounded(out, "logical_write_mb", ru.ri_logical_writes / mib, 2);
    append(out, ",\"pageins\":%llu", (unsigned long long)ru.ri_pageins);
    append(out, ","); rounded(out, "energy_j", ru.ri_energy_nj / 1e9, 3);
    append(out, ","); rounded(out, "penergy_j", ru.ri_penergy_nj / 1e9, 3);
    if (ru.ri_neural_footprint > 0) {
        append(out, ","); field(out, "neural_footprint_gb", ru.ri_neural_footprint / gib);
    }
    struct { const char *name; uint64_t ticks; } qos[] = {
        {"default", ru.ri_cpu_time_qos_default},
        {"maintenance", ru.ri_cpu_time_qos_maintenance},
        {"background", ru.ri_cpu_time_qos_background},
        {"utility", ru.ri_cpu_time_qos_utility},
        {"legacy", ru.ri_cpu_time_qos_legacy},
        {"user_initiated", ru.ri_cpu_time_qos_user_initiated},
        {"user_interactive", ru.ri_cpu_time_qos_user_interactive},
    };
    int qos_count = 0;
    append(out, ",\"qos_ms\":{");
    for (size_t i = 0; i < sizeof(qos) / sizeof(qos[0]); i++) {
        if (!qos[i].ticks) continue;
        if (qos_count++) append(out, ",");
        rounded(out, qos[i].name, qos[i].ticks * tick_ns / 1e6, 1);
    }
    append(out, "}}");
}

// Emit non-zero state residencies (%) for an IOReport format-2 state channel.
static void emit_state_residency_pct(JSON *out, CFDictionaryRef item) {
    const int count = g_ior.state_count(item);
    double total = 0;
    for (int s = 0; s < count; s++) {
        int64_t r = g_ior.residency(item, s);
        if (r > 0) total += (double)r;
    }
    append(out, "{");
    int emitted = 0;
    if (total > 0) {
        for (int s = 0; s < count; s++) {
            int64_t r = g_ior.residency(item, s);
            if (r <= 0) continue;
            char raw[64] = "", key[64] = "";
            ior_str(g_ior.state_name(item, s), raw, sizeof(raw));
            trimmed_copy(raw, key, sizeof(key));
            if (!key[0]) continue;
            if (emitted++) append(out, ",");
            string(out, key);
            append(out, ":%.2f", (double)r * 100.0 / total);
        }
    }
    append(out, "}");
}

// Emit weighted mean (parsed from leading number in bucket label) + non-zero bucket % for PMP0 histograms.
static int emit_numeric_histogram(JSON *out, CFDictionaryRef item, const char *mean_key) {
    const int count = g_ior.state_count(item);
    double total = 0, weighted = 0;
    for (int s = 0; s < count; s++) {
        int64_t r = g_ior.residency(item, s);
        if (r <= 0) continue;
        char raw[64] = "", key[64] = "";
        ior_str(g_ior.state_name(item, s), raw, sizeof(raw));
        trimmed_copy(raw, key, sizeof(key));
        char *end = NULL;
        double v = strtod(key, &end);
        if (end && end != key && isfinite(v)) weighted += (double)r * v;
        total += (double)r;
    }
    if (total <= 0) return 0;
    append(out, "{");
    rounded(out, mean_key, weighted / total, 2);
    append(out, ",\"samples\":%.0f,\"buckets\":", total);
    emit_state_residency_pct(out, item);
    append(out, "}");
    return 1;
}

static void top_memory(JSON *out);

static void memory(JSON *out, int full) {
    static uint64_t prev_vm[13];
    static uint64_t prev_vm_ns;
    host_t host = mach_host_self();
    vm_statistics64_data_t vm = {0};
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    vm_size_t page_size = 0;
    kern_return_t result = host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vm, &count);
    host_page_size(host, &page_size);
    mach_port_deallocate(mach_task_self(), host);
    uint64_t bytes = 0;
    size_t size = sizeof(bytes);
    if (result != KERN_SUCCESS || !page_size || sysctlbyname("hw.memsize", &bytes, &size, NULL, 0)) {
        append(out, "{}");
        return;
    }
    double scale = (double)page_size / gib;
    double total = bytes / gib;
    double free = vm.free_count * scale;
    double inactive = vm.inactive_count * scale;
    double active = vm.active_count * scale;
    double wired = vm.wire_count * scale;
    double compressor = vm.compressor_page_count * scale;
    // free_count already includes speculative pages. Purgeable pages overlap
    // page queues too. Do not add either again to this availability estimate.
    double reclaimable = fmin(total, free + inactive);
    double in_use = fmin(total, active + wired + compressor);
    append(out, "{");
    field(out, "total_gb", total);
    append(out, ","); field(out, "free_gb", free);
    append(out, ","); field(out, "active_gb", active);
    append(out, ","); field(out, "inactive_gb", inactive);
    append(out, ","); field(out, "speculative_gb", vm.speculative_count * scale);
    append(out, ","); field(out, "wired_gb", wired);
    append(out, ","); field(out, "purgeable_gb", vm.purgeable_count * scale);
    append(out, ","); field(out, "compressor_gb", compressor);
    append(out, ","); field(out, "reclaimable_gb", reclaimable);
    append(out, ","); field(out, "in_use_gb", in_use);
    append(out, ","); field(out, "free_pct", total ? reclaimable * 100 / total : NAN);
    append(out, ",\"wired_context\":{");
    field(out, "kernel_baseline_gb", fmin(wired, kernel_wired_baseline_gb));
    append(out, ","); field(out, "other_wired_estimate_gb", fmax(0, wired - kernel_wired_baseline_gb));
    append(out, "}");
    if (full) {
        append(out, ","); field(out, "external_gb", vm.external_page_count * scale);
        append(out, ","); field(out, "internal_gb", vm.internal_page_count * scale);
        append(out, ","); field(out, "compressor_uncompressed_gb",
                                vm.total_uncompressed_pages_in_compressor * scale);
        append(out, ","); field(out, "throttled_gb", vm.throttled_count * scale);
        append(out, ","); field(out, "swapped_gb", vm.swapped_count * scale);
        int32_t memstatus_level = -1;
        size_t msize = sizeof(memstatus_level);
        if (sysctlbyname("kern.memorystatus_level", &memstatus_level, &msize, NULL, 0) == 0)
            append(out, ",\"memorystatus_level_pct\":%d", memstatus_level);
        uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        uint64_t cur[13] = {
            vm.compressions, vm.decompressions, vm.swapins, vm.swapouts,
            vm.pageins, vm.pageouts, vm.faults, vm.cow_faults,
            vm.reactivations, vm.purges, vm.zero_fill_count, vm.lookups, vm.hits
        };
        static const char *vm_keys[13] = {
            "compressions", "decompressions", "swapins", "swapouts",
            "pageins", "pageouts", "faults", "cow_faults",
            "reactivations", "purges", "zero_fills", "lookups", "hits"
        };
        double seconds = prev_vm_ns ? (now_ns - prev_vm_ns) / 1e9 : 0;
        if (prev_vm_ns && seconds > 0 && seconds <= 5.0) {
            append(out, ",\"vm_events\":{");
            rounded(out, "seconds", seconds, 3);
            for (int i = 0; i < 13; i++) {
                uint64_t delta = cur[i] >= prev_vm[i] ? cur[i] - prev_vm[i] : 0;
                append(out, ",\"%s\":%llu", vm_keys[i], (unsigned long long)delta);
            }
            append(out, "}");
        }
        memcpy(prev_vm, cur, sizeof(cur));
        prev_vm_ns = now_ns;
        append(out, ",\"top\":"); top_memory(out);
    }
    append(out, "}");
}

// Null when the root reader is not installed or does not answer.
static void top_memory(JSON *out) {
    char reply[16384];
    size_t length = 0;
    ssize_t received = -1;
    int reader = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un address = {.sun_family = AF_UNIX};
    strlcpy(address.sun_path, M5_MEMORY_READER_SOCKET, sizeof(address.sun_path));
    struct timeval timeout = {0, 500000};
    if (reader >= 0 && setsockopt(reader, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) == 0
        && connect(reader, (struct sockaddr *)&address, sizeof(address)) == 0) {
        while (length < sizeof(reply) - 1
               && (received = read(reader, reply + length, sizeof(reply) - 1 - length)) > 0)
            length += received;
    }
    if (reader >= 0) close(reader);
    if (received != 0) { append(out, "null"); return; }
    reply[length] = '\0';
    append(out, "[");
    int count = 0;
    char *state = NULL;
    for (char *line = strtok_r(reply, "\n", &state); line; line = strtok_r(NULL, "\n", &state)) {
        int pid, offset = 0;
        double bytes;
        if (sscanf(line, "%d %lf %n", &pid, &bytes, &offset) != 2) continue;
        if (count++) append(out, ",");
        append(out, "{\"pid\":%d,\"gb\":", pid);
        number(out, bytes / gib);
        append(out, ",\"name\":"); string(out, line + offset);
        append_rusage_v6(out, pid);
        append(out, "}");
    }
    append(out, "]");
}

static void top_processes(JSON *out) {
    FILE *process = popen("/bin/ps -A -o pid=,pcpu=,comm= -r", "r");
    append(out, "[");
    if (process) {
        char line[4096];
        int count = 0;
        // Drain ps even after collecting six rows, then reap it normally.
        while (fgets(line, sizeof(line), process)) {
            int pid, offset = 0;
            double percent;
            if (count >= 6 || sscanf(line, "%d %lf %n", &pid, &percent, &offset) != 2) continue;
            char *name = line + offset;
            name[strcspn(name, "\r\n")] = '\0';
            char *basename = strrchr(name, '/');
            if (basename) name = basename + 1;
            if (count++) append(out, ",");
            append(out, "{\"pid\":%d,\"cpu\":", pid);
            number(out, percent);
            append(out, ",\"name\":"); string(out, name);
            append_rusage_v6(out, pid);
            append(out, "}");
        }
        pclose(process);
    }
    append(out, "]");
}

#define MAX_CPU_CORES 256

// Match Mach's logical CPU IDs to the device tree, not perflevel array order.
static char cpu_kinds[MAX_CPU_CORES][32];
static char cpu_clusters[MAX_CPU_CORES][16];
static char cpu_ior_channel[MAX_CPU_CORES][16];
static int cpu_ior_cluster_kind[MAX_CPU_CORES];

static void cpu_topology(void) {
    static int loaded = 0;
    if (loaded) return;
    loaded = 1;
    char fastest[32] = "Performance";
    size_t size = sizeof(fastest);
    sysctlbyname("hw.perflevel0.name", fastest, &size, NULL, 0);
    int cluster_seq[8] = {0};
    io_registry_entry_t cpus = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus");
    io_iterator_t children = IO_OBJECT_NULL;
    if (!cpus) return;
    if (IORegistryEntryGetChildIterator(cpus, kIODeviceTreePlane, &children) == KERN_SUCCESS) {
        io_registry_entry_t entry;
        while ((entry = IOIteratorNext(children))) {
            CFMutableDictionaryRef properties = NULL;
            if (IORegistryEntryCreateCFProperties(entry, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS && properties) {
                double identifier = dictionary_number(properties, CFSTR("logical-cpu-id"));
                CFTypeRef type = CFDictionaryGetValue(properties, CFSTR("cluster-type"));
                CFTypeRef cid_ref = CFDictionaryGetValue(properties, CFSTR("cluster-id"));
                int cid = 0;
                if (cid_ref && CFGetTypeID(cid_ref) == CFDataGetTypeID() && CFDataGetLength(cid_ref) >= 4) {
                    uint32_t v = 0;
                    memcpy(&v, CFDataGetBytePtr(cid_ref), 4);
                    cid = (int)v;
                }
                if (isfinite(identifier) && identifier >= 0 && identifier < MAX_CPU_CORES &&
                    type && CFGetTypeID(type) == CFDataGetTypeID() && CFDataGetLength(type) > 0) {
                    int id = (int)identifier;
                    char kind = (char)CFDataGetBytePtr(type)[0];
                    const char *name = kind == 'E' ? "Efficiency" : kind == 'M' ? "Performance"
                        : kind == 'P' ? fastest : "CPU";
                    snprintf(cpu_kinds[id], sizeof(cpu_kinds[0]), "%s", name);
                    int idx = (cid >= 0 && cid < 8) ? cluster_seq[cid]++ : id;
                    if (kind == 'M') {
                        snprintf(cpu_clusters[id], sizeof(cpu_clusters[0]), "MCPU%d", cid);
                        snprintf(cpu_ior_channel[id], sizeof(cpu_ior_channel[0]), "MCPU%d%d", cid, idx);
                        cpu_ior_cluster_kind[id] = cid == 0 ? IOREPORT_CLUSTER_MCPU0 : IOREPORT_CLUSTER_MCPU1;
                    } else if (kind == 'P') {
                        snprintf(cpu_clusters[id], sizeof(cpu_clusters[0]), "PCPU");
                        snprintf(cpu_ior_channel[id], sizeof(cpu_ior_channel[0]), "PCPU%d", idx);
                        cpu_ior_cluster_kind[id] = IOREPORT_CLUSTER_PCPU;
                    } else if (kind == 'E') {
                        snprintf(cpu_clusters[id], sizeof(cpu_clusters[0]), "ECPU");
                        snprintf(cpu_ior_channel[id], sizeof(cpu_ior_channel[0]), "ECPU%d", idx);
                        cpu_ior_cluster_kind[id] = 0;
                    }
                }
                CFRelease(properties);
            }
            IOObjectRelease(entry);
        }
        IOObjectRelease(children);
    }
    IOObjectRelease(cpus);
}

static void emit_cpu_clusters(JSON *out, const ioreport_sample *ior) {
    if (!ior || !ior->fresh || !ior->delta) return;
    CFArrayRef items = CFDictionaryGetValue(ior->delta, CFSTR("IOReportChannels"));
    const CFIndex n = items ? CFArrayGetCount(items) : 0;
    append(out, ",\"clusters\":{");
    int emitted = 0;
    for (CFIndex i = 0; i < n; i++) {
        CFDictionaryRef item = CFArrayGetValueAtIndex(items, i);
        if (!ior_is(g_ior.subgroup(item), "CPU Complex Performance States")) continue;
        char ch[64] = "";
        ior_str(g_ior.channel(item), ch, sizeof(ch));
        int kind = !strcmp(ch, "MCPU0") ? IOREPORT_CLUSTER_MCPU0 :
                   !strcmp(ch, "MCPU1") ? IOREPORT_CLUSTER_MCPU1 :
                   !strcmp(ch, "PCPU")  ? IOREPORT_CLUSTER_PCPU : -1;
        if (kind < 0) continue;
        int tlen = 0;
        const double *table = ior_clock_table(kind, &tlen);
        double mhz = 0, active = 0;
        if (!table || !ior_eval_pstates(item, table, tlen, &mhz, &active)) continue;
        if (emitted++) append(out, ",");
        string(out, ch);
        append(out, ":{");
        field(out, "clock_mhz", active > 0 ? mhz : NAN);
        append(out, ","); field(out, "active_pct", active * 100.0);
        append(out, ",\"pstates\":");
        emit_state_residency_pct(out, item);
        append(out, "}");
    }
    append(out, "}");
}

static void cpu(JSON *out, int full, const ioreport_sample *ior) {
    int cores = 0;
    size_t size = sizeof(cores);
    sysctlbyname("hw.activecpu", &cores, &size, NULL, 0);
    double load[3] = {NAN, NAN, NAN};
    getloadavg(load, 3); // libc decodes the fixed-point vm.loadavg structure.
    char model[256] = "Unknown";
    size = sizeof(model);
    sysctlbyname("hw.model", model, &size, NULL, 0);

    static natural_t previous[MAX_CPU_CORES][CPU_STATE_MAX];
    static natural_t previous_count = 0;
    processor_info_array_t ticks = NULL;
    mach_msg_type_number_t count = 0;
    natural_t cpu_count = 0;
    host_t host = mach_host_self();
    double utilization = NAN, user_pct = NAN, system_pct = NAN, idle_pct = NAN, nice_pct = NAN;
    double per_core[MAX_CPU_CORES], per_user[MAX_CPU_CORES], per_sys[MAX_CPU_CORES],
           per_idle[MAX_CPU_CORES], per_nice[MAX_CPU_CORES];
    for (int i = 0; i < MAX_CPU_CORES; i++)
        per_core[i] = per_user[i] = per_sys[i] = per_idle[i] = per_nice[i] = NAN;
    kern_return_t result = host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &cpu_count, &ticks, &count);
    if (result == KERN_SUCCESS && cpu_count <= MAX_CPU_CORES && count >= cpu_count * CPU_STATE_MAX) {
        uint64_t total = 0, busy = 0, u_tot = 0, s_tot = 0, i_tot = 0, n_tot = 0;
        for (natural_t i = 0; i < cpu_count; i++) {
            uint64_t d[CPU_STATE_MAX] = {0};
            uint64_t core_total = 0;
            for (int state = 0; state < CPU_STATE_MAX; state++) {
                natural_t current = (natural_t)ticks[i * CPU_STATE_MAX + state];
                natural_t delta = current - previous[i][state];
                d[state] = delta;
                core_total += delta;
                previous[i][state] = current;
            }
            uint64_t core_busy = core_total - d[CPU_STATE_IDLE];
            if (previous_count == cpu_count && core_total) {
                per_core[i] = 100.0 * core_busy / core_total;
                per_user[i] = 100.0 * d[CPU_STATE_USER] / core_total;
                per_sys[i] = 100.0 * d[CPU_STATE_SYSTEM] / core_total;
                per_idle[i] = 100.0 * d[CPU_STATE_IDLE] / core_total;
                per_nice[i] = 100.0 * d[CPU_STATE_NICE] / core_total;
            }
            total += core_total;
            busy += core_busy;
            u_tot += d[CPU_STATE_USER];
            s_tot += d[CPU_STATE_SYSTEM];
            i_tot += d[CPU_STATE_IDLE];
            n_tot += d[CPU_STATE_NICE];
        }
        if (previous_count == cpu_count && total) {
            utilization = 100.0 * busy / total;
            user_pct = 100.0 * u_tot / total;
            system_pct = 100.0 * s_tot / total;
            idle_pct = 100.0 * i_tot / total;
            nice_pct = 100.0 * n_tot / total;
        }
        previous_count = cpu_count;
        cores = (int)cpu_count;
    } else {
        previous_count = 0;
    }
    if (ticks) vm_deallocate(mach_task_self(), (vm_address_t)ticks, count * sizeof(integer_t));
    mach_port_deallocate(mach_task_self(), host);
    append(out, "{\"count\":%d,\"model\":", cores); string(out, model);
    append(out, ","); field(out, "utilization", utilization);
    append(out, ","); field(out, "load_avg", load[0]);
    if (full) {
        append(out, ","); field(out, "load_avg_5m", load[1]);
        append(out, ","); field(out, "load_avg_15m", load[2]);
        append(out, ","); field(out, "user_pct", user_pct);
        append(out, ","); field(out, "system_pct", system_pct);
        append(out, ","); field(out, "idle_pct", idle_pct);
        append(out, ","); field(out, "nice_pct", nice_pct);
        cpu_topology();
        append(out, ",\"cores\":[");
        for (int i = 0; i < cores && i < MAX_CPU_CORES; i++) {
            if (i) append(out, ",");
            append(out, "{\"id\":%d,\"kind\":", i);
            string(out, cpu_kinds[i][0] ? cpu_kinds[i] : "CPU");
            if (cpu_clusters[i][0]) {
                append(out, ",\"cluster\":");
                string(out, cpu_clusters[i]);
            }
            append(out, ","); field(out, "utilization", per_core[i]);
            append(out, ","); field(out, "user_pct", per_user[i]);
            append(out, ","); field(out, "system_pct", per_sys[i]);
            append(out, ","); field(out, "idle_pct", per_idle[i]);
            if (isfinite(per_nice[i]) && per_nice[i] > 0) {
                append(out, ","); field(out, "nice_pct", per_nice[i]);
            }
            ioreport_cpu_clock clk;
            if (ioreport_cpu_core_clock(ior, cpu_ior_channel[i], cpu_ior_cluster_kind[i], &clk)) {
                append(out, ","); field(out, "clock_mhz", clk.active_pct > 0 ? clk.mhz : NAN);
                append(out, ","); field(out, "active_pct", clk.active_pct);
            }
            append(out, "}");
        }
        append(out, "]");
        emit_cpu_clusters(out, ior);
    }
    append(out, ",\"top\":");
    if (full) top_processes(out); else append(out, "[]");
    append(out, "}");
}

static void emit_gpu_ioreport_stats(JSON *out, const ioreport_sample *ior) {
    if (!ior || !ior->fresh || !ior->delta) return;
    CFArrayRef items = CFDictionaryGetValue(ior->delta, CFSTR("IOReportChannels"));
    const CFIndex n = items ? CFArrayGetCount(items) : 0;

    // 1. GPUPH P-state residency histogram directly under gpu.pstates
    for (CFIndex i = 0; i < n; i++) {
        CFDictionaryRef item = CFArrayGetValueAtIndex(items, i);
        if (ior_is(g_ior.channel(item), "GPUPH") &&
            ior_is(g_ior.subgroup(item), "GPU Performance States")) {
            append(out, ",\"pstates\":");
            emit_state_residency_pct(out, item);
            break;
        }
    }

    // 2. GPU Stats throttle/power-ctrl/reason/ppm/afr/throttlers/issues under gpu.stats
    append(out, ",\"stats\":{");
    int parts = 0;
    struct { const char *sg; const char *ch; const char *key; } state_map[] = {
        {"CLTM-induced GPU Performance States", "GPU_CLTM", "cltm"},
        {"GPU Power Controller States", "PWRCTRL", "pwrctrl"},
        {"PMU Loop Lost Performance Reason Code States", "PMU_RC", "pmu_rc"},
        {"PPM Target as % of Max GPU Power", "GPU_PPM", "ppm"},
        {"AFR Performance States", "AFRSTATE", "afr"},
    };
    for (size_t k = 0; k < sizeof(state_map) / sizeof(state_map[0]); k++) {
        for (CFIndex i = 0; i < n; i++) {
            CFDictionaryRef item = CFArrayGetValueAtIndex(items, i);
            if (ior_is(g_ior.subgroup(item), state_map[k].sg) &&
                ior_is(g_ior.channel(item), state_map[k].ch)) {
                if (parts++) append(out, ",");
                append(out, "\"%s\":", state_map[k].key);
                emit_state_residency_pct(out, item);
                break;
            }
        }
    }
    if (parts++) append(out, ",");
    append(out, "\"throttlers\":{");
    int tcount = 0;
    for (CFIndex i = 0; i < n; i++) {
        CFDictionaryRef item = CFArrayGetValueAtIndex(items, i);
        char sg[128] = "", raw[128] = "", key[128] = "";
        ior_str(g_ior.subgroup(item), sg, sizeof(sg));
        if (strcmp(sg, "GPU Throttler Counters") &&
            strcmp(sg, "CS Throttler Counters") &&
            strcmp(sg, "UV Warn State")) continue;
        if (g_ior.format(item) != 1) continue;
        int64_t val = g_ior.integer(item, 0);
        if (val == 0) continue;
        ior_str(g_ior.channel(item), raw, sizeof(raw));
        trimmed_copy(raw, key, sizeof(key));
        if (tcount++) append(out, ",");
        string(out, key);
        append(out, ":%lld", (long long)val);
    }
    append(out, "},\"issues\":{");
    int icount = 0;
    for (CFIndex i = 0; i < n; i++) {
        CFDictionaryRef item = CFArrayGetValueAtIndex(items, i);
        if (!ior_is(g_ior.subgroup(item), "Issue Counts") || g_ior.format(item) != 1) continue;
        int64_t val = g_ior.integer(item, 0);
        if (val == 0) continue;
        char raw[128] = "", key[128] = "";
        ior_str(g_ior.channel(item), raw, sizeof(raw));
        trimmed_copy(raw, key, sizeof(key));
        if (icount++) append(out, ",");
        string(out, key);
        append(out, ":%lld", (long long)val);
    }
    append(out, "}}");
}

static void gpu(JSON *out, const ioreport_sample *ior) {
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOAccelerator"));
    CFMutableDictionaryRef properties = NULL;
    if (!service) { append(out, "{}"); return; }
    kern_return_t result = IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0);
    IOObjectRelease(service);
    if (result != KERN_SUCCESS || !properties) { append(out, "{}"); return; }
    CFDictionaryRef stats = CFDictionaryGetValue(properties, CFSTR("PerformanceStatistics"));
    if (!stats || CFGetTypeID(stats) != CFDictionaryGetTypeID()) stats = properties;
    char model[256] = "Apple GPU";
    CFTypeRef name = CFDictionaryGetValue(properties, CFSTR("model"));
    if (name && CFGetTypeID(name) == CFStringGetTypeID())
        CFStringGetCString(name, model, sizeof(model), kCFStringEncodingUTF8);
    append(out, "{\"model\":"); string(out, model);
    append(out, ","); field(out, "core_count", dictionary_number(properties, CFSTR("gpu-core-count")));
    append(out, ","); field(out, "utilization", dictionary_number(stats, CFSTR("Device Utilization %")));
    append(out, ","); field(out, "renderer_util", dictionary_number(stats, CFSTR("Renderer Utilization %")));
    append(out, ","); field(out, "tiler_util", dictionary_number(stats, CFSTR("Tiler Utilization %")));
    append(out, ","); field(out, "alloc_sys_mem_gb", dictionary_number(stats, CFSTR("Alloc system memory")) / gib);
    append(out, ","); field(out, "in_use_sys_mem_gb", dictionary_number(stats, CFSTR("In use system memory")) / gib);
    append(out, ","); field(out, "in_use_driver_mem_gb", dictionary_number(stats, CFSTR("In use system memory (driver)")) / gib);
    append(out, ","); field(out, "alloc_pb_mb", dictionary_number(stats, CFSTR("Allocated PB Size")) / mib);
    append(out, ","); field(out, "tiled_scene_mb", dictionary_number(stats, CFSTR("TiledSceneBytes")) / mib);
    append(out, ","); rounded(out, "split_scene_count", dictionary_number(stats, CFSTR("SplitSceneCount")), 0);
    append(out, ","); rounded(out, "recovery_count", dictionary_number(stats, CFSTR("recoveryCount")), 0);
    double last_rec = dictionary_number(stats, CFSTR("lastRecoveryTime"));
    if (isfinite(last_rec) && last_rec > 0) {
        append(out, ","); rounded(out, "last_recovery_time", last_rec, 0);
    }
    CFTypeRef pm = CFDictionaryGetValue(properties, CFSTR("IOPowerManagement"));
    if (pm && CFGetTypeID(pm) == CFDictionaryGetTypeID()) {
        double pstate = dictionary_number((CFDictionaryRef)pm, CFSTR("CurrentPowerState"));
        if (isfinite(pstate)) { append(out, ","); rounded(out, "power_state", pstate, 0); }
    }
    CFTypeRef sched = CFDictionaryGetValue(properties, CFSTR("SchedulerState"));
    if (sched && CFGetTypeID(sched) == CFDictionaryGetTypeID()) {
        CFTypeRef busy = CFDictionaryGetValue((CFDictionaryRef)sched, CFSTR("BusyWorkQueues"));
        if (busy && CFGetTypeID(busy) == CFArrayGetTypeID())
            append(out, ",\"busy_work_queues\":%ld", (long)CFArrayGetCount((CFArrayRef)busy));
    }
    const int fresh = ior && ior->fresh;
    append(out, ","); field(out, "clock_mhz", fresh && ior->active > 0 ? ior->mhz : NAN);
    append(out, ","); field(out, "active_pct", fresh ? ior->active * 100 : NAN);
    append(out, ","); field(out, "power_watts", fresh && ior->watts >= 0 ? ior->watts : NAN);
    emit_gpu_ioreport_stats(out, ior);
    append(out, "}");
    CFRelease(properties);
}

// Internal SSD traffic from IOBlockStorageDriver's cumulative counters, as
// iostat reads them: the driver above the embedded NVMe device, so mounted disk
// images are not counted twice. Rates cover the time since the previous full
// sample; a gap over 5 s restarts.
static int64_t ssd_counter(CFDictionaryRef stats, CFStringRef key) {
    CFTypeRef value = stats ? CFDictionaryGetValue(stats, key) : NULL;
    int64_t result = -1;
    if (value && CFGetTypeID(value) == CFNumberGetTypeID())
        CFNumberGetValue(value, kCFNumberSInt64Type, &result);
    return result;
}

static void emit_ssd_ioreport(JSON *out, const ioreport_sample *ior) {
    if (!ior || !ior->fresh || !ior->delta) return;
    CFArrayRef items = CFDictionaryGetValue(ior->delta, CFSTR("IOReportChannels"));
    const CFIndex n = items ? CFArrayGetCount(items) : 0;

    for (CFIndex i = 0; i < n; i++) {
        CFDictionaryRef item = CFArrayGetValueAtIndex(items, i);
        if (ior_is(g_ior.group(item), "NVMe") && ior_is(g_ior.channel(item), "NVMe Power States")) {
            append(out, ",\"nvme_power\":");
            emit_state_residency_pct(out, item);
            break;
        }
    }

    append(out, ",\"nvme_throttle\":{");
    int tcount = 0;
    for (CFIndex i = 0; i < n; i++) {
        CFDictionaryRef item = CFArrayGetValueAtIndex(items, i);
        if (!ior_is(g_ior.group(item), "NVMe") || !ior_is(g_ior.subgroup(item), "Time weighted throttle statistics") ||
            g_ior.format(item) != 1) continue;
        int64_t val = g_ior.integer(item, 0);
        char raw[128] = "", key[128] = "";
        ior_str(g_ior.channel(item), raw, sizeof(raw));
        trimmed_copy(raw, key, sizeof(key));
        if (val == 0 && strcmp(key, "Total time elapsed") != 0) continue;
        if (tcount++) append(out, ",");
        string(out, key);
        append(out, ":%lld", (long long)val);
    }
    if (ior->current) {
        CFArrayRef cur_items = CFDictionaryGetValue(ior->current, CFSTR("IOReportChannels"));
        const CFIndex cn = cur_items ? CFArrayGetCount(cur_items) : 0;
        for (CFIndex i = 0; i < cn; i++) {
            CFDictionaryRef item = CFArrayGetValueAtIndex(cur_items, i);
            if (!ior_is(g_ior.group(item), "NVMe") || !ior_is(g_ior.subgroup(item), "BW Limits") ||
                g_ior.format(item) != 1) continue;
            int64_t val = g_ior.integer(item, 0);
            char raw[128] = "", key[128] = "";
            ior_str(g_ior.channel(item), raw, sizeof(raw));
            trimmed_copy(raw, key, sizeof(key));
            if (tcount++) append(out, ",");
            string(out, key);
            append(out, ":%lld", (long long)val);
        }
    }
    append(out, "},\"ans2_bw_gb_s\":{");
    int acount = 0;
    for (CFIndex i = 0; i < n; i++) {
        CFDictionaryRef item = CFArrayGetValueAtIndex(items, i);
        if (!ior_is(g_ior.group(item), "ANS2") || !ior_is(g_ior.subgroup(item), "BW Monitor") ||
            g_ior.format(item) != 1) continue;
        int64_t val = g_ior.integer(item, 0);
        if (val <= 0) continue;
        char raw[128] = "", key[128] = "", unit[32] = "";
        ior_str(g_ior.channel(item), raw, sizeof(raw));
        trimmed_copy(raw, key, sizeof(key));
        ior_str(g_ior.unit(item), unit, sizeof(unit));
        if (acount++) append(out, ",");
        string(out, key);
        if (!strcmp(unit, "B"))
            append(out, ":%.4f", (double)val / ior->seconds / 1e9);
        else
            append(out, ":%lld", (long long)val);
    }
    append(out, "}");

    // ANS2 MSP0..3 flash temperatures are instantaneous gauges (read from current, not delta).
    if (ior->current) {
        CFArrayRef cur_items = CFDictionaryGetValue(ior->current, CFSTR("IOReportChannels"));
        const CFIndex cn = cur_items ? CFArrayGetCount(cur_items) : 0;
        int msp_any = 0;
        for (CFIndex i = 0; i < cn; i++) {
            CFDictionaryRef item = CFArrayGetValueAtIndex(cur_items, i);
            if (!ior_is(g_ior.group(item), "ANS2") || g_ior.format(item) != 1) continue;
            char sg[32] = "";
            ior_str(g_ior.subgroup(item), sg, sizeof(sg));
            if (strncmp(sg, "MSP", 3) != 0) continue;
            int64_t val = g_ior.integer(item, 0);
            if (val <= 0) continue;
            if (!msp_any) append(out, ",\"ans2_temps\":{");
            else append(out, ",");
            msp_any = 1;
            string(out, sg);
            append(out, ":%lld", (long long)val);
        }
        if (msp_any) append(out, "}");
    }
}

static void ssd(JSON *out, const ioreport_sample *ior) {
    static int64_t previous[12];
    static uint64_t previous_ns;
    int64_t now[12];
    for (int i = 0; i < 12; i++) now[i] = -1;
    io_iterator_t it;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &it) == KERN_SUCCESS) {
        io_object_t driver;
        while ((driver = IOIteratorNext(it))) {
            io_registry_entry_t device = 0;
            if (now[0] < 0 && IORegistryEntryGetParentEntry(driver, kIOServicePlane, &device) == KERN_SUCCESS &&
                IOObjectConformsTo(device, "IOEmbeddedNVMeBlockDevice")) {
                CFTypeRef stats = IORegistryEntryCreateCFProperty(driver, CFSTR("Statistics"), kCFAllocatorDefault, 0);
                if (stats && CFGetTypeID(stats) == CFDictionaryGetTypeID()) {
                    now[0] = ssd_counter(stats, CFSTR("Bytes (Read)"));
                    now[1] = ssd_counter(stats, CFSTR("Bytes (Write)"));
                    now[2] = ssd_counter(stats, CFSTR("Operations (Read)"));
                    now[3] = ssd_counter(stats, CFSTR("Operations (Write)"));
                    now[4] = ssd_counter(stats, CFSTR("Total Time (Read)"));
                    now[5] = ssd_counter(stats, CFSTR("Total Time (Write)"));
                    now[6] = ssd_counter(stats, CFSTR("Latency Time (Read)"));
                    now[7] = ssd_counter(stats, CFSTR("Latency Time (Write)"));
                    now[8] = ssd_counter(stats, CFSTR("Errors (Read)"));
                    now[9] = ssd_counter(stats, CFSTR("Errors (Write)"));
                    now[10] = ssd_counter(stats, CFSTR("Retries (Read)"));
                    now[11] = ssd_counter(stats, CFSTR("Retries (Write)"));
                }
                if (stats) CFRelease(stats);
            }
            if (device) IOObjectRelease(device);
            IOObjectRelease(driver);
        }
        IOObjectRelease(it);
    }
    const uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    const double seconds = previous_ns ? (now_ns - previous_ns) / 1e9 : 0;
    const int fresh = now[0] >= 0 && previous_ns && seconds > 0 && seconds <= 5 && previous[0] >= 0;
    double d[8];
    for (int i = 0; i < 8; i++)
        d[i] = fresh && now[i] >= 0 && previous[i] >= 0 && now[i] >= previous[i]
            ? (double)(now[i] - previous[i]) : NAN;
    append(out, "{"); field(out, "read_gb_s", d[0] / seconds / 1e9);
    append(out, ","); field(out, "write_gb_s", d[1] / seconds / 1e9);
    append(out, ","); field(out, "read_ops_s", d[2] / seconds);
    append(out, ","); field(out, "write_ops_s", d[3] / seconds);
    append(out, ","); field(out, "read_ms_avg", d[2] > 0 ? d[4] / d[2] / 1e6 : NAN);
    append(out, ","); field(out, "write_ms_avg", d[3] > 0 ? d[5] / d[3] / 1e6 : NAN);
    if (d[2] > 0 && d[6] > 0) { append(out, ","); field(out, "read_latency_ms_avg", d[6] / d[2] / 1e6); }
    if (d[3] > 0 && d[7] > 0) { append(out, ","); field(out, "write_latency_ms_avg", d[7] / d[3] / 1e6); }
    if (now[8] >= 0) append(out, ",\"read_errors\":%lld", (long long)now[8]);
    if (now[9] >= 0) append(out, ",\"write_errors\":%lld", (long long)now[9]);
    if (now[10] >= 0) append(out, ",\"read_retries\":%lld", (long long)now[10]);
    if (now[11] >= 0) append(out, ",\"write_retries\":%lld", (long long)now[11]);
    emit_ssd_ioreport(out, ior);
    append(out, "}");
    memcpy(previous, now, sizeof(previous));
    previous_ns = now_ns;
}

static void soc_pmp(JSON *out, const ioreport_sample *ior) {
    append(out, "{");
    if (!ior || !ior->fresh || !ior->delta) { append(out, "}"); return; }
    CFArrayRef items = CFDictionaryGetValue(ior->delta, CFSTR("IOReportChannels"));
    const CFIndex n = items ? CFArrayGetCount(items) : 0;
    int sections = 0;

    // 1. AGX Mem Latency & #Mem Trans
    for (CFIndex i = 0; i < n; i++) {
        CFDictionaryRef item = CFArrayGetValueAtIndex(items, i);
        if (!ior_is(g_ior.group(item), "PMP0") || !ior_is(g_ior.subgroup(item), "AGX")) continue;
        if (ior_is(g_ior.channel(item), "Mem Latency")) {
            int save = out->length;
            if (sections) append(out, ",");
            append(out, "\"agx_mem_latency\":");
            if (emit_numeric_histogram(out, item, "mean_cyc")) sections++;
            else out->length = save;
        } else if (ior_is(g_ior.channel(item), "#Mem Trans")) {
            int save = out->length;
            if (sections) append(out, ",");
            append(out, "\"agx_mem_trans\":");
            if (emit_numeric_histogram(out, item, "mean")) sections++;
            else out->length = save;
        }
    }

    // 2. CPU cluster M$ Stall, DRAM Stall, Core Block Slot
    const char *clusters[3] = {"MACC0", "MACC1", "PACC"};
    int stalls_save = out->length;
    if (sections) append(out, ",");
    append(out, "\"cpu_stalls\":{");
    int c_emitted = 0;
    for (int c = 0; c < 3; c++) {
        int c_save = out->length;
        if (c_emitted) append(out, ",");
        append(out, "\"%s\":{", clusters[c]);
        int m_emitted = 0;
        for (CFIndex i = 0; i < n; i++) {
            CFDictionaryRef item = CFArrayGetValueAtIndex(items, i);
            if (!ior_is(g_ior.group(item), "PMP0") || !ior_is(g_ior.subgroup(item), clusters[c])) continue;
            char ch[64] = "";
            ior_str(g_ior.channel(item), ch, sizeof(ch));
            const char *mkey = !strcmp(ch, "M$ Stall") ? "mcache_stall_pct" :
                               !strcmp(ch, "DRAM Stall") ? "dram_stall_pct" :
                               !strcmp(ch, "Core Block Slot") ? "core_block_slot_pct" : NULL;
            if (!mkey) continue;
            int m_save = out->length;
            if (m_emitted) append(out, ",");
            append(out, "\"%s\":", mkey);
            if (emit_numeric_histogram(out, item, "mean_pct")) m_emitted++;
            else out->length = m_save;
        }
        if (m_emitted) { append(out, "}"); c_emitted++; }
        else out->length = c_save;
    }
    if (c_emitted) { append(out, "}"); sections++; }
    else out->length = stalls_save;

    // 3. PMC DCS Floor (F1..F8 residency per requester)
    int floor_save = out->length;
    if (sections) append(out, ",");
    append(out, "\"dcs_floor\":{");
    int f_emitted = 0;
    for (CFIndex i = 0; i < n; i++) {
        CFDictionaryRef item = CFArrayGetValueAtIndex(items, i);
        if (!ior_is(g_ior.group(item), "PMP0") || !ior_is(g_ior.subgroup(item), "PMC DCS Floor")) continue;
        char raw[64] = "", key[64] = "";
        ior_str(g_ior.channel(item), raw, sizeof(raw));
        trimmed_copy(raw, key, sizeof(key));
        if (!key[0]) continue;
        if (f_emitted++) append(out, ",");
        string(out, key);
        append(out, ":");
        emit_state_residency_pct(out, item);
    }
    if (f_emitted) { append(out, "}"); sections++; }
    else out->length = floor_save;

    // 4. Fast-Die CE (only non-empty)
    int fd_save = out->length;
    if (sections) append(out, ",");
    append(out, "\"fast_die_ce\":{");
    int fd_emitted = 0;
    for (CFIndex i = 0; i < n; i++) {
        CFDictionaryRef item = CFArrayGetValueAtIndex(items, i);
        if (!ior_is(g_ior.group(item), "PMP0") || !ior_is(g_ior.subgroup(item), "Fast-Die CE")) continue;
        const int cnt = g_ior.state_count(item);
        int64_t sum = 0;
        for (int s = 0; s < cnt; s++) sum += g_ior.residency(item, s);
        if (sum <= 0) continue;
        char raw[64] = "", key[64] = "";
        ior_str(g_ior.channel(item), raw, sizeof(raw));
        trimmed_copy(raw, key, sizeof(key));
        if (fd_emitted++) append(out, ",");
        string(out, key);
        append(out, ":");
        emit_state_residency_pct(out, item);
    }
    if (fd_emitted) { append(out, "}"); sections++; }
    else out->length = fd_save;

    // 5. DSID Stats (only non-zero)
    int dsid_save = out->length;
    if (sections) append(out, ",");
    append(out, "\"dsid\":{");
    int ds_emitted = 0;
    for (CFIndex i = 0; i < n; i++) {
        CFDictionaryRef item = CFArrayGetValueAtIndex(items, i);
        if (!ior_is(g_ior.group(item), "PMP0") || !ior_is(g_ior.subgroup(item), "DSID Stats") ||
            g_ior.format(item) != 1) continue;
        int64_t val = g_ior.integer(item, 0);
        if (val <= 0) continue;
        char raw[64] = "", key[64] = "";
        ior_str(g_ior.channel(item), raw, sizeof(raw));
        trimmed_copy(raw, key, sizeof(key));
        if (ds_emitted++) append(out, ",");
        string(out, key);
        append(out, ":%lld", (long long)val);
    }
    if (ds_emitted) { append(out, "}"); sections++; }
    else out->length = dsid_save;

    append(out, "}");
}

// Natural 80-byte alignment required by AppleSMC. Never pack this structure.
typedef struct {
    uint32_t key;
    uint8_t vers_major, vers_minor, vers_build, vers_reserved;
    uint16_t vers_release;
    uint16_t limit_version, limit_length;
    uint32_t cpu_limit, gpu_limit, memory_limit;
    uint32_t data_size, data_type;
    uint8_t attributes, pad1;
    uint16_t padding;
    uint8_t result, status, command, pad2;
    uint32_t data32;
    uint8_t bytes[32];
} SMCKeyData;

static io_connect_t smc_connection;

static double smc_read(const char *key) {
    if (!smc_connection) {
        io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
        if (!service) return NAN;
        kern_return_t result = IOServiceOpen(service, mach_task_self(), 0, &smc_connection);
        IOObjectRelease(service);
        if (result != KERN_SUCCESS) { smc_connection = 0; return NAN; }
    }
    SMCKeyData in = {0}, out = {0};
    in.key = ((uint32_t)(uint8_t)key[0] << 24) | ((uint32_t)(uint8_t)key[1] << 16)
           | ((uint32_t)(uint8_t)key[2] << 8) | (uint8_t)key[3];
    in.command = 9; // Read key info.
    size_t size = sizeof(out);
    if (IOConnectCallStructMethod(smc_connection, 2, &in, sizeof(in), &out, &size) != KERN_SUCCESS
        || out.result || !out.data_size || out.data_size > sizeof(out.bytes)) return NAN;
    uint32_t type = out.data_type;
    in.data_size = out.data_size;
    in.command = 5; // Read bytes.
    memset(&out, 0, sizeof(out));
    size = sizeof(out);
    if (IOConnectCallStructMethod(smc_connection, 2, &in, sizeof(in), &out, &size) != KERN_SUCCESS
        || out.result) return NAN;
    const uint8_t *bytes = out.bytes;
    uint32_t word = ((uint32_t)bytes[0] << 8) | bytes[1];
    switch (type) {
        case 'ui8 ': return bytes[0];
        case 'ui16': return word;
        case 'ui32': return ((uint32_t)bytes[0] << 24) | ((uint32_t)bytes[1] << 16)
                          | ((uint32_t)bytes[2] << 8) | bytes[3];
        case 'si32': { int32_t value; memcpy(&value, bytes, sizeof(value)); return value; }
        case 'sp78': return (int16_t)word / 256.0;
        case 'sp87': return (int16_t)word / 128.0;
        case 'sp96': return (int16_t)word / 64.0;
        case 'sp4b': return (int16_t)word / 2048.0;
        case 'sp5a': return (int16_t)word / 1024.0;
        case 'sp69': return (int16_t)word / 512.0;
        case 'sp1e': return (int16_t)word / 16384.0;
        case 'sp3c': return (int16_t)word / 4096.0;
        case 'fpe2': return word / 4.0;
        case 'flt ': { float value; memcpy(&value, bytes, sizeof(value)); return value; }
        default: return NAN;
    }
}

// M5 Max sensor groups from the original dashboard's SMC scan.
static const char *cpu_keys[] = {
    "Tp00", "Tp04", "Tp08", "Tp0C", "Tp0G", "Tp0K", "Tp0O", "Tp0R",
    "Tp0U", "Tp0X", "Tp0a", "Tp0d", "Tp0g", "Tp0j", "Tp0m", "Tp0p",
    "Tp0u", "Tp0y", "Tp1E", "Tp1I", "Tp1Q", "Tp1U", "Tp1g", NULL
};
static const char *gpu_keys[] = {
    "Tg0U", "Tg0X", "Tg0d", "Tg0g", "Tg0j", "Tg12", "Tg16", "Tg1I",
    "Tg1M", "Tg1Q", "Tg1U", "Tg1Y", "Tg1c", "Tg1k", "Tg1o", "Tg1x",
    "Tg29", "Tg2D", "Tg2P", "Tg2T", "Tg2X", "Tg2b", "Tg2f", "Tg2j",
    "Tg2n", "Tg2r", "Tg3B", "Tg3F", "Tg3R", "Tg3V", "Tg3Z", "Tg3d",
    "Tg3h", "Tg3l", "Tg3t", "Tg3x", "Tg43", "Tg4D", "Tg4G", "Tg4P",
    "Tg4S", "Tg4V", "Tg4Y", "Tg4b", "Tg4e", "Tg4h", "Tg4k", "Tg50",
    "Tg53", "Tg5C", "Tg5F", "Tg5I", "Tg5L", "Tg5O", "Tg5R", "Tg5Y",
    "Tg5b", "Tg5h", "Tg5q", "Tg5t", "Tg63", "Tg66", "Tg69", "Tg6C",
    "Tg6F", "Tg6I", "Tg6L", "Tg6O", "Tg6e", "Tg6h", "Tg6q", "Tg6t",
    "Tg6w", "Tg70", "Tg73", "Tg76", "Tg7C", "Tg7F", "Tg7L", NULL
};
static const char *memory_keys[] = {
    "Tm00", "Tm04", "Tm08", "Tm0C", "Tm0G", "Tm0K", "Tm0O", "Tm0R",
    "Tm0U", "Tm0X", "Tm0a", "Tm0d", "Tm0g", "Tm0j", "Tm0m", "Tm0p",
    "Tm0u", "Tm0y", "Tm1E", "Tm1I", "Tm1M", "Tm1Q", "Tm1U", "Tm1Y",
    "Tm1c", "Tm1g", "Tm1k", "Tm1o", "Tm1s", "Tm1x", "Tm21", "Tm25",
    "Tm29", "Tm2D", "Tm2H", "Tm2L", "Tm2P", "Tm2T", "Tm2j", "Tm2n", NULL
};

// Readings outside the three die groups above, reported one by one under
// their SMC keys: battery (TB), palm rest (Ts0P, Ts1P), enclosure airflow
// (Ta), storage (TH, TN), display (TD), regulators, the firmware's own
// virtual sensors (TV) and its maxima over the port and display arrays
// (TPDX, TRDX, TUDX, TDVx). Apple documents none of these names.
static const char *sensor_keys[] = {
    "TAOL", "TB0T", "TB1T", "TB2T", "TCDX", "TCHP", "TCMb", "TDBP",
    "TDCR", "TDEC", "TDEL", "TDER", "TDTP", "TDVx", "TDeL", "TDeR",
    "TH0a", "TH0b", "TH0x", "TMVR", "TN00", "TN01", "TN02", "TN03",
    "TPDX", "TPMP", "TPSP", "TRDX", "TSVR", "TSWR", "TSXR", "TUDX",
    "TVA0", "TVD0", "TVDA", "TVDG", "TVDM", "TVDP", "TVDc", "TVMD",
    "TVMR", "TVMX", "TVMr", "TVNN", "TVS0", "TVSx", "TVV0", "TVmS",
    "TVms", "TW0P", "TaLP", "TaLT", "TaLW", "TaRF", "TaRT", "TaRW",
    "TaTP", "Ts00", "Ts04", "Ts08", "Ts0C", "Ts0G", "Ts0K", "Ts0O",
    "Ts0P", "Ts0R", "Ts0U", "Ts0X", "Ts0a", "Ts0d", "Ts0g", "Ts1P", NULL
};

static double thermal_peaks[4] = {NAN, NAN, NAN, NAN};

static void temperature_group(JSON *out, const char *name, const char **keys, int index) {
    double sum = 0, hottest = NAN;
    double values[128];
    int valid[128];
    int total = 0, count = 0;
    for (int i = 0; keys[i] && i < 128; i++) {
        double value = smc_read(keys[i]);
        values[i] = value;
        if (isfinite(value) && value > 0 && value < 150) {
            valid[i] = 1;
            sum += value;
            count++;
            if (!isfinite(hottest) || value > hottest) hottest = value;
        } else {
            valid[i] = 0;
        }
        total = i + 1;
    }
    if (isfinite(hottest) && (!isfinite(thermal_peaks[index]) || hottest > thermal_peaks[index]))
        thermal_peaks[index] = hottest;
    // Keep the original average in JSON, but never relabel it as "current".
    append(out, "\"%s_avg\":", name); number(out, count ? sum / count : NAN);
    append(out, ",\"%s_max\":", name); number(out, hottest);
    append(out, ",\"%s_peak\":", name); number(out, thermal_peaks[index]);
    append(out, ",\"%s_count\":%d", name, count);
    append(out, ",\"%s_sensors\":{", name);
    for (int i = 0, emitted = 0; i < total; i++) {
        if (!valid[i]) continue;
        if (emitted++) append(out, ",");
        rounded(out, keys[i], values[i], 1);
    }
    append(out, "}");
}

static void thermals(JSON *out, CFDictionaryRef battery_gauge) {
    append(out, "{"); temperature_group(out, "cpu", cpu_keys, 0);
    append(out, ","); temperature_group(out, "gpu", gpu_keys, 1);
    append(out, ","); temperature_group(out, "mem", memory_keys, 2);
    double soc = smc_read("TS0P");
    if (isfinite(soc) && (soc <= 0 || soc > 150)) soc = NAN;
    if (isfinite(soc) && (!isfinite(thermal_peaks[3]) || soc > thermal_peaks[3])) thermal_peaks[3] = soc;
    append(out, ","); field(out, "soc", soc);
    append(out, ","); field(out, "soc_peak", thermal_peaks[3]);
    // The battery gauge reports hundredths of a degree.
    append(out, ","); rounded(out, "battery", dictionary_number(battery_gauge, CFSTR("Temperature")) / 100, 2);
    append(out, ","); rounded(out, "battery_virtual", dictionary_number(battery_gauge, CFSTR("VirtualTemperature")) / 100, 2);
    append(out, ",\"sensors\":{");
    for (int i = 0, count = 0; sensor_keys[i]; i++) {
        double value = smc_read(sensor_keys[i]);
        if (!isfinite(value) || value <= 0 || value >= 150) continue;
        if (count++) append(out, ",");
        rounded(out, sensor_keys[i], value, 1);
    }
    append(out, "}}");
}

static void fans(JSON *out) {
    double reading = smc_read("FNum");
    int count = isfinite(reading) ? (int)reading : 0;
    if (count < 0) count = 0;
    if (count > 4) count = 4;
    append(out, "{\"count\":%d", count);
    for (int i = 0; i < count; i++) {
        char key[8];
        append(out, ",\"F%d\":{", i);
        snprintf(key, sizeof(key), "F%dAc", i); field(out, "rpm", smc_read(key));
        snprintf(key, sizeof(key), "F%dMn", i); append(out, ","); field(out, "min", smc_read(key));
        snprintf(key, sizeof(key), "F%dMx", i); append(out, ","); field(out, "max", smc_read(key));
        snprintf(key, sizeof(key), "F%dmd", i);
        double mode = smc_read(key);
        append(out, ",\"mode\":%s,", mode == 0 ? "\"auto\"" : mode == 1 ? "\"manual\"" : "null");
        rounded(out, "mode_raw", mode, 0);
        snprintf(key, sizeof(key), "F%dTg", i); append(out, ","); rounded(out, "target_rpm", smc_read(key), 0);
        snprintf(key, sizeof(key), "F%dDc", i); append(out, ","); rounded(out, "duty_pct", smc_read(key) * 100, 1);
        append(out, "}");
    }
    // The firmware's fan-control keys as read. fc0T is the speed it asks for:
    // 5,349 under a 4,500 rpm manual target on a heat-soaked chassis, 0 on a cool one.
    append(out, ",\"firmware\":{"); field(out, "fc0T", smc_read("fc0T"));
    append(out, ","); field(out, "fc0S", smc_read("fc0S"));
    append(out, ","); field(out, "fcB0", smc_read("fcB0"));
    append(out, ","); field(out, "fcB1", smc_read("fcB1"));
    append(out, "}}");
}

// IOKit exports this without a public header. pmset reads the same settings.
extern CFDictionaryRef IOPMCopyActivePMPreferences(void);

static int is_always_emitted_rail(const char *name) {
    static const char *core[] = {
        "CPU Energy", "PCPU", "MCPU0", "MCPU1", "GPU", "GPU Energy",
        "AFR", "ANE", "DRAM", "DCS", "AMCC", "FAB", "DISP", NULL
    };
    for (int i = 0; core[i]; i++) if (!strcmp(name, core[i])) return 1;
    return 0;
}

static void emit_power_ioreport(JSON *out, const ioreport_sample *ior) {
    if (!ior || !ior->fresh || !ior->delta) return;
    CFArrayRef items = CFDictionaryGetValue(ior->delta, CFSTR("IOReportChannels"));
    const CFIndex n = items ? CFArrayGetCount(items) : 0;

    // 1. Energy Model macro rails in Watts
    append(out, ",\"rails_watts\":{");
    int rcount = 0;
    for (CFIndex i = 0; i < n; i++) {
        CFDictionaryRef item = CFArrayGetValueAtIndex(items, i);
        if (!ior_is(g_ior.group(item), "Energy Model") || g_ior.format(item) != 1) continue;
        char ch[96] = "", unit[32] = "";
        ior_str(g_ior.channel(item), ch, sizeof(ch));
        ior_str(g_ior.unit(item), unit, sizeof(unit));
        double scale = !strcmp(unit, "mJ") ? 1e-3 :
                       !strcmp(unit, "uJ") ? 1e-6 :
                       !strcmp(unit, "nJ") ? 1e-9 : 0;
        if (!scale) continue;
        int64_t raw = g_ior.integer(item, 0);
        if (raw <= 0 && !is_always_emitted_rail(ch)) continue;
        double watts = (double)raw * scale / ior->seconds;
        if (rcount++) append(out, ",");
        string(out, ch);
        append(out, ":%.3f", watts);
    }
    append(out, "},\"ppm\":{");
    int pcount = 0;
    for (CFIndex i = 0; i < n; i++) {
        CFDictionaryRef item = CFArrayGetValueAtIndex(items, i);
        if (!ior_is(g_ior.group(item), "PPM Stats") || g_ior.format(item) != 2) continue;
        char ch[64] = "";
        ior_str(g_ior.channel(item), ch, sizeof(ch));
        if (!ch[0] || !strcmp(ch, "LanesEng")) continue;
        if (pcount++) append(out, ",");
        string(out, ch);
        append(out, ":");
        emit_state_residency_pct(out, item);
    }
    append(out, "}");
}

// pmset's powermode for the source now supplying power. powerd stores all
// three modes under LowPowerMode: 0 automatic, 1 low power, 2 high power.
static void read_pm_modes(CFTypeRef sources, double *out_mode, double *out_high_power) {
    *out_mode = NAN;
    *out_high_power = NAN;
    CFDictionaryRef preferences = IOPMCopyActivePMPreferences();
    CFStringRef source = sources ? IOPSGetProvidingPowerSourceType(sources) : NULL;
    CFTypeRef settings = preferences && source ? CFDictionaryGetValue(preferences, source) : NULL;
    if (settings && CFGetTypeID(settings) == CFDictionaryGetTypeID()) {
        *out_mode = dictionary_number((CFDictionaryRef)settings, CFSTR("LowPowerMode"));
        *out_high_power = dictionary_number((CFDictionaryRef)settings, CFSTR("HighPowerMode"));
    }
    if (preferences) CFRelease(preferences);
}

static void power(JSON *out, int full, CFDictionaryRef battery_gauge, const ioreport_sample *ior) {
    double percent = NAN;
    int external = 0;
    CFTypeRef info = IOPSCopyPowerSourcesInfo();
    CFArrayRef sources = info ? IOPSCopyPowerSourcesList(info) : NULL;
    for (CFIndex i = 0; sources && i < CFArrayGetCount(sources); i++) {
        CFDictionaryRef source = IOPSGetPowerSourceDescription(info, CFArrayGetValueAtIndex(sources, i));
        CFTypeRef type = source ? CFDictionaryGetValue(source, CFSTR(kIOPSTypeKey)) : NULL;
        if (!type || !CFEqual(type, CFSTR(kIOPSInternalBatteryType))) continue;
        double current = dictionary_number(source, CFSTR(kIOPSCurrentCapacityKey));
        double maximum = dictionary_number(source, CFSTR(kIOPSMaxCapacityKey));
        if (maximum > 0) percent = current * 100 / maximum;
        CFTypeRef state = CFDictionaryGetValue(source, CFSTR(kIOPSPowerSourceStateKey));
        external = state && CFEqual(state, CFSTR(kIOPSACPowerValue));
        break;
    }
    double mode = NAN, high_power = NAN;
    if (full) read_pm_modes(info, &mode, &high_power);
    if (sources) CFRelease(sources);
    if (info) CFRelease(info);
    double system_watts = smc_read("PSTR");
    double adapter_watts = external ? smc_read("VD0R") * smc_read("ID0R") : 0;
    double net_watts = adapter_watts - system_watts;
    append(out, "{"); field(out, "battery_pct", percent);
    if (full) { append(out, ","); field(out, "charge_limit_pct", m5_charge_limit_pct()); }
    append(out, ",\"external_connected\":%s,", external ? "true" : "false");
    field(out, "system_watts", system_watts);
    append(out, ","); field(out, "adapter_watts", adapter_watts);
    append(out, ","); field(out, "net_watts", net_watts);
    if (full) {
        append(out, ","); rounded(out, "powermode", mode, 0);
        append(out, ",\"powermode_label\":%s", mode == 0 ? "\"automatic\"" : mode == 1 ? "\"low_power\""
            : mode == 2 ? "\"high_power\"" : "null");
        append(out, ",\"low_power_mode\":%s", m5_low_power_mode() ? "true" : "false");
        if (isfinite(high_power)) { append(out, ","); rounded(out, "high_power_mode", high_power, 0); }
        if (battery_gauge) {
            append(out, ","); field(out, "battery_voltage_v", dictionary_number(battery_gauge, CFSTR("Voltage")) / 1000.0);
            append(out, ","); field(out, "battery_amperage_a", dictionary_number(battery_gauge, CFSTR("Amperage")) / 1000.0);
            append(out, ","); field(out, "battery_instant_amperage_a", dictionary_number(battery_gauge, CFSTR("InstantAmperage")) / 1000.0);
            int ok = 0;
            int charging = dictionary_bool(battery_gauge, CFSTR("IsCharging"), &ok);
            if (ok) append(out, ",\"is_charging\":%s", charging ? "true" : "false");
            int full_chg = dictionary_bool(battery_gauge, CFSTR("FullyCharged"), &ok);
            if (ok) append(out, ",\"fully_charged\":%s", full_chg ? "true" : "false");
            append(out, ","); rounded(out, "cycle_count", dictionary_number(battery_gauge, CFSTR("CycleCount")), 0);
            double tr = dictionary_number(battery_gauge, CFSTR("TimeRemaining"));
            if (isfinite(tr) && tr < 65535) { append(out, ","); rounded(out, "time_remaining_min", tr, 0); }
            CFTypeRef adapter = CFDictionaryGetValue(battery_gauge, CFSTR("AdapterDetails"));
            if (adapter && CFGetTypeID(adapter) == CFDictionaryGetTypeID()) {
                double max_w = dictionary_number((CFDictionaryRef)adapter, CFSTR("Watts"));
                if (isfinite(max_w)) { append(out, ","); rounded(out, "adapter_max_watts", max_w, 0); }
            }
        }
        emit_power_ioreport(out, ior);
    }
    append(out, "}");
}

void m5_sample(char *buffer, int capacity, int full) {
    JSON out = {buffer, capacity, 0};
    ioreport_sample ior;
    memset(&ior, 0, sizeof(ior));
    CFMutableDictionaryRef battery_gauge = NULL;
    if (full) {
        ioreport_read(&ior);
        io_service_t battery = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"));
        if (battery) {
            IORegistryEntryCreateCFProperties(battery, &battery_gauge, kCFAllocatorDefault, 0);
            IOObjectRelease(battery);
        }
    }
    struct timeval now;
    gettimeofday(&now, NULL);
    append(&out, "{\"sampled_at\":%.3f,\"memory\":", now.tv_sec + now.tv_usec / 1000000.0);
    memory(&out, full);
    append(&out, ",\"cpu\":"); cpu(&out, full, &ior);
    if (full) {
        append(&out, ",\"gpu\":"); gpu(&out, &ior);
        append(&out, ",\"ssd\":"); ssd(&out, &ior);
        append(&out, ",\"soc\":"); soc_pmp(&out, &ior);
    }
    int32_t pressure = 0;
    size_t size = sizeof(pressure);
    int pressure_result = sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &size, NULL, 0);
    const char *label = pressure_result ? "UNKNOWN" : pressure == 4 ? "CRITICAL" : pressure >= 2 ? "MODERATE" : "OK";
    append(&out, ",\"memory_pressure\":"); string(&out, label);
    if (full && !pressure_result) append(&out, ",\"memory_pressure_level\":%d", pressure);
    append(&out, ",\"swap\":{");
    struct xsw_usage swap = {0};
    size = sizeof(swap);
    int result = sysctlbyname("vm.swapusage", &swap, &size, NULL, 0);
    field(&out, "total_mb", result ? NAN : swap.xsu_total / mib);
    append(&out, ","); field(&out, "used_mb", result ? NAN : swap.xsu_used / mib);
    if (full) {
        append(&out, ","); field(&out, "avail_mb", result ? NAN : swap.xsu_avail / mib);
        if (!result) append(&out, ",\"encrypted\":%s", swap.xsu_encrypted ? "true" : "false");
    }
    append(&out, "},\"uptime_seconds\":");
    struct timeval boot = {0};
    size = sizeof(boot);
    result = sysctlbyname("kern.boottime", &boot, &size, NULL, 0);
    number(&out, result ? NAN : now.tv_sec - boot.tv_sec);
    append(&out, ",\"power\":"); power(&out, full, battery_gauge, &ior);
    if (full) {
        append(&out, ",\"thermals\":"); thermals(&out, battery_gauge);
        append(&out, ",\"fans\":"); fans(&out);
        static const char *states[] = {"nominal", "fair", "serious", "critical"};
        int state = m5_thermal_state();
        append(&out, ",\"thermal_state\":%d,\"thermal_state_label\":", state);
        if (state >= 0 && state < 4) string(&out, states[state]); else append(&out, "null");
    }
    append(&out, "}");
    if (battery_gauge) CFRelease(battery_gauge);
    ioreport_release(&ior);
    if (out.length >= capacity) snprintf(buffer, capacity, "{\"error\":\"metrics buffer full\"}");
}
