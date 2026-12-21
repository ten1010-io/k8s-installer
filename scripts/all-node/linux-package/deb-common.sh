# shellcheck shell=bash
#
# Sourced by install-packages.sh and by setup-venv.sh, after the cli template of
# each, which is where msg and die come from. The ubuntu counterpart of
# rpm-common.sh, and it decides the same way plan-rpm-install.py does:
#
#   - a package the release declares, or one of kubernetes, goes in at its
#     version whatever the node holds, downgrade and all
#   - any other deb is a dependency, resolved against the GA image of the
#     ubuntu. A node of a later point release holds most of them newer, and the
#     node keeps those, together with every deb built from the same source
#     package, since those depend on each other at one exact version
#     (libssl-dev on libssl3, for one)
#   - a source is kept the other way round too, where the bundle would upgrade
#     one of its debs and the node holds another of the same source that the
#     bundle does not carry and that depends on a bundled one at exactly its
#     version. One that does not pin it that way holds nothing back
#   - a deb under one of deb_sibling_dirs decides nothing and follows: the
#     bundle carries it only so that a node which already holds it is not left
#     with it pinned to a version the rest of its source has moved off, so it
#     goes in where the node holds it and the bundled debs of its source go in,
#     and nowhere else
#   - what is installed at the version the bundle holds is not handed over
#
# Written in bash rather than reusing the python planner: an ubuntu node is not
# promised a python until setup-venv.sh has laid one down from these very debs.
#
# The plan is made once, over every deb the install is about to lay down, and
# the directories are then installed one by one from it. A plan made per
# directory is a different plan: the debs of one source package are kept
# together only when they are planned together, and python3.10 sits in one
# directory while python3.10-venv, which wants it at exactly its own version,
# sits in another. Planned alone, that one went in and dpkg refused it on the
# version the python of the node no longer has

# Package names the release declares. A deb under one of deb_principal_dirs is
# declared as well, which is how the packages of kubernetes are
deb_principals=()
deb_principal_dirs=()

# Directories of siblings: debs built from the source of a directory beside
# them, which the installer has no use for and a node may hold all the same,
# libudev-dev beside the libudev1 of the systemd directory. The bundle carries
# them so that such a node can be moved whole. One is laid down only onto a
# node that holds its name already, and only together with the bundled debs of
# its source, in the dpkg call that lays those down
deb_sibling_dirs=()

# Names planned as if not installed, because the install removes them first
deb_assume_absent=()

# What deb_plan_install decided for each deb, by the path it was given as:
# "install", "skip", or "installed" once deb_install_planned has handed it over
declare -A deb_plan_action=()
declare -A deb_plan_reason=()

# How many debs the last deb_install_planned handed to dpkg
deb_installed_count=0

# The key a deb is planned under: its path made canonical, so that a directory
# may name it another way than the plan was given it and still find it
deb_plan_key() {
  realpath -m "$1"
}

