"use client";

import { useRouter } from "next/navigation";
import * as React from "react";

/** Dispatched on `window` after each committed change, for client-held state. */
export const SYNC_EVENT = "deypay:sync";

const EVENTS = "/api/v1/events";
/** Coalesces a burst of changes (one deposit moves several records) into one re-read. */
const DEBOUNCE_MS = 400;
/** Re-read pace while the live stream is unavailable. */
const FALLBACK_MS = 30_000;
/** When a refused stream (signed out, service unavailable) is tried again. */
const REOPEN_MS = 60_000;

/**
 * Real-time wallet sync (DEC-061). The API's event stream says only "your
 * account changed" after a change is committed (a deposit detected or
 * credited, a transfer received, a status moved); the page then re-reads
 * everything from the server, so balances, statuses and history update
 * without a refresh and never show anything the API has not confirmed.
 *
 * The page was rendered before its stream was subscribed, so anything
 * committed in between would be missed. The server sends `ready` only after
 * the subscription exists, and the page re-reads on it: every change is then
 * either in that re-read or announced afterwards. A reconnect is answered
 * with `change`, and leaving fallback polling re-reads once as well.
 *
 * Only a visible tab holds a stream: a hidden tab closes it and re-reads once
 * when shown again. The browser reconnects on its own after a dropped
 * connection and the server answers a reconnect with a change. If the stream
 * is refused or keeps failing, the page re-reads every 30 seconds while
 * visible until the stream opens again.
 */
export function LiveSync() {
  const router = useRouter();

  React.useEffect(() => {
    let source: EventSource | null = null;
    let debounce: number | undefined;
    let fallback: number | undefined;
    let reopen: number | undefined;
    let failures = 0;

    const reread = () => {
      window.clearTimeout(debounce);
      debounce = window.setTimeout(() => {
        router.refresh();
        window.dispatchEvent(new Event(SYNC_EVENT));
      }, DEBOUNCE_MS);
    };
    const startFallback = () => {
      if (fallback !== undefined) return;
      fallback = window.setInterval(() => {
        if (document.visibilityState === "visible") reread();
      }, FALLBACK_MS);
    };
    const stopFallback = () => {
      window.clearInterval(fallback);
      fallback = undefined;
    };
    const close = () => {
      source?.close();
      source = null;
    };
    const open = () => {
      window.clearTimeout(reopen);
      if (source || document.visibilityState !== "visible") return;
      if (typeof window.EventSource !== "function") {
        startFallback();
        return;
      }
      const stream = new EventSource(EVENTS);
      source = stream;
      stream.onopen = () => {
        failures = 0;
        if (fallback !== undefined) reread();
        stopFallback();
      };
      // Subscribed: catch up on whatever committed since the page was rendered.
      stream.addEventListener("ready", reread);
      stream.addEventListener("change", reread);
      stream.onerror = () => {
        failures += 1;
        if (stream.readyState === EventSource.CLOSED) {
          // Refused outright: the browser will not retry by itself.
          close();
          startFallback();
          reopen = window.setTimeout(open, REOPEN_MS);
        } else if (failures >= 3) {
          startFallback();
        }
      };
    };
    const onVisibility = () => {
      if (document.visibilityState === "visible") {
        open();
        reread();
      } else {
        close();
      }
    };

    open();
    document.addEventListener("visibilitychange", onVisibility);
    return () => {
      document.removeEventListener("visibilitychange", onVisibility);
      close();
      stopFallback();
      window.clearTimeout(debounce);
      window.clearTimeout(reopen);
    };
  }, [router]);

  return null;
}
