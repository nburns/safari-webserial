// Event dispatch with a parent: a SerialPort's events capture through and bubble to navigator.serial (spec
// "get the parent"). Native EventTarget gives script no way to declare a parent, so Serial and SerialPort keep
// their listeners here and run DOM's dispatch algorithm (https://dom.spec.whatwg.org/#concept-event-dispatch)
// over the path [port, serial]. Events dispatched this way are not isTrusted, which script cannot change.

type Callback = ((event: Event) => unknown) | { handleEvent: (event: Event) => unknown };

interface Listener {
  type: string;
  callback: Callback;
  capture: boolean;
  once: boolean;
  passive: boolean;
  removed: boolean;
}

const NONE = 0;
const CAPTURING_PHASE = 1;
const AT_TARGET = 2;
const BUBBLING_PHASE = 3;

function flatten(options: unknown): { capture: boolean; once: boolean; passive: boolean; signal: AbortSignal | null } {
  if (typeof options !== "object" || options === null) {
    return { capture: Boolean(options), once: false, passive: false, signal: null };
  }
  const o = options as { capture?: unknown; once?: unknown; passive?: unknown; signal?: unknown };
  const signal = o.signal;
  if (signal !== undefined && !(signal instanceof AbortSignal)) {
    throw new TypeError("Failed to read the 'signal' property: not an AbortSignal.");
  }
  return { capture: Boolean(o.capture), once: Boolean(o.once), passive: Boolean(o.passive), signal: signal ?? null };
}

function reportException(err: unknown): void {
  const report = (globalThis as { reportError?: (e: unknown) => void }).reportError;
  if (typeof report === "function") {
    report(err);
  } else {
    setTimeout(() => {
      throw err;
    });
  }
}

/** One target's listeners. */
export class Listeners {
  private list: Listener[] = [];

  add(type: unknown, callback: unknown, options: unknown): void {
    const flags = flatten(options);
    if (callback === null || callback === undefined) return;
    if (typeof callback !== "function" && typeof callback !== "object") {
      throw new TypeError("The callback provided as parameter 2 is not an object.");
    }
    const t = `${type as string}`;
    if (flags.signal?.aborted) return;
    if (this.list.some((l) => l.type === t && l.callback === callback && l.capture === flags.capture)) return;
    const listener: Listener = {
      type: t,
      callback: callback as Callback,
      capture: flags.capture,
      once: flags.once,
      passive: flags.passive,
      removed: false,
    };
    this.list.push(listener);
    flags.signal?.addEventListener("abort", () => this.drop(listener), { once: true });
  }

  remove(type: unknown, callback: unknown, options: unknown): void {
    const capture = typeof options === "object" && options !== null ? Boolean((options as { capture?: unknown }).capture) : Boolean(options);
    const t = `${type as string}`;
    const found = this.list.find((l) => l.type === t && l.callback === callback && l.capture === capture);
    if (found !== undefined) this.drop(found);
  }

  has(type: string): boolean {
    return this.list.some((l) => l.type === type);
  }

  private drop(listener: Listener): void {
    listener.removed = true;
    this.list = this.list.filter((l) => l !== listener);
  }

  /** "inner invoke": runs matching listeners; returns false if stopImmediatePropagation ended the run. */
  invoke(event: Event, phase: "capturing" | "bubbling", state: DispatchState, currentTarget: object): boolean {
    for (const listener of [...this.list]) {
      if (listener.removed || listener.type !== event.type) continue;
      if (phase === "capturing" && !listener.capture) continue;
      if (phase === "bubbling" && listener.capture) continue;
      if (listener.once) this.drop(listener);
      state.passive = listener.passive;
      try {
        const cb = listener.callback;
        if (typeof cb === "function") {
          cb.call(currentTarget, event);
        } else {
          const handleEvent = cb.handleEvent;
          if (typeof handleEvent !== "function") throw new TypeError("'handleEvent' is not a function.");
          handleEvent.call(cb, event);
        }
      } catch (err) {
        reportException(err);
      }
      state.passive = false;
      if (state.stopImmediate) return false;
    }
    return true;
  }
}

