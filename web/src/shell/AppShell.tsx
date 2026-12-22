import { Link, NavLink, Outlet } from "react-router";
import { IridoporthMark } from "@/design-system";
import { useLocale } from "@/locales";
import { LocaleToggle } from "./controls/LocaleToggle";
import { ThemeToggle } from "./controls/ThemeToggle";
import { NAV_ITEMS } from "./navigation";

export function AppShell() {
  const { t } = useLocale();

  return (
    <div className="flex min-h-dvh flex-col bg-bg text-fg">
      <a
        href="#main-content"
        className="sr-only fixed top-3 left-3 z-50 rounded-md border border-border-strong bg-surface px-3 py-2 text-xs font-medium text-fg focus:not-sr-only focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-fg"
      >
        {t("skip.toMain")}
      </a>

      <header className="sticky top-0 z-20 h-14 border-b border-border bg-bg/80 backdrop-blur-md [view-transition-name:site-header] md:h-16">
        <div className="mx-auto flex h-full w-full max-w-6xl items-center justify-between gap-4 px-4 sm:px-6">
          <div className="flex items-center gap-6">
            <Link
              to="/"
              viewTransition
              className="inline-flex items-center gap-2 rounded-md text-sm font-medium tracking-tight text-fg transition-opacity hover:opacity-80 focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-fg"
            >
              <IridoporthMark className="h-5 w-5 md:h-[22px] md:w-[22px]" />
              <span>{t("brand.name")}</span>
            </Link>

            {NAV_ITEMS.length > 0 ? (
              <nav
                aria-label={t("nav.primary")}
                className="flex items-center gap-5"
              >
                {NAV_ITEMS.map((item) => (
                  <NavLink
                    key={item.to}
                    to={item.to}
                    viewTransition
                    className={({ isActive }) =>
                      isActive
                        ? "border-b border-fg py-1 text-sm font-medium text-fg focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-fg"
                        : "border-b border-transparent py-1 text-sm text-fg-muted transition-colors hover:text-fg focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-fg"
                    }
                  >
                    {t(item.labelKey)}
                  </NavLink>
                ))}
              </nav>
            ) : null}
          </div>

          <div className="flex items-center gap-1.5">
            <LocaleToggle />
            <ThemeToggle />
          </div>
        </div>
      </header>

      <main
        id="main-content"
        tabIndex={-1}
        className="flex flex-1 flex-col outline-none"
      >
        <Outlet />
      </main>
    </div>
  );
}
