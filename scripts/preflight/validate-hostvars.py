#!/usr/bin/env python3
from __future__ import annotations

import ipaddress
import re
import sys
from ipaddress import IPv4Network, IPv4Address
from pathlib import Path, PurePosixPath
from typing import Dict, List, Any, Literal, Optional, Annotated, Union

import yaml
from pydantic import BaseModel, ValidationError, StringConstraints, ConfigDict, field_validator, Field, \
    PositiveInt, NonNegativeInt

FQDN_PATTERN = r"^((?!-)[A-Za-z0-9-]{1,63}(?<!-)\.)+[A-Za-z]{2,}$"
K8S_MINOR_VERSION_PATTERN = r"^[0-9]+\.[0-9]+$"
VALIDITY_PERIOD_PATTERN = r"^[0-9]+h$"
STORAGE_SIZE_PATTERN = r"^[0-9]+[EPTGMK]i$"
CPU_QUANTITY_PATTERN = r"^([0-9]+m|[0-9]+(\.[0-9]+)?)$"
EVICTION_THRESHOLD_PATTERN = r"^([0-9]+(\.[0-9]+)?%|[0-9]+[EPTGMK]i)$"
FILE_MODE_PATTERN = r"^0[0-7]{3}$"
PCI_DEVICE_ID_PATTERN = r"^[0-9a-fA-F]{4}:[0-9a-fA-F]{4}$"
KERNEL_MODULE_PATTERN = r"^[A-Za-z0-9_-]+$"
# A key names a file under /proc/sys, so an interface name is part of one
SYSCTL_KEY_PATTERN = r"^[A-Za-z0-9_][A-Za-z0-9_./-]*$"
# One line. The value is written into /etc/sysctl.d as the right hand side of a
# line, so one carrying a newline is a second setting in that file - a setting
# nothing on the way in ever looked at, and one the readback confirms happily
# because it reads the file back rather than the inventory. Everything a sysctl
# holds is one line: a number, several of them, or a word
SYSCTL_VALUE_PATTERN = r"^\S([^\n\r]*\S)?$"
# A key of iscsid.conf: dotted words, some of them indexed
# (node.conn[0].timeo.noop_out_interval)
ISCSI_SETTING_KEY_PATTERN = r"^[A-Za-z][A-Za-z0-9_]*(\[[0-9]+\])?(\.[A-Za-z][A-Za-z0-9_]*(\[[0-9]+\])?)*$"
# One line, for the reason a sysctl value is: it becomes the right hand side of
# a line of iscsid.conf, and a newline in it is a second setting nobody looked at
ISCSI_SETTING_VALUE_PATTERN = r"^\S([^\n\r]*\S)?$"
# A keyword of the defaults or the overrides section of multipath.conf
MULTIPATH_KEY_PATTERN = r"^[a-z][a-z0-9_]*$"
# What is written between a pair of quotes in multipath.conf: one line, and no
# quote of its own, which would end the value where it stands and leave the rest
# of it to be read as configuration
MULTIPATH_VALUE_PATTERN = r'^[^\n\r"]+$'
# An iana zone name: Area/Location, sometimes with a third part, and the few
# single word ones like UTC. The zone has to exist on the node as well, which
# only the node can say, so this is the shape and not the answer
TIMEZONE_PATTERN = r"^[A-Za-z][A-Za-z0-9_+-]*(/[A-Za-z0-9_+-]+){0,2}$"
CPU_SET_PATTERN = r"^[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*$"
# key or key=value, and nothing that would have to be quoted on a command line
KERNEL_CMDLINE_ARG_PATTERN = r"^[A-Za-z0-9_.-]+(=[^\s\"']+)?$"
# A volume of a pod is named with a dns 1123 label, which bounds its length at 63
DNS_1123_LABEL_PATTERN = r"[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?"
CONTROL_PLANE_ARG_NAME_PATTERN = r"[a-z0-9][a-z0-9-]*"
# What a variable holding the extra arguments or volumes of a control plane
# component is named, used to ask VarsModel which of its fields are those without
# the list of them being written out a second time
EXTRA_ARG_OR_VOLUME_VAR_PATTERN = re.compile(r"k8s_[a-z0-9_]+_extra_(args|volumes)")
# The name half of a label or a taint key, and the value of either. Both are what
# kubernetes calls a qualified name: 63 characters of alphanumerics, dashes,
# underscores and dots, starting and ending with an alphanumeric. A label value
# may also be empty, which is how a role style label is written
QUALIFIED_NAME_PATTERN = r"[A-Za-z0-9]([-A-Za-z0-9_.]{0,61}[A-Za-z0-9])?"
# The optional prefix half, before the slash. A dns subdomain, bounded at 253
DNS_1123_SUBDOMAIN_PATTERN = r"[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?"

# Labels kubelet sets on its own node and keeps setting. Written here they would
# be applied once and then overwritten the next time kubelet registers, which
# reads as a label that will not stick rather than as one that was refused
KUBELET_OWNED_LABEL_KEYS = frozenset({
    "kubernetes.io/hostname",
    "kubernetes.io/os",
    "kubernetes.io/arch",
    "beta.kubernetes.io/os",
    "beta.kubernetes.io/arch",
    "node.kubernetes.io/instance-type",
    "beta.kubernetes.io/instance-type",
})
KUBELET_OWNED_LABEL_PREFIXES = ("topology.kubernetes.io/", "failure-domain.beta.kubernetes.io/")

# The label the installer itself reads to find the control plane nodes
# (check-node-state.sh) and the taint kubeadm puts on them. Both have one owner
# already, and a second one writing them is a cluster whose control plane is
# schedulable or whose preflight counts the wrong nodes
KI_DECIDED_NODE_LABEL_KEYS = frozenset({
    "node-role.kubernetes.io/control-plane",
})
KI_DECIDED_NODE_TAINT_KEYS = frozenset({
    "node-role.kubernetes.io/control-plane",
})
# Taints kubelet and the node lifecycle controller set and clear themselves, to
# say that a node is not ready, unreachable or out of disk. Setting one by hand
# tells the cluster something about the node that is not true
KUBERNETES_OWNED_TAINT_PREFIX = "node.kubernetes.io/"

# The volumes kubeadm gives the control plane pods itself. It keys them by name
# and the last one in wins, so a volume declared under one of these does not add
# a mount, it takes the place of the one kubeadm meant to make: k8s-certs is
# /etc/kubernetes/pki, and an apiserver that lost it does not start. Read off the
# mounts kubeadm builds, so a kubeadm that grows one is a line to add here
KUBEADM_CONTROL_PLANE_VOLUME_NAMES = frozenset({
    "ca-certs",
    "etc-ca-certificates",
    "etc-pki",
    "flexvolume-dir",
    "k8s-certs",
    "kubeconfig",
    "usr-local-share-ca-certificates",
    "usr-share-ca-certificates",
})


# The kernel command line arguments the vfio-pci component derives from the
# devices a node is given and writes itself, on x86_64 and on aarch64. Named in
# kernel_cmdline_extra_args as well, they would have two writers
VFIO_PCI_OWNED_KERNEL_ARGS = frozenset({"intel_iommu", "amd_iommu", "iommu", "iommu.passthrough", "vfio-pci.ids"})


# A user name as useradd accepts one, with the trailing $ of a machine account
USER_NAME_PATTERN = r"^[a-z_]([a-z0-9_-]{0,31}|[a-z0-9_-]{0,30}\$)$"

# The kernel reads a hugepages= as belonging to the hugepagesz= before it, so a
# node asking for two page sizes repeats both names on purpose and the order of
# the list is what carries the meaning. Every other argument is taken once
POSITIONAL_KERNEL_ARGS = frozenset({"hugepagesz", "hugepages"})

# hugepages=<node>:<count>[,<node>:<count>], which allocates the pages of a size
# on named numa nodes rather than spread over all of them. Linux 5.16 added it
# (mm/hugetlb.c, "hugetlbfs: extend the definition of hugepages parameter to
# support node allocation", b5389086ad7b, 2021-11-06; the entry for hugepages=
# in Documentation/admin-guide/kernel-parameters.txt gains "Format: <integer> or
# (node format)" in v5.16 and has only the integer in v5.15). A kernel that does
# not know the form takes the whole argument as a bad number: the node boots
# with no pages of that size and nothing says why. So the form is refused on a
# kernel older than that, which is the 4.18 of rhel 8 and the 5.15 the ga kernel
# of ubuntu 22.04 is - the same release boots a 6.8 with the hwe kernel, which is
# why the kernel is read rather than the distribution. The one kernel older
# than 5.16 that does read it is the 5.14 of rhel 9, which carries it as a
# backport, and it is let through by name
HUGEPAGES_NODE_FORMAT_PATTERN = re.compile(r"^hugepages=[0-9]+:")
HUGEPAGES_NODE_FORMAT_KERNEL = (5, 16)


def kernel_reads_hugepages_node_format(node_os: dict) -> Optional[bool]:
    """Whether the kernel node_os describes reads hugepages=<node>:<count>.

    None when node_os carries no kernel version to decide by, which is a node
    the facts were not gathered from; nothing is refused on a guess
    """
    kernel_version = str(node_os.get("kernel_version") or "")
    if not re.match(r"^[0-9]+\.[0-9]+", kernel_version):
        return None

    major, minor = (int(part) for part in kernel_version.split(".")[:2])
    if (major, minor) >= HUGEPAGES_NODE_FORMAT_KERNEL:
        return True

    # The backport of rhel 9. rhel 10 is on 6.12 and is already past the line
    if node_os.get("distribution") == "rhel" and str(node_os.get("major_version")) == "9":
        return True

    return False

# Variables that describe the cluster rather than a node, and so may only be set
# in vars.yml. ki_var_classes covers both files, so a name in it is a name the
# inventory may carry too, and these are the ones where that would be accepted
# and then not mean anything
CLUSTER_WIDE_VARS = frozenset({"k8s_kube_proxy_enabled", "kubelet_server_tls_bootstrap",
                               "containerd_device_ownership_from_security_context"})


