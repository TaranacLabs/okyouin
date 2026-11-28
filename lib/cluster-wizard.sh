#!/usr/bin/env bash
# =============================================================================
# cluster-wizard.sh — the HA setup wizard of a database node (B-092, stage HA-15a).
#   ./okyouin cluster init        --cluster NAME --address A --witness W[=NAME] --node N[=NAME]
#   ./okyouin cluster add-witness --address W
#   ./okyouin cluster add-node    --address N
#   ./okyouin cluster sync
#   ./okyouin cluster remove-witness [--address W] [--forget W]          (HA-16)
#   ./okyouin cluster add-node --address N --reinstall · add-witness --address W --reinstall   (HA-16)
#   ./okyouin cluster manifest-publish [FILE] · manifest-fetch
#   ./okyouin cluster reinit <member> --confirm WIPE-REPLICA                (rebuild one member's data)
#
# Port of taranac deploy/dist/cluster-wizard.sh (develop 522f14470): cmd_init, cmd_add_witness,
# cmd_add_node, cmd_sync, ensure_manifest, preflight. Orchestration only — every mechanism it
# drives exists and is owned elsewhere:
#   cluster-manifest.py   config/cluster.yml (read/write)
#   ha-convert.sh         standalone → seed (--prepare, then --continue)
#   cluster-broker.py     the one-shot join channel (it issues the replica's join token itself)
#   ./okyouin cluster …   the api's cluster CLI (status, public-url, decommission, switchover…)
#
# THE ORDER IS FIXED (physics, not preference): `ha-convert.sh --continue` refuses to prune the
# ring unless the WITNESS is a live member, and the witness needs a leaf signed by the CA that
# only --prepare creates. So: init prepares and STOPS, add-witness brings the witness up and
# completes the conversion, add-node grows the cluster one node at a time.
#
# THE STEP CONTRACT: every step announces itself before it runs, asserts an OBSERVABLE outcome,
# and on failure names the step and carries its own cure ("step 4/9: …"). "The command returned
# 0" is never an outcome.
#
# Exit codes: 0 done (or nothing to do) · 1 a step refused or failed (what / why / how printed;
# the text says whether anything changed) · 2 usage · 3 (add-witness) the database is converted
# and this node is the primary, but ha-convert's last steps did not finish (its words above).
#
# OkYouIn differences from taranac:
#   · the cluster's copy of the manifest lives in etcd (/okyouin/cluster/manifest, base64), not
#     in the api's settings store (no such endpoint; scope is deploy/). Consequence: init cannot
#     publish (etcd does not run before the conversion) — add-witness publishes it.
#   · --prepare writes the cluster block of .env itself (taranac's wizard wrote it first).
#   · nobody is asked for a node's public address (owner decision 2026-11-27): the seed's is its
#     system.base_url (which the install fills), a joining node's is ITS own (ha-join.sh); an old
#     --public-url / --confirm TRUSTED-LINK on the command line is ignored with a one-line notice.
#   · a node --prepare did not declare: add-node widens THIS node's PG_ALLOW_CIDR by the node's
#     /32 and applies it to the running Patroni without a restart (ha-entrypoint.sh --render +
#     SIGHUP); every other member is checked by the preflight and cured there by `cluster sync`.
#   · a cluster built with the low-level tools (no manifest anywhere) gets one adopted from its
#     roster and ring on the first add-node / sync.
# =============================================================================
set -uo pipefail   # NOT -e: every failure is reported by a named step.

LIB="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"   # this code's own directory (lib/)
HERE="$(dirname "${LIB}")"                                # the install root: .env, config/, compose files
cd "${HERE}" || exit 1

ENV_FILE="${HERE}/.env"
MANIFEST="${HERE}/config/cluster.yml"
CM="${LIB}/cluster-manifest.py"
BROKER="${LIB}/cluster-broker.py"
CONVERT="${LIB}/ha-convert.sh"
WRAPPER="${HERE}/okyouin"
CA_DIR="${HERE}/config/etcd-ca"
TLS_DIR="${HERE}/config/etcd-tls"
SECRETS_DIR="${HERE}/config/cluster-secrets"
MANIFEST_KEY="/okyouin/cluster/manifest"
MANIFEST_ABSENT_RC=5
# The backend's freshness window of a heartbeat (service_health.STALE_AFTER_SECONDS).
STALE_AFTER_SECONDS=90
WAIT_SECONDS="${OKYOUIN_WIZARD_WAIT_S:-120}"
POLL_S="${OKYOUIN_WIZARD_POLL_S:-2}"
PREFLIGHT_WAIT_S="${OKYOUIN_PREFLIGHT_WAIT_S:-180}"
PREFLIGHT_POLL_S="${OKYOUIN_PREFLIGHT_POLL_S:-10}"
ASSUME_YES=""
ENV_BACKED_UP=""
MANIFEST_ENSURED=""

# shellcheck source=lib/ha-compose.sh
. "${LIB}/ha-compose.sh"

# ── Output: the step contract ────────────────────────────────────────────────
STEP_NO=0; STEP_TOTAL=0; STEP_NAME=""
steps()  { STEP_TOTAL="$1"; STEP_NO=0; }
step()   { STEP_NO=$((STEP_NO + 1)); STEP_NAME="$1"; printf '\nstep %d/%d: %s\n' "${STEP_NO}" "${STEP_TOTAL}" "$1"; }
ok()     { printf '   ✓ %s\n' "$1"; }
info()   { printf '     %s\n' "$1"; }
warn()   { printf '   ! %s\n' "$1"; }
hdr()    { printf '\n%s\n' "$1"; }
fail() {  # <headline> [lines…] — before any step ran
  printf '✗ %s\n' "$1" >&2; shift
  local l; for l in "$@"; do printf '  %s\n' "${l}" >&2; done
  evicted_state >&2
  exit 1
}
usage_fail() { printf '✗ %s\n' "$1" >&2; [ -z "${2:-}" ] || printf '  %s\n' "$2" >&2; exit 2; }
# An option an older release asked for and this one does not: one line, then the run goes on.
ignored_option() { printf '   ! %s is no longer needed and is ignored: %s.\n' "$1" "$2"; }
old_confirm() {  # <word>: init's only --confirm was TRUSTED-LINK (owner decision 2026-11-27: gone)
  [ "$1" = TRUSTED-LINK ] || usage_fail "unknown option '--confirm $1' for 'cluster init'." "Run  ./okyouin cluster --help  for the supported options."
  ignored_option "--confirm TRUSTED-LINK" "nothing is asked to be confirmed any more (the network requirement: HA.md §2)"
}
step_fail() {  # <what happened> [why / cure lines…]
  printf '\n✗ step %d/%d (%s): %s\n' "${STEP_NO}" "${STEP_TOTAL}" "${STEP_NAME}" "$1" >&2; shift
  local l; for l in "$@"; do printf '  %s\n' "${l}" >&2; done
  evicted_state >&2
  exit "${STEP_EXIT:-1}"
}

# ── What this run has already done that a failure does not undo (taranac 522c409e2) ──
# `add-node --reinstall` / `add-witness --reinstall` EVICT the member first and only then try to
# bring it back. A failure after the eviction used to end with "nothing was changed" while the
# ring was already a member short. So the eviction is recorded the moment it succeeds, and every
# failure from then on (step_fail, fail) states it, with the one command that brings the member
# back. Cleared once the member is back in the ring or the roster.
EVICTED_NAME=""; EVICTED_ADDR=""; EVICTED_VERB=""
evicted_state() {
  [ -n "${EVICTED_ADDR}" ] || return 0
  printf '\n  This run has already taken %s (%s) out of the cluster (--reinstall), and that\n' \
    "${EVICTED_NAME:-the member}" "${EVICTED_ADDR}"
  printf '  is not undone: it is in neither the etcd ring nor the node roster now, and the\n'
  printf '  cluster runs without it. Once the cause above is fixed, add it back — it is not a\n'
  printf '  member any more, so without --reinstall:\n'
  printf '%s\n' "    ./okyouin cluster ${EVICTED_VERB:-add-node} --address ${EVICTED_ADDR}"
}

# Where an address stands, as three facts — "declared=yes|no|unknown ring=yes|no|unknown
# roster=yes|no|unknown" (taranac 8e143d1c2, 35551ad0a). Asked before and after an eviction, so
# what a failed one changed is reported from the cluster, never assumed. "declared" is the
# CLUSTER's copy of config/cluster.yml (the one every node takes whole); this node's file only
# when nothing was ever published.
member_standing() {  # <address>
  local d=no r=unknown o=unknown ring rows pub frc=0
  pub="$(mktemp)"
  manifest_fetch "${pub}" || frc=$?
  case "${frc}" in
    0) python3 "${CM}" get --address "$1" --file "${pub}" >/dev/null 2>&1 && d=yes ;;
    "${MANIFEST_ABSENT_RC}") cm get --address "$1" >/dev/null 2>&1 && d=yes ;;
    *) d=unknown ;;
  esac
  rm -f "${pub}" "${pub}.err"
  if ring="$(etcd_members)"; then
    r=no; printf '%s\n' "${ring}" | grep -qF -- "//$1:2380" && r=yes
  fi
  if rows="$(psql_q "select name from cluster_nodes where status = 'active' and address = '$1'")"; then
    o=no; [ -n "${rows}" ] && o=yes
  fi
  printf 'declared=%s ring=%s roster=%s\n' "${d}" "${r}" "${o}"
}
standing_of() { printf '%s\n' "$1" | tr ' ' '\n' | sed -n "s/^$2=//p"; }
# A failed reinstall eviction: report only what held before and does not now.
evicted_part_way() {  # <who> <address> <before> <why lines…>
  local who="$1" addr="$2" before="$3" after what b a; shift 3
  after="$(member_standing "${addr}")"
  local -a lost=() retry=()
  for what in declared ring roster; do
    b="$(standing_of "${before}" "${what}")"; a="$(standing_of "${after}" "${what}")"
    [ "${b}" = yes ] || continue
    case "${what}:${a}" in
      declared:no)      lost+=("  · the cluster's copy of config/cluster.yml no longer declares it") ;;
      ring:no)          lost+=("  · it is no longer a member of the etcd ring") ;;
      roster:no)        lost+=("  · it has no active roster row any more") ;;
      declared:unknown) lost+=("  · whether the cluster's copy of config/cluster.yml still declares it cannot be read here now") ;;
      ring:unknown)     lost+=("  · whether it is still in the etcd ring cannot be read here now") ;;
      roster:unknown)   lost+=("  · whether it still has its roster row cannot be read here now") ;;
    esac
  done
  if [ ${#lost[@]} -eq 0 ]; then
    step_fail "could not evict ${who}" "The cluster was left as it was; nothing has been added. The eviction said:" "$@" \
      "Cure: fix what it names, then run the same command again:" "  ./okyouin cluster add-node --address ${addr} --reinstall"
  fi
  if [ "$(standing_of "${after}" declared)" = no ] \
     && { [ "$(standing_of "${after}" ring)" = yes ] || [ "$(standing_of "${after}" roster)" = yes ]; }; then
    # Still a member, no longer declared: the next add-node would refuse it.
    if cm get --address "${addr}" >/dev/null 2>&1; then
      retry=("Cure: publish this node's config/cluster.yml (it declares it), then run the same command again:"
             "  ./okyouin cluster manifest-publish config/cluster.yml"
             "  ./okyouin cluster add-node --address ${addr} --reinstall")
    else
      retry=("Cure: declare it again and publish, then run the same command again:"
             "  ./lib/cluster-manifest.py add-node --name ${who} --address ${addr}"
             "  ./okyouin cluster manifest-publish config/cluster.yml"
             "  ./okyouin cluster add-node --address ${addr} --reinstall")
    fi
  else
    retry=("Cure: fix what it names, then run the same command again:" "  ./okyouin cluster add-node --address ${addr} --reinstall")
  fi
  step_fail "could not evict ${who} — it stopped part-way" "Nothing has been added, but the eviction had already changed this:" \
    "${lost[@]}" "It said:" "$@" "${retry[@]}"
}
indent_block() { printf '%s\n' "$1" | sed 's/^/  /'; }

# ── .env ─────────────────────────────────────────────────────────────────────
getenv() { ha_env_value "${ENV_FILE}" "$1"; }
backup_env() {
  [ -z "${ENV_BACKED_UP}" ] || return 0
  local b; b="${ENV_FILE}.bak-$(date -u +%Y%m%dT%H%M%SZ)"
  ( umask 077; cp -p "${ENV_FILE}" "${b}" ) && ENV_BACKED_UP=1
  info ".env saved as ${b##*/} before it is changed"
}
setenv() {  # <key> <value> — the file keeps its inode and mode (cat >, not mv)
  local k="$1" v="$2" tmp
  backup_env
  tmp="$(umask 077; mktemp "${ENV_FILE}.XXXXXX")"
  K="${k}" V="${v}" awk 'BEGIN { k = ENVIRON["K"]; v = ENVIRON["V"] }
      index($0, k "=") == 1 { if (!done) print k "=" v; done = 1; next } { print }
      END { if (!done) print k "=" v }' "${ENV_FILE}" > "${tmp}"
  cat "${tmp}" > "${ENV_FILE}"; rm -f "${tmp}"
}

need_cmd() { command -v "$1" >/dev/null 2>&1 || fail "'$1' is not installed on this host, and the wizard needs it." \
  "Nothing was changed. Install it (Debian/Ubuntu: sudo apt-get install -y $2), then run the same command again."; }
confirm() {  # <question> → 0 yes
  [ -n "${ASSUME_YES}" ] && return 0
  if [ ! -t 0 ]; then
    printf '  %s — no terminal to ask on, and --yes was not given.\n' "$1" >&2
    return 1
  fi
  local a; read -r -p "  $1 [y/N] " a
  case "${a}" in y|Y|yes|YES) return 0 ;; esac
  return 1
}
ask() {  # <varname> <prompt> <default> — only on a terminal and without --yes
  local __v="$1" __p="$2" __d="$3" __a=""
  if [ -n "${ASSUME_YES}" ] || [ ! -t 0 ]; then printf -v "${__v}" '%s' "${__d}"; return 0; fi
  read -r -p "  ${__p}${__d:+ [${__d}]}: " __a
  printf -v "${__v}" '%s' "${__a:-${__d}}"
}
# ask, and check the answer AT THE PROMPT (OkYouIn's own; taranac's ask has the same gap):
# a value that would be refused later (a typo, a stray byte from a keyboard layout) is said
# at once and asked again, never carried into the plan and refused after "Proceed?".
# A blank answer is returned as it is: whether one is allowed is the caller's decision.
# Off a terminal or with --yes nothing can be asked again: the default is checked instead,
# and 1 is returned for the caller to refuse with its own cure.
ask_valid() {  # <varname> <prompt> <default> <validator> <rule text>
  local __v="$1" __p="$2" __d="$3" __chk="$4" __rule="$5" __a=""
  if [ -n "${ASSUME_YES}" ] || [ ! -t 0 ]; then
    printf -v "${__v}" '%s' "${__d}"
    [ -z "${__d}" ] || "${__chk}" "${__d}"
    return
  fi
  while :; do
    __a=""; read -r -p "  ${__p}${__d:+ [${__d}]}: " __a || { printf '\n'; step_fail "no answer (the input ended) to: ${__p}" "Nothing was changed."; }
    __a="${__a:-${__d}}"
    if [ -z "${__a}" ] || "${__chk}" "${__a}"; then printf -v "${__v}" '%s' "${__a}"; return 0; fi
    printf '  ✗ %s is not usable: %s Type it again (Ctrl-C stops; nothing was changed).\n' "$(shown "${__a}")" "${__rule}" >&2
  done
}
# A value as the operator should see it in a message: quoted, every byte that is not printable
# ASCII as \xNN. A stray UTF-8 lead byte (\xd0 from a Cyrillic layout) is otherwise invisible
# or garbled on the terminal, and "'okyouin' is not usable" would make no sense.
shown() {
  python3 -c 'import sys; v = sys.argv[1].encode("utf-8", "surrogateescape")
print("\x27" + "".join(chr(b) if 32 <= b < 127 else "\\x%02x" % b for b in v) + "\x27")' "$1" 2>/dev/null \
    || printf "'%s'" "$1"
}
# `shift 2` with one word left fails WITHOUT shifting, and this file runs without -e: a value
# flag typed last (`--cluster` and Enter) would spin its option loop for ever (taranac
# 9f882bb5a). Every value-taking flag calls this first with the loop's "$@".
need_value() {
  [ $# -ge 2 ] || usage_fail "$1 needs a value, and it was the last word of the command." \
    "Nothing was changed. Give it one (e.g.  $1 <value>), or see  ./okyouin cluster --help"
}
wait_until() {  # <seconds> <command…>
  local budget="$1" waited=0; shift
  while :; do
    "$@" && return 0
    [ "${waited}" -lt "${budget}" ] || return 1
    sleep "${POLL_S}"; waited=$((waited + POLL_S)); [ "${POLL_S}" -gt 0 ] || waited=$((waited + 1))
  done
}

# C locale: in a UTF-8 locale a range like [A-Za-z] may match letters outside ASCII, which
# the manifest (Python's NAME_RE) and etcd refuse. One line only: a value with a newline is no name.
valid_name() { [ "$1" = "${1//$'\n'/}" ] && printf '%s' "$1" | LC_ALL=C grep -Eqx '[A-Za-z0-9][A-Za-z0-9._-]{0,62}'; }
NAME_RULE="letters, digits, '.', '_', '-' (ASCII only), starting with a letter or digit, at most 63."
ADDRESS_RULE="a bare IP or DNS name, no scheme and no port."
valid_address() {  # one definition of a usable address: the manifest helper's
  local tmp rc; tmp="$(mktemp -d)"
  python3 "${CM}" init --file "${tmp}/probe.yml" --address "$1" >/dev/null 2>&1; rc=$?
  rm -rf "${tmp}"; return ${rc}
}
valid_node_spec() {  # <address>[=<name>], as --node takes it
  local a="${1%%=*}"
  case "$1" in *=*) valid_name "${1#*=}" || return 1 ;; esac
  [ -n "${a}" ] && valid_address "${a}"
}
is_ipv4() { printf '%s' "$1" | grep -Eqx '([0-9]{1,3}\.){3}[0-9]{1,3}'; }
split_addr_name() {  # <ADDR[=NAME]> <option> → SPEC_ADDR, SPEC_NAME
  SPEC_ADDR="${1%%=*}"; SPEC_NAME=""
  case "$1" in *=*) SPEC_NAME="${1#*=}" ;; esac
  [ -n "${SPEC_ADDR}" ] || usage_fail "$2 needs <address> or <address>=<name>." "e.g.  $2 192.0.2.41=witness"
}
cm() { python3 "${CM}" "$@" --file "${MANIFEST}"; }

# True when <address> is inside the comma-separated <cidr list>. A DNS name cannot be judged
# here (this host's resolver is not the member's): "cannot disprove" = covered, said by the caller.
cidr_covers() {
  python3 - "$1" "$2" <<'PY'
import ipaddress, sys
try:
    addr = ipaddress.ip_address(sys.argv[1])
except ValueError:
    sys.exit(0)
for part in (p.strip() for p in sys.argv[2].split(",")):
    if not part:
        continue
    try:
        net = ipaddress.ip_network(part if "/" in part else part + "/32", strict=False)
    except ValueError:
        continue
    if addr in net:
        sys.exit(0)
sys.exit(1)
PY
}

# ── The local stack ──────────────────────────────────────────────────────────
psql_q() {  # <sql> → tab-separated rows (the local database, primary or replica)
  docker exec okyouin-db psql -U okyouin -d okyouin -tA -F $'\t' -c "$1" 2>/dev/null
}
db_running() { docker inspect -f '{{.State.Running}}' okyouin-db 2>/dev/null | grep -qi true; }
is_local_primary() { psql_q "select not pg_is_in_recovery()" | grep -qx t; }
etcd_running() { docker inspect -f '{{.State.Running}}' okyouin-etcd 2>/dev/null | grep -qi true; }
etcdctl() { docker exec okyouin-etcd etcdctl "$@"; }

# name<TAB>peer URLs<TAB>client URLs<TAB>isLearner(true|false)<TAB>id(hex) — from `-w json`.
etcd_members() {
  etcdctl member list -w json 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
for m in d.get("members", []):
    print("\t".join([m.get("name", ""), ",".join(m.get("peerURLs") or []), ",".join(m.get("clientURLs") or []),
                     "true" if m.get("isLearner") else "false", "%x" % int(m.get("ID", 0))]))'
}
# endpoint<TAB>healthy(true|false)
etcd_health() {
  etcdctl endpoint health --cluster -w json 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
for h in d if isinstance(d, list) else []:
    print("%s\t%s" % (h.get("endpoint", ""), "true" if h.get("health") else "false"))'
}
is_voting_member() {  # <address> — present, started (a client URL) and not a learner
  etcd_members | awk -F'\t' -v p="//$1:2380" 'index($2, p) && $3 != "" && $4 == "false" { f = 1 } END { exit !f }'
}
in_ring() { etcd_members | awk -F'\t' -v p="//$1:" 'index($2 "," $3, p) { f = 1 } END { exit !f }'; }

