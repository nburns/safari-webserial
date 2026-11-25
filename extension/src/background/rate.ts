/**
 * Token bucket shared fairly between sites. Safari recycles the appex connection when native requests arrive
 * faster than it tears their extension contexts down (ADR 0006, ADR 0013); pacing every native send keeps
 * steady-state traffic under that cap.
 *
 * Tokens go out in start-time fair queuing order: each waiter is tagged one past the later of the last tag
 * served and its key's previous tag, and the smallest tag goes first (ties by arrival). Every key with
 * waiters (a site, or "" for the extension's own requests) gets an equal share however long its queue is,
 * a key that was idle waits behind at most one waiter per other busy key, and a key cannot jump the queue by
 * sending one request at a time.
 */
export class TokenBucket {
  private tokens: number;
  private last: number;
  private waiters: { key: string; tag: number; seq: number; resolve: () => void }[] = [];
  /** Tag of the last waiter granted. */
  private virtualNow = 0;
  /** Last tag given to each key that may still matter (above virtualNow). */
  private readonly lastTag = new Map<string, number>();
  private seq = 0;
  private timer: ReturnType<typeof setTimeout> | null = null;

  constructor(
    private readonly capacity: number,
    private readonly perSecond: number,
    private readonly now: () => number = () => performance.now(),
  ) {
    this.tokens = capacity;
    this.last = now();
  }

  take(key = ""): Promise<void> {
    return new Promise((resolve) => {
      const tag = Math.max(this.virtualNow, this.lastTag.get(key) ?? 0) + 1;
      this.lastTag.set(key, tag);
      this.waiters.push({ key, tag, seq: this.seq++, resolve });
      this.drain();
    });
  }

  /** Waiters, all keys together (tests and diagnostics). */
  get waiting(): number {
    return this.waiters.length;
  }

  private refill(): void {
    const t = this.now();
    this.tokens = Math.min(this.capacity, this.tokens + ((t - this.last) * this.perSecond) / 1000);
    this.last = t;
  }

  private drain(): void {
    this.refill();
    while (this.waiters.length > 0 && this.tokens >= 1) {
      let next = 0;
      for (let i = 1; i < this.waiters.length; i++) {
        const w = this.waiters[i] as (typeof this.waiters)[number];
        const best = this.waiters[next] as (typeof this.waiters)[number];
        if (w.tag < best.tag || (w.tag === best.tag && w.seq < best.seq)) next = i;
      }
      const [granted] = this.waiters.splice(next, 1) as [(typeof this.waiters)[number]];
      this.tokens -= 1;
      this.virtualNow = Math.max(this.virtualNow, granted.tag);
      for (const [key, tag] of this.lastTag) if (tag <= this.virtualNow) this.lastTag.delete(key);
      granted.resolve();
    }
    if (this.waiters.length > 0 && this.timer === null) {
      const waitMs = Math.ceil(((1 - this.tokens) * 1000) / this.perSecond);
      this.timer = setTimeout(() => {
        this.timer = null;
        this.drain();
      }, waitMs);
    }
  }
}
