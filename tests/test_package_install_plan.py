"""rpm-common.sh and deb-common.sh plan an install once, over every directory
of it, and then install each directory from that plan.

What a plan made per directory got wrong is what these exist to stop. The
packages of one source are kept together only when they are planned together,
and a bundle puts them in different directories: libselinux in the first
directory of the rhel 8 bundle and libselinux-devel, pinned to it exactly, in
the last; python3.10 in one directory of setup-venv.sh and python3.10-venv,
pinned the same way, in another. A node holding the library newer kept it
when its directory was planned, and was then handed the headers when theirs
was, which rpm refused after the install had already erased chrony.

Run as the scripts run them: bash sourcing the library after msg and die, the
way the cli template leaves them, with rpm and dpkg standing in as scripts on
PATH that log what they are handed, and the planner reading --facts for what
the node holds. These need a bash; on windows the one of git is named through
KI_TEST_BASH, since the bash on PATH there may be the one of wsl.
"""
import os
import re
import shutil
import subprocess
import sys
import textwrap
from pathlib import Path

import pytest
import yaml

REPO = Path(__file__).resolve().parents[1]
LIB = REPO / "scripts" / "all-node" / "linux-package"

BASH = os.environ.get("KI_TEST_BASH") or (shutil.which("bash") if sys.platform != "win32" else None)

pytestmark = pytest.mark.skipif(BASH is None, reason="needs a bash, named through KI_TEST_BASH on windows")

PRELUDE = """
set -Eeuo pipefail
msg() { echo >&2 -e "${1-}"; }
die() { msg "$1"; exit "${2-1}"; }
"""

# rpm and dpkg, as far as the library asks of them: one line of arguments per
# call, and for dpkg the version comparison the plan is made with
RPM_STUB = """#!/usr/bin/env bash
printf '%s\\n' "$*" >> "$STUB_LOG"
"""

DPKG_STUB = """#!/usr/bin/env bash
if [[ $1 = --compare-versions ]]; then
  a=$2 op=$3 b=$4
  newest=$(printf '%s\\n%s\\n' "$a" "$b" | sort -V | tail -1)
  case $op in
    eq) [[ $a = "$b" ]] ;;
    gt) [[ $a != "$b" && $newest = "$a" ]] ;;
    lt) [[ $a != "$b" && $newest = "$b" ]] ;;
    ge) [[ $newest = "$a" ]] ;;
    le) [[ $newest = "$b" ]] ;;
    *) exit 2 ;;
  esac
  exit $?
fi
printf '%s\\n' "$*" >> "$STUB_LOG"
"""

# A deb is a file beside a .fields file holding what dpkg-deb -W would say of
# it: package, version, architecture and the Source field, tab separated. The
# Source field carries a version in parentheses where the source was built at
# another one than the binary, which is why one of the fixtures below has one.
# dpkg-deb -f asks for one field: the package from the same file, and the
# Pre-Depends and Depends from a .pre-depends and a .depends file beside it,
# empty when there is none
DPKG_DEB_STUB = """#!/usr/bin/env bash
if [[ $1 = -f ]]; then
  case $3 in
    Package) cut -f1 "$2.fields" ;;
    Pre-Depends) cat "$2.pre-depends" 2>/dev/null || true ;;
    Depends) cat "$2.depends" 2>/dev/null || true ;;
    *) exit 2 ;;
  esac
  exit 0
fi
cat "${@: -1}.fields"
"""

# What the node holds, one installed package per line of STUB_STATUS: source,
# package, version and what it depends on, tab separated. Answers the two
# questions deb_plan asks: every package by its source with its dependencies,
# and the version of one package. A package is installed unless STUB_STATES
# says otherwise, one per line as package|status|config version, the state a
# run cut off halfway leaves; the config version is said only when asked for
DPKG_QUERY_STUB = """#!/usr/bin/env bash
fmt="" name=""
for arg in "$@"; do
  case $arg in
    -W) ;;
    -f=*) fmt=${arg#-f=} ;;
    *) name=$arg ;;
  esac
done
if [[ $fmt = *source:Package* ]]; then
  while IFS=$'\\t' read -r source package version depends; do
    printf '%s\\t%s\\tii \\t%s\\n' "$source" "$package" "$depends"
  done < "$STUB_STATUS"
  exit 0
fi
name=${name%%:*}
while IFS=$'\\t' read -r source package version depends; do
  if [[ $package = "$name" ]]; then
    state="ii " config=""
    if [[ -f $STUB_STATES ]]; then
      while IFS='|' read -r p s c; do
        [[ $p = "$name" ]] && state=$s config=$c
      done < "$STUB_STATES"
    fi
    if [[ $fmt = *Config-Version* ]]; then
      printf '%s\\t%s\\t%s\\n' "$state" "$version" "$config"
    else
      printf '%s\\t%s\\n' "$state" "$version"
    fi
    exit 0
  fi
done < "$STUB_STATUS"
exit 1
"""


class Host:
    """A bundle directory, a node, and the stubs on PATH."""

    def __init__(self, tmp_path):
        self.bundle = tmp_path / "bundle"
        self.bundle.mkdir()
        self.bin = tmp_path / "bin"
        self.bin.mkdir()
        self.log = tmp_path / "calls.log"
        self.status = tmp_path / "status"
        self.status.write_text("")
        self.states = tmp_path / "states"
        self.facts = tmp_path / "facts.yml"
        for name, body in (("rpm", RPM_STUB), ("dpkg", DPKG_STUB),
                           ("dpkg-deb", DPKG_DEB_STUB), ("dpkg-query", DPKG_QUERY_STUB)):
            stub = self.bin / name
            stub.write_text(body)
            stub.chmod(0o755)

    def rpm(self, path, **facts):
        """An rpm of the bundle at path, and what the planner is told of it."""
        file = self.bundle / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.touch()
        facts.setdefault("name", file.stem)
        facts.setdefault("evr", "0:1.0-1.el8")
        facts.setdefault("srpm", f"{facts['name']}.src.rpm")
        facts["file"] = file.name
        known = yaml.safe_load(self.facts.read_text()) if self.facts.exists() else []
        self.facts.write_text(yaml.safe_dump(known + [facts]))

    def deb(self, path, package, version, source=None, arch="amd64", pre_depends=None, depends=None):
        file = self.bundle / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.touch()
        (self.bundle / f"{path}.fields").write_text(f"{package}\t{version}\t{arch}\t{source or package}\n")
        if pre_depends:
            (self.bundle / f"{path}.pre-depends").write_text(f"{pre_depends}\n")
        if depends:
            (self.bundle / f"{path}.depends").write_text(f"{depends}\n")

    def installed(self, package, version, source=None, depends="", state=None, config_version=""):
        with self.status.open("a") as f:
            f.write(f"{source or package}\t{package}\t{version}\t{depends}\n")
        if state:
            with self.states.open("a") as f:
                f.write(f"{package}|{state}|{config_version}\n")

    def run(self, library, script):
        env = dict(os.environ)
        env["PATH"] = str(self.bin) + os.pathsep + env["PATH"]
        env.update({
            "STUB_LOG": self.log.as_posix(),
            "STUB_STATUS": self.status.as_posix(),
            "STUB_STATES": self.states.as_posix(),
            "FACTS": self.facts.as_posix(),
            "PYTHON": Path(sys.executable).as_posix(),
            "LIB": LIB.as_posix(),
        })
        body = PRELUDE + f'source "$LIB/{library}"\n' + textwrap.dedent(script)
        return subprocess.run([BASH, "-c", body], cwd=self.bundle, env=env,
                              capture_output=True, text=True, check=False)

    def calls(self):
        return self.log.read_text().splitlines() if self.log.exists() else []


@pytest.fixture
def host(tmp_path):
    return Host(tmp_path)


# The planner is run through the python of the node, which here is the one of
# the tests, and reads the facts rather than rpm
RPM_SCRIPT = """
rpm_python() { printf '%s\\n' "$PYTHON"; }
rpm_plan_install --facts "$FACTS" -- nfs-utils/libselinux.rpm devel/libselinux-devel.rpm
rpm_install_planned nfs-utils nfs-utils/libselinux.rpm
echo "nfs-utils=$rpm_installed_count"
rpm_install_planned devel devel/libselinux-devel.rpm
echo "devel=$rpm_installed_count"
"""