def main():
    hostvars = yaml.safe_load(sys.stdin)
    hostvars_errors: List[HostvarsError] = []

    check_type(hostvars_errors, hostvars)
    validate_var_classes(hostvars_errors, hostvars)
    validate_cluster_wide_vars(hostvars_errors, hostvars)
    validate_broken_node_group(hostvars_errors, hostvars)
    validate_control_node(hostvars_errors, hostvars)
    validate_ki_cp_ha_mode_vip(hostvars_errors, hostvars)
    validate_internal_network_extra_zone_mode(hostvars_errors, hostvars)
    validate_internal_network_subnets(hostvars_errors, hostvars)
    validate_k8s_subnets(hostvars_errors, hostvars)
    validate_kernel_cmdline_extra_args(hostvars_errors, hostvars)
    validate_node_kernel_config(hostvars_errors, hostvars)
    validate_node_storage(hostvars_errors, hostvars)
    validate_gpu_passthrough(hostvars_errors, hostvars)
    validate_k8s_node_metadata(hostvars_errors, hostvars)
    validate_kubelet_policy(hostvars_errors, hostvars)
    validate_kubelet_reservations(hostvars_errors, hostvars)
    validate_k8s_cp_components(hostvars_errors, hostvars)
    validate_control_plane_extra_args(hostvars_errors, hostvars)
    validate_control_plane_extra_volumes(hostvars_errors, hostvars)
    validate_k8s_cp_extra_files(hostvars_errors, hostvars)
    validate_k8s_minor_version(hostvars_errors, hostvars)

    if len(hostvars_errors) > 0:
        print("[ERROR] Invalid hostvars", file=sys.stderr)
        print_hostvars_errors(hostvars_errors)
        exit(1)

    exit(0)


def check_type(hostvars_errors: List[HostvarsError], hostvars):
    for ih in hostvars.keys():
        try:
            VarsModel.model_validate(hostvars[ih])
        except ValidationError as e:
            for error in e.errors():
                hostvars_errors.append(build_hostvars_error(ih, error))
        try:
            ConstantVarsModel.model_validate(hostvars[ih])
        except ValidationError as e:
            for error in e.errors():
                hostvars_errors.append(build_hostvars_error(ih, error))


def validate_var_classes(hostvars_errors: List[HostvarsError], hostvars):
    """Rejects a variable of vars.yml that no class covers.

    ki_var_classes says what changing a variable means, and update-cluster.yml has
    nothing to do with one that is not in it. Left unchecked, adding a variable
    and forgetting to classify it produces a variable that silently never gets
    applied to a cluster that already exists, which is found the hard way. The
    check runs here so that it is found by whoever adds it
    """
    lo_hostvars = hostvars["localhost"]
    var_classes = lo_hostvars.get("ki_var_classes")
    ansible_path = lo_hostvars.get("ki_opt_ansible_path")
    if not var_classes or not ansible_path:
        return

    classified = {name for names in var_classes.values() for name in names}
    removed = lo_hostvars.get("ki_removed_vars") or {}

    # The ansible_ names configure the connection rather than the cluster, and
    # nothing here applies them. vars.yml carries the user to log in as, and
    # inventory.yml carries that and the address and port of each node
    user_vars_path = Path(ansible_path) / "group_vars" / "all" / "vars.yml"
    for var_name, value in sorted(read_yaml_mapping(user_vars_path).items()):
        if var_name in classified or var_name.startswith("ansible_"):
            continue
        if var_name in removed:
            hostvars_errors.append(
                build_removed_error(var_name, value, "vars.yml", removed[var_name]))
            continue

        hostvars_errors.append(build_unclassified_error(var_name, value, "vars.yml"))

    # inventory.yml is read as a file too. hostvars carries hundreds of names
    # ansible itself defines, so what a node was actually given can only be seen
    # in the file it was given in
    inventory_path = Path(ansible_path) / "inventory.yml"
    for var_name, value in sorted(read_inventory_host_vars(inventory_path).items()):
        if var_name in classified or var_name.startswith("ansible_"):
            continue
        if var_name in removed:
            hostvars_errors.append(
                build_removed_error(var_name, value, "inventory.yml", removed[var_name]))
            continue

        hostvars_errors.append(build_unclassified_error(var_name, value, "inventory.yml"))


def validate_cluster_wide_vars(hostvars_errors: List[HostvarsError], hostvars):
    """Rejects a cluster wide variable that the inventory sets on a node.

    Some variables describe the cluster and not a node, and the difference is not
    visible where they are read: hostvars carries one value per node whether the
    value came from vars.yml or from that node's entry. So a value set on a node
    is taken, classified and applied, and then means whatever the code reading it
    happens to mean - for kubelet_server_tls_bootstrap, the cluster wide baseline
    a node patches is rendered from one node's variables, so the value of every
    other node is only as good as the merge that follows it, and the check that
    reports on this is told each node's own value and would leave out the ones
    that said no.

    Refused here rather than worked around there. The documentation already says
    where these belong and this is that sentence being enforced
    """
    lo_hostvars = hostvars["localhost"]
    ansible_path = lo_hostvars.get("ki_opt_ansible_path")
    if not ansible_path:
        return

    inventory_path = Path(ansible_path) / "inventory.yml"
    for var_name, value in sorted(read_inventory_host_vars(inventory_path).items()):
        if var_name not in CLUSTER_WIDE_VARS:
            continue

        hostvars_errors.append(HostvarsError(
            "localhost", (var_name,), str(value),
            f"Variable[\"{var_name}\"] of inventory.yml describes the cluster rather than"
            f" a node, so it is set once in vars.yml. Set per node it is taken and"
            f" applied and still does not mean what it says"))


def build_removed_error(var_name: str, value: Any, file_name: str, reason: str) -> HostvarsError:
    """The message for a variable this release took away.

    Refused rather than ignored, because a variable that is quietly dropped is a
    node built differently from what its inventory says and nothing to read that
    tells anyone. Refusing costs one line in a file and says what took its place
    """
    return HostvarsError(
        "localhost", (var_name,), str(value),
        f"Variable[\"{var_name}\"] of {file_name} was removed. {reason.strip()}")


def build_unclassified_error(var_name: str, value: Any, file_name: str) -> HostvarsError:
    return HostvarsError(
        "localhost", (var_name,), str(value),
        f"Variable[\"{var_name}\"] of {file_name} is in no class of variable"
        f"[\"ki_var_classes\"] of constant-vars.yml, so nothing knows what changing"
        f" it means. Put it in the class that says how it is applied")


def read_yaml_mapping(path: Path) -> dict:
    try:
        return yaml.safe_load(path.read_text()) or {}
    except OSError:
        return {}


def read_inventory_host_vars(path: Path) -> dict:
    """Every variable the inventory sets on a host, across all of its groups."""
    host_vars = {}
    for group in read_yaml_mapping(path).values():
        if not isinstance(group, dict):
            continue

        for node_vars in (group.get("hosts") or {}).values():
            if isinstance(node_vars, dict):
                host_vars.update(node_vars)

    return host_vars


def get_broken_node_ihs(hostvars) -> List[str]:
    """The nodes every play leaves out, because they can no longer be reached.

    They report nothing, so anything derived from what a node reports has no entry
    for them and the checks over those have to skip them
    """
    return hostvars["localhost"].get("groups", {}).get("broken_node", [])


def validate_broken_node_group(hostvars_errors: List[HostvarsError], hostvars):
    """Requires the inventory to declare the broken_node group.

    Every play excludes that group, and a pattern excluding a group that is not
    declared excludes nothing while looking like it does. An inventory kept across
    an upgrade predates the group, so the absence is reported rather than assumed
    to mean that no node is broken
    """
    if "broken_node" in hostvars["localhost"].get("groups", {}):
        control_node_ih = hostvars["localhost"].get("control_node_ih")
        if control_node_ih in get_broken_node_ihs(hostvars):
            error = HostvarsError("localhost",
                                  ("control_node_ih",),
                                  str(control_node_ih),
                                  f"Node[\"{control_node_ih}\"] is declared as the control node and as a"
                                  " broken node. The control node is the node the playbooks run from, so it"
                                  " can not be one of the nodes they leave out. Hand the control node over"
                                  " to another node of the ki_cp_node group first, by changing"
                                  " control_node_ih of inventory.yml on that node and running the playbooks"
                                  " from there")
            hostvars_errors.append(error)
        return

    error = HostvarsError("localhost",
                          ("groups", "broken_node"),
                          "None",
                          "Inventory does not declare the broken_node group. Every playbook"
                          " excludes it so that a node that can no longer be reached does not"
                          " stop the others from being worked on. Add it to inventory.yml:"
                          "\n\nbroken_node:\n  hosts: {}")
    hostvars_errors.append(error)


def validate_control_node(hostvars_errors: List[HostvarsError], hostvars):
    """Requires the control node to be a node of the ki_cp_node group.

    sync-ansible.yml keeps the ansible directory of every ki cp node the same as
    the one of the control node, so that losing the control node costs nothing
    more than running the playbooks from another one. That only holds while the
    control node is one of them, and while the inventory says which one it is
    """
    lo_hostvars = hostvars["localhost"]
    localhost_ih = lo_hostvars.get("localhost_ih")
    control_node_ih = lo_hostvars.get("control_node_ih")
    ki_cp_node_ihs = lo_hostvars.get("groups", {}).get("ki_cp_node", [])

    # An unset ansible variable can reach here either as None or as the string it
    # was templated into
    if localhost_ih is None or localhost_ih in ("", "None"):
        error = HostvarsError("localhost",
                              ("localhost_ih",),
                              str(localhost_ih),
                              "Control node must be one of the nodes of the inventory,"
                              " but no node has the hostname of the control node")
        hostvars_errors.append(error)
        return

    if localhost_ih not in ki_cp_node_ihs:
        error = HostvarsError("localhost",
                              ("localhost_ih",),
                              str(localhost_ih),
                              f"Control node is the node[\"{localhost_ih}\"], which is not in the ki_cp_node group."
                              " Control node must be a node of the ki_cp_node group")
        hostvars_errors.append(error)
        return

    # The bootstrap playbooks single out the control node by what the inventory
    # declares, since they run before there are any facts to derive it from.
    # check-control-node.yml compares that declaration against the hostname of the
    # node it names, and here it is compared against the node the hostnames
    # actually resolve to
    if control_node_ih != localhost_ih:
        error = HostvarsError("localhost",
                              ("control_node_ih",),
                              str(control_node_ih),
                              f"The inventory declares node[\"{control_node_ih}\"] as the control node,"
                              f" but the hostname of the control node is that of node[\"{localhost_ih}\"]."
                              " Point control_node_ih of inventory.yml at the node the playbooks are run from")
        hostvars_errors.append(error)
        return

    # Removing the node the playbook is running from would tear down the installer
    # underneath the run, so the removal is done from one of the other ki cp nodes
    if lo_hostvars.get("target_node_op") == "remove" and localhost_ih in (lo_hostvars.get("target_nodes") or []):
        error = HostvarsError("localhost",
                              ("target_nodes",),
                              str(localhost_ih),
                              f"Node[\"{localhost_ih}\"] is the control node and can not be removed from the"
                              " cluster. Run this from another node of the ki_cp_node group")
        hostvars_errors.append(error)


