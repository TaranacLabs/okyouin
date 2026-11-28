#!/usr/bin/env bash
# =============================================================================
# cluster-remove.sh — take a node OUT of an OkYouIn HA cluster (B-092, stage HA-16), in the two
# shapes that exist. Port of taranac deploy/dist/cluster-remove.sh (develop 522f14470).
#
#   ./okyouin cluster remove-node --node <name|address> [--yes]    on a database node that STAYS:
#   ./okyouin cluster remove-node --address <address>   [--yes]    evict it (the same, said the other way)
#   ./okyouin cluster detach [--confirm FORK-MY-DATA] [--confirm NOT-A-MEMBER]
#                                                                  on the removed NODE: keep it as
#                                                                  its own standalone server; without
#                                                                  the flags it asks, at a terminal
#
# (A) EVICT, on a member that stays (any database node; Patroni and etcd are asked on this node).
#   Refuses outright only the CURRENT LEADER (switch over first: an outage nobody asked for) and
#   THIS node itself (OkYouIn; run it on another member, or go standalone). Everything else it
#   REPORTS and asks about: dropping below 3 etcd voters is a different hazard with one database
#   node left (a 2-member ring needs BOTH: losing the witness demotes the last database node to
#   read-only — ./ha-deconvert.sh is usually the wanted end) than with two (no arbiter: failover
#   stops on a partition). Then, in this order:
#     1 the live ring · 2 the leader (Patroni) · 3 what survives (asked) · 4 config/cluster.yml
#     without it, PUBLISHED first (fatal: a removal that reached the ring but not the cluster's
#     copy comes back on the next command) · 5 `etcdctl member remove` · 6 the roster row
#     decommissioned (`./okyouin cluster decommission --name N --evicted`) · 7 this node's .env
#     lists (ETCD_INITIAL_CLUSTER, ETCD_HOSTS, DB_HOSTS) pruned.
#   A ring member with no roster row is the WITNESS (handed over to `cluster remove-witness`) or a
#   database node whose join did not finish (evicted here) — the manifest's declared role decides.
#   The node's own data is NOT touched: it stays on that machine. On it, afterwards:
#     ./okyouin uninstall                          wipe it (it checks it is out of the ring)
#     ./okyouin cluster detach                     keep it as an independent server
#
# (B) DETACH, on the node itself, after (A): a full copy of the cluster's data (every secret, the
#   master key) becomes a SECOND, independent OkYouIn — a fork, not a decommission; said, and it
#   needs FORK-MY-DATA typed (or --confirm FORK-MY-DATA). Refused while the ring (asked of the OTHER
#   members) still lists this node; when no member answers, only with NOT-A-MEMBER typed (or
#   --confirm NOT-A-MEMBER) as well; without a terminal and without the flags it refuses. Steps: backup
#   (./okyouin backup; a failure is said, not fatal) · the HA stack down (volumes kept) · .env's
#   cluster keys cleared (.env.bak-*) · Patroni's marks out of the data directory (standby.signal,
#   recovery.signal, patroni.dynamic.json) + the standalone pg_hba.conf · this node's etcd volume
#   removed · the base stack started, the database checked WRITABLE · the inherited roster reduced
#   to this node · its replication slots dropped · config/cluster.yml set aside. A detach stopped
#   half way is resumed by the same command (standby.signal still there = unfinished work).
#
# Exit: 0 done · 1 refused or failed (what, why, how; whether anything changed) · 2 usage.
# Deviations from taranac: the ring is read through this node's own etcd
# container (taranac: a one-off etcdctl per ETCD_HOSTS endpoint); no topology lock (HA-17);
# this node itself is refused; detach also drops the
# inherited replication slots, restores the standalone pg_hba.conf and sets config/cluster.yml aside.
# =============================================================================
set -euo pipefail

LIB="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"   # this code's own directory (lib/)
HERE="$(dirname "${LIB}")"                                # the install root: .env, config/, compose files
cd "${HERE}"
ENV_FILE="${HERE}/.env"
MANIFEST="${HERE}/config/cluster.yml"
WRAPPER="${HERE}/okyouin"
PROJECT=okyouin

MODE=""; TARGET=""; ASSUME_YES=""; CONFIRM=""
usage() { awk 'NR > 2 && /^# =====/ { exit } NR > 2 { sub(/^# ?/, ""); print }' "$0"; }
while [ $# -gt 0 ]; do
  case "$1" in
    --node|--address) [ -n "${2:-}" ] || { echo "cluster-remove: $1 needs a value." >&2; exit 2; }
                      MODE=evict; TARGET="$2"; shift 2 ;;
    --detach)   MODE=detach; shift ;;
    # Repeatable: a detach with no ring to ask needs two acknowledgements.
    --confirm)  [ $# -ge 2 ] && [ -n "$2" ] || { echo "cluster-remove: --confirm needs the word, and it was the last word of the command. Nothing was changed." >&2; exit 2; }
                CONFIRM="${CONFIRM:+${CONFIRM} }$2"; shift 2 ;;
    --confirm=*) CONFIRM="${CONFIRM:+${CONFIRM} }${1#--confirm=}"; shift ;;
    --yes|-y)   ASSUME_YES=1; shift ;;
    -h|--help)  usage; exit 0 ;;
    *) echo "cluster-remove: unknown argument: $1 (./okyouin cluster remove-node --help)" >&2; exit 2 ;;
  esac
done

