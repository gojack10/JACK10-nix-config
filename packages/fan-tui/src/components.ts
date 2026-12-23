import { paint, text, truncate, widthOf, type Frame, type Rect } from "tui";
import type { ComponentRegistry, ComponentRenderContext } from "@json-render/tui";
import type { Rotor } from "./rotor.ts";
import type { Snapshot } from "./telemetry.ts";
import { P, TONE, chassisTone, dieTone, fmtRpm, fmtTemp, type Tone } from "./theme.ts";

export interface Toast {
  text: string;
  tone: "ok" | "warn" | "error";
  expiresAtMs: number;
}

/** What the components draw from. Kept out of the spec's props: it changes every frame. */
export interface View {
  snapshot: Snapshot;
  /** The speed being dialled in with the arrow keys, before Enter pins it. */
  setpoint: number | null;
  toast: Toast | null;
  busy: boolean;
}

const LABEL_WIDTH = 10;
const READOUT_WIDTH = 44;
/**
 * The rotor's height at most, in rows. A frame's bytes grow with the rotor's area, and past this
 * size a terminal inside tmux starts to drop frames.
 */
const ROTOR_MAX_ROWS = 30;
/** The top of the speed bars: the highest speed the keys will pin. */
const RPM_BAR_MAX = 7000;

function rule(frame: Frame, rect: Rect, y: number): void {
  text(frame, rect.x, y, "─".repeat(rect.columns), { fg: P.line, bg: P.bg });
}

function modeBadge(snap: Snapshot): { label: string; tone: Tone } {
  if (snap.source === "none") return { label: "NO DATA", tone: "off" };
  if (snap.mode === "manual") return { label: "PINNED", tone: "warm" };
  if (snap.mode === "firmware") return { label: "FIRMWARE", tone: "off" };
  if (snap.state === "active" && snap.boostTier > 0) {
    return {
      label: `AUTO · BOOST ${snap.boostTier}`,
      tone: snap.boostTier >= 2 ? "hot" : "warm",
    };
  }
  return { label: snap.state === "active" ? "AUTO" : "AUTO · IDLE", tone: "cool" };
}

function renderHeader(ctx: ComponentRenderContext, view: View): void {
  const { frame, rect } = ctx;
  if (rect.columns < 12 || rect.rows < 1) return;
  paint(frame, rect, { bg: P.bg, fg: P.fg1 });

  text(frame, rect.x + 2, rect.y, "FAN", { fg: P.fg0, bg: P.bg, bold: true }, rect);

  const badge = modeBadge(view.snapshot);
  const tone = TONE[badge.tone];
  const pill = ` ${badge.label} `;
  const x = rect.x + rect.columns - widthOf(pill) - 2;
  if (x > rect.x + 8) text(frame, x, rect.y, pill, { fg: tone.hi, bg: tone.bg, bold: true }, rect);

  if (rect.rows >= 2) rule(frame, rect, rect.y + 1);
}

/** What the fans are doing and why, in a line. */
function describeMode(snap: Snapshot): string {
  if (snap.source === "none") return "no fan data";
  if (snap.mode === "manual") {
    return snap.source === "daemon" ? "pinned · curve paused" : "pinned · no daemon";
  }
  if (snap.mode === "firmware") {
    return snap.source === "daemon" ? "apple firmware · curve paused" : "apple firmware · no daemon";
  }
  if (snap.state !== "active") return "longevity curve · fans parked";
  const driver =
    snap.reason === "die"
      ? "die temp"
      : snap.reason === "chassis"
        ? "chassis temp"
        : snap.reason === "firmware"
          ? "firmware floor"
          : snap.reason === "thermal-boost"
            ? "thermal boost"
            : snap.reason === "chassis-boost"
              ? "chassis boost"
              : snap.reason === "firmware-boost"
                ? "firmware boost"
                : snap.reason;
  return `longevity curve · ${driver}`;
}

interface Row {
  label: string;
  value: string;
  fg?: string;
  bold?: boolean;
  /** A thin bar after the value: how full, from 0 to 1, and its tone. */
  bar?: { fill: number; tone: Tone };
}

function fanRow(label: string, rpm: number, capRpm: number): Row {
  return {
    label,
    value: fmtRpm(rpm),
    fg: P.fg0,
    bar: { fill: rpm / RPM_BAR_MAX, tone: rpm > capRpm + 100 ? "hot" : "off" },
  };
}