def validate_ki_cp_ha_mode_vip(hostvars_errors: List[HostvarsError], hostvars):
    lo_hostvars = hostvars["localhost"]
    ki_cp_ha_mode: bool = lo_hostvars["ki_cp_ha_mode"]
    ki_cp_ha_mode_vip = lo_hostvars["ki_cp_ha_mode_vip"]

    if ki_cp_ha_mode and ki_cp_ha_mode_vip is None:
        error = HostvarsError("localhost",
                              ("ki_cp_ha_mode_vip",),
                              str(ki_cp_ha_mode_vip),
                              "Variable[\"ki_cp_ha_mode_vip\"] must be set when value for variable[\"ki_cp_ha_mode\"] is true")
        hostvars_errors.append(error)

    # A carrier is how a vip reaches the network, and a cluster without one has
    # nothing for it to carry. Refused rather than ignored, because a site that
    # wrote aws-eni expects the address to move and would find out that it does
    # not the first time a ki cp node is lost
    ki_cp_ha_mode_vip_carrier = lo_hostvars.get("ki_cp_ha_mode_vip_carrier", "arp")
    if not ki_cp_ha_mode and ki_cp_ha_mode_vip_carrier != "arp":
        error = HostvarsError("localhost",
                              ("ki_cp_ha_mode_vip_carrier",),
                              str(ki_cp_ha_mode_vip_carrier),
                              "Variable[\"ki_cp_ha_mode_vip_carrier\"] can only be set when value for variable[\"ki_cp_ha_mode\"] is true. There is no vip to carry without it")
        hostvars_errors.append(error)


# rpz passes the names of the extra zone it does not list on to the upstream
# servers. Without upstream servers those names have nowhere to go, and a "*"
# lists every name, which is the zone taken whole again: both are what the mode
# is there to avoid, so both are refused rather than rendered
def validate_internal_network_extra_zone_mode(hostvars_errors: List[HostvarsError], hostvars):
    lo_hostvars = hostvars["localhost"]
    if lo_hostvars.get("internal_network_extra_zone_mode", "zone") != "rpz":
        return

    if not lo_hostvars.get("internal_network_extra_zone"):
        hostvars_errors.append(HostvarsError(
            "localhost", ("internal_network_extra_zone_mode",), "rpz",
            "Variable[\"internal_network_extra_zone_mode\"] is rpz and variable[\"internal_network_extra_zone\"] is not set. There is no zone to serve that way"))
        return

    if not lo_hostvars.get("ki_cp_dns_server_upstream_servers"):
        hostvars_errors.append(HostvarsError(
            "localhost", ("internal_network_extra_zone_mode",), "rpz",
            "Variable[\"internal_network_extra_zone_mode\"] is rpz and variable[\"ki_cp_dns_server_upstream_servers\"] is empty. rpz asks the upstream servers for every name of the zone it does not list"))

    for i, record in enumerate(lo_hostvars.get("internal_network_extra_zone_a_records") or []):
        if isinstance(record, dict) and record.get("name") == "*":
            hostvars_errors.append(HostvarsError(
                "localhost", ("internal_network_extra_zone_a_records", i, "name"), "*",
                "A record named \"*\" answers every name of the zone, which internal_network_extra_zone_mode rpz is there not to do. List the names of AIPub (aip, *.aip)"))
        if isinstance(record, dict) and str(record.get("name", "")).endswith("."):
            hostvars_errors.append(HostvarsError(
                "localhost", ("internal_network_extra_zone_a_records", i, "name"), record.get("name"),
                "A record name ending in \".\" is a name outside the zone, which internal_network_extra_zone_mode rpz can not answer. Give the name relative to the zone (aip, not aip.example.com.)"))


def validate_internal_network_subnets(hostvars_errors: List[HostvarsError], hostvars):
    lo_hostvars = hostvars["localhost"]
    internal_network_subnets: List[str] = lo_hostvars["internal_network_subnets"]
    ki_cp_ha_mode: bool = lo_hostvars["ki_cp_ha_mode"]
    ki_cp_ha_mode_vip = lo_hostvars["ki_cp_ha_mode_vip"]

    broken_node_ihs = get_broken_node_ihs(hostvars)
    ki_cp_nodes = [ih for ih in lo_hostvars["groups"]["ki_cp_node"] if ih not in broken_node_ihs]
    internal_network_hosts = lo_hostvars["internal_network_hosts"]

    for ih in internal_network_hosts:
        if len(internal_network_hosts[ih]["interfaces"]) <= 0:
            error = HostvarsError("localhost",
                                  ("internal_network_subnets",),
                                  str(internal_network_subnets),
                                  f"Node[\"{ih}\"] not belong to any of given internal_network_subnets")
            hostvars_errors.append(error)
    if len(hostvars_errors) > 0:
        return

    subnets = []
    for ki_cp_node in ki_cp_nodes:
        subnets.append(internal_network_hosts[ki_cp_node]["interfaces"][0]["subnet"])
    if len(set(subnets)) != 1:
        error = HostvarsError("localhost",
                              ("internal_network_subnets",),
                              str(internal_network_subnets),
                              "Nodes in ki_cp_node group must belong to same subnet")
        hostvars_errors.append(error)
    if ki_cp_ha_mode and len(set(subnets)) == 1:
        cidr = ipaddress.ip_network(subnets[0])
        ip = ipaddress.ip_address(ki_cp_ha_mode_vip)
        if not ip in cidr:
            error = HostvarsError("localhost",
                                  ("ki_cp_ha_mode_vip",),
                                  str(ki_cp_ha_mode_vip),
                                  "Value for variable[\"ki_cp_ha_mode_vip\"] must be ip address which belongs to a subnet of nodes in ki_cp_node group")
            hostvars_errors.append(error)


def validate_k8s_subnets(hostvars_errors: List[HostvarsError], hostvars):
    """Rejects pod and service subnets that overlap something else.

    Both are addresses kubernetes routes to inside the cluster, so anything a
    node also has to reach by the same address is unreachable from every pod on
    it. The internal subnets are the ones that matter here: they carry the
    apiserver, the etcd peers, the dns server and the registries, so an overlap
    there is a cluster that installs and then can not pull an image, and the
    failure names the registry rather than the subnet that swallowed it.

    Checked here rather than left to kubeadm, which takes an overlap happily and
    says nothing about it. Only what this installer knows about is covered: an
    address a workload has to reach outside the cluster is something the site
    knows and this file does not, so the same care belongs on any subnet a node
    routes to
    """
    lo_hostvars = hostvars["localhost"]

    try:
        pod_subnet = ipaddress.ip_network(lo_hostvars["k8s_pod_subnet"])
        service_subnet = ipaddress.ip_network(lo_hostvars["k8s_service_subnet"])
        internal_network_subnets = [ipaddress.ip_network(subnet)
                                    for subnet in lo_hostvars["internal_network_subnets"]]
    except (KeyError, ValueError):
        # check_type has already reported whatever is not an address here
        return

    if pod_subnet.overlaps(service_subnet):
        error = HostvarsError("localhost",
                              ("k8s_pod_subnet",),
                              str(pod_subnet),
                              f"Value for variable[\"k8s_pod_subnet\"] overlaps value for variable"
                              f"[\"k8s_service_subnet\"][{service_subnet}]. A pod and a service can not be"
                              " given the same address")
        hostvars_errors.append(error)

    for var_name, subnet in (("k8s_pod_subnet", pod_subnet), ("k8s_service_subnet", service_subnet)):
        for internal_network_subnet in internal_network_subnets:
            if not subnet.overlaps(internal_network_subnet):
                continue

            error = HostvarsError("localhost",
                                  (var_name,),
                                  str(subnet),
                                  f"Value for variable[\"{var_name}\"] overlaps a subnet of variable"
                                  f"[\"internal_network_subnets\"][{internal_network_subnet}]. The nodes,"
                                  " the load balancer, the dns server and the registries are reached at"
                                  " addresses of that subnet, and a pod can not reach an address the"
                                  " cluster routes to itself")
            hostvars_errors.append(error)


def validate_k8s_cp_extra_files(hostvars_errors: List[HostvarsError], hostvars):
    """Rejects a file that can not be placed, or a place it must not be put.

    The source is read on the control node while the playbooks run, so a name
    that is not there is a run that stops on the first control plane node it
    reaches, after that node has been taken out of its load balancers. Saying so
    here costs one stat call and happens before anything is touched.

    The destination is refused when it falls inside a tree kubeadm or this
    installer owns. A file written there is not configuration, it is two things
    writing to one path: kubeadm rewrites its own pki and manifests whenever it
    is asked to, and what this installer keeps under its own roots it also
    removes. The one that loses is whichever ran last, and nothing reports it
    """
    lo_hostvars = hostvars["localhost"]

    extra_files = lo_hostvars.get("k8s_cp_extra_files") or []
    files_path = lo_hostvars.get("ki_opt_ansible_files_path")

    # Trees that belong to kubeadm or to this installer, read from where they are
    # declared rather than written out again here
    owned_paths = [lo_hostvars[name] for name in ("k8s_pki_path",
                                                  "k8s_manifests_path",
                                                  "k8s_etcd_data_path",
                                                  "ki_etc_root_path",
                                                  "ki_opt_root_path",
                                                  "ki_var_root_path")
                   if lo_hostvars.get(name)]

    dests = [extra_file["dest"] for extra_file in extra_files
             if isinstance(extra_file, dict) and "dest" in extra_file]

    for dest in sorted({dest for dest in dests if dests.count(dest) > 1}):
        error = HostvarsError("localhost",
                              ("k8s_cp_extra_files",),
                              dest,
                              f"Variable[\"k8s_cp_extra_files\"] carries dest[{dest}] more than once."
                              " Two files can not be placed at one path")
        hostvars_errors.append(error)

    for extra_file in extra_files:
        if not isinstance(extra_file, dict):
            continue

        src = extra_file.get("src")
        if src and files_path:
            src_path = Path(files_path) / str(src)
            if not src_path.is_file():
                error = HostvarsError("localhost",
                                      ("k8s_cp_extra_files",),
                                      str(src),
                                      f"File[\"{src_path}\"] of the control node is not there."
                                      " src is a path under the files directory of this installer,"
                                      " and the file itself goes in that directory")
                hostvars_errors.append(error)

        dest = extra_file.get("dest")
        if not dest:
            continue

        for owned_path in owned_paths:
            if not is_within(str(dest), str(owned_path)):
                continue

            error = HostvarsError("localhost",
                                  ("k8s_cp_extra_files",),
                                  str(dest),
                                  f"Value dest[{dest}] is inside path[{owned_path}], which kubeadm or"
                                  " this installer writes and removes on its own. Put the file"
                                  " somewhere neither of them owns")
            hostvars_errors.append(error)


def is_within(path: str, parent: str) -> bool:
    """Whether a path is the given directory or sits under it."""
    path_parts = PurePosixPath(path).parts
    parent_parts = PurePosixPath(parent).parts

    return path_parts[: len(parent_parts)] == parent_parts


