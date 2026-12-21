# shellcheck shell=bash
#
# Sourced by setup-venv.sh, install-packages.sh and check-packages.sh. What each
# of the first two lays down on a node, and what the install takes away first,
# named once here so that check-packages.sh tries exactly what they will do
# rather than a copy of it that could drift.
#
# The directories are those of linux-packages/<os>/<arch> in the bundle. The
# packages of kubernetes are not here: which minor goes in is a variable of the
# run, and each script works out its directory from it

# What a rhel install erases before it lays the bundle down: the time services
# the bundled chrony replaces, and the container tools containerd.io conflicts
# with
RHEL_ERASED_PACKAGES=(systemd-timesyncd ntp chrony podman runc systemd-container)

# What an ubuntu install removes before it lays the bundle down: the time
# services that are not systemd-timesyncd, which is the one setup-ntp-client.sh
# runs on an ubuntu. systemd-timesyncd itself is left where it is: a node that
# holds it whole keeps it, and a node that does not is given the one of the
# systemd directory (ubuntu_systemd_is_principal below), so there is nothing a
# removal would do that the install does not
UBUNTU_REMOVED_PACKAGES=(ntp chrony)

# The directories of an ubuntu, in the order the dependencies between them want
UBUNTU_DEB_DIRS=(nfs-common systemd dbus pigz slirp containerd iptables ebtables conntrack nftables docker nvidia-container-toolkit ethtool socat open-iscsi multipath-tools sg3-utils lsscsi)

# The siblings of the systemd directory: every other deb the repository builds
# from the source of systemd, at the version of that directory
# (tools/build-bundle-packages.sh). The installer needs none of them. A node
# may hold some all the same - DGX OS holds libudev-dev, which its nvsm depends
# on - and each depends on a deb of the systemd directory at exactly its
# version, so that directory can only move on such a node if they move in the
# same dpkg call. That is all they are carried for: one goes in where the node
# already holds it and the systemd directory goes in, and nowhere else
# (deb_sibling_dirs of deb-common.sh). Not one of UBUNTU_DEB_DIRS, since it is
# never laid down in a turn of its own, and a bundle made before there were
# siblings has no such directory, which reads as one that holds nothing
UBUNTU_SYSTEMD_SIBLINGS_DIR="systemd-siblings"

# 26.04 keeps its time the other way round. Its images run chrony, and
# ubuntu-minimal depends on "chrony | time-daemon", so setup-ntp-client.sh runs
# the time of 26.04 on that chrony and the bundle carries it in a directory of
# its own, after systemd. What goes is every other time-daemon the node holds
# (ubuntu2604_time_daemons_to_replace): systemd-timesyncd on a node upgraded
# from 24.04 or given it by hand, ntpsec, openntpd. 26.04 has no ntp package
UBUNTU2604_DEB_DIRS=(nfs-common systemd chrony dbus pigz slirp containerd iptables ebtables conntrack nftables docker nvidia-container-toolkit ethtool socat open-iscsi multipath-tools sg3-utils lsscsi)

# What the install of the ubuntu named takes off the node before it lays the
# bundle down, one per line. 26.04 swaps them for the chrony of the bundle in
# one apt transaction (ubuntu2604_replace_time_daemons of install-packages.sh)
ubuntu_removed_packages() {
  local os_dir=$1

  if [[ $os_dir = "ubuntu26.04" ]]; then
    ubuntu2604_time_daemons_to_replace
  else
    printf '%s\n' "${UBUNTU_REMOVED_PACKAGES[@]}"
  fi

  return 0
}

# Every package of the node that provides time-daemon other than chrony, one per
# line. Read from what is installed rather than named, since anything that
# provides it conflicts with chrony the same way
ubuntu2604_time_daemons_to_replace() {
  # "time-daemon" among "foo, time-daemon (= 1)", with commas put around the
  # field. In a variable, since bash reads a parenthesis written in place as
  # its own
  local provides_re=',[[:space:]]*time-daemon[[:space:]]*[,(]'
  local status
  local name
  local provides
  while IFS=$'\t' read -r status name provides; do
    [[ $status = ii* && $name != "chrony" ]] || continue
    [[ ,$provides, =~ $provides_re ]] && echo "$name"
  done < <(dpkg-query -W -f='${db:Status-Abbrev}\t${Package}\t${Provides}\n' 2>/dev/null || true)

  return 0
}

