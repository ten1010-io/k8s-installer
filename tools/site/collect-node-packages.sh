#!/usr/bin/env bash

print_usage() {
  cat <<EOF
Usage: $(basename "${BASH_SOURCE[0]}") [-h] [-v] [--out-dir path] [--label name] [--no-db]
Available options:
-h, --help      Print this help and exit
-v, --verbose   Print script debug info
--out-dir       Directory the file is written to. The current directory when not given
--label         Name the node is filed under instead of its hostname
--no-db         Leave the package database out, and write the lists only
EOF
  exit
}

parse_params() {
  out_dir="."
  label=""
  with_db="true"

  while :; do
    case "${1-}" in
    -h | --help) print_usage ;;
    -v | --verbose) set -x ;;
    --no-color) NO_COLOR=1 ;;
    --no-db) with_db="false" ;;
    --out-dir)
      [[ -z "${2-}" ]] && die "[ERROR] Missing required value for option: ${1-}"
      out_dir="${2-}"
      shift
      ;;
    --label)
      [[ -z "${2-}" ]] && die "[ERROR] Missing required value for option: ${1-}"
      label="${2-}"
      shift
      ;;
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

work_dir=""

cleanup() {
  trap - SIGINT SIGTERM ERR EXIT
  [[ -n $work_dir && -d $work_dir ]] && rm -rf "$work_dir"
}

set -Eeuo pipefail
trap cleanup SIGINT SIGTERM ERR EXIT
setup_colors
parse_params "$@"

# --- End of CLI template ---

# Writes down which packages a node holds, in one file a site can send, so that
# whether the packages of a bundle can go onto the node is known before anyone
# brings an installer to it.
#
# This is one file on purpose, and it needs nothing of the installer: a site
# that can not format its nodes is handed this script alone, runs it on each
# node, and sends back what it wrote. It reads the node and writes one file
# into --out-dir. It installs nothing, removes nothing and reaches for no
# network.
#
# The names and versions alone do not answer the question. What decides it
# (scripts/all-node/linux-package/check-packages.sh) plans by the source
# package each package was built from and by what the packages of the node pin
# at one exact version, and then has rpm or apt try the install against
# everything the node holds: what each package provides, requires and conflicts
# with. So the package database goes into the file as it is, and the check is
# run over it elsewhere, the same check a node is given. The lists beside it
# are what a person reads, and what is left to go by when a site sends the
# lists only (--no-db).
#
# What the file holds:
#
#   meta.yml       the format of this file, when and where it was made, the
#                  running kernel and the architecture
#   os-release     /etc/os-release as it is
#   packages.txt   one package per line, the way the site was asked for it:
#                  name-version-release.arch for rpm, "name version arch" for dpkg
#   packages.tsv   the same packages with what the plan needs of each: the
#                  epoch and the source package
#   db/rpm/        the rpm database of the node, or
#   db/dpkg/       the status file of dpkg and the architectures it accepts
#   extra.txt      packages held at a version, and the kernel modules loaded
#
# The database carries the names of the files every package owns and when each
# was installed. It carries nothing of what is in those files

FORMAT_VERSION=1

export LC_ALL=C

