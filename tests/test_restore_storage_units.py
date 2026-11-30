"""install-packages.sh leaves the units of the iscsi initiator and of multipath as it found them, both ways.

The packages go onto every node and a package does not wait to be asked: one
starts or enables a unit the node did not run, and one takes down a unit the
node did. What the script does about either is in three functions, which are
cut out of it here and run against a systemctl that answers from a file, with
the upgrade of a package played by rewriting that file between the two calls.
These need a bash; on windows the one of git is named through KI_TEST_BASH.
"""
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
SCRIPT = REPO / "scripts" / "all-node" / "linux-package" / "install-packages.sh"

BASH = os.environ.get("KI_TEST_BASH") or (shutil.which("bash") if sys.platform != "win32" else None)

pytestmark = pytest.mark.skipif(BASH is None, reason="needs a bash, named through KI_TEST_BASH on windows")

FUNCTIONS = ("storage_unit_names", "remember_storage_units", "restore_storage_units", "start_storage_unit_again",
             "storage_unit_enabled_word", "storage_unit_active_word")

# A systemd of as much as the functions ask of one. A unit is a mapping of
# enabled and active, and of what makes it awkward: "refuses" for one that
# takes no start or stop by hand, "condition" false for one whose condition is
# not met, "installable" false for one with no install section, "triggers" for
# the services of a socket, "broken" for one that fails to start
SYSTEMCTL = r'''#!/usr/bin/env python3
import fnmatch, json, os, sys
here = os.path.dirname(os.path.abspath(__file__))
path = os.path.join(here, "units.json")
units = json.load(open(path))
args = [a for a in sys.argv[1:] if a not in ("-q", "--no-legend", "--value") and not a.startswith("--type=")]
verb, rest = args[0], args[1:]

def save(code=0):
    json.dump(units, open(path, "w"))
    sys.exit(code)

def said(*words):
    open(os.path.join(here, "said"), "a").write(" ".join(words) + "\n")

if verb == "list-unit-files":
    for name in sorted(units):
        if any(fnmatch.fnmatch(name, pattern) for pattern in rest):
            print(name, "enabled" if units[name]["enabled"] else "disabled")
    sys.exit(0)
if verb == "show":
    print(" ".join(units.get(rest[-1], {}).get("triggers", [])))
    sys.exit(0)
name = rest[0]
unit = units.get(name)
if unit is None:
    sys.exit(5)
if verb == "is-enabled":
    word = "enabled" if unit["enabled"] else ("disabled" if unit.get("installable", True) else "static")
    print(word)
    sys.exit(0 if unit["enabled"] else 1)
if verb == "is-active":
    sys.exit(0 if unit["active"] else 3)
said(verb, name)
if verb == "enable":
    unit["enabled"] = unit.get("installable", True)
elif verb == "disable":
    unit["enabled"] = False
elif verb in ("start", "stop"):
    if unit.get("refuses"):
        save(4)
    if verb == "stop":
        unit["active"] = False
    elif unit.get("broken"):
        save(1)
    elif any(units[service]["active"] for service in unit.get("triggers", [])):
        # "Socket service ... already active, refusing"
        save(1)
    elif unit.get("condition", True):
        unit["active"] = True
save()
'''


def functions_of_the_script():
    text = SCRIPT.read_text(encoding="utf-8")
    cut = [re.search(rf"^{name}\(\) \{{\n.*?^\}}\n", text, re.MULTILINE | re.DOTALL).group(0) for name in FUNCTIONS]
    patterns = re.search(r"^STORAGE_UNIT_PATTERNS=.*$", text, re.MULTILINE).group(0)

    return "\n".join([patterns, "declare -A storage_units_before", *cut])


def unit(enabled, active, **more):
    return {"enabled": enabled, "active": active, **more}


