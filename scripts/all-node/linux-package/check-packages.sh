#!/usr/bin/env bash

SCRIPT_DIR_PATH=$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd -P)

print_usage() {
  cat <<EOF
Usage: $(basename "${BASH_SOURCE[0]}") [-h] [-v] --root-path path [--venv] [--kernel] [--packages]
       [--k8s-minor-version minor] [--principal name]...
Available options:
-h, --help            Print this help and exit
-v, --verbose         Print script debug info
--root-path           Directory the installer is deployed to
--venv                Try what setup-venv.sh lays down
--kernel              Try the kernel setup-kernel.sh lays down
--packages            Try what install-packages.sh lays down
--k8s-minor-version   The kubernetes minor whose packages install-packages.sh lays down
--principal           A package release.yml declares. Given once per package
EOF
  exit
}

parse_params() {
  ki_opt_root_path=""
  with_venv="false"
  with_kernel="false"
  with_packages="false"
  k8s_minor_version=""
  principals=()

  while :; do
    case "${1-}" in
    -h | --help) print_usage ;;
    -v | --verbose) set -x ;;
    --no-color) NO_COLOR=1 ;;
    --venv) with_venv="true" ;;
    --kernel) with_kernel="true" ;;
    --packages) with_packages="true" ;;
    --root-path)
      [[ -z "${2-}" ]] && die "[ERROR] Missing required value for option: ${1-}"
      ki_opt_root_path="${2-}"
      shift
      ;;
    --k8s-minor-version)
      [[ -z "${2-}" ]] && die "[ERROR] Missing required value for option: ${1-}"
      k8s_minor_version="${2-}"
      shift
      ;;
    --principal)
      [[ -z "${2-}" ]] && die "[ERROR] Missing required value for option: ${1-}"
      principals+=("${2-}")
      shift
      ;;
    -?*) die "[ERROR] Unknown option: $1" ;;
    *) break ;;
    esac
    shift
  done

  args=("$@")

  [[ -z "${ki_opt_root_path-}" ]] && die "[ERROR] Missing required option: --root-path"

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

# Tries, before anything of the node is changed, whether the packages the run
# is about to lay down can go onto it, and says what stands in the way.
#
# setup-venv.sh, setup-kernel.sh and install-packages.sh each refuse a node
# before they change it, but each only for itself and only when its turn comes.
# By the time install-packages.sh refused a node for a package of its own that
# pinned a library of the bundle, the run had made the venv, given the node its
# kernel and rebooted it, and every one of the nodes behind it had been through
# the same for nothing. So the playbooks run this on every node first, and
# gather what each node says before any of them is touched: a site learns of
# every node that needs work in one run, rather than one node per run.
#
# What is tried is what those scripts will do, in the order they will do it,
# with their own lists (package-sets.sh) and their own plan (rpm-common.sh and
# deb-common.sh). setup-venv.sh runs first and tries its own transaction alone,
# so that one is tried alone here too; install-packages.sh then works on the
# node setup-venv.sh left, so it is tried after what setup-venv.sh laid down.
# It hands rpm and dpkg a directory at a time, and a node that holds together
# once everything is in can still refuse a directory on the way, so it is tried
# a directory at a time as well (rpm_test_in_turn and deb_test_in_turn). Every
# name of the bundle sits at one version across its directories (the packages
# of kubernetes aside, of which one minor is taken), so what one directory
# lays down is what another would. The kernel of rhel 10 goes in beside the running one rather than
# over it, which rpm can not be asked in the same transaction, so it is tried
# on its own.
#
# Only what rpm and apt can see is tried: what each package declares it needs.
# A library a binary links against at a symbol version is among that, since
# rpm writes it into the requirements of the package (libcrypto.so.3 at
# OPENSSL_3.3.0, for the python of the bundle).
#
# Prints what it found on stdout, which is what the playbook shows, and exits
# with 1 when the node can not take the packages as it is

