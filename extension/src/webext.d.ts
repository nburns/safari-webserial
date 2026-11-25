// Minimal typings for the WebExtension APIs this extension uses (no runtime dependency on a polyfill).

declare namespace browser.runtime {
  interface Event<F extends (...args: never[]) => void> {
    addListener(listener: F): void;
    removeListener(listener: F): void;
  }

  interface MessageSender {
    id?: string;
    url?: string;
    origin?: string;
    frameId?: number;
    tab?: { id?: number; url?: string };
  }

  interface Port {
    readonly name: string;
    readonly sender?: MessageSender;
    readonly error?: { message: string } | null;
    postMessage(message: unknown): void;
    disconnect(): void;
    readonly onMessage: Event<(message: unknown, port: Port) => void>;
    readonly onDisconnect: Event<(port: Port) => void>;
  }

  const id: string;
  const lastError: { message?: string } | undefined | null;
  const onConnect: Event<(port: Port) => void>;
  function connect(connectInfo?: { name?: string }): Port;
  function connectNative(application: string): Port;
}
