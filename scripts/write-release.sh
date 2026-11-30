#!/usr/bin/env bash

SCRIPT_DIR_PATH=$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd -P)

print_usage() {
  cat <<EOF
Usage: $(basename "${BASH_SOURCE[0]}") [-h] [-v] [--root-path path] [--version version] [--source-path path]
Available options:
-h, --help      Print this help and exit
-v, --verbose   Print script debug info
--root-path     Directory path
--version       Release version to stamp onto the node
--source-path   Absolute path of the directory setup.sh or upgrade.sh ran from.
                Given on the control node only
EOF
  exit
}

parse_params() {
  ki_opt_root_path=""
  version=""
  source_path=""

  while :; do
    case "${1-}" in
    -h | --help) print_usage ;;
    -v | --verbose) set -x ;;
    --no-color) NO_COLOR=1 ;;
    --root-path)
      [[ -z "${2-}" ]] && die "[ERROR] Missing required value for option: ${1-}"
      ki_opt_root_path="${2-}"
      shift
      ;;
    --version)
      [[ -z "${2-}" ]] && die "[ERROR] Missing required value for option: ${1-}"
      version="${2-}"
      shift
      ;;
    --source-path)
      [[ -z "${2-}" ]] && die "[ERROR] Missing required value for option: ${1-}"
      source_path="${2-}"
      shift
      ;;
    -?*) die "[ERROR] Unknown option: $1" ;;
    *) break ;;
    esac
    shift
  done

  args=("$@")

  [[ -z "${ki_opt_root_path-}" ]] && die "[ERROR] Missing required option: --root-path"
  [[ -z "${version-}" ]] && die "[ERROR] Missing required option: --version"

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

KI_OPT_SCRIPTS_PATH="$ki_opt_root_path"/scripts
KI_OPT_BUNDLE_PATH="$ki_opt_root_path"/bundle
KI_OPT_VENV_PATH="$ki_opt_root_path"/venv
KI_OPT_RELEASE_PATH="$ki_opt_root_path"/release
KI_OPT_SOURCE_PATH="$ki_opt_root_path"/source

# The release file marks the node as holding a complete deployment, so it is
# written only after everything else it claims is in place. A node that failed
# part way through keeps no file and is reported as not deployed rather than as
# running the release it never finished installing
main() {
  require_directory_exists "$ki_opt_root_path"
  validate_ki_opt_directory

  if [[ -n $source_path ]]; then
    write_source
  else
    rm -f "$KI_OPT_SOURCE_PATH"
  fi

  printf '%s\n' "$version" > "$KI_OPT_RELEASE_PATH"

  msg "[INFO] Release[\"$version\"] written to \"$KI_OPT_RELEASE_PATH\""

  return 0
}

# Where the release came from: the directory setup.sh or upgrade.sh ran from,
# which is the unpacked package on a site and the source tree otherwise. The
# archive of the user registry sits beside setup.sh in both, so
# push-user-registry-artifacts.yml takes it from here when it is given none,
# rather than from whichever package an operator happens to point at - a second
# one unpacked beside it is of another release.
#
# Only the control node is given one, by setup.sh and upgrade.sh. The managed
# nodes are set up from it by setup-k8s-installer.yml and
# upgrade-k8s-installer.yml, which leave the control node out and have no
# package to name, so without a path the file is removed: a node that was the
# control node once would otherwise keep naming the package of a release it no
# longer holds, and take that archive the day it is the control node again.
#
# The file is read with its end trimmed, by lookup('file') of the playbook and
# by the TUI alike, so a path ending in a space is refused rather than read as
# another one. 644 whatever the umask of root, since ansible reads it as the
# user it runs as - which reaches it only when that user can enter the root
# path too
write_source() {
  [[ $source_path != /* ]] && die "[ERROR] Source path[\"$source_path\"] is not absolute"
  [[ $source_path == *$'\n'* ]] && die "[ERROR] Source path[\"$source_path\"] holds a newline"
  [[ $source_path =~ [[:space:]]$ ]] && die "[ERROR] Source path[\"$source_path\"] ends in a space"
  require_directory_exists "$source_path"

  printf '%s\n' "$source_path" > "$KI_OPT_SOURCE_PATH"
  chmod 644 "$KI_OPT_SOURCE_PATH"

  msg "[INFO] Source[\"$source_path\"] written to \"$KI_OPT_SOURCE_PATH\""

  return 0
}

validate_ki_opt_directory() {
  require_directory_exists "$KI_OPT_SCRIPTS_PATH"
  require_directory_exists "$KI_OPT_BUNDLE_PATH"
  require_directory_exists "$KI_OPT_VENV_PATH"

  return 0
}

require_directory_exists() {
  local path=$1

  [[ ! -e $path ]] && die "[ERROR] No such file or directory of which path is \"$path\""
  [[ ! -d $path ]] && die "[ERROR] File[\"$path\"] is not a directory"

  return 0
}

main
