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
ki_cp_ha_mode=""
ki_cp_ha_mode_vip=""
target_nodes=""
target_node_op=""

main() {
  require_file_exists "$vars_path"
  import_ki_opt_vars
  setup_cmd_vars
  require_directory_exists "$ki_opt_root_path"
  validate_ki_opt_directory
  get_os_version

  ki_tmp_root_path=$($yq_cmd .ki_tmp_root_path < "$vars_path")
  ki_cp_ha_mode=$($yq_cmd .ki_cp_ha_mode < "$vars_path")
  ki_cp_ha_mode_vip=$($yq_cmd .ki_cp_ha_mode_vip < "$vars_path")
  target_nodes=$($yq_cmd -o json '.target_nodes' < "$vars_path")
  target_node_op=$($yq_cmd .target_node_op < "$vars_path")

  if [[ $os_distribution = "ubuntu" && $os_major_version = "22.04" && $os_minor_version -le "$UBUNTU2204_SUPPORTED_MINOR_VERSION" ]]; then
    ubuntu2204_setup
    exit 0
  fi

  if [[ $os_distribution = "ubuntu" && $os_major_version = "24.04" && $os_minor_version -le "$UBUNTU2404_SUPPORTED_MINOR_VERSION" ]]; then
    ubuntu2404_setup
    exit 0
  fi

  if [[ $os_distribution = "ubuntu" && $os_major_version = "26.04" && $os_minor_version -le "$UBUNTU2604_SUPPORTED_MINOR_VERSION" ]]; then
    ubuntu2604_setup
    exit 0
  fi

  if [[ $os_distribution = "rhel" && $os_major_version = "8" && $os_minor_version -le "$RHEL8_SUPPORTED_MINOR_VERSION" ]]; then
    rhel8_setup
    exit 0
  fi

  if [[ $os_distribution = "rhel" && $os_major_version = "9" && $os_minor_version -le "$RHEL9_SUPPORTED_MINOR_VERSION" ]]; then
    rhel9_setup
    exit 0
  fi

  if [[ $os_distribution = "rhel" && $os_major_version = "10" && $os_minor_version -le "$RHEL10_SUPPORTED_MINOR_VERSION" ]]; then
    rhel10_setup
    exit 0
  fi

  die "[ERROR] OS not supported\n$os_info"
}

ubuntu2204_setup() {
  setup_resolv_conf
}

ubuntu2404_setup() {
  setup_resolv_conf
}

ubuntu2604_setup() {
  setup_resolv_conf
}

rhel8_setup() {
  setup_resolv_conf
}

rhel9_setup() {
  setup_resolv_conf
}

rhel10_setup() {
  setup_resolv_conf
}

# One body for every os. systemd-resolved used to be turned off only where it
# ships enabled, on ubuntu, and rhel got the NetworkManager drop in alone - but
# what the file written below is for is kubelet, and kubeadm decides where
# kubelet reads its nameservers from by asking whether resolved is active on
# the node it runs on: active, and it points kubelet at the stub file under
# /run/systemd/resolve instead of /etc/resolv.conf. That answer is taken once,
# on the node that initialises the cluster, and uploaded for every node to
# download, so a rhel node that happened to have resolved running handed the
# stub path to nodes that have no such file. The service is stopped wherever it
# exists, then, and only the drop in is a rhel matter: NetworkManager would
# otherwise write the file back on the next lease
setup_resolv_conf() {
  disable_resolved
  [[ $os_distribution = "rhel" ]] && disable_nm_dns
  create_resolv_conf_file
  keep_own_hostname_resolvable "$yq_cmd" "$vars_path" "$ki_cp_ha_mode_vip"
}

create_resolv_conf_file() {
  local dns_servers
  local master_node_ip
  master_node_ip=$(get_ki_cp_master_node_ip)
  if [[ $ki_cp_ha_mode = "true" ]]; then
    dns_servers="[\"$ki_cp_ha_mode_vip\"]"
  else
    dns_servers="[\"$master_node_ip\"]"
  fi

  local tmp_file_path
  tmp_file_path="$ki_tmp_root_path"/tmp-templates-vars.yml
  touch "$tmp_file_path"
  $yq_cmd -i ".dns_servers = $dns_servers" "$tmp_file_path"
  rm -f /etc/resolv.conf
  $jinja2_cmd --format yaml -o "/etc/resolv.conf" "$SCRIPT_DIR_PATH"/templates/resolv.conf.j2 "$tmp_file_path"
  rm "$tmp_file_path"
}

# The first ki cp node that is not broken: a node of the broken_node group is
# left out of every play, and the one chosen here is the one everything
# resolves through, which must answer
get_ki_cp_master_node_ih() {
  if [[ $target_nodes = "null" ]] || [[ $target_nodes != "null" && $target_node_op = "add" ]]; then
    $yq_cmd '.groups.ki_cp_node - .ki_broken_nodes | .[0]' < "$vars_path"
  elif [[ $target_nodes != "null" && $target_node_op = "remove" ]]; then
    $yq_cmd "(.groups.ki_cp_node - .ki_broken_nodes) - $target_nodes | .[0]" < "$vars_path"
  else
    die "[ERROR] Invalid variable[\"target_nodes\"] or Invalid variable[\"target_node_op\"]"
  fi
}

get_ki_cp_master_node_ip() {
  local ih
  ih=$(get_ki_cp_master_node_ih)
  $yq_cmd '.internal_network_hosts.'"$ih"'.interfaces[0].ip' < "$vars_path"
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
