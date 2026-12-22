import { act, renderHook } from "@testing-library/react";
import { createElement, type ReactNode } from "react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  type ResolvedTheme,
  STORAGE_KEYS,
  type ThemeOverride,
} from "./storage";
import { ThemeProvider, useTheme } from "./ThemeProvider";
import { DARK_MEDIA_QUERY } from "./theme";

type ThemeListener = (event: MediaQueryListEvent) => void;

interface MockMatchMedia {
  setSystemTheme: (next: ResolvedTheme) => void;
  getListenerCount: () => number;
  removeEventListener: ReturnType<typeof vi.fn>;
}

function installMatchMedia(initial: ResolvedTheme): MockMatchMedia {
  let currentMatches = initial === "dark";
  const listeners = new Set<ThemeListener>();

  const addEventListener = vi.fn(
    (type: string, listener: EventListenerOrEventListenerObject) => {
      if (type === "change" && typeof listener === "function") {
        listeners.add(listener as ThemeListener);
      }
    },
  );

  const removeEventListener = vi.fn(
    (type: string, listener: EventListenerOrEventListenerObject) => {
      if (type === "change" && typeof listener === "function") {
        listeners.delete(listener as ThemeListener);
      }
    },
  );

  Object.defineProperty(window, "matchMedia", {
    configurable: true,
    writable: true,
    value: vi.fn((query: string) => ({
      get matches() {
        return query === DARK_MEDIA_QUERY ? currentMatches : false;
      },
      media: query,
      onchange: null,
      addEventListener,
      removeEventListener,
      addListener: vi.fn(),
      removeListener: vi.fn(),
      dispatchEvent: vi.fn(),
    })),
  });

  return {
    setSystemTheme(next: ResolvedTheme) {
      currentMatches = next === "dark";
      const event = {
        matches: currentMatches,
        media: DARK_MEDIA_QUERY,
      } as MediaQueryListEvent;
      for (const listener of listeners) {
        listener(event);
      }
    },
    getListenerCount() {
      return listeners.size;
    },
    removeEventListener,
  };
}

function wrapper({ children }: { children: ReactNode }) {
  return createElement(ThemeProvider, null, children);
}

function dispatchStorageEvent(key: string | null, newValue: string | null) {
  window.dispatchEvent(
    new StorageEvent("storage", {
      key,
      newValue,
      storageArea: window.localStorage,
    }),
  );
}

interface DecisionTableRow {
  row: number;
  label: string;
  initialOverride: ThemeOverride | null;
  initialSystem: ResolvedTheme;
  action: "toggle" | "os-change";
  nextSystem?: ResolvedTheme;
  expectedOverride: ThemeOverride | null;
  expectedResolved: ResolvedTheme;
  expectedStorage: ThemeOverride | null;
  expectedDataTheme: ThemeOverride | undefined;
}

const DECISION_TABLE: readonly DecisionTableRow[] = [
  {
    row: 1,
    label: "system light + toggle -> explicit dark override",
    initialOverride: null,
    initialSystem: "light",
    action: "toggle",
    expectedOverride: "dark",
    expectedResolved: "dark",
    expectedStorage: "dark",
    expectedDataTheme: "dark",
  },
  {
    row: 2,
    label: "system dark + toggle -> explicit light override",
    initialOverride: null,
    initialSystem: "dark",
    action: "toggle",
    expectedOverride: "light",
    expectedResolved: "light",
    expectedStorage: "light",
    expectedDataTheme: "light",
  },
  {
    row: 3,
    label:
      "dark override on light system + toggle -> clears override to follow light",
    initialOverride: "dark",
    initialSystem: "light",
    action: "toggle",
    expectedOverride: null,
    expectedResolved: "light",
    expectedStorage: null,
    expectedDataTheme: undefined,
  },
  {
    row: 4,
    label:
      "light override on dark system + toggle -> clears override to follow dark",
    initialOverride: "light",
    initialSystem: "dark",
    action: "toggle",
    expectedOverride: null,
    expectedResolved: "dark",
    expectedStorage: null,
    expectedDataTheme: undefined,
  },
  {
    row: 5,
    label:
      "dark override matching dark system + toggle -> switches to light override",
    initialOverride: "dark",
    initialSystem: "dark",
    action: "toggle",
    expectedOverride: "light",
    expectedResolved: "light",
    expectedStorage: "light",
    expectedDataTheme: "light",
  },
  {
    row: 6,
    label:
      "light override matching light system + toggle -> switches to dark override",
    initialOverride: "light",
    initialSystem: "light",
    action: "toggle",
    expectedOverride: "dark",
    expectedResolved: "dark",
    expectedStorage: "dark",
    expectedDataTheme: "dark",
  },
  {
    row: 7,
    label:
      "dark override + OS flips light -> dark keeps explicit dark override",
    initialOverride: "dark",
    initialSystem: "light",
    action: "os-change",
    nextSystem: "dark",
    expectedOverride: "dark",
    expectedResolved: "dark",
    expectedStorage: "dark",
    expectedDataTheme: "dark",
  },
  {
    row: 8,
    label: "no override + OS flips light -> dark follows OS without persisting",
    initialOverride: null,
    initialSystem: "light",
    action: "os-change",
    nextSystem: "dark",
    expectedOverride: null,
    expectedResolved: "dark",
    expectedStorage: null,
    expectedDataTheme: undefined,
  },
];

