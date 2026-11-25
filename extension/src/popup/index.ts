import { UiClient } from "./client";
import { PopupController } from "./model";
import { bindKeys, render } from "./view";

// Toolbar popup entry point (ADR 0011): wires the controller to the background port and the DOM.
const root = document.getElementById("root") as HTMLElement;
const client = new UiClient();
const controller: PopupController = new PopupController({
  call: (type, body) => client.call(type, body),
  render: (view) => render(root, view, controller),
  close: () => window.close(),
});
bindKeys(controller);

async function activeTabId(): Promise<number | undefined> {
  try {
    const [tab] = await browser.tabs.query({ active: true, currentWindow: true });
    return tab?.id;
  } catch (err) {
    // Without a tab the popup still lists every waiting request; it just cannot pick this tab's first.
    console.warn("[webserial] cannot read the active tab", err);
    return undefined;
  }
}

void activeTabId().then((tabId) => controller.start(tabId));