fail() { printf '✗ %s\n' "$1" >&2; shift; local l; for l in "$@"; do printf '  %s\n' "${l}" >&2; done; exit 1; }
say()  { printf '  %s\n' "$*"; }
step() { printf '\n  [%s] %s\n' "$1" "$2"; }
ok()   { printf '        ✓ %s\n' "$*"; }
warn() { printf '        ! %s\n' "$*"; }
confirmed() { case " ${CONFIRM} " in *" $1 "*) return 0 ;; esac; return 1; }
# A person at a terminal types the word instead of passing --confirm (OKYOUIN_ASSUME_TTY: tests only).
have_tty() { [ -n "${OKYOUIN_ASSUME_TTY:-}" ] || [ -t 0 ]; }
# ask_word <WORD>: 0 = confirmed (flag or typed); 1 = no flag and no terminal (the caller says how);
# anything typed but the word cancels here.
ask_word() {
  confirmed "$1" && return 0
  have_tty || return 1
  local ans=""
  printf '  Type %s to go on (anything else cancels): ' "$1"
  read -r ans || ans=""
  [ "${ans}" = "$1" ] || { printf '\n'; fail "cancelled. Nothing was changed."; }
  CONFIRM="${CONFIRM:+${CONFIRM} }$1"
}
[ -f "${LIB}/ha-compose.sh" ] || fail "ha-compose.sh is missing beside this script — re-extract the complete bundle. Nothing was changed."
# shellcheck source=lib/ha-compose.sh
. "${LIB}/ha-compose.sh"
getenv() { ha_env_value "${ENV_FILE}" "$1"; }
ENV_BACKED_UP=""
setenv() {  # <key> <value> — the file keeps its inode and mode
  local k="$1" v="$2" tmp
  if [ -z "${ENV_BACKED_UP}" ]; then ( umask 077; cp -p "${ENV_FILE}" "${ENV_FILE}.bak-$(date -u +%Y%m%dT%H%M%SZ)" ); ENV_BACKED_UP=1; fi
  tmp="$(umask 077; mktemp "${ENV_FILE}.XXXXXX")"
  K="${k}" V="${v}" awk 'BEGIN { k = ENVIRON["K"]; v = ENVIRON["V"] }
      index($0, k "=") == 1 { if (!done) print k "=" v; done = 1; next } { print }
      END { if (!done) print k "=" v }' "${ENV_FILE}" > "${tmp}"
  cat "${tmp}" > "${ENV_FILE}"; rm -f "${tmp}"
}
delenv() {
  local tmp; tmp="$(umask 077; mktemp "${ENV_FILE}.XXXXXX")"
  K="$1" awk 'index($0, ENVIRON["K"] "=") != 1' "${ENV_FILE}" > "${tmp}"
  cat "${tmp}" > "${ENV_FILE}"; rm -f "${tmp}"
}
# Without a terminal there is nobody to answer: said plainly, before anything is asked (taranac).
confirm() {
  [ -n "${ASSUME_YES}" ] && return 0
  [ -t 0 ] || fail "refusing to go on without a confirmation: there is no terminal to ask on." \
    "Nothing was changed. Read the plan above, then run the same command again with --yes."
  local a=""; printf '  %s [y/N] ' "$1"; read -r a || a=""
  case "${a}" in y|Y|yes|YES) return 0 ;; *) fail "aborted. Nothing was changed." ;; esac
}
psql_q() { docker exec okyouin-db psql -U okyouin -d okyouin -tA -F $'\t' -c "$1" 2>/dev/null || true; }
# Never fails: "unanswerable" ("") is an answer the caller must act on (taranac: a stopped
# database killed the eviction at step 3 without a word).
psql_count() { psql_q "$1" | tr -dc '0-9' || true; }
pg_image() { local i p; i="$(getenv POSTGRES_IMAGE)"; p="$(getenv OKYOUIN_IMAGE_PREFIX)"; printf '%s' "${i:-${p:-ghcr.io/taranaclabs/okyouin}-postgres:16-alpine}"; }
# The live ring through this node's etcd: id(hex)|name|peer host|isLearner ("|": a name may be empty).
ring_tsv() {
  docker exec okyouin-etcd etcdctl member list -w json 2>/dev/null | python3 -c '
import json, sys
from urllib.parse import urlsplit
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
for m in d.get("members", []):
    peer = (m.get("peerURLs") or [""])[0]
    host = urlsplit(peer if "//" in peer else "//" + peer).hostname or ""
    print("|".join(["%x" % int(m.get("ID", 0)), m.get("name", ""), host, "true" if m.get("isLearner") else "false"]))'
}
patroni_json() { curl -fsS --max-time 10 http://127.0.0.1:8008/cluster 2>/dev/null || true; }
# The role config/cluster.yml declares for <name> <address>: witness|primary|replica, "" when it
# declares neither, "?" when no manifest can be read. The cluster's published copy first (etcd),
# then this node's own file.
declared_role() {
  local tmp rc f="" r=""
  tmp="$(mktemp -d)"
  rc=0; bash "${LIB}/cluster-wizard.sh" manifest-fetch > "${tmp}/m.yml" 2>/dev/null || rc=$?
  if [ "${rc}" = 0 ] && [ -s "${tmp}/m.yml" ]; then f="${tmp}/m.yml"; elif [ -f "${MANIFEST}" ]; then f="${MANIFEST}"; fi
  if [ -z "${f}" ]; then rm -rf "${tmp}"; printf '?'; return 0; fi
  r="$( { [ -n "$2" ] && python3 "${LIB}/cluster-manifest.py" get --address "$2" --file "${f}" 2>/dev/null; } \
        || { [ -n "$1" ] && python3 "${LIB}/cluster-manifest.py" get --name "$1" --file "${f}" 2>/dev/null; } || true)"
  rm -rf "${tmp}"
  printf '%s' "$(printf '%s\n' "${r}" | sed -n "s/^CM_ROLE=//p" | tr -d "'")"
}

[ -f "${ENV_FILE}" ] || fail "no .env in ${HERE} — run this in the bundle directory of a cluster node."
[ -n "${MODE}" ] || { usage >&2; exit 2; }
[ "$(ha_state "${ENV_FILE}")" != witness ] || fail "this host is the cluster's WITNESS: it has no database to remove or detach." \
  "To take the witness out, on a database node:  ./okyouin cluster remove-witness" \
  "then here:  ./witness-join.sh --leave"
command -v python3 >/dev/null 2>&1 || fail "python3 is not installed on this host, and this command needs it. Nothing was changed." \
  "Install it (Debian/Ubuntu: sudo apt-get install -y python3), then run the same command again."

# A HALF-FINISHED detach must stay resumable: it clears OKYOUIN_HA early and promotes the data
# directory late. So the question is not "is the marker set" but "is there anything left to do":
# a data directory still carrying standby.signal is unfinished work whatever .env says (taranac).
RESUMING=""
if [ "$(ha_state "${ENV_FILE}")" != ha ]; then
  if [ "${MODE}" = detach ] && docker volume inspect "${PROJECT}_pg_data" >/dev/null 2>&1 \
     && ha_pg_data_is_standby "${PROJECT}_pg_data" "$(pg_image)"; then
    RESUMING=1
    say "this node's HA markers are already cleared, but its data directory is still a replica's"
    say "(standby.signal is there) — an earlier detach did not finish. Resuming it: nothing is removed"
    say "from any cluster, only this node is completed."
  else
    fail "this node is not part of an HA cluster (no OKYOUIN_HA=1 in .env). There is nothing to remove." \
      "A conversion that stopped half way is undone with:  ./ha-deconvert.sh --abandon"
  fi
fi

# =============================================================================
# (A) EVICT
# =============================================================================
# One topology change at a time, cluster-wide: the update's lock in etcd (cluster-versions.sh,
# B-092 HA-17; taranac cluster-remove.sh). Inherited by a command this one hands over to.
TOPOLOGY_LOCKED=""
topology_lock() {  # <op>
  [ -z "${OKYOUIN_TOPOLOGY_LOCK_HELD:-}" ] || return 0
  [ -f "${LIB}/cluster-versions.sh" ] || return 0
  # Not followed: its M_NAME array (the navigator's) is not this script's scalar M_NAME, which
  # nothing here shares with it (only the lock functions are called). Checked on its own.
  # shellcheck source=/dev/null
  . "${LIB}/cluster-versions.sh"
  cv_init "${HERE}" "${ENV_FILE}" db
  cv_topology_lock "$1" || fail "another command is changing this cluster right now: ${CV_LOCK_HOLDER}." \
    "Nothing was changed. Run this again once it has finished (if that command died, the" \
    "lock frees itself within ${CV_LOCK_TTL_S}s)."
  [ -z "${CV_TOPOLOGY_NOTE}" ] || say "! ${CV_TOPOLOGY_NOTE}"
  TOPOLOGY_LOCKED=1
  export OKYOUIN_TOPOLOGY_LOCK_HELD=1
  trap 'topology_unlock' EXIT
}
# shellcheck disable=SC2329  # invoked by the EXIT trap the evict branch sets
evict_exit() {
  local rc=$?
  [ "${rc}" -eq 0 ] || manifest_undo
  topology_unlock
}

# ── The manifest is published BEFORE the ring changes (step 4) — and put back if the eviction
# stops before it does (taranac 96728866e, 5053cb31f) ──────────────────────────────────────────
# Between step 4 and the member removal in step 5 the cluster's copy no longer names the target
# while the ring and the roster still do. A stop in that window used to leave exactly that, and
# the next add-node refused the address as drift. So the published copy is saved before step 4,
# and a stop before the ring changed puts it back — or says, with the commands, that it could not.
MANIFEST_SAVED=""        # the cluster's copy (or this node's file) as step 4 found it
MANIFEST_PHASE=""        # "published": step 4 done, the ring not yet changed
MANIFEST_UNSAVED_WHY=""  # why there is no copy to put back, for the undo to say
manifest_save() {
  local rc=0
  MANIFEST_SAVED="$(mktemp)"
  bash "${LIB}/cluster-wizard.sh" manifest-fetch > "${MANIFEST_SAVED}" 2>/dev/null || rc=$?
  [ "${rc}" -eq 0 ] && [ -s "${MANIFEST_SAVED}" ] && return 0
  # Only "nothing has ever been published" (exit 5, MANIFEST_ABSENT_RC) makes this node's file
  # the state to return to: manifest-remove then publishes that file. "Could not be asked" is
  # NOT that — this node's file can be older than the cluster's copy, and an undo must never
  # publish it over the cluster's.
  if [ "${rc}" -eq 5 ] && [ -s "${MANIFEST}" ]; then cp -p "${MANIFEST}" "${MANIFEST_SAVED}"; return 0; fi
  [ "${rc}" -eq 5 ] || MANIFEST_UNSAVED_WHY="the cluster's copy could not be read before step 4, so there was none to put back"
  rm -f "${MANIFEST_SAVED}"; MANIFEST_SAVED=""
}
# shellcheck disable=SC2329  # reached through evict_exit, the EXIT trap
manifest_undo() {
  [ "${MANIFEST_PHASE}" = published ] || return 0
  MANIFEST_PHASE=""
  local still="in the etcd ring and in the roster"
  [ -z "${UNFINISHED:-}" ] || still="in the etcd ring"
  echo >&2
  if [ -n "${MANIFEST_SAVED}" ] && cp -f "${MANIFEST_SAVED}" "${MANIFEST}" 2>/dev/null \
     && bash "${LIB}/cluster-wizard.sh" manifest-publish "${MANIFEST}" >/dev/null 2>&1; then
    echo "cluster-remove: the manifest change of step 4 was put back and published again — '${T_SHOW}'" >&2
    echo "    is still declared and still ${still}: nothing was changed. Run the same" >&2
    echo "    command again once the cause above is fixed." >&2
  else
    echo "cluster-remove: the cluster's copy of config/cluster.yml NO LONGER declares '${T_SHOW}'" >&2
    echo "    (step 4 published that), but it is still ${still}, and" >&2
    if [ -n "${MANIFEST_UNSAVED_WHY}" ]; then
      echo "    ${MANIFEST_UNSAVED_WHY}. Declare it again and publish, here:" >&2
    else
      echo "    putting the copy back failed. Declare it again and publish, here:" >&2
    fi
    echo "      ./lib/cluster-manifest.py add-node --name ${T_NAME:-<its name>} --address ${T_ADDR:-<its address>} --role ${T_ROLE:-replica}" >&2
    echo "      ./okyouin cluster manifest-publish config/cluster.yml" >&2
    echo "    then run the same command again." >&2
  fi
  rm -f "${MANIFEST_SAVED}"; MANIFEST_SAVED=""
}
topology_unlock() {
  [ -n "${TOPOLOGY_LOCKED}" ] || return 0
  TOPOLOGY_LOCKED=""
  cv_lock_release >/dev/null 2>&1 || true
  unset OKYOUIN_TOPOLOGY_LOCK_HELD
}

if [ "${MODE}" = evict ]; then
  TOTAL=7
  SELF_NAME="$(getenv OKYOUIN_NODE_NAME)"; SELF_ADDR="$(getenv NODE_ADDRESS)"
  printf '\n  Removing %s from cluster %s.\n' "'${TARGET}'" "'$(getenv OKYOUIN_CLUSTER_NAME)'"
  topology_lock remove-node
  # Also when the lock is inherited (add-node --reinstall holds it and calls this): the manifest
  # undo is this eviction's, whoever holds the lock.
  trap 'evict_exit' EXIT

  step "1/${TOTAL}" "asking the LIVE etcd ring who its members are…"
  # Both guards below read the RUNNING cluster, never this node's .env (taranac: a guard that
  # trusts the file it protects against is not a guard).
  docker inspect -f '{{.State.Running}}' okyouin-etcd 2>/dev/null | grep -qi true \
    || fail "this node's etcd (okyouin-etcd) is not running, so the live ring cannot be read and the safety" \
      "checks below cannot be answered. Nothing was changed. Start it and look at the cluster, then retry:" \
      "  ./okyouin up -d" "  ./okyouin cluster status"
  RING="$(ring_tsv || true)"
  [ -n "${RING}" ] || fail "etcd answered no member list. Nothing was changed. Inspect it, then retry:" \
    "  ./okyouin diagnose --ha" "  ./okyouin diagnose --ha"
  live_count="$(printf '%s\n' "${RING}" | grep -c . || true)"
  ok "the live ring has ${live_count} member(s)"

  # WHO the target is: a (name, address) pair, resolved ONCE from the live ring, the roster
  # (ACTIVE rows only: a witness may sit on the address of a since-decommissioned node) and the
  # manifest (taranac: comparing the leader's NAME with a typed ADDRESS waved the leader through).
  _member="$(printf '%s\n' "${RING}" | awk -F'|' -v t="${TARGET}" '$2 == t || $3 == t { print; exit }')"
  M_NAME=""; M_HOST=""
  if [ -n "${_member}" ]; then
    M_NAME="$(printf '%s' "${_member}" | cut -d'|' -f2)"; M_HOST="$(printf '%s' "${_member}" | cut -d'|' -f3)"
  fi
  ROSTER="$(psql_q "select name, address from cluster_nodes where status = 'active'")"
  T_NAME="${M_NAME}"; T_ADDR="${M_HOST}"
  if [ -z "${T_NAME}" ] || [ -z "${T_ADDR}" ]; then
    _row="$(printf '%s\n' "${ROSTER}" | awk -F'\t' -v t="${TARGET}" -v n="${T_NAME}" -v a="${T_ADDR}" \
      '$1 == t || $2 == t || (n != "" && $1 == n) || (a != "" && $2 == a) { print $1 "\t" $2; exit }')"
    if [ -n "${_row}" ]; then
      [ -n "${T_NAME}" ] || T_NAME="${_row%%$'\t'*}"
      [ -n "${T_ADDR}" ] || T_ADDR="${_row#*$'\t'}"
    fi
  fi
  if { [ -z "${T_NAME}" ] || [ -z "${T_ADDR}" ]; } && [ -f "${MANIFEST}" ]; then
    _cm="$(python3 "${LIB}/cluster-manifest.py" get --address "${T_ADDR:-${TARGET}}" --file "${MANIFEST}" 2>/dev/null \
         || python3 "${LIB}/cluster-manifest.py" get --name "${T_NAME:-${TARGET}}" --file "${MANIFEST}" 2>/dev/null || true)"
    [ -n "${T_NAME}" ] || T_NAME="$(printf '%s\n' "${_cm}" | sed -n "s/^CM_NAME=//p" | tr -d "'")"
    [ -n "${T_ADDR}" ] || T_ADDR="$(printf '%s\n' "${_cm}" | sed -n "s/^CM_ADDRESS=//p" | tr -d "'")"
  fi
  # Typed, and found nowhere: an address if it looks like one, a name otherwise.
  if [ -z "${T_NAME}" ] && [ -z "${T_ADDR}" ]; then
    case "${TARGET}" in *[!0-9.:a-fA-F]*) T_NAME="${TARGET}" ;; *) T_ADDR="${TARGET}" ;; esac
  fi
  T_SHOW="${T_NAME:-${T_ADDR}}${T_NAME:+${T_ADDR:+ (${T_ADDR})}}"
  if { [ -n "${T_NAME}" ] && [ "${T_NAME}" = "${SELF_NAME}" ]; } || { [ -n "${T_ADDR}" ] && [ "${T_ADDR}" = "${SELF_ADDR}" ]; }; then
    fail "'${T_SHOW}' is THIS node. A node is taken out by a member that stays. Nothing was changed." \
      "On another database node:  ./okyouin cluster remove-node --node ${T_NAME:-${T_ADDR}}" \
      "If this is the cluster's last database node, go back to a standalone server instead:  ./ha-deconvert.sh"
  fi

  # A ring member with no roster row: the witness, or a database node whose join did not finish.
  # Only the manifest's declared role tells them apart (taranac: a half-joined node 2 was taken
  # for the witness, and remove-witness refused with "this cluster has ONE database node").
  UNFINISHED=""
  if [ -n "${_member}" ] && [ -n "${ROSTER}" ] \
     && ! printf '%s\n' "${ROSTER}" | awk -F'\t' -v n="${M_NAME}" -v a="${M_HOST}" '(n != "" && $1 == n) || $2 == a { f = 1 } END { exit !f }'; then
    _role="$(declared_role "${M_NAME}" "${M_HOST}")"
    case "${_role}" in
      witness)
        say "'${TARGET}' is this cluster's WITNESS (${M_HOST}) — handing over to remove-witness."
        # exec keeps this PID, so the lock's keeper would hold it on: freed here, and
        # remove-witness takes it itself.
        topology_unlock
        exec bash "${LIB}/cluster-wizard.sh" remove-witness --address "${M_HOST}" ${ASSUME_YES:+--yes} ;;
      primary|replica)
        UNFINISHED=1
        ok "'${T_SHOW}' is declared a database node (${_role}) and has no roster row — its join did not finish" ;;
      "?")
        fail "'${T_SHOW}' is in the ring with no roster row, and no copy of config/cluster.yml can be read here," \
          "so it cannot be told whether it is the witness or a database node whose join did not finish." \
          "Nothing was changed. Make the local etcd answer (the cluster's copy is kept there), then retry:" \
          "  ./okyouin diagnose --ha" \
          "  ./okyouin cluster remove-node --address ${M_HOST}" ;;
      *)
        _fetch=""; [ -f "${MANIFEST}" ] || _fetch="./okyouin cluster manifest-fetch > config/cluster.yml"
        fail "'${T_SHOW}' is in the ring with no roster row, and config/cluster.yml does not declare it —" \
          "so it cannot be told whether it is the witness or a database node whose join did not finish." \
          "Nothing was changed. Declare what it is, under its ring name '${M_NAME:-<its name>}', publish, and run this again:" \
          ${_fetch:+"  ${_fetch}"} \
          "  the witness:      ./lib/cluster-manifest.py add-witness --name ${M_NAME:-<its name>} --address ${M_HOST}" \
          "  a database node:  ./lib/cluster-manifest.py add-node --name ${M_NAME:-<its name>} --address ${M_HOST}" \
          "  ./okyouin cluster manifest-publish config/cluster.yml" \
          "  ./okyouin cluster remove-node --address ${M_HOST}" ;;
    esac
  fi
  # Not a ring member at all: a roster row with no machine behind it (a stale row), or a node whose
  # etcd member was removed already. Taking it out changes no vote.
  IN_RING=0; [ -n "${_member}" ] && IN_RING=1

  step "2/${TOTAL}" "checking that '${T_SHOW}' is not the current leader…"
  # Patroni is the authority on who leads (GET /cluster: JSON, unauthenticated, any member).
  PJ="$(patroni_json)"
  leader_name="$(printf '%s' "${PJ}" | python3 -c 'import json,sys