# shellcheck source=rpm-common.sh
source "$SCRIPT_DIR_PATH/rpm-common.sh"
# shellcheck source=deb-common.sh
source "$SCRIPT_DIR_PATH/deb-common.sh"
# shellcheck source=package-sets.sh
source "$SCRIPT_DIR_PATH/package-sets.sh"
# shellcheck source=../kernel/kernel-common.sh
source "$SCRIPT_DIR_PATH/../kernel/kernel-common.sh"

UBUNTU2204_SUPPORTED_MINOR_VERSION=5
UBUNTU2404_SUPPORTED_MINOR_VERSION=5
UBUNTU2604_SUPPORTED_MINOR_VERSION=1
RHEL8_SUPPORTED_MINOR_VERSION=10
RHEL9_SUPPORTED_MINOR_VERSION=9
RHEL10_SUPPORTED_MINOR_VERSION=3

ki_opt_scripts_path="$ki_opt_root_path/scripts"
ki_opt_bundle_path="$ki_opt_root_path/bundle"

arch=$(uname -m)
yq_cmd="$ki_opt_bundle_path/bin/$arch/yq"

os_info=""
os_distribution=""
os_major_version=""
os_minor_version=""

# What is found, by the step that would have found it. Printed together at
# the end
report=""
# The packages of the node that keep the bundle out, by name, and what was
# said of each: the planner keeping a source for one, or rpm and apt naming one
declare -A blockers=()
# Every deb of the bundle an ubuntu was planned over, which is where the
# version a package of the node would have to be at is read from
ubuntu_bundled_files=()

main() {
  require_directory_exists "$ki_opt_root_path"
  require_directory_exists "$ki_opt_scripts_path"
  require_directory_exists "$ki_opt_bundle_path"
  get_os_version

  local os_dir=""
  if [[ $os_distribution = "ubuntu" && $os_major_version = "22.04" && $os_minor_version -le "$UBUNTU2204_SUPPORTED_MINOR_VERSION" ]]; then
    os_dir="ubuntu22.04"
  elif [[ $os_distribution = "ubuntu" && $os_major_version = "24.04" && $os_minor_version -le "$UBUNTU2404_SUPPORTED_MINOR_VERSION" ]]; then
    os_dir="ubuntu24.04"
  elif [[ $os_distribution = "ubuntu" && $os_major_version = "26.04" && $os_minor_version -le "$UBUNTU2604_SUPPORTED_MINOR_VERSION" ]]; then
    os_dir="ubuntu26.04"
  elif [[ $os_distribution = "rhel" && $os_major_version = "8" && $os_minor_version -le "$RHEL8_SUPPORTED_MINOR_VERSION" ]]; then
    os_dir="rhel8"
  elif [[ $os_distribution = "rhel" && $os_major_version = "9" && $os_minor_version -le "$RHEL9_SUPPORTED_MINOR_VERSION" ]]; then
    os_dir="rhel9"
  elif [[ $os_distribution = "rhel" && $os_major_version = "10" && $os_minor_version -le "$RHEL10_SUPPORTED_MINOR_VERSION" ]]; then
    os_dir="rhel10"
  else
    echo "[ERROR] OS not supported"
    echo "$os_info"
    exit 1
  fi

  local base="$ki_opt_bundle_path/linux-packages/$os_dir/$arch"
  if [[ ! -d $base ]]; then
    echo "[ERROR] The bundle carries no packages of $os_dir for $arch: directory[\"linux-packages/$os_dir/$arch\"] is not in it"
    exit 1
  fi

  case $os_dir in
    rhel*) rhel_check "$os_dir" "$base" ;;
    ubuntu*) ubuntu_check "$os_dir" "$base" ;;
  esac

  if [[ -z $report ]]; then
    echo "[INFO] The packages of the bundle can go onto this node ($(os_label))"
    exit 0
  fi

  echo "[ERROR] The packages of the bundle can not go onto this node ($(os_label)) as it is. Nothing of the node was changed"
  printf '%b' "$report"
  say_blockers "$os_dir"
  exit 1
}

os_label() {
  echo "$os_distribution $os_major_version.$os_minor_version $arch"
}

add_report() {
  report+="$1\n"
}