function tempRow(label: string, c: number | null, low: number, high: number, tone: Tone): Row {
  return {
    label,
    value: fmtTemp(c),
    fg: c === null ? P.fg3 : P.fg0,
    bar: { fill: c === null ? 0 : (c - low) / (high - low), tone },
  };
}

function readoutRows(view: View): (Row | null)[] {
  const snap = view.snapshot;
  const rows: (Row | null)[] = [];

  const target =
    snap.targetRpm === null
      ? `firmware wants ${fmtRpm(snap.firmwareRpm)}`
      : `target ${fmtRpm(snap.targetRpm)}`;
  const capText =
    snap.boostTier > 0
      ? `cap ${fmtRpm(snap.capRpm)} (boost ${snap.boostTier})`
      : `cap ${fmtRpm(snap.capRpm)}`;
  rows.push({ label: "", value: `${fmtRpm(snap.rpm)} rpm`, fg: P.fg0, bold: true });
  rows.push({ label: "", value: `${target} · ${capText}`, fg: P.fg2 });
  rows.push(null);

  snap.fans.forEach((fan, i) => rows.push(fanRow(`fan ${i}`, fan.rpm, snap.capRpm)));
  if (snap.fans.length > 0) rows.push(null);

  rows.push(tempRow("cpu", snap.cpuC, 30, 100, dieTone(snap.cpuC)));
  rows.push(tempRow("gpu", snap.gpuC, 30, 100, dieTone(snap.gpuC)));
  rows.push(tempRow("chassis", snap.chassisC, 25, 40, chassisTone(snap.chassisC)));
  rows.push(null);

  rows.push({ label: "mode", value: describeMode(snap), fg: P.fg1 });
  if (snap.thermalPressure > 0) {
    rows.push({
      label: "thermal",
      value: snap.thermalPressureLabel,
      fg: snap.thermalPressure >= 2 ? P.crimsonHi : P.amberHi,
    });
  }
  if (snap.mode !== "firmware" && snap.firmwareRpm !== null) {
    rows.push({ label: "firmware", value: `wants ${fmtRpm(snap.firmwareRpm)} rpm`, fg: P.fg2 });
  }

  if (view.setpoint !== null) {
    rows.push(null);
    rows.push({
      label: "pin",
      value: `${fmtRpm(view.setpoint)} rpm   ⏎ apply · esc cancel`,
      fg: view.setpoint > snap.capRpm ? P.crimsonHi : P.amberHi,
      bold: true,
    });
  }
  return rows;
}

function drawReadout(frame: Frame, rect: Rect, view: View): void {
  const rows = readoutRows(view);
  // Drop the spacer lines before dropping anything that says something.
  const lines = rows.length > rect.rows ? rows.filter((row) => row !== null) : rows;
  let y = rect.y + Math.max(0, Math.floor((rect.rows - lines.length) / 2));

  for (const row of lines) {
    if (y >= rect.y + rect.rows) break;
    if (row !== null) {
      let x = rect.x;
      if (row.label !== "") {
        text(frame, x, y, row.label, { fg: P.fg2, bg: P.bg }, rect);
        x += LABEL_WIDTH;
      }
      const room = rect.x + rect.columns - x;
      if (row.bar) {
        const value = row.value.padStart(6);
        text(frame, x, y, value, { fg: row.fg ?? P.fg1, bg: P.bg, bold: row.bold }, rect);
        const barX = x + 8;
        const barWidth = Math.min(22, rect.x + rect.columns - barX);
        if (barWidth >= 6) {
          const filled = Math.round(Math.max(0, Math.min(1, row.bar.fill)) * barWidth);
          const barFg = row.bar.tone === "off" ? P.fg1 : TONE[row.bar.tone].fg;
          text(frame, barX, y, "━".repeat(filled), { fg: barFg, bg: P.bg }, rect);
          text(frame, barX + filled, y, "─".repeat(barWidth - filled), { fg: P.line2, bg: P.bg }, rect);
        }
      } else {
        text(frame, x, y, truncate(row.value, room), { fg: row.fg ?? P.fg1, bg: P.bg, bold: row.bold }, rect);
      }
    }
    y += 1;
  }
}

