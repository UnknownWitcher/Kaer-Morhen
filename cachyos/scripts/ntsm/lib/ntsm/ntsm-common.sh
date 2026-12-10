#!/bin/bash
# ntsm-common.sh — shared helpers for ntsm-launch, ntsm-ctl, ntsm-watchdog.
# Not meant to be executed directly; sourced by the other ntsm scripts.

[[ -n "${NTSM_COMMON_SOURCED:-}" ]] && return 0
NTSM_COMMON_SOURCED=1

set -Eeuo pipefail

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
RED=''; YELLOW=''; GREEN=''; NC=''
if [ -t 1 ]; then
  RED='\033[0;31m'; YELLOW='\033[0;33m'; GREEN='\033[0;32m'; NC='\033[0m'
fi

NTSM_LOG_TAG="${NTSM_LOG_TAG:-NTSM}"

log_info()  { printf "[ %s ] %s\n" "${NTSM_LOG_TAG}" "$*"; }
log_warn()  { printf "${YELLOW}[ %s ]${NC} %s\n" "${NTSM_LOG_TAG}" "$*"; }
log_error() { printf "${RED}[ %s ]${NC} %s\n" "${NTSM_LOG_TAG}" "$*" >&2; }
log_done()  { printf "[ %s ]${GREEN} %s${NC}\n" "${NTSM_LOG_TAG}" "$*"; }

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
NTSM_STATE_DIR="/run/ntsm"
NTSM_NS_DIR="/run/netns"
NTSM_WG_DIR="/etc/wireguard"
NTSM_LOCK_DIR="/run/lock"
NTSM_WATCHDOG_BIN="/usr/local/libexec/ntsm-watchdog"
NTSM_WATCHDOG_UNIT="ntsm-watchdog.service"

profile_iface()     { printf 'wg-%s' "$1"; }
profile_log()       { printf '/var/log/ntsm-%s.log' "$1"; }
profile_lock()      { printf '%s/ntsm-%s.lock' "${NTSM_LOCK_DIR}" "$1"; }
profile_refs()      { printf '%s/%s.refs' "${NTSM_STATE_DIR}" "$1"; }
profile_user()      { printf '%s/%s.user' "${NTSM_STATE_DIR}" "$1"; }
profile_gw()        { printf '%s/%s.gateway' "${NTSM_STATE_DIR}" "$1"; }
profile_conf()      { printf '%s/%s.stripped.conf' "${NTSM_STATE_DIR}" "$1"; }
profile_netns_dir() { printf '/etc/netns/%s' "$1"; }

# ---------------------------------------------------------------------------
# Requirements
# ---------------------------------------------------------------------------
require_root() {
  if (( EUID != 0 )); then
    log_error "This command must be run as root (sudo)."
    exit 1
  fi
}

require_cmd() {
  local cmd
  for cmd in "$@"; do
    command -v "${cmd}" >/dev/null 2>&1 || {
      log_error "Required command '${cmd}' not found in PATH."
      exit 1
    }
  done
}