try: d = json.load(sys.stdin)
except Exception: raise SystemExit(0)
for m in d.get("members", []):
    if m.get("role") in ("leader", "standby_leader"):
        print(m.get("name", "")); break' 2>/dev/null || true)"
  [ -n "${leader_name}" ] || fail "could not read the current leader from Patroni on this node (http://127.0.0.1:8008/cluster)." \
    "Without knowing who leads, a safe eviction cannot be told from one that drops the cluster's write path." \
    "Nothing was changed. Check this node's database container (./okyouin ps), then retry."
  ok "the cluster's leader is '${leader_name}'"
  if [ -n "${T_NAME}" ] && [ "${leader_name}" = "${T_NAME}" ]; then
    fail "'${T_SHOW}' is the CURRENT LEADER — evicting it would drop the cluster's write path. Nothing was changed." \
      "Hand leadership to another node first, then remove it:" \
      "  ./okyouin cluster switchover --to <another node>" \
      "  ./okyouin cluster remove-node --node ${T_NAME}"
  fi
  ok "'${T_SHOW}' is not the leader"

  # An unfinished join that Patroni runs: finish it, or stop it, first — evicting only its etcd
  # member would leave a replica Patroni still counts as a failover candidate under a name the
  # roster does not know.
  if [ -n "${UNFINISHED}" ]; then
    _pstate="$(printf '%s' "${PJ}" | N="${T_NAME}" A="${T_ADDR}" python3 -c 'import json,os,sys
