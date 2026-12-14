"use client";

import { useCallback, useEffect, useRef, useState, type RefObject } from "react";

export type Direction = "forward" | "back";

function prefersReducedMotion() {
  return typeof window !== "undefined" && window.matchMedia("(prefers-reduced-motion: reduce)").matches;
}

/**
 * Steps through a sequence. Playback advances one step at a time and stops on the last
 * step; it never loops. With reduced motion, playback never starts on its own and every
 * step is reached by the visitor's own controls.
 */
export function useStepPlayer(count: number, intervalMs: number) {
  const [index, setIndex] = useState(0);
  const [direction, setDirection] = useState<Direction>("forward");
  const [playing, setPlaying] = useState(false);

  useEffect(() => {
    if (!playing) return;
    const timer = window.setTimeout(() => {
      setDirection("forward");
      setIndex((current) => {
        const next = Math.min(current + 1, count - 1);
        if (next >= count - 1) setPlaying(false);
        return next;
      });
    }, intervalMs);
    return () => window.clearTimeout(timer);
  }, [playing, index, count, intervalMs]);

  const go = useCallback(
    (next: number) => {
      const target = Math.max(0, Math.min(count - 1, next));
      setDirection(target >= index ? "forward" : "back");
      setIndex(target);
    },
    [count, index],
  );

  const play = useCallback(() => {
    if (index >= count - 1) {
      setDirection("back");
      setIndex(0);
    }
    setPlaying(true);
  }, [count, index]);

  const pause = useCallback(() => setPlaying(false), []);

  /** Start from the first step, playing unless the visitor prefers reduced motion. */
  const restart = useCallback(() => {
    setDirection("forward");
    setIndex(0);
    setPlaying(!prefersReducedMotion());
  }, []);

  return { index, direction, playing, go, play, pause, restart, last: index >= count - 1 };
}

/** Calls `onEnter` the first time the element is well inside the viewport, and `onLeave` whenever it leaves. */
export function useInView(ref: RefObject<HTMLElement | null>, onEnter: () => void, onLeave: () => void) {
  const entered = useRef(false);
  const handlers = useRef({ onEnter, onLeave });
  handlers.current = { onEnter, onLeave };

  useEffect(() => {
    const element = ref.current;
    if (!element || !("IntersectionObserver" in window)) return;
    const observer = new IntersectionObserver(
      ([entry]) => {
        if (entry.isIntersecting && !entered.current) {
          entered.current = true;
          if (!prefersReducedMotion()) handlers.current.onEnter();
        } else if (!entry.isIntersecting) {
          handlers.current.onLeave();
        }
      },
      { threshold: 0.35 },
    );
    observer.observe(element);
    return () => observer.disconnect();
  }, [ref]);
}
