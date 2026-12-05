"""plan-rpm-install.py decides which rpms of the bundle a rhel node is handed.

Getting it wrong either way is what this exists to stop. Handing rpm a
dependency older than the node holds breaks the packages of the node pinned to
it, which is how openssl-devel and device-mapper-event stopped an install on rhel
9.7. Keeping the node's copy of something the release declares leaves a node
running a containerd or a kubelet nobody chose. So what is asserted is the
decision, read through --facts, without rpm: the version comparison is rpm's own
and is not what this module decides.
"""
import subprocess
import sys
from pathlib import Path

import yaml

REPO = Path(__file__).resolve().parents[1]
PLANNER = REPO / "scripts" / "all-node" / "linux-package" / "plan-rpm-install.py"


def plan(tmp_path, packages, paths=(), node_provides=()):
    """The action per path. paths, when given, are the rpms as the install
    names them, each picking the entry of its own file name. node_provides are
    the names the node provides"""
    facts = tmp_path / "facts.yml"
    facts.write_text(yaml.safe_dump(packages))
    provides_args = [arg for name in node_provides for arg in ("--node-provides", name)]
    result = subprocess.run(
        [sys.executable, str(PLANNER), "--facts", str(facts), *provides_args, *paths],
        capture_output=True, text=True, check=False)
    assert result.returncode == 0, result.stdout + result.stderr
    lines = [line.split("\t") for line in result.stdout.splitlines()]
    return {path: action for action, path, _ in lines}


def pkg(name, srpm, installed=None, principal=False, evr="0:1.0-1.el9", node_family=(), node_pins=None, file=None):
    """node_family: what the node holds from the same source. node_pins: which
    of those require which names at exactly one version."""
    return {
        "file": file or f"{name}.rpm",
        "name": name,
        "evr": evr,
        "srpm": srpm,
        "principal": principal,
        "installed": installed,
        "installed_evr": None if installed is None else "0:9.9-9.el9",
        "node_family": list(node_family),
        "node_pins": dict(node_pins or {}),
    }


def test_an_upgrade_that_strands_a_package_of_the_node_is_not_made(tmp_path):
    # The bundle carries a newer nftables, and the node also holds
    # python3-nftables, which requires nftables at exactly its own version and
    # which the bundle does not carry
    actions = plan(tmp_path, [
        pkg("nftables", "nftables-1.0.9-6.el9.src.rpm", installed="older",
            node_family=["nftables", "python3-nftables"],
            node_pins={"python3-nftables": ["nftables"]}),
    ])

    assert actions == {"nftables.rpm": "skip"}


def test_a_package_of_the_node_that_does_not_pin_the_upgrade_does_not_hold_it_back(tmp_path):
    # systemd-rpm-macros is built from systemd and requires nothing of it at a
    # version, so a newer systemd leaves it as it is. Kept for it, the source
    # would stay on the old build for nothing. openssh-askpass does pin
    # openssh-clients, so that source is kept
    actions = plan(tmp_path, [
        pkg("systemd", "systemd-252-46.el9.src.rpm", installed="older",
            node_family=["systemd", "systemd-libs", "systemd-rpm-macros"],
            node_pins={"systemd-rpm-macros": []}),
        pkg("systemd-libs", "systemd-252-46.el9.src.rpm", installed="older",
            node_family=["systemd", "systemd-libs", "systemd-rpm-macros"]),
        pkg("openssh-clients", "openssh-8.7p1-38.el9.src.rpm", installed="older",
            node_family=["openssh", "openssh-clients", "openssh-server", "openssh-askpass"],
            node_pins={"openssh-askpass": ["openssh-clients"]}),
    ])

    assert actions == {"systemd.rpm": "install", "systemd-libs.rpm": "install",
                       "openssh-clients.rpm": "skip"}