try: d = json.load(sys.stdin)
except Exception: raise SystemExit(0)
n, a = os.environ["N"], os.environ["A"]
for m in d.get("members", []):
    if (n and m.get("name") == n) or (a and m.get("host") == a):
        print(m.get("state") or "unknown"); break' 2>/dev/null || true)"
    case "${_pstate}" in
      streaming|running)
        fail "'${T_SHOW}' runs Patroni and replicates; evicting only its etcd would leave a failover candidate" \
          "the roster does not know. Nothing was changed. Either finish its join — on ${T_ADDR}, its api registers" \
          "the roster row when it starts:" \
          "  ./okyouin up -d" \
          "— or stop it on ${T_ADDR} first, then run this again here:" \
          "  ./okyouin down" "  ./okyouin cluster remove-node --address ${T_ADDR}" ;;
      "") ;;
      *)
        fail "'${T_SHOW}' runs Patroni (state '${_pstate}': not streaming yet); evicting only its etcd would leave a" \
          "failover candidate the roster does not know. Nothing was changed. Either let it finish (./okyouin cluster" \
          "status says when it streams; then run this again and it says how to finish its join) — or stop it on" \
          "${T_ADDR} first, then run this again here:" \
          "  ./okyouin down" "  ./okyouin cluster remove-node --address ${T_ADDR}" ;;
    esac
    ok "Patroni does not list '${T_SHOW}' — it never became a replica"
  fi

  step "3/${TOTAL}" "checking what the surviving cluster would look like…"
  remaining=$((live_count - 1)); [ "${IN_RING}" = 1 ] || remaining="${live_count}"
  if [ -n "${UNFINISHED}" ]; then
    ok "'${T_SHOW}' never finished joining — removing it returns the ring to ${remaining} members"
  else
    db_now="$(psql_count "select count(*) from cluster_nodes where status = 'active'")"
    # No default: a hazard computed from nothing reads like an answer (taranac).
    [ -n "${db_now}" ] || fail "the cluster roster cannot be read from this node's database, so the consequence of" \
      "this removal cannot be stated. Nothing was changed. The local database must answer first:" \
      "  ./okyouin ps" \
      "  ./okyouin ps"
    db_after=$((db_now - 1))
    if [ "${IN_RING}" = 0 ]; then
      ok "'${T_SHOW}' is not a member of the etcd ring — removing it changes no vote (${remaining} voting members stay)"
    elif [ "${remaining}" -ge 3 ]; then
      ok "${remaining} voting members remain — quorum and failover stay intact"
    elif [ "${db_after}" -le 1 ]; then
      say ""
      say "  This leaves ONE database node (${db_after}) plus the witness — 2 etcd members."
      say "  A 2-member ring needs BOTH to have quorum. If the witness then goes down, Patroni demotes"
      say "  the surviving database node to READ-ONLY and OkYouIn stops accepting writes — worse than"
      say "  not running HA, because a plain standalone server would keep serving."
      say ""
      say "  If the goal is a single server again, finish the job afterwards on the node that stays —"
      say "  it adopts the data in place:   ./ha-deconvert.sh"
      say ""
      confirm "Remove '${T_SHOW}' anyway?"
    else
      say ""
      say "  This leaves ${db_after} database nodes with only ${remaining} etcd voting member(s) and no arbiter."
      say "  On a network partition neither side holds a majority, so neither may become the primary —"
      say "  failover stops working, the one thing HA exists for."
      say ""
      say "  Add a witness on a separate host first, and this stops being a problem:"
      say "      ./okyouin cluster add-witness --address <a third host>"
      say ""
      confirm "Remove '${T_SHOW}' anyway?"
    fi
  fi
  say ""
  if [ -n "${UNFINISHED}" ]; then say "This removes '${T_SHOW}' from config/cluster.yml and the etcd ring; it never had a roster row."
  else say "This removes '${T_SHOW}' from config/cluster.yml, the etcd ring and the node roster, and from this node's .env lists."; fi
  say "The node's own data is NOT touched by this command — it stays on that machine."
  confirm "Proceed?"

  step "4/${TOTAL}" "updating the cluster manifest, and publishing it first…"
  [ -f "${LIB}/cluster-wizard.sh" ] || fail "cluster-wizard.sh is missing from this bundle directory. Nothing was changed." \
    "Unpack this release's bundle over the directory again, then retry."
  # The role it is declared with: what a manifest that cannot be put back is told to re-declare.
  T_ROLE="$(declared_role "${T_NAME}" "${T_ADDR}")"
  case "${T_ROLE}" in primary|replica) ;; *) T_ROLE="" ;; esac
  manifest_save
  bash "${LIB}/cluster-wizard.sh" manifest-remove ${T_NAME:+--name "${T_NAME}"} ${T_ADDR:+--address "${T_ADDR}"} \
    || fail "the cluster manifest could not be updated (above), so '${T_SHOW}' was NOT removed." \
      "Nothing else was changed. Fix what it names, then run the same command again."
  MANIFEST_PHASE=published

  step "5/${TOTAL}" "removing '${T_SHOW}' from the etcd ring…"
  # The list is read WHOLE, then searched (taranac 96728866e: an awk exiting at the match left the
  # writer to die of SIGPIPE); a list that cannot be read is a named stop, and the trap puts the
  # manifest back.
  ring="$(ring_tsv)" || fail "etcd did not list its members — cannot change membership now. Retry once etcd is healthy:" \
    "  ./okyouin diagnose --ha"
  mid="$(printf '%s\n' "${ring}" | awk -F'|' -v n="${T_NAME}" -v a="${T_ADDR}" '!found && ((n != "" && $2 == n) || (a != "" && $3 == a)) { print $1; found = 1 }')"
  if [ -n "${mid}" ]; then
    out="$(docker exec okyouin-etcd etcdctl member remove "${mid}" 2>&1)" \
      || fail "etcdctl member remove failed for '${T_SHOW}' (id ${mid}):" "  ${out}" \
        "Retry once etcd is healthy:" \
        "  ./okyouin cluster remove-node --node ${T_NAME:-${T_ADDR}}"
    ok "etcd member removed (id ${mid})"
  else
    ok "no etcd member '${T_SHOW}' — already removed"
  fi
  # The ring has changed: the manifest change now describes the cluster, and stays.
  MANIFEST_PHASE=""
  [ -z "${MANIFEST_SAVED}" ] || rm -f "${MANIFEST_SAVED}"; MANIFEST_SAVED=""

  step "6/${TOTAL}" "decommissioning the roster row…"
  # Soft delete (ids are never reused). Non-fatal: etcd is changed already, and a stale roster is
  # the lesser inconsistency. --evicted: out of the ring now, so a Patroni still running there for
  # a moment is no reason to refuse; the backend still refuses the leader and any ring member.
  if [ -n "${UNFINISHED}" ]; then
    ok "it never had a roster row — nothing to decommission"
  elif [ -n "${T_NAME}" ] && dout="$("${WRAPPER}" cluster decommission --name "${T_NAME}" --evicted 2>&1)"; then
    ok "roster row decommissioned"
  else
    warn "the roster row could not be decommissioned (already gone?). Going on — etcd membership is what"
    warn "counts for quorum. Its words: $(printf '%s' "${dout:-no name to decommission}" | tail -2 | tr '\n' ' ')"
    warn "Check later:  ./okyouin cluster status   (then: ./okyouin cluster decommission --name ${T_NAME:-<name>} --evicted)"
  fi

  step "7/${TOTAL}" "pruning '${T_SHOW}' from this node's .env topology…"
  ic="$(getenv ETCD_INITIAL_CLUSTER | tr ',' '\n' | awk -v n="${T_NAME}" -v a="${T_ADDR}" '{
          nm = $0; sub(/=.*/, "", nm); u = $0; sub(/^[^=]*=[a-z]+:\/\//, "", u); sub(/:[0-9]+$/, "", u)
          if ($0 == "" || (n != "" && nm == n) || (a != "" && u == a)) next; print }' | paste -sd, - || true)"
  [ "${ic}" = "$(getenv ETCD_INITIAL_CLUSTER)" ] || setenv ETCD_INITIAL_CLUSTER "${ic}"
  for key in DB_HOSTS ETCD_HOSTS; do
    pruned="$(getenv "${key}" | tr ',' '\n' | awk -v a="${T_ADDR}" '$0 != "" && (a == "" || index($0, a ":") != 1)' | paste -sd, - || true)"
    [ "${pruned}" = "$(getenv "${key}")" ] || setenv "${key}" "${pruned}"
  done
  ok ".env topology pruned (no container was recreated; the previous .env: .env.bak-*)"

  printf '\n  %s is out of the cluster.\n\n' "'${T_SHOW}'"
  say "The other database nodes need nothing now: membership is in etcd, write routing follows the replicated"
  say "roster, and the manifest was published. Their .env lists still name it until  ./okyouin cluster sync  there."
  say ""
  if [ -n "${UNFINISHED}" ]; then
    say "That machine never finished joining, and its .env still says HA. On it, wipe it — or keep it"
    say "standalone (restore the dump ha-join kept in pre-join-backup/ afterwards, if you want its old data):"
    say "      ./okyouin uninstall"
    say "      ./okyouin cluster detach --confirm FORK-MY-DATA"
  elif [ "${IN_RING}" = 0 ]; then
    say "'${T_SHOW}' was not in the etcd ring, so no machine was voting under that name. If one still runs as"
    say "'${T_NAME:-${T_ADDR}}' somewhere, it holds a copy of the data — on THAT machine wipe it (./okyouin uninstall)"
    say "or keep it standalone (./okyouin cluster detach --confirm FORK-MY-DATA). Otherwise nothing is left to do."
  else
    say "That machine still holds a full copy of the data and is still running: until you do one of the two"
    say "below it keeps answering RADIUS and logins and its console still writes into this cluster's database."
    say "Do it right away, on THAT machine:"
    say "  · wipe it:             ./okyouin uninstall          (it checks first that the ring no longer lists it)"
    say "  · keep it as its own:  ./okyouin cluster detach --confirm FORK-MY-DATA"
  fi
  if [ -s "${HERE}/config/etcd-ca/ca.key" ]; then
    say ""
    say "It also holds a copy of the cluster's etcd CA key (config/etcd-ca/ca.key), and so do its backups."
    say "Unless the machine and its backups are wiped, replace the CA — on a database node (nothing restarts):"
    say "      ./okyouin cluster rotate-ca"
  fi
  echo
  exit 0
