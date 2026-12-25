#!/usr/bin/env bash
# Build mcc from this repo and install it as `mcc-dev`.
# The released `mcc` (Homebrew) stays as it is.
set -euo pipefail

cd "$(dirname "$0")/.."
dir="$HOME/.local/bin"

echo "building..."
zig build -Doptimize=ReleaseSafe
mkdir -p "$dir"
# Copy first, then rename. So a running mcc-dev is never half written.
cp zig-out/bin/mcc "$dir/mcc-dev.new"
mv "$dir/mcc-dev.new" "$dir/mcc-dev"

echo "installed: $dir/mcc-dev ($("$dir/mcc-dev" --version))"
