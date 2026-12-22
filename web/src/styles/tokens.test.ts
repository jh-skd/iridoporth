import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, it } from "vitest";

type Rgba = { r: number; g: number; b: number; a: number };

const REQUIRED_COLOR_TOKENS = [
  "--irido-bg",
  "--irido-surface",
  "--irido-surface-subtle",
  "--irido-surface-elevated",
  "--irido-fg",
  "--irido-fg-muted",
  "--irido-fg-subtle",
  "--irido-border",
  "--irido-border-strong",
  "--irido-accent",
  "--irido-accent-fg",
  "--irido-scrim",
  "--irido-scrollbar-track",
  "--irido-scrollbar-thumb",
] as const;

const REQUIRED_FALLBACK_TOKENS = [
  "--irido-sky-fallback-dawn",
  "--irido-sky-fallback-day",
  "--irido-sky-fallback-dusk",
  "--irido-sky-fallback-night",
] as const;

const TEXT_CONTRAST_TOKENS = [
  "--irido-fg",
  "--irido-fg-muted",
  "--irido-fg-subtle",
] as const;

const SURFACES = ["--irido-bg", "--irido-surface"] as const;

function stripComments(css: string): string {
  return css.replace(/\/\*[\s\S]*?\*\//g, "");
}

function collectDeclarations(blockBody: string, target: Map<string, string>) {
  for (const match of blockBody.matchAll(/(--irido-[\w-]+)\s*:\s*([^;]+);/g)) {
    const [, name, value] = match;
    if (name && value) {
      target.set(name.trim(), value.trim());
    }
  }
}

function extractScopedTokenMaps(css: string) {
  const light = new Map<string, string>();
  const manualDark = new Map<string, string>();
  const systemDark = new Map<string, string>();

  const clean = stripComments(css);
  const stack: string[] = [];
  let cursor = 0;

  while (cursor < clean.length) {
    const openIdx = clean.indexOf("{", cursor);
    const closeIdx = clean.indexOf("}", cursor);

    if (openIdx === -1 && closeIdx === -1) {
      break;
    }

    if (openIdx !== -1 && (closeIdx === -1 || openIdx < closeIdx)) {
      const prelude = clean.slice(cursor, openIdx).trim().replace(/\s+/g, " ");
      stack.push(prelude);
      cursor = openIdx + 1;
    } else if (closeIdx !== -1) {
      const body = clean.slice(cursor, closeIdx);
      const selector = stack[stack.length - 1] ?? "";
      const parent = stack[stack.length - 2] ?? "";

      if (stack.length === 1 && selector === ":root") {
        collectDeclarations(body, light);
      } else if (
        stack.length === 1 &&
        selector === ':root[data-theme="dark"]'
      ) {
        collectDeclarations(body, manualDark);
      } else if (
        parent === "@media (prefers-color-scheme: dark)" &&
        selector === ':root:not([data-theme="light"])'
      ) {
        collectDeclarations(body, systemDark);
      }

      stack.pop();
      cursor = closeIdx + 1;
    }
  }

  return {
    light: Object.fromEntries(light),
    manualDark: Object.fromEntries(manualDark),
    systemDark: Object.fromEntries(systemDark),
  };
}

function parseColor(raw: string): Rgba {
  const hexMatch = /^#([0-9a-f]{6})$/i.exec(raw);
  if (hexMatch?.[1]) {
    const hex = hexMatch[1];
    return {
      r: Number.parseInt(hex.slice(0, 2), 16),
      g: Number.parseInt(hex.slice(2, 4), 16),
      b: Number.parseInt(hex.slice(4, 6), 16),
      a: 1,
    };
  }

  const rgbaMatch =
    /^rgba?\(\s*(\d{1,3})\s*,\s*(\d{1,3})\s*,\s*(\d{1,3})(?:\s*,\s*([0-9]*\.?[0-9]+))?\s*\)$/i.exec(
      raw,
    );
  if (rgbaMatch) {
    const [, rStr, gStr, bStr, aStr] = rgbaMatch;
    if (rStr && gStr && bStr) {
      return {
        r: Number.parseInt(rStr, 10),
        g: Number.parseInt(gStr, 10),
        b: Number.parseInt(bStr, 10),
        a: aStr !== undefined ? Number.parseFloat(aStr) : 1,
      };
    }
  }

  throw new Error(`Unsupported color format in tokens.css: "${raw}"`);
}

function compositeOver(foreground: Rgba, background: Rgba): Rgba {
  const alpha = foreground.a;
  return {
    r: foreground.r * alpha + background.r * (1 - alpha),
    g: foreground.g * alpha + background.g * (1 - alpha),
    b: foreground.b * alpha + background.b * (1 - alpha),
    a: 1,
  };
}

function srgbToLinear(channel: number): number {
  const srgb = channel / 255;
  return srgb <= 0.04045 ? srgb / 12.92 : ((srgb + 0.055) / 1.055) ** 2.4;
}

function relativeLuminance(color: Rgba): number {
  return (
    0.2126 * srgbToLinear(color.r) +
    0.7152 * srgbToLinear(color.g) +
    0.0722 * srgbToLinear(color.b)
  );
}

function contrastRatio(foregroundRaw: string, backgroundRaw: string): number {
  const background = parseColor(backgroundRaw);
  const foreground = compositeOver(parseColor(foregroundRaw), background);
  const lumA = relativeLuminance(foreground);
  const lumB = relativeLuminance(background);
  const lighter = Math.max(lumA, lumB);
  const darker = Math.min(lumA, lumB);
  return (lighter + 0.05) / (darker + 0.05);
}

function requireToken(map: Record<string, string>, name: string): string {
  const value = map[name];
  if (!value) {
    throw new Error(`Missing token "${name}" in tokens.css`);
  }
  return value;
}

describe("tokens.css", () => {
  const tokensCss = readFileSync(
    resolve(import.meta.dirname, "tokens.css"),
    "utf8",
  );
  const { light, manualDark, systemDark } = extractScopedTokenMaps(tokensCss);

  it("defines identical dark token maps for manual and system dark selectors", () => {
    expect(Object.keys(manualDark).length).toBeGreaterThan(0);
    expect(systemDark).toEqual(manualDark);
  });

  it("defines all required color tokens and sky fallback gradients", () => {
    for (const token of REQUIRED_COLOR_TOKENS) {
      expect(light[token], `light ${token}`).toBeTruthy();
      expect(manualDark[token], `dark ${token}`).toBeTruthy();
    }
    for (const token of REQUIRED_FALLBACK_TOKENS) {
      expect(light[token], `light ${token}`).toContain("linear-gradient(");
    }
  });

  it("meets WCAG AA contrast ratios for light palette tokens", () => {
    for (const surface of SURFACES) {
      const surfaceColor = requireToken(light, surface);
      for (const fg of TEXT_CONTRAST_TOKENS) {
        expect(
          contrastRatio(requireToken(light, fg), surfaceColor),
          `light ${fg} on ${surface}`,
        ).toBeGreaterThanOrEqual(4.5);
      }
      expect(
        contrastRatio(
          requireToken(light, "--irido-border-strong"),
          surfaceColor,
        ),
        `light --irido-border-strong on ${surface}`,
      ).toBeGreaterThanOrEqual(3.0);
    }
  });

  it("meets WCAG AA contrast ratios for dark palette tokens", () => {
    for (const surface of SURFACES) {
      const surfaceColor = requireToken(manualDark, surface);
      for (const fg of TEXT_CONTRAST_TOKENS) {
        expect(
          contrastRatio(requireToken(manualDark, fg), surfaceColor),
          `dark ${fg} on ${surface}`,
        ).toBeGreaterThanOrEqual(4.5);
      }
      expect(
        contrastRatio(
          requireToken(manualDark, "--irido-border-strong"),
          surfaceColor,
        ),
        `dark --irido-border-strong on ${surface}`,
      ).toBeGreaterThanOrEqual(3.0);
    }
  });
});
