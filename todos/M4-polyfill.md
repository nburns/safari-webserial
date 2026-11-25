# M4 — Full polyfill

- [x] `Serial`: requestPort/getPorts, connect/disconnect events
- [x] `SerialPort`: readable/writable streams with correct backpressure (credit-based flow control through the bridge)
- [x] Open options: baudRate, dataBits, stopBits, parity, bufferSize, flowControl; reopen at different baud
- [x] setSignals/getSignals, break; non-fatal parity/framing errors vs fatal disconnect
- [x] DOMException name mapping (NotFoundError, InvalidStateError, NetworkError, BufferOverrunError, …)
- [x] Pluggable transport: production bridge + in-page fake
- [x] WPT shim (`fake-serial.js` equivalent for `automation.js`); WPT `serial/` suite green in Safari (all behavioral and idlharness tests; remaining failures are documented deviations, ADR 0012)
- [x] esptool-js flashes an ESP32 from Safari (DTR/RTS bootloader entry, 921600 baud, verify, boot log; 5/5 runs)
