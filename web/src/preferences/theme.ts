import {
  isThemeOverride,
  type ResolvedTheme,
  STORAGE_KEYS,
  safeReadStorage,
  safeRemoveStorage,
  safeWriteStorage,
  type ThemeOverride,
} from "./storage";

export const DARK_MEDIA_QUERY = "(prefers-color-scheme: dark)";

export function getSystemTheme(): ResolvedTheme {
  if (
    typeof window === "undefined" ||
    typeof window.matchMedia !== "function"
  ) {
    return "light";
  }
  return window.matchMedia(DARK_MEDIA_QUERY).matches ? "dark" : "light";
}

export function resolveEffectiveTheme(
  override: ThemeOverride | null,
  system: ResolvedTheme,
): ResolvedTheme {
  return override ?? system;
}

export function resolveNextThemeOverride(
  currentOverride: ThemeOverride | null,
  system: ResolvedTheme,
): ThemeOverride | null {
  const target: ResolvedTheme =
    resolveEffectiveTheme(currentOverride, system) === "dark"
      ? "light"
      : "dark";
  // Returning null when target matches the OS lets users undo an override and follow the system again.
  return target === system ? null : target;
}

export function applyThemeToDom(override: ThemeOverride | null): void {
  if (typeof document === "undefined") {
    return;
  }
  if (override !== null) {
    document.documentElement.dataset.theme = override;
  } else {
    delete document.documentElement.dataset.theme;
  }
}

export function readStoredThemeOverride(): ThemeOverride | null {
  const stored = safeReadStorage(STORAGE_KEYS.theme);
  return isThemeOverride(stored) ? stored : null;
}

export function persistThemeOverride(override: ThemeOverride | null): void {
  if (override !== null) {
    safeWriteStorage(STORAGE_KEYS.theme, override);
  } else {
    safeRemoveStorage(STORAGE_KEYS.theme);
  }
}
