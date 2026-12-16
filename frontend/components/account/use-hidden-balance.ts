"use client";

import * as React from "react";

const HIDE_KEY = "deypay:hide-balance";

/** Remembers the balance visibility choice on this device, shared by the wallet home and asset pages. */
export function useHiddenBalance(): [boolean, () => void] {
  const [hidden, setHidden] = React.useState(false);
  React.useEffect(() => {
    try {
      setHidden(window.localStorage.getItem(HIDE_KEY) === "1");
    } catch {
      // Storage can be unavailable; the balance simply shows.
    }
  }, []);
  const toggle = () =>
    setHidden(current => {
      try {
        window.localStorage.setItem(HIDE_KEY, current ? "0" : "1");
      } catch {
        // Keep the choice for this page only.
      }
      return !current;
    });
  return [hidden, toggle];
}
