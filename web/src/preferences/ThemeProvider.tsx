import {
  createContext,
  type ReactNode,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useState,
} from "react";
import {
  isThemeOverride,
  type ResolvedTheme,
  STORAGE_KEYS,
  type ThemeOverride,
} from "./storage";
import {
  applyThemeToDom,
  DARK_MEDIA_QUERY,
  getSystemTheme,
  persistThemeOverride,
  readStoredThemeOverride,
  resolveEffectiveTheme,
  resolveNextThemeOverride,
} from "./theme";

export interface ThemeState {
  override: ThemeOverride | null;
  system: ResolvedTheme;
  resolved: ResolvedTheme;
  toggle: () => void;
}

const ThemeContext = createContext<ThemeState | null>(null);

export function ThemeProvider({ children }: { children: ReactNode }) {
  const [override, setOverride] = useState<ThemeOverride | null>(() =>
    readStoredThemeOverride(),
  );
  const [system, setSystem] = useState<ResolvedTheme>(() => getSystemTheme());

  useEffect(() => {
    applyThemeToDom(override);
  }, [override]);

  useEffect(() => {
    if (
      typeof window === "undefined" ||
      typeof window.matchMedia !== "function"
    ) {
      return;
    }
    const mediaQuery = window.matchMedia(DARK_MEDIA_QUERY);
    if (typeof mediaQuery.addEventListener !== "function") {
      return;
    }

    const handleChange = (event: MediaQueryListEvent) => {
      // Only track the OS theme; never retroactively clear an explicit user override.
      setSystem(event.matches ? "dark" : "light");
    };

    mediaQuery.addEventListener("change", handleChange);
    return () => {
      mediaQuery.removeEventListener("change", handleChange);
    };
  }, []);

  useEffect(() => {
    if (typeof window === "undefined") {
      return;
    }

    const handleStorage = (event: StorageEvent) => {
      if (event.key !== STORAGE_KEYS.theme) {
        return;
      }
      setOverride(isThemeOverride(event.newValue) ? event.newValue : null);
    };

    window.addEventListener("storage", handleStorage);
    return () => {
      window.removeEventListener("storage", handleStorage);
    };
  }, []);

  const toggle = useCallback(() => {
    const next = resolveNextThemeOverride(override, system);
    persistThemeOverride(next);
    applyThemeToDom(next);
    setOverride(next);
  }, [override, system]);

  const resolved = resolveEffectiveTheme(override, system);

  const value = useMemo<ThemeState>(
    () => ({
      override,
      system,
      resolved,
      toggle,
    }),
    [override, system, resolved, toggle],
  );

  return <ThemeContext value={value}>{children}</ThemeContext>;
}

export function useTheme(): ThemeState {
  const context = useContext(ThemeContext);
  if (context === null) {
    throw new Error("useTheme must be used within a ThemeProvider.");
  }
  return context;
}
