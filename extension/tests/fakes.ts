type Listener<A extends unknown[]> = (...args: A) => void;

class FakeEvent<A extends unknown[]> {
  private listeners: Listener<A>[] = [];
  addListener(l: Listener<A>): void {
    this.listeners.push(l);
  }
  removeListener(l: Listener<A>): void {
    this.listeners = this.listeners.filter((x) => x !== l);
  }
  emit(...args: A): void {
    for (const l of [...this.listeners]) l(...args);
  }
}

export class FakePort {
  readonly name = "native";
  readonly sent: Record<string, unknown>[] = [];
  readonly onMessage = new FakeEvent<[unknown, FakePort]>();
  readonly onDisconnect = new FakeEvent<[FakePort]>();
  error: { message: string } | null = null;
  disconnected = false;

  postMessage(message: unknown): void {
    if (this.disconnected) throw new Error("port disconnected");
    this.sent.push(message as Record<string, unknown>);
  }
  disconnect(): void {
    this.disconnected = true;
  }
  reply(message: unknown): void {
    this.onMessage.emit(message, this);
  }
  drop(reason: string): void {
    this.disconnected = true;
    this.error = { message: reason };
    this.onDisconnect.emit(this);
  }
  last(): Record<string, unknown> {
    const m = this.sent[this.sent.length - 1];
    if (m === undefined) throw new Error("nothing sent");
    return m;
  }
}

export function installBrowserGlobal(): void {
  (globalThis as unknown as { browser: unknown }).browser = { runtime: { lastError: null, id: "ext" } };
}
