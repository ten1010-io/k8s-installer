#!/usr/bin/env bash

SCRIPT_DIR_PATH=$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd -P)

print_usage() {
  cat <<EOF
Usage: $(basename "${BASH_SOURCE[0]}") [-h] [-v] [--vars-path path] [--update]
Available options:
-h, --help      Print this help and exit
-v, --verbose   Print script debug info
--vars-path     File path
--update
EOF
  exit
}

parse_params() {
  vars_path=""
  update="false"

  while :; do
    case "${1-}" in
    -h | --help) print_usage ;;
    -v | --verbose) set -x ;;
    --no-color) NO_COLOR=1 ;;
    --vars-path)
      [[ -z "${2-}" ]] && die "[ERROR] Missing required value for option: ${1-}"
      vars_path="${2-}"
      shift
      ;;
    --update) update="true" ;;
    -?*) die "[ERROR] Unknown option: $1" ;;
    *) break ;;
    esac
    shift
  done

  args=("$@")

  [[ -z "${vars_path-}" ]] && die "[ERROR] Missing required option: --vars-path"

  return 0
}

setup_colors() {
  if [[ -t 2 ]] && [[ -z "${NO_COLOR-}" ]] && [[ "${TERM-}" != "dumb" ]]; then
    NOFORMAT='\033[0m' RED='\033[0;31m' GREEN='\033[0;32m' ORANGE='\033[0;33m' BLUE='\033[0;34m' PURPLE='\033[0;35m' CYAN='\033[0;36m' YELLOW='\033[1;33m'
  else
    NOFORMAT='' RED='' GREEN='' ORANGE='' BLUE='' PURPLE='' CYAN='' YELLOW=''
  fi
}

msg() {
  echo >&2 -e "${1-}"
}

die() {
  local msg=$1
  local code=${2-1} # default exit status 1
  msg "$msg"
  exit "$code"
}

cleanup() {
  trap - SIGINT SIGTERM ERR EXIT
}

set -Eeuo pipefail
trap cleanup SIGINT SIGTERM ERR EXIT
setup_colors
parse_params "$@"

# --- End of CLI template ---

SVC_NAME=ki-cp-dns-server

ki_opt_root_path=""
ki_opt_scripts_path=""
ki_opt_bundle_path=""
ki_opt_venv_path=""

yq_cmd=""
jinja2_cmd=""

ki_etc_services_path=""
ki_tmp_root_path=""
ki_cp_ha_mode=""
ki_cp_ha_mode_vip=""
target_nodes=""
target_node_op=""
internal_network_extra_zone=""
internal_network_extra_zone_mode=""

svc_root_path=""

main() {
  require_file_exists "$vars_path"
  import_ki_opt_vars
  setup_cmd_vars
  require_directory_exists "$ki_opt_root_path"
  validate_ki_opt_directory

  ki_etc_services_path=$($yq_cmd '.ki_etc_services_path' < "$vars_path")
  ki_tmp_root_path=$($yq_cmd .ki_tmp_root_path < "$vars_path")
  ki_cp_ha_mode=$($yq_cmd .ki_cp_ha_mode < "$vars_path")
  ki_cp_ha_mode_vip=$($yq_cmd .ki_cp_ha_mode_vip < "$vars_path")
  target_nodes=$($yq_cmd -o json '.target_nodes' < "$vars_path")
  target_node_op=$($yq_cmd .target_node_op < "$vars_path")
  internal_network_extra_zone=$($yq_cmd '.internal_network_extra_zone' < "$vars_path")
  internal_network_extra_zone_mode=$($yq_cmd '.internal_network_extra_zone_mode // "zone"' < "$vars_path")
  ki_cp_dns_dnssec_validation=$($yq_cmd '.ki_cp_dns_dnssec_validation' < "$vars_path")

  svc_root_path="$ki_etc_services_path"/$SVC_NAME
  [[ $update = "false" ]] && require_not_setup $SVC_NAME

  disable_resolved

  docker load -i "$ki_opt_bundle_path"/ki-cp-service-images/"$(uname -m)"/$SVC_NAME.tar

  mkdir -p "$svc_root_path"

  local rendered_before
  local container_id_before
  rendered_before=$(checksum_of_directory "$svc_root_path")
  container_id_before=$(get_container_id)
  $jinja2_cmd --format yaml -o "$svc_root_path""/compose.yml" "$SCRIPT_DIR_PATH"/templates/compose.yml.j2 "$vars_path"
  $jinja2_cmd --format yaml -o "$svc_root_path""/named.conf.local" "$SCRIPT_DIR_PATH"/templates/named.conf.local.j2 "$vars_path"
  create_named_conf_options_file
  create_internal_network_zone_db_file
  if [[ $internal_network_extra_zone != "null" ]]; then
    create_internal_network_extra_zone_db_file
  fi

  local rendered_changed="false"
  [[ $(checksum_of_directory "$svc_root_path") != "$rendered_before" ]] && rendered_changed="true"

  # No down first. Recreating the container takes the dns server of the node
  # away for a second and a half, and every node of the cluster carries the vip
  # as its only nameserver, so on the node holding the vip that second and a
  # half is the whole cluster unable to resolve a name. compose replaces the
  # container by itself when compose.yml changed, which is the one change that
  # needs a replacement
  docker compose -f "$svc_root_path/compose.yml" up -d

  # A container compose replaced has read the new configuration already. One it
  # left alone has not, since named.conf and the zone files reach it as a bind
  # mount and nothing told it to look again
  [[ $rendered_changed = "true" && -n $container_id_before && $container_id_before = $(get_container_id) ]] &&
    reload

  # Restarting docker restarts every container of the node, the apiserver lb and
  # the keepalived holding the vip among them, so the daemon is left running
  # unless it really has something new to read
  local daemon_json_before
  daemon_json_before=$(checksum_of /etc/docker/daemon.json)
  $yq_cmd -i -o json -P '.dns = ["172.17.0.1"]' /etc/docker/daemon.json
  [[ $(checksum_of /etc/docker/daemon.json) != "$daemon_json_before" ]] && systemctl restart docker

  return 0
}

