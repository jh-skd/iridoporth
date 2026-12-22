import { useEffect, useState } from "react";
import { PortholeStage } from "@/features/porthole/PortholeStage";
import {
  msUntilNextSlotBoundary,
  resolveTimeSlot,
  SKY_SCENES,
  type TimeSlot,
} from "@/features/porthole/timeSlot";
import { useLocale } from "@/locales";

function getInitialSlot(): TimeSlot {
  return resolveTimeSlot({
    search: typeof window !== "undefined" ? window.location.search : "",
    isDev: import.meta.env.DEV,
  });
}

export function HomePage() {
  const { t } = useLocale();
  const [slot, setSlot] = useState<TimeSlot>(getInitialSlot);

  useEffect(() => {
    const search = typeof window !== "undefined" ? window.location.search : "";
    let timerId: number | undefined;

    const scheduleNext = () => {
      const delay = msUntilNextSlotBoundary(new Date());
      timerId = window.setTimeout(() => {
        setSlot(
          resolveTimeSlot({
            search,
            isDev: import.meta.env.DEV,
          }),
        );
        scheduleNext();
      }, delay);
    };

    scheduleNext();
    return () => {
      if (timerId !== undefined) {
        window.clearTimeout(timerId);
      }
    };
  }, []);

  const scene = SKY_SCENES[slot];

  return (
    <PortholeStage
      scene={scene}
      title={t("brand.name")}
      tagline={t("home.tagline")}
      skyAlt={t(scene.altKey)}
    />
  );
}
