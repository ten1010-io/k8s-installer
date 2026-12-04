#!/usr/bin/env bash

SCRIPT_DIR_PATH=$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd -P)

print_usage() {
  cat <<EOF
Usage: $(basename "${BASH_SOURCE[0]}") [-h] [-v] [--vars-path path]
Available options:
-h, --help      Print this help and exit
-v, --verbose   Print script debug info
--vars-path     File path
EOF
  exit
}

parse_params() {
  vars_path=""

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

SVC_NAME=ki-cp-keepalived
# The units setup-keepalived.sh puts down for a carrier other than arp, in the
# one directory the removal of the service directory below does not reach
CARRIER_NAME=ki-cp-vip-carrier
UNIT_DIR_PATH=/etc/systemd/system
CARRIER_SERVICE_PATH="$UNIT_DIR_PATH"/$CARRIER_NAME.service
CARRIER_PATH_PATH="$UNIT_DIR_PATH"/$CARRIER_NAME.path
CARRIER_TIMER_PATH="$UNIT_DIR_PATH"/$CARRIER_NAME.timer

ki_opt_root_path=""
ki_opt_scripts_path=""
ki_opt_bundle_path=""
ki_opt_venv_path=""

yq_cmd=""
jinja2_cmd=""

ki_etc_services_path=""

etc_svc_root_path=""

main() {
  require_file_exists "$vars_path"
  import_ki_opt_vars
  setup_cmd_vars
  require_directory_exists "$ki_opt_root_path"
  validate_ki_opt_directory

  # Before the docker check: the units are of the host and are there whether or
  # not the daemon still is
  remove_carrier_units

  [[ $("$ki_opt_scripts_path/systemctl.sh" is-enabled docker) = "false" ]] && exit 0

  ki_etc_services_path=$($yq_cmd '.ki_etc_services_path' < "$vars_path")

  etc_svc_root_path="$ki_etc_services_path"/$SVC_NAME

  stop_service
  rm -rf "$etc_svc_root_path"

  return 0
}

# Keyed on the unit files so that a node that never had them is a no-op
remove_carrier_units() {
  [[ -f $CARRIER_PATH_PATH || -f $CARRIER_TIMER_PATH || -f $CARRIER_SERVICE_PATH ]] || return 0

  local unit
  for unit in $CARRIER_NAME.path $CARRIER_NAME.timer; do
    if [[ -f $UNIT_DIR_PATH/$unit && $("$ki_opt_scripts_path"/systemctl.sh exists "$unit") = "true" ]]; then
      "$ki_opt_scripts_path"/systemctl.sh disable "$unit"
      "$ki_opt_scripts_path"/systemctl.sh stop "$unit"
    fi
  done
  if [[ -f $CARRIER_SERVICE_PATH && $("$ki_opt_scripts_path"/systemctl.sh exists $CARRIER_NAME.service) = "true" ]]; then
    "$ki_opt_scripts_path"/systemctl.sh stop $CARRIER_NAME.service
  fi
  rm -f "$CARRIER_PATH_PATH" "$CARRIER_TIMER_PATH" "$CARRIER_SERVICE_PATH"
  "$ki_opt_scripts_path"/systemctl.sh reload

  return 0
}

# Takes the project down by its name when its compose file is gone. A node whose
# services directory was removed while the containers stayed - the reset of
# another installer, a directory deleted by hand - still lists the project, and
# "down" pointed at that directory fails with "no configuration file provided",
# which stops the reset that is there to clean exactly this up
stop_service() {
  [[ $(service_exists $SVC_NAME) = "true" ]] || return 0

  if [[ -f $etc_svc_root_path/compose.yml ]]; then
    docker compose --project-directory "$etc_svc_root_path" down
  else
    msg "[WARN] No compose file in \"$etc_svc_root_path\". Taking project[\"$SVC_NAME\"] down by its name"
    docker compose --project-name $SVC_NAME down
  fi

  return 0
}

service_exists() {
  local svc_name=$1

  local ls_lines_len
  ls_lines_len=$(docker compose ls -a --filter name='^'"$svc_name"'$' | wc -l)
  if [[ $ls_lines_len = 2 ]]; then echo "true"; else echo "false"; fi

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