patroni_json() { curl -fsS --max-time 10 http://127.0.0.1:8008/cluster 2>/dev/null; }
patroni_leader_name() {
  patroni_json | python3 -c 'import json,sys
try: d = json.load(sys.stdin)
except Exception: raise SystemExit(0)
for m in d.get("members", []):
    if m.get("role") in ("leader", "standby_leader"):
        print(m.get("name", "")); break' 2>/dev/null || true
}
patroni_member_state() {  # <member> → running|streaming|creating replica|…|""
  patroni_json | MEMBER="$1" python3 -c 'import json,os,sys
try: d = json.load(sys.stdin)
except Exception: raise SystemExit(0)
for m in d.get("members", []):
    if m.get("name") == os.environ["MEMBER"]:
        print(m.get("state", "")); break' 2>/dev/null || true
}
patroni_member_replicating() {  # <member>
  local v
  v="$(patroni_json | MEMBER="$1" python3 -c 'import json,os,sys
try: d = json.load(sys.stdin)
except Exception: raise SystemExit(1)
for m in d.get("members", []):
    if m.get("name") == os.environ["MEMBER"]:
        ok = m.get("role", "") in ("replica", "sync_standby") and m.get("state", "") in ("running", "streaming")
        print("yes" if ok else "no"); raise SystemExit(0)
raise SystemExit(1)' 2>/dev/null)" || return 1
  [ "${v}" = yes ]
}
roster_name_of() { psql_q "select name from cluster_nodes where status = 'active' and address = '$1' limit 1"; }

# ── PG_ALLOW_CIDR: widen and apply to the running Patroni (OkYouIn) ─────────
# The running pg_hba (the file Patroni wrote) has a replication line that admits <address>.
pg_hba_admits() {
  [ "$(psql_q "select count(*) from pg_hba_file_rules where error is null and 'replication' = any(database)
                and address ~ '^[0-9.]+\$' and netmask ~ '^[0-9.]+\$'
                and ('$1'::inet & netmask::inet) = (address::inet & netmask::inet)")" -gt 0 ] 2>/dev/null
}
# <new PG_ALLOW_CIDR> <address that must be admitted>. The image's own renderer writes the config
# from the container's environment with PG_ALLOW_CIDR replaced; Patroni re-reads it on SIGHUP,
# rewrites pg_hba.conf and reloads PostgreSQL — no restart, no failover. The .env carries the same
# value, so the next recreation of okyouin-db renders it from there.
apply_pg_allow_live() {
  local value="$1" address="$2" out
  # First the file okyouin-db reads at every start (HA-16): the value then survives a restart or
  # a reboot of this container, and the render below reads the same value from it.
  ha_pg_allow_file "${HERE}" "${ENV_FILE}" || { APPLY_ERR="${HA_PG_ALLOW_ERR}"; return 1; }
  out="$(docker exec -u postgres -e PG_ALLOW_CIDR="${value}" okyouin-db ha-entrypoint.sh --render /tmp/patroni.yml.wizard 2>&1)" \
    || { APPLY_ERR="the image's renderer refused: $(printf '%s' "${out}" | tail -3 | tr '\n' ' ')"; return 1; }
  docker exec -u postgres okyouin-db mv -f /tmp/patroni.yml.wizard /tmp/patroni.yml >/dev/null 2>&1 \
    || { APPLY_ERR="the rendered config could not replace /tmp/patroni.yml in okyouin-db"; return 1; }
  docker kill -s HUP okyouin-db >/dev/null 2>&1 || { APPLY_ERR="Patroni could not be signalled (docker kill -s HUP okyouin-db)"; return 1; }
  wait_until 30 pg_hba_admits "${address}" || { APPLY_ERR="Patroni reloaded, but the running pg_hba still has no replication line for ${address}"; return 1; }
  return 0
}
# The api publishes the environment it was started with: recreate it so the cluster sees the new
# PG_ALLOW_CIDR (else the cluster:pg_allow_cidr alert fires about this node). Only the api.
refresh_api() {
  info "recreating this node's api so the cluster sees the new PG_ALLOW_CIDR (the console of THIS"
  info "node is away for a few seconds; the database and RADIUS keep running)"
  "${WRAPPER}" up -d --no-deps api >/dev/null 2>&1 || {
    warn "the api could not be recreated — run  ./okyouin up -d --no-deps api  (until then the cluster"
    warn "reports this node's old PG_ALLOW_CIDR and raises cluster:pg_allow_cidr)"; return 0; }
  ok "the api runs with the new value"
}

# ── The cluster's copy of the manifest (etcd) ────────────────────────────────
# ── One topology change at a time, cluster-wide (B-092 HA-17; taranac cluster-wizard.sh) ──
# The update's lock in etcd (cluster-versions.sh), taken for the whole command. Two operators
# adding and removing nodes at once — or a node added in the middle of a rolling update — each
# published the manifest "last writer wins" and changed the ring under the other's checks. A
# command this one runs (the eviction of a --reinstall) inherits it through the environment.
TOPOLOGY_LOCKED=""
topology_lock() {  # <op>
  [ -z "${OKYOUIN_TOPOLOGY_LOCK_HELD:-}" ] || return 0
  [ -f "${LIB}/cluster-versions.sh" ] || return 0
  # shellcheck source=lib/cluster-versions.sh
  . "${LIB}/cluster-versions.sh"
  cv_init "${HERE}" "${ENV_FILE}" db
  if ! cv_topology_lock "$1"; then
    fail "another command is changing this cluster right now: ${CV_LOCK_HOLDER}." \
      "Nothing was changed. Two changes at once would each publish their own picture of the" \
      "cluster, and the ring would change under the other's checks." \
      "Run this again once it has finished (if that command died, the lock frees itself" \
      "within ${CV_LOCK_TTL_S}s):" \
      "  ./okyouin cluster $1 …"
  fi
  [ -z "${CV_TOPOLOGY_NOTE}" ] || warn "${CV_TOPOLOGY_NOTE}"
  TOPOLOGY_LOCKED=1
  export OKYOUIN_TOPOLOGY_LOCK_HELD=1
  trap 'topology_unlock' EXIT
}
# A CA rotation that stopped part way (cluster-versions.sh: cv_rotation_pending; HA-18, taranac
# rotation_guard) — the members may still disagree about the cluster's CA, and the broker hands a
# joining node exactly one of them (config/etcd-ca/ca.*): it could not verify the members on the
# other. So a node is added only once every member is on one CA again. Removals are not held back
# by it: a dead member that a rotation needs out of the way must be removable.
rotation_guard() {  # <op>
  [ -f "${LIB}/cluster-versions.sh" ] || return 0
  if ! type cv_rotation_pending >/dev/null 2>&1; then
    # shellcheck source=lib/cluster-versions.sh
    . "${LIB}/cluster-versions.sh"
    cv_init "${HERE}" "${ENV_FILE}" db
  fi
  local rc=0
  cv_rotation_pending || rc=$?
  [ "${rc}" = 0 ] || return 0   # none, or etcd did not answer (the command's own checks of the ring say so)
  fail "an etcd CA rotation started by ${CV_ROTATION_BY} at ${CV_ROTATION_AT} has not finished." \
    "Until it has, the members may not agree on one CA: a node joined now would be handed" \
    "one of the two and could not verify the members on the other. Nothing was changed." \
    "Finish it first — on a database node (it either completes the rotation or puts every" \
    "member back on the old CA, and says which):" \
    "  ./okyouin cluster rotate-ca" \
    "then run this again:" \
    "  ./okyouin cluster $1 …"
}

# Every member holds the cluster's etcd CA key (config/etcd-ca/ca.key) — that is what lets any of
# them admit a node. A machine that leaves takes its copy along, and only a new CA makes that copy
# worthless (HA-18, taranac ca_key_left_hint).
ca_key_left_hint() {  # <line>… — what the departed machine holds, and when that matters
  [ -s "${CA_DIR}/ca.key" ] || return 0   # a plaintext ring has no CA to replace
  local line; for line in "$@"; do printf '  %s\n' "${line}"; done
  printf '%s\n' "      ./okyouin cluster rotate-ca" ""
}

topology_unlock() {
  [ -n "${TOPOLOGY_LOCKED}" ] || return 0
  TOPOLOGY_LOCKED=""
  cv_lock_release >/dev/null 2>&1 || true
  unset OKYOUIN_TOPOLOGY_LOCK_HELD
}

manifest_fetch() {  # <dest> → 0 got it · 5 none published · 1 cannot ask (why in <dest>.err)
  local out
  if ! out="$(etcdctl get --print-value-only "${MANIFEST_KEY}" 2>"$1.err")"; then return 1; fi
  out="$(printf '%s' "${out}" | tr -d '[:space:]')"
  [ -n "${out}" ] || return "${MANIFEST_ABSENT_RC}"
  printf '%s' "${out}" | base64 -d > "$1" 2>>"$1.err" || { echo "the published copy is not base64" >> "$1.err"; return 1; }
}
manifest_publish() {  # [file] → 0 published
  local f="${1:-${MANIFEST}}"
  etcdctl put "${MANIFEST_KEY}" "$(base64 -w0 < "${f}")" >/dev/null 2>"${f}.publish-err.$$" && { rm -f "${f}.publish-err.$$"; return 0; }
  PUBLISH_ERR="$(cat "${f}.publish-err.$$" 2>/dev/null)"; rm -f "${f}.publish-err.$$"; return 1
}
# A removal edits config/cluster.yml and then publishes it; a refused publication puts the file back
# as it was (taranac manifest_snapshot / _rollback / _commit), so nothing at all has changed.
MANIFEST_SNAPSHOT=""
manifest_snapshot() { MANIFEST_SNAPSHOT="$(mktemp)"; cp -p "${MANIFEST}" "${MANIFEST_SNAPSHOT}"; }
manifest_commit()   { [ -z "${MANIFEST_SNAPSHOT}" ] || rm -f "${MANIFEST_SNAPSHOT}"; MANIFEST_SNAPSHOT=""; }
manifest_rollback() {
  [ -n "${MANIFEST_SNAPSHOT}" ] || return 0
  cat "${MANIFEST_SNAPSHOT}" > "${MANIFEST}"; rm -f "${MANIFEST_SNAPSHOT}"; MANIFEST_SNAPSHOT=""
}
publish_or_stop() {  # <what is about to happen>
  manifest_publish && { manifest_commit; ok "config/cluster.yml published to the cluster (etcd ${MANIFEST_KEY})"; return 0; }
  manifest_rollback
  step_fail "the manifest could not be published to the cluster — ${1} was NOT done" \
    "$(indent_block "${PUBLISH_ERR:-etcd did not answer}")" \
    "Every topology command publishes its change BEFORE it makes it, so the cluster's copy is always" \
    "the newest. Nothing else was changed. Cure: make the local etcd answer, then run the same command again:" \
    "  ./okyouin diagnose --ha"
}
# A cluster built with the low-level tools has no manifest anywhere: build it from what the cluster
# itself states (the roster and the live ring), this node as the one that ran the conversion.
adopt_from_cluster() {
  local tmp cname me maddr cidr n a
  tmp="$(mktemp -d)"
  cname="$(getenv OKYOUIN_CLUSTER_NAME)"; me="$(getenv OKYOUIN_NODE_NAME)"; maddr="$(getenv NODE_ADDRESS)"
  cidr="$(getenv PG_ALLOW_CIDR)"
  local -a copt=(); [ -n "${cidr}" ] && copt=(--pg-allow-cidr "${cidr}")
  python3 "${CM}" init --file "${tmp}/c.yml" --cluster "${cname:-okyouin}" --address "${maddr}" --name "${me}" \
    ${copt[@]+"${copt[@]}"} >/dev/null 2>"${tmp}/err" || { ADOPT_ERR="$(cat "${tmp}/err")"; rm -rf "${tmp}"; return 1; }
  while IFS=$'\t' read -r n a; do
    [ -n "${a}" ] && [ "${a}" != "${maddr}" ] || continue
    python3 "${CM}" add-node --file "${tmp}/c.yml" --address "${a}" --name "${n}" >/dev/null 2>&1
  done < <(psql_q "select name, address from cluster_nodes where status = 'active' and address is not null order by name")
  local name peer addr
  while IFS=$'\t' read -r name peer _ _ _; do
    addr="${peer#*//}"; addr="${addr%%:*}"; addr="${addr%%,*}"
    [ -n "${addr}" ] && [ -n "${name}" ] || continue
    python3 "${CM}" get --file "${tmp}/c.yml" --address "${addr}" >/dev/null 2>&1 && continue
    python3 "${CM}" add-witness --file "${tmp}/c.yml" --address "${addr}" --name "${name}" >/dev/null 2>&1
  done < <(etcd_members)
  python3 "${CM}" validate --file "${tmp}/c.yml" >/dev/null 2>"${tmp}/err" || { ADOPT_ERR="$(cat "${tmp}/err")"; rm -rf "${tmp}"; return 1; }
  mkdir -p "${HERE}/config" && mv -f "${tmp}/c.yml" "${MANIFEST}"; rm -rf "${tmp}"
}
# The cluster's copy wins: a node with no copy, or a different one, takes it whole (its own kept as
# config/cluster.yml.<UTC>.bak); a cluster with no copy gets this node's (or an adopted one).
ensure_manifest() {
  [ -z "${MANIFEST_ENSURED}" ] || return 0
  MANIFEST_ENSURED=1
  local work published rc vout
  work="$(mktemp -d)"; published="${work}/published.yml"
  manifest_fetch "${published}"; rc=$?
  case ${rc} in
    0)
      vout="$(python3 "${CM}" validate --file "${published}" 2>&1)" || { rm -rf "${work}"; step_fail \
        "the manifest the cluster publishes does not parse" "$(indent_block "${vout}")" \
        "Nothing was written here. Fix config/cluster.yml on a node that holds a good copy and publish it:" \
        "  ./okyouin cluster manifest-publish config/cluster.yml"; }
      if [ ! -f "${MANIFEST}" ]; then
        mkdir -p "${HERE}/config"; cp "${published}" "${MANIFEST}"
        ok "config/cluster.yml was missing here — restored from the cluster's published copy"
      elif cmp -s "${MANIFEST}" "${published}"; then
        ok "config/cluster.yml matches the copy the cluster publishes"
      else
        local bak; bak="${MANIFEST}.$(date -u +%Y%m%dT%H%M%SZ).bak"
        cp -p "${MANIFEST}" "${bak}"; cp "${published}" "${MANIFEST}"
        ok "took the cluster's copy of config/cluster.yml (yours is kept as ${bak#"${HERE}"/})"
        info "to make an entry of yours part of it: edit config/cluster.yml, then  ./okyouin cluster manifest-publish"
      fi ;;
    "${MANIFEST_ABSENT_RC}")
      if [ -f "${MANIFEST}" ]; then
        info "the cluster has never published its manifest — publishing this node's copy"
      else
        adopt_from_cluster || { rm -rf "${work}"; step_fail "no manifest anywhere, and none could be built from the cluster" \
          "$(indent_block "${ADOPT_ERR:-}")" "Nothing was changed. Look at  ./okyouin cluster status  and the ring:" \
          "  ./okyouin diagnose --ha"; }
        ok "no node held a manifest (a cluster built with the low-level tools): built config/cluster.yml from the roster and the ring"
      fi
      publish_or_stop "this command" ;;
    *)
      local why; why="$(cat "${published}.err" 2>/dev/null)"; rm -rf "${work}"
      step_fail "the cluster's copy of config/cluster.yml could not be read" "$(indent_block "${why:-etcd did not answer}")" \
        "This command publishes its change BEFORE it makes it, and etcd would refuse that too — nothing was changed." \
        "Cure: make the local etcd answer, then run the same command again:" \
        "  ./okyouin ps" "  ./okyouin diagnose --ha" ;;
  esac
  rm -rf "${work}"
}

# ── Preconditions ────────────────────────────────────────────────────────────
require_bundle() {
  [ -f "${ENV_FILE}" ] || fail "no .env in ${HERE} — 'cluster init', 'add-witness' and 'add-node' run on the SEED:" \
    "the installed node you ran 'cluster init' on, in its bundle directory (.env + config/cluster.yml)." \
    "Nothing was changed. On the witness or a new node you run only the one command the seed prints" \
    "(./witness-join.sh … or ./ha-join.sh …) — do not install a server there for it."
  [ -f "${CM}" ] || fail "cluster-manifest.py is missing from this bundle directory." \
    "Nothing was changed. Unpack this release's bundle over the directory again, then retry."
  [ "$(ha_state "${ENV_FILE}")" != witness ] || fail "this host is the cluster's WITNESS (OKYOUIN_ROLE=witness): it runs etcd only." \
    "The wizard runs on a database node — the one you ran 'cluster init' on."
  need_cmd python3 python3; need_cmd docker docker.io
}
require_seed() {
  [ -s "${CA_DIR}/ca.key" ] || fail "this node holds no etcd CA (config/etcd-ca/ca.key), so it cannot sign a joining machine's certificate." \
    "Nothing was changed. Run this on the node you ran init on (ls config/etcd-ca/ca.key), or — if this IS it" \
    "and init never completed:  ./okyouin cluster init …"
}
require_converted() {
  [ "$(ha_state "${ENV_FILE}")" = ha ] || fail "this node is not converted to HA yet, so there is no cluster to add to." \
    "Nothing was changed. The order is enforced by the mechanism:" \
    "  1) ./okyouin cluster init --address <this host> --witness <w> --node <n>" \
    "  2) ./okyouin cluster add-witness --address <w>" \
    "  3) ./okyouin cluster add-node    --address <n>"
}

# =============================================================================
# init
# =============================================================================
NETWORK_TEXT="Network requirement: PostgreSQL replication (5432) and Patroni's REST API (8008) are not
  encrypted between the nodes (etcd 2379/2380 is TLS). Join them by a private network or a VPN under
  your control, with 2379, 2380, 5432 and 8008 admitted only between the cluster's machines."
