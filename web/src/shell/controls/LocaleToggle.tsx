import { Button } from "@/design-system";
import { useLocale } from "@/locales";

export function LocaleToggle() {
  const { t, toggleLocale } = useLocale();

  return (
    <Button
      variant="ghost"
      size="sm"
      onClick={toggleLocale}
      aria-label={t("locale.switchLabel")}
      className="min-w-10 text-xs font-medium text-fg-muted hover:text-fg"
    >
      {t("locale.toggleText")}
    </Button>
  );
}
