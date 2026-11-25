import { isPotentiallyTrustworthy } from "./origin";

/** How long the background trusts its copy of the app's exception list before asking again. */
export const EXCEPTIONS_TTL_MS = 10_000;

/**
 * Plain-HTTP origins the user allowed in the popup (ADR 0002, ADR 0011), cached briefly so that content scripts on
 * insecure pages can ask without a native round trip each time. The app re-checks every request itself, so
 * a stale "allowed" only delays a removal's SecurityError by one request, never grants access. The app
 * never learns which insecure origins the user visits: the list comes to the background, not the origin
 * to the app.
 */
export class InsecureExceptions {
  private origins: ReadonlySet<string> | null = null;
  private fetchedAt = -Infinity;
  private refreshing: Promise<ReadonlySet<string>> | null = null;

  constructor(
    private readonly fetchList: () => Promise<{ insecureOrigins: string[] }>,
    private readonly now: () => number = () => performance.now(),
  ) {}

  /** Rejects (does not answer false) if the list cannot be fetched. */
  async allows(origin: string): Promise<boolean> {
    if (isPotentiallyTrustworthy(origin)) return true;
    const fresh = this.origins !== null && this.now() - this.fetchedAt < EXCEPTIONS_TTL_MS;
    const origins = fresh ? (this.origins as ReadonlySet<string>) : await this.refresh();
    return origins.has(origin);
  }

  /** Drops the cached list (the popup just changed it). */
  invalidate(): void {
    this.origins = null;
  }

  private refresh(): Promise<ReadonlySet<string>> {
    this.refreshing ??= this.fetchList()
      .then((config) => {
        this.origins = new Set(config.insecureOrigins);
        this.fetchedAt = this.now();
        return this.origins;
      })
      .finally(() => {
        this.refreshing = null;
      });
    return this.refreshing;
  }
}
