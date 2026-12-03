"""Whether the network of a virtual machine is processed on the cpus of that virtual machine.

A vhost worker moves the network traffic of a virtio nic and runs on whatever
cpu it is allowed to. In the cgroup of the qemu it serves, that is the cpus of
the virtual machine; left in the root cgroup, it is every cpu of the node, the
reserved ones and the exclusive cores of other pods included. Which a node gets
is decided by its kernel: under cgroup v2 a kernel before 5.16 does not move the
worker, nor do the kernels of rhel 9 before the build that took the fix in,
which is a different build for 9.2, 9.4 and 9.5.

check-reserved-cpus.sh says at the end of a run that a static node has such a
kernel, from the release of the kernel, the filesystem at /sys/fs/cgroup and the
os-release, which KERNEL_RELEASE, CGROUP_FS_TYPE and OS_RELEASE_PATH stand in for
here. check-kubelet-policy.sh counts the workers that are outside the cgroup of a
pod, from /proc, which PROC_PATH stands in for.
"""
from test_check_reserved_cpus import SCRIPTS, check, pytestmark, run, two_sockets  # noqa: F401

METRICS = SCRIPTS / "check-kubelet-policy.sh"

UBUNTU_22_04 = 'PRETTY_NAME="Ubuntu 22.04.5 LTS"\nNAME="Ubuntu"\nVERSION_ID="22.04"\nID=ubuntu\n'
RHEL_9_4 = 'NAME="Red Hat Enterprise Linux"\nVERSION_ID="9.4"\nID="rhel"\n'

POD = "0::/kubepods.slice/kubepods-pod1a2b.slice/cri-containerd-3c4d.scope"
ROOT = "0::/"


def kernel(tmp_path, release, fs_type="cgroup2fs", os_release=None):
    values = {"KERNEL_RELEASE": release, "CGROUP_FS_TYPE": fs_type}
    if os_release is not None:
        path = tmp_path / "os-release"
        path.write_text(os_release)
        values["OS_RELEASE_PATH"] = path.as_posix()

    return values


def test_ubuntu_22_04_on_its_ga_kernel_is_reported_with_the_hwe_kernel_as_the_way_out(two_sockets, tmp_path):
    lines = check(two_sockets, "0,24,48,72", full_pcpus_only=True,
                  kernel=kernel(tmp_path, "5.15.0-161-generic", os_release=UBUNTU_22_04))

    assert len(lines) == 1
    assert lines[0].startswith("[WARN]")
    assert 'node["node1"] kernel["5.15.0-161-generic"]' in lines[0]
    assert "linux-generic-hwe-22.04" in lines[0]
    assert "ki_node_vhost_workers_outside_pod_cgroup" in lines[0]


def test_a_kernel_of_5_16_or_later_is_not_reported(two_sockets, tmp_path):
    for release in ("5.16.0-1-generic", "6.8.0-90-generic", "6.8.0-1044-aws", "6.12.0-55.9.1.el10_0.x86_64"):
        assert check(two_sockets, "0,24,48,72", kernel=kernel(tmp_path, release, os_release=UBUNTU_22_04)) == []


def test_rhel_9_kernels_before_the_fix_are_reported_with_the_build_that_has_it(two_sockets, tmp_path):
    # Each of these was measured on ec2: the worker stayed in the root cgroup
    cases = {
        "5.14.0-427.13.1.el9_4.x86_64": "5.14.0-427.15.1 or later",
        "5.14.0-284.30.1.el9_2.x86_64": "5.14.0-284.64.1 or later",
        "5.14.0-362.24.1.el9_3.x86_64": "rhel 9.4 with a kernel of 5.14.0-427.15.1 or later, or to rhel 9.5",
        "5.14.0-70.30.1.el9_0.x86_64": "rhel 9.4 with a kernel of 5.14.0-427.15.1 or later, or to rhel 9.5",
    }
    for release, remedy in cases.items():
        lines = check(two_sockets, "0,24,48,72", kernel=kernel(tmp_path, release, os_release=RHEL_9_4))

        assert len(lines) == 1, release
        assert lines[0].startswith("[WARN]")
        assert f'kernel["{release}"]' in lines[0]
        assert remedy in lines[0], release


def test_rhel_9_kernels_with_the_fix_are_not_reported(two_sockets, tmp_path):
    # 9.4 and 9.2 took it in their z-stream, 9.5 and later have it from the start
    for release in ("5.14.0-427.15.1.el9_4.x86_64", "5.14.0-427.16.1.el9_4.x86_64", "5.14.0-427.126.1.el9_4.x86_64",
                    "5.14.0-284.64.1.el9_2.x86_64", "5.14.0-284.117.1.el9_2.x86_64",
                    "5.14.0-503.11.1.el9_5.x86_64", "5.14.0-570.141.1.el9_6.x86_64", "5.14.0-611.5.1.el9_7.x86_64"):
        assert check(two_sockets, "0,24,48,72", kernel=kernel(tmp_path, release, os_release=RHEL_9_4)) == [], release


