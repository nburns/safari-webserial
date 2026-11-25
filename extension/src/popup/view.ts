import type { GrantEntry } from "../protocol";
import type { ChooserView, ManageView, PopupController, View } from "./model";
import { originLabel } from "./origin";

// Thin DOM shell over PopupController. Text from the app (device names, origins, errors) is only ever set as
// textContent, never parsed as HTML.

type Child = Node | string | null | false;

function h<K extends keyof HTMLElementTagNameMap>(
  tag: K,
  props: Partial<Record<string, string | boolean | ((e: Event) => void)>> = {},
  ...children: Child[]
): HTMLElementTagNameMap[K] {
  const el = document.createElement(tag);
  for (const [key, value] of Object.entries(props)) {
    if (value === undefined || value === false) continue;
    if (typeof value === "function") el.addEventListener(key.replace(/^on/, ""), value);
    else if (value === true) el.setAttribute(key, "");
    else el.setAttribute(key, value);
  }
  for (const child of children) {
    if (child === null || child === false) continue;
    el.append(typeof child === "string" ? document.createTextNode(child) : child);
  }
  return el;
}

function usbIds(grant: GrantEntry): string | null {
  if (grant.usbVendorId === undefined || grant.usbProductId === undefined) return null;
  const hex = (n: number) => n.toString(16).toUpperCase().padStart(4, "0");
  return `USB ${hex(grant.usbVendorId)}:${hex(grant.usbProductId)}`;
}

/**
 * One-line origin: the scheme stays, the host truncates from its start (CSS), the full origin is the tooltip.
 * The host span is right-to-left so it overflows at its start; the LRMs keep "[::1]:8443" in LTR order.
 */
function originText(origin: string, tag: "span" | "h3" | "p" = "span"): HTMLElement {
  const { scheme, host } = originLabel(origin);
  return h(tag, { class: "origin", title: origin }, h("span", { class: "scheme" }, scheme), h("span", { class: "host" }, `\u200E${host}\u200E`));
}

/** A single-line row label: primary text, then subdued secondary text that truncates first. */
function rowLabel(name: string, detail: string): HTMLElement {
  return h("span", { class: "label", title: detail === "" ? name : `${name}\n${detail}` }, h("span", { class: "name" }, name), detail !== "" && h("span", { class: "detail" }, detail));
}

/** Arrow keys move the selection like an NSTableView; double-click picks and connects. */
function deviceList(v: ChooserView, c: PopupController): HTMLElement {
  const ids = v.devices.map((d) => d.device);
  const move = (e: KeyboardEvent) => {
    const at = v.selected === null ? -1 : ids.indexOf(v.selected);
    const next =
      e.key === "ArrowDown" ? Math.min(at + 1, ids.length - 1)
      : e.key === "ArrowUp" ? Math.max(at - 1, 0)
      : e.key === "Home" ? 0
      : e.key === "End" ? ids.length - 1
      : null;
    if (next === null) return;
    e.preventDefault();
    const id = ids[next];
    if (id !== undefined) c.choose(id);
  };
  const list = h(
    "div",
    {
      class: "devices",
      role: "listbox",
      tabindex: "0",
      "aria-label": "Serial ports",
      "data-focus": "devices",
      onkeydown: (e) => move(e as KeyboardEvent),
    },
    ...v.devices.map((d) =>
      h(
        "div",
        {
          class: "device",
          role: "option",
          id: `device-${d.device}`,
          "aria-selected": v.selected === d.device ? "true" : "false",
          onclick: () => c.choose(d.device),
          ondblclick: () => (c.choose(d.device), void c.connect()),
        },
        rowLabel(d.name, d.detail),
      ),
    ),
  );
  if (v.selected !== null) {
    list.setAttribute("aria-activedescendant", `device-${v.selected}`);
    queueMicrotask(() => document.getElementById(`device-${v.selected ?? ""}`)?.scrollIntoView({ block: "nearest" }));
  }
  return list;
}

