# Bridge protocol

Defined in `extension/src/protocol` (TypeScript) and mirrored by the native side. Version: 1 (pre-alpha, unstable).

To be specified in M1 alongside the echo round-trip. Requirements already settled:

- Versioned envelope (`v`, `id`, `type`); strict schema validation on both ends; unknown fields and types are errors, not ignored.
- Payload data is base64 across the native-messaging hop, binary across XPC.
- Credit-based flow control for read data (backpressure maps to the polyfill's stream highWaterMark).
- Typed errors mapping 1:1 to Web Serial DOMException names.
- Control-channel coverage checklist: everything RFC 2217 can express (baud, data bits, parity, stop bits, flow control, DTR/RTS, break, modem line state) plus grant lifecycle.
