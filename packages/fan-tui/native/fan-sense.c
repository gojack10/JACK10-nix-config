// fan-sense.c — streams this Mac's fan speeds and temperatures from AppleSMC, read-only.
//
// Build: cc -O2 -Wall -Wextra -framework IOKit -framework CoreFoundation fan-sense.c -o fan-sense
//
// Prints one line per tick (100 ms by default) of space-separated key=value pairs:
//   n=2 f0=2623,2477,1 f1=2624,2477,1 cpu=49.9 gpu=47.1 chassis=28.8 fw=1350
// where each fan is measured rpm, target rpm, SMC mode (1 manual, 0 firmware auto).
// Fans are read every tick; temperatures every fifth tick, since they move slowly and there are
// about 110 of them. No root is needed and nothing is ever written to the SMC.
//
// Sensor selection mirrors scripts/system/fan-daemon.c in JACK10-nix-config, so the numbers
// agree with what the longevity curve acts on: every float Tp* (CPU) and Tg* (GPU) die sensor,
// the battery and palmrest thermistors for the chassis, and fc0T for what the firmware wants.

#include <IOKit/IOKitLib.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define MAX_CPU_KEYS 128
#define MAX_GPU_KEYS 256
#define MAX_FANS     4
#define TEMPS_EVERY  5

typedef struct {
    uint8_t  major, minor, build, reserved;
    uint16_t release;
} SMCVersion;

typedef struct {
    uint16_t version, length;
    uint32_t cpuPLimit, gpuPLimit, memPLimit;
} SMCPLimitData;

typedef struct {
    uint32_t dataSize;
    uint32_t dataType;
    uint8_t  dataAttributes;
} SMCKeyInfoData;

// 80 bytes with natural alignment: the kernel rejects a packed layout.
typedef struct {
    uint32_t       key;
    SMCVersion     vers;
    SMCPLimitData  pLimitData;
    SMCKeyInfoData keyInfo;
    uint8_t        result, status, data8;
    uint32_t       data32;
    uint8_t        bytes[32];
} SMCParamStruct;

_Static_assert(sizeof(SMCParamStruct) == 80, "SMCParamStruct must be 80 bytes");

enum { kSMCReadKey = 5, kSMCGetKeyFromIndex = 8, kSMCGetKeyInfo = 9 };
#define KERNEL_INDEX_SMC 2

// A key with its type looked up once, so each later read is a single call.
typedef struct {
    uint32_t       key;
    SMCKeyInfoData info;
    bool           known;
} Sensor;

static io_connect_t smc_conn = 0;

static uint32_t fourcc(const char *s) {
    return ((uint32_t)(uint8_t)s[0] << 24) | ((uint32_t)(uint8_t)s[1] << 16) |
           ((uint32_t)(uint8_t)s[2] << 8) | ((uint32_t)(uint8_t)s[3]);
}

static bool smc_open(void) {
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!svc) return false;
    kern_return_t r = IOServiceOpen(svc, mach_task_self(), 0, &smc_conn);
    IOObjectRelease(svc);
    return r == KERN_SUCCESS;
}

static bool smc_call(SMCParamStruct *in, SMCParamStruct *out) {
    size_t outsz = sizeof(*out);
    return IOConnectCallStructMethod(smc_conn, KERNEL_INDEX_SMC, in, sizeof(*in), out, &outsz) ==
               KERN_SUCCESS &&
           out->result == 0;
}

static Sensor sensor(uint32_t key) {
    Sensor s = { .key = key, .known = false };
    SMCParamStruct in = {0}, out = {0};
    in.key = key;
    in.data8 = kSMCGetKeyInfo;
    if (smc_call(&in, &out)) {
        s.info = out.keyInfo;
        s.known = true;
    }
    return s;
}

static bool read_number(const Sensor *s, double *value) {
    if (!s->known) return false;
    SMCParamStruct in = {0}, out = {0};
    in.key = s->key;
    in.keyInfo = s->info;
    in.data8 = kSMCReadKey;
    if (!smc_call(&in, &out)) return false;

    const uint8_t *b = out.bytes;
    uint32_t t = s->info.dataType;
    uint32_t n = s->info.dataSize;
    if (t == fourcc("flt ") && n >= 4) {
        float f;
        memcpy(&f, b, 4);
        if (!isfinite(f)) return false;
        *value = (double)f;
        return true;
    }
    if (t == fourcc("ui8 ") && n >= 1) {
        *value = (double)b[0];
        return true;
    }
    if (t == fourcc("ui16") && n >= 2) {
        *value = (double)((b[0] << 8) | b[1]);
        return true;
    }
    if (t == fourcc("fpe2") && n >= 2) {
        *value = (double)((b[0] << 8) | b[1]) / 4.0;
        return true;
    }
    if ((t == fourcc("sp78") || t == fourcc("fp78")) && n >= 2) {
        *value = (double)(int16_t)((b[0] << 8) | b[1]) / 256.0;
        return true;
    }
    return false;
}

static Sensor fan_sensor(int fan, const char *suffix) {
    char k[5];
    snprintf(k, sizeof(k), "F%d%s", fan, suffix);
    return sensor(fourcc(k));
}