main() {
  local kind
  kind=$(package_manager)

  # A site that names its nodes itself may not want their hostnames in the
  # file, so the hostname is written only where it is what the node is filed
  # under
  local hostname_value=""
  if [[ -z $label ]]; then
    hostname_value=$(hostname 2>/dev/null || uname -n)
    label=$hostname_value
  fi
  # What a file name can carry on any system the file is taken to
  label=${label//[^A-Za-z0-9._-]/_}

  [[ -d $out_dir ]] || die "[ERROR] No such directory of which path is \"$out_dir\""
  # rpm is handed the copy of its database by path, and takes an absolute one only
  out_dir=$(cd "$out_dir" 2>/dev/null && pwd -P) || die "[ERROR] Directory[\"$out_dir\"] can not be entered by this user"
  [[ -w $out_dir ]] || die "[ERROR] Directory[\"$out_dir\"] can not be written to"

  work_dir=$(mktemp -d "$out_dir/.ki-packages.XXXXXX") || die "[ERROR] Failed to make a temporary directory under \"$out_dir\""
  local name="ki-packages-$label"
  local root="$work_dir/$name"
  mkdir -p "$root"

  [[ -r /etc/os-release ]] || die "[ERROR] File[\"/etc/os-release\"] can not be read"
  cat /etc/os-release > "$root/os-release"

  local db_state="left out: --no-db"
  case $kind in
    rpm)
      rpm_lists "$root"
      if [[ $with_db = "true" ]]; then
        db_state=$(rpm_database "$root")
      fi
      ;;
    dpkg)
      dpkg_lists "$root"
      if [[ $with_db = "true" ]]; then
        db_state=$(dpkg_database "$root")
      fi
      ;;
  esac

  write_extra "$kind" "$root"
  write_meta "$kind" "$root" "$hostname_value" "$db_state"

  local file
  file="$out_dir/$name-$(date -u +%Y%m%d).tar.gz"
  [[ -e $file ]] && msg "[WARN] File[\"$file\"] is there from an earlier run of today and is replaced by this one"
  tar -czf "$file" -C "$work_dir" "$name" || die "[ERROR] Failed to write file[\"$file\"]"

  msg "[INFO] Wrote file[\"$file\"] ($(wc -l < "$root/packages.txt") packages, database $db_state)"
  if command -v sha256sum &>/dev/null; then
    msg "[INFO] sha256 $(sha256sum "$file" | cut -d' ' -f1)"
  fi
  echo "$file"
}

# dpkg where the node keeps a status file of it, rpm otherwise. An ubuntu may
# carry the rpm command for the sake of some tool, and its packages are still
# those of dpkg
package_manager() {
  if command -v dpkg-query &>/dev/null && [[ -s /var/lib/dpkg/status ]]; then
    echo dpkg
    return 0
  fi

  if command -v rpm &>/dev/null; then
    echo rpm
    return 0
  fi

  die "[ERROR] This node has neither rpm nor dpkg, so there is no package list to write"
}

rpm_lists() {
  local root=$1

  rpm -qa --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}\n' | sort > "$root/packages.txt" ||
    die "[ERROR] Failed to list the packages of this node with rpm"

  {
    printf 'name\tepoch\tversion\trelease\tarch\tsourcerpm\n'
    rpm -qa --qf '%{NAME}\t%{EPOCHNUM}\t%{VERSION}\t%{RELEASE}\t%{ARCH}\t%{SOURCERPM}\n' | sort
  } > "$root/packages.tsv"

  return 0
}

# Copies the rpm database and prints what became of it, for meta.yml.
#
# The path is asked of rpm rather than assumed: rhel 8 and 9 keep it under
# /var/lib/rpm, rhel 10 under /usr/lib/sysimage/rpm with a link at the old
# place. The link is followed, since a copy of the link alone points at
# nothing. The files rpm makes for itself while it runs - the environment of
# berkeley db on rhel 8, the locks - are not part of what the node holds
rpm_database() {
  local root=$1

  local db_path
  db_path=$(rpm --eval '%{_dbpath}' 2>/dev/null || true)
  [[ -n $db_path && -d $db_path ]] || db_path=/var/lib/rpm
  db_path=$(readlink -f "$db_path")

  if [[ ! -d $db_path ]]; then
    msg "[WARN] The rpm database was not found at \"$db_path\". The lists were written without it"
    echo "left out: not found at $db_path"
    return 0
  fi

  # The copy is read back and counted against the list. A database is several
  # files, and one copied while something was installing can be a database rpm
  # does not open or one that is a package short, which nobody would find out
  # until the answer made from it was wrong. So it is copied again once, and
  # left out when it still does not read back as the node
  local listed
  local copied=""
  local attempt
  for attempt in 1 2; do
    # The lists are written again with the second copy: what changed the
    # database under the first may have been a package going in, and a list
    # from before it would refuse a copy that is whole
    [[ $attempt = 2 ]] && rpm_lists "$root"
    listed=$(wc -l < "$root/packages.txt")
    rm -rf "$root/db"
    mkdir -p "$root/db/rpm"
    if ! cp -R "$db_path"/. "$root/db/rpm/" 2>/dev/null; then
      rm -rf "$root/db"
      msg "[WARN] The rpm database at \"$db_path\" can not be read by this user. Run this as root to have it in the file. The lists were written without it"
      echo "left out: not readable at $db_path"
      return 0
    fi
    rm -f "$root"/db/rpm/__db.* "$root"/db/rpm/.dbenv.lock "$root"/db/rpm/.rpm.lock

    copied=$(rpm --dbpath "$root/db/rpm" -qa 2>/dev/null | wc -l || true)
    # What reading it made in the copy, on a rhel 8
    rm -f "$root"/db/rpm/__db.* "$root"/db/rpm/.dbenv.lock "$root"/db/rpm/.rpm.lock
    if [[ $copied -eq $listed ]]; then
      echo "included from $db_path"
      return 0
    fi
  done

  rm -rf "$root/db"
  msg "[WARN] The copy of the rpm database at \"$db_path\" reads back as $copied packages where the node lists $listed. Something may be installing. Run this again once it is done. The lists were written without the database"
  echo "left out: the copy read back as $copied of $listed packages"
}

