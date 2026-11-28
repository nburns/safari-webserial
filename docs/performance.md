# Performance (M6 release pass)

End-to-end measurements of the v1.0.0 bridge, compared with M0 (ADR 0006) and M5 (ADR 0013). No design decision changed, so there is no new ADR. One implementation fix landed (below), and the read-coalescing knobs stay as they are.

Setup:
- 2026-11-25, macOS 27.0.1, Safari 27.0.1.
- Notarized Release build with `WEBSERIAL_DEV=1` (the measurements use the dev hooks).
- The page was a focused localhost tab: `test-harness/perf.html` (bridge and REPL numbers) and `test-harness/esptool.html` (flashing).
- The board was a CP2102 with an ESP32-D0WD-V3 running MicroPython 1.29.0.
- Native baselines on the same board: esptool v5.7.0 and pyserial (`uvx`).

## Fix: a page write leaves as one message

**What was wrong.**
- The writable sink copies a chunk one `bufferSize` slice at a time: 255 bytes by default, which esptool-js and ESP Web Tools use. The copying follows Chrome's data pipe (ADR 0012).
- The transmit pump started on the first slice. So every larger write left as two messages: the first 255 bytes, then the rest.
- The first message carries the attached read, which the app holds for up to 150 ms (`RIDER_WAIT_MS`). The rest queued behind it, because a port keeps one write in flight.
- The appex log showed the pattern on every 16 KiB esptool flash block: a ~550-byte request, then a ~22 KB request 160 ms later.

**The fix.** The pump now starts in the next task, after the producer has queued everything it writes in the current task.
- It uses a `MessageChannel` task. `setTimeout` is throttled in background tabs.
- Cost: one task hop on the first write of a burst.
- `tests/bridge-transport.test.ts` checks that a 16,540-byte write with the default `bufferSize` is one `stream.write`.

esptool-js flashing MicroPython (1,790,544 bytes, 1,172,437 compressed, erase-all) at 921600 baud:

| | Chip sync | Write phase | Flash + verify (13 s erase included) |
| --- | --- | --- | --- |
| M5 (ADR 0013) | 3.0-3.2 s | 27.8 s | - |
| M6 before the fix | 3.2 s | 28.2 s | 42.5 s |
| M6 after the fix (4 runs, all passed) | 2.7-3.0 s | 15.9-16.2 s | 30.2-30.7 s |
| Native esptool v5.7.0, same board | - | 16.8 s | - |

The write phase now matches native esptool. Each 16 KiB block is bound by the wire (179 ms at 921600) plus the chip's flash write, not by the bridge.

## Bridge round trips

Sequential `echo` calls, 100 of each size, page → content → background → appex → agent and back:

| Payload | p50 | p90 | p99 | M0 full chain (ADR 0006) |
| --- | --- | --- | --- | --- |
| 64 B, unpaced | 4-5 ms | 140 ms | 148 ms | 2 / 2 / 13 ms |
| 4 KiB, unpaced | 6 ms | 140 ms | 145-193 ms | - |
| 64 KiB, unpaced | 15-50 ms | 51-126 ms | 60-157 ms | 10 / 64-106 / 119-172 ms |
| 64 B, paced at ~16/s | 8 ms | 10 ms | 12 ms | - |

**Unpaced runs hit the message budget.**
- 100 back-to-back calls exceed the background's token bucket (20 messages/s, burst 30; ADR 0013).
- The service worker's timers fire late, around 140 ms instead of the ~50 ms a token takes. So once the burst is spent, tokens come out in groups of two or three every ~140 ms. That is the 140 ms p90.
- Paced under the budget, the same 64-byte call has a p99 of 12 ms.
- Average throughput is still 20 messages/s. The budget protects against Safari's silent drops above ~30 messages/s, so it stays.

## Throughput

| Path | Result |
| --- | --- |
| Native loopback stream, 4 MiB in 4 KiB writes, verified | 4.2-4.3 MB/s at 16 messages/s |
| Native loopback stream, 4 MiB in 64 KiB writes, verified | 4.0-4.3 MB/s |
| Serial-like trickle (16 B every 10 ms) | 20 messages/s, ~130-byte chunks: chunk size follows the load |
| Device → page, `print('x'*32768)` at 115200 | 2.86-3.00 s; the wire needs 2.84 s (95-99%) |
| Page → device, 32 KiB into `sys.stdin.buffer.read` at 115200 | 2.88 s; the wire needs 2.84 s (99%) |

The loopback rate is ~45 times what 921600 baud can carry. At serial rates the wire is the limit.

## Command/response latency on the device

MicroPython REPL at 115200, CP2102:

| Exchange | Bridge p50 / p90 | Native (pyserial) p50 / p90 |
| --- | --- | --- |
| One typed character to its echo | 21 / 141 ms | 10.0 / 10.1 ms |
| `n+1⏎` to the result and the next prompt | 26-31 / 147 ms | 10.0 / 10.1 ms |

- The native floor is the CP210x's USB latency, about 10 ms.
- The bridge adds about 11 ms per exchange:
  - one message's round trip;
  - the read linger's 5 ms quiet gap;
  - the background's scheduling.
- The p90 is the message budget again: the run sends exchanges back to back, faster than a person types.

## Read coalescing: unchanged

After a read's first bytes arrive, the app keeps gathering:
- up to 25 ms in total (`readLinger`);
- until the line has been quiet for 5 ms (`readQuietGap`).

Shortening the quiet gap would save at most ~5 ms per exchange. That is not visible in an interactive session, and flashing is already at native speed. The cost would be more replies split across messages, and each extra message counts against the 20/s budget, where the p90 cost is 140 ms. Lengthening it would delay every reply. Neither is worth it, so both values stay.
