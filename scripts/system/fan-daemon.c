// fan-daemon.c — Longevity-focused Apple Silicon fan controller via AppleSMC.
//
// Design goals:
//   - Zero idle bearing wear: parks fans in Apple firmware auto (0 RPM) below
//     46 C die / 32 C chassis after a 30s cooldown hold.
//   - Early smooth catch: wakes promptly at 55 C (4s sustained) or 62 C
//     (immediate), priming brushless rotors gently at 1800 RPM to avoid the
//     slow-burn spike to 100 C.
//   - Longevity ceiling: normally caps at 5500 RPM (right around Apple's rated
//     F0Mx/F1Mx spec, below the >=6000 RPM jet-engine zone) and guards battery
//     and palmrest heat soak (TB0T/TB1T/TB2T/Ts0P) while never under-cooling
//     Apple's own firmware request (fc0T, clamped to 5500).
//   - Conditional sustained-load overflow boost: unlocks Tier 1 (6000 RPM) and
//     Tier 2 (6500 RPM) ONLY when real thermal stress is detected — macOS
//     thermal pressure (`com.apple.system.thermalpressurelevel` >= fair),
//     chassis climbing >= 38 C despite 5500 RPM, or Apple firmware demand
//     (fc0T) pegged near F0Mx — then steps smoothly back down with hysteresis.
//   - Calm acoustics: fast ramp UP (+750 RPM / 2s), 10s hold before ramp DOWN
//     (-150 RPM / 2s), 50 RPM write deadband.
//   - Runtime sensor discovery: enumerates all Tp* (CPU) and Tg* (GPU) keys via
//     SMC readIndex (selector 8) at startup instead of hardcoding chip tables.
//   - Clean overrides: reads /var/run/fan-auto.mode (auto | manual | firmware)
//     and wakes immediately on SIGHUP so `fan rpm`, `fan max`, `fan auto-default`,
//     and `fan auto` coordinate without races. Restores firmware auto on exit.
//
// Build:
//   clang -O2 -Wall -Wextra -Werror -framework IOKit -framework CoreFoundation \
//         fan-daemon.c -o fan-daemon
//
// Usage:
//   fan-daemon              run controller loop (requires root for SMC writes)
//   fan-daemon --dry-run    run loop printing live decisions without SMC writes
//   fan-daemon --once       read sensors once and print decision (implies --dry-run)
//   fan-daemon --self-test  run deterministic curve & hysteresis unit tests

#include <IOKit/IOKitLib.h>
#include <errno.h>
#include <libkern/OSThermalNotification.h>
#include <math.h>
#include <notify.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

// ---------------------------------------------------------------------------
// Paths & constants
// ---------------------------------------------------------------------------

#define MODE_PATH        "/var/run/fan-auto.mode"
#define STATUS_PATH      "/var/run/fan-auto.status"
#define STATUS_TMP_PATH  "/var/run/fan-auto.status.tmp"
#define PID_PATH         "/var/run/fan-auto.pid"

#define POLL_SECONDS                2
#define MIN_RUN_RPM                 1500.0
#define PRIME_RPM                   1800.0
#define BASE_MAX_RPM                5500.0
#define BOOST_TIER1_RPM             6000.0
#define BOOST_TIER2_RPM             6500.0

#define WAKE_IMMEDIATE_DIE_C        62.0
#define WAKE_SUSTAINED_DIE_C        55.0
#define WAKE_SUSTAINED_TICKS        2
#define WAKE_CHASSIS_C              34.5
#define WAKE_FW_RPM                 1350.0

#define SLEEP_DIE_C                 46.0
#define SLEEP_CHASSIS_C             32.0
#define SLEEP_FW_RPM                500.0
#define SLEEP_HOLD_SECONDS          30.0
#define SLEEP_MAX_CURRENT_RPM       1800.0

// Conditional sustained-load overflow boost thresholds & hysteresis.
#define BOOST_THERMAL_ENTER_SECONDS     4.0
#define BOOST_THERMAL_ESCALATE_SECONDS  30.0
#define BOOST_CHASSIS_ENTER_C           38.0
#define BOOST_CHASSIS_ENTER_SECONDS     20.0
#define BOOST_CHASSIS_ESCALATE_C        39.5
#define BOOST_CHASSIS_ESCALATE_SECONDS  20.0
#define BOOST_CHASSIS_T2_HOLD_C         38.0
#define BOOST_CHASSIS_T1_HOLD_C         36.5
#define BOOST_FW_ENTER_FRAC             0.96
#define BOOST_FW_HOLD_FRAC              0.88
#define BOOST_FW_ENTER_SECONDS          30.0
#define BOOST_FW_MIN_DIE_C              70.0
#define BOOST_FW_MIN_CHASSIS_C          30.0
#define BOOST_CLEAR_HOLD_SECONDS        30.0

#define RAMP_UP_STEP                750.0
#define RAMP_DOWN_STEP              150.0
#define RAMP_DOWN_HOLD_SECONDS      10.0
#define WRITE_DEADBAND_RPM          50.0

#define MAX_CPU_KEYS            128
#define MAX_GPU_KEYS            256
#define MAX_FANS                4

// ---------------------------------------------------------------------------
// AppleSMC ABI (80-byte natural-alignment struct)
// ---------------------------------------------------------------------------

typedef struct {
    uint8_t  major;
    uint8_t  minor;
    uint8_t  build;
    uint8_t  reserved;
    uint16_t release;
} SMCVersion;

typedef struct {
    uint16_t version;
    uint16_t length;
    uint32_t cpuPLimit;
    uint32_t gpuPLimit;
    uint32_t memPLimit;
} SMCPLimitData;

typedef struct {
    uint32_t dataSize;
    uint32_t dataType;
    uint8_t  dataAttributes;
} SMCKeyInfoData;

typedef struct {
    uint32_t       key;
    SMCVersion     vers;
    SMCPLimitData  pLimitData;
    SMCKeyInfoData keyInfo;
    uint8_t        result;
    uint8_t        status;
    uint8_t        data8;
    uint32_t       data32;
    uint8_t        bytes[32];
} SMCParamStruct;

_Static_assert(sizeof(SMCParamStruct) == 80, "SMCParamStruct must be 80 bytes");

enum {
    kSMCReadKey         = 5,
    kSMCWriteKey        = 6,
    kSMCGetKeyFromIndex = 8,
    kSMCGetKeyInfo      = 9,
};

#define KERNEL_INDEX_SMC 2

static io_connect_t smc_conn = 0;

static uint32_t fourcc(const char *s) {
    return ((uint32_t)(uint8_t)s[0] << 24) |
           ((uint32_t)(uint8_t)s[1] << 16) |
           ((uint32_t)(uint8_t)s[2] <<  8) |
           ((uint32_t)(uint8_t)s[3]);
}

static void fourcc_to_str(char out[5], uint32_t k) {
    out[0] = (char)((k >> 24) & 0xff);
    out[1] = (char)((k >> 16) & 0xff);
    out[2] = (char)((k >>  8) & 0xff);
    out[3] = (char)(k & 0xff);
    out[4] = '\0';
}

static kern_return_t smc_open(void) {
    if (smc_conn) return KERN_SUCCESS;
    io_service_t svc = IOServiceGetMatchingService(
        kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!svc) return KERN_FAILURE;
    kern_return_t r = IOServiceOpen(svc, mach_task_self(), 0, &smc_conn);
    IOObjectRelease(svc);
    if (r != KERN_SUCCESS) smc_conn = 0;
    return r;
}

static void smc_close(void) {
    if (smc_conn) {
        IOServiceClose(smc_conn);
        smc_conn = 0;
    }
}

