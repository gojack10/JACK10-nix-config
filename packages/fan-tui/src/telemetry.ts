import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFile, spawn, spawnSync, type ChildProcess } from "node:child_process";
import { fileURLToPath } from "node:url";

/**
 * Two sources, merged:
 *
 * - `fan-sense`, this project's own read-only SMC reader, streams fan speeds ten times a second
 *   and temperatures twice a second. It is what makes the screen follow the fans closely.
 * - /var/run/fan-auto.status, which the `fan` CLI's root daemon (com.jack.fan-auto) rewrites every
 *   2 s, says what the longevity curve is doing and why. /var/run/fan-auto.mode says at once
 *   whether the curve has been paused for a pinned speed or for Apple firmware.
 *
 * Without `fan-sense` the status file alone still works, 2 s behind. With neither, one rootless
 * `fan-daemon --once` probe every 2 s supplies the same fields.
 */

const STALE_AFTER_SEC = 8;
const PROBE_EVERY_MS = 2000;
/** The status file changes every 2 s; reading it more often than this buys nothing. */
const STATUS_EVERY_MS = 400;
/** A stream that has said nothing for this long has stopped. */
const LIVE_FOR_MS = 1500;
const RESPAWN_AFTER_MS = 5000;

export type FanMode = "auto" | "manual" | "firmware";

export interface FanReading {
  rpm: number;
  target: number;
  min: number;
  max: number;
  /** The fan's own SMC mode: `manual` when something pins it, `auto` under Apple firmware. */
  mode: string;
}

export interface Snapshot {
  /** `daemon` while the curve's daemon is running, `direct` when only the SMC answers, `none` with no data. */
  source: "daemon" | "direct" | "none";
  mode: FanMode;
  /** The curve's own state: active, idle, paused-manual or paused-firmware. */
  state: string;
  /** What drives the curve now: die, chassis, firmware, thermal-boost, chassis-boost, firmware-boost or idle. */
  reason: string;
  cpuC: number | null;
  gpuC: number | null;
  dieC: number | null;
  chassisC: number | null;
  firmwareRpm: number | null;
  curveRpm: number | null;
  capRpm: number;
  baseCapRpm: number;
  boostCapRpm: number;
  boostTier: number;
  thermalPressure: number;
  thermalPressureLabel: string;
  fans: FanReading[];
  /** Mean of the fans' measured speeds: what the rotor spins at. */
  rpm: number;
  /** The speed the fans are being asked for: 0 while the curve parks them, null under firmware control. */
  targetRpm: number | null;
}

export interface Paths {
  statusFile: string;
  modeFile: string;
  fanBin: string;
  probeBin: string;
  /** The built `fan-sense` reader, or "" to do without it. */
  senseBin: string;
}

function firstExisting(candidates: string[], fallback: string): string {
  for (const candidate of candidates) {
    if (candidate && fs.existsSync(candidate)) return candidate;
  }
  return fallback;
}

export function resolvePaths(statusFile?: string): Paths {
  const home = os.homedir();
  const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
  const sense = process.env.FAN_TUI_SENSE ?? path.join(root, ".build/fan-sense");
  const status = statusFile ?? process.env.FAN_TUI_STATUS ?? "/var/run/fan-auto.status";
  return {
    statusFile: status,
    modeFile: status.replace(/\.status$/, ".mode"),
    senseBin: sense !== "off" && fs.existsSync(sense) ? sense : "",
    fanBin:
      process.env.FAN_TUI_FAN ??
      firstExisting([path.join(home, ".local/bin/fan")], "fan"),
    probeBin:
      process.env.FAN_TUI_PROBE ??
      firstExisting([path.join(home, ".nix-profile/bin/fan-daemon")], "fan-daemon"),
  };
}

function parseFields(text: string): Map<string, string> {
  const fields = new Map<string, string>();
  for (const line of text.split("\n")) {
    const eq = line.indexOf("=");
    if (eq > 0) fields.set(line.slice(0, eq).trim(), line.slice(eq + 1).trim());
  }
  return fields;
}

function num(fields: Map<string, string>, key: string): number | null {
  const raw = fields.get(key);
  if (raw === undefined || raw === "") return null;
  const value = Number(raw);
  return Number.isFinite(value) ? value : null;
}

const EMPTY: Snapshot = {
  source: "none",
  mode: "firmware",
  state: "unknown",
  reason: "idle",
  cpuC: null,
  gpuC: null,
  dieC: null,
  chassisC: null,
  firmwareRpm: null,
  curveRpm: null,
  capRpm: 5500,
  baseCapRpm: 5500,
  boostCapRpm: 6500,
  boostTier: 0,
  thermalPressure: 0,
  thermalPressureLabel: "nominal",
  fans: [],
  rpm: 0,
  targetRpm: null,
};

