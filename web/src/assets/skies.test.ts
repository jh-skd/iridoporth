import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, it } from "vitest";

const SKY_SLOTS = ["dawn", "day", "dusk", "night"] as const;

describe("sky WebP assets", () => {
  it.each(SKY_SLOTS)(
    "stores a valid WebP image for the %s sky slot",
    (slot) => {
      const filePath = resolve(import.meta.dirname, "skies", `${slot}.webp`);
      const bytes = readFileSync(filePath);

      expect(bytes.length).toBeGreaterThan(1024);
      expect(bytes.subarray(0, 4).toString("ascii")).toBe("RIFF");
      expect(bytes.subarray(8, 12).toString("ascii")).toBe("WEBP");
    },
  );
});