# The directories of the ubuntu named, one per line, in the order they are
# installed
ubuntu_deb_dirs() {
  local os_dir=$1

  if [[ $os_dir = "ubuntu26.04" ]]; then
    printf '%s\n' "${UBUNTU2604_DEB_DIRS[@]}"
  else
    printf '%s\n' "${UBUNTU_DEB_DIRS[@]}"
  fi

  return 0
}

# The directories whose debs the install of the ubuntu named plans, one per
# line, in the order it lays them down: ubuntu_deb_dirs, with the siblings of
# systemd straight after the directory they go to dpkg with
ubuntu_planned_deb_dirs() {
  local os_dir=$1

  local dir
  while read -r dir; do
    printf '%s\n' "$dir"
    if [[ $dir = "systemd" ]]; then
      printf '%s\n' "$UBUNTU_SYSTEMD_SIBLINGS_DIR"
    fi
  done < <(ubuntu_deb_dirs "$os_dir")

  return 0
}

# The directories of a rhel install, one per line, in the order they are
# installed.
#
# rhel 8, 9 and 10 are one list over three directories. The closure of each was
# resolved on the oldest minor the release supports against what that minor
# already has (tools/build-bundle-packages.sh), so a directory holds the
# principal package and whatever an old minor lacks for it, and the three
# directories hold the same names in the same order. What one rhel needs and
# another does not, such as the libcgroup of 8 or the devel headers only its
# bundle carries, is inside the directory that asked for it or is a directory
# the other two leave empty.
#
# The openssl systemd brings is one the sshd of an old minor refuses to load,
# so the openssh built against it follows at once.
#
# iptables is the one principal whose package differs: on 8 it is iptables
# itself with the ebtables shim beside it, and from 9 on the only thing that
# provides what kubelet and docker ask for is iptables-nft. devel holds the
# headers of what came before, which only the rhel 8 bundle carries; it is
# empty on the others. The iscsi initiator, multipath and the scsi tools beside
# them come before devel, which is last for the reason
# tools/build-bundle-packages.sh gives
rhel_package_dirs() {
  local dirs=(nfs-utils chrony container-selinux containerd systemd openssh fuse-overlayfs slirp conntrack)
  # A node that already has libibverbs keeps the one it has
  if ! rpm -q --quiet libibverbs; then
    dirs+=(libibverbs)
  fi
  dirs+=(iptables nftables docker nvidia-container-toolkit ethtool iproute socat)
  dirs+=(iscsi-initiator-utils device-mapper-multipath sg3_utils lsscsi devel)

  printf '%s\n' "${dirs[@]}"

  return 0
}

# The directories setup-venv.sh lays down on this node before it makes the
# environment, one per line, and nothing when it lays down none. Why each os is
# as it is, is said where setup-venv.sh installs them.
#
#   venv_package_dirs <os dir>
venv_package_dirs() {
  local os_dir=$1

  case $os_dir in
    rhel8)
      rpm -q --quiet python3.12 || echo python3.12
      ;;
    rhel9)
      echo python3.12
      ;;
    rhel10)
      ;;
    ubuntu22.04)
      deb_is_installed python3.10-venv || printf '%s\n' python3.10 python3 python3-distutils python3.10-venv
      ;;
    ubuntu24.04)
      deb_is_installed python3.12-venv || printf '%s\n' python3.12 python3.12-venv
      ;;
    ubuntu26.04)
      deb_is_installed python3.14-venv || printf '%s\n' python3.14 python3.14-venv
      ;;
  esac

  return 0
}

# Whether a deb is installed, by its name and any of its architectures. One
# that was removed and kept its configuration is not
deb_is_installed() {
  local name=$1

  dpkg-query -W -f='${db:Status-Abbrev}\n' "$name" 2>/dev/null | grep -q '^ii'
}

# The version of a deb the node holds installed, by its name and whichever
# architecture it is of, or nothing
deb_held_version() {
  local name=$1

  dpkg-query -W -f='${db:Status-Abbrev}\t${Version}\n' "$name" 2>/dev/null |
    awk -F'\t' '$1 ~ /^ii/ { print $2; exit }'

  return 0
}

