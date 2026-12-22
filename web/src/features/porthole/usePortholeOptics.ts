import { type RefObject, useEffect } from "react";

const FINE_POINTER_QUERY = "(hover: hover) and (pointer: fine)";
const REDUCED_MOTION_QUERY = "(prefers-reduced-motion: reduce)";
const MAX_PARALLAX_PX = 5;

const OPTICS_CSS_VARS = [
  "--porthole-px",
  "--porthole-py",
  "--porthole-glint-x",
  "--porthole-glint-y",
  "--porthole-glint-opacity",
] as const;

function clamp(value: number, min: number, max: number): number {
  return Math.min(Math.max(value, min), max);
}

function formatPx(value: number): string {
  const normalized = value === 0 ? 0 : value;
  return `${normalized.toFixed(2)}px`;
}

/**
 * Drives subtle pointer-reactive parallax and specular glass glint on the stage
 * strictly for fine-pointer devices without reduced-motion preference.
 */
export function usePortholeOptics(
  stageRef: RefObject<HTMLElement | null>,
): void {
  useEffect(() => {
    if (
      typeof window === "undefined" ||
      typeof window.matchMedia !== "function"
    ) {
      return;
    }

    const stage = stageRef.current;
    if (!stage) {
      return;
    }

    const finePointerMql = window.matchMedia(FINE_POINTER_QUERY);
    const reducedMotionMql = window.matchMedia(REDUCED_MOTION_QUERY);

    let active = false;
    let rafId: number | null = null;
    let lastClientX = 0;
    let lastClientY = 0;

    const cancelPendingFrame = () => {
      if (rafId !== null) {
        window.cancelAnimationFrame(rafId);
        rafId = null;
      }
    };

    const resetOpticsVars = () => {
      for (const name of OPTICS_CSS_VARS) {
        stage.style.removeProperty(name);
      }
    };

    const applyOptics = () => {
      rafId = null;
      const rect = stage.getBoundingClientRect();
      if (rect.width === 0 || rect.height === 0) {
        return;
      }

      const ratioX = clamp((lastClientX - rect.left) / rect.width, 0, 1);
      const ratioY = clamp((lastClientY - rect.top) / rect.height, 0, 1);
      const nx = ratioX * 2 - 1;
      const ny = ratioY * 2 - 1;

      stage.style.setProperty("--porthole-px", formatPx(-nx * MAX_PARALLAX_PX));
      stage.style.setProperty("--porthole-py", formatPx(-ny * MAX_PARALLAX_PX));
      stage.style.setProperty(
        "--porthole-glint-x",
        `${(ratioX * 100).toFixed(2)}%`,
      );
      stage.style.setProperty(
        "--porthole-glint-y",
        `${(ratioY * 100).toFixed(2)}%`,
      );
      stage.style.setProperty("--porthole-glint-opacity", "1");
    };

    const handlePointerMove = (event: PointerEvent) => {
      lastClientX = event.clientX;
      lastClientY = event.clientY;
      if (rafId === null) {
        rafId = window.requestAnimationFrame(applyOptics);
      }
    };

    const handlePointerLeave = () => {
      cancelPendingFrame();
      resetOpticsVars();
    };

    const enable = () => {
      if (active) {
        return;
      }
      stage.addEventListener("pointermove", handlePointerMove, {
        passive: true,
      });
      stage.addEventListener("pointerleave", handlePointerLeave);
      active = true;
    };

    const disable = () => {
      if (!active) {
        return;
      }
      stage.removeEventListener("pointermove", handlePointerMove);
      stage.removeEventListener("pointerleave", handlePointerLeave);
      cancelPendingFrame();
      resetOpticsVars();
      active = false;
    };

    const syncOptics = () => {
      if (finePointerMql.matches && !reducedMotionMql.matches) {
        enable();
      } else {
        disable();
      }
    };

    syncOptics();
    finePointerMql.addEventListener("change", syncOptics);
    reducedMotionMql.addEventListener("change", syncOptics);

    return () => {
      finePointerMql.removeEventListener("change", syncOptics);
      reducedMotionMql.removeEventListener("change", syncOptics);
      disable();
    };
  }, [stageRef]);
}
