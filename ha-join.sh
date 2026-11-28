#!/usr/bin/env bash
# =============================================================================
# ha-join.sh — join THIS host to a running OkYouIn HA cluster as a database node (B-092,
# stage HA-07). Port of taranac deploy/dist/ha-join.sh (develop 522f14470), broker path.
# Patroni does the heavy lifting: with an empty data volume and the cluster in etcd, it
# CLONES this node from the primary and streams it. This script is the orchestration around it.
#
# On a database node of the cluster (one that holds the etcd CA: the seed, or a joined node):
#   ./lib/cluster-broker.py --node-name okyouin-node-2 --node-address 192.0.2.42
# It prints the command for this host. Here, in the OkYouIn bundle directory (an installed
# standalone server of the cluster's release — already in use or freshly installed):
#   ./ha-join.sh --broker 192.0.2.40:9443 --token <secret> --pin sha256:<fingerprint> \
#                [--confirm DISCARD-LOCAL-DATA] [--images okyouin-images-X.tar.zst] [--no-backup]
#
# Parameters
#   --broker H:P        the broker's address (editable: NAT, another name or port)
#   --token T           the join token the broker printed (never transmitted raw)
#   --pin sha256:F      the broker certificate's fingerprint (printed with the command)
#   (no --public-url, no --confirm TRUSTED-LINK: owner decision 2026-11-27; an older command's
#                       are ignored with a one-line notice) THIS node answers under its OWN address:
#                       its own system.base_url (the install fills it with https://<its IP>), read
#                       from its own database BEFORE that is replaced, else https://<this host's IP>
#                       — never another node's. Change it later:
#                       ./okyouin cluster public-url --node <n> --url <u>
#   Network requirement (not asked, stated in HA.md §2): PostgreSQL replication (5432) and
#                       Patroni's REST API (8008) are NOT encrypted between the nodes — join them
#                       by a private network or a VPN.
#   --confirm DISCARD-LOCAL-DATA  required when this node's own database holds real content:
#                       a replica is cloned from the primary, the local database cannot be kept
#                       (two separately seeded databases cannot be merged). A FULL pg_dump of it
#                       is taken first into ./pre-join-backup/ (OkYouIn's backup archive is
#                       configuration only — journals would be lost), with the old master key.
#   --no-backup         skip that dump (you took one another way)
#   --images FILE       load the release's image archive first (offline host): the HA database
#                       and etcd images are in it; SKIP_PULL=1 pulls nothing
#   --accept-unsynced-clock   the clock is kept by other means than NTP (checked by you)
#   --print-auth        with --token: print the X-OkYouIn-Join-Auth value it derives, then exit
#   --yes               accepted like every other step's (the statements are the --confirm words)
#   ADDRESS_NOT_LOCAL_OK=1 (environment)  this host is reached at the token's address through NAT
#
# What it checks BEFORE anything changes here (every refusal says what, why and how):
#   tools · NTP · what the local database holds (counted through
#   its own PostgreSQL) · the broker's pinned certificate · that the token names THIS host · the
#   release · the SAME host time zone as the seed (daily jobs run at HH:MM in it) · host ports
#   2379/2380/5432/8008 · the HA network plan · the images · every connection the cluster needs,
#   made from that network plan (replicator login on the leader, Patroni, etcd, this host's
#   own 2379/8008 hairpin) · the wrapped master key and etcd CA · a signed etcd certificate.
# Then: the dump → the local database discarded → .env, secrets/master_key, config/etcd-ca,
# config/etcd-tls written (OKYOUIN_HA=1) → `etcdctl member add` → the HA stack up → streaming →
# this node's api registers it (it consumes the token) → its public address set.
# A re-run with a fresh broker command finishes a join that stopped after the marker.
#
# DEVIATIONS from taranac: one way in (the broker; no --primary and no hand-copied .env:
# parameters only); each node's own public address (Q1, found, not asked); NTP and the time-zone check
# (owner); a full pg_dump instead of a configuration archive; the HA network plan for the
# probes (OkYouIn pins it only under HA); POSTGRES_PORT is dropped (HA always uses 5432); the
# joining etcd starts with the LIVE ring that `member add` prints; no version record in etcd
# (rolling update, HA-17); no mfa.enckey (OkYouIn has none).
# =============================================================================
set -euo pipefail

HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
cd "${HERE}"
ENV_FILE="${HERE}/.env"
PROJECT=okyouin
JOIN_TAG=ha-join
ORIG_ARGV=("$@")
ADMIT="./lib/cluster-broker.py --node-name <this node> --node-address <its address>   (on a database node of the cluster)"

PUBLIC_URL=""; PU_IGNORED=""; CONFIRMS=" "; NO_BACKUP=""; IMAGES_ARG=""; PRINT_AUTH=""; CLOCK_OK=""
_broker=""; _token=""; _pin=""
usage() { awk 'NR > 2 && /^# =====/ { exit } NR > 2 { sub(/^# ?/, ""); print }' "$0"; }
need_arg() { [ $# -ge 2 ] && [ -n "$2" ] || { echo "ha-join: $1 needs a value (./ha-join.sh --help)" >&2; exit 2; }; }
while [ $# -gt 0 ]; do
  case "$1" in
    --broker)      need_arg "$@"; _broker="$2"; shift 2 ;;
    --token)       need_arg "$@"; _token="$2"; shift 2 ;;
    --token=*)     _token="${1#--token=}"; shift ;;
    --pin)         need_arg "$@"; _pin="$2"; shift 2 ;;
    --public-url)  need_arg "$@"; PU_IGNORED=1; shift 2 ;;   # no longer an option: ignored (notice below)
    --public-url=*) PU_IGNORED=1; shift ;;
    --confirm)     need_arg "$@"; CONFIRMS="${CONFIRMS}$2 "; shift 2 ;;
    --confirm=*)   CONFIRMS="${CONFIRMS}${1#--confirm=} "; shift ;;
    --no-backup)   NO_BACKUP=1; shift ;;
    --images)      need_arg "$@"; IMAGES_ARG="$2"; shift 2 ;;
    --images=*)    IMAGES_ARG="${1#--images=}"; shift ;;
    --accept-unsynced-clock) CLOCK_OK=1; shift ;;
    --print-auth)  PRINT_AUTH=1; shift ;;
    # Every other step takes --yes (S8b-07); the statements this asks for are --confirm words, so it
    # changes nothing.
    --yes|-y)      shift ;;
    --node-name|--node-address|--primary|--join-token)
      echo "ha-join: $1 is not accepted: the node that admits named this machine when it started the broker, and it" >&2
      echo "  signs this machine's etcd certificate for THAT address. To change either, start the broker again there:" >&2
      echo "    ${ADMIT}" >&2
      exit 2 ;;
    -h|--help)     usage; exit 0 ;;
    *) echo "ha-join: unknown argument: $1 (./ha-join.sh --help)" >&2; exit 2 ;;
  esac
done

