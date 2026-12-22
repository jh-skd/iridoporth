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
  detectBrowserLocale,
  isLocale,
  type Locale,
  STORAGE_KEYS,
  safeReadStorage,
  safeWriteStorage,
} from "@/preferences/storage";
import { enMessages } from "./en";
import { zhMessages } from "./zh";

type MessageKey = keyof typeof enMessages;

const CATALOGS: Record<Locale, Record<MessageKey, string>> = {
  en: enMessages,
  "zh-CN": zhMessages,
};

export interface LocaleState {
  locale: Locale;
  setLocale: (next: Locale) => void;
  toggleLocale: () => void;
  t: (key: MessageKey) => string;
}

const LocaleContext = createContext<LocaleState | null>(null);

function resolveInitialLocale(): Locale {
  const stored = safeReadStorage(STORAGE_KEYS.locale);
  if (isLocale(stored)) {
    return stored;
  }
  if (
    typeof document !== "undefined" &&
    isLocale(document.documentElement.lang)
  ) {
    return document.documentElement.lang;
  }
  return detectBrowserLocale();
}

export function LocaleProvider({ children }: { children: ReactNode }) {
  const [locale, setLocaleState] = useState<Locale>(() =>
    resolveInitialLocale(),
  );

  const t = useCallback((key: MessageKey) => CATALOGS[locale][key], [locale]);

  useEffect(() => {
    if (typeof document === "undefined") {
      return;
    }
    document.documentElement.lang = locale;
    document.title = t("meta.title");
  }, [locale, t]);

  useEffect(() => {
    if (typeof window === "undefined") {
      return;
    }

    const handleStorage = (event: StorageEvent) => {
      if (event.key !== STORAGE_KEYS.locale) {
        return;
      }
      setLocaleState(
        isLocale(event.newValue) ? event.newValue : detectBrowserLocale(),
      );
    };

    window.addEventListener("storage", handleStorage);
    return () => {
      window.removeEventListener("storage", handleStorage);
    };
  }, []);

  const setLocale = useCallback((next: Locale) => {
    safeWriteStorage(STORAGE_KEYS.locale, next);
    setLocaleState(next);
  }, []);

  const toggleLocale = useCallback(() => {
    const next: Locale = locale === "en" ? "zh-CN" : "en";
    safeWriteStorage(STORAGE_KEYS.locale, next);
    setLocaleState(next);
  }, [locale]);

  const value = useMemo<LocaleState>(
    () => ({
      locale,
      setLocale,
      toggleLocale,
      t,
    }),
    [locale, setLocale, toggleLocale, t],
  );

  return <LocaleContext value={value}>{children}</LocaleContext>;
}

export function useLocale(): LocaleState {
  const context = useContext(LocaleContext);
  if (context === null) {
    throw new Error("useLocale must be used within a LocaleProvider.");
  }
  return context;
}
