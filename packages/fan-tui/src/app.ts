import { createTestTui, runTui, standardComponents, type Spec } from "@json-render/tui";
import { createFanComponents, type Toast, type View } from "./components.ts";
import { createRotor, slowMotionFor } from "./rotor.ts";
import {
  createTelemetry,
  resolvePaths,
  runFanOnTerminal,
  runFanQuiet,
  sudoIsCached,
  type Paths,
  type Telemetry,
} from "./telemetry.ts";
import { P, fanTheme, fmtRpm } from "./theme.ts";

/** How often the screen takes a new reading; the fans' tachometers refresh about 6 times a second. */
const POLL_MS = 100;
/** Manual speeds step by this much, between the floor and ceiling below. */
const RPM_STEP = 250;
const RPM_FLOOR = 1500;
/** Both fans held 7,000 rpm in the November 29 ramp; nothing higher has been tried. */
const RPM_CEILING = 7000;

interface Args {
  test: boolean;
  columns: number;
  rows: number;
  fps: number;
  statusFile?: string;
}

function parseArgs(): Args {
  const argv = process.argv.slice(2);
  const args: Args = { test: false, columns: 100, rows: 30, fps: 60 };
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    const next = argv[i + 1];
    if (arg === "--test") args.test = true;
    else if (arg === "--cols" && next) {
      args.columns = Math.max(24, Number.parseInt(next, 10) || 100);
      i += 1;
    } else if (arg === "--rows" && next) {
      args.rows = Math.max(10, Number.parseInt(next, 10) || 30);
      i += 1;
    } else if (arg === "--fps" && next) {
      args.fps = Math.max(5, Math.min(60, Number.parseInt(next, 10) || 60));
      i += 1;
    } else if (arg === "--status-file" && next) {
      args.statusFile = next;
      i += 1;
    } else if (arg === "--help" || arg === "-h") {
      console.log("usage: fan tui [--fps N] [--status-file PATH] [--test [--cols N] [--rows N]]");
      process.exit(0);
    }
  }
  return args;
}

// The layout never changes and the components read live values out of band, so the spec is fixed.
const SPEC: Spec = {
  root: "root",
  elements: {
    root: {
      type: "Stack",
      props: { direction: "vertical", gap: 0, bg: P.bg },
      children: ["header", "stage", "footer"],
    },
    header: { type: "FanHeader", props: { size: 2 }, children: [] },
    stage: { type: "FanStage", props: { size: -1 }, children: [] },
    footer: { type: "FanFooter", props: { size: 2 }, children: [] },
  },
};

function runHeadlessTest(args: Args, paths: Paths): void {
  const telemetry = createTelemetry(paths);
  try {
    const view: View = { snapshot: telemetry.read(false), setpoint: null, toast: null, busy: false };
    const rotor = createRotor(slowMotionFor(args.fps));
    const app = createTestTui({
      spec: SPEC,
      components: { ...standardComponents, ...createFanComponents(() => view, rotor) },
      theme: fanTheme,
      fps: args.fps,
      columns: args.columns,
      rows: args.rows,
    });
    app.settle();
    console.log(`===== ${args.columns}x${args.rows} · source ${view.snapshot.source} · ${fmtRpm(view.snapshot.rpm)} rpm =====`);
    console.log(app.screen().join("\n"));

    // A quarter second on, with a speed dialled in: the blades are in motion and the pin line shows.
    view.setpoint = 3000;
    for (let i = 0; i < 15; i += 1) app.tui.advance(1000 / 60);
    console.log(`===== +250 ms, setpoint 3,000 =====`);
    console.log(app.screen().join("\n"));
  } finally {
    telemetry.dispose();
  }
}

type Outcome = { kind: "quit" } | { kind: "sudo"; args: string[]; label: string };

