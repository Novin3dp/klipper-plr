#!/bin/bash
# Safe host shutdown after a power-loss capture.
#
# This is called from the capture macro, so it must return immediately:
# Klipper shuts itself down as soon as the TMC drivers lose power, and a
# blocking child would be killed along with it.
#
# setsid puts the worker in its own session so it survives klippy exiting.
# The delay is passed as an argument and the worker body is single-quoted,
# so nothing here is subject to surprise expansion.
set -u

DELAY=__SHUTDOWN_DELAY__
SHUTDOWN_BIN="__SHUTDOWN_BIN__"
SUDO_BIN="__SUDO_BIN__"

setsid bash -c '
    delay="$1"
    shutdown_bin="$2"
    sudo_bin="$3"
    # Give Klipper time to finish writing variables.cfg.
    sleep "$delay"
    # Flush buffers twice so the capture data is really on the card.
    sync
    sleep 1
    sync
    if [ "$(id -u)" -eq 0 ]; then
        "$shutdown_bin" -h now "Klipper PLR: power loss"
    else
        "$sudo_bin" -n "$shutdown_bin" -h now "Klipper PLR: power loss"
    fi
' _ "$DELAY" "$SHUTDOWN_BIN" "$SUDO_BIN" >/dev/null 2>&1 </dev/null &

exit 0