describe("ThemeProvider smart two-state theme management", () => {
  beforeEach(() => {
    window.localStorage.clear();
    delete document.documentElement.dataset.theme;
  });

  afterEach(() => {
    vi.restoreAllMocks();
    window.localStorage.clear();
    delete document.documentElement.dataset.theme;
  });

  it.each(DECISION_TABLE)(
    "Row $row: $label",
    ({
      initialOverride,
      initialSystem,
      action,
      nextSystem,
      expectedOverride,
      expectedResolved,
      expectedStorage,
      expectedDataTheme,
    }) => {
      if (initialOverride !== null) {
        window.localStorage.setItem(STORAGE_KEYS.theme, initialOverride);
      }
      const media = installMatchMedia(initialSystem);

      const { result, unmount } = renderHook(() => useTheme(), { wrapper });

      expect(result.current.override).toBe(initialOverride);
      expect(result.current.system).toBe(initialSystem);

      act(() => {
        if (action === "toggle") {
          result.current.toggle();
        } else if (nextSystem !== undefined) {
          media.setSystemTheme(nextSystem);
        }
      });

      expect(result.current.override).toBe(expectedOverride);
      expect(result.current.resolved).toBe(expectedResolved);
      expect(window.localStorage.getItem(STORAGE_KEYS.theme)).toBe(
        expectedStorage,
      );
      expect(document.documentElement.dataset.theme).toBe(expectedDataTheme);

      unmount();
      expect(media.getListenerCount()).toBe(0);
    },
  );

  it("still toggles state and DOM when localStorage throws SecurityError", () => {
    installMatchMedia("light");
    const securityError = new DOMException("Storage disabled", "SecurityError");

    vi.spyOn(Storage.prototype, "getItem").mockImplementation(() => {
      throw securityError;
    });
    vi.spyOn(Storage.prototype, "setItem").mockImplementation(() => {
      throw securityError;
    });
    vi.spyOn(Storage.prototype, "removeItem").mockImplementation(() => {
      throw securityError;
    });

    const { result } = renderHook(() => useTheme(), { wrapper });

    expect(result.current.override).toBeNull();
    expect(result.current.resolved).toBe("light");
    expect(document.documentElement.dataset.theme).toBeUndefined();

    act(() => {
      result.current.toggle();
    });

    expect(result.current.override).toBe("dark");
    expect(result.current.resolved).toBe("dark");
    expect(document.documentElement.dataset.theme).toBe("dark");

    act(() => {
      result.current.toggle();
    });

    expect(result.current.override).toBeNull();
    expect(result.current.resolved).toBe("light");
    expect(document.documentElement.dataset.theme).toBeUndefined();
  });

  it("syncs valid cross-tab storage events, resets invalid values to null, and ignores unrelated keys", () => {
    installMatchMedia("light");
    const { result } = renderHook(() => useTheme(), { wrapper });

    act(() => {
      dispatchStorageEvent(STORAGE_KEYS.theme, "dark");
    });

    expect(result.current.override).toBe("dark");
    expect(result.current.resolved).toBe("dark");
    expect(document.documentElement.dataset.theme).toBe("dark");

    act(() => {
      dispatchStorageEvent(STORAGE_KEYS.locale, "zh-CN");
      dispatchStorageEvent("unrelated:key", "light");
      dispatchStorageEvent(null, null);
    });

    expect(result.current.override).toBe("dark");
    expect(result.current.resolved).toBe("dark");
    expect(document.documentElement.dataset.theme).toBe("dark");

    act(() => {
      dispatchStorageEvent(STORAGE_KEYS.theme, "sepia");
    });

    expect(result.current.override).toBeNull();
    expect(result.current.resolved).toBe("light");
    expect(document.documentElement.dataset.theme).toBeUndefined();

    act(() => {
      dispatchStorageEvent(STORAGE_KEYS.theme, "light");
    });

    expect(result.current.override).toBe("light");
    expect(document.documentElement.dataset.theme).toBe("light");

    act(() => {
      dispatchStorageEvent(STORAGE_KEYS.theme, null);
    });

    expect(result.current.override).toBeNull();
    expect(document.documentElement.dataset.theme).toBeUndefined();
  });

  it("falls back to light system theme when window.matchMedia is unavailable", () => {
    Object.defineProperty(window, "matchMedia", {
      configurable: true,
      writable: true,
      value: undefined,
    });

    const { result } = renderHook(() => useTheme(), { wrapper });

    expect(result.current.system).toBe("light");
    expect(result.current.resolved).toBe("light");
    expect(result.current.override).toBeNull();
  });

  it("throws a descriptive error when useTheme is called outside ThemeProvider", () => {
    const consoleError = vi
      .spyOn(console, "error")
      .mockImplementation(() => {});

    expect(() => renderHook(() => useTheme())).toThrow(/ThemeProvider/);

    consoleError.mockRestore();
  });
});