for f in lib/ha-join-common.sh lib/host-checks.sh lib/ha-compose.sh lib/ha-probe.sh lib/images.sh lib/env-secrets.sh lib/ha-etcd-ca.sh \
         docker-compose.yml docker-compose.ha.yml; do
  [ -f "${HERE}/${f}" ] || { echo "ha-join: ✗ ${f} is missing from this bundle (${HERE}). Nothing was changed. Unpack the release bundle of
  the cluster's version over this directory again (.env, secrets/ and config/ are not in it), then run the same command again." >&2; exit 1; }
done
# shellcheck source=lib/ha-join-common.sh
. "${HERE}/lib/ha-join-common.sh"
# shellcheck source=lib/host-checks.sh
. "${HERE}/lib/host-checks.sh"
# shellcheck source=lib/ha-compose.sh
. "${HERE}/lib/ha-compose.sh"
BROKER="${_broker}"; TOKEN="${_token}"; PIN="${_pin}"

# ── .env, read and written through its own inode (owner and mode 600 stay) ──
getenv() { grep -aE "^$1=" "${ENV_FILE}" 2>/dev/null | tail -1 | cut -d= -f2- | tr -d '\r' || true; }
# The upstream images a node runs (N1): the stock postgres and etcd under OkYouIn's own names
# (<prefix>-postgres:16-alpine, <prefix>-etcd:v3.5.17), as the compose files and the release
# archive name them; POSTGRES_IMAGE / OKYOUIN_ETCD_IMAGE in .env override them.
img_prefix() { local p; p="$(getenv OKYOUIN_IMAGE_PREFIX)"; printf '%s' "${p:-ghcr.io/taranaclabs/okyouin}"; }
pg_image()   { local i; i="$(getenv POSTGRES_IMAGE)"; printf '%s' "${i:-$(img_prefix)-postgres:16-alpine}"; }
etcd_image() { local i; i="$(getenv OKYOUIN_ETCD_IMAGE)"; printf '%s' "${i:-$(img_prefix)-etcd:v3.5.17}"; }
setenv() {  # <key> <value>
  local k="$1" v="$2" tmp
  tmp="$(umask 077; mktemp "${ENV_FILE}.XXXXXX")"
  K="${k}" V="${v}" awk 'BEGIN { k = ENVIRON["K"]; v = ENVIRON["V"] }
      index($0, k "=") == 1 { if (!done) print k "=" v; done = 1; next } { print }
      END { if (!done) print k "=" v }' "${ENV_FILE}" > "${tmp}"
  cat "${tmp}" > "${ENV_FILE}"; rm -f "${tmp}"
}
delenv() {  # <key>
  local tmp; tmp="$(umask 077; mktemp "${ENV_FILE}.XXXXXX")"
  K="$1" awk 'BEGIN { k = ENVIRON["K"] } index($0, k "=") == 1 { next } { print }' "${ENV_FILE}" > "${tmp}"
  cat "${tmp}" > "${ENV_FILE}"; rm -f "${tmp}"
}

compose() { docker compose --project-directory "${HERE}" --env-file "${ENV_FILE}" "$@"; }
F_BASE=(-f "${HERE}/docker-compose.yml")
F_HA=(-f "${HERE}/docker-compose.yml" -f "${HERE}/docker-compose.ha.yml")
PG_VOL="${PROJECT}_pg_data"; ETCD_VOL="${PROJECT}_etcd_data"; PG_CONTAINER=okyouin-db
PROBE_NET="okyouin-join-probe"
running() { [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = true ]; }
pg_scalar() {  # <sql> → a scalar, "" when unanswerable (never "0")
  { docker exec "${PG_CONTAINER}" psql -U okyouin -d okyouin -tAqc "$1" 2>/dev/null </dev/null || true; } | head -1 | tr -d '[:space:]'
}

# ── The ending: reported, whatever happens (taranac: a second `trap … EXIT` would silently
# replace this one — every cleanup lives HERE) ─────────────────────────────────
DB_STARTED_BY_US=0; PROBE_LISTENING=""; PROBE_NET_MADE=""
on_exit() {
  local rc=$?
  if [ "${rc}" -ne 0 ]; then
    broker_complete false "failed at step [${STEP_N}] ${STEP:-start} (exit ${rc})" || true
    # A refusal leaves the node as it was found: a database started only to count is stopped again.
    [ "${CHANGED}" = 1 ] || ! declare -F stop_db_if_ours >/dev/null || stop_db_if_ours || true
  fi
  [ -z "${PROBE_LISTENING}" ] || { ha_probe_listen_stop || true; }
  [ -z "${PROBE_NET_MADE}" ] || docker network rm "${PROBE_NET}" >/dev/null 2>&1 || true
  [ -z "${WORK}" ] || rm -rf "${WORK}"
  return 0
}
trap on_exit EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
JOIN_T0="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

if [ -n "${PRINT_AUTH}" ]; then
  [ -n "${TOKEN}" ] || { echo "ha-join: --print-auth needs --token <secret>." >&2; exit 2; }
  hkdf_b64 "${TOKEN}" "${JOIN_INFO_AUTH}"; echo
  exit 0
fi

# ── Arguments ─────────────────────────────────────────────────────────────────
for c in ${CONFIRMS}; do
  case "${c}" in
    DISCARD-LOCAL-DATA) ;;
    TRUSTED-LINK) note "--confirm TRUSTED-LINK is no longer needed and is ignored: nothing is asked to be confirmed (the network requirement: HA.md §2)." ;;
    *) fail "--confirm takes DISCARD-LOCAL-DATA (got '${c}'). Run the same command with the right word." ;;
  esac
done
[ -z "${PU_IGNORED}" ] || note "--public-url is no longer needed and is ignored: this node answers under its own address (found below; change it later with  ./okyouin cluster public-url --node <n> --url <u>)."
join_check_channel_args "${ADMIT}"
confirmed() { case "${CONFIRMS}" in *" $1 "*) return 0 ;; esac; return 1; }
again_with() {  # <word> → the operator's own command with --confirm <word> appended, shell-quoted
  # The join token is a secret: never printed back (it would sit in the scrollback and any log of
  # this terminal). A placeholder stands in its place, as taranac's refusals write it.
  local a hide=""
  printf '      %s' "$0"
  for a in ${ORIG_ARGV[@]+"${ORIG_ARGV[@]}"}; do
    if [ -n "${hide}" ]; then printf ' %s' '<the same token>'; hide=""; continue; fi
    case "${a}" in
      --token)   printf ' --token'; hide=1 ;;
      --token=*) printf ' %s' '--token=<the same token>' ;;
      *)         printf ' %q' "${a}" ;;
    esac
  done
  printf ' \\\n          --confirm %s\n' "$1"
}
[ -f "${ENV_FILE}" ] || fail "no .env in ${HERE}. This runs on an INSTALLED OkYouIn server of the cluster's release, from its bundle
  directory: install it first (./okyouin install, standalone; it may be used before it joins), then run the same command."
STATE="$(ha_state "${ENV_FILE}")"
RESUME=""
case "${STATE}" in
  witness) fail "this host is an HA witness (OKYOUIN_ROLE=witness in .env): a witness runs etcd only and holds no database.
  A database node joins from its own OkYouIn installation; on the witness the command is ./witness-join.sh." ;;
  converting) fail "this host ran ./lib/ha-convert.sh --prepare (its .env declares a cluster of its own, without OKYOUIN_HA=1).
  A node that JOINS a cluster must not be the seed of another one. Take it back first, then run the same command again:
      ./ha-deconvert.sh --abandon" ;;
  ha) RESUME=1 ;;
esac
join_work_dir

# =============================================================================
step "checking this host has what the join needs"
join_require_tools
[ -x "${HERE}/lib/ha-etcd-ca.sh" ] || chmod +x "${HERE}/lib/ha-etcd-ca.sh" 2>/dev/null || true
ok "docker + compose, curl (--pinnedpubkey), openssl, python3-cryptography, the bundle's HA files"

note "network requirement (HA.md §2): 5432 (PostgreSQL replication) and 8008 (Patroni REST) are not encrypted between the nodes — a private network or a VPN"

step "the clock"
JOIN_CLOCK=""
join_check_clock "${CLOCK_OK}"

# ── What this node holds — counted through its own PostgreSQL, before the broker is asked
# anything: asking a question must not use up the one-shot channel the answer is for. ──
PG_POPULATED=0
LOCAL_BASE_URL=""; LOCAL_USERS=""; LOCAL_APPS=""; LOCAL_MFA=""; LOCAL_LOGS=""; LOCAL_LOGS_EXACT=1; LOCAL_AUDIT=""
LOG_TABLES="radius_auth_log radius_acct_log agent_auth_log sso_auth_log"
pg_volume_populated() {  # 0 holds data · 1 empty or absent · 2 could not tell
  docker volume inspect "${PG_VOL}" >/dev/null 2>&1 || return 1
  local img listing rc=0; img="$(pg_image)"
  listing="$(docker run --rm -v "${PG_VOL}:/d:ro" "${img}" sh -c 'ls -A /d 2>/dev/null' </dev/null)" || rc=$?
  [ "${rc}" -eq 0 ] || return 2   # a failed probe is NOT an empty volume (taranac: fail-open trap)
  [ -n "${listing}" ] || return 1
  return 0
}
ensure_db_running() {
  running "${PG_CONTAINER}" && return 0
  compose "${F_BASE[@]}" up -d --no-deps postgres >/dev/null 2>&1 || return 1
  DB_STARTED_BY_US=1
  local _i
  for _i in $(seq 1 "${OKYOUIN_JOIN_DB_TRIES:-30}"); do
    docker exec "${PG_CONTAINER}" pg_isready -U okyouin -d okyouin >/dev/null 2>&1 && return 0
    sleep 2
  done
  return 1
}
count_rows() {  # <table> → exact existence decides, the planner's estimate sizes; "" = unknown
  local t="$1" present rows est
  present="$(pg_scalar "select to_regclass('public.${t}') is not null")"
  [ "${present}" = t ] || { [ -n "${present}" ] && echo 0; return 0; }
  rows="$(pg_scalar "select coalesce((select 1 from ${t} limit 1), 0)")"
  [ -n "${rows}" ] || return 0
  [ "${rows}" = 1 ] || { echo 0; return 0; }
  est="$(pg_scalar "select greatest(reltuples, 0)::bigint from pg_class where oid = 'public.${t}'::regclass")"
  case "${est}" in ''|*[!0-9]*|0) LOCAL_LOGS_EXACT=0; est=1 ;; esac   # never ANALYZEd: "some", never 0
  echo "${est}"
}
inventory_local_data() {
  local admin t n total=0 unknown=0
  admin="$(getenv INITIAL_ADMIN_USERNAME)"; admin="${admin:-admin}"
  LOCAL_USERS="$(pg_scalar "select count(*) from users where username <> '$(printf '%s' "${admin}" | tr '[:upper:]' '[:lower:]' | sed "s/'/''/g")'")"
  LOCAL_APPS="$(pg_scalar "select count(*) from applications")"
  LOCAL_MFA="$(pg_scalar "select count(*) from user_mfa")"
  LOCAL_AUDIT="$(count_rows audit_log)"
  for t in ${LOG_TABLES}; do
    n="$(count_rows "${t}")"
    [ -n "${n}" ] || { unknown=1; continue; }
    total=$((total + n))
  done
  [ "${unknown}" = 1 ] && LOCAL_LOGS="" || LOCAL_LOGS="${total}"
}
local_data_is_material() {  # 0 = needs the typed confirmation. "" (could not count) = "something".
  local v
  for v in "${LOCAL_USERS}" "${LOCAL_APPS}" "${LOCAL_MFA}" "${LOCAL_LOGS}"; do
    [ -n "${v}" ] || return 0
    [ "${v}" -gt 0 ] 2>/dev/null && return 0
  done
  return 1
}
fmt_count() { if [ -z "$1" ]; then printf 'could not be counted'; elif [ "${2:-1}" = 0 ]; then printf '≈%s' "$1"; else printf '%s' "$1"; fi; }
stop_db_if_ours() {
  [ "${DB_STARTED_BY_US}" = 1 ] || return 0
  compose "${F_BASE[@]}" stop postgres >/dev/null 2>&1 || true
  DB_STARTED_BY_US=0
  note "the database this script started for counting is stopped again"
}