function renderStage(ctx: ComponentRenderContext, view: View, rotor: Rotor): void {
  const { frame, rect } = ctx;
  if (rect.columns < 20 || rect.rows < 4) return;
  paint(frame, rect, { bg: P.bg, fg: P.fg1 });

  const snap = view.snapshot;
  rotor.advance(snap.rpm, frame.delta);

  const hottest = dieTone(snap.dieC);
  const chassis = chassisTone(snap.chassisC);
  const tone: Tone =
    snap.source === "none" ? "off" : hottest === "hot" || chassis === "hot" ? "hot" : hottest === "warm" || chassis === "warm" ? "warm" : "cool";
  const styles = { rotor: TONE[tone].hi, shroud: P.fg3, bg: P.bg };
  const caption = `shown at 1/${rotor.slowMotion} speed`;

  const sideBySide = rect.columns >= 72;
  if (sideBySide) {
    // The rotor is as tall as the stage allows and twice as wide in cells, which is square.
    const rows = Math.max(
      2,
      Math.min(ROTOR_MAX_ROWS, rect.rows - 2, Math.floor((rect.columns - READOUT_WIDTH - 8) / 2)),
    );
    const columns = rows * 2;
    const gap = 5;
    const total = columns + gap + READOUT_WIDTH;
    const left = rect.x + Math.max(2, Math.floor((rect.columns - total) / 2));
    const top = rect.y + Math.max(0, Math.floor((rect.rows - rows - 1) / 2));
    rotor.draw(frame, { x: left, y: top, columns, rows }, styles);
    if (top + rows < rect.y + rect.rows) {
      text(frame, left + Math.max(0, Math.floor((columns - widthOf(caption)) / 2)), top + rows, caption, {
        fg: P.fg3,
        bg: P.bg,
      });
    }
    const readoutX = left + columns + gap;
    drawReadout(
      frame,
      { x: readoutX, y: rect.y, columns: Math.min(READOUT_WIDTH, rect.x + rect.columns - readoutX - 1), rows: rect.rows },
      view,
    );
    return;
  }

  // Narrow: the rotor on top, the readout under it.
  const readoutRowsWanted = Math.min(12, Math.max(4, rect.rows - 6));
  const rows = Math.max(
    2,
    Math.min(ROTOR_MAX_ROWS, rect.rows - readoutRowsWanted - 1, Math.floor((rect.columns - 4) / 2)),
  );
  const columns = rows * 2;
  const left = rect.x + Math.max(0, Math.floor((rect.columns - columns) / 2));
  rotor.draw(frame, { x: left, y: rect.y, columns, rows }, styles);
  const readoutColumns = Math.min(READOUT_WIDTH, rect.columns - 4);
  drawReadout(
    frame,
    {
      x: rect.x + Math.max(2, Math.floor((rect.columns - readoutColumns) / 2)),
      y: rect.y + rows + 1,
      columns: readoutColumns,
      rows: rect.rows - rows - 1,
    },
    view,
  );
}

function renderFooter(ctx: ComponentRenderContext, view: View): void {
  const { frame, rect } = ctx;
  if (rect.columns < 12 || rect.rows < 1) return;
  paint(frame, rect, { bg: P.bg, fg: P.fg1 });

  let y = rect.y;
  if (rect.rows >= 2) {
    rule(frame, rect, y);
    y += 1;
  }

  const toast = view.toast;
  if (toast) {
    const fg = toast.tone === "error" ? P.crimsonHi : toast.tone === "warn" ? P.amberHi : P.sageHi;
    text(frame, rect.x + 2, y, truncate(toast.text, rect.columns - 4), { fg, bg: P.bg }, rect);
    return;
  }

  const keys: [string, string][] = [
    ["↑↓", "set rpm"],
    ["⏎", "pin"],
    ["a", "auto"],
    ["f", "firmware"],
    ["q", "quit"],
  ];
  let x = rect.x + 2;
  for (const [key, label] of keys) {
    if (x + widthOf(key) + widthOf(label) + 2 > rect.x + rect.columns) break;
    text(frame, x, y, key, { fg: P.fg1, bg: P.bg, bold: true }, rect);
    x += widthOf(key) + 1;
    text(frame, x, y, label, { fg: P.fg2, bg: P.bg }, rect);
    x += widthOf(label) + 3;
  }
}

export function createFanComponents(getView: () => View, rotor: Rotor): ComponentRegistry {
  return {
    FanHeader: (ctx) => renderHeader(ctx, getView()),
    FanStage: (ctx) => renderStage(ctx, getView(), rotor),
    FanFooter: (ctx) => renderFooter(ctx, getView()),
  };
}
