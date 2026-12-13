#!/usr/bin/env bash

SCRIPT_DIR_PATH=$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd -P)

print_usage() {
  cat <<EOF
Usage: $(basename "${BASH_SOURCE[0]}") [-h] [-v] [--vars-path path] [--cordon-only | --force] <node>
Available options:
-h, --help      Print this help and exit
-v, --verbose   Print script debug info
--vars-path     File path
--cordon-only   Stop the node being given new pods and move nothing off it,
                for a node whose kubelet is not running to end them
--force         Delete the pods instead of evicting them, past what a
                PodDisruptionBudget allows, and with them the pods no
                controller owns, for a node that is leaving for good
Arguments:
node            The name the node has in the cluster
EOF
  exit
}

parse_params() {
  vars_path=""
  cordon_only="false"
  force="false"

  while :; do
    case "${1-}" in
    -h | --help) print_usage ;;
    -v | --verbose) set -x ;;
    --no-color) NO_COLOR=1 ;;
    --cordon-only) cordon_only="true" ;;
    --force) force="true" ;;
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
  [[ ${#args[@]} -lt 1 ]] && die "[ERROR] Missing required argument: node"
  [[ $cordon_only = "true" && $force = "true" ]] && die "[ERROR] --cordon-only and --force can not be given together"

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

# Long enough for the replacements to be scheduled and to start, which is what a
# PodDisruptionBudget is waiting for before it lets the next pod go, and short
# enough that a drain nothing is going to let through is reported rather than
# waited on
DRAIN_TIMEOUT=5m
# Seconds to keep asking the apiserver before a drain. Long enough for the vip to
# settle after keepalived or the load balancer has been restarted, short enough
# that an apiserver that is gone is reported well before kubectl drain would have
APISERVER_REACH_TIMEOUT=30

ki_opt_root_path=""
ki_opt_scripts_path=""
ki_opt_bundle_path=""
ki_opt_venv_path=""

# Moves the workload off a node before the node is worked on or taken away.
#
# Through the eviction api, which is the only thing a PodDisruptionBudget is
# enforced against. The call this replaces passed --disable-eviction, which
# deletes the pods outright and honours no budget at all: a deployment of three
# replicas declaring that two must stay up lost all three at once, and whatever
# it served was down until the replacements had started somewhere else. That is
# the opposite of what draining a node is for.
#
# The grace period is not overridden either. It was pinned at ten seconds, so a
# pod that asked for longer to finish what it was doing did not get it
main() {
  require_file_exists "$vars_path"
  import_ki_opt_vars
  require_directory_exists "$ki_opt_root_path"
  validate_ki_opt_directory

  local knn=${args[0]}

  require_k8s_apiserver_reachable "$knn"

  if [[ $cordon_only = "true" ]]; then
    cordon_k8s_node "$knn"
  elif [[ $force = "true" ]]; then
    force_drain_k8s_node "$knn"
  else
    drain_k8s_node "$knn"
  fi

  return 0
}

# Asked before anything else, so that an apiserver out of reach is reported as
# that. kubectl drain retries the discovery of the api for most of a minute and
# then fails with the same exit code as a drain that ran out of time, which the
# message below would put down to a PodDisruptionBudget or a pod no controller
# owns - and send whoever reads it looking at the pods of a node nothing has
# touched.
#
# Asked more than once, for what the run itself may have just done: the step
# before this one on the node before can have restarted keepalived or the load
# balancer, and the vip is unreachable for the moment it takes to settle. A
# single question would stop the run there, where kubectl drain used to retry
# its way through it. /readyz also fails on an apiserver that answers but is not
# ready yet, which the message says rather than calling it out of reach
require_k8s_apiserver_reachable() {
  local knn=$1

  local output
  local elapsed=0
  until output=$(kubectl get --raw /readyz --request-timeout=5s 2>&1); do
    [[ $elapsed -ge $APISERVER_REACH_TIMEOUT ]] &&
      die "[ERROR] Failed to get a ready answer from the apiserver within ${APISERVER_REACH_TIMEOUT}s, so the k8s node[\"$knn\"] was neither drained nor cordoned\n$output"

    sleep 3s
    elapsed=$(("$elapsed" + 3))
  done

  return 0
}

# The half of a drain that needs nothing of the node. Evicting a pod is only
# finished when the kubelet of its node has ended it, so on a node whose kubelet
# is not running a drain waits out its timeout and fails over pods nothing is
# running. What is still worth doing there is keeping new pods away while the
# node is worked on, and the caller is the one that knows the kubelet is down:
# check-kubelet-running.sh, asked on the node
cordon_k8s_node() {
  local knn=$1

  msg "[INFO] Cordoning k8s node[\"$knn\"] without moving its pods"
  kubectl cordon "$knn" ||
    die "[ERROR] Failed to cordon the k8s node[\"$knn\"]"

  return 0
}

# --force is not passed. It covers the pods that no controller owns, which are
# exactly the ones nothing will start again elsewhere, so refusing is the honest
# answer: there is something on this node that this cannot move, and somebody
# has to decide what happens to it
drain_k8s_node() {
  local knn=$1

  msg "[INFO] Draining k8s node[\"$knn\"]"
  kubectl drain "$knn" \
      --timeout "$DRAIN_TIMEOUT" \
      --delete-emptydir-data \
      --ignore-daemonsets ||
    die "[ERROR] Failed to drain the k8s node[\"$knn\"]. a pod of it could not be moved within $DRAIN_TIMEOUT, which a PodDisruptionBudget that can not be met or a pod no controller owns both look like. the node is left cordoned, so run uncordon-node.sh against it to put it back into service"

  return 0
}

# What the drain above refuses, done anyway, for a node that is leaving the
# cluster for good and is not coming back to take its pods up again: asked for
# with -e force_drain= of remove-node.yml and by nothing else.
#
# --disable-eviction deletes the pods rather than asking the eviction api, so no
# PodDisruptionBudget is consulted, and --force takes the pods no controller
# owns, which nothing starts again anywhere else. Both are what was refused
# above, so what is about to be lost is written out first: the run is the only
# record of it once the pods are gone.
#
# The grace period is still the one each pod asked for. What a force drain is
# for is a budget or an unowned pod standing in the way, not a pod that takes
# its time, and the timeout bounds the wait either way
force_drain_k8s_node() {
  local knn=$1

  report_pods_lost_to_force_drain "$knn"

  msg "[INFO] Force draining k8s node[\"$knn\"]"
  kubectl drain "$knn" \
      --timeout "$DRAIN_TIMEOUT" \
      --delete-emptydir-data \
      --ignore-daemonsets \
      --disable-eviction \
      --force ||
    die "[ERROR] Failed to force drain the k8s node[\"$knn\"] within $DRAIN_TIMEOUT. no budget and no owner stands in the way of a force drain, so what is left is a pod that did not end in its grace period, which a kubelet that is no longer ending pods looks like. the node is left cordoned, so run uncordon-node.sh against it to put it back into service"

  return 0
}

# Reported and not asked about: by the time this runs the decision has been made
# on the command line. The budgets are the ones that allow no disruption right
# now in a namespace that has a pod on this node, which is every budget the
# eviction api would have stopped on and possibly one more, as matching a
# budget's selector against the pods is more than is worth doing to print a
# warning
report_pods_lost_to_force_drain() {
  local knn=$1

  local pods
  pods=$(kubectl get pods -A --field-selector "spec.nodeName=$knn" --no-headers \
      -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,OWNER:.metadata.ownerReferences[0].kind') ||
    die "[ERROR] Failed to list the pods of the k8s node[\"$knn\"]"

  local unowned
  unowned=$(awk '$3 == "<none>" { print "  " $1 "/" $2 }' <<< "$pods")
  [[ -n $unowned ]] &&
    msg "[WARN] These pods of the k8s node[\"$knn\"] are owned by no controller. they are deleted and nothing starts them again anywhere:\n$unowned"

  local pdbs
  pdbs=$(kubectl get pdb -A --no-headers \
      -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,ALLOWED:.status.disruptionsAllowed') ||
    die "[ERROR] Failed to list the PodDisruptionBudgets of the cluster"

  local namespaces
  namespaces=$(awk '{ print $1 }' <<< "$pods" | sort -u)

  local blocking
  blocking=$(awk 'NR == FNR { ns[$1] = 1; next } ($1 in ns) && $3 == "0" { print "  " $1 "/" $2 }' \
      <(echo "$namespaces") <(echo "$pdbs"))
  [[ -n $blocking ]] &&
    msg "[WARN] These PodDisruptionBudgets allow no disruption now and are not consulted, so the pods they guard on the k8s node[\"$knn\"] go at once:\n$blocking"

  return 0
}

import_ki_opt_vars() {
  ki_opt_root_path=$(grep -oP  "^ki_opt_root_path: \K(.+)" < "$vars_path")
  ki_opt_scripts_path=$(grep -oP  "^ki_opt_scripts_path: \K(.+)" < "$vars_path")
  ki_opt_bundle_path=$(grep -oP  "^ki_opt_bundle_path: \K(.+)" < "$vars_path")
  ki_opt_venv_path=$(grep -oP  "^ki_opt_venv_path: \K(.+)" < "$vars_path")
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
