#!/usr/bin/env bash
# Synthetic pixels only: no desktop capture, windows, permissions, or posted input.
# JSON goes to stdout so callers can preserve each independent run; diagnostics use stderr.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"
# shellcheck source=script/lib/startup_preflight.sh
source "$ROOT_DIR/script/lib/startup_preflight.sh"
DEVELOPER_DIR="$(visiondesk_resolve_developer_dir any)" || exit 1
export DEVELOPER_DIR
# The standalone checker links DeskCore's archive. Building the companion alone
# can link its object files directly without producing that archive.
swift build --product DeskCore >&2
BIN_DIR="$(swift build --show-bin-path)"
mkdir -p .build/hardware-video-checks
xcrun swiftc -O -swift-version 5 -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
    -target "$(uname -m)-apple-macos14.0" -I "$BIN_DIR" -I "$BIN_DIR/Modules" -L "$BIN_DIR" -lDeskCore \
    Sources/VisionDeskMac/H264Encoder.swift Sources/VisionDeskMac/OrderedVideoDelivery.swift VisionApp/Services/H264Decoder.swift \
    Tests/HardwareVideoChecks/HardwareVideoChecks.swift -o .build/hardware-video-checks/check
.build/hardware-video-checks/check "$@"
