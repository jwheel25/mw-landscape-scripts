#!/bin/bash
# Landscape script: applies security-only package upgrades via
# unattended-upgrade. Run as root. Safe to run again — unattended-upgrade
# is itself idempotent (no-op when nothing security-relevant is pending).
#
# Scheduled by the "Upgrades | Security Only" script profile — see
# script-profiles/README.md. unattended-upgrade only touches packages from
# the "${distro_id}:${distro_codename}-security" origin by default
# (/etc/apt/apt.conf.d/50unattended-upgrades), so this never pulls in
# ordinary feature/version upgrades.
set -euo pipefail

LOG_TAG="security-upgrades"
log() { echo "[$LOG_TAG] $*"; }

export DEBIAN_FRONTEND=noninteractive

log "refreshing package lists"
apt-get update -qq

if ! command -v unattended-upgrade >/dev/null 2>&1; then
    log "installing unattended-upgrades"
    apt-get install -y -qq unattended-upgrades
fi

log "applying security upgrades"
unattended-upgrade -v
log "done"