interface DispatchState {
  passive: boolean;
  stopImmediate: boolean;
}

export interface PathEntry {
  target: object;
  listeners: Listeners;
}

const dispatching = new WeakSet<Event>();

function define(event: Event, name: string, value: unknown): void {
  Object.defineProperty(event, name, { value, configurable: true, enumerable: false, writable: false });
}

/**
 * Dispatches `event` along `path`, target first, then each parent. Returns !defaultPrevented, like
 * EventTarget.dispatchEvent.
 */
export function dispatch(event: unknown, path: readonly PathEntry[]): boolean {
  if (!(event instanceof Event)) {
    throw new TypeError("Failed to execute 'dispatchEvent': parameter 1 is not of type 'Event'.");
  }
  if (dispatching.has(event)) {
    throw new DOMException("The event is already being dispatched.", "InvalidStateError");
  }
  const target = path[0];
  if (target === undefined) return true;
  dispatching.add(event);
  const state: DispatchState = { passive: false, stopImmediate: false };
  const nativeStopImmediate = event.stopImmediatePropagation;
  const nativePreventDefault = event.preventDefault;
  define(event, "stopImmediatePropagation", function stopImmediatePropagation(this: Event) {
    state.stopImmediate = true;
    nativeStopImmediate.call(this);
  });
  define(event, "preventDefault", function preventDefault(this: Event) {
    if (!state.passive) nativePreventDefault.call(this);
  });
  const composed = path.map((p) => p.target);
  define(event, "composedPath", function composedPath() {
    return [...composed];
  });
  define(event, "target", target.target);
  define(event, "srcElement", target.target);
  try {
    const run = (entry: PathEntry, phase: number, invokePhase: "capturing" | "bubbling"): boolean => {
      define(event, "currentTarget", entry.target);
      define(event, "eventPhase", phase);
      return entry.listeners.invoke(event, invokePhase, state, entry.target) && !event.cancelBubble;
    };
    let go = true;
    // Capture: root first down to the target; at the target capturing listeners run before the others.
    for (let i = path.length - 1; i >= 0 && go; i--) {
      const entry = path[i] as PathEntry;
      go = run(entry, i === 0 ? AT_TARGET : CAPTURING_PHASE, "capturing");
    }
    for (let i = 0; i < path.length && go; i++) {
      if (i > 0 && !event.bubbles) break;
      const entry = path[i] as PathEntry;
      go = run(entry, i === 0 ? AT_TARGET : BUBBLING_PHASE, "bubbling");
    }
  } finally {
    define(event, "currentTarget", null);
    define(event, "eventPhase", NONE);
    define(event, "composedPath", function composedPath() {
      return [];
    });
    dispatching.delete(event);
  }
  return !event.defaultPrevented;
}

/**
 * An `on<type>` event handler IDL attribute (HTML "event handlers"): the first non-null value registers one
 * listener whose position is kept while the value changes; null removes it. A handler returning false cancels.
 */
export class EventHandlerSlot {
  private value: unknown = null;
  private readonly listener = (event: Event): void => {
    const handler = this.value;
    if (typeof handler !== "function") {
      if (handler !== null) reportException(new TypeError("Event handler is not a function."));
      return;
    }
    const result: unknown = (handler as (this: unknown, e: Event) => unknown).call(event.currentTarget, event);
    if (result === false) event.preventDefault();
  };

  constructor(
    private readonly type: string,
    private readonly listeners: Listeners,
  ) {}

  get(): unknown {
    return this.value;
  }

  set(value: unknown): void {
    // [LegacyTreatNonObjectAsNull]: anything that is not an object becomes null.
    const next = typeof value === "object" || typeof value === "function" ? value : null;
    if (next === null) {
      if (this.value !== null) this.listeners.remove(this.type, this.listener, false);
    } else if (this.value === null) {
      this.listeners.add(this.type, this.listener, false);
    }
    this.value = next;
  }
}
