import dawnSky from "../../assets/skies/dawn.webp";
import daySky from "../../assets/skies/day.webp";
import duskSky from "../../assets/skies/dusk.webp";
import nightSky from "../../assets/skies/night.webp";

export type TimeSlot = "dawn" | "day" | "dusk" | "night";

export type SkyAltKey =
  | "home.skyAlt.dawn"
  | "home.skyAlt.day"
  | "home.skyAlt.dusk"
  | "home.skyAlt.night";

export interface SkyScene {
  slot: TimeSlot;
  src: string;
  altKey: SkyAltKey;
  fallbackClass: string;
}

const VALID_TIME_SLOTS: ReadonlySet<string> = new Set<TimeSlot>([
  "dawn",
  "day",
  "dusk",
  "night",
]);

const FIRST_BOUNDARY_HOUR = 5;
const SLOT_BOUNDARY_HOURS = [FIRST_BOUNDARY_HOUR, 11, 17, 21] as const;

export const SKY_SCENES: Record<TimeSlot, SkyScene> = {
  dawn: {
    slot: "dawn",
    src: dawnSky,
    altKey: "home.skyAlt.dawn",
    fallbackClass: "porthole-sky-fallback--dawn",
  },
  day: {
    slot: "day",
    src: daySky,
    altKey: "home.skyAlt.day",
    fallbackClass: "porthole-sky-fallback--day",
  },
  dusk: {
    slot: "dusk",
    src: duskSky,
    altKey: "home.skyAlt.dusk",
    fallbackClass: "porthole-sky-fallback--dusk",
  },
  night: {
    slot: "night",
    src: nightSky,
    altKey: "home.skyAlt.night",
    fallbackClass: "porthole-sky-fallback--night",
  },
};

function isTimeSlot(value: string | null): value is TimeSlot {
  return value !== null && VALID_TIME_SLOTS.has(value);
}

/**
 * Maps a local hour to its atmospheric sky slot, wrapping integers modulo 24.
 */
export function getTimeSlotForHour(hour: number): TimeSlot {
  const normalized = ((Math.floor(hour) % 24) + 24) % 24;
  if (normalized >= 5 && normalized <= 10) {
    return "dawn";
  }
  if (normalized >= 11 && normalized <= 16) {
    return "day";
  }
  if (normalized >= 17 && normalized <= 20) {
    return "dusk";
  }
  return "night";
}

/**
 * Resolves the active sky slot, honoring `?slot=` overrides strictly in dev mode.
 */
export function resolveTimeSlot(options?: {
  now?: Date;
  search?: string;
  isDev?: boolean;
}): TimeSlot {
  if (options?.isDev === true && typeof options.search === "string") {
    const requested = new URLSearchParams(options.search).get("slot");
    if (isTimeSlot(requested)) {
      return requested;
    }
  }

  const now = options?.now ?? new Date();
  return getTimeSlotForHour(now.getHours());
}

/**
 * Returns strictly positive milliseconds until the next local slot boundary hour.
 */
export function msUntilNextSlotBoundary(now: Date): number {
  const nowMs = now.getTime();
  const year = now.getFullYear();
  const month = now.getMonth();
  const date = now.getDate();

  for (const boundaryHour of SLOT_BOUNDARY_HOURS) {
    const candidate = new Date(year, month, date, boundaryHour, 0, 0, 0);
    if (candidate.getTime() > nowMs) {
      return candidate.getTime() - nowMs;
    }
  }

  const tomorrowDawn = new Date(
    year,
    month,
    date + 1,
    FIRST_BOUNDARY_HOUR,
    0,
    0,
    0,
  );
  return tomorrowDawn.getTime() - nowMs;
}
