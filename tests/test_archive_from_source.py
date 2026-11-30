"""The archive of the user registry is the one of the package setup.sh ran from.

push-user-registry-artifacts.yml needs the path of the archive. A package
carries it beside setup.sh, and so does a source tree once
tools/build-user-registry-artifacts.sh has made it, so setup.sh and upgrade.sh
have write-release.sh note the directory they ran from and the playbook takes
the archive from there when it is given none. Looking for it anywhere else
finds whichever package was unpacked first, which can be of another release.

What is held to here: write-release.sh writes that note readable, only when it
is handed a directory it can stand behind, and before the release file, while a
managed node, which is given no path, keeps none. setup.sh and
upgrade.sh hand it the directory they ran from and the playbooks of the managed
nodes do not. The playbook defaults to the archive of that directory, says
where it looked when nothing is there, and gives the ki cp nodes the archive
it settled on rather than an undefined variable.

write-release.sh runs here, whole, against a directory laid out the way
/opt/k8s-installer is. The playbook is read and its templates rendered, as
test_playbook_file_transfers.py does; nothing runs ansible.
"""
import json
import os
import re
import subprocess
import sys

import pytest
import yaml
from jinja2 import Environment, StrictUndefined

from conftest import ANSIBLE, REPO

SCRIPT = REPO / "scripts" / "write-release.sh"
TASKS = ANSIBLE / "playbooks" / "tasks" / "push-user-registry-artifacts.yml"
ARCHIVE_NAME = "ki-cp-user-registry-artifacts.tgz"

on_linux = pytest.mark.skipif(sys.platform != "linux", reason="the script needs a posix shell and chmod")


def opt_root(tmp_path):
    """A directory holding what write-release.sh checks for before it writes."""
    root = tmp_path / "opt"
    for name in ("scripts", "bundle", "venv"):
        (root / name).mkdir(parents=True)
    return root


def write_release(root, *more, umask=0o022):
    return subprocess.run(
        ["bash", str(SCRIPT), "--root-path", str(root), "--version", "1.2.3", *more],
        capture_output=True, text=True, check=False,
        preexec_fn=lambda: os.umask(umask))


@on_linux
def test_the_directory_setup_ran_from_is_written_readable(tmp_path):
    root = opt_root(tmp_path)
    package = tmp_path / "pkg"
    package.mkdir()

    # root's umask on a hardened node, which would leave the file to root alone
    result = write_release(root, "--source-path", str(package), umask=0o077)

    assert result.returncode == 0, result.stderr
    assert (root / "source").read_text() == f"{package}\n"
    assert (root / "source").stat().st_mode & 0o777 == 0o644
    assert (root / "release").read_text() == "1.2.3\n"


@on_linux
def test_a_node_given_no_source_path_keeps_none(tmp_path):
    root = opt_root(tmp_path)
    # what a node that was the control node once still holds: the package of a
    # release it is being moved off
    (root / "source").write_text("/root/pkg\n")

    result = write_release(root)

    assert result.returncode == 0, result.stderr
    assert not (root / "source").exists()
    assert (root / "release").read_text() == "1.2.3\n"


@on_linux
@pytest.mark.parametrize("given", ["relative", "missing", "file", "newline", "space at the end"])
def test_a_source_path_it_can_not_stand_behind_is_refused_before_the_release(tmp_path, given):
    root = opt_root(tmp_path)
    (tmp_path / "a-file").write_text("")
    # directories that are there, so that it is the name that is refused
    (tmp_path / "pkg\nx").mkdir()
    (tmp_path / "pkg ").mkdir()
    source_path = {
        "relative": "pkg",
        "missing": str(tmp_path / "missing"),
        "file": str(tmp_path / "a-file"),
        "newline": str(tmp_path / "pkg\nx"),
        "space at the end": str(tmp_path / "pkg "),
    }[given]

    result = write_release(root, "--source-path", source_path)

    assert result.returncode != 0
    assert source_path in result.stderr
    # the release file is the marker of a finished setup, so a refused one
    # leaves the node reported as not deployed
    assert not (root / "release").exists()
    assert not (root / "source").exists()