def test_the_headers_of_a_library_the_node_holds_newer_are_kept_out_with_it(host):
    host.rpm("nfs-utils/libselinux.rpm", srpm="libselinux-3.6-1.el8.src.rpm",
             installed="newer", installed_evr="0:3.6-3.el8")
    host.rpm("devel/libselinux-devel.rpm", srpm="libselinux-3.6-1.el8.src.rpm")

    result = host.run("rpm-common.sh", RPM_SCRIPT)

    assert result.returncode == 0, result.stderr
    assert host.calls() == []
    assert result.stdout.split() == ["nfs-utils=0", "devel=0"]
    assert "source libselinux is kept" in result.stderr


def test_each_directory_is_handed_over_in_its_turn_after_rpm_has_tried_it(host):
    host.rpm("nfs-utils/libselinux.rpm", srpm="libselinux-3.6-1.el8.src.rpm",
             installed="older", installed_evr="0:3.5-1.el8")
    host.rpm("devel/libselinux-devel.rpm", srpm="libselinux-3.6-1.el8.src.rpm")

    result = host.run("rpm-common.sh", RPM_SCRIPT)

    assert result.returncode == 0, result.stderr
    assert host.calls() == [
        "-Uvh --test --force nfs-utils/libselinux.rpm",
        "-Uvh --force nfs-utils/libselinux.rpm",
        "-Uvh --test --force devel/libselinux-devel.rpm",
        "-Uvh --force devel/libselinux-devel.rpm",
    ]
    assert result.stdout.split() == ["nfs-utils=1", "devel=1"]


def test_a_directory_is_refused_unless_the_install_was_planned(host):
    host.rpm("devel/libselinux-devel.rpm")

    result = host.run("rpm-common.sh", """
        rpm_python() { printf '%s\\n' "$PYTHON"; }
        rpm_install_planned devel devel/libselinux-devel.rpm
    """)

    assert result.returncode != 0
    assert "was not planned" in result.stderr
    assert host.calls() == []


def test_one_directory_that_is_the_whole_install_is_planned_as_itself(host):
    # setup-venv.sh lays down one directory and nothing else
    host.rpm("python3.12/python3.12.rpm")
    host.rpm("python3.12/python3.12-libs.rpm", srpm="python3.12.src.rpm")

    result = host.run("rpm-common.sh", """
        rpm_python() { printf '%s\\n' "$PYTHON"; }
        rpm_install_files python3.12 --facts "$FACTS" -- python3.12/python3.12.rpm python3.12/python3.12-libs.rpm
        echo "installed=$rpm_installed_count"
    """)

    assert result.returncode == 0, result.stderr
    assert host.calls() == [
        "-Uvh --test --force python3.12/python3.12.rpm python3.12/python3.12-libs.rpm",
        "-Uvh --force python3.12/python3.12.rpm python3.12/python3.12-libs.rpm",
    ]
    assert "installed=2" in result.stdout


# rpm as rpm_require_installable asks of it besides the test transaction: the
# name of a package file, which here is the name of the file, and whether the
# node holds a name, which it does when STUB_STATUS lists it
RPM_QUERY_STUB = """#!/usr/bin/env bash
if [[ $1 = -qp ]]; then
  basename "${@: -1}" .rpm | tr -d '\\n'
  exit 0
fi
if [[ $1 = -q ]]; then
  grep -qx -- "$2" "$STUB_STATUS"
  exit $?
fi
printf '%s\\n' "$*" >> "$STUB_LOG"
"""

REQUIRE_SCRIPT = """
rpm_python() { printf '%s\\n' "$PYTHON"; }
rpm_require_installable -- --facts "$FACTS" -- nfs-utils/nfs-utils.rpm nfs-utils/libnfsidmap.rpm
echo "installable"
"""


def lay_nfs_utils_down_beside_a_newer_libnfsidmap(host):
    # A node one minor ahead of the bundle: it holds libnfsidmap, which is built
    # from the source of nfs-utils, newer than the bundle carries it
    (host.bin / "rpm").write_text(RPM_QUERY_STUB)
    host.rpm("nfs-utils/nfs-utils.rpm", srpm="nfs-utils-2.5.4-42.el9_8.src.rpm", evr="1:2.5.4-42.el9_8")
    host.rpm("nfs-utils/libnfsidmap.rpm", srpm="nfs-utils-2.5.4-42.el9_8.src.rpm", evr="1:2.5.4-42.el9_8",
             installed="newer", installed_evr="1:2.5.4-45.el9")


def test_a_node_is_refused_when_the_package_a_directory_is_named_for_is_kept_out_and_absent(host):
    # The plan leaves nfs-utils out with its source, rpm has no complaint since
    # no package asks for it, and the install used to end well without it
    lay_nfs_utils_down_beside_a_newer_libnfsidmap(host)

    result = host.run("rpm-common.sh", REQUIRE_SCRIPT)

    assert result.returncode != 0
    assert 'package["nfs-utils"] from nfs-utils.rpm: source nfs-utils is kept' in result.stderr
    assert "Nothing was changed" in result.stderr
    assert "installable" not in result.stdout
    assert host.calls() == []


def test_a_package_a_directory_is_named_for_that_the_node_holds_is_kept_without_a_refusal(host):
    # The same node once it has nfs-utils of its own minor: the source is kept,
    # and there is nothing missing to refuse the node for
    lay_nfs_utils_down_beside_a_newer_libnfsidmap(host)
    host.status.write_text("nfs-utils\n")

    result = host.run("rpm-common.sh", REQUIRE_SCRIPT)

    assert result.returncode == 0, result.stderr
    assert "installable" in result.stdout


DEB_SCRIPT = """
deb_plan_install python3.10/python3.10.deb python3/python3-minimal.deb python3/python3.deb python3.10-venv/python3.10-venv.deb
deb_install_planned python3.10 -- python3.10/python3.10.deb
deb_install_planned python3-minimal -- python3/python3-minimal.deb
deb_install_planned python3 -- python3/python3-minimal.deb python3/python3.deb
deb_install_planned python3.10-venv -- python3.10-venv/python3.10-venv.deb
"""


def lay_python_down(host):
    host.deb("python3.10/python3.10.deb", "python3.10", "3.10.12-2")
    host.deb("python3/python3-minimal.deb", "python3-minimal", "3.10.6-1", source="python3-defaults (3.10.6-1)")
    host.deb("python3/python3.deb", "python3", "3.10.6-1", source="python3-defaults")
    host.deb("python3.10-venv/python3.10-venv.deb", "python3.10-venv", "3.10.12-2", source="python3.10")


def test_the_venv_package_is_kept_out_with_the_python_the_node_holds_newer(host):
    lay_python_down(host)
    host.installed("python3.10", "3.10.12-3")

    result = host.run("deb-common.sh", DEB_SCRIPT)

    assert result.returncode == 0, result.stderr
    assert "source python3.10 is kept" in result.stderr
    assert host.calls() == [
        "-i python3/python3-minimal.deb",
        "-i python3/python3.deb",
    ]


def test_a_deb_installed_by_an_earlier_directory_is_not_handed_over_again(host):
    # python3-minimal goes in before the rest of python3, and its directory
    # then names it again
    lay_python_down(host)
    host.installed("python3.10", "3.10.12-1")

    result = host.run("deb-common.sh", DEB_SCRIPT)

    assert result.returncode == 0, result.stderr
    assert host.calls() == [
        "-i python3.10/python3.10.deb",
        "-i python3/python3-minimal.deb",
        "-i python3/python3.deb",
        "-i python3.10-venv/python3.10-venv.deb",
    ]


def deb_actions(result):
    """The action per deb of a deb_plan printed to stdout."""
    assert result.returncode == 0, result.stderr
    return {path: action for action, path, _ in (line.split("\t") for line in result.stdout.splitlines())}


def test_the_python_of_setup_venv_goes_in_over_a_newer_one_as_a_principal_directory(host):
    # setup-venv.sh names its directories as principal ones: the venv package
    # is not on an ubuntu image and wants the python at exactly its version, so
    # a node holding the python newer gets the bundle's, downgrade and all
    lay_python_down(host)
    host.installed("python3.10", "3.10.12-3")

    result = host.run("deb-common.sh", """
        deb_principal_dirs=(python3.10 python3 python3-distutils python3.10-venv)
    """ + DEB_SCRIPT)

    assert result.returncode == 0, result.stderr
    assert host.calls() == [
        "-i python3.10/python3.10.deb",
        "-i python3/python3-minimal.deb",
        "-i python3/python3.deb",
        "-i python3.10-venv/python3.10-venv.deb",
    ]


