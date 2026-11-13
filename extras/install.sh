#!/usr/bin/env bash
# Auto CPU Freq — installer.
#
# Installs the auto-cpufreq backend, retires power-profiles-daemon, installs the
# privileged helper used for governor/turbo overrides, and wires this plugin
# into the Omarchy bar. The built-in omarchy.power and omarchy.battery plugins
# are switched off so there is only one battery UI.
#
# Safe to re-run. Uses sudo when a terminal is available, pkexec otherwise.
#
#   bash extras/install.sh
#
# Options:
#   --no-plugin             Leave Omarchy plugin/bar configuration alone.
#   --no-helper             Do not install the privileged helper.
#   --keep-power            Leave power-profiles-daemon enabled (not recommended).
#   --keep-battery-plugins  Keep the built-in omarchy.power/omarchy.battery plugins.
#   --daemon-only           Backend only: same as --no-plugin --no-helper.
#   -h, --help              Show this help.
set -euo pipefail

PLUGIN_ID=othmane-wadi.autocpufreq
HELPER=/usr/local/bin/autocpufreq-priv
SUDOERS=/etc/sudoers.d/autocpufreq
AUR_SNAPSHOT=https://aur.archlinux.org/cgit/aur.git/snapshot/auto-cpufreq.tar.gz

SELF_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PLUGIN_DIR=$(cd -- "$SELF_DIR/.." && pwd)

NO_PLUGIN=0
NO_HELPER=0
KEEP_POWER=0
KEEP_BATTERY=0

usage() {
  cat <<'EOF'
Usage: bash extras/install.sh [options]

Installs the auto-cpufreq backend, installs the privileged helper, and wires
this plugin into the Omarchy bar. Safe to re-run.

Options:
  --no-plugin             Leave Omarchy plugin/bar configuration alone.
  --no-helper             Do not install the privileged helper.
  --keep-power            Leave power-profiles-daemon enabled (not recommended).
  --keep-battery-plugins  Keep the built-in omarchy.power/omarchy.battery plugins.
  --daemon-only           Backend only: same as --no-plugin --no-helper.
  -h, --help              Show this help.
EOF
}

while (( $# > 0 )); do
  case "$1" in
    --no-plugin) NO_PLUGIN=1 ;;
    --no-helper) NO_HELPER=1 ;;
    --keep-power) KEEP_POWER=1 ;;
    --keep-battery-plugins) KEEP_BATTERY=1 ;;
    --daemon-only) NO_PLUGIN=1; NO_HELPER=1 ;;
    -h | --help) usage; exit 0 ;;
    *) printf 'install.sh: unknown option: %s\n' "$1" >&2; exit 2 ;;
  esac
  shift
done

if [[ -t 1 ]]; then
  C_RESET=$'\033[0m' C_BLUE=$'\033[1;36m' C_YELLOW=$'\033[1;33m'
  C_RED=$'\033[1;31m' C_GREEN=$'\033[1;32m' C_DIM=$'\033[2m'
else
  C_RESET= C_BLUE= C_YELLOW= C_RED= C_GREEN= C_DIM=
