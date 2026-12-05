#!/bin/bash
# Incremental debug build into a throwaway bundle. Never touches ~/Applications.
# Usage: scripts/dev.sh [--run]
set -euo pipefail

package_dir=$(cd "$(dirname "$0")/.." && pwd)
cd "$package_dir"

swift build -c debug
bin_path=$(swift build -c debug --show-bin-path)
app="$package_dir/.build/Tokenwatch-dev.app"
bash scripts/bundle.sh "$bin_path/Tokenwatch" "$app"

if [[ "${1:-}" == "--run" ]]; then
    open "$app"
else
    echo "$app"
fi