cmd_init() {
  local cluster="" address="" name="" witness="" witness_name="" cidr="" cidr_typed="" force="" derived_any="" public_url=""
  local -a extra_nodes=() extra_names=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --cluster)       need_value "$@"; cluster="${2:-}"; shift 2 ;;
      --address)       need_value "$@"; address="${2:-}"; shift 2 ;;
      --name)          need_value "$@"; name="${2:-}"; shift 2 ;;
      --witness)       need_value "$@"; split_addr_name "${2:-}" --witness; witness="${SPEC_ADDR}"; witness_name="${SPEC_NAME}"; shift 2 ;;
      --node)          need_value "$@"; split_addr_name "${2:-}" --node; extra_nodes+=("${SPEC_ADDR}"); extra_names+=("${SPEC_NAME}"); shift 2 ;;
      --pg-allow-cidr) need_value "$@"; cidr="${2:-}"; shift 2 ;;
      # No longer options (owner decision 2026-11-27): accepted from an older command, ignored.
      --public-url)    need_value "$@"; ignored_option "--public-url" "this node's address is its system.base_url — change it later with  ./okyouin cluster public-url --node <n> --url <u>"; shift 2 ;;
      --public-url=*)  ignored_option "--public-url" "this node's address is its system.base_url — change it later with  ./okyouin cluster public-url --node <n> --url <u>"; shift ;;
      --confirm)       need_value "$@"; old_confirm "${2:-}"; shift 2 ;;
      --force)         force=1; shift ;;
      --yes|-y)        ASSUME_YES=1; shift ;;
      -h|--help)       usage; exit 0 ;;
      *) usage_fail "unknown option '$1' for 'cluster init'." "Run  ./okyouin cluster --help  for the supported options." ;;
    esac
  done
  require_bundle
  steps 7

  # ── 1 ──
  step "checking that this node can become the seed of a new cluster"
  local state; state="$(ha_state "${ENV_FILE}")"
  [ "${state}" != ha ] || step_fail "this node is already an HA node (OKYOUIN_HA=1 in .env)" \
    "init turns a STANDALONE server into the seed, once; on a cluster it would restart the stack." \
    "Nothing was changed. Look at it and grow it:" "  ./okyouin cluster status" "  ./okyouin cluster add-node --address <addr>"
  docker volume inspect okyouin_pg_data >/dev/null 2>&1 || step_fail "the database volume 'okyouin_pg_data' does not exist on this host" \
    "init converts an INSTALLED standalone server — Patroni adopts its data in place." \
    "Nothing was changed. Install and start it first:  ./okyouin install"
  # A leftover etcd volume on a STANDALONE node is a ring it used to belong to: a new ring on it
  # inherits members that do not exist and never reaches quorum. Never touched once the convert
  # has begun (state converting: that volume may hold THIS cluster's ring with the witness in it).
  if [ "${state}" = standalone ] && docker volume inspect okyouin_etcd_data >/dev/null 2>&1; then
    warn "this node still holds etcd state from a previous cluster (volume okyouin_etcd_data)"
    info "a new ring built on it would inherit that cluster's members and never reach quorum;"
    info "it holds Raft membership only — no application data"
    confirm "Remove the previous etcd state and start a clean ring?" || step_fail "the previous etcd state was left in place" \
      "init cannot build a healthy ring on it. Nothing was changed. Run the same command with --yes: it removes it."
    docker rm -f okyouin-etcd >/dev/null 2>&1 || true
    docker volume rm okyouin_etcd_data >/dev/null 2>&1 || step_fail "okyouin_etcd_data could not be removed" \
      "A container still uses it: $(docker ps -a --filter volume=okyouin_etcd_data --format '{{.Names}}' 2>/dev/null | paste -sd' ' -). Stop it, then run the same command again."
    ok "previous etcd state removed"
  fi
  ok "a standalone server with its data (${state}) — it can seed a cluster"

  # ── 2 ──
  step "collecting the cluster's declared topology"
  local _n
  [ -z "${witness_name}" ] || valid_name "${witness_name}" || step_fail "the witness name $(shown "${witness_name}") given by --witness is not usable" \
    "It becomes the etcd member name: ${NAME_RULE}" \
    "Nothing was changed. The form is  --witness <address>=<name>."
  for _n in ${extra_names[@]+"${extra_names[@]}"}; do
    [ -z "${_n}" ] || valid_name "${_n}" || step_fail "the node name $(shown "${_n}") given by --node is not usable" \
      "It becomes ETCD_NAME and the Patroni member name: ${NAME_RULE}" "Nothing was changed. The form is  --node <address>=<name>."
  done
  local manifest_exists=""
  local -a node_names=() node_addrs=() node_roles=()
  if [ -f "${MANIFEST}" ] && [ -z "${force}" ]; then
    manifest_exists=1
    info "config/cluster.yml exists — reading the topology from it (this makes init retryable; --force starts over)"
    # …but what was TYPED on this command line is merged in, never silently dropped.
    local _added=0 _i
    if [ -n "${witness}" ] && ! cm get --address "${witness}" >/dev/null 2>&1; then
      cm add-witness --address "${witness}" ${witness_name:+--name "${witness_name}"} >/dev/null 2>&1 && _added=$((_added + 1))
    fi
    for (( _i = 0; _i < ${#extra_nodes[@]}; _i++ )); do
      cm get --address "${extra_nodes[$_i]}" >/dev/null 2>&1 && continue
      cm add-node --address "${extra_nodes[$_i]}" ${extra_names[$_i]:+--name "${extra_names[$_i]}"} >/dev/null 2>&1 && _added=$((_added + 1))
    done
    [ "${_added}" -eq 0 ] || info "…and merged the ${_added} address(es) given on THIS command line into it"
    local mout; mout="$(cm show 2>/dev/null)" || step_fail "config/cluster.yml exists but cannot be read" "$(cm validate 2>&1)"
    local CM_CLUSTER="" CM_PG_ALLOW_CIDR=""
    eval "${mout}"
    cluster="${CM_CLUSTER}"
    # A value typed on THIS command line beats the file's; the file's beats a derived one.
    [ -n "${cidr}" ] && cidr_typed=1
    cidr="${cidr:-${CM_PG_ALLOW_CIDR}}"
    local n a r
    while IFS=$'\t' read -r n a r; do
      [ -n "${n}" ] || continue
      node_names+=("${n}"); node_addrs+=("${a}"); node_roles+=("${r}")
      [ "${r}" = primary ] && { name="${n}"; address="${a}"; }
      [ "${r}" = witness ] && { witness="${a}"; witness_name="${n}"; }
    done < <(cm list)
    [ -n "${address}" ] || step_fail "config/cluster.yml declares no node with role 'primary'" \
      "Cure: record this node, then run init again:" "  ./lib/cluster-manifest.py add-node --address <this host's address> --role primary"
  else
    [ -z "${force}" ] || [ ! -f "${MANIFEST}" ] || warn "--force: config/cluster.yml is recreated, DISCARDING any 'skip:' entries you wrote"
    printf '%s\n' "     Answer for the WHOLE cluster now: the etcd ring must be declared complete before the" \
      "     conversion, and every node then carries the same node list from day one."
    # What was typed on the command line is checked first, before any question: a refusal
    # costs nothing then. Each prompt checks its own answer and asks again (ask_valid).
    local _x _e _cdef name_src=""
    [ -z "${cluster}" ] || valid_name "${cluster}" || step_fail "the cluster name $(shown "${cluster}") given by --cluster is not usable" \
      "It becomes the cluster's Patroni scope, the same on every node: ${NAME_RULE}" \
      "Nothing was changed. Run the same command with another name:  ./okyouin cluster init --cluster <name> …"
    [ -z "${address}" ] || valid_address "${address}" || step_fail "this node's address $(shown "${address}") given by --address is not usable" \
      "It must be ${ADDRESS_RULE} (the tooling appends 5432, 2379 and 2380)." \
      "Nothing was changed. Run the same command with:  --address <this host's IP>"
    [ -z "${name}" ] || valid_name "${name}" || step_fail "this node's name $(shown "${name}") given by --name is not usable" \
      "It becomes ETCD_NAME and the Patroni member name: ${NAME_RULE}" \
      "Nothing was changed. Run the same command with another one:  --name <name>"
    [ -z "${witness}" ] || valid_address "${witness}" || step_fail "the witness address $(shown "${witness}") given by --witness is not usable" \
      "It must be ${ADDRESS_RULE}" "Nothing was changed. Run the same command with:  --witness <address>[=<name>]"
    for _x in ${extra_nodes[@]+"${extra_nodes[@]}"}; do
      valid_address "${_x}" || step_fail "the node address $(shown "${_x}") given by --node is not usable" \
        "It must be ${ADDRESS_RULE}" "Nothing was changed. Run the same command with:  --node <address>[=<name>]"
    done

    if [ -z "${cluster}" ]; then
      _cdef="$(getenv OKYOUIN_CLUSTER_NAME)"
      ask_valid cluster "Cluster name (identical on every node)" "${_cdef:-okyouin}" valid_name "${NAME_RULE}" \
        || step_fail "the cluster name $(shown "${cluster}") from OKYOUIN_CLUSTER_NAME in .env is not usable" \
             "It becomes the Patroni scope: ${NAME_RULE}" \
             "Nothing was changed. Run the same command with a usable one:  ./okyouin cluster init --cluster <name> …"
    fi
    cluster="${cluster:-okyouin}"
    if [ -z "${address}" ]; then
      _e="$(getenv NODE_ADDRESS)"
      ask_valid address "This node's address, as the OTHER nodes route to it" "${_e}" valid_address "It must be ${ADDRESS_RULE}" \
        || step_fail "this node's address $(shown "${address}") from NODE_ADDRESS in .env is not usable" \
             "It must be ${ADDRESS_RULE}" "Nothing was changed. Run the same command with:  --address <this host's IP>"
    fi
    [ -n "${address}" ] || step_fail "no address was given for this node" \
      "The other nodes and the witness reach this one by it (DB_HOSTS, the etcd member URL, its certificate)." \
      "Nothing was changed. Cure:  ./okyouin cluster init --address <this host's IP> …"
    if [ -z "${witness}" ]; then
      ask_valid witness "Witness address (the 3rd etcd voter, a SEPARATE host)" "" valid_address "It must be ${ADDRESS_RULE}" || true
    fi
    [ -n "${witness}" ] || step_fail "no witness address was given" \
      "HA needs three etcd voters: the database nodes plus an arbiter in a separate failure domain; with two," \
      "a partition has no majority. Nothing was changed. Cure:  ./okyouin cluster init --witness <its address> …"
    if [ ${#extra_nodes[@]} -eq 0 ] && [ -z "${ASSUME_YES}" ] && [ -t 0 ]; then
      local more=""
      while :; do
        ask_valid more "Another database node — <address>, or <address>=<name> (blank when done)" "" valid_node_spec \
          "the address must be ${ADDRESS_RULE} A name after '=': ${NAME_RULE}" || break
        [ -n "${more}" ] || break
        split_addr_name "${more}" --node
        extra_nodes+=("${SPEC_ADDR}"); extra_names+=("${SPEC_NAME}"); more=""
      done
    fi
    [ ${#extra_nodes[@]} -ge 1 ] || step_fail "no other database node was declared (--node)" \
      "A cluster is at least two database nodes and a witness: etcd needs >= 3 declared members to keep a majority" \
      "through the loss of one. Nothing was changed. More nodes can be added later (add-node). Cure:" \
      "  ./okyouin cluster init --cluster ${cluster} --address ${address} --witness ${witness} --node <address>[=<name>] …"
    # Without --name this node is <cluster>-node-1, under the same scheme as the nodes derived
    # below (taranac). OKYOUIN_NODE_NAME of .env counts only on a node already prepared for a
    # cluster (OKYOUIN_CLUSTER_ID set, an init --force over it): a fresh install's .env holds
    # the installer's default, which would name the seed apart from its cluster (S8-03).
    if [ -z "${name}" ] && [ -n "$(getenv OKYOUIN_CLUSTER_ID)" ]; then
      name="$(getenv OKYOUIN_NODE_NAME)"; [ -z "${name}" ] || name_src="env"
    fi
    [ -n "${name}" ] || { name="${cluster}-node-1"; name_src=derived; }
    case "${name_src}" in
      env) valid_name "${name}" || step_fail "this node's name $(shown "${name}") from OKYOUIN_NODE_NAME in .env is not usable" \
             "It becomes ETCD_NAME and the Patroni member name: ${NAME_RULE}" \
             "Nothing was changed. Run the same command with this node's own name:  --name <name>" ;;
      derived) valid_name "${name}" || step_fail "this node's name would be ${cluster}-node-1, longer than 63 characters" \
             "Without --name a node is named after the cluster: <cluster>-node-<N>. The cluster name itself is fine." \
             "Nothing was changed. Run the same command with a shorter --cluster, or name this node:  --name <name>" ;;
    esac
    node_names+=("${name}"); node_addrs+=("${address}"); node_roles+=(primary)
    node_names+=("${witness_name:-witness}"); node_addrs+=("${witness}"); node_roles+=(witness)
    # Derived names: the first FREE <cluster>-node-N, never the position (an explicit name may hold it).
    local extra _i _cand _taken _x _k
    for (( _i = 0; _i < ${#extra_nodes[@]}; _i++ )); do
      extra="${extra_nodes[$_i]}"
      valid_address "${extra}" || step_fail "'${extra}' is not a usable node address" "A bare IP or DNS name; add =<name> to choose its name."
      if [ -n "${extra_names[$_i]}" ]; then
        node_names+=("${extra_names[$_i]}")
      else
        _k=2
        while :; do
          _cand="${cluster}-node-${_k}"; _taken=""
          for _x in ${node_names[@]+"${node_names[@]}"} ${extra_names[@]+"${extra_names[@]}"}; do
            [ "${_x}" = "${_cand}" ] && { _taken=1; break; }
          done
          [ -z "${_taken}" ] && break
          _k=$((_k + 1))
        done
        valid_name "${_cand}" || step_fail "the node at ${extra} would be named ${_cand}, longer than 63 characters" \
          "Without =<name> a node is named after the cluster: <cluster>-node-<N>. The cluster name itself is fine." \
          "Nothing was changed. Run the same command with a shorter --cluster, or name it:  --node ${extra}=<name>"
        node_names+=("${_cand}"); derived_any=1
      fi
      node_addrs+=("${extra}"); node_roles+=(replica)
    done
    local _a _b
    for _a in "${!node_names[@]}"; do
      for _b in "${!node_names[@]}"; do
        [ "${_a}" -lt "${_b}" ] || continue
        [ "${node_names[$_a]}" != "${node_names[$_b]}" ] || step_fail "two nodes are given the same name '${node_names[$_a]}'" \
          "${node_addrs[$_a]} and ${node_addrs[$_b]} would both answer to it; etcd refuses a duplicate and the ring never forms." \
          "Cure: give each machine its own name:  --node ${node_addrs[$_b]}=<name>"
        [ "${node_addrs[$_a]}" != "${node_addrs[$_b]}" ] || step_fail "the address ${node_addrs[$_a]} is given twice" \
          "Every node and the witness are separate machines (the witness: a separate failure domain)."
      done
    done
    [ -z "${cidr}" ] || cidr_typed=1
    if [ -z "${cidr}" ]; then
      # OkYouIn (HA-06): every database node's own /32, never a subnet by default.
      local _j
      for _j in "${!node_addrs[@]}"; do
        [ "${node_roles[$_j]}" = witness ] && continue
        is_ipv4 "${node_addrs[$_j]}" || step_fail "PG_ALLOW_CIDR cannot be derived from the host name '${node_addrs[$_j]}'" \
          "Name the database nodes' networks yourself:  --pg-allow-cidr 192.0.2.0/24"
        cidr="${cidr:+${cidr},}${node_addrs[$_j]}/32"
      done
      info "PG_ALLOW_CIDR derived from the declared database nodes: ${cidr}"
    fi
  fi
  ok "${#node_names[@]} member(s) declared for cluster '${cluster}'"
  local i
  for i in "${!node_addrs[@]}"; do
    [ "${node_roles[$i]}" = witness ] && continue
    cidr_covers "${node_addrs[$i]}" "${cidr}" && [ -n "${cidr}" ] && continue
    # Not typed: the default (each database node's /32) grows with a node merged in on this run.
    if [ -z "${cidr_typed}" ] && is_ipv4 "${node_addrs[$i]}"; then
      cidr="${cidr:+${cidr},}${node_addrs[$i]}/32"
      info "PG_ALLOW_CIDR extended by ${node_names[$i]}'s address: ${cidr}"
      continue
    fi
    step_fail "PG_ALLOW_CIDR (${cidr:-unset}) does not cover ${node_names[$i]} (${node_addrs[$i]})" \
      "It becomes the cluster's pg_hba scope: a node outside it is refused at authentication, which looks" \
      "fine until the failover that needs it. Nothing was changed. Cure:" \
      "  ./okyouin cluster init … --pg-allow-cidr ${cidr},${node_addrs[$i]}/32"
  done
  # This node's own address in the cluster: what ha-convert.sh --prepare will record (the same rule).
  local https_port; https_port="$(ha_env_value "${ENV_FILE}" OKYOUIN_HTTPS_PORT)"
  ha_own_public_url "$(ha_db_base_url)" "${https_port:-443}"
  public_url="${OWN_URL:-not known yet (system.base_url applies)}"

  # ── 3 ──
  step "showing the plan before anything is written"
  local etcd_initial=""
  for i in "${!node_names[@]}"; do etcd_initial="${etcd_initial:+${etcd_initial},}${node_names[$i]}=https://${node_addrs[$i]}:2380"; done
  printf '\n  cluster:        %s\n  this node:      %s (%s) — becomes the primary, answers under %s\n' "${cluster}" "${name}" "${address}" "${public_url}"
  for i in "${!node_names[@]}"; do
    [ "${node_roles[$i]}" = primary ] || printf '  declared:       %s (%s) — %s\n' "${node_names[$i]}" "${node_addrs[$i]}" "${node_roles[$i]}"
  done
  printf '  pg_allow_cidr:  %s\n  etcd ring:      %s\n\n' "${cidr}" "${etcd_initial}"
  printf '%s\n' "  This writes config/cluster.yml and runs ha-convert.sh --prepare (the etcd CA, every member's" \
    "  leaf, the cluster block of .env). It does NOT convert the database — add-witness does, once the" \
    "  witness is a live etcd member. The stack keeps running standalone until then."
  if [ -n "${derived_any}" ]; then
    printf '%s\n' "  A node cannot be renamed afterwards (the name is in the ring, the certificates and every .env)." \
      "  Names above you did not choose were derived; to choose them:  --node <address>=<name>"
  fi
  printf '\n  %s\n\n' "${NETWORK_TEXT}"
  confirm "Proceed?" || step_fail "not confirmed — nothing was changed" "Run the same command again (with --yes off a terminal)."
  ok "confirmed"

  # ── 4 ──
  step "writing the manifest config/cluster.yml"
  if [ -n "${manifest_exists}" ]; then
    ok "already written by an earlier run — kept (your skip: entries included)"
  else
    local tmp out rc verb
    tmp="$(mktemp -d)"
    local -a cidr_opt=(); [ -n "${cidr}" ] && cidr_opt=(--pg-allow-cidr "${cidr}")
    out="$(python3 "${CM}" init --file "${tmp}/cluster.yml" --cluster "${cluster}" --address "${address}" --name "${name}" \
           ${cidr_opt[@]+"${cidr_opt[@]}"} 2>&1)"; rc=$?
    [ ${rc} -eq 0 ] || { rm -rf "${tmp}"; step_fail "the manifest could not be created" "$(indent_block "${out}")"; }
    for i in "${!node_names[@]}"; do
      [ "${node_roles[$i]}" = primary ] && continue
      verb=add-node; [ "${node_roles[$i]}" = witness ] && verb=add-witness
      out="$(python3 "${CM}" "${verb}" --file "${tmp}/cluster.yml" --address "${node_addrs[$i]}" --name "${node_names[$i]}" 2>&1)" \
        || { rm -rf "${tmp}"; step_fail "the manifest refused ${node_names[$i]} (${node_addrs[$i]})" "$(indent_block "${out}")"; }
    done
    out="$(python3 "${CM}" validate --file "${tmp}/cluster.yml" 2>&1)" || { rm -rf "${tmp}"; step_fail "the generated manifest does not validate" "$(indent_block "${out}")"; }
    mkdir -p "${HERE}/config"
    mv -f "${tmp}/cluster.yml" "${MANIFEST}" 2>/dev/null \
      || { ha_reclaim_config "${HERE}" "${ENV_FILE}" && mv -f "${tmp}/cluster.yml" "${MANIFEST}"; } \
      || { rm -rf "${tmp}"; step_fail "config/cluster.yml could not be written" \
      "config/ is not writable by $(id -un) and no release image on this host could give it back. Run the same command again once the images are loaded."; }
    rm -rf "${tmp}"
    ok "$(cm validate 2>&1)"
  fi
  info "the cluster's copy is published by add-witness (it lives in etcd, which runs from the conversion on)"

  # ── 5 ──
  step "running ha-convert.sh --prepare (etcd CA, a leaf for every member, the cluster block of .env)"
  [ -f "${CONVERT}" ] || step_fail "ha-convert.sh is missing from this bundle directory" "Unpack this release's bundle over it again, then retry."
  local -a pargs=(--prepare --node-name "${name}" --node-address "${address}" --cluster-name "${cluster}")
  [ -n "${cidr}" ] && pargs+=(--pg-allow-cidr "${cidr}")
  for i in "${!node_names[@]}"; do
    case "${node_roles[$i]}" in
      witness) pargs+=(--witness "${node_names[$i]}=${node_addrs[$i]}") ;;
      replica) pargs+=(--peer "${node_names[$i]}=${node_addrs[$i]}") ;;
    esac
  done
  OKYOUIN_WIZARD=1 bash "${CONVERT}" "${pargs[@]}" || step_fail "ha-convert.sh --prepare did not complete (its words above)" \
    "Nothing was converted — the stack is still standalone and this is retryable. Fix what it names, then run" \
    "the same init command again (config/cluster.yml is kept; the node list is read from it)."

  # ── 6 ──
  step "verifying what --prepare was supposed to produce"
  [ -s "${CA_DIR}/ca.crt" ] || step_fail "no etcd CA at config/etcd-ca/ca.crt" "Run the same init command again and read ha-convert's output."
  [ -s "${TLS_DIR}/etcd-server.crt" ] || step_fail "this node got no etcd leaf (config/etcd-tls/etcd-server.crt)" "Run the same init command again."
  [ "$(getenv ETCD_CLIENT_SCHEME)" = https ] || step_fail "ETCD_CLIENT_SCHEME is not https in .env" "--prepare sets it. Run the same init command again."
  local k
  for k in OKYOUIN_CLUSTER_NAME DB_HOSTS ETCD_HOSTS ETCD_INITIAL_CLUSTER PG_ALLOW_CIDR POSTGRES_REPLICATION_PASSWORD; do
    [ -n "$(getenv "${k}")" ] || step_fail "${k} is not in .env after --prepare" "The conversion refuses without it. Check:  grep -n '^${k}=' .env"
  done
  [ "$(getenv OKYOUIN_CLUSTER_NAME)" = "${cluster}" ] || step_fail "OKYOUIN_CLUSTER_NAME in .env ($(getenv OKYOUIN_CLUSTER_NAME)) is not the manifest's '${cluster}'" \
    "--prepare keeps a cluster's name once chosen. Make them agree: re-run init with --cluster $(getenv OKYOUIN_CLUSTER_NAME) --force"
  local mcount; mcount="$(getenv ETCD_INITIAL_CLUSTER | tr ',' '\n' | grep -c '=')"
  [ "${mcount}" -ge 3 ] || step_fail "the declared etcd ring has ${mcount} member(s); HA requires at least 3" \
    "Cure: name the missing members (merged into the manifest, your skip: entries survive):" "  ./okyouin cluster init --witness <addr> --node <addr>"
  [ -s "${SECRETS_DIR}/etcd/${witness_name:-witness}/etcd-server.crt" ] || step_fail \
    "no pre-issued etcd leaf for the witness '${witness_name:-witness}' (config/cluster-secrets/etcd/${witness_name:-witness}/)" \
    "--prepare issues one per member of ETCD_INITIAL_CLUSTER. Check the witness is in it:  grep '^ETCD_INITIAL_CLUSTER=' .env"
  ok "CA, this node's leaf and a leaf for every declared member; the ring declares ${mcount} members"

  # ── 7 ──
  step "saying what comes next"
  ok "init is complete — and the conversion is deliberately NOT"
  printf '%s\n' "" \
    "  The database is still standalone and serving. The witness must be a LIVE etcd member before the" \
    "  conversion can prune the ring, and it needs a certificate from the CA made a moment ago. The next" \
    "  command carries the witness its identity, brings it up, and only then converts this node." "" \
    "  Run it HERE, on this node (${name:-$(getenv OKYOUIN_NODE_NAME)}, ${address:-$(getenv NODE_ADDRESS)}), in this bundle directory —" \
    "  not on the witness. It prints the one command to run on the witness (${witness}):" "" \
    "      ./okyouin cluster add-witness --address ${witness}" \
    "      (on hosts without registry access add  --images <the release's image archive>)" "" \
    "  Until then, do not edit the cluster keys in .env by hand (re-run init to change them)." ""
}

# =============================================================================
# add-witness
# =============================================================================
# The witness in THIS node's declared ring (.env), from the manifest's name for it: a removal pruned
# it there, or a cluster that runs takes a (replacement) witness (taranac add_witness step 2).
witness_ring_lines() {  # <name> <address>
  local ring ehosts
  ring="$(getenv ETCD_INITIAL_CLUSTER)"
  case ",${ring}," in *"=https://$2:2380,"*) ;; *) setenv ETCD_INITIAL_CLUSTER "${ring:+${ring},}$1=https://$2:2380" ;; esac
  ehosts="$(getenv ETCD_HOSTS)"
  case ",${ehosts}," in *",$2:2379,"*) ;; *) setenv ETCD_HOSTS "${ehosts:+${ehosts},}$2:2379" ;; esac
}
# The image archive this node's conversion loads (add-witness --images), before anything happens:
# a readable archive (checksum when SHA256SUMS is beside it) that holds the HA database image — the
# witness archive (etcd only) is the other machine's (S8b-03).
check_convert_images() {  # <path as given>
  local f="$1" ver refs
  case "${f}" in /*) ;; *) f="${OKYOUIN_CALLER_PWD:-${PWD}}/${f}" ;; esac
  # shellcheck source=lib/images.sh
  . "${LIB}/images.sh"
  ver="$(tr -d '[:space:]' < "${HERE}/VERSION" 2>/dev/null)"
  IMG_ARCHIVE_NAME_HINT="okyouin-images-${ver:-<version>}.tar.zst"
  img_check_archive "${f}" || fail "--images: the archive for this node's conversion was refused (above)." \
    "Nothing was changed, and no channel was opened for the witness. Give this host's path of the release's" \
    "full archive (${IMG_ARCHIVE_NAME_HINT}), then run the same command again."
  refs="$(img_archive_refs "${f}")"
  if [ -n "${refs}" ] && ! printf '%s\n' "${refs}" | grep -q 'postgres-ha'; then
    fail "--images ${f##*/} holds no HA database image (it holds: $(printf '%s' "${refs}" | paste -sd' ' -))." \
      "That is the witness's archive (etcd and its agent only); THIS node converts with the release's full" \
      "archive, ${IMG_ARCHIVE_NAME_HINT}. Nothing was changed, and no channel was opened for the witness." \
      "  ./okyouin cluster add-witness --address <witness> --images <path of ${IMG_ARCHIVE_NAME_HINT} on this host>"
  fi
}

