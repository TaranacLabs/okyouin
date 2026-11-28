#!/usr/bin/env bash
# =============================================================================
# ha-deconvert.sh — the way back from ha-convert.sh (B-092, stage HA-06). Port of the
# --abandon and shrink modes of taranac deploy/dist/ha-deconvert.sh (develop 522f14470).
#
#   ./ha-deconvert.sh --abandon [--yes]
#       A conversion that never handed the data to Patroni (no OKYOUIN_HA=1 in .env: after
#       --prepare, or a --continue that stopped before its marker step). Removes this node's
#       etcd container and volume, takes the cluster declaration out of .env (the previous
#       .env is kept as .env.bak-*), moves the stack back to its standalone network and
#       starts it. The data was never Patroni's, so nothing about it changes.
#
#   ./ha-deconvert.sh [--yes] [--force] [--confirm NO-OTHER-NODES] [--no-backup]
#       Shrink: THIS node, a converted one (OKYOUIN_HA=1) that is the cluster's LAST database
#       node, back to a standalone server. It stops the HA stack, removes Patroni's
#       patroni.dynamic.json from the data directory (the base postgres refuses data that
#       carries it), takes the HA keys out of .env, starts the stack on the base compose so
#       the standalone image ADOPTS the data in place, drops the orphan replication slots
#       and removes this node's etcd volume.
#       It refuses on a replica (--force waives only that: the last survivor of a cluster
#       whose other machines are gone is demoted by Patroni for lack of quorum), and while
#       the etcd ring or the node roster still holds another database node — a stopped one
#       included: it would come back, win the ring with the witness and promote
#       (split-brain). With neither readable it needs --confirm NO-OTHER-NODES.
#       It takes a backup first (./okyouin backup) and stops when that fails; --no-backup goes
#       on without one. Afterwards it removes the cluster's key material from config/ (the etcd
#       CA and certificates: the cluster is gone). Run again on a node it left standalone, it
#       finishes what an interrupted run left (the departed replicas' slots, the etcd volume).
#
#   ./ha-deconvert.sh --decommission-dead --node-name N [--node-address A] [--yes]
#       A database node died for good: take it out of the still-HA cluster, on a SURVIVING node.
#       Refused when A answers on 2379 (it is not dead: remove-node checks the leader and the
#       quorum). Then the same steps as `./okyouin cluster remove-node --node N` (cluster-remove.sh:
#       manifest published first, etcd member removed, roster row decommissioned, this node's .env
#       lists pruned), and a warning when the ring is left with an EVEN number of voters.
#       Replacing it: afterwards  ./okyouin cluster add-node --address <new or same address>.
#
# Afterwards the witness host is no longer needed:  ./witness-join.sh --leave --confirm NOT-A-MEMBER
# there (the ring it served is gone).
#
# Not here (taranac): the cluster-wide topology lock (HA-17).
# =============================================================================
set -euo pipefail

HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
cd "${HERE}"
ENV_FILE="${HERE}/.env"
PROJECT=okyouin

MODE=shrink; ASSUME_YES=""; FORCE=""; CONFIRM=""; NODE_NAME=""; NODE_ADDRESS=""; NO_BACKUP=""
while [ $# -gt 0 ]; do
  case "$1" in
    # A value flag checks it has its value (taranac 9f882bb5a): the last word of the command is
    # refused by name, never taken as an empty value.
    --confirm|--node-name|--node-address)
      [ $# -ge 2 ] && [ -n "$2" ] || { echo "ha-deconvert: $1 needs a value, and it was the last word of the command. Nothing was changed. (./ha-deconvert.sh --help)" >&2; exit 2; } ;;&
    --abandon)  MODE=abandon; shift ;;
    --yes|-y)   ASSUME_YES=1; shift ;;
    --force)    FORCE=1; shift ;;
    --no-backup) NO_BACKUP=1; shift ;;
    --confirm)  CONFIRM="$2"; shift 2 ;;
    --confirm=*) CONFIRM="${1#--confirm=}"; shift ;;
    --decommission-dead) MODE=decommission-dead; shift ;;
    --node-name)    NODE_NAME="$2"; shift 2 ;;
    --node-address) NODE_ADDRESS="$2"; shift 2 ;;
    -h|--help)  awk 'NR > 2 && /^# =====/ { exit } NR > 2 { sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    *) echo "ha-deconvert: unknown argument: $1 (./ha-deconvert.sh --help)" >&2; exit 2 ;;
  esac
done