create_named_conf_options_file() {
  local servers_len
  local recursion
  local dnssec_validation
  servers_len=$($yq_cmd '.ki_cp_dns_server_upstream_servers | length' < "$vars_path")
  if [[ $servers_len -gt 0 ]]; then
    recursion="yes"
  else
    recursion="no"
  fi
  if [[ $ki_cp_dns_dnssec_validation = "true" ]]; then
    dnssec_validation="auto"
  else
    dnssec_validation="no"
  fi

  local tmp_file_path
  tmp_file_path="$ki_tmp_root_path"/tmp-templates-vars.yml
  touch "$tmp_file_path"
  $yq_cmd -o json -i ".upstream_servers = load(\"$vars_path\").ki_cp_dns_server_upstream_servers" "$tmp_file_path"
  $yq_cmd -o json -i ".recursion = \"$recursion\"" "$tmp_file_path"
  $yq_cmd -o json -i ".dnssec_validation = \"$dnssec_validation\"" "$tmp_file_path"
  $yq_cmd -o json -i ".response_policy_zone = \"$(response_policy_zone)\"" "$tmp_file_path"
  $jinja2_cmd --strict --format yaml -o "$svc_root_path""/named.conf.options" "$SCRIPT_DIR_PATH"/templates/named.conf.options.j2 "$tmp_file_path"
  rm "$tmp_file_path"
}

create_internal_network_zone_db_file() {
  local ns1_a_record_ip
  local ki_cp_a_record_ip
  local master_node_ip
  if [[ $ki_cp_ha_mode = "true" ]]; then
    ns1_a_record_ip=$ki_cp_ha_mode_vip
    ki_cp_a_record_ip=$ki_cp_ha_mode_vip
  else
    master_node_ip=$(get_ki_cp_master_node_ip)
    ns1_a_record_ip=$master_node_ip
    ki_cp_a_record_ip=$master_node_ip
  fi

  local tmp_file_path
  tmp_file_path="$ki_tmp_root_path"/tmp-templates-vars.yml
  touch "$tmp_file_path"
  $yq_cmd -i ".internal_network_zone = load(\"$vars_path\").internal_network_zone" "$tmp_file_path"
  $yq_cmd -i ".ns1_a_record_ip = \"$ns1_a_record_ip\"" "$tmp_file_path"
  $yq_cmd -i ".ki_cp_a_record_ip = \"$ki_cp_a_record_ip\"" "$tmp_file_path"
  $jinja2_cmd --strict --format yaml -o "$svc_root_path""/internal-network-zone-db" "$SCRIPT_DIR_PATH"/templates/internal-network-zone-db.j2 "$tmp_file_path"
  rm "$tmp_file_path"
}

create_internal_network_extra_zone_db_file() {
  local ns1_a_record_ip
  if [[ $ki_cp_ha_mode = "true" ]]; then
    ns1_a_record_ip=$ki_cp_ha_mode_vip
  else
    master_node_ip=$(get_ki_cp_master_node_ip)
    ns1_a_record_ip=$master_node_ip
  fi

  local tmp_file_path
  tmp_file_path="$ki_tmp_root_path"/tmp-templates-vars.yml
  touch "$tmp_file_path"
  $yq_cmd -i ".internal_network_extra_zone = load(\"$vars_path\").internal_network_extra_zone" "$tmp_file_path"
  $yq_cmd -i ".ns1_a_record_ip = \"$ns1_a_record_ip\"" "$tmp_file_path"
  $yq_cmd -i ".a_records = load(\"$vars_path\").internal_network_extra_zone_a_records" "$tmp_file_path"
  local template=internal-network-extra-zone-db.j2
  [[ $internal_network_extra_zone_mode = "rpz" ]] && template=internal-network-extra-zone-rpz-db.j2
  $jinja2_cmd --strict --format yaml -o "$svc_root_path""/internal-network-extra-zone-db" "$SCRIPT_DIR_PATH"/templates/$template "$tmp_file_path"
  rm "$tmp_file_path"
}

