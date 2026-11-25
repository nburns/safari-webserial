#!/usr/bin/env bash
# Run SerialCore's hardware suite against a real USB serial adapter: USB
# identity, exclusive access, modem signals, break and IOSSIOSPEED rates.
# Opening the port toggles DTR/RTS, which resets ESP32/Arduino boards.
#
# usage: scripts/hardware-test.sh /dev/cu.usbserial-XXXX [--loopback] [--esp32] [--replug]
#   --loopback  TX is jumpered to RX: verifies data at several baud/framing settings
#   --esp32     an ESP32 dev board: resets it via RTS and expects its ROM boot log
#   --replug    interactive: unplug and replug the device when prompted; verifies
#               hotplug events and that its identity survives the replug
set -euo pipefail

PORT="${1:?usage: hardware-test.sh /dev/cu.<device> [--loopback] [--esp32] [--replug]}"
shift
[ -c "$PORT" ] || { echo "error: $PORT is not a character device" >&2; exit 66; }

export WEBSERIAL_HW_PORT="$PORT"
for flag in "$@"; do
  case "$flag" in
    --loopback) export WEBSERIAL_HW_LOOPBACK=1 ;;
    --esp32) export WEBSERIAL_HW_ESP32=1 ;;
    --replug) export WEBSERIAL_HW_REPLUG=1 ;;
    *) echo "error: unknown option $flag" >&2; exit 64 ;;
  esac
done

cd -- "$(dirname -- "$0")/../app/SerialCore"
swift test --filter HardwareTests
