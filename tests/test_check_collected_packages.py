"""tools/site/check-collected-packages.sh runs check-packages.sh over the files
collect-node-packages.sh wrote, a container per file, and prints the answers
together.

What decides is check-packages.sh and it is not what is tested here. What is,
is everything around it: which file is checked and which is said not to be and
why, what the container is started with - the database where that os keeps it,
the principals of release.yml, the minor - and that a file from outside can not
write past the directory it is unpacked into.

The container runtime is a script named through --runtime that logs what it is
handed and answers as the check would, and yq is one that reads the three
expressions the script asks of it, so these run where there is neither.
"""
import io
import os
import platform
import shutil
import stat
import subprocess
import sys
import tarfile
import textwrap
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
SCRIPT = REPO / "tools" / "site" / "check-collected-packages.sh"

pytestmark = pytest.mark.skipif(
    sys.platform == "win32" or shutil.which("bash") is None, reason="needs a bash")

# Run by the python the tests run on, which is the one that has yaml
YQ_STUB = f"#!{sys.executable}\n" + """\
import sys
import yaml
expression, path = sys.argv[1], sys.argv[2]
with open(path) as f:
    data = yaml.safe_load(f) or {}
if expression.endswith('| keys | .[]'):
    key = expression.split()[0].lstrip('.')
    print("\\n".join(str(k) for k in (data.get(key) or {})))
else:
    value = data.get(expression.split()[0].lstrip('.'))
    print("" if value is None else value)
"""

# Answers "version", the count of the packages a container reads, the probe of
# an image, and the check itself: by the label directory mounted, so that each
# node of a test gets the answer it was given
RUNTIME_STUB = """#!/usr/bin/env bash
printf '%s\\n' "$*" >> "$STUB_LOG"
[[ $1 = version ]] && exit 0
if [[ " $* " = *"| wc -l"* ]]; then
  echo "${STUB_COUNT:-1}"
  exit 0
fi
[[ " $* " = *" sh -c "* ]] && exit "${STUB_PROBE_RC:-0}"
for label in $STUB_DIED; do
  if [[ " $* " = *"/ki-packages-$label/"* ]]; then
    echo "[ERROR] No python with the rpm module on this node" >&2
    exit 1
  fi
done
for label in $STUB_REFUSED; do
  if [[ " $* " = *"/ki-packages-$label/"* ]]; then
    cat "$STUB_REFUSAL"
    exit 1
  fi
done
echo "[INFO] The packages of the bundle can go onto this node"
"""

REFUSAL = """\
[ERROR] The packages of the bundle can not go onto this node (rhel 9.6 x86_64) as it is. Nothing of the node was changed
  install-packages.sh: rpm refuses the packages of the bundle on this node:
  directory["nfs-utils"]:
\tlibselinux(x86-64) = 2.9-5.el8 is needed by (installed) libselinux-devel-2.9-5.el8.x86_64
  Packages of this node that keep the bundle out:
    package["libselinux-devel"]
      rpm: libselinux(x86-64) = 2.9-5.el8 is needed by (installed) libselinux-devel-2.9-5.el8.x86_64
      Nothing else on this node requires it, so removing it lets the bundle in: dnf remove libselinux-devel
    package["openssl-devel"]
      It is required by kernel-devel-5.14.0-570.el9.x86_64, so it is not removed alone. Remove those with it
"""


def executable(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    path.chmod(path.stat().st_mode | stat.S_IXUSR)
    return path


@pytest.fixture
def site(tmp_path):
    root = tmp_path / "root"
    executable(root / "scripts" / "all-node" / "linux-package" / "check-packages.sh", "#!/bin/sh\n")
    (root / "bundle" / "linux-packages").mkdir(parents=True)
    executable(root / "bundle" / "bin" / platform.machine() / "yq", YQ_STUB)
    (root / "release.yml").write_text(textwrap.dedent("""\
        k8s_versions:
          "1.36": {kubernetes: "v1.36.4"}
        packages:
          containerd.io: "2.3.5"
          docker-ce: "29.8.1"
        """))
    (tmp_path / "refusal").write_text(REFUSAL)
    executable(tmp_path / "runtime", RUNTIME_STUB)
    return tmp_path


def collected(directory, label, os_id="rhel", version="9.6", kind="rpm", machine=None, db=True, fmt=1):
    """A file as collect-node-packages.sh writes it."""
    top = f"ki-packages-{label}"
    entries = {
        f"{top}/meta.yml": (f'---\nformat: {fmt}\nlabel: "{label}"\npackage_manager: "{kind}"\n'
                            f'kernel_release: "6.12.0-55.el10"\nmachine: "{machine or platform.machine()}"\n'),
        f"{top}/os-release": f'NAME="x"\nID="{os_id}"\nVERSION_ID="{version}"\n',
        f"{top}/packages.txt": "a-1-1.x86_64\n",
    }
    if db and kind == "rpm":
        entries[f"{top}/db/rpm/rpmdb.sqlite"] = "db"
    if db and kind == "dpkg":
        entries[f"{top}/db/dpkg/status"] = "Package: a\n"
        entries[f"{top}/db/dpkg/arch"] = "amd64\n"
    path = directory / f"{top}-20261206.tar.gz"
    with tarfile.open(path, "w:gz") as tar:
        for name, text in entries.items():
            info = tarfile.TarInfo(name)
            data = text.encode()
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))
    return path


