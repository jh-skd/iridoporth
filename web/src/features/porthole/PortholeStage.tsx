import { useRef } from "react";
import "./porthole.css";
import type { SkyScene } from "./timeSlot";
import { usePortholeOptics } from "./usePortholeOptics";

export interface PortholeStageProps {
  scene: SkyScene;
  title: string;
  tagline: string;
  skyAlt: string;
}

export function PortholeStage({
  scene,
  title,
  tagline,
  skyAlt,
}: PortholeStageProps) {
  const stageRef = useRef<HTMLElement>(null);
  usePortholeOptics(stageRef);

  return (
    <section
      ref={stageRef}
      aria-labelledby="porthole-heading"
      className="porthole-stage flex flex-1 flex-col items-center justify-center px-6 py-8 md:py-10"
    >
      <div className="flex select-none items-center justify-center gap-6 md:gap-12">
        <div
          aria-hidden="true"
          className="porthole-flank porthole-flank--left hidden shrink-0 md:block md:h-[min(44dvh,380px)]"
        >
          <div className="porthole-flank-arc" />
        </div>

        <div className="porthole-frame w-[min(64vw,270px)] shrink-0 md:h-[min(54dvh,460px)] md:w-auto">
          <div className={`porthole-aperture ${scene.fallbackClass}`}>
            <div className="porthole-sky-layer">
              <img
                src={scene.src}
                alt={skyAlt}
                fetchPriority="high"
                decoding="async"
                draggable={false}
                className="porthole-sky-img"
              />
            </div>
            <div aria-hidden="true" className="porthole-glint" />
            <div aria-hidden="true" className="porthole-bezel" />
          </div>
        </div>

        <div
          aria-hidden="true"
          className="porthole-flank porthole-flank--right hidden shrink-0 md:block md:h-[min(44dvh,380px)]"
        >
          <div className="porthole-flank-arc" />
        </div>
      </div>

      <div className="mt-7 flex flex-col items-center gap-2 text-center select-text">
        <h1
          id="porthole-heading"
          className="text-lg font-medium tracking-display text-fg"
        >
          {title}
        </h1>
        <p className="max-w-lg text-balance text-sm text-fg-muted">{tagline}</p>
      </div>
    </section>
  );
}
