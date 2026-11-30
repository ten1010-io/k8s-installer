#!/usr/bin/env bash

SCRIPT_DIR_PATH=$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd -P)

print_usage() {
  cat <<EOF
Usage: $(basename "${BASH_SOURCE[0]}") [-h] [-v]
Available options:
-h, --help      Print this help and exit
-v, --verbose   Print script debug info
EOF
  exit
}

parse_params() {
  while :; do
    case "${1-}" in
    -h | --help) print_usage ;;
    -v | --verbose) set -x ;;
    --no-color) NO_COLOR=1 ;;
    -?*) die "[ERROR] Unknown option: $1" ;;
    *) break ;;
    esac
    shift
  done

  args=("$@")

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

KI_OPT_ROOT_PATH="/opt/k8s-installer"
KI_OPT_SCRIPTS_PATH="$KI_OPT_ROOT_PATH"/scripts
KI_OPT_BUNDLE_PATH="$KI_OPT_ROOT_PATH"/bundle
KI_OPT_ANSIBLE_PATH="$KI_OPT_ROOT_PATH"/ansible
KI_OPT_VENV_PATH="$KI_OPT_ROOT_PATH"/venv
KI_OPT_RELEASE_PATH="$KI_OPT_ROOT_PATH"/release
KI_OPT_RELEASE_META_PATH="$KI_OPT_ROOT_PATH"/release.yml

SRC_SCRIPTS_PATH="$SCRIPT_DIR_PATH"/scripts
SRC_ANSIBLE_PATH="$SCRIPT_DIR_PATH"/ansible
SRC_RELEASE_META_PATH="$SCRIPT_DIR_PATH"/release.yml

# The bundle of the release being installed is still an archive at this point, so
# this is the yq of the release being replaced. Everything read with it is read
# before that bundle is unpacked over it
YQ_CMD="$KI_OPT_BUNDLE_PATH"/bin/$(uname -m)/yq

# Kept in sync with ki_release_snapshot_suffix of group_vars/all/constant-vars.yml
SNAPSHOT_SUFFIX="-SNAPSHOT"

version=""
installed_version=""
src_bundle_archive_path=""

main() {
  require_root
  require_setup
  require_file_exists "$SRC_RELEASE_META_PATH"

  # Read the way download-bundle.sh reads it, since which archive to look for has
  # to be known before anything is unpacked
  version=$(grep -oP '^version: "\K[^"]+' < "$SRC_RELEASE_META_PATH")
  [[ -z $version ]] && die "[ERROR] File[\"$SRC_RELEASE_META_PATH\"] has no version"
  require_architecture_supported
  installed_version=$(<"$KI_OPT_RELEASE_PATH")

  src_bundle_archive_path="$SCRIPT_DIR_PATH/bundle-$version.tgz"
  require_bundle_archive
  require_upgradable

  if [[ $installed_version = "$version" ]]; then
    msg "[INFO] Redeploying snapshot[\"$version\"] in \"$KI_OPT_ROOT_PATH\""
  else
    msg "[INFO] Upgrading k8s installer in \"$KI_OPT_ROOT_PATH\" from release[\"$installed_version\"] to release[\"$version\"]"
  fi
  warn_if_snapshot

  # Removed first, so that a control node that fails part way through reports
  # itself as not deployed rather than as running a release it does not have
  rm -f "$KI_OPT_RELEASE_PATH"

  copy_installer
  copy_ansible
  copy_entrypoints
  setup_venv
  write_release

  msg ""
  if [[ $installed_version = "$version" ]]; then
    msg "[INFO] Snapshot redeployed successfully"
  else
    msg "[INFO] K8s installer upgraded successfully"
  fi
  msg ""
  print_next_steps

  return 0
}

require_root() {
  [[ $(id -u) = "0" ]] && return 0

  die "[ERROR] This script must be run as root"
}

