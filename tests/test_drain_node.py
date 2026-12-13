"""drain-node.sh drains through the eviction api unless it is told to force, and says what forcing costs.

kubectl is stood in for by a script that writes down what it was asked and
answers the two listings the force drain reports from. These need a bash; on
windows the one of git is named through KI_TEST_BASH.
"""
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
SCRIPT = REPO / "scripts" / "k8s-node" / "drain-node.sh"

BASH = os.environ.get("KI_TEST_BASH") or (shutil.which("bash") if sys.platform != "win32" else None)

pytestmark = pytest.mark.skipif(BASH is None, reason="needs a bash, named through KI_TEST_BASH on windows")

KUBECTL = """#!/usr/bin/env bash
here=$(dirname "$0")
echo "$*" >> "$here"/asked
case "$1 $2" in
"get pods") cat "$here"/pods ;;
"get pdb") cat "$here"/pdbs ;;
"drain "*) exit "$(cat "$here"/drain_exit)" ;;
esac
exit 0
"""

PODS = """\
default   web-1      ReplicaSet
default   debug      <none>
batch     job-x      Job
"""

PDBS = """\
default   web-pdb    0
default   other-pdb  1
elsewhere far-pdb    0
"""


def drain(tmp_path, *options, drain_exit=0):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    (bin_dir / "kubectl").write_text(KUBECTL, newline="\n")
    (bin_dir / "kubectl").chmod(0o755)
    (bin_dir / "pods").write_text(PODS, newline="\n")
    (bin_dir / "pdbs").write_text(PDBS, newline="\n")
    (bin_dir / "drain_exit").write_text(str(drain_exit))

    opt = tmp_path / "opt"
    for name in ("scripts", "bundle", "venv"):
        (opt / name).mkdir(parents=True)
    vars_path = tmp_path / "vars.yml"
    vars_path.write_text(
        f"ki_opt_root_path: {opt.as_posix()}\n"
        f"ki_opt_scripts_path: {(opt / 'scripts').as_posix()}\n"
        f"ki_opt_bundle_path: {(opt / 'bundle').as_posix()}\n"
        f"ki_opt_venv_path: {(opt / 'venv').as_posix()}\n",
        newline="\n")

    env = dict(os.environ, PATH=bin_dir.as_posix() + os.pathsep + os.environ["PATH"])
    result = subprocess.run([BASH, SCRIPT.as_posix(), "--vars-path", vars_path.as_posix(), *options, "node4"],
                            capture_output=True, text=True, env=env, check=False)
    asked = (bin_dir / "asked").read_text().splitlines() if (bin_dir / "asked").exists() else []

    return result, asked


def drain_call(asked):
    calls = [line for line in asked if line.startswith("drain ")]
    assert len(calls) == 1, asked

    return calls[0].split()


def test_the_default_drain_evicts_and_does_not_force(tmp_path):
    result, asked = drain(tmp_path)

    assert result.returncode == 0, result.stderr
    args = drain_call(asked)
    assert "--force" not in args
    assert "--disable-eviction" not in args
    assert not [line for line in asked if line.startswith("get pods") or line.startswith("get pdb")]


def test_force_deletes_past_budgets_and_unowned_pods(tmp_path):
    result, asked = drain(tmp_path, "--force")

    assert result.returncode == 0, result.stderr
    args = drain_call(asked)
    assert "--force" in args
    assert "--disable-eviction" in args
    assert "--ignore-daemonsets" in args
    assert not [arg for arg in args if arg.startswith("--grace-period")]


def test_force_names_what_it_is_about_to_lose(tmp_path):
    result, _ = drain(tmp_path, "--force")

    assert "default/debug" in result.stderr
    assert "default/web-1" not in result.stderr
    assert "batch/job-x" not in result.stderr

    assert "default/web-pdb" in result.stderr
    assert "default/other-pdb" not in result.stderr
    # A budget of a namespace with no pod on the node is not this drain's to break
    assert "elsewhere/far-pdb" not in result.stderr


def test_force_reports_before_it_drains(tmp_path):
    _, asked = drain(tmp_path, "--force")

    drain_at = next(i for i, line in enumerate(asked) if line.startswith("drain "))
    assert any(line.startswith("get pods") for line in asked[:drain_at])
    assert any(line.startswith("get pdb") for line in asked[:drain_at])


def test_a_failed_force_drain_is_reported_as_one(tmp_path):
    result, _ = drain(tmp_path, "--force", drain_exit=1)

    assert result.returncode != 0
    assert "Failed to force drain" in result.stderr


def test_cordon_only_and_force_are_refused_together(tmp_path):
    result, asked = drain(tmp_path, "--cordon-only", "--force")

    assert result.returncode != 0
    assert "can not be given together" in result.stderr
    assert not [line for line in asked if line.startswith("drain ") or line.startswith("cordon ")]
