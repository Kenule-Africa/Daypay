"use client";

import { usePathname } from "next/navigation";
import * as React from "react";
import { BrandPulse } from "@/components/brand/brand-pulse";
import { SlowNote } from "@/components/brand/app-loader";
import {
  createLoadingTracker,
  runBlocking,
  SLOW_MESSAGE,
  type HoldOptions,
  type LoadingTracker,
  type RunOptions,
  TIMED_OUT,
} from "@/lib/loading";
import { type ApiResult, request } from "@/lib/api";
import { cn } from "@/lib/utils";

export { TIMED_OUT } from "@/lib/loading";

const LoadingContext = React.createContext<LoadingTracker | null>(null);

/**
 * The one blocking loading layer for the whole app (root layout). Every
 * blocking request takes a hold on the shared tracker; the overlay shows while
 * any hold is older than SHOW_AFTER_MS, so concurrent requests never stack
 * overlays or dismiss each other's. Route changes end the holds kept for them.
 */
export function LoadingProvider({ children }: { children: React.ReactNode }) {
  const [tracker] = React.useState(createLoadingTracker);
  const state = React.useSyncExternalStore(tracker.subscribe, tracker.getSnapshot, tracker.getServerSnapshot);
  const pathname = usePathname();

  React.useEffect(() => {
    tracker.navigated();
  }, [pathname, tracker]);
  React.useEffect(() => () => tracker.reset(), [tracker]);

  // While blocked, the page beneath is inert (no clicks, keys or focus) but
  // stays visible through the frosted layer; focus returns afterwards.
  const restore = React.useRef<HTMLElement | null>(null);
  React.useEffect(() => {
    if (state.visible) {
      restore.current = document.activeElement instanceof HTMLElement ? document.activeElement : null;
      return;
    }
    const element = restore.current;
    restore.current = null;
    if (element?.isConnected && !element.matches(":disabled")) element.focus({ preventScroll: true });
  }, [state.visible]);

  return (
    <LoadingContext.Provider value={tracker}>
      <div className="contents" inert={state.visible || undefined}>
        {children}
      </div>
      <BlockingOverlay visible={state.visible} slow={state.slow} />
    </LoadingContext.Provider>
  );
}

function BlockingOverlay({ visible, slow }: { visible: boolean; slow: boolean }) {
  return (
    <>
      {/* Always mounted, so screen readers hear the change; no visible text. */}
      <p role="status" aria-live="polite" className="sr-only">
        {visible ? (slow ? SLOW_MESSAGE : "Please wait") : ""}
      </p>
      <div
        aria-hidden
        data-loading-overlay={visible ? "visible" : "hidden"}
        className={cn(
          "fixed inset-0 z-[90] flex items-center justify-center bg-white/65 backdrop-blur-[5px] transition-[opacity,visibility] duration-200 ease-out",
          visible ? "visible opacity-100" : "invisible opacity-0",
        )}
      >
        {visible && <BrandPulse priority className="w-14" />}
        {visible && slow && <SlowNote />}
      </div>
    </>
  );
}

function useTracker(): LoadingTracker {
  const tracker = React.useContext(LoadingContext);
  if (!tracker) throw new Error("useBlocking needs LoadingProvider (app/layout.tsx)");
  return tracker;
}

/**
 * Blocking feedback for an important user action: authentication, payment
 * submission, a significant account change. Not for quotes, polling or
 * background refreshes, which use localized marks or skeletons.
 */
export function useBlocking() {
  const tracker = useTracker();
  return React.useMemo(
    () => ({
      /** Runs `task` behind the overlay; see runBlocking for timeouts and `keep`. */
      run<T>(task: (signal: AbortSignal) => Promise<T>, options?: RunOptions<T>): Promise<T | typeof TIMED_OUT> {
        return runBlocking(tracker, task, options);
      },
      /** A manual hold, for flows that are not a single promise. */
      begin(options?: HoldOptions) {
        return tracker.begin(options);
      },
      /** A hold that also ends when the next route has rendered. */
      untilNavigation(options?: HoldOptions) {
        return tracker.beginNavigation(options);
      },
    }),
    [tracker],
  );
}

export type Blocking = ReturnType<typeof useBlocking>;
export const isTimedOut = (value: unknown): value is typeof TIMED_OUT => value === TIMED_OUT;

/**
 * `request` behind the overlay. With the default abortOnTimeout an abandoned
 * request resolves as a TIMEOUT failure (describeFailure words it). Financial
 * submissions pass `abortOnTimeout: false` and an `onTimeout` that points the
 * customer to the transaction's status instead of a retry.
 */
export function useBlockingRequest() {
  const blocking = useBlocking();
  return React.useCallback(
    async <T = Record<string, never>,>(
      path: string,
      options: Parameters<typeof request>[1] = {},
      run: RunOptions<ApiResult<T>> = {},
    ): Promise<ApiResult<T>> => {
      const result = await blocking.run(signal => request<T>(path, { ...options, signal }), run);
      return result === TIMED_OUT ? { ok: false, status: 0, code: "TIMEOUT" } : result;
    },
    [blocking],
  );
}

/**
 * Shown when a money-moving submission outlives the overlay: its outcome may
 * already be decided, so the customer checks its status before any retry.
 */
export const STILL_CONFIRMING =
  "We're still confirming this. Check your activity for its status before you try again; retrying here can't create a second payment.";