def validate_k8s_cp_components(hostvars_errors: List[HostvarsError], hostvars):
    """Rejects a control plane component this installer only half knows about.

    ki_k8s_cp_components of constant-vars.yml is the one table: the kubeadm
    configuration is rendered from it, the node scripts read it out of the vars
    file, and the checks here walk it. Three things can not be written into it
    and are declared beside what they belong to - the fields of VarsModel, the
    lines of vars.yml, and class["control_plane"] of ki_var_classes.

    Each of those disagreeing with the table is silent on its own. A variable in
    the table and not on the model is one nothing validates; on the model and not
    in the table is one nothing renders; in either and not in the class is one
    update-cluster.yml does not know how to apply. Saying so here is what makes
    the table worth having, since the alternative is the reader checking four
    files against each other
    """
    lo_hostvars = hostvars["localhost"]

    components = lo_hostvars.get("ki_k8s_cp_components")
    var_classes = lo_hostvars.get("ki_var_classes")
    if not components or not var_classes:
        return

    table_vars = set()
    for component in components:
        for key in ("args_var", "volumes_var"):
            var_name = component.get(key)
            # volumes_var is None for a component that takes no volumes
            if var_name:
                table_vars.add(var_name)

    model_vars = {name for name in VarsModel.model_fields
                  if EXTRA_ARG_OR_VOLUME_VAR_PATTERN.fullmatch(name)}
    class_vars = set(var_classes.get("control_plane") or [])

    for var_name in sorted(table_vars - model_vars):
        error = HostvarsError("localhost",
                              ("ki_k8s_cp_components",),
                              var_name,
                              f"Variable[\"{var_name}\"] is read by"
                              " variable[\"ki_k8s_cp_components\"] and is no field of"
                              " VarsModel, so nothing checks what is written in it")
        hostvars_errors.append(error)

    for var_name in sorted(model_vars - table_vars):
        error = HostvarsError("localhost",
                              ("ki_k8s_cp_components",),
                              var_name,
                              f"Variable[\"{var_name}\"] is a field of VarsModel and is in no"
                              " entry of variable[\"ki_k8s_cp_components\"], so nothing renders"
                              " it into the kubeadm configuration and no node script looks at it")
        hostvars_errors.append(error)

    for var_name in sorted(table_vars - class_vars):
        error = HostvarsError("localhost",
                              ("ki_var_classes", "control_plane"),
                              var_name,
                              f"Variable[\"{var_name}\"] is read by"
                              " variable[\"ki_k8s_cp_components\"] and is not in"
                              " class[\"control_plane\"], so update-cluster.yml does not know"
                              " that changing it is the manifests being written again")
        hostvars_errors.append(error)

    for var_name in sorted(class_vars - table_vars):
        error = HostvarsError("localhost",
                              ("ki_var_classes", "control_plane"),
                              var_name,
                              f"Variable[\"{var_name}\"] is in class[\"control_plane\"] and is"
                              " in no entry of variable[\"ki_k8s_cp_components\"]. A variable"
                              " applied by rewriting the manifests is one that table renders")
        hostvars_errors.append(error)


def validate_control_plane_extra_args(hostvars_errors: List[HostvarsError], hostvars):
    """Rejects an argument this installer decides for that component itself.

    kubeadm applies extraArgs over the arguments it builds and the later one of a
    name wins, so one of these is not an argument added, it is the installer being
    answered by the file it wrote. What that costs is different on each component,
    which is why the names are held per variable rather than in one list: the same
    word is installer decided on one of them and free on another.

    Here rather than on ExtraArgModel, which is one shape shared by every one of
    those variables and so can not know which one it is being read for
    """
    lo_hostvars = hostvars["localhost"]

    for component in lo_hostvars.get("ki_k8s_cp_components") or []:
        decided_names = component.get("ki_decided_args") or []
        if not decided_names:
            continue

        var_name = component["args_var"]
        reason = (component.get("ki_decided_reason") or "").strip()

        for extra_arg in lo_hostvars.get(var_name) or []:
            if not isinstance(extra_arg, dict):
                continue

            name = extra_arg.get("name")
            if name not in decided_names:
                continue

            error = HostvarsError("localhost",
                                  (var_name,),
                                  name,
                                  f"Variable[\"{var_name}\"] carries name[{name}], which is decided by"
                                  f" this installer and read back by it. {reason}")
            hostvars_errors.append(error)


def validate_control_plane_extra_volumes(hostvars_errors: List[HostvarsError], hostvars):
    """Rejects two volumes of one component that carry the same name.

    The name is the name of a volume of the static pod, so two of them is a
    manifest kubernetes refuses, and the manifest is written by kubeadm on a node
    that has just been taken out of the load balancer to restart the component.
    The node comes back without one, which is the most expensive place to find a
    duplicated word.

    Per variable rather than across them: two components may each mount the same
    directory under the same name, and they are different pods
    """
    lo_hostvars = hostvars["localhost"]

    for component in lo_hostvars.get("ki_k8s_cp_components") or []:
        var_name = component.get("volumes_var")
        # None is a component that takes no volumes, which is etcd
        if not var_name:
            continue

        names = [extra_volume["name"]
                 for extra_volume in lo_hostvars.get(var_name) or []
                 if isinstance(extra_volume, dict) and "name" in extra_volume]

        for name in sorted({name for name in names if names.count(name) > 1}):
            error = HostvarsError("localhost",
                                  (var_name,),
                                  name,
                                  f"Variable[\"{var_name}\"] carries name[{name}] more than"
                                  " once. A volume of a pod is named once")
            hostvars_errors.append(error)


def validate_k8s_minor_version(hostvars_errors: List[HostvarsError], hostvars):
    """Rejects a kubernetes minor that this release does not carry.

    The minor is the choice of whoever runs the cluster and the patch of it
    belongs to the release, so k8s_version is read out of the k8s_versions of
    release.yml rather than set anywhere. A minor that is no key there leaves
    k8s_version empty, and everything downstream would be building a cluster of
    no particular version: kubeadm asked for nothing, packages looked for under
    a bundle directory that does not exist. Saying which minors the release
    holds answers all of it at once
    """
    lo_hostvars = hostvars["localhost"]
    k8s_minor_version = lo_hostvars.get("k8s_minor_version")
    k8s_versions = lo_hostvars.get("ki_release_k8s_versions")
    # Nothing to say without the release metadata, which is read from the
    # installer directory of the control node and not from any of this
    if not k8s_versions:
        return

    # Not set is check_type's to report
    if k8s_minor_version is None:
        return

    carried = ", ".join(sorted(k8s_versions, reverse=True))
    release_version = lo_hostvars.get("ki_release_version")

    if k8s_minor_version in k8s_versions:
        # Carried but not described. The release author left a field out, and
        # every one of them is something a node is built or configured with
        entry = k8s_versions[k8s_minor_version] or {}
        missing = [f for f in ("kubernetes", "pause") if not entry.get(f)]
        if missing:
            hostvars_errors.append(HostvarsError(
                "localhost",
                ("k8s_minor_version",),
                str(k8s_minor_version),
                f"Release[\"{release_version}\"] carries kubernetes[\"{k8s_minor_version}\"] but says"
                f" nothing about its {' and '.join(missing)}. Every field of an entry of"
                f" k8s_versions in release.yml is something a node is built with, so the"
                f" release is incomplete rather than the cluster misconfigured"))
        return

    error = HostvarsError(
        "localhost",
        ("k8s_minor_version",),
        str(k8s_minor_version),
        f"Release[\"{release_version}\"] does not carry"
        f" kubernetes[\"{k8s_minor_version}\"]. It carries {carried}")
    hostvars_errors.append(error)


def validate_kernel_cmdline_extra_args(hostvars_errors: List[HostvarsError], hostvars):
    """Rejects kernel command line arguments that have an owner already.

    The iommu arguments and the ids vfio-pci is told to claim are derived from
    the devices named in the inventory, and the vfio-pci component writes them
    into a file of its own. Given here as well they would be written twice, by
    two components that each take away what they put there, and which of the two
    a node ends up booting with would follow from the order they ran in.

    The same name twice is refused for the reason the kernel gives it: the last
    one wins silently, so one of the two lines does nothing. The hugepages pair
    is the exception the kernel itself makes - a hugepages= belongs to the
    hugepagesz= before it, so repeating both is how a node is given two page
    sizes, and setup-kernel-args.sh hands the whole list to grubby in one call
    so that rhel8 keeps the repetition too.

    The per numa node form of hugepages= is refused on a kernel that predates the
    form (see HUGEPAGES_NODE_FORMAT_PATTERN). Which kernel a node runs is read
    off node_os, which gather-facts.yml asks every node for, the way the node
    scripts ask get-os-info.sh for themselves
    """
    for ih in sorted(hostvars):
        if ih == "localhost":
            continue

        extra_args = [arg for arg in (hostvars[ih].get("kernel_cmdline_extra_args") or [])
                      if isinstance(arg, str)]
        names = [arg.split("=")[0] for arg in extra_args]

        node_os = hostvars[ih].get("node_os") or {}
        if kernel_reads_hugepages_node_format(node_os) is False:
            for arg in extra_args:
                if not HUGEPAGES_NODE_FORMAT_PATTERN.match(arg):
                    continue

                error = HostvarsError(ih,
                                      ("kernel_cmdline_extra_args",),
                                      str(arg),
                                      f"Variable[\"kernel_cmdline_extra_args\"] carries argument[{arg}] in the"
                                      f" per numa node form, which linux 5.16 added and the"
                                      f" {node_os.get('kernel_version')} kernel this node runs does not read:"
                                      " the node would boot with no pages of that size. Give this node one"
                                      " count, which the kernel spreads over its numa nodes")
                hostvars_errors.append(error)

        for arg, name in zip(extra_args, names):
            if name not in VFIO_PCI_OWNED_KERNEL_ARGS:
                continue

            error = HostvarsError(ih,
                                  ("kernel_cmdline_extra_args",),
                                  str(arg),
                                  f"Variable[\"kernel_cmdline_extra_args\"] carries argument[{name}], which"
                                  " the vfio-pci configuration of a node derives from the devices it is"
                                  " given and writes itself. Name the devices in variable"
                                  "[\"vfio_pci_device_ids\"] instead")
            hostvars_errors.append(error)

        for name in sorted({name for name in names
                            if names.count(name) > 1
                            and name not in POSITIONAL_KERNEL_ARGS}):
            error = HostvarsError(ih,
                                  ("kernel_cmdline_extra_args",),
                                  name,
                                  f"Variable[\"kernel_cmdline_extra_args\"] carries argument[{name}] more"
                                  " than once. The kernel takes the last one and the others do nothing")
            hostvars_errors.append(error)


# What configure-linux.sh writes for kubernetes. Its k8s.conf sorts after the
# 99-ki-sysctl.conf a node's own sysctls go into, so it is read last and wins a
# key they both set, and a module loaded twice is a second owner for nothing.
# Both are declared in one place and refused in the other
KI_OWNED_KERNEL_MODULES = {
    "br_netfilter",
    "overlay",
}
KI_OWNED_SYSCTLS = {
    "fs.inotify.max_user_instances",
    "fs.inotify.max_user_watches",
    "net.bridge.bridge-nf-call-ip6tables",
    "net.bridge.bridge-nf-call-iptables",
    "net.ipv4.ip_forward",
}