cmd_add_witness() {
  local address="" name="" port=9443 timeout=1800 images="" reinstall=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --reinstall)    reinstall=1; shift ;;
      --address)      need_value "$@"; address="${2:-}"; shift 2 ;;
      --name)         need_value "$@"; name="${2:-}"; shift 2 ;;
      --port)         need_value "$@"; port="${2:-}"; shift 2 ;;
      --timeout)      need_value "$@"; timeout="${2:-}"; shift 2 ;;
      --images)       need_value "$@"; images="${2:-}"; shift 2 ;;
      --wait-seconds) need_value "$@"; WAIT_SECONDS="${2:-}"; shift 2 ;;
      --yes|-y)       ASSUME_YES=1; shift ;;
      -h|--help)      usage; exit 0 ;;
      *) usage_fail "unknown option '$1' for 'cluster add-witness'." "Run  ./okyouin cluster --help." ;;
    esac
  done
  [ -n "${address}" ] || usage_fail "missing --address for 'cluster add-witness'." \
    "The witness host's address — a SEPARATE failure domain:  ./okyouin cluster add-witness --address 192.0.2.41"
  require_bundle
  require_seed
  local converted=""; [ "$(ha_state "${ENV_FILE}")" = ha ] && converted=1
  # --images is for THIS node's conversion (step 5); checked now, before the witness joins (S8b-03):
  # a wrong path found at step 5 left a witness joined and a re-run that needed it to join again.
  [ -z "${images}" ] || [ -n "${converted}" ] || check_convert_images "${images}"
  [ -z "${images}" ] || case "${images}" in /*) ;; *) images="${OKYOUIN_CALLER_PWD:-${PWD}}/${images}" ;; esac
  steps 8
  # Only on a cluster that exists: before the conversion there is no ring to hold it.
  [ -z "${converted}" ] || { topology_lock add-witness; rotation_guard add-witness; }

  # ── 1 ──
  step "recording the witness in config/cluster.yml"
  [ -f "${MANIFEST}" ] || { [ -n "${converted}" ] && ensure_manifest; }
  [ -f "${MANIFEST}" ] || step_fail "there is no config/cluster.yml on this node" \
    "init writes it. Nothing was changed. Run init first:  ./okyouin cluster init …"
  local out rc CM_NAME=""
  out="$(cm add-witness --address "${address}" ${name:+--name "${name}"} 2>&1)"; rc=$?
  case ${rc} in
    0|3) eval "$(printf '%s\n' "${out}" | grep -E '^CM_NAME=')" ;;
    *) step_fail "the manifest refused the witness ${address}" "$(indent_block "${out}")" ;;
  esac
  local witness_name="${CM_NAME:-${name:-witness}}"
  ok "${witness_name} (${address}) is the cluster's witness in the manifest"

  # ── 2 ──
  step "checking that init produced everything the witness needs"
  case ",$(getenv ETCD_INITIAL_CLUSTER)," in
    *"=https://${address}:2380,"*) ok "the witness is named in the declared etcd ring" ;;
    *)
      if [ -n "${converted}" ]; then
        # The manifest declares it (step 1); this node's .env does not — an eviction pruned it, or this
        # is a replacement witness. Restoring the line, not re-declaring the cluster (taranac).
        witness_ring_lines "${witness_name}" "${address}"
        ok "the manifest declares ${address}; this node's .env names it again (ETCD_INITIAL_CLUSTER, ETCD_HOSTS)"
      else
      step_fail "${address} is in the manifest but not in the ring --prepare declared" \
        "The witness needs a leaf from --prepare, which issues one per declared member. Nothing was converted." \
        "Cure — declare it, then run this again:" "  ./okyouin cluster init --witness ${address}=${witness_name}" \
        "  ./okyouin cluster add-witness --address ${address}"
      fi ;;
  esac
  if [ -z "${converted}" ]; then
    if ! db_running; then
      info "starting this node's stack as it was — the conversion has not happened"
      "${WRAPPER}" up -d >/dev/null 2>&1 || step_fail "this node's standalone stack did not start" \
        "Nothing was converted and no other machine was contacted. Read  ./okyouin logs --tail 80  then run the same command again." \
        "Or give up on the cluster and run this node standalone again:  ./ha-deconvert.sh --abandon"
    fi
    wait_until "${WAIT_SECONDS}" is_local_primary || step_fail "this node's standalone database does not accept writes" \
      "Nothing was converted. Find out why, then run the same command again:" "  docker logs --tail 80 okyouin-db"
    ok "the standalone database runs and accepts writes"
  fi

  # ── 3 ──
  step "checking whether ${witness_name} is already a live etcd member"
  local voting=""
  if [ -n "${converted}" ] && [ -n "${reinstall}" ] && etcd_running && in_ring "${address}"; then
    # --reinstall: out of the ring first (remove-witness --for-reinstall: the voters left must keep a
    # majority; no departure is recorded), then re-recorded WITH its role — never as a replica (taranac).
    info "--reinstall: taking ${witness_name} out of the ring so it can be added again"
    local wout wrc=0
    wout="$(bash "${LIB}/cluster-wizard.sh" remove-witness --address "${address}" --yes --for-reinstall 2>&1)" || wrc=$?
    if [ "${wrc}" -ne 0 ]; then
      local -a wwhy=()
      mapfile -t wwhy < <(printf '%s\n' "${wout}" | sed '/^[[:space:]]*$/d' | tail -n 12 | sed 's/^/    /')
      step_fail "could not take ${witness_name} out of the ring" "The cluster was left as it was; nothing has been added. It said:" \
        "${wwhy[@]}" "Cure: fix what it names, then retry the add."
    fi
    EVICTED_NAME="${witness_name}"; EVICTED_ADDR="${address}"; EVICTED_VERB=add-witness
    cm add-witness --address "${address}" --name "${witness_name}" >/dev/null 2>&1 || true
    witness_ring_lines "${witness_name}" "${address}"
    ok "${witness_name} is out of the ring and declared again — continuing as a fresh add"
    info "on ${address}, run the printed command as on the first join: its leftover etcd state is replaced there"
  elif etcd_running && in_ring "${address}"; then
    if is_voting_member "${address}"; then voting=1; ok "${witness_name} already VOTES in the ring — its side of the join is done"
    else ok "${witness_name} is in the ring but not started — the broker serves what it asks for"; fi
    [ -n "${reinstall}" ] || [ -z "${voting}" ] || info "to rebuild it from scratch:  ./okyouin cluster add-witness --address ${address} --reinstall"
  else
    ok "not a member yet (expected: before the conversion this node's etcd does not even run)"
  fi
  # etcd elects with a majority of the DECLARED members, and only two machines exist yet: start the
  # ring at three (this node, the witness, one more); the rest join the live ring as they are added.
  if [ -z "${converted}" ]; then
    local full keep rest trimmed seed_addr
    full="$(getenv ETCD_INITIAL_CLUSTER)"; seed_addr="$(getenv NODE_ADDRESS)"
    keep="$(printf '%s' "${full}" | tr ',' '\n' | grep -E "=https?://(${seed_addr//./\\.}|${address//./\\.}):2380$" | paste -sd, -)"
    rest="$(printf '%s' "${full}" | tr ',' '\n' | grep -vE "=https?://(${seed_addr//./\\.}|${address//./\\.}):2380$" | head -1)"
    trimmed="${keep}${rest:+,${rest}}"
    if [ -n "${keep}" ] && [ -n "${rest}" ] && [ "${trimmed}" != "${full}" ]; then
      setenv ETCD_INITIAL_CLUSTER "${trimmed}"
      info "the ring is bootstrapped at three declared members (${trimmed}); every other declared node joins the live ring with add-node"
    fi
  fi

  # ── 4 ──
  if [ -n "${voting}" ]; then
    step "skipping the join channel — ${witness_name} already votes"
    ok "nothing to run on ${address}"
  else
    step "opening the one-shot join channel for ${witness_name} (${address})"
    [ -f "${BROKER}" ] || step_fail "cluster-broker.py is missing from this bundle directory" "Unpack this release's bundle over it again, then retry."
    need_cmd openssl openssl
    info "the broker prints the exact command for the witness host (in its bundle directory), with its"
    info "certificate pin — compare it there before pasting. Add  --images okyouin-witness-images-$(tr -d '[:space:]' < "${HERE}/VERSION" 2>/dev/null).tar.zst"
    info "there when that host has no registry access (the witness archive: etcd and its agent only)."
    if ! OKYOUIN_WIZARD=1 python3 "${BROKER}" --role witness --node-name "${witness_name}" --node-address "${address}" \
      --port "${port}" --timeout "${timeout}" --env-file "${ENV_FILE}"; then
      # With --reinstall this run took the witness out of the ring at step 3 — that is not
      # "nothing changed", and evicted_state (appended by step_fail) says what is.
      [ -z "${EVICTED_ADDR}" ] || step_fail "${witness_name} did not complete its side of the join" \
        "The witness host's console names the step it stopped at and why. The channel is closed."
      step_fail "${witness_name} did not complete its side of the join" \
        "Nothing was converted on this node, and the channel is closed. A fresh secret is issued every time:" \
        "  ./okyouin cluster add-witness --address ${address}"
    fi
    EVICTED_ADDR=""   # back in the ring
    ok "${witness_name} reported a completed join"
  fi

  # ── 5 ──
  if [ -n "${converted}" ]; then
    step "skipping the conversion — this node is already an HA node"
    ok "OKYOUIN_HA=1: the witness joined the running ring"
  else
    step "converting this node into the cluster's primary (ha-convert.sh --continue)"
    info "the witness is up, so the ring can form quorum, drop the members that have not started, and promote this node"
    local crc=0
    local -a cargs=(--continue); [ -n "${images}" ] && cargs+=(--images "${images}")
    OKYOUIN_WIZARD=1 bash "${CONVERT}" "${cargs[@]}" || crc=$?
    if [ "${crc}" -eq 3 ]; then
      STEP_EXIT=3 step_fail "the database is converted and this node is the primary, but the conversion's last steps did not finish (above)" \
        "OKYOUIN_HA=1 is set: this node's database is Patroni's from here on. Forward, once the cause is fixed:" \
        "  ./okyouin up -d" "  ./okyouin cluster add-witness --address ${address}" \
        "Back to a standalone server (this node keeps its data):  ./ha-deconvert.sh"
    elif [ "${crc}" -ne 0 ] && [ "$(ha_state "${ENV_FILE}")" = ha ]; then
      step_fail "ha-convert.sh --continue did not complete — and this node's database is Patroni's now" \
        "Forward, once the cause above is fixed:" "  ./okyouin up -d" "  ./okyouin cluster add-witness --address ${address}" \
        "Back to a standalone server (this node keeps its data):  ./ha-deconvert.sh --force --confirm NO-OTHER-NODES"
    elif [ "${crc}" -ne 0 ]; then
      step_fail "ha-convert.sh --continue did not complete (its words above)" \
        "Patroni was not handed the data (no OKYOUIN_HA=1), so this stays retryable: fix the cause, then" \
        "  ./okyouin cluster add-witness --address ${address}${images:+ --images ${images}}" \
        "It opens a new join channel: on the witness, run the command it prints again (the witness rejoins" \
        "as it is — \"the ring lists this host already\")."
    fi
    ok "ha-convert reported a completed conversion"
  fi

  # ── 6 ──
  step "verifying that the cluster has a primary"
  if [ -n "${converted}" ]; then
    local leader=""
    wait_until "${WAIT_SECONDS}" eval 'leader="$(patroni_leader_name)"; [ -n "${leader}" ]' || step_fail \
      "Patroni reports no leader after ${WAIT_SECONDS}s" "The usual cause is an etcd without quorum:" \
      "  ./okyouin diagnose --ha" "  ./okyouin logs --tail 80 postgres"
    ok "Patroni reports '${leader}' as the leader"
  else
    wait_until "${WAIT_SECONDS}" is_local_primary || step_fail "this node does not report itself as the primary after ${WAIT_SECONDS}s" \
      "'not pg_is_in_recovery()' is the only answer that proves it. Check:" \
      "  ./okyouin diagnose --ha" "  ./okyouin logs --tail 80 postgres"
    ok "the local PostgreSQL is the primary (not in recovery)"
  fi

  # ── 7 ──
  step "verifying that ${witness_name} is a VOTING member of the etcd ring"
  wait_until "${WAIT_SECONDS}" is_voting_member "${address}" || step_fail "${witness_name} (${address}) does not vote after ${WAIT_SECONDS}s" \
    "Absent, unstarted or a learner does not count toward quorum — the reason the witness exists. Look:" \
    "  ./okyouin diagnose --ha" \
    "  on the witness:  ./okyouin ps  and  ./okyouin logs --tail 80"
  ok "${witness_name} votes; the ring has $(etcd_members | awk -F'\t' '$4 == "false"' | grep -c .) voter(s)"

  # ── 8 ──
  step "publishing config/cluster.yml to the cluster"
  if manifest_publish; then ok "published (etcd ${MANIFEST_KEY}) — every node can read it"
  else warn "not published yet ($(printf '%s' "${PUBLISH_ERR:-etcd did not answer}" | tail -1)) — the next add-node publishes it first"; fi

  [ -z "${converted}" ] || { hdr "${witness_name} votes in the cluster's ring."; printf '%s\n' "" "  Check:  ./okyouin cluster status" ""; return 0; }
  hdr "The cluster is up: one primary and a witness."
  printf '%s\n' "" "  Add each database node — one command per node. Run it HERE, on this node" \
    "  ($(getenv OKYOUIN_NODE_NAME), $(getenv NODE_ADDRESS)), in this bundle directory — not on the new node:" "" \
    "      ./okyouin cluster add-node --address <that node's address>" "" \
    "  It prints the one command to run on the new node." \
    "  Each runs a preflight against every existing member first." ""
}

# =============================================================================
# The preflight — consulting every existing member before the cluster grows
# =============================================================================
# Asserts (taranac): every member reported within the freshness window (a SILENT member stops the
# add); every member's topology matches this node's (DB_HOSTS / EFFECTIVE_DB_HOSTS judged by the
# roster, the declared ring by the live ring); the new address is inside every member's
# PG_ALLOW_CIDR; etcd has quorum and keeps >= 3 voters. It STOPS AND SHOWS — it never rewrites a
# live member's configuration. A `skip:` entry marks a divergence expected; it is still printed.
preflight() {  # <new-address>
  local new_address="$1" reference work waited=0 pending
  reference="$(getenv OKYOUIN_NODE_NAME)"; work="$(mktemp -d)"
  read_reports() {
    psql_q "SELECT n.name, coalesce(round(extract(epoch from now() - r.updated_at))::text, ''),
                   coalesce(r.fingerprint, ''), coalesce(r.config_values::text, '')
            FROM cluster_nodes n LEFT JOIN node_config_reports r ON r.node_id = n.id
            WHERE n.status = 'active' ORDER BY n.name" > "${work}/reports.tsv"
  }
  read_reports
  while :; do
    if [ ! -s "${work}/reports.tsv" ]; then pending="${reference:-this node} (its database)"
    else
      pending="$(awk -F'\t' -v s="${STALE_AFTER_SECONDS}" '$2 == "" || $2 + 0 > s + 0 { print $1 }' "${work}/reports.tsv" \
        | while IFS= read -r n; do
            [ -n "${n}" ] || continue
            if [ "${n}" = "${reference}" ]; then echo "${n}"; continue; fi
            case "$(patroni_member_state "${n}")" in running|streaming) echo "${n}" ;; esac
          done | paste -sd' ' -)"
    fi
    [ -n "${pending}" ] && [ "${waited}" -lt "${PREFLIGHT_WAIT_S}" ] || break
    info "waiting for ${pending} to report (after a restart — ${waited}s of at most ${PREFLIGHT_WAIT_S}s)"
    sleep "${PREFLIGHT_POLL_S}"; waited=$((waited + PREFLIGHT_POLL_S)); [ "${PREFLIGHT_POLL_S}" -gt 0 ] || waited=$((waited + 1))
    read_reports
  done
  if [ ! -s "${work}/reports.tsv" ]; then
    rm -rf "${work}"
    step_fail "no member published a topology report — the preflight has nothing to consult" \
      "This node's database did not answer, or no node completed a heartbeat yet (one every 30s)." \
      "Cure: confirm the cluster answers, wait one heartbeat, retry:" "  ./okyouin cluster status" "  ./okyouin logs --tail 50 api"
  fi
  psql_q "SELECT address FROM cluster_nodes WHERE status = 'active' AND address IS NOT NULL ORDER BY address" > "${work}/roster.tsv"
  cm skips > "${work}/skips.tsv" 2>/dev/null || : > "${work}/skips.tsv"
  etcd_members > "${work}/members.tsv" 2>/dev/null || : > "${work}/members.tsv"
  etcd_health  > "${work}/health.tsv"  2>/dev/null || : > "${work}/health.tsv"
  python3 - "${new_address}" "${reference}" "${STALE_AFTER_SECONDS}" "${work}" "$(getenv ETCD_INITIAL_CLUSTER)" "$(getenv PG_ALLOW_CIDR)" <<'PY'
"""Render the preflight report and decide whether the cluster may grow. Exit 0 = every assertion
held (skip-covered divergences still printed); 1 = at least one failed (the caller stops)."""
import ipaddress, json, os, sys

new_address, reference, stale_after, work = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
local_declared_ring = sys.argv[5] if len(sys.argv) > 5 else ""
# OkYouIn: THIS node's PG_ALLOW_CIDR as .env and the running pg_hba now hold it (add-node widened and
# applied it a step earlier) — its heartbeat still carries the value its api was started with.
local_pg_allow = sys.argv[6] if len(sys.argv) > 6 else ""


def read_tsv(name):
    path = os.path.join(work, name)
    rows = []
    if os.path.exists(path):
        with open(path, encoding="utf-8", errors="replace") as handle:
            for line in handle:
                line = line.rstrip("\n")
                if line.strip():
                    rows.append(line.split("\t"))
    return rows


def covered(address, cidrs):
    """(yes, why). OkYouIn has no open default: an unset PG_ALLOW_CIDR covers NOTHING (the image refuses
    to start without one), unlike taranac's 0.0.0.0/0."""
    if not (cidrs or "").strip():
        return False, "unset"
    try:
        addr = ipaddress.ip_address(address)
    except ValueError:
        return True, "%s (a name: cannot be judged here)" % cidrs
    for part in (p.strip() for p in cidrs.split(",")):
        if not part:
            continue
        try:
            if addr in ipaddress.ip_network(part if "/" in part else part + "/32", strict=False):
                return True, part
        except ValueError:
            continue
    return False, cidrs


reports = []
for row in read_tsv("reports.tsv"):
    row += [""] * (4 - len(row))
    name, age, fingerprint, values = row[0], row[1], row[2], row[3]
    try:
        values = json.loads(values) if values else {}
    except ValueError:
        values = {}
    age_n = int(float(age)) if age else None
    reports.append({"name": name, "age": age_n, "fingerprint": fingerprint, "values": values,
                    "silent": age_n is None or age_n > stale_after})
skips = {(r[0], r[1]): (r[2] if len(r) > 2 else "") for r in read_tsv("skips.tsv") if len(r) >= 2}
members = [{"name": r[0], "peer": r[1] if len(r) > 1 else "", "client": r[2] if len(r) > 2 else "",
            "learner": r[3] if len(r) > 3 else "false"} for r in read_tsv("members.tsv")]
health = [{"endpoint": r[0], "healthy": r[1] if len(r) > 1 else "false"} for r in read_tsv("health.tsv")]
problems, expected, stale = [], [], []
NON_BLOCKING_KEYS = {"ETCD_HOSTS"}
COVERAGE_KEYS = {"DB_HOSTS", "EFFECTIVE_DB_HOSTS", "ETCD_INITIAL_CLUSTER", "PG_ALLOW_CIDR"}


def pg_allow_of(report):
    if report["name"] == reference and local_pg_allow:
        return local_pg_allow
    return report["values"].get("PG_ALLOW_CIDR", "")


# ── 1. Freshness ──
print()
print("  Every member of this cluster, as IT reported itself (replicated heartbeat):")
print()
print("    %-24s %-12s %-11s %s" % ("NODE", "REPORTED", "TOPOLOGY", "PG_ALLOW_CIDR covers " + new_address))
ref = next((r for r in reports if r["name"] == reference and not r["silent"]), None)
for report in reports:
    age = "never" if report["age"] is None else "%ds ago" % report["age"]
    if report["silent"]:
        verdict, coverage = "SILENT", "-"
    else:
        if ref is not None and report["name"] == ref["name"]:
            verdict = "reference"
        else:
            verdict = "matches" if ref is not None and report["fingerprint"] == ref["fingerprint"] else "DIFFERS"
        yes, why = covered(new_address, pg_allow_of(report))
        coverage = ("yes (%s)" % why) if yes else ("NO (%s)" % why)
    print("    %-24s %-12s %-11s %s" % (report["name"], age, verdict, coverage))
print()
print("    (the witness publishes nothing here — it runs etcd only; it is checked against the ring below.)")
for report in reports:
    if not report["silent"]:
        continue
    seen = "has never reported" if report["age"] is None else "has not reported for %ds" % report["age"]
    problems.append(("%s %s (the freshness window is %ds)" % (report["name"], seen, stale_after),
                     ["A silent member is NOT assumed healthy: its configuration is unknown, so 'every member",
                      "agrees' cannot be observed. Cure: bring it back (./okyouin cluster status on it),",
                      "or take its roster row out if the machine is gone:",
                      "  ./okyouin cluster decommission --name %s" % report["name"]]))

# ── 2. Topology agreement ──
if ref is None:
    problems.append(("this node ('%s') has published no fresh topology of its own" % reference,
                     ["The preflight compares every member with THIS node; there is nothing to compare with.",
                      "Cure: make sure the local api runs and completed a heartbeat, then retry:",
                      "  ./okyouin ps api", "  ./okyouin logs --tail 50 api"]))
else:
    for report in reports:
        if report["silent"] or report["name"] == ref["name"]:
            continue
        for key in sorted(set(ref["values"]) | set(report["values"])):
            mine, theirs = ref["values"].get(key), report["values"].get(key)
            if mine == theirs or key in COVERAGE_KEYS:
                continue
            headline = "%s disagrees with %s on %s" % (report["name"], ref["name"], key)
            detail = ["  %-28s %s" % (ref["name"] + " (reference):", mine if mine is not None else "(key absent)"),
                      "  %-28s %s" % (report["name"] + ":", theirs if theirs is not None else "(key absent)"),
                      "Cure: ON THAT NODE, take the cluster's values (the wizard never rewrites a live member",
                      "      from here):", "  ./okyouin cluster sync"]
            reason = skips.get((report["name"], key))
            if reason is not None:
                expected.append((headline, detail, reason))
            elif key in NON_BLOCKING_KEYS:
                stale.append((headline, detail[:2]))
            else:
                problems.append((headline, detail))

# ── 2b. Every member routes writes to every node that exists ──
roster = [r[0].strip() for r in read_tsv("roster.tsv") if r and r[0].strip()]
for report in reports:
    if report["silent"]:
        continue
    key = "EFFECTIVE_DB_HOSTS" if "EFFECTIVE_DB_HOSTS" in report["values"] else "DB_HOSTS"
    listed = {h.strip() for h in (report["values"].get(key) or "").split(",") if h.strip()}
    hosts = {h.rsplit(":", 1)[0] for h in listed}
    missing = [a for a in roster if a not in hosts]
    if not missing:
        continue
    headline = "%s does not route writes to %s" % (report["name"], ", ".join(missing))
    detail = ["  the cluster's roster:  %s" % ", ".join(roster),
              "  %-22s %s" % (report["name"] + " routes to:", ", ".join(sorted(listed)) or "(nothing)"),
              "A node it does not route to cannot be followed when it becomes the leader. Its api re-reads",
              "the roster every few seconds, so this persisting means its copy is behind — replication to",
              "it is broken. See why, on it:", "  ./okyouin cluster status", "  ./okyouin logs --tail 80 postgres"]
    reason = skips.get((report["name"], "DB_HOSTS")) or skips.get((report["name"], key))
    if reason is not None:
        expected.append((headline, detail, reason))
    else:
        problems.append((headline, detail))


# ── 2c. The declared etcd ring against the LIVE one ──
def peers(value):
    out = set()
    for part in (value or "").split(","):
        part = part.strip()
        if "=" not in part:
            continue
        url = part.split("=", 1)[1].strip()
        url = url.split("//", 1)[1] if "//" in url else url
        if url:
            out.add(url)
    return out


live_ring = set()
for member in members:
    for url in (member.get("peer") or "").split(","):
        url = url.strip()
        url = url.split("//", 1)[1] if "//" in url else url
        if url:
            live_ring.add(url)
new_peer = "%s:2380" % new_address
checked = []
if local_declared_ring:
    checked.append((reference + " (this node, from .env)", peers(local_declared_ring)))
for report in reports:
    if report["silent"] or report["name"] == reference:
        continue
    declared = peers(report["values"].get("ETCD_INITIAL_CLUSTER", ""))
    if declared:
        checked.append((report["name"], declared))
if live_ring:
    for member_name, declared in checked:
        node_name = member_name.split(" (")[0]
        extra = sorted(declared - live_ring - {new_peer})
        missing = sorted(live_ring - declared - {new_peer})
        if not missing:
            if extra:
                stale.append(("%s declares %s, which the ring does not hold yet" % (member_name, ", ".join(extra)),
                              ["  the live ring:   %s" % ", ".join(sorted(live_ring)),
                               "  a node declared at init is listed until it joins — expected while the cluster grows"]))
            continue
        headline = "%s's declared etcd ring is not the ring that is running" % member_name
        detail = ["  the live ring:   %s" % ", ".join(sorted(live_ring)),
                  "  %-16s %s" % (node_name + " declares:", ", ".join(sorted(declared)) or "(nothing)"),
                  "  does not name a member that IS in the ring:  %s" % ", ".join(missing),
                  "etcd compares this list with the live ring when that member starts on an empty data",
                  "directory, and 'cluster add-node' hands THIS node's list to the node it adds.",
                  "Cure: ON THAT NODE, take what the live ring reports:", "  ./okyouin cluster sync"]
        reason = skips.get((node_name, "ETCD_INITIAL_CLUSTER"))
        if reason is not None:
            expected.append((headline, detail, reason))
        elif node_name != reference:
            stale.append((headline, detail[:3]))
        else:
            problems.append((headline, detail))

# ── 3. PG_ALLOW_CIDR admits the new node ──
for report in reports:
    if report["silent"]:
        continue
    yes, why = covered(new_address, pg_allow_of(report))
    if yes:
        continue
    headline = "%s would refuse %s: its PG_ALLOW_CIDR does not cover that address" % (report["name"], new_address)
    detail = ["  %s's PG_ALLOW_CIDR: %s" % (report["name"], why),
              "PG_ALLOW_CIDR is that node's pg_hba scope: outside it the new node's replication login is",
              "refused AFTER the TCP handshake — nothing looks broken until the failover that needs it.",
              "Cure: ON THAT NODE (it widens its own PG_ALLOW_CIDR to every node the cluster's manifest",
              "declares — this one is declared now — without a restart), then run the same add-node again:",
              "  ./okyouin cluster sync"]
    reason = skips.get((report["name"], "PG_ALLOW_CIDR"))
    if reason is not None:
        expected.append((headline, detail, reason))
    else:
        problems.append((headline, detail))

# ── 4. etcd quorum and the size of the ring ──
voting = [m for m in members if m.get("learner") != "true"]
healthy = [h for h in health if h.get("healthy") == "true"]
print()
if not members:
    problems.append(("the etcd ring could not be read on this node",
                     ["Without it neither quorum nor the voting count can be observed.",
                      "Cure: check the local etcd, then retry:", "  ./okyouin ps etcd", "  ./okyouin logs --tail 50 etcd"]))
else:
    already = any(("//%s:" % new_address) in m.get("peer", "") + "," + m.get("client", "") for m in members)
    after = len(voting) + (0 if already else 1)
    print("  etcd: %d voting member(s) now, %d after this add; %d of %d endpoint(s) healthy." %
          (len(voting), after, len(healthy), len(health)))
    if health and len(healthy) * 2 <= len(health):
        problems.append(("etcd has no quorum: only %d of %d endpoints are healthy" % (len(healthy), len(health)),
                         ["A ring without quorum cannot admit a member. Cure: restore the unhealthy member(s) first:",
                          "  ./okyouin diagnose --ha"]))
    if after < 3:
        problems.append(("the ring would hold %d voting etcd member(s) after this add; HA requires at least 3" % after,
                         ["With fewer than three voters a partition has no majority. Cure: add the witness first:",
                          "  ./okyouin cluster add-witness --address <witness address>"]))

# ── The report ──
for headline, detail, reason in expected:
    print()
    print("  ! %s" % headline)
    for line in detail:
        print("    %s" % line)
    print("    expected: skip: in config/cluster.yml — \"%s\"" % reason)
    print("    (printed anyway: a silent skip is an invisible landmine.)")
if stale:
    print()
    print("  ! %d value(s) are out of date on a member, which breaks nothing right now:" % len(stale))
    for headline, detail in stale:
        print()
        print("   · %s" % headline)
        for line in detail[:2]:
            print("     %s" % line)
    print()
    print("     These are BOOTSTRAP values: nothing reads them until that member's containers are recreated,")
    print("     and  ./okyouin cluster sync  on it rewrites them from the roster and the live ring.")
if problems:
    print()
    print("  ✗ preflight refuses to grow the cluster — %d finding(s):" % len(problems))
    for headline, detail in problems:
        print()
        print("   · %s" % headline)
        for line in detail:
            print("     %s" % line)
    print()
    print("  Nothing was changed on the other members. Cure each finding on the node it names, then retry.")
    sys.exit(1)
print()
print("  ✓ every member agrees, is fresh, and admits %s in its PG_ALLOW_CIDR" % new_address)
print("    (%s tests reachability itself before anything changes there.)" % new_address)
if expected:
    print("    (%d expected divergence(s) above are covered by skip: entries.)" % len(expected))
sys.exit(0)
PY
  local rc=$?
  rm -rf "${work}"
  return ${rc}
}

# =============================================================================
# add-node
# =============================================================================
cmd_add_node() {
  local address="" name="" port=9443 timeout=1800 reinstall=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --reinstall)    reinstall=1; shift ;;
      --address)      need_value "$@"; address="${2:-}"; shift 2 ;;
      --name)         need_value "$@"; name="${2:-}"; shift 2 ;;
      --port)         need_value "$@"; port="${2:-}"; shift 2 ;;
      --timeout)      need_value "$@"; timeout="${2:-}"; shift 2 ;;
      --wait-seconds) need_value "$@"; WAIT_SECONDS="${2:-}"; shift 2 ;;
      --yes|-y)       ASSUME_YES=1; shift ;;
      -h|--help)      usage; exit 0 ;;
      *) usage_fail "unknown option '$1' for 'cluster add-node'." "Run  ./okyouin cluster --help." ;;
    esac
  done
  [ -n "${address}" ] || usage_fail "missing --address for 'cluster add-node'." \
    "The address the OTHER nodes route to (DB_HOSTS, its etcd member URL, its certificate):  ./okyouin cluster add-node --address 192.0.2.42"
  require_bundle
  require_converted
  require_seed
  topology_lock add-node
  rotation_guard add-node
  steps 10

  # ── 1 ──
  step "validating the address and this node's ability to grow the cluster"
  valid_address "${address}" || step_fail "'${address}' is not a usable node address" \
    "A bare IP or DNS name — no scheme, no port, no path.  e.g. --address 192.0.2.42"
  [ "${address}" != "$(getenv NODE_ADDRESS)" ] || step_fail "${address} is THIS node's own address" \
    "add-node runs on a member and names the machine being added. Nothing was changed."
  etcd_running || step_fail "the local etcd container is not running" \
    "Growing the cluster admits a new member to the ring, which cannot be read from here without it." \
    "Cure:  ./okyouin up -d  then  ./okyouin cluster status"
  ensure_manifest
  ok "address accepted; the local etcd answers"

  # ── 2 ──
  step "asking the cluster whether ${address} is already a member"
  local in_etcd="" roster="" mname="" state=""
  in_ring "${address}" && in_etcd=1
  roster="$(roster_name_of "${address}")"
  mname="$(cm get --address "${address}" 2>/dev/null | sed -n "s/^CM_NAME=//p" | tr -d "'")"
  REINSTALLED=""
  if [ -n "${in_etcd}" ] || [ -n "${roster}" ]; then
    local who="${roster:-${mname:-${name}}}"
    [ -n "${who}" ] || who="$(etcd_members | awk -F'\t' -v p="//${address}:" 'index($2, p) { print $1; exit }')"
    # A reinstall keeps the member's name (it is in that node's .env, its Patroni and etcd member):
    # a new name is a fresh add after a removal, said so (taranac handle_already_member).
    if [ -n "${reinstall}" ] && [ -n "${name}" ] && [ -n "${who}" ] && [ "${name}" != "${who}" ]; then
      step_fail "${address} is already a member, as '${who}' — not '${name}'" \
        "--reinstall rebuilds a member under the name it already has; it cannot rename it. Nothing was changed." \
        "To bring the machine back under a NEW name, remove it, then add it as new:" \
        "  ./okyouin cluster remove-node --node ${who}" "  ./okyouin cluster add-node --address ${address} --name ${name}" \
        "To keep the name, drop --name:" "  ./okyouin cluster add-node --address ${address} --reinstall"
    fi
    # The leader is read from Patroni, the authority on who leads.
    if [ -n "${who}" ] && [ "$(patroni_leader_name)" = "${who}" ]; then
      step_fail "${who} (${address}) is the cluster's CURRENT LEADER" \
        "Reinstalling it would take the cluster's write path away, and the database it would be cloned from is the one" \
        "it serves. Nothing was changed. Hand leadership to another node first, then reinstall this one:" \
        "  ./okyouin cluster switchover --to <another node>" "  ./okyouin cluster add-node --address ${address} --reinstall"
    fi
    state="$(patroni_member_state "${who}")"
    if [ -n "${in_etcd}" ] && [ -n "${roster}" ] && is_voting_member "${address}" && patroni_member_replicating "${roster}"; then
      if [ -z "${reinstall}" ]; then
        [ -n "${mname}" ] || cm add-node --address "${address}" --name "${roster}" >/dev/null 2>&1 || true
        cm mark-joined --address "${address}" >/dev/null 2>&1 || true
        manifest_publish >/dev/null 2>&1 || true
        ok "${roster} (${address}) is already a member: it votes in the ring, streams, and has its roster row"
        hdr "Nothing was added: ${roster} (${address}) is part of the cluster.   ./okyouin cluster status"
        printf '%s\n' "  Rebuilding it from scratch is possible but destructive on that node (it is evicted, its database is" \
          "  replaced by a fresh clone):  ./okyouin cluster add-node --address ${address} --reinstall"
        return 0
      fi
      info "${roster} is streaming, and --reinstall was given — evicting it first"
    elif [ -z "${reinstall}" ] && [ -n "${in_etcd}" ] && [ -z "${roster}" ] && [ -n "${who}" ] && patroni_member_replicating "${who}"; then
      # Streaming but no roster row: its join stopped before its api registered it.
      step_fail "${who} (${address}) streams from this cluster but has no roster row — its join did not finish" \
        "Nothing was changed. Finish it — on ${address}, its api registers the roster row when it starts:" \
        "  ./okyouin up -d" "Or start over:  ./okyouin cluster add-node --address ${address} --reinstall"
    else
      info "${who:-that node} (${address}) is already PART of the cluster, but not a complete member"
      local ring_word=no; [ -z "${in_etcd}" ] || ring_word=yes
      info "etcd ring member: ${ring_word} · roster row: ${roster:-none} · Patroni: ${state:-not seen}"
      info "that is what a node looks like after it died, was rebuilt, or half-joined"
      if [ -z "${reinstall}" ]; then
        # Asked on a terminal (taranac). OkYouIn: --yes alone never evicts a member — the destructive
        # half needs its own word, --reinstall.
        { [ -z "${ASSUME_YES}" ] && confirm "Remove ${who:-${address}} from the cluster and add it again from scratch?"; } || step_fail \
          "left the cluster as it is — nothing was changed" \
          "If the machine is still joining, wait for it (./okyouin cluster status). To start over (evict, then add):" \
          "  ./okyouin cluster add-node --address ${address} --reinstall" \
          "Or only take it out:  ./okyouin cluster remove-node --address ${address}"
      fi
    fi
    # The eviction is cluster-remove's job — one implementation, one set of guards (leader, quorum).
    [ -f "${LIB}/cluster-remove.sh" ] || step_fail "cluster-remove.sh is missing from this bundle directory" \
      "Nothing was changed. Unpack this release's bundle over the directory again, then retry."
    local eout erc=0 before
    before="$(member_standing "${address}")"
    eout="$(bash "${LIB}/cluster-remove.sh" --address "${address}" --yes 2>&1)" || erc=$?
    if [ "${erc}" -ne 0 ]; then
      local -a why=()
      mapfile -t why < <(printf '%s\n' "${eout}" | sed '/^[[:space:]]*$/d' | tail -n 16 | sed 's/^/    /')
      evicted_part_way "${who:-${address}}" "${address}" "${before}" "${why[@]}"
    fi
    EVICTED_NAME="${who:-${address}}"; EVICTED_ADDR="${address}"; EVICTED_VERB=add-node
    ok "${who:-${address}} evicted — continuing as a fresh add under the same name"
    [ -n "${name}" ] || name="${who}"
    REINSTALLED=1
    info "REINSTALL: ${address} still holds its old installation (a copy of the data, OKYOUIN_HA=1). Before the"
    info "command this add prints for it, make it a fresh standalone server there:"
    info "  ./okyouin uninstall --confirm=DELETE-ALL-DATA   (it checks the ring no longer lists it), then ./okyouin install"
  else
    ok "it is in neither the etcd ring nor the node roster"
  fi

  # ── 3 ──
  step "recording ${address} in config/cluster.yml (published before anything else changes)"
  local out rc CM_NAME="" CM_CASE=""
  out="$(cm add-node --address "${address}" --pending ${name:+--name "${name}"} 2>&1)"; rc=$?
  [ ${rc} -eq 0 ] || step_fail "the manifest refused ${address}" "$(indent_block "${out}")"
  eval "$(printf '%s\n' "${out}" | grep -E '^CM_(NAME|CASE)=')"
  local node_name="${CM_NAME}"
  ok "${node_name} (${address}): ${CM_CASE,,} in the manifest, marked pending until it streams"
  publish_or_stop "growing the cluster"

  # ── 4 ──
  step "making sure THIS node's PostgreSQL admits ${node_name} (PG_ALLOW_CIDR)"
  local cidr widened=""; cidr="$(getenv PG_ALLOW_CIDR)"
  if ! is_ipv4 "${address}"; then
    warn "PG_ALLOW_CIDR (${cidr}) cannot be judged for the host name '${address}' here (pg_hba takes addresses"
    warn "and networks; this host's resolver is not the database's). If the join is refused for it, add the"
    warn "node's network to PG_ALLOW_CIDR in .env, then  ./okyouin up -d --no-deps postgres api  (leader: switch over first)."
  elif cidr_covers "${address}" "${cidr}" && pg_hba_admits "${address}"; then
    ok "PG_ALLOW_CIDR (${cidr}) covers ${address}, and the running pg_hba admits it"
  else
    local newcidr="${cidr}"
    cidr_covers "${address}" "${cidr}" || newcidr="${cidr:+${cidr},}${address}/32"
    setenv PG_ALLOW_CIDR "${newcidr}"
    APPLY_ERR=""
    apply_pg_allow_live "${newcidr}" "${address}" || step_fail "PG_ALLOW_CIDR could not be applied to the running database: ${APPLY_ERR}" \
      ".env now holds PG_ALLOW_CIDR=${newcidr} (the old .env is kept as .env.bak-*). The cluster was not grown." \
      "Cure: apply it with a restart of this node's database at a planned moment (on the leader, switch over" \
      "first — restarting its database is a failover), then run the same add-node again:" \
      "  ./okyouin cluster switchover --to <another node>      (when this node leads and another can take over)" \
      "  ./okyouin up -d --no-deps postgres api"
    widened=1
    ok "PG_ALLOW_CIDR is now ${newcidr}: written to .env and applied to the running Patroni (no restart)"
  fi

  # ── 5 ──
  step "preflight — consulting every existing member before the cluster grows"
  preflight "${address}" || step_fail "the cluster does not agree with itself, so it is not grown" \
    "Every finding above names the node, the value and the cure. Fix them there, then run the same command again:" \
    "  ./okyouin cluster add-node --address ${address}"
  ok "preflight passed"

  # ── 6 ──
  step "making sure this node's declared topology names ${node_name}"
  local changed="" ic eh dh
  ic="$(getenv ETCD_INITIAL_CLUSTER)"
  case ",${ic}," in *"=https://${address}:2380,"*) ;; *) setenv ETCD_INITIAL_CLUSTER "${ic:+${ic},}${node_name}=https://${address}:2380"; changed=1 ;; esac
  eh="$(getenv ETCD_HOSTS)"
  case ",${eh}," in *",${address}:2379,"*) ;; *) setenv ETCD_HOSTS "${eh:+${eh},}${address}:2379"; changed=1 ;; esac
  dh="$(getenv DB_HOSTS)"
  case ",${dh}," in *",${address}:5432,"*) ;; *) setenv DB_HOSTS "${dh:+${dh},}${address}:5432"; changed=1 ;; esac
  if [ -n "${changed}" ]; then
    ok "this node's .env names ${node_name} — the broker serves the joining node a list that includes itself"
    info "nothing is restarted: every member routes writes by the replicated roster and picks ${node_name} up"
    info "within seconds of its join"
  else
    ok "already declared in ETCD_INITIAL_CLUSTER, ETCD_HOSTS and DB_HOSTS"
  fi

  # ── 7 ──
  step "opening the one-shot join channel for ${node_name} (${address})"
  [ -f "${BROKER}" ] || step_fail "cluster-broker.py is missing from this bundle directory" "Unpack this release's bundle over it again, then retry."
  need_cmd openssl openssl
  info "the broker issues a single-use join token and prints the exact command for ${address} (in its"
  info "bundle directory, an installed standalone server) with its certificate pin — compare it there."
  info "That node answers under its own address (its system.base_url, else https://<its IP>), set by the join."
  [ -z "${REINSTALLED}" ] || info "REINSTALL: on ${address}, first  ./okyouin uninstall --confirm=DELETE-ALL-DATA  and  ./okyouin install  (see step 2)"
  if ! python3 "${BROKER}" --node-name "${node_name}" --node-address "${address}" --role replica \
      --port "${port}" --timeout "${timeout}" --env-file "${ENV_FILE}"; then
    local got=""
    in_ring "${address}" && got="a member of the etcd ring"
    [ -z "$(roster_name_of "${address}")" ] || got="${got:+${got} and }an active roster row"
    # Back in the ring or the roster: the eviction this run made is no longer the state to report.
    [ -z "${got}" ] || EVICTED_ADDR=""
    [ -z "${got}" ] || step_fail "${node_name} did not complete its side of the join — but it got as far as ${got}" \
      "The cluster now counts a machine that may not run. If it is still cloning, watch it (./okyouin cluster status);" \
      "otherwise take it out (step 2 of the next add-node prints how) and run the add again."
    # In neither the ring nor the roster: with --reinstall that is the eviction this run made,
    # and evicted_state (appended by step_fail) says so.
    [ -z "${EVICTED_ADDR}" ] || step_fail "${node_name} did not complete its side of the join" \
      "The joining machine's console names the step it stopped at and why. The channel is closed and its token revoked."
    step_fail "${node_name} did not complete its side of the join" \
      "It is in neither the ring nor the roster; the channel is closed and its token revoked. The manifest keeps" \
      "it as pending, and this node's .env names it (harmless until it joins). Run the same command again —" \
      "a fresh token is issued every time:" "  ./okyouin cluster add-node --address ${address}"
  fi
  ok "${node_name} reported a completed join"
  EVICTED_ADDR=""   # it is back: a later failure is about the rejoined member, not an eviction

  # ── 8 ──
  step "verifying that ${node_name} became a voting etcd member"
  wait_until "${WAIT_SECONDS}" is_voting_member "${address}" || step_fail "${node_name} (${address}) does not vote after ${WAIT_SECONDS}s" \
    "Look at the ring here and etcd there:" "  ./okyouin diagnose --ha" "  on ${address}:  ./okyouin logs --tail 80 etcd"
  ok "${node_name} is in the ring and votes"

  # ── 9 ──
  step "verifying that ${node_name} streams from the primary"
  wait_until "${WAIT_SECONDS}" patroni_member_replicating "${node_name}" || step_fail \
    "${node_name} does not replicate after ${WAIT_SECONDS}s (Patroni state: '$(patroni_member_state "${node_name}")')" \
    "It joined the ring but could not take over. Usual causes: a PG_ALLOW_CIDR that does not reach it, or a" \
    "clone still running. Watch both ends:" \
    "  ./okyouin cluster status        (here: its row, SYNC and LAG)" \
    "  on ${address}:  ./okyouin logs --tail 80 postgres"
  ok "Patroni reports ${node_name} as a replica in state '$(patroni_member_state "${node_name}")'"
  local rname; rname="$(roster_name_of "${address}")"
  if [ -n "${rname}" ]; then
    ok "it registered its roster row as '${rname}'"
    cm mark-joined --address "${address}" >/dev/null 2>&1 || true
    manifest_publish >/dev/null 2>&1 || warn "the manifest (pending mark cleared) could not be published — the next sync does it"
  else
    warn "no active roster row for ${address} yet — its api registers it when it starts:  ./okyouin cluster status"
  fi

  # ── 10 ──
  step "refreshing what this node publishes to the cluster"
  if [ -n "${widened}" ]; then refresh_api; else ok "nothing to refresh (PG_ALLOW_CIDR unchanged)"; fi

  hdr "${node_name} (${address}) is part of the cluster."
  printf '%s\n' "" "  Confirm the whole picture, replication lag included:" "      ./okyouin cluster status" ""
  if [ -n "${widened}" ]; then
    printf '%s\n' "  PG_ALLOW_CIDR is in .env, in the running pg_hba and in config/pg-allow-cidr/ — the file this" \
      "  node's okyouin-db reads at every start, so a restart or a reboot keeps it (no restart is needed now)." \
      "  Every other database node: run  ./okyouin cluster sync  there (the preflight asks for it when needed)." ""
  fi
}

# =============================================================================
# sync — bring THIS node up to date with the cluster
# =============================================================================
# DERIVED, never copied from a peer's .env (leadership moves; a node that missed a later member
# would propagate its shorter list): DB_HOSTS from the replicated roster, ETCD_HOSTS and
# ETCD_INITIAL_CLUSTER from the LIVE ring. OkYouIn: PG_ALLOW_CIDR widened to every database node
# the roster and the cluster's manifest name (pending adds included), applied without a restart.
# ── ETCD_HOSTS against the live ring (taranac 7b3ce9bd7, 05c7f09e1, 64c70766b) ─────────────
# `member list` is answered by the LOCAL member from its own view: one cut off from the others can
# serve a list that lacks a member added since. A linearizable read goes through the leader, fails
# without a quorum, and returns only once this member applied everything committed up to it —
# membership included. So it is made FIRST, and only a member list read AFTER it counts.
etcd_quorum_read() {
  etcdctl get --consistency=l --keys-only --limit=1 /okyouin/ >/dev/null 2>&1
}

# <ETCD_HOSTS as it is> <ring rows (etcd_members)> [declared addresses] → the list the ring proves.
# Keeps, in their order, the entries that are a member's advertised client endpoint; keeps an
# entry on the host of a member that advertises none yet (added, not started), or on an address
# the cluster's manifest declares (a node between add-node and its member add) — kept, never
# invented; drops the rest (a removed witness, above all); appends an advertised client endpoint
# the list lacks. Prints nothing when the ring advertises no client endpoint at all.
reconcile_etcd_hosts() {  # <csv> <rows> [<addresses, one per line>]
  python3 - "$1" "$2" "${3:-}" <<'PY'
import sys
from urllib.parse import urlsplit

def split(url):
    u = urlsplit(url.strip() if "//" in url else "//" + url.strip())
    try:
        port = u.port
    except ValueError:
        port = None
    return u.netloc.rsplit("@", 1)[-1], (u.hostname or ""), port

have = [split(e)[0] for e in sys.argv[1].split(",") if e.strip()]
declared = {split(a)[1] for a in sys.argv[3].split() if a.strip()} - {""}
clients, pending = [], set()
for line in sys.argv[2].splitlines():
    _name, peers, urls, _learner = (line.split("\t") + ["", "", "", ""])[:4]
    eps = [split(u)[0] for u in urls.split(",") if u.strip() and split(u)[2]]
    if eps:
        clients += [e for e in eps if e not in clients]
    else:
        pending |= {split(u)[1] for u in peers.split(",") if u.strip()} - {""}
want = []
for e in have:
    if e and e not in want and (e in clients or split(e)[1] in pending | declared):
        want.append(e)
want += [e for e in clients if e not in want]
if clients:
    print(",".join(want))
PY
}

# The entries of <csv> only the manifest vouches for (no ring member on that host): "host<TAB>role".
declared_only_hosts() {  # <csv> <rows> <cm list output>
  python3 - "$1" "$2" "$3" <<'PY'
import sys
from urllib.parse import urlsplit
def host(url):
    return urlsplit(url.strip() if "//" in url else "//" + url.strip()).hostname or ""
ring = set()
for line in sys.argv[2].splitlines():
    f = (line.split("\t") + ["", "", ""])[:3]
    ring |= {host(u) for u in (f[1] + "," + f[2]).split(",") if u.strip()}
role = {}
for line in sys.argv[3].splitlines():
    f = (line.split("\t") + ["", "", ""])[:3]
    if f[1]:
        role[host(f[1])] = f[2]
for e in sys.argv[1].split(","):
    h = host(e) if e.strip() else ""
    if h and h not in ring and h in role:
        print("%s\t%s" % (h, role[h]))
PY
}

# What reconciling a comma list did, as one phrase ("" = nothing).
csv_change_line() {  # <old csv> <new csv>
  python3 - "$1" "$2" <<'PY'
import sys
old = [e for e in sys.argv[1].split(",") if e]
new = [e for e in sys.argv[2].split(",") if e]
parts = []
gone = [e for e in old if e not in new]
came = [e for e in new if e not in old]
if gone:
    parts.append("dropped " + ", ".join(gone) + " (no longer an etcd ring member)")
if came:
    parts.append("added " + ", ".join(came) + " (a ring member)")
print("; ".join(parts))
PY
}

# ── The same list in the Patroni running on this node ────────────────────────────────────────
# The image's entrypoint renders /tmp/patroni.yml from the CONTAINER's ETCD_HOSTS at every start,
# and that environment is fixed when the container is created (.env reaches it only through a
# recreate). Patroni builds its etcd client once, at start: a reload takes only credentials from
# that section, and Patroni is PID 1, so restarting it is restarting Postgres (on the leader, a
# failover). While it runs it follows the ring's own member list (refreshed every ttl×10 = 300 s),
# but keeps its start-time seed as the fallback. So, with nothing restarted or signalled, two
# writes in the container:
#   · /tmp/patroni.yml, the hosts line, checked, atomically — what every `patronictl` reads, at once;
#   · /etc/okyouin-etcd-hosts, the override the entrypoint takes over the environment — every later
#     start of this same container starts from it. It lives in the container's own filesystem, so
#     the recreate that brings .env's list in discards it.
# An image whose entrypoint predates the override ignores it; the run says so.
PATRONI_CONF_IN_DB=/tmp/patroni.yml
PATRONI_OVERRIDE_IN_DB=/etc/okyouin-etcd-hosts
PATRONI_ENTRYPOINT_IN_DB=/usr/local/bin/ha-entrypoint.sh
# get → line 1: etcd3.hosts in the file; 2: the list the next start takes; 3: reads | ignores;
#       4: redundant (an override equal to the environment) | -.
# set <csv> → the file brought to <csv>; the override written / removed; prints durable | until-restart.
# exit 3: the hosts line is not what this tool writes (plain or single-quoted, nothing after it) —
#       never rewritten; 4: the rewrite did not read back; 5: the override could not be written.
# DEVIATION: OkYouIn's entrypoint renders the line single-quoted ('a:2379,b:2379'); that form is
# read and written back as it was found.
PATRONI_ETCD_HOSTS_PY="$(cat <<'PY'
import os, re, sys
conf, override, entry, mode = sys.argv[1:5]
try:
    import yaml
except ImportError:
    yaml = None
def parsed(text):
    doc = yaml.safe_load(text) or {}
    return (doc.get("etcd3") or {}).get("hosts")
def write(path, data, like):
    tmp = path + ".okyouin-sync"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(data)
    os.chmod(tmp, os.stat(like).st_mode & 0o7777 if os.path.exists(like) else 0o644)
    os.replace(tmp, path)
for left in (conf, override):
    if os.path.exists(left + ".okyouin-sync"):
        os.remove(left + ".okyouin-sync")
text = open(conf, encoding="utf-8").read()
lines = text.split("\n")
idx, block = None, False
for i, line in enumerate(lines):
    if line and not line[0].isspace() and not line.startswith("#"):
        block = line.rstrip() == "etcd3:"
    elif block and re.match(r"^  hosts:", line):
        idx = i
        break
if idx is None:
    sys.exit(3)
raw = lines[idx].split(":", 1)[1].strip()
quoted = len(raw) >= 2 and raw[0] == raw[-1] == "'"
have = raw[1:-1] if quoted else raw
if not have or "'" in have or '"' in have or "#" in have or " " in have or (yaml is not None and parsed(text) != have):
    sys.exit(3)
try:
    reads = os.path.basename(override) in open(entry, encoding="utf-8").read()
except OSError:
    reads = False
env = os.environ.get("ETCD_HOSTS", "")
held = open(override, encoding="utf-8").read().strip() if os.path.isfile(override) else ""
nxt = (held or env) if reads else env
if mode == "get":
    print(have)
    print(nxt)
    print("reads" if reads else "ignores")
    print("redundant" if held and held == env else "-")
    sys.exit(0)
want = sys.argv[5]
if have != want:
    lines[idx] = "  hosts: " + ("'%s'" % want if quoted else want)
    new = "\n".join(lines)
    if yaml is not None and parsed(new) != want:
        sys.exit(4)
    write(conf, new, conf)
try:
    if held and (env == want or not reads):
        os.remove(override)
    elif reads and env != want and held != want:
        write(override, want + "\n", conf)
except OSError:
    sys.exit(5)
print("durable" if reads else "until-restart")
PY
)"
patroni_etcd_hosts() {  # get | set <csv>
  docker exec -u 0 okyouin-db python3 -c "${PATRONI_ETCD_HOSTS_PY}" \
    "${PATRONI_CONF_IN_DB}" "${PATRONI_OVERRIDE_IN_DB}" "${PATRONI_ENTRYPOINT_IN_DB}" "$@" 2>/dev/null
}
# PATRONI_HAVE, PATRONI_NEXT, PATRONI_READS (1 = the entrypoint reads the override),
# PATRONI_REDUNDANT (1 = an override equal to the environment), or a reason in PATRONI_UNREAD.
read_patroni_etcd_hosts() {
  local out rc=0
  PATRONI_HAVE=""; PATRONI_NEXT=""; PATRONI_UNREAD=""; PATRONI_READS=""; PATRONI_REDUNDANT=""
  out="$(patroni_etcd_hosts get)" || rc=$?
  if [ "${rc}" = 3 ]; then
    PATRONI_UNREAD="etcd3.hosts in ${PATRONI_CONF_IN_DB} is not a list this tool wrote (quoted otherwise, or a comment after it) — left as it is; the container takes .env's list when it is next created"
    return 1
  fi
  PATRONI_HAVE="$(printf '%s\n' "${out}" | sed -n 1p)"
  PATRONI_NEXT="$(printf '%s\n' "${out}" | sed -n 2p)"
  [ "$(printf '%s\n' "${out}" | sed -n 3p)" != reads ] || PATRONI_READS=1
  [ "$(printf '%s\n' "${out}" | sed -n 4p)" != redundant ] || PATRONI_REDUNDANT=1
  if [ "${rc}" != 0 ] || [ -z "${PATRONI_HAVE}" ]; then
    PATRONI_UNREAD="its config could not be read (okyouin-db not running?) — it takes .env's list when the container is next created"
    return 1
  fi
}
# Whether bringing this node's Patroni to <csv> would change anything (after a read). The
# next-start list counts only on an image that reads the override.
patroni_needs() {  # <csv>
  [ "${PATRONI_HAVE}" != "$1" ] || [ -n "${PATRONI_REDUNDANT}" ] \
    || { [ -n "${PATRONI_READS}" ] && [ "${PATRONI_NEXT}" != "$1" ]; }
}
# Bring this node's Patroni to <csv>, saying so in one line. Never fails the caller.
apply_patroni_etcd_hosts() {  # <csv>
  local want="$1" out rc=0
  [ -n "${want}" ] || return 0
  read_patroni_etcd_hosts || { info "Patroni here: ${PATRONI_UNREAD}"; return 0; }
  patroni_needs "${want}" || return 0
  out="$(patroni_etcd_hosts set "${want}")" || rc=$?
  if [ "${rc}" = 0 ] && read_patroni_etcd_hosts && [ "${PATRONI_HAVE}" = "${want}" ]; then
    if [ "${out}" = durable ]; then
      ok "Patroni here: etcd3.hosts is the new list for patronictl now and for every start of this container (nothing restarted; the running Patroni drops a removed address within ~300 s)"
    else
      ok "Patroni here: etcd3.hosts is the new list for patronictl now (nothing restarted); this image re-renders the old one on a container restart, until the update recreates the container from .env"
    fi
  elif [ "${rc}" = 5 ]; then
    warn "Patroni here: etcd3.hosts in ${PATRONI_CONF_IN_DB} is the new list for patronictl, but ${PATRONI_OVERRIDE_IN_DB} could not be written — a restart of this container starts from its old list until the update recreates it from .env"
  elif [ "${rc}" = 3 ]; then
    warn "Patroni here: ${PATRONI_UNREAD:-etcd3.hosts in ${PATRONI_CONF_IN_DB} is not a list this tool wrote — left as it is}"
  else
    warn "Patroni here: could not rewrite etcd3.hosts in ${PATRONI_CONF_IN_DB} — the running Patroni follows the live ring anyway; the container takes .env's list when it is next created"
  fi
}
# Only drop: the addresses a caller has just proven gone from the ring (remove-witness).
drop_from_patroni_etcd_hosts() {  # <address>…
  [ $# -gt 0 ] || return 0
  local want a
  read_patroni_etcd_hosts || { info "Patroni here: ${PATRONI_UNREAD}"; return 0; }
  want="${PATRONI_HAVE}"
  for a in "$@"; do [ -z "${a}" ] || want="$(csv_drop_host "${want}" "${a}")"; done
  [ -n "${want}" ] || return 0
  apply_patroni_etcd_hosts "${want}"
}

cmd_sync() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --yes|-y)  ASSUME_YES=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) usage_fail "unknown option '$1' for 'cluster sync'." "It takes only --yes." ;;
    esac
  done
  require_bundle
  require_converted
  steps 4

  step "reconciling config/cluster.yml with the copy the cluster publishes"
  etcd_running || step_fail "the local etcd container is not running" "Cure:  ./okyouin up -d  then run the same command again."
  ensure_manifest

  step "reading the cluster's own record of who is in it, and the live etcd ring"
  # The linearizable read FIRST (etcd_quorum_read): a member list read after it is the committed
  # membership, one read before it may be this member's stale view.
  local quorum="" rows=""
  etcd_quorum_read && quorum=1
  rows="$(etcd_members || true)"
  local want_db="" want_etcd="" want_ring="" a n peer roster_n=0 ring_n=0 ring_ok=1
  while IFS=$'\t' read -r a; do
    [ -n "${a}" ] || continue
    want_db="${want_db:+${want_db},}${a}:5432"; roster_n=$((roster_n + 1))
  done < <(psql_q "SELECT address FROM cluster_nodes WHERE status = 'active' AND address IS NOT NULL ORDER BY name")
  [ -n "${want_db}" ] || step_fail "the node roster came back empty" \
    "This node's database did not answer, so there is nothing authoritative to build from." \
    "Cure: check it is up, then retry:" "  ./okyouin ps" "  ./okyouin cluster status"
  while IFS=$'\t' read -r n peer _ _ _; do
    [ -n "${peer}${n}" ] || continue
    ring_n=$((ring_n + 1))
    a="${peer#*//}"; a="${a%%:*}"
    [ -n "${n}" ] && [ -n "${peer}" ] || ring_ok=""
    want_ring="${want_ring:+${want_ring},}${n}=${peer%%,*}"
  done <<<"${rows}"
  ok "${roster_n} node(s) in the roster"
  # ETCD_HOSTS is RECONCILED, not replaced (reconcile_etcd_hosts): an entry stays while the ring —
  # or the manifest just adopted — proves it, an entry nothing proves is dropped (a removed
  # witness, which every node but the one remove-witness ran on still names), only an endpoint the
  # ring advertises is added. Nothing is decided from a ring that did not answer, or answered
  # without a quorum: its list could be one member's stale view.
  local declared="" cm_rows="" kept_host kept_role
  if [ "${ring_n}" -eq 0 ]; then
    warn "the ring did not answer — ETCD_HOSTS and ETCD_INITIAL_CLUSTER are left as they are"; want_ring=""
  elif [ -z "${quorum}" ]; then
    warn "the etcd ring has no quorum from here (a linearizable read failed) — ETCD_HOSTS and ETCD_INITIAL_CLUSTER are left as they are"
    want_ring=""
  else
    cm_rows="$(cm list 2>/dev/null || true)"
    declared="$(printf '%s\n' "${cm_rows}" | cut -f2)"
    want_etcd="$(reconcile_etcd_hosts "$(getenv ETCD_HOSTS)" "${rows}" "${declared}")"
    ok "${ring_n} etcd member(s) answering, with a quorum"
    # Kept on the manifest's word alone — right for a join in flight, wrong for a member removed by
    # hand, so the run names it and the command that finishes a removal.
    while IFS=$'\t' read -r kept_host kept_role; do
      [ -n "${kept_host}" ] || continue
      warn "kept ${kept_host}: declared in config/cluster.yml but not in the etcd ring"
      case "${kept_role}" in
        witness) info "  if it was removed:  ./okyouin cluster remove-witness --address ${kept_host}" ;;
        *)       info "  if it was removed:  ./okyouin cluster remove-node --address ${kept_host}" ;;
      esac
    done < <(declared_only_hosts "${want_etcd}" "${rows}" "${cm_rows}")
    [ -n "${ring_ok}" ] || { warn "a ring member has no name or peer URL yet — ETCD_INITIAL_CLUSTER is left as it is"; want_ring=""; }
  fi
  local cur_cidr want_cidr; cur_cidr="$(getenv PG_ALLOW_CIDR)"; want_cidr="${cur_cidr}"
  local -a must=()
  while IFS=$'\t' read -r a; do [ -n "${a}" ] && must+=("${a}"); done < <(psql_q "SELECT address FROM cluster_nodes WHERE status = 'active' AND address IS NOT NULL ORDER BY name")
  while IFS=$'\t' read -r _ a r; do [ "${r}" = witness ] || must+=("${a}"); done < <(cm list 2>/dev/null)
  local -a widen_for=()
  for a in ${must[@]+"${must[@]}"}; do
    is_ipv4 "${a}" || continue
    cidr_covers "${a}" "${want_cidr}" && continue
    want_cidr="${want_cidr:+${want_cidr},}${a}/32"; widen_for+=("${a}")
  done

  step "comparing with this node's .env"
  local changes="" key want have
  for key in DB_HOSTS ETCD_HOSTS ETCD_INITIAL_CLUSTER PG_ALLOW_CIDR OKYOUIN_HA; do
    case "${key}" in
      DB_HOSTS) want="${want_db}" ;; ETCD_HOSTS) want="${want_etcd}" ;; ETCD_INITIAL_CLUSTER) want="${want_ring}" ;;
      PG_ALLOW_CIDR) want="${want_cidr}" ;; OKYOUIN_HA) want=1 ;;
    esac
    [ -n "${want}" ] || continue
    have="$(getenv "${key}")"
    [ "${want}" = "${have}" ] && continue
    printf '\n   · %s\n       now:  %s\n       new:  %s\n' "${key}" "${have:-(unset)}" "${want}"
    changes="${changes}${key}=${want}"$'\n'
  done
  # The same list in the config file of the Patroni running here (apply_patroni_etcd_hosts says why
  # a file and not a restart). Only from a ring that proved it, like .env's.
  local patroni_want="" patroni_change=""
  if [ -n "${want_etcd}" ]; then
    if read_patroni_etcd_hosts; then
      patroni_want="$(reconcile_etcd_hosts "${PATRONI_HAVE}" "${rows}" "${declared}")"
      if [ -n "${patroni_want}" ] && [ "${PATRONI_HAVE}" != "${patroni_want}" ]; then
        printf '\n   · %s\n       now:  %s\n       new:  %s\n' \
          "etcd3.hosts of the Patroni running here (${PATRONI_CONF_IN_DB} in okyouin-db)" "${PATRONI_HAVE}" "${patroni_want}"
        patroni_change=1
      fi
      if [ -n "${patroni_want}" ] && [ -n "${PATRONI_READS}" ] && [ "${PATRONI_NEXT}" != "${patroni_want}" ]; then
        printf '\n   · %s\n       now:  %s\n       new:  %s\n' \
          "the list okyouin-db's Patroni starts from after a container restart" "${PATRONI_NEXT:-(unset)}" "${patroni_want}"
        patroni_change=1
      fi
      if [ -n "${patroni_want}" ] && [ -z "${patroni_change}" ] && patroni_needs "${patroni_want}"; then
        printf '\n   · %s\n' "${PATRONI_OVERRIDE_IN_DB} in okyouin-db repeats the container's own list — removed"
        patroni_change=1
      fi
    else
      info "Patroni here: ${PATRONI_UNREAD}"
    fi
  fi
  if [ -z "${changes}" ] && [ -z "${patroni_change}" ]; then
    step "nothing to apply"
    ok "this node already matches what the cluster reports — nothing to do"
    return 0
  fi

  step "applying them to THIS node"
  info "only this node is written (.env, and the running Patroni's config file); no other member is touched, and"
  info "nothing is restarted. PG_ALLOW_CIDR (when it changes) is applied to the running Patroni without a restart."
  confirm "Apply these to this node?" || step_fail "not confirmed — nothing was changed" "Run the same command with --yes off a terminal."
  local line etcd_before etcd_said
  etcd_before="$(getenv ETCD_HOSTS)"
  while IFS= read -r line; do
    [ -n "${line}" ] || continue
    setenv "${line%%=*}" "${line#*=}"
  done <<EOF