if [ -z "${RESUME}" ]; then
  step "inspecting what this node currently holds"
  PG_PROBE=0; pg_volume_populated || PG_PROBE=$?
  case "${PG_PROBE}" in
    1) ok "there is no local database (${PG_VOL} is absent or empty) — nothing on this node to lose" ;;
    2) PG_POPULATED=1; note "the database volume ${PG_VOL} could not be read — treated as holding data (the confirmation below)" ;;
    0) PG_POPULATED=1
       if ensure_db_running; then
         [ "${DB_STARTED_BY_US}" = 1 ] && note "started this node's database to count what it holds"
         inventory_local_data
         LOCAL_BASE_URL="$(ha_db_base_url)"
       else
         note "this node's database would not start, so its contents could not be counted (look at: ./okyouin logs --tail 50 postgres)"
       fi ;;
  esac
  if [ "${PG_POPULATED}" = 1 ]; then
    cat <<HOLD

  This node already holds a database of its own:
      users              $(fmt_count "${LOCAL_USERS}")   (beyond the first administrator)
      applications       $(fmt_count "${LOCAL_APPS}")
      MFA enrolments     $(fmt_count "${LOCAL_MFA}")
      journal rows       $(fmt_count "${LOCAL_LOGS}" "${LOCAL_LOGS_EXACT}")   (RADIUS, Windows sign-in, SSO)
      audit rows         $(fmt_count "${LOCAL_AUDIT}" "${LOCAL_LOGS_EXACT}")
  Joining DISCARDS all of it: a replica is cloned from the cluster's primary, and two separately
  seeded databases cannot be merged. A full dump (pg_dump, journals included) and this node's
  current master key are kept in ./pre-join-backup/ first, unless --no-backup.

HOLD
    if local_data_is_material; then
      if ! confirmed DISCARD-LOCAL-DATA; then
        stop_db_if_ours
        fail "this node's database holds data (above) and discarding it was not confirmed. If that is what you want,
  run the same command with the confirmation:
$(again_with DISCARD-LOCAL-DATA)"
      fi
      ok "--confirm DISCARD-LOCAL-DATA given — proceeding, after a full dump"
    else
      ok "nothing beyond a fresh installation on this node — proceeding without a confirmation"
    fi
  fi
fi

# ── This node's own public address (nobody is asked: owner decision 2026-11-27) — found here,
# while this node's own database still holds its own system.base_url (the join replaces it by
# the cluster's); a finishing run reads what the first one recorded. ──
if [ -n "${RESUME}" ]; then
  PUBLIC_URL="$(sed -n 's/^public_url=//p' "${HERE}/config/ha-join.manifest" 2>/dev/null | tail -1)"
  OWN_URL_FROM="config/ha-join.manifest"
fi
if [ -z "${PUBLIC_URL}" ]; then
  [ -n "${RESUME}" ] && LOCAL_BASE_URL=""   # its database is the cluster's now: never another node's address
  _port="$(getenv OKYOUIN_HTTPS_PORT)"
  ha_own_public_url "${LOCAL_BASE_URL}" "${_port:-443}"
  PUBLIC_URL="${OWN_URL%/}"
fi
if [ -n "${PUBLIC_URL}" ]; then
  ok "this node will answer under ${PUBLIC_URL} (${OWN_URL_FROM}; change it later with  ./okyouin cluster public-url --node <n> --url <u>)"
else
  note "this node has no address to answer under (no system.base_url, no IPv4 address): it uses system.base_url until one is set"
fi

# ── The full dump — BEFORE the broker is contacted (taranac 7db91ea68) ──────────
# Once the pin is checked, any failure is reported to the broker, which then ends unless only the
# configuration was served: a dump that failed after the keys and the certificate were fetched
# closed the channel and burnt the token, so its own cure ("run the same command with
# --no-backup") could not work. The dump is of the LOCAL database and needs nothing from the
# cluster, so it is taken here, while the same command can still be run again.
BACKUP_DIR=""
# A finishing run keeps what the first one recorded.
[ -z "${RESUME}" ] || BACKUP_DIR="$(sed -n 's/^pre_join_backup=//p' "${HERE}/config/ha-join.manifest" 2>/dev/null | grep -v '^none$' || true)"
if [ -z "${RESUME}" ] && [ "${PG_POPULATED}" = 1 ]; then
  STAMP="$(date -u +%Y%m%dT%H%M%SZ)"; BACKUP_DIR="${HERE}/pre-join-backup/${STAMP}"
  if [ -n "${NO_BACKUP}" ]; then
    note "--no-backup given: no dump of the local database is taken"
  else
    step "a full dump of this node's database into pre-join-backup/${STAMP}/"
    ensure_db_running || fail "this node's database does not start, so it cannot be dumped (./okyouin logs --tail 50 postgres).
  Fix it, or take a dump another way and run the same command with --no-backup."
    size_mb="$(pg_scalar "select pg_database_size('okyouin') / 1048576")"
    free_mb="$(hc_free_mb "${HERE}")"
    if [ -n "${size_mb}" ] && [ -n "${free_mb}" ] && [ "${free_mb}" -le "${size_mb}" ] 2>/dev/null; then
      stop_db_if_ours
      fail "the database is ${size_mb} MiB and ${HERE} has ${free_mb} MiB free: the dump would not fit.
  Free space there, or take a dump another way and run the same command with --no-backup."
    fi
    ( umask 077; mkdir -p "${BACKUP_DIR}" )
    ( umask 077; : > "${BACKUP_DIR}/okyouin.dump" )
    docker exec "${PG_CONTAINER}" pg_dump -U okyouin -d okyouin -Fc </dev/null > "${BACKUP_DIR}/okyouin.dump" 2>"${WORK}/dump.err" \
      && [ -s "${BACKUP_DIR}/okyouin.dump" ] \
      && docker exec -i "${PG_CONTAINER}" pg_restore -l < "${BACKUP_DIR}/okyouin.dump" >/dev/null 2>>"${WORK}/dump.err" \
      || { stop_db_if_ours; fail "the dump of this node's database failed or does not read back (pg_dump/pg_restore: $(tail -2 "${WORK}/dump.err" | tr '\n' ' ')).
  Nothing was discarded, and the join channel was not opened. Fix the cause (disk space? ./okyouin logs --tail 50 postgres), or take a dump another way and
  run the same command with --no-backup."; }
    ok "pre-join-backup/${STAMP}/okyouin.dump ($(du -h "${BACKUP_DIR}/okyouin.dump" | cut -f1), pg_dump custom format, journals included)"
  fi
fi

# =============================================================================
step "verifying the broker's certificate fingerprint against --pin"
broker_pin "${ADMIT}"
ok "${BROKER} presents exactly the certificate the broker printed"

step "fetching the cluster configuration from the broker"
JOIN_BUNDLE_VERSION="$(join_bundle_version)"
broker_post /join/config "{\"bundle_version\": \"${JOIN_BUNDLE_VERSION}\"}" "${ADMIT}"
eval "$(JSON_FILE="${BROKER_RESP}" python3 - <<'PY'
import json, os, shlex, sys

with open(os.environ["JSON_FILE"], encoding="utf-8") as fh:
    cfg = json.load(fh).get("config") or {}
# Every key the shell reads is emitted, present or not (set -u then catches a shape we did not expect).
for key in ("OKYOUIN_CLUSTER_NAME", "OKYOUIN_CLUSTER_ID", "OKYOUIN_CLUSTER_FORMED_AT", "DB_HOSTS", "ETCD_HOSTS",
            "ETCD_INITIAL_CLUSTER", "ETCD_CLIENT_SCHEME", "PG_ALLOW_CIDR", "DB_CONNECT_TIMEOUT", "OKYOUIN_VERSION",
            "POSTGRES_PASSWORD", "POSTGRES_REPLICATION_PASSWORD", "SECRET_KEY", "RADIUS_INTERNAL_TOKEN",
            "PATRONI_REST_PASSWORD"):
    sys.stdout.write("CFG_%s=%s\n" % (key, shlex.quote(str(cfg.get(key, "")))))
for key in ("NODE_NAME", "NODE_ADDRESS", "NODE_ROLE", "HOST_TIMEZONE", "SEED_NODE_NAME", "SEED_NODE_ADDRESS"):
    sys.stdout.write("BRK_%s=%s\n" % (key, shlex.quote(str(cfg.get(key, "")))))
PY
)" || fail "the broker's configuration answer could not be read. Look at the broker's console."
[ -n "${BRK_NODE_NAME}" ] && [ -n "${BRK_NODE_ADDRESS}" ] \
  || fail "the broker did not say who this node is meant to be. Start it again with --node-name and --node-address (${ADMIT})."