def install(tmp_path, before, after, *, in_use=False):
    """What the node holds once the packages went in and the units were put back.

    before is what the node held and after is what the packages made of it.
    Returns the units, what was said to systemctl, what was printed, and the exit status.
    """
    (tmp_path / "systemctl").write_text(SYSTEMCTL, newline="\n")
    (tmp_path / "systemctl").chmod(0o755)
    (tmp_path / "units.json").write_text(json.dumps(before))
    (tmp_path / "after.json").write_text(json.dumps(after))
    driver = "\n".join([
        "set -Eeuo pipefail",
        'msg() { echo >&2 -e "${1-}"; }',
        'die() { msg "$1"; exit 1; }',
        functions_of_the_script(),
        f'storage_in_use() {{ echo "{"true" if in_use else "false"}"; }}',
        "remember_storage_units",
        f'cp "{(tmp_path / "after.json").as_posix()}" "{(tmp_path / "units.json").as_posix()}"',
        "restore_storage_units",
    ])
    (tmp_path / "driver.sh").write_text(driver, newline="\n")
    env = dict(os.environ, PATH=tmp_path.as_posix() + os.pathsep + os.environ["PATH"])
    result = subprocess.run([BASH, (tmp_path / "driver.sh").as_posix()], capture_output=True, text=True, env=env,
                            check=False)
    said = (tmp_path / "said").read_text().splitlines() if (tmp_path / "said").exists() else []
    units = {name: (held["enabled"], held["active"])
             for name, held in json.loads((tmp_path / "units.json").read_text()).items()}

    return units, said, result.stderr, result.returncode


def states(units):
    return {name: (held["enabled"], held["active"]) for name, held in units.items()}


def test_a_node_the_packages_changed_nothing_on_is_told_nothing(tmp_path):
    held = {"multipathd.socket": unit(True, True, triggers=["multipathd.service"]),
            "multipathd.service": unit(True, True),
            "iscsid.socket": unit(True, True, triggers=["iscsid.service"]),
            "iscsid.service": unit(False, False)}

    units, said, printed, code = install(tmp_path, held, held)

    assert (code, said, printed) == (0, [], "")
    assert units == states(held)


def test_units_a_package_brought_enabled_and_running_are_disabled_and_stopped(tmp_path):
    after = {"iscsid.socket": unit(True, True, triggers=["iscsid.service"]),
             "iscsid.service": unit(False, True),
             "iscsi-starter.service": unit(True, False)}

    units, said, _, code = install(tmp_path, {}, after)

    assert code == 0
    assert units == {"iscsid.socket": (False, False), "iscsid.service": (False, False),
                     "iscsi-starter.service": (False, False)}
    # The socket goes before the service it would start again
    assert said.index("stop iscsid.socket") < said.index("stop iscsid.service")


def test_a_socket_its_package_closed_is_opened_again_around_its_service(tmp_path):
    """The upgrade of multipath-tools on the image an ubuntu 22.04 was released with."""
    before = {"multipathd.socket": unit(True, True, triggers=["multipathd.service"]),
              "multipathd.service": unit(True, True)}
    after = {"multipathd.socket": unit(True, False, triggers=["multipathd.service"]),
             "multipathd.service": unit(True, True)}

    units, said, printed, code = install(tmp_path, before, after)

    assert code == 0
    assert units == states(before)
    assert said == ["stop multipathd.service", "start multipathd.socket", "start multipathd.service"]
    assert 'Unit["multipathd.socket"]' in printed and "started again" in printed


def test_a_socket_is_left_closed_on_a_node_that_holds_a_session_or_a_map(tmp_path):
    before = {"multipathd.socket": unit(True, True, triggers=["multipathd.service"]),
              "multipathd.service": unit(True, True)}
    after = {"multipathd.socket": unit(True, False, triggers=["multipathd.service"]),
             "multipathd.service": unit(True, True)}

    units, said, printed, code = install(tmp_path, before, after, in_use=True)

    assert (code, said) == (0, [])
    assert units == states(after)
    assert "left closed" in printed


def test_a_socket_whose_service_is_not_up_is_only_started(tmp_path):
    before = {"iscsid.socket": unit(True, True, triggers=["iscsid.service"]), "iscsid.service": unit(False, False)}
    after = {"iscsid.socket": unit(True, False, triggers=["iscsid.service"]), "iscsid.service": unit(False, False)}

    units, said, _, code = install(tmp_path, before, after)

    assert (code, said) == (0, ["start iscsid.socket"])
    assert units == states(before)


