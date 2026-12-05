#!/usr/bin/env python3
"""Decides which rpms of the bundle go onto a node and which the node keeps.

The bundle carries two kinds of package. The ones release.yml declares, and the
packages of kubernetes, are the ones the installer chose, and a node runs
exactly that version: they go in whatever the node holds, downgrade and all.
Everything else is the dependency closure of those, resolved against the oldest
minor the release supports, and nobody picked its versions. A node of a newer
minor already holds most of it at a newer version, and handing rpm the older
one is a downgrade nothing asked for. It also fails: a package of the node that
pins the exact version of what it is built with - openssl-devel on
openssl-libs, device-mapper-event on device-mapper - refuses the transaction, or
worse, one that does not pin it is left running on an older library than it was
built against.

So a dependency the node holds at a newer version stays as it is. Not package by
package but by the source rpm it was built from: the packages of one source rpm
require each other at exactly one version, and keeping openssl-libs of the node
while handing rpm the openssl of the bundle is the same refusal over again. A
package of such a source rpm that the node does not hold at all is left out with
the rest, and if something needs it, the rpm --test that follows says so before
the node is touched.

The other direction stops the same way. Where the bundle is the newer one, it
upgrades nftables, and the node also holds python3-nftables, built from the same
source and not in the bundle, which requires nftables at exactly its own version.
Nothing would move python3-nftables along, so that source is kept as the node
has it too. rhel 8 nodes with python3-nftables and rhel 9.7 nodes with
device-mapper-event met this one. Sources are matched by name, not by the
version they were built at.

Only an exact pin holds a source back that way. A package of the node that
comes from the same source and requires nothing of it at one version, or
requires it loosely, is not broken by the upgrade: systemd-rpm-macros beside
systemd, openssh-askpass beside openssh-clients. Keeping the source for those
would leave the node on the old build for nothing, and where the bundle raises
two sources together on purpose, openssh with the openssl its old sshd refuses
to load, it would raise one without the other.

A newer library satisfies what was built against an older one of the same major
version: the soname is the same and every older symbol version is still there,
and rpm checks both, since what a binary links against is written into its
requirements. What rpm can not see is a change of behaviour, which is a risk the
node already runs with for everything else it holds.

What a kept source leaves out can be what another package of the bundle needs.
The z-stream gmp of the rhel 8.6, 8.8 and 8.9 images is newer than the gmp of
the bundle, so the gmp source is kept and gmp-devel, which the node does not
hold, is left out - and nettle-devel of the devel directory requires it, which
rpm refused on every such node. So a package that needs something only a left
out package provides, and that the node does not provide, is left out too, and
so on down the chain (gnutls-devel needs nettle-devel). Only packages nobody
chose and the node does not hold are left out that way. One the release declares goes in, and rpm --test
says what it is missing.

Given every rpm of an install at once, whichever directory each sits in. The
packages of one source rpm are kept together only when they are planned
together, and the library a node holds newer sits in an early directory while
the devel package built with it sits in the last one.

Usage:
  plan-rpm-install.py [--principal NAME]... [--principal-dir DIR]...
                      [--assume-absent NAME]... RPM...
  plan-rpm-install.py --facts FILE [--node-provides NAME]... [RPM...]

Prints one line per rpm, tab separated: "install" or "skip", the path, and why.
A path given twice is planned once, and the second one is a skip that names
the first.

--assume-absent treats a name as not installed. The installer erases chrony,
podman and runc before it installs, so a plan made before that, to be checked
with rpm --test, has to see the node the way the install will.

--facts reads the packages and what the node holds of them from a yaml file
instead of from rpm, which is how the decision is tested where there is no rpm.
Each entry names its file, and the RPM arguments, when given, pick entries by
that name and are printed in their place, which is how the scripts around the
planner are tested the same way.
"""
import argparse
import os
import sys

INSTALL = "install"
SKIP = "skip"

SAME = "same"
NEWER = "newer"
OLDER = "older"


def source_name(srpm):
    """lvm2-2.03.28-6.el9.src.rpm -> lvm2"""
    if not srpm:
        return None
    for suffix in (".src.rpm", ".nosrc.rpm"):
        if srpm.endswith(suffix):
            srpm = srpm[: -len(suffix)]
    parts = srpm.rsplit("-", 2)
    return parts[0] if len(parts) == 3 else srpm


