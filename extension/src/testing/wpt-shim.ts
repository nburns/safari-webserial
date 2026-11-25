// Test-only page script for the localhost WPT harness (test-harness/): exposes navigator.serial backed by the
// in-page fake instead of the extension bridge, and the fake's control API for the Chromium tests'
// automation.js. Installs under the same conditions as the shipped polyfill (no opaque origins, secure contexts),
// so what the tests see is what pages see. Never bundled into the extension.

import { install } from "../polyfill/serial";
import { FakeSerialService } from "./fake-serial";

const service = new FakeSerialService();
if (self.origin !== "null" && window.isSecureContext) install({ transport: service });
Object.defineProperty(globalThis, "__fakeSerialService", { value: service, configurable: true });
