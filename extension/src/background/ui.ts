import { BridgeError, type CallReply, type NativeBody, type UiRequest, type UiType, parseUiRequest } from "../protocol";
import type { NativeLink } from "./native";

/**
 * True only for this extension's own toolbar popup page (ADR 0011). Content scripts report their page's URL
 * as `sender.url` and pages cannot open extension URLs (no web_accessible_resources), so nothing a page
 * controls passes. The popup page opened in a tab (sender.tab set) is still extension UI and passes.
 */
export function isPopupSender(sender: browser.runtime.MessageSender | undefined, extensionId: string, popupUrl: string): boolean {
  if (sender === undefined || sender.id !== extensionId || typeof sender.url !== "string") return false;
  let url: URL;
  let expected: URL;
  try {
    url = new URL(sender.url);
    expected = new URL(popupUrl);
  } catch {
    return false;
  }
  // Not URL.origin: for non-special schemes such as safari-web-extension: it can be the opaque "null".
  return url.protocol === expected.protocol && url.host === expected.host && url.pathname === expected.pathname;
}

interface Pending {
  origin: string;
  tabId: number | undefined;
}

/**
 * Which tab is waiting on which requestPort, learned from content-script traffic (browser-asserted sender
 * tab and origin). Drives the toolbar badge and tells the popup which chooser belongs to its tab. Holds
 * nothing the app does not also know; a restarted worker relearns it from the page's next re-poll.
 */
export class ChooserTracker {
  private readonly pending = new Map<string, Pending>();

  constructor(private readonly onTabChange: (tabId: number, waiting: boolean) => void) {}

  /** Returns true the first time this worker sees the request. */
  note(tabId: number | undefined, origin: string, request: string): boolean {
    const key = `${origin} ${request}`;
    if (this.pending.has(key)) return false;
    this.pending.set(key, { origin, tabId });
    if (tabId !== undefined) this.onTabChange(tabId, true);
    return true;
  }

  settle(origin: string, request: string): void {
    const key = `${origin} ${request}`;
    const entry = this.pending.get(key);
    if (entry === undefined) return;
    this.pending.delete(key);
    if (entry.tabId !== undefined && !this.waiting(entry.tabId)) this.onTabChange(entry.tabId, false);
  }

  pendingOrigin(tabId: number | undefined): string | null {
    if (tabId === undefined) return null;
    for (const entry of this.pending.values()) if (entry.tabId === tabId) return entry.origin;
    return null;
  }

  private waiting(tabId: number): boolean {
    return this.pendingOrigin(tabId) !== null;
  }
}

export interface UiPortDeps {
  link: Pick<NativeLink, "request">;
  tracker: ChooserTracker;
  /** Called after an insecure-origin exception changed, so cached copies are dropped at once. */
  exceptionsChanged: () => void;
  log?: (message: string) => void;
}

function toWire(cid: number, err: unknown): CallReply {
  if (err instanceof BridgeError) return { cid, type: "error", error: err.toWire() };
  return { cid, type: "error", error: { name: "UnknownError", message: "internal error" } };
}

/**
 * Serves one popup port. The caller has already checked `isPopupSender`. Chooser sessions this popup opened
 * are cancelled when its port disconnects: closing the popup dismisses the chooser, as in Chrome.
 */
export function serveUiPort(port: browser.runtime.Port, deps: UiPortDeps): void {
  const log = deps.log ?? ((m) => console.warn(`[webserial] ${m}`));
  const sessions = new Set<string>();
  let open = true;

  port.onDisconnect.addListener(() => {
    open = false;
    for (const session of sessions) {
      deps.link.request("ui.chooser.cancel", { session }, null).catch((err: unknown) => log(`chooser cancel failed: ${String(err)}`));
    }
    sessions.clear();
  });

  const handle = async (req: UiRequest): Promise<unknown> => {
    if (req.type === "ui.context") return { pendingOrigin: deps.tracker.pendingOrigin(req.body.tabId) };
    const type: Exclude<UiType, "ui.context"> = req.type;
    const result = await deps.link.request(type, req.body as NativeBody<typeof type>, null);
    if (req.type === "ui.chooser.open") sessions.add((result as { session: string }).session);
    if (req.type === "ui.chooser.select" || req.type === "ui.chooser.cancel") sessions.delete(req.body.session);
    if (req.type === "ui.exception.add" || req.type === "ui.exception.remove") deps.exceptionsChanged();
    return result;
  };

  port.onMessage.addListener((message) => {
    let req: UiRequest;
    try {
      req = parseUiRequest(message);
    } catch (err) {
      log(`malformed popup call; dropping port: ${String(err)}`);
      open = false;
      port.disconnect();
      return;
    }
    handle(req).then(
      (body) => open && port.postMessage({ cid: req.cid, type: "result", body } satisfies CallReply),
      (err: unknown) => open && port.postMessage(toWire(req.cid, err)),
    );
  });
}
