#!/bin/bash
# Test how the switcher tells one board from another, without starting another FleetView.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$(mktemp -d "${TMPDIR:-/tmp}/fleetview-peer-tests.XXXXXX")"
trap 'rm -rf "$OUT"' EXIT
cd "$ROOT"
swiftc Sources/FleetView/Remote/PeerFleet.swift Tests/FleetViewPeerTests/main.swift -o "$OUT/tests"
"$OUT/tests" "$@"
