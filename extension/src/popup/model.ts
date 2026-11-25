import { BridgeError, type ChooserDevice, type GrantEntry, type UiBody, type UiResult, type UiType } from "../protocol";
import { hostOf, insecureOriginFromInput, isInsecure } from "./origin";

export type UiCall = <T extends UiType>(type: T, body: UiBody<T>) => Promise<UiResult<T>>;

export interface ChooserView {
  kind: "chooser";
  /** The requesting origin: the headline. */
  origin: string;
  host: string;
  insecure: boolean;
  devices: ChooserDevice[];
  /** Nothing is preselected; the user must pick a row. */
  selected: string | null;
  remember: boolean;
  /** False until the input guard has run, so a keystroke aimed at the page cannot grant. */
  armed: boolean;
  busy: boolean;
  error: string | null;
}

export interface Site {
  origin: string;
  grants: GrantEntry[];
}

export interface ExceptionDraft {
  input: string;
  /** The origin `input` would allow, or null if it is not a plain-HTTP origin. */
  origin: string | null;
}

export interface ManageView {
  kind: "manage";
  sites: Site[];
  exceptions: string[];
  /** Origins with a requestPort waiting for this popup (other tabs). */
  pending: string[];
  problems: string[];
  /** A port in use whose revocation awaits confirmation. */
  confirmRevoke: string | null;
  draft: ExceptionDraft | null;
  busy: boolean;
  error: string | null;
}

export type View = { kind: "loading" } | { kind: "error"; message: string } | ChooserView | ManageView;

export type Schedule = (fn: () => void, ms: number) => () => void;

export interface ControllerDeps {
  call: UiCall;
  render: (view: View) => void;
  /** Closes the popup. */
  close: () => void;
  schedule?: Schedule;
  /** How often an open chooser refreshes its device list (hotplug) and keeps its session alive. */
  pollMs?: number;
  log?: (message: string) => void;
}

function describe(err: unknown): string {
  return err instanceof Error ? err.message : String(err);
}

const defaultSchedule: Schedule = (fn, ms) => {
  const t = setTimeout(fn, ms);
  return () => clearTimeout(t);
};

/**
 * The popup's logic, UI-free (ADR 0011). The DOM shell renders `View`s and forwards user actions here. Every
 * decision that matters for security is also enforced by the app; this mirrors it so the UI behaves the way
 * the app will answer.
 */
export class PopupController {
  private view: View = { kind: "loading" };
  private session: string | null = null;
  private tabId: number | undefined;
  private timers: (() => void)[] = [];
  private readonly schedule: Schedule;
  private readonly log: (message: string) => void;

  constructor(private readonly deps: ControllerDeps) {
    this.schedule = deps.schedule ?? defaultSchedule;
    this.log = deps.log ?? ((m) => console.warn(`[webserial] ${m}`));
  }

  get current(): View {
    return this.view;
  }

  /** Shows the chooser for the popup's tab if it is waiting on one, else the management view. */
  async start(tabId?: number): Promise<void> {
    this.tabId = tabId;
    this.stopTimers();
    this.session = null;
    this.set({ kind: "loading" });
    try {
      const { pendingOrigin } = await this.deps.call("ui.context", tabId === undefined ? {} : { tabId });
      const state = await this.deps.call("ui.state", {});
      const only = state.pending.length === 1 ? (state.pending[0] as string) : null;
      const target = pendingOrigin !== null && state.pending.includes(pendingOrigin) ? pendingOrigin : only;
      if (target !== null) {
        await this.openChooser(target);
        return;
      }
      this.showManage(state, null);
    } catch (err) {
      this.set({ kind: "error", message: describe(err) });
    }
  }

  // Chooser

  /** Opens the chooser of another waiting origin, from the management view's list. */
  async showChooser(origin: string): Promise<void> {
    try {
      await this.openChooser(origin);
    } catch (err) {
      await this.refresh();
      if (this.view.kind === "manage") this.set({ ...this.view, error: describe(err) });
    }
  }

  private async openChooser(origin: string): Promise<void> {
    this.stopTimers();
    const opened = await this.deps.call("ui.chooser.open", { origin });
    this.session = opened.session;
    this.set({
      kind: "chooser",
      origin: opened.origin,
      host: hostOf(opened.origin),
      insecure: isInsecure(opened.origin),
      devices: opened.devices,
      selected: null,
      remember: false,
      armed: opened.guardMs === 0,
      busy: false,
      error: null,
    });
    if (opened.guardMs > 0) this.later(() => this.patchChooser(opened.session, { armed: true }), opened.guardMs);
    const pollMs = Math.min(this.deps.pollMs ?? 2000, Math.floor(opened.ttlMs / 3));
    this.later(() => void this.poll(opened.session, pollMs), pollMs);
  }

  choose(device: string): void {
    const v = this.view;
    if (v.kind !== "chooser" || v.busy || !v.devices.some((d) => d.device === device)) return;
    this.set({ ...v, selected: device, error: null });
  }

  setRemember(remember: boolean): void {
    if (this.view.kind === "chooser") this.set({ ...this.view, remember });
  }

  canConnect(): boolean {
    const v = this.view;
    return v.kind === "chooser" && v.armed && !v.busy && v.selected !== null;
  }