static double hottest(const Sensor *sensors, int count, double low, double high) {
    double max = -1.0;
    for (int i = 0; i < count; i++) {
        double v = 0;
        if (read_number(&sensors[i], &v) && v > low && v < high && v > max) max = v;
    }
    return max;
}

int main(int argc, char **argv) {
    long interval_ms = 100;
    bool once = false;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--once")) once = true;
        else if (!strcmp(argv[i], "--interval-ms") && i + 1 < argc) interval_ms = atol(argv[++i]);
        else {
            fprintf(stderr, "usage: %s [--interval-ms N] [--once]\n", argv[0]);
            return 2;
        }
    }
    if (interval_ms < 20) interval_ms = 20;

    if (!smc_open()) {
        fprintf(stderr, "fan-sense: cannot open AppleSMC\n");
        return 1;
    }

    int fan_count = 0;
    double v = 0;
    Sensor fnum = sensor(fourcc("FNum"));
    if (read_number(&fnum, &v) && v >= 0 && v <= MAX_FANS) fan_count = (int)v;

    Sensor actual[MAX_FANS], target[MAX_FANS], mode[MAX_FANS];
    for (int i = 0; i < fan_count; i++) {
        actual[i] = fan_sensor(i, "Ac");
        target[i] = fan_sensor(i, "Tg");
        mode[i] = fan_sensor(i, "md");
    }

    static Sensor cpu[MAX_CPU_KEYS], gpu[MAX_GPU_KEYS];
    Sensor chassis[4];
    int cpu_count = 0, gpu_count = 0, chassis_count = 0;

    const char *chassis_keys[] = { "TB0T", "TB1T", "TB2T", "Ts0P" };
    for (int i = 0; i < 4; i++) {
        Sensor s = sensor(fourcc(chassis_keys[i]));
        if (read_number(&s, &v) && v > 5.0 && v < 100.0) chassis[chassis_count++] = s;
    }

    Sensor key_count = sensor(fourcc("#KEY"));
    uint32_t total = 0;
    {
        SMCParamStruct in = {0}, out = {0};
        in.key = key_count.key;
        in.keyInfo = key_count.info;
        in.data8 = kSMCReadKey;
        if (key_count.known && smc_call(&in, &out)) {
            total = ((uint32_t)out.bytes[0] << 24) | ((uint32_t)out.bytes[1] << 16) |
                    ((uint32_t)out.bytes[2] << 8) | (uint32_t)out.bytes[3];
        }
    }
    for (uint32_t i = 0; i < total; i++) {
        SMCParamStruct in = {0}, out = {0};
        in.data8 = kSMCGetKeyFromIndex;
        in.data32 = i;
        if (!smc_call(&in, &out)) continue;
        uint8_t a = (out.key >> 24) & 0xff, b = (out.key >> 16) & 0xff;
        bool is_cpu = a == 'T' && b == 'p';
        bool is_gpu = a == 'T' && b == 'g';
        if (!is_cpu && !is_gpu) continue;
        Sensor s = sensor(out.key);
        if (!s.known || s.info.dataType != fourcc("flt ")) continue;
        if (!read_number(&s, &v) || v < 5.0 || v > 130.0) continue;
        if (is_cpu && cpu_count < MAX_CPU_KEYS) cpu[cpu_count++] = s;
        else if (is_gpu && gpu_count < MAX_GPU_KEYS) gpu[gpu_count++] = s;
    }
    Sensor firmware = sensor(fourcc("fc0T"));

    double cpu_c = -1, gpu_c = -1, chassis_c = -1, fw_rpm = -1;
    struct timespec pause = { interval_ms / 1000, (interval_ms % 1000) * 1000000L };

    for (unsigned long tick = 0;; tick++) {
        if (tick % TEMPS_EVERY == 0) {
            cpu_c = hottest(cpu, cpu_count, 5.0, 130.0);
            gpu_c = hottest(gpu, gpu_count, 5.0, 130.0);
            chassis_c = hottest(chassis, chassis_count, 5.0, 100.0);
            fw_rpm = (read_number(&firmware, &v) && v >= 0.0 && v < 20000.0) ? v : -1;
        }

        printf("n=%d", fan_count);
        for (int i = 0; i < fan_count; i++) {
            double rpm = 0, tg = 0, md = -1;
            if (!read_number(&actual[i], &rpm)) rpm = 0;
            if (!read_number(&target[i], &tg)) tg = 0;
            if (!read_number(&mode[i], &md)) md = -1;
            printf(" f%d=%.0f,%.0f,%d", i, rpm, tg, (int)md);
        }
        printf(" cpu=%.1f gpu=%.1f chassis=%.1f fw=%.0f\n", cpu_c, gpu_c, chassis_c, fw_rpm);

        // A closed pipe or a vanished parent means nobody is reading any more.
        if (fflush(stdout) != 0 || once || getppid() == 1) break;
        nanosleep(&pause, NULL);
    }

    IOServiceClose(smc_conn);
    return 0;
}
