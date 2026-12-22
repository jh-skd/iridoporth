import { describe, expect, it } from "vitest";
import {
  getTimeSlotForHour,
  msUntilNextSlotBoundary,
  resolveTimeSlot,
  SKY_SCENES,
  type TimeSlot,
} from "./timeSlot";

const HOUR_MS = 60 * 60 * 1000;
const MINUTE_MS = 60 * 1000;

function localDate(hour: number, minute = 0, second = 0, ms = 0): Date {
  return new Date(2026, 5, 15, hour, minute, second, ms);
}

describe("timeSlot (T3)", () => {
  const hourCases: ReadonlyArray<readonly [number, TimeSlot]> = [
    [0, "night"],
    [1, "night"],
    [2, "night"],
    [3, "night"],
    [4, "night"],
    [5, "dawn"],
    [6, "dawn"],
    [7, "dawn"],
    [8, "dawn"],
    [9, "dawn"],
    [10, "dawn"],
    [11, "day"],
    [12, "day"],
    [13, "day"],
    [14, "day"],
    [15, "day"],
    [16, "day"],
    [17, "dusk"],
    [18, "dusk"],
    [19, "dusk"],
    [20, "dusk"],
    [21, "night"],
    [22, "night"],
    [23, "night"],
  ];

  it.each(hourCases)("maps local hour %i to %s", (hour, expected) => {
    expect(getTimeSlotForHour(hour)).toBe(expected);
  });

  it.each([
    [-1, "night"],
    [-19, "dawn"],
    [24, "night"],
    [29, "dawn"],
    [35, "day"],
  ] as const)(
    "normalizes out-of-range integer hour %i modulo 24 to %s",
    (hour, expected) => {
      expect(getTimeSlotForHour(hour)).toBe(expected);
    },
  );

  it.each(["dawn", "day", "dusk", "night"] as const)(
    "allows ?slot=%s override when isDev is true",
    (slot) => {
      // Pick an hour whose natural slot differs from the overridden slot.
      const opposingHour = slot === "night" ? 13 : 22;
      expect(
        resolveTimeSlot({
          now: localDate(opposingHour),
          search: `?slot=${slot}`,
          isDev: true,
        }),
      ).toBe(slot);
    },
  );

  it("falls back to current hour when ?slot= value is invalid in dev mode", () => {
    expect(
      resolveTimeSlot({
        now: localDate(14),
        search: "?slot=midnight",
        isDev: true,
      }),
    ).toBe("day");
  });

  it("ignores valid ?slot= override when isDev is false", () => {
    expect(
      resolveTimeSlot({
        now: localDate(22),
        search: "?slot=dawn",
        isDev: false,
      }),
    ).toBe("night");
  });

  it("ignores valid ?slot= override when isDev is omitted", () => {
    expect(
      resolveTimeSlot({
        now: localDate(22),
        search: "?slot=dawn",
      }),
    ).toBe("night");
  });

  it.each([
    ["04:59", localDate(4, 59), MINUTE_MS],
    ["05:00", localDate(5, 0), 6 * HOUR_MS],
    ["10:59", localDate(10, 59), MINUTE_MS],
    ["16:59", localDate(16, 59), MINUTE_MS],
    ["20:59", localDate(20, 59), MINUTE_MS],
    ["23:30", localDate(23, 30), 5.5 * HOUR_MS],
  ] as const)(
    "computes msUntilNextSlotBoundary at %s",
    (_label, now, expectedMs) => {
      const ms = msUntilNextSlotBoundary(now);
      expect(ms).toBe(expectedMs);
      expect(ms).toBeGreaterThan(0);
    },
  );

  it("defines consistent metadata and bundled src for all four sky scenes", () => {
    for (const slot of ["dawn", "day", "dusk", "night"] as const) {
      const scene = SKY_SCENES[slot];
      expect(scene.slot).toBe(slot);
      expect(scene.altKey).toBe(`home.skyAlt.${slot}`);
      expect(scene.fallbackClass).toBe(`porthole-sky-fallback--${slot}`);
      expect(scene.src.length).toBeGreaterThan(0);
    }
  });
});