def validate_node_kernel_config(hostvars_errors: List[HostvarsError], hostvars):
    """Rejects a kernel module or a sysctl this installer already owns.

    Kubernetes needs the ones listed above to hold the values the node setup
    gives them. A key set in both files does not fight: /etc/sysctl.d is read in
    file name order and k8s.conf sorts last, so the node keeps what the node
    setup wrote and drops what the inventory asked for, with nothing anywhere
    saying it did. Saying no here is cheaper than the afternoon spent on a node
    that is holding a value nobody wrote
    """
    for ih in sorted(hostvars):
        if ih == "localhost":
            continue

        node_hostvars = hostvars[ih]

        for kernel_module in node_hostvars.get("kernel_modules_extra") or []:
            if module_name_of(kernel_module) not in KI_OWNED_KERNEL_MODULES:
                continue

            error = HostvarsError(ih,
                                  ("kernel_modules_extra",),
                                  str(kernel_module),
                                  f"Variable[\"kernel_modules_extra\"] names kernelModule[{kernel_module}],"
                                  " which this installer already loads for kubernetes. Take it out")
            hostvars_errors.append(error)

        for key in node_hostvars.get("sysctl_extra") or {}:
            if sysctl_key_of(key) not in KI_OWNED_SYSCTLS:
                continue

            error = HostvarsError(ih,
                                  ("sysctl_extra",),
                                  str(key),
                                  f"Variable[\"sysctl_extra\"] names sysctl[{key}], which this installer"
                                  " already sets for kubernetes. Two files setting one key leave the value to"
                                  " whichever of them /etc/sysctl.d reads last. Take it out")
            hostvars_errors.append(error)


def module_name_of(name) -> str:
    """The name of a kernel module as modprobe reads it.

    modprobe takes "-" and "_" for the same character, so br-netfilter and
    br_netfilter are one module. Comparing the two spellings as written would
    refuse one of them and let the other through to load a second time what the
    node setup already loads
    """
    return str(name).replace("-", "_")


def sysctl_key_of(key) -> str:
    """The dotted spelling of a sysctl key.

    A key names a file under /proc/sys and sysctl takes either separator for it,
    so net/ipv4/ip_forward and net.ipv4.ip_forward are one setting. Comparing the
    two as written would let the slash spelling past the check that exists to
    keep one owner per key
    """
    return str(key).replace("/", ".")


def validate_node_storage(hostvars_errors: List[HostvarsError], hostvars):
    """Rejects a node told to run multipath and given nothing to bring together.

    The multipath.conf this installer writes excludes every device and excepts
    the ones multipath_devices names. With none named it excludes every device
    and excepts nothing, which is a daemon that is running, a variable that says
    multipath is on, and a lun that arrives as two unrelated disks all the same.
    Nothing on the node would say so until a path went and the volume went with
    it.

    Whether the devices named are the ones the storage of the site presents is
    not checked here. That needs a lun, and the place it shows is the map
    multipath does or does not make of it
    """
    for ih in sorted(hostvars):
        if ih == "localhost":
            continue

        node_hostvars = hostvars[ih]
        if not node_hostvars.get("multipath_enabled"):
            continue
        if node_hostvars.get("multipath_devices"):
            continue

        error = HostvarsError(ih,
                              ("multipath_enabled",),
                              str(node_hostvars["multipath_enabled"]),
                              "Variable[\"multipath_enabled\"] is true on a node whose variable"
                              "[\"multipath_devices\"] is empty. The configuration written for that node"
                              " excludes every device it is not told of, so name the vendor and the"
                              " product of the devices to bring together or set this false")
        hostvars_errors.append(error)


def validate_gpu_passthrough(hostvars_errors: List[HostvarsError], hostvars):
    """Rejects a node told to hand over every gpu and given no device to hand.

    gpu_passthrough says the driver of the vendor is left with no card on this
    node, which is a thing the machine can not be asked and so is declared. What
    carries it out is vfio_pci_device_ids, and without one the declaration
    describes a node that nothing was done to: the gpus stay where they were and
    anything reading the variable afterwards is reading a wish.

    Whether the ids actually cover every gpu of the node is not checked here.
    That needs the node, and setup-vfio-pci.sh checks it there against the
    display devices it finds
    """
    for ih in sorted(hostvars):
        if ih == "localhost":
            continue

        node_hostvars = hostvars[ih]
        if not node_hostvars.get("gpu_passthrough"):
            continue
        if node_hostvars.get("vfio_pci_device_ids"):
            continue

        error = HostvarsError(ih,
                              ("gpu_passthrough",),
                              str(node_hostvars["gpu_passthrough"]),
                              "Variable[\"gpu_passthrough\"] is true on a node whose variable"
                              "[\"vfio_pci_device_ids\"] is empty. Nothing binds the gpus of that node,"
                              " so name them there or set this false")
        hostvars_errors.append(error)


def validate_k8s_node_metadata(hostvars_errors: List[HostvarsError], hostvars):
    """Rejects labels and taints that can not be put on a node, or not by this.

    The syntax half is what the apiserver would refuse anyway, and it is refused
    here instead so that it is refused before a node is touched rather than by
    the kubectl of a play that is already half way through the cluster.

    The ownership half is the one that matters. A label kubelet sets itself is
    overwritten the next time kubelet registers, so writing it here produces a
    label that does not stick and nothing says why. The control plane label is
    read by check-node-state.sh to find the control plane nodes, and the control
    plane taint is added by the kubeadm configuration this installer renders, so
    a second writer of either is a cluster that disagrees with itself
    """
    for ih in sorted(hostvars):
        if ih == "localhost":
            continue

        node_hostvars = hostvars[ih]
        labels = node_hostvars.get("k8s_node_labels") or {}
        taints = node_hostvars.get("k8s_node_taints") or []

        if not labels and not taints:
            continue

        if ih not in (hostvars["localhost"].get("groups", {}).get("k8s_node") or []):
            error = HostvarsError(ih,
                                  ("k8s_node_labels",),
                                  str(labels or taints),
                                  "Node is not in the k8s_node group, so it has no node object of the"
                                  " cluster to put a label or a taint on")
            hostvars_errors.append(error)
            continue

        for key, value in sorted(labels.items()):
            validate_node_key(hostvars_errors, ih, "k8s_node_labels", key)
            if not re.fullmatch(QUALIFIED_NAME_PATTERN, str(value)) and str(value) != "":
                error = HostvarsError(ih,
                                      ("k8s_node_labels", key),
                                      str(value),
                                      "Value of a label is 63 characters of alphanumerics, dashes,"
                                      " underscores and dots beginning and ending with an alphanumeric,"
                                      " or empty")
                hostvars_errors.append(error)

            if key in KUBELET_OWNED_LABEL_KEYS or key.startswith(KUBELET_OWNED_LABEL_PREFIXES):
                error = HostvarsError(ih,
                                      ("k8s_node_labels", key),
                                      str(value),
                                      f"Label[{key}] is set by kubelet itself and would be overwritten"
                                      " the next time this node registers")
                hostvars_errors.append(error)

            if key in KI_DECIDED_NODE_LABEL_KEYS:
                error = HostvarsError(ih,
                                      ("k8s_node_labels", key),
                                      str(value),
                                      f"Label[{key}] is what the installer reads to find the control"
                                      " plane nodes. Whether a node is one is k8s_cp of inventory.yml")
                hostvars_errors.append(error)

            if key == hostvars["localhost"].get("ki_cp_node_label_key"):
                error = HostvarsError(ih,
                                      ("k8s_node_labels", key),
                                      str(value),
                                      f"Label[{key}] is put on the nodes of the ki_cp_node group by the"
                                      " installer. Whether a node is one is inventory.yml")
                hostvars_errors.append(error)

        seen = set()
        for taint in taints:
            if not isinstance(taint, dict) or "key" not in taint:
                continue

            key = taint["key"]
            validate_node_key(hostvars_errors, ih, "k8s_node_taints", key)

            if key in KI_DECIDED_NODE_TAINT_KEYS:
                error = HostvarsError(ih,
                                      ("k8s_node_taints", key),
                                      str(taint),
                                      f"Taint[{key}] is added by the kubeadm configuration of a control"
                                      " plane node. Whether a node is one is k8s_cp of inventory.yml")
                hostvars_errors.append(error)

            value = taint.get("value")
            if value is not None and value != "" and not re.fullmatch(QUALIFIED_NAME_PATTERN, str(value)):
                error = HostvarsError(ih,
                                      ("k8s_node_taints", key),
                                      str(value),
                                      "Value of a taint is 63 characters of alphanumerics, dashes,"
                                      " underscores and dots beginning and ending with an alphanumeric,"
                                      " or left out")
                hostvars_errors.append(error)

            if key.startswith(KUBERNETES_OWNED_TAINT_PREFIX):
                error = HostvarsError(ih,
                                      ("k8s_node_taints", key),
                                      str(taint),
                                      f"Taint[{key}] is set and cleared by kubernetes itself to say what"
                                      " state a node is in")
                hostvars_errors.append(error)

            identity = (key, taint.get("effect"))
            if identity in seen:
                error = HostvarsError(ih,
                                      ("k8s_node_taints", key),
                                      str(taint),
                                      f"Taint[{key}] is given twice with effect[{taint.get('effect')}]."
                                      " A node holds one taint per key and effect")
                hostvars_errors.append(error)
            seen.add(identity)


def validate_node_key(hostvars_errors: List[HostvarsError], ih: str, var_name: str, key: str):
    """Rejects a label or taint key that is not a key.

    An optional dns subdomain prefix, a slash, and a qualified name
    """
    prefix, _, name = str(key).rpartition("/")
    if re.fullmatch(QUALIFIED_NAME_PATTERN, name) and (
            not prefix or re.fullmatch(DNS_1123_SUBDOMAIN_PATTERN, prefix)):
        return

    error = HostvarsError(ih,
                          (var_name, str(key)),
                          str(key),
                          "Key is an optional dns subdomain prefix and a slash, followed by 63"
                          " characters of alphanumerics, dashes, underscores and dots beginning and"
                          " ending with an alphanumeric")
    hostvars_errors.append(error)


