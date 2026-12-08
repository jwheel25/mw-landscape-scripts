#!/bin/bash
# Landscape script: Microsoft Intune, welcome popup and sign-in autofill. Run as root, time limit 1800 s. Safe to run again.
#
# Ubuntu 24.04 / 26.04, amd64. Exits non-zero on failure so the Landscape
# activity shows it. GENERATED from the v19 provisioning sources.
#
# Microsoft's signing keys are downloaded here and accepted only when every
# fingerprint is on the allow-list below.
#
# The popup appears at the next desktop login, until the device is registered.
set -euo pipefail
umask 022

ROOT="${PROVISIONING_ROOT:-}"   # empty on a device; tests use a scratch folder
OS_RELEASE_FILE="$ROOT/etc/os-release"
APP_DIR=/opt/provisioning/bin
AUTOSTART_PATH=/etc/xdg/autostart/provisioning-intune.desktop
MICROSOFT_KEYRING_PATH=/usr/share/keyrings/microsoft-provisioning.gpg
MICROSOFT_SOURCES_PATH=/etc/apt/sources.list.d/microsoft-provisioning.sources
MICROSOFT_KEY_URLS=(
	https://packages.microsoft.com/keys/microsoft.asc
	https://packages.microsoft.com/keys/microsoft-2025.asc
)
# GTK for the popup, AT-SPI so the autofill can click "Sign in".
POPUP_PACKAGES=(python3-gi gir1.2-gtk-3.0 gir1.2-atspi-2.0)
INTUNE_INSTALL_TRIES="${INTUNE_INSTALL_TRIES:-3}"
INTUNE_INSTALL_DELAY="${INTUNE_INSTALL_DELAY:-20}"
INTUNE_PIN_VERSION="${INTUNE_PIN_VERSION:-true}"   # false = do not apt-mark hold

log() { printf '%s [intune] %s\n' "$(date -Is)" "$*"; }
warn() { log "WARN: $*" >&2; }
die() { log "ERROR: $*" >&2; exit 1; }
apt_get() { DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=900 "$@" </dev/null; }

