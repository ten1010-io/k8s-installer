#!/usr/bin/env bash

SCRIPT_DIR_PATH=$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd -P)

print_usage() {
  cat <<EOF
Usage: $(basename "${BASH_SOURCE[0]}") [-h] [-v] [--vars-path path] [--peer-ip ip]
Available options:
-h, --help      Print this help and exit
-v, --verbose   Print script debug info
--vars-path     File path
--peer-ip       Internal address of the node being removed, by which its etcd
                member is found when it has no name. Can be given more than once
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
etcdctl_cmd=""

playbook=""
removed_node=""
target_node_op=""
force_drain=""
k8s_cp_nodes=""
ih_to_hostname_dict=""
etcd_members_json=""

main() {
  require_file_exists "$vars_path"
  import_ki_opt_vars
  setup_cmd_vars
  require_directory_exists "$ki_opt_root_path"
  validate_ki_opt_directory

  playbook=$($yq_cmd '.playbook' < "$vars_path")
  removed_node=$($yq_cmd '.target_nodes[0]' < "$vars_path")
  target_node_op=$($yq_cmd '.target_node_op' < "$vars_path")
  force_drain=$($yq_cmd '.ki_force_drain // false' < "$vars_path")
  # The list the inventory declares rather than the one of the nodes still
  # answering, because the node being removed may be a broken one, and whether
  # its etcd member has to go is decided by what it was, not by whether it is
  # still in the list of nodes to talk to
  k8s_cp_nodes=$($yq_cmd -o json '.k8s_cp_nodes_in_inventory' < "$vars_path")
  ih_to_hostname_dict=$($yq_cmd -o json '.ih_to_hostname_dict' < "$vars_path")

  [[ -z $removed_node ]] && exit 0
  [[ $target_node_op != "remove" ]] && exit 0

  # Established before anything is looked up rather than left to the lookups. Both
  # of those answer through a command substitution, where a die would end the
  # subshell and leave the caller reading an empty answer as "does not exist", so
  # an unreachable api server or an etcd without quorum would read as a node that
  # is already gone and the removal would report success having done nothing
  require_k8s_cluster_reachable
  require_etcd_quorum

  local removed_node_knn
  removed_node_knn=$(get_knn "$removed_node")

  if [[ $(k8s_node_exists "$removed_node_knn") = "true" ]]; then
    # Read before the node object is gone. A node of the broken_node group
    # reported no interfaces to the playbook, so --peer-ip has nothing for it,
    # and this is the address there is for it then
    add_peer_ips_of_k8s_node "$removed_node_knn"

    msg "[INFO] Deleting k8s node[\"$removed_node_knn\"]"
    delete_k8s_node "$removed_node_knn"
  fi

  if [[ $(is_k8s_cp "$removed_node") = "true" ]]; then
    delete_etcd_member_of_node "$removed_node_knn"
  fi

  return 0
}

get_knn() {
  local ih=$1

  convert_into_knn "$(get_hostname "$ih")"
  return 0
}

convert_into_knn() {
  local hostname=$1

  sed "s/_/-/g" <<< "${hostname,,}"

  return 0
}

get_hostname() {
  local ih=$1

  local hostname
  hostname=$($yq_cmd <<< "$ih_to_hostname_dict" ".$ih")
  [[ -z $hostname || $hostname = "null" ]] && die "[ERROR] Fail to get hostname for ih[\"$ih\"]"

  echo "$hostname"
}

require_k8s_cluster_reachable() {
  local output
  local exit_code=0
  output=$(kubectl get --raw /readyz 2>&1) || exit_code=$?

  [[ $exit_code != 0 ]] && die "[ERROR] K8s cluster not reachable from this node\n$output"

  return 0
}

# A linearizable read, so it answers whether the cluster can still be written to.
# Deleting the node and removing its etcd member are both writes
require_etcd_quorum() {
  local output
  local exit_code=0
  output=$($etcdctl_cmd --endpoints=https://127.0.0.1:2379 --command-timeout=10s endpoint health 2>&1) || exit_code=$?

  [[ $exit_code = 0 ]] && return 0

  # endpoint health commits a proposal, so a raised alarm fails it exactly the
  # way a lost quorum does, and the two want opposite answers: restoring etcd
  # over an alarm throws away everything written since the snapshot to undo what
  # a defragment undoes
  local alarms
  alarms=$(get_etcd_alarms)
  [[ -n $alarms ]] &&
    die "[ERROR] Etcd has raised an alarm on this cluster, so it is refusing the writes that removing this node needs. The cluster still has quorum:\n$alarms\nDefragment every member and disarm the alarm before running this again"

  die "[ERROR] Etcd cluster has no quorum. Restore etcd first\n$output"
}

# Empty when there is no alarm and empty again when the cluster can not be asked,
# which is what makes it worth asking after endpoint health has already failed: a
# cluster that has really lost quorum answers neither
get_etcd_alarms() {
  local output
  output=$($etcdctl_cmd --endpoints=https://127.0.0.1:2379 --command-timeout=10s alarm list 2>/dev/null) || return 0
  [[ -z ${output//[[:space:]]/} ]] && return 0

  echo "$output"

  return 0
}

k8s_node_exists() {
  local knn=$1

  local exit_code=0
  kubectl get node "$knn" > /dev/null 2>&1 || exit_code=$?
  if [[ $exit_code = 0 ]]; then echo "true"; else echo "false"; fi

  return 0
}

is_k8s_cp() {
  local ih=$1

  found=$($yq_cmd --null-input "$k8s_cp_nodes | .[] | select(. == \"$ih\")")
  if [[ -n $found ]]; then echo "true"; else echo "false"; fi

  return 0
}

# The member is found by its name or by its peer address. A member only gets its
# name when its etcd first starts, so the one a control plane join left behind
# before its etcd came up has none, and looking for it by name alone missed it:
# the node was taken out and its member stayed, counted in the quorum if it was
# a voting one, and holding the address the next join of the node needs. The
# peer address is what every member carries from the moment it is added.
#
# A learner is matched the same way and needs nothing else: a started one has
# a name, an unstarted one has its address
delete_etcd_member_of_node() {
  local knn=$1

  local peer_urls_json
  peer_urls_json=$(get_peer_urls_json)

  # Not in a command substitution, so a die here ends the script rather than
  # leaving an empty list to read as "no member"
  local members
  list_etcd_members
  members=$etcd_members_json

  local matched
  matched=$(KNN="$knn" PEER_URLS="$peer_urls_json" $yq_cmd -p json -o json -I0 \
    '[.members[] | select(.name == strenv(KNN) or ((.peerURLs // []) | any_c(. as $u | env(PEER_URLS) | any_c(. == $u))))]' \
    <<< "$members")

  local count
  count=$($yq_cmd -p json 'length' <<< "$matched")

  if [[ $count = 0 ]]; then
    [[ $peer_urls_json = "[]" ]] &&
      msg "[WARN] No address is known for node[\"$knn\"], so its etcd member was looked for by name only, and a member that never started has no name"
    return 0
  fi

  # Two members are two nodes as far as etcd is concerned, one carrying the name
  # and another the address. Which of them is this node is not something to
  # guess, and each removal takes a member off the cluster
  [[ $count != 1 ]] &&
    die "[ERROR] More than one etcd member matches node[\"$knn\"] by name or by peer address ($(get_peer_urls_text "$peer_urls_json")), so none of them was removed:\n$($yq_cmd -p json -o yaml <<< "$matched")\nRemove the ones that belong to this node with etcdctl member remove and run this again"

  local id name
  id=$($yq_cmd -p json '.[0].ID // ""' <<< "$matched")
  name=$($yq_cmd -p json '.[0].name // ""' <<< "$matched")
  [[ -z $id ]] && die "[ERROR] Etcd member of node[\"$knn\"] exists, but doesn't have a ID"

  if [[ -n $name ]]; then
    msg "[INFO] Deleting etcd member[\"$id\"] with name[\"$name\"]"
  else
    msg "[INFO] Deleting etcd member[\"$id\"] that never started, at $(get_peer_urls_text "$peer_urls_json")"
  fi
  $etcdctl_cmd member remove "$id"
}

# --hex so the ID is text: without it the ID is a JSON number past what a double
# holds and yq rounds it into the ID of no member. The --hex list of etcdctl 3.6
# leaves out isLearner, which nothing here needs
#
# stderr is kept apart: a warning etcdctl writes there would otherwise land in
# the json and fail the parse that follows
list_etcd_members() {
  local err_path
  err_path=$(mktemp)

  local exit_code=0
  etcd_members_json=$($etcdctl_cmd -w json --hex --command-timeout=10s member list 2>"$err_path") || exit_code=$?

  local err
  err=$(cat "$err_path")
  rm -f "$err_path"
  [[ $exit_code != 0 ]] && die "[ERROR] Fail to list etcd members\n$err$etcd_members_json"

  return 0
}

add_peer_ips_of_k8s_node() {
  local knn=$1

  local ips
  ips=$(kubectl get node "$knn" -o jsonpath='{range .status.addresses[?(@.type=="InternalIP")]}{.address}{"\n"}{end}' 2>/dev/null) || return 0

  local ip
  while read -r ip; do
    [[ -n $ip ]] && peer_ips+=("$ip")
  done <<< "$ips"

  return 0
}

get_peer_urls_json() {
  local json="["
  local sep=""
  local ip
  for ip in ${peer_ips[@]+"${peer_ips[@]}"}; do
    if [[ $ip == *:* ]]; then
      json+="$sep\"https://[$ip]:2380\""
    else
      json+="$sep\"https://$ip:2380\""
    fi
    sep=","
  done
  json+="]"

  echo "$json"
  return 0
}

get_peer_urls_text() {
  local json=$1

  $yq_cmd -p json 'unique | join(", ")' <<< "$json"
}

delete_k8s_node() {
  knn=$1

  # A node that can no longer be reached has no kubelet left to terminate its
  # pods, so a drain waits for pods that nothing is going to remove and times out,
  # which would leave the etcd member behind. Deleting the node object is what
  # releases them: the control plane cleans up the pods of a node that is gone
  #
  # -e force_drain= of remove-node.yml is what asks for the drain to go past
  # what it would otherwise refuse. drain-node.sh says what that is going to cost
  if [[ $playbook != "remove-broken-node" ]]; then
    local drain_args=(--vars-path "$vars_path")
    [[ $force_drain = "true" ]] && drain_args+=(--force)
    "$ki_opt_scripts_path"/k8s-node/drain-node.sh "${drain_args[@]}" "$knn"
  fi

  kubectl delete node "$knn"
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
