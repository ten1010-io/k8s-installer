#!/usr/bin/env bash

SCRIPT_DIR_PATH=$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd -P)

print_usage() {
  cat <<EOF
Usage: $(basename "${BASH_SOURCE[0]}") [-h] [-v] [--vars-path path]
Available options:
-h, --help      Print this help and exit
-v, --verbose   Print script debug info
--vars-path     File path
EOF
  exit
}

parse_params() {
  vars_path=""

  while :; do
    case "${1-}" in
    -h | --help) print_usage ;;
    -v | --verbose) set -x ;;
    --no-color) NO_COLOR=1 ;;
    --vars-path)
      [[ -z "${2-}" ]] && die "[ERROR] Missing required value for option: ${1-}"
      vars_path="${2-}"
      shift
      ;;
    -?*) die "[ERROR] Unknown option: $1" ;;
    *) break ;;
    esac
    shift
  done

  args=("$@")

  [[ -z "${vars_path-}" ]] && die "[ERROR] Missing required option: --vars-path"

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

# shellcheck source=scripts/all-node/resolv-conf/resolv-conf-common.sh
source "$SCRIPT_DIR_PATH/resolv-conf-common.sh"

UBUNTU2204_SUPPORTED_MINOR_VERSION=5
UBUNTU2404_SUPPORTED_MINOR_VERSION=5
UBUNTU2604_SUPPORTED_MINOR_VERSION=1
RHEL8_SUPPORTED_MINOR_VERSION=10
RHEL9_SUPPORTED_MINOR_VERSION=9
RHEL10_SUPPORTED_MINOR_VERSION=3

ki_opt_root_path=""
ki_opt_scripts_path=""
ki_opt_bundle_path=""
ki_opt_venv_path=""

yq_cmd=""
jinja2_cmd=""

os_info=""
os_distribution=""
os_major_version=""
os_minor_version=""

ki_tmp_root_path=""
ki_cp_ha_mode_vip=""

main() {
  require_file_exists "$vars_path"
  import_ki_opt_vars
  setup_cmd_vars
  require_directory_exists "$ki_opt_root_path"
  validate_ki_opt_directory
  get_os_version

  ki_tmp_root_path=$($yq_cmd .ki_tmp_root_path < "$vars_path")
  ki_cp_ha_mode_vip=$($yq_cmd .ki_cp_ha_mode_vip < "$vars_path")

  if [[ $os_distribution = "ubuntu" && $os_major_version = "22.04" && $os_minor_version -le "$UBUNTU2204_SUPPORTED_MINOR_VERSION" ]]; then
    ubuntu2204_reset
    exit 0
  fi

  if [[ $os_distribution = "ubuntu" && $os_major_version = "24.04" && $os_minor_version -le "$UBUNTU2404_SUPPORTED_MINOR_VERSION" ]]; then
    ubuntu2404_reset
    exit 0
  fi

  if [[ $os_distribution = "ubuntu" && $os_major_version = "26.04" && $os_minor_version -le "$UBUNTU2604_SUPPORTED_MINOR_VERSION" ]]; then
    ubuntu2604_reset
    exit 0
  fi

  if [[ $os_distribution = "rhel" && $os_major_version = "8" && $os_minor_version -le "$RHEL8_SUPPORTED_MINOR_VERSION" ]]; then
    rhel8_reset
    exit 0
  fi

  if [[ $os_distribution = "rhel" && $os_major_version = "9" && $os_minor_version -le "$RHEL9_SUPPORTED_MINOR_VERSION" ]]; then
    rhel9_reset
    exit 0
  fi

  if [[ $os_distribution = "rhel" && $os_major_version = "10" && $os_minor_version -le "$RHEL10_SUPPORTED_MINOR_VERSION" ]]; then
    rhel10_reset
    exit 0
  fi

  die "[ERROR] OS not supported\n$os_info"
}

ubuntu2204_reset() {
  reset_resolv_conf
}

ubuntu2404_reset() {
  reset_resolv_conf
}

ubuntu2604_reset() {
  reset_resolv_conf
}

rhel8_reset() {
  reset_resolv_conf
}