dpkg_lists() {
  local root=$1

  dpkg-query -W -f '${Package} ${Version} ${Architecture}\n' | sort > "$root/packages.txt" ||
    die "[ERROR] Failed to list the packages of this node with dpkg-query"

  {
    printf 'package\tversion\tarch\tstatus\tsource\n'
    dpkg-query -W -f '${Package}\t${Version}\t${Architecture}\t${db:Status-Abbrev}\t${source:Package}\n' | sort
  } > "$root/packages.tsv"

  return 0
}

# Copies what dpkg and apt read of the node and prints what became of it. The
# status file is the whole of it: every package with its state, its version
# and what it depends on. arch names the foreign architectures the node
# accepts, without which a package of one of them reads as broken
dpkg_database() {
  local root=$1

  mkdir -p "$root/db/dpkg"
  if ! cp /var/lib/dpkg/status "$root/db/dpkg/status" 2>/dev/null; then
    rm -rf "$root/db"
    msg "[WARN] File[\"/var/lib/dpkg/status\"] can not be read by this user. The lists were written without it"
    echo "left out: not readable at /var/lib/dpkg/status"
    return 0
  fi
  [[ -r /var/lib/dpkg/arch ]] && cp /var/lib/dpkg/arch "$root/db/dpkg/arch"

  echo "included from /var/lib/dpkg"
}

# What a list of packages does not say and a person reading the answer wants
# to know: a package the site holds at a version on purpose, and the kernel
# modules loaded, which is what the kernel of a rhel 10 node is judged by
write_extra() {
  local kind=$1
  local root=$2

  {
    echo "# held packages"
    if [[ $kind = "dpkg" ]]; then
      dpkg-query -W -f '${db:Status-Abbrev}\t${Package}\n' | sed -n 's/^h[^\t]*\t//p' | sort
    else
      local lock_file
      for lock_file in /etc/dnf/plugins/versionlock.list /etc/yum/pluginconf.d/versionlock.list; do
        [[ -r $lock_file ]] && grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*$' "$lock_file"
      done
    fi
    echo
    echo "# loaded kernel modules"
    [[ -r /proc/modules ]] && cut -d' ' -f1 /proc/modules | sort
  } > "$root/extra.txt" || true

  return 0
}

write_meta() {
  local kind=$1
  local root=$2
  local hostname_value=$3
  local db_state=$4

  cat > "$root/meta.yml" <<EOF
---
format: $FORMAT_VERSION
collected_at: "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
label: "$label"
package_manager: "$kind"
kernel_release: "$(uname -r)"
machine: "$(uname -m)"
database: "$db_state"
EOF
  if [[ -n $hostname_value ]]; then
    echo "hostname: \"$hostname_value\"" >> "$root/meta.yml"
  fi

  return 0
}

main