# Says something of a package of the node that keeps the bundle out, once
note_blocker() {
  local name=$1
  local line=$2

  [[ ${blockers["$name"]-} = *"$line"* ]] && return 0
  blockers["$name"]+="$line"$'\n'

  return 0
}

# The kubernetes packages directory of the minor given, into k8s_dir, or
# nothing when no minor was given. A minor the bundle does not carry is
# reported: the install would refuse the node for it
k8s_dir=""
find_k8s_packages_dir() {
  local base=$1

  k8s_dir=""
  [[ -z $k8s_minor_version ]] && return 0

  local dir="$base/k8s/$k8s_minor_version"
  if [[ ! -d $dir ]]; then
    add_report "  install-packages.sh: the bundle does not carry the packages of kubernetes[\"$k8s_minor_version\"]: directory[\"$dir\"] is not in it"
    return 0
  fi

  k8s_dir=$dir

  return 0
}

# Every file of the kind given under the directories given, in their order.
# A name is a directory under base, a path is itself
files_of_dirs() {
  local kind=$1
  local base=$2
  shift 2

  local dir
  for dir in "$@"; do
    [[ $dir = /* ]] || dir="$base/$dir"
    [[ -d $dir ]] || continue
    find "$dir" -maxdepth 1 -type f -name "*.$kind" | sort
  done

  return 0
}

# The files of the second list whose names the first does not have, after the
# first: one transaction is not handed the same package twice
union_by_name() {
  local -A seen=()
  local path
  for path in "$@"; do
    [[ $path = "--" ]] && continue
    [[ -n ${seen["$(basename "$path")"]+x} ]] && continue
    seen["$(basename "$path")"]=1
    printf '%s\n' "$path"
  done

  return 0
}

# Lines of the second text that the first does not hold, so that what the
# venv was refused for is not said again for the install it is part of
new_lines() {
  local said=$1
  local text=$2

  # A directory the lines are said under is said only when a line under it is
  local heading=""
  local line
  while IFS= read -r line; do
    [[ -z $line ]] && continue
    if [[ $line = '  directory["'*'"]:' ]]; then
      heading=$line
      continue
    fi
    grep -qxF -- "$line" <<< "$said" && continue
    if [[ -n $heading ]]; then
      printf '%s\n' "$heading"
      heading=""
    fi
    printf '%s\n' "$line"
  done <<< "$text"

  return 0
}

# Names the planner says it keeps a source back for: "would leave openssl-devel
# of the node" from rpm, "would leave libssl-dev libssl-doc of the node" from
# apt
note_plan_blockers() {
  local plan=$1

  local reason
  local names
  local name
  while IFS= read -r reason; do
    names=${reason#*would leave }
    names=${names%% of the node*}
    for name in ${names//,/ }; do
      note_blocker "$name" "the plan keeps the packages of its source in the bundle out: ${reason#*is kept: }"
    done
  done < <(grep -o 'is kept: upgrading .* would leave .* of the node.*' <<< "$plan" || true)

  return 0
}

rhel_check() {
  local os_dir=$1
  local base=$2

  local venv_files=()
  if [[ $with_venv = "true" ]]; then
    local venv_dirs=()
    mapfile -t venv_dirs < <(venv_package_dirs "$os_dir")
    mapfile -t venv_files < <(files_of_dirs rpm "$base" "${venv_dirs[@]}")
  fi

  local install_files=()
  local plan_args=()
  if [[ $with_packages = "true" ]]; then
    local dirs=()
    mapfile -t dirs < <(rhel_package_dirs)
    find_k8s_packages_dir "$base"
    if [[ -n $k8s_dir ]]; then
      dirs+=("$k8s_dir")
      plan_args+=(--principal-dir "$k8s_dir")
    fi
    mapfile -t install_files < <(files_of_dirs rpm "$base" "${dirs[@]}")

    local name
    for name in "${principals[@]}"; do
      plan_args+=(--principal "$name")
    done
    for name in "${RHEL_ERASED_PACKAGES[@]}"; do
      plan_args+=(--assume-absent "$name")
    done
  fi

  local venv_installs=()
  local venv_problems=""
  if [[ ${#venv_files[@]} -gt 0 ]]; then
    local venv_plan
    venv_plan=$(rpm_plan -- "${venv_files[@]}") || die "[ERROR] Failed to plan the rpms setup-venv.sh lays down"
    note_plan_blockers "$venv_plan"
    rhel_report_left_out "setup-venv.sh" "$venv_plan"
    mapfile -t venv_installs < <(rpm_plan_installs <<< "$venv_plan")
    if ! venv_problems=$(rpm_test_problems -- "${venv_installs[@]}"); then
      add_report "  setup-venv.sh: rpm refuses the packages of python on this node:\n$venv_problems"
      rhel_note_installed_blockers "$venv_problems"
    else
      venv_problems=""
    fi
  fi

  if [[ ${#install_files[@]} -gt 0 ]]; then
    local plan
    plan=$(rpm_plan "${plan_args[@]}" -- "${install_files[@]}") || die "[ERROR] Failed to plan the rpms install-packages.sh lays down"
    note_plan_blockers "$plan"
    rhel_report_left_out "install-packages.sh" "$plan"
    local installs=()
    mapfile -t installs < <(rpm_plan_installs <<< "$plan")
    local together=()
    mapfile -t together < <(union_by_name "${venv_installs[@]}" -- "${installs[@]}")
    local problems
    if ! problems=$(rpm_test_in_turn "${RHEL_ERASED_PACKAGES[@]}" -- "${together[@]}"); then
      problems=$(new_lines "$venv_problems" "$problems")
      if [[ -n $problems ]]; then
        add_report "  install-packages.sh: rpm refuses the packages of the bundle on this node:\n$problems"
        rhel_note_installed_blockers "$problems"
      fi
    fi
  fi

  [[ $with_kernel = "true" ]] && rhel_check_kernel "$os_dir" "$base"

  return 0
}

rhel_report_left_out() {
  local step=$1
  local plan=$2

  local left_out
  left_out=$(rpm_plan_left_out <<< "$plan")
  [[ -z $left_out ]] && return 0

  add_report "  $step: the bundle can not put a package this installer needs on this node, and the node does not hold it:\n$left_out\n  $RPM_LEFT_OUT_ADVICE"

  return 0
}

# "needed by (installed) libselinux-devel-2.9-5.el8.x86_64" names a package of
# the node the bundle would break
rhel_note_installed_blockers() {
  local problems=$1

  local line
  local nevra
  local name
  while IFS= read -r line; do
    [[ $line = *"needed by (installed) "* ]] || continue
    nevra=${line##*needed by (installed) }
    name=$(rpm -q --queryformat '%{NAME}\n' "$nevra" 2>/dev/null | head -1 || true)
    [[ -n $name ]] || continue
    note_blocker "$name" "rpm: ${line#"${line%%[![:space:]]*}"}"
  done <<< "$problems"

  return 0
}

# The kernel setup-kernel.sh lays down, by the same rules: only on rhel 10,
# only where the running kernel can not load the modules, and only a kernel
# no older than the running one. A node it would refuse for the kernel itself
# is check-node-state.sh's to report, not a matter of packages
rhel_check_kernel() {
  local os_dir=$1
  local base=$2

  [[ $os_dir = "rhel10" ]] || return 0
  [[ -n $(missing_kernel_modules) ]] || return 0

  local kernel_dir="$base/kernel"
  local bundle_version
  bundle_version=$(bundle_kernel_version "$kernel_dir")
  [[ -n $bundle_version ]] || return 0
  [[ $(compare_kernel_versions "$(running_kernel_version)" "$bundle_version") -le 0 ]] || return 0

  local files=()
  local rpm_file
  local nvr
  for rpm_file in "$kernel_dir"/*.rpm; do
    [[ -e $rpm_file ]] || continue
    nvr=$(rpm -qp --queryformat '%{NAME}-%{VERSION}-%{RELEASE}' "$rpm_file" 2>/dev/null)
    [[ -n $nvr ]] && rpm -q "$nvr" &>/dev/null && continue
    files+=("$rpm_file")
  done
  [[ ${#files[@]} = 0 ]] && return 0

  local output
  output=$(rpm -ivh --test "${files[@]}" 2>&1) && return 0

  local problems
  problems=$(grep -E $'^\t' <<< "$output" || echo "$output")
  add_report "  setup-kernel.sh: rpm refuses kernel[\"$bundle_version\"] of the bundle on this node:\n$problems"
  rhel_note_installed_blockers "$problems"

  return 0
}

ubuntu_check() {
  local os_dir=$1
  local base=$2

  local venv_installs=()
  local venv_problems=""
  if [[ $with_venv = "true" ]]; then
    local venv_dirs=()
    mapfile -t venv_dirs < <(venv_package_dirs "$os_dir")
    local venv_files=()
    mapfile -t venv_files < <(files_of_dirs deb "$base" "${venv_dirs[@]}")
    ubuntu_bundled_files+=("${venv_files[@]}")
    if [[ ${#venv_files[@]} -gt 0 ]]; then
      # As setup-venv.sh plans them: every directory of it is a principal one
      deb_principal_dirs=("${venv_dirs[@]/#/$base/}")
      deb_sibling_dirs=()
      deb_principals=()
      deb_assume_absent=()
      local venv_plan
      venv_plan=$(deb_plan "${venv_files[@]}")
      note_plan_blockers "$venv_plan"
      mapfile -t venv_installs < <(deb_plan_installs <<< "$venv_plan")
      if ! venv_problems=$(deb_test_problems -- "${venv_installs[@]}"); then
        add_report "  setup-venv.sh: apt refuses the packages of python on this node, or would remove packages of it to lay them down:\n$venv_problems"
        ubuntu_note_removed_blockers "$venv_problems"
      else
        venv_problems=""
      fi
    fi
  fi

  [[ $with_packages = "true" ]] || return 0

  local dirs=()
  mapfile -t dirs < <(ubuntu_planned_deb_dirs "$os_dir")
  local removed=()
  mapfile -t removed < <(ubuntu_removed_packages "$os_dir")
  find_k8s_packages_dir "$base"
  [[ -n $k8s_dir ]] && dirs+=("$k8s_dir")
  local files=()
  mapfile -t files < <(files_of_dirs deb "$base" "${dirs[@]}")
  [[ ${#files[@]} -gt 0 ]] || return 0
  ubuntu_bundled_files+=("${files[@]}")

  # As install-packages.sh plans them (setup_deb_plan_args), on the node as it
  # is once the time services it removes are gone, and tried in the order it
  # lays them down (ubuntu_deb_install_order). Whether the systemd directory is
  # a principal one is asked where the install asks it (never on 26.04), and
  # the siblings of that directory are named as the install names them. 26.04
  # lays the chrony of the bundle down first where it swaps another
  # time-daemon for it. The install plans that chrony on its own before the
  # rest, where this plans it with the rest. The debs of the venv are ordered
  # with the rest: setup-venv.sh lays them down before the swap, but here the
  # removals are tried from the first directory on, and without the chrony
  # ahead apt would remove ubuntu-minimal at python3.14
  deb_sibling_dirs=("$base/$UBUNTU_SYSTEMD_SIBLINGS_DIR")
  deb_principal_dirs=()
  [[ -n $k8s_dir ]] && deb_principal_dirs+=("$k8s_dir")
  if ubuntu_systemd_is_principal "$os_dir"; then
    deb_principal_dirs+=("$base/systemd")
  fi
  deb_principals=("${principals[@]}")
  deb_assume_absent=("${removed[@]}")
  local plan
  plan=$(deb_plan "${files[@]}")
  deb_assume_absent=()
  note_plan_blockers "$plan"

  local planned=()
  mapfile -t planned < <(deb_plan_installs <<< "$plan")
  local union=()
  mapfile -t union < <(union_by_name "${venv_installs[@]}" -- "${planned[@]}")
  local together=()
  mapfile -t together < <(ubuntu_deb_install_order "$os_dir" "${removed[@]}" -- "${union[@]}")

  local problems
  if ! problems=$(deb_test_in_turn "${removed[@]}" -- "${together[@]}"); then
    problems=$(new_lines "$venv_problems" "$problems")
    if [[ -n $problems ]]; then
      add_report "  install-packages.sh: apt refuses the packages of the bundle on this node, or would remove packages of it to lay them down:\n$problems"
      ubuntu_note_removed_blockers "$problems"
    fi
  fi

  return 0
}

# "Remv libssl-dev [3.0.2-0ubuntu1.18]" names a package of the node the bundle
# would take away
ubuntu_note_removed_blockers() {
  local problems=$1

  local line
  local name
  while IFS= read -r line; do
    [[ $line = "Remv "* ]] || continue
    name=${line#Remv }
    name=${name%% *}
    name=${name%%:*}
    note_blocker "$name" "apt: $line"
  done <<< "$problems"

  return 0
}

# What can be done about each package of the node that keeps the bundle out.
# One that nothing else on the node requires can be removed and the bundle
# goes in; rpm -e --test and apt-get -s remove say whether that is so, without
# removing anything. One that something does require is left to the site,
# with the names that require it. On an ubuntu the other way out is named too,
# for a node that reaches a repository of its os: the package brought up to
# the version the bundle carries its source at (deb_pin_fix_version of
# deb-common.sh), which is the only way where the node needs what requires it
# (nvsm of DGX OS requires libudev-dev). Named only where that version is
# above the one the node holds, since a package can not be followed down
say_blockers() {
  local os_dir=$1

  [[ ${#blockers[@]} = 0 ]] && return 0

  echo "  Packages of this node that keep the bundle out:"
  local name
  local requirers
  for name in $(printf '%s\n' "${!blockers[@]}" | sort); do
    # Only what the node holds. A name the planner gave may be one rpm or apt
    # named in another way
    if [[ $os_dir = rhel* ]]; then
      rpm -q --quiet "$name" || continue
      requirers=$(rpm -e --test "$name" 2>&1 | sed -n 's/.*needed by (installed) //p' | sort -u | tr '\n' ' ' || true)
    else
      deb_is_installed "$name" || continue
      requirers=$(deb_apt_simulate remove "$name" 2>/dev/null | sed -n 's/^Remv \([^ :]*\).*/\1/p' | grep -vx -- "$name" | sort -u | tr '\n' ' ' || true)
    fi
    local fix_version=""
    [[ $os_dir = rhel* ]] || fix_version=$(deb_pin_fix_version "$name" -- "${ubuntu_bundled_files[@]}")
    echo "    package[\"$name\"]"
    local said
    while IFS= read -r said; do
      [[ -n $said ]] && echo "      $said"
    done <<< "${blockers[$name]}"
    if [[ -z $requirers ]]; then
      if [[ $os_dir = rhel* ]]; then
        echo "      Nothing else on this node requires it, so removing it lets the bundle in: dnf remove $name"
      else
        echo "      Nothing else on this node requires it, so removing it lets the bundle in: apt-get remove $name"
      fi
    else
      echo "      It is required by ${requirers% }, so it is not removed alone. Remove those with it if the node does not need them, or give the node $name at the version the bundle carries its source"
    fi
    if [[ -n $fix_version ]]; then
      echo "      The bundle carries its source at $fix_version, newer than this node holds it. Where this node reaches a repository of its os, bringing it up to that version lets the bundle in as well: apt-get install $name=$fix_version"
    fi
  done

  return 0
}

get_os_version() {
  os_info=$("$ki_opt_scripts_path"/preflight/get-os-info.sh)

  os_distribution=$($yq_cmd .distribution <<< "$os_info")
  os_major_version=$($yq_cmd .major_version <<< "$os_info")
  os_minor_version=$($yq_cmd .minor_version <<< "$os_info")
}

require_directory_exists() {
  local path=$1

  [[ ! -e $path ]] && die "[ERROR] No such file or directory of which path is \"$path\""
  [[ ! -d $path ]] && die "[ERROR] File[\"$path\"] is not a directory"

  return 0
}

main