def test_a_source_is_kept_for_a_deb_of_the_node_that_pins_the_upgrade(host):
    # python3-nftables of the node depends on nftables at exactly its version
    # and the bundle does not carry it, so nothing would move it along
    host.deb("nftables/nftables.deb", "nftables", "1.0.2-1ubuntu3")
    host.installed("nftables", "1.0.2-1ubuntu2")
    host.installed("python3-nftables", "1.0.2-1ubuntu2", source="nftables",
                   depends="libc6 (>= 2.34), nftables (= 1.0.2-1ubuntu2), python3")

    result = host.run("deb-common.sh", "deb_plan nftables/nftables.deb")

    assert deb_actions(result) == {"nftables/nftables.deb": "skip"}
    assert "source nftables is kept" in result.stdout
    assert "python3-nftables" in result.stdout


def test_a_source_whose_siblings_are_all_in_the_bundle_is_not_kept_for_them(host):
    # The systemd directory of the 22.04 bundle: every deb of the node's systemd
    # family is in it, so nothing is stranded and the whole of it moves. This is
    # what the dpkg-deb of 22.04 got wrong through source:Package
    for name in ("systemd", "systemd-sysv", "libnss-systemd", "libpam-systemd", "libsystemd0", "libudev1", "udev"):
        host.deb(f"systemd/{name}.deb", name, "249.11-0ubuntu3.22", source="systemd")
        host.installed(name, "249.11-0ubuntu3", source="systemd",
                       depends="systemd (= 249.11-0ubuntu3)" if name != "systemd" else "libsystemd0 (= 249.11-0ubuntu3)")

    result = host.run("deb-common.sh", "deb_plan systemd/*.deb")

    assert set(deb_actions(result).values()) == {"install"}


def test_a_deb_of_the_node_that_does_not_pin_the_upgrade_does_not_hold_it_back(host):
    # libsystemd-dev comes from systemd and wants libsystemd0 no newer than it
    # is, so a newer systemd leaves it as it is
    host.deb("systemd/systemd.deb", "systemd", "249.11-0ubuntu3.15")
    host.deb("systemd/libsystemd0.deb", "libsystemd0", "249.11-0ubuntu3.15", source="systemd")
    host.installed("systemd", "249.11-0ubuntu3.12")
    host.installed("libsystemd0", "249.11-0ubuntu3.12", source="systemd")
    host.installed("libsystemd-dev", "249.11-0ubuntu3.12", source="systemd",
                   depends="libsystemd0 (>= 249.11-0ubuntu3.12), libsystemd0 (<< 249.12)")

    result = host.run("deb-common.sh", "deb_plan systemd/systemd.deb systemd/libsystemd0.deb")

    assert deb_actions(result) == {"systemd/systemd.deb": "install", "systemd/libsystemd0.deb": "install"}


def test_what_the_release_declares_goes_in_over_a_newer_deb(host):
    host.deb("docker/docker-ce.deb", "docker-ce", "5:29.8.1-1~ubuntu.22.04~jammy")
    host.installed("docker-ce", "5:29.9.0-1~ubuntu.22.04~jammy")

    result = host.run("deb-common.sh", """
        deb_principals=(docker-ce)
        deb_plan docker/docker-ce.deb
    """)

    assert deb_actions(result) == {"docker/docker-ce.deb": "install"}


def test_a_declared_deb_is_not_kept_back_by_its_source(host):
    host.deb("docker/docker-ce.deb", "docker-ce", "5:29.8.1-1~ubuntu.22.04~jammy")
    host.deb("docker/docker-ce-rootless-extras.deb", "docker-ce-rootless-extras",
             "5:29.8.1-1~ubuntu.22.04~jammy", source="docker-ce")
    host.installed("docker-ce", "5:29.7.0-1~ubuntu.22.04~jammy")
    host.installed("docker-ce-rootless-extras", "5:29.9.0-1~ubuntu.22.04~jammy", source="docker-ce")

    result = host.run("deb-common.sh", """
        deb_principals=(docker-ce)
        deb_plan docker/docker-ce.deb docker/docker-ce-rootless-extras.deb
    """)

    assert deb_actions(result) == {"docker/docker-ce.deb": "install",
                                   "docker/docker-ce-rootless-extras.deb": "skip"}


def test_a_deb_in_two_directories_is_planned_once(host):
    host.deb("containerd/libseccomp2.deb", "libseccomp2", "2.5.3-2ubuntu2")
    host.deb("docker/libseccomp2.deb", "libseccomp2", "2.5.3-2ubuntu2")

    result = host.run("deb-common.sh", "deb_plan containerd/libseccomp2.deb docker/libseccomp2.deb")

    assert deb_actions(result) == {"containerd/libseccomp2.deb": "install", "docker/libseccomp2.deb": "skip"}


def test_dpkg_options_go_before_the_debs(host):
    host.deb("systemd/systemd.deb", "systemd", "249.11-1")

    result = host.run("deb-common.sh", """
        deb_install_files systemd --force-confnew -- systemd/systemd.deb
        echo "installed=$deb_installed_count"
    """)

    assert result.returncode == 0, result.stderr
    assert host.calls() == ["-i --force-confnew systemd/systemd.deb"]
    assert "installed=1" in result.stdout


# The systemd directory of an ubuntu as install-packages.sh and
# check-packages.sh plan it: a principal one only on a node that has no
# systemd-timesyncd fitting its systemd, which both ask of package-sets.sh
SYSTEMD_FAMILY = ("systemd", "systemd-sysv", "systemd-timesyncd", "udev", "libudev1", "libsystemd0")

SYSTEMD_PLAN_SCRIPT = """
source "$LIB/package-sets.sh"
deb_principal_dirs=()
if ubuntu_systemd_is_principal ubuntu24.04; then
  deb_principal_dirs+=(systemd)
fi
deb_assume_absent=("${UBUNTU_REMOVED_PACKAGES[@]}")
"""


def lay_systemd_down(host, version="255.4-1ubuntu8.19"):
    for name in SYSTEMD_FAMILY:
        host.deb(f"systemd/{name}.deb", name, version, source="systemd")


def hold_systemd(host, version, without=()):
    for name in SYSTEMD_FAMILY:
        if name in without:
            continue
        pin = "libsystemd0" if name == "systemd" else "libudev1" if name == "udev" else "systemd"
        host.installed(name, version, source="systemd", depends=f"libc6 (>= 2.38), {pin} (= {version})")


def test_the_systemd_of_the_bundle_is_not_forced_onto_a_node_whose_timesyncd_is_whole(host):
    hold_systemd(host, "255.4-1ubuntu8.18")

    result = host.run("package-sets.sh", 'ubuntu_systemd_is_principal ubuntu24.04 && echo "forced" || echo "left to the plan"')

    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "left to the plan"


def test_the_systemd_of_the_bundle_is_never_forced_onto_a_2604_node(host):
    # 26.04 keeps its time on chrony and holds no timesyncd, which on any other
    # ubuntu would force the systemd of the bundle
    hold_systemd(host, "259.1-1ubuntu1", without=("systemd-timesyncd",))

    result = host.run("package-sets.sh", """
        ubuntu_systemd_is_principal ubuntu26.04 && echo "forced" || echo "left to the plan"
        ubuntu_systemd_is_principal ubuntu24.04 && echo "forced" || echo "left to the plan"
    """)

    assert result.returncode == 0, result.stderr
    assert result.stdout.split("\n")[:2] == ["left to the plan", "forced"]


@pytest.mark.parametrize("holds", [
    # the ubuntu images of ec2: chrony, and no timesyncd
    [("systemd", "255.4-1ubuntu8.20"), ("chrony", "4.5-1ubuntu4.2")],
    # a timesyncd the systemd of the node has moved away from
    [("systemd", "255.4-1ubuntu8.20"), ("systemd-timesyncd", "255.4-1ubuntu8.18")],
    # a minimal install with no time service at all
    [("systemd", "255.4-1ubuntu8.18")],
])
def test_the_systemd_of_the_bundle_is_forced_onto_a_node_without_a_timesyncd_that_fits(host, holds):
    lay_systemd_down(host)
    for name, version in holds:
        host.installed(name, version, source="systemd" if name.startswith("systemd") else None)

    result = host.run("deb-common.sh", SYSTEMD_PLAN_SCRIPT + "deb_plan systemd/*.deb")

    # Every deb of the directory, over a newer systemd as much as over none
    assert set(deb_actions(result).values()) == {"install"}
    assert "declared by the release" in result.stdout