/** Runs the screen until it's quit, or until an action needs sudo to ask on the terminal. */
async function runScreen(view: View, args: Args, paths: Paths, telemetry: Telemetry): Promise<Outcome> {
  const rotor = createRotor(slowMotionFor(args.fps));
  let outcome: Outcome = { kind: "quit" };
  let app: ReturnType<typeof runTui> | null = null;

  const toast = (text: string, tone: Toast["tone"] = "ok", ttlMs = 4000): void => {
    view.toast = { text, tone, expiresAtMs: Date.now() + ttlMs };
  };

  const poll = (): void => {
    view.snapshot = telemetry.read();
    if (view.toast && view.toast.expiresAtMs <= Date.now()) view.toast = null;
  };

  const act = (fanArgs: string[], label: string): void => {
    if (view.busy) {
      toast("still applying the last change…", "warn", 2000);
      return;
    }
    view.setpoint = null;
    if (!sudoIsCached()) {
      // sudo has to ask on the terminal itself: hand it back, and come back afterwards.
      outcome = { kind: "sudo", args: fanArgs, label };
      app?.stop(undefined, 0);
      return;
    }
    view.busy = true;
    toast(`${label}…`, "warn", 30_000);
    void runFanQuiet(paths, fanArgs).then((result) => {
      view.busy = false;
      poll();
      toast(result.message, result.ok ? "ok" : "error", 5000);
    });
  };

  const nudge = (direction: 1 | -1): void => {
    const snap = view.snapshot;
    const from = view.setpoint ?? snap.targetRpm ?? snap.rpm;
    const stepped =
      direction > 0
        ? Math.floor(from / RPM_STEP + 1e-6) * RPM_STEP + RPM_STEP
        : Math.ceil(from / RPM_STEP - 1e-6) * RPM_STEP - RPM_STEP;
    view.setpoint = Math.max(RPM_FLOOR, Math.min(RPM_CEILING, stepped));
    view.toast = null;
  };

  poll();
  app = runTui({
    spec: SPEC,
    components: { ...standardComponents, ...createFanComponents(() => view, rotor) },
    theme: fanTheme,
    colors: "truecolor",
    fps: args.fps,
    keys: (key) => {
      const char = key.name === "char" ? key.text : "";
      if (char === "q") {
        app?.stop(undefined, 0);
        return true;
      }
      if (key.name === "up" || char === "k" || char === "+" || char === "=") {
        nudge(1);
        return true;
      }
      if (key.name === "down" || char === "j" || char === "-") {
        nudge(-1);
        return true;
      }
      if (key.name === "escape" && view.setpoint !== null) {
        view.setpoint = null;
        return true;
      }
      if (key.name === "enter") {
        if (view.setpoint === null) {
          toast("use ↑ ↓ to choose a speed first", "warn", 2500);
        } else {
          const rpm = view.setpoint;
          act(["rpm", String(rpm)], `pinning both fans at ${fmtRpm(rpm)} rpm`);
        }
        return true;
      }
      if (char === "a") {
        act(["auto"], "resuming the longevity curve");
        return true;
      }
      if (char === "f") {
        act(["auto-default"], "handing the fans to apple firmware");
        return true;
      }
      return false;
    },
  });

  const timer = setInterval(poll, POLL_MS);
  await app.done();
  clearInterval(timer);
  return outcome;
}

async function runLive(args: Args, paths: Paths): Promise<void> {
  const telemetry = createTelemetry(paths);
  const view: View = { snapshot: telemetry.read(), setpoint: null, toast: null, busy: false };
  for (;;) {
    const outcome = await runScreen(view, args, paths, telemetry);
    if (outcome.kind === "quit") {
      telemetry.dispose();
      return;
    }
    process.stdout.write(`\nfan: ${outcome.label} needs sudo (fan ${outcome.args.join(" ")})\n`);
    const result = runFanOnTerminal(paths, outcome.args);
    view.toast = {
      text: result.message,
      tone: result.ok ? "ok" : "error",
      expiresAtMs: Date.now() + 5000,
    };
  }
}

const args = parseArgs();
const paths = resolvePaths(args.statusFile);
if (args.test) {
  runHeadlessTest(args, paths);
} else {
  await runLive(args, paths);
}
