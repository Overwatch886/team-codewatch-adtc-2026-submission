#!/usr/bin/env bash
set -e
cd "$(dirname "${BASH_SOURCE[0]}")"
unit=professor-lowacode.scope
if systemctl --user is-active --quiet "$unit"; then
    echo 'Professor LowaCode is already running.'
    exit 0
fi
# Acquire the unique scope before changing the port record. Never start unmanaged.
exec systemd-run --user --scope --unit="$unit" -p MemoryMax=6G -p MemoryHigh=5.5G \
    -p TimeoutStopSec=6s python3 scripts/watch_terminal.py