def validate_kubelet_policy(hostvars_errors: List[HostvarsError], hostvars):
    """Rejects kubelet policy settings where one instruction cancels another.

    reservedSystemCPUs names the cpus kept for the system and
    kubelet_system_reserved_cpu counts them. kubelet does not refuse the pair, it
    overwrites: measured on 1.36, it logs "Option --reserved-cpus is specified,
    it will overwrite the cpu setting in KubeReserved and SystemReserved" and
    takes the count from the named set. Nothing breaks, and the value somebody
    wrote is silently not the one in force, which is worth refusing rather than
    leaving to whoever reads the file next.

    The calculated cpu reservation is left alone, and is not this check's
    business: it is there on every node, kubelet overwrites it the same way, and
    taking it out would not reach a node anyway - a node merges its patch onto
    the cluster baseline, and a merge does not remove a key.

    full-pcpus-only is an option of the static policy, so with the policy at none
    there is no allocation for it to be an option of, and the topology scope is
    the scope of an alignment, so with the topology policy at none there is no
    alignment for it to be the scope of. Both are values the template drops on
    the floor, which is the same silence reservedSystemCPUs is refused for
    """
    for ih in sorted(hostvars):
        if ih == "localhost":
            continue

        node_hostvars = hostvars[ih]
        reserved_system_cpus = node_hostvars.get("kubelet_reserved_system_cpus")

        if reserved_system_cpus:
            for var_name in ("kubelet_system_reserved_cpu", "kubelet_kube_reserved_cpu"):
                if node_hostvars.get(var_name) is None:
                    continue

                error = HostvarsError(ih,
                                      ("kubelet_reserved_system_cpus",),
                                      str(reserved_system_cpus),
                                      f"Variable[\"kubelet_reserved_system_cpus\"] is set on a node that also"
                                      f" sets variable[\"{var_name}\"]. kubelet overwrites the cpu it keeps for"
                                      " the system with the count of the named set, so one of the two does nothing")
                hostvars_errors.append(error)

        scope = node_hostvars.get("kubelet_topology_manager_scope")
        if scope is not None and scope != "container"                 and node_hostvars.get("kubelet_topology_manager_policy") == "none":
            error = HostvarsError(ih,
                                  ("kubelet_topology_manager_scope",),
                                  str(scope),
                                  "Variable[\"kubelet_topology_manager_scope\"] is set on a node whose variable"
                                  "[\"kubelet_topology_manager_policy\"] is none. There is no alignment for it to"
                                  " be the scope of, so the value does nothing")
            hostvars_errors.append(error)

        if (node_hostvars.get("kubelet_cpu_manager_full_pcpus_only")
                and node_hostvars.get("kubelet_cpu_manager_policy") != "static"):
            error = HostvarsError(ih,
                                  ("kubelet_cpu_manager_full_pcpus_only",),
                                  "True",
                                  "Variable[\"kubelet_cpu_manager_full_pcpus_only\"] is an option of the static"
                                  " cpu manager policy, and variable[\"kubelet_cpu_manager_policy\"] of this node"
                                  " is not static, so there is no exclusive allocation for it to be an option of")
            hostvars_errors.append(error)

        if node_hostvars.get("kubelet_memory_manager_policy") != "static":
            continue

        if node_hostvars.get("kubelet_topology_manager_policy") == "none":
            error = HostvarsError(ih,
                                  ("kubelet_memory_manager_policy",),
                                  "static",
                                  "Variable[\"kubelet_memory_manager_policy\"] is static on a node whose variable"
                                  "[\"kubelet_topology_manager_policy\"] is none. There is no alignment for its"
                                  " numa hint to go into, so the memory is pinned to nothing in particular")
            hostvars_errors.append(error)

        memory_available = node_hostvars.get("kubelet_eviction_hard_memory_available")
        if memory_available is not None and str(memory_available).endswith("%"):
            error = HostvarsError(ih,
                                  ("kubelet_eviction_hard_memory_available",),
                                  str(memory_available),
                                  "Variable[\"kubelet_eviction_hard_memory_available\"] is a percentage on a node"
                                  " whose variable[\"kubelet_memory_manager_policy\"] is static. kubelet wants the"
                                  " memory that policy reserves written per numa node to the byte, and a percentage"
                                  " is resolved against a capacity only kubelet measures. Give it a quantity")
            hostvars_errors.append(error)


def validate_kubelet_reservations(hostvars_errors: List[HostvarsError], hostvars):
    """Validates the values calculated by create-kubelet-reservations.py.

    A wrong value here makes kubelet fail to start, which is hard to diagnose
    afterwards, so it is caught before kubeadm is run.

    On a node running the static memory manager policy the memory reserved per
    numa node has to add up to exactly systemReserved.memory + kubeReserved.memory
    + evictionHard["memory.available"], or kubelet refuses to start saying the
    reserved memory and the node allocatable reservation differ. The script
    derives the list from those three, so the sum holds by construction, and this
    is what catches the day it stops holding - an override applied after the
    list was built, a unit the parser rounds - before a node is given the file
    """
    broken_node_ihs = get_broken_node_ihs(hostvars)

    for ih in hostvars.keys():
        if ih == "localhost":
            continue

        if ih in broken_node_ihs:
            continue

        if "kubelet_reservations" not in hostvars[ih]:
            error = HostvarsError(ih,
                                  ("kubelet_reservations",),
                                  "None",
                                  "Variable[\"kubelet_reservations\"] not set. it must be gathered by gather-facts")
            hostvars_errors.append(error)
            continue

        reservations = hostvars[ih]["kubelet_reservations"]
        try:
            KubeletReservationsModel.model_validate(reservations)
        except ValidationError as e:
            for error in e.errors():
                hostvars_errors.append(build_hostvars_error(ih, error))
            continue

        validate_reserved_memory_sum(hostvars_errors, ih, hostvars[ih], reservations)


def validate_reserved_memory_sum(hostvars_errors: List[HostvarsError], ih: str, node_hostvars: dict,
                                 reservations: dict):
    """The equality kubelet checks at startup, checked here first."""
    reserved_memory = reservations.get("reserved_memory")
    is_static = node_hostvars.get("kubelet_memory_manager_policy") == "static"

    if reserved_memory is None:
        if is_static:
            error = HostvarsError(ih,
                                  ("kubelet_reservations", "reserved_memory"),
                                  "None",
                                  "Variable[\"kubelet_reservations\"] carries no reserved_memory on a node whose"
                                  " variable[\"kubelet_memory_manager_policy\"] is static. it must be gathered by"
                                  " gather-facts")
            hostvars_errors.append(error)
        return

    memory_available = reservations["eviction_hard"]["memory.available"]
    if str(memory_available).endswith("%"):
        # validate_kubelet_policy has already said why a percentage is refused
        # here, and a sum can not be checked against it
        return

    expected = (bytes_of_quantity(reservations["system_reserved"]["memory"])
                + bytes_of_quantity(reservations["kube_reserved"]["memory"])
                + bytes_of_quantity(memory_available))
    actual = sum(bytes_of_quantity(entry["limits"]["memory"]) for entry in reserved_memory)

    if actual == expected:
        return

    error = HostvarsError(ih,
                          ("kubelet_reservations", "reserved_memory"),
                          str(reserved_memory),
                          f"Variable[\"kubelet_reservations\"] reserves {actual} bytes of memory over its numa"
                          f" nodes and {expected} bytes in systemReserved, kubeReserved and memory.available"
                          " together. kubelet refuses the static memory manager policy unless the two are"
                          " equal")
    hostvars_errors.append(error)


BINARY_SUFFIX_BYTES = {"Ki": 1024, "Mi": 1024 ** 2, "Gi": 1024 ** 3, "Ti": 1024 ** 4, "Pi": 1024 ** 5,
                       "Ei": 1024 ** 6}


def bytes_of_quantity(quantity) -> int:
    """A binary quantity as kubelet reads one, 1331Mi or 2Gi, in bytes.

    Only the binary suffixes, because that is all the patterns above let through
    for a memory value, and only whole numbers for the same reason
    """
    text = str(quantity)
    for suffix, factor in BINARY_SUFFIX_BYTES.items():
        if text.endswith(suffix):
            return int(text[: -len(suffix)]) * factor

    return int(text)


def print_hostvars_errors(errors: List[HostvarsError]):
    for idx, error in enumerate(errors):
        print(f"Error {idx + 1}:", file=sys.stderr)
        print(f"  ih: {error.ih}", file=sys.stderr)
        location_str = " / ".join(map(lambda e: str(e), error.location))
        print(f"  location: {location_str}", file=sys.stderr)
        print(f"  input: {error.input}", file=sys.stderr)
        print(f"  msg: {error.msg}", file=sys.stderr)


def build_hostvars_error(ih, error) -> HostvarsError:
    # The input of a missing field is the whole model, which is every variable of
    # the node and the secrets among them, when all there is to say is that the
    # line is not there
    if error['type'] == 'missing':
        return HostvarsError(ih, error['loc'], None, error['msg'])
    return HostvarsError(ih, error['loc'], error['input'], error['msg'])