def test_a_node_with_a_whole_timesyncd_keeps_its_systemd_for_a_package_that_pins_it(host):
    # DGX OS 7.5.0 on a DGX B200: the systemd family one build behind the
    # bundle, and libudev-dev, which nvsm depends on, pinned to its libudev1.
    # Forced, the bundle's libudev1 could only go in with libudev-dev and nvsm
    # taken away, and apt refused the node
    lay_systemd_down(host)
    hold_systemd(host, "255.4-1ubuntu8.18")
    host.installed("libudev-dev", "255.4-1ubuntu8.18", source="systemd",
                   depends="libudev1 (= 255.4-1ubuntu8.18)")
    host.installed("nvsm", "25.03.5", depends="libudev-dev, python3")
    (host.bin / "apt-get").write_text(APT_GET_STUB)
    (host.bin / "apt-get").chmod(0o755)

    plan = host.run("deb-common.sh", SYSTEMD_PLAN_SCRIPT + "deb_plan systemd/*.deb")
    install = host.run("deb-common.sh", SYSTEMD_PLAN_SCRIPT + """
        deb_assume_absent=()
        deb_require_installable "${UBUNTU_REMOVED_PACKAGES[@]}" -- systemd/*.deb
        echo "installable"
    """)

    assert set(deb_actions(plan).values()) == {"skip"}
    assert "source systemd is kept" in plan.stdout
    assert "libudev-dev" in plan.stdout
    # Nothing goes in, so there is nothing for apt to refuse
    assert install.returncode == 0, install.stderr
    assert "installable" in install.stdout
    assert host.calls() == []


def test_a_node_with_a_whole_timesyncd_and_nothing_pinned_is_upgraded_with_it(host):
    lay_systemd_down(host)
    hold_systemd(host, "255.4-1ubuntu8.18")

    result = host.run("deb-common.sh", SYSTEMD_PLAN_SCRIPT + "deb_plan systemd/*.deb")

    assert set(deb_actions(result).values()) == {"install"}
    assert "upgrades 255.4-1ubuntu8.18" in result.stdout
    assert "declared by the release" not in result.stdout


def test_a_node_with_a_whole_timesyncd_keeps_a_systemd_newer_than_the_bundle(host):
    lay_systemd_down(host)
    hold_systemd(host, "255.4-1ubuntu8.20")

    result = host.run("deb-common.sh", SYSTEMD_PLAN_SCRIPT + "deb_plan systemd/*.deb")

    assert set(deb_actions(result).values()) == {"skip"}


# The siblings of the systemd directory: the other debs of its source, which
# the bundle carries so that a node holding one is moved whole
SIBLINGS_PLAN_SCRIPT = SYSTEMD_PLAN_SCRIPT + """
deb_sibling_dirs=(systemd-siblings)
"""


def lay_siblings_down(host, version="255.4-1ubuntu8.19"):
    for name in ("libudev-dev", "libsystemd-dev", "systemd-coredump"):
        host.deb(f"systemd-siblings/{name}.deb", name, version, source="systemd")


def hold_libudev_dev(host, version):
    host.installed("libudev-dev", version, source="systemd", depends=f"libudev1 (= {version})")
    host.installed("nvsm", "25.03.5", depends="libudev-dev, python3")


def test_a_sibling_the_node_holds_moves_with_its_source_and_the_others_stay_out(host):
    # The node of DGX OS again, against a bundle that carries the siblings:
    # libudev-dev no longer holds the source back, and goes up with libudev1
    lay_systemd_down(host)
    lay_siblings_down(host)
    hold_systemd(host, "255.4-1ubuntu8.18")
    hold_libudev_dev(host, "255.4-1ubuntu8.18")

    result = host.run("deb-common.sh", SIBLINGS_PLAN_SCRIPT + "deb_plan systemd/*.deb systemd-siblings/*.deb")

    actions = deb_actions(result)
    assert {path: action for path, action in actions.items() if path.startswith("systemd/")} == {
        f"systemd/{name}.deb": "install" for name in SYSTEMD_FAMILY}
    assert actions["systemd-siblings/libudev-dev.deb"] == "install"
    assert actions["systemd-siblings/libsystemd-dev.deb"] == "skip"
    assert actions["systemd-siblings/systemd-coredump.deb"] == "skip"
    assert "is kept" not in result.stdout
    assert "the node does not hold libsystemd-dev" in result.stdout


def test_a_sibling_goes_to_dpkg_in_the_call_of_the_systemd_directory(host):
    lay_systemd_down(host)
    lay_siblings_down(host)
    hold_systemd(host, "255.4-1ubuntu8.18")
    hold_libudev_dev(host, "255.4-1ubuntu8.18")

    result = host.run("deb-common.sh", SIBLINGS_PLAN_SCRIPT + """
        deb_assume_absent=()
        deb_plan_install systemd/*.deb systemd-siblings/*.deb
        deb_install_planned systemd --force-confnew -- systemd/*.deb systemd-siblings/*.deb
        echo "installed=$deb_installed_count"
    """)

    assert result.returncode == 0, result.stderr
    [call] = host.calls()
    assert call.startswith("-i --force-confnew ")
    assert set(call.split()[2:]) == {f"systemd/{name}.deb" for name in SYSTEMD_FAMILY} | {
        "systemd-siblings/libudev-dev.deb"}
    assert "installed=7" in result.stdout
    # A sibling the node never held is not something it keeps, and is not said
    assert "libsystemd-dev" not in result.stderr
    assert "systemd-coredump" not in result.stderr


def test_a_sibling_stays_with_a_source_the_node_keeps(host):
    # The node holds its systemd newer than the bundle, and libudev-dev with it
    lay_systemd_down(host)
    lay_siblings_down(host)
    hold_systemd(host, "255.4-1ubuntu8.20")
    hold_libudev_dev(host, "255.4-1ubuntu8.20")

    result = host.run("deb-common.sh", SIBLINGS_PLAN_SCRIPT + "deb_plan systemd/*.deb systemd-siblings/*.deb")

    assert set(deb_actions(result).values()) == {"skip"}
    assert "nothing of source systemd goes in, so libudev-dev 255.4-1ubuntu8.20 of the node stays with it" \
        in result.stdout


def test_a_sibling_the_bundle_does_not_carry_still_keeps_the_source_and_the_carried_one_with_it(host):
    # systemd-container is of the source, pins systemd, and is not in this
    # bundle: the source stays, and libudev-dev, which the bundle does carry,
    # is not laid down onto a libudev1 that did not move
    lay_systemd_down(host)
    lay_siblings_down(host)
    hold_systemd(host, "255.4-1ubuntu8.18")
    hold_libudev_dev(host, "255.4-1ubuntu8.18")
    host.installed("systemd-container", "255.4-1ubuntu8.18", source="systemd",
                   depends="systemd (= 255.4-1ubuntu8.18)")

    result = host.run("deb-common.sh", SIBLINGS_PLAN_SCRIPT + "deb_plan systemd/*.deb systemd-siblings/*.deb")

    assert set(deb_actions(result).values()) == {"skip"}
    # Named alone: libudev-dev is carried, so it is not what would be left
    assert "would leave systemd-container of the node" in result.stdout


def test_a_sibling_follows_a_forced_systemd_down(host):
    # No timesyncd, so the bundle's systemd goes in over a newer one, and the
    # libudev-dev pinned to the newer libudev1 goes down beside it
    lay_systemd_down(host)
    lay_siblings_down(host)
    hold_systemd(host, "255.4-1ubuntu8.20", without=("systemd-timesyncd",))
    host.installed("chrony", "4.5-1ubuntu4.2")
    hold_libudev_dev(host, "255.4-1ubuntu8.20")

    result = host.run("deb-common.sh", SIBLINGS_PLAN_SCRIPT + "deb_plan systemd/*.deb systemd-siblings/*.deb")

    actions = deb_actions(result)
    assert all(actions[f"systemd/{name}.deb"] == "install" for name in SYSTEMD_FAMILY)
    assert actions["systemd-siblings/libudev-dev.deb"] == "install"
    assert actions["systemd-siblings/systemd-coredump.deb"] == "skip"