# The name of the response policy zone named.conf.options points at, or nothing
# when the extra zone is served as a zone of its own or there is none
response_policy_zone() {
  [[ $internal_network_extra_zone != "null" && $internal_network_extra_zone_mode = "rpz" ]] &&
    echo "rpz.$internal_network_extra_zone"

  return 0
}

# The first ki cp node that is not broken: a node of the broken_node group is
# left out of every play, and the one chosen here is the one everything
# resolves through, which must answer
get_ki_cp_master_node_ih() {
  if [[ $target_nodes = "null" ]] || [[ $target_nodes != "null" && $target_node_op = "add" ]]; then
    $yq_cmd '.groups.ki_cp_node - .ki_broken_nodes | .[0]' < "$vars_path"
  elif [[ $target_nodes != "null" && $target_node_op = "remove" ]]; then
    $yq_cmd "(.groups.ki_cp_node - .ki_broken_nodes) - $target_nodes | .[0]" < "$vars_path"
  else
    die "[ERROR] Invalid variable[\"target_nodes\"] or Invalid variable[\"target_node_op\"]"
  fi
}

get_ki_cp_master_node_ip() {
  local ih
  ih=$(get_ki_cp_master_node_ih)
  $yq_cmd '.internal_network_hosts.'"$ih"'.interfaces[0].ip' < "$vars_path"
}

# SIGHUP is what named takes as a reload of its configuration and of its zones.
# The container stays up and the socket stays open, so a query arriving while it
# rereads is answered rather than refused
reload() {
  docker compose -f "$svc_root_path/compose.yml" kill -s HUP bind9

  return 0
}

get_container_id() {
  [[ -f "$svc_root_path/compose.yml" ]] || return 0
  docker compose -f "$svc_root_path/compose.yml" ps -q bind9 2>/dev/null || true

  return 0
}

checksum_of() {
  local path=$1

  [[ -f $path ]] || { echo "absent"; return 0; }
  md5sum < "$path"

  return 0
}

# What the setup rendered, so that a run which changes nothing can leave the
# container where it is. compose notices a change to compose.yml by itself, but
# everything else here reaches the service as a bind mount and it has no way to
# know, which is why the service was taken down on every run whether or not
# there was anything new to read
checksum_of_directory() {
  local path=$1

  [[ ! -d $path ]] && { echo "absent"; return 0; }
  find "$path" -type f -exec md5sum {} + | sort | md5sum

  return 0
}

service_exists() {
  local svc_name=$1

  local ls_lines_len
  ls_lines_len=$(docker compose ls -a --filter name='^'"$svc_name"'$' | wc -l)
  if [[ $ls_lines_len = 2 ]]; then echo "true"; else echo "false"; fi

  return 0
}

require_not_setup() {
  local svc_name=$1

  [[ $(service_exists "$svc_name") = "true" ]] && die "[ERROR] Service[\"$svc_name\"] already setup"

  return 0
}

disable_resolved() {
  local result
  result=$("$ki_opt_scripts_path"/systemctl.sh exists "systemd-resolved")
  [[ $result = true ]] && "$ki_opt_scripts_path"/systemctl.sh disable systemd-resolved

  return 0
}

import_ki_opt_vars() {
  ki_opt_root_path=$(grep -oP  "^ki_opt_root_path: \K(.+)" < "$vars_path")
  ki_opt_scripts_path=$(grep -oP  "^ki_opt_scripts_path: \K(.+)" < "$vars_path")
  ki_opt_bundle_path=$(grep -oP  "^ki_opt_bundle_path: \K(.+)" < "$vars_path")
  ki_opt_venv_path=$(grep -oP  "^ki_opt_venv_path: \K(.+)" < "$vars_path")
}

setup_cmd_vars() {
  yq_cmd="$ki_opt_bundle_path/bin/$(uname -m)/yq"
  jinja2_cmd="$ki_opt_venv_path/bin/jinja2"
}

validate_ki_opt_directory() {
  require_directory_exists "$ki_opt_scripts_path"
  require_directory_exists "$ki_opt_bundle_path"
  require_directory_exists "$ki_opt_venv_path"

  return 0
}

require_file_exists() {
  local path=$1

  [[ ! -e $path ]] && die "[ERROR] No such file or directory of which path is \"$path\""
  [[ ! -f $path ]] && die "[ERROR] File[\"$path\"] is not a regular file"

  return 0
}

require_directory_exists() {
  local path=$1

  [[ ! -e $path ]] && die "[ERROR] No such file or directory of which path is \"$path\""
  [[ ! -d $path ]] && die "[ERROR] File[\"$path\"] is not a directory"

  return 0
}

main
