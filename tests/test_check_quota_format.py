"""check-quota-format.sh says whether the kernel can mount the filesystem the ephemeral storage is made with.

The answer is refused on before a disk is formatted, so the one that matters is
the wrong "false": a node whose kernel has the format built in has no module to
load, and has to pass all the same. modprobe and uname are stood in for by
scripts, and the two files that record how a kernel was built are written under
a directory of the test. These need a bash; on windows the one of git is named
through KI_TEST_BASH.
"""
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
SCRIPT = REPO / "scripts" / "all-node" / "ephemeral-storage" / "check-quota-format.sh"

BASH = os.environ.get("KI_TEST_BASH") or (shutil.which("bash") if sys.platform != "win32" else None)

pytestmark = pytest.mark.skipif(BASH is None, reason="needs a bash, named through KI_TEST_BASH on windows")

RELEASE = "6.8.0-1069-aws"

MODPROBE = """#!/usr/bin/env bash
# Records what it was asked for and answers the way the test said it would
echo "$@" >> "$(dirname "$0")"/asked
exit "$(cat "$(dirname "$0")"/modprobe-exit-code)"
"""

UNAME = f"""#!/usr/bin/env bash
echo {RELEASE}
"""


def ask(tmp_path, modprobe_exit_code, builtin=None, config=None):
    bin_path = tmp_path / "bin"
    bin_path.mkdir()
    for name, body in (("modprobe", MODPROBE), ("uname", UNAME)):
        (bin_path / name).write_text(body, newline="\n")
        (bin_path / name).chmod(0o755)
    (bin_path / "modprobe-exit-code").write_text(f"{modprobe_exit_code}\n", newline="\n")

    modules_path = tmp_path / "modules"
    (modules_path / RELEASE).mkdir(parents=True)
    if builtin is not None:
        (modules_path / RELEASE / "modules.builtin").write_text("".join(f"{line}\n" for line in builtin), newline="\n")

    boot_path = tmp_path / "boot"
    boot_path.mkdir()
    if config is not None:
        (boot_path / f"config-{RELEASE}").write_text("".join(f"{line}\n" for line in config), newline="\n")

    env = dict(os.environ, PATH=bin_path.as_posix() + os.pathsep + os.environ["PATH"],
               MODULES_PATH=modules_path.as_posix(), BOOT_PATH=boot_path.as_posix())
    result = subprocess.run([BASH, SCRIPT.as_posix()], capture_output=True, text=True, env=env, check=False)
    assert result.returncode == 0, result.stderr

    return result.stdout.strip(), (bin_path / "asked").read_text().split()


def test_a_kernel_that_loads_the_module_has_the_format(tmp_path):
    assert ask(tmp_path, 0) == ("true", ["quota_v2"])


def test_a_kernel_with_neither_the_module_nor_a_record_of_it_does_not(tmp_path):
    answer, _ = ask(tmp_path, 1)

    assert answer == "false"


def test_the_module_being_configured_as_a_module_is_not_the_module_being_there(tmp_path):
    """What an ubuntu kernel says of itself when linux-modules-extra is not installed."""
    answer, _ = ask(tmp_path, 1, builtin=["kernel/fs/ext4/ext4.ko"],
                    config=["CONFIG_QUOTA=y", "CONFIG_QUOTA_TREE=m", "CONFIG_QFMT_V1=m", "CONFIG_QFMT_V2=m"])

    assert answer == "false"


def test_a_built_in_format_passes_when_modprobe_does_not_know_of_it(tmp_path):
    answer, _ = ask(tmp_path, 1, builtin=["kernel/fs/quota/quota_tree.ko", "kernel/fs/quota/quota_v2.ko"])

    assert answer == "true"


def test_a_format_the_configuration_says_was_built_in_passes_without_the_list_of_built_in_modules(tmp_path):
    answer, _ = ask(tmp_path, 1, config=["CONFIG_QUOTA=y", "CONFIG_QFMT_V2=y"])

    assert answer == "true"


def test_another_built_in_module_of_a_similar_name_is_not_the_format(tmp_path):
    answer, _ = ask(tmp_path, 1, builtin=["kernel/fs/quota/quota_tree.ko", "kernel/fs/quota/not_quota_v2.ko.bak"],
                    config=["# CONFIG_QFMT_V2 is not set", "CONFIG_QFMT_V2_EXTRA=y"])

    assert answer == "false"