def test_setup_and_upgrade_name_the_directory_they_ran_from():
    for name in ("setup.sh", "upgrade.sh"):
        text = (REPO / name).read_text()
        # the physical path, so that what is written names the directory
        # however it was reached
        assert re.search(r'^SCRIPT_DIR_PATH=.*pwd -P\)$', text, re.MULTILINE), name
        (call,) = [line for line in text.splitlines() if "/write-release.sh " in line]
        assert '--source-path "$SCRIPT_DIR_PATH"' in call, name


def test_the_managed_nodes_are_given_no_source_path():
    for name in ("setup-k8s-installer.yml", "upgrade-k8s-installer.yml"):
        text = (ANSIBLE / "playbooks" / name).read_text()
        calls = [line for line in text.splitlines() if "write-release.sh" in line and "raw:" in line]
        assert calls, name
        for call in calls:
            assert "--source-path" not in call, name


def test_the_playbook_reads_the_file_write_release_writes(hostvars):
    assert hostvars["localhost"]["ki_opt_source_path"] == hostvars["localhost"]["ki_opt_root_path"] + "/source"
    assert 'KI_OPT_SOURCE_PATH="$ki_opt_root_path"/source' in SCRIPT.read_text()


def plays():
    return yaml.safe_load(TASKS.read_text())


def localhost_tasks():
    (play,) = [play for play in plays() if play["hosts"] == "localhost"]
    return play["tasks"]


def defaulting_task():
    (task,) = [task for task in localhost_tasks() if "archive" in task.get("set_fact", {})]
    return task


def render(template, **context):
    environment = Environment(undefined=StrictUndefined)
    return environment.from_string(template).render(**context)


def test_with_no_archive_given_it_is_the_one_beside_setup(tmp_path):
    record = tmp_path / "source"
    record.write_text("/data/pkgs/aipub-6.0.1\n")
    task = defaulting_task()

    assert task["when"] == ["archive is not defined", "ki_opt_source_path is exists"]

    def lookup(kind, path):
        assert kind == "file"
        # lookup("file") strips the trailing newline the script writes
        return open(path).read().rstrip()

    archive = render(task["set_fact"]["archive"], lookup=lookup, ki_opt_source_path=str(record))
    assert archive == f"/data/pkgs/aipub-6.0.1/{ARCHIVE_NAME}"


def test_the_default_is_settled_before_the_archive_is_validated():
    tasks = localhost_tasks()
    defaulting = tasks.index(defaulting_task())
    validating = [index for index, task in enumerate(tasks) if "fail" in task]

    assert validating and defaulting < min(validating)


def missing_file_message():
    (task,) = [task for task in localhost_tasks()
               if "fail" in task and "is exists" in str(task.get("when"))]
    return task["fail"]["msg"]


def test_a_missing_archive_says_where_it_was_looked_for_only_when_it_was_not_given():
    message = missing_file_message()
    context = {"archive": f"/root/pkg/{ARCHIVE_NAME}", "ki_opt_source_path": "/opt/k8s-installer/source"}

    taken = render(message, archive_from_source=True, **context)
    given = render(message, **context)

    assert taken.startswith(f'No such file or directory of which path is "/root/pkg/{ARCHIVE_NAME}". It was not given')
    assert "/opt/k8s-installer/source" in taken
    assert "-e archive=<path>" in taken
    # what it said before the default, word for word
    assert given == f'No such file or directory of which path is "/root/pkg/{ARCHIVE_NAME}"'


def test_the_ki_cp_nodes_are_given_the_archive_localhost_settled_on():
    (play,) = [play for play in plays() if play["hosts"].startswith("ki_cp_node")]

    # a fact set on localhost is not a variable of any other host, so a bare
    # archive here is undefined whenever it was not given with -e
    dumped = json.dumps(play)
    assert "hostvars['localhost']['archive']" in dumped
    expressions = re.findall(r"\{\{(.*?)\}\}", dumped)
    bare = [expression for expression in expressions if re.search(r"(?<![\w'\"])archive(?![\w'\"])", expression)]
    assert not bare, bare
