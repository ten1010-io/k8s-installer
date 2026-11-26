#!/usr/bin/env bash

SCRIPT_DIR_PATH=$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd -P)

print_usage() {
  cat <<EOF
Usage: $(basename "${BASH_SOURCE[0]}") [-h] [-v]
Available options:
-h, --help      Print this help and exit
-v, --verbose   Print script debug info
EOF
  exit
}

parse_params() {
  while :; do
    case "${1-}" in
    -h | --help) print_usage ;;
    -v | --verbose) set -x ;;
    --no-color) NO_COLOR=1 ;;
    -?*) die "[ERROR] Unknown option: $1" ;;
    *) break ;;
    esac
    shift
  done

  args=("$@")

  return 0
}

setup_colors() {
  if [[ -t 2 ]] && [[ -z "${NO_COLOR-}" ]] && [[ "${TERM-}" != "dumb" ]]; then
    NOFORMAT='\033[0m' RED='\033[0;31m' GREEN='\033[0;32m' ORANGE='\033[0;33m' BLUE='\033[0;34m' PURPLE='\033[0;35m' CYAN='\033[0;36m' YELLOW='\033[1;33m'
  else
    NOFORMAT='' RED='' GREEN='' ORANGE='' BLUE='' PURPLE='' CYAN='' YELLOW=''
  fi
}

msg() {
  echo >&2 -e "${1-}"
}

die() {
  local msg=$1
  local code=${2-1} # default exit status 1
  msg "$msg"
  exit "$code"
}

cleanup() {
  trap - SIGINT SIGTERM ERR EXIT
}

set -Eeuo pipefail
trap cleanup SIGINT SIGTERM ERR EXIT
setup_colors
parse_params "$@"

# --- End of CLI template ---

# Says whether the running kernel can mount an ext4 filesystem that carries the
# quota feature, which is what setup-ephemeral-storage.sh makes. Prints true or
# false and changes nothing but the list of loaded modules
#
# Such a filesystem keeps its quota in hidden inodes and ext4 turns the
# accounting on at every mount, whatever the mount options are. To read those
# inodes the kernel needs quota format v2, and where it does not have it the mount
# fails with ESRCH, which mount(8) words as "No such process" and which says
# nothing of a quota. The format is CONFIG_QFMT_V2: built into the kernels of rhel
# 8, 9 and 10, and the module quota_v2 on ubuntu, where some kernel flavours ship
# it in linux-modules-extra, a package a cloud image does not carry. See
# docs/impl-notes.adoc for where it was found on each
#
# The kernel is asked by loading the module rather than by looking for its file.
# modprobe answers success for a module that is built in as well as for one it
# loaded, and it is the same lookup the kernel makes for itself at the mount, so
# a module that is on the disk and can not be loaded is not taken for one that
# can. Loading it here is not what makes the mount work after a reboot: the
# kernel asks for it by name whenever a filesystem needs it
#
# A kernel somebody built for themselves may come without the index modprobe
# reads the built in modules from, and then modprobe fails for a format that is
# there. So a failure is checked against the two places that record how the
# kernel was built before it is believed

QUOTA_FORMAT_MODULE=quota_v2
QUOTA_FORMAT_CONFIG=CONFIG_QFMT_V2

# Where the modules and the build configuration of a kernel are found. Read from
# the environment so that tests can describe a kernel that is not the running one
MODULES_PATH=${MODULES_PATH:-/lib/modules}
BOOT_PATH=${BOOT_PATH:-/boot}

main() {
  if modprobe "$QUOTA_FORMAT_MODULE" &>/dev/null || is_built_in; then
    echo "true"
    return 0
  fi

  echo "false"

  return 0
}

is_built_in() {
  local release
  release=$(uname -r)

  grep -qE "/$QUOTA_FORMAT_MODULE\.ko\$" "$MODULES_PATH/$release/modules.builtin" 2>/dev/null && return 0
  grep -qxF "$QUOTA_FORMAT_CONFIG=y" "$BOOT_PATH/config-$release" 2>/dev/null && return 0

  return 1
}

main
