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

ki_opt_root_path=""
ki_opt_scripts_path=""
ki_opt_bundle_path=""
ki_opt_venv_path=""

yq_cmd=""
jinja2_cmd=""

ki_etc_kubeadm_path=""

POD_LOGS_PATH=/var/log/pods
CNI_CONF_PATH=/etc/cni/net.d
NETNS_PATH=/var/run/netns

# Seconds containerd is given to notice that the cni configuration is gone
CNI_UNLOAD_TIMEOUT=10

main() {
  require_file_exists "$vars_path"
  import_ki_opt_vars
  setup_cmd_vars
  require_directory_exists "$ki_opt_root_path"
  validate_ki_opt_directory

  ki_etc_kubeadm_path=$($yq_cmd '.ki_etc_kubeadm_path' < "$vars_path")

  if [[ $("$ki_opt_scripts_path"/systemctl.sh exists kubelet) = "true" ]]; then
    "$ki_opt_scripts_path"/systemctl.sh stop kubelet
    unload_cni
    kubeadm reset -f
    delete_pod_netns
    "$ki_opt_scripts_path"/systemctl.sh disable kubelet
  fi
  remove_kubeconfig
  rm -rf "$ki_etc_kubeadm_path"
  "$ki_opt_scripts_path"/k8s-node/kubelet-policy/reset-kubelet-policy-state.sh --vars-path "$vars_path"
  clear_pod_logs

  return 0
}

# kubeadm reset stops the pods of the node one by one, and to stop one containerd
# asks the cni plugin to take its network down. The plugin of cilium asks the
# agent of the node for that, and waits for an agent that is not there. kubeadm
# gives each pod five tries of two seconds, so every pod left on the node costs
# ten seconds once the agent is gone: 42 of them, most of finished jobs,
# held a reset up for seven minutes. The agent is gone when the cni was taken off
# the cluster first, and otherwise as soon as kubeadm reaches its pod, which is
# why a reset was slow on some runs and not on others
#
# Without a cni configuration containerd gives up at once. The containers that
# have the directory of it mounted go first, as cilium writes its file back
# within a second, and the kubelet before them, as it would start them again.
# Nothing here is a reason to fail a reset: what could not be done leaves it slow
unload_cni() {
  local id

  if ! command -v crictl > /dev/null || ! crictl info > /dev/null 2>&1; then
    return 0
  fi

  for id in $(crictl ps -q 2> /dev/null); do
    if [[ $(mounts_cni_conf "$id") = "true" ]]; then
      crictl stop --timeout 5 "$id" > /dev/null || msg "[WARN] Failed to stop container[\"$id\"]"
    fi
  done

  # Only the contents go. reset-k8s-node-cni.sh takes the directory itself
  if [[ -d $CNI_CONF_PATH ]]; then
    find "$CNI_CONF_PATH" -mindepth 1 -maxdepth 1 -exec rm -rf {} + ||
      msg "[WARN] Failed to empty directory[\"$CNI_CONF_PATH\"]"
  fi

  local waited=0
  while [[ $(is_cni_loaded) = "true" ]]; do
    if (( waited >= CNI_UNLOAD_TIMEOUT )); then
      msg "[WARN] containerd still holds a cni configuration, so stopping the pods may take a while"
      break
    fi
    sleep 1
    waited=$(( waited + 1 ))
  done

  return 0
}

mounts_cni_conf() {
  local id=$1

  crictl inspect "$id" 2> /dev/null |
    CNI_CONF_PATH=$CNI_CONF_PATH $yq_cmd -p json '[.status.mounts[].hostPath] | contains([strenv(CNI_CONF_PATH)])' 2> /dev/null ||
    echo "false"

  return 0
}

is_cni_loaded() {
  crictl info 2> /dev/null |
    $yq_cmd -p json '.status.conditions[] | select(.type == "NetworkReady") | .status' 2> /dev/null ||
    echo "false"

  return 0
}

# The network namespace of a pod whose network was not taken down stays, and
# keeps the interface of the pod on the node with it. containerd names them cni-*,
# and cilium-health is the one the agent of cilium makes for itself
delete_pod_netns() {
  local path

  for path in "$NETNS_PATH"/cni-* "$NETNS_PATH"/cilium-health; do
    [[ ! -e $path ]] && continue
    ip netns del "$(basename "$path")" || msg "[WARN] Failed to delete network namespace[\"$path\"]"
  done

  return 0
}

# kubeadm reset empties the kubelet directory but leaves the container logs
# where they are, and nothing else cleans them either. They would be counted
# against the ephemeral storage of the node the next time it joins, and on a node
# being given an ephemeral storage device they would block the emptiness check of
# setup-ephemeral-storage.sh, which is the path a node already in service takes
# to get one
#
# Only the contents go. The directory itself may be a mount point
clear_pod_logs() {
  [[ ! -d $POD_LOGS_PATH ]] && return 0

  find "$POD_LOGS_PATH" -mindepth 1 -maxdepth 1 -exec rm -rf {} +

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

# The copies init-k8s-cluster.sh laid down: under root's home, and under the home
# of the operator who ran the playbook through sudo
remove_kubeconfig() {
  rm -rf "$HOME"/.kube
  if [[ -n ${SUDO_USER-} && $SUDO_USER != "root" ]]; then
    local home
    home=$(getent passwd "$SUDO_USER" | cut -d: -f6)
    [[ -n $home && $home != "$HOME" ]] && rm -rf "$home"/.kube
  fi
  return 0
}

main
