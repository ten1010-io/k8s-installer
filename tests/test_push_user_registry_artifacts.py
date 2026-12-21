"""What push-user-registry-artifacts.sh promises about a run, kept or cut short.

The script opens the user registry for writing, pushes the artifacts of an
archive several at a time and closes it again. Three things about that are easy
to break and are found late on a node: a push that failed has to be named and
has to fail the run, no more pushes run at once than were asked for, and the
registry is readonly again however the run ends - a failed push, a signal, a
step that could not even start.

The script itself runs here, whole, from the checkout. What it calls is stood
in for: yq reads the one key it is asked for, jinja2 and docker write down that
they were called, curl says the registry is up, and crane sleeps instead of
pushing and fails for an artifact that asks it to. So what is checked is the
shell of the script - the pool, the traps, the order - and not the registry,
which a run against a real one has to show.

Needs gnu find and a bash of 4.4 or later, as the script does.
"""
import os
import signal
import subprocess
import sys
import tarfile
import time

import pytest

from conftest import REPO

pytestmark = pytest.mark.skipif(sys.platform != "linux", reason="the script needs gnu find")

SCRIPT = REPO / "scripts" / "ki-cp-node" / "user-registry" / "push-user-registry-artifacts.sh"

YQ = """#!/usr/bin/env bash
key=${1#.}
value=$(sed -n "s/^$key: //p")
echo "${value:-null}"
"""

# RENDER_FAILS names the value of readonly_enabled it fails to render for
JINJA2 = """#!/usr/bin/env bash
for arg in "$@"; do
  case $arg in
  readonly_enabled=*)
    echo "${arg#readonly_enabled=}" >> "$STATE/readonly"
    [[ ${arg#readonly_enabled=} == "${RENDER_FAILS-}" ]] && exit 1
    ;;
  esac
done
exit 0
"""

# The real one, unless the test asks for a node that can not make a directory
MKTEMP = """#!/usr/bin/env bash
[[ -n ${MKTEMP_FAILS-} ]] && exit 1
PATH=${PATH#*:} exec mktemp "$@"
"""

DOCKER = """#!/usr/bin/env bash
echo "$*" >> "$STATE/docker"
echo call >> "$STATE/docker-calls"
[[ -n ${DOCKER_IS_SLOW-} ]] && sleep 1
exit 0
"""

CURL = """#!/usr/bin/env bash
exit 0
"""

# push --insecure <layout> <reference>. How many of these are running is written
# down on the way in, which is what the tests read the pool from
CRANE = """#!/usr/bin/env bash
layout=$3
echo "$4" >> "$STATE/pushed"
echo $$ >> "$STATE/pids"
touch "$STATE/running/$$"
ls "$STATE/running" | wc -l >> "$STATE/at-once"
if [[ -e $layout/fail ]]; then
  rm -f "$STATE/running/$$"
  echo "crane says no to $4" >&2
  exit 1
fi
if [[ -e $layout/slow ]]; then
  exec sleep 60
fi
sleep 0.3
rm -f "$STATE/running/$$"
echo "pushed $4" >&2
"""


