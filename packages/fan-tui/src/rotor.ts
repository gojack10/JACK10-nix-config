import { text, type Frame, type Rect } from "tui";

/**
 * The spinning fan, drawn in braille: each cell holds 2 by 4 dots, and a cell is about twice as
 * tall as it is wide, so the dots sit on a square grid and a circle stays round.
 *
 * A real fan turns 25 to 90 times a second, far past what a screen can show, so the rotor turns
 * at a fraction of the measured speed: 1/24 at 60 frames a second, where 1,500 rpm is about one
 * turn a second and 5,500 rpm nearly four. Fewer frames need a smaller fraction, so that the
 * fastest fan still turns less than half a blade gap per frame and never seems to run backwards.
 *
 * Each frame draws the blades smeared across the angle they turned through since the frame
 * before, as a camera's open shutter would: slow blades stay crisp, fast ones stretch into
 * streaks that thin out toward their ends. That streak, more than the turning itself, is what
 * says how fast the fan is going.
 */

/** How many times slower than the fans the rotor turns, drawn at `fps` frames a second. */
export function slowMotionFor(fps: number): number {
  return Math.round((24 * 60) / Math.max(5, Math.min(60, fps)));
}

const BLADES = 5;
const SEGMENT = (2 * Math.PI) / BLADES;
/** How far a blade's tip trails its root, in radians. */
const SWEEP = 1.1;
/** Seconds for the shown speed to close most of the gap to a new reading. */
const EASE_SECONDS = 0.25;
/**
 * The most the rotor turns in one frame. Past half the gap between blades, a turn forward looks
 * like a smaller turn backward; a late frame is held under that instead of jumping over it.
 */
const MAX_STEP = SEGMENT * 0.45;

const NONE = 0;
const SHROUD = 1;
const HUB = 2;
const BLADE = 3;

/** Bit of each dot in a braille cell, by [row][column]. */
const DOT_BITS = [
  [0x01, 0x08],
  [0x02, 0x10],
  [0x04, 0x20],
  [0x40, 0x80],
];

/** Ordered-dither thresholds: a dot covered for a share of the frame shows when it beats its own. */
const BAYER = [
  [0, 8, 2, 10],
  [12, 4, 14, 6],
  [3, 11, 1, 9],
  [15, 7, 13, 5],
];

interface Geometry {
  columns: number;
  rows: number;
  /** What each dot belongs to. */
  kind: Uint8Array;
  /** For blade dots: the rotor angle at which a blade's leading edge reaches the dot. */
  enter: Float32Array;
  /** For blade dots: the angle a blade takes to pass over the dot. */
  width: Float32Array;
  /** For blade dots: the share of a frame it must be covered for to show. */
  threshold: Float32Array;
}

function buildGeometry(columns: number, rows: number): Geometry {
  const dotsAcross = columns * 2;
  const dotsDown = rows * 4;
  const size = dotsAcross * dotsDown;
  const kind = new Uint8Array(size);
  const enter = new Float32Array(size);
  const width = new Float32Array(size);
  const threshold = new Float32Array(size);

  const cx = (dotsAcross - 1) / 2;
  const cy = (dotsDown - 1) / 2;
  const radius = Math.min(dotsAcross, dotsDown) / 2 - 0.5;
  const shroudInner = radius - 1.3;
  // A cell has one color, so a blade tip must never share a cell with the shroud: the gap is
  // wider than a cell's diagonal, 4.5 dots.
  const tip = shroudInner - 4.8;
  const hub = Math.max(2.2, radius * 0.18);
  const hole = hub * 0.34;

  for (let y = 0; y < dotsDown; y += 1) {
    for (let x = 0; x < dotsAcross; x += 1) {
      const dx = x - cx;
      const dy = y - cy;
      const r = Math.hypot(dx, dy);
      const i = y * dotsAcross + x;
      if (r > radius) continue;
      if (r >= shroudInner) {
        kind[i] = SHROUD;
      } else if (r < hub) {
        // A ring with a small bore reads as a hub; a solid disc reads as a blob.
        kind[i] = r >= hole ? HUB : NONE;
      } else if (r <= tip) {
        const t = (r - hub) / (tip - hub);
        // Blades widen toward the tip in arc length, and their roots merge into the hub.
        const halfArc = radius * (0.09 + 0.12 * t);
        const half = Math.min(SEGMENT * 0.5, halfArc / r);
        kind[i] = BLADE;
        enter[i] = Math.atan2(dy, dx) + SWEEP * t + half;
        width[i] = half * 2;
        threshold[i] = (BAYER[y % 4]![x % 4]! + 0.5) / 16;
      }
    }
  }
  return { columns, rows, kind, enter, width, threshold };
}