${changes}
EOF
  case "${changes}" in *ETCD_HOSTS=*)
    etcd_said="$(csv_change_line "${etcd_before}" "${want_etcd}")"
    ok "ETCD_HOSTS: ${etcd_said:-rewritten as the ring states it}" ;;
  esac
  [ -z "${patroni_change}" ] || apply_patroni_etcd_hosts "${patroni_want}"
  [ -z "${changes}" ] || ok ".env updated"
  if [ ${#widen_for[@]} -gt 0 ]; then
    APPLY_ERR=""
    apply_pg_allow_live "${want_cidr}" "${widen_for[0]}" || step_fail "PG_ALLOW_CIDR could not be applied to the running database: ${APPLY_ERR}" \
      ".env holds the new value. Cure: restart this node's database at a planned moment (on the leader, switch" \
      "over first), then retry the add-node that sent you here:" "  ./okyouin up -d --no-deps postgres api"
    ok "the running pg_hba admits ${widen_for[*]}"
    refresh_api
  fi
}

cmd_manifest_publish() {
  require_bundle; require_converted
  local f="${1:-${MANIFEST}}"
  [ "${f}" != - ] || { f="$(mktemp)"; cat > "${f}"; }
  [ -s "${f}" ] || fail "nothing to publish: ${f} is missing or empty." "Nothing was changed."
  local vout; vout="$(python3 "${CM}" validate --file "${f}" 2>&1)" || fail "${f} does not validate — not published:" "$(indent_block "${vout}")"
  manifest_publish "${f}" || fail "the manifest could not be published: ${PUBLISH_ERR:-etcd did not answer}" \
    "Nothing was changed. Check:  ./okyouin diagnose --ha"
  [ "${f}" = "${MANIFEST}" ] || cp "${f}" "${MANIFEST}"
  printf '✓ published the cluster manifest — every node takes it on its next topology command (%s)\n' "${vout#*valid — }"
}
cmd_manifest_fetch() {
  require_bundle; require_converted
  local tmp rc; tmp="$(mktemp -d)"
  manifest_fetch "${tmp}/m.yml"; rc=$?
  case ${rc} in
    0) cat "${tmp}/m.yml" ;;
    "${MANIFEST_ABSENT_RC}") printf 'No cluster manifest has been published yet (./okyouin cluster manifest-publish).\n' >&2 ;;
    *) printf 'The cluster could not be asked: %s\n' "$(cat "${tmp}/m.yml.err" 2>/dev/null)" >&2 ;;
  esac
  rm -rf "${tmp}"; return ${rc}
}

