"use client";

import { useEffect } from "react";

/**
 * Scroll reveals for elements marked `data-dp-reveal`. Content is server-rendered visible;
 * this only hides what starts below the fold, then reveals it once as it scrolls in.
 * Reduced-motion visitors, and browsers without IntersectionObserver, see everything at once.
 */
export default function DeyPayMotion() {
  useEffect(() => {
    if (window.matchMedia("(prefers-reduced-motion: reduce)").matches) return;
    if (!("IntersectionObserver" in window)) return;

    const elements = Array.from(document.querySelectorAll<HTMLElement>("[data-dp-reveal]"));
    const fold = window.innerHeight * 0.92;
    const observer = new IntersectionObserver(
      (entries) => {
        for (const entry of entries) {
          if (!entry.isIntersecting) continue;
          (entry.target as HTMLElement).dataset.dpReveal = "shown";
          observer.unobserve(entry.target);
        }
      },
      { rootMargin: "0px 0px -8% 0px", threshold: 0.12 },
    );

    for (const element of elements) {
      if (element.getBoundingClientRect().top < fold) continue;
      element.dataset.dpReveal = "pending";
      observer.observe(element);
    }
    return () => observer.disconnect();
  }, []);

  return null;
}