/** A status file's fields, or a `fan-daemon --once` probe's, which print the same ones. */
function fromFields(fields: Map<string, string>, source: "daemon" | "direct"): Snapshot {
  const count = Math.max(0, Math.min(8, num(fields, "fan_count") ?? 0));
  const fans: FanReading[] = [];
  for (let i = 0; i < count; i += 1) {
    fans.push({
      rpm: num(fields, `fan${i}_rpm`) ?? 0,
      target: num(fields, `fan${i}_target`) ?? 0,
      min: num(fields, `fan${i}_min`) ?? 0,
      max: num(fields, `fan${i}_max`) ?? 0,
      mode: fields.get(`fan${i}_mode`) ?? "unknown",
    });
  }
  const raw = fields.get("mode");
  return {
    ...EMPTY,
    source,
    mode: raw === "manual" ? "manual" : raw === "firmware" ? "firmware" : "auto",
    state: fields.get("state") ?? "unknown",
    reason: fields.get("reason") ?? "idle",
    cpuC: num(fields, "cpu_max_c"),
    gpuC: num(fields, "gpu_max_c"),
    dieC: num(fields, "die_max_c"),
    chassisC: num(fields, "chassis_max_c"),
    firmwareRpm: num(fields, "fw_req_rpm"),
    curveRpm: num(fields, "demand_rpm"),
    capRpm: num(fields, "max_cap_rpm") ?? 5500,
    baseCapRpm: num(fields, "base_cap_rpm") ?? 5500,
    boostCapRpm: num(fields, "boost_cap_rpm") ?? 6500,
    boostTier: num(fields, "boost_tier") ?? 0,
    thermalPressure: num(fields, "thermal_pressure") ?? 0,
    thermalPressureLabel: fields.get("thermal_pressure_label") ?? "nominal",
    fans,
  };
}

/** One line of `fan-sense`: fans every tick, temperatures as of its last slow read. */
interface Live {
  atMs: number;
  fans: { rpm: number; target: number; mode: string }[];
  cpuC: number | null;
  gpuC: number | null;
  chassisC: number | null;
  firmwareRpm: number | null;
}

function parseLive(line: string): Live | null {
  const live: Live = { atMs: Date.now(), fans: [], cpuC: null, gpuC: null, chassisC: null, firmwareRpm: null };
  const known = (raw: string): number | null => {
    const value = Number(raw);
    return Number.isFinite(value) && value >= 0 ? value : null;
  };
  for (const pair of line.trim().split(/\s+/)) {
    const eq = pair.indexOf("=");
    if (eq <= 0) continue;
    const key = pair.slice(0, eq);
    const value = pair.slice(eq + 1);
    const fan = /^f(\d)$/.exec(key);
    if (fan) {
      const [rpm, target, mode] = value.split(",").map(Number);
      if (!Number.isFinite(rpm)) return null;
      live.fans[Number(fan[1])] = {
        rpm: rpm!,
        target: Number.isFinite(target) ? target! : 0,
        mode: mode === 1 ? "manual" : mode === 0 ? "auto" : "unknown",
      };
    } else if (key === "cpu") live.cpuC = known(value);
    else if (key === "gpu") live.gpuC = known(value);
    else if (key === "chassis") live.chassisC = known(value);
    else if (key === "fw") live.firmwareRpm = known(value);
  }
  return live.fans.length > 0 ? live : null;
}