class Node:
    """A directory laid out the way the script expects a ki cp node to be."""

    def __init__(self, root):
        self.root = root
        self.state = root / "state"
        (self.state / "running").mkdir(parents=True)
        machine = os.uname().machine
        self._stub(root / "opt" / "bundle" / "bin" / machine / "yq", YQ)
        self._stub(root / "opt" / "bundle" / "bin" / machine / "crane", CRANE)
        self._stub(root / "opt" / "venv" / "bin" / "jinja2", JINJA2)
        self._stub(root / "path" / "docker", DOCKER)
        self._stub(root / "path" / "curl", CURL)
        self._stub(root / "path" / "mktemp", MKTEMP)
        for path in ("opt/scripts", "etc/ki-cp-user-registry", "var/ki-cp-user-registry", "tmp"):
            (root / path).mkdir(parents=True)

    @staticmethod
    def _stub(path, text):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        path.chmod(0o755)

    def archive(self, artifacts):
        """artifacts: name -> None, "fail" or "slow"."""
        stage = self.root / "stage" / "ki-cp-user-registry-artifacts"
        for name, mark in artifacts.items():
            if name.endswith(".tar"):
                # an image archive of docker save, put in by hand
                (stage / name).parent.mkdir(parents=True, exist_ok=True)
                (stage / name).write_text("docker save")
                continue
            (stage / name).mkdir(parents=True, exist_ok=True)
            (stage / name / "oci-layout").write_text("{}")
            if mark:
                (stage / name / mark).write_text("")
        path = self.root / "archive.tgz"
        with tarfile.open(path, "w:gz") as tar:
            tar.add(stage, arcname=stage.name)
        return path

    def command(self, max_pushes, artifacts):
        vars_path = self.root / "vars.yml"
        vars_path.write_text(
            f"ki_opt_root_path: {self.root}/opt\n"
            f"ki_opt_scripts_path: {self.root}/opt/scripts\n"
            f"ki_opt_bundle_path: {self.root}/opt/bundle\n"
            f"ki_opt_venv_path: {self.root}/opt/venv\n"
            f"ki_var_root_path: {self.root}/var\n"
            f"ki_etc_services_path: {self.root}/etc\n"
            f"ki_tmp_root_path: {self.root}/tmp\n"
            f"ki_cp_user_registry_port: 5001\n"
            f"ki_cp_user_registry_max_concurrent_pushes: {max_pushes}\n")
        return ["bash", str(SCRIPT), "--vars-path", str(vars_path),
                "--archive-path", str(self.archive(artifacts))]

    def env(self, **more):
        env = dict(os.environ, STATE=str(self.state),
                   PATH=f"{self.root}/path{os.pathsep}{os.environ['PATH']}")
        env.update(more)
        return env

    def run(self, max_pushes, artifacts, **env):
        return subprocess.run(self.command(max_pushes, artifacts), env=self.env(**env),
                              capture_output=True, text=True, check=False, timeout=120)

    def lines(self, name):
        path = self.state / name
        return path.read_text().split() if path.exists() else []

    def pushed(self):
        return [ref.split("/", 1)[1] for ref in self.lines("pushed")]

    def at_once(self):
        return max(int(count) for count in self.lines("at-once"))

    def cranes_alive(self):
        alive = []
        for pid in self.lines("pids"):
            try:
                os.kill(int(pid), 0)
                alive.append(pid)
            except ProcessLookupError:
                pass
        return alive


@pytest.fixture
def node(tmp_path):
    return Node(tmp_path)


SIX = dict.fromkeys(["a", "b", "c", "d", "e", "f"])


def test_every_artifact_is_pushed_and_the_registry_ends_readonly(node):
    result = node.run(3, SIX)

    assert result.returncode == 0, result.stderr
    assert sorted(node.pushed()) == sorted(SIX)
    assert node.lines("readonly") == ["false", "true"]
    assert 2 <= node.at_once() <= 3


def test_one_job_pushes_one_at_a_time_in_order(node):
    result = node.run(1, SIX)

    assert result.returncode == 0, result.stderr
    assert node.pushed() == sorted(SIX)
    assert node.at_once() == 1


def test_a_count_left_null_is_between_two_and_four(node):
    result = node.run("null", SIX)

    assert result.returncode == 0, result.stderr
    assert 2 <= node.at_once() <= 4
    assert "cpus)" in result.stderr


@pytest.mark.parametrize("max_pushes", ["0", "-1", "four", "1.5"])
def test_a_count_that_is_not_one_or_more_is_refused_before_anything_is_touched(node, max_pushes):
    result = node.run(max_pushes, SIX)

    assert result.returncode == 1
    assert "ki_cp_user_registry_max_concurrent_pushes" in result.stderr
    assert node.pushed() == []
    assert node.lines("readonly") == []


def test_a_failed_push_is_named_fails_the_run_and_starts_no_more(node):
    result = node.run(2, dict(SIX, a="fail"))

    assert result.returncode == 1
    assert 'Failed to push artifact["a"]' in result.stderr
    assert "crane says no" in result.stderr
    # c to f were never started: the pool was full with a and b when a failed
    assert set(node.pushed()) <= {"a", "b"}
    assert node.lines("readonly") == ["false", "true"]


def test_every_failed_push_of_those_running_is_named(node):
    result = node.run(4, dict(SIX, a="fail", b="fail"))

    assert result.returncode == 1
    assert 'Failed to push artifact["a"]' in result.stderr
    assert 'Failed to push artifact["b"]' in result.stderr
    assert node.lines("readonly") == ["false", "true"]


@pytest.mark.parametrize("sent, status", [
    (signal.SIGTERM, 143),
    (signal.SIGINT, 130),
    (signal.SIGHUP, 129),
])
def test_a_signal_stops_the_pushes_and_puts_the_registry_back(node, sent, status):
    # The signal is put back to what a login shell has. Whatever starts the
    # tests may have it ignored, and bash can not trap a signal it was handed
    # ignored
    process = subprocess.Popen(node.command(2, dict.fromkeys(SIX, "slow")), env=node.env(),
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                               preexec_fn=lambda: signal.signal(sent, signal.SIG_DFL))
    deadline = time.monotonic() + 60
    while len(node.lines("pids")) < 2 and time.monotonic() < deadline:
        time.sleep(0.05)
    process.send_signal(sent)

    assert process.wait(timeout=60) in (status, -sent)
    assert node.cranes_alive() == []
    assert node.lines("readonly") == ["false", "true"]