# =============================================================================
# remove-witness (B-092 HA-16) — port of taranac cmd_remove_witness / classify_ring / forget_departed
# =============================================================================
# A cluster that has grown to three database nodes no longer needs its arbiter: three DB voters hold
# a majority through any single loss. Taking the witness out differs from evicting a node in every
# part: no roster row, no Patroni member (no leader check, nothing to decommission); the safety
# question is the RING's (voters left, and whether the live ones keep a majority); the host keeps
# nothing of the cluster's but its etcd state and the CA key, which `witness-join.sh --leave` there
# deletes. `remove-node` given the witness's name or address hands over to this.
# WHO the witness is — asked of the LIVE ring: the member matched to no roster row (by etcd name or
# by an ACTIVE row's address), unless the manifest declares it a database node (a join that did not
# finish: refused here, with the finish / evict cure).
# THE ORDER: 1 the manifest loses the witness and is PUBLISHED (fatal) · 2 `etcdctl member remove`
# (idempotent) · 3 the departure recorded at /okyouin/departed/<address> (the leader raises
# cluster:departed_witness_running while it still runs) · 4 this node's .env lists lose it (no
# container is recreated: on the leader that would be a failover).
# --for-reinstall (internal: add-witness --reinstall): the voters left must still keep a majority,
# but "the cluster still needs it" does not apply, and no departure is recorded.
# --forget <address>: a removed witness whose host will never run --leave (gone for good): only its
# departure record is deleted, so the leader stops reporting it.
classify_ring() {  # <work dir> <wanted name|address, or ""> → eval-able RW_* lines
  python3 - "$1" "$2" <<'PY'
import os, shlex, sys
from urllib.parse import urlsplit
work, wanted = sys.argv[1], sys.argv[2]
def rows(name, width):
    path = os.path.join(work, name); out = []
    if os.path.exists(path):
        for line in open(path, encoding="utf-8", errors="replace"):
            line = line.rstrip("\n")
            if line.strip():
                out.append((line.split("\t") + [""] * width)[:width])
    return out
def host(url):
    return urlsplit(url if "//" in url else "//" + url).hostname or ""
members = [dict(zip(("id", "name", "peers", "clients", "learner"), r)) for r in rows("members.tsv", 5)]
names = {r[0] for r in rows("names.tsv", 1) if r[0]}
addresses = {r[0] for r in rows("addrs.tsv", 1) if r[0]}
health = {host(e): h == "true" for e, h in rows("health.tsv", 2)}
declared = rows("declared.tsv", 3)
role_by_addr = {a: r for _, a, r in declared if a}
role_by_name = {n: r for n, _, r in declared if n}
for m in members:
    m["host"] = host((m["peers"].split(",") or [""])[0])
    hosts = {host(u) for u in (m["peers"] + "," + m["clients"]).split(",") if u}
    m["alive"] = any(health.get(h) for h in hosts if h)
    m["db"] = bool(m["name"] and m["name"] in names) or m["host"] in addresses
    role = role_by_addr.get(m["host"]) or role_by_name.get(m["name"], "")
    m["unfinished"] = not m["db"] and role in ("primary", "replica")
candidates = [m for m in members if not m["db"] and not m["unfinished"]]
target = None
if wanted:
    hit = [m for m in members if wanted in (m["name"], m["host"])]
    if hit and hit[0]["db"]:
        print("RW_TARGET_IS_DB=%s" % shlex.quote(hit[0]["name"] or hit[0]["host"]))
    if hit and hit[0]["unfinished"]:
        print("RW_TARGET_UNFINISHED=%s" % shlex.quote(hit[0]["name"] or hit[0]["host"]))
        print("RW_TARGET_UNFINISHED_ADDR=%s" % shlex.quote(hit[0]["host"]))
    target = next((m for m in hit if not m["db"] and not m["unfinished"]), None)
elif len(candidates) == 1:
    target = candidates[0]
voters = [m for m in members if m["learner"] != "true"]
after = [m for m in voters if target is None or m is not target]
print("RW_CANDIDATES=%s" % shlex.quote(", ".join("%s (%s)" % (m["name"] or "unnamed", m["host"]) for m in candidates)))
print("RW_CANDIDATE_COUNT=%d" % len(candidates))
print("RW_DB_VOTERS_AFTER=%d" % sum(1 for m in after if m["db"]))
print("RW_VOTERS_AFTER=%d" % len(after))
print("RW_HEALTHY_AFTER=%d" % sum(1 for m in after if m["alive"]))
print("RW_DOWN_AFTER=%s" % shlex.quote(", ".join("%s (%s)" % (m["name"], m["host"]) for m in after if not m["alive"])))
if target is not None:
    print("RW_ID=%s" % shlex.quote(target["id"]))
    print("RW_NAME=%s" % shlex.quote(target["name"]))
    print("RW_ADDR=%s" % shlex.quote(target["host"]))
    print("RW_ALIVE=%d" % (1 if target["alive"] else 0))
in_ring = {m["host"] for m in members}
stale = [a for _, a, _ in rows("witnesses.tsv", 3) if a and a not in in_ring]
print("RW_MANIFEST_STALE=%s" % shlex.quote(" ".join(stale)))
PY
}
# Drop every element of a comma list that names <address> (host:port or name=url).
csv_drop_host() {  # <csv> <address>
  printf '%s' "$1" | tr ',' '\n' | grep -vE "(^|=|//)$(printf '%s' "$2" | sed 's/[.]/\\./g'):[0-9]+$" | paste -sd, - || true
}
DEPARTED_PREFIX="/okyouin/departed/"
forget_departed() {  # <address>
  local addr="$1" rec
  [ -n "${addr}" ] || usage_fail "--forget needs the removed witness's address." "  ./okyouin cluster remove-witness --forget <address>"
  require_bundle; require_converted
  etcd_running || fail "the local etcd container is not running, so the record cannot be deleted." \
    "Nothing was changed. Cure:  ./okyouin up -d  then run the same command again."
  if etcd_members 2>/dev/null | cut -f2 | grep -qE "//${addr//./\\.}:[0-9]+"; then
    fail "${addr} is a member of the etcd ring — it is not a departed witness. Nothing was changed." \
      "To take the witness out of the cluster:  ./okyouin cluster remove-witness --address ${addr}"
  fi
  rec="$(etcdctl get --print-value-only "${DEPARTED_PREFIX}${addr}" 2>/dev/null)"
  if [ -z "${rec}" ]; then printf '✓ no departure is recorded for %s — nothing to forget\n' "${addr}"; return 0; fi
  etcdctl del "${DEPARTED_PREFIX}${addr}" >/dev/null 2>&1 || fail "etcd did not take the delete of ${DEPARTED_PREFIX}${addr}." \
    "Cure: check the ring (./okyouin cluster status), then run the same command again."
  printf '✓ forgot the removed witness %s — the leader stops reporting it within a minute\n' "${addr}"
  printf '  If that machine ever runs as a witness again, the ring turns it away; the cure there is still\n      ./witness-join.sh --leave\n'
}
# The rest of a removal this node cannot do itself (taranac 5d76f4b85): every database node keeps
# the ring in its OWN .env, and this command writes only this node's — there is no channel to
# another node's .env, on purpose. So the run names each of them and the one command that brings it
# up to date (cluster sync: the live ring, only that node's .env and Patroni file, no restart).
other_nodes_sync_note() {  # <removed address>
  local gone="$1" self rows name addr
  self="$(getenv NODE_ADDRESS)"
  rows="$(psql_q "SELECT name, address FROM cluster_nodes WHERE status = 'active' AND address IS NOT NULL ORDER BY name" || true)"
  printf '%s\n' "" \
    "  The OTHER database nodes still name ${gone} in their own .env (ETCD_HOSTS /" \
    "  ETCD_INITIAL_CLUSTER) — this command writes only this node's. On each of them, in its" \
    "  bundle directory (it writes only that node's .env and Patroni file, and restarts nothing):"
  if [ -n "${rows}" ]; then
    while IFS=$'\t' read -r name addr; do
      [ -n "${addr}" ] && [ "${addr}" != "${self}" ] || continue
      printf '%s\n' "      on ${name} (${addr}):  ./okyouin cluster sync --yes"
    done <<<"${rows}"
  else
    printf '%s\n' "      on every other database node:  ./okyouin cluster sync --yes"
  fi
  printf '%s\n' \
    "  Patroni follows the live ring, so a mention of ${gone} in its log or in patronictl's" \
    "  output until then is harmless." ""
}

