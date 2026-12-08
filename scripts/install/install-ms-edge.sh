#!/bin/bash
# Landscape script: Microsoft Edge. Run as root, time limit 1800 s. Safe to run again.
#
# Ubuntu 24.04 / 26.04, amd64. Exits non-zero on failure so the Landscape
# activity shows it. GENERATED from the v19 provisioning sources.
#
# Also makes Edge the default browser, pins it to the dock and
# unpins Firefox (Firefox stays installed).
#
# Microsoft's signing keys are downloaded here and accepted only when every
# fingerprint is on the allow-list below.
#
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

log() { printf '%s [edge] %s\n' "$(date -Is)" "$*"; }
warn() { log "WARN: $*" >&2; }
die() { log "ERROR: $*" >&2; exit 1; }
apt_get() { DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=900 "$@" </dev/null; }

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
MICROSOFT_PACKAGES=(microsoft-edge-stable)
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
	command -v curl >/dev/null && command -v gpg >/dev/null \
		|| { apt_get update && apt_get install -y curl gpg ca-certificates; }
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

########################################################
# Edge defaults: default browser and dock
# Needs log, warn, die, apt_get and put from the host script.
########################################################

EDGE_DESKTOP_ID=microsoft-edge.desktop
EDGE_DESKTOP_FILE=/usr/share/applications/microsoft-edge.desktop
EDGE_EXECUTABLE=/usr/bin/microsoft-edge-stable
# Machine-wide default browser, read by every desktop session.
MIME_DEFAULTS_FILES=(
	/etc/xdg/mimeapps.list
	/etc/xdg/ubuntu-mimeapps.list
	/etc/xdg/gnome-mimeapps.list
)
BROWSER_MIME_TYPES=(
	x-scheme-handler/http
	x-scheme-handler/https
	text/html
	application/xhtml+xml
)
# Machine-wide dock default, compiled by "dconf update".
DCONF_DEFAULTS_FILE=/etc/dconf/db/local.d/90-provisioning-edge
DCONF_PROFILE_FILE=/etc/dconf/profile/user
DOCK_SCHEMA=org.gnome.shell
DOCK_KEY=favorite-apps
DOCK_DCONF_PATH=/org/gnome/shell/favorite-apps