/** The length of blade that passes a point as `v` runs from 0 to its value. */
function passed(v: number, width: number): number {
  const turns = Math.floor(v / SEGMENT);
  return turns * width + Math.min(v - turns * SEGMENT, width);
}

export interface RotorStyles {
  rotor: string;
  shroud: string;
  bg: string;
}

export function createRotor(slowMotion: number) {
  let geometry: Geometry | null = null;
  let angle = 0;
  /** How far the rotor turned in the last frame: what the blades are smeared across. */
  let step = 0;
  let shownRpm = 0;
  let started = false;

  return {
    slowMotion,

    /** Moves the rotor on by `deltaMs` toward `rpm`, the fans' measured speed. */
    advance(rpm: number, deltaMs: number): void {
      if (!started) {
        shownRpm = rpm;
        started = true;
      }
      const dt = Math.min(0.25, Math.max(0, deltaMs / 1000));
      shownRpm += (rpm - shownRpm) * (1 - Math.exp(-dt / EASE_SECONDS));
      if (Math.abs(rpm - shownRpm) < 0.5) shownRpm = rpm;
      step = Math.min(MAX_STEP, ((shownRpm / 60) * 2 * Math.PI * dt) / slowMotion);
      angle = (angle + step) % (2 * Math.PI);
    },

    draw(frame: Frame, rect: Rect, styles: RotorStyles): void {
      const columns = rect.columns;
      const rows = rect.rows;
      if (columns < 4 || rows < 2) return;
      if (!geometry || geometry.columns !== columns || geometry.rows !== rows) {
        geometry = buildGeometry(columns, rows);
      }
      const { kind, enter, width, threshold } = geometry;
      const dotsAcross = columns * 2;
      const smear = step > 1e-4;

      for (let row = 0; row < rows; row += 1) {
        let run = "";
        let runShroud = false;
        let runStart = 0;
        const flush = (): void => {
          if (run !== "") {
            text(frame, rect.x + runStart, rect.y + row, run, {
              fg: runShroud ? styles.shroud : styles.rotor,
              bg: styles.bg,
            });
          }
          run = "";
        };

        for (let column = 0; column < columns; column += 1) {
          let mask = 0;
          let shroud = false;
          for (let dy = 0; dy < 4; dy += 1) {
            const rowBase = (row * 4 + dy) * dotsAcross + column * 2;
            for (let dx = 0; dx < 2; dx += 1) {
              const i = rowBase + dx;
              const k = kind[i]!;
              if (k === NONE) continue;
              if (k === BLADE) {
                // How far past this dot's leading edge the rotor is now, and was a frame ago.
                const now = enter[i]! - angle + 2 * Math.PI;
                const w = width[i]!;
                if (smear) {
                  const covered = (passed(now + step, w) - passed(now, w)) / step;
                  if (covered < threshold[i]!) continue;
                } else {
                  const m = now - Math.floor(now / SEGMENT) * SEGMENT;
                  if (m > w) continue;
                }
              } else if (k === SHROUD) {
                shroud = true;
              }
              mask |= DOT_BITS[dy]![dx]!;
            }
          }
          if (mask === 0) {
            flush();
            continue;
          }
          if (run === "" || shroud !== runShroud) {
            flush();
            runShroud = shroud;
            runStart = column;
          }
          run += String.fromCharCode(0x2800 + mask);
        }
        flush();
      }
    },
  };
}

export type Rotor = ReturnType<typeof createRotor>;