fi

# =============================================================================
# (B) DETACH
# =============================================================================
TOTAL=7
NODE_NAME="$(getenv OKYOUIN_NODE_NAME)"; NODE_ADDR="$(getenv NODE_ADDRESS)"
printf '\n  Detaching %s from its cluster and turning it into a standalone server.\n' "'${NODE_NAME}'"

step "1/${TOTAL}" "checking this node was taken out of the cluster first…"
# The order is mandatory: while the cluster still lists this node, its etcd keeps trying to rejoin
# and its Postgres follows a primary that still counts on it. Asked of the OTHER members.
if [ -z "${RESUMING}" ]; then
  ringf="$(mktemp)"
  if ha_ring_from_peers "${HERE}" "${ENV_FILE}" "${ringf}"; then
    if grep -qF "//${NODE_ADDR}:2380" "${ringf}"; then
      rm -f "${ringf}"
      fail "this node is STILL a member of the cluster (asked at ${HA_RING_EP}) — detaching now would strand it." \
        "Nothing was changed. On another database node FIRST, then come back here:" \
        "  ./okyouin cluster remove-node --node ${NODE_NAME}"
    fi
    rm -f "${ringf}"
    ok "not a cluster member any more (asked at ${HA_RING_EP})"
  else
    rm -f "${ringf}"
    # No member answered: whether this node is still in the ring is UNKNOWN, not "no" (taranac).
    if have_tty && ! confirmed NOT-A-MEMBER; then
      printf '\n  WARNING: no other member of the cluster answers from here (%s), so it cannot\n' "${HA_RING_TRIED:-no endpoint in .env}"
      printf '  be checked that this node was taken out of the cluster first. If the cluster still lists it,\n'
      printf '  its etcd will try to rejoin and the cluster keeps counting on it. Safe only if this node was\n'
      printf '  taken out already, or that cluster is gone for good.\n\n'
    fi
    ask_word NOT-A-MEMBER || fail "no other member of the cluster answers from here (${HA_RING_TRIED:-no endpoint in .env}), so it" \
      "cannot be checked that this node was taken out first. Nothing was changed." \
      "If the cluster is merely unreachable, fix that, take this node out on another database node, and come back:" \
      "  ./okyouin cluster remove-node --node ${NODE_NAME}" \
      "If that cluster is gone for good (every other machine wiped or lost), say so too:" \
      "  ./okyouin cluster detach --confirm NOT-A-MEMBER --confirm FORK-MY-DATA"
    NOT_A_MEMBER_PATH=1
    ok "no member answers — going on on your word (NOT-A-MEMBER)"
  fi