  async connect(): Promise<void> {
    const v = this.view;
    const session = this.session;
    if (v.kind !== "chooser" || session === null || !this.canConnect() || v.selected === null) return;
    this.set({ ...v, busy: true, error: null });
    try {
      await this.deps.call("ui.chooser.select", { session, device: v.selected, remember: v.remember });
    } catch (err) {
      this.patchChooser(session, { busy: false, error: describe(err) });
      return;
    }
    this.finish();
  }

  /** Dismisses the chooser: the page's requestPort fails with NotFoundError. */
  async cancel(): Promise<void> {
    const session = this.session;
    if (this.view.kind !== "chooser" || session === null) return;
    try {
      await this.deps.call("ui.chooser.cancel", { session });
    } catch (err) {
      // The background also cancels when the popup's port closes, and the app when the session expires.
      this.log(`cancel failed: ${describe(err)}`);
    }
    this.finish();
  }

  private finish(): void {
    this.stopTimers();
    this.session = null;
    this.deps.close();
  }

  private async poll(session: string, pollMs: number): Promise<void> {
    if (this.session !== session) return;
    try {
      const { devices } = await this.deps.call("ui.chooser.poll", { session });
      const v = this.view;
      if (this.session !== session || v.kind !== "chooser") return;
      const selected = v.selected !== null && devices.some((d) => d.device === v.selected) ? v.selected : null;
      this.set({ ...v, devices, selected });
    } catch (err) {
      if (this.session !== session) return;
      if (err instanceof BridgeError && err.errorName === "InvalidStateError") {
        // The request ended (granted elsewhere, page gone, exception removed) or the view expired.
        await this.start(this.tabId);
        return;
      }
      this.patchChooser(session, { error: describe(err) });
    }
    this.later(() => void this.poll(session, pollMs), pollMs);
  }

  private patchChooser(session: string, patch: Partial<ChooserView>): void {
    if (this.session === session && this.view.kind === "chooser") this.set({ ...this.view, ...patch });
  }

  // Management

  async refresh(): Promise<void> {
    const draft = this.view.kind === "manage" ? this.view.draft : null;
    try {
      this.showManage(await this.deps.call("ui.state", {}), draft);
    } catch (err) {
      this.set({ kind: "error", message: describe(err) });
    }
  }

  /** Revokes one grant; one in use needs a second, confirming call. */
  async revoke(port: string): Promise<void> {
    const v = this.view;
    if (v.kind !== "manage" || v.busy) return;
    const grant = v.sites.flatMap((s) => s.grants).find((g) => g.port === port);
    if (grant === undefined) return;
    if (grant.inUse && v.confirmRevoke !== port) {
      this.set({ ...v, confirmRevoke: port, error: null });
      return;
    }
    await this.manageAction(() => this.deps.call("ui.revoke", { port }));
  }

  cancelRevoke(): void {
    if (this.view.kind === "manage") this.set({ ...this.view, confirmRevoke: null });
  }

  editException(input: string): void {
    if (this.view.kind !== "manage") return;
    this.set({ ...this.view, draft: { input, origin: insecureOriginFromInput(input) }, error: null });
  }

  cancelException(): void {
    if (this.view.kind === "manage") this.set({ ...this.view, draft: null });
  }

  async addException(): Promise<void> {
    const v = this.view;
    const origin = v.kind === "manage" ? v.draft?.origin : null;
    if (v.kind !== "manage" || v.busy || origin === null || origin === undefined) return;
    if (await this.manageAction(() => this.deps.call("ui.exception.add", { origin }))) {
      if (this.view.kind === "manage") this.set({ ...this.view, draft: null });
    }
  }

  async removeException(origin: string): Promise<void> {
    await this.manageAction(() => this.deps.call("ui.exception.remove", { origin }));
  }

  private async manageAction(action: () => Promise<unknown>): Promise<boolean> {
    if (this.view.kind !== "manage") return false;
    this.set({ ...this.view, busy: true, error: null, confirmRevoke: null });
    try {
      await action();
    } catch (err) {
      if (this.view.kind === "manage") this.set({ ...this.view, busy: false, error: describe(err) });
      return false;
    }
    await this.refresh();
    return true;
  }

  private showManage(state: UiResult<"ui.state">, draft: ExceptionDraft | null): void {
    const sites = new Map<string, GrantEntry[]>();
    for (const grant of state.grants) sites.set(grant.origin, [...(sites.get(grant.origin) ?? []), grant]);
    this.set({
      kind: "manage",
      sites: [...sites.entries()].sort(([a], [b]) => a.localeCompare(b)).map(([origin, grants]) => ({ origin, grants })),
      exceptions: [...state.insecureOrigins].sort(),
      pending: state.pending,
      problems: state.problems,
      confirmRevoke: null,
      draft,
      busy: false,
      error: null,
    });
  }

  // Plumbing

  private later(fn: () => void, ms: number): void {
    const stop = this.schedule(() => {
      this.timers = this.timers.filter((t) => t !== stop);
      fn();
    }, ms);
    this.timers.push(stop);
  }

  private stopTimers(): void {
    for (const stop of this.timers) stop();
    this.timers = [];
  }

  private set(view: View): void {
    this.view = view;
    this.deps.render(view);
  }
}