def test_a_bundle_without_the_siblings_directory_is_planned_as_it_was(host):
    # Every bundle made before there were siblings: the directory is named to
    # the plan and is not there
    lay_systemd_down(host)
    hold_systemd(host, "255.4-1ubuntu8.18")
    hold_libudev_dev(host, "255.4-1ubuntu8.18")

    with_siblings_named = host.run("deb-common.sh", SIBLINGS_PLAN_SCRIPT + "deb_plan systemd/*.deb")
    without = host.run("deb-common.sh", SYSTEMD_PLAN_SCRIPT + "deb_plan systemd/*.deb")

    assert with_siblings_named.returncode == 0, with_siblings_named.stderr
    assert with_siblings_named.stdout == without.stdout
    assert set(deb_actions(without).values()) == {"skip"}
    assert "source systemd is kept" in without.stdout


def test_the_siblings_are_tried_in_the_turn_of_the_systemd_directory(host):
    # dpkg is handed them in one call, so apt is asked about them in one
    # transaction: tried a turn apart, it would plan to remove libudev-dev
    (host.bin / "apt-get").write_text(APT_GET_STUB)
    (host.bin / "apt-get").chmod(0o755)
    Path(str(host.status) + ".apt").write_text("Remv nvsm [25.03.5]\n")

    result = host.run("deb-common.sh", """
        deb_sibling_dirs=(systemd-siblings)
        if problems=$(deb_test_in_turn ntp chrony -- nfs-common/nfs-common.deb systemd/libudev1.deb systemd/udev.deb \
                        systemd-siblings/libudev-dev.deb dbus/dbus.deb); then
          echo "installable"
        fi
        printf '%s\n' "$problems"
    """)

    assert result.returncode == 0, result.stderr
    assert result.stdout.splitlines() == ['  directory["nfs-common"]:', "Remv nvsm [25.03.5]"]
    tried = [call.split(" install ")[1] for call in host.calls()]
    assert tried == [
        "nfs-common/nfs-common.deb",
        "nfs-common/nfs-common.deb systemd/libudev1.deb systemd/udev.deb systemd-siblings/libudev-dev.deb",
        "nfs-common/nfs-common.deb systemd/libudev1.deb systemd/udev.deb systemd-siblings/libudev-dev.deb "
        "dbus/dbus.deb"]


def test_what_apt_refuses_for_the_siblings_is_said_under_the_systemd_directory(host):
    (host.bin / "apt-get").write_text("""#!/usr/bin/env bash
[[ " $* " = *" systemd-siblings/libudev-dev.deb "* ]] && echo "Remv nvsm [25.03.5]"
exit 0
""")
    (host.bin / "apt-get").chmod(0o755)

    result = host.run("deb-common.sh", """
        deb_sibling_dirs=(systemd-siblings)
        if problems=$(deb_test_in_turn -- nfs-common/nfs-common.deb systemd/libudev1.deb \
                        systemd-siblings/libudev-dev.deb); then
          echo "installable"
        fi
        printf '%s\n' "$problems"
    """)

    assert result.returncode == 0, result.stderr
    assert result.stdout.splitlines() == ['  directory["systemd"]:', "Remv nvsm [25.03.5]"]


def test_the_siblings_are_planned_straight_after_the_systemd_directory(host):
    result = host.run("package-sets.sh", """
        ubuntu_planned_deb_dirs ubuntu24.04
        echo "--"
        printf '%s\n' "${UBUNTU_DEB_DIRS[@]}"
    """)

    assert result.returncode == 0, result.stderr
    planned, _, installed = result.stdout.partition("--\n")
    planned, installed = planned.split(), installed.split()
    assert planned[planned.index("systemd") + 1] == "systemd-siblings"
    # Never a directory dpkg is handed by itself
    assert "systemd-siblings" not in installed
    assert [name for name in planned if name != "systemd-siblings"] == installed


# What check-packages.sh says of a package that keeps the bundle out: the
# version it can be brought up to from a repository, read from the bundle

def lay_libudev1_down(host, version="255.4-1ubuntu8.19"):
    host.deb(f"systemd/libudev1_{version}_amd64.deb", "libudev1", version, source="systemd")
    host.deb(f"systemd/systemd_{version}_amd64.deb", "systemd", version)


def test_a_package_pinned_to_a_bundled_one_of_its_source_is_told_the_version_to_follow_it_up_to(host):
    lay_libudev1_down(host)
    host.installed("libudev1", "255.4-1ubuntu8.18", source="systemd")
    hold_libudev_dev(host, "255.4-1ubuntu8.18")

    result = host.run("deb-common.sh", "deb_pin_fix_version libudev-dev -- systemd/*.deb")

    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "255.4-1ubuntu8.19"


def test_a_package_the_bundle_would_take_down_is_told_no_version(host):
    # A node the systemd of the bundle is forced down onto: the libudev-dev of
    # the bundle's build can not be had alone, and is said nothing of
    lay_libudev1_down(host, "255.4-1ubuntu8.18")
    host.installed("libudev1", "255.4-1ubuntu8.19", source="systemd")
    hold_libudev_dev(host, "255.4-1ubuntu8.19")

    result = host.run("deb-common.sh", "deb_pin_fix_version libudev-dev -- systemd/*.deb")

    assert result.returncode == 0, result.stderr
    assert result.stdout == ""


def test_a_package_of_another_source_than_what_it_pins_is_told_no_version(host):
    # Not built with libudev1, so the version of libudev1 says nothing of it
    lay_libudev1_down(host)
    host.installed("libudev1", "255.4-1ubuntu8.18", source="systemd")
    host.installed("vendor-agent", "1.0", depends="libudev1 (= 255.4-1ubuntu8.18)")

    result = host.run("deb-common.sh", "deb_pin_fix_version vendor-agent -- systemd/*.deb")

    assert result.returncode == 0, result.stderr
    assert result.stdout == ""


def test_a_package_that_pins_nothing_of_the_bundle_is_told_no_version(host):
    lay_libudev1_down(host)
    host.installed("libudev1", "255.4-1ubuntu8.18", source="systemd")
    host.installed("systemd-coredump", "255.4-1ubuntu8.18", source="systemd",
                   depends="libc6 (>= 2.34), systemd-container (= 255.4-1ubuntu8.18)")

    result = host.run("deb-common.sh", """
        deb_pin_fix_version systemd-coredump -- systemd/*.deb
        deb_pin_fix_version not-installed -- systemd/*.deb
    """)

    assert result.returncode == 0, result.stderr
    assert result.stdout == ""


# check-packages.sh asks the same library as the install, through the pieces
# rpm_require_installable and deb_require_installable are made of, so that what
# it says of a node is what the install would have said

RPM_TEST_STUB = """#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_LOG"
if [[ " $* " = *" --test "* ]]; then
  cat "$STUB_STATUS"
  [[ -s $STUB_STATUS ]] && exit 1
fi
exit 0
"""


def test_what_rpm_says_of_a_package_the_install_erases_is_not_a_problem(host):
    (host.bin / "rpm").write_text(RPM_TEST_STUB)
    host.status.write_text("error: Failed dependencies:\n"
                           "\tchrony conflicts with chrony-4.5-1.el9.x86_64\n")

    result = host.run("rpm-common.sh", """
        rpm_test_problems chrony ntp -- chrony/chrony.rpm
        echo "rc=$?"
    """)

    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "rc=0"
    assert host.calls() == ["-Uvh --test --force chrony/chrony.rpm"]


def test_what_rpm_refuses_is_printed_and_fails(host):
    (host.bin / "rpm").write_text(RPM_TEST_STUB)
    host.status.write_text("error: Failed dependencies:\n"
                           "\tchrony conflicts with chrony-4.5-1.el9.x86_64\n"
                           "\tlibcrypto.so.3(OPENSSL_3.3.0)(64bit) is needed by python3.12-libs-3.12.16-2.el9_9.x86_64\n")

    result = host.run("rpm-common.sh", """
        if problems=$(rpm_test_problems chrony -- python3.12/python3.12-libs.rpm); then
          echo "installable"
        fi
        printf '%s\n' "$problems"
    """)

    assert result.returncode == 0, result.stderr
    assert "installable" not in result.stdout
    assert result.stdout.splitlines() == [
        "\tlibcrypto.so.3(OPENSSL_3.3.0)(64bit) is needed by python3.12-libs-3.12.16-2.el9_9.x86_64"]