else
  ok "resuming: this node left the cluster in the earlier run"
fi

cat <<'BANNER'

  ┌──────────────────────────────────────────────────────────────────────────┐
  │  READ THIS BEFORE CONFIRMING                                             │
  │                                                                          │
  │  This machine holds a COMPLETE COPY of the cluster's database: every     │
  │  user, every MFA secret, every RADIUS and SSO client secret, the audit   │
  │  log — and the master key that opens them. Detaching erases none of it:  │
  │  it makes this machine a second, fully working OkYouIn carrying it all.  │
  │                                                                          │
  │  That is a FORK of your data, not a decommission. If you meant to        │
  │  retire this machine, do NOT detach — wipe it:  ./okyouin uninstall      │
  └──────────────────────────────────────────────────────────────────────────┘

BANNER
ask_word FORK-MY-DATA || fail "this needs an explicit acknowledgement of the box above. Nothing was changed." \
  "If you do want a second, independent OkYouIn carrying a full copy of the data:" \
  "  ./okyouin cluster detach --confirm FORK-MY-DATA"

step "2/${TOTAL}" "taking a backup before changing anything…"
if [ -n "${RESUMING}" ]; then
  ok "skipped — the earlier run took it before it changed anything"
elif bout="$("${WRAPPER}" backup 2>&1)"; then
  ok "backup created: $(printf '%s\n' "${bout}" | grep -oE 'okyouin-backup-[0-9TZ]+\.tar' | tail -1) (in this node's backups volume; copy it off if it matters)"