deb_is_principal() {
  local name=$1
  local path=$2

  local principal
  for principal in "${deb_principals[@]}"; do
    [[ $principal = "$name" ]] && return 0
  done

  local dir
  local real
  real=$(realpath "$path")
  for dir in "${deb_principal_dirs[@]}"; do
    [[ $real = "$(realpath "$dir")"/* ]] && return 0
  done

  return 1
}

deb_is_sibling() {
  local path=$1

  local dir
  local real
  real=$(realpath -m "$path")
  for dir in "${deb_sibling_dirs[@]}"; do
    [[ $real = "$(realpath -m "$dir")"/* ]] && return 0
  done

  return 1
}

deb_is_assumed_absent() {
  local name=$1

  local absent
  for absent in "${deb_assume_absent[@]}"; do
    [[ $absent = "$name" ]] && return 0
  done

  return 1
}

# The package names a Depends or Pre-Depends field pins at exactly one version,
# "python3.10 (= 3.10.12-1~22.04.11)" among "libc6 (>= 2.34), python3.10 (=
# 3.10.12-1~22.04.11) | python3.10-full". Those are what an upgrade of the
# named package breaks; a loose bound survives it
deb_exact_depends() {
  local depends=$1

  local clauses=()
  IFS=',|' read -ra clauses <<< "$depends"

  # The name, an optional :arch, and "(=" after it. A regex in a variable, since
  # bash reads the parentheses of one written in place as its own
  local pin_re='^[[:space:]]*([^[:space:](:]+)(:[^[:space:](]+)?[[:space:]]*\(='
  local clause
  local pinned=""
  for clause in "${clauses[@]}"; do
    if [[ $clause =~ $pin_re ]]; then
      pinned+=" ${BASH_REMATCH[1]}"
    fi
  done

  echo "$pinned"

  return 0
}

# The version of a package the node has installed, or nothing. A package that
# was removed and kept its configuration is not installed
deb_installed_version() {
  local name=$1
  local arch=$2

  local query="$name"
  [[ $arch != "all" ]] && query="$name:$arch"

  local status
  local version
  IFS=$'\t' read -r status version < <(dpkg-query -W -f='${db:Status-Abbrev}\t${Version}\n' "$query" 2>/dev/null || true)
  [[ $status = ii* ]] && echo "$version"

  return 0
}

# The version a deb of the node can be brought up to for the bundle to go in
# beside it, or nothing where there is no such version.
#
#   deb_pin_fix_version <name> -- <deb files of the bundle>
#
# A package that keeps the bundle out does so by depending on a bundled one at
# exactly the version the node holds, and where the two are built from one
# source - libudev-dev beside libudev1, python3.10-dev beside python3.10 - they
# are built at one version, so the version the bundle carries the one at is the
# version the other has to follow it to. The bundle does not carry that one, or
# the node would not have been refused for it; a repository of the os does.
#
# Only upward. Where the bundle carries the source older than the node holds
# it, which is a node the systemd of the bundle is forced down onto, the same
# version of the package is no way out: apt asked for it alone leaves the
# bundled one where the node holds it and refuses the pin ("libudev-dev :
# Depends: libudev1 (= 255.4-1ubuntu8.18) but 255.4-1ubuntu8.19 is to be
# installed"), even where a repository still serves that build. Nothing is
# printed there, and the node is left with what is said of removing it
deb_pin_fix_version() {
  local name=$1
  shift
  [[ ${1-} = "--" ]] && shift

  local held=""
  local status
  local version
  while IFS=$'\t' read -r status version; do
    [[ $status = ii* ]] || continue
    held=$version
    break
  done < <(dpkg-query -W -f='${db:Status-Abbrev}\t${Version}\n' "$name" 2>/dev/null || true)
  [[ -n $held ]] || return 0

  local node_source=""
  local depends=""
  local listed_source
  local listed_name
  local listed_depends
  while IFS=$'\t' read -r listed_source listed_name status listed_depends; do
    [[ $listed_name = "$name" && $status = ii* ]] || continue
    node_source=${listed_source:-$listed_name}
    depends=$listed_depends
    break
  done < <(dpkg-query -W -f='${source:Package}\t${Package}\t${db:Status-Abbrev}\t${Pre-Depends}, ${Depends}\n' 2>/dev/null || true)
  [[ -n $node_source ]] || return 0

  local pinned
  local file
  local package
  local arch
  local source
  for pinned in $(deb_exact_depends "$depends"); do
    for file in "$@"; do
      [[ ${file##*/} = "${pinned}_"* ]] || continue
      IFS=$'\t' read -r package version arch source < <(dpkg-deb -W --showformat='${Package}\t${Version}\t${Architecture}\t${Source}\n' "$file" 2>/dev/null || true) || true
      source=${source%% (*}
      [[ -z $source ]] && source=$package
      [[ $package = "$pinned" && $source = "$node_source" && -n $version ]] || continue
      if dpkg --compare-versions "$held" lt "$version"; then
        echo "$version"
      fi
      return 0
    done
  done

  return 0
}

