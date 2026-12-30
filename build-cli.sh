#!/bin/bash
#
# build-cli.sh — compile ugreen_leds_cli on TrueNAS without a local toolchain.
#
# TrueNAS SCALE ships no compiler, so this builds the CLI inside a throwaway
# Debian container. Run it from the directory that contains the upstream repo's
# `cli/` folder (i.e. your /mnt/YOURPOOL/LEDs checkout).
#
# Usage:
#   ./build-cli.sh [/path/to/LEDs/cli]
#
# Defaults to ./cli if no path is given.

set -euo pipefail

CLI_DIR="${1:-$(pwd)/cli}"

if [[ ! -f "$CLI_DIR/Makefile" ]]; then
    echo "ERROR: no Makefile found in $CLI_DIR" >&2
    echo "Point this at the upstream repo's cli/ directory." >&2
    exit 1
fi

# Docker reads a bare name such as "cli" as a named volume, not as a folder, so
# hand it the full path.
CLI_DIR="$(cd "$CLI_DIR" && pwd)"

echo "Building ugreen_leds_cli in $CLI_DIR ..."
sudo docker run --rm -v "$CLI_DIR":/src -w /src debian:bookworm \
  bash -c "apt-get update -qq && apt-get install -y -qq build-essential libi2c-dev && make"

# The container builds as root; make the result executable for everyone.
sudo chmod 755 "$CLI_DIR/ugreen_leds_cli"

echo
echo "Done. Verify with:"
echo "  sudo modprobe i2c-dev"
echo "  sudo $CLI_DIR/ugreen_leds_cli all -status"