else
  warn "could not take an automatic backup. Its words:"
  printf '%s\n' "${bout}" | tail -3 | sed 's/^/            /'
  warn "Going on WITHOUT a fresh archive — the data itself is untouched so far."
fi

step "3/${TOTAL}" "stopping the HA stack (the volumes stay)…"
# A pending update finisher (an update waiting for the leader's schema) would start the HA
# stack again once the api turned healthy (B-092 HA-17; taranac).
if docker inspect okyouin-update-finisher >/dev/null 2>&1; then
  docker rm -f okyouin-update-finisher >/dev/null 2>&1 || true
  say "      removed the pending update finisher (okyouin-update-finisher) — it would have restarted the HA stack"
fi
docker compose --project-directory "${HERE}" --env-file "${ENV_FILE}" -f "${HERE}/docker-compose.yml" \
  -f "${HERE}/docker-compose.ha.yml" down >/dev/null 2>&1 || true
ok "stopped"

step "4/${TOTAL}" "clearing the cluster keys from .env…"
grep -qE '^OKYOUIN_HA=' "${ENV_FILE}" && delenv OKYOUIN_HA
for k in "${HA_CLUSTER_KEYS[@]}"; do grep -qE "^${k}=" "${ENV_FILE}" && setenv "${k}" ""; done
ok "cleared (the previous .env: .env.bak-*)"

step "5/${TOTAL}" "making the data directory this node's own again…"
# Clearing .env is NOT enough: standby.signal in the data directory is what makes Postgres a
# replica (taranac: the wait for a writable database never ended). Removed while nothing runs —
# safe here because this node was evicted first: nothing streams to it, the WAL it holds is its own.
if docker volume inspect "${PROJECT}_pg_data" >/dev/null 2>&1; then
  ha_pg_data_unpatroni "${PROJECT}_pg_data" "$(pg_image)" || fail "Patroni's marks could not be removed from ${PROJECT}_pg_data." \
    "Until standby.signal is gone this node's PostgreSQL stays a read-only replica of a cluster it left." \
    "Fix the cause (Docker's daemon, the volume), then run the same command again — it resumes:" \
    "  ./okyouin cluster detach --confirm FORK-MY-DATA"
  ok "standby.signal, recovery.signal and patroni.dynamic.json removed"
  ha_standalone_hba "${PROJECT}_pg_data" "$(pg_image)" || fail "the standalone pg_hba.conf could not be put back into ${PROJECT}_pg_data." \
    "Fix the cause, then run the same command again — it resumes:  ./okyouin cluster detach --confirm FORK-MY-DATA"
  ok "the standalone pg_hba.conf is back"
