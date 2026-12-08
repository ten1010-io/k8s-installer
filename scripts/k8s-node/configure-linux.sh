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

main() {
  require_file_exists "$vars_path"
  import_ki_opt_vars
  setup_cmd_vars
  require_directory_exists "$ki_opt_root_path"
  validate_ki_opt_directory
  get_os_version

  if [[ $os_distribution = "ubuntu" && $os_major_version = "22.04" && $os_minor_version -le "$UBUNTU2204_SUPPORTED_MINOR_VERSION" ]]; then
    ubuntu2204_configure
    exit 0
  fi

  if [[ $os_distribution = "ubuntu" && $os_major_version = "24.04" && $os_minor_version -le "$UBUNTU2404_SUPPORTED_MINOR_VERSION" ]]; then
    ubuntu2404_configure
    exit 0
  fi

  if [[ $os_distribution = "ubuntu" && $os_major_version = "26.04" && $os_minor_version -le "$UBUNTU2604_SUPPORTED_MINOR_VERSION" ]]; then
    ubuntu2604_configure
    exit 0
  fi

  if [[ $os_distribution = "rhel" && $os_major_version = "8" && $os_minor_version -le "$RHEL8_SUPPORTED_MINOR_VERSION" ]]; then
    rhel8_configure
    exit 0
  fi

  if [[ $os_distribution = "rhel" && $os_major_version = "9" && $os_minor_version -le "$RHEL9_SUPPORTED_MINOR_VERSION" ]]; then
    rhel9_configure
    exit 0
  fi

  if [[ $os_distribution = "rhel" && $os_major_version = "10" && $os_minor_version -le "$RHEL10_SUPPORTED_MINOR_VERSION" ]]; then
    rhel10_configure
    exit 0
  fi

  die "[ERROR] OS not supported\n$os_info"
}

ubuntu2204_configure() {
  disable_swap
  setup_modules
  setup_kernel_parameters

  return 0
}

ubuntu2404_configure() {
  disable_swap
  setup_modules
  setup_kernel_parameters

  return 0
}

ubuntu2604_configure() {
  disable_swap
  setup_modules
  setup_kernel_parameters

  return 0
}

rhel8_configure() {
  [[ $(getenforce) != "Disabled" ]] && setenforce 0
  sed -i 's/^SELINUX=enforcing$/SELINUX=permissive/' /etc/selinux/config

  disable_swap
  setup_modules
  setup_kernel_parameters

  return 0
}

rhel9_configure() {
  [[ $(getenforce) != "Disabled" ]] && setenforce 0
  sed -i 's/^SELINUX=enforcing$/SELINUX=permissive/' /etc/selinux/config

  disable_swap
  setup_modules
  setup_kernel_parameters

  return 0
}

rhel10_configure() {
  [[ $(getenforce) != "Disabled" ]] && setenforce 0
  sed -i 's/^SELINUX=enforcing$/SELINUX=permissive/' /etc/selinux/config

  disable_swap
  setup_modules
  setup_kernel_parameters

  return 0
}

disable_swap() {
  swapoff -a
  # Already commented out lines are skipped, so that running this again does not
  # stack another "#" onto every swap entry of a node it has run on before
  sed -i '/^[[:space:]]*#/! { /[[:space:]]swap[[:space:]]/ s/^/#/; }' /etc/fstab

  mask_swap_units

  return 0
}

# Commenting out /etc/fstab does not keep swap off across a reboot when the
# swap comes from somewhere else: systemd-gpt-auto-generator turns on every
# partition of the GPT swap type the installer of the OS made, and zram-generator
# makes a zram swap, at every boot. A node then comes back with swap on and its
# kubelet keeps failing to start. Masking each swap unit systemd knows of keeps
# those off for good, as a mask under /etc wins over a unit a generator writes
# under /run
mask_swap_units() {
  [[ -d /run/systemd/system ]] || return 0

  # A generator names its unit after the device, and the device can take
  # another name at the next boot (sda5 one time, sdb5 the next), which a mask
  # on today's name would miss. So the two generators are turned off too, by a
  # link to /dev/null under /etc that wins over the generator of the same name.
  # gpt-auto also mounts root, /home and the ESP when nothing else names them,
  # but the OS installers the nodes run put those in /etc/fstab
  mkdir -p /etc/systemd/system-generators
  ln -sfn /dev/null /etc/systemd/system-generators/systemd-gpt-auto-generator
  ln -sfn /dev/null /etc/systemd/system-generators/zram-generator

  # The fstab entries just commented out go away with the reload, so only the
  # units that come from somewhere else are left to mask
  systemctl daemon-reload

  # list-unit-files exits with 1 when it finds no unit, which is the usual case
  # on a node without swap, so its status is not taken as a failure
  local units
  units=$(
    {
      systemctl list-units --type=swap --all --plain --no-legend --no-pager || true
      systemctl list-unit-files --type=swap --no-legend --no-pager || true
    } | awk '$1 ~ /\.swap$/ { print $1 }' | sort -u
  )

  # A unit an administrator wrote under /etc cannot be masked, as the mask
  # would have to replace that file. Such a unit, or any other that refuses the
  # mask, is stopped and disabled instead and left for the administrator
  local unit
  for unit in $units; do
    if systemctl mask --now "$unit"; then
      continue
    fi
    # under set -e a failed disable would end the script without a word; swap is
    # off already (swapoff -a above), so the unit is said and the run goes on
    if systemctl disable --now "$unit"; then
      msg "${ORANGE}[WARN] Swap unit \"$unit\" could not be masked, so it is only disabled. Remove its file under /etc if it has one, so that nothing turns it on again${NOFORMAT}"
    else
      msg "${ORANGE}[WARN] Swap unit \"$unit\" could be neither masked nor disabled: swap is off now, but the unit may turn it on at the next boot. Remove or disable it by hand${NOFORMAT}"
    fi
  done

  return 0
}

setup_modules() {
  modprobe overlay
  modprobe br_netfilter

  mkdir -p /etc/modules-load.d
  cp -f "$SCRIPT_DIR_PATH"/templates/modules-k8s.conf /etc/modules-load.d/k8s.conf

  return 0
}

setup_kernel_parameters() {
  mkdir -p /etc/sysctl.d
  cp -f "$SCRIPT_DIR_PATH"/templates/sysctl-k8s.conf /etc/sysctl.d/k8s.conf

  sysctl --system

  return 0
}

import_ki_opt_vars() {
  ki_opt_root_path=$(grep -oP  "^ki_opt_root_path: \K(.+)" < "$vars_path")
  ki_opt_scripts_path=$(grep -oP  "^ki_opt_scripts_path: \K(.+)" < "$vars_path")
  ki_opt_bundle_path=$(grep -oP  "^ki_opt_bundle_path: \K(.+)" < "$vars_path")
  ki_opt_venv_path=$(grep -oP  "^ki_opt_venv_path: \K(.+)" < "$vars_path")
}

get_os_version() {
  os_info=$("$ki_opt_scripts_path"/preflight/get-os-info.sh)

  os_distribution=$($yq_cmd .distribution <<< "$os_info")
  os_major_version=$($yq_cmd .major_version <<< "$os_info")
  os_minor_version=$($yq_cmd .minor_version <<< "$os_info")
}

setup_cmd_vars() {
  yq_cmd="$ki_opt_bundle_path/bin/$(uname -m)/yq"
  jinja2_cmd="$ki_opt_venv_path/bin/jinja2"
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
