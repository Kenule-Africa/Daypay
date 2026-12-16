// Branded loading state (DEC-058 UI): one tracker for every blocking request
// in the app, so concurrent requests share one overlay and none can dismiss
// it while another is still running. Framework-free so it is unit tested.
//
// - Nothing is shown for requests faster than SHOW_AFTER_MS (no flash), and a
//   fast request is never held open just to show the animation.
// - After SLOW_AFTER_MS a short, neutral message joins the logo.
// - A hold is released after its timeout whatever happens, so the overlay can
//   never stay up indefinitely.

/** Delay before the overlay appears; quicker requests show nothing. */
export const SHOW_AFTER_MS = 150;
/** When the "taking longer" message appears beneath the logo. */
export const SLOW_AFTER_MS = 8_000;
/** The longest any single hold may keep the overlay up. */
export const BLOCKING_TIMEOUT_MS = 45_000;
/** The only words a normal loading state ever shows, and only when slow. */
export const SLOW_MESSAGE = "Taking longer than expected…";

export type LoadingSnapshot = { readonly visible: boolean; readonly slow: boolean; readonly count: number };

export type HoldOptions = {
  /** Called once if the hold reaches its timeout before it is released. */
  onTimeout?: () => void;
  timeoutMs?: number;
  slowAfterMs?: number;
  showAfterMs?: number;
};

type Timers = {
  set: (callback: () => void, ms: number) => unknown;
  clear: (handle: unknown) => void;
};

type Hold = { shown: boolean; slow: boolean; navigation: boolean; handles: unknown[] };

const IDLE: LoadingSnapshot = Object.freeze({ visible: false, slow: false, count: 0 });

export function createLoadingTracker(timers?: Timers) {
  const clock: Timers = timers ?? {
    set: (callback, ms) => globalThis.setTimeout(callback, ms),
    clear: handle => globalThis.clearTimeout(handle as ReturnType<typeof setTimeout>),
  };
  const holds = new Map<number, Hold>();
  const listeners = new Set<() => void>();
  let snapshot: LoadingSnapshot = IDLE;
  let next = 1;

  function publish() {
    let visible = false;
    let slow = false;
    for (const hold of holds.values()) {
      visible ||= hold.shown;
      slow ||= hold.slow;
    }
    const count = holds.size;
    if (snapshot.visible === visible && snapshot.slow === slow && snapshot.count === count) return;
    snapshot = count === 0 ? IDLE : Object.freeze({ visible, slow: visible && slow, count });
    for (const listener of listeners) listener();
  }

  function end(id: number) {
    const hold = holds.get(id);
    if (!hold) return;
    for (const handle of hold.handles) clock.clear(handle);
    holds.delete(id);
    publish();
  }

  /** Starts a blocking hold; the returned function releases it (safe to call twice). */
  function begin(options: HoldOptions = {}, navigation = false): () => void {
    const id = next++;
    const hold: Hold = { shown: false, slow: false, navigation, handles: [] };
    holds.set(id, hold);
    hold.handles.push(
      clock.set(() => {
        hold.shown = true;
        publish();
      }, options.showAfterMs ?? SHOW_AFTER_MS),
      clock.set(() => {
        hold.slow = true;
        publish();
      }, options.slowAfterMs ?? SLOW_AFTER_MS),
      clock.set(() => {
        if (!holds.has(id)) return;
        end(id);
        options.onTimeout?.();
      }, options.timeoutMs ?? BLOCKING_TIMEOUT_MS),
    );
    publish();
    return () => end(id);
  }

  return {
    begin: (options: HoldOptions = {}) => begin(options),
    /**
     * Starts a hold that `navigated()` also ends: kept after a successful
     * action until the route change completes, so the overlay stays up until
     * the destination is ready instead of flashing the old page.
     */
    beginNavigation: (options: HoldOptions = {}) => begin(options, true),
    /** A route change completed: releases every hold that waited for one. */
    navigated() {
      for (const [id, hold] of [...holds]) if (hold.navigation) end(id);
    },
    /** Releases everything, for unmount. */
    reset() {
      for (const id of [...holds.keys()]) end(id);
    },
    subscribe(listener: () => void) {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
    getSnapshot: () => snapshot,
    getServerSnapshot: () => IDLE,
  };
}

export type LoadingTracker = ReturnType<typeof createLoadingTracker>;

/** Returned by `runBlocking` when the hold timed out and the task was abandoned. */
export const TIMED_OUT: unique symbol = Symbol("timed out");

export type RunOptions<T> = HoldOptions & {
  /**
   * Abort the task's signal at the timeout and resolve TIMED_OUT. Leave it
   * false for financial submissions: their outcome may already be decided at
   * the provider, so the caller tells the customer to check its status
   * rather than inviting a duplicate.
   */
  abortOnTimeout?: boolean;
  /** Keep the overlay after success until the next route change. */
  keep?: (value: T) => boolean;
};

/**
 * Runs `task` behind the overlay. The hold always ends: on success (or at the
 * next route change when `keep` says so), on failure, and at the timeout.
 */
export async function runBlocking<T>(
  tracker: LoadingTracker,
  task: (signal: AbortSignal) => Promise<T>,
  options: RunOptions<T> = {},
): Promise<T | typeof TIMED_OUT> {
  const controller = new AbortController();
  let timedOut = false;
  const abort = options.abortOnTimeout ?? true;
  const hold = {
    ...options,
    onTimeout: () => {
      timedOut = true;
      if (abort) controller.abort();
      options.onTimeout?.();
    },
  };
  // A kept hold may outlive the task: it then ends at the route change.
  const release = options.keep ? tracker.beginNavigation(hold) : tracker.begin(hold);
  try {
    const value = await task(controller.signal);
    if (!(options.keep && options.keep(value))) release();
    return value;
  } catch (error) {
    release();
    if (timedOut && abort && error instanceof Error && error.name === "AbortError") return TIMED_OUT;
    throw error;
  }
}
