#!/bin/bash
########################################################
#   Tenable Nessus Agent Install & Registration Script
#   Downloads, installs, and links Nessus Agent
#
#   Author: Jarred Wheeler
#   v.01 01/2026
#   v.02 12/2026 - Fix download URL, stop on errors
########################################################

# Stop on the first error so a failed step is not reported as success
set -e

########################################################
# Basic Variables
########################################################
# Tenable Nessus Agent download base URL
# NOTE: The package file name is chosen during OS detection
TENABLE_BASE_URL="https://www.tenable.com/downloads/api/v2/pages/nessus-agents/files"

# Tenable linking key — substituted from the TENABLE_LINKING_KEY GitHub
# Actions secret when this script is deployed (see tools/landscape_sync.py).
# Never commit a real key here.
LINKING_KEY="__SECRET:TENABLE_LINKING_KEY__"

# Tenable manager hostname
MANAGER_HOST="sensor.cloud.tenable.com"

# Optional agent group name
AGENT_GROUP="Computers"

# Temporary working directory
TMP_DIR="/tmp/nessus_agent_install"

########################################################
# Pre-flight Checks
########################################################
# Ensure script is run as root
if [[ $EUID -ne 0 ]]; then
  echo "ERROR: This script must be run as root."
  exit 1
fi

# Ensure a linking key was provided
if [[ -z "$LINKING_KEY" ]]; then
  echo "ERROR: LINKING_KEY is empty."
  exit 1
fi

########################################################
# OS Detection
########################################################
echo "Detecting operating system..."
# Provides ID and VERSION_ID for the running distribution
. /etc/os-release

# WARNING: x86_64 only. Tenable's platform suffixes can change between releases.
if [[ "$(uname -m)" != "x86_64" ]]; then
  echo "ERROR: Unsupported architecture."
  exit 1
fi

if command -v apt-get >/dev/null 2>&1; then
  OS_FAMILY="debian"
  PKG_NAME="nessusagent.deb"
  if [[ "$ID" == "ubuntu" ]]; then
    TENABLE_FILE="NessusAgent-latest-ubuntu1604_amd64.deb"
  else
    TENABLE_FILE="NessusAgent-latest-debian10_amd64.deb"
  fi
elif command -v yum >/dev/null 2>&1 || command -v dnf >/dev/null 2>&1; then
  OS_FAMILY="rhel"
  PKG_NAME="nessusagent.rpm"
  # NOTE: Intended for RHEL-compatible distros (not Fedora, Amazon, or SUSE)
  TENABLE_FILE="NessusAgent-latest-el${VERSION_ID%%.*}.x86_64.rpm"
else
  echo "ERROR: Unsupported Linux distribution."
  exit 1
fi

########################################################
# Download Nessus Agent
########################################################
echo "Creating temporary directory..."
mkdir -p "$TMP_DIR"
cd "$TMP_DIR"

echo "Downloading Nessus Agent package..."
curl -L --fail "$TENABLE_BASE_URL/$TENABLE_FILE" -o "$PKG_NAME"

########################################################
# Install Nessus Agent
########################################################
echo "Installing Nessus Agent..."
if [[ "$OS_FAMILY" == "debian" ]]; then
  dpkg -i "$PKG_NAME" || apt-get install -f -y
else
  rpm -ivh "$PKG_NAME" || yum install -y "$PKG_NAME"
fi

########################################################
# Link Agent to Tenable
########################################################
echo "Linking Nessus Agent to Tenable..."
/opt/nessus_agent/sbin/nessuscli agent link \
   --key="$LINKING_KEY" \
   --host="$MANAGER_HOST" \
   --port=443 \
   --groups="$AGENT_GROUP"

########################################################
# Start and Enable Service
########################################################
echo "Enabling and starting Nessus Agent service..."
systemctl enable nessusagent
systemctl restart nessusagent

########################################################
# Verify Agent Status
########################################################
echo "Checking Nessus Agent status..."
/opt/nessus_agent/sbin/nessuscli agent status

########################################################
# Cleanup
########################################################
echo "Cleaning up temporary files..."
rm -rf "$TMP_DIR"

echo "Nessus Agent installation and registration completed successfully."