# Whether the systemd directory of an ubuntu is a principal one on this node,
# which is to say whether the systemd of the bundle goes in at its version
# whatever the node holds, downgrade and all. install-packages.sh and
# check-packages.sh both ask here, so that the preflight and the install give
# one answer.
#
# What the bundle's systemd is forced for is the time service and nothing
# else. setup-ntp-client.sh runs the time of an ubuntu on systemd-timesyncd,
# which is built from systemd and wants it at exactly its version, and the
# only timesyncd an offline node can be given is the one of the bundle. So a
# node without a timesyncd that fits its systemd gets the whole directory at
# the bundle's version: an image that ships chrony instead, as the ubuntu
# images of ec2 do, would otherwise end the install with chrony removed, the
# bundle's timesyncd kept out with a systemd one build newer, and no time
# service at all.
#
# A node that holds systemd-timesyncd installed at the version of its systemd
# already has that time service whole, and nothing asks for the build of the
# bundle on it. Its systemd directory is planned as any other dependency
# (deb_plan of deb-common.sh): kept where the node holds it newer, kept where
# moving it would strand a package of the node the bundle does not carry, and
# upgraded otherwise, timesyncd with it since both are of one source. Forcing
# it there refused nodes for nothing: DGX OS holds libudev-dev, which its
# nvsm depends on and which pins libudev1 at exactly its version, and a bundle
# one build ahead of such a node that carried no libudev-dev could only go in
# by taking the two away.
#
# The node is judged as the install leaves it once UBUNTU_REMOVED_PACKAGES are
# gone. Removing those brings no timesyncd and takes none away: each of them
# and timesyncd provide time-daemon and conflict with it, so a node holds one
# of them at most, and the timesyncd asked about here is one that stays. That
# leaves only the list itself to look at: were systemd-timesyncd ever put on
# it, no node would hold one by the time the bundle is laid down
ubuntu_systemd_is_principal() {
  local os_dir=$1

  # 26.04 keeps its time on chrony and holds no timesyncd for the systemd
  # directory to carry: chrony pins nothing of systemd, so there the systemd
  # directory is a dependency like any other, and a node that holds systemd
  # newer keeps it
  [[ $os_dir = "ubuntu26.04" ]] && return 1

  local removed
  for removed in "${UBUNTU_REMOVED_PACKAGES[@]}"; do
    [[ $removed = "systemd" || $removed = "systemd-timesyncd" ]] && return 0
  done

  local systemd_version
  local timesyncd_version
  systemd_version=$(deb_held_version systemd)
  timesyncd_version=$(deb_held_version systemd-timesyncd)

  [[ -n $timesyncd_version && $timesyncd_version = "$systemd_version" ]] && return 1

  return 0
}

# The deb files given, one per line, in the order the install of the ubuntu
# named lays them down, which is the order apt is asked of them in turn
# (deb_test_in_turn). That is the order given, but for a 26.04 node holding a
# time-daemon other than chrony: the install swaps those for the chrony of the
# bundle in one transaction before any other directory goes in
# (ubuntu2604_replace_time_daemons of install-packages.sh). Asked of the
# removals without that chrony, apt keeps "chrony | time-daemon" of
# ubuntu-minimal only by removing ubuntu-minimal, and the node would be refused
# for what the install never does.
#
#   ubuntu_deb_install_order <os dir> <removed name>... -- <deb files>
ubuntu_deb_install_order() {
  local os_dir=$1
  shift
  local removed=()
  while [[ $# -gt 0 && $1 != "--" ]]; do
    removed+=("$1")
    shift
  done
  shift

  if [[ $os_dir != "ubuntu26.04" || ${#removed[@]} = 0 ]]; then
    [[ $# -gt 0 ]] && printf '%s\n' "$@"
    return 0
  fi

  local file
  for file in "$@"; do
    if [[ $(basename "$(dirname "$file")") = "chrony" ]]; then
      echo "$file"
    fi
  done
  for file in "$@"; do
    if [[ $(basename "$(dirname "$file")") != "chrony" ]]; then
      echo "$file"
    fi
  done

  return 0
}
