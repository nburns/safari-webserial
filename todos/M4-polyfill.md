# M4 — Full polyfill

- [ ] `Serial`: requestPort/getPorts, connect/disconnect events
- [ ] `SerialPort`: readable/writable streams with correct backpressure (credit-based flow control through the bridge)
- [ ] Open options: baudRate, dataBits, stopBits, parity, bufferSize, flowControl; reopen at different baud
- [ ] setSignals/getSignals, break; non-fatal parity/framing errors vs fatal disconnect
- [ ] DOMException name mapping (NotFoundError, InvalidStateError, NetworkError, BufferOverrunError, …)
- [ ] Pluggable transport: production bridge + in-page fake
- [ ] WPT shim (`fake-serial.js` equivalent for `automation.js`); WPT `serial/` suite green in Safari
- [ ] esptool-js flashes an ESP32 from Safari (DTR/RTS bootloader entry, 921600 baud)
