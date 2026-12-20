"""tools/build-bundle-packages.sh fills the systemd-siblings directory of an
ubuntu, and the node scripts read it under the same name.

The siblings are every other deb the repository builds from the source of
systemd at the version the systemd directory holds, read from what apt-cache
dumpavail prints. Run as the tool runs it: the tool sourced without its last
line, which is the call of main, with apt-cache, apt-get and dpkg-deb standing
in as scripts on PATH. A deb here is a file holding its control fields.
"""
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
TOOL = REPO / "tools" / "build-bundle-packages.sh"
PACKAGE_SETS = REPO / "scripts" / "all-node" / "linux-package" / "package-sets.sh"

BASH = os.environ.get("KI_TEST_BASH") or (shutil.which("bash") if sys.platform != "win32" else None)

needs_bash = pytest.mark.skipif(BASH is None, reason="needs a bash, named through KI_TEST_BASH on windows")

DPKG_DEB_STUB = """#!/usr/bin/env bash
[[ $1 = -f ]] || exit 2
sed -n "s/^$3: //p" "$2"
"""

APT_CACHE_STUB = """#!/usr/bin/env bash
[[ $1 = dumpavail ]] || exit 2
cat "$STUB_AVAIL"
"""

# apt-get download leaves the deb in the directory it is run from
APT_GET_STUB = """#!/usr/bin/env bash
spec=${@: -1}
printf '%s\\n' "$spec" >> "$STUB_LOG"
touch "${spec%%=*}_${spec#*=}_amd64.deb"
"""

VERSION = "255.4-1ubuntu8.19"


def available(package, version=VERSION, source="systemd", arch="amd64"):
    lines = [f"Package: {package}", f"Architecture: {arch}", f"Version: {version}"]
    if source and source != package:
        lines.append(f"Source: {source}")
    lines.append("Description: a package\n of more than one line")
    return "\n".join(lines) + "\n"


class Builder:
    def __init__(self, tmp_path):
        self.out = tmp_path / "out"
        self.bin = tmp_path / "bin"
        self.bin.mkdir()
        self.log = tmp_path / "downloads.log"
        self.avail = tmp_path / "avail"
        self.avail.write_text("")
        tools = tmp_path / "tools"
        tools.mkdir()
        lines = TOOL.read_text().splitlines()
        assert lines[-1] == "main"
        self.tool = tools / TOOL.name
        self.tool.write_text("\n".join(lines[:-1]) + "\n")
        shutil.copy(TOOL.parent / "arch-common.sh", tools)
        for name, body in (("dpkg-deb", DPKG_DEB_STUB), ("apt-cache", APT_CACHE_STUB), ("apt-get", APT_GET_STUB)):
            stub = self.bin / name
            stub.write_text(body)
            stub.chmod(0o755)

    def carry(self, directory, package, version=VERSION, source="systemd"):
        target = self.out / directory
        target.mkdir(parents=True, exist_ok=True)
        (target / f"{package}_{version}_amd64.deb").write_text(
            f"Package: {package}\nVersion: {version}\nSource: {source}\n")

    def offer(self, *paragraphs):
        self.avail.write_text("\n".join(paragraphs))

    def fetch(self):
        env = dict(os.environ)
        env["PATH"] = str(self.bin) + os.pathsep + env["PATH"]
        env.update({"STUB_AVAIL": self.avail.as_posix(), "STUB_LOG": self.log.as_posix()})
        script = (f'source "{self.tool.as_posix()}" --os ubuntu24.04 --out-path "{self.out.as_posix()}"\n'
                  "deb_arch=amd64\n"
                  "fetch_systemd_siblings\n")
        return subprocess.run([BASH, "-c", script], env=env, capture_output=True, text=True, check=False)

    def downloads(self):
        return self.log.read_text().splitlines() if self.log.exists() else []

    def siblings(self):
        directory = self.out / "systemd-siblings"
        return sorted(file.name for file in directory.glob("*.deb")) if directory.is_dir() else []


@pytest.fixture
def builder(tmp_path):
    return Builder(tmp_path)


@needs_bash
def test_the_siblings_are_the_debs_of_the_source_that_no_directory_carries(builder):
    builder.carry("systemd", "systemd")
    builder.carry("systemd", "libudev1")
    builder.carry("dbus", "libpam-systemd")
    builder.offer(
        available("systemd"),
        available("libudev1"),
        available("libpam-systemd"),
        available("libudev-dev"),
        available("systemd-coredump"),
        # Built from another source, at another version, or for another
        # architecture: none of them a sibling of what the bundle carries
        available("dbus", source="dbus"),
        available("systemd-boot", version="255.4-1ubuntu8.18"),
        available("systemd-boot-efi", arch="arm64"),
    )

    result = builder.fetch()

    assert result.returncode == 0, result.stderr
    assert builder.downloads() == [f"libudev-dev={VERSION}", f"systemd-coredump={VERSION}"]
    assert builder.siblings() == [f"libudev-dev_{VERSION}_amd64.deb", f"systemd-coredump_{VERSION}_amd64.deb"]


@needs_bash
def test_a_source_with_no_sibling_at_the_version_of_the_systemd_directory_stops_the_build(builder):
    # The repositories moved on to another build than the directory holds, so
    # nothing they offer is at its version
    builder.carry("systemd", "systemd")
    builder.carry("systemd", "libudev1")
    builder.offer(
        available("systemd", version="255.4-1ubuntu8.20"),
        available("libudev1", version="255.4-1ubuntu8.20"),
        available("libudev-dev", version="255.4-1ubuntu8.20"),
    )

    result = builder.fetch()

    assert result.returncode != 0
    assert "No sibling of systemd found" in result.stderr
    assert f'version["{VERSION}"]' in result.stderr
    assert builder.downloads() == []


@needs_bash
def test_a_bundle_whose_systemd_directory_holds_no_systemd_has_no_siblings(builder):
    builder.carry("nfs-common", "nfs-common", version="1:2.6.4-3ubuntu5", source="nfs-utils")
    builder.offer(available("libudev-dev"))

    result = builder.fetch()

    assert result.returncode == 0, result.stderr
    assert builder.downloads() == []
    assert builder.siblings() == []


def test_the_tool_and_the_node_scripts_name_the_siblings_directory_alike():
    def named(path, variable):
        [value] = re.findall(rf'^{variable}="([^"]+)"$', path.read_text(), flags=re.MULTILINE)
        return value

    assert named(TOOL, "SYSTEMD_SIBLINGS_DIR") == named(PACKAGE_SETS, "UBUNTU_SYSTEMD_SIBLINGS_DIR")
