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
# runs on an ubuntu. systemd-timesyncd itself is left where it is: the systemd
# directory carries it and goes in at its version (setup_deb_plan_args of
# install-packages.sh), so there is nothing a removal would do that the install
# does not
UBUNTU_REMOVED_PACKAGES=(ntp chrony)

# The directories of an ubuntu, in the order the dependencies between them want
UBUNTU_DEB_DIRS=(nfs-common systemd dbus pigz slirp containerd iptables ebtables conntrack nftables docker nvidia-container-toolkit ethtool socat open-iscsi multipath-tools sg3-utils lsscsi)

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
