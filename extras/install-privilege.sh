#!/usr/bin/env bash
# Auto CPU Freq — install the privileged helper used to set auto-cpufreq
# overrides (governor / turbo) from the bar.
#
# Run as root:
#   sudo bash extras/install-privilege.sh
#   sudo bash extras/install-privilege.sh --user alice
# Remove it again with:
#   sudo bash extras/install-privilege.sh --uninstall
#
# It copies bin/autocpufreq-priv to /usr/local/bin/autocpufreq-priv and adds a
# sudoers drop-in that lets the desktop user run exactly that helper without a
# password. The helper only accepts a fixed set of keywords, so the drop-in does
# not grant a general-purpose root shell.
set -euo pipefail

HELPER=/usr/local/bin/autocpufreq-priv
SUDOERS=/etc/sudoers.d/autocpufreq
SELF_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
SRC_HELPER="$SELF_DIR/../bin/autocpufreq-priv"

if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
  echo "install-privilege.sh: must run as root (try: sudo bash $0)" >&2
  exit 1
fi

target_user=${AUTOCPUFREQ_TARGET_USER:-}
uninstall=0
while (( $# > 0 )); do
  case "$1" in
    --uninstall) uninstall=1 ;;
    --user)
      target_user=${2:-}
      [[ -n $target_user ]] || { echo "--user needs a username" >&2; exit 2; }
      shift
      ;;
    -h | --help)
      echo "Usage: bash extras/install-privilege.sh [--user USER] [--uninstall]"
      exit 0
      ;;
    *)
      echo "install-privilege.sh: unknown option: $1" >&2
      exit 2
      ;;
  esac
  shift
done

if (( uninstall )); then
  rm -f "$SUDOERS" "$HELPER"
  echo "Removed $SUDOERS and $HELPER"
  exit 0
fi

[[ -f $SRC_HELPER ]] || { echo "install-privilege.sh: $SRC_HELPER not found" >&2; exit 1; }

# Fall back to the usual sources when --user was not passed.
if [[ -z $target_user ]]; then
  if [[ -n ${SUDO_USER:-} && $SUDO_USER != root ]]; then
    target_user=$SUDO_USER
  elif [[ -n ${PKEXEC_UID:-} ]]; then
    target_user=$(getent passwd "$PKEXEC_UID" | cut -d: -f1)
  else
    target_user=${USER:-}
  fi
fi
[[ -n $target_user && $target_user != root ]] || {
  echo "install-privilege.sh: cannot determine the desktop user; pass --user" >&2
  exit 1
}
id -u "$target_user" >/dev/null 2>&1 || {
  echo "install-privilege.sh: no such user: $target_user" >&2
  exit 1
}

install -o root -g root -m 0755 "$SRC_HELPER" "$HELPER"

tmp=$(mktemp)
printf '%s ALL=(root) NOPASSWD: %s force powersave, %s force performance, %s force reset, %s turbo always, %s turbo auto, %s turbo never\n' \
  "$target_user" "$HELPER" "$HELPER" "$HELPER" "$HELPER" "$HELPER" "$HELPER" >"$tmp"
chmod 0440 "$tmp"
visudo -cf "$tmp" >/dev/null
install -o root -g root -m 0440 "$tmp" "$SUDOERS"
rm -f "$tmp"

echo "Installed $HELPER and $SUDOERS for user '$target_user'."