[ -f "${HERE}/lib/ha-compose.sh" ] || { echo "ha-deconvert: ✗ ha-compose.sh is missing beside this script — re-extract the complete bundle. Nothing was changed." >&2; exit 1; }
# shellcheck source=lib/ha-compose.sh
. "${HERE}/lib/ha-compose.sh"
say()  { printf 'ha-deconvert: %s\n' "$*"; }
fail() { printf 'ha-deconvert: ✗ %s\n' "$*" >&2; exit 1; }
getenv() { grep -aE "^$1=" "${ENV_FILE}" 2>/dev/null | tail -1 | cut -d= -f2- | tr -d '\r' || true; }
# The upstream images a node runs (N1): the stock postgres and etcd under OkYouIn's own names
# (<prefix>-postgres:16-alpine, <prefix>-etcd:v3.5.17), as the compose files and the release
# archive name them; POSTGRES_IMAGE / OKYOUIN_ETCD_IMAGE in .env override them.
img_prefix() { local p; p="$(getenv OKYOUIN_IMAGE_PREFIX)"; printf '%s' "${p:-ghcr.io/taranaclabs/okyouin}"; }
pg_image()   { local i; i="$(getenv POSTGRES_IMAGE)"; printf '%s' "${i:-$(img_prefix)-postgres:16-alpine}"; }
etcd_image() { local i; i="$(getenv OKYOUIN_ETCD_IMAGE)"; printf '%s' "${i:-$(img_prefix)-etcd:v3.5.17}"; }
setenv() {  # through the file's own inode: owner and mode stay
  local k="$1" v="$2" tmp
  tmp="$(umask 077; mktemp "${ENV_FILE}.XXXXXX")"
  K="${k}" V="${v}" awk 'BEGIN { k = ENVIRON["K"]; v = ENVIRON["V"] }
      index($0, k "=") == 1 { if (!done) print k "=" v; done = 1; next } { print }
      END { if (!done) print k "=" v }' "${ENV_FILE}" > "${tmp}"
  cat "${tmp}" > "${ENV_FILE}"; rm -f "${tmp}"
}
delenv() {
  local k="$1" tmp
  tmp="$(umask 077; mktemp "${ENV_FILE}.XXXXXX")"
  K="${k}" awk 'index($0, ENVIRON["K"] "=") != 1' "${ENV_FILE}" > "${tmp}"
  cat "${tmp}" > "${ENV_FILE}"; rm -f "${tmp}"
}
confirm() {
  [ -z "${ASSUME_YES}" ] || return 0
  local again="./ha-deconvert.sh"; [ "${MODE}" = abandon ] && again="${again} --abandon"
  [ -t 0 ] || fail "no terminal to confirm on. Nothing was changed. Confirm up front:  ${again}${FORCE:+ --force}${CONFIRM:+ --confirm ${CONFIRM}} --yes"
  printf '%s [y/N] ' "$1"
  local reply=""; read -r reply || reply=""
  case "${reply}" in y|Y|yes|YES) return 0 ;; *) fail "aborted. Nothing was changed." ;; esac
}
compose() { docker compose --project-directory "${HERE}" --env-file "${ENV_FILE}" "$@"; }
F_BASE=(-f "${HERE}/docker-compose.yml")
F_HA=(-f "${HERE}/docker-compose.yml" -f "${HERE}/docker-compose.ha.yml")
db_sql() { docker exec okyouin-db psql -U okyouin -d okyouin -tAc "$1" 2>/dev/null; }
am_i_primary() { db_sql 'select not pg_is_in_recovery()' | grep -qi '^t'; }
probe_image() { pg_image; }
# Patroni's marks in the data directory and the standalone pg_hba.conf: ha-compose.sh
# (ha_pg_data_unpatroni, ha_standalone_hba), shared with cluster-remove.sh --detach (HA-16).
patroni_file_rm() { ha_pg_data_unpatroni "${PROJECT}_pg_data" "$(probe_image)"; }
standalone_hba_restore() { ha_standalone_hba "${PROJECT}_pg_data" "$(probe_image)"; }
strip_cluster_keys() {
  local k
  ( umask 077; cp -p "${ENV_FILE}" "${ENV_FILE}.bak-$(date -u +%Y%m%dT%H%M%SZ)" )
  for k in "${HA_CLUSTER_KEYS[@]}"; do grep -qE "^${k}=" "${ENV_FILE}" && setenv "${k}" ""; done
  return 0
}
# The stack on the base compose, its network back to Docker's plan: the base file declares
# no plan (a single node keeps Docker's choice), so stack-network.sh cannot see a difference
# to act on, and whether `up` would replace a pinned network depends on the Compose release.
# A `down` first makes it certain; the stack restarts here anyway.
start_standalone() {
  compose "${F_BASE[@]}" down >/dev/null 2>&1 || true
  compose "${F_BASE[@]}" up -d --pull never
}