def test_a_service_and_its_socket_both_taken_down_come_back_socket_first(tmp_path):
    before = {"multipathd.socket": unit(True, True, triggers=["multipathd.service"]),
              "multipathd.service": unit(True, True)}
    after = {"multipathd.socket": unit(True, False, triggers=["multipathd.service"]),
             "multipathd.service": unit(True, False)}

    units, said, _, code = install(tmp_path, before, after, in_use=True)

    assert (code, said) == (0, ["start multipathd.socket", "start multipathd.service"])
    assert units == states(before)


def test_a_service_its_package_started_is_stopped_before_the_socket_is_opened_and_stays_stopped(tmp_path):
    before = {"iscsid.socket": unit(True, True, triggers=["iscsid.service"]), "iscsid.service": unit(False, False)}
    after = {"iscsid.socket": unit(True, False, triggers=["iscsid.service"]), "iscsid.service": unit(False, True)}

    units, said, _, code = install(tmp_path, before, after)

    assert (code, said) == (0, ["stop iscsid.service", "start iscsid.socket"])
    assert units == states(before)


def test_a_unit_its_package_disabled_is_enabled_again(tmp_path):
    before = {"open-iscsi.service": unit(True, False), "multipathd.service": unit(True, True)}
    after = {"open-iscsi.service": unit(False, False), "multipathd.service": unit(False, True)}

    units, said, printed, code = install(tmp_path, before, after)

    assert code == 0
    assert sorted(said) == ["enable multipathd.service", "enable open-iscsi.service"]
    assert units == states(before)
    assert "enabled again" in printed


def test_a_unit_that_came_back_with_no_install_section_is_said_and_left(tmp_path):
    before = {"iscsi.service": unit(True, False)}
    after = {"iscsi.service": unit(False, False, installable=False)}

    units, _, printed, code = install(tmp_path, before, after)

    assert code == 0
    assert units == {"iscsi.service": (False, False)}
    assert "does not take being enabled" in printed


def test_a_unit_whose_condition_is_not_met_is_asked_once_and_left(tmp_path):
    before = {"open-iscsi.service": unit(True, True)}
    after = {"open-iscsi.service": unit(True, False, condition=False)}

    units, said, printed, code = install(tmp_path, before, after)

    assert (code, said) == (0, ["start open-iscsi.service"])
    assert units == {"open-iscsi.service": (True, False)}
    assert "left as it is" in printed


def test_a_unit_that_refuses_a_start_by_hand_does_not_stop_the_install(tmp_path):
    before = {"iscsi-shutdown.service": unit(False, True), "iscsid.service": unit(True, True)}
    after = {"iscsi-shutdown.service": unit(False, False, refuses=True), "iscsid.service": unit(True, True)}

    units, _, printed, code = install(tmp_path, before, after)

    assert code == 0
    assert units == states(after)
    assert 'Unit["iscsi-shutdown.service"]' in printed and "left as it is" in printed


def test_a_unit_its_package_took_away_is_named_and_nothing_is_asked_of_it(tmp_path):
    before = {"multipath-tools.service": unit(True, True), "multipathd.service": unit(True, True)}
    after = {"multipathd.service": unit(True, True)}

    units, said, printed, code = install(tmp_path, before, after)

    assert (code, said) == (0, [])
    assert units == states(after)
    assert 'Unit["multipath-tools.service"] was enabled and active' in printed
    assert "no longer a unit of this node" in printed


def test_a_unit_that_was_neither_enabled_nor_running_and_is_gone_is_not_mentioned(tmp_path):
    units, said, printed, code = install(tmp_path, {"iscsid.service": unit(False, False)}, {})

    assert (code, said, printed, units) == (0, [], "", {})


def test_a_service_stopped_for_its_socket_that_does_not_start_again_stops_the_install(tmp_path):
    before = {"multipathd.socket": unit(True, True, triggers=["multipathd.service"]),
              "multipathd.service": unit(True, True)}
    after = {"multipathd.socket": unit(True, False, triggers=["multipathd.service"]),
             "multipathd.service": unit(True, True, broken=True)}

    _, _, printed, code = install(tmp_path, before, after)

    assert code == 1
    assert 'Unit["multipathd.service"] was stopped so that Unit["multipathd.socket"] could be opened again' in printed