rhel9_reset() {
  reset_resolv_conf
}

rhel10_reset() {
  reset_resolv_conf
}

# A reset does not give the node its old resolver back: it points the file at
# the upstream servers instead of the cluster dns, and the file only holds if
# nothing else owns it. So resolved is stopped wherever it exists, the same as
# setup-resolv-conf.sh does and for the same reason, and rhel keeps NetworkManager
# off the file with the drop in. What that leaves the node without is its own
# name, on a node the setup never got to, so that is written here as well, see
# resolv-conf-common.sh
reset_resolv_conf() {
  disable_resolved
  [[ $os_distribution = "rhel" ]] && disable_nm_dns
  create_resolv_conf_file
  keep_own_hostname_resolvable "$yq_cmd" "$vars_path" "$ki_cp_ha_mode_vip"
}

create_resolv_conf_file() {
  local servers_len
  local dns_servers
  servers_len=$($yq_cmd '.ki_cp_dns_server_upstream_servers | length' < "$vars_path")
  if [[ $servers_len -gt 0 ]]; then
    dns_servers=$($yq_cmd -o json '.ki_cp_dns_server_upstream_servers' < "$vars_path")
  else
    dns_servers='["8.8.8.8", "8.8.4.4"]'
  fi

  local tmp_file_path
  tmp_file_path="$ki_tmp_root_path"/tmp-templates-vars.yml
  touch "$tmp_file_path"
  $yq_cmd -i ".dns_servers = $dns_servers" "$tmp_file_path"
  rm -f /etc/resolv.conf
  $jinja2_cmd --format yaml -o "/etc/resolv.conf" "$SCRIPT_DIR_PATH"/templates/resolv.conf.j2 "$tmp_file_path"
  rm "$tmp_file_path"
}

disable_resolved() {
  local result
  result=$("$ki_opt_scripts_path"/systemctl.sh exists systemd-resolved)
  [[ $result = true ]] && "$ki_opt_scripts_path"/systemctl.sh disable systemd-resolved

  return 0
}

disable_nm_dns() {
  mkdir -p /etc/NetworkManager/conf.d
  cp -f "$SCRIPT_DIR_PATH/templates/90-dns-none.conf" /etc/NetworkManager/conf.d/
  systemctl reload NetworkManager

  return 0
}

import_ki_opt_vars() {
  ki_opt_root_path=$(grep -oP  "^ki_opt_root_path: \K(.+)" < "$vars_path")
  ki_opt_scripts_path=$(grep -oP  "^ki_opt_scripts_path: \K(.+)" < "$vars_path")
  ki_opt_bundle_path=$(grep -oP  "^ki_opt_bundle_path: \K(.+)" < "$vars_path")
  ki_opt_venv_path=$(grep -oP  "^ki_opt_venv_path: \K(.+)" < "$vars_path")
}

setup_cmd_vars() {
  yq_cmd="$ki_opt_bundle_path/bin/$(uname -m)/yq"
  jinja2_cmd="$ki_opt_venv_path/bin/jinja2"
}

get_os_version() {
  os_info=$("$ki_opt_scripts_path"/preflight/get-os-info.sh)

  os_distribution=$($yq_cmd .distribution <<< "$os_info")
  os_major_version=$($yq_cmd .major_version <<< "$os_info")
  os_minor_version=$($yq_cmd .minor_version <<< "$os_info")
}

validate_ki_opt_directory() {
  require_directory_exists "$ki_opt_scripts_path"
  require_directory_exists "$ki_opt_bundle_path"
  require_directory_exists "$ki_opt_venv_path"

  return 0
}

require_file_exists() {
  local path=$1

  [[ ! -e $path ]] && die "[ERROR] No such file or directory of which path is \"$path\""
  [[ ! -f $path ]] && die "[ERROR] File[\"$path\"] is not a regular file"

  return 0
}

require_directory_exists() {
  local path=$1

  [[ ! -e $path ]] && die "[ERROR] No such file or directory of which path is \"$path\""
  [[ ! -d $path ]] && die "[ERROR] File[\"$path\"] is not a directory"

  return 0
}

main