def test_nothing_is_tried_when_nothing_goes_in(host):
    (host.bin / "rpm").write_text(RPM_TEST_STUB)

    result = host.run("rpm-common.sh", "rpm_test_problems chrony --")

    assert result.returncode == 0, result.stderr
    assert host.calls() == []


APT_GET_STUB = """#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_LOG"
cat "$STUB_STATUS.apt"
"""


def test_a_removal_apt_plans_beyond_what_the_install_removes_is_a_problem(host):
    (host.bin / "apt-get").write_text(APT_GET_STUB)
    (host.bin / "apt-get").chmod(0o755)
    host.installed("chrony", "4.2-2ubuntu2")
    Path(str(host.status) + ".apt").write_text(
        "Inst libssl3 [3.0.2-0ubuntu1.18] (3.0.2-0ubuntu1.20 local)\n"
        "Remv chrony [4.2-2ubuntu2]\n"
        "Remv libssl-dev [3.0.2-0ubuntu1.18]\n")

    result = host.run("deb-common.sh", """
        if problems=$(deb_test_problems ntp chrony -- systemd/libssl3.deb); then
          echo "installable"
        fi
        printf '%s\n' "$problems"
    """)

    assert result.returncode == 0, result.stderr
    assert result.stdout.splitlines() == ["Remv libssl-dev [3.0.2-0ubuntu1.18]"]
    [call] = host.calls()
    assert re.fullmatch(
        r"-s -q -o Debug::NoLocking=1 -o Dir::Etc::SourceList=\S+/sources\.list -o Dir::Etc::SourceParts=\S+ "
        r"-o Dir::State::Lists=\S+ -o Dir::Cache::pkgcache= -o Dir::Cache::srcpkgcache= "
        r"--allow-downgrades --allow-change-held-packages install systemd/libssl3\.deb chrony-", call), call


# What apt-get is pointed at for its sources and lists, as it finds them: the
# repositories of the node would let apt upgrade a package the install leaves
# pinned, where dpkg -i reaches for none
APT_GET_REPOSITORY_STUB = """#!/usr/bin/env bash
for arg in "$@"; do
  case $arg in
    Dir::Etc::SourceList=*|Dir::Etc::SourceParts=*|Dir::State::Lists=*)
      path=${arg#*=}
      if [[ -d $path ]]; then
        echo "${arg%%=*} dir of $(find "$path" -mindepth 1 -not -name sources.list | wc -l) entries" >> "$STUB_LOG"
      else
        echo "${arg%%=*} file of $(wc -c < "$path") bytes" >> "$STUB_LOG"
      fi
      ;;
  esac
done
"""


def test_apt_is_asked_without_the_repositories_of_the_node(host):
    (host.bin / "apt-get").write_text(APT_GET_REPOSITORY_STUB)
    (host.bin / "apt-get").chmod(0o755)

    result = host.run("deb-common.sh", """
        deb_test_problems -- systemd/libsystemd0.deb
        echo "rc=$?"
    """)

    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "rc=0"
    assert host.calls() == ["Dir::Etc::SourceList file of 0 bytes",
                            "Dir::Etc::SourceParts dir of 0 entries",
                            "Dir::State::Lists dir of 0 entries"]


def test_the_removals_the_install_asks_for_are_not_a_problem(host):
    (host.bin / "apt-get").write_text(APT_GET_STUB)
    (host.bin / "apt-get").chmod(0o755)
    host.installed("chrony", "4.2-2ubuntu2")
    Path(str(host.status) + ".apt").write_text("Remv chrony [4.2-2ubuntu2]\n")

    result = host.run("deb-common.sh", """
        deb_test_problems ntp chrony -- systemd/libssl3.deb
        echo "rc=$?"
    """)

    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "rc=0"


# What setup-venv.sh lays down, which check-packages.sh tries on the same
# answer: rpm and dpkg-query say what the node holds
RPM_HOLDS_STUB = """#!/usr/bin/env bash
[[ $1 = -q && $2 = --quiet ]] || exit 2
grep -qx -- "$3" "$STUB_STATUS"
"""


@pytest.mark.parametrize("os_dir, holds, dirs", [
    ("rhel8", "", ["python3.12"]),
    ("rhel8", "python3.12\n", []),
    ("rhel9", "python3.12\n", ["python3.12"]),
    ("rhel10", "", []),
])
def test_the_venv_directories_of_a_rhel(host, os_dir, holds, dirs):
    (host.bin / "rpm").write_text(RPM_HOLDS_STUB)
    host.status.write_text(holds)

    result = host.run("package-sets.sh", f"venv_package_dirs {os_dir}")

    assert result.returncode == 0, result.stderr
    assert result.stdout.split() == dirs


@pytest.mark.parametrize("os_dir, venv, dirs", [
    ("ubuntu22.04", None, ["python3.10", "python3", "python3-distutils", "python3.10-venv"]),
    ("ubuntu22.04", "python3.10-venv", []),
    ("ubuntu24.04", None, ["python3.12", "python3.12-venv"]),
    ("ubuntu24.04", "python3.12-venv", []),
    ("ubuntu26.04", None, ["python3.14", "python3.14-venv"]),
    ("ubuntu26.04", "python3.14-venv", []),
])
def test_the_venv_directories_of_an_ubuntu(host, os_dir, venv, dirs):
    if venv:
        host.installed(venv, "3.12.3-1ubuntu0.1")

    result = host.run("package-sets.sh", f"venv_package_dirs {os_dir}")

    assert result.returncode == 0, result.stderr
    assert result.stdout.split() == dirs


# What the install of 26.04 swaps for the chrony of the bundle, which
# check-packages.sh assumes gone the same way: dpkg-query lists every package
# with what it provides
DPKG_QUERY_PROVIDES_STUB = """#!/usr/bin/env bash
cat "$STUB_STATUS"
"""


def test_the_time_daemons_26_04_replaces_are_every_other_provider_of_time_daemon(host):
    (host.bin / "dpkg-query").write_text(DPKG_QUERY_PROVIDES_STUB)
    host.status.write_text(
        "ii \tchrony\ttime-daemon\n"
        "ii \tsystemd-timesyncd\ttime-daemon\n"
        "ii \tntpsec\tntp, time-daemon (= 1.2)\n"
        "rc \topenntpd\ttime-daemon\n"
        "ii \tlibtime-daemon-perl\t\n"
        "ii \tsystemd\tsystemd-sysusers, time-daemonize\n")

    result = host.run("package-sets.sh", "ubuntu_removed_packages ubuntu26.04")

    assert result.returncode == 0, result.stderr
    assert result.stdout.split() == ["systemd-timesyncd", "ntpsec"]


@pytest.mark.parametrize("os_dir", ["ubuntu22.04", "ubuntu24.04"])
def test_what_an_older_ubuntu_removes_is_named(host, os_dir):
    result = host.run("package-sets.sh", f"ubuntu_removed_packages {os_dir}")

    assert result.returncode == 0, result.stderr
    assert result.stdout.split() == ["ntp", "chrony"]


def test_only_26_04_carries_a_chrony_directory_after_systemd(host):
    older = host.run("package-sets.sh", "ubuntu_deb_dirs ubuntu24.04")
    newer = host.run("package-sets.sh", "ubuntu_deb_dirs ubuntu26.04")

    assert older.returncode == 0 and newer.returncode == 0
    assert "chrony" not in older.stdout.split()
    dirs = newer.stdout.split()
    assert dirs.index("chrony") == dirs.index("systemd") + 1
    assert [d for d in dirs if d != "chrony"] == older.stdout.split()


FILES_26_04 = ["b/nfs-common/a.deb", "b/systemd/s.deb", "b/systemd/t.deb", "b/chrony/c.deb", "b/dbus/d.deb"]