[ "${BRK_NODE_ROLE}" != witness ] || fail "the broker was started for a WITNESS, not a database node. On the witness host run:
      ./witness-join.sh --broker ${BROKER} --token <the same token> --pin ${PIN}
  or start the broker again without --role witness for this database node."
for k in OKYOUIN_CLUSTER_NAME OKYOUIN_CLUSTER_ID DB_HOSTS ETCD_HOSTS ETCD_INITIAL_CLUSTER PG_ALLOW_CIDR OKYOUIN_VERSION \
         POSTGRES_PASSWORD POSTGRES_REPLICATION_PASSWORD SECRET_KEY RADIUS_INTERNAL_TOKEN PATRONI_REST_PASSWORD; do
  v="CFG_${k}"
  [ -n "${!v}" ] || fail "the broker served no ${k}: the node that admits is not a complete cluster node (its .env lacks it).
  Run ./lib/ha-convert.sh --continue there (it finishes a conversion), then start the broker again."
done
[ "${CFG_ETCD_CLIENT_SCHEME}" = https ] || fail "the cluster's etcd client scheme is '${CFG_ETCD_CLIENT_SCHEME:-unset}', not https. OkYouIn clusters are always
  secured (ha-convert.sh); the node that admits is not one. Check its .env (ETCD_CLIENT_SCHEME)."
[ "${JOIN_BUNDLE_VERSION}" = "${CFG_OKYOUIN_VERSION}" ] || fail "this host's bundle is ${JOIN_BUNDLE_VERSION:-unknown}, the cluster runs ${CFG_OKYOUIN_VERSION}: a node joins on the
  cluster's own release. Bring this standalone to it first (./okyouin update --from okyouin-bundle-${CFG_OKYOUIN_VERSION}.tar.gz),
  or install it from that bundle, then run the same command again."
NODE_NAME="${BRK_NODE_NAME}"; NODE_ADDRESS="${BRK_NODE_ADDRESS}"

# Is this the machine the token was issued FOR? (taranac: the command for one node pasted on
# a healthy member discarded its database.) Only this host knows where it is standing.
local_addr="$(getenv NODE_ADDRESS)"; local_name="$(getenv OKYOUIN_NODE_NAME)"
if [ -n "${local_addr}" ] && [ "${local_addr}" != "${NODE_ADDRESS}" ]; then
  fail "this command was issued for a DIFFERENT machine.
      the token names:  ${NODE_NAME} (${NODE_ADDRESS})
      this host is:     ${local_name:-<unnamed>} (${local_addr}, by its .env)
  You are on the wrong terminal: run it on ${NODE_ADDRESS}, or start the broker for THIS host:
      ./lib/cluster-broker.py --node-name <its declared name> --node-address ${local_addr}"
fi
al=0; join_address_is_local "${NODE_ADDRESS}" || al=$?
NAT=""
if [ "${al}" = 1 ]; then
  [ "${ADDRESS_NOT_LOCAL_OK:-}" = 1 ] || [ "$(getenv ADDRESS_NOT_LOCAL_OK)" = 1 ] || fail "the token names ${NODE_NAME} (${NODE_ADDRESS}), but no interface of this host has that address.
  Almost always the command was pasted on the wrong machine: run it on ${NODE_ADDRESS}.
  If the cluster really reaches THIS host at ${NODE_ADDRESS} (NAT in front of it), say so and run it again:
      ADDRESS_NOT_LOCAL_OK=1 ./ha-join.sh …   (the same arguments)"
  NAT=1; note "${NODE_ADDRESS} is not an address of this host — going on because ADDRESS_NOT_LOCAL_OK=1 (recorded in .env)"
fi
if [ -n "${RESUME}" ]; then
  [ "$(getenv OKYOUIN_CLUSTER_ID)" = "${CFG_OKYOUIN_CLUSTER_ID}" ] || fail "this node is already a member of ANOTHER cluster (OKYOUIN_HA=1, cluster id $(getenv OKYOUIN_CLUSTER_ID)), not of
  '${CFG_OKYOUIN_CLUSTER_NAME}' (${CFG_OKYOUIN_CLUSTER_ID}). A node leaves its cluster before it joins another (cluster tooling, HA-16);
  if this is the last database node of that cluster:  ./ha-deconvert.sh"
  [ "${local_addr}" = "${NODE_ADDRESS}" ] || fail "this node's .env carries no NODE_ADDRESS though it is marked HA; it is not a node this join can finish.
  Take it back to a standalone server first (./ha-deconvert.sh --force --confirm NO-OTHER-NODES), then run the same command."
  if running "${PG_CONTAINER}" && [ "$(pg_scalar 'select pg_is_in_recovery()')" = f ]; then
    fail "this node's database is a writable PRIMARY of this cluster: a join never runs on a node that leads.
  You are on the wrong terminal (the primary is where the broker runs); run the command on ${NODE_ADDRESS}'s replica-to-be."
  fi
  note "this node is marked HA in this cluster already (an earlier run got that far) — finishing the join"
fi
ok "this host is ${NODE_NAME} (${NODE_ADDRESS}) of cluster '${CFG_OKYOUIN_CLUSTER_NAME}', release ${CFG_OKYOUIN_VERSION}; seed ${BRK_SEED_NODE_NAME:-?} (${BRK_SEED_NODE_ADDRESS:-?})"

# This node's own 2379/8008 from its HA network plan — the first check once the broker has
# named this node's address (the join takes no address of its own), before the time zone,
# ports, images and the cluster probes (HA-08 D1: the one firewall rule found first).
step "this node's own 2379/8008, from its HA network plan (the host firewall)"
SELF_HAIRPIN_OK=""
HA_PROBE_IMAGE="$(pg_image)"
# shellcheck source=lib/ha-probe.sh
. "${HERE}/lib/ha-probe.sh"
PROBE_NET_MADE=1; PROBE_LISTENING=1   # on_exit removes both should this be interrupted
hrc=0; ha_probe_self_hairpin "${NODE_ADDRESS}" "$(getenv EDGE_NET_PREFIX | grep . || echo 10.254.90)" "${PROBE_NET}" || hrc=$?
PROBE_NET_MADE=""; PROBE_LISTENING=""
case "${hrc}" in
  0) SELF_HAIRPIN_OK=1; ok "${NODE_ADDRESS}:2379 and :8008 answer from this node's HA network plan" ;;
  1) fail "this node's own address ${NODE_ADDRESS} cannot be reached from its HA network plan on tcp/2379 and tcp/8008.
  Once joined, Patroni and the api dial this node's etcd (2379) and Patroni its own REST API (8008) at
  ${NODE_ADDRESS} from the Docker network; a host firewall that admits only the LAN drops that:
${HA_SELF_FINDINGS}
  Nothing was changed. Add that rule, then run the same command again (the broker keeps waiting)." ;;
  *) note "not checked yet (${HA_SELF_FINDINGS}); the connection checks below try again" ;;
esac

# The same host time zone as the seed: the system zone IS the host's (the architecture notes,
# "Time zone"); daily jobs run at HH:MM in it and journals show times in it, so two zones in one
# cluster shift schedules and displayed times depending on which node the leader is.
TZ_HERE="$(hc_timezone)"
if [ "${TZ_HERE:-?}" != "${BRK_HOST_TIMEZONE:-?}" ] || [ -z "${TZ_HERE}" ]; then
  fail "this host's time zone is '${TZ_HERE:-unknown}', the seed's is '${BRK_HOST_TIMEZONE:-unknown}'.
  Why: OkYouIn's system time zone is the host's; daily jobs run at their HH:MM in it and the console shows
  times in it, so every node of a cluster must run in the same zone (or schedules move with the leader).
  How: give this host the seed's zone, then run the same command again (the broker keeps waiting):
      sudo timedatectl set-timezone ${BRK_HOST_TIMEZONE:-<the seed zone>}
  (A host with no named zone — /etc/localtime not a link into zoneinfo — gets one the same way.)"
fi
ok "time zone ${TZ_HERE}, the same as the seed's"