def kept_sources(packages):
    """The source packages whose dependencies the node keeps as they are, and
    why. Two ways to get there, both about the packages of one source requiring
    each other at one exact version:

    - the node holds one of them newer than the bundle, so handing rpm the rest
      at the bundled version is a downgrade of the one or a broken pin on it
    - the bundle would upgrade one of them, and the node holds another one of
      the same source that the bundle does not carry and that requires one of
      the bundled names at exactly its version: python3-nftables beside
      nftables, device-mapper-event beside device-mapper. Nothing would move
      that one along, and it pins the old version of what was upgraded. One
      that does not pin is left where it is and the source moves

    A package the release declares never keeps its source back"""
    in_bundle = {}
    for p in packages:
        in_bundle.setdefault(p["source"], set()).add(p["name"])

    kept = {}
    for p in packages:
        if p["principal"] or p["source"] in kept:
            continue
        if p["installed"] == NEWER:
            kept[p["source"]] = (f"the node holds {p['name']} {p['installed_evr']}, "
                                 f"newer than the bundle")
        elif p["installed"] == OLDER:
            pins = p.get("node_pins") or {}
            stranded = sorted(name for name in set(p.get("node_family") or []) - in_bundle[p["source"]]
                              if set(pins.get(name) or []) & in_bundle[p["source"]])
            if stranded:
                kept[p["source"]] = (f"upgrading {p['name']} past {p['installed_evr']} would leave "
                                     f"{', '.join(stranded)} of the node, which the bundle does not "
                                     f"carry, pinned to the old version")
    return kept


def stranded_requirers(packages, kept, node_provides):
    """The packages that would go in needing something that only packages left
    out provide and that the node does not provide, by file, with why. Worked
    out until nothing more is left out, since a package left out this way can
    be what the next one needs"""
    def left_out_by_source(p):
        return (not p["principal"] and p["installed"] is None and p["source"] in kept)

    out = {}
    for p in packages:
        if left_out_by_source(p):
            out[p["file"]] = None
    while True:
        lost = {}
        for p in packages:
            if p["file"] in out:
                for provide in p.get("provides") or []:
                    lost.setdefault(provide, p["name"])
        for p in packages:
            if p["file"] not in out:
                for provide in p.get("provides") or []:
                    lost.pop(provide, None)
        more = {}
        for p in packages:
            # Only what the node does not hold: one it holds stays as it is
            # either way, and leaving out its upgrade could strand the rest
            # of its source
            if p["file"] in out or p["principal"] or p["installed"] is not None:
                continue
            if p["source"] in kept:
                continue
            for require in p.get("requires") or []:
                if require in lost and require not in node_provides:
                    more[p["file"]] = f"needs {require}, which only {lost[require]} provides and that is left out"
                    break
        if not more:
            return {f: why for f, why in out.items() if why}
        out.update(more)


def decide(packages, node_provides=frozenset()):
    """packages: dicts with file, name, evr, srpm, principal, installed (None,
    SAME, NEWER or OLDER) with installed_evr, node_family, the names the node
    has installed from the same source package, node_pins, the names each of
    those requires at exactly one version, and requires and provides, the
    names the package requires and provides. node_provides is every name the
    node provides. Returns (action, file, reason) in the order given, one per
    distinct file."""
    for p in packages:
        p.setdefault("source", source_name(p["srpm"]) or p["name"])
    kept = kept_sources(packages)
    stranded = stranded_requirers(packages, kept, node_provides)

    plan = []
    seen = {}
    for p in packages:
        key = (p["name"], p["evr"], p.get("arch"))
        if key in seen:
            plan.append((SKIP, p["file"], f"{p['name']} {p['evr']} is planned as {seen[key]}"))
            continue
        seen[key] = p["file"]

        if p["installed"] == SAME:
            plan.append((SKIP, p["file"], f"{p['name']} {p['evr']} is installed"))
        elif p["principal"]:
            reason = "declared by the release"
            if p["installed"] in (NEWER, OLDER):
                reason += f", replaces {p['installed_evr']}"
            plan.append((INSTALL, p["file"], reason))
        elif p["installed"] == NEWER:
            plan.append((SKIP, p["file"],
                         f"the node holds {p['name']} {p['installed_evr']}, newer than {p['evr']}"))
        elif p["source"] in kept:
            plan.append((SKIP, p["file"], f"source {p['source']} is kept: {kept[p['source']]}"))
        elif p["file"] in stranded:
            plan.append((SKIP, p["file"], stranded[p["file"]]))
        else:
            reason = "not installed" if p["installed"] is None else f"upgrades {p['installed_evr']}"
            plan.append((INSTALL, p["file"], reason))
    return plan


def text(value):
    if isinstance(value, bytes):
        return value.decode("utf-8", "replace")
    return value


# RPMSENSE_LESS, RPMSENSE_GREATER and RPMSENSE_EQUAL, which rpm sets on a
# requirement for <, > and =. "name = evr" is exactly EQUAL
SENSE_LESS = 1 << 1
SENSE_GREATER = 1 << 2
SENSE_EQUAL = 1 << 3


def exact_requires(header, rpm):
    """The names a package requires at exactly one version, as rpm matches
    them: "nftables(x86-64) = 1:1.0.9-6.el9" pins nftables"""
    names = header[rpm.RPMTAG_REQUIRENAME] or []
    flags = header[rpm.RPMTAG_REQUIREFLAGS] or []
    pinned = set()
    for name, flag in zip(names, flags):
        if flag & (SENSE_LESS | SENSE_GREATER | SENSE_EQUAL) == SENSE_EQUAL:
            pinned.add(text(name).split("(")[0])
    return pinned


def evr_tuple(header, rpm):
    epoch = header[rpm.RPMTAG_EPOCHNUM]
    return (str(epoch), text(header[rpm.RPMTAG_VERSION]), text(header[rpm.RPMTAG_RELEASE]))


