#!/usr/bin/env bash

SCRIPT_DIR_PATH=$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd -P)

print_usage() {
  cat <<EOF
Usage: $(basename "${BASH_SOURCE[0]}") [-h] [-v] [--node name] [--metrics-path path]
Available options:
-h, --help      Print this help and exit
-v, --verbose   Print script debug info
--node          Name to report this node under
--metrics-path  Write what was measured to this file, in the prometheus text
                format a node exporter textfile collector reads, instead of
                printing it
EOF
  exit
}

parse_params() {
  node=""
  metrics_path=""

  while :; do
    case "${1-}" in
    -h | --help) print_usage ;;
    -v | --verbose) set -x ;;
    --no-color) NO_COLOR=1 ;;
    --node)
      [[ -z "${2-}" ]] && die "[ERROR] Missing required value for option: ${1-}"
      node="${2-}"
      shift
      ;;
    --metrics-path)
      [[ -z "${2-}" ]] && die "[ERROR] Missing required value for option: ${1-}"
      metrics_path="${2-}"
      shift
      ;;
    -?*) die "[ERROR] Unknown option: $1" ;;
    *) break ;;
    esac
    shift
  done

  args=("$@")

  [[ -z "${node-}" ]] && die "[ERROR] Missing required option: --node"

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

# The configuration kubelet is running with. kubeadm writes it from the cluster
# baseline and the patch of this node, and it is the file kubelet is started
# with, so it is what the node runs rather than what the inventory meant
#
# Overridable so that this can be pointed at a file of a test, the way the sysfs
# paths of reserved-cpus-common.sh are
KUBELET_CONFIG_PATH=${KUBELET_CONFIG_PATH:-/var/lib/kubelet/config.yaml}

# Where the tasks of this node and the cgroup of each are read from. Overridable
# for the same reason
PROC_PATH=${PROC_PATH:-/proc}

# How a set of cpus is laid over the cores and the numa nodes of this machine.
# See reserved-cpus-common.sh
source "$SCRIPT_DIR_PATH"/reserved-cpus-common.sh

# Says which cpu, memory and topology policies kubelet runs under on this node,
# for a monitoring system to read.
#
# What this is for is a node whose pods are virtual machines pinned to a numa
# node: a scheduler sends them to the node for its label, and whether the node
# actually pins is decided by three keys in a file on the node that nothing
# outside it can see. A label and a policy drift apart the moment somebody edits
# one of them, and the pod that lands on the wrong kind of node runs - slower, or
# across the interconnect from its gpu - rather than failing. Exporting the
# policies beside the label is what lets the two be compared.
#
# Read off the file rather than asked of kubelet. kubelet does answer, over
# /configz with a client certificate, and the file is what that answer is made
# from. A kubelet that is not running has no /configz and still has the file,
# and the file is what it will come up with.
#
# The cpus kubelet keeps for the system are said with them, counted on each numa
# node, because that is the other half of what a numa node of this machine has
# to hand out. Read off the same file for the same reason: what is exported is
# the set in force, which the inventory only says once it has been applied. See
# reserved_metrics_text
#
# So are the vhost workers of the virtual machines of the node and how many of
# them are outside the cgroup of a pod. See vhost_metrics_text
main() {
  local cpu_static=0
  local memory_static=0
  local topology_policy

  [[ $(policy_of cpuManagerPolicy none) = "static" ]] && cpu_static=1
  # kubelet spells this one with a capital, Static and None
  [[ $(policy_of memoryManagerPolicy None) = "Static" ]] && memory_static=1
  topology_policy=$(policy_of topologyManagerPolicy none)

  if [[ -n $metrics_path ]]; then
    write_metrics_file "$cpu_static" "$memory_static" "$topology_policy"
  else
    print_metrics "$cpu_static" "$memory_static" "$topology_policy"
  fi

  exit 0
}

# The value of a top level key of the kubelet configuration, or the default
# kubelet applies when the key is not written. The file is one document with its
# policies at the top level, which is how kubeadm writes it, so a key is the line
# that starts with its name. A node with no file at all - kubelet not installed,
# or taken away - runs no policy, and the defaults are the answer for it too
policy_of() {
  local key=$1
  local default=$2
  local value=""

  [[ -f $KUBELET_CONFIG_PATH ]] &&
    value=$(grep -oP "^$key:\s*\K\S+" "$KUBELET_CONFIG_PATH" | tr -d '"' || true)

  echo "${value:-$default}"

  return 0
}

print_metrics() {
  metrics_text "$1" "$2" "$3"
  reserved_metrics_text
  vhost_metrics_text

  return 0
}

metrics_text() {
  cat <<EOF
# HELP ki_node_kubelet_cpu_manager_static Whether kubelet of this node gives whole cpus to Guaranteed pods that ask for them
# TYPE ki_node_kubelet_cpu_manager_static gauge
ki_node_kubelet_cpu_manager_static $1
# HELP ki_node_kubelet_memory_manager_static Whether kubelet of this node pins the memory of Guaranteed pods to a numa node
# TYPE ki_node_kubelet_memory_manager_static gauge
ki_node_kubelet_memory_manager_static $2
# HELP ki_node_kubelet_topology_manager_policy The topology manager policy kubelet of this node runs under, in the label
# TYPE ki_node_kubelet_topology_manager_policy gauge
ki_node_kubelet_topology_manager_policy{policy="$3"} 1
EOF
}