# Install only missing Debian packages. Refresh package metadata when needed.
ensure_packages_installed() { # ensure_packages_installed PACKAGE...
	local package missing=()
	for package in "$@"; do
		dpkg-query -W -f='${Status}' "$package" 2>/dev/null | grep -q 'install ok installed' \
			|| missing+=("$package")
	done
	((${#missing[@]} > 0)) || return 0
	log "installing missing dependencies: ${missing[*]}"
	apt_get update && apt_get install -y "${missing[@]}"
}

retry() { # retry TRIES DELAY COMMAND...
	local tries=$1 delay=$2 attempt=1
	shift 2
	until "$@"; do
		((attempt >= tries)) && return 1
		warn "$1 failed (try $attempt of $tries); retrying in ${delay}s"
		sleep "$delay"
		attempt=$((attempt + 1))
	done
}

MICROSOFT_SUPPORTED_RELEASES=(24.04 26.04)
MICROSOFT_KEY_FINGERPRINTS=(
	BC528686B50D79E339D3721CEB3E94ADBE1229CF
	AA86F75E427A19DD33346403EE4D7792F748182B
)
MICROSOFT_PACKAGES=(intune-portal)
MICROSOFT_HOLD_PACKAGES=(intune-portal microsoft-identity-broker)

# Succeeds when VERSION_ID ($1) is a release this step supports.
microsoft_release_supported() {
	local release
	for release in "${MICROSOFT_SUPPORTED_RELEASES[@]}"; do
		[[ "$release" == "$1" ]] && return 0
	done
	return 1
}
# KEY ($2) from an os-release style file ($1), quotes removed. Read, never
# sourced. Prints nothing when the key is absent.
os_release_value() {
	local line
	line=$(grep -m1 "^$2=" "$1" 2>/dev/null) || return 0
	line=${line#*=}
	line=${line#\"}
	printf '%s\n' "${line%\"}"
}
# deb822 text for the two repositories. Arguments: VERSION_ID CODENAME, both
# already validated by the caller.
microsoft_sources_text() { # microsoft_sources_text VERSION_ID CODENAME
	cat <<SOURCES
# Written by the provisioning stage 0 (Landscape script).
Types: deb
URIs: https://packages.microsoft.com/ubuntu/$1/prod
Suites: $2
Components: main
Architectures: amd64
Signed-By: $MICROSOFT_KEYRING_PATH

Types: deb
URIs: https://packages.microsoft.com/repos/edge
Suites: stable
Components: main
Architectures: amd64
Signed-By: $MICROSOFT_KEYRING_PATH
SOURCES
}
# Succeeds when every fingerprint given is on the allow-list, and at least one
# was given (an empty key file must not pass).
microsoft_fingerprints_allowed() {
	local fpr allowed ok
	(($# > 0)) || return 1
	for fpr in "$@"; do
		ok=1
		for allowed in "${MICROSOFT_KEY_FINGERPRINTS[@]}"; do
			[[ "$allowed" == "${fpr^^}" ]] && ok=0
		done
		((ok == 0)) || return 1
	done
}
# Primary-key fingerprints of every key in FILE, one per line. Subkeys are left
# out on purpose: only the primary key identifies the publisher.
microsoft_key_fingerprints() { # microsoft_key_fingerprints FILE
	local home out
	home=$(mktemp -d) && chmod 700 "$home" || return 1
	out=$(GNUPGHOME="$home" gpg --batch --no-tty --with-colons --show-keys -- "$1" 2>/dev/null)
	local status=$?
	rm -rf -- "$home"
	((status == 0)) || return 1
	awk -F: '$1 == "pub" { want = 1; next }
	         $1 == "sub" { want = 0 }
	         $1 == "fpr" && want { print $10; want = 0 }' <<<"$out"
}
# Binary keyring (what apt's Signed-By wants) holding every key of ASC. Written
# beside DEST, then renamed, so apt never sees a half-written file.
microsoft_build_keyring() { # microsoft_build_keyring ASC DEST
	local home tmp="$2.tmp" status=0
	home=$(mktemp -d) && chmod 700 "$home" || return 1
	mkdir -p "$(dirname "$2")" || return 1
	GNUPGHOME="$home" gpg --batch --no-tty --quiet --import -- "$1" >/dev/null 2>&1 || status=1
	if ((status == 0)); then
		GNUPGHOME="$home" gpg --batch --no-tty --export >"$tmp" 2>/dev/null || status=1
	fi
	rm -rf -- "$home"
	if ((status != 0)) || [[ ! -s "$tmp" ]]; then
		rm -f -- "$tmp"
		return 1
	fi
	chmod 0644 "$tmp" && mv -f -- "$tmp" "$2"
}
write_microsoft_sources() { # write_microsoft_sources VERSION_ID CODENAME
	local dest="$ROOT$MICROSOFT_SOURCES_PATH" tmp="$ROOT$MICROSOFT_SOURCES_PATH.tmp"
	mkdir -p "$(dirname "$dest")" || return 1
	microsoft_sources_text "$1" "$2" >"$tmp" || return 1
	chmod 0644 "$tmp" && mv -f -- "$tmp" "$dest"
}
# One attempt. update first: the sources file was only just written.
try_install_microsoft_apps() {
	apt_get update && apt_get install -y "${MICROSOFT_PACKAGES[@]}"
}
# apt-mark hold on the packages that are installed. Never fails the step: a
# missing hold only means a later upgrade is possible.
hold_intune_packages() {
	[[ "${INTUNE_PIN_VERSION:-true}" == "true" ]] || return 0
	local pkg
	for pkg in "${MICROSOFT_HOLD_PACKAGES[@]}"; do
		dpkg -s "$pkg" >/dev/null 2>&1 || continue
		apt-mark hold "$pkg" >/dev/null || warn "microsoft: could not hold $pkg"
	done
	return 0
}
log_microsoft_versions() {
	local pkg
	for pkg in "${MICROSOFT_PACKAGES[@]}" microsoft-identity-broker; do
		log "microsoft: $(dpkg-query -W -f='${Package} ${Version}' "$pkg" 2>/dev/null || echo "$pkg not installed")"
	done
}
# Duplicate source entries (for example Edge's own package adding a second
# definition with another key) make every later `apt update` fail with a
# Signed-By conflict, which would break Landscape-driven package management.
# The package's own scripts were not inspected, so look instead of assuming.
warn_if_apt_update_breaks() {
	apt_get update >/dev/null 2>&1 \
		|| warn "microsoft: apt update fails after the install; look for duplicate Microsoft entries in /etc/apt/sources.list.d (Signed-By conflict)"
	return 0
}

configure_microsoft_repos() {
	local version codename work url n=0 fingerprints
	[[ "$(dpkg --print-architecture)" == amd64 ]] || die "amd64 only"
	version=$(os_release_value "$OS_RELEASE_FILE" VERSION_ID)
	codename=$(os_release_value "$OS_RELEASE_FILE" VERSION_CODENAME)
	microsoft_release_supported "$version" || die "Ubuntu '$version' is not supported"
	[[ "$codename" =~ ^[a-z]+$ ]] || die "no usable VERSION_CODENAME"
	ensure_packages_installed curl gpg ca-certificates \
		|| die "could not install required download and signing dependencies"
	work=$(mktemp -d)
	for url in "${MICROSOFT_KEY_URLS[@]}"; do
		n=$((n + 1))
		retry "$INTUNE_INSTALL_TRIES" "$INTUNE_INSTALL_DELAY" \
			curl -fsSL --proto '=https' --max-time 60 -o "$work/$n.asc" "$url" \
			|| die "could not download $url"
		cat "$work/$n.asc" >>"$work/all.asc"
		echo >>"$work/all.asc"
	done
	fingerprints=$(microsoft_key_fingerprints "$work/all.asc") || die "gpg could not read the keys"
	# shellcheck disable=SC2086  # one fingerprint per line
	microsoft_fingerprints_allowed $fingerprints \
		|| die "a downloaded key is not on the allow-list: $(tr '\n' ' ' <<<"$fingerprints")"
	microsoft_build_keyring "$work/all.asc" "$ROOT$MICROSOFT_KEYRING_PATH" || die "could not build the keyring"
	rm -rf -- "${work:?}"
	write_microsoft_sources "$version" "$codename"
}

# put MODE PATH (content on stdin): written beside the target, then renamed.
put() {
	local dest="$ROOT$2"
	mkdir -p "$(dirname "$dest")"
	cat >"$dest.tmp"
	chmod "$1" "$dest.tmp"
	mv -f -- "$dest.tmp" "$dest"
}

install_login_files() {
	put 0755 "$APP_DIR/intune-autostart.sh" <<'EOF_WRAPPER'
#!/usr/bin/env bash
# Shows the welcome popup when a user logs into the desktop, until the device is
# registered. The popup (linux-welcome-popup.py) then starts the Intune app
# through autofill_intune_portal.py, which hands the user's UPN to Microsoft's
# sign-in and clicks the app's Sign in button, so the user lands on the
# password / MFA screen. Started by the XDG autostart entry
# /etc/xdg/autostart/provisioning-intune.desktop (written by the cloud-config
# when INTUNE_ENABLED=true). Runs as the LOGGED-IN USER, not as root.
#
# Decision 2026-10-26: "open the app on every login until it is enrolled".
# Enrollment itself stays interactive (Microsoft: no bulk enrollment on Linux;
# each device is enrolled through the app), so this only puts the window in
# front of the user. Until a shared sign-in exists, the user signs in a second
# time here, after the authd sign-in that created the account.
# Decision 2026-12-01: the app is opened through the welcome popup and the
# autofill script instead of directly. If the popup cannot run (script missing,
# python3-gi / GTK 3 missing) the wrapper opens the app directly, as before.
#
# It does nothing (and says why in the journal, `journalctl -t
# provisioning-intune`) when:
#   - the user is the break-glass account;
#   - the Intune app is not installed (stage 0 gave up, see microsoft-apps.sh);
#   - the device is already registered;
#   - the app or the popup is already running in this user's session.
set -uo pipefail

# The overrides exist for tests only; the autostart entry does not set them.
ENV_FILE="${INTUNE_AUTOSTART_ENV:-/etc/provisioning/provisioning.env}"
PORTAL_BIN="${INTUNE_PORTAL_BIN:-intune-portal}"
DSREG_BIN="${INTUNE_DSREG_BIN:-dsreg}"
POPUP_BIN="${INTUNE_POPUP_BIN:-/opt/provisioning/bin/linux-welcome-popup.py}"
AUTOFILL_SCRIPT="${INTUNE_AUTOFILL_SCRIPT:-/opt/provisioning/bin/autofill_intune_portal.py}"
# The popup is a GTK 3 program; the interpreter must be the system one (python3-gi).
POPUP_PYTHON="${INTUNE_POPUP_PYTHON:-/usr/bin/python3}"
DEFAULT_BREAKGLASS=localadmin

log() {
	if command -v logger >/dev/null 2>&1; then
		logger -t provisioning-intune -- "$*"
	fi
}

# BREAKGLASS_USER from the public settings file, quotes removed. Read with sed,
# never sourced; falls back to the default name when the file or key is absent.
breakglass_user() { # breakglass_user ENV_FILE
	local value
	value=$(sed -n 's/^BREAKGLASS_USER=//p' "$1" 2>/dev/null | head -n1)
	value=${value#[\"\']}
	value=${value%[\"\']}
	printf '%s\n' "${value:-$DEFAULT_BREAKGLASS}"
}

# Succeeds when USER ($1) must not get the app. BREAKGLASS ($2) is the hidden
# technician account; it logs in from a text console, not to enroll a device.
user_is_excluded() { # user_is_excluded USER BREAKGLASS
	[[ "$1" == "$2" ]]
}

# Succeeds when the Microsoft identity broker reports this device registered.
# Source: Microsoft Learn, "Troubleshoot device registration (Linux)": `dsreg
# --status` prints "Device Registration Status : Registered" or "Not
# Registered". Only the text is trusted; the exit code is 0 either way.
# WARNING: registered is not the same as "enrolled in Intune". The app registers
# the device and enrolls it in one flow, so the gap is a user who quits between
# the two; the app is then not reopened at login (they can still start it by
# hand). TODO: replace with a real Intune-enrolled signal once one is found on
# a device. Unknown or failing dsreg counts as NOT registered (keep opening).
device_is_registered() {
	local out
	out=$("$DSREG_BIN" --status 2>/dev/null) || return 1
	grep -Eq '^[[:space:]]*Device Registration Status[[:space:]]*:[[:space:]]*Registered[[:space:]]*$' <<<"$out"
}

# Succeeds when this user already has the app open.
portal_running() {
	pgrep -u "$(id -u)" -x "$(basename -- "$PORTAL_BIN")" >/dev/null 2>&1
}

# Succeeds when this user already has the popup open (it stays alive while the
# app runs, because it holds the copied UPN on the clipboard).
popup_running() {
	pgrep -u "$(id -u)" -f -- "$(basename -- "$POPUP_BIN")" >/dev/null 2>&1
}

# Succeeds when the popup can be run: the script is shipped and the system
# Python can load GTK 3. Anything else falls back to opening the app directly.
popup_usable() {
	[[ -x "$POPUP_BIN" ]] || return 1
	"$POPUP_PYTHON" -c 'import gi; gi.require_version("Gtk", "3.0")' >/dev/null 2>&1
}

main() {
	local user breakglass
	user=$(id -un)
	breakglass=$(breakglass_user "$ENV_FILE")
	if user_is_excluded "$user" "$breakglass"; then
		log "skipped for $user (break-glass or bootstrap account)"
		return 0
	fi
	if ! command -v "$PORTAL_BIN" >/dev/null 2>&1; then
		log "the Intune app is not installed; nothing to open"
		return 0
	fi
	if device_is_registered; then
		log "device is already registered; not opening the Intune app"
		return 0
	fi
	if portal_running; then
		log "the Intune app is already running"
		return 0
	fi
	if popup_running; then
		log "the welcome popup is already open"
		return 0
	fi
	if popup_usable; then
		log "showing the welcome popup for $user"
		exec "$POPUP_PYTHON" "$POPUP_BIN" --autofill-script "$AUTOFILL_SCRIPT"
	fi
	log "the welcome popup cannot run here; opening the Intune app directly for $user"
	exec "$PORTAL_BIN"
}

# Run only when executed, so tests can source the functions.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
EOF_WRAPPER
	put 0755 "$APP_DIR/linux-welcome-popup.py" <<'EOF_POPUP'
#!/usr/bin/env python3
"""Post-login welcome popup for St. Jude devices.

Shows the St. Jude and Linux logos, a welcome message and the user's UPN.
Clicking OK copies the UPN to the clipboard, hides the window and starts
autofill_intune_portal.py --sign-in, which launches intune-portal with the UPN
supplied to Microsoft's sign-in (so the user lands on the password / MFA screen)
and clicks the portal's Sign in button. The popup stays alive until that
script exits.

If autofill_intune_portal.py cannot be found, the popup falls back to starting
plain intune-portal and the copied UPN can be pasted by hand.

Why it stays alive: on Wayland the clipboard contents belong to the process
that set them and vanish when it exits, so this process keeps holding the UPN
(a fallback if the autofill does not fill the field) until the portal is closed.

Usage:
    linux-welcome-popup.py                          # popup, then autofill_intune_portal.py --sign-in
    linux-welcome-popup.py --no-sign-in             # autofill the UPN but do not click Sign in
    linux-welcome-popup.py --autofill-script PATH   # use the autofill script at PATH
    linux-welcome-popup.py --no-launch              # popup only (for testing)
    linux-welcome-popup.py --launch "cmd args"      # launch something else instead

The autofill script is looked for next to this file, then in /opt/provisioning/bin,
/opt/provisioning/share and /opt/provisioning. Every search result is printed to stderr.

Exit codes: 0 = OK clicked (and the launched program exited), 1 = window closed
without OK (nothing launched).

Needs python3-gi with GTK 3 (default on Ubuntu Desktop). No other packages.

Logos (supplied by the organisation; none are drawn or fetched here). Both are also
built into this file (base64 PNG), so no logo files are needed on the device; a file
found in the folders below overrides the built-in image:
  St. Jude: first file found named stjude.png / stjude.svg (or st-jude.*) in
            the script's own folder, its logos/ subfolder, /opt/provisioning/share/logos,
            or ~/. Extra search folders can be added with --logo-dir.
  Linux:    linux.png / linux.svg (or tux.png / tux.svg) in those same folders
            (preferred, so the popup does not depend on the icon theme), else a
            Tux icon from the system icon theme or pixmaps. No distribution logo
            is used as a fallback; if nothing is found the popup shows only the
            St. Jude logo and says so on stderr.
Every search result is printed to stderr so a missing logo is never silent.
"""
import argparse
import base64
import getpass
import glob
import os
import shlex
import subprocess
import sys

import gi

gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
gi.require_version("GdkPixbuf", "2.0")
from gi.repository import Gdk, GdkPixbuf, GLib, Gtk  # noqa: E402

LOGO_HEIGHT = 72

# Built-in logos (256x256 PNG, base64) so the popup needs no logo files on the device.
# A stjude.png / linux.png found in the logo folders still takes priority.
STJUDE_LOGO_B64 = (
    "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"
    "BklEQVQDAGsh9NMMwJBsAAAAAElFTkSuQmCC"
)
LINUX_LOGO_B64 = (
    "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"
    "RK5CYII="
)
DEFAULT_LOGO_DIRS = ["/opt/provisioning/share/logos", os.path.expanduser("~")]
STJUDE_NAMES = ["stjude.png", "stjude.svg", "st-jude.png", "st-jude.svg", "stjude.jpg"]
# Generic Linux logo (Tux), deliberately not tied to any distribution so the popup
# can be reused for other OSes. No distribution logo is used as a fallback.
LINUX_FILE_NAMES = ["linux.png", "linux.svg", "tux.png", "tux.svg"]
LINUX_THEME_NAMES = ["tux", "linux", "distributor-logo-linux"]
LINUX_FILE_GLOBS = [
    "/usr/share/pixmaps/*tux*",
    "/usr/share/icons/*/*/apps/*tux*",
    "/usr/share/icons/*/*/places/*tux*",
    "/usr/share/icons/*/scalable/*/*tux*",
]
OS_NAME = "Linux"  # change for other operating systems
AUTOFILL_NAME = "autofill_intune_portal.py"
# The autofill script starts the portal from this fixed path (its PORTAL constant).
AUTOFILL_PORTAL = "/opt/microsoft/intune/bin/intune-portal"
DEFAULT_AUTOFILL_DIRS = ["/opt/provisioning/bin", "/opt/provisioning/share", "/opt/provisioning"]
TITLE = "Welcome to St. Jude"
HEADLINE = "Welcome to St. Jude"
BODY = (
    f"Thank you for choosing {OS_NAME}.\n"
    "Next, the Intune app will open so that this device can finish setting up.\n"
    "When prompted, sign in with your St. Jude account."
)


def log(message):
    print(f"[welcome-popup] {message}", file=sys.stderr)


def image_from_file(path):
    """Image scaled to LOGO_HEIGHT, or None if the file cannot be loaded."""
    try:
        pixbuf = GdkPixbuf.Pixbuf.new_from_file(path)
        scale = LOGO_HEIGHT / pixbuf.get_height()
        pixbuf = pixbuf.scale_simple(
            max(1, int(pixbuf.get_width() * scale)), LOGO_HEIGHT, GdkPixbuf.InterpType.BILINEAR
        )
        return Gtk.Image.new_from_pixbuf(pixbuf)
    except Exception as err:
        log(f"could not load {path}: {err}")
        return None


def image_from_embedded(b64_text, label):
    """Image scaled to LOGO_HEIGHT from a built-in base64 PNG, or None if it cannot be decoded."""
    try:
        loader = GdkPixbuf.PixbufLoader.new_with_type("png")
        loader.write(base64.b64decode(b64_text))
        loader.close()
        pixbuf = loader.get_pixbuf()
        scale = LOGO_HEIGHT / pixbuf.get_height()
        pixbuf = pixbuf.scale_simple(
            max(1, int(pixbuf.get_width() * scale)), LOGO_HEIGHT, GdkPixbuf.InterpType.BILINEAR
        )
        log(f"{label} logo: built-in image")
        return Gtk.Image.new_from_pixbuf(pixbuf)
    except Exception as err:
        log(f"built-in {label} logo would not load: {err}")
        return None


def find_stjude_logo(extra_dirs):
    """First St. Jude logo found, searching the script folder, its logos/ folder and extra folders."""
    here = os.path.dirname(os.path.abspath(__file__))
    folders = [here, os.path.join(here, "logos")] + list(extra_dirs) + DEFAULT_LOGO_DIRS
    for folder in folders:
        for name in STJUDE_NAMES:
            path = os.path.join(folder, name)
            if os.path.isfile(path):
                log(f"St. Jude logo: {path}")
                return image_from_file(path)
    log("St. Jude logo not found as a file in " + ", ".join(folders) + "; using the built-in image")
    return image_from_embedded(STJUDE_LOGO_B64, "St. Jude")


def find_linux_logo(extra_dirs):
    """Linux logo: linux.png in the logo folders first, then the icon theme, then known files on disk."""
    here = os.path.dirname(os.path.abspath(__file__))
    for folder in [here, os.path.join(here, "logos")] + list(extra_dirs) + DEFAULT_LOGO_DIRS:
        for name in LINUX_FILE_NAMES:
            path = os.path.join(folder, name)
            if os.path.isfile(path):
                log(f"Linux logo: {path}")
                return image_from_file(path)
    image = image_from_embedded(LINUX_LOGO_B64, "Linux")
    if image is not None:
        return image
    theme = Gtk.IconTheme.get_default()
    for name in LINUX_THEME_NAMES:
        if theme.has_icon(name):
            info = theme.lookup_icon(name, LOGO_HEIGHT, 0)
            path = info.get_filename() if info else None
            log(f"Linux logo: theme icon '{name}'" + (f" -> {path}" if path else ""))
            try:
                return Gtk.Image.new_from_pixbuf(theme.load_icon(name, LOGO_HEIGHT, 0))
            except Exception as err:
                log(f"theme icon '{name}' would not load: {err}")
    for pattern in LINUX_FILE_GLOBS:
        for path in sorted(glob.glob(pattern)):
            image = image_from_file(path)
            if image is not None:
                log(f"Linux logo: file {path}")
                return image
    log("Linux logo NOT FOUND; put linux.png in the logo folder. Tried file names "
        + ", ".join(LINUX_FILE_NAMES) + ", theme names " + ", ".join(LINUX_THEME_NAMES)
        + " and file patterns " + ", ".join(LINUX_FILE_GLOBS))
    return None


def find_autofill_script(explicit):
    """Path of autofill_intune_portal.py: the explicit path, else next to this file, else the default folders."""
    if explicit:
        if os.path.isfile(explicit):
            log(f"autofill script: {explicit}")
            return explicit
        log(f"autofill script NOT FOUND at the path given: {explicit}")
        return None
    here = os.path.dirname(os.path.abspath(__file__))
    folders = [here] + DEFAULT_AUTOFILL_DIRS
    for folder in folders:
        path = os.path.join(folder, AUTOFILL_NAME)
        if os.path.isfile(path):
            log(f"autofill script: {path}")
            return path
    log(f"autofill script {AUTOFILL_NAME} NOT FOUND in " + ", ".join(folders))
    return None


def looks_like_upn(value):
    """user@domain, printable ASCII, no spaces: the form the autofill script accepts."""
    return (
        0 < len(value) <= 256 and value.count("@") == 1
        and not value.startswith("@") and not value.endswith("@")
        and all("!" <= char <= "~" for char in value)
    )


def atspi_available():
    """True when the AT-SPI bindings the autofill script needs for --sign-in can be loaded."""
    try:
        gi.require_version("Atspi", "2.0")
        from gi.repository import Atspi  # noqa: F401
    except (ImportError, ValueError):
        return False
    return True


def build_launch_command(args, upn, portal_ok=None, atspi_ok=None):
    """Command run after OK.

    None (nothing), --launch if given, else the autofill script, else plain intune-portal.
    The autofill script exits without starting the portal when its own checks fail, so
    they are repeated here and the popup falls back instead of leaving the user with
    nothing: the account name is not user@domain, the portal is not at its fixed path.
    A missing AT-SPI binding only drops --sign-in; the UPN is still filled in.
    portal_ok and atspi_ok exist for tests.
    """
    if args.no_launch:
        return None
    if args.launch:
        return shlex.split(args.launch)
    script = find_autofill_script(args.autofill_script)
    if script is None:
        log("falling back to plain intune-portal; paste the copied UPN by hand")
        return ["intune-portal"]
    if not looks_like_upn(upn):
        log(f"account name '{upn}' is not user@domain, so it cannot be autofilled; "
            "falling back to plain intune-portal")
        return ["intune-portal"]
    if portal_ok is None:
        portal_ok = os.access(AUTOFILL_PORTAL, os.X_OK)
    if not portal_ok:
        log(f"{AUTOFILL_PORTAL} is not executable, which the autofill script requires; "
            "falling back to plain intune-portal")
        return ["intune-portal"]
    # The interpreter running this popup already loaded GTK 3, so it is the one with python3-gi.
    command = [sys.executable, script]
    if not args.no_sign_in:
        if atspi_ok is None:
            atspi_ok = atspi_available()
        if atspi_ok:
            command.append("--sign-in")
        else:
            log("AT-SPI bindings (gir1.2-atspi-2.0) not available; autofilling the UPN "
                "without clicking Sign in")
    return command


class Welcome(Gtk.Window):
    def __init__(self, upn, launch_command, logo_dirs):
        super().__init__(title=TITLE)
        self.upn = upn
        self.launch_command = launch_command
        self.accepted = False
        self.set_default_size(520, -1)
        self.set_position(Gtk.WindowPosition.CENTER)
        self.set_resizable(False)
        self.connect("destroy", self.on_destroy)

        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=16)
        box.set_border_width(28)
        self.add(box)

        logos = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=32)
        logos.set_halign(Gtk.Align.CENTER)
        for image in (find_stjude_logo(logo_dirs), find_linux_logo(logo_dirs)):
            if image is not None:
                logos.pack_start(image, False, False, 0)
        box.pack_start(logos, False, False, 0)

        headline = Gtk.Label()
        headline.set_markup(f"<span size='x-large' weight='bold'>{HEADLINE}</span>")
        box.pack_start(headline, False, False, 0)

        body = Gtk.Label(label=BODY)
        body.set_line_wrap(True)
        body.set_justify(Gtk.Justification.CENTER)
        box.pack_start(body, False, False, 0)

        upn_label = Gtk.Label()
        upn_label.set_markup(f"Your sign-in name:  <b>{GLib.markup_escape_text(upn)}</b>")
        upn_label.set_selectable(True)
        box.pack_start(upn_label, False, False, 0)

        ok = Gtk.Button(label="OK")
        ok.get_style_context().add_class("suggested-action")
        ok.set_halign(Gtk.Align.CENTER)
        ok.set_size_request(140, -1)
        ok.connect("clicked", self.on_ok)
        box.pack_start(ok, False, False, 0)
        self.set_focus(ok)

    def on_ok(self, _button):
        # Set the clipboard while this window still has focus (Wayland requires it),
        # then hide the window but keep the process alive so the clipboard survives.
        clipboard = Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD)
        clipboard.set_text(self.upn, -1)
        self.accepted = True
        self.hide()
        if not self.launch_command:
            Gtk.main_quit()
            return
        try:
            process = subprocess.Popen(self.launch_command)
        except OSError as err:
            log(f"could not start {self.launch_command[0]}: {err}")
            Gtk.main_quit()
            return
        log(f"started {' '.join(self.launch_command)} (pid {process.pid}); holding the clipboard until it exits")
        GLib.child_watch_add(GLib.PRIORITY_DEFAULT, process.pid, lambda *_: Gtk.main_quit())

    def on_destroy(self, _window):
        # Closing the window without OK ends the process; after OK the hidden window is kept.
        if not self.accepted:
            Gtk.main_quit()


def main():
    parser = argparse.ArgumentParser(description="St. Jude welcome popup")
    parser.add_argument("--no-launch", action="store_true", help="show the popup only, start nothing after OK")
    parser.add_argument("--launch", default=None, help="command to start after OK, instead of the autofill script")
    parser.add_argument("--autofill-script", default=None, help=f"path to {AUTOFILL_NAME}")
    parser.add_argument("--no-sign-in", action="store_true", help="autofill the UPN but do not click Sign in")
    parser.add_argument("--logo-dir", action="append", default=[], help="extra folder to search for stjude.png")
    args = parser.parse_args()

    upn = os.environ.get("USER") or getpass.getuser()
    command = build_launch_command(args, upn)
    window = Welcome(upn, command, args.logo_dir)
    window.show_all()
    Gtk.main()
    return 0 if window.accepted else 1


if __name__ == "__main__":
    sys.exit(main())
EOF_POPUP
	put 0755 "$APP_DIR/autofill_intune_portal.py" <<'EOF_AUTOFILL'
#!/usr/bin/env python3
"""Generated by build_single_file.py; edit run_portal.py, not this file.

Contains a zlib-compressed, base64-encoded native LD_PRELOAD library, extracted at runtime.
This is a single-file distribution, not a pure-Python implementation.
"""

import argparse
import base64
import binascii
from contextlib import contextmanager
import hashlib
import os
from pathlib import Path
import pwd
import re
import subprocess
import sys
import tempfile
import time


PORTAL = "/opt/microsoft/intune/bin/intune-portal"
LIBRARY = Path(__file__).resolve().parent / "libintune-broker-hint.so"
EMBEDDED_LIBRARY = (
    "eNrtXHt0U8eZv3rYCBtkQ6zGkAeKLYMdg7AAp4bYwTI2XHMEccBOSAkRsnRtC2RJ0b0X7IQmZg1ZhHFK2iaH5qS7"
    "7CbZpj3ds2ma00KWJSa8sml68thTdrvNEnaTEDkOhKbbYPLg7vfNnbFHwpfkdPevroYjf3d+873mm+/OzBVz9VCT"
    "b7nZZBJYsQi3CeM1QaintNjLYzVCPvydKcwgvFbBuBRek06FQp2gXA5eOCmeQZ+Zkk55OWKviuIZdCg3nfJyCO2q"
    "1eu7fOm0z6LTfZZ0OTOV20fl9vnS6XOmdGqj4lb6edas1zOpS0in1gy5/bfo9UyaGS5mb+37SuhPkWuhcn2LaBwy"
    "6D1COmV+3gFyucLXLzScwhpqz2gceizp1MTZLSL5KQgrVrcJv/3v2+OfP19ctULM/+F7BZvenWm9O4+NVzU33rTD"
    "JI0RH5xVP+lqfpaBgekT4HbTxPjvzBPjcQP+9cLE+FkD/oMG/IXcWPLlQQN/3jTQ/7cG+ncZ4J8Y6G8xwIutE+Oq"
    "gT8BA/4OA/23G4zXYwb4NgO77xj0N2jA/z0D/JiBnmIDf6oN+mUyGN9ZBvwLDPT/xIB/mgH/rwxws4Gexw3wtQbx"
    "mW2AOwzwBwz8aTOIc62Bnn8w0CMY8Lcb8M81GJcjBnE4ZqC/2SDPl8OnZAL8AwN/YgZxuIRjPAH+BPEnX9hTptfz"
    "2Gzo93d2x6J+WQkkFL9f8De3rvKHpITUGZYVKdG6alkkFpVaA+0RSW+buMUf7An4O8LRQCR8vySEInJvt7BJBr2x"
    "9k1SUPGHZb/SG5fSsEAiEej1R6Rop9I1QUOnBGKhnrQWxPRLQVYSwYAsBbvjV3BAUzjaiZrTmiihBmUFepkAzzvi"
    "wK10+INdmwWQlqJbdCkltlmKSgl/VNqaDsQDCVnySz3pKBoGhbFEms24qqSzdSQkCX3PdG7cb6Fb6sZehdpV2R+M"
    "RaPQHMYRkqIh/9aw0gVDEI/0+gNQbY/EgpuFuNKVkAIhfywalHQxmTmDCmRFB7slWQ50SjgW3ZLSFQv5g4FIJL2t"
    "KyDD6MsKjCQavbIxHoDYXYHK4U4QUBNSehN2KpDolK9EZSkRDkQmwqMwLFcMwBXRxg52RAKgeoIRJkORnjiog4aX"
    "h5WYn1Rpxkg9itANMYkFIS9wGOK9JC38fpJtCqmk+Yx6DYOpRhNSRzoUiMdxGCcOSjSmD216i2zYQsKrQh/IzXul"
    "lFEbkYNebvVD4kuJAOTXFgm5u2KJ8P0TDLz8pwjQIcbYBYKbMXT+jkA4IkTC7cg7z+OWY+6FWMUhmBfEajVWydUt"
    "gq+5obGhba3f418orFx7++pl/iq3Z5GwAvBl/gXuheOX41cLQMMYg3sR2RdaYA+Jnxyyh8yBf1byL4cguYQyDPnM"
    "5PlExyxcG0pMIn91DivUcggH8pnGlhWTkLCO79Oe+v2lSajtCet4+3au3TqMK6lV+Luxdquw1zq+b37h0cdhOztJ"
    "+BnFisLhqbjDPUTr6szwZNwdn6B1ZQbWzcJb1vT9Ndv3X6CL2N4M/Dm2uLWk46wurtZpLrc3J80cbubwdRxu4fCN"
    "HM4/P3ZxeA6/n+Zw/rmjh8P5jX0fh9v4fS2HT+bwvRyex+H7ODyfw/dz+BQOf5bDp3L4cxxu5/ADHF7A4UMcXsjh"
    "r3A4v76/weH8fuDfOPwaDj/D4UUcnuJwB4df4PBvcPgoh1+btjEfx4s52MbhM/jnGQ6fye+bOfw6Dndy+PUcXs7h"
    "N3B4FYffyOE1HD6L/96Dw/n9nsjhN/H5z+H8/m0dh5fy+c/hLj7/ObyMz38On83nP4fP4fOfw8v5/OfwCj7/Ofxm"
    "Pv85vJLPfw6fy+c/h8/j85/D3Xz+c/h8Pv85vIrPfw738PnP4Qv4/OfwhXz+c/giIVuyJVuyJVuyJVuyJVuyJVuy"
    "5c+//KHgxs/E/o9s4kDONHj+EncOKWbtDbH/mO0oadeqXwVYK3sN/hbMqif8WtkjUOsomNUIAoN1R1BuMOdFJItH"
    "FQeomu3WVU3WzhTM6kM9RykF/kcJf/VuJBWXxeQF8cj5peKRUYtoOiG+eVkpAgVTqS827Yxuh8mj/b66VfioqFa2"
    "if11ZrwUk+8rU8SBOjdUUndrmpYKwZ8TOWVQN20A2TT54a3QKCZHD14j9An1u6sG77zY99m1W/PFgqfelHNEbWjk"
    "w6OidnL3pB1DSlFtiVJYe4/68e4VJsAASY28Sy4OkO4UNJ08SmI4WP0zuyC0iCdPalgcpRiCZM5PgXzrqLf1MH6Z"
    "1eY5t1ZMfq45zsMjM/Ruvph8R3PcgZyLj8tNUBOT5zWHbR6KnkydAD07hwp2ftcEde34yJuHraSvIPP3uoLppPIG"
    "VHwDG22rdr6nTvIMDXcCf/PA9a7mgYirEBz7BTi2aiDkKibcf0FEC3YcIqNRXWanKjdR/Gkdv5bhayi+R8enMnyJ"
    "7kIPYDaGzdaxEGC5DJuuYy2AmRh2uZJgtYCNTqXYhzpWDth5hp3SsSLAzjLsZYKpcXHnOWWz51Mx+bHm+Csdu+dw"
    "LgkQIHt0yXxSmQUujFxHowf1mN44lVR0uyM3khEiSIvefCOp/HwuyUS1EGqpRZfJiOz4LtAD+PXn+g3ee45Cvj6G"
    "XMlLh80kSA4fOjtQ4xnSyhZCCw46JP5qQDXHv9+sp3YJiN1LxH5LxNaDXNG43OfgxPqj3ru8L2GWeu/0tnlbmzzv"
    "ta2Fu7VcTC5yiclWl01M+lyFqaovIZ8He0ypOXiRPN5X8+2CHU+aSHdSCwBrTh5Hk8s1x7ZKRI9iraYx+SHkG2Ra"
    "xYeaYz1pIGzf0PNBj8INJArVlTT6x8B77yHM8OFbwYAPDDz/hab11SxRTxEXnv4CXTgJFlM/+AItn9gt1Jao033J"
    "i6kf6QCGUx35Uf+Zdzxv1a5XRO/uXLivgrVzFX+t86GiWttDOc3aiZFUf2pyc8FTJ+VPRlYAb+0GdXjkNlDlQlX3"
    "oBkcig3gim8wroEE0aP+x/BKgFBgvWrVXh45C4L/pb2qngYO0pdpOAADta5ko6tYc/xjhSAshiv1m9Ao6tjrFcjR"
    "CjfMAMb5pOb4TQVJsGvEgUaXzasd8yXL8bLQl6wiOh030/g8XYFBuZj64eckDND3uaoN5ovhjZAytTAs64AOvwh/"
    "YI4tb0yewQzybvDe6/WTecR7V5Pnn/XRhqFO/gEyn6ja/tEBkp7bYMwH6+4FczD8hSHfQG0Zfr3nSx5yPQu0Ofm6"
    "D1Iirjl+h33or6vEL/NUL+TaJxUkNd/NEwQ9TUmeOb4H8KqdmnIttJnyyS0+Ix8VwhwWA9Wec8P1uUTSpbd+M592"
    "1VOuTwyxHILfxvBLFL9Lx5sYfpDiSwletyof74bX5qDTmBJKK4l0ZTmyHxEH678U674EP7fWet7yDHl3L8odfPCd"
    "+j5tw9bK+r7L9WoxyjjFwfs0cfEJcH/nW+r0F/GehAlcXHxE/TUipdBx9AfcP5fR8ScAHv65lfhYyHzMIT6q08A/"
    "/Lo/dROk2fAjhMnnWudteVHG7x0/3SR4D8j6XCwONrp6WjxDm2Tf4B4XrjGa4645GPtjTnDwF0Rtxxyi9sekMg1b"
    "IdFq8D543AeTdJdHw5HtEWEU+4jaQ65dlO6ldB+l+8loQ8qZ55AwJvP0+7YO/59g6/Uv1RMPvk1tYJAgUoN1u4At"
    "tRYyCWdMxRUfPmjBSGxzFR+eRiQq59D6YJvJh6vQSjIyx1DBTFAQRwXTQQGsMgU7XoVADv/STEU0R53ewX8lc6wv"
    "+YHmyJ9Npo/jIkSF9GHw+6RP4DsE/A7UNgu0aa8ok0F7C9RHNouDrS5cTxbmUSV2olY5jVZ6iG7N8XwZwV4VB2iQ"
    "IHn/qW/pA+oBNLWfmtqnr1YetPPLzzQNYlHUP2ragiNbhuAKAIf/aNJ70IMifbrI5clo5fuzSXRL88jsUKS+3r/N"
    "VWSCSWKADtFOTUXHXej4IrLuaI5rdddSjElzPEMQ9RT0JnXxIi4eCnpwA3pw9hJ4IJNJ9KLm+JVLH7EqDPgNwFOJ"
    "PH9zCSeKba4qoWCHCKzDNdTjKs+nmuMDKlOPt8Jruoc3iAM79CQZeIFEwVeRWlVxHtnKRypXwXyP/W2+eMpneYEM"
    "jOZIudAHxVWOOzbYyWFvRibBRVWebqwepZ3NgxG3SXPsdumgE0FRc9wPdWJaTL4szhgSLRGX2H8mXzT9RqyMuMpF"
    "03EyQ/4L8fUk9s4OvYtAlFNHRzVtJCwmh33JT0jOPUh0K6gblqaTDSesVeDf/lIiikYEmIKhCRKIjNLDeguKgI+w"
    "iqmluoJyXYHPBEoDpex+w7hpjrCLZtdGvIB9UQ1N4lQpNoRccZLiegZNdeuTn5eQ6h5C6tbkovULpWN3iBvmmUdd"
    "hPOoLX2eWeDCCfY9pZ7YDIHMSDUm+rpNwkFZv1u85OIwmVHodOIDCrP4l8D+rbthXP56pBy9BOgnJYIAa1MhVm2+"
    "5CUxeVpzNJHoHh9+jG0QnyR9+SB5AubjEortH8dWlVLstXHsxyWkb7Xgf2ol5Coz4EueRXua44zOC3bg/ijRd2ak"
    "U3+pW0AlkVIa3AdK9DQBj0dvwssdZIEKiZVWsmIpuZpjBfJsP6avbCluJeSeS8aeRLIlW7Ll/7p8/dNlgWAwpkaV"
    "5pDQFeuWvGM1aAxExqtjbFJUCXeEpYSgylKCq0ZineGovyscVfRLEa9Cse4AQ/VrAlNlAlyrUWleeyK2WUrMQ64l"
    "zjI5T2he3dq2uskvAvU3NntXrL59bWvzsrXC3AklgoFoNKY4E5Ici2yRnPQAkhO77OxQoyQAeUJbFI8yOpXYhIxC"
    "LNHpxsN7IUnerMTi7sYGVXY34Rk79/JAOCJhBO5TwwmpFY+oNY+fk4r0CsFYt7s7HEzE5FiH4g6TmCi97gbipMeo"
    "uZ02z4f2+WPt81n7fNbOB6OtZfWEIQDc2R2W5XC00xlLOMPRLYFIOHQrdPU+VZIVJ0ShKxDtlEJ5gizLAsj3xCEz"
    "pJCTHulyyl2BuISy3ZISCAWUwK3jQgJTI/UEIUIQsfD9GL7usMJz4SkuJzk9mXCSU3bk5Jizg4SPZ6TuoTU1Kqvx"
    "eCyBrhB5aopnx4NoLYFEADyTErJA+znXGVLjkTAYkeZyfXamc/N6MGGjgPP2x3Q4WWua5e72cKcagxxhrc7NUu9E"
    "OqHDeEaz1xmH7IIBTBuFcXapJ4yHLzud9A5AtrRzdk4cT14CR1aKBmMhlLoylGxkrhrvEuZlyZKr3UDkLGlCDSoT"
    "DEKeEAiFYIzG+gv3EXdY0KnrY4KCYLrOciu+W4JnrvaPaFoP0OeA4g629yNNw73BPqCvAT0G9AzQs0BHsX5e01yw"
    "H34fKO6LZ32saeuATvm9pj1ND6exs02m+9cIpp5C03VTJtn2mvQzN3huyAm2yPkqe+Fye/HKgvyttj5h6czFNy90"
    "lTD5RvjYGB8teI1+HwR8FofF0S/A2JkYlN8Bn7cBIwp99sI2u42cyXkS+wL4afS1wV64xwwuPGxZZnf2Wy2vm+zF"
    "XnthA/Ci3lcwDuc0jZ05Qt/fhs8zgC1BAHj7zVKe3bYm3wsyIkBfwOclaD9H9X/HLNqLH7E02J2D1gZ7+Z6cRnvV"
    "w7lee03/pEb7RssrJnsNIF57OXA02IsbdOt6n/DhYyPEl5wXX466mtJ1ecd03WG/YLJsN9lHTc32PvPt9l3mRvte"
    "8xpEnVZA7wZ0NVAvIOZ3DWyyYqVxxS/n8L0f2FgPIWbJLt3Zki3Zki1/FoWdR2fnz9nZ8oQ1vb49o76X1sfOYFN5"
    "dvZ6H12I2Vljdg6enSVmaw07c8zOw1+f0f7Hyxq+aiW8QQ+3s7PpNsrAzqSP0nZ2hvw09Y+dHWdnodn6laLnUNnZ"
    "9dTUdLvl1NDkDPnLmu7POsqv0TrTe4HWz9LAXMpoz5b/X4W9r35Foe91rFi2bImzvK0dnjVUp6favcBdNc9zi0rq"
    "ngqKCIJb7oKtvxJoF9zwJCC5O6Oqu10NR0LzwiGB1LoCcpfgDvVG8dU/QpWE3rIFHrPwDSG+4oe2hBQJIKPgDkfD"
    "iuCORxR3ZwwuFHwPy90BKDDF8FlTcEtd/g58ZvN3hRLjNc6beCIWlxJKr65Nf4dQV8KuwVQAHqMFNILGACGq2+GB"
    "1w3P2N3wWPa/jnc+vafZuzBG7//z+1y+4DsKn8I9y+TZvPNGhrwlY55ipZz6YM6YlxgtzBm3a+Lk2fxSRXWbM+Y5"
    "Rk9nOGzKsF9D5yQmz+YhRiMZ/pszaBOd41idzXOM7uXiZpmg/620zZwxrzLK5tXM+LH+3ytwvyHArSuMXvcV4/dm"
    "hrzTmU4LM/gLM2goQ77KmU6/Sr47Q77emU7vnDKxPCtyhjxbRxmd+hX976XyY+9iZPxOx0MG+TO2ztNrNn5Gv0th"
    "ZP87GfJnFqXTQxkJm5k/P8i4f41+T8NI/qeC/p6XJWPfwX73wmYgzyh+71HAybN9yd6vKX9MSH/nbux3S6g8+70S"
    "a4Ycy4MuGj8mz977E2+jcTBd3f6vM+TZPie1NP0+M5I/lSHP1in2gzS2r4j/2xQbu7/Z+4z1V7fPyn9S+1WZfFR+"
    "tnD1/DUZ7LXcVP5D4erz5/8A49kR2Q=="
)
EMBEDDED_SHA256 = "6e557d0853898707fd2bacf930db2d19185706eb17b7dbdbac61ec3971c2eb9f"


class AutofillError(Exception):
    pass


def valid_upn(value):
    if (
        len(value) > 256 or value.count("@") != 1
        or value.startswith("@") or value.endswith("@")
        or re.fullmatch(r"[!-~]+", value) is None
    ):
        raise AutofillError("The Linux account name must be a printable ASCII user@domain UPN without whitespace.")
    return value


def load_atspi():
    try:
        import gi

        gi.require_version("Atspi", "2.0")
        from gi.repository import Atspi, GLib
    except (ImportError, ValueError) as exc:
        raise AutofillError(
            "Automatic Sign in requires python3-gi and gir1.2-atspi-2.0 for /usr/bin/python3."
        ) from exc
    return Atspi, GLib


@contextmanager
def hint_library():
    if EMBEDDED_LIBRARY is None:
        if not LIBRARY.is_file():
            raise AutofillError(f"Shim is not built: {LIBRARY}. Run make first.")
        yield LIBRARY
        return
    try:
        import zlib
    except ImportError as exc:
        raise AutofillError("The single-file launcher requires Python's standard-library zlib support.") from exc
    try:
        compressed = base64.b64decode(EMBEDDED_LIBRARY, validate=True)
    except (ValueError, binascii.Error) as exc:
        raise AutofillError("Embedded native library is not valid base64.") from exc
    try:
        binary = zlib.decompress(compressed)
    except zlib.error as exc:
        raise AutofillError("Embedded native library has invalid or incomplete zlib data.") from exc
    if hashlib.sha256(binary).hexdigest() != EMBEDDED_SHA256:
        raise AutofillError("Embedded native library checksum mismatch.")
    with tempfile.TemporaryDirectory(prefix="intune-broker-hint-") as directory:
        library = Path(directory) / "libintune-broker-hint.so"
        with library.open("xb") as file:
            os.fchmod(file.fileno(), 0o600)
            file.write(binary)
        print(f"intune-broker-hint: extracted native library to {library}", file=sys.stderr)
        yield library


def click_sign_in(process, atspi):
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise AutofillError(
                "The launched portal exited before Sign in appeared. Close any existing Intune instance and retry."
            )
        desktop = atspi.get_desktop(0)
        buttons = []
        for index in range(desktop.get_child_count()):
            app = desktop.get_child_at_index(index)
            if app is None or app.get_process_id() != process.pid:
                continue
            stack = [app]
            visited = 0
            while stack:
                node = stack.pop()
                visited += 1
                if visited > 1000:
                    raise AutofillError("Intune accessibility tree exceeds the inspection limit.")
                if node.get_role() == atspi.Role.PUSH_BUTTON and node.get_name() == "Sign in":
                    states = node.get_state_set()
                    if states is not None and all(
                        states.contains(state) for state in (
                            atspi.StateType.SHOWING, atspi.StateType.VISIBLE,
                            atspi.StateType.ENABLED, atspi.StateType.SENSITIVE,
                        )
                    ):
                        buttons.append(node)
                for child_index in range(node.get_child_count()):
                    child = node.get_child_at_index(child_index)
                    if child is not None:
                        stack.append(child)
        if len(buttons) > 1:
            raise AutofillError("Multiple Intune Sign in buttons found; refusing to choose.")
        if buttons:
            action = buttons[0].get_action_iface()
            if action is None or action.get_n_actions() != 1 or not action.do_action(0):
                raise AutofillError("Cannot activate the Intune Sign in button.")
            print("intune-broker-hint: clicked Intune Sign in", file=sys.stderr)
            return
        time.sleep(0.25)
    raise AutofillError(
        "Timed out waiting for Intune Sign in. Check desktop accessibility and the English button label."
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--diagnostics", action="store_true", help="report matching requests and skip reasons")
    parser.add_argument(
        "--sign-in", action="store_true",
        help="click the initial Intune Sign in button once using desktop accessibility",
    )
    args = parser.parse_args()
    try:
        upn = valid_upn(pwd.getpwuid(os.getuid()).pw_name)
        if not os.access(PORTAL, os.X_OK):
            raise AutofillError(f"Intune portal is not executable: {PORTAL}")
        if args.sign_in:
            atspi, glib = load_atspi()
            atspi.set_timeout(1000, 1000)
        with hint_library() as library:
            if any(c in str(library) for c in " :\t\n"):
                raise AutofillError("The shim path must not contain spaces, colons, or tabs.")
            env = os.environ.copy()
            env["INTUNE_HINT_UPN"] = upn
            env["LD_PRELOAD"] = str(library) + (":" + env["LD_PRELOAD"] if env.get("LD_PRELOAD") else "")
            if args.diagnostics:
                env["INTUNE_HINT_DIAGNOSTICS"] = "1"
            else:
                env.pop("INTUNE_HINT_DIAGNOSTICS", None)
            if not args.sign_in and EMBEDDED_LIBRARY is None:
                os.execve(PORTAL, [PORTAL], env)
                return 0
            process = subprocess.Popen([PORTAL], env=env)
            try:
                if args.sign_in:
                    try:
                        click_sign_in(process, atspi)
                    except (AutofillError, glib.Error) as exc:
                        print(
                            f"intune-broker-hint: automatic Sign in failed: {exc}. "
                            "Any running portal is left open for manual use.",
                            file=sys.stderr,
                        )
                        if EMBEDDED_LIBRARY is not None:
                            print(
                                "intune-broker-hint: waiting for portal exit before temporary-library cleanup",
                                file=sys.stderr,
                            )
                        return 1
                return process.wait()
            finally:
                if EMBEDDED_LIBRARY is not None and process.poll() is None:
                    process.wait()
    except (AutofillError, KeyError, OSError) as exc:
        print(f"intune-broker-hint: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
EOF_AUTOFILL
	put 0644 "$AUTOSTART_PATH" <<'EOF_DESKTOP'
[Desktop Entry]
Type=Application
Name=Microsoft Intune enrollment
Comment=Opens the Intune app so the signed-in user can enroll this device
Exec=/opt/provisioning/bin/intune-autostart.sh
Terminal=false
NoDisplay=true
X-GNOME-Autostart-enabled=true
X-GNOME-Autostart-Delay=10
EOF_DESKTOP
}

main() {
	[[ -n "$ROOT" || $EUID -eq 0 ]] || die "run as root"
	configure_microsoft_repos
	retry "$INTUNE_INSTALL_TRIES" "$INTUNE_INSTALL_DELAY" try_install_microsoft_apps \
		|| die "Intune install failed after $INTUNE_INSTALL_TRIES tries"
	hold_intune_packages
	log_microsoft_versions
	warn_if_apt_update_breaks
	# Not fatal: without these the wrapper opens the Intune app directly.
	ensure_packages_installed "${POPUP_PACKAGES[@]}" \
		|| warn "popup dependencies not installed; the app will open directly at login"
	install_login_files
	log "done; the popup appears at the next desktop login"
}

main "$@"