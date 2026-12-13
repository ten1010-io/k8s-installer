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

UBUNTU2204_SUPPORTED_MINOR_VERSION=5
UBUNTU2404_SUPPORTED_MINOR_VERSION=5
UBUNTU2604_SUPPORTED_MINOR_VERSION=1
RHEL8_SUPPORTED_MINOR_VERSION=10
RHEL9_SUPPORTED_MINOR_VERSION=9
RHEL10_SUPPORTED_MINOR_VERSION=3

# Fixed by containerd rather than configurable. A node that needs it off the root
# filesystem bind mounts it onto the ephemeral storage device instead, and
# reset-ephemeral-storage.sh has taken that apart before this script runs
CONTAINERD_ROOT_PATH=/var/lib/containerd

ki_opt_root_path=""
ki_opt_scripts_path=""
ki_opt_bundle_path=""
ki_opt_venv_path=""

yq_cmd=""

os_info=""
os_distribution=""
os_major_version=""
os_minor_version=""

docker_root_path=""

main() {
  require_file_exists "$vars_path"
  import_ki_opt_vars
  setup_cmd_vars
  require_directory_exists "$ki_opt_root_path"
  validate_ki_opt_directory
  get_os_version

  docker_root_path=$($yq_cmd '.docker_root_path' < "$vars_path")

  if [[ $os_distribution = "ubuntu" && $os_major_version = "22.04" && $os_minor_version -le "$UBUNTU2204_SUPPORTED_MINOR_VERSION" ]]; then
    ubuntu2204_uninstall
    exit 0
  fi

  if [[ $os_distribution = "ubuntu" && $os_major_version = "24.04" && $os_minor_version -le "$UBUNTU2404_SUPPORTED_MINOR_VERSION" ]]; then
    ubuntu2404_uninstall
    exit 0
  fi

  if [[ $os_distribution = "ubuntu" && $os_major_version = "26.04" && $os_minor_version -le "$UBUNTU2604_SUPPORTED_MINOR_VERSION" ]]; then
    ubuntu2604_uninstall
    exit 0
  fi

  if [[ $os_distribution = "rhel" && $os_major_version = "8" && $os_minor_version -le "$RHEL8_SUPPORTED_MINOR_VERSION" ]]; then
    rhel_uninstall
    exit 0
  fi

  if [[ $os_distribution = "rhel" && $os_major_version = "9" && $os_minor_version -le "$RHEL9_SUPPORTED_MINOR_VERSION" ]]; then
    rhel_uninstall
    exit 0
  fi

  if [[ $os_distribution = "rhel" && $os_major_version = "10" && $os_minor_version -le "$RHEL10_SUPPORTED_MINOR_VERSION" ]]; then
    rhel_uninstall
    exit 0
  fi

  die "[ERROR] OS not supported\n$os_info"
}

ubuntu2204_uninstall() {
  if [[ $("$ki_opt_scripts_path/systemctl.sh" exists kubelet) = "true" ]]; then
    apt remove -y --purge --allow-change-held-packages \
      kubeadm \
      kubectl \
      kubelet \
      cri-tools \
      kubernetes-cni
  fi

  if [[ $("$ki_opt_scripts_path/systemctl.sh" exists docker) = "true" ]]; then
    if dpkg-query -W nvidia-container-toolkit &>/dev/null; then
      apt remove -y --purge --allow-change-held-packages \
        nvidia-container-toolkit \
        nvidia-container-toolkit-base \
        libnvidia-container1 \
        libnvidia-container-tools
    fi

    apt remove -y --purge --allow-change-held-packages \
      docker-ce \
      docker-ce-cli \
      docker-buildx-plugin \
      docker-compose-plugin
  fi
  rm -f /etc/docker/daemon.json
  rm -rf "$docker_root_path"

  if [[ $("$ki_opt_scripts_path/systemctl.sh" exists containerd) = "true" ]]; then
    apt remove -y --purge --allow-change-held-packages \
      containerd.io
  fi
  rm -rf "$CONTAINERD_ROOT_PATH"

  systemctl daemon-reload

  return 0
}