export function createTelemetry(paths: Paths) {
  let probed: Snapshot | null = null;
  let probing = false;
  let lastProbeMs = 0;

  let status: Snapshot | null = null;
  let statusReadMs = 0;

  let live: Live | null = null;
  let sense: ChildProcess | null = null;
  let senseStartedMs = 0;
  let disposed = false;

  const readStatus = (): Snapshot | null => {
    const now = Date.now();
    if (now - statusReadMs < STATUS_EVERY_MS) return status;
    statusReadMs = now;
    status = null;
    try {
      const fields = parseFields(fs.readFileSync(paths.statusFile, "utf8"));
      const updated = num(fields, "updated_epoch");
      if (updated !== null && now / 1000 - updated <= STALE_AFTER_SEC) {
        status = fromFields(fields, "daemon");
      }
    } catch {
      // No status file: the daemon is not installed or not running.
    }
    return status;
  };

  /** The mode the `fan` CLI last asked the daemon for: the file exists only while paused. */
  const readMode = (): FanMode => {
    try {
      const raw = fs.readFileSync(paths.modeFile, "utf8").trim();
      return raw === "manual" ? "manual" : raw === "firmware" ? "firmware" : "auto";
    } catch {
      return "auto";
    }
  };

  const probe = (): void => {
    if (probing || Date.now() - lastProbeMs < PROBE_EVERY_MS) return;
    probing = true;
    lastProbeMs = Date.now();
    execFile(paths.probeBin, ["--once"], { timeout: 5000 }, (error, stdout) => {
      probing = false;
      probed = error ? null : fromFields(parseFields(stdout), "direct");
    });
  };

  const startSense = (): void => {
    if (disposed || sense || paths.senseBin === "") return;
    if (Date.now() - senseStartedMs < RESPAWN_AFTER_MS) return;
    senseStartedMs = Date.now();
    const child = spawn(paths.senseBin, [], { stdio: ["ignore", "pipe", "ignore"] });
    sense = child;
    let buffered = "";
    child.stdout?.setEncoding("utf8");
    child.stdout?.on("data", (chunk: string) => {
      buffered += chunk;
      const end = buffered.lastIndexOf("\n");
      if (end < 0) return;
      // Only the newest whole line matters.
      const start = buffered.lastIndexOf("\n", end - 1) + 1;
      live = parseLive(buffered.slice(start, end)) ?? live;
      buffered = buffered.slice(end + 1);
    });
    const gone = (): void => {
      if (sense === child) sense = null;
    };
    child.on("error", gone);
    child.on("exit", gone);
  };

  return {
    /**
     * The newest reading. Cheap enough to call every frame: at most one small file read, with
     * the stream and any probe running on their own. `background` false reads only what is
     * already there, for a one-off render.
     */
    read(background = true): Snapshot {
      if (background) startSense();
      const now = Date.now();
      const fresh = live !== null && now - live.atMs <= LIVE_FOR_MS ? live : null;
      const daemon = readStatus();

      let snap: Snapshot;
      if (daemon) {
        snap = { ...daemon };
      } else if (fresh) {
        snap = { ...EMPTY, source: "direct" };
      } else {
        if (background) probe();
        snap = probed ? { ...probed } : { ...EMPTY };
      }

      if (fresh) {
        snap.fans = fresh.fans.map((fan, i) => ({
          ...fan,
          min: daemon?.fans[i]?.min ?? 0,
          max: daemon?.fans[i]?.max ?? 0,
        }));
        snap.cpuC = fresh.cpuC ?? snap.cpuC;
        snap.gpuC = fresh.gpuC ?? snap.gpuC;
        snap.chassisC = fresh.chassisC ?? snap.chassisC;
        snap.firmwareRpm = fresh.firmwareRpm ?? snap.firmwareRpm;
        if (snap.cpuC !== null || snap.gpuC !== null) {
          snap.dieC = Math.max(snap.cpuC ?? -Infinity, snap.gpuC ?? -Infinity);
        }
      }

      const fans = snap.fans;
      const pinned = fans.length > 0 && fans.every((fan) => fan.mode === "manual");
      if (snap.source === "daemon") {
        // The mode file changes the moment the CLI is used; the status file follows within 2 s.
        const mode = readMode();
        if (mode !== snap.mode) snap.reason = "idle";
        snap.mode = mode;
        snap.state = mode === "auto" ? (pinned ? "active" : "idle") : `paused-${mode}`;
      } else if (snap.source === "direct") {
        // With no daemon, the fans' own SMC mode says who is in charge.
        snap.mode = pinned ? "manual" : "firmware";
        snap.state = "no-daemon";
      }
      snap.rpm = fans.length > 0 ? fans.reduce((sum, fan) => sum + fan.rpm, 0) / fans.length : 0;
      snap.targetRpm =
        snap.source === "none" || snap.mode === "firmware" ? null : pinned ? fans[0]!.target : 0;
      return snap;
    },

    /** Whether the fast stream is what `read` is returning speeds from. */
    streaming: (): boolean => live !== null && Date.now() - live.atMs <= LIVE_FOR_MS,

    dispose(): void {
      disposed = true;
      sense?.kill();
      sense = null;
    },
  };
}

export type Telemetry = ReturnType<typeof createTelemetry>;

/** Whether sudo will run without asking: its timestamp is still fresh for this terminal. */
export function sudoIsCached(): boolean {
  return spawnSync("sudo", ["-n", "true"], { stdio: "ignore" }).status === 0;
}

export interface FanResult {
  ok: boolean;
  message: string;
}

function firstLine(text: string): string {
  const lines = text.split("\n").map((line) => line.trim()).filter(Boolean);
  return lines[0] ?? "";
}

/** Runs `fan ARGS` with no terminal: only for when sudo is already cached. */
export function runFanQuiet(paths: Paths, args: string[]): Promise<FanResult> {
  return new Promise((resolve) => {
    execFile(
      paths.fanBin,
      args,
      { timeout: 30_000, env: { ...process.env, FAN_NO_SUDO_PROMPT: "1" } },
      (error, stdout, stderr) => {
        if (error) {
          resolve({ ok: false, message: firstLine(stderr) || firstLine(stdout) || error.message });
        } else {
          resolve({ ok: true, message: firstLine(stdout) || `fan ${args.join(" ")} done` });
        }
      },
    );
  });
}

/** Runs `fan ARGS` on the terminal itself, so sudo can ask for the password or Touch ID. */
export function runFanOnTerminal(paths: Paths, args: string[]): FanResult {
  const result = spawnSync(paths.fanBin, args, { stdio: "inherit" });
  if (result.status === 0) return { ok: true, message: `fan ${args.join(" ")} done` };
  return { ok: false, message: `fan ${args.join(" ")} did not run (sudo declined or failed)` };
}