# ── Host ports, the address plan, the images ──────────────────────────────────
step "host ports, the HA network plan and the images"
busy=""
for p in 2379 2380 5432 8008; do
  if [ -n "${RESUME}" ]; then case "${p}" in 2379|2380) running okyouin-etcd && continue ;; 5432|8008) running "${PG_CONTAINER}" && continue ;; esac; fi
  hrc=0; holders="$(hc_port_holders "${p}" tcp)" || hrc=$?
  [ "${hrc}" != 2 ] || { warn "ss is not installed: the host ports 2379, 2380, 5432 and 8008 were not checked."; break; }
  [ -z "${holders}" ] || busy="${busy} ${p}/tcp"
done
[ -z "${busy}" ] || fail "these host ports, which a database node of the cluster publishes, are in use:${busy}.
  Under HA every node uses 2379/2380 (etcd), 5432 (PostgreSQL) and 8008 (Patroni) — they are not configurable.
  See who holds them:  sudo ss -ltnp 'sport = :<port>'  — free them, then run the same command again."
if [ -n "$(getenv POSTGRES_PORT)" ]; then
  note "POSTGRES_PORT=$(getenv POSTGRES_PORT) in .env is dropped at the join: a cluster node always publishes PostgreSQL on 5432"
fi
prefix="$(getenv EDGE_NET_PREFIX)"; prefix="${prefix:-10.254.90}"
clash=""
for id in $(docker network ls -q 2>/dev/null); do
  nname="$(docker network inspect -f '{{.Name}}' "${id}" 2>/dev/null || true)"
  case "${nname}" in "${PROJECT}_default"|"${PROJECT}_edge"|"${PROBE_NET}") continue ;; esac
  for s in $(docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}} {{end}}' "${id}" 2>/dev/null || true); do
    PFX="${prefix}" S="${s}" python3 -c '
import ipaddress, os, sys
try:
    a = ipaddress.ip_network(os.environ["PFX"] + ".32/27"); b = ipaddress.ip_network(os.environ["S"], strict=False)
except ValueError:
    sys.exit(1)
sys.exit(0 if a.version == b.version and a.overlaps(b) else 1)' && clash="${clash}      ${nname} ${s}"$'\n'
  done
done
[ -z "${clash}" ] || fail "the HA network plan ${prefix}.32/27 (EDGE_NET_PREFIX=${prefix}) overlaps a Docker network of this host:
${clash}  The stack could not start on it after the join. Pick a free prefix for THIS node (three octets; each node
  has its own), e.g.  EDGE_NET_PREFIX=10.254.91  in .env, then  ./okyouin up -d  (the edge network moves), and run
  the same command again."