@pytest.mark.parametrize("os_dir, removed, order", [
    # A node to swap a time-daemon on lays the chrony down before anything else
    ("ubuntu26.04", ["systemd-timesyncd"], ["b/chrony/c.deb", "b/nfs-common/a.deb", "b/systemd/s.deb",
                                            "b/systemd/t.deb", "b/dbus/d.deb"]),
    # One that holds chrony only lays it down after systemd, as listed
    ("ubuntu26.04", [], FILES_26_04),
    ("ubuntu24.04", ["ntp", "chrony"], FILES_26_04),
])
def test_debs_are_tried_in_the_order_the_install_lays_them_down(host, os_dir, removed, order):
    result = host.run("package-sets.sh", f"ubuntu_deb_install_order {os_dir} {' '.join(removed)} -- {' '.join(FILES_26_04)}")

    assert result.returncode == 0, result.stderr
    assert result.stdout.split() == order


def test_the_chrony_goes_ahead_of_the_debs_of_the_venv_too(host):
    # check-packages.sh tries the debs of the venv ahead of the rest with the
    # removals from the first directory on: apt removes ubuntu-minimal at
    # python3.14 when the chrony comes after it
    files = ["b/python3.14/p.deb", "b/python3.14-venv/v.deb", "b/nfs-common/a.deb", "b/chrony/c.deb"]
    result = host.run("package-sets.sh", f"ubuntu_deb_install_order ubuntu26.04 systemd-timesyncd -- {' '.join(files)}")

    assert result.returncode == 0, result.stderr
    assert result.stdout.split() == ["b/chrony/c.deb"] + files[:3]


def test_check_packages_orders_the_debs_of_the_venv_with_the_rest():
    text = (LIB / "check-packages.sh").read_text(encoding="utf-8")
    body = text[text.index("\nubuntu_check() {"):]
    body = body[:body.index("\n}\n")]

    assert re.search(r'union_by_name "\$\{venv_installs\[@\]\}" -- "\$\{planned\[@\]\}"', body)
    assert re.search(r'together < <\(ubuntu_deb_install_order "\$os_dir" "\$\{removed\[@\]\}" -- "\$\{union\[@\]\}"\)',
                     body)


def test_nothing_is_ordered_when_nothing_goes_in(host):
    result = host.run("package-sets.sh", "ubuntu_deb_install_order ubuntu26.04 systemd-timesyncd --")

    assert result.returncode == 0, result.stderr
    assert result.stdout == ""


def test_libibverbs_is_a_directory_only_where_the_node_does_not_hold_it(host):
    (host.bin / "rpm").write_text(RPM_HOLDS_STUB)

    without = host.run("package-sets.sh", "rhel_package_dirs")
    host.status.write_text("libibverbs\n")
    held = host.run("package-sets.sh", "rhel_package_dirs")

    assert without.returncode == 0 and held.returncode == 0
    assert "libibverbs" in without.stdout.split()
    assert "libibverbs" not in held.stdout.split()
    assert without.stdout.split()[-1] == "devel"


# rpm refuses libselinux going in without the libselinux-devel of the bundle
# beside it, the way it refuses a node that holds libselinux-devel at the
# version of its libselinux
RPM_PIN_STUB = """#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_LOG"
if [[ " $* " = *" --test "* && " $* " = *" nfs-utils/libselinux.rpm "* && " $* " != *" devel/libselinux-devel.rpm "* ]]; then
  echo "error: Failed dependencies:"
  printf '\tlibselinux(x86-64) = 2.9-5.el8 is needed by (installed) libselinux-devel-2.9-5.el8.x86_64\n'
  exit 1
fi
exit 0
"""


def test_a_directory_is_tried_onto_what_the_directories_before_it_left(host):
    (host.bin / "rpm").write_text(RPM_PIN_STUB)

    result = host.run("rpm-common.sh", """
        if problems=$(rpm_test_in_turn chrony -- nfs-utils/libselinux.rpm nfs-utils/nfs-utils.rpm \
                        chrony/chrony.rpm devel/libselinux-devel.rpm); then
          echo "installable"
        fi
        printf '%s\n' "$problems"
    """)

    assert result.returncode == 0, result.stderr
    assert "installable" not in result.stdout
    assert result.stdout.splitlines() == [
        '  directory["nfs-utils"]:',
        "\tlibselinux(x86-64) = 2.9-5.el8 is needed by (installed) libselinux-devel-2.9-5.el8.x86_64"]
    assert host.calls() == [
        "-Uvh --test --force nfs-utils/libselinux.rpm nfs-utils/nfs-utils.rpm",
        "-Uvh --test --force nfs-utils/libselinux.rpm nfs-utils/nfs-utils.rpm chrony/chrony.rpm",
        "-Uvh --test --force nfs-utils/libselinux.rpm nfs-utils/nfs-utils.rpm chrony/chrony.rpm "
        "devel/libselinux-devel.rpm"]


def test_a_node_every_directory_goes_onto_in_turn_is_not_refused(host):
    (host.bin / "rpm").write_text(RPM_TEST_STUB)

    result = host.run("rpm-common.sh", """
        rpm_test_in_turn chrony -- nfs-utils/nfs-utils.rpm devel/libselinux-devel.rpm
        echo "rc=$?"
    """)

    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "rc=0"


def test_what_apt_refuses_for_a_directory_is_not_said_again_for_the_ones_after_it(host):
    (host.bin / "apt-get").write_text(APT_GET_STUB)
    (host.bin / "apt-get").chmod(0o755)
    Path(str(host.status) + ".apt").write_text("Remv libssl-dev [3.0.2-0ubuntu1.18]\n")

    result = host.run("deb-common.sh", """
        if problems=$(deb_test_in_turn ntp chrony -- systemd/libssl3.deb systemd/systemd.deb dbus/dbus.deb); then
          echo "installable"
        fi
        printf '%s\n' "$problems"
    """)

    assert result.returncode == 0, result.stderr
    assert result.stdout.splitlines() == ['  directory["systemd"]:', "Remv libssl-dev [3.0.2-0ubuntu1.18]"]
    assert len(host.calls()) == 2
def test_what_another_deb_pre_depends_on_goes_in_first_and_alone(host):
    """The systemd 259 of ubuntu 26.04 pre-depends on libsystemd-shared at exactly its version.

    dpkg unpacks a deb only once what it pre-depends on is configured, and configures
    nothing of a run before all of it is unpacked, so on a node with an older
    libsystemd-shared it goes in a run of its own. systemd-sysv pre-depends on systemd
    with no version, which the node already meets, so that changes nothing; and systemd
    depends on libsystemd0 at exactly its version, which is why it goes with the rest.
    """
    for package in ("libsystemd-shared", "libsystemd0", "systemd-sysv", "systemd"):
        host.installed(package, "259.5-0ubuntu1", source="systemd")
    host.installed("libc6", "2.43-2ubuntu1", source="glibc")
    host.deb("systemd/libsystemd-shared.deb", "libsystemd-shared", "259.9-0ubuntu0.1", source="systemd")
    host.deb("systemd/libsystemd0.deb", "libsystemd0", "259.9-0ubuntu0.1", source="systemd")
    host.deb("systemd/systemd-sysv.deb", "systemd-sysv", "259.9-0ubuntu0.1", source="systemd",
             pre_depends="systemd")
    host.deb("systemd/systemd.deb", "systemd", "259.9-0ubuntu0.1",
             pre_depends="libc6 (>= 2.38), libsystemd-shared (= 259.9-0ubuntu0.1)")

    result = host.run("deb-common.sh", """
        deb_install_files systemd --force-confnew -- systemd/libsystemd-shared.deb systemd/libsystemd0.deb \\
          systemd/systemd-sysv.deb systemd/systemd.deb
        echo "installed=$deb_installed_count"
    """)

    assert result.returncode == 0, result.stderr
    assert host.calls() == [
        "-i --force-confnew systemd/libsystemd-shared.deb",
        "-i --force-confnew systemd/libsystemd0.deb systemd/systemd-sysv.deb systemd/systemd.deb",
    ]
    assert "installed=4" in result.stdout


