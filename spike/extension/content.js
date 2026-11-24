// M0 SPIKE: unauthenticated page<->background relay for measurement only (M1 adds the nonce channel).
const api = globalThis.browser;
let port = null;

function bg() {
  if (port) return port;
  port = api.runtime.connect();
  port.onMessage.addListener((res) => window.postMessage({ src: "ws-spike-ext", res }, window.location.origin));
  port.onDisconnect.addListener(() => {
    port = null;
  });
  return port;
}

document.documentElement.dataset.wsSpikeContent = String(Date.now());

window.addEventListener("message", (e) => {
  if (e.source !== window || !e.data || e.data.src !== "ws-spike-page") return;
  bg().postMessage(e.data.req);
});
