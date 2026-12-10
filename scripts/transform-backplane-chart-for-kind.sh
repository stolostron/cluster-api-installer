#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

if (($# != 1)); then
    echo "usage: $0 <rendered-chart-manifests.yaml>" >&2
    exit 2
fi

command -v python3 >/dev/null 2>&1 || {
    echo "error: python3 is required" >&2
    exit 1
}
command -v yq >/dev/null 2>&1 || {
    echo "error: yq (mikefarah/yq v4) is required" >&2
    exit 1
}

python3 "$SCRIPT_DIR/transform-backplane-chart-for-kind.py" "$1"