[ -f "${ENV_FILE}" ] || fail "no .env in ${HERE} — run this from the bundle directory of the node."
docker version >/dev/null 2>&1 || fail "cannot reach the Docker daemon (root, or a member of the docker group). Nothing was changed."
[ "$(getenv OKYOUIN_ROLE)" != witness ] || fail "this host is an HA witness: there is no database to take back. To retire it, after
  ./okyouin cluster remove-witness on a database node (or when its cluster is gone):  ./witness-join.sh --leave"

# One topology change at a time, cluster-wide: the update's lock in etcd (cluster-versions.sh,
# B-092 HA-17; taranac ha-deconvert.sh) — a node added while this shrink reads the ring would
# be stranded by it. Inherited by cluster-remove.sh (--decommission-dead).
TOPOLOGY_LOCKED=""
topology_lock() {  # <op>
  [ -z "${OKYOUIN_TOPOLOGY_LOCK_HELD:-}" ] || return 0
  [ -f "${HERE}/lib/cluster-versions.sh" ] || return 0
  # shellcheck source=lib/cluster-versions.sh
  . "${HERE}/lib/cluster-versions.sh"
  cv_init "${HERE}" "${ENV_FILE}" db
  cv_topology_lock "$1" || fail "another command is changing this cluster right now: ${CV_LOCK_HOLDER}.
  Nothing was changed. Run this again once it has finished (if that command died, the lock
  frees itself within ${CV_LOCK_TTL_S}s)."
  [ -z "${CV_TOPOLOGY_NOTE}" ] || echo "ha-deconvert: ⚠  ${CV_TOPOLOGY_NOTE}" >&2
  TOPOLOGY_LOCKED=1
  export OKYOUIN_TOPOLOGY_LOCK_HELD=1
  trap 'topology_unlock' EXIT
}
topology_unlock() {
  [ -n "${TOPOLOGY_LOCKED}" ] || return 0
  TOPOLOGY_LOCKED=""
  cv_lock_release >/dev/null 2>&1 || true
  unset OKYOUIN_TOPOLOGY_LOCK_HELD
}

# =============================================================================
# --decommission-dead
# =============================================================================
if [ "${MODE}" = decommission-dead ]; then
  [ "$(getenv OKYOUIN_HA)" = 1 ] || fail "this node is not converted (no OKYOUIN_HA=1 in .env): there is no cluster to take a node out of."
  [ -n "${NODE_NAME}" ] || { echo "ha-deconvert: --decommission-dead needs --node-name <the dead node's cluster name> [--node-address <its address>]." >&2; exit 2; }
  [ -f "${HERE}/lib/cluster-remove.sh" ] || fail "cluster-remove.sh is missing beside this script — re-extract the complete bundle. Nothing was changed."
  say "decommissioning the DEAD node '${NODE_NAME}'${NODE_ADDRESS:+ (${NODE_ADDRESS})} from cluster '$(getenv OKYOUIN_CLUSTER_NAME)'."
  # A node that answers is not dead: taking a LIVE member out this way would skip what remove-node
  # weighs (the leader, the quorum left) — said, not done (taranac).
  if [ -n "${NODE_ADDRESS}" ]; then
    tls=(); [ ! -s "${HERE}/config/etcd-tls/ca.crt" ] || tls=(-v "${HERE}/config/etcd-tls:/tls:ro")
    sch="$(getenv ETCD_CLIENT_SCHEME)"; sch="${sch:-https}"
    if docker run --rm ${tls[@]+"${tls[@]}"} "$(etcd_image)" etcdctl --endpoints="${sch}://${NODE_ADDRESS}:2379" \
         ${tls[@]+--cacert=/tls/ca.crt} --command-timeout=5s endpoint health >/dev/null 2>&1 </dev/null; then
      fail "'${NODE_NAME}' (${NODE_ADDRESS}) answers on 2379 — it is not dead. Nothing was changed.
  Take a live node out with the command that checks the leader and the quorum first:
      ./okyouin cluster remove-node --node ${NODE_NAME}"
    fi
    say "  ${NODE_ADDRESS}:2379 does not answer — treated as dead."
  fi
  topology_lock decommission-dead
  rc=0; bash "${HERE}/lib/cluster-remove.sh" --node "${NODE_NAME}" ${ASSUME_YES:+--yes} || rc=$?
  [ "${rc}" = 0 ] || exit "${rc}"
  voters="$(docker exec okyouin-etcd etcdctl member list 2>/dev/null | grep -c ', false$' || true)"
  if [ -n "${voters}" ] && [ "${voters}" -ge 3 ] && [ $((voters % 2)) -eq 0 ]; then
    say "⚠  the ring now has an EVEN number of voters (${voters}): it survives no more losses than ${voters} minus 1, with one more"
    say "   machine that can fail. Prefer an odd count (add a node, or remove the witness once there are 3+ database nodes)."
  fi
  say "To replace it (a new machine, or the same address rebuilt):  ./okyouin cluster add-node --address <its address>"
  say "If '${NODE_NAME}' ever comes back, do not start it: on it,  ./okyouin uninstall  (it is out of the ring now)."
  exit 0