static kern_return_t smc_call(SMCParamStruct *in, SMCParamStruct *out) {
    if (!smc_conn) return KERN_FAILURE;
    size_t outsz = sizeof(*out);
    return IOConnectCallStructMethod(smc_conn, KERNEL_INDEX_SMC,
                                     in, sizeof(*in), out, &outsz);
}

static kern_return_t smc_get_key_info(uint32_t key, SMCKeyInfoData *info) {
    SMCParamStruct in = {0}, out = {0};
    in.key   = key;
    in.data8 = kSMCGetKeyInfo;
    kern_return_t r = smc_call(&in, &out);
    if (r != KERN_SUCCESS) return r;
    if (out.result != 0) return (kern_return_t)(0xE0000000u | out.result);
    *info = out.keyInfo;
    return KERN_SUCCESS;
}

static kern_return_t smc_read_raw(uint32_t key, SMCKeyInfoData *info_out, uint8_t bytes_out[32]) {
    SMCKeyInfoData info;
    kern_return_t r = smc_get_key_info(key, &info);
    if (r != KERN_SUCCESS) return r;

    SMCParamStruct in = {0}, out = {0};
    in.key     = key;
    in.keyInfo = info;
    in.data8   = kSMCReadKey;
    r = smc_call(&in, &out);
    if (r != KERN_SUCCESS) return r;
    if (out.result != 0) return (kern_return_t)(0xE0000000u | out.result);

    if (info_out) *info_out = info;
    uint32_t n = info.dataSize > 32 ? 32 : info.dataSize;
    memcpy(bytes_out, out.bytes, n);
    return KERN_SUCCESS;
}

static bool smc_read_number(uint32_t key, double *val_out) {
    SMCKeyInfoData info = {0};
    uint8_t b[32] = {0};
    if (smc_read_raw(key, &info, b) != KERN_SUCCESS) return false;

    uint32_t t = info.dataType;
    if (t == fourcc("flt ") && info.dataSize >= 4) {
        float f;
        memcpy(&f, b, 4);
        if (!isfinite(f)) return false;
        *val_out = (double)f;
        return true;
    }
    if (t == fourcc("ui8 ") && info.dataSize >= 1) {
        *val_out = (double)b[0];
        return true;
    }
    if (t == fourcc("ui16") && info.dataSize >= 2) {
        *val_out = (double)((b[0] << 8) | b[1]);
        return true;
    }
    if (t == fourcc("fpe2") && info.dataSize >= 2) {
        *val_out = (double)((b[0] << 8) | b[1]) / 4.0;
        return true;
    }
    if (t == fourcc("sp78") && info.dataSize >= 2) {
        int16_t s = (int16_t)((b[0] << 8) | b[1]);
        *val_out = (double)s / 256.0;
        return true;
    }
    if (t == fourcc("fp78") && info.dataSize >= 2) {
        int16_t s = (int16_t)((b[0] << 8) | b[1]);
        *val_out = (double)s / 256.0;
        return true;
    }
    return false;
}

static kern_return_t smc_write_raw(uint32_t key, const uint8_t *bytes, uint32_t len) {
    SMCKeyInfoData info;
    kern_return_t r = smc_get_key_info(key, &info);
    if (r != KERN_SUCCESS) return r;
    if (info.dataSize != len) return KERN_INVALID_ARGUMENT;

    SMCParamStruct in = {0}, out = {0};
    in.key     = key;
    in.keyInfo = info;
    in.data8   = kSMCWriteKey;
    memcpy(in.bytes, bytes, len);
    r = smc_call(&in, &out);
    if (r != KERN_SUCCESS) return r;
    if (out.result != 0) return (kern_return_t)(0xE0000000u | out.result);
    return KERN_SUCCESS;
}

static bool smc_write_u8(uint32_t key, uint8_t val) {
    return smc_write_raw(key, &val, 1) == KERN_SUCCESS;
}

static bool smc_write_float(uint32_t key, float val) {
    uint8_t b[4];
    memcpy(b, &val, 4);
    return smc_write_raw(key, b, 4) == KERN_SUCCESS;
}

// ---------------------------------------------------------------------------
// macOS thermal pressure notification (rootless Darwin notify API)
// ---------------------------------------------------------------------------

static int g_thermal_token = NOTIFY_TOKEN_INVALID;

static void thermal_pressure_open(void) {
    if (g_thermal_token != NOTIFY_TOKEN_INVALID) return;
    if (notify_register_check(kOSThermalNotificationPressureLevelName,
                              &g_thermal_token) != NOTIFY_STATUS_OK) {
        g_thermal_token = NOTIFY_TOKEN_INVALID;
    }
}

static void thermal_pressure_close(void) {
    if (g_thermal_token != NOTIFY_TOKEN_INVALID) {
        notify_cancel(g_thermal_token);
        g_thermal_token = NOTIFY_TOKEN_INVALID;
    }
}

static int read_thermal_pressure(void) {
    if (g_thermal_token == NOTIFY_TOKEN_INVALID) return -1;
    uint64_t state = 0;
    if (notify_get_state(g_thermal_token, &state) != NOTIFY_STATUS_OK) {
        return -1;
    }
    return (int)state;
}

static const char *thermal_pressure_label(int level) {
    switch (level) {
        case kOSThermalPressureLevelNominal:  return "nominal";
        case kOSThermalPressureLevelModerate: return "fair";
        case kOSThermalPressureLevelHeavy:    return "serious";
        case kOSThermalPressureLevelTrapping: return "critical";
        case kOSThermalPressureLevelSleeping: return "sleeping";
        default:                              return (level > 0) ? "critical" : "unknown";
    }
}

// ---------------------------------------------------------------------------
// Sensor discovery & snapshots
// ---------------------------------------------------------------------------

typedef struct {
    uint32_t cpu_keys[MAX_CPU_KEYS];
    int      cpu_count;
    uint32_t gpu_keys[MAX_GPU_KEYS];
    int      gpu_count;
    uint32_t chassis_keys[4];
    int      chassis_count;
    int      fan_count;
    double   fan_min[MAX_FANS];
    double   fan_max[MAX_FANS];
} SensorInventory;

typedef struct {
    double cpu_max_c;
    double gpu_max_c;
    double die_max_c;
    double chassis_max_c;
    double fw_req_rpm;
    int    thermal_pressure;   // 0=nominal, 1=fair, 2=serious, 3=critical, -1=unknown
    int    valid_die_sensors;
    double fan_rpm[MAX_FANS];
    double fan_target[MAX_FANS];
    int    fan_mode[MAX_FANS]; // 0=auto, 1=manual, -1=unknown
    double min_fan_actual_rpm;
} Telemetry;