function chooser(v: ChooserView, c: PopupController): HTMLElement {
  return h(
    "section",
    { class: "chooser", "aria-labelledby": "chooser-title" },
    h(
      "header",
      {},
      h("h1", { id: "chooser-title" }, `“${v.host}” wants to connect to a serial port`),
      originText(v.origin, "p"),
    ),
    v.insecure &&
      h(
        "div",
        { class: "banner", role: "note" },
        h("span", { class: "banner-icon", "aria-hidden": "true" }, "\u26A0\uFE0E"),
        h("p", {}, `${v.host} isn’t secure. Anyone who can tamper with its network traffic could use the device you choose.`),
      ),
    v.devices.length === 0 ? h("p", { class: "empty" }, "No compatible devices. Connect a serial device to continue.") : deviceList(v, c),
    h(
      "label",
      { class: "remember", "data-focus": "remember" },
      h("input", { type: "checkbox", checked: v.remember, disabled: v.busy, onchange: (e) => c.setRemember((e.target as HTMLInputElement).checked) }),
      `Remember this device for ${v.host}`,
    ),
    v.error !== null && h("p", { class: "error", role: "alert" }, v.error),
    h(
      "footer",
      {},
      h("button", { type: "button", "data-focus": "cancel", disabled: v.busy, onclick: () => void c.cancel() }, "Cancel"),
      h("button", { type: "button", class: "primary", "data-focus": "connect", disabled: !c.canConnect(), onclick: () => void c.connect() }, "Connect"),
    ),
  );
}

function manage(v: ManageView, c: PopupController): HTMLElement {
  const grantRow = (grant: GrantEntry) => {
    const confirming = v.confirmRevoke === grant.port;
    return h(
      "li",
      { class: "row" },
      rowLabel(
        grant.name,
        [usbIds(grant), grant.remembered ? "Remembered" : "Until Safari quits", grant.inUse ? "In use" : null].filter((x) => x !== null).join(" · "),
      ),
      confirming
        ? h(
            "div",
            { class: "confirm", role: "alert" },
            h("span", {}, "The connection closes immediately."),
            h("button", { type: "button", "data-focus": `keep-${grant.port}`, onclick: () => c.cancelRevoke() }, "Keep"),
            h("button", { type: "button", class: "destructive", "data-focus": `revoke-${grant.port}`, disabled: v.busy, onclick: () => void c.revoke(grant.port) }, "Revoke"),
          )
        : h("button", { type: "button", "data-focus": `revoke-${grant.port}`, disabled: v.busy, onclick: () => void c.revoke(grant.port) }, "Revoke"),
    );
  };

  // With nothing waiting, Site Access is the popup's only group and needs no heading.
  const titled = v.pending.length > 0;
  return h(
    "section",
    { class: "manage" },
    ...v.problems.map((p) => h("p", { class: "warning", role: "alert" }, p)),
    v.error !== null && h("p", { class: "error", role: "alert" }, v.error),
    v.pending.length > 0 &&
      h(
        "div",
        { class: "group" },
        h("h2", {}, "Waiting for a Device"),
        h(
          "ul",
          {},
          ...v.pending.map((origin) =>
            h("li", { class: "row" }, originText(origin), h("button", { type: "button", "data-focus": `choose-${origin}`, onclick: () => void c.showChooser(origin) }, "Choose…")),
          ),
        ),
      ),
    h(
      "div",
      { class: "group", role: "group", "aria-label": "Site Access" },
      titled && h("h2", {}, "Site Access"),
      v.sites.length === 0
        ? h("p", { class: "empty" }, "No site has access to a serial device.")
        : h("div", {}, ...v.sites.map((site) => h("div", { class: "site" }, originText(site.origin, "h3"), h("ul", {}, ...site.grants.map(grantRow))))),
    ),
  );
}

/** Replaces the popup's content, keeping keyboard focus on the same control across re-renders. */
export function render(root: HTMLElement, view: View, c: PopupController): void {
  const focused = (document.activeElement as HTMLElement | null)?.closest("[data-focus]")?.getAttribute("data-focus") ?? null;
  const content =
    view.kind === "loading"
      ? h("p", { class: "empty" }, "Loading…")
      : view.kind === "error"
        ? h("section", {}, h("h1", {}, "WebSerial is unavailable"), h("p", { class: "error", role: "alert" }, view.message))
        : view.kind === "chooser"
          ? chooser(view, c)
          : manage(view, c);
  root.replaceChildren(content);
  // A fresh chooser puts the keyboard in the device list, so arrow keys work at once.
  const want = focused ?? (view.kind === "chooser" ? "devices" : null);
  if (want !== null) {
    const target = root.querySelector<HTMLElement>(`[data-focus="${CSS.escape(want)}"]`);
    const control = target?.querySelector<HTMLElement>("input") ?? target;
    control?.focus();
  }
}

/** Escape dismisses the chooser; Return connects when a device is chosen. */
export function bindKeys(c: PopupController): void {
  document.addEventListener("keydown", (e) => {
    if (c.current.kind !== "chooser") return;
    if (e.key === "Escape") {
      e.preventDefault();
      void c.cancel();
    } else if (e.key === "Enter" && c.canConnect()) {
      e.preventDefault();
      void c.connect();
    }
  });
}