fi

# =============================================================================
# --abandon
# =============================================================================
if [ "${MODE}" = abandon ]; then
  [ "$(getenv OKYOUIN_HA)" != 1 ] || fail "this node IS converted (OKYOUIN_HA=1): Patroni owns its data. --abandon is only for a conversion
  that never got that far. Nothing was changed. To make it a standalone server again (the cluster's
  only database node):  ./ha-deconvert.sh"
  [ -n "$(getenv DB_HOSTS)$(getenv ETCD_INITIAL_CLUSTER)" ] || fail "this node declares no cluster in .env: it is standalone already. Start it:  ./okyouin up -d"
  # "Has Patroni run on this data?" decides whether going back is safe — not whether etcd ran
  # (the convert starts etcd beside the standalone long before it stops anything).
  ls_out="$(docker run --rm -v "${PROJECT}_pg_data:/d:ro" "$(probe_image)" sh -c 'ls -A /d' 2>&1)" \
    || fail "this node's database volume (${PROJECT}_pg_data) could not be looked at (Docker's words below). Nothing was changed.
$(printf '%s\n' "${ls_out}" | tail -3 | sed 's/^/    | /')
  Once it can be read, run the same command again:  ./ha-deconvert.sh --abandon"
  case "$(docker inspect -f '{{.Config.Image}}' okyouin-db 2>/dev/null || true)" in
    *postgres-ha*) fail "okyouin-db runs the HA image on this data right now, though .env has no OKYOUIN_HA=1. Nothing was changed.
  Stop it first (./okyouin stop postgres), then run the same command again." ;;
  esac
  if printf '%s\n' "${ls_out}" | grep -qx patroni.dynamic.json; then
    fail "Patroni has already run on this node's data (patroni.dynamic.json), but OKYOUIN_HA=1 is missing from .env.
  --abandon cannot undo that: the data directory is Patroni's now. Nothing was changed.
  Forward — finish the conversion:
      printf '\\nOKYOUIN_HA=1\\n' >> .env
      ./lib/ha-convert.sh --continue
  Back — to a standalone server (this node keeps its data):
      printf '\\nOKYOUIN_HA=1\\n' >> .env
      ./ha-deconvert.sh --force --confirm NO-OTHER-NODES"
  fi
  say "ABANDON — Patroni has not run on this data: removing this node's etcd, the cluster declaration in .env,"
  say "  and moving the stack back to its standalone network (it restarts once)."
  confirm "Run this node standalone again?"
  # etcd first, .env last: a failure here leaves the declaration, so the same command runs again.
  docker rm -f okyouin-etcd okyouin-etcd-agent okyouin-probe-listener >/dev/null 2>&1 || true
  if docker volume inspect "${PROJECT}_etcd_data" >/dev/null 2>&1; then
    vout="$(docker volume rm "${PROJECT}_etcd_data" 2>&1)" || fail "could not remove this node's etcd volume (${PROJECT}_etcd_data). .env was not changed yet. Docker's words:
      ${vout}
  Once the cause is gone (a container still using it is named above), run the same command again — it removes it:
      ./ha-deconvert.sh --abandon --yes"
    say "  removed this node's etcd container and volume (${PROJECT}_etcd_data)."
  fi
  strip_cluster_keys
  say "  the cluster keys are out of .env (the previous one: .env.bak-*)."
  start_standalone || fail "the standalone stack did not start (Docker's words above). The node is standalone in .env now;
  once the cause is fixed:  ./okyouin up -d"
  if ha_remove_cluster_keys "${HERE}" "${ENV_FILE}"; then
    say "✅ this node is a standalone server again, running; the cluster's etcd CA and certificates are removed from config/."
  else
    say "✅ this node is a standalone server again, running."
    say "⚠  the cluster's key material could not all be removed (not writable by $(id -un), even after giving config/ back):" >&2
    say "      ${HA_KEYS_LEFT}" >&2
    say "   They hold private keys nothing uses any more. Remove them:  cd ${HERE} && sudo rm -rf ${HA_KEYS_LEFT}" >&2
  fi
  say "  If the witness was already started for this cluster, on THAT host:  ./witness-join.sh --leave --confirm NOT-A-MEMBER"
  exit 0
fi