class VarsModel(BaseModel):
    @field_validator(
        "ki_var_root_path",
        "docker_root_path")
    @classmethod
    def must_be_absolute(cls, path: PurePosixPath) -> PurePosixPath:
        if not path.is_absolute():
            raise ValueError("path must be absolute")
        return path

    @field_validator("ephemeral_storage_device", "ephemeral_storage_path")
    @classmethod
    def must_be_absolute_when_set(cls, path: Optional[PurePosixPath]) -> Optional[PurePosixPath]:
        if path is not None and not path.is_absolute():
            raise ValueError("path must be absolute")
        return path

    model_config = ConfigDict(regex_engine='python-re')

    ki_var_root_path: PurePosixPath
    docker_root_path: PurePosixPath

    # None means the node keeps its ephemeral storage on the root filesystem
    ephemeral_storage_device: Optional[PurePosixPath] = None
    # A directory in place of the device. What the directory has to be is asked
    # on the node by setup-ephemeral-storage.sh, which runs before this does
    ephemeral_storage_path: Optional[PurePosixPath] = None

    # On the field rather than on the model, so that what the report quotes is
    # this one path and not every variable of the node
    @field_validator("ephemeral_storage_path")
    @classmethod
    def one_place_for_the_ephemeral_storage(cls, path: Optional[PurePosixPath], info) -> Optional[PurePosixPath]:
        if path is not None and info.data.get("ephemeral_storage_device") is not None:
            raise ValueError("ephemeral_storage_device is set as well. A node is given one of them")
        return path

    # A reset removes docker_root_path whole and the services of the installer
    # remove their directories of ki_var_root_path, which is after the reset of
    # the ephemeral storage has emptied its three subdirectories and left the
    # rest of the directory for the site to keep
    @field_validator("ephemeral_storage_path")
    @classmethod
    def outside_what_a_reset_removes(cls, path: Optional[PurePosixPath], info) -> Optional[PurePosixPath]:
        if path is None:
            return path
        for name in ("ki_var_root_path", "docker_root_path"):
            root = info.data.get(name)
            if root is not None and (path == root or root in path.parents):
                raise ValueError(f"path is inside {name}[\"{root}\"], which a reset removes")
        return path

    internal_network_subnets: list[IPv4Network]

    internal_network_extra_zone: Optional[
        Annotated[str, StringConstraints(pattern=FQDN_PATTERN)]] = None
    internal_network_extra_zone_a_records: Optional[List[ARecordModel]] = None
    # Defaulted here as well as in constant-vars.yml, for the vars files of the
    # tests that predate the line
    internal_network_extra_zone_mode: Literal["zone", "rpz"] = "zone"

    ki_cp_ha_mode: bool
    ki_cp_ha_mode_vip: Optional[IPv4Address] = None
    # Who tells the network where the vip is: the node itself with gratuitous
    # arp, or the ec2 api moving it between network interfaces. Defaulted here
    # as well as in constant-vars.yml, for the vars files of the tests that
    # predate the line
    ki_cp_ha_mode_vip_carrier: Literal["arp", "aws-eni"] = "arp"
    # None takes the zone of the node the service runs on
    ki_cp_service_timezone: Optional[
        Annotated[str, StringConstraints(pattern=TIMEZONE_PATTERN)]] = None
    ki_cp_dns_dnssec_validation: bool
    ki_cp_dns_server_upstream_servers: List[IPv4Address]
    ki_cp_ntp_server_upstream_servers: List[
        Annotated[
            Union[
                IPv4Address,
                Annotated[str, StringConstraints(pattern=FQDN_PATTERN)]
            ],
            Field(union_mode='left_to_right')
        ]
    ]
    ki_cp_ntp_server_local_fallback: bool

    k8s_pod_subnet: IPv4Network
    k8s_service_subnet: IPv4Network
    # Cluster wide: the ClusterConfiguration it is rendered into is the one of
    # the node that ran kubeadm init. validate_cluster_wide_vars keeps it out of
    # inventory.yml
    k8s_kube_proxy_enabled: bool
    k8s_minor_version: Annotated[str, StringConstraints(pattern=K8S_MINOR_VERSION_PATTERN)]
    k8s_certificate_validity_period: Annotated[str, StringConstraints(pattern=VALIDITY_PERIOD_PATTERN)]

    # What a node has to have before a playbook starts working on it. Present on
    # a cluster whose vars.yml predates them because constant-vars.yml carries
    # the same values as fallbacks.
    #
    # None is what turns a check off, which a site needs a way to say. The disk
    # can be answered by clearing space, but a node with no time source at all
    # can not be answered at any threshold: without this, an air-gapped site that
    # runs no ntp would take an installer upgrade and find add-node and
    # upgrade-cluster refused with nothing it could set to let them through.
    # check-node-state.sh already asks nothing it has no threshold for
    ki_preflight_disk_free_min: Optional[
        Annotated[str, StringConstraints(pattern=STORAGE_SIZE_PATTERN)]] = None
    ki_preflight_disk_free_percent_min: Optional[int] = Field(default=None, ge=0, le=100)
    ki_preflight_clock_offset_max_seconds: Optional[int] = Field(default=None, ge=0)

    # What is added to the control plane components of every control plane node,
    # one pair of fields each. Empty leaves a component as kubeadm builds it.
    #
    # Which components there are and which of them takes volumes is
    # ki_k8s_cp_components of constant-vars.yml. These are declared here as well
    # because a pydantic model has to name its fields, and
    # validate_k8s_cp_components checks the two against each other so that the
    # second copy can not quietly disagree with the first
    k8s_apiserver_extra_args: List[ExtraArgModel]
    k8s_apiserver_extra_volumes: List[ExtraVolumeModel]
    k8s_controller_manager_extra_args: List[ExtraArgModel]
    k8s_controller_manager_extra_volumes: List[ExtraVolumeModel]
    k8s_scheduler_extra_args: List[ExtraArgModel]
    k8s_scheduler_extra_volumes: List[ExtraVolumeModel]
    # Arguments and no volumes, which is what volumes_var being null says about
    # etcd in that table
    k8s_etcd_extra_args: List[ExtraArgModel]

    # The files placed on every control plane node for those volumes to carry
    k8s_cp_extra_files: List[CpExtraFileModel]

    # Explicit overrides. None means the value is calculated from the resources
    # of the node by create-kubelet-reservations.py
    kubelet_system_reserved_cpu: Optional[
        Annotated[str, StringConstraints(pattern=CPU_QUANTITY_PATTERN)]] = None
    kubelet_system_reserved_memory: Optional[
        Annotated[str, StringConstraints(pattern=STORAGE_SIZE_PATTERN)]] = None
    kubelet_system_reserved_ephemeral_storage: Optional[
        Annotated[str, StringConstraints(pattern=STORAGE_SIZE_PATTERN)]] = None
    kubelet_system_reserved_pid: Optional[PositiveInt] = None
    kubelet_kube_reserved_cpu: Optional[
        Annotated[str, StringConstraints(pattern=CPU_QUANTITY_PATTERN)]] = None
    kubelet_kube_reserved_memory: Optional[
        Annotated[str, StringConstraints(pattern=STORAGE_SIZE_PATTERN)]] = None
    kubelet_kube_reserved_ephemeral_storage: Optional[
        Annotated[str, StringConstraints(pattern=STORAGE_SIZE_PATTERN)]] = None
    kubelet_kube_reserved_pid: Optional[PositiveInt] = None
    kubelet_eviction_hard_memory_available: Optional[
        Annotated[str, StringConstraints(pattern=EVICTION_THRESHOLD_PATTERN)]] = None
    kubelet_eviction_hard_nodefs_available: Optional[
        Annotated[str, StringConstraints(pattern=EVICTION_THRESHOLD_PATTERN)]] = None
    kubelet_eviction_hard_imagefs_available: Optional[
        Annotated[str, StringConstraints(pattern=EVICTION_THRESHOLD_PATTERN)]] = None
    kubelet_eviction_hard_nodefs_inodes_free: Annotated[
        str, StringConstraints(pattern=EVICTION_THRESHOLD_PATTERN)]

    kubelet_auto_memory_available_min: Annotated[str, StringConstraints(pattern=STORAGE_SIZE_PATTERN)]
    kubelet_auto_memory_available_max: Annotated[str, StringConstraints(pattern=STORAGE_SIZE_PATTERN)]
    kubelet_auto_nodefs_available_min: Annotated[str, StringConstraints(pattern=STORAGE_SIZE_PATTERN)]
    kubelet_auto_nodefs_available_max: Annotated[str, StringConstraints(pattern=STORAGE_SIZE_PATTERN)]
    kubelet_auto_ephemeral_storage_min: Annotated[str, StringConstraints(pattern=STORAGE_SIZE_PATTERN)]
    kubelet_auto_ephemeral_storage_max: Annotated[str, StringConstraints(pattern=STORAGE_SIZE_PATTERN)]

    # Cluster wide rather than per node. Which file it may appear in is not
    # something a model over one node's variables can see, so that half is
    # validate_cluster_wide_vars reading inventory.yml as a file
    kubelet_server_tls_bootstrap: bool
    # The same: a property of the cluster, refused on a node by
    # validate_cluster_wide_vars
    containerd_device_ownership_from_security_context: bool

    kubelet_ki_cp_extra_cpu: Annotated[str, StringConstraints(pattern=CPU_QUANTITY_PATTERN)]
    kubelet_ki_cp_extra_memory: Annotated[str, StringConstraints(pattern=STORAGE_SIZE_PATTERN)]

    # How kubelet hands out the cpus and the memory of a node, and what it lines
    # them up with
    kubelet_cpu_manager_policy: Literal["none", "static"]
    kubelet_cpu_manager_full_pcpus_only: bool
    kubelet_memory_manager_policy: Literal["none", "static"]
    kubelet_topology_manager_policy: Literal[
        "none", "best-effort", "restricted", "single-numa-node"]
    kubelet_topology_manager_scope: Literal["container", "pod"]
    # A cpuset as the kernel writes one: 0-3,8,12-15
    kubelet_reserved_system_cpus: Optional[
        Annotated[str, StringConstraints(pattern=CPU_SET_PATTERN)]] = None
    kubelet_max_pods: Optional[PositiveInt] = None