def check(site, *args, refused="", died="", probe_rc=0, count=1):
    log = site / "runtime.log"
    env = dict(os.environ, STUB_LOG=str(log), STUB_REFUSED=refused,
               STUB_REFUSAL=str(site / "refusal"), STUB_PROBE_RC=str(probe_rc), STUB_DIED=died,
               STUB_COUNT=str(count), TMPDIR=str(site))
    result = subprocess.run(
        ["bash", str(SCRIPT), "--root-path", str(site / "root"), "--runtime", str(site / "runtime"),
         *map(str, args)],
        capture_output=True, text=True, check=False, env=env)
    calls = log.read_text().splitlines() if log.exists() else []
    return result, calls


def rows(result):
    table = result.stdout.split("\n\n")[0].splitlines()[1:]
    return {line.split()[0]: line for line in table}


def checks(calls):
    return [c for c in calls if "check-packages.sh" in c]


def test_every_node_is_answered_together_and_one_refusal_fails_the_run(site):
    files = [collected(site, "w1"), collected(site, "w2"), collected(site, "u1", "ubuntu", "24.04", "dpkg")]

    result, _ = check(site, *files, refused="w2")

    assert result.returncode == 1
    table = rows(result)
    assert " pass " in table["w1"] and " pass " in table["u1"]
    assert " refused " in table["w2"]
    assert "libselinux-devel (dnf remove libselinux-devel)" in table["w2"]
    assert "openssl-devel (required by kernel-devel-5.14.0-570.el9.x86_64)" in table["w2"]
    assert 'Node["w2"]:' in result.stdout and 'Node["w1"]:' not in result.stdout
    assert "needed by (installed) libselinux-devel" in result.stdout


def test_all_passing_ends_with_zero(site):
    result, _ = check(site, collected(site, "w1"))

    assert result.returncode == 0, result.stderr
    assert " pass " in rows(result)["w1"]


def test_the_check_is_started_as_a_playbook_starts_it(site):
    result, calls = check(site, "--k8s-minor-version", "1.36", collected(site, "w1"))

    assert result.returncode == 0, result.stderr
    run = checks(calls)[0]
    assert run.startswith("run --rm --network none ")
    assert f"{site}/root/scripts:/ki/scripts:ro" in run and f"{site}/root/bundle:/ki/bundle:ro" in run
    assert "/ki-packages-w1/db/rpm:/var/lib/rpm " in run
    assert "/ki-packages-w1/os-release:/etc/os-release:ro" in run
    assert " rockylinux:9 " in run
    assert run.endswith("--root-path /ki --packages --venv --k8s-minor-version 1.36 "
                        "--principal containerd.io --principal docker-ce")


def test_no_venv_and_no_minor_leave_their_arguments_out(site):
    _, calls = check(site, "--no-venv", collected(site, "w1"))

    run = checks(calls)[0]
    assert "--venv" not in run and "--k8s-minor-version" not in run


def test_the_database_goes_where_each_os_keeps_it(site):
    files = [collected(site, "ten", version="10.1"), collected(site, "u1", "ubuntu", "22.04", "dpkg")]

    result, calls = check(site, *files)

    runs = checks(calls)
    assert "/ki-packages-ten/db/rpm:/usr/lib/sysimage/rpm " in runs[0] and "rockylinux/rockylinux:10" in runs[0]
    assert "/db/dpkg/status:/var/lib/dpkg/status:ro" in runs[1] and "/db/dpkg/arch:/var/lib/dpkg/arch:ro" in runs[1]
    assert " ubuntu:22.04 " in runs[1]
    assert "The kernel is not asked here. The node ran 6.12.0-55.el10" in rows(result)["ten"]


