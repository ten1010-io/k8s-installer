#!/usr/bin/env bash

SCRIPT_DIR_PATH=$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd -P)

print_usage() {
  cat <<EOF
Usage: $(basename "${BASH_SOURCE[0]}") [-h] [-v] [--vars-path path] --peer-ip ip...
Available options:
-h, --help      Print this help and exit
-v, --verbose   Print script debug info
--vars-path     File path
--peer-ip       Address of a control plane node this run adds, once for each
EOF
  exit
}

parse_params() {
  vars_path=""
  peer_ips=()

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
    --peer-ip)
      [[ -z "${2-}" ]] && die "[ERROR] Missing required value for option: ${1-}"
      peer_ips+=("${2-}")
      shift
      ;;
    -?*) die "[ERROR] Unknown option: $1" ;;
    *) break ;;
    esac
    shift
  done

  args=("$@")

  [[ -z "${vars_path-}" ]] && die "[ERROR] Missing required option: --vars-path"
  [[ ${#peer_ips[@]} = 0 ]] && die "[ERROR] Missing required option: --peer-ip"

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
etcdctl_cmd=""

# Asked on a control plane node that stays, before add-node builds anything, when
# the run adds control plane nodes. Each of them joins by kubeadm putting an etcd
# member in, so the run is refused here when the members already there are not
# in a state to take one more:
#
# - a learner, or a member that was added and never started. Both are what a
#   join that failed half way leaves: kubeadm adds the new member as a learner,
#   which has no name until its etcd starts, and promotes it once it has caught
#   up. A second join beside one is two membership changes in flight, which etcd
#   is built to have one of at a time
# - a member whose peer address is one of the nodes being added. kubeadm would
#   meet it as an address already taken
# - a member that does not answer. A member is added on a cluster that can lose
#   one fewer once the new one votes, and a cluster of one healthy and one dead
#   member has no quorum the moment the second is promoted
#
# None of these is undone here. Which member is safe to take out is decided by
# whoever reads the list, so the refusal names each one and the command that
# takes it out.
#
# A count of voting members that comes out even is said, not refused: two
# members lose quorum when either one does, which one member does as well, and
# four tolerate the one failure three do. It is the way to three and to five,
# and a site can be on its way there
main() {
  require_file_exists "$vars_path"
  import_ki_opt_vars
  setup_cmd_vars
  require_directory_exists "$ki_opt_root_path"
  validate_ki_opt_directory

  local exit_code=0
  local members
  members=$(list_members) || exit_code=$?
  [[ $exit_code != 0 ]] &&
    die "[ERROR] Failed to list the etcd members of this cluster:\n$members"
  $yq_cmd -p json '.members' <<< "$members" > /dev/null 2>&1 ||
    die "[ERROR] etcdctl listed the etcd members as something that is not json:\n$members"

  local refusals=""
  local found

  # list_members marks isLearner on every member; name is empty or left out for
  # a member that never started
  found=$($yq_cmd -p json '.members[] | select(.isLearner == true) | .ID + " " + (.peerURLs | join(","))' <<< "$members")
  [[ -n $found ]] && refusals+="\nLearner members, which an earlier control plane join left before it was promoted:\n$found"

  found=$($yq_cmd -p json '.members[] | select(((.name // "") == "") and (.isLearner != true)) | .ID + " " + (.peerURLs | join(","))' <<< "$members")
  [[ -n $found ]] && refusals+="\nMembers that were added and never started:\n$found"

  local ip peer_url
  for ip in "${peer_ips[@]}"; do
    peer_url=$(to_peer_url "$ip")
    found=$(PEER_URL="$peer_url" $yq_cmd -p json '.members[] | select(.peerURLs | any_c(. == strenv(PEER_URL))) | .ID + " " + (.name // "")' <<< "$members")
    [[ -n $found ]] && refusals+="\nA member already has the peer address $peer_url of a node this run adds:\n$found"
  done

  if [[ -n $refusals ]]; then
    die "[ERROR] The etcd members of this cluster are not ready for a control plane node to join:$refusals\n\nEach line is the member id and what it is. A member that is no node of this cluster is taken out on a control plane node that stays, with:\n  sudo etcdctl --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/peer.crt --key=/etc/kubernetes/pki/etcd/peer.key member remove <id>\nA node that did join but failed after is taken out with remove-node.yml instead. Run add-node again after"
  fi

  # --cluster asks every member at its own client address rather than the one
  # this node runs
  local health
  exit_code=0
  health=$($etcdctl_cmd --endpoints=https://127.0.0.1:2379 --command-timeout=10s endpoint health --cluster 2>&1) || exit_code=$?
  [[ $exit_code != 0 ]] &&
    die "[ERROR] Not every etcd member of this cluster is healthy, and adding a member to it brings it closer to losing quorum. Bring the member back, or take it out, before adding a control plane node:\n$health"

  local voting after
  voting=$($yq_cmd -p json '[.members[] | select(.isLearner != true)] | length' <<< "$members")
  after=$((voting + ${#peer_ips[@]}))
  msg "[INFO] Etcd has $voting voting members, all healthy; this run takes it to $after"

  if (( after % 2 == 0 )); then
    if (( after == 2 )); then
      msg "[WARN] Etcd will have 2 members. Two members lose quorum when either one fails, so this cluster tolerates no more failures than it did with one, and now on two machines. Add a third control plane node next"
    else
      msg "[WARN] Etcd will have $after members, an even number. It tolerates $(( (after - 1) / 2 )) failed members, as $((after - 1)) members do. Add one more control plane node to tolerate $(( after / 2 ))"
    fi
  fi

  return 0
}

# The member list as json on stdout. When it can not be had, what went wrong is
# on stdout instead and the return is 1. What etcdctl says on stderr beside a
# list that came back is dropped, as it would otherwise be parsed as part of it.
#
# Every member carries isLearner. The --hex list, whose ids are the ones member
# remove takes, leaves isLearner out even for a learner (etcdctl 3.6.14), and the
# list without --hex has it but gives the ids as numbers past what a float holds.
# So the learners are read from the second by their peer addresses and marked on
# the first
list_members() {
  local output learner_urls
  if ! output=$($etcdctl_cmd --endpoints=https://127.0.0.1:2379 --command-timeout=10s -w json --hex member list 2>/dev/null); then
    $etcdctl_cmd --endpoints=https://127.0.0.1:2379 --command-timeout=10s -w json --hex member list 2>&1 || true
    return 1
  fi

  if ! learner_urls=$($etcdctl_cmd --endpoints=https://127.0.0.1:2379 --command-timeout=10s -w json member list 2>&1 |
    $yq_cmd -p json -o json -I0 '[.members[] | select(.isLearner == true) | (.peerURLs // [])[]]' 2>&1); then
    echo "etcdctl listed the members but which of them are learners could not be read:"
    echo "$learner_urls"
    return 1
  fi

  LEARNER_URLS="$learner_urls" $yq_cmd -p json -o json -I0 '.members[] |= (.isLearner = ([(.peerURLs // [])[] as $u | env(LEARNER_URLS)[] | select(. == $u)] | length > 0))' <<< "$output" 2>&1
}

# The address kubeadm gives the etcd of a control plane node it joins: the
# advertise address of the node and the peer port. 2380 is the peer port of
# kubeadm and nothing in this installer changes it; a site that moved it with
# k8s_etcd_extra_args would have members this does not find
to_peer_url() {
  local ip=$1

  if [[ $ip == *:* ]]; then
    echo "https://[$ip]:2380"
  else
    echo "https://$ip:2380"
  fi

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
  etcdctl_cmd="etcdctl --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/peer.crt --key=/etc/kubernetes/pki/etcd/peer.key"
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
