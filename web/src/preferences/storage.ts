export const STORAGE_KEYS = {
  theme: "irido:theme",
  locale: "irido:locale",
} as const;

export type ThemeOverride = "light" | "dark";
export type ResolvedTheme = "light" | "dark";
export type Locale = "en" | "zh-CN";

export function isThemeOverride(value: unknown): value is ThemeOverride {
  return value === "light" || value === "dark";
}

export function isLocale(value: unknown): value is Locale {
  return value === "en" || value === "zh-CN";
}

export function safeReadStorage(key: string): string | null {
  if (typeof window === "undefined") {
    return null;
  }
  try {
    return window.localStorage.getItem(key);
  } catch {
    return null;
  }
}

export function safeWriteStorage(key: string, value: string): void {
  if (typeof window === "undefined") {
    return;
  }
  try {
    window.localStorage.setItem(key, value);
  } catch {
    // Restricted storage contexts (e.g. private/sandboxed browsing) keep state in memory.
  }
}

export function safeRemoveStorage(key: string): void {
  if (typeof window === "undefined") {
    return;
  }
  try {
    window.localStorage.removeItem(key);
  } catch {
    // Restricted storage contexts ignore removal failures without breaking DOM updates.
  }
}

export function detectBrowserLocale(): Locale {
  const language =
    typeof navigator !== "undefined" && typeof navigator.language === "string"
      ? navigator.language.toLowerCase()
      : "";
  return language.startsWith("zh") ? "zh-CN" : "en";
}