def test_any_other_kernel_before_5_16_is_reported_with_the_kernel_version_as_the_way_out(two_sockets, tmp_path):
    lines = check(two_sockets, "0,24,48,72", kernel=kernel(tmp_path, "4.18.0-553.el8_10.x86_64"))

    assert len(lines) == 1
    assert "a kernel of 5.16 or later" in lines[0]


def test_a_node_under_cgroup_v1_is_not_reported(two_sockets, tmp_path):
    # /sys/fs/cgroup is a tmpfs holding the v1 hierarchies, and the worker is
    # moved into each of them
    assert check(two_sockets, "0,24,48,72",
                 kernel=kernel(tmp_path, "5.15.0-161-generic", fs_type="tmpfs", os_release=UBUNTU_22_04)) == []


def test_a_node_without_the_static_policy_is_not_reported(two_sockets, tmp_path):
    assert check(two_sockets, "0,24,48,72", policy="none",
                 kernel=kernel(tmp_path, "5.15.0-161-generic", os_release=UBUNTU_22_04)) == []


def test_a_static_node_that_names_no_set_is_reported_too(tmp_path):
    lines = check(tmp_path / "sys", "", kernel=kernel(tmp_path, "5.15.0-161-generic", os_release=UBUNTU_22_04))

    assert len(lines) == 1
    assert 'kernel["5.15.0-161-generic"]' in lines[0]


def write_proc(root, tasks):
    """Writes the tasks of a /proc: (pid, tid, comm, the cgroup file of the task)."""
    for pid, tid, comm, cgroup in tasks:
        task = root / str(pid) / "task" / str(tid)
        task.mkdir(parents=True)
        (task / "comm").write_text(comm + "\n")
        (task / "cgroup").write_text(cgroup.rstrip("\n") + "\n")

    return root


def vhost_metrics(tmp_path, proc, *args):
    lines = run(METRICS, tmp_path / "sys", *args, kernel={"PROC_PATH": proc.as_posix()})

    return [line for line in lines if line.startswith("ki_node_vhost_")]


def test_the_workers_of_both_kernels_are_counted_and_those_in_the_root_cgroup_are_outside(tmp_path):
    proc = write_proc(tmp_path / "proc", [
        (2, 2, "kthreadd", ROOT),
        (4100, 4100, "virt-launcher", POD),
        (4200, 4200, "qemu-kvm", POD),
        (4200, 4202, "CPU 0/KVM", POD),
        # From 6.4 a thread of the qemu, and in its cgroup
        (4200, 4201, "vhost-4200", POD),
        # Up to 5.15 a kernel thread of its own, left in the root cgroup
        (4300, 4300, "vhost-4200", ROOT),
        (4301, 4301, "vhost-4200", ROOT),
        # From 5.16 to 6.3 a kernel thread of its own, moved into the cgroup
        (4400, 4400, "vhost-4200", POD),
        # Not a vhost worker of the kernel
        (4500, 4500, "vhost-user-blk", ROOT),
    ])

    assert vhost_metrics(tmp_path, proc) == [
        "ki_node_vhost_workers 4",
        "ki_node_vhost_workers_outside_pod_cgroup 2",
    ]


def test_under_cgroup_v1_the_cpuset_hierarchy_decides(tmp_path):
    proc = write_proc(tmp_path / "proc", [
        (5000, 5000, "vhost-4200", "12:cpuset:/kubepods/podb/5e6f\n11:memory:/kubepods/podb/5e6f\n0::/\n"),
        (5001, 5001, "vhost-4200", "12:cpuset:/\n11:memory:/kubepods/podb/5e6f\n0::/kubepods/podb/5e6f\n"),
        (5002, 5002, "vhost-4200", "4:cpu,cpuset,cpuacct:/kubepods/podb/5e6f\n0::/\n"),
    ])

    assert vhost_metrics(tmp_path, proc) == [
        "ki_node_vhost_workers 3",
        "ki_node_vhost_workers_outside_pod_cgroup 1",
    ]


def test_a_node_with_no_virtual_machine_writes_zero_for_both(tmp_path):
    proc = write_proc(tmp_path / "proc", [
        (1, 1, "systemd", "0::/init.scope"),
        (2, 2, "kthreadd", ROOT),
    ])

    assert vhost_metrics(tmp_path, proc) == [
        "ki_node_vhost_workers 0",
        "ki_node_vhost_workers_outside_pod_cgroup 0",
    ]
    assert vhost_metrics(tmp_path, tmp_path / "no-proc") == [
        "ki_node_vhost_workers 0",
        "ki_node_vhost_workers_outside_pod_cgroup 0",
    ]


def test_the_metrics_file_holds_the_vhost_workers_too(tmp_path):
    proc = write_proc(tmp_path / "proc", [(4300, 4300, "vhost-4200", ROOT)])
    path = tmp_path / "metrics" / "kubelet-policy.prom"

    assert vhost_metrics(tmp_path, proc, "--metrics-path", path.as_posix()) == []

    text = path.read_text()
    assert "# TYPE ki_node_vhost_workers gauge\nki_node_vhost_workers 1\n" in text
    assert "ki_node_vhost_workers_outside_pod_cgroup 1\n" in text
