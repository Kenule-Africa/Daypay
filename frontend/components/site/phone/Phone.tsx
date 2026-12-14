"use client";

import { useEffect, useState } from "react";
import type { Screen } from "@/components/site/data/deypay";
import { describeScreen, ScreenView } from "./screens";
import s from "../deypay.module.css";

type Direction = "forward" | "back";
type Layer = { key: string; screen: Screen; state: "idle" | "enter" | "exit"; dir: Direction };

const EXIT_MS = 450;

/**
 * The DeyPay device. Give it a screen and a stable key; when the key changes, the old
 * screen slides away and the new one settles in. The whole device is exposed to assistive
 * technology as a single image with a text description of the current screen.
 */
export default function Phone({
  screen,
  screenKey,
  direction = "forward",
  label,
  className = "",
}: {
  screen: Screen;
  screenKey: string;
  direction?: Direction;
  label?: string;
  className?: string;
}) {
  const [layers, setLayers] = useState<Layer[]>([{ key: screenKey, screen, state: "idle", dir: direction }]);
  const current = layers[layers.length - 1];

  // Adjusting state during render (rather than in an effect) swaps screens in the same paint.
  if (current.key !== screenKey) {
    setLayers([
      { ...current, state: "exit", dir: direction },
      { key: screenKey, screen, state: "enter", dir: direction },
    ]);
  }

  useEffect(() => {
    if (layers.length < 2) return;
    const timer = window.setTimeout(() => setLayers((list) => list.slice(-1)), EXIT_MS);
    return () => window.clearTimeout(timer);
  }, [layers]);

  return (
    <div role="img" aria-label={label ?? describeScreen(screen)} className={`${s.device} ${className}`}>
      <div className={s.screen} aria-hidden="true">
        <span className={s.island} />
        {layers.map((layer) => (
          <div key={layer.key} className={s.layer} data-state={layer.state} data-dir={layer.dir === "back" ? "back" : undefined}>
            <ScreenView screen={layer.screen} />
          </div>
        ))}
      </div>
    </div>
  );
}