fi
say() { printf '%s::%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
ok() { printf '%s ok %s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%s!!%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
die() { printf '%sxx%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }
dim() { printf '%s%s%s\n' "$C_DIM" "$*" "$C_RESET"; }

# --- who is the desktop user? ----------------------------------------------
TARGET_USER=${AUTOCPUFREQ_TARGET_USER:-}
if [[ -z $TARGET_USER && -n ${PKEXEC_UID:-} ]]; then
  TARGET_USER=$(getent passwd "$PKEXEC_UID" | cut -d: -f1)
fi
if [[ -z $TARGET_USER && -n ${SUDO_USER:-} && $SUDO_USER != root ]]; then
  TARGET_USER=$SUDO_USER
fi
if [[ -z $TARGET_USER || $TARGET_USER == root ]]; then
  TARGET_USER=$(id -un)
fi
[[ -n $TARGET_USER && $TARGET_USER != root ]] || TARGET_USER=${USER:-}

# --- elevation --------------------------------------------------------------
if (( EUID == 0 )); then
  run_root() { "$@"; }
elif sudo -n true 2>/dev/null; then
  run_root() { sudo -n "$@"; }
elif command -v sudo >/dev/null 2>&1 && [[ -t 0 || -t 1 ]]; then
  run_root() { sudo "$@"; }
elif command -v pkexec >/dev/null 2>&1; then
  run_root() {
    local rc=0
    timeout 90 pkexec env AUTOCPUFREQ_TARGET_USER="$TARGET_USER" "$@" || rc=$?
    if (( rc == 124 )); then
      die "pkexec timed out. Run this installer in a terminal so sudo can ask for your password."
    fi
    return "$rc"
  }
else
  die "root access is required. Re-run in a terminal, or install sudo/polkit."
fi

# Run a command as the desktop user when the installer itself is root.
run_as_user() {
  if (( EUID != 0 )) || [[ -z $TARGET_USER || $TARGET_USER == root ]]; then
    "$@"
    return
  fi
  local uid home
  uid=$(id -u "$TARGET_USER")
  home=$(getent passwd "$TARGET_USER" | cut -d: -f6)
  runuser -u "$TARGET_USER" -- env \
    HOME="$home" USER="$TARGET_USER" LOGNAME="$TARGET_USER" \
    XDG_RUNTIME_DIR="/run/user/$uid" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
    PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    "$@"
}

# Run a command inside a directory as the desktop user (runuser keeps cwd, but
# pkexec may not, so be explicit).
run_as_user_in() {
  local dir=$1
  shift
  run_as_user bash -c 'cd "$1" && shift && exec "$@"' _ "$dir" "$@"
}

# --- preflight --------------------------------------------------------------
command -v pacman >/dev/null 2>&1 ||
  die "This installer is for Arch Linux / Omarchy (pacman was not found)."
[[ -f $PLUGIN_DIR/manifest.json ]] ||
  die "Run this from the plugin checkout: bash extras/install.sh"
[[ $TARGET_USER != root ]] ||
  die "Could not determine the desktop user. Run this as your normal user, not root."

BUILDDIR=
cleanup() {
  if [[ -n $BUILDDIR && -d $BUILDDIR ]]; then
    rm -rf "$BUILDDIR"
  fi
  return 0
}
trap cleanup EXIT

# --- auto-cpufreq package ---------------------------------------------------
install_aur_package() {
  say "auto-cpufreq is AUR-only; building it from the AUR snapshot"
  if ! command -v curl >/dev/null 2>&1; then
    run_root pacman -S --needed --noconfirm curl
  fi

  if ! command -v makepkg >/dev/null 2>&1 || ! command -v fakeroot >/dev/null 2>&1 ||
    ! command -v gcc >/dev/null 2>&1 || ! command -v make >/dev/null 2>&1; then
    say "Installing the build toolchain (base-devel)"
    run_root pacman -S --needed --noconfirm base-devel
  fi

  BUILDDIR=$(run_as_user mktemp -d "${TMPDIR:-/tmp}/autocpufreq-build.XXXXXX")
  say "Fetching the AUR recipe"
  run_as_user curl -fL --retry 3 --connect-timeout 15 \
    -o "$BUILDDIR/aur.tar.gz" "$AUR_SNAPSHOT" ||
    die "could not fetch $AUR_SNAPSHOT"
  run_as_user tar -xzf "$BUILDDIR/aur.tar.gz" -C "$BUILDDIR" --strip-components=1 ||
    die "could not unpack the AUR recipe"
  rm -f "$BUILDDIR/aur.tar.gz"
  [[ -f $BUILDDIR/PKGBUILD ]] || die "the AUR snapshot did not contain a PKGBUILD"

  local deps repo_deps=() aur_deps=() dep
  deps=$(run_as_user_in "$BUILDDIR" makepkg --printsrcinfo |
    awk -F' = ' '/^[[:space:]]*(depends|makedepends) = / {print $2}' |
    sed 's/[<>=].*//' | awk 'NF && !seen[$0]++')
  while IFS= read -r dep; do
    [[ -n $dep ]] || continue
    if pacman -Si "$dep" >/dev/null 2>&1; then
      repo_deps+=("$dep")
    else
      aur_deps+=("$dep")
    fi
  done <<<"$deps"

  if (( ${#repo_deps[@]} > 0 )); then
    say "Installing dependencies"
    run_root pacman -S --needed --noconfirm "${repo_deps[@]}"
  fi

  if (( ${#aur_deps[@]} > 0 )); then
    local helper
    helper=$(command -v yay || command -v paru || true)
    [[ -n $helper ]] ||
      die "Missing AUR dependencies: ${aur_deps[*]}. Install yay/paru and re-run."
    say "Installing AUR dependencies with $(basename "$helper")"
    run_as_user "$helper" -S --needed --noconfirm "${aur_deps[@]}"
  fi

  say "Building auto-cpufreq (this can take a minute)"
  run_as_user_in "$BUILDDIR" makepkg -f --noconfirm ||
    die "makepkg failed; see the output above"

  local pkg
  pkg=$(find "$BUILDDIR" -maxdepth 1 -name 'auto-cpufreq-*.pkg.tar.*' -print -quit)
  [[ -n $pkg ]] || die "the build finished but produced no package"
  run_root pacman -U --noconfirm "$pkg"
}

install_backend() {
  if command -v auto-cpufreq >/dev/null 2>&1; then
    ok "auto-cpufreq is already installed ($(pacman -Q auto-cpufreq 2>/dev/null | awk '{print $2}'))"
    return
  fi

  if pacman -Si auto-cpufreq >/dev/null 2>&1; then
    say "Installing auto-cpufreq"
    run_root pacman -S --needed --noconfirm auto-cpufreq
  else
    install_aur_package
  fi

  command -v auto-cpufreq >/dev/null 2>&1 ||
    die "auto-cpufreq is still not on PATH after installation"
}

# --- power management hand-off ---------------------------------------------
retire_power_daemon() {
  if (( KEEP_POWER )); then
    warn "Leaving power-profiles-daemon alone (--keep-power)"
  elif systemctl cat power-profiles-daemon.service >/dev/null 2>&1; then
    local state
    state=$(systemctl is-enabled power-profiles-daemon.service 2>/dev/null || true)
    if [[ $state == masked ]]; then
      ok "power-profiles-daemon is already masked"
    else
      say "Retiring power-profiles-daemon (auto-cpufreq takes over)"
      run_root systemctl disable --now --quiet power-profiles-daemon.service ||
        warn "could not stop power-profiles-daemon.service"
      run_root systemctl mask --quiet power-profiles-daemon.service ||
        warn "could not mask power-profiles-daemon.service"
    fi
  else
    ok "power-profiles-daemon is not installed"
  fi

  if systemctl is-active --quiet tlp.service 2>/dev/null; then
    warn "TLP is running. auto-cpufreq and TLP must not manage the CPU together."
    warn "Stop it with: sudo systemctl disable --now tlp.service"
  fi
}

enable_service() {
  say "Enabling auto-cpufreq.service"
  if systemctl cat auto-cpufreq.service >/dev/null 2>&1; then
    if systemctl is-enabled --quiet auto-cpufreq.service 2>/dev/null &&
      systemctl is-active --quiet auto-cpufreq.service 2>/dev/null; then
      ok "auto-cpufreq.service is already enabled and running"
      return
    fi
    run_root systemctl enable --now auto-cpufreq.service ||
      die "could not enable auto-cpufreq.service"
  else
    warn "auto-cpufreq.service is missing; running the upstream installer"
    run_root auto-cpufreq --install || die "auto-cpufreq --install failed"
  fi
}

# --- privileged helper ------------------------------------------------------
install_helper() {
  if (( NO_HELPER )); then
    say "Skipping the privileged helper (--no-helper)"
    return
  fi
  say "Installing the privileged helper"
  run_root bash "$SELF_DIR/install-privilege.sh" --user "$TARGET_USER" ||
    die "could not install the privileged helper"
}

# --- Omarchy plugin wiring --------------------------------------------------
plugin_state() { # <id> -> enabled | disabled | missing
  run_as_user omarchy plugin list --json 2>/dev/null |
    jq -r --arg id "$1" '
      (if type == "array" then . else .plugins end)
      | map(select(.id == $id))[0]
      | if . == null then "missing" elif .enabled then "enabled" else "disabled" end'
}

configure_plugin() {
  if (( NO_PLUGIN )); then
    say "Skipping Omarchy plugin configuration (--no-plugin)"
    return
  fi
  if ! command -v omarchy >/dev/null 2>&1; then
    warn "The omarchy command was not found; configure the plugin manually."
    return
  fi

  local state
  state=$(plugin_state "$PLUGIN_ID" 2>/dev/null || echo missing)
  case "$state" in
    missing)
      warn "Plugin $PLUGIN_ID is not installed."
      dim "Install it first: omarchy plugin add https://github.com/wixisse/omarchy-auto-cpufreq.git --enable"
      return
      ;;
    disabled)
      say "Enabling $PLUGIN_ID on the right side of the bar"
      run_as_user omarchy plugin enable "$PLUGIN_ID" --section right ||
        warn "could not enable $PLUGIN_ID"
      state=$(plugin_state "$PLUGIN_ID" 2>/dev/null || echo missing)
      if [[ $state != enabled ]]; then
        warn "Leaving the built-in battery plugins alone until $PLUGIN_ID is enabled."
        return
      fi
      ;;
    enabled)
      ok "$PLUGIN_ID is already on the bar"
      ;;
  esac

  local id
  if (( KEEP_BATTERY )); then
    say "Keeping the built-in battery plugins (--keep-battery-plugins)"
    return
  fi
  for id in omarchy.power omarchy.battery; do
    state=$(plugin_state "$id" 2>/dev/null || echo missing)
    if [[ $state == enabled ]]; then
      say "Disabling built-in $id (this plugin replaces it)"
      run_as_user omarchy plugin disable "$id" ||
        warn "could not disable $id"
    else
      ok "$id is already disabled"
    fi
  done
}

# --- verification -----------------------------------------------------------
verify() {
  say "Verifying the installation"
  local failed=0

  if command -v auto-cpufreq >/dev/null 2>&1; then
    ok "auto-cpufreq $(pacman -Q auto-cpufreq 2>/dev/null | awk '{print $2}')"
  else
    warn "auto-cpufreq is not installed"
    failed=1
  fi

  if systemctl is-active --quiet auto-cpufreq.service 2>/dev/null; then
    ok "auto-cpufreq.service is running"
  else
    warn "auto-cpufreq.service is not running"
    failed=1
  fi

  if (( NO_HELPER )); then
    dim "privileged helper skipped"
  elif run_root bash -c 'test -x "$1" && test -f "$2"' _ "$HELPER" "$SUDOERS"; then
    ok "privileged helper installed"
  else
    warn "privileged helper is missing; mode/turbo changes will use pkexec"
  fi

  local status_ok=0 i
  for i in 1 2 3; do
    if bash "$PLUGIN_DIR/bin/autocpufreq-status" | grep -qx $'installed\t1'; then
      status_ok=1
      break
    fi
    sleep 0.4
  done
  if (( status_ok )); then
    ok "the bar widget can read auto-cpufreq state"
  else
    warn "the bar widget could not read auto-cpufreq state"
    failed=1
  fi

  return "$failed"
}

# --- run --------------------------------------------------------------------
printf '\n'
say "Auto CPU Freq installer"
dim "plugin: $PLUGIN_ID    user: $TARGET_USER"
printf '\n'

install_backend
retire_power_daemon
enable_service
install_helper
configure_plugin

printf '\n'
if verify; then
  printf '\n'
  say "Done"
  printf '  Open the %s widget in the bar to switch governor/turbo.\n' "Auto CPU Freq"
  printf '  Logs: journalctl -u auto-cpufreq.service -f\n'
else
  printf '\n'
  warn "The backend is installed, but some checks failed. See the messages above."
  exit 1
fi