def test_a_pin_on_something_the_bundle_does_not_carry_is_not_a_strand(tmp_path):
    # The pin has to be on a name the bundle would move. One on a sibling the
    # bundle leaves alone stays satisfied
    actions = plan(tmp_path, [
        pkg("device-mapper", "lvm2-2.03.28-6.el9.src.rpm", installed="older",
            node_family=["device-mapper", "device-mapper-event", "device-mapper-event-libs"],
            node_pins={"device-mapper-event": ["device-mapper-event-libs"]}),
    ])

    assert actions == {"device-mapper.rpm": "install"}


def test_an_upgrade_is_made_when_the_bundle_carries_the_whole_source(tmp_path):
    actions = plan(tmp_path, [
        pkg("device-mapper", "lvm2-2.03.28-6.el9.src.rpm", installed="older",
            node_family=["device-mapper", "device-mapper-libs"]),
        pkg("device-mapper-libs", "lvm2-2.03.28-6.el9.src.rpm", installed="older",
            node_family=["device-mapper", "device-mapper-libs"]),
    ])

    assert actions == {"device-mapper.rpm": "install", "device-mapper-libs.rpm": "install"}


def test_the_source_is_matched_by_name_whatever_version_it_was_built_at(tmp_path):
    # device-mapper of the bundle and device-mapper-event of the node come from
    # lvm2 at different versions; they are one source all the same
    actions = plan(tmp_path, [
        pkg("device-mapper", "lvm2-2.03.28-6.el9.src.rpm", installed="older",
            node_family=["device-mapper", "device-mapper-event"],
            node_pins={"device-mapper-event": ["device-mapper"]}),
        pkg("device-mapper-libs", "lvm2-2.03.28-6.el9.src.rpm",
            node_family=["device-mapper", "device-mapper-event"],
            node_pins={"device-mapper-event": ["device-mapper"]}),
    ])

    assert actions == {"device-mapper.rpm": "skip", "device-mapper-libs.rpm": "skip"}


def test_a_dependency_the_node_holds_newer_is_kept(tmp_path):
    actions = plan(tmp_path, [pkg("device-mapper", "lvm2.src.rpm", installed="newer")])

    assert actions == {"device-mapper.rpm": "skip"}


def test_the_rest_of_its_source_rpm_is_kept_with_it(tmp_path):
    # openssl-libs is newer on the node. openssl requires openssl-libs at its
    # own version, so handing rpm the bundled openssl alone is the same refusal
    actions = plan(tmp_path, [
        pkg("openssl-libs", "openssl.src.rpm", installed="newer"),
        pkg("openssl", "openssl.src.rpm", installed="older"),
        pkg("openssl-devel-not-on-node", "openssl.src.rpm"),
    ])

    assert actions == {
        "openssl-libs.rpm": "skip",
        "openssl.rpm": "skip",
        "openssl-devel-not-on-node.rpm": "skip",
    }


def test_a_dependency_the_node_holds_older_or_not_at_all_goes_in(tmp_path):
    actions = plan(tmp_path, [
        pkg("expat", "expat.src.rpm", installed="older"),
        pkg("fuse3", "fuse3.src.rpm"),
    ])

    assert actions == {"expat.rpm": "install", "fuse3.rpm": "install"}


def test_what_is_installed_at_the_bundled_version_is_left_alone(tmp_path):
    # Reinstalling containerd.io over itself trips its own conflict on
    # containerd, which is why the same version is never handed over
    actions = plan(tmp_path, [pkg("containerd.io", "containerd.io.src.rpm", installed="same", principal=True)])

    assert actions == {"containerd.io.rpm": "skip"}


def test_what_the_release_declares_goes_in_over_a_newer_one(tmp_path):
    actions = plan(tmp_path, [pkg("kubelet", "kubelet.src.rpm", installed="newer", principal=True)])

    assert actions == {"kubelet.rpm": "install"}


def test_a_declared_package_is_not_kept_back_by_its_source_rpm(tmp_path):
    actions = plan(tmp_path, [
        pkg("docker-ce-rootless-extras", "docker-ce.src.rpm", installed="newer"),
        pkg("docker-ce", "docker-ce.src.rpm", installed="older", principal=True),
    ])

    assert actions == {"docker-ce-rootless-extras.rpm": "skip", "docker-ce.rpm": "install"}