# Print a dock favorites list with Edge in and Firefox out.
# Args: the list as gsettings prints it, for example
#   ['a.desktop', 'firefox_firefox.desktop'] or @as [].
# Edge takes the first slot held by Firefox or by Edge. With
# neither present it goes first. Duplicates are dropped, so
# running it on its own output changes nothing.
# Pure: no files, no side effects.
dock_favorites_with_edge() {
	local list=$1 item joined="" placed=false seen=" "
	local -a items out=()
	list=${list#@as }
	list=${list#\[}
	list=${list%\]}
	IFS=, read -ra items <<<"$list"
	for item in "${items[@]}"; do
		item=${item//\'/}
		item=${item//[[:space:]]/}
		[[ -n "$item" ]] || continue
		if [[ "${item,,}" == *firefox* || "$item" == "$EDGE_DESKTOP_ID" ]]; then
			if [[ "$placed" == false ]]; then
				out+=("$EDGE_DESKTOP_ID")
				placed=true
			fi
			continue
		fi
		if [[ "$seen" != *" $item "* ]]; then
			out+=("$item")
			seen+="$item "
		fi
	done
	if [[ "$placed" == false ]]; then
		out=("$EDGE_DESKTOP_ID" "${out[@]}")
	fi
	for item in "${out[@]}"; do
		joined+="${joined:+, }'$item'"
	done
	printf '[%s]\n' "$joined"
}

# Print a mimeapps.list with Edge as the default browser.
# Args: none. The current file content comes from stdin
# (empty is fine). Old browser lines in the
# [Default Applications] section are dropped and replaced.
# Other sections and other keys are kept as they are.
# Pure: no files, no side effects.
mimeapps_with_edge() {
	awk -v desktop="$EDGE_DESKTOP_ID" \
		-v types="${BROWSER_MIME_TYPES[*]}" '
		BEGIN {
			n = split(types, t, " ")
			for (i = 1; i <= n; i++) mine[t[i]] = 1
		}
		function emit(   i) {
			for (i = 1; i <= n; i++) print t[i] "=" desktop ";"
			done = 1
		}
		/^\[.*\][[:space:]]*$/ {
			insec = ($0 ~ /^\[Default Applications\][[:space:]]*$/)
			print
			if (insec && !done) emit()
			next
		}
		insec {
			key = $0
			sub(/=.*/, "", key)
			gsub(/[[:space:]]/, "", key)
			if (key in mine) next
		}
		{ print }
		END {
			if (!done) {
				if (NR > 0) print ""
				print "[Default Applications]"
				emit()
			}
		}'
}

# Rewrite one mimeapps.list so Edge is the default browser.
# Args: absolute path, which is created if missing.
# Side effects: writes the file under $ROOT.
rewrite_mimeapps_file() {
	local file=$1 current="" updated
	if [[ -f "$ROOT$file" ]]; then
		current=$(<"$ROOT$file")
	fi
	updated=$(printf '%s' "$current" | mimeapps_with_edge) \
		|| die "edge: could not build $file"
	printf '%s\n' "$updated" | put 0644 "$file"
}

# Make Edge the default browser for the whole machine.
# Args: none. Side effects: writes the files in
# MIME_DEFAULTS_FILES.
write_mime_defaults() {
	local file
	for file in "${MIME_DEFAULTS_FILES[@]}"; do
		rewrite_mimeapps_file "$file"
	done
}

# Point x-www-browser and gnome-www-browser at Edge.
# Args: none. Never fails the stage: these only matter to
# programs that run "sensible-browser" or "x-www-browser".
# Side effects: update-alternatives.
set_browser_alternatives() {
	local name
	if [[ ! -x "$ROOT$EDGE_EXECUTABLE" ]] \
		|| ! command -v update-alternatives >/dev/null; then
		warn "edge: cannot set the browser alternatives"
		return 0
	fi
	for name in x-www-browser gnome-www-browser; do
		update-alternatives --install "/usr/bin/$name" "$name" \
			"$EDGE_EXECUTABLE" 200 \
			&& update-alternatives --set "$name" "$EDGE_EXECUTABLE" \
			|| warn "edge: could not set the $name alternative"
	done
	return 0
}

# Make sure the "user" dconf profile reads the local database.
# Args: none. Creates the profile when it is missing and
# appends one line when the line is absent. Never removes.
ensure_dconf_profile() {
	local profile="$ROOT$DCONF_PROFILE_FILE" prefix=""
	if [[ ! -f "$profile" ]]; then
		printf 'user-db:user\nsystem-db:local\n' \
			| put 0644 "$DCONF_PROFILE_FILE"
		return 0
	fi
	if grep -qx 'system-db:local' "$profile"; then
		return 0
	fi
	# A file with no final newline would glue the new line on.
	if [[ -n "$(tail -c1 "$profile")" ]]; then
		prefix=$'\n'
	fi
	printf '%ssystem-db:local\n' "$prefix" >>"$profile"
}

# Install the dconf command line tool when it is missing.
# Args: none. It provides "dconf update".
ensure_dconf_cli() {
	if command -v dconf >/dev/null; then
		return 0
	fi
	apt_get update && apt_get install -y dconf-cli \
		|| die "edge: could not install dconf-cli"
}

# Set the machine-wide dock: Edge pinned, Firefox unpinned.
# Args: none. The new list is built from the current default
# list, so the other pinned apps stay as Ubuntu ships them.
# Skipped with a warning when there is no GNOME dock schema,
# for example on a server image.
# Side effects: writes DCONF_DEFAULTS_FILE and the profile,
# then runs "dconf update".
write_dock_defaults() {
	local current updated
	if ! current=$(gsettings get "$DOCK_SCHEMA" "$DOCK_KEY" 2>/dev/null); then
		warn "edge: no GNOME dock settings found; dock left alone"
		return 0
	fi
	updated=$(dock_favorites_with_edge "$current") \
		|| die "edge: could not build the dock list"
	ensure_dconf_cli
	ensure_dconf_profile
	printf '[org/gnome/shell]\n%s=%s\n' "$DOCK_KEY" "$updated" \
		| put 0644 "$DCONF_DEFAULTS_FILE"
	dconf update || die "edge: dconf update failed"
	log "edge: dock default is $updated"
}

# Print "name:home" for each real local account.
# Args: none. UIDs 1000 to 65533 only. authd accounts have
# far higher UIDs and get the machine defaults on login.
list_local_users() {
	getent passwd | awk -F: '
		$3 >= 1000 && $3 <= 65533 && $7 !~ /(nologin|false)$/ {
			print $1 ":" $6
		}'
}

# Run a command as a local user with that user's HOME.
# Args: user, home, command and its arguments.
run_as_user() {
	local user=$1 home=$2
	shift 2
	runuser -u "$user" -- env HOME="$home" "$@"
}

# Give one existing account the same defaults.
# Args: user, home. An account keeps its own browser or dock
# choice in its own files, which beat the machine defaults, so
# the files that exist are updated. Never fails the stage;
# a problem is a warning and the account sees it at next login.
apply_defaults_for_user() {
	local user=$1 home=$2 current updated
	if [[ -f "$ROOT$home/.config/mimeapps.list" ]]; then
		rewrite_mimeapps_file "$home/.config/mimeapps.list" \
			&& chown --reference="$ROOT$home" \
				"$ROOT$home/.config/mimeapps.list" \
			|| warn "edge: browser default not set for $user"
	fi
	[[ -f "$ROOT$home/.config/dconf/user" ]] || return 0
	command -v dconf >/dev/null \
		&& command -v dbus-run-session >/dev/null \
		&& command -v runuser >/dev/null \
		|| { warn "edge: dock not changed for $user"; return 0; }
	current=$(run_as_user "$user" "$home" \
		dconf read "$DOCK_DCONF_PATH" 2>/dev/null) || current=""
	[[ -n "$current" ]] || return 0
	updated=$(dock_favorites_with_edge "$current")
	[[ "$updated" != "$current" ]] || return 0
	run_as_user "$user" "$home" dbus-run-session -- \
		dconf write "$DOCK_DCONF_PATH" "$updated" >/dev/null 2>&1 \
		|| warn "edge: dock not changed for $user"
	return 0
}

# Apply the defaults to every local account that has a home.
# Args: none.
apply_defaults_for_existing_users() {
	local user home
	while IFS=: read -r user home; do
		[[ -d "$ROOT$home" ]] || continue
		apply_defaults_for_user "$user" "$home"
	done < <(list_local_users)
}

# Make Edge the default browser, pin it to the dock and
# unpin Firefox. Firefox stays installed.
# Args: none. Run after Edge is installed.
### WARNING: Not yet checked on a real GNOME session. Check the
### dock and "xdg-settings get default-web-browser" at login.
configure_edge_defaults() {
	[[ -f "$ROOT$EDGE_DESKTOP_FILE" ]] \
		|| die "edge: $EDGE_DESKTOP_FILE is missing after the install"
	write_mime_defaults
	set_browser_alternatives
	write_dock_defaults
	apply_defaults_for_existing_users
	log "edge: default browser and dock are set"
}

main() {
	[[ -n "$ROOT" || $EUID -eq 0 ]] || die "run as root"
	configure_microsoft_repos
	retry "$INTUNE_INSTALL_TRIES" "$INTUNE_INSTALL_DELAY" try_install_microsoft_apps \
		|| die "Edge install failed after $INTUNE_INSTALL_TRIES tries"
	log "microsoft: $(dpkg-query -W -f='${Package} ${Version}' microsoft-edge-stable 2>/dev/null || echo "microsoft-edge-stable not installed")"
	configure_edge_defaults
	warn_if_apt_update_breaks
	log "done"
}

main "$@"