import type { Theme } from "tui";

/** Tree-timeline palette, shared with order-add-tui, gemma-runner-tui and ds4-fork-flush. */
export const P = {
  bg: "#080808",
  elev: "#121212",
  line: "#1c1c1c",
  line2: "#2a2a2a",
  fg0: "#f4f4f4",
  fg1: "#c8c8c8",
  fg2: "#7c7c7c",
  fg3: "#4a4a4a",
  sage: "#74ab86",
  sageHi: "#a6dbb8",
  sageBg: "#132219",
  steel: "#6192cc",
  steelHi: "#93bce8",
  steelBg: "#121c28",
  amber: "#d4a14c",
  amberHi: "#f0c97d",
  amberBg: "#231c10",
  crimson: "#c45a55",
  crimsonHi: "#e88a85",
  crimsonBg: "#261414",
} as const;

export const fanTheme: Theme = {
  primary: { fg: P.steelHi, bg: P.bg },
  success: { fg: P.sageHi, bg: P.bg },
  destructive: { fg: P.crimson, bg: P.bg },
  muted: { fg: P.fg2, bg: P.bg },
  highlight: { fg: P.amberHi, bg: P.amberBg, bold: true },
  selected: { fg: P.sageHi, bg: P.sageBg, bold: true },
  code: { fg: P.steelHi, bg: P.elev },
  link: { fg: P.steelHi, underline: true },
  heading: { fg: P.fg0, bg: P.bg, bold: true },
  border: { fg: P.line2, bg: P.bg },
  match: { fg: P.amberHi, bg: P.amberBg, bold: true },
};

export type Tone = "cool" | "warm" | "hot" | "off";

export const TONE: Record<Tone, { fg: string; hi: string; bg: string }> = {
  cool: { fg: P.sage, hi: P.sageHi, bg: P.sageBg },
  warm: { fg: P.amber, hi: P.amberHi, bg: P.amberBg },
  hot: { fg: P.crimson, hi: P.crimsonHi, bg: P.crimsonBg },
  off: { fg: P.fg3, hi: P.fg2, bg: P.elev },
};

/** Die sensors: the longevity curve reaches its cap at 90 C. */
export function dieTone(c: number | null): Tone {
  if (c === null) return "off";
  if (c >= 80) return "hot";
  if (c >= 60) return "warm";
  return "cool";
}

/** Chassis sensors: the curve wakes at 33 C and reaches its cap at 38.5 C. */
export function chassisTone(c: number | null): Tone {
  if (c === null) return "off";
  if (c >= 37) return "hot";
  if (c >= 33) return "warm";
  return "cool";
}

export function fmtRpm(v: number | null | undefined): string {
  if (v === null || v === undefined || !Number.isFinite(v)) return "—";
  return Math.round(v).toLocaleString("en-US");
}

export function fmtTemp(v: number | null | undefined): string {
  if (v === null || v === undefined || !Number.isFinite(v)) return "—";
  return `${v.toFixed(1)}°`;
}
