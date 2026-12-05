# shellcheck shell=bash
#
# Sourced by install-packages.sh and by setup-venv.sh, after the cli template of
# each, which is where msg and die come from. Both lay the rpms of the bundle
# onto a node, and both have to agree on which of them the node keeps instead:
# plan-rpm-install.py says why, and the reasons are printed with the install.
#
# The plan is made once, over every rpm the install is about to lay down, and
# the directories are then installed one by one from it. A plan made per
# directory is a different plan: the packages of one source rpm are kept
# together only when they are planned together, and the library a node holds
# newer sits in an early directory while the devel package built with it sits
# in the last one. Planned alone, that one went in and rpm refused it on the
# version the library of the node no longer has

RPM_COMMON_DIR_PATH=$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd -P)
RPM_PLANNER_PATH="$RPM_COMMON_DIR_PATH/plan-rpm-install.py"

# The key an rpm is planned under: its path made canonical, so that a directory
# may name it another way than the plan was given it, relative or through a
# link, and still find it
rpm_plan_key() {
  realpath -m "$1"
}

# What rpm_plan_install decided for each rpm, by the path it was given as:
# "install", "skip", or "installed" once rpm_install_planned has handed it over
declare -A rpm_plan_action=()
declare -A rpm_plan_reason=()

# How many rpms the last rpm_install_planned handed to rpm. setup scripts read
# it to skip what only matters when something was installed, such as
# re-executing systemd after its own package
rpm_installed_count=0

# The python of the os rather than the one of the venv, which may not exist yet
# and has no rpm module either. dnf is written in python and runs on the rpm
# module, so every rhel this supports has one: platform-python on 8, python3 on
# 9 and 10
rpm_python() {
  local candidate
  for candidate in /usr/libexec/platform-python /usr/bin/python3; do
    [[ -x $candidate ]] || continue
    "$candidate" -c "import rpm" &>/dev/null || continue
    echo "$candidate"
    return 0
  done

  die "[ERROR] No python with the rpm module on this node, which the package plan is made with. dnf needs one, so this node has none of python3-rpm or platform-python"
}

# plan-rpm-install.py over files. Arguments up to "--" go to the planner as they
# are, the files after it
rpm_plan() {
  local planner_args=()
  while [[ $# -gt 0 && $1 != "--" ]]; do
    planner_args+=("$1")
    shift
  done
  shift

  [[ $# -eq 0 ]] && return 0

  "$(rpm_python)" "$RPM_PLANNER_PATH" "${planner_args[@]}" "$@"
}

# Plans an install: every rpm of it at once, whichever directory each is in.
#
#   rpm_plan_install [planner args] -- <rpm files>
#
# Made after the install has erased what it erases, so that what dnf took away
# with them is planned as absent rather than as the node holding it
rpm_plan_install() {
  rpm_plan_action=()
  rpm_plan_reason=()

  local plan
  plan=$(rpm_plan "$@") || die "[ERROR] Failed to plan the rpms of the bundle"

  local action
  local path
  local reason
  local key
  while IFS=$'\t' read -r action path reason; do
    [[ -z $action ]] && continue
    key=$(rpm_plan_key "$path")
    rpm_plan_action["$key"]=$action
    rpm_plan_reason["$key"]=$reason
  done <<< "$plan"

  return 0
}

# What is already installed at the bundled version goes by in silence: an
# update finds most of the bundle that way, and the lines that matter would
# drown among them. A copy of an rpm that another directory also holds says
# which directory hands it over. The rest is the node keeping its own, and why
rpm_say_skipped() {
  local path=$1
  local reason=$2

  case $reason in
    *" is installed") ;;
    *" is planned as "*) msg "[INFO] $(basename "$path") is handed over with another directory: $reason" ;;
    *) msg "[INFO] Keeping what the node holds instead of $(basename "$path"): $reason" ;;
  esac

  return 0
}

# Installs the rpms of one directory that the plan says go in, after rpm has
# said the transaction holds.
#
#   rpm_install_planned <label> <rpm files>
#
# --force is what --oldpackage and --replacepkgs were before: a package the
# release declares goes in at its version even where the node holds another.
# The dependencies that would have been downgraded by it are no longer in the
# list
rpm_install_planned() {
  local label=$1
  shift

  local to_install=()
  local path
  local key
  for path in "$@"; do
    key=$(rpm_plan_key "$path")
    case ${rpm_plan_action["$key"]-} in
      install)
        to_install+=("$path")
        ;;
      skip)
        rpm_say_skipped "$path" "${rpm_plan_reason["$key"]}"
        ;;
      installed)
        ;;
      *)
        die "[ERROR] rpm[\"$path\"] was not planned. rpm_plan_install is given every rpm before any directory is installed"
        ;;
    esac
  done

  rpm_installed_count=${#to_install[@]}
  [[ $rpm_installed_count = 0 ]] && return 0

  local test_output
  test_output=$(rpm -Uvh --test --force "${to_install[@]}" 2>&1) ||
    die "[ERROR] rpm refuses the packages of [\"$label\"] on this node, and nothing of them was installed:\n$test_output"

  rpm -Uvh --force "${to_install[@]}"

  for path in "${to_install[@]}"; do
    rpm_plan_action["$(rpm_plan_key "$path")"]="installed"
  done

  return 0
}