cmd_remove_witness() {
  local wanted="" reinstall="" forget="" forgetting=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --address|--node|--name) need_value "$@"; wanted="${2:-}"; shift 2 ;;
      --forget)       forgetting=1; forget="${2:-}"; shift
                      case "${forget}" in -*) forget="" ;; *) [ $# -gt 0 ] && shift ;; esac ;;
      --yes|-y)       ASSUME_YES=1; shift ;;
      --for-reinstall) reinstall=1; shift ;;
      -h|--help)      usage; exit 0 ;;
      *) usage_fail "unknown option '$1' for 'cluster remove-witness'." "Run  ./okyouin cluster --help." ;;
    esac
  done
  if [ -n "${forgetting}" ]; then forget_departed "${forget}"; return 0; fi
  require_bundle
  require_converted
  topology_lock remove-witness
  steps 6

  # ── 1 ──
  step "asking the LIVE etcd ring which member is the witness"
  etcd_running || step_fail "the local etcd container is not running, so the ring cannot be read" \
    "Which member is the witness, and whether the cluster can do without it, are questions only the live" \
    "ring answers. Nothing was changed. Cure:  ./okyouin up -d  then  ./okyouin cluster status"
  ensure_manifest
  local work; work="$(mktemp -d)"
  etcd_members 2>/dev/null | awk -F'\t' '{ print $5 "\t" $1 "\t" $2 "\t" $3 "\t" $4 }' > "${work}/members.tsv" || true
  [ -s "${work}/members.tsv" ] || { rm -rf "${work}"; step_fail "the etcd ring did not list its members" \
    "Nothing was changed. Cure: check the local etcd, then retry:" "  ./okyouin ps" "  ./okyouin logs --tail 50 etcd"; }
  psql_q "select name from cluster_nodes order by name" > "${work}/names.tsv" || true
  psql_q "select address from cluster_nodes where status = 'active' and address is not null order by address" > "${work}/addrs.tsv" || true
  [ -s "${work}/names.tsv" ] || { rm -rf "${work}"; step_fail "the node roster could not be read from this node's database" \
    "Without it a database node cannot be told from the witness — removing the wrong member would cost the" \
    "cluster a database node's vote. Nothing was changed. Cure: check the local database answers, then retry:" \
    "  ./okyouin ps"; }
  etcd_health > "${work}/health.tsv" 2>/dev/null || true
  cm list --role witness > "${work}/witnesses.tsv" 2>/dev/null || : > "${work}/witnesses.tsv"
  cm list > "${work}/declared.tsv" 2>/dev/null || : > "${work}/declared.tsv"
  RW_ID=""; RW_NAME=""; RW_ADDR=""; RW_ALIVE=0; RW_TARGET_IS_DB=""; RW_MANIFEST_STALE=""
  RW_TARGET_UNFINISHED=""; RW_TARGET_UNFINISHED_ADDR=""; RW_CANDIDATES=""; RW_CANDIDATE_COUNT=0
  RW_DB_VOTERS_AFTER=0; RW_VOTERS_AFTER=0; RW_HEALTHY_AFTER=0; RW_DOWN_AFTER=""
  local verdict; verdict="$(classify_ring "${work}" "${wanted}")" || { rm -rf "${work}"; step_fail \
    "the ring could not be classified" "Nothing was changed. Cure:  ./okyouin cluster status"; }
  rm -rf "${work}"
  eval "${verdict}"

  if [ -n "${RW_TARGET_IS_DB}" ]; then
    step_fail "'${wanted}' is a DATABASE node (${RW_TARGET_IS_DB}), not the witness" \
      "The witness is the ring member with no row in the node roster; this one has one. Nothing was changed." \
      "To take a database node out of the cluster:" "  ./okyouin cluster remove-node --node ${RW_TARGET_IS_DB}"
  fi
  if [ -n "${RW_TARGET_UNFINISHED}" ]; then
    local -a fin=()
    if patroni_member_replicating "${RW_TARGET_UNFINISHED}"; then
      fin=("Patroni reports it replicating: finish its join — on ${RW_TARGET_UNFINISHED_ADDR} its api registers the roster row when it starts:"
           "  ./okyouin up -d" "or take it out — here:" "  ./okyouin cluster remove-node --address ${RW_TARGET_UNFINISHED_ADDR}")
    else
      fin=("Patroni does not report it replicating, so there is no join to finish there. Take it out — here:"
           "  ./okyouin cluster remove-node --address ${RW_TARGET_UNFINISHED_ADDR}")
    fi
    step_fail "'${wanted}' is a DATABASE node whose join did not finish (${RW_TARGET_UNFINISHED}), not the witness" \
      "config/cluster.yml declares it a database node; it is in the ring and has no roster row. Nothing was changed." \
      "${fin[@]}"
  fi
  if [ -z "${RW_ID}" ]; then
    if [ "${RW_CANDIDATE_COUNT:-0}" -gt 1 ] && [ -z "${wanted}" ]; then
      step_fail "the ring holds more than one member with no roster row: ${RW_CANDIDATES}" \
        "Only one of them can be the witness; the others are leftovers of a database node whose roster row is" \
        "gone. Nothing was changed. Say which one to remove:" \
        "  ./okyouin cluster remove-witness --address <one of the addresses above>"
    fi
    # Nothing in the ring to remove: a manifest that still declares a witness is the leftover of an
    # earlier run that stopped after the ring had changed, or of a removal by hand. Cleaned up under
    # the same publish-first rule.
    local stale_addr cleaned=""
    if [ -n "${RW_MANIFEST_STALE}" ]; then
      manifest_snapshot
      for stale_addr in ${RW_MANIFEST_STALE}; do
        cm remove-node --address "${stale_addr}" >/dev/null 2>&1 && cleaned="${cleaned:+${cleaned}, }${stale_addr}"
      done
      publish_or_stop "the manifest clean-up"
    fi
    if [ -n "${wanted}" ]; then ok "'${wanted}' is not a member of the etcd ring — it has already been removed"
    else ok "the etcd ring holds no witness — there is nothing to remove"; fi
    [ -z "${cleaned}" ] || ok "config/cluster.yml no longer declares ${cleaned} (it was still listed there), and the cluster's copy says so too"
    local key have want envdrop=""
    for stale_addr in ${RW_MANIFEST_STALE} ${wanted}; do
      for key in ETCD_HOSTS ETCD_INITIAL_CLUSTER; do
        have="$(getenv "${key}")"; want="$(csv_drop_host "${have}" "${stale_addr}")"
        [ -n "${want}" ] && [ "${want}" != "${have}" ] || continue
        setenv "${key}" "${want}"; envdrop="${envdrop:+${envdrop}, }${key}"
      done
    done
    [ -z "${envdrop}" ] || ok "this node's ${envdrop} no longer name it (no container was recreated)"
    hdr "Nothing left to do on this cluster."
    printf '%s\n' "" "  If that host still runs the witness, on THAT host:" "      ./witness-join.sh --leave" ""
    exit 0
  fi
  ok "the witness is '${RW_NAME:-unnamed}' (${RW_ADDR}) — the ring member with no roster row"
  if [ "${RW_ALIVE}" = 1 ]; then info "it answers its health check right now"
  else info "it does NOT answer its health check (down, or unreachable from here)"; fi

  # ── 2 ──
  step "checking that the cluster is safe without it"
  local majority=$(( RW_VOTERS_AFTER / 2 + 1 ))
  info "after removal: ${RW_VOTERS_AFTER} voting member(s), ${RW_DB_VOTERS_AFTER} of them database nodes; ${RW_HEALTHY_AFTER} answer"
  if [ -z "${reinstall}" ]; then
    if [ "${RW_DB_VOTERS_AFTER}" -le 1 ]; then
      step_fail "this cluster has ONE database node — the witness is half of its quorum" \
        "With one database node there is nothing to fail over to, and a one-node ring without its witness has" \
        "no HA at all. Nothing was changed. If the goal is a single server again, convert this node back to" \
        "standalone — it keeps the data in place, and the witness then has nothing to arbitrate:" \
        "  ./ha-deconvert.sh"
    fi
    if [ "${RW_DB_VOTERS_AFTER}" -lt 3 ]; then
      step_fail "a 2-node cluster needs its witness: add a third database node first (./okyouin cluster add-node --address …)" \
        "Two voters cannot outvote each other: on a partition neither side holds a majority, so neither may" \
        "become the primary and failover stops. Nothing was changed. With a third database node the ring keeps" \
        "a majority through any single loss, and the witness can then be removed:" \
        "  ./okyouin cluster add-node --address <the third node's address>"
    fi
  fi
  if [ "${RW_HEALTHY_AFTER}" -lt "${majority}" ]; then
    step_fail "only ${RW_HEALTHY_AFTER} of the ${RW_VOTERS_AFTER} voters left would answer — the majority is ${majority}" \
      "Not answering now: ${RW_DOWN_AFTER:-unknown}" \
      "Removing the witness now would leave a ring that cannot elect a leader, and the cluster would stop" \
      "accepting writes. Nothing was changed. Cure: bring those members back first, then retry:" \
      "  ./okyouin cluster status"
  fi
  ok "${RW_VOTERS_AFTER} voters remain, ${RW_HEALTHY_AFTER} of them answering — at least the majority of ${majority}"

  # ── 3 ──
  step "the plan"
  printf '%s\n' \
    "     · config/cluster.yml stops declaring ${RW_NAME:-the witness} (${RW_ADDR}), and the cluster's copy too" \
    "     · ${RW_NAME:-the witness} leaves the etcd ring (etcdctl member remove)" \
    "     · this node's .env stops naming it in ETCD_HOSTS / ETCD_INITIAL_CLUSTER (no container is restarted)"
  confirm "Remove the witness ${RW_NAME:-} (${RW_ADDR}) from the cluster?" || step_fail "not confirmed — nothing was changed" \
    "Off a terminal, confirm up front:  ./okyouin cluster remove-witness${wanted:+ --address ${wanted}} --yes"
  ok "confirmed"

  # ── 4 ──
  step "recording the removal in config/cluster.yml and publishing it first"
  manifest_snapshot
  local declared="" a _n _r
  for a in "${RW_ADDR}" ${RW_MANIFEST_STALE}; do
    cm remove-node --address "${a}" >/dev/null 2>&1 && declared="${declared:+${declared}, }${a}"
  done
  # Any other witness the file still declares is a leftover too: a cluster has one.
  while IFS=$'\t' read -r _n a _r; do
    [ -n "${a}" ] || continue
    cm remove-node --address "${a}" >/dev/null 2>&1 && declared="${declared:+${declared}, }${a}"
  done < <(cm list --role witness 2>/dev/null)
  if [ -n "${declared}" ]; then ok "config/cluster.yml no longer declares ${declared}"
  else ok "config/cluster.yml did not declare it — nothing to change there"; fi
  publish_or_stop "the removal"

  # ── 5 ──
  step "removing ${RW_NAME:-the witness} from the etcd ring"
  local out ring_now=""
  # No list proves an absence (taranac 05c7f09e1, 64c70766b): "not in the ring" is read only from a
  # member list taken after a quorum read; a failed or empty one changes nothing.
  etcd_quorum_read && ring_now="$(etcd_members)" && [ -n "${ring_now}" ] \
    || step_fail "the etcd ring could not be read with a quorum from here" \
      "The manifest is already published without it; the ring is unchanged. Once etcd answers, the same command picks up:" \
      "  ./okyouin cluster remove-witness --address ${RW_ADDR}"
  if printf '%s\n' "${ring_now}" | cut -f5 | grep -qx "${RW_ID}"; then
    out="$(etcdctl member remove "${RW_ID}" 2>&1)" || step_fail "etcdctl member remove ${RW_ID} failed" \
      "$(indent_block "${out}")" \
      "The manifest is already published without it; the ring is unchanged. The same command picks up from here:" \
      "  ./okyouin cluster remove-witness --address ${RW_ADDR}"
    ok "${out:-removed}"
  else
    ok "it is no longer in the ring — removed by an earlier run"
  fi
  if etcd_members | cut -f5 | grep -qx "${RW_ID}"; then
    step_fail "the ring still lists ${RW_NAME:-the witness} after member remove" \
      "Cure: inspect it, then run the same command again:" "  ./okyouin diagnose --ha"
  fi
  # Its version record (the updater's, HA-17) would otherwise outlive the member.
  [ -z "${RW_NAME}" ] || etcdctl del "/okyouin/update/members/${RW_NAME}" >/dev/null 2>&1 || true
  local note_departed=""
  if [ -z "${reinstall}" ]; then
    if etcdctl put "${DEPARTED_PREFIX}${RW_ADDR}" "address=${RW_ADDR};name=${RW_NAME};at=$(date -u +%Y-%m-%dT%H:%M:%SZ);alive=${RW_ALIVE}" >/dev/null 2>&1; then
      if [ "${RW_ALIVE}" = 1 ]; then ok "recorded the departure — the leader reports ${RW_ADDR} until that host runs --leave"
      else ok "recorded the departure (it was not running)"; fi
    else
      note_departed=1
      warn "could not record the departure in etcd — the leader cannot watch ${RW_ADDR} for a witness that keeps"
      info "running, so make sure the command below is run on that host"
    fi
  fi

  # ── 6 ──
  step "taking it out of this node's bootstrap lists"
  local key have want changed=""
  for key in ETCD_HOSTS ETCD_INITIAL_CLUSTER; do
    have="$(getenv "${key}")"; want="$(csv_drop_host "${have}" "${RW_ADDR}")"
    [ -n "${want}" ] && [ "${want}" != "${have}" ] || continue
    setenv "${key}" "${want}"; changed="${changed:+${changed}, }${key}"
  done
  if [ -n "${changed}" ]; then ok "${changed} no longer name ${RW_ADDR} (no container was recreated — read at the next planned restart)"
  else ok "this node's .env did not name it — nothing to change"; fi
  # …and this node's running Patroni config (taranac 7b3ce9bd7): proven gone from the ring above.
  drop_from_patroni_etcd_hosts "${RW_ADDR}"

  if [ -n "${reinstall}" ]; then ok "${RW_NAME:-the witness} is out of the ring, ready to be added again"; return 0; fi
  hdr "${RW_NAME:-The witness} (${RW_ADDR}) is out of the cluster."
  if [ "${RW_ALIVE}" = 1 ] || [ -n "${note_departed}" ]; then
    printf '%s\n' "" "  One command remains, on THAT host (${RW_ADDR}), in its bundle directory:" "" \
      "      ./witness-join.sh --leave" "" \
      "  Until then its etcd keeps restarting and being turned away. It has no vote, so the cluster is not at" \
      "  risk; the leader reports it (cluster status, and an alert) until that command has run. If that machine" \
      "  is gone for good, on any database node:" \
      "      ./okyouin cluster remove-witness --forget ${RW_ADDR}" ""
  else
    printf '%s\n' "" "  It was not answering, so there is nothing to do on that host. If it ever comes back up, the leader" \
      "  reports it, and the cure is the same one command there:" "      ./witness-join.sh --leave" ""
  fi
  other_nodes_sync_note "${RW_ADDR}"
  ca_key_left_hint \
    "That host keeps a copy of the cluster's etcd CA key until --leave deletes it there." \
    "If --leave cannot run there, or the machine may have been copied, replace the CA —" \
    "on a database node (nothing restarts):"
}

# Internal: the manifest half of an eviction (cluster-remove.sh), under the rule every topology
# command follows — the cluster's copy taken, edited, PUBLISHED before the eviction acts.
# Exit 0 = published (or nothing to remove), 1 = stopped, said why (nothing changed).
cmd_manifest_remove() {
  local name="" address=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --name)    need_value "$@"; name="${2:-}"; shift 2 ;;
      --address) need_value "$@"; address="${2:-}"; shift 2 ;;
      *) usage_fail "unknown option '$1' for manifest-remove." ;;
    esac
  done
  require_bundle; require_converted
  STEP_TOTAL=1; STEP_NO=1; STEP_NAME="updating the cluster manifest"
  etcd_running || step_fail "the local etcd container is not running, so the cluster's copy of config/cluster.yml cannot be updated" \
    "Nothing was changed. Cure:  ./okyouin up -d  then run the same command again."
  ensure_manifest
  manifest_snapshot
  if { [ -n "${name}" ] && cm remove-node --name "${name}" >/dev/null 2>&1; } \
     || { [ -n "${address}" ] && cm remove-node --address "${address}" >/dev/null 2>&1; }; then
    ok "removed from config/cluster.yml"
    publish_or_stop "the eviction"
  else
    manifest_commit
    ok "'${name:-${address}}' was not in config/cluster.yml — nothing to change there"
  fi
}