fi
# The etcd volume holds this node's membership of the cluster it left: kept, a later
# `cluster init` here would start a ring that believes in members that no longer exist (taranac).
docker rm -f okyouin-etcd okyouin-etcd-agent okyouin-probe-listener >/dev/null 2>&1 || true
if docker volume inspect "${PROJECT}_etcd_data" >/dev/null 2>&1; then
  if docker volume rm "${PROJECT}_etcd_data" >/dev/null 2>&1; then ok "this node's etcd state removed (${PROJECT}_etcd_data)"
  else warn "could not remove ${PROJECT}_etcd_data now (a container still uses it). Nothing to do by hand: a later ./okyouin cluster init here removes it first."; fi
fi

step "6/${TOTAL}" "starting this node standalone (its PostgreSQL adopts the data in place)…"
docker compose --project-directory "${HERE}" --env-file "${ENV_FILE}" -f "${HERE}/docker-compose.yml" down >/dev/null 2>&1 || true
docker compose --project-directory "${HERE}" --env-file "${ENV_FILE}" -f "${HERE}/docker-compose.yml" up -d --pull never \
  || fail "the standalone stack did not start (Docker's words above). .env is a standalone server's now." \
    "Fix the cause, then:  ./okyouin up -d   and run the same detach again to finish the clean-up."
writable=""
for _ in $(seq 1 "${OKYOUIN_DETACH_TRIES:-40}"); do
  if docker exec okyouin-db psql -U okyouin -d okyouin -tAc "select not pg_is_in_recovery()" 2>/dev/null | grep -qi '^t'; then
    writable=1; break
  fi
  sleep "${OKYOUIN_DETACH_POLL_S:-3}"
done
[ -n "${writable}" ] || fail "the database did not come up writable in time: it is still in recovery." \
  "Nothing was destroyed — the data directory is intact. Look at:  ./okyouin logs --tail 80 postgres" \
  "then run the same command again:  ./okyouin cluster detach --confirm FORK-MY-DATA"
ok "the database is writable — this node is standalone"

step "7/${TOTAL}" "cleaning what this node inherited from the cluster…"
# The roster came with the data and describes a cluster that is not ours: reduced to this node.
# Soft delete (log rows keep their node_id), never a hard delete (taranac).
if [ -n "${NODE_NAME}" ]; then
  pruned="$(docker exec okyouin-db psql -U okyouin -d okyouin -tAqc "update cluster_nodes set status = 'decommissioned', decommissioned_at = now()
     where status = 'active' and name <> '${NODE_NAME//\'/\'\'}' returning 1" 2>/dev/null | grep -c 1 || true)"
  if [ "${pruned:-0}" -gt 0 ]; then ok "${pruned} former peer(s) marked decommissioned — './okyouin cluster status' shows this node alone"
  else ok "the roster lists this node only"; fi
fi
# Its own address in the cluster (set by ha-join) is what people open it by; a single server
# answers under system.base_url only, so it goes there (S8b-02). The newest row of this machine
# that had one — remove-node may have decommissioned its row before it stopped streaming.
own_url="$(docker exec okyouin-db psql -U okyouin -d okyouin -tAc "select public_url from cluster_nodes
   where (name = '${NODE_NAME//\'/\'\'}' or address = '${NODE_ADDR//\'/\'\'}') and coalesce(public_url, '') <> ''
   order by created_at desc limit 1" 2>/dev/null | tr -d '[:space:]' || true)"
if [ -n "${own_url}" ]; then
  if "${WRAPPER}" cluster public-url --node "${NODE_NAME}" --url "${own_url}" >/dev/null 2>&1; then
    ok "it answers under its own address from the cluster: system.base_url = ${own_url}"
  else
    warn "could not set system.base_url to its address from the cluster (${own_url}) now. Once ./okyouin ps shows the api healthy:"
    warn "  ./okyouin cluster public-url --node ${NODE_NAME} --url ${own_url}"
  fi
fi
# A promoted replica's slots (Patroni keeps them on replicas too) would pin WAL for nobody.
docker exec okyouin-db psql -U okyouin -d okyouin -tAc \
  "select pg_drop_replication_slot(slot_name) from pg_replication_slots where slot_type = 'physical' and not active" >/dev/null 2>&1 || true
ok "inherited replication slots dropped"
if [ -f "${MANIFEST}" ]; then
  mv -f "${MANIFEST}" "${MANIFEST}.detached-$(date -u +%Y%m%dT%H%M%SZ)"
  ok "config/cluster.yml set aside (config/cluster.yml.detached-*, no key in it): a later 'cluster init' here starts a new one"
fi
rm -rf "${HERE}/config/pg-allow-cidr" 2>/dev/null || true
# The former cluster's key material (F2): its etcd CA key, this node's etcd certificate and key, the
# sealed copy, the set-aside CA copies. A standalone fork uses none of it; a later 'cluster init'
# makes a new CA. The cluster's own copy is not ours to remove — it rotates (said below).
had_ca=0; [ ! -s "${HERE}/config/etcd-ca/ca.key" ] || had_ca=1
if ha_remove_cluster_keys "${HERE}" "${ENV_FILE}"; then
  [ -z "${HA_KEYS_REMOVED}" ] || ok "the former cluster's etcd CA and certificates removed from config/ (${HA_KEYS_REMOVED})"
else
  warn "could not remove all of the former cluster's etcd CA and certificates under config/ (not writable by $(id -un), even after giving config/ back):"
  warn "  ${HA_KEYS_LEFT}"
  warn "They hold private keys nothing here uses. Remove them:  cd ${HERE} && sudo rm -rf ${HA_KEYS_LEFT}"
fi

printf '\n  %s is now an independent OkYouIn server with its own copy of the data.\n' "'${NODE_NAME}'"
say "It has NO relationship to its former cluster: nothing replicates in either direction."
if [ "${had_ca}" = 1 ]; then
  say "It held the former cluster's etcd CA key, and its backups made before now still carry it (sealed)."
  say "That cluster should replace its CA — on one of ITS database nodes:  ./okyouin cluster rotate-ca"
fi
if [ -n "${NOT_A_MEMBER_PATH:-}" ]; then
  echo
  say "NEXT: the cluster may still list this node. On its primary (a database node of the old cluster),"
  say "once it is reachable, run:  ./okyouin cluster remove-node --node ${NODE_NAME}"
  say "Until then, and afterwards, the two are independent servers: point clients (RADIUS clients,"
  say "Oky-Gate, apps) at only ONE of them. To bring this machine back into the cluster later: wipe it"
  say "(./okyouin uninstall) and add it again from the cluster (./okyouin cluster add-node); changes"
  say "made here after the detach are not carried over."
fi
echo
exit 0