# =============================================================================
# shrink
# =============================================================================
# The last steps of a shrink, also run alone on a node an interrupted shrink left standalone
# (the printed cure of those steps is this script again, never a psql or docker line).
drop_departed_slots() {
  db_sql "select pg_drop_replication_slot(slot_name) from pg_replication_slots where slot_type='physical'" >/dev/null || return 1
  db_sql "alter system reset synchronous_standby_names" >/dev/null || true
  db_sql "select pg_reload_conf()" >/dev/null || true
}
# The roster of a standalone is this node alone: every other active row (a peer gone for good, an
# older name of a machine) is soft-deleted — left active, it is "a node that never reports" to the
# next cluster's add-node (S8b-05). Soft (the id stays for the log rows), like cluster detach.
STALE_ROWS_PRUNED=0
prune_roster() {
  local me; me="$(getenv OKYOUIN_NODE_NAME)"
  [ -n "${me}" ] || return 0
  STALE_ROWS_PRUNED="$(db_sql "update cluster_nodes set status = 'decommissioned', decommissioned_at = now()
     where status = 'active' and name <> '${me//\'/\'\'}' returning 1" | grep -c 1 || true)"
}
remove_etcd_volume() {  # 0 removed or absent; 1 with VOUT = Docker's words
  docker volume inspect "${PROJECT}_etcd_data" >/dev/null 2>&1 || return 0
  VOUT="$(docker volume rm "${PROJECT}_etcd_data" 2>&1)"
}
if [ "$(getenv OKYOUIN_HA)" != 1 ]; then
  if [ -z "$(getenv DB_HOSTS)" ] && am_i_primary; then
    slots="$(db_sql "select count(*) from pg_replication_slots where slot_type='physical'" | tr -d '[:space:]' || true)"
    vol=""; docker volume inspect "${PROJECT}_etcd_data" >/dev/null 2>&1 && ! docker inspect okyouin-etcd >/dev/null 2>&1 && vol=1
    me="$(getenv OKYOUIN_NODE_NAME)"
    rows=""; [ -z "${me}" ] || rows="$(db_sql "select count(*) from cluster_nodes where status = 'active' and name <> '${me//\'/\'\'}'" | tr -d '[:space:]' || true)"
    if { [ -n "${slots}" ] && [ "${slots}" != 0 ]; } || [ -n "${vol}" ] || { [ -n "${rows}" ] && [ "${rows}" != 0 ]; }; then
      say "this node is standalone already; finishing what a shrink left:"
      if [ -n "${rows}" ] && [ "${rows}" != 0 ]; then
        prune_roster
        say "  ✓ marked ${STALE_ROWS_PRUNED} roster row(s) of the former cluster decommissioned (the roster lists this node alone)"
      fi
      if [ -n "${slots}" ] && [ "${slots}" != 0 ]; then
        drop_departed_slots && say "  ✓ dropped ${slots} replication slot(s) of the departed replicas (they would keep WAL for ever)" \
          || fail "the departed replicas' replication slots could not be dropped (the database's words above). Run this again once ./okyouin ps shows postgres healthy."
      fi
      if [ -n "${vol}" ]; then
        remove_etcd_volume && say "  ✓ removed the former cluster's etcd volume (${PROJECT}_etcd_data)" \
          || fail "could not remove ${PROJECT}_etcd_data. Docker's words: ${VOUT}"
      fi
      say "✅ done — nothing of the cluster is left in the database or its volumes."
      exit 0
    fi
  fi
  fail "this node is not converted (no OKYOUIN_HA=1 in .env): there is nothing to shrink.
  A conversion that stopped half way is undone with:  ./ha-deconvert.sh --abandon"
fi
say "SHRINK — turning this node back into a standalone server."
topology_lock deconvert
if ! am_i_primary; then
  [ -n "${FORCE}" ] || fail "this node is NOT the primary (or its database does not answer). Shrink the PRIMARY, not a replica —
  a replica would come up as a frozen copy. Nothing was changed. Run this on the primary, or, when this is
  the last survivor of a cluster whose other machines are gone for good (Patroni demotes it for lack of
  quorum):
      ./ha-deconvert.sh --force --confirm NO-OTHER-NODES"
  say "⚠  --force: going on though this node does not answer as the primary." >&2
fi

# Must be the LAST database node — asked of the RING and the ROSTER, not of pg_stat_replication:
# a replica that is merely stopped does not stream, yet it is a member (taranac 1.3.2-rc2:
# such a shrink ended in two writable databases).
self_name="$(getenv ETCD_NAME)"; [ -n "${self_name}" ] || self_name="$(getenv OKYOUIN_NODE_NAME)"
self_addr="$(getenv NODE_ADDRESS)"
witness_names=""
ring_rows="$(docker exec okyouin-etcd etcdctl member list 2>/dev/null || true)"
roster_rows="$(docker exec okyouin-db psql -U okyouin -d okyouin -tA -F"$(printf '\t')" -c \
  "SELECT name, address FROM cluster_nodes WHERE status = 'active' AND address IS NOT NULL ORDER BY created_at" 2>/dev/null)" \
  || roster_rows="__unreadable__"