def test_one_package_in_two_directories_is_planned_once(tmp_path):
    # The second copy is a skip that names the first, so that an install
    # handed either path knows what to do with it
    actions = plan(tmp_path, [
        pkg("libseccomp", "libseccomp.src.rpm", file="containerd/libseccomp.rpm"),
        pkg("libseccomp", "libseccomp.src.rpm", file="docker/libseccomp.rpm"),
    ])

    assert actions == {"containerd/libseccomp.rpm": "install", "docker/libseccomp.rpm": "skip"}


def test_a_source_is_kept_across_the_directories_it_is_planned_over(tmp_path):
    # libselinux sits in the first directory of the rhel 8 bundle and its devel
    # package in the last, pinned to it exactly. Planned together, the node
    # that holds the library newer keeps the headers out as well; planned
    # alone, the headers would go in and rpm would refuse them. The paths are
    # the install's own, and the facts are picked by their file names
    actions = plan(tmp_path, [
        pkg("libselinux", "libselinux-3.6-1.el8.src.rpm", installed="newer"),
        pkg("libselinux-devel", "libselinux-3.6-1.el8.src.rpm"),
    ], paths=["nfs-utils/libselinux.rpm", "devel/libselinux-devel.rpm"])

    assert actions == {"nfs-utils/libselinux.rpm": "skip", "devel/libselinux-devel.rpm": "skip"}


def devel_chain(gmp_on_node, principal=False):
    """The rhel 8 devel directory over a node whose gmp is the z-stream build of
    its image, newer than the bundle's"""
    nettle_devel = pkg("nettle-devel", "nettle.src.rpm", principal=principal)
    nettle_devel["requires"] = ["gmp-devel(x86-64)", "nettle(x86-64)"]
    gnutls_devel = pkg("gnutls-devel", "gnutls.src.rpm")
    gnutls_devel["requires"] = ["nettle-devel(x86-64)"]
    gmp_devel = pkg("gmp-devel", "gmp.src.rpm")
    gmp_devel["provides"] = ["gmp-devel", "gmp-devel(x86-64)"]
    nettle_devel["provides"] = ["nettle-devel", "nettle-devel(x86-64)"]
    pcre2_devel = pkg("pcre2-devel", "pcre2.src.rpm")
    pcre2_devel["requires"] = ["pcre2(x86-64)"]
    return [pkg("gmp", "gmp.src.rpm", installed="newer" if gmp_on_node else "older"),
            gmp_devel, nettle_devel, gnutls_devel, pcre2_devel]


def test_what_needs_a_package_a_kept_source_leaves_out_is_left_out_with_it(tmp_path):
    # rpm refused nettle-devel on the 8.6, 8.8 and 8.9 images for the gmp-devel
    # the kept gmp source left out, and gnutls-devel needs nettle-devel in turn
    actions = plan(tmp_path, devel_chain(gmp_on_node=True))

    assert actions == {
        "gmp.rpm": "skip",
        "gmp-devel.rpm": "skip",
        "nettle-devel.rpm": "skip",
        "gnutls-devel.rpm": "skip",
        "pcre2-devel.rpm": "install",
    }


def test_nothing_is_left_out_for_a_package_the_node_provides_itself(tmp_path):
    actions = plan(tmp_path, devel_chain(gmp_on_node=True), node_provides=["gmp-devel(x86-64)"])

    assert actions["nettle-devel.rpm"] == "install"
    assert actions["gnutls-devel.rpm"] == "install"


def test_nothing_is_left_out_where_the_source_goes_in(tmp_path):
    actions = plan(tmp_path, devel_chain(gmp_on_node=False))

    assert set(actions.values()) == {"install"}


def test_a_declared_package_is_not_left_out_for_what_it_needs(tmp_path):
    # rpm --test says what it is missing instead
    actions = plan(tmp_path, devel_chain(gmp_on_node=True, principal=True))

    assert actions["nettle-devel.rpm"] == "install"
    assert actions["gnutls-devel.rpm"] == "install"