def test_a_second_signal_does_not_stop_the_registry_being_closed(node):
    process = subprocess.Popen(node.command(2, dict.fromkeys(SIX, "slow")),
                               env=node.env(DOCKER_IS_SLOW="yes"),
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                               preexec_fn=lambda: signal.signal(signal.SIGTERM, signal.SIG_DFL))
    deadline = time.monotonic() + 60
    while len(node.lines("pids")) < 2 and time.monotonic() < deadline:
        time.sleep(0.05)
    process.send_signal(signal.SIGTERM)
    # the registry is being taken down and brought up again, a second each
    while node.lines("readonly") != ["false", "true"] and time.monotonic() < deadline:
        time.sleep(0.05)
    process.send_signal(signal.SIGTERM)

    assert process.wait(timeout=60) == 143
    assert len(node.lines("docker-calls")) == 4


def test_a_step_that_fails_in_a_subshell_closes_the_registry_once(node):
    # mktemp fails inside a $(...), where the ERR trap runs as well
    result = node.run(2, SIX, MKTEMP_FAILS="yes")

    assert result.returncode == 1
    assert node.pushed() == []
    assert node.lines("readonly") == ["false", "true"]


def test_a_registry_that_can_not_be_closed_is_said_and_docker_is_left_alone(node):
    result = node.run(2, dict(SIX, a="fail"), RENDER_FAILS="true")

    assert result.returncode == 1
    assert "could not be made readonly again" in result.stderr
    # down and up for the opening, and nothing after the render that failed:
    # restarting from the compose.yml of the opening would only look like closing
    assert len(node.lines("docker-calls")) == 2


def test_the_output_of_the_pushes_is_kept_under_the_directory_of_the_installer(node):
    result = node.run(2, SIX, TMPDIR=str(node.root / "nowhere"))

    assert result.returncode == 0, result.stderr
    assert list((node.root / "tmp").iterdir()) == []


def test_an_image_archive_is_pushed_to_the_reference_its_path_names(node):
    """docker save files, named <repository>:<tag>.tar, beside the layouts: the
    csi images of a storage vendor that reached LGD on a disk (12-04)."""
    result = node.run(2, {"library/nginx:1.25": None, "vastdata/csi:v2.5.0.tar": None,
                          "vastdata/csi-provisioner:v5.1.0.tar": None})

    assert result.returncode == 0, result.stderr
    assert sorted(node.pushed()) == ["library/nginx:1.25", "vastdata/csi-provisioner:v5.1.0",
                                     "vastdata/csi:v2.5.0"]
    assert node.lines("readonly") == ["false", "true"]


def test_an_image_archive_named_with_no_tag_is_refused_before_the_registry_is_opened(node):
    result = node.run(2, {"library/nginx:1.25": None, "vastdata/csi.tar": None})

    assert result.returncode == 1
    assert "vastdata/csi.tar" in result.stderr
    assert "names no tag" in result.stderr
    assert node.pushed() == []
    assert node.lines("readonly") == []


def test_a_tar_inside_a_layout_is_a_blob_of_it_and_not_pushed_alone(node):
    blob = node.root / "stage" / "ki-cp-user-registry-artifacts" / "library" / "nginx:1.25" / "blobs" / "sha256"
    blob.mkdir(parents=True)
    (blob / "layer.tar").write_text("")

    result = node.run(2, {"library/nginx:1.25": None})

    assert result.returncode == 0, result.stderr
    assert node.pushed() == ["library/nginx:1.25"]


def test_a_reference_in_the_archive_twice_is_refused_before_the_registry_is_opened(node):
    result = node.run(2, {"vastdata/csi:v1": None, "vastdata/csi:v1.tar": None})

    assert result.returncode == 1
    assert "twice" in result.stderr
    assert node.pushed() == []
    assert node.lines("readonly") == []


def test_a_path_with_whitespace_is_refused_before_the_registry_is_opened(node):
    result = node.run(2, {"vastdata/csi:v1 b:v2.tar": None})

    assert result.returncode == 1
    assert "whitespace" in result.stderr
    assert node.pushed() == []
    assert node.lines("readonly") == []


def test_a_layout_whose_tag_ends_in_tar_keeps_it(node):
    result = node.run(2, {"library/foo:v1.tar-layout": None})

    assert result.returncode == 0, result.stderr
    assert node.pushed() == ["library/foo:v1.tar-layout"]