if [ -z "${ring_rows}" ] || [ "${roster_rows}" = "__unreadable__" ]; then
  [ "${CONFIRM}" = NO-OTHER-NODES ] || fail "the $([ -z "${ring_rows}" ] && echo 'etcd ring' || echo 'node roster') cannot be read on this node, so it cannot be checked that no other
  database node is still a member. Nothing was changed. A member that is only stopped comes back, finds
  the witness and promotes itself: two writable databases. Check the cluster first:
      ./okyouin cluster status
  If every other machine of this cluster is gone for good (wiped, or never coming back), say so and run again:
      ./ha-deconvert.sh${FORCE:+ --force} --confirm NO-OTHER-NODES"
  say "⚠  --confirm NO-OTHER-NODES: the ring / roster could not be read; going on on your word." >&2
else
  others=""
  # The witness is a ring member with no roster row; every other ring member is a database node.
  while IFS= read -r line; do
    [ -n "${line}" ] || continue
    m_name="$(printf '%s' "${line}" | awk -F', ' '{print $3}')"
    m_peer="$(printf '%s' "${line}" | awk -F', ' '{print $4}')"; m_peer="${m_peer#*://}"; m_peer="${m_peer%:*}"
    { [ -n "${m_name}" ] && [ "${m_name}" = "${self_name}" ]; } && continue
    [ -n "${self_addr}" ] && [ "${m_peer}" = "${self_addr}" ] && continue
    if [ -z "${m_name}" ] || printf '%s\n' "${roster_rows}" | awk -F'\t' -v n="${m_name}" -v a="${m_peer}" '$1 == n || $2 == a { f = 1 } END { exit !f }'; then
      others="${others}${m_name:-unstarted}	${m_peer}"$'\n'
    else
      witness_names="${witness_names} ${m_name}"
    fi
  done <<<"${ring_rows}"
  while IFS=$'\t' read -r r_name r_addr; do
    [ -n "${r_name}" ] || continue
    { [ "${r_name}" = "$(getenv OKYOUIN_NODE_NAME)" ] || [ "${r_addr}" = "${self_addr}" ]; } && continue
    printf '%s' "${others}" | awk -F'\t' -v n="${r_name}" '$1 == n { f = 1 } END { exit !f }' && continue
    others="${others}${r_name}	${r_addr}"$'\n'
  done <<<"${roster_rows}"
  if [ -n "${others}" ]; then
    {
      echo "ha-deconvert: ✗ refusing — this cluster still has other database node(s):"
      while IFS=$'\t' read -r o_name o_addr; do
        if [ -n "${o_name}" ]; then printf '    %-24s %s\n' "${o_name}" "${o_addr}"; fi
      done <<<"${others}"
      echo "  Nothing was changed. A member that is only stopped is still a member: when it comes back it"
      echo "  finds the witness, holds two votes of three and promotes itself — and this node would be a"
      echo "  second writable database next to it. Take each one out of the cluster first, here, then run this again:"
      while IFS=$'\t' read -r o_name o_addr; do
        case "${o_name}" in
          "") ;;
          unstarted) echo "      ./okyouin cluster remove-node --address ${o_addr}" ;;
          *) echo "      ./okyouin cluster remove-node --node ${o_name}" ;;
        esac
      done <<<"${others}"
      echo "      ./ha-deconvert.sh"
    } >&2
    exit 1
  fi
  say "✓ no other database node is in the ring or the roster${witness_names:+ (the witness:${witness_names})}."
fi
streamers="$(db_sql "select count(*) from pg_stat_replication where state is not null" | tr -d '[:space:]' || true)"
if [ -n "${streamers}" ] && [ "${streamers}" != 0 ]; then
  [ -n "${FORCE}" ] || fail "${streamers} replica(s) still stream from this node: shrinking now would orphan them. Nothing was changed.
  Take the other nodes out first, then run this again (--force overrides: they are left stranded)."
  say "⚠  --force: shrinking with ${streamers} replica(s) attached — they are orphaned." >&2
fi

say "This takes a backup, stops HA and adopts Patroni's data directory into the standalone image in place."
confirm "Shrink this node to a standalone server now?"

# A backup before anything changes (S8-12; cluster detach does the same): an archive of this
# node's configuration in its backups volume. It failing stops the shrink — --no-backup
# says the operator has one (or does not want one).
if [ -n "${NO_BACKUP}" ]; then
  say "⚠  --no-backup: no archive is taken before the shrink."
