#!/usr/bin/env bash

SCRIPT_DIR_PATH=$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd -P)

print_usage() {
  cat <<EOF
Usage: $(basename "${BASH_SOURCE[0]}") [-h] [-v] [--root-path path] [--k8s-minor-version minor] [--no-venv]
       [--runtime command] [--image os=image]... file...
Available options:
-h, --help            Print this help and exit
-v, --verbose         Print script debug info
--root-path           Directory holding scripts, bundle and release.yml of the installer the nodes
                      will be given. The tree this script is in when not given
--k8s-minor-version   The kubernetes minor the nodes will run, whose packages are tried with the rest
--no-venv             Do not try what setup-venv.sh lays down
--runtime             Command that runs a container, "docker" when not given. May carry arguments,
                      as in "sudo -n docker"
--image               Image a file of an os is checked in, as os=image, where os is one of rhel8,
                      rhel9, rhel10, ubuntu22.04 and ubuntu24.04. Given once per os
file                  A file collect-node-packages.sh wrote on a node
EOF
  exit
}

parse_params() {
  ki_root_path=""
  k8s_minor_version=""
  with_venv="true"
  runtime="docker"
  declare -g -A given_images=()

  while :; do
    case "${1-}" in
    -h | --help) print_usage ;;
    -v | --verbose) set -x ;;
    --no-color) NO_COLOR=1 ;;
    --no-venv) with_venv="false" ;;
    --root-path)
      [[ -z "${2-}" ]] && die "[ERROR] Missing required value for option: ${1-}"
      ki_root_path="${2-}"
      shift
      ;;
    --k8s-minor-version)
      [[ -z "${2-}" ]] && die "[ERROR] Missing required value for option: ${1-}"
      k8s_minor_version="${2-}"
      shift
      ;;
    --runtime)
      [[ -z "${2-}" ]] && die "[ERROR] Missing required value for option: ${1-}"
      runtime="${2-}"
      shift
      ;;
    --image)
      [[ "${2-}" = *=* ]] || die "[ERROR] Option --image takes os=image, and was given \"${2-}\""
      given_images["${2%%=*}"]="${2#*=}"
      shift
      ;;
    -?*) die "[ERROR] Unknown option: $1" ;;
    *) break ;;
    esac
    shift
  done

  args=("$@")

  [[ ${#args[@]} -eq 0 ]] && die "[ERROR] Missing file: give the files collect-node-packages.sh wrote"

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

work_dir=""

cleanup() {
  trap - SIGINT SIGTERM ERR EXIT
  [[ -n $work_dir && -d $work_dir ]] && rm -rf "$work_dir" 2>/dev/null
}

set -Eeuo pipefail
trap cleanup SIGINT SIGTERM ERR EXIT
setup_colors
parse_params "$@"

# --- End of CLI template ---

# Says whether the packages of the bundle can go onto the nodes of a site, from
# the files collect-node-packages.sh wrote on them, before an installer is
# brought to any of them. Every node is asked, and the answers are printed
# together: a line per node first, then what each node that was refused said
# and which of its packages to remove.
#
# Nothing here decides anything. What decides is check-packages.sh, the check
# every playbook runs on a node before it changes it, and it is run here as it
# is: a container of the os of the node is started with nothing but the scripts
# and the bundle of the installer, and the package database of the file is put
# where that container keeps its own, with the os-release of the node beside
# it. To check-packages.sh that is the node, as far as packages go, and what it
# says of one was the same, line for line, as what it said on the node the
# file was taken from (rhel 8, 9 and 10, ubuntu 22.04 and 24.04). A check
# written again for files would drift from the one the install obeys, and a
# site would then be told a node is fine that the install refuses.
#
# What can not be asked this way is said rather than guessed:
#
#   - a file without a database (collect-node-packages.sh --no-db) is not
#     checked. The names and versions alone do not carry what the check reads
#   - the kernel of a rhel 10 node is judged by the kernel that runs and the
#     modules it can load, which a container does not have. The kernel the node
#     ran is printed and left to the check on the node
#   - a node of another architecture than this machine is not checked: the
#     container runs as this machine does, and a node finds its packages by
#     uname -m
#
# The container gets no network. The files come from outside, so nothing of
# one is executed or sourced here: it is unpacked after its entries are looked
# at, read as data, and handed to rpm or apt inside the container

FORMAT_VERSION=1
BUILT_IMAGE_REPOSITORY="ki-check-packages"

# The image an os is checked in when none is given: one that is the os as far
# as rpm, dpkg and apt go. rocky stands in for rhel, whose own images need a
# subscription to be pulled
declare -A BASE_IMAGES=(
  [rhel8]="rockylinux:8"
  [rhel9]="rockylinux:9"
  [rhel10]="rockylinux/rockylinux:10"
  [ubuntu22.04]="ubuntu:22.04"
  [ubuntu24.04]="ubuntu:24.04"
)

# What check-packages.sh runs that an image may leave out. The image of rhel 8
# has no find, and the check then found no package to try and passed the node
REQUIRED_COMMANDS=(bash find sort realpath mktemp grep sed)
REQUIRED_DEB_COMMANDS=(dpkg-query dpkg-deb apt-get)

# What the runtime is told about labels. Where selinux is enforcing, a
# container may not read what is mounted into it from a temporary directory or
# from the installer, and every node would come back unchecked. The files are
# read and never kept, so the separation is turned off for these containers
# rather than the files relabelled
label_args=()

runtime_cmd=()
yq_cmd=""
principal_args=()

# The image settled for an os, so that it is looked for once
declare -A os_images=()

# What is known of each file, in the order given
labels=()
os_labels=()
results=()
blocker_lists=()
notes=()
outputs=()

main() {
  [[ -z $ki_root_path ]] && ki_root_path=$(cd "$SCRIPT_DIR_PATH/../.." &>/dev/null && pwd -P)
  require_directory_exists "$ki_root_path"
  ki_root_path=$(cd "$ki_root_path" && pwd -P)
  require_directory_exists "$ki_root_path/scripts"
  require_directory_exists "$ki_root_path/bundle/linux-packages"
  require_file_exists "$ki_root_path/release.yml"
  require_file_exists "$ki_root_path/scripts/all-node/linux-package/check-packages.sh"

  yq_cmd="$ki_root_path/bundle/bin/$(uname -m)/yq"
  [[ -x $yq_cmd ]] || die "[ERROR] File[\"$yq_cmd\"] is not there to read release.yml with. The bundle carries it for the architecture of this machine"

  read -r -a runtime_cmd <<< "$runtime"
  "${runtime_cmd[@]}" version &>/dev/null ||
    die "[ERROR] \"$runtime version\" failed, so no container can be run. Name what runs one with --runtime"

  if command -v getenforce &>/dev/null && [[ $(getenforce 2>/dev/null) = "Enforcing" ]]; then
    label_args=(--security-opt label=disable)
  fi

  read_release

  work_dir=$(mktemp -d) || die "[ERROR] Failed to make a temporary directory"

  local file
  for file in "${args[@]}"; do
    check_file "$file"
  done

  print_summary
  print_details

  local result
  for result in "${results[@]}"; do
    [[ $result = "pass" ]] || exit 1
  done

  exit 0
}

# The packages release.yml declares, which go in at their version whatever a
# node holds, and whether the minor asked for is one the release carries. Both
# are what tasks/check-packages.yml hands the check on a node
read_release() {
  local name
  while IFS= read -r name; do
    [[ -n $name ]] && principal_args+=(--principal "$name")
  done < <("$yq_cmd" '.packages // {} | keys | .[]' "$ki_root_path/release.yml")

  [[ -z $k8s_minor_version ]] && return 0

  local carried
  carried=$("$yq_cmd" '.k8s_versions // {} | keys | .[]' "$ki_root_path/release.yml")
  grep -qxF -- "$k8s_minor_version" <<< "$carried" ||
    die "[ERROR] kubernetes[\"$k8s_minor_version\"] is not a minor this release carries, which are: $(tr '\n' ' ' <<< "$carried")"

  return 0
}

record() {
  labels+=("$1")
  os_labels+=("$2")
  results+=("$3")
  blocker_lists+=("$4")
  notes+=("$5")
  outputs+=("$6")
}

check_file() {
  local file=$1

  local fallback_label
  fallback_label=$(basename "$file")

  if [[ ! -f $file ]]; then
    record "$fallback_label" "-" "not checked" "" "no such file" ""
    return 0
  fi

  local dir="$work_dir/${#labels[@]}"
  mkdir -p "$dir/in"

  local problem
  if ! problem=$(unpack "$file" "$dir/in"); then
    record "$fallback_label" "-" "not checked" "" "$problem" ""
    return 0
  fi

  # Whatever modes the file carried, so that the tree can be read here and
  # removed afterwards
  chmod -R u+rwX "$dir/in" 2>/dev/null || true

  # The directory is handed to the runtime as host:container, so its name is
  # held to what collect-node-packages.sh writes: a colon in it would be read
  # as the end of the host path
  local top
  top=$(find "$dir/in" -mindepth 1 -maxdepth 1 | head -1)
  if [[ ! -d $top || ! $(basename "$top") =~ ^ki-packages-[A-Za-z0-9._-]+$ ||
    ! -f $top/meta.yml || ! -f $top/os-release || ! -f $top/packages.txt ]]; then
    record "$fallback_label" "-" "not checked" "" "not a file of collect-node-packages.sh: meta.yml, os-release or packages.txt is missing" ""
    return 0
  fi

  local format
  local label
  local kind
  local machine
  local kernel
  format=$("$yq_cmd" '.format // ""' "$top/meta.yml" 2>/dev/null || true)
  label=$("$yq_cmd" '.label // ""' "$top/meta.yml" 2>/dev/null || true)
  kind=$("$yq_cmd" '.package_manager // ""' "$top/meta.yml" 2>/dev/null || true)
  machine=$("$yq_cmd" '.machine // ""' "$top/meta.yml" 2>/dev/null || true)
  kernel=$("$yq_cmd" '.kernel_release // ""' "$top/meta.yml" 2>/dev/null || true)
  # Printed in a table. Cut down to what a name or a version is made of, so
  # that a file can not write on the terminal of whoever reads the answer
  label=${label//[^A-Za-z0-9._-]/_}
  kernel=${kernel//[^A-Za-z0-9._+~-]/_}
  [[ -z $label ]] && label=$fallback_label

  local os_id
  local os_version
  os_id=$(os_release_value ID "$top/os-release")
  os_version=$(os_release_value VERSION_ID "$top/os-release")
  os_id=${os_id//[^A-Za-z0-9._-]/_}
  os_version=${os_version//[^A-Za-z0-9._-]/_}
  local os_label="$os_id $os_version"

  if [[ $format != "$FORMAT_VERSION" ]]; then
    record "$label" "$os_label" "not checked" "" "format[\"$format\"] of the file is not format[\"$FORMAT_VERSION\"], which this script reads" ""
    return 0
  fi

  local os_dir=""
  case $os_id in
    rhel) os_dir="rhel${os_version%%.*}" ;;
    ubuntu) os_dir="ubuntu$os_version" ;;
  esac
  if [[ -z $os_dir || -z ${BASE_IMAGES[$os_dir]+x} ]]; then
    record "$label" "$os_label" "not checked" "" "the installer does not support this os, and refuses the node itself" ""
    return 0
  fi

  if [[ $machine != "$(uname -m)" ]]; then
    record "$label" "$os_label" "not checked" "" "the node is $machine and this machine is $(uname -m). Run this on a machine of the architecture of the node" ""
    return 0
  fi

  local db_mounts=()
  case $kind in
    rpm)
      if [[ ! -d $top/db/rpm ]]; then
        record "$label" "$os_label" "not checked" "" "the file carries no package database, and the lists alone do not answer this" ""
        return 0
      fi
      # rhel 10 keeps its database under /usr/lib/sysimage/rpm and looks nowhere else
      if [[ $os_dir = "rhel10" ]]; then
        db_mounts=(-v "$top/db/rpm:/usr/lib/sysimage/rpm")
      else
        db_mounts=(-v "$top/db/rpm:/var/lib/rpm")
      fi
      ;;
    dpkg)
      if [[ ! -f $top/db/dpkg/status ]]; then
        record "$label" "$os_label" "not checked" "" "the file carries no package database, and the lists alone do not answer this" ""
        return 0
      fi
      db_mounts=(-v "$top/db/dpkg/status:/var/lib/dpkg/status:ro")
      [[ -f $top/db/dpkg/arch ]] && db_mounts+=(-v "$top/db/dpkg/arch:/var/lib/dpkg/arch:ro")
      ;;
    *)
      record "$label" "$os_label" "not checked" "" "package_manager[\"$kind\"] of the file is neither rpm nor dpkg" ""
      return 0
      ;;
  esac

  if ! image_of "$os_dir"; then
    record "$label" "$os_label" "not checked" "" "$image_problem" ""
    return 0
  fi
  local image=$chosen_image

  local check_args=(--root-path /ki --packages)
  [[ $with_venv = "true" ]] && check_args+=(--venv)
  [[ -n $k8s_minor_version ]] && check_args+=(--k8s-minor-version "$k8s_minor_version")
  check_args+=("${principal_args[@]}")

  msg "[INFO] Checking node[\"$label\"] ($os_label) in image[\"$image\"]"

  local run_args=(run --rm --network none "${label_args[@]}"
    -v "$ki_root_path/scripts:/ki/scripts:ro" -v "$ki_root_path/bundle:/ki/bundle:ro"
    -v "$top/os-release:/etc/os-release:ro" "${db_mounts[@]}" "$image")

  # The container has to hold the node of the file before what it says of it
  # is worth anything. A database the rpm of the image does not open reads as
  # a node with nothing on it, and the check would answer for that node. So
  # the packages are counted in the container the way the file counted them
  local count_command="rpm -qa | wc -l"
  [[ $kind = "dpkg" ]] && count_command="dpkg-query -W -f '\${Package}\n' | wc -l"
  local listed
  local held
  listed=$(wc -l < "$top/packages.txt")
  listed=${listed//[^0-9]/}
  held=$("${runtime_cmd[@]}" "${run_args[@]}" sh -c "$count_command" 2>/dev/null | tr -d '[:space:]' || true)
  if [[ ! $held =~ ^[0-9]+$ || $held -ne $listed ]]; then
    record "$label" "$os_label" "not checked" "" "the database of the file reads as ${held:-no} packages in image[\"$image\"] where the node listed $listed. The file is damaged, or the image can not read a database of this node" ""
    return 0
  fi

  local output
  local rc=0
  output=$("${runtime_cmd[@]}" "${run_args[@]}" \
    /ki/scripts/all-node/linux-package/check-packages.sh "${check_args[@]}" 2> "$dir/stderr") || rc=$?

  local note=""
  [[ $os_dir = "rhel10" ]] && note="The kernel is not asked here. The node ran $kernel, and the check on the node tries the kernel"

  # An answer is one of the two sentences check-packages.sh ends on. It ends
  # with 1 as well when it could not ask at all - no python with the rpm
  # module in the image, an os it does not take - and that is not a node
  # refused: it is a node nobody looked at
  if [[ $rc = 0 && $output = *"The packages of the bundle can go onto this node"* ]]; then
    record "$label" "$os_label" "pass" "" "$note" ""
  elif [[ $rc = 1 && $output = *"The packages of the bundle can not go onto this node"* ]]; then
    record "$label" "$os_label" "refused" "$(blockers_of "$output")" "$note" "$output"
  else
    local said
    said=$(grep -v '^[[:space:]]*$' "$dir/stderr" 2>/dev/null | tail -1 || true)
    [[ -z $said ]] && said=$(head -1 <<< "$output")
    said=${said//[^[:print:]]/}
    record "$label" "$os_label" "not checked" "" "the check ended with $rc and no answer: $said" "$output"
  fi

  return 0
}

# Unpacks a file into a directory, after its entries were looked at. A file
# comes from outside, and tar would write wherever an entry says: so an entry
# that names a path outside the directory, or that is anything but a file or a
# directory, refuses the whole file. Prints why and fails when it does
unpack() {
  local file=$1
  local into=$2

  local listing
  if ! listing=$(tar -tvzf "$file" 2>/dev/null); then
    echo "not a gzipped tar"
    return 1
  fi

  local line
  local name
  while IFS= read -r line; do
    [[ -z $line ]] && continue
    case ${line:0:1} in
      - | d) ;;
      *)
        echo "an entry of the file is neither a file nor a directory"
        return 1
        ;;
    esac
  done <<< "$listing"

  while IFS= read -r name; do
    if [[ $name = /* || $name = ".." || $name = ../* || $name = */../* || $name = */.. ]]; then
      echo "an entry of the file names a path outside it"
      return 1
    fi
  done < <(tar -tzf "$file")

  if ! tar -xzf "$file" -C "$into" --no-same-owner --no-same-permissions 2>/dev/null; then
    echo "the file could not be unpacked"
    return 1
  fi

  return 0
}

# A value of an os-release file, read rather than sourced
os_release_value() {
  local key=$1
  local path=$2

  local value
  value=$(grep -m1 -E "^$key=" "$path" | cut -d= -f2- || true)
  value=${value#\"}
  value=${value%\"}

  echo "$value"
}

# The image a node of an os is checked in. The one given for it; or the base
# image where it has everything the check runs; or one built from the base
# with what it lacks, once, and found again by its name afterwards. Puts the
# image into chosen_image, or why there is none into image_problem, failing in
# that case. Not printed for a substitution to catch: what was settled for an
# os is kept for the next file of it, which a subshell would forget
chosen_image=""
image_problem=""
image_of() {
  local os_dir=$1

  if [[ -n ${os_images[$os_dir]+x} ]]; then
    chosen_image=${os_images[$os_dir]}
    return 0
  fi

  local image
  if [[ -n ${given_images[$os_dir]+x} ]]; then
    image=${given_images[$os_dir]}
    if ! image_has_commands "$image" "$os_dir"; then
      image_problem="image[\"$image\"] given for $os_dir could not be run or lacks what the check runs: $(required_of "$os_dir")"
      return 1
    fi
  else
    image=${BASE_IMAGES[$os_dir]}
    if ! image_has_commands "$image" "$os_dir"; then
      local built="$BUILT_IMAGE_REPOSITORY:$os_dir"
      if ! image_has_commands "$built" "$os_dir"; then
        msg "[INFO] image[\"$image\"] lacks what the check runs. Building image[\"$built\"] from it with findutils"
        if ! build_image "$image" "$built" || ! image_has_commands "$built" "$os_dir"; then
          image_problem="image[\"$image\"] lacks what the check runs ($(required_of "$os_dir")), and an image with it could not be built. Give one with --image $os_dir=image"
          return 1
        fi
      fi
      image=$built
    fi
  fi

  os_images[$os_dir]=$image
  chosen_image=$image

  return 0
}

# What an image of an os has to hold, as a person reads it
required_of() {
  local os_dir=$1

  if [[ $os_dir = rhel* ]]; then
    echo "${REQUIRED_COMMANDS[*]} rpm, and a python with the rpm module"
  else
    echo "${REQUIRED_COMMANDS[*]} ${REQUIRED_DEB_COMMANDS[*]}"
  fi
}

# Whether an image holds what check-packages.sh runs on a node of the os: the
# commands, and for a rhel the python the plan is made with, looked for where
# rpm-common.sh looks for it
image_has_commands() {
  local image=$1
  local os_dir=$2

  local commands=("${REQUIRED_COMMANDS[@]}")
  local probe='for c in "$@"; do command -v "$c" >/dev/null || exit 1; done'
  if [[ $os_dir = rhel* ]]; then
    commands+=(rpm)
    probe+='; for p in /usr/libexec/platform-python /usr/bin/python3; do [ -x "$p" ] && "$p" -c "import rpm" 2>/dev/null && exit 0; done; exit 1'
  else
    commands+=("${REQUIRED_DEB_COMMANDS[@]}")
  fi

  "${runtime_cmd[@]}" run --rm --network none "${label_args[@]}" "$image" sh -c "$probe" sh "${commands[@]}" &>/dev/null
}

build_image() {
  local base=$1
  local built=$2

  local context="$work_dir/build"
  mkdir -p "$context"
  cat > "$context/Dockerfile" <<EOF
FROM $base
RUN if command -v dnf >/dev/null; then dnf install -y findutils && dnf clean all; \
    else apt-get update && apt-get install -y --no-install-recommends findutils && rm -rf /var/lib/apt/lists/*; fi
EOF

  "${runtime_cmd[@]}" build -q -t "$built" "$context" >&2
}

# The packages of the node check-packages.sh named as keeping the bundle out,
# each with what it said can be done: "remove" where nothing else requires it,
# "required by ..." where something does
blockers_of() {
  local output=$1

  local line
  local name=""
  local list=""
  while IFS= read -r line; do
    if [[ $line =~ ^[[:space:]]+package\[\"([^\"]+)\"\]$ ]]; then
      name=${BASH_REMATCH[1]}
      continue
    fi
    [[ -z $name ]] && continue
    if [[ $line = *"so removing it lets the bundle in: "* ]]; then
      list+="${list:+; }$name (${line##*lets the bundle in: })"
      name=""
    elif [[ $line =~ It\ is\ required\ by\ (.*),\ so\ it\ is\ not\ removed\ alone ]]; then
      list+="${list:+; }$name (required by ${BASH_REMATCH[1]})"
      name=""
    fi
  done <<< "$output"

  echo "$list"
}

print_summary() {
  local width=4
  local os_width=2
  local i
  for i in "${!labels[@]}"; do
    [[ ${#labels[$i]} -gt $width ]] && width=${#labels[$i]}
    [[ ${#os_labels[$i]} -gt $os_width ]] && os_width=${#os_labels[$i]}
  done

  printf "%-${width}s  %-${os_width}s  %-11s  %s\n" "NODE" "OS" "RESULT" "PACKAGES OF THE NODE IN THE WAY, OR WHY NOT CHECKED"
  local detail
  for i in "${!labels[@]}"; do
    detail=${blocker_lists[$i]}
    if [[ ${results[$i]} = "refused" && -z $detail ]]; then
      detail="see below"
    fi
    if [[ -n ${notes[$i]} ]]; then
      detail+="${detail:+. }${notes[$i]}"
    fi
    printf "%-${width}s  %-${os_width}s  %-11s  %s\n" "${labels[$i]}" "${os_labels[$i]}" "${results[$i]}" "${detail:--}"
  done

  return 0
}

# What each refused node said, under its name, the way the playbooks print it
print_details() {
  local i
  for i in "${!labels[@]}"; do
    [[ -n ${outputs[$i]} ]] || continue
    echo
    echo "Node[\"${labels[$i]}\"]:"
    printf '%s\n' "${outputs[$i]}"
  done

  return 0
}

require_directory_exists() {
  local path=$1

  [[ ! -e $path ]] && die "[ERROR] No such file or directory of which path is \"$path\""
  [[ ! -d $path ]] && die "[ERROR] File[\"$path\"] is not a directory"

  return 0
}

require_file_exists() {
  local path=$1

  [[ ! -e $path ]] && die "[ERROR] No such file or directory of which path is \"$path\""
  [[ ! -f $path ]] && die "[ERROR] File[\"$path\"] is not a regular file"

  return 0
}

main