# ---------------------------------------------------------------------------
# Profile / config resolution
#
# resolve_profile sets globals: PROFILE, WG_CONF, WG_IFACE
# ---------------------------------------------------------------------------
resolve_profile() {
  local arg="$1" conf

  if [[ "${arg}" == /* ]]; then
    conf="${arg}"
  else
    conf="${NTSM_WG_DIR}/${arg%.conf}.conf"
  fi

  if [[ ! -f "${conf}" ]]; then
    log_error "WireGuard config not found: '${conf}'"
    exit 1
  fi

  PROFILE="$(basename "${conf}" .conf)"
  WG_CONF="${conf}"
  WG_IFACE="$(profile_iface "${PROFILE}")"

  if [[ ${#WG_IFACE} -gt 15 ]]; then
    log_error "Interface name '${WG_IFACE}' exceeds the 15-character kernel limit."
    log_error "Rename the config '${PROFILE}.conf' to something shorter."
    exit 1
  fi
}

# Warn (does not block) if the WireGuard config is more permissive than 0600,
# since it holds a PrivateKey/PresharedKey in plaintext.
check_conf_perms() {
  local conf="$1" mode owner
  mode="$(stat -c '%a' "${conf}" 2>/dev/null || echo '')"
  if [[ -n "${mode}" && "${mode}" != "600" ]]; then
    log_warn "'${conf}' has mode ${mode} (expected 600) — it contains a WireGuard private key."
  fi
  owner="$(stat -c '%U' "${conf}" 2>/dev/null || echo '')"
  if [[ -n "${owner}" && "${owner}" != "root" ]]; then
    log_warn "'${conf}' is not owned by root (owner: ${owner})."
  fi
}

# Parse Address / DNS / Endpoint / a health-check landmark out of a
# WireGuard config. Sets globals: WG_ADDR, WG_DNS, WG_ENDPOINT_HOST,
# WG_ENDPOINT_PORT, WG_LANDMARK.
parse_wg_config() {
  local conf="$1" raw_endpoint

  WG_ADDR="$(awk -F'=' '/^[[:space:]]*Address[[:space:]]*=/{gsub(/[[:space:]]/,"",$2); print $2; exit}' "${conf}")"
  WG_ADDR="${WG_ADDR%%,*}"

  WG_DNS="$(awk -F'=' '/^[[:space:]]*DNS[[:space:]]*=/{gsub(/[[:space:]]/,"",$2); print $2; exit}' "${conf}")"
  WG_DNS="${WG_DNS%%,*}"

  raw_endpoint="$(awk -F'=' '/^[[:space:]]*Endpoint[[:space:]]*=/{gsub(/[[:space:]]/,"",$2); print $2; exit}' "${conf}")"

  WG_ENDPOINT_HOST=""
  WG_ENDPOINT_PORT=""
  if [[ "${raw_endpoint}" =~ ^\[(.+)\]:([0-9]+)$ ]]; then
    WG_ENDPOINT_HOST="${BASH_REMATCH[1]}"
    WG_ENDPOINT_PORT="${BASH_REMATCH[2]}"
  elif [[ "${raw_endpoint}" =~ ^(.+):([0-9]+)$ ]]; then
    WG_ENDPOINT_HOST="${BASH_REMATCH[1]}"
    WG_ENDPOINT_PORT="${BASH_REMATCH[2]}"
  fi

  if [[ -z "${WG_ADDR}" ]]; then
    log_error "Could not parse 'Address' from '${conf}'."
    exit 1
  fi

  [[ -z "${WG_DNS}" ]] && \
    log_warn "No 'DNS' found in '${conf}' — namespace will have no DNS resolver."

  [[ -z "${WG_ENDPOINT_HOST}" ]] && \
    log_warn "Could not parse 'Endpoint' from '${conf}' — health monitoring for this profile will be disabled."

  # Health-check landmark: prefer a private-looking /32 host route from
  # AllowedIPs (the tunnel's own gateway, e.g. 10.0.0.1) over the public
  # internet, and NEVER the Endpoint address itself. Pinging the Endpoint
  # through a full-tunnel (0.0.0.0/0) route sends the ICMP packet back into
  # the tunnel toward the peer's own public IP, which most NAT/router setups
  # cannot hairpin back out — producing a false "down" reading regardless of
  # real tunnel health.
  WG_LANDMARK="$(awk -F'=' '/^[[:space:]]*AllowedIPs[[:space:]]*=/{print $2; exit}' "${conf}" \
    | tr ',' '\n' \
    | awk '{gsub(/[[:space:]]/,""); print}' \
    | awk -F/ '$2==32 && $1 !~ /^(0\.0\.0\.0|::)$/ {print $1; exit}')"

  if [[ -z "${WG_LANDMARK}" ]]; then
    WG_LANDMARK="1.1.1.1"
  fi
  return 0
}

# Strip interface-only keys wg setconf does not accept. Writes the result
# under /run/ntsm (tmpfs, root-only, mode 600) rather than /tmp, since the
# stripped copy still contains PrivateKey/PresharedKey.
write_stripped_conf() {
  local conf="$1" profile="$2" out
  mkdir -p "${NTSM_STATE_DIR}"
  out="$(profile_conf "${profile}")"
  ( umask 077; grep -Ev '^[[:space:]]*(Address|DNS|PostUp|PostDown)[[:space:]]*=' "${conf}" > "${out}" )
  printf '%s' "${out}"
}

# ---------------------------------------------------------------------------
# Locking — hold for the entire create-or-attach (or stop) decision, not
# just the mount step, to close the race between concurrent invocations for
# the same profile.
# ---------------------------------------------------------------------------
with_profile_lock() {
  local profile="$1"; shift
  mkdir -p "${NTSM_LOCK_DIR}"
  (
    flock -x 200
    "$@"
  ) 200>"$(profile_lock "${profile}")"
}

# ---------------------------------------------------------------------------
# Namespace mount propagation (needed for `ip netns` visibility across
# invocations of this script).
# ---------------------------------------------------------------------------
ensure_netns_mount() {
  mkdir -p "${NTSM_NS_DIR}"
  local is_mount
  is_mount="$(findmnt -no TARGET,PROPAGATION "${NTSM_NS_DIR}" 2>/dev/null || true)"
  if [[ -z "${is_mount}" ]]; then
    mount --bind "${NTSM_NS_DIR}" "${NTSM_NS_DIR}"
    mount --make-shared "${NTSM_NS_DIR}"
  elif ! grep -q shared <<<"${is_mount}"; then
    mount --make-shared "${NTSM_NS_DIR}"
  fi
}

namespace_exists() {
  ip netns list 2>/dev/null | grep -q "^${1}[[:space:](]"
}

ns_exec() {
  local profile="$1"; shift
  ip netns exec "${profile}" "$@"
}

# ---------------------------------------------------------------------------
# Ref counting
# ---------------------------------------------------------------------------
ref_count() {
  local f; f="$(profile_refs "$1")"
  [[ -f "${f}" ]] && cat "${f}" || echo 0
}

ref_increment() {
  local profile="$1" user="$2" landmark="$3" refs
  mkdir -p "${NTSM_STATE_DIR}"
  refs="$(ref_count "${profile}")"
  echo $(( refs + 1 )) > "$(profile_refs "${profile}")"
  echo "${user}"     > "$(profile_user "${profile}")"
  echo "${landmark}" > "$(profile_gw "${profile}")"
}

ref_decrement() {
  local profile="$1" refs new
  refs="$(ref_count "${profile}")"
  new=$(( refs - 1 ))
  (( new < 0 )) && new=0
  echo "${new}" > "$(profile_refs "${profile}")"
}

# ---------------------------------------------------------------------------
# Notifications
# ---------------------------------------------------------------------------
notify_user() {
  local profile="$1" urgency="$2" title="$3" body="$4"
  local user_file target_user target_uid
  user_file="$(profile_user "${profile}")"
  [[ -f "${user_file}" ]] || return 0
  target_user="$(cat "${user_file}")"
  target_uid="$(id -u "${target_user}" 2>/dev/null)" || return 0

  if ! sudo -u "${target_user}" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${target_uid}/bus" \
        notify-send -u "${urgency}" "${title}" "${body}" 2>/dev/null; then
    # Fallback so a real VPN-down event is never silently lost if the
    # desktop session/D-Bus is unavailable (e.g. an SSH-only login).
    logger -t ntsm -p daemon.warning "[${profile}] ${title}: ${body}" 2>/dev/null || true
  fi
}

# ---------------------------------------------------------------------------
# Namespace lifecycle
# ---------------------------------------------------------------------------
start_namespace() {
  local profile="$1" iface="$2" addr="$3" dns="$4" stripped_conf="$5" rsv_dir

  log_info "Building namespace '${profile}'"

  if [[ -e "${NTSM_NS_DIR}/${profile}" ]] && ! namespace_exists "${profile}"; then
    log_warn "Stale namespace handle found for '${profile}' — cleaning up"
    rm -f "${NTSM_NS_DIR}/${profile}"
  fi

  ensure_netns_mount
  ip netns add "${profile}"

  if [[ -n "${dns}" ]]; then
    rsv_dir="$(profile_netns_dir "${profile}")"
    mkdir -p "${rsv_dir}"
    printf 'nameserver %s\n' "${dns}" > "${rsv_dir}/resolv.conf"
    printf 'hosts: files dns\n'       > "${rsv_dir}/nsswitch.conf"
  fi

  ip link add "${iface}" type wireguard
  ip link set "${iface}" netns "${profile}"

  ns_exec "${profile}" wg setconf "${iface}" "${stripped_conf}"
  ns_exec "${profile}" ip addr add "${addr}" dev "${iface}"
  ns_exec "${profile}" ip link set "${iface}" mtu 1420 up
  ns_exec "${profile}" ip link set lo up
  ns_exec "${profile}" ip route add default dev "${iface}"

  log_done "Namespace '${profile}' is up"
}

stop_namespace() {
  local profile="$1" rsv_dir
  log_info "Tearing down namespace '${profile}'"
  ip netns del "${profile}" 2>/dev/null || true
  rsv_dir="$(profile_netns_dir "${profile}")"
  rm -f "${rsv_dir}/resolv.conf" "${rsv_dir}/nsswitch.conf"
  rmdir "${rsv_dir}" 2>/dev/null || true
  rm -f "$(profile_conf "${profile}")"
  log_done "Namespace '${profile}' removed"
}