elif bout="$("${HERE}/okyouin" backup 2>&1)"; then
  say "backup created: $(printf '%s\n' "${bout}" | grep -oE 'okyouin-backup-[0-9TZ]+\.tar' | tail -1) (./okyouin backup list; copy it off this host if it matters)"
else
  printf '%s\n' "${bout}" | tail -5 | sed 's/^/    | /' >&2
  fail "the backup before the shrink failed (its words above). Nothing was changed.
  Fix the cause (./okyouin ps: the api must be running) and run this again, or go on without one:
      ./ha-deconvert.sh${FORCE:+ --force}${CONFIRM:+ --confirm ${CONFIRM}} --no-backup${ASSUME_YES:+ --yes}"
fi

# A pending update finisher (an update waiting for the leader's schema) would start the HA
# stack again once the api turned healthy (B-092 HA-17; taranac).
if docker inspect okyouin-update-finisher >/dev/null 2>&1; then
  docker rm -f okyouin-update-finisher >/dev/null 2>&1 || true
  say "removed the pending update finisher (okyouin-update-finisher) — it would have restarted the HA stack."
fi
say "stopping the HA stack (volumes stay) ..."
compose "${F_HA[@]}" down || fail "the HA stack could not be taken down (Docker's words above). Nothing else was changed:
  .env still says OKYOUIN_HA=1. Start it again with  ./okyouin up -d , or fix the cause and run this again."
patroni_file_rm || fail "patroni.dynamic.json (and Patroni's standby.signal) could not be removed from the database volume. The HA stack is stopped and .env
  still says OKYOUIN_HA=1 (the base postgres would refuse this data while the file is there).
  Forward, as HA again:  ./okyouin up -d
  Or, once Docker can run a container on ${PROJECT}_pg_data again (its words above), run the shrink again — with the
  HA stack stopped it can no longer ask the ring, so it needs both words (this is the last database node):
      ./ha-deconvert.sh --force --confirm NO-OTHER-NODES --no-backup --yes"
standalone_hba_restore || fail "this node's standalone pg_hba.conf could not be put back into the data directory. The HA stack is
  stopped and .env still says OKYOUIN_HA=1. Forward, as HA again:  ./okyouin up -d   or fix the cause (Docker's
  daemon, the database volume ${PROJECT}_pg_data) and run this again:
      ./ha-deconvert.sh --force --confirm NO-OTHER-NODES --no-backup --yes"
# The etcd volume while nothing uses it: etcd stopped with the HA stack. Kept, it would
# make a later conversion of this machine meet a ring it no longer belongs to.
if docker volume inspect "${PROJECT}_etcd_data" >/dev/null 2>&1; then
  remove_etcd_volume \
    && say "removed this node's etcd volume (${PROJECT}_etcd_data)." \
    || say "⚠  could not remove ${PROJECT}_etcd_data (${VOUT}). Once this shrink has finished, run ./ha-deconvert.sh again: it removes it." >&2
fi
say "removing the HA markers from .env (the previous one: .env.bak-*) ..."
delenv OKYOUIN_HA
strip_cluster_keys
SLOTS_CURE="./ha-deconvert.sh   (run again once the stack runs: it drops the departed replicas' slots)"
say "starting the stack on the base compose (the standalone image adopts the data directory) ..."
start_standalone || fail "the standalone stack did not start (Docker's words above). .env is standalone now (a single
  server); what is left of the shrink is to start it and drop the departed replicas' slots. Once the cause is
  fixed (a container outside this stack still attached to ${PROJECT}_default is one; Docker names it above), run:
      ./okyouin up -d
      ${SLOTS_CURE}"
writable=""
for _ in $(seq 1 "${OKYOUIN_DECONVERT_TRIES:-60}"); do
  if am_i_primary; then writable=1; break; fi
  sleep 5
done
[ -n "${writable}" ] || fail "the standalone database did not come up writable within the timeout. .env is standalone now.
  Check:  ./okyouin logs --tail 80 postgres   (it must not be in recovery), then  ./okyouin up -d
  and drop the departed replicas' slots:  ${SLOTS_CURE}"
# The departed replicas' slots would pin WAL forever; nothing waits for a gone standby.
drop_departed_slots || say "⚠  the departed replicas' replication slots could not be dropped now. Run ./ha-deconvert.sh again in a minute: it drops them." >&2
prune_roster
[ "${STALE_ROWS_PRUNED:-0}" -eq 0 ] || say "marked ${STALE_ROWS_PRUNED} roster row(s) of the former cluster decommissioned — the roster lists this node alone."
# Its own address in the cluster is what people open it by; a single server answers under
# system.base_url only, so it goes there (S8b-02, as cluster detach).
own_url="$(db_sql "select public_url from cluster_nodes where name = '$(getenv OKYOUIN_NODE_NAME | sed "s/'/''/g")'
   and status = 'active' and coalesce(public_url, '') <> '' limit 1" | tr -d '[:space:]' || true)"