# One line per deb, tab separated: "install" or "skip", the path, and why.
# Every deb is read first, so that a source package kept for one of its debs is
# kept for all of them whichever order they come in. A path given twice is
# planned once, and the second one is a skip that names the first
deb_plan() {
  local paths=()
  local names=()
  local versions=()
  local sources=()
  local principals=()
  local siblings=()
  local states=()
  local installed_versions=()
  local again_paths=()
  local again_reasons=()
  local -A kept_sources=()
  local -A seen=()

  local path
  local fields
  local name
  local version
  local arch
  local source
  local installed
  local state
  # The Source field as the deb carries it, "python3-defaults (3.10.6-1)" where
  # the source was built at another version, cut down to the name. Not the
  # source:Package virtual field: dpkg-query fills it on every ubuntu here, but
  # the dpkg-deb of 22.04 (1.21) leaves it empty, and a deb read that way looked
  # like a source of its own, so a systemd whose siblings were all in the bundle
  # was kept for the sake of those very siblings
  for path in "$@"; do
    fields=$(dpkg-deb -W --showformat='${Package}\t${Version}\t${Architecture}\t${Source}\n' "$path") ||
      die "[ERROR] Failed to read deb[\"$path\"]"
    IFS=$'\t' read -r name version arch source <<< "$fields"
    source=${source%% (*}
    [[ -z $source ]] && source=$name

    if [[ -n ${seen["$name|$version|$arch"]+x} ]]; then
      again_paths+=("$path")
      again_reasons+=("$name $version is planned as ${seen["$name|$version|$arch"]}")
      continue
    fi
    seen["$name|$version|$arch"]=$path

    installed=""
    deb_is_assumed_absent "$name" || installed=$(deb_installed_version "$name" "$arch")

    if [[ -z $installed ]]; then
      state="absent"
    elif dpkg --compare-versions "$installed" eq "$version"; then
      state="same"
    elif dpkg --compare-versions "$installed" gt "$version"; then
      state="newer"
    else
      state="older"
    fi

    paths+=("$path")
    names+=("$name")
    versions+=("$version")
    sources+=("$source")
    states+=("$state")
    installed_versions+=("$installed")
    # A sibling is neither declared nor a dependency: what the node holds of
    # it, newer or not, keeps no source and moves none
    if deb_is_sibling "$path"; then
      siblings+=("true")
      principals+=("false")
    elif deb_is_principal "$name" "$path"; then
      siblings+=("false")
      principals+=("true")
    else
      siblings+=("false")
      principals+=("false")
      if [[ $state = "newer" && -z ${kept_sources["$source"]+x} ]]; then
        kept_sources["$source"]="the node holds $name $installed, newer than the bundle"
      fi
    fi
  done

  # The other way a source is kept: the bundle would upgrade one of its debs
  # while the node holds another one of the same source that the bundle does
  # not carry, which depends on one of the bundled names at exactly its old
  # version and which nothing would move along. One that depends on it loosely,
  # or not at all, is not broken by the upgrade and holds nothing back. Nor does
  # one the bundle carries as a sibling: that one moves along
  local -A in_bundle=()
  local i
  for i in "${!paths[@]}"; do
    in_bundle["${sources[$i]}|${names[$i]}"]=1
  done

  local -A node_by_source=()
  local -A node_pins=()
  local node_source
  local node_name
  local node_status
  local node_depends
  while IFS=$'\t' read -r node_source node_name node_status node_depends; do
    [[ $node_status = ii* ]] || continue
    [[ -z $node_source ]] && node_source=$node_name
    deb_is_assumed_absent "$node_name" && continue
    node_by_source["$node_source"]+=" $node_name"
    node_pins["$node_name"]=$(deb_exact_depends "$node_depends")
  done < <(dpkg-query -W -f='${source:Package}\t${Package}\t${db:Status-Abbrev}\t${Pre-Depends}, ${Depends}\n' 2>/dev/null || true)

  local stranded
  local pinned
  for i in "${!paths[@]}"; do
    [[ ${principals[$i]} = "true" || ${siblings[$i]} = "true" || ${states[$i]} != "older" ]] && continue
    [[ -n ${kept_sources["${sources[$i]}"]+x} ]] && continue
    stranded=""
    for node_name in ${node_by_source["${sources[$i]}"]-}; do
      [[ -n ${in_bundle["${sources[$i]}|$node_name"]+x} ]] && continue
      for pinned in ${node_pins["$node_name"]-}; do
        if [[ -n ${in_bundle["${sources[$i]}|$pinned"]+x} ]]; then
          stranded+=" $node_name"
          break
        fi
      done
    done
    if [[ -n $stranded ]]; then
      kept_sources["${sources[$i]}"]="upgrading ${names[$i]} past ${installed_versions[$i]} would leave${stranded} of the node, which the bundle does not carry, pinned to the old version"
    fi
  done

  # Decided before anything is printed, since a sibling waits on the rest of
  # its source, whichever of them was given first
  local actions=()
  local reasons=()
  local -A moved_sources=()
  for i in "${!paths[@]}"; do
    name=${names[$i]}
    version=${versions[$i]}
    if [[ ${siblings[$i]} = "true" ]]; then
      actions+=("")
      reasons+=("")
      continue
    fi
    if [[ ${states[$i]} = "same" ]]; then
      actions+=("skip")
      reasons+=("$name $version is installed")
    elif [[ ${principals[$i]} = "true" ]]; then
      actions+=("install")
      reasons+=("declared by the release")
    elif [[ ${states[$i]} = "newer" ]]; then
      actions+=("skip")
      reasons+=("the node holds $name ${installed_versions[$i]}, newer than $version")
    elif [[ -n ${kept_sources["${sources[$i]}"]+x} ]]; then
      actions+=("skip")
      reasons+=("source ${sources[$i]} is kept: ${kept_sources["${sources[$i]}"]}")
    elif [[ ${states[$i]} = "absent" ]]; then
      actions+=("install")
      reasons+=("not installed")
    else
      actions+=("install")
      reasons+=("upgrades ${installed_versions[$i]}")
    fi
    [[ ${actions[$i]} = "install" ]] && moved_sources["${sources[$i]}"]=1
  done

  # A sibling goes in where the node holds it and the bundled debs of its
  # source are going in, up or down as they go: it is built at their version
  # and pins one of them to it, so it follows them either way. A node that does
  # not hold it is not given it, and a node whose source stays where it is
  # keeps the sibling that fits it
  for i in "${!paths[@]}"; do
    [[ ${siblings[$i]} = "true" ]] || continue
    name=${names[$i]}
    version=${versions[$i]}
    if [[ ${states[$i]} = "same" ]]; then
      actions[i]="skip"
      reasons[i]="$name $version is installed"
    elif [[ ${states[$i]} = "absent" ]]; then
      actions[i]="skip"
      reasons[i]="the node does not hold $name, and a sibling of source ${sources[$i]} goes in only onto a node that holds it"
    elif [[ -n ${moved_sources["${sources[$i]}"]+x} ]]; then
      actions[i]="install"
      reasons[i]="the node holds it at ${installed_versions[$i]} and source ${sources[$i]} moves, so it moves along"
    else
      actions[i]="skip"
      reasons[i]="nothing of source ${sources[$i]} goes in, so $name ${installed_versions[$i]} of the node stays with it"
    fi
  done

  for i in "${!paths[@]}"; do
    printf '%s\t%s\t%s\n' "${actions[$i]}" "${paths[$i]}" "${reasons[$i]}"
  done
  for i in "${!again_paths[@]}"; do
    printf 'skip\t%s\t%s\n' "${again_paths[$i]}" "${again_reasons[$i]}"
  done

  return 0
}

# Every deb under a directory, the way dpkg -R reads it
deb_files_of() {
  local dir=$1

  [[ -d $dir ]] || return 0
  find "$dir" -type f -name '*.deb' | sort
}

# Plans an install: every deb of it at once, whichever directory each is in.
#
#   deb_plan_install <deb files>
#
# Made after the install has removed what it removes, so that the node is
# planned as it is rather than as it was
deb_plan_install() {
  deb_plan_action=()
  deb_plan_reason=()

  [[ $# -eq 0 ]] && return 0

  local plan
  plan=$(deb_plan "$@")

  local action
  local path
  local reason
  local key
  while IFS=$'\t' read -r action path reason; do
    [[ -z $action ]] && continue
    key=$(deb_plan_key "$path")
    deb_plan_action["$key"]=$action
    deb_plan_reason["$key"]=$reason
  done <<< "$plan"

  return 0
}

# What is already installed at the bundled version goes by in silence: an
# update finds most of the bundle that way, and the lines that matter would
# drown among them. A copy of a deb that another directory also holds says
# which directory hands it over. A sibling the node never held is the bundle
# carrying more than this node asks of it, which is most siblings on most
# nodes, and goes by in silence too. The rest is the node keeping its own, and
# why
deb_say_skipped() {
  local path=$1
  local reason=$2

  case $reason in
    *" is installed") ;;
    "the node does not hold "*) ;;
    *" is planned as "*) msg "[INFO] $(basename "$path") is handed over with another directory: $reason" ;;
    *) msg "[INFO] Keeping what the node holds instead of $(basename "$path"): $reason" ;;
  esac

  return 0
}

