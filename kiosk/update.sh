#!/usr/bin/env bash
# Weekly self-update: switch to the newest release published on GitHub (the
# newest vX.Y.Z tag, never unreleased work on main), re-run the installer if
# that changed anything (so setup changes apply too, not just app files),
# upgrade the Pi's own software (Raspberry Pi OS, Chromium, the kernel), then
# reboot. The reboot happens every week, updates or not, which also clears
# Chromium's memory build-up on a small Pi, and starts whatever was upgraded.
#
# Run as root by klipper-printer-monitor-update.timer (installed by install.sh). To run it now:
#   sudo systemctl start klipper-printer-monitor-update.service
# Log: /var/log/klipper-printer-monitor-update.log
#
# For tests (tests/test_update.sh), KPM_UPDATE_LOG changes the log file,
# KPM_REBOOT_CMD replaces the reboot with another command, and KPM_APT_CMD and
# KPM_DPKG_CMD replace apt-get and dpkg.

set -uo pipefail

# The project folder: this script lives in its kiosk/ folder.
APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Owner of the project folder (GNU stat on the Pi; BSD stat elsewhere).
APP_USER="$(stat -c %U "$APP_DIR" 2>/dev/null || stat -f %Su "$APP_DIR")"
LOG_FILE="${KPM_UPDATE_LOG:-/var/log/klipper-printer-monitor-update.log}"

log() { echo "$(date '+%F %T') $*" >> "$LOG_FILE"; }
# git runs as the folder's owner: as root, it refuses a repo someone else owns.
as_owner() {
  if [ "$(id -u)" -eq 0 ] && [ "$APP_USER" != "root" ]; then
    runuser -u "$APP_USER" -- "$@"
  else
    "$@"
  fi
}

# The newest release: the highest vX.Y.Z tag. Pre-releases like v1.1.0-beta.1
# are left out, so they never reach kiosks.
latest_release() {
  as_owner git tag --list 'v*' --sort=-version:refname \
    | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sed -n 1p
}

# The longest the package upgrade may take, so a stuck download can't hold off
# the reboot (and the kiosk) indefinitely.
UPGRADE_TIMEOUT=30m

# apt-get or dpkg, never stopping to ask anything: no screen, nobody watching.
# A config file someone changed is kept (the package's new one is saved
# beside it); apt waits a while for the lock if apt's daily jobs hold it.
packages() { # apt-get|dpkg, arguments...
  local cmd="$1"
  shift
  if [ "$cmd" = apt-get ]; then
    cmd="${KPM_APT_CMD:-apt-get}"
    set -- -o DPkg::Lock::Timeout=300 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"
  else
    cmd="${KPM_DPKG_CMD:-dpkg}"
    set -- --force-confdef --force-confold "$@"
  fi
  local limit=()
  command -v timeout > /dev/null && limit=(timeout "$UPGRADE_TIMEOUT")
  DEBIAN_FRONTEND=noninteractive "${limit[@]}" "$cmd" "$@" >> "$LOG_FILE" 2>&1
}

# Raspberry Pi OS's own updates (security fixes, Chromium, the kernel and
# firmware, from both Debian and Raspberry Pi's package source). The reboot
# that follows starts the new versions. A failure is logged and the update
# carries on: next week tries again.
upgrade_packages() {
  log "upgrading system packages"
  # Finish anything an earlier upgrade left half done (say, a power cut).
  if ! packages dpkg --configure -a; then
    log "finishing an earlier upgrade FAILED (see above)"
  fi
  if ! packages apt-get update; then
    log "package list update FAILED (see above); skipping the upgrade"
  elif ! packages apt-get -y full-upgrade; then
    log "package upgrade FAILED (see above)"
  else
    packages apt-get -y autoremove || log "removing unneeded packages FAILED (see above)"
    log "system packages upgraded"
  fi
}

# Everything runs inside main(), so bash has read this whole file before the
# checkout below can replace it.
main() {
  cd "$APP_DIR" || exit 1
  log "checking for updates"

  # Tags deleted on GitHub are dropped here too, so withdrawing a bad release
  # there sends kiosks back to the one before it.
  if ! as_owner git fetch --quiet --tags --prune --prune-tags --force origin >> "$LOG_FILE" 2>&1; then
    log "git fetch FAILED (see above); keeping the current version"
  elif ! release="$(latest_release)" || [ -z "$release" ]; then
    log "no releases published yet; keeping the current version"
  else
    before="$(as_owner git rev-parse HEAD)"
    target="$(as_owner git rev-parse "$release^{commit}")"
    if [ "$before" = "$target" ]; then
      log "already up to date ($release)"
    elif as_owner git -c advice.detachedHead=false checkout --quiet --detach "$release" >> "$LOG_FILE" 2>&1; then
      log "updated ${before:0:7} -> $release; re-running installer"
      # SUDO_USER tells the installer whose desktop and home folder to set up.
      if SUDO_USER="$APP_USER" ./install.sh >> "$LOG_FILE" 2>&1; then
        log "installer finished"
      else
        log "installer FAILED (see above); rebooting anyway"
      fi
    else
      log "switching to $release FAILED (see above); keeping the current version"
    fi
  fi

  upgrade_packages

  log "rebooting"
  if [ -n "${KPM_REBOOT_CMD:-}" ]; then
    "$KPM_REBOOT_CMD"
  else
    systemctl reboot
  fi
}

main "$@"
exit