static bool discover_sensors(SensorInventory *inv) {
    memset(inv, 0, sizeof(*inv));

    double fnum = 0;
    if (smc_read_number(fourcc("FNum"), &fnum) && fnum >= 0 && fnum <= MAX_FANS) {
        inv->fan_count = (int)fnum;
    }
    for (int i = 0; i < inv->fan_count; i++) {
        char k[5];
        double v = 0;
        snprintf(k, sizeof(k), "F%dMn", i);
        inv->fan_min[i] = (smc_read_number(fourcc(k), &v) && v > 0) ? v : 1350.0;
        snprintf(k, sizeof(k), "F%dMx", i);
        inv->fan_max[i] = (smc_read_number(fourcc(k), &v) && v > 0) ? v : 5500.0;
    }

    // Chassis / battery keys (battery thermistors + palmrest)
    const char *ck[] = { "TB0T", "TB1T", "TB2T", "Ts0P" };
    for (int i = 0; i < 4; i++) {
        double v = 0;
        uint32_t key = fourcc(ck[i]);
        if (smc_read_number(key, &v) && v > 5.0 && v < 100.0) {
            inv->chassis_keys[inv->chassis_count++] = key;
        }
    }

    // Enumerate all SMC keys via selector 8 to find all Tp* and Tg* flt sensors
    SMCKeyInfoData cnt_info = {0};
    uint8_t cnt_bytes[32] = {0};
    if (smc_read_raw(fourcc("#KEY"), &cnt_info, cnt_bytes) != KERN_SUCCESS ||
        cnt_info.dataSize < 4) {
        return false;
    }
    uint32_t total = ((uint32_t)cnt_bytes[0] << 24) |
                     ((uint32_t)cnt_bytes[1] << 16) |
                     ((uint32_t)cnt_bytes[2] <<  8) |
                     ((uint32_t)cnt_bytes[3]);

    for (uint32_t i = 0; i < total; i++) {
        SMCParamStruct in = {0}, out = {0};
        in.data8  = kSMCGetKeyFromIndex;
        in.data32 = i;
        if (smc_call(&in, &out) != KERN_SUCCESS || out.result != 0) continue;

        char ks[5];
        fourcc_to_str(ks, out.key);
        bool is_cpu = (ks[0] == 'T' && ks[1] == 'p');
        bool is_gpu = (ks[0] == 'T' && ks[1] == 'g');
        if (!is_cpu && !is_gpu) continue;

        SMCKeyInfoData ki = {0};
        if (smc_get_key_info(out.key, &ki) != KERN_SUCCESS) continue;
        if (ki.dataType != fourcc("flt ")) continue;

        double v = 0;
        if (!smc_read_number(out.key, &v) || v < 5.0 || v > 130.0) continue;

        if (is_cpu && inv->cpu_count < MAX_CPU_KEYS) {
            inv->cpu_keys[inv->cpu_count++] = out.key;
        } else if (is_gpu && inv->gpu_count < MAX_GPU_KEYS) {
            inv->gpu_keys[inv->gpu_count++] = out.key;
        }
    }

    return (inv->cpu_count + inv->gpu_count) > 0;
}

static bool read_telemetry(const SensorInventory *inv, Telemetry *t) {
    memset(t, 0, sizeof(*t));
    t->cpu_max_c = -1.0;
    t->gpu_max_c = -1.0;
    t->die_max_c = -1.0;
    t->chassis_max_c = -1.0;
    t->fw_req_rpm = 0.0;
    t->min_fan_actual_rpm = 1e9;

    for (int i = 0; i < inv->cpu_count; i++) {
        double v = 0;
        if (smc_read_number(inv->cpu_keys[i], &v) && v > 5.0 && v < 130.0) {
            t->valid_die_sensors++;
            if (v > t->cpu_max_c) t->cpu_max_c = v;
        }
    }
    for (int i = 0; i < inv->gpu_count; i++) {
        double v = 0;
        if (smc_read_number(inv->gpu_keys[i], &v) && v > 5.0 && v < 130.0) {
            t->valid_die_sensors++;
            if (v > t->gpu_max_c) t->gpu_max_c = v;
        }
    }
    t->die_max_c = fmax(t->cpu_max_c, t->gpu_max_c);

    for (int i = 0; i < inv->chassis_count; i++) {
        double v = 0;
        if (smc_read_number(inv->chassis_keys[i], &v) && v > 5.0 && v < 100.0) {
            if (v > t->chassis_max_c) t->chassis_max_c = v;
        }
    }

    double fc0t = 0;
    if (smc_read_number(fourcc("fc0T"), &fc0t) && fc0t >= 0.0 && fc0t < 20000.0) {
        t->fw_req_rpm = fc0t;
    }
    t->thermal_pressure = read_thermal_pressure();

    for (int i = 0; i < inv->fan_count; i++) {
        char k[5];
        double v = 0;
        snprintf(k, sizeof(k), "F%dAc", i);
        t->fan_rpm[i] = smc_read_number(fourcc(k), &v) ? v : 0.0;
        if (t->fan_rpm[i] < t->min_fan_actual_rpm) {
            t->min_fan_actual_rpm = t->fan_rpm[i];
        }
        snprintf(k, sizeof(k), "F%dTg", i);
        t->fan_target[i] = smc_read_number(fourcc(k), &v) ? v : 0.0;
        snprintf(k, sizeof(k), "F%dmd", i);
        t->fan_mode[i] = smc_read_number(fourcc(k), &v) ? (int)v : -1;
    }
    if (inv->fan_count == 0) t->min_fan_actual_rpm = 0.0;

    return t->valid_die_sensors > 0;
}

// ---------------------------------------------------------------------------
// Curve & state machine (pure, deterministic — tested by --self-test)
// ---------------------------------------------------------------------------

typedef struct {
    double temp_c;
    double rpm;
} CurvePoint;

static const CurvePoint DIE_CURVE[] = {
    { 50.0, 1500.0 },
    { 55.0, 1800.0 },
    { 62.0, 2400.0 },
    { 70.0, 3300.0 },
    { 78.0, 4400.0 },
    { 85.0, 5200.0 },
    { 90.0, 5500.0 },
};

static const CurvePoint CHASSIS_CURVE[] = {
    { 33.0,    0.0 },
    { 35.0, 3000.0 },
    { 37.0, 4500.0 },
    { 38.5, 5500.0 },
};