class ConstantVarsModel(BaseModel):
    @field_validator(
        "ansible_python_interpreter",
        "ki_opt_root_path",
        "ki_opt_scripts_path",
        "ki_opt_bundle_path",
        "ki_opt_venv_path",
        "ki_tmp_root_path",
        "ki_tmp_localhost_vars_path",
        "ki_tmp_vars_path",
        "ki_tmp_pki_path",
        "ki_tmp_ki_ca_crt_path",
        "ki_tmp_join_credentials_path",
        "ki_tmp_join_credentials_src_path",
        "ki_etc_root_path",
        "ki_etc_pki_path",
        "ki_etc_services_path",
        "ki_etc_kubeadm_path")
    @classmethod
    def must_be_absolute(cls, path: PurePosixPath) -> PurePosixPath:
        if not path.is_absolute():
            raise ValueError("path must be absolute")
        return path

    @field_validator("iscsi_initiator_settings", mode="before")
    @classmethod
    def flag_is_written_as_a_word(cls, settings):
        # iscsid.conf spells a flag Yes or No, and a yaml true is neither: it
        # would be written as the word "true", which iscsid does not read as
        # one. Refused here, since int takes a bool without a word otherwise
        if isinstance(settings, dict):
            for key, value in settings.items():
                if isinstance(value, bool):
                    raise ValueError(f"the value of {key} is a yaml boolean. iscsid.conf spells a flag"
                                     " Yes or No, so write the word in quotes")
        return settings

    @field_validator("sysctl_extra")
    @classmethod
    def key_can_not_leave_proc_sys(cls, extra: dict) -> dict:
        # sysctl builds the file name by pasting the key onto /proc/sys and does
        # not resolve what it gets, so a key carrying ".." is a write to a file
        # somewhere else on the node, as root, reported as a sysctl
        for key in extra:
            if ".." in key:
                raise ValueError("a sysctl key names a file under /proc/sys and can not leave it")
        return extra

    model_config = ConfigDict(regex_engine='python-re')

    ansible_python_interpreter: PurePosixPath
    ansible_port: int = Field(ge=0, le=65535)
    # The user to log in as may be left unset, in which case ansible logs in as
    # the user running it; ki_ssh_user is that choice resolved, and is what the
    # plays that spell a user@host pair use, so it is the one that has to be a
    # user name
    ansible_user: Optional[
        Annotated[str, StringConstraints(pattern=USER_NAME_PATTERN)]] = None
    ki_ssh_user: Annotated[str, StringConstraints(pattern=USER_NAME_PATTERN)]

    ki_opt_root_path: PurePosixPath
    ki_opt_scripts_path: PurePosixPath
    ki_opt_bundle_path: PurePosixPath
    ki_opt_venv_path: PurePosixPath

    ki_tmp_root_path: PurePosixPath
    ki_tmp_localhost_vars_path: PurePosixPath
    ki_tmp_vars_path: PurePosixPath
    ki_tmp_pki_path: PurePosixPath
    ki_tmp_ki_ca_crt_path: PurePosixPath
    ki_tmp_join_credentials_path: PurePosixPath
    ki_tmp_join_credentials_src_path: PurePosixPath

    ki_etc_root_path: PurePosixPath
    ki_etc_pki_path: PurePosixPath
    ki_etc_services_path: PurePosixPath
    ki_etc_kubeadm_path: PurePosixPath

    internal_network_ip: IPv4Address | None
    internal_network_zone: Annotated[str, StringConstraints(pattern=FQDN_PATTERN)]
    internal_network_ki_cp_dns_name: Annotated[str, StringConstraints(pattern=FQDN_PATTERN)]

    ki_cp_k8s_cp_lb_port: int = Field(ge=0, le=65535)
    ki_cp_k8s_cp_lb_stats_port: int = Field(ge=0, le=65535)
    ki_cp_k8s_registry_port: int = Field(ge=0, le=65535)

    k8s_version: str
    k8s_apiserver_port: int = Field(ge=0, le=65535)
    k8s_ca_certificate_validity_period: Annotated[str, StringConstraints(pattern=VALIDITY_PERIOD_PATTERN)]
    k8s_cp: bool

    # Whatever a node has to boot with, less the iommu, which vfio-pci owns
    kernel_cmdline_extra_args: List[
        Annotated[str, StringConstraints(pattern=KERNEL_CMDLINE_ARG_PATTERN)]]
    # vendor:device, as lspci -nn prints it
    vfio_pci_device_ids: List[
        Annotated[str, StringConstraints(pattern=PCI_DEVICE_ID_PATTERN)]]

    # What a node loads and what it is set to, on top of what the node setup
    # writes for kubernetes. A sysctl value is written into the file as it is
    # given, so the three scalars yaml produces are all taken
    kernel_modules_extra: List[
        Annotated[str, StringConstraints(pattern=KERNEL_MODULE_PATTERN)]]
    sysctl_extra: Dict[
        Annotated[str, StringConstraints(pattern=SYSCTL_KEY_PATTERN)],
        Annotated[Union[Annotated[str, StringConstraints(pattern=SYSCTL_VALUE_PATTERN)], int, bool],
                  Field(union_mode='left_to_right')]]

    # Whether a node is an iscsi initiator and whether its multipath is this
    # installer's, with what each is configured with. The values are written
    # into iscsid.conf and multipath.conf as they are given
    iscsi_initiator_enabled: bool
    iscsi_initiator_settings: Dict[
        Annotated[str, StringConstraints(pattern=ISCSI_SETTING_KEY_PATTERN)],
        Annotated[Union[Annotated[str, StringConstraints(pattern=ISCSI_SETTING_VALUE_PATTERN)], int],
                  Field(union_mode='left_to_right')]]
    multipath_enabled: bool
    multipath_defaults: Dict[
        Annotated[str, StringConstraints(pattern=MULTIPATH_KEY_PATTERN)],
        Annotated[Union[Annotated[str, StringConstraints(pattern=MULTIPATH_VALUE_PATTERN)], bool, int],
                  Field(union_mode='left_to_right')]]
    # The same shape as the defaults, since it is the same kind of section. Which
    # keyword belongs in which of the two is multipath's to say, and it is asked
    # on the node once the file is written
    multipath_overrides: Dict[
        Annotated[str, StringConstraints(pattern=MULTIPATH_KEY_PATTERN)],
        Annotated[Union[Annotated[str, StringConstraints(pattern=MULTIPATH_VALUE_PATTERN)], bool, int],
                  Field(union_mode='left_to_right')]]
    multipath_devices: List[MultipathDeviceModel]

    provision_reboot: bool
    gpu_passthrough: bool

    # What goes onto the node object. The keys and values are checked by
    # validate_k8s_node_metadata, which can say which rule was broken
    k8s_node_labels: dict[str, str]
    k8s_node_taints: List[NodeTaintModel]

    target_nodes: List[str] | None
    target_node_op: str | None


class MultipathDeviceModel(BaseModel):
    """A device multipath brings together, as the device section of
    multipath.conf names one: two regular expressions, matched against the
    vendor and the product the device reports."""
    model_config = ConfigDict(regex_engine='python-re', extra='forbid')

    @field_validator("vendor", "product")
    @classmethod
    def must_be_a_regular_expression(cls, expression: str) -> str:
        # multipath compiles these as posix extended expressions, which python
        # reads nearly all of. One that does not compile here is a line
        # multipath drops from the file, and with it the device it named
        try:
            re.compile(expression)
        except re.error as e:
            raise ValueError(f"not a regular expression: {e}") from e
        return expression

    vendor: Annotated[str, StringConstraints(pattern=MULTIPATH_VALUE_PATTERN)]
    product: Annotated[str, StringConstraints(pattern=MULTIPATH_VALUE_PATTERN)]


class NodeTaintModel(BaseModel):
    model_config = ConfigDict(regex_engine='python-re')

    key: str
    # A taint without a value is written without one rather than with an empty
    # string, which is what kubectl prints back and what kubeadm renders
    value: Optional[str] = None
    effect: Literal["NoSchedule", "PreferNoSchedule", "NoExecute"]


class HostvarsError:
    def __init__(self, ih: str, location: tuple, _input: Any, msg: str):
        self.ih = ih
        self.location = location
        self.input = _input
        self.msg = msg


class ARecordModel(BaseModel):
    name: str
    ip: IPv4Address


class CpExtraFileModel(BaseModel):
    @field_validator("src")
    @classmethod
    def must_be_relative_and_contained(cls, path: PurePosixPath) -> PurePosixPath:
        if path.is_absolute():
            raise ValueError("src is a path under the files directory of this installer, not an absolute path")
        if ".." in path.parts:
            raise ValueError("src can not leave the files directory of this installer")
        return path

    @field_validator("dest")
    @classmethod
    def must_be_absolute(cls, path: PurePosixPath) -> PurePosixPath:
        if not path.is_absolute():
            raise ValueError("path must be absolute")
        return path

    model_config = ConfigDict(regex_engine='python-re')

    src: PurePosixPath
    dest: PurePosixPath
    mode: Annotated[str, StringConstraints(pattern=FILE_MODE_PATTERN)] = "0644"


class ExtraArgModel(BaseModel):
    @field_validator("name")
    @classmethod
    def must_be_a_flag_name(cls, name: str) -> str:
        # The dashes first. Writing the flag the way it appears on a command line
        # is the mistake to expect, and the pattern below would answer it by
        # listing which characters are allowed
        if name.startswith("-"):
            raise ValueError("name is the flag without its dashes")
        if re.fullmatch(CONTROL_PLANE_ARG_NAME_PATTERN, name) is None:
            raise ValueError("name is the name of a flag, which carries lower case letters,"
                             " digits and dashes and nothing else")
        return name

    # Closed, because readOnly and pathType are the only optional fields of any
    # model here: everywhere else a misspelt key is already caught as the
    # required one being missing, and here it would be dropped without a word
    model_config = ConfigDict(regex_engine='python-re', extra='forbid')

    name: str
    # Written into the configuration as a string whatever it is here, since that
    # is what the field is. Taking a number as well as a string means a port does
    # not have to be quoted by whoever writes it, and a yaml true arrives as 1
    # here, which the template does not read: it renders from the vars file
    value: Annotated[Union[str, int], Field(union_mode='left_to_right')]


class ExtraVolumeModel(BaseModel):
    # The name reaches two places that both refuse what the other would take.
    # kubernetes reads it as the name of a volume of the static pod, and kubeadm
    # reads it as the key it files the volume under. The manifest is written by
    # kubeadm on a node that has just been taken out of the load balancer to
    # restart its apiserver, which is the most expensive place to find either
    @field_validator("name")
    @classmethod
    def must_be_a_volume_name(cls, name: str) -> str:
        if re.fullmatch(DNS_1123_LABEL_PATTERN, name) is None:
            raise ValueError("name is the name of a volume of a pod, which is a dns 1123 label:"
                             " at most 63 lower case letters, digits and dashes, starting and"
                             " ending with a letter or a digit")
        if name in KUBEADM_CONTROL_PLANE_VOLUME_NAMES:
            raise ValueError(f"name[{name}] is a volume kubeadm gives the control plane itself."
                             " A volume declared here under that name replaces it rather than"
                             " being added beside it")
        return name

    @field_validator("hostPath", "mountPath")
    @classmethod
    def must_be_absolute(cls, path: PurePosixPath) -> PurePosixPath:
        if not path.is_absolute():
            raise ValueError("path must be absolute")
        return path

    model_config = ConfigDict(regex_engine='python-re', extra='forbid')

    name: str
    hostPath: PurePosixPath
    mountPath: PurePosixPath
    readOnly: bool = False
    pathType: Optional[Literal["DirectoryOrCreate", "Directory", "FileOrCreate", "File"]] = None


class KubeletReservedModel(BaseModel):
    model_config = ConfigDict(regex_engine='python-re', populate_by_name=True)

    cpu: Annotated[str, StringConstraints(pattern=CPU_QUANTITY_PATTERN)]
    memory: Annotated[str, StringConstraints(pattern=STORAGE_SIZE_PATTERN)]
    ephemeral_storage: Annotated[
        str, StringConstraints(pattern=STORAGE_SIZE_PATTERN)] = Field(alias="ephemeral-storage")
    pid: PositiveInt


class KubeletEvictionHardModel(BaseModel):
    model_config = ConfigDict(regex_engine='python-re', populate_by_name=True)

    memory_available: Annotated[
        str, StringConstraints(pattern=EVICTION_THRESHOLD_PATTERN)] = Field(alias="memory.available")
    nodefs_available: Annotated[
        str, StringConstraints(pattern=EVICTION_THRESHOLD_PATTERN)] = Field(alias="nodefs.available")
    imagefs_available: Annotated[
        str, StringConstraints(pattern=EVICTION_THRESHOLD_PATTERN)] = Field(alias="imagefs.available")
    nodefs_inodes_free: Annotated[
        str, StringConstraints(pattern=EVICTION_THRESHOLD_PATTERN)] = Field(alias="nodefs.inodesFree")


class KubeletReservedMemoryLimitsModel(BaseModel):
    model_config = ConfigDict(regex_engine='python-re')

    memory: Annotated[str, StringConstraints(pattern=STORAGE_SIZE_PATTERN)]


class KubeletReservedMemoryModel(BaseModel):
    model_config = ConfigDict(regex_engine='python-re')

    numa_node: NonNegativeInt
    limits: KubeletReservedMemoryLimitsModel


class KubeletReservationsModel(BaseModel):
    model_config = ConfigDict(regex_engine='python-re')

    system_reserved: KubeletReservedModel
    kube_reserved: KubeletReservedModel
    eviction_hard: KubeletEvictionHardModel
    # Only on a node whose memory manager policy is static. See
    # validate_kubelet_reservations for what it has to add up to
    reserved_memory: Optional[List[KubeletReservedMemoryModel]] = None


main()
