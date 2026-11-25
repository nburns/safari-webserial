/**
 * The content-script connections of this worker, by tab and frame, so a page's open ports close when the page
 * is gone even if its port never reports a disconnect. Safari does not disconnect the port of a page whose web
 * process crashed (ADR 0013); such a tab reloads (a navigation, so its pages are asked whether they are still
 * there), or closes.
 */
export interface PageEntry {
  readonly tabId: number | undefined;
  readonly frameId: number | undefined;
  /** Closes the ports this page opened; idempotent. */
  release(): void;
  /** Asks the page whether it is still there, and releases it if it does not answer. */
  probe(): void;
}

export class PageRegistry {
  private readonly entries = new Set<PageEntry>();

  /**
   * Registers a new connection. A document connects again only after its previous port disconnected, so any
   * other connection still listed for the same frame belongs to a document that is gone: its ports close.
   */
  add(entry: PageEntry): void {
    if (entry.tabId !== undefined && entry.frameId !== undefined) {
      for (const other of this.entries) {
        if (other.tabId === entry.tabId && other.frameId === entry.frameId) other.release();
      }
    }
    this.entries.add(entry);
  }

  remove(entry: PageEntry): void {
    this.entries.delete(entry);
  }

  /** A navigation started in the tab. A same-document one leaves its page answering, so only pages that are
   * gone (a crashed process being reloaded) release. */
  tabNavigated(tabId: number): void {
    for (const entry of this.entries) if (entry.tabId === tabId) entry.probe();
  }

  tabClosed(tabId: number): void {
    for (const entry of this.entries) {
      if (entry.tabId === tabId) {
        entry.release();
        this.entries.delete(entry);
      }
    }
  }
}