# Plans and installs one set of rpms that is the whole of an install, which is
# what setup-venv.sh lays down: one directory, planned as itself.
#
#   rpm_install_files <label> [planner args] -- <rpm files>
rpm_install_files() {
  local label=$1
  shift

  rpm_plan_install "$@"

  while [[ $# -gt 0 && $1 != "--" ]]; do
    shift
  done
  shift

  rpm_install_planned "$label" "$@"

  return 0
}

# Plans every directory of an install at once, as the node will be once the
# names given are erased, and has rpm try what the install will do with it
# without changing anything.
#
#   rpm_require_installable <erased name>... -- [planner args] -- <rpm files>
#
# The install erases packages before it lays anything down, chrony among them,
# and a refusal that comes after that leaves a node with no time service. So
# the refusal comes first. The rpms are given in the order their directories
# are installed in, which is what rpm_test_in_turn tries them in
rpm_require_installable() {
  local erased=()
  while [[ $# -gt 0 && $1 != "--" ]]; do
    erased+=("$1")
    shift
  done
  shift

  local assume_args=()
  local name
  for name in "${erased[@]}"; do
    assume_args+=(--assume-absent "$name")
  done

  local plan
  plan=$(rpm_plan "${assume_args[@]}" "$@") || die "[ERROR] Failed to plan the rpms of the bundle"

  local left_out
  left_out=$(rpm_plan_left_out <<< "$plan")
  [[ -n $left_out ]] &&
    die "[ERROR] The bundle can not put a package this installer needs on this node, and the node does not hold it. Nothing was changed:\n${left_out}\n$RPM_LEFT_OUT_ADVICE"

  local to_install=()
  mapfile -t to_install < <(rpm_plan_installs <<< "$plan")

  local problems
  problems=$(rpm_test_in_turn "${erased[@]}" -- "${to_install[@]}") ||
    die "[ERROR] rpm refuses the packages of the bundle on this node. Nothing was changed:\n$problems\n$RPM_INSTALLED_ADVICE"

  return 0
}

RPM_LEFT_OUT_ADVICE="The node holds a package built from the same source newer than the bundle carries it, and the installer does not move a node back. Install the package from the repository of the node at the version the node is on, or use a bundle whose packages are at least as new as the node"

RPM_INSTALLED_ADVICE="A package listed as \"needed by (installed)\" is one this node holds that the bundle would break. Remove it if the node does not need it, or install it at the version it asks for"

# The rpms a plan, read on stdin, says go in, one path per line
rpm_plan_installs() {
  local action
  local path
  local reason
  while IFS=$'\t' read -r action path reason; do
    [[ $action = "install" ]] && printf '%s\n' "$path"
  done

  return 0
}

# The packages a plan, read on stdin, leaves out that the installer needs and
# the node does not hold, one indented line each.
#
# A package left out with its source is one the node does not need unless
# something says so, and rpm speaks for what the other packages need. It can
# not speak for the installer: the package a directory is named for is there
# because a script of this installer runs what it lays down, and the plan
# leaves it out like any other when the node holds another package of its
# source newer than the bundle - libnfsidmap beside nfs-utils on a node one
# minor ahead of the bundle. The install then ended well with no nfs-utils on
# the node, and the script that starts its services was the one to fail,
# naming this one
rpm_plan_left_out() {
  local action
  local path
  local reason
  local package
  while IFS=$'\t' read -r action path reason; do
    [[ $action = "skip" && $reason = "source "*" is kept: "* ]] || continue
    package=$(rpm -qp --queryformat '%{NAME}' "$path" 2>/dev/null || true)
    [[ -n $package && $package = "$(basename "$(dirname "$path")")" ]] || continue
    rpm -q "$package" &>/dev/null && continue
    printf '\tpackage["%s"] from %s: %s\n' "$package" "$(basename "$path")" "$reason"
  done

  return 0
}

# Has rpm try to lay the rpms given down onto the node, as it will be once the
# names given are erased, and changes nothing. Prints what rpm refuses and
# fails when it refuses anything.
#
#   rpm_test_problems <erased name>... -- <rpm files>
#
# What rpm reports about a package that is about to be erased is left out:
# that is the erase doing what it is for
rpm_test_problems() {
  local erased=()
  while [[ $# -gt 0 && $1 != "--" ]]; do
    erased+=("$1")
    shift
  done
  shift

  [[ $# = 0 ]] && return 0

  local test_output
  test_output=$(rpm -Uvh --test --force "$@" 2>&1) && return 0

  local problems=$test_output
  if [[ ${#erased[@]} -gt 0 ]]; then
    local erased_pattern
    erased_pattern=$(IFS='|'; echo "${erased[*]}")
    problems=$(grep -E $'^\t' <<< "$test_output" | grep -Ev "(^|[[:space:](])(${erased_pattern})([-[:space:]]|$)" || true)
  else
    problems=$(grep -E $'^\t' <<< "$test_output" || echo "$test_output")
  fi
  [[ -z $problems ]] && return 0

  printf '%s\n' "$problems"

  return 1
}

# Has rpm try the rpms given the way the install lays them down: a directory at
# a time, in the order given, each onto the node the directories before it
# left. Prints what rpm refuses, under the directory whose turn it is, and
# fails when it refuses anything.
#
#   rpm_test_in_turn <erased name>... -- <rpm files, a directory after another>
#
# Trying them all as one transaction is not the same question. It said yes to a
# node that held libselinux-devel at the version of its libselinux: the bundle
# carries libselinux-devel too, in its last directory, so the transaction that
# raised both together held. The install raised libselinux with nfs-utils, the
# first directory, and rpm refused that one on the libselinux-devel the node
# still had - after chrony had been erased.
#
# So each directory is tried together with every one before it. The node a
# directory is laid onto is the one those left, and rpm checks what a
# transaction leaves: a directory goes in alone exactly when the node holds
# together once it is in, and that is what trying it with the ones before it
# asks. What a directory was refused for is not said again for the ones after
# it, which are refused for it as well
rpm_test_in_turn() {
  local erased=()
  while [[ $# -gt 0 && $1 != "--" ]]; do
    erased+=("$1")
    shift
  done
  shift

  local files=("$@")
  local said=""
  local report=""
  local i
  local dir
  local problems
  local line
  local fresh
  for ((i = 0; i < ${#files[@]}; i++)); do
    dir=$(dirname "${files[$i]}")
    # The last rpm of a directory is where its turn ends
    [[ $((i + 1)) -lt ${#files[@]} && $(dirname "${files[$((i + 1))]}") = "$dir" ]] && continue

    problems=$(rpm_test_problems "${erased[@]}" -- "${files[@]:0:$((i + 1))}") && continue

    fresh=""
    while IFS= read -r line; do
      [[ -z $line ]] && continue
      grep -qxF -- "$line" <<< "$said" && continue
      fresh+="$line"$'\n'
    done <<< "$problems"
    said+="$problems"$'\n'
    [[ -n $fresh ]] && report+="  directory[\"$(basename "$dir")\"]:"$'\n'"$fresh"
  done

  [[ -z $said ]] && return 0

  printf '%s' "$report"

  return 1
}
