// Minimal typings for the WebExtension APIs this extension uses (no runtime dependency on a polyfill).

// Text files bundled as strings by esbuild's "text" loader.
declare module "*.txt" {
  const text: string;
  export default text;
}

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

declare namespace browser.runtime {
  function getURL(path: string): string;
}

declare namespace browser.action {
  /** Safari opens the popup without a user gesture (ADR 0011); other browsers may reject. */
  function openPopup(): Promise<void>;
  function setBadgeText(details: { text: string; tabId?: number }): Promise<void>;
}

declare namespace browser.tabs {
  interface Tab {
    id?: number;
  }
  function query(queryInfo: { active?: boolean; currentWindow?: boolean }): Promise<Tab[]>;
  const onRemoved: browser.runtime.Event<(tabId: number) => void>;
  const onUpdated: browser.runtime.Event<(tabId: number, change: { status?: string }) => void>;
}