# The cpus reservedSystemCPUs names, counted on each numa node that has cpus, and
# the cores it holds some threads of and not all.
#
# A numa node with none is written as 0 rather than left out, so that "a numa
# node with nothing reserved" is a value to compare against and not a series
# that is missing. A node that names no set writes neither metric: kubelet then
# picks the cpus itself, as many as its cpu reservations add up to, and a 0
# would say that nothing is reserved where the truth is that this can not see
# which. The same goes for a machine that does not say which cpus it has.
#
# Counted in threads, which is the unit of the set. The half reserved cores are
# counted under any policy: whether one matters is for whoever reads it beside
# ki_node_kubelet_cpu_manager_static to say
reserved_metrics_text() {
  local reserved_cpu_set
  reserved_cpu_set=$(policy_of reservedSystemCPUs "")

  [[ -n $reserved_cpu_set && -n $(online_cpu_list) ]] || return 0

  load_reserved_cpus "$reserved_cpu_set"

  local id
  local count
  local whole

  echo "# HELP ki_node_kubelet_reserved_system_cpus The cpus kubelet of this node keeps for the system on each numa node, in threads"
  echo "# TYPE ki_node_kubelet_reserved_system_cpus gauge"
  while IFS=$'	' read -r id count whole; do
    echo "ki_node_kubelet_reserved_system_cpus{numa=\"$id\"} $count"
  done < <(numa_reserved_lines)

  echo "# HELP ki_node_kubelet_reserved_system_cpus_half_cores The cores kubelet of this node keeps some threads of for the system and not all"
  echo "# TYPE ki_node_kubelet_reserved_system_cpus_half_cores gauge"
  echo "ki_node_kubelet_reserved_system_cpus_half_cores $(half_reserved_core_lines | grep -c . || true)"

  return 0
}

# The vhost workers of this node, and those of them that are not in the cgroup of
# a pod.
#
# A vhost worker moves the network traffic of a virtio nic of a virtual machine
# and does that on whatever cpu it runs on. In the cgroup of the qemu it serves
# it runs on the cpus of that virtual machine; outside it, on any cpu of the
# node - the ones kubelet keeps for the system and the exclusive cores of other
# pods included. Which of the two a node gets is decided by its kernel, and
# check-reserved-cpus.sh says at the end of a run when the kernel is one that
# leaves them out. This counts what has actually happened, on the node as it
# runs now.
#
# A worker is a task named vhost-<pid of the qemu>, in one of two shapes. Up to
# 6.3 it is a kernel thread of its own, a child of kthreadd, and shows as a
# process. From 6.4 it is a thread of the qemu and shows only among the tasks of
# that process. Both are a task under /proc/<pid>/task/, so that is where they
# are looked for, and the cgroup asked is that of the task. A node with no
# virtual machine writes 0 for both, which is a value and not a missing series
vhost_metrics_text() {
  local comm_path
  local comm
  local cgroup
  local workers=0
  local outside=0

  for comm_path in "$PROC_PATH"/[0-9]*/task/[0-9]*/comm; do
    # A task that ended since the glob was expanded is one there is nothing to
    # say about
    { read -r comm < "$comm_path"; } 2>/dev/null || continue
    [[ $comm =~ ^vhost-[0-9]+$ ]] || continue
    cgroup=$(cpu_cgroup_of "${comm_path%/comm}"/cgroup) || continue

    workers=$(( workers + 1 ))
    [[ $cgroup = *kubepods* ]] || outside=$(( outside + 1 ))
  done

  cat <<EOF
# HELP ki_node_vhost_workers The vhost workers of this node, which move the network traffic of its virtual machines
# TYPE ki_node_vhost_workers gauge
ki_node_vhost_workers $workers
# HELP ki_node_vhost_workers_outside_pod_cgroup The vhost workers of this node that are not in the cgroup of a pod, and so run on any of its cpus
# TYPE ki_node_vhost_workers_outside_pod_cgroup gauge
ki_node_vhost_workers_outside_pod_cgroup $outside
EOF

  return 0
}

# The cgroup that decides which cpus a task runs on, as the cgroup file of the
# task says. Under cgroup v2 that is the one line 0::<path>. Under cgroup v1 it
# is a line per hierarchy, and the one that holds the cpus is that of cpuset,
# which is taken over the line of v2 when a node mounts both. Fails when the
# task is gone
cpu_cgroup_of() {
  local line
  local unified=""
  local cpuset=""
  local cpuset_line='^[0-9]+:([^:]*,)?cpuset(,[^:]*)?:(.*)$'
  local unified_line='^0::(.*)$'

  {
    while IFS= read -r line; do
      if [[ $line =~ $cpuset_line ]]; then
        cpuset=${BASH_REMATCH[3]}
      elif [[ $line =~ $unified_line ]]; then
        unified=${BASH_REMATCH[1]}
      fi
    done < "$1"
  } 2>/dev/null || return 1

  echo "${cpuset:-$unified}"

  return 0
}

# Replaced rather than appended to, and moved into place, because a collector
# reads whatever is there when it is scraped. check-kernel-args.sh is the same
# shape for the same reason
write_metrics_file() {
  mkdir -p "$(dirname "$metrics_path")"

  {
    metrics_text "$1" "$2" "$3"
    reserved_metrics_text
    vhost_metrics_text
  } > "$metrics_path".tmp

  chmod 0644 "$metrics_path".tmp
  mv -f "$metrics_path".tmp "$metrics_path"

  return 0
}

main
