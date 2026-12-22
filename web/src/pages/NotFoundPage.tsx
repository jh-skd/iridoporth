import { Link } from "react-router";
import { Button } from "@/design-system";
import { useLocale } from "@/locales";

export function NotFoundPage() {
  const { t } = useLocale();

  return (
    <section
      aria-labelledby="not-found-heading"
      className="flex flex-1 flex-col items-center justify-center gap-4 px-6 py-16 text-center"
    >
      <p className="font-mono text-xs tracking-widest text-fg-subtle">
        {t("notFound.code")}
      </p>
      <h1
        id="not-found-heading"
        className="text-lg font-medium tracking-display text-fg"
      >
        {t("notFound.title")}
      </h1>
      <p className="max-w-sm text-sm text-fg-muted">
        {t("notFound.description")}
      </p>
      <Button asChild variant="secondary" size="sm" className="mt-2">
        <Link to="/" viewTransition>
          {t("notFound.backHome")}
        </Link>
      </Button>
    </section>
  );
}