static double clamp_d(double v, double lo, double hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static double eval_curve(const CurvePoint *pts, size_t n, double temp_c) {
    if (temp_c <= pts[0].temp_c) return pts[0].rpm;
    for (size_t i = 1; i < n; i++) {
        if (temp_c <= pts[i].temp_c) {
            double span = pts[i].temp_c - pts[i - 1].temp_c;
            double ratio = (span > 0.0) ? (temp_c - pts[i - 1].temp_c) / span : 0.0;
            return pts[i - 1].rpm + ratio * (pts[i].rpm - pts[i - 1].rpm);
        }
    }
    return pts[n - 1].rpm;
}

typedef struct {
    bool        active;
    int         warm_ticks;
    double      cool_since;
    double      drop_since;
    double      current_rpm;
    double      demand_rpm;
    double      effective_cap_rpm;
    double      last_written_rpm;
    const char *reason;
    bool        needs_prime;
    bool        needs_release_to_firmware;

    // Conditional sustained-load overflow boost (0=base 5500, 1=6000, 2=6500)
    int         boost_tier;
    const char *boost_cause;
    double      pressure_since;
    double      pressure_t1_since;
    double      chassis_t1_since;
    double      chassis_t2_since;
    double      fw_peg_since;
    double      boost_clear_since;
} ControllerState;

static void controller_reset(ControllerState *st) {
    memset(st, 0, sizeof(*st));
    st->cool_since = -1.0;
    st->drop_since = -1.0;
    st->effective_cap_rpm = BASE_MAX_RPM;
    st->last_written_rpm = -1.0;
    st->reason = "idle";
    st->pressure_since = -1.0;
    st->pressure_t1_since = -1.0;
    st->chassis_t1_since = -1.0;
    st->chassis_t2_since = -1.0;
    st->fw_peg_since = -1.0;
    st->boost_clear_since = -1.0;
}

static void update_boost_state(ControllerState *st,
                               double now_s,
                               double die_c,
                               double chassis_c,
                               double fw_req_rpm,
                               int thermal_pressure,
                               double hw_fw_max_rpm) {
    int tp = (thermal_pressure > 0) ? thermal_pressure : 0;
    double fw_ref = (hw_fw_max_rpm > 0.0) ? hw_fw_max_rpm : 5349.0;
    double fw_enter_rpm = fw_ref * BOOST_FW_ENTER_FRAC;
    double fw_hold_rpm  = fw_ref * BOOST_FW_HOLD_FRAC;

    // Track sustained trigger durations.
    if (tp >= 1) {
        if (st->pressure_since < 0.0) st->pressure_since = now_s;
    } else {
        st->pressure_since = -1.0;
    }

    if (st->boost_tier >= 1 && tp >= 1) {
        if (st->pressure_t1_since < 0.0) st->pressure_t1_since = now_s;
    } else {
        st->pressure_t1_since = -1.0;
    }

    if (chassis_c >= BOOST_CHASSIS_ENTER_C) {
        if (st->chassis_t1_since < 0.0) st->chassis_t1_since = now_s;
    } else {
        st->chassis_t1_since = -1.0;
    }

    if (chassis_c >= BOOST_CHASSIS_ESCALATE_C) {
        if (st->chassis_t2_since < 0.0) st->chassis_t2_since = now_s;
    } else {
        st->chassis_t2_since = -1.0;
    }

    bool fw_hot_context = (die_c >= BOOST_FW_MIN_DIE_C) ||
                          (chassis_c >= BOOST_FW_MIN_CHASSIS_C);
    if (fw_req_rpm >= fw_enter_rpm && fw_hot_context) {
        if (st->fw_peg_since < 0.0) st->fw_peg_since = now_s;
    } else {
        st->fw_peg_since = -1.0;
    }

    // Evaluate entry and upward escalation.
    bool trig_thermal_t2 = (tp >= 2) ||
        (st->pressure_t1_since >= 0.0 &&
         (now_s - st->pressure_t1_since) >= BOOST_THERMAL_ESCALATE_SECONDS);
    bool trig_chassis_t2 = (st->chassis_t2_since >= 0.0 &&
        (now_s - st->chassis_t2_since) >= BOOST_CHASSIS_ESCALATE_SECONDS);

    bool trig_thermal_t1 = (tp >= 1 && st->pressure_since >= 0.0 &&
        (now_s - st->pressure_since) >= BOOST_THERMAL_ENTER_SECONDS);
    bool trig_chassis_t1 = (st->chassis_t1_since >= 0.0 &&
        (now_s - st->chassis_t1_since) >= BOOST_CHASSIS_ENTER_SECONDS);
    bool trig_fw_t1 = (st->fw_peg_since >= 0.0 &&
        (now_s - st->fw_peg_since) >= BOOST_FW_ENTER_SECONDS);

    int desired_tier = st->boost_tier;
    if (trig_thermal_t2 || trig_chassis_t2) {
        desired_tier = 2;
    } else if (desired_tier < 1 && (trig_thermal_t1 || trig_chassis_t1 || trig_fw_t1)) {
        desired_tier = 1;
    }

    if (desired_tier > st->boost_tier) {
        st->boost_tier = desired_tier;
        st->boost_clear_since = -1.0;
        if (st->boost_tier == 1 && tp >= 1 && st->pressure_t1_since < 0.0) {
            st->pressure_t1_since = now_s;
        }
    } else if (st->boost_tier == 2) {
        bool hold_t2 = (tp >= 1) || (chassis_c > BOOST_CHASSIS_T2_HOLD_C);
        if (hold_t2) {
            st->boost_clear_since = -1.0;
        } else {
            if (st->boost_clear_since < 0.0) st->boost_clear_since = now_s;
            if ((now_s - st->boost_clear_since) >= BOOST_CLEAR_HOLD_SECONDS) {
                st->boost_tier = 1;
                st->boost_clear_since = -1.0;
            }
        }
    } else if (st->boost_tier == 1) {
        bool hold_t1 = (tp >= 1) ||
                       (chassis_c > BOOST_CHASSIS_T1_HOLD_C) ||
                       (fw_req_rpm > fw_hold_rpm);
        if (hold_t1) {
            st->boost_clear_since = -1.0;
        } else {
            if (st->boost_clear_since < 0.0) st->boost_clear_since = now_s;
            if ((now_s - st->boost_clear_since) >= BOOST_CLEAR_HOLD_SECONDS) {
                st->boost_tier = 0;
                st->boost_clear_since = -1.0;
            }
        }
    }

    // Track active cause (preserving previous cause during cooldown hold).
    if (st->boost_tier == 0) {
        st->boost_cause = NULL;
    } else if (tp >= 1) {
        st->boost_cause = "thermal-boost";
    } else if (chassis_c > BOOST_CHASSIS_T1_HOLD_C) {
        st->boost_cause = "chassis-boost";
    } else if (fw_req_rpm > fw_hold_rpm) {
        st->boost_cause = "firmware-boost";
    } else if (!st->boost_cause) {
        st->boost_cause = "thermal-boost";
    }
}

static void controller_step(ControllerState *st,
                            double now_s,
                            double die_c,
                            double chassis_c,
                            double fw_req_rpm,
                            int thermal_pressure,
                            double min_fan_actual_rpm,
                            double hw_min_rpm,
                            double hw_fw_max_rpm) {
    double floor_rpm = fmax(MIN_RUN_RPM, hw_min_rpm);
    int tp = (thermal_pressure > 0) ? thermal_pressure : 0;
    st->needs_prime = false;
    st->needs_release_to_firmware = false;

    update_boost_state(st, now_s, die_c, chassis_c, fw_req_rpm, tp, hw_fw_max_rpm);

    double effective_cap = BASE_MAX_RPM;
    double boost_rpm = 0.0;
    if (st->boost_tier == 1) {
        effective_cap = BOOST_TIER1_RPM;
        boost_rpm = BOOST_TIER1_RPM;
    } else if (st->boost_tier >= 2) {
        effective_cap = BOOST_TIER2_RPM;
        boost_rpm = BOOST_TIER2_RPM;
    }
    st->effective_cap_rpm = effective_cap;

    double die_rpm = clamp_d(
        eval_curve(DIE_CURVE, sizeof(DIE_CURVE) / sizeof(DIE_CURVE[0]), die_c),
        floor_rpm, BASE_MAX_RPM);
    double chassis_rpm = (chassis_c > 0.0)
        ? clamp_d(eval_curve(CHASSIS_CURVE, sizeof(CHASSIS_CURVE) / sizeof(CHASSIS_CURVE[0]), chassis_c),
                  0.0, BASE_MAX_RPM)
        : 0.0;
    double fw_clamped = clamp_d(fw_req_rpm, 0.0, BASE_MAX_RPM);

    double demand = die_rpm;
    const char *reason = "die";
    if (chassis_rpm > demand) {
        demand = chassis_rpm;
        reason = "chassis";
    }
    if (fw_clamped > demand) {
        demand = fw_clamped;
        reason = "firmware";
    }
    if (boost_rpm > demand) {
        demand = boost_rpm;
        reason = st->boost_cause ? st->boost_cause : "thermal-boost";
    }
    st->demand_rpm = round(demand);
    st->reason = reason;

    if (!st->active) {
        bool immediate_wake = (die_c >= WAKE_IMMEDIATE_DIE_C) ||
                              (chassis_c >= WAKE_CHASSIS_C) ||
                              (fw_req_rpm >= WAKE_FW_RPM) ||
                              (tp >= 1) ||
                              (st->boost_tier > 0);
        if (die_c >= WAKE_SUSTAINED_DIE_C) {
            st->warm_ticks++;
        } else {
            st->warm_ticks = 0;
        }

        if (!immediate_wake && st->warm_ticks < WAKE_SUSTAINED_TICKS) {
            st->current_rpm = 0.0;
            st->reason = "idle";
            return;
        }

        // Transition OFF -> ON
        st->active = true;
        st->warm_ticks = 0;
        st->cool_since = -1.0;
        st->drop_since = -1.0;
        st->last_written_rpm = -1.0;

        if (min_fan_actual_rpm >= floor_rpm) {
            // Fans are already spinning (e.g., daemon started under load):
            // take over smoothly from current actual RPM.
            st->current_rpm = clamp_d(round(min_fan_actual_rpm), floor_rpm, BOOST_TIER2_RPM);
        } else {
            st->needs_prime = true;
            st->current_rpm = clamp_d(PRIME_RPM, floor_rpm, BASE_MAX_RPM);
            return;
        }
    }

    // Active control: asymmetric slew-rate limiting (fast up, held slow down).
    // Upper bound is BOOST_TIER2_RPM rather than effective_cap so stepping down
    // from a boost tier glides smoothly instead of snapping by 500 RPM.
    if (st->demand_rpm > st->current_rpm) {
        st->drop_since = -1.0;
        double delta = st->demand_rpm - st->current_rpm;
        if (delta > RAMP_UP_STEP) delta = RAMP_UP_STEP;
        st->current_rpm += delta;
    } else if (st->demand_rpm < st->current_rpm) {
        if (st->drop_since < 0.0) st->drop_since = now_s;
        if ((now_s - st->drop_since) >= RAMP_DOWN_HOLD_SECONDS) {
            double delta = st->current_rpm - st->demand_rpm;
            if (delta > RAMP_DOWN_STEP) delta = RAMP_DOWN_STEP;
            st->current_rpm -= delta;
        }
    } else {
        st->drop_since = -1.0;
    }
    st->current_rpm = clamp_d(round(st->current_rpm), floor_rpm, BOOST_TIER2_RPM);

    // Cooldown return to OFF (0 RPM firmware auto)
    bool cool_now = (die_c <= SLEEP_DIE_C) &&
                    (chassis_c <= SLEEP_CHASSIS_C) &&
                    (fw_req_rpm < SLEEP_FW_RPM) &&
                    (tp == 0) &&
                    (st->boost_tier == 0);
    if (cool_now) {
        if (st->cool_since < 0.0) st->cool_since = now_s;
        if ((now_s - st->cool_since) >= SLEEP_HOLD_SECONDS &&
            st->current_rpm <= SLEEP_MAX_CURRENT_RPM) {
            st->active = false;
            st->current_rpm = 0.0;
            st->cool_since = -1.0;
            st->drop_since = -1.0;
            st->last_written_rpm = -1.0;
            st->reason = "idle";
            st->needs_release_to_firmware = true;
        }
    } else {
        st->cool_since = -1.0;
    }
}

// ---------------------------------------------------------------------------
// Mode override file, signals, SMC actuator helpers
// ---------------------------------------------------------------------------

typedef enum {
    MODE_AUTO = 0,
    MODE_MANUAL,
    MODE_FIRMWARE,
} DaemonMode;

static const char *mode_name(DaemonMode m) {
    switch (m) {
        case MODE_AUTO:     return "auto";
        case MODE_MANUAL:   return "manual";
        case MODE_FIRMWARE: return "firmware";
    }
    return "auto";
}

static DaemonMode read_mode_file(void) {
    FILE *f = fopen(MODE_PATH, "r");
    if (!f) return MODE_AUTO;
    char buf[64] = {0};
    if (fgets(buf, sizeof(buf), f)) {
        // strip trailing whitespace
        size_t len = strlen(buf);
        while (len > 0 && (buf[len - 1] == '\n' || buf[len - 1] == '\r' ||
                           buf[len - 1] == ' '  || buf[len - 1] == '\t')) {
            buf[--len] = '\0';
        }
    }
    fclose(f);
    if (strcmp(buf, "manual") == 0)   return MODE_MANUAL;
    if (strcmp(buf, "firmware") == 0) return MODE_FIRMWARE;
    return MODE_AUTO;
}

static volatile sig_atomic_t g_stop = 0;
static volatile sig_atomic_t g_hup  = 0;

static void on_term(int sig) { (void)sig; g_stop = 1; }
static void on_hup(int sig)  { (void)sig; g_hup  = 1; }

static double uptime_seconds(void) {
    struct timespec ts;
    clock_gettime(CLOCK_UPTIME_RAW, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static void sleep_interruptible(int seconds, long extra_ns) {
    struct timespec req = { .tv_sec = seconds, .tv_nsec = extra_ns };
    nanosleep(&req, NULL);
}

static void set_firmware_auto(const SensorInventory *inv) {
    for (int i = 0; i < inv->fan_count; i++) {
        char k[5];
        snprintf(k, sizeof(k), "F%dmd", i);
        smc_write_u8(fourcc(k), 0);
    }
}

static bool any_fan_not_manual(const SensorInventory *inv, const Telemetry *t) {
    for (int i = 0; i < inv->fan_count; i++) {
        if (t->fan_mode[i] != 1) return true;
    }
    return false;
}

static bool any_fan_manual(const SensorInventory *inv, const Telemetry *t) {
    for (int i = 0; i < inv->fan_count; i++) {
        if (t->fan_mode[i] == 1) return true;
    }
    return false;
}

static void set_manual_rpm(const SensorInventory *inv, double rpm) {
    for (int i = 0; i < inv->fan_count; i++) {
        char km[5], kt[5];
        snprintf(km, sizeof(km), "F%dmd", i);
        snprintf(kt, sizeof(kt), "F%dTg", i);
        smc_write_u8(fourcc(km), 1);
        smc_write_float(fourcc(kt), (float)rpm);
    }
}

// Brushless DC fans on Apple Silicon need ~5-6s of motor commutation lock-in
// when starting from 0 RPM. Prime gently at PRIME_RPM until moving.
static void prime_rotors(const SensorInventory *inv) {
    set_manual_rpm(inv, PRIME_RPM);
    for (int attempt = 0; attempt < 12 && !g_stop && !g_hup; attempt++) {
        if (read_mode_file() != MODE_AUTO) return;
        sleep_interruptible(0, 500000000L);
        bool all_moving = true;
        for (int i = 0; i < inv->fan_count; i++) {
            char k[5];
            double ac = 0;
            snprintf(k, sizeof(k), "F%dAc", i);
            if (!smc_read_number(fourcc(k), &ac) || ac < 500.0) {
                all_moving = false;
            }
        }
        if (all_moving) return;
    }
}

static void format_status(FILE *out,
                          DaemonMode mode,
                          const ControllerState *st,
                          const SensorInventory *inv,
                          const Telemetry *t,
                          bool dry_run) {
    const char *state_str = "idle";
    if (mode == MODE_MANUAL) {
        state_str = "paused-manual";
    } else if (mode == MODE_FIRMWARE) {
        state_str = "paused-firmware";
    } else if (st->active) {
        state_str = "active";
    }

    fprintf(out, "updated_epoch=%ld\n", (long)time(NULL));
    fprintf(out, "pid=%d\n", (int)getpid());
    fprintf(out, "mode=%s\n", mode_name(mode));
    fprintf(out, "state=%s\n", state_str);
    fprintf(out, "reason=%s\n", st->reason ? st->reason : "idle");
    fprintf(out, "dry_run=%d\n", dry_run ? 1 : 0);
    fprintf(out, "cpu_max_c=%.1f\n", t->cpu_max_c);
    fprintf(out, "gpu_max_c=%.1f\n", t->gpu_max_c);
    fprintf(out, "die_max_c=%.1f\n", t->die_max_c);
    fprintf(out, "chassis_max_c=%.1f\n", t->chassis_max_c);
    fprintf(out, "fw_req_rpm=%.0f\n", t->fw_req_rpm);
    fprintf(out, "thermal_pressure=%d\n", t->thermal_pressure);
    fprintf(out, "thermal_pressure_label=%s\n", thermal_pressure_label(t->thermal_pressure));
    fprintf(out, "demand_rpm=%.0f\n", st->demand_rpm);
    fprintf(out, "target_rpm=%.0f\n", st->active ? st->current_rpm : 0.0);
    fprintf(out, "max_cap_rpm=%.0f\n", st->effective_cap_rpm);
    fprintf(out, "base_cap_rpm=%.0f\n", BASE_MAX_RPM);
    fprintf(out, "boost_cap_rpm=%.0f\n", BOOST_TIER2_RPM);
    fprintf(out, "boost_tier=%d\n", st->boost_tier);
    fprintf(out, "cpu_sensors=%d\n", inv->cpu_count);
    fprintf(out, "gpu_sensors=%d\n", inv->gpu_count);
    fprintf(out, "fan_count=%d\n", inv->fan_count);
    for (int i = 0; i < inv->fan_count; i++) {
        const char *fm = (t->fan_mode[i] == 1) ? "manual"
                       : (t->fan_mode[i] == 0) ? "auto" : "unknown";
        fprintf(out, "fan%d_rpm=%.0f\n", i, t->fan_rpm[i]);
        fprintf(out, "fan%d_target=%.0f\n", i, t->fan_target[i]);
        fprintf(out, "fan%d_min=%.0f\n", i, inv->fan_min[i]);
        fprintf(out, "fan%d_max=%.0f\n", i, inv->fan_max[i]);
        fprintf(out, "fan%d_mode=%s\n", i, fm);
    }
}

static void write_status_file(DaemonMode mode,
                              const ControllerState *st,
                              const SensorInventory *inv,
                              const Telemetry *t) {
    FILE *f = fopen(STATUS_TMP_PATH, "w");
    if (!f) return;
    format_status(f, mode, st, inv, t, false);
    fclose(f);
    chmod(STATUS_TMP_PATH, 0644);
    rename(STATUS_TMP_PATH, STATUS_PATH);
}

static void write_pid_file(void) {
    FILE *f = fopen(PID_PATH, "w");
    if (!f) return;
    fprintf(f, "%d\n", (int)getpid());
    fclose(f);
    chmod(PID_PATH, 0644);
}

// ---------------------------------------------------------------------------
// Deterministic self-test (--self-test)
// ---------------------------------------------------------------------------

static int run_self_test(void) {
    int fails = 0;
#define CHECK(cond, msg) do { \
    if (!(cond)) { fprintf(stderr, "FAIL: %s\n", msg); fails++; } \
} while (0)

    // 1. Curve points
    CHECK(fabs(eval_curve(DIE_CURVE, 7, 40.0) - 1500.0) < 1.0, "die 40C -> 1500");
    CHECK(fabs(eval_curve(DIE_CURVE, 7, 55.0) - 1800.0) < 1.0, "die 55C -> 1800");
    CHECK(fabs(eval_curve(DIE_CURVE, 7, 70.0) - 3300.0) < 1.0, "die 70C -> 3300");
    CHECK(fabs(eval_curve(DIE_CURVE, 7, 85.0) - 5200.0) < 1.0, "die 85C -> 5200");
    CHECK(fabs(eval_curve(DIE_CURVE, 7, 90.0) - 5500.0) < 1.0, "die 90C -> 5500");
    CHECK(fabs(eval_curve(DIE_CURVE, 7, 105.0) - 5500.0) < 1.0, "die 105C capped at 5500");

    CHECK(fabs(eval_curve(CHASSIS_CURVE, 4, 31.0) - 0.0) < 1.0, "chassis 31C -> 0");
    CHECK(fabs(eval_curve(CHASSIS_CURVE, 4, 35.0) - 3000.0) < 1.0, "chassis 35C -> 3000");
    CHECK(fabs(eval_curve(CHASSIS_CURVE, 4, 39.0) - 5500.0) < 1.0, "chassis 39C -> 5500");

    // 2. Idle stays OFF on single brief blip to 56C
    ControllerState st;
    controller_reset(&st);
    controller_step(&st, 0.0, 45.0, 28.0, 0.0, 0, 0.0, 1350.0, 5349.0);
    CHECK(!st.active && st.current_rpm == 0.0, "stays off at 45C");
    controller_step(&st, 2.0, 56.0, 28.0, 0.0, 0, 0.0, 1350.0, 5349.0);
    CHECK(!st.active, "single 56C blip does not wake fans");
    controller_step(&st, 4.0, 48.0, 28.0, 0.0, 0, 0.0, 1350.0, 5349.0);
    CHECK(!st.active && st.warm_ticks == 0, "warm_ticks resets after blip");

    // 3. Sustained 56C (2 ticks) wakes and primes gently at 1800
    controller_step(&st, 6.0, 56.0, 28.0, 0.0, 0, 0.0, 1350.0, 5349.0);
    controller_step(&st, 8.0, 56.0, 28.0, 0.0, 0, 0.0, 1350.0, 5349.0);
    CHECK(st.active && st.needs_prime && fabs(st.current_rpm - 1800.0) < 1.0,
          "sustained 56C wakes & primes at 1800");

    // 4. Sudden heavy CPU load (93C die, cool chassis, low fc0T, nominal) caps at 5500 (no boost)
    controller_step(&st, 10.0, 88.0, 25.0, 1374.0, 0, 1800.0, 1350.0, 5349.0);
    CHECK(fabs(st.current_rpm - 2550.0) < 1.0, "fast ramp up +750 first tick");
    for (int i = 1; i <= 20; i++) {
        controller_step(&st, 10.0 + i * 2.0, 93.0, 25.0, 1374.0, 0, st.current_rpm, 1350.0, 5349.0);
    }
    CHECK(fabs(st.current_rpm - 5500.0) < 1.0 && st.boost_tier == 0 &&
          fabs(st.effective_cap_rpm - 5500.0) < 1.0,
          "hot CPU-only compile stays capped at 5500 without boost");

    // 5. Load drops to 42C: holds 10s, then ramps down -150 RPM/tick, then sleeps after 30s at <=1800
    double t = 52.0;
    controller_step(&st, t, 42.0, 28.0, 0.0, 0, 5500.0, 1350.0, 5349.0);
    CHECK(fabs(st.current_rpm - 5500.0) < 1.0, "holds RPM during initial drop");
    controller_step(&st, t + 8.0, 42.0, 28.0, 0.0, 0, 5500.0, 1350.0, 5349.0);
    CHECK(fabs(st.current_rpm - 5500.0) < 1.0, "still holding at 8s (<10s)");
    controller_step(&st, t + 10.0, 42.0, 28.0, 0.0, 0, 5500.0, 1350.0, 5349.0);
    CHECK(fabs(st.current_rpm - 5350.0) < 1.0, "starts ramping down -150 at 10s");
    double sim_t = t + 12.0;
    for (int i = 0; i < 60 && st.active; i++, sim_t += 2.0) {
        controller_step(&st, sim_t, 42.0, 28.0, 0.0, 0, st.current_rpm, 1350.0, 5349.0);
    }
    CHECK(!st.active && st.needs_release_to_firmware, "returns to 0 RPM firmware auto once cool");

    // 6. Immediate wake at 62C & firmware floor respected (capped at 5500 before boost timer)
    controller_reset(&st);
    controller_step(&st, 100.0, 65.0, 30.0, 5349.0, 0, 5350.0, 1350.0, 5349.0);
    CHECK(st.active && !st.needs_prime && fabs(st.current_rpm - 5350.0) < 1.0,
          "takes over smoothly from already-spinning fans without prime dip");
    CHECK(strcmp(st.reason, "firmware") == 0 && fabs(st.demand_rpm - 5349.0) < 1.0 && st.boost_tier == 0,
          "respects Apple firmware fc0T floor before boost timer elapses");

    // 7. Chassis heat-soak guard overrides cool die
    controller_reset(&st);
    controller_step(&st, 200.0, 52.0, 37.5, 0.0, 0, 2000.0, 1350.0, 5349.0);
    CHECK(st.active && strcmp(st.reason, "chassis") == 0 && st.demand_rpm >= 4800.0 && st.boost_tier == 0,
          "chassis heat-soak guard ramps fans even when die is 52C");

    // 8. Thermal pressure fair (1) enters Tier 1 (6000) after 4s, escalates to Tier 2 (6500) after 30s
    controller_reset(&st);
    controller_step(&st, 300.0, 78.0, 31.4, 5349.0, 1, 5500.0, 1350.0, 5349.0);
    CHECK(st.boost_tier == 0, "fair does not boost on first tick (0s < 4s)");
    controller_step(&st, 302.0, 78.0, 31.4, 5349.0, 1, 5500.0, 1350.0, 5349.0);
    CHECK(st.boost_tier == 0, "fair still debouncing at 2s");
    controller_step(&st, 304.0, 78.0, 31.4, 5349.0, 1, 5500.0, 1350.0, 5349.0);
    CHECK(st.boost_tier == 1 && fabs(st.demand_rpm - 6000.0) < 1.0 &&
          strcmp(st.reason, "thermal-boost") == 0 && fabs(st.current_rpm - 6000.0) < 1.0,
          "fair held 4s unlocks Tier 1 (6000 RPM)");
    controller_step(&st, 332.0, 78.0, 31.4, 5349.0, 1, 6000.0, 1350.0, 5349.0);
    CHECK(st.boost_tier == 1, "still Tier 1 at 28s (<30s)");
    controller_step(&st, 334.0, 78.0, 31.4, 5349.0, 1, 6000.0, 1350.0, 5349.0);
    CHECK(st.boost_tier == 2 && fabs(st.demand_rpm - 6500.0) < 1.0 &&
          fabs(st.current_rpm - 6500.0) < 1.0,
          "persistent fair for 30s at Tier 1 escalates to Tier 2 (6500 RPM)");

    // 9. Stepping down from Tier 2 -> Tier 1 -> Tier 0 uses hysteresis & smooth slew (no 500 RPM snap)
    controller_step(&st, 340.0, 75.0, 35.0, 4000.0, 0, 6500.0, 1350.0, 5349.0);
    CHECK(st.boost_tier == 2 && fabs(st.current_rpm - 6500.0) < 1.0,
          "holds Tier 2 when thermal pressure first clears");
    controller_step(&st, 368.0, 75.0, 35.0, 4000.0, 0, 6500.0, 1350.0, 5349.0);
    CHECK(st.boost_tier == 2, "still holding Tier 2 at 28s (<30s)");
    controller_step(&st, 370.0, 75.0, 35.0, 4000.0, 0, 6500.0, 1350.0, 5349.0);
    CHECK(st.boost_tier == 1 && fabs(st.demand_rpm - 6000.0) < 1.0 &&
          fabs(st.current_rpm - 6500.0) < 1.0,
          "steps down Tier 2 -> Tier 1 at 30s without snapping current_rpm");
    controller_step(&st, 380.0, 75.0, 35.0, 4000.0, 0, 6500.0, 1350.0, 5349.0);
    CHECK(fabs(st.current_rpm - 6350.0) < 1.0,
          "glides down smoothly (-150 RPM) after 10s ramp-down hold");
    controller_step(&st, 400.0, 75.0, 35.0, 4000.0, 0, 6000.0, 1350.0, 5349.0);
    CHECK(st.boost_tier == 1, "Tier 1 clear hold starts on tick after step-down");
    controller_step(&st, 412.0, 75.0, 35.0, 4000.0, 0, 6000.0, 1350.0, 5349.0);
    CHECK(st.boost_tier == 0 && fabs(st.effective_cap_rpm - 5500.0) < 1.0,
          "steps down Tier 1 -> Tier 0 once clear for 30s");

    // 10. Serious thermal pressure (>=2) jumps immediately to Tier 2 (6500)
    controller_reset(&st);
    controller_step(&st, 500.0, 82.0, 34.0, 5000.0, 2, 5500.0, 1350.0, 5349.0);
    CHECK(st.boost_tier == 2 && fabs(st.demand_rpm - 6500.0) < 1.0 &&
          strcmp(st.reason, "thermal-boost") == 0,
          "serious thermal pressure immediately unlocks Tier 2 (6500 RPM)");

    // 11. Firmware fc0T pegged >=96% of F0Mx for 30s unlocks Tier 1 only (never Tier 2 alone)
    controller_reset(&st);
    controller_step(&st, 600.0, 78.0, 33.0, 5349.0, 0, 5500.0, 1350.0, 5349.0);
    CHECK(st.boost_tier == 0, "fc0T peg does not boost immediately");
    controller_step(&st, 628.0, 78.0, 33.0, 5349.0, 0, 5500.0, 1350.0, 5349.0);
    CHECK(st.boost_tier == 0, "fc0T peg still waiting at 28s");
    controller_step(&st, 630.0, 78.0, 33.0, 5349.0, 0, 5500.0, 1350.0, 5349.0);
    CHECK(st.boost_tier == 1 && strcmp(st.reason, "firmware-boost") == 0 &&
          fabs(st.demand_rpm - 6000.0) < 1.0,
          "sustained fc0T peg (30s) unlocks Tier 1 (6000 RPM)");
    controller_step(&st, 700.0, 78.0, 33.0, 5349.0, 0, 6000.0, 1350.0, 5349.0);
    CHECK(st.boost_tier == 1, "fc0T peg alone stays at Tier 1 (does not escalate to 6500)");

    // 12. Chassis heat soak >=38C for 20s unlocks Tier 1; >=39.5C for 20s escalates to Tier 2
    controller_reset(&st);
    controller_step(&st, 800.0, 72.0, 38.2, 3000.0, 0, 5500.0, 1350.0, 5349.0);
    CHECK(st.boost_tier == 0, "chassis 38.2C waits 20s before boosting");
    controller_step(&st, 820.0, 72.0, 38.2, 3000.0, 0, 5500.0, 1350.0, 5349.0);
    CHECK(st.boost_tier == 1 && strcmp(st.reason, "chassis-boost") == 0,
          "chassis >=38C for 20s unlocks Tier 1 (6000 RPM)");
    controller_step(&st, 822.0, 72.0, 39.6, 3000.0, 0, 6000.0, 1350.0, 5349.0);
    controller_step(&st, 842.0, 72.0, 39.6, 3000.0, 0, 6000.0, 1350.0, 5349.0);
    CHECK(st.boost_tier == 2 && fabs(st.demand_rpm - 6500.0) < 1.0 &&
          strcmp(st.reason, "chassis-boost") == 0,
          "chassis >=39.5C for 20s escalates to Tier 2 (6500 RPM)");
    // Dropping to 37.0C clears Tier 2 (>38.0 hold) after 30s, but holds Tier 1 (>36.5 hold)
    controller_step(&st, 850.0, 72.0, 37.0, 3000.0, 0, 6500.0, 1350.0, 5349.0);
    controller_step(&st, 880.0, 72.0, 37.0, 3000.0, 0, 6500.0, 1350.0, 5349.0);
    CHECK(st.boost_tier == 1, "chassis 37.0C steps down Tier 2 -> Tier 1 after 30s");
    controller_step(&st, 950.0, 72.0, 37.0, 3000.0, 0, 6000.0, 1350.0, 5349.0);
    CHECK(st.boost_tier == 1, "chassis 37.0C stays in Tier 1 (hysteresis hold >36.5C)");

#undef CHECK
    if (fails == 0) {
        printf("self-test: ALL PASSED\n");
        return 0;
    }
    fprintf(stderr, "self-test: %d FAILED\n", fails);
    return 1;
}

// ---------------------------------------------------------------------------
// Main daemon loop
// ---------------------------------------------------------------------------

int main(int argc, char **argv) {
    bool dry_run = false;
    bool once = false;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--self-test") == 0) {
            return run_self_test();
        } else if (strcmp(argv[i], "--dry-run") == 0) {
            dry_run = true;
        } else if (strcmp(argv[i], "--once") == 0) {
            once = true;
            dry_run = true;
        } else {
            fprintf(stderr, "usage: %s [--dry-run | --once | --self-test]\n", argv[0]);
            return 1;
        }
    }

    if (!dry_run && geteuid() != 0) {
        fprintf(stderr, "fan-daemon: must run as root (or pass --dry-run / --once)\n");
        return 1;
    }

    struct sigaction sa_term = {0};
    sa_term.sa_handler = on_term;
    sigaction(SIGTERM, &sa_term, NULL);
    sigaction(SIGINT,  &sa_term, NULL);

    struct sigaction sa_hup = {0};
    sa_hup.sa_handler = on_hup;
    sigaction(SIGHUP, &sa_hup, NULL);

    if (smc_open() != KERN_SUCCESS) {
        fprintf(stderr, "fan-daemon: failed to open AppleSMC\n");
        return 1;
    }

    SensorInventory inv;
    if (!discover_sensors(&inv)) {
        fprintf(stderr, "fan-daemon: failed to discover SMC thermal sensors\n");
        smc_close();
        return 1;
    }

    if (inv.fan_count <= 0) {
        fprintf(stderr, "fan-daemon: no fans detected (FNum=%d); exiting cleanly\n", inv.fan_count);
        smc_close();
        return 0;
    }

    double hw_min_rpm = inv.fan_min[0];
    double hw_fw_max_rpm = inv.fan_max[0];
    for (int i = 1; i < inv.fan_count; i++) {
        if (inv.fan_min[i] > hw_min_rpm) hw_min_rpm = inv.fan_min[i];
        if (inv.fan_max[i] > 0.0 && inv.fan_max[i] < hw_fw_max_rpm) {
            hw_fw_max_rpm = inv.fan_max[i];
        }
    }

    thermal_pressure_open();

    if (!dry_run) {
        write_pid_file();
        fprintf(stderr, "fan-daemon: started (pid=%d, fans=%d, cpu_keys=%d, gpu_keys=%d, chassis_keys=%d, cap=%.0f, boost=%.0f/%.0f, fw_max=%.0f)\n",
                (int)getpid(), inv.fan_count, inv.cpu_count, inv.gpu_count, inv.chassis_count,
                BASE_MAX_RPM, BOOST_TIER1_RPM, BOOST_TIER2_RPM, hw_fw_max_rpm);
    }

    ControllerState st;
    controller_reset(&st);

    DaemonMode prev_mode = read_mode_file();
    time_t last_wall = time(NULL);
    int consecutive_errors = 0;

    while (!g_stop) {
        g_hup = 0;
        DaemonMode mode = dry_run ? MODE_AUTO : read_mode_file();

        // Detect sleep/wake jump (>10s wall clock elapsed for a 2s tick)
        time_t now_wall = time(NULL);
        bool woke_from_sleep = (now_wall - last_wall) > 10;
        last_wall = now_wall;

        if (mode != prev_mode) {
            if (!dry_run) {
                fprintf(stderr, "fan-daemon: mode %s -> %s\n", mode_name(prev_mode), mode_name(mode));
            }
            controller_reset(&st);
            if (!dry_run && mode == MODE_FIRMWARE) {
                set_firmware_auto(&inv);
            }
            prev_mode = mode;
        } else if (woke_from_sleep && mode == MODE_AUTO) {
            if (!dry_run) {
                fprintf(stderr, "fan-daemon: wake detected; resyncing controller\n");
            }
            controller_reset(&st);
        }

        Telemetry tel;
        if (!read_telemetry(&inv, &tel)) {
            consecutive_errors++;
            smc_close();
            if (smc_open() == KERN_SUCCESS) {
                discover_sensors(&inv);
            }
            if (!dry_run && consecutive_errors >= 3 && mode == MODE_AUTO && st.active) {
                fprintf(stderr, "fan-daemon: sensor read errors (%d); failing safe to firmware auto\n",
                        consecutive_errors);
                set_firmware_auto(&inv);
                controller_reset(&st);
            }
            if (once) break;
            sleep_interruptible(POLL_SECONDS, 0);
            continue;
        }
        consecutive_errors = 0;

        if (mode == MODE_AUTO) {
            double now_s = uptime_seconds();
            int prev_boost_tier = st.boost_tier;
            controller_step(&st, now_s, tel.die_max_c, tel.chassis_max_c,
                            tel.fw_req_rpm, tel.thermal_pressure,
                            tel.min_fan_actual_rpm, hw_min_rpm, hw_fw_max_rpm);
            if (!dry_run && st.boost_tier != prev_boost_tier) {
                fprintf(stderr,
                        "fan-daemon: boost tier %d -> %d (reason=%s, cap=%.0f, thermal=%s, die=%.1f, chassis=%.1f, fc0T=%.0f)\n",
                        prev_boost_tier, st.boost_tier,
                        st.reason ? st.reason : "idle",
                        st.effective_cap_rpm,
                        thermal_pressure_label(tel.thermal_pressure),
                        tel.die_max_c, tel.chassis_max_c, tel.fw_req_rpm);
            }

            if (!dry_run) {
                // Re-check mode file right before any SMC write to prevent race with CLI.
                DaemonMode fresh_mode = read_mode_file();
                if (fresh_mode != MODE_AUTO) {
                    prev_mode = fresh_mode;
                    controller_reset(&st);
                    if (fresh_mode == MODE_FIRMWARE) set_firmware_auto(&inv);
                } else if (st.needs_release_to_firmware || (!st.active && any_fan_manual(&inv, &tel))) {
                    set_firmware_auto(&inv);
                } else if (st.active) {
                    if (st.needs_prime) {
                        prime_rotors(&inv);
                        st.last_written_rpm = PRIME_RPM;
                    }
                    bool mode_drifted = any_fan_not_manual(&inv, &tel);
                    bool target_changed = (st.last_written_rpm < 0.0) ||
                                          (fabs(st.current_rpm - st.last_written_rpm) >= WRITE_DEADBAND_RPM);
                    if (read_mode_file() == MODE_AUTO && (mode_drifted || target_changed)) {
                        set_manual_rpm(&inv, st.current_rpm);
                        st.last_written_rpm = st.current_rpm;
                    }
                }
            }
        }

        if (dry_run) {
            format_status(stdout, mode, &st, &inv, &tel, true);
            fflush(stdout);
            if (once) break;
        } else {
            write_status_file(mode, &st, &inv, &tel);
        }

        sleep_interruptible(POLL_SECONDS, 0);
    }

    if (!dry_run) {
        DaemonMode final_mode = read_mode_file();
        if (final_mode != MODE_MANUAL) {
            set_firmware_auto(&inv);
        }
        unlink(PID_PATH);
        unlink(STATUS_PATH);
        fprintf(stderr, "fan-daemon: stopped cleanly\n");
    }

    thermal_pressure_close();
    smc_close();
    return 0;
}