if [ -n "${own_url}" ]; then
  if "${HERE}/okyouin" cluster public-url --node "$(getenv OKYOUIN_NODE_NAME)" --url "${own_url}" >/dev/null 2>&1; then
    say "it answers under its own address from the cluster: system.base_url = ${own_url}"
  else
    say "⚠  could not set system.base_url to its address from the cluster (${own_url}) now. Once ./okyouin ps shows the api healthy:" >&2
    say "      ./okyouin cluster public-url --node $(getenv OKYOUIN_NODE_NAME) --url ${own_url}" >&2
  fi
fi
# The cluster's key material: the cluster is gone, so its etcd CA key and certificates have
# nothing left to secure here (S8-13; a later 'cluster init' makes a new CA).
# With them every CA copy a restore or an init-ca set aside (ha_remove_cluster_keys, F2).
if ha_remove_cluster_keys "${HERE}" "${ENV_FILE}"; then
  [ -z "${HA_KEYS_REMOVED}" ] || say "removed the cluster's etcd CA and certificates from config/ (${HA_KEYS_REMOVED}; the cluster is gone, a new one gets a new CA)."
else
  say "⚠  could not remove all of the cluster's etcd CA and certificates under config/ (not writable by $(id -un), even after giving config/ back):" >&2
  say "      ${HA_KEYS_LEFT}" >&2
  say "   They hold private keys nothing uses any more. Remove them:  cd ${HERE} && sudo rm -rf ${HA_KEYS_LEFT}" >&2
fi
say "✅ done — this node is a STANDALONE server again."
say "  · The witness host is no longer needed. The ring it served is gone, so on THAT host:"
say "        ./witness-join.sh --leave --confirm NOT-A-MEMBER"
say "  · Any other DATABASE machine still pointed at this cluster (a join that failed, a member never removed)"
say "    holds its key material and a copy of the data. On each:   ./okyouin uninstall --confirm=NOT-A-MEMBER"
say "    NOT on a machine removed with 'cluster remove-node' and kept with 'cluster detach': it is its own"
say "    standalone server now, and uninstall would wipe it."
# The machines BY ADDRESS, out of the manifest (taranac): the one this advice exists for — a join
# that never finished — is the one most likely forgotten, so it is printed, not described.
if [ -f config/cluster.yml ] && command -v python3 >/dev/null 2>&1; then
  pending_addrs="$(python3 ./lib/cluster-manifest.py pending --file config/cluster.yml 2>/dev/null | cut -f2 || true)"
  listed=""
  while IFS=$'\t' read -r m_name m_addr m_role; do
    [ -n "${m_addr}" ] && [ "${m_addr}" != "${self_addr}" ] || continue
    [ -n "${listed}" ] || { say "    This cluster declared the machines below; on each, its command:"; listed=1; }
    m_note=""; printf '%s\n' "${pending_addrs}" | grep -qxF -- "${m_addr}" && m_note="  ← its join never finished — the one most often left standing"
    m_cmd="./okyouin uninstall --confirm=NOT-A-MEMBER"
    [ "${m_role}" = witness ] && m_cmd="./witness-join.sh --leave --confirm NOT-A-MEMBER"
    say "$(printf '      %-15s  %-20s %-8s %s%s' "${m_addr}" "${m_name}" "${m_role}" "${m_cmd}" "${m_note}")"
  done < <(python3 ./lib/cluster-manifest.py list --file config/cluster.yml 2>/dev/null || true)
  [ -n "${listed}" ] || say "    (config/cluster.yml declares no machine other than this one.)"
  mv -f config/cluster.yml "config/cluster.yml.deconverted-$(date -u +%Y%m%dT%H%M%SZ)" 2>/dev/null \
    && say "  · config/cluster.yml is set aside (config/cluster.yml.deconverted-*): a later 'cluster init' starts a new one.
    It is kept on purpose — it holds no key, only the list of machines above; delete it once each is done."
fi
rm -rf "${HERE}/config/pg-allow-cidr" 2>/dev/null || true
# A CA rotation's next.crt/next.key (present only while `cluster rotate-ca` is under way; HA-18,
# taranac step 6): the ring is gone, so no rotation will finish them — and kept, they would read as
# a rotation cut short to whatever cluster this machine joins or founds next.
if [ -e config/etcd-ca/next.crt ] || [ -e config/etcd-ca/next.key ]; then
  rm -f config/etcd-ca/next.crt config/etcd-ca/next.key \
    && say "  · removed config/etcd-ca/next.* (an unfinished CA rotation of this cluster)." \
    || true
fi
