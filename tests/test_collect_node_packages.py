"""tools/site/collect-node-packages.sh writes what a node holds into one file.

A site runs it with nothing of the installer beside it, so it is run here the
same way: the script alone, on the machine the tests run on, which is a node
like any other as far as its packages go. What is asked is what the check that
reads the file later depends on - that the database in the file is the one of
the node, that the lists name the same packages, and that a node whose
database may not leave the site still gets its lists.
"""
import shutil
import subprocess
import sys
import tarfile
from pathlib import Path

import pytest
import yaml

REPO = Path(__file__).resolve().parents[1]
SCRIPT = REPO / "tools" / "site" / "collect-node-packages.sh"

DPKG_STATUS = Path("/var/lib/dpkg/status")

pytestmark = pytest.mark.skipif(
    sys.platform == "win32" or shutil.which("bash") is None
    or not (DPKG_STATUS.exists() and shutil.which("dpkg-query")),
    reason="needs a bash and a node whose packages are those of dpkg",
)


def collect(tmp_path, *args):
    result = subprocess.run(
        ["bash", str(SCRIPT), "--out-dir", str(tmp_path), *args],
        capture_output=True, text=True, check=False)
    assert result.returncode == 0, result.stderr
    path = Path(result.stdout.strip().splitlines()[-1])
    assert path.is_file()
    with tarfile.open(path) as tar:
        names = tar.getnames()
        files = {n: tar.extractfile(n).read() for n in names if tar.getmember(n).isfile()}
    return path, names, files


def test_the_file_holds_the_database_and_the_lists_of_the_node(tmp_path):
    path, names, files = collect(tmp_path, "--label", "node-1")

    assert path.name.startswith("ki-packages-node-1-") and path.name.endswith(".tar.gz")
    assert all(n == "ki-packages-node-1" or n.startswith("ki-packages-node-1/") for n in names)

    root = "ki-packages-node-1/"
    meta = yaml.safe_load(files[root + "meta.yml"])
    assert meta["format"] == 1
    assert meta["label"] == "node-1"
    assert meta["package_manager"] == "dpkg"
    assert meta["kernel_release"] and meta["machine"]
    assert meta["database"].startswith("included")

    assert files[root + "os-release"] == Path("/etc/os-release").read_bytes()
    assert files[root + "db/dpkg/status"] == DPKG_STATUS.read_bytes()

    listed = files[root + "packages.txt"].decode().splitlines()
    assert listed and listed == sorted(listed)
    assert all(len(line.split(" ")) == 3 for line in listed)

    rows = files[root + "packages.tsv"].decode().splitlines()
    assert rows[0].split("\t") == ["package", "version", "arch", "status", "source"]
    assert len(rows) - 1 == len(listed)
    assert all(len(row.split("\t")) == 5 for row in rows[1:])


def test_no_db_leaves_the_database_out_and_says_so(tmp_path):
    _, names, files = collect(tmp_path, "--label", "node-1", "--no-db")

    assert not [n for n in names if "/db" in n]
    meta = yaml.safe_load(files["ki-packages-node-1/meta.yml"])
    assert meta["database"] == "left out: --no-db"
    assert files["ki-packages-node-1/packages.txt"]


def test_a_label_is_cut_down_to_what_a_file_name_carries(tmp_path):
    path, names, _ = collect(tmp_path, "--label", "rack 3/node:1")

    assert path.name.startswith("ki-packages-rack_3_node_1-")
    assert "ki-packages-rack_3_node_1/meta.yml" in names


def test_nothing_but_the_file_is_left_in_the_directory(tmp_path):
    path, _, _ = collect(tmp_path, "--label", "node-1")

    assert [p.name for p in tmp_path.iterdir()] == [path.name]


def test_a_directory_that_is_not_there_is_refused(tmp_path):
    result = subprocess.run(
        ["bash", str(SCRIPT), "--out-dir", str(tmp_path / "missing")],
        capture_output=True, text=True, check=False)

    assert result.returncode != 0
    assert "No such directory" in result.stderr


def test_the_hostname_is_written_only_where_the_node_is_filed_under_it(tmp_path):
    _, _, labelled = collect(tmp_path, "--label", "node-1")
    assert "hostname" not in yaml.safe_load(labelled["ki-packages-node-1/meta.yml"])

    path, _, plain = collect(tmp_path)
    meta = yaml.safe_load(next(v for k, v in plain.items() if k.endswith("/meta.yml")))
    assert meta["hostname"] and path.name.startswith(f"ki-packages-{meta['label']}-")


def test_a_relative_directory_is_answered_with_the_whole_path(tmp_path):
    result = subprocess.run(
        ["bash", str(SCRIPT), "--out-dir", ".", "--label", "node-1"],
        capture_output=True, text=True, check=False, cwd=tmp_path)

    assert result.returncode == 0, result.stderr
    assert Path(result.stdout.strip()).is_absolute()
    assert Path(result.stdout.strip()).parent == tmp_path.resolve()
