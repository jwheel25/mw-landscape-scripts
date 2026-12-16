#!/bin/bash
#
# Landscape script: installs the Absolute Secure Endpoint core agent +
# persistence kernel module on Ubuntu hosts.
#
# Ships with install-absolute.tar.gz (install.sh, install_km.sh,
# AbsoluteAgent.dat, AbsoluteAgent.sig, and both .deb packages) as an
# attachment. tools/terraform_manifest.py splits that attachment into
# base64-encoded chunks under Landscape's size cap automatically and
# injects matching reassembly code right above this comment block when it
# builds the copy of this script Terraform pushes — see scripts/README.md.
# That injected code pulls the part(s) out of $LANDSCAPE_ATTACHMENTS (where
# the Landscape client actually downloads attachments — never this script's
# own working directory) and base64-decodes them into install-absolute.tar.gz
# here in the working directory (attachments round-trip as base64 text, not
# raw bytes, because Terraform can't carry arbitrary binary through its
# state/manifest). By the time the line below runs, install-absolute.tar.gz
# already exists here whether or not it needed splitting.
#
# Safe to re-run: install.sh already handles fresh-install / reinstall /
# upgrade detection on its own.

set -u

LOG_TAG="absolute-agent-install"
log() { echo "[$LOG_TAG] $*"; }

BUNDLE="install-absolute.tar.gz"
EXPECTED_SHA256="83863752b289212b9dbbcd06b563771545c00757965c90e585ea648afa01781e"

if [ ! -f "$BUNDLE" ]; then
    log "ERROR: $BUNDLE not found in the working directory — attachment missing or reassembly failed."
    exit 10
fi

ACTUAL_SHA256="$(sha256sum "$BUNDLE" 2>/dev/null | awk '{print $1}')"
if [ -z "$ACTUAL_SHA256" ]; then
    ACTUAL_SHA256="$(shasum -a 256 "$BUNDLE" | awk '{print $1}')"
fi
if [ "$ACTUAL_SHA256" != "$EXPECTED_SHA256" ]; then
    log "ERROR: $BUNDLE checksum mismatch (expected $EXPECTED_SHA256, got $ACTUAL_SHA256). A chunk may be missing, truncated, or out of order."
    exit 12
fi
log "Bundle checksum verified"

WORKDIR="$(mktemp -d /tmp/absolute-install.XXXXXX)"
cleanup() { rm -rf "$WORKDIR"; }
trap cleanup EXIT

log "Extracting bundle to $WORKDIR"
if ! tar xzf "$BUNDLE" -C "$WORKDIR"; then
    log "ERROR: failed to extract $BUNDLE"
    exit 13
fi

cd "$WORKDIR" || exit 13
chmod u+x install.sh install_km.sh

log "Running core agent installer (install.sh)"
if ! sudo ./install.sh; then
    log "ERROR: install.sh failed - aborting before kernel module step"
    exit 1
fi

log "Running persistence kernel module installer (install_km.sh)"
sudo ./install_km.sh
KM_RC=$?
if [ "$KM_RC" -ne 0 ]; then
    # install_km.sh exits non-zero if the distro is unsupported, the kernel
    # module can't load, or (most commonly on first boot of a new image)
    # Secure Boot's MOK key hasn't been enrolled yet. Check the script output
    # above in the Landscape job log for "mokutil --import" instructions -
    # enroll the key, reboot, then re-run this script.
    log "WARNING: install_km.sh exited with code $KM_RC - see job output above for details (often a pending Secure Boot MOK enrollment)"
fi

log "Verifying rpcnet service state"
if systemctl is-active --quiet rpcnet.service; then
    log "rpcnet.service is active"
else
    log "WARNING: rpcnet.service is not active yet"
fi

log "Core agent install step complete. Allow 30-60 minutes for the device to appear in the Secure Endpoint Console."
exit 0