# =============================================================================
# reinit — rebuild ONE member's database copy from the leader (taranac cmd_reinit, develop
# a0c79b495: 77ce57687, 9f882bb5a, 1c21ec068, 485927526, 215b2acc4)
# =============================================================================
# The cure for a replica that can never catch up by streaming — above all one that asks
# the leader for WAL the leader has already recycled ("requested WAL segment … has already
# been removed": diagnose --ha's [WAL-REMOVED]). Found on taranac's stand: a former primary,
# rewound after a failover under heavy writes, needed WAL from one checkpoint before the
# fork and sat `starting` for good. Patroni has the operation (`patronictl reinit`: it stops
# that member's Postgres, wipes its data directory and clones it again from the leader, the
# way it first joined); `add-node --reinstall` — the only rebuild there was — takes the
# whole machine out of the ring and the roster to do the same to the data.
#
# Patroni does the work and refuses the two cases that must never happen: the leader and a
# cluster without one. This command refuses them first, in words, and adds what Patroni
# does not:
#   · an explicit --confirm WIPE-REPLICA — the member's data directory is deleted;
#   · a refusal for a member already streaming on the leader's timeline (nothing to cure:
#     rebuilding it only costs a spare for the length of a clone), unless --even-if-streaming;
#   · the observable outcome: it waits until Patroni has the member streaming on the
#     leader's timeline, and says so — or says where it stands when the wait runs out.
# It runs on any database node: patronictl finds the member's own Patroni through the DCS.
# It changes no topology (ring, roster, manifest, .env), so it takes no topology lock.
REINIT_CONFIRM_WORD="WIPE-REPLICA"
REINIT_POLL_S="${OKYOUIN_REINIT_POLL_S:-3}"

# One member of Patroni's GET /cluster, as `scope|leader|leader_tl|state|role|timeline|host|api_url|leader_host`
# (empty fields when absent); exit 1 when /cluster did not answer, 3 when the member is not
# listed (the names Patroni lists are printed instead).
reinit_member_facts() {  # <member>
  local raw
  raw="$(patroni_json)" || return 1
  [ -n "${raw}" ] || return 1
  printf '%s' "${raw}" | MEMBER="$1" python3 -c 'import json, os, sys
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(1)
members = d.get("members") or []
lead = next((m for m in members if m.get("role") in ("leader", "standby_leader")), {})
want = os.environ["MEMBER"]
me = next((m for m in members if m.get("name") == want), None)
if me is None:
    print(" ".join(m.get("name", "?") for m in members))
    raise SystemExit(3)
cell = lambda v: "" if v is None else str(v)
print("|".join(cell(v) for v in (d.get("scope"), lead.get("name"), lead.get("timeline"),
                                 me.get("state"), me.get("role"), me.get("timeline"), me.get("host"),
                                 me.get("api_url"), lead.get("host"))))' 2>/dev/null
}

# The member's replication slot on the leader. Over the leader's 5432 as the app role (the
# cluster's superuser), the password in the environment only (`docker exec -e PGPASSWORD`,
# never on a command line). The slot is named as Patroni names it — the member name
# lowercased, `-` and `.` as `_` (the only characters a name may have here).
reinit_slot_sql() {  # <leader host> <sql>
  PGPASSWORD="$(getenv POSTGRES_PASSWORD)" docker exec -e PGPASSWORD okyouin-db \
    psql -h "$1" -U "$(getenv POSTGRES_USER | grep . || echo okyouin)" -d postgres -tAqX -c "$2" 2>/dev/null
}
reinit_slot_name() { printf '%s' "$1" | tr 'A-Z.-' 'a-z__'; }

# The member's slot on the leader, when it is invalidated: `lost` (or `unreserved` while in use)
# retains no WAL for the member, and cluster:slot_invalid stays open — and Postgres keeps such a
# physical slot USABLE, so a member streaming through it never frees it. Dropped here, Patroni on
# the leader creates it again, fresh, within a loop. A slot in use cannot be dropped: its WAL
# sender on the leader is ended first (pg_terminate_backend waits up to 5 s for it to go); the
# member reconnects by itself (no restart of anything) — after its retry interval, by which time
# the slot is gone. 0 = dropped (or nothing to do), 1 = it could not be dropped (the cure printed).
reinit_repair_slot() {  # <member> <leader> <leader host>
  local member="$1" leader="$2" leader_host="$3" slot state _try
  slot="$(reinit_slot_name "${member}")"
  [ -n "${leader_host}" ] || return 0
  state="$(reinit_slot_sql "${leader_host}" "select wal_status from pg_replication_slots where slot_name = '${slot}'")"
  case "${state}" in lost|unreserved) ;; *) return 0 ;; esac
  warn "${member}'s slot on ${leader} (${slot}) is invalidated (${state}): it holds no WAL for ${member}, and"
  info "cluster:slot_invalid stays open. Dropping it now — Patroni creates it again, fresh:"
  info "  · ending its WAL sender on ${leader} (${member} reconnects by itself), then dropping the slot"
  for _try in 1 2 3 4 5; do
    reinit_slot_sql "${leader_host}" \
      "select pg_terminate_backend(active_pid, 5000) from pg_replication_slots where slot_name = '${slot}' and active_pid is not null" >/dev/null
    reinit_slot_sql "${leader_host}" "select pg_drop_replication_slot('${slot}')" >/dev/null && {
      ok "its slot on ${leader} (${slot}) dropped; Patroni creates it again within ~10 s (./okyouin cluster status shows the alarm clear)"
      return 0
    }
    sleep 1
  done
  warn "its slot on ${leader} (${slot}) could not be dropped (${member} reconnected first each time). Nothing else was changed."
  info "Run this again on any database node — with ${member} streaming it only repairs the slot, it rebuilds nothing:"
  info "  ./okyouin cluster reinit ${member}"
  return 1
}

# When the member's Postgres last started, from its own Patroni (GET <api_url>, unauthenticated);
# "" when it cannot be read. What tells a rebuilt member from the one that was asked to rebuild.
reinit_started_at() {  # <api_url>
  [ -n "$1" ] || return 0
  curl -fsS --max-time 5 "$1" 2>/dev/null | python3 -c 'import json, sys
try:
    print(json.load(sys.stdin).get("postmaster_start_time") or "")
except Exception:
    pass' 2>/dev/null || true
}

cmd_reinit() {
  local member="" confirm="" wait_s=1800 even_if_streaming=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --confirm)           need_value "$@"; confirm="${2:-}"; shift 2 ;;
      --wait-seconds)      need_value "$@"; wait_s="${2:-}"; shift 2 ;;
      --even-if-streaming) even_if_streaming=1; shift ;;
      # Accepted like on every other verb (S8c-02). reinit asks nothing: the --confirm word is its only guard,
      # and --yes never stands in for it.
      --yes|-y)            shift ;;
      -h|--help)           usage; exit 0 ;;
      -*) usage_fail "unknown option '$1' for 'cluster reinit'." \
            "It takes: <member> [--confirm ${REINIT_CONFIRM_WORD}] [--wait-seconds N] [--even-if-streaming] [--yes]." ;;
      *)
        [ -z "${member}" ] || usage_fail "'cluster reinit' rebuilds one member at a time; it was given '${member}' and '$1'." \
          "Run it once per member, each after the one before streams again."
        member="$1"; shift ;;
    esac
  done
  [ -n "${member}" ] || fail "which member? 'cluster reinit' needs the member's name, as Patroni lists it." \
    "The NAME column of:  ./okyouin cluster status" \
    "then:  ./okyouin cluster reinit <member>"
  printf '%s' "${member}" | grep -qE '^[A-Za-z0-9._-]+$' || fail \
    "'${member}' is not a member name (letters, digits, '.', '_' and '-' only)." \
    "The NAME column of:  ./okyouin cluster status"
  case "${wait_s}" in ''|*[!0-9]*) fail "--wait-seconds takes a number of seconds, not '${wait_s}'." ;; esac
  require_bundle
  require_converted
  need_cmd curl curl

  steps 3
  step "reading the cluster from Patroni on this node"
  db_running || step_fail \
    "this node's database container (okyouin-db) is not running, and patronictl runs inside it" \
    "Nothing was changed. Run the same command on another database node (any one will do):" \
    "  ./okyouin cluster reinit ${member}"
  local facts rc=0
  facts="$(reinit_member_facts "${member}")" || rc=$?
  case "${rc}" in
    0) ;;
    3) step_fail "Patroni lists no member named '${member}'" \
         "Nothing was changed. The members it lists: ${facts:-none}." \
         "A machine that is not a member at all is added, not rebuilt:  ./okyouin cluster add-node --address <address>" ;;
    *) step_fail "this node's Patroni did not answer GET /cluster on 127.0.0.1:8008" \
         "Nothing was changed. Find out why on this node, or run the command on another database node:" \
         "  ./okyouin diagnose --ha" ;;
  esac
  local scope leader leader_tl state tl host api_url leader_host
  IFS='|' read -r scope leader leader_tl state _ tl host api_url leader_host <<<"${facts}"
  [ -n "${scope}" ] || scope="$(getenv OKYOUIN_CLUSTER_NAME)"
  [ -n "${leader}" ] || step_fail "the cluster has no leader right now, so there is nothing to clone '${member}' from" \
    "Nothing was changed. A failover may be in progress; look again in a minute:" \
    "  ./okyouin cluster status"
  [ "${member}" != "${leader}" ] || step_fail "'${member}' is the leader — its database IS the cluster's, there is nothing to rebuild it from" \
    "Nothing was changed. To rebuild this machine's copy, hand the leadership over first, then rebuild it:" \
    "  ./okyouin cluster switchover --to <replica>" \
    "  ./okyouin cluster reinit ${member}"
  ok "leader: ${leader}, timeline ${leader_tl:-?}; ${member}${host:+ (${host})}: ${state:-?}, timeline ${tl:-none reported}"

  if [ "${state}" = streaming ] && [ -n "${tl}" ] && [ "${tl}" = "${leader_tl}" ] && [ -z "${even_if_streaming}" ]; then
    # A streaming member through an invalidated slot is cured by dropping the slot alone (no
    # rebuild, no confirmation: nothing is deleted but a slot that retains nothing).
    local slot_now=""
    [ -n "${leader_host}" ] && slot_now="$(reinit_slot_sql "${leader_host}" \
      "select wal_status from pg_replication_slots where slot_name = '$(reinit_slot_name "${member}")'")"
    case "${slot_now}" in
      lost|unreserved)
        step "${member} streams on the leader's timeline — only its slot needs repair (no rebuild)"
        reinit_repair_slot "${member}" "${leader}" "${leader_host}" || exit 1
        echo
        return 0 ;;
    esac
    fail "${member} streams on the leader's timeline: there is nothing to cure. Nothing was changed." \
      "Rebuilding it only takes a spare away for as long as the clone runs. If you mean it anyway:" \
      "  ./okyouin cluster reinit ${member} --even-if-streaming --confirm ${REINIT_CONFIRM_WORD}"
  fi

  # Done is "streaming on the leader's timeline" AFTER the rebuild, not before it: right after
  # patronictl returns, Patroni's record still shows the member as it was — on taranac's stand
  # it read `streaming` for the first poll and a healthy member's rebuild was "done" in 1.5 s.
  # So the member must first be seen out of streaming, or its Postgres seen restarted.
  local left="" started_before=""
  if [ "${state}" = "creating replica" ]; then
    left=1
    step "Patroni is already cloning ${member} — waiting for that clone instead of starting another"
  else
    echo
    info "Rebuild ${member}'s database copy from the leader ${leader}:"
    info "  · ${member}'s database directory is DELETED, and cloned again from ${leader} (pg_basebackup),"
    info "    the way it first joined. What it holds that the leader does not is lost — on a replica, nothing."
    info "  · ${leader} and every other member are untouched; writes and sign-ins continue."
    info "  · Until the clone streams, ${member} is no spare. The clone takes as long as copying the"
    info "    database over the network does."
    if [ "${confirm}" != "${REINIT_CONFIRM_WORD}" ]; then
      fail "this deletes ${member}'s database copy, and needs that said explicitly. Nothing was changed." \
        "If that is what you want, re-run exactly as:" \
        "  ./okyouin cluster reinit ${member} --confirm ${REINIT_CONFIRM_WORD}${even_if_streaming:+ --even-if-streaming}"
    fi

    [ "${state}" = streaming ] || left=1
    started_before="$(reinit_started_at "${api_url}")"
    # The member's slot on the leader holds WAL only for the copy this rebuild deletes, from
    # wherever that copy stopped. Kept, it goes on pinning that WAL through the whole clone, and
    # past max_slot_wal_keep_size it is invalidated (`lost`) — and Postgres keeps an invalidated
    # physical slot USABLE: the rebuilt member then streams through a slot that retains no WAL
    # for it, and cluster:slot_invalid stays open (both seen on taranac's stand). So a member
    # that is not streaming has its slot dropped now (it is idle, bar the stuck member's
    # few-millisecond retries — hence the retries), and Patroni creates it again, fresh.
    local slot slot_state="" _try
    slot="$(reinit_slot_name "${member}")"
    if [ "${state}" != streaming ] && [ -n "${leader_host}" ]; then
      slot_state="$(reinit_slot_sql "${leader_host}" \
        "select wal_status || '|' || active from pg_replication_slots where slot_name = '${slot}'")"
    fi
    if [ -n "${slot_state}" ]; then
      for _try in 1 2 3 4 5; do
        reinit_slot_sql "${leader_host}" "select pg_drop_replication_slot('${slot}')" >/dev/null && { slot_state=dropped; break; }
        sleep 1
      done
      if [ "${slot_state}" = dropped ]; then
        ok "its slot on ${leader} (${slot}) held WAL only for the copy being deleted — dropped; Patroni creates it fresh"
      else
        warn "its slot on ${leader} (${slot}) could not be dropped now (${slot_state}) — the end of this run checks it again"
      fi
    fi
    step "asking Patroni to rebuild ${member} from ${leader}"
    local out
    out="$(docker exec okyouin-db patronictl -c /tmp/patroni.yml reinit "${scope}" "${member}" --force 2>&1)"
    rc=$?
    if [ "${rc}" -ne 0 ] || ! printf '%s' "${out}" | grep -q '^Success:'; then
      step_fail "Patroni did not start the rebuild (exit ${rc})" \
        "It said:" "$(printf '%s\n' "${out}" | tail -5 | sed 's/^/  | /')" \
        "Nothing was wiped unless Patroni says so above. Look at the member, then retry:" \
        "  ./okyouin cluster status" \
        "  ./okyouin cluster reinit ${member} --confirm ${REINIT_CONFIRM_WORD}${even_if_streaming:+ --even-if-streaming}"
    fi
    ok "$(printf '%s\n' "${out}" | grep '^Success:' | head -1)"
    step "waiting for ${member} to stream on the leader's timeline (up to ${wait_s}s)"
  fi

  local deadline=$((SECONDS + wait_s)) last="" now_state="" started_now=""
  while :; do
    if facts="$(reinit_member_facts "${member}")"; then
      IFS='|' read -r scope leader leader_tl state _ tl host api_url leader_host <<<"${facts}"
      now_state="${state:-?}${tl:+ on timeline ${tl}}"
      [ "${now_state}" = "${last}" ] || { info "Patroni: ${member} ${now_state}"; last="${now_state}"; }
      [ "${state}" = streaming ] || left=1
      if [ -z "${left}" ] && [ -n "${started_before}" ] && [ "${state}" = streaming ]; then
        started_now="$(reinit_started_at "${api_url}")"
        [ -n "${started_now}" ] && [ "${started_now}" != "${started_before}" ] && left=1
      fi
      if [ -n "${left}" ] && [ "${state}" = streaming ] && [ -n "${leader_tl}" ] && [ "${tl}" = "${leader_tl}" ]; then
        ok "${member} streams on timeline ${tl}, the leader's (${leader})"
        # The slot it streams through must hold WAL for it — repaired here when it does not.
        reinit_repair_slot "${member}" "${leader}" "${leader_host}" || { echo; return 1; }
        echo
        return 0
      fi
    fi
    if [ "${SECONDS}" -ge "${deadline}" ]; then
      step_fail "${member} does not stream on the leader's timeline after ${wait_s}s (Patroni: ${last:-no answer})" \
        "The rebuild goes on without this command — a large database takes longer. Watch it:" \
        "  ./okyouin cluster status" \
        "If it ends up 'starting' again instead, read why on ${member}:" \
        "  ./okyouin diagnose --ha"
    fi
    sleep "${REINIT_POLL_S}"
  done
}

usage() {
  cat <<'USAGE'
cluster-wizard.sh — the HA setup wizard of an OkYouIn database node (through ./okyouin cluster <verb>).
Every prompt has a parameter; with --yes (or off a terminal) nothing is asked.

  init          Declare the cluster on this standalone server and prepare the conversion.
                --address ADDR        THIS node's address on the cluster interconnect
                --witness ADDR[=NAME] the 3rd etcd voter, on a separate host (default name: witness)
                --node ADDR[=NAME]    another database node (repeatable; at least one)
                --cluster NAME        cluster name (default okyouin, identical on every node)
                --name NAME           this node's member name (default <cluster>-node-1)
                --pg-allow-cidr LIST  pg_hba scope (default: each database node's /32)
                --force               recreate config/cluster.yml (DISCARDS skip: entries)
                --yes                 non-interactive
                A name is chosen here or not at all: it is in the ring, the certificates and every .env.

  add-witness   Bring the witness up and complete the conversion (run on the init node).
                --address ADDR        the witness host (required)
                --name NAME           its member name (default: the manifest's)
                --images FILE         the image archive for the conversion (offline hosts)
                --port N              broker port (default 9443)   --timeout N  join wait (default 1800 s)
                --wait-seconds N      budget of each post-join check (default 120)
                --reinstall           on a running cluster: take the witness out of the ring and add
                                      it again (a rebuilt or replaced witness host, same address)

  add-node      Grow the cluster by one database node (run on a node holding config/etcd-ca).
                --address ADDR        the joining node (required); a node init did not declare is
                                      declared here (manifest, .env, this node's PG_ALLOW_CIDR)
                --name NAME           its member name (default <cluster>-node-N)
                --port N · --timeout N · --wait-seconds N   as above
                --reinstall           the node is ALREADY a member (dead, rebuilt, half-joined, or
                                      healthy): evict it (cluster-remove.sh) and add it again under
                                      its name — a replacement. Refused for the leader.
                The broker prints the command for that node:  ./ha-join.sh --broker … --token … --pin …

  sync          Bring THIS node up to date with the cluster: the cluster's config/cluster.yml (yours
                kept as a .bak), DB_HOSTS / ETCD_HOSTS / ETCD_INITIAL_CLUSTER from the roster and the
                live ring, PG_ALLOW_CIDR widened to every declared database node (applied live).
                --yes                 non-interactive

  remove-witness Take the witness out (a cluster of 3+ database nodes no longer needs it; refused
                with fewer, or when the voters left would not keep a majority).
                --address ADDR        which one (default: the one ring member with no roster row)
                --forget ADDR         only delete the departure record of a removed witness whose
                                      host will never run ./witness-join.sh --leave
                --yes                 non-interactive
                Then on the witness host:  ./witness-join.sh --leave

  Removing a database node is ./okyouin cluster remove-node --node <name|address> (cluster-remove.sh).

  reinit MEMBER Rebuild ONE member's database copy from the leader (patronictl reinit): its data
                directory is wiped and cloned again; ring, roster and .env are untouched. The cure
                for a replica that asks for WAL the leader already recycled (diagnose --ha:
                [WAL-REMOVED]). Runs on any database node; refused for the leader, a cluster
                without one, and a member already streaming on the leader's timeline — unless
                its slot on the leader is invalidated: then only the slot is dropped (Patroni
                makes it again), nothing is rebuilt, no --confirm needed.
                --confirm WIPE-REPLICA   required: the member's database directory is deleted
                --wait-seconds N         how long to wait for it to stream again (default 1800)
                --even-if-streaming      rebuild a member that streams on the leader's timeline
                --yes                    accepted (it asks nothing; --yes never replaces --confirm)

  replicator-role             on the leader: (re)create the replication login replicator from .env
                              (REPLICATION LOGIN, POSTGRES_REPLICATION_PASSWORD) — the cure the probes print
  manifest-publish [FILE|-]   store config/cluster.yml (or FILE / stdin) as the cluster's copy
  manifest-fetch              print the cluster's copy (exit 5 when none was published)

The order is mandatory and enforced by the mechanism:
  ./okyouin cluster init --cluster <name> --address <this> --witness <w> --node <n>
  ./okyouin cluster add-witness --address <w>
  ./okyouin cluster add-node    --address <n>          (once per node)
Exit: 0 done · 1 refused/failed (what, why, how printed) · 2 usage · 3 converted, last steps unfinished.
The runbook: HA.md (and INSTALL.md §13), in the bundle directory.
USAGE
}

# ── replicator-role — the replication login from .env, on the leader (S9: the cure every probe
# and diagnose finding about that role prints, in place of a psql line) ──
cmd_replicator_role() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --yes|-y)  shift ;;
      -h|--help) usage; exit 0 ;;
      *) usage_fail "unknown option '$1' for 'cluster replicator-role'." "It takes no options." ;;
    esac
  done
  require_bundle
  steps 2
  step "is this node's database the primary?"
  db_running || step_fail "this node's database (okyouin-db) is not running" "Cure:  ./okyouin up -d  then run the same command again."
  is_local_primary || step_fail "this node's database is a replica: the role lives in the primary's catalog and reaches the" \
    "replicas by replication. Nothing was changed. Run the same command on the leader (./okyouin cluster status names it):" \
    "  ./okyouin cluster replicator-role"
  ok "it is"
  step "the role replicator: REPLICATION LOGIN, its password POSTGRES_REPLICATION_PASSWORD of .env"
  info "created when it is missing, else its flags and password set again (never on a command line)"
  ha_replicator_role "${ENV_FILE}" || step_fail "the role could not be created or re-keyed" "${HA_REPL_ROLE_ERR}" \
    "Check  ./okyouin logs --tail 80 postgres , then run the same command again."
  ok "role replicator: REPLICATION LOGIN, password = POSTGRES_REPLICATION_PASSWORD of this node's .env"
  info "every database node must carry the same POSTGRES_REPLICATION_PASSWORD (./okyouin diagnose --ha compares them)"
}

case "${1:-}" in
  init)             shift; cmd_init "$@" ;;
  replicator-role)  shift; cmd_replicator_role "$@" ;;
  add-witness)      shift; cmd_add_witness "$@" ;;
  add-node)         shift; cmd_add_node "$@" ;;
  sync)             shift; cmd_sync "$@" ;;
  manifest-publish) shift; cmd_manifest_publish "$@" ;;
  manifest-fetch)   shift; cmd_manifest_fetch ;;
  remove-witness)   shift; cmd_remove_witness "$@" ;;
  manifest-remove)  shift; cmd_manifest_remove "$@" ;;
  reinit)           shift; cmd_reinit "$@" ;;
  -h|--help|"")     usage ;;
  *) usage_fail "unknown command 'cluster $1' for the wizard." \
       "It handles init, add-witness, add-node, sync, remove-witness, reinit, replicator-role, manifest-publish, manifest-fetch; the rest of 'cluster' is the api's: ./okyouin cluster --help" ;;
esac
