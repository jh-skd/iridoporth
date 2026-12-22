import { readFileSync } from "node:fs";
import path from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { STORAGE_KEYS } from "./storage";

const THEME_INIT_PATH = path.resolve(
  import.meta.dirname,
  "../../public/theme-init.js",
);
const themeInitSource = readFileSync(THEME_INIT_PATH, "utf8");

function executeThemeInit() {
  new Function(themeInitSource)();
}

function setNavigatorLanguage(value: string) {
  Object.defineProperty(window.navigator, "language", {
    configurable: true,
    value,
  });
}

describe("public/theme-init.js pre-paint bootstrap", () => {
  const originalLanguageDescriptor = Object.getOwnPropertyDescriptor(
    window.navigator,
    "language",
  );

  beforeEach(() => {
    window.localStorage.clear();
    delete document.documentElement.dataset.theme;
    document.documentElement.lang = "";
    setNavigatorLanguage("en-US");
  });

  afterEach(() => {
    vi.restoreAllMocks();
    window.localStorage.clear();
    delete document.documentElement.dataset.theme;
    document.documentElement.lang = "";
    if (originalLanguageDescriptor) {
      Object.defineProperty(
        window.navigator,
        "language",
        originalLanguageDescriptor,
      );
    } else {
      Reflect.deleteProperty(window.navigator, "language");
    }
  });

  it("uses the exact STORAGE_KEYS literals shared with storage.ts", () => {
    expect(themeInitSource).toContain(`"${STORAGE_KEYS.theme}"`);
    expect(themeInitSource).toContain(`"${STORAGE_KEYS.locale}"`);
  });

  it.each([
    {
      label: "stored light theme",
      stored: "light",
      preExisting: undefined,
      expected: "light",
    },
    {
      label: "stored dark theme",
      stored: "dark",
      preExisting: undefined,
      expected: "dark",
    },
    {
      label: "absent theme removes stale attr",
      stored: null,
      preExisting: "dark",
      expected: undefined,
    },
    {
      label: "invalid theme removes stale attr",
      stored: "auto",
      preExisting: "dark",
      expected: undefined,
    },
    {
      label: "empty theme removes stale attr",
      stored: "",
      preExisting: "light",
      expected: undefined,
    },
  ])(
    "applies theme attribute correctly for $label",
    ({ stored, preExisting, expected }) => {
      if (preExisting !== undefined) {
        document.documentElement.dataset.theme = preExisting;
      }
      if (stored !== null) {
        window.localStorage.setItem(STORAGE_KEYS.theme, stored);
      }

      executeThemeInit();

      expect(document.documentElement.dataset.theme).toBe(expected);
    },
  );

  it.each([
    {
      label: "stored en overrides zh browser",
      stored: "en",
      navLang: "zh-CN",
      expected: "en",
    },
    {
      label: "stored zh-CN overrides en browser",
      stored: "zh-CN",
      navLang: "en-US",
      expected: "zh-CN",
    },
    {
      label: "invalid locale falls back to zh-CN for zh-TW browser",
      stored: "fr",
      navLang: "zh-TW",
      expected: "zh-CN",
    },
    {
      label: "invalid locale falls back to en for en-US browser",
      stored: "zh-TW",
      navLang: "en-US",
      expected: "en",
    },
    {
      label: "absent locale detects zh-TW as zh-CN",
      stored: null,
      navLang: "zh-TW",
      expected: "zh-CN",
    },
    {
      label: "absent locale detects en-US as en",
      stored: null,
      navLang: "en-US",
      expected: "en",
    },
  ])(
    "applies document lang correctly for $label",
    ({ stored, navLang, expected }) => {
      setNavigatorLanguage(navLang);
      if (stored !== null) {
        window.localStorage.setItem(STORAGE_KEYS.locale, stored);
      }

      executeThemeInit();

      expect(document.documentElement.lang).toBe(expected);
    },
  );

  it("handles localStorage SecurityError gracefully and falls back to system/browser defaults", () => {
    document.documentElement.dataset.theme = "dark";
    setNavigatorLanguage("zh-TW");
    vi.spyOn(Storage.prototype, "getItem").mockImplementation(() => {
      throw new DOMException("Access denied", "SecurityError");
    });

    expect(() => executeThemeInit()).not.toThrow();
    expect(document.documentElement.dataset.theme).toBeUndefined();
    expect(document.documentElement.lang).toBe("zh-CN");
  });
});