ubuntu2404_uninstall() {
  if [[ $("$ki_opt_scripts_path/systemctl.sh" exists kubelet) = "true" ]]; then
    apt remove -y --purge --allow-change-held-packages \
      kubeadm \
      kubectl \
      kubelet \
      cri-tools \
      kubernetes-cni
  fi

  if [[ $("$ki_opt_scripts_path/systemctl.sh" exists docker) = "true" ]]; then
    if dpkg-query -W nvidia-container-toolkit &>/dev/null; then
      apt remove -y --purge --allow-change-held-packages \
        nvidia-container-toolkit \
        nvidia-container-toolkit-base \
        libnvidia-container1 \
        libnvidia-container-tools
    fi

    apt remove -y --purge --allow-change-held-packages \
      docker-ce \
      docker-ce-cli \
      docker-buildx-plugin \
      docker-compose-plugin
  fi
  rm -f /etc/docker/daemon.json
  rm -rf "$docker_root_path"

  if [[ $("$ki_opt_scripts_path/systemctl.sh" exists containerd) = "true" ]]; then
    apt remove -y --purge --allow-change-held-packages \
      containerd.io
  fi
  rm -rf "$CONTAINERD_ROOT_PATH"

  systemctl daemon-reload

  return 0
}

ubuntu2604_uninstall() {
  if [[ $("$ki_opt_scripts_path/systemctl.sh" exists kubelet) = "true" ]]; then
    apt remove -y --purge --allow-change-held-packages \
      kubeadm \
      kubectl \
      kubelet \
      cri-tools \
      kubernetes-cni
  fi

  if [[ $("$ki_opt_scripts_path/systemctl.sh" exists docker) = "true" ]]; then
    if dpkg-query -W nvidia-container-toolkit &>/dev/null; then
      apt remove -y --purge --allow-change-held-packages \
        nvidia-container-toolkit \
        nvidia-container-toolkit-base \
        libnvidia-container1 \
        libnvidia-container-tools
    fi

    apt remove -y --purge --allow-change-held-packages \
      docker-ce \
      docker-ce-cli \
      docker-buildx-plugin \
      docker-compose-plugin
  fi
  rm -f /etc/docker/daemon.json
  rm -rf "$docker_root_path"

  if [[ $("$ki_opt_scripts_path/systemctl.sh" exists containerd) = "true" ]]; then
    apt remove -y --purge --allow-change-held-packages \
      containerd.io
  fi
  rm -rf "$CONTAINERD_ROOT_PATH"

  systemctl daemon-reload

  return 0
}

# One path for rhel 8, 9 and 10: what is taken off a node is named, not read
# from a directory, and the names are the same on all three
rhel_uninstall() {
  if [[ $("$ki_opt_scripts_path/systemctl.sh" exists kubelet) = "true" ]]; then
    yum erase -y --disableplugin subscription-manager \
      kubeadm \
      kubectl \
      kubelet \
      cri-tools \
      kubernetes-cni
  fi

  if [[ $("$ki_opt_scripts_path/systemctl.sh" exists docker) = "true" ]]; then
    if rpm -q nvidia-container-toolkit &>/dev/null; then
      yum erase -y --disableplugin subscription-manager \
        nvidia-container-toolkit \
        nvidia-container-toolkit-base \
        libnvidia-container1 \
        libnvidia-container-tools
    fi

    yum erase -y --disableplugin subscription-manager \
      docker-ce \
      docker-ce-cli \
      docker-buildx-plugin \
      docker-compose-plugin
  fi
  rm -f /etc/docker/daemon.json
  rm -rf "$docker_root_path"

  if [[ $("$ki_opt_scripts_path/systemctl.sh" exists containerd) = "true" ]]; then
    yum erase -y --disableplugin subscription-manager \
      containerd.io
  fi
  rm -rf "$CONTAINERD_ROOT_PATH"

  systemctl daemon-reload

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