IMG_ARCHIVE_NAME_HINT="okyouin-images-${CFG_OKYOUIN_VERSION}.tar.zst"
# shellcheck source=lib/images.sh
. "${HERE}/lib/images.sh"
pfx="$(getenv OKYOUIN_IMAGE_PREFIX)"; pfx="${pfx:-ghcr.io/taranaclabs/okyouin}"
pg_ha_img="$(getenv OKYOUIN_POSTGRES_HA_IMAGE)"; pg_ha_img="${pg_ha_img:-${pfx}-postgres-ha:${CFG_OKYOUIN_VERSION}}"
ETCD_IMAGE="$(etcd_image)"
refs=()
mapfile -t refs < <(OKYOUIN_VERSION="${CFG_OKYOUIN_VERSION}" compose "${F_BASE[@]}" config --images 2>/dev/null | sed '/^$/d' | grep -vxF "$(pg_image)" || true)
# + the etcd agent of the overlay (HA-18), this release's.
refs+=("${pg_ha_img}" "${ETCD_IMAGE}" "${pfx}-etcd-agent:${CFG_OKYOUIN_VERSION}")
missing=()
if [ -n "${IMAGES_ARG}" ]; then
  IMAGES_ARG="$(img_abs_path "${IMAGES_ARG}" "${OKYOUIN_CALLER_PWD:-${PWD}}")"
  img_check_archive "${IMAGES_ARG}" || fail "the image archive was refused (above)."
  note "${IMAGES_ARG##*/}: ${IMG_VERIFY_NOTE}"
  img_load_archive "${IMAGES_ARG}" || fail "the image archive could not be loaded (above)."
  mapfile -t missing < <(img_missing "${refs[@]}")
  [ ${#missing[@]} -eq 0 ] || { img_refuse_missing archive "${IMAGES_ARG}" "./ha-join.sh …" "${missing[@]}" || true
    fail "the images above are still missing (only loaded images changed)."; }
else
  mapfile -t missing < <(img_missing "${refs[@]}")
  if [ ${#missing[@]} -gt 0 ] && [ "${SKIP_PULL:-0}" = 1 ]; then
    img_refuse_missing skip-pull "" "./ha-join.sh … " "${missing[@]}" || true
    fail "the images a cluster node runs are not on this host."
  elif [ ${#missing[@]} -gt 0 ]; then
    note "pulling ${missing[*]} (the running stack is not touched) ..."
    for r in "${missing[@]}"; do docker pull -q "${r}" >/dev/null || true; done
    mapfile -t missing < <(img_missing "${refs[@]}")
    [ ${#missing[@]} -eq 0 ] || { img_refuse_pull_failed "./ha-join.sh …" "${missing[@]}" || true
      fail "the images a cluster node runs could not be pulled (only downloaded layers changed)."; }
  fi
fi
ok "2379, 2380, 5432 and 8008 free; ${prefix}.32/27 free; every image of a cluster node is here (${#refs[@]})"

# ── Reachability: every connection this node will make, made once NOW, from the network
# plan the converted node runs on (a throwaway network with the overlay's addresses). ──
step "every connection the cluster needs, from this node's HA network plan"
docker network rm "${PROBE_NET}" >/dev/null 2>&1 || true
docker network create --driver bridge --subnet "${prefix}.32/27" --ip-range "${prefix}.48/28" --gateway "${prefix}.33" \
    "${PROBE_NET}" >/dev/null 2>"${WORK}/net.err" \
  || fail "the probe network on the HA plan ${prefix}.32/27 could not be created (Docker's words: $(head -2 "${WORK}/net.err" | tr '\n' ' ')).
  When it says 'overlaps', this node's current stack network holds that range: set another EDGE_NET_PREFIX
  for this node in .env, ./okyouin up -d, then run the same command again."
PROBE_NET_MADE=1
HA_PROBE_STACK_NET="${PROBE_NET}"
HA_PROBE_IMAGE="$(pg_image)"
# shellcheck source=lib/ha-probe.sh
. "${HERE}/lib/ha-probe.sh"
HA_PROBE_PASSWORD="${CFG_POSTGRES_REPLICATION_PASSWORD}"
ha_probe_network
REFUSALS=""; WARNINGS=""
finding() {  # <refusal|warning> <headline> <host> <port> <source as the target sees it> [cure]
  local text="  ✗ $2 — ${PROBE_CLASS}" line first=1
  while IFS= read -r line; do [ -n "${line}" ] && text+=$'\n'"      | ${line}"; done < <(printf '%s\n' "${PROBE_DETAIL}" | head -3)
  while IFS= read -r line; do
    if [ -n "${first}" ]; then text+=$'\n'"      cure: ${line}"; first=""; else text+=$'\n'"      ${line}"; fi
  done < <(if [ -n "${6:-}" ]; then printf '%s\n' "$6"; elif [ "$PROBE_CLASS" = auth ]; then ha_probe_auth_cure "$3"; else ha_probe_cure "$3" "$4" "$5"; fi)
  if [ "$1" = refusal ]; then REFUSALS+="${text}"$'\n'; else WARNINGS+="${text}"$'\n'; fi
}
members=""; not_joined=" "
for hp in $(printf '%s' "${CFG_DB_HOSTS}" | tr ',' ' '); do
  h="${hp%:*}"; [ "${h}" = "${NODE_ADDRESS}" ] && continue
  if ha_probe_http "${h}" 8008 /cluster > "${WORK}/patroni.json"; then
    members="$(python3 -c '
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    raise SystemExit(0)
for m in d.get("members") or []:
    print("\t".join(str(m.get(k, "")) for k in ("role", "host", "port", "name")))
' "${WORK}/patroni.json")"
    [ -n "${members}" ] && { ok "Patroni on ${h} named the cluster's members"; break; }
  fi
  finding refusal "Patroni on ${h}:8008 (the cluster's member list)" "${h}" 8008 "${NODE_ADDRESS}"
done
if [ -z "${members}" ]; then
  REFUSALS="  no declared database node's Patroni answered on 8008, so the leader this node clones from is unknown:
${REFUSALS}"
else
  REFUSALS=""
  while IFS=$'\t' read -r role host port name; do
    [ -n "${host}" ] || continue
    [ "${host}" = "${NODE_ADDRESS}" ] && continue
    lc=warning; [ "${role}" = leader ] && lc=refusal
    port="${port:-5432}"
    if ha_probe_login "${host}" "${port}"; then ok "${name} (${host}, ${role}): replicator logs in on ${port} and may replicate"
    else finding "${lc}" "${name} (${host}, ${role}): the replication login on ${port}" "${host}" "${port}" "${NODE_ADDRESS}"; fi
    if ha_probe_tcp "${host}" 8008; then ok "${name} (${host}): Patroni's 8008 answers"
    else finding "${lc}" "${name} (${host}, ${role}): Patroni on 8008" "${host}" 8008 "${NODE_ADDRESS}"; fi
  done <<< "${members}"
  for hp in $(printf '%s' "${CFG_DB_HOSTS}" | tr ',' ' '); do
    h="${hp%:*}"; [ "${h}" = "${NODE_ADDRESS}" ] && continue
    printf '%s\n' "${members}" | awk -F'\t' -v h="${h}" '$2 == h { f = 1 } END { exit !f }' \
      || { note "${h}: declared, not a member yet — not probed"; not_joined="${not_joined}${h} "; }
  done
fi
for hp in $(printf '%s' "${CFG_ETCD_HOSTS}" | tr ',' ' '); do
  h="${hp%:*}"; [ "${h}" = "${NODE_ADDRESS}" ] && continue
  case "${not_joined}" in *" ${h} "*) continue ;; esac
  for p in 2379 2380; do
    if ha_probe_tcp "${h}" "${p}"; then ok "etcd on ${h}:${p} answers"
    else finding refusal "etcd on ${h}:${p}" "${h}" "${p}" "${NODE_ADDRESS}"; fi
  done
done
subnet="$(ha_probe_docker_subnet)"
for sp in 2379 8008; do
  [ -z "${SELF_HAIRPIN_OK}" ] || break   # checked first, right after the broker named this node
  lrc=0; ha_probe_listen_start "${sp}" || lrc=$?
  if [ "${lrc}" = 0 ] || [ "${lrc}" = 2 ]; then
    [ "${lrc}" = 0 ] && PROBE_LISTENING=1
    if ha_probe_tcp "${NODE_ADDRESS}" "${sp}"; then ok "this node's own ${NODE_ADDRESS}:${sp} is reachable from the HA network plan"
    else finding refusal "this node's own ${NODE_ADDRESS}:${sp}, from the HA network plan" "${NODE_ADDRESS}" "${sp}" \
           "the Docker network ${subnet}" "$(ha_probe_self_cure "${NODE_ADDRESS}" "${subnet}")"; fi
    [ "${lrc}" = 0 ] && { ha_probe_listen_stop; PROBE_LISTENING=""; }
  else
    PROBE_CLASS=other
    finding refusal "a stand-in listener on this host's port ${sp}" "${NODE_ADDRESS}" "${sp}" "the Docker network"
  fi
done
docker network rm "${PROBE_NET}" >/dev/null 2>&1 || true; PROBE_NET_MADE=""
[ -z "${WARNINGS}" ] || printf '%s\n%s%s\n' "ha-join: ⚠ a database member other than the leader is not reachable from here:" "${WARNINGS}" \
  "ha-join:   the clone reads from the leader only, so the join goes on; after a failover to that member this node cannot follow it until it is fixed." >&2
if [ -n "${REFUSALS}" ]; then
  stop_db_if_ours
  fail "this node cannot make every connection the cluster needs:
${REFUSALS}  Fix the above, then run the same command again (the broker keeps waiting)."
fi
ok "every connection this node needs answered"

# ── The cluster's keys and this node's certificate: fetched and checked, staged in WORK ──
step "receiving the cluster's wrapped keys (master key, etcd CA)"
broker_post /join/secrets '{}' "${ADMIT}"
STAGE="${WORK}/stage"; ( umask 077; mkdir -p "${STAGE}/ca" "${STAGE}/tls" )
for pair in master_key:master_key etcd_ca_key:ca/ca.key etcd_ca_crt:ca/ca.crt; do
  field="${pair%%:*}"; out="${STAGE}/${pair#*:}"
  blob="$(json_field "${BROKER_RESP}" "${field}")"
  [ -n "${blob}" ] || fail "the broker served no ${field}. Look at its console (its node may lack the CA or the master key)."
  ( umask 077; unwrap_secret "${TOKEN}" "${blob}" > "${out}" ) || fail "the cluster's ${field} could not be unwrapped (above)."
done
MK="$(tr -d '\r\n' < "${STAGE}/master_key")"
printf '%s' "${MK}" | grep -Eqx '[A-Za-z0-9_-]{43}=' || fail "the unwrapped master key is not a Fernet key; refusing a key that would make every stored secret unreadable here."
[ "$(openssl pkey -pubout -in "${STAGE}/ca/ca.key" 2>/dev/null)" = "$(openssl x509 -noout -pubkey -in "${STAGE}/ca/ca.crt" 2>/dev/null)" ] \
  || fail "the etcd CA key the broker sent does not belong to its CA certificate. Look at the broker's node (config/etcd-ca)."
ok "master key and etcd CA unwrapped and checked (never in plaintext on the wire)"

step "this node's etcd certificate (its key stays here, only a request travels)"
CSR_PATH="$(bash "${HERE}/lib/ha-etcd-ca.sh" make-csr "${STAGE}/tls" "okyouin-etcd-${NODE_NAME}")" \
  || fail "could not make this node's etcd key and request in ${STAGE}/tls (openssl, above)."
CSR_BODY="$(CSR_FILE="${CSR_PATH}" python3 -c 'import json, os, sys; sys.stdout.write(json.dumps({"csr": open(os.environ["CSR_FILE"], encoding="utf-8").read()}))')"
broker_post /join/sign-csr "${CSR_BODY}" "${ADMIT}"
json_field "${BROKER_RESP}" certificate > "${STAGE}/tls/etcd-server.crt"
json_field "${BROKER_RESP}" ca > "${STAGE}/tls/ca.crt"
rm -f "${CSR_PATH}"
grep -q 'BEGIN CERTIFICATE' "${STAGE}/tls/etcd-server.crt" || fail "the broker's answer held no certificate. Look at its console."
cmp -s "${STAGE}/tls/ca.crt" "${STAGE}/ca/ca.crt" || fail "the CA that signed this node's certificate is not the CA the broker handed over. Look at its node's config/etcd-ca."
openssl verify -CAfile "${STAGE}/tls/ca.crt" "${STAGE}/tls/etcd-server.crt" >/dev/null 2>&1 \
  || fail "the signed certificate does not verify against the cluster's CA."
[ "$(openssl x509 -noout -pubkey -in "${STAGE}/tls/etcd-server.crt" 2>/dev/null)" = "$(openssl pkey -pubout -in "${STAGE}/tls/etcd-server.key" 2>/dev/null)" ] \
  || fail "the signed certificate does not match the key made here; run the same command again (a fresh key and request)."
openssl x509 -in "${STAGE}/tls/etcd-server.crt" -noout -text 2>/dev/null | grep -A1 'Subject Alternative Name' \
  | grep -Eq "(IP Address|DNS):${NODE_ADDRESS}(,|$)" || fail "the signed certificate does not name ${NODE_ADDRESS}. Look at the broker's console."
ok "etcd certificate signed for ${NODE_ADDRESS} by the cluster's CA"

# =============================================================================
# From here this host changes. Every reversible thing above has succeeded.
# =============================================================================
if [ -z "${RESUME}" ]; then
  # The current master key and .env go with the dump: the dump's secrets are sealed with the
  # OLD key, which the join replaces by the cluster's. Kept even with --no-backup (it is tiny).
  STAMP="${STAMP:-$(date -u +%Y%m%dT%H%M%SZ)}"; BACKUP_DIR="${BACKUP_DIR:-${HERE}/pre-join-backup/${STAMP}}"
  ( umask 077; mkdir -p "${BACKUP_DIR}"
    [ -f "${HERE}/secrets/master_key" ] && cp -p "${HERE}/secrets/master_key" "${BACKUP_DIR}/master_key.previous"
    cp -p "${ENV_FILE}" "${BACKUP_DIR}/env.previous"
    cat > "${BACKUP_DIR}/README.txt" <<README
What ${NODE_NAME} held before it joined cluster '${CFG_OKYOUIN_CLUSTER_NAME}' (ha-join.sh, ${STAMP}).
  okyouin.dump          pg_dump -Fc of its whole database (journals included) — when it was taken
  master_key.previous   the master key that dump's secrets are sealed with (NOT the cluster's)
  env.previous          its .env before the join
Keep it like a master key. To look into the dump on any PostgreSQL 16:  pg_restore -l okyouin.dump
To bring that database back, this node must first leave the cluster and be a standalone server
again with master_key.previous as secrets/master_key; then, from the bundle directory, into its database:
  ./okyouin exec -T postgres pg_restore -U okyouin -d okyouin --clean --if-exists < okyouin.dump
README
  )
  changing "This host CHANGED: its local database is being discarded (the dump and the old master key are in ${BACKUP_DIR#"${HERE}/"}/; .env not yet changed). Run the same command again with a fresh broker command to go on."
  step "discarding this node's local database (Patroni clones it from the primary)"
  if [ "${PG_POPULATED}" = 1 ]; then
    compose "${F_BASE[@]}" down --remove-orphans >/dev/null 2>&1 || true
    docker volume rm "${PG_VOL}" >/dev/null 2>&1 || true
    if docker volume inspect "${PG_VOL}" >/dev/null 2>&1; then
      fail "the database volume ${PG_VOL} could not be removed — a container still uses it: $(docker ps -a --filter "volume=${PG_VOL}" --format '{{.Names}}' 2>/dev/null | paste -sd' ' -)
  Remove those containers (./okyouin down removes the stack's), then run the same command with a fresh broker command."
    fi
    ok "${PG_VOL} removed — this node starts from a clean data directory"
  else
    compose "${F_BASE[@]}" down --remove-orphans >/dev/null 2>&1 || true
    ok "the stack is stopped (there was no local database to discard)"
  fi
else
  changing "This host is marked HA (an earlier run). Run the same command again with a fresh broker command to go on."
  step "this node's earlier partial join"
  if running "${PG_CONTAINER}" && [ "$(pg_scalar "select coalesce((select status from pg_stat_wal_receiver limit 1), 'none')")" = streaming ]; then
    ok "its database streams from the primary already — kept"
  else
    compose "${F_HA[@]}" down --remove-orphans >/dev/null 2>&1 || true
    docker volume rm "${PG_VOL}" >/dev/null 2>&1 || true
    docker volume inspect "${PG_VOL}" >/dev/null 2>&1 && fail "the database volume ${PG_VOL} (a partial clone) could not be removed: docker ps -a --filter volume=${PG_VOL}"
    ok "the partial clone is removed; Patroni clones again"
  fi
fi
# etcd data from a prior life is stale membership, never data worth keeping (taranac #32).
if docker volume inspect "${ETCD_VOL}" >/dev/null 2>&1; then
  docker rm -f okyouin-etcd >/dev/null 2>&1 || true
  docker volume rm "${ETCD_VOL}" >/dev/null 2>&1 \
    || fail "the stale etcd volume ${ETCD_VOL} could not be removed: docker ps -a --filter volume=${ETCD_VOL}"
  note "a previous etcd state (${ETCD_VOL}) was removed — this member starts clean"
fi

step "this node's .env, master key, etcd CA and certificate"
changing "This host CHANGED: the local database is gone, .env is being rewritten (.env.bak-* holds the previous one). Run the same command again with a fresh broker command to go on."
( umask 077; cp -p "${ENV_FILE}" "${ENV_FILE}.bak-$(date -u +%Y%m%dT%H%M%SZ)" )
setenv OKYOUIN_NODE_NAME "${NODE_NAME}"
setenv NODE_ADDRESS "${NODE_ADDRESS}"
setenv ETCD_NAME "${NODE_NAME}"
[ -z "${NAT}" ] || setenv ADDRESS_NOT_LOCAL_OK 1
for k in OKYOUIN_CLUSTER_NAME OKYOUIN_CLUSTER_ID OKYOUIN_CLUSTER_FORMED_AT DB_HOSTS ETCD_HOSTS PG_ALLOW_CIDR OKYOUIN_VERSION \
         POSTGRES_PASSWORD POSTGRES_REPLICATION_PASSWORD SECRET_KEY RADIUS_INTERNAL_TOKEN PATRONI_REST_PASSWORD; do
  v="CFG_${k}"; [ -n "${!v}" ] && setenv "${k}" "${!v}"
done
setenv DB_CONNECT_TIMEOUT "${CFG_DB_CONNECT_TIMEOUT:-3}"
setenv ETCD_PEER_SCHEME https
setenv ETCD_PEER_AUTO_TLS true
setenv ETCD_CLIENT_SCHEME https
setenv ETCD_SERVER_CERT_FILE /etc/etcd/tls/etcd-server.crt
setenv ETCD_SERVER_KEY_FILE /etc/etcd/tls/etcd-server.key
setenv ETCD_CLIENT_CACERT /etc/etcd/tls/ca.crt
delenv POSTGRES_PORT
delenv OKYOUIN_HA_SEED
# The master key: the cluster's, as a file (the compose secret), secured as install.sh does.
( umask 077; mkdir -p "${HERE}/secrets" )
chmod 700 "${HERE}/secrets" 2>/dev/null || true
( umask 077; printf '%s\n' "${MK}" > "${HERE}/secrets/master_key.join" ) && mv -f "${HERE}/secrets/master_key.join" "${HERE}/secrets/master_key"
# shellcheck source=lib/env-secrets.sh
. "${HERE}/lib/env-secrets.sh"
# This node's own files group (node-local, never from the cluster: rc4 R4-02) — created when
# missing where this run may (root / sudo), its gid -> .env OKYOUIN_FILES_GID (the api's group_add).
files_group_setup "${ENV_FILE}"
# Off a terminal too (a scripted join): the api image, loaded by now, gives .env and the key
# the files group (S8-07).
OKYOUIN_CHGRP_IMAGE="$(ha_api_image "${ENV_FILE}")" secure_env_file "${ENV_FILE}"
OKYOUIN_CHGRP_IMAGE="$(ha_api_image "${ENV_FILE}")" secure_master_key_file "${HERE}/secrets/master_key"
mkdir -p "${HERE}/config/etcd-ca" "${HERE}/config/etcd-tls"
{ [ -w "${HERE}/config/etcd-ca" ] && [ -w "${HERE}/config/etcd-tls" ]; } || ha_reclaim_config "${HERE}" "${ENV_FILE}" \
  || fail "config/etcd-ca or config/etcd-tls is not writable by $(id -un): Docker created it as root on an earlier start, and
  no release image on this host could give it back. Run the same command again (with --images <archive>) and a fresh broker command."
chmod 700 "${HERE}/config/etcd-ca"
cp -f "${STAGE}/ca/ca.crt" "${HERE}/config/etcd-ca/ca.crt"; chmod 644 "${HERE}/config/etcd-ca/ca.crt"
( umask 077; cp -f "${STAGE}/ca/ca.key" "${HERE}/config/etcd-ca/ca.key" ); chmod 600 "${HERE}/config/etcd-ca/ca.key"
rm -f "${HERE}/config/etcd-ca/next.key" "${HERE}/config/etcd-ca/next.crt"
cp -f "${STAGE}/tls/ca.crt" "${STAGE}/tls/etcd-server.crt" "${HERE}/config/etcd-tls/"
( umask 077; cp -f "${STAGE}/tls/etcd-server.key" "${HERE}/config/etcd-tls/etcd-server.key" )
chmod 644 "${HERE}/config/etcd-tls/ca.crt" "${HERE}/config/etcd-tls/etcd-server.crt"; chmod 600 "${HERE}/config/etcd-tls/etcd-server.key"
ok ".env (cluster '${CFG_OKYOUIN_CLUSTER_NAME}', node ${NODE_NAME}), secrets/master_key (the cluster's), config/etcd-ca, config/etcd-tls"
# The CA arrived (and the cluster's master key): sealed for this node's backups (HA-14), so its
# archives carry it from the first. A failure does not strand a half-done join: said, with the cure.
ha_sealed_dir "${HERE}" || warn "config/etcd-ca-sealed cannot be created (config/ is not writable by $(id -un))"
# PG_ALLOW_CIDR for the database's every start (HA-16): the mount's directory before the overlay.
ha_pg_allow_file "${HERE}" "${ENV_FILE}" || warn "PG_ALLOW_CIDR could not be written for the database's restarts: ${HA_PG_ALLOW_ERR}. Once fixed:  ./okyouin up -d"
if ha_seal_etcd_ca "${HERE}" "${ENV_FILE}"; then
  ok "the etcd CA sealed for this node's backups (config/etcd-ca-sealed/; the api reads only that copy)"
else
  warn "the etcd CA was not sealed for this node's backups: ${HA_SEAL_ERR}. The join goes on; this node's backups lack
  the CA (alert 'Backup without the etcd CA') until, once the cause is fixed:  ./okyouin seal-etcd-ca"
fi

step "registering ${NODE_NAME} (${NODE_ADDRESS}) as a member of the running etcd ring"
join_etcdctl_tls "${HERE}/config/etcd-tls"
EP=""
for hp in $(printf '%s' "${CFG_ETCD_HOSTS}" | tr ',' ' '); do
  [ "${hp%:*}" = "${NODE_ADDRESS}" ] && continue
  if join_etcdctl "${ETCD_IMAGE}" "https://${hp}" endpoint health >/dev/null 2>&1; then EP="https://${hp}"; break; fi
done
[ -n "${EP}" ] || fail "no etcd member of ETCD_HOSTS (${CFG_ETCD_HOSTS}) answered with quorum. The seed and the witness must be up:
      ./okyouin cluster status        (on the seed: its ETCD column and the witness row)"
PEER="https://${NODE_ADDRESS}:2380"
mlist="$(join_etcdctl "${ETCD_IMAGE}" "${EP}" member list 2>/dev/null || true)"
if printf '%s\n' "${mlist}" | grep -qF -- "${NODE_ADDRESS}:2380"; then
  RING="$(join_ring_from_list "${mlist}" "${NODE_NAME}" "${PEER}")"
  note "already an etcd member (an earlier run) — membership left as it is"
else
  addout="$(join_etcdctl "${ETCD_IMAGE}" "${EP}" member add "${NODE_NAME}" --peer-urls="${PEER}" 2>&1)" \
    || fail "etcdctl member add failed via ${EP}: $(printf '%s' "${addout}" | tail -2 | tr '\n' ' ')
  Check that ${NODE_NAME} / ${NODE_ADDRESS} is not already a member with another peer URL:
      ./okyouin diagnose --ha        (on the seed: its ring.txt lists every member and peer URL)"
  RING="$(join_ring_from_add "${addout}")"
fi
[ -n "${RING}" ] || fail "etcd did not say which members the ring has now; cannot start this member. Look at:  ./okyouin diagnose --ha  (on the seed: ring.txt)"
setenv ETCD_INITIAL_CLUSTER "${RING}"
setenv ETCD_INITIAL_CLUSTER_STATE existing
# Authoritative HA marker: from now every tool merges docker-compose.ha.yml (ha-compose.sh).
setenv OKYOUIN_HA 1
ok "the ring expects this member (${RING}); OKYOUIN_HA=1"
changing "This host is an etcd member of the cluster and marked HA. ./okyouin up -d starts it; the same join command with a fresh broker command finishes it."

# The record of this join (the cluster manifest of HA-15a takes it over).
( umask 077; cat > "${HERE}/config/ha-join.manifest" <<MANIFEST
# Written by ha-join.sh — the record of this node's join (B-092 HA-07). Do not edit.
role=db
node_name=${NODE_NAME}
node_address=${NODE_ADDRESS}
public_url=${PUBLIC_URL}
cluster_name=${CFG_OKYOUIN_CLUSTER_NAME}
cluster_id=${CFG_OKYOUIN_CLUSTER_ID}
release=${CFG_OKYOUIN_VERSION}
admitted_by=${BRK_SEED_NODE_NAME} ${BRK_SEED_NODE_ADDRESS} (broker ${BROKER})
joined_at=${JOIN_T0}
host_timezone=${TZ_HERE}
clock=${JOIN_CLOCK}
pre_join_backup=${BACKUP_DIR:-none}
MANIFEST
)

step "starting the stack with the HA overlay (Patroni clones this node from the primary)"
up_rc=0
compose "${F_HA[@]}" up -d --pull never || up_rc=$?

step "waiting for Patroni to clone and stream this node"
streaming=""
for _ in $(seq 1 "${OKYOUIN_JOIN_STREAM_TRIES:-72}"); do
  if [ "$(pg_scalar "select coalesce((select status from pg_stat_wal_receiver limit 1), 'none')")" = streaming ]; then streaming=1; break; fi
  sleep 5
done
[ -n "${streaming}" ] || fail "this node did not come up as a streaming replica within the timeout. It IS a member of the etcd ring and marked HA.
  Look at:  ./okyouin logs --tail 80 postgres   (Patroni: the clone, the replicator login, pg_hba on the primary)
  When the cause is fixed: start the broker again on the seed and run its new command here (it finishes the join),
  or simply  ./okyouin up -d  if only a container did not start."
ok "this node is a replica streaming from the primary"
if [ "${up_rc}" -ne 0 ]; then
  note "the overlay's 'up -d' failed earlier (above); the database streams now — starting the rest"
  up_rc=0; compose "${F_HA[@]}" up -d --pull never || up_rc=$?
fi

step "waiting for this node's api to register it in the cluster roster"
registered=""
for _ in $(seq 1 "${OKYOUIN_JOIN_REGISTER_TRIES:-40}"); do
  r="$(printf '%s\n' "select exists (select 1 from cluster_join_tokens t join cluster_nodes n on n.id = t.consumed_by_node_id where t.node_address = :'addr' and t.status = 'consumed' and t.consumed_at >= :'t0' and n.status = 'active');" \
       | docker exec -i "${PG_CONTAINER}" psql -U okyouin -d okyouin -tA -v addr="${NODE_ADDRESS}" -v t0="${JOIN_T0}" 2>/dev/null | tr -d '[:space:]' || true)"
  [ "${r}" = t ] && { registered=1; break; }
  sleep 3
done
if [ -z "${registered}" ]; then
  # What became of the token, read rather than guessed (taranac 7db91ea68): the api takes it only
  # once it can confirm this node in the etcd ring (NodeIdentityService — an evicted node's old
  # stack must not take its rebuild's token), so a token still PENDING is a ring the api could not
  # read, not one that expired or was revoked. The broker's api token is not the secret this script
  # holds, so the newest unexpired pending token for this address is what is read.
  pending="$(printf '%s\n' "select exists (select 1 from cluster_join_tokens where node_address = :'addr' and status = 'pending' and expires_at > now());" \
       | docker exec -i "${PG_CONTAINER}" psql -U okyouin -d okyouin -tA -v addr="${NODE_ADDRESS}" 2>/dev/null | tr -d '[:space:]' || true)"
  if [ "${pending}" = t ]; then
    fail "the node streams, but its api has not taken this run's join token — and the token is still PENDING.
  The api takes it (and, for a rebuilt member, makes its roster row) only once it can confirm this node
  in the etcd ring, and it could not: the ring did not answer it. Its own words:
      ./okyouin logs api 2>&1 | grep 'left pending'
  Once etcd answers on this node (./okyouin logs etcd), on this node, before the token expires:
      ./okyouin restart api
      ./okyouin cluster public-url --node ${NODE_NAME} --url ${PUBLIC_URL}
  (the api takes the token when it starts); then check on the seed:  ./okyouin cluster status"
  fi
  fail "the node streams, but its api did not register it (no active roster row with this run's token consumed).
  Look at:  ./okyouin logs --tail 80 api   ·   on the seed:  ./okyouin cluster status
  A token that expired or was revoked is not consumed: start the broker again on the seed and run its new command here."
fi
ok "registered in the roster (an active row, this run's join token consumed)"

step "this node's own public address"
url_ok=""
[ -n "${PUBLIC_URL}" ] || { url_ok=1; note "not set (none found): this node answers under system.base_url — set its own:  ./okyouin cluster public-url --node ${NODE_NAME} --url <u>"; }
[ -n "${url_ok}" ] || for _ in $(seq 1 "${OKYOUIN_JOIN_API_TRIES:-20}"); do
  if docker exec okyouin-api python -m app.scripts.cluster public-url --node "${NODE_NAME}" --url "${PUBLIC_URL}" </dev/null >"${WORK}/pu.out" 2>&1; then url_ok=1; break; fi
  sleep 3
done
if [ -z "${url_ok}" ]; then
  broker_complete true "streaming replica, registered; its public address is not set yet"
  STATE_NOTE=""
  FAIL_RC=3 fail "the join is complete, but this node's public address could not be set ($(tail -1 "${WORK}/pu.out")).
  Until it is, this node answers under system.base_url (another node's address). Set it:
      ./okyouin cluster public-url --node ${NODE_NAME} --url ${PUBLIC_URL}"
fi
[ -z "${PUBLIC_URL}" ] || ok "${NODE_NAME} answers under ${PUBLIC_URL}"

# AD machine account (R13): domain MS-CHAPv2 runs on the node that joined the domain only.
domains="$(pg_scalar "select count(*) from system_settings where key like 'ldap.%.mschapv2_enabled' and lower(coalesce(value, '')) in ('true', '1', 'yes')")"
if [ -n "${domains}" ] && [ "${domains}" != 0 ] 2>/dev/null; then
  warn "the cluster has an AD domain joined for MS-CHAPv2 (${domains} configuration(s)). The machine account is per node:
  this node has none, so domain MS-CHAPv2 (PEAP/MSCHAPv2 against AD) works only on the node that joined the domain."
fi

step "reporting the outcome to the broker"
broker_complete true "streaming replica, registered in the roster, public address set"
ok "the broker's console shows this join as complete"
[ "${up_rc}" -eq 0 ] || warn "'up -d' failed again (above), though this node streams and is registered: start what did not come up with  ./okyouin up -d"
cat <<DONE
ha-join: ✅ done — ${NODE_NAME} (${NODE_ADDRESS}) is a streaming replica of cluster '${CFG_OKYOUIN_CLUSTER_NAME}', answering under ${PUBLIC_URL:-system.base_url}.
  Status:      ./okyouin cluster status
  Day to day:  ./okyouin ps · ./okyouin logs -f api — the wrapper merges the HA overlay from now on.
  Keep the inter-node link TRUSTED: 5432 and 8008 are not encrypted.
DONE
[ -z "${BACKUP_DIR}" ] || printf '  This node%s previous database, its old master key and .env: %s\n' "'s" "${BACKUP_DIR}"
exit 0