def evr_string(evr):
    return f"{evr[0]}:{evr[1]}-{evr[2]}"


def packages_from_rpm(args):
    import rpm

    ts = rpm.TransactionSet()
    # The bundle is checked as a whole against release.yml before it is
    # unpacked, and the keys of the repositories it was filled from are not on
    # the node, so a header is read without asking for its signature
    ts.setVSFlags(getattr(rpm, "_RPMVSF_NOSIGNATURES", 0) | getattr(rpm, "_RPMVSF_NODIGESTS", 0))

    principal_dirs = [os.path.realpath(d) for d in args.principal_dir]
    absent = set(args.assume_absent)

    # What the node has installed, by the source package it was built from,
    # and what each of those pins at an exact version
    installed_by_source = {}
    installed_pins = {}
    node_provides = set()
    for h in ts.dbMatch():
        installed_name = text(h[rpm.RPMTAG_NAME])
        if installed_name not in absent:
            node_provides.update(text(n) for n in h[rpm.RPMTAG_PROVIDENAME] or [])
        source = source_name(text(h[rpm.RPMTAG_SOURCERPM]))
        if source and installed_name not in absent:
            installed_by_source.setdefault(source, set()).add(installed_name)
            installed_pins.setdefault(installed_name, set()).update(exact_requires(h, rpm))

    packages = []
    for path in args.rpms:
        with open(path, "rb") as f:
            header = ts.hdrFromFdno(f.fileno())
        name = text(header[rpm.RPMTAG_NAME])
        arch = text(header[rpm.RPMTAG_ARCH])
        evr = evr_tuple(header, rpm)
        real = os.path.realpath(path)
        principal = name in args.principal or any(
            os.path.commonpath([real, d]) == d for d in principal_dirs)

        installed = None
        installed_evr = None
        if name not in absent:
            held = [h for h in ts.dbMatch("name", name)]
            same_arch = [h for h in held if text(h[rpm.RPMTAG_ARCH]) in (arch, "noarch") or arch == "noarch"]
            held = same_arch or held
            if held:
                evrs = [evr_tuple(h, rpm) for h in held]
                if any(rpm.labelCompare(e, evr) == 0 for e in evrs):
                    installed = SAME
                    installed_evr = evr
                else:
                    newest = evrs[0]
                    for e in evrs[1:]:
                        if rpm.labelCompare(e, newest) > 0:
                            newest = e
                    installed = NEWER if rpm.labelCompare(newest, evr) > 0 else OLDER
                    installed_evr = newest

        srpm = text(header[rpm.RPMTAG_SOURCERPM]) or name
        source = source_name(srpm) or name
        family = sorted(installed_by_source.get(source, ()))
        packages.append({
            "file": path,
            "name": name,
            "arch": arch,
            "evr": evr_string(evr),
            "srpm": srpm,
            "source": source,
            "principal": principal,
            "installed": installed,
            "installed_evr": evr_string(installed_evr) if installed_evr else None,
            "node_family": family,
            "node_pins": {n: sorted(installed_pins.get(n, ())) for n in family},
            "requires": sorted({text(n) for n in header[rpm.RPMTAG_REQUIRENAME] or []}),
            "provides": sorted({text(n) for n in header[rpm.RPMTAG_PROVIDENAME] or []}),
        })
    return packages, node_provides


def packages_from_facts(path, rpms):
    import yaml

    with open(path) as f:
        facts = yaml.safe_load(f) or []
    for p in facts:
        p.setdefault("principal", False)
        p.setdefault("installed", None)
        p.setdefault("installed_evr", None)
        p.setdefault("arch", "x86_64")
        p.setdefault("node_family", [])
        p.setdefault("node_pins", {})
        p.setdefault("requires", [])
        p.setdefault("provides", [p["name"]])
    if not rpms:
        return facts

    by_file = {p["file"]: p for p in facts}
    chosen = []
    for rpm_path in rpms:
        name = os.path.basename(rpm_path)
        if name not in by_file:
            sys.exit(f"{rpm_path}: no entry of {path} is named {name}")
        p = dict(by_file[name])
        p["file"] = rpm_path
        chosen.append(p)
    return chosen


def main():
    parser = argparse.ArgumentParser(add_help=True)
    parser.add_argument("--principal", action="append", default=[])
    parser.add_argument("--principal-dir", action="append", default=[])
    parser.add_argument("--assume-absent", action="append", default=[])
    parser.add_argument("--facts")
    # With --facts, a name the node provides, as rpm would have said
    parser.add_argument("--node-provides", action="append", default=[])
    parser.add_argument("rpms", nargs="*")
    args = parser.parse_args()

    node_provides = set()
    if args.facts:
        packages = packages_from_facts(args.facts, args.rpms)
        node_provides = set(args.node_provides)
    else:
        packages, node_provides = packages_from_rpm(args)

    for action, path, reason in decide(packages, node_provides):
        print(f"{action}\t{path}\t{reason}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
