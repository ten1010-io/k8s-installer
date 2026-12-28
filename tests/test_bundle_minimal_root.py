"""tools/build-bundle-packages.sh resolves an ubuntu against a minimal install
too, the package database of the minimal cloud image.

The bundle was resolved against the server image alone, which holds iptables, so
it carried none of the libraries iptables wants, and a node without them stopped
half way through its install. Run as the tool runs it: the tool sourced without
its last line, which is the call of main, with functions standing in for the
curl that fetches the image and the tar that opens it.
"""
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
TOOL = REPO / "tools" / "build-bundle-packages.sh"

BASH = os.environ.get("KI_TEST_BASH") or (shutil.which("bash") if sys.platform != "win32" else None)

pytestmark = pytest.mark.skipif(BASH is None, reason="needs a bash, named through KI_TEST_BASH on windows")

# Functions rather than scripts on PATH: the bash of git puts its own curl before
# whatever PATH it is started with. grep answers for the codename of this machine
STUBS = """
curl() { printf '%s\\n' "$2" >> "$STUB_LOG"; [[ $STUB_FAIL != curl ]] || return 22; touch "$4"; }
tar() {
  [[ $STUB_FAIL != tar ]] || return 2
  mkdir -p "$4/var/lib/dpkg" "$4/usr/lib"
  printf 'ID=ubuntu\\n' > "$4/usr/lib/os-release"
  printf 'Package: bash\\nStatus: install ok installed\\nArchitecture: amd64\\n\\n' > "$4/var/lib/dpkg/status"
  printf 'Package: adduser\\nStatus: install ok installed\\nArchitecture: all\\n' >> "$4/var/lib/dpkg/status"
}
grep() { if [[ ${@: -1} = /etc/os-release ]]; then echo codename; else command grep "$@"; fi; }
"""


class Tool:
    def __init__(self, tmp_path):
        self.out = tmp_path / "out"
        self.minimal = tmp_path / "out.minimal"
        self.log = tmp_path / "curl.log"
        tools = tmp_path / "tools"
        tools.mkdir()
        lines = TOOL.read_text(encoding="utf-8").splitlines()
        assert lines[-1] == "main"
        self.tool = tools / TOOL.name
        self.tool.write_text("\n".join(lines[:-1]) + "\n", encoding="utf-8", newline="\n")
        shutil.copy(TOOL.parent / "arch-common.sh", tools)

    def setup(self, os_name="ubuntu24.04", arch="amd64", fail=""):
        env = dict(os.environ, STUB_LOG=self.log.as_posix(), STUB_FAIL=fail)
        script = (f'source "{self.tool.as_posix()}" --os {os_name} --out-path "{self.out.as_posix()}"\n'
                  f"{STUBS}\ndeb_arch={arch}\nsetup_minimal_root\n")
        return subprocess.run([BASH, "-c", script], env=env, capture_output=True, text=True, check=False)

    def architectures(self):
        status = (self.minimal / "var" / "lib" / "dpkg" / "status").read_text()
        return [line.split(": ")[1] for line in status.splitlines() if line.startswith("Architecture: ")]


@pytest.fixture
def tool(tmp_path):
    return Tool(tmp_path)


@pytest.mark.parametrize("os_name, arch, image", [
    ("ubuntu24.04", "amd64", "ubuntu-24.04-minimal-cloudimg-amd64"),
    ("ubuntu24.04", "arm64", "ubuntu-24.04-minimal-cloudimg-arm64"),
    # There is no minimal image of 22.04 for arm64
    ("ubuntu22.04", "arm64", "ubuntu-22.04-minimal-cloudimg-amd64"),
])
def test_the_root_is_the_database_of_the_minimal_image(tool, os_name, arch, image):
    result = tool.setup(os_name, arch)

    assert result.returncode == 0, result.stderr
    assert tool.log.read_text().splitlines() == [
        f"https://cloud-images.ubuntu.com/minimal/releases/codename/release/{image}-root.tar.xz"]
    assert (tool.minimal / "etc" / "os-release").read_text() == "ID=ubuntu\n"
    assert sorted(path.name for path in tool.minimal.iterdir()) == ["etc", "var"]
    if os_name == "ubuntu22.04":
        assert tool.architectures() == [arch, "all"]


@pytest.mark.parametrize("fail, said", [("curl", "Fail to download the minimal image"), ("tar", "Fail to take var/lib/dpkg/status")])
def test_an_image_that_can_not_be_read_ends_the_run(tool, fail, said):
    result = tool.setup(fail=fail)

    assert result.returncode != 0
    assert said in result.stderr


# A deb is a file named as one. apt-get plans what STUB_PLAN holds for the root
# it is asked about, and downloads into the directory it is run from
UNION_STUBS = """
dpkg-deb() { local name; name=$(basename "$2"); echo "${name%%_*}"; }
apt-get() {
  if [[ $1 = -s ]]; then cat "$STUB_PLAN"; return 0; fi
  local spec=${@: -1}
  printf '%s\\n' "$spec" >> "$STUB_LOG"
  touch "${spec%%=*}_${spec#*=}_amd64.deb"
}
"""


def test_what_a_baseline_asks_for_beside_the_directories_is_carried(tool, tmp_path):
    for deb in ("iptables/iptables_2_amd64.deb", "multipath-tools/initramfs-tools-core_2_all.deb",
                "nftables/libnftnl11_1_amd64.deb", "python3.12/libexpat1_1_amd64.deb"):
        path = tool.out / deb
        path.parent.mkdir(parents=True, exist_ok=True)
        path.touch()
    plan = tmp_path / "plan"
    plan.write_text("Inst iptables (2 local-deb [amd64])\n"
                    "Inst libnftnl11 (1 Ubuntu:22.04/jammy [amd64])\n"
                    "Inst initramfs-tools-bin [1] (2 Ubuntu:22.04/jammy-updates [amd64]) []\n"
                    "Conf iptables (2 local-deb [amd64])\n", newline="\n")
    script = (f'source "{tool.tool.as_posix()}" --os ubuntu22.04 --out-path "{tool.out.as_posix()}/"\n'
              f"{UNION_STUBS}\nfamily=deb\nroots=(/)\n"
              "dir_pos=([iptables]=0 [nftables]=1 [multipath-tools]=2)\n"
              "dir_group=([iptables]=1 [nftables]=1 [multipath-tools]=1)\n"
              "verify_union_deb\n")
    env = dict(os.environ, STUB_LOG=tool.log.as_posix(), STUB_PLAN=plan.as_posix())

    result = subprocess.run([BASH, "-c", script], env=env, capture_output=True, text=True, check=False)

    assert result.returncode == 0, result.stderr
    # Moved up from the later directory that carried it, and downloaded once
    assert sorted(path.relative_to(tool.out).as_posix() for path in tool.out.glob("*/*.deb")) == [
        "iptables/initramfs-tools-bin_2_amd64.deb", "iptables/iptables_2_amd64.deb",
        "iptables/libnftnl11_1_amd64.deb", "multipath-tools/initramfs-tools-core_2_all.deb",
        "python3.12/libexpat1_1_amd64.deb"]
    assert tool.log.read_text().splitlines() == ["initramfs-tools-bin=2"]