# Installs the debs of one directory that the plan says go in.
#
#   deb_install_planned <label> [dpkg options] -- <deb files>
deb_install_planned() {
  local label=$1
  shift

  local dpkg_opts=()
  while [[ $# -gt 0 && $1 != "--" ]]; do
    dpkg_opts+=("$1")
    shift
  done
  shift

  local to_install=()
  local path
  local key
  for path in "$@"; do
    key=$(deb_plan_key "$path")
    case ${deb_plan_action["$key"]-} in
      install)
        to_install+=("$path")
        ;;
      skip)
        deb_say_skipped "$path" "${deb_plan_reason["$key"]}"
        ;;
      installed)
        ;;
      *)
        die "[ERROR] deb[\"$path\"] was not planned. deb_plan_install is given every deb before any directory is installed"
        ;;
    esac
  done

  deb_installed_count=${#to_install[@]}
  if [[ $deb_installed_count = 0 ]]; then
    msg "[INFO] Nothing of [\"$label\"] to install"
    return 0
  fi

  deb_dpkg_install_ordered "${dpkg_opts[@]}" -- "${to_install[@]}"

  for path in "${to_install[@]}"; do
    deb_plan_action["$(deb_plan_key "$path")"]="installed"
  done

  return 0
}

# Hands dpkg a list of debs in two runs when one deb of the list pre-depends on
# another that the node does not already hold at a version that will do: the
# debs pre-depended on first, then the rest.
#
# dpkg unpacks a deb only once what it pre-depends on is configured, and it
# configures nothing of a run before every deb of the run is unpacked. The
# systemd 259 of ubuntu 26.04 pre-depends on libsystemd-shared at exactly its
# own version: handed its directory in one run, dpkg refused systemd and udev
# and left the rest of the directory unconfigured.
#
# A pre-dependency the node already meets is left to dpkg, which has always
# taken it in one run: systemd-sysv pre-depends on systemd with no version on
# every ubuntu, and splitting on that would hand systemd over on its own.
#
# The first run holds only what is pre-depended on and needs nothing of the
# list itself before unpack, so that it is never handed a deb without what
# that deb needs at unpack. Everything else goes in the second run together,
# since a deb that is pre-depended on can still depend on the rest at exactly
# their version: systemd depends on libsystemd0 (= 259.9), and handed over on
# its own it stayed unconfigured. A chain deeper than one step would need a
# third run, and no directory has one
#
# The first run is configured before the rest is unpacked, so a deb of it that
# depends on another deb of the list the node does not already meet would stay
# unconfigured, and every later run would stop at it again. That is refused
# before either run: none of the debs is handed over
#
#   deb_dpkg_install_ordered [dpkg options] -- <deb files>
deb_dpkg_install_ordered() {
  local dpkg_opts=()
  while [[ $# -gt 0 && $1 != "--" ]]; do
    dpkg_opts+=("$1")
    shift
  done
  shift

  local -A in_list=()
  local names=()
  local pre_fields=()
  local path
  local name
  for path in "$@"; do
    name=$(dpkg-deb -f "$path" Package)
    in_list["$name"]=1
    names+=("$name")
    pre_fields+=("$(dpkg-deb -f "$path" Pre-Depends)")
  done

  # The names of the list each deb needs configured before it is unpacked: those
  # its Pre-Depends names in a group the node does not meet. "libc6 (>= 2.38),
  # libsystemd-shared (= 259.9)" on a node with an older libsystemd-shared is
  # "libsystemd-shared", libc6 not being in the list
  local -A pre_depended=()
  local pre_names=()
  local groups=()
  local group
  local alternatives=()
  local alternative
  local in_group
  local needs
  local i
  for i in "${!names[@]}"; do
    needs=""
    IFS=',' read -ra groups <<< "${pre_fields[$i]}"
    for group in "${groups[@]}"; do
      IFS='|' read -ra alternatives <<< "$group"
      in_group=()
      for alternative in "${alternatives[@]}"; do
        read -r name _ <<< "$alternative"
        name=${name%%:*}
        [[ -n $name && -n ${in_list["$name"]+x} ]] && in_group+=("$name")
      done
      [[ ${#in_group[@]} = 0 ]] && continue
      deb_pre_depends_met "$group" && continue
      for name in "${in_group[@]}"; do
        needs+=" $name"
        pre_depended["$name"]=1
      done
    done
    pre_names+=("$needs")
  done

  local first=()
  local rest=()
  for i in "${!names[@]}"; do
    if [[ -n ${pre_depended["${names[$i]}"]+x} && -z ${pre_names[$i]} ]]; then
      first+=("${@:$((i + 1)):1}")
    else
      rest+=("${@:$((i + 1)):1}")
    fi
  done

  if [[ ${#first[@]} -gt 0 && ${#rest[@]} -gt 0 ]]; then
    local depends=()
    for path in "${first[@]}"; do
      IFS=',' read -ra depends <<< "$(dpkg-deb -f "$path" Depends)"
      for group in "${depends[@]}"; do
        IFS='|' read -ra alternatives <<< "$group"
        in_group=()
        for alternative in "${alternatives[@]}"; do
          read -r name _ <<< "$alternative"
          name=${name%%:*}
          [[ -n $name && -n ${in_list["$name"]+x} ]] && in_group+=("$name")
        done
        [[ ${#in_group[@]} = 0 ]] || deb_pre_depends_met "$group" configured ||
          die "[ERROR] $(basename "$path") has to go in ahead of the rest of its directory, which pre-depends on it, but it depends on ${in_group[*]} of the same directory at a version this node does not hold (${group# }). dpkg would leave it unconfigured on every run, so none of these debs was installed"
      done
    done

    dpkg -i "${dpkg_opts[@]}" "${first[@]}"
    dpkg -i "${dpkg_opts[@]}" "${rest[@]}"
    return 0
  fi

  dpkg -i "${dpkg_opts[@]}" "$@"

  return 0
}

# Whether the node already meets one group of a Pre-Depends field, such as
# "a (>= 1) | b", the way dpkg decides it: one of its alternatives is there at
# a version the relation allows, if it names one. Installed, and waiting on a
# trigger, is the version held. Unpacked or half configured, which is what a
# run cut off halfway leaves, meets it when both the version unpacked and the
# version last configured do: dpkg takes a pre-dependency on such a package
# from those two, which is also how one run has always taken systemd-sysv after
# the systemd it unpacks. Every architecture a multiarch node holds the name at
# is asked, one line each.
#
# Given "configured", it asks for a plain dependency at configure instead,
# which a package that is only unpacked does not meet
deb_pre_depends_met() {
  local group=$1
  local configured_only=${2:-}

  local alternatives=()
  local alternative
  local name
  local relation
  local op
  local wanted
  local status
  local version
  local config_version
  IFS='|' read -ra alternatives <<< "$group"
  for alternative in "${alternatives[@]}"; do
    read -r name relation <<< "$alternative"
    name=${name%%:*}
    [[ -n $name ]] || continue

    op=""
    wanted=""
    if [[ -n $relation ]]; then
      relation=${relation#(}
      relation=${relation%)}
      read -r op wanted <<< "$relation"
      case $op in
        "<<") op="lt" ;;
        "<=") op="le" ;;
        "=") op="eq" ;;
        ">=") op="ge" ;;
        ">>") op="gt" ;;
        *) continue ;;
      esac
    fi

    while IFS=$'\t' read -r status version config_version; do
      case ${status:1:1} in
        i | t | W) ;;
        U | F)
          [[ -z $configured_only && -n $config_version ]] || continue
          [[ -z $op ]] || dpkg --compare-versions "$version" "$op" "$wanted" || continue
          version=$config_version
          ;;
        *) continue ;;
      esac
      [[ -n $version ]] || continue
      [[ -z $op ]] && return 0
      dpkg --compare-versions "$version" "$op" "$wanted" && return 0
    done < <(dpkg-query -W -f='${db:Status-Abbrev}\t${Version}\t${Config-Version}\n' "$name" 2>/dev/null || true)
  done

  return 1
}

# Plans and installs one set of debs that is the whole of an install.
#
#   deb_install_files <label> [dpkg options] -- <deb files>
deb_install_files() {
  local label=$1
  shift

  local dpkg_opts=()
  while [[ $# -gt 0 && $1 != "--" ]]; do
    dpkg_opts+=("$1")
    shift
  done
  shift

  deb_plan_install "$@"
  deb_install_planned "$label" "${dpkg_opts[@]}" -- "$@"

  return 0
}

# Plans every directory of an install at once, as the node will be once the
# names given are removed, and has apt simulate it without changing anything.
#
#   deb_require_installable <removed name>... -- <deb files>
deb_require_installable() {
  local removed=()
  while [[ $# -gt 0 && $1 != "--" ]]; do
    removed+=("$1")
    shift
  done
  shift

  [[ $# -eq 0 ]] && return 0

  local saved_absent=("${deb_assume_absent[@]}")
  deb_assume_absent=("${removed[@]}")
  local plan
  plan=$(deb_plan "$@")
  deb_assume_absent=("${saved_absent[@]}")

  local to_install=()
  mapfile -t to_install < <(deb_plan_installs <<< "$plan")

  local problems
  problems=$(deb_test_in_turn "${removed[@]}" -- "${to_install[@]}") ||
    die "[ERROR] apt refuses the packages of the bundle on this node, or would remove packages of it to lay them down. Nothing was changed:\n$problems\n$DEB_REMOVED_ADVICE"

  return 0
}

DEB_REMOVED_ADVICE="A package apt would remove (Remv) depends on a version of something the bundle replaces. Remove it if the node does not need it, or bring it to the version the bundle carries that something at, from a repository of the os"

# Has apt simulate what it is given, the arguments of apt-get after -s, on the
# node as it is and with no repository: no sources, no package lists and no
# cache built from them. Changes nothing.
#
#   deb_apt_simulate <apt-get arguments>
#
# The install hands the debs to dpkg -i, which reaches for nothing but the debs
# and the node. apt asked with the repositories of a node that has lists of
# them settles what dpkg will not: handed a libsystemd0 that a libsystemd-dev
# of the node pins to its old version, it upgrades that libsystemd-dev from a
# repository and the node passes; dpkg -i then lays the libsystemd0 down and
# leaves the libsystemd-dev broken, since a versioned dependency of another
# package does not stop it from upgrading one. Without the repositories apt
# plans to remove the libsystemd-dev instead, which is the answer the install
# is held to
deb_apt_simulate() {
  local empty
  empty=$(mktemp -d) || die "[ERROR] Failed to make a temporary directory"
  : > "$empty/sources.list"

  local rc=0
  apt-get -s -q -o Debug::NoLocking=1 \
    -o Dir::Etc::SourceList="$empty/sources.list" -o Dir::Etc::SourceParts="$empty" \
    -o Dir::State::Lists="$empty" -o Dir::Cache::pkgcache= -o Dir::Cache::srcpkgcache= \
    "$@" || rc=$?

  rm -rf "$empty"

  return $rc
}

# The debs a plan, read on stdin, says go in, one path per line
deb_plan_installs() {
  local action
  local path
  local reason
  while IFS=$'\t' read -r action path reason; do
    [[ $action = "install" ]] && realpath "$path"
  done

  return 0
}

# Has apt simulate laying the debs given down onto the node, together with the
# removal of the names given, and changes nothing. Prints what apt refuses, or
# what it would remove that was not asked for, and fails when there is any.
#
#   deb_test_problems <removed name>... -- <deb files>
#
# apt rather than dpkg, because apt is what says what a transaction would take
# away: handed debs that break a package of the node, it plans to remove that
# package, where dpkg would stop half way. A removal the install did not ask
# for, or a dependency nothing here satisfies, refuses the node while it is
# still untouched.
#
# apt is asked as deb_apt_simulate asks it, with nothing but the node and the
# debs given, for the reason given there
deb_test_problems() {
  local removed=()
  while [[ $# -gt 0 && $1 != "--" ]]; do
    removed+=("$1")
    shift
  done
  shift

  [[ $# -eq 0 ]] && return 0

  # Only what is installed is named for removal. apt fails on a name it can not
  # find, and an air gapped node has no package lists to find the others in
  local removals=()
  local name
  for name in "${removed[@]}"; do
    if [[ $(dpkg-query -W -f='${db:Status-Abbrev}' "$name" 2>/dev/null || true) = ii* ]]; then
      removals+=("$name-")
    fi
  done

  local output
  if ! output=$(deb_apt_simulate --allow-downgrades --allow-change-held-packages \
    install "$@" "${removals[@]}" 2>&1); then
    printf '%s\n' "$output"
    return 1
  fi

  local unexpected
  if [[ ${#removed[@]} -gt 0 ]]; then
    local removed_pattern
    removed_pattern=$(IFS='|'; echo "${removed[*]}")
    unexpected=$(grep -E '^Remv ' <<< "$output" | grep -Ev "^Remv (${removed_pattern})[ :]" || true)
  else
    unexpected=$(grep -E '^Remv ' <<< "$output" || true)
  fi
  [[ -z $unexpected ]] && return 0

  printf '%s\n' "$unexpected"

  return 1
}

# Has apt simulate the debs given the way the install lays them down: a
# directory at a time, in the order given, each onto the node the directories
# before it left. Prints what apt refuses or would remove, under the directory
# whose turn it is, and fails when there is any. Why each directory is tried
# with every one before it is said at rpm_test_in_turn of rpm-common.sh: dpkg
# is handed one directory at a time just as rpm is. A directory of siblings is
# the exception and has no turn of its own: its debs go to dpkg with the
# directory before them, and tried a turn later, apt would be asked about a
# libudev1 that moved without the libudev-dev laid down in the same call.
#
#   deb_test_in_turn <removed name>... -- <deb files, a directory after another>
deb_test_in_turn() {
  local removed=()
  while [[ $# -gt 0 && $1 != "--" ]]; do
    removed+=("$1")
    shift
  done
  shift

  local files=("$@")
  local said=""
  local report=""
  local i
  local dir
  local turn_dir=""
  local problems
  local line
  local fresh
  for ((i = 0; i < ${#files[@]}; i++)); do
    dir=$(dirname "${files[$i]}")
    # The directory a turn is said under is the one its siblings follow
    if [[ -z $turn_dir ]] || ! deb_is_sibling "${files[$i]}"; then
      turn_dir=$dir
    fi
    if [[ $((i + 1)) -lt ${#files[@]} ]]; then
      [[ $(dirname "${files[$((i + 1))]}") = "$dir" ]] && continue
      deb_is_sibling "${files[$((i + 1))]}" && continue
    fi

    problems=$(deb_test_problems "${removed[@]}" -- "${files[@]:0:$((i + 1))}") && continue

    fresh=""
    while IFS= read -r line; do
      [[ -z $line ]] && continue
      grep -qxF -- "$line" <<< "$said" && continue
      fresh+="$line"$'\n'
    done <<< "$problems"
    said+="$problems"$'\n'
    [[ -n $fresh ]] && report+="  directory[\"$(basename "$turn_dir")\"]:"$'\n'"$fresh"
    turn_dir=""
  done

  [[ -z $said ]] && return 0

  printf '%s' "$report"

  return 1
}