def test_what_can_not_be_checked_says_why_and_fails_the_run(site):
    other = "aarch64" if platform.machine() != "aarch64" else "x86_64"
    garbage = site / "garbage.tar.gz"
    garbage.write_text("hello")
    files = [collected(site, "nodb", db=False), collected(site, "rocky", os_id="rocky"),
             collected(site, "arm", machine=other), collected(site, "old", fmt=0), garbage,
             site / "missing.tar.gz"]

    result, calls = check(site, *files)

    assert result.returncode == 1
    table = rows(result)
    assert "carries no package database" in table["nodb"]
    assert "does not support this os" in table["rocky"]
    assert f"the node is {other}" in table["arm"]
    assert "is not format" in table["old"]
    assert "not a gzipped tar" in table["garbage.tar.gz"]
    assert "no such file" in table["missing.tar.gz"]
    assert not checks(calls)


@pytest.mark.parametrize("member", ["escape", "link"])
def test_a_file_that_would_write_outside_is_not_unpacked(site, member):
    path = site / "ki-packages-evil-20261206.tar.gz"
    with tarfile.open(path, "w:gz") as tar:
        if member == "escape":
            info = tarfile.TarInfo("ki-packages-evil/../../planted")
            info.size = 1
            tar.addfile(info, io.BytesIO(b"x"))
        else:
            info = tarfile.TarInfo("ki-packages-evil/os-release")
            info.type = tarfile.SYMTYPE
            info.linkname = "/etc/passwd"
            tar.addfile(info)

    result, calls = check(site, path)

    assert result.returncode == 1
    assert "not checked" in result.stdout
    assert "outside it" in result.stdout or "neither a file nor a directory" in result.stdout
    assert not (site / "planted").exists() and not (site.parent / "planted").exists()
    assert not checks(calls)


def test_an_image_that_lacks_what_the_check_runs_is_not_used(site):
    result, calls = check(site, "--image", "rhel9=some/image:1", collected(site, "w1"), probe_rc=1)

    assert result.returncode == 1
    assert "some/image:1" in rows(result)["w1"] and "lacks what the check runs" in rows(result)["w1"]
    assert not checks(calls)


def test_an_image_is_asked_for_what_the_check_of_its_os_runs(site):
    _, calls = check(site, collected(site, "w1"), collected(site, "u1", "ubuntu", "24.04", "dpkg"))

    probes = [c for c in calls if " sh -c for c in " in c]
    assert "import rpm" in probes[0] and probes[0].endswith(" rpm")
    assert probes[1].endswith(" dpkg-query dpkg-deb apt-get")


def test_a_check_that_ended_without_an_answer_is_not_a_refusal(site):
    result, _ = check(site, collected(site, "w1"), died="w1")

    assert result.returncode == 1
    row = rows(result)["w1"]
    assert " not checked " in row and " refused " not in row
    assert "No python with the rpm module" in row


def test_a_database_the_container_reads_short_is_not_checked(site):
    result, calls = check(site, collected(site, "w1"), count=0)

    assert result.returncode == 1
    row = rows(result)["w1"]
    assert " not checked " in row and "reads as 0 packages" in row and "listed 1" in row
    assert not checks(calls)


def test_a_directory_named_otherwise_than_the_collector_names_it_is_not_mounted(site):
    path = site / "odd.tar.gz"
    with tarfile.open(path, "w:gz") as tar:
        for name in ("a:b/meta.yml", "a:b/os-release", "a:b/packages.txt"):
            info = tarfile.TarInfo(name)
            info.size = 1
            tar.addfile(info, io.BytesIO(b"x"))

    result, calls = check(site, path)

    assert result.returncode == 1
    assert "not a file of collect-node-packages.sh" in rows(result)["odd.tar.gz"]
    assert not [c for c in calls if c.startswith("run ")]


def test_what_a_file_says_of_itself_is_cut_down_before_it_is_printed(site):
    result, _ = check(site, collected(site, "w1", version="9.6[31m"))

    assert "" not in result.stdout


def test_a_minor_the_release_does_not_carry_is_refused_before_anything_runs(site):
    result, calls = check(site, "--k8s-minor-version", "1.20", collected(site, "w1"))

    assert result.returncode != 0
    assert 'kubernetes["1.20"] is not a minor this release carries' in result.stderr
    assert not [c for c in calls if c.startswith("run ")]


def test_nothing_is_left_in_the_temporary_directory(site):
    before = set(site.iterdir())
    files = [collected(site, "w1")]

    check(site, *files)

    assert set(site.iterdir()) - before == {files[0], site / "runtime.log"}
