import { Moon, Sun } from "lucide-react";
import { IconButton } from "@/design-system";
import { useLocale } from "@/locales";
import { useTheme } from "@/preferences";

export function ThemeToggle() {
  const { resolved, toggle } = useTheme();
  const { t } = useLocale();
  const isDark = resolved === "dark";

  return (
    <IconButton
      variant="ghost"
      size="sm"
      onClick={toggle}
      aria-label={t(isDark ? "theme.switchToLight" : "theme.switchToDark")}
      className="text-fg-muted hover:text-fg"
    >
      {isDark ? (
        <Sun className="h-4 w-4" aria-hidden="true" />
      ) : (
        <Moon className="h-4 w-4" aria-hidden="true" />
      )}
    </IconButton>
  );
}
