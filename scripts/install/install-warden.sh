#!/bin/bash
# Installs Warden (https://github.com/jwheel25/warden) onto this endpoint.
# Fetches the repo straight from GitHub and runs its own install.sh --
# no local clone needed, so this can run as-is via a Landscape Script.
set -euo pipefail

REPO="jwheel25/warden"
REF="${WARDEN_REF:-main}"

if [ "$(id -u)" -ne 0 ]; then
    echo "This must be run as root (install.sh writes under /opt, /etc, /var/lib, and /etc/systemd/system)." >&2
    exit 1
fi

for bin in curl tar; do
    if ! command -v "$bin" >/dev/null 2>&1; then
        echo "Missing required command: $bin" >&2
        exit 1
    fi
done

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

echo "==> fetching ${REPO}@${REF}"
curl -fsSL "https://github.com/${REPO}/archive/${REF}.tar.gz" -o "$WORKDIR/warden.tar.gz"
tar -xzf "$WORKDIR/warden.tar.gz" -C "$WORKDIR"

SRC_DIR="$(find "$WORKDIR" -mindepth 1 -maxdepth 1 -type d)"

echo "==> running install.sh from ${REF}"
bash "$SRC_DIR/install.sh"