# Whether the bundle is built for this machine, which release.yml says per os in
# the words uname -m answers. The bundle holds nothing a machine of another
# architecture can run, and nothing of an os it was not resolved for, and until
# this was asked such a machine found out from the first binary it was handed -
# "exec format error" from somewhere inside setup-venv.sh, after the archive
# had been unpacked, with nothing in the message about why. So it is asked
# before anything is unpacked, and read with awk the way version is read with
# grep, since the yq that would read it is inside the bundle this has not
# unpacked yet. setup-k8s-installer.yml asks the managed nodes the same
# question before it copies the payload to them.
#
# The os is named the way linux-packages names it: the id and the major for
# rhel, the id and the whole version for ubuntu
require_architecture_supported() {
  grep -q '^architectures:$' < "$SRC_RELEASE_META_PATH" ||
    die "[ERROR] File[\"$SRC_RELEASE_META_PATH\"] has no architectures block. it is written as architectures: with one \"  <os>: [\"<arch>\", ...]\" line per os"

  local id os_version
  id=$(grep -oP '^ID="?\K\w+(?="?$)' /etc/os-release || true)
  os_version=$(grep -oP '^VERSION_ID="?\K[0-9.]+(?="?$)' /etc/os-release || true)
  [[ $id = "rhel" ]] && os_version=${os_version%%.*}
  local os="$id$os_version"
  local machine
  machine=$(uname -m)

  local carried
  carried=$(awk -v os="$os" '
    $0 == "architectures:" { in_block = 1; next }
    in_block && /^  [A-Za-z0-9._-]+: \[.*\]$/ {
      name = $1; sub(/:$/, "", name)
      if (name != os) next
      list = $0; sub(/^[^[]*\[/, "", list); sub(/\].*$/, "", list); gsub(/[" ]/, "", list); gsub(/,/, " ", list)
      print list; exit
    }
    in_block && /^[^ #]/ { exit }
  ' < "$SRC_RELEASE_META_PATH")
  [[ -z $carried ]] &&
    die "[ERROR] This machine runs $os and the bundle of release[\"$version\"] carries no packages of it. architectures of release.yml lists the operating systems it was built for"

  local name
  for name in $carried; do
    [[ $name = "$machine" ]] && return 0
  done

  die "[ERROR] This machine is $machine running $os and the bundle of release[\"$version\"] carries $os for $carried only. nothing in it can run here, so it is refused before it is unpacked"
}

require_setup() {
  [[ -e $KI_OPT_RELEASE_PATH ]] && return 0

  msg "[ERROR] No k8s installer release is set up in \"$KI_OPT_ROOT_PATH\""
  die "[ERROR] Run \"setup.sh\" to set it up first"
}

is_snapshot() {
  if [[ ${1-} == *"$SNAPSHOT_SUFFIX" ]]; then echo "true"; else echo "false"; fi
}

warn_if_snapshot() {
  [[ $(is_snapshot "$version") = "false" ]] && return 0

  msg ""
  msg "[WARN] Release[\"$version\"] is a snapshot, meant for development only. A node"
  msg "[WARN] that holds one can not be upgraded, only rebuilt, and the drift check"
  msg "[WARN] can not tell two builds of it apart"
  msg ""

  return 0
}

# A release only declares the releases it was tested to upgrade from, so anything
# else is rejected here rather than left to fail somewhere in the middle of the
# cluster upgrade
require_upgradable() {
  # A snapshot keeps its name while its content changes, so nothing can be said
  # about what a node holding one actually has. Neither upgradable_from nor the
  # changed flags of a release describe a delta from it, which leaves replacing it
  # with itself as the only transition it has
  if [[ $(is_snapshot "$installed_version") = "true" ]]; then
    [[ $installed_version = "$version" ]] && return 0

    msg "[ERROR] The installed release[\"$installed_version\"] is a snapshot, so it can only be"
    msg "[ERROR] replaced by itself"
    die "[ERROR] Run \"$KI_OPT_ROOT_PATH/reset.sh\" and \"setup.sh\" to move to release[\"$version\"]"
  fi

  local upgradable_from
  upgradable_from=$($YQ_CMD -o json '.upgradable_from' < "$SRC_RELEASE_META_PATH")

  local is_upgradable
  is_upgradable=$($YQ_CMD --null-input "$upgradable_from | contains([\"$installed_version\"])")

  [[ $is_upgradable = "true" ]] && return 0

  msg "[ERROR] Release[\"$version\"] can not be upgraded from the installed release[\"$installed_version\"]"
  die "[ERROR] Releases that it can be upgraded from are $upgradable_from"
}

# The bundle is expected as the archive it is published as, named after the whole
# release version. Every release has one of its own, so an upgrade needs the
# bundle of the release being moved to and not the one already unpacked
require_bundle_archive() {
  [[ ! -e $src_bundle_archive_path ]] &&
    die "[ERROR] File[\"$src_bundle_archive_path\"] not exists. execute \"download-bundle.sh\", or place the bundle of this release there"
  [[ ! -f $src_bundle_archive_path ]] && die "[ERROR] File[\"$src_bundle_archive_path\"] is not a regular file"

  verify_bundle_archive

  return 0
}

# What the release says its bundle is. The archive is 1.9G and an air gapped
# control node carries it across on media, which is where a transfer ends short
# or a file is replaced - and a bundle that unpacks is not the same thing as the
# bundle that was published.
#
# A snapshot has nothing to check against: it keeps its name while its content
# changes, which is the one thing release.yml says a release version must never
# do. A release that declares no checksum is refused rather than passed through,
# since a check that is sometimes skipped is one nobody can rely on
verify_bundle_archive() {
  # A grep that matches nothing ends this script without a word, so the line is
  # asked for by its shape before its value is read. A key that is not there, or
  # a value left unquoted, is a release.yml this can not read rather than a
  # release that declares nothing
  grep -q '^bundle_sha256: "' < "$SRC_RELEASE_META_PATH" ||
    die "[ERROR] File[\"$SRC_RELEASE_META_PATH\"] has no bundle_sha256. it is written as bundle_sha256: \"<sha256>\", and only a snapshot leaves it empty"

  local expected
  expected=$(grep -oP '^bundle_sha256: "\K[^"]*' < "$SRC_RELEASE_META_PATH")
  if [[ -z $expected ]]; then
    [[ $(is_snapshot "$version") = "true" ]] ||
      die "[ERROR] Release[\"$version\"] declares no bundle_sha256. a release bundle is published once, so fill it in release.yml"

    return 0
  fi

  local actual
  actual=$(sha256sum "$src_bundle_archive_path" | cut -d' ' -f1)
  [[ $actual != "$expected" ]] &&
    die "[ERROR] Bundle of release[\"$version\"] has sha256[\"$actual\"] and release.yml declares sha256[\"$expected\"]"

  msg "[INFO] Bundle matches the sha256 release.yml declares"

  return 0
}

copy_installer() {
  rm -rf "$KI_OPT_SCRIPTS_PATH"
  cp -r "$SRC_SCRIPTS_PATH" "$KI_OPT_SCRIPTS_PATH"

  # The mode a script arrives with is whatever git recorded it with, and a
  # repository worked on from Windows records a new file as 644. Every one of
  # these is run by its path rather than passed to bash, so one that lands
  # without the bit stops the first playbook to reach it. Setting it on what was
  # laid down, rather than on the files of the source tree, is what keeps the
  # question from arising again. setup-k8s-installer.yml carries this tree to
  # the other nodes with tar, which takes the mode with it
  find "$KI_OPT_SCRIPTS_PATH" -name '*.sh' -exec chmod 755 {} +

  rm -rf "$KI_OPT_BUNDLE_PATH"
  tar xzf "$src_bundle_archive_path" -C "$KI_OPT_ROOT_PATH"
  require_directory_exists "$KI_OPT_BUNDLE_PATH"

  cp -f "$SRC_RELEASE_META_PATH" "$KI_OPT_RELEASE_META_PATH"

  return 0
}

# The directory is replaced as a whole, so that a playbook or a variable file the
# new release dropped does not survive on the control node. inventory.yml and
# group_vars/all/vars.yml belong to the operator and are put back untouched, with
# the files of the new release left beside them, so that variables the release
# added can be diffed in and merged by hand.
#
# The files directory belongs to the operator too, and whole: what is in it is
# named by k8s_cp_extra_files and placed on the control plane nodes, so losing it
# to an upgrade would be losing an audit policy the cluster is configured to read.
# It is put back as it was rather than merged, and the release ships it empty. A
# deployment made before it existed has none, which is why the copy is guarded
copy_ansible() {
  local tmp_path
  tmp_path=$(mktemp -d)

  cp -f "$KI_OPT_ANSIBLE_PATH"/inventory.yml "$tmp_path"/inventory.yml
  cp -f "$KI_OPT_ANSIBLE_PATH"/group_vars/all/vars.yml "$tmp_path"/vars.yml
  [[ -d "$KI_OPT_ANSIBLE_PATH"/files ]] && cp -r "$KI_OPT_ANSIBLE_PATH"/files "$tmp_path"/files

  rm -rf "$KI_OPT_ANSIBLE_PATH"
  cp -r "$SRC_ANSIBLE_PATH" "$KI_OPT_ANSIBLE_PATH"

  find "$KI_OPT_ANSIBLE_PATH" -name '*.sh' -exec chmod 755 {} +

  mv -f "$KI_OPT_ANSIBLE_PATH"/group_vars/all/vars.yml "$KI_OPT_ANSIBLE_PATH"/group_vars/all/vars.yml.new
  mv -f "$KI_OPT_ANSIBLE_PATH"/inventory.yml "$KI_OPT_ANSIBLE_PATH"/inventory.yml.new

  cp -f "$tmp_path"/inventory.yml "$KI_OPT_ANSIBLE_PATH"/inventory.yml
  cp -f "$tmp_path"/vars.yml "$KI_OPT_ANSIBLE_PATH"/group_vars/all/vars.yml
  if [[ -d "$tmp_path"/files ]]; then
    rm -rf "$KI_OPT_ANSIBLE_PATH"/files
    cp -r "$tmp_path"/files "$KI_OPT_ANSIBLE_PATH"/files
  fi

  rm -rf "$tmp_path"

  return 0
}

# Removing the installer is not something ansible does, so reset.sh sits at the
# root of the deployment rather than in the ansible directory the ssh scripts
# went to
copy_entrypoints() {
  cp -f "$SCRIPT_DIR_PATH"/reset.sh "$KI_OPT_ROOT_PATH"/
  chmod 755 "$KI_OPT_ROOT_PATH"/reset.sh

  return 0
}

# The packages of the new release can not be reconciled into the existing
# environment offline, so it is built again from scratch
setup_venv() {
  "$KI_OPT_SCRIPTS_PATH"/setup-venv.sh --root-path "$KI_OPT_ROOT_PATH" --force

  return 0
}

write_release() {
  "$KI_OPT_SCRIPTS_PATH"/write-release.sh --root-path "$KI_OPT_ROOT_PATH" --version "$version" --source-path "$SCRIPT_DIR_PATH"

  return 0
}

print_next_steps() {
  msg "[INFO] Review the variables the new release added, then merge what is needed"
  msg ""
  msg "diff $KI_OPT_ANSIBLE_PATH/group_vars/all/vars.yml $KI_OPT_ANSIBLE_PATH/group_vars/all/vars.yml.new"
  msg "diff $KI_OPT_ANSIBLE_PATH/inventory.yml $KI_OPT_ANSIBLE_PATH/inventory.yml.new"
  msg ""
  msg "[INFO] Then upgrade the installer of the managed nodes"
  msg ""
  msg "source $KI_OPT_VENV_PATH/bin/activate"
  msg "cd $KI_OPT_ANSIBLE_PATH"
  msg "ansible-playbook -i inventory.yml playbooks/upgrade-k8s-installer.yml"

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