def test_a_pre_dependency_the_node_already_meets_keeps_one_run(host):
    """systemd-sysv pre-depends on systemd with no version on 22.04 and 24.04 as well.

    The node holds systemd, so dpkg takes the directory in one run as it always has.
    Splitting on it would hand systemd over on its own, ahead of the libsystemd0 and
    libsystemd-shared it depends on at exactly its version, and leave it unconfigured.
    """
    for package in ("libsystemd-shared", "libsystemd0", "systemd-sysv", "systemd"):
        host.installed(package, "255.4-1ubuntu8.10", source="systemd")
    host.deb("systemd/libsystemd-shared.deb", "libsystemd-shared", "255.4-1ubuntu8.19", source="systemd")
    host.deb("systemd/libsystemd0.deb", "libsystemd0", "255.4-1ubuntu8.19", source="systemd")
    host.deb("systemd/systemd-sysv.deb", "systemd-sysv", "255.4-1ubuntu8.19", source="systemd",
             pre_depends="systemd")
    host.deb("systemd/systemd.deb", "systemd", "255.4-1ubuntu8.19",
             pre_depends="libblkid1 (>= 2.30.2), libc6 (>= 2.39)")

    result = host.run("deb-common.sh", """
        deb_install_files systemd --force-confnew -- systemd/libsystemd-shared.deb systemd/libsystemd0.deb \\
          systemd/systemd-sysv.deb systemd/systemd.deb
        echo "installed=$deb_installed_count"
    """)

    assert result.returncode == 0, result.stderr
    assert host.calls() == [
        "-i --force-confnew systemd/libsystemd-shared.deb systemd/libsystemd0.deb "
        "systemd/systemd-sysv.deb systemd/systemd.deb",
    ]
    assert "installed=4" in result.stdout


def test_a_run_cut_off_after_unpacking_systemd_still_takes_one_run(host):
    """A run stopped halfway leaves systemd unpacked at the new version and not configured.

    dpkg takes the pre-dependency of systemd-sysv on systemd from what it unpacked and
    the version last configured, the one the node ran before, as it does within one run. Asking for an
    installed systemd instead would hand systemd over on its own on every run after,
    and fail each time on the libsystemd0 it depends on at exactly its version.
    """
    host.installed("libsystemd-shared", "255.4-1ubuntu8.10", source="systemd")
    host.installed("libsystemd0", "255.4-1ubuntu8.19", source="systemd",
                   state="iU ", config_version="255.4-1ubuntu8.10")
    host.installed("systemd-sysv", "255.4-1ubuntu8.10", source="systemd")
    host.installed("systemd", "255.4-1ubuntu8.19", source="systemd",
                   state="iU ", config_version="255.4-1ubuntu8.10")
    host.deb("systemd/libsystemd-shared.deb", "libsystemd-shared", "255.4-1ubuntu8.19", source="systemd")
    host.deb("systemd/libsystemd0.deb", "libsystemd0", "255.4-1ubuntu8.19", source="systemd")
    host.deb("systemd/systemd-sysv.deb", "systemd-sysv", "255.4-1ubuntu8.19", source="systemd",
             pre_depends="systemd")
    host.deb("systemd/systemd.deb", "systemd", "255.4-1ubuntu8.19",
             pre_depends="libblkid1 (>= 2.30.2), libc6 (>= 2.39)")

    result = host.run("deb-common.sh", """
        deb_install_files systemd --force-confnew -- systemd/libsystemd-shared.deb systemd/libsystemd0.deb \\
          systemd/systemd-sysv.deb systemd/systemd.deb
        echo "installed=$deb_installed_count"
    """)

    assert result.returncode == 0, result.stderr
    assert host.calls() == [
        "-i --force-confnew systemd/libsystemd-shared.deb systemd/libsystemd0.deb "
        "systemd/systemd-sysv.deb systemd/systemd.deb",
    ]
    assert "installed=4" in result.stdout


def test_an_unpacked_deb_meets_a_pre_dependency_only_at_the_version_it_unpacked_too(host):
    """dpkg takes a pre-dependency on a package left unpacked from both of its versions.

    A run cut off after unpacking libsystemd-shared from another bundle leaves it at a
    version systemd does not allow, though the one last configured would do. dpkg
    refuses systemd on that, so libsystemd-shared goes in first, at the version wanted.
    """
    host.installed("libsystemd-shared", "259.10-0ubuntu0.1", source="systemd",
                   state="iU ", config_version="259.9-0ubuntu0.1")
    host.installed("systemd", "259.5-0ubuntu1", source="systemd")
    host.installed("libc6", "2.43-2ubuntu1", source="glibc")
    host.deb("systemd/libsystemd-shared.deb", "libsystemd-shared", "259.9-0ubuntu0.1", source="systemd")
    host.deb("systemd/systemd.deb", "systemd", "259.9-0ubuntu0.1",
             pre_depends="libc6 (>= 2.38), libsystemd-shared (= 259.9-0ubuntu0.1)")

    result = host.run("deb-common.sh", """
        deb_dpkg_install_ordered --force-confnew -- systemd/libsystemd-shared.deb systemd/systemd.deb
    """)

    assert result.returncode == 0, result.stderr
    assert host.calls() == [
        "-i --force-confnew systemd/libsystemd-shared.deb",
        "-i --force-confnew systemd/systemd.deb",
    ]


def test_a_deb_that_goes_first_but_depends_on_the_rest_refuses_the_node(host):
    """The first run is configured before the rest is unpacked.

    A libsystemd-shared that depends on a libssl3t64 of the same directory newer than the
    node's would stay unconfigured in that run, and every run after would stop at it
    again. That is refused before dpkg is handed anything.
    """
    host.installed("libsystemd-shared", "259.5-0ubuntu1", source="systemd")
    host.installed("systemd", "259.5-0ubuntu1", source="systemd")
    host.installed("libssl3t64", "3.5.0-1ubuntu1", source="openssl")
    host.deb("systemd/libsystemd-shared.deb", "libsystemd-shared", "259.9-0ubuntu0.1", source="systemd",
             depends="libc6 (>= 2.39), libssl3t64 (>= 3.6.0)")
    host.deb("systemd/libssl3t64.deb", "libssl3t64", "3.6.1-1ubuntu1", source="openssl")
    host.deb("systemd/systemd.deb", "systemd", "259.9-0ubuntu0.1",
             pre_depends="libsystemd-shared (= 259.9-0ubuntu0.1)")

    result = host.run("deb-common.sh", """
        deb_dpkg_install_ordered --force-confnew -- systemd/libsystemd-shared.deb systemd/libssl3t64.deb \
          systemd/systemd.deb
    """)

    assert result.returncode != 0
    assert "libssl3t64" in result.stderr
    assert host.calls() == []


def test_a_deb_that_goes_first_and_depends_on_what_the_node_holds_goes_in_first(host):
    """What the first run depends on and the node already meets does not hold it back."""
    host.installed("libsystemd-shared", "259.5-0ubuntu1", source="systemd")
    host.installed("systemd", "259.5-0ubuntu1", source="systemd")
    host.installed("libssl3t64", "3.6.1-1ubuntu1", source="openssl")
    host.deb("systemd/libsystemd-shared.deb", "libsystemd-shared", "259.9-0ubuntu0.1", source="systemd",
             depends="libc6 (>= 2.39), libssl3t64 (>= 3.4.0)")
    host.deb("systemd/libssl3t64.deb", "libssl3t64", "3.6.1-1ubuntu1", source="openssl")
    host.deb("systemd/systemd.deb", "systemd", "259.9-0ubuntu0.1",
             pre_depends="libsystemd-shared (= 259.9-0ubuntu0.1)")

    result = host.run("deb-common.sh", """
        deb_dpkg_install_ordered --force-confnew -- systemd/libsystemd-shared.deb systemd/libssl3t64.deb \
          systemd/systemd.deb
    """)

    assert result.returncode == 0, result.stderr
    assert host.calls() == [
        "-i --force-confnew systemd/libsystemd-shared.deb",
        "-i --force-confnew systemd/libssl3t64.deb systemd/systemd.deb",
    ]


def test_a_2604_node_plans_its_chrony_directory_and_the_siblings_of_systemd(host):
    result = host.run("package-sets.sh", """
        ubuntu_planned_deb_dirs ubuntu26.04
        echo "--"
        printf '%s\n' "${UBUNTU2604_DEB_DIRS[@]}"
    """)

    assert result.returncode == 0, result.stderr
    planned, _, installed = result.stdout.partition("--\n")
    planned, installed = planned.split(), installed.split()
    assert "chrony" in planned
    assert planned[planned.index("systemd") + 1] == "systemd-siblings"
    assert [name for name in planned if name != "systemd-siblings"] == installed
