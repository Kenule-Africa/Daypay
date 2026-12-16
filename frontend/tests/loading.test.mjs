import assert from "node:assert/strict";
import { test } from "node:test";
import {
  BLOCKING_TIMEOUT_MS,
  SHOW_AFTER_MS,
  SLOW_AFTER_MS,
  SLOW_MESSAGE,
  TIMED_OUT,
  createLoadingTracker,
  runBlocking,
} from "../lib/loading.ts";

/** A manual clock: timers fire only when the test advances it. */
function fakeTimers() {
  let now = 0;
  let next = 1;
  const pending = new Map();
  return {
    timers: {
      set(callback, ms) {
        const id = next++;
        pending.set(id, { at: now + ms, callback });
        return id;
      },
      clear(id) {
        pending.delete(id);
      },
    },
    advance(ms) {
      const target = now + ms;
      for (;;) {
        const due = [...pending].filter(([, t]) => t.at <= target).sort((a, b) => a[1].at - b[1].at)[0];
        if (!due) break;
        pending.delete(due[0]);
        now = due[1].at;
        due[1].callback();
      }
      now = target;
    },
    get count() {
      return pending.size;
    },
  };
}

test("the documented thresholds and the only loading words", () => {
  assert.equal(SHOW_AFTER_MS, 150);
  assert.equal(SLOW_AFTER_MS, 8_000);
  assert.ok(BLOCKING_TIMEOUT_MS > SLOW_AFTER_MS);
  assert.equal(SLOW_MESSAGE, "Taking longer than expected…");
});

test("a fast request never shows the overlay", () => {
  const clock = fakeTimers();
  const tracker = createLoadingTracker(clock.timers);
  const release = tracker.begin();
  clock.advance(SHOW_AFTER_MS - 1);
  assert.equal(tracker.getSnapshot().visible, false);
  release();
  clock.advance(SLOW_AFTER_MS);
  assert.deepEqual({ ...tracker.getSnapshot() }, { visible: false, slow: false, count: 0 });
  assert.equal(clock.count, 0, "every timer is cleared on release");
});

test("the overlay shows after the delay and the note only after the slow threshold", () => {
  const clock = fakeTimers();
  const tracker = createLoadingTracker(clock.timers);
  const release = tracker.begin();
  clock.advance(SHOW_AFTER_MS);
  assert.deepEqual({ ...tracker.getSnapshot() }, { visible: true, slow: false, count: 1 });
  clock.advance(SLOW_AFTER_MS - SHOW_AFTER_MS - 1);
  assert.equal(tracker.getSnapshot().slow, false);
  clock.advance(1);
  assert.equal(tracker.getSnapshot().slow, true);
  release();
  assert.equal(tracker.getSnapshot().visible, false);
});

test("concurrent holds share one overlay and none dismisses another", () => {
  const clock = fakeTimers();
  const tracker = createLoadingTracker(clock.timers);
  let changes = 0;
  tracker.subscribe(() => changes++);
  const first = tracker.begin();
  const second = tracker.begin();
  clock.advance(SHOW_AFTER_MS);
  assert.equal(tracker.getSnapshot().count, 2);
  first();
  first(); // releasing twice is harmless
  assert.equal(tracker.getSnapshot().visible, true, "the second request still holds it");
  second();
  assert.equal(tracker.getSnapshot().visible, false);
  assert.ok(changes > 0);
});

test("a hold can never outlive its timeout, and the caller is told", () => {
  const clock = fakeTimers();
  const tracker = createLoadingTracker(clock.timers);
  let told = 0;
  tracker.begin({ onTimeout: () => told++ });
  clock.advance(BLOCKING_TIMEOUT_MS);
  assert.equal(tracker.getSnapshot().visible, false);
  assert.equal(told, 1);
  assert.equal(clock.count, 0);
});

test("a navigation hold ends at the route change, an ordinary hold does not", () => {
  const clock = fakeTimers();
  const tracker = createLoadingTracker(clock.timers);
  const ordinary = tracker.begin();
  tracker.beginNavigation();
  clock.advance(SHOW_AFTER_MS);
  tracker.navigated();
  assert.equal(tracker.getSnapshot().count, 1);
  ordinary();
  assert.equal(tracker.getSnapshot().count, 0);
});

test("runBlocking releases on success, on failure, and keeps only when asked", async () => {
  const tracker = createLoadingTracker(fakeTimers().timers);
  assert.equal(await runBlocking(tracker, async () => 7), 7);
  assert.equal(tracker.getSnapshot().count, 0);
  await assert.rejects(runBlocking(tracker, async () => { throw new Error("refused"); }), /refused/);
  assert.equal(tracker.getSnapshot().count, 0, "a failure releases the hold");
  await runBlocking(tracker, async () => ({ ok: false }), { keep: value => value.ok });
  assert.equal(tracker.getSnapshot().count, 0, "a failed sign-in is not kept");
  await runBlocking(tracker, async () => ({ ok: true }), { keep: value => value.ok });
  assert.equal(tracker.getSnapshot().count, 1, "a success waits for its destination");
  tracker.navigated();
  assert.equal(tracker.getSnapshot().count, 0);
});

test("a timed-out request is aborted and reported, unless it may have moved money", async () => {
  const clock = fakeTimers();
  const tracker = createLoadingTracker(clock.timers);
  const hanging = signal =>
    new Promise((resolve, reject) => {
      signal.addEventListener("abort", () => reject(Object.assign(new Error("aborted"), { name: "AbortError" })));
    });
  const aborted = runBlocking(tracker, hanging);
  clock.advance(BLOCKING_TIMEOUT_MS);
  assert.equal(await aborted, TIMED_OUT);
  assert.equal(tracker.getSnapshot().count, 0);

  // A payment submission keeps its request: the overlay goes, the outcome is still awaited.
  let finish;
  let told = false;
  const payment = runBlocking(tracker, () => new Promise(resolve => { finish = resolve; }), {
    abortOnTimeout: false,
    onTimeout: () => { told = true; },
  });
  clock.advance(BLOCKING_TIMEOUT_MS);
  assert.equal(told, true);
  assert.equal(tracker.getSnapshot().visible, false, "never trapped behind the overlay");
  finish({ ok: true });
  assert.deepEqual(await payment, { ok: true });
});
