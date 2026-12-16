#!/usr/bin/env bash

SCRIPT_DIR_PATH=$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd -P)

print_usage() {
  cat <<EOF
Usage: $(basename "${BASH_SOURCE[0]}") [-h] [-v] [--vars-path path] --peer-ip ip
Available options:
-h, --help      Print this help and exit
-v, --verbose   Print script debug info
--vars-path     File path
--peer-ip       Address of the control plane node whose join failed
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

# Takes out the etcd member a control plane join that failed left behind, run
# on a control plane node that stays.
#
# kubeadm adds the member of the joining node as a learner and promotes it once
# its etcd has caught up. A join that fails before the promotion leaves the
# learner, or a member that never started and so has no name, and either one is
# found here by its peer address, the one thing it is sure to carry. Both are
# taken out: neither votes, so the quorum of the cluster is the same without
# them, and the next join of the node meets an address already taken while they
# are there. remove-node.yml finds members by name and can not see the second.
#
# A member that started and was promoted is left. It votes and holds the data,
# and whether the node it is on stays is the decision remove-node.yml makes for
# the whole node; taking its member out from under a running etcd is a member
# that crash loops on a node the cluster still lists.
#
# Says what it did and exits 0 whatever it found, since it runs where a join has
# already failed and it is that failure the run stops on. What it said is on
# stderr; stdout is one word for add-k8s-node.yml to act on: removed or absent
# when the node holds no etcd member now, kept when its started member was left,
# unknown when etcd could not be asked or the removal failed
main() {
  require_file_exists "$vars_path"
  import_ki_opt_vars
  setup_cmd_vars
  require_directory_exists "$ki_opt_root_path"
  validate_ki_opt_directory

  local peer_url
  peer_url=$(to_peer_url "${peer_ips[0]}")

  local exit_code=0
  local members
  members=$(list_members) || exit_code=$?
  if [[ $exit_code != 0 ]] || ! $yq_cmd -p json '.members' <<< "$members" > /dev/null 2>&1; then
    msg "[WARN] Could not list the etcd members to look for one at $peer_url:\n$members"
    echo "unknown"
    return 0
  fi

  local member
  member=$(PEER_URL="$peer_url" $yq_cmd -p json -o json -I0 '.members[] | select(.peerURLs | any_c(. == strenv(PEER_URL)))' <<< "$members")
  if [[ -z $member ]]; then
    msg "[INFO] Etcd has no member at $peer_url; the join failed before it added one"
    echo "absent"
    return 0
  fi

  local id name learner
  id=$($yq_cmd -p json '.ID' <<< "$member")
  name=$($yq_cmd -p json '.name // ""' <<< "$member")
  learner=$($yq_cmd -p json '.isLearner // false' <<< "$member")

  if [[ $learner != "true" && -n $name ]]; then
    msg "[WARN] Etcd member $id ($name) at $peer_url started and votes, so it is left in. Take the node out with remove-node.yml, which removes the member with it, before adding it again"
    echo "kept"
    return 0
  fi

  local output
  exit_code=0
  output=$($etcdctl_cmd --endpoints=https://127.0.0.1:2379 --command-timeout=10s member remove "$id" 2>&1) || exit_code=$?
  if [[ $exit_code != 0 ]]; then
    msg "[WARN] Failed to take out etcd member $id at $peer_url, which the failed join left:\n$output"
    echo "unknown"
    return 0
  fi

  msg "[INFO] Took out etcd member $id at $peer_url, which the failed join left $( [[ $learner == "true" ]] && echo "as a learner" || echo "unstarted" )"
  echo "removed"

  return 0
}

# See check-etcd-for-cp-join.sh for both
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
