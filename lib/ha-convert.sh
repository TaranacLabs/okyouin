#!/usr/bin/env bash
# =============================================================================
# ha-convert.sh — turn THIS running standalone OkYouIn into the first node (the seed) of
# an HA cluster, in place (B-092, stage HA-06). Port of taranac deploy/dist/ha-convert.sh
# (develop 522f14470). Patroni ADOPTS the existing database directory (no re-init, the
# same system identifier); this node becomes the primary that creates the cluster.
#
# Two phases, because etcd is secured by default and the witness needs a certificate from
# the CA that only this seed makes (taranac §7.3) — there is deliberately no flag that
# fuses them:
#
#   1) ./lib/ha-convert.sh --prepare --node-address <this host's address on the interconnect> \
#        --witness <name>=<address> --peer <name>=<address> [--peer …] \
#        [--node-name <name>] [--cluster-name <name>] [--pg-allow-cidr <cidr,…>]
#      Writes the cluster's keys into .env, makes the etcd CA, this node's certificate and
#      one per declared member, and a ready witness kit; the stack keeps running
#      standalone, untouched. Re-runnable (it never draws the cluster id twice).
#
#   2) bring the witness up on its own host, from the kit (the prepare prints how), then
#      ./lib/ha-convert.sh --continue [--images <okyouin-images-X.tar.zst>]
#      Every check runs while the standalone still serves: the images, the host ports,
#      the replicator role (created / re-keyed from .env), the stack network moved to the
#      HA plan (one short restart), etcd started BESIDE the standalone, quorum with the
#      witness, every started member and this node's own 2379/8008 reached FROM the Docker
#      network. Only then: members that have not started are dropped from the ring (each
#      joins later), the standalone stops, OKYOUIN_HA=1 is written (Patroni owns the data
#      from that moment), the HA overlay starts and this node is awaited as the primary.
#      Safe to run again after a failure at any step: it says the step it stopped at, and
#      a re-run continues from what is already done.
#
# Parameters
#   --node-address A   this host's IPv4 address (or DNS name) on the cluster interconnect;
#                      the other nodes and the witness reach it there (2379, 2380, 5432, 8008)
#   (no --public-url: owner decision 2026-11-27) THIS node's own public address in the cluster is
#                      its system.base_url (the install fills it), else https://<this host's IP>;
#                      kept in config/ha-convert.manifest, set in the roster by --continue once
#                      this node is the primary. Change it later:  ./okyouin cluster public-url
#                      --node <n> --url <u>. An old --public-url is ignored with a notice.
#   --witness N=A      the witness (3rd etcd voter, a separate host / failure domain)
#   --peer N=A         every other database node that will join (ha-join.sh, later); at
#                      least one: a ring needs >= 3 declared members (taranac §8)
#   --node-name N      this node's member name (default: OKYOUIN_NODE_NAME of .env, or
#                      okyouin-node-1). It also names the cluster_nodes row and derives the
#                      default AD machine account name: keep the default on a joined domain.
#   --cluster-name N   the cluster name, identical on every node (default okyouin)
#   --pg-allow-cidr L  who may reach PostgreSQL / replicate (default: each database node's
#                      address /32). A host name in --peer needs an explicit CIDR here.
#   --images FILE      (--continue) load the release's image archive first: the postgres-ha
#                      and etcd images are in the one archive every node installs from
#   SKIP_PULL=1        (--continue) pull nothing; a missing image is a refusal naming it
#
# Names: letters, digits, '.', '_' and '-', starting with a letter or digit (Patroni and
# etcd member names). Addresses: IPv4 or DNS names; no IPv6 (the Patroni image's limit).
#
# ⚠ THE INTER-NODE LINK (owner decision, as taranac): etcd (2379/2380) is encrypted (peer
#   auto-TLS + one-way client TLS against the cluster's own CA). PostgreSQL replication
#   (5432) and the Patroni REST API (8008) are NOT: the nodes must be joined by a TRUSTED
#   LINK (a private network or a VPN), and 2379, 2380, 5432 and 8008 firewalled to it.
#   A host firewall that admits only the LAN must also admit the stack's own containers
#   (EDGE_NET_PREFIX.48/28, default 10.254.90.48/28) to this node's address on 2379 and
#   8008 (the check says so, with the rule).
#
# Exit codes: 0 done · 1 refused or failed (what, why and how printed) · 2 usage · 3 this node
# is converted and the primary, but something is left to finish (the overlay's `up`, or its
# public address in the roster): the message names the one command that finishes it.
#
# Going back: before OKYOUIN_HA=1 is written,  ./ha-deconvert.sh --abandon ; after it, on
# a node that is the cluster's only database node,  ./ha-deconvert.sh .
#
# DEVIATIONS from taranac (the reasons are at each place): the cluster topology comes from
# parameters, not from a hand-edited .env; no --plaintext and no --force; the witness gets a
# ready kit (.env + certificate); the network plan is applied first (OkYouIn pins it only
# under HA); the replicator role is created / re-keyed here; host ports, images and the
# Docker address plan are checked before anything changes; no copy of the master key in
# the secret set (the join channel carries it, HA-07).
# =============================================================================
set -euo pipefail

LIB="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"   # this code's own directory (lib/)
HERE="$(dirname "${LIB}")"                                # the install root: .env, config/, compose files
cd "${HERE}"
ENV_FILE="${HERE}/.env"
CA_DIR="${HERE}/config/etcd-ca"          # the cluster CA (ca.key: the most sensitive file here)
TLS_DIR="${HERE}/config/etcd-tls"        # this node's deployed leaf (read-only in etcd + postgres)
SECRETS_DIR="${HERE}/config/cluster-secrets"
PROJECT=okyouin
BASE_SERVICES=(postgres api web radius winbind stun)

PU_IGNORED=""; PHASE=""; NODE_NAME=""; NODE_ADDRESS=""; CLUSTER_NAME=""; WITNESS=""; PG_ALLOW=""; IMAGES_ARG=""; PUBLIC_URL=""
PEERS=()
usage() { awk 'NR > 2 && /^# =====/ { exit } NR > 2 { sub(/^# ?/, ""); print }' "$0"; }
need_arg() { [ $# -ge 2 ] && [ -n "$2" ] || { echo "ha-convert: $1 needs a value (./lib/ha-convert.sh --help)" >&2; exit 2; }; }
while [ $# -gt 0 ]; do
  case "$1" in
    --prepare)      PHASE=prepare; shift ;;
    --continue)     PHASE="continue"; shift ;;
    --node-name)    need_arg "$@"; NODE_NAME="$2"; shift 2 ;;
    --node-address) need_arg "$@"; NODE_ADDRESS="$2"; shift 2 ;;
    --cluster-name) need_arg "$@"; CLUSTER_NAME="$2"; shift 2 ;;
    --witness)      need_arg "$@"; WITNESS="$2"; shift 2 ;;
    --peer)         need_arg "$@"; PEERS+=("$2"); shift 2 ;;
    --pg-allow-cidr) need_arg "$@"; PG_ALLOW="$2"; shift 2 ;;
    --public-url)   need_arg "$@"; PU_IGNORED=1; shift 2 ;;
    --public-url=*) PU_IGNORED=1; shift ;;
    --images)       need_arg "$@"; IMAGES_ARG="$2"; shift 2 ;;
    --images=*)     IMAGES_ARG="${1#--images=}"; shift ;;
    -h|--help)      usage; exit 0 ;;
    --plaintext|--force|--client-tls)
      echo "ha-convert: $1 is not supported here: etcd is always secured (peer auto-TLS + client TLS), and a" >&2
      echo "  converted node is started again with  ./okyouin up -d  (a re-run of --continue also finishes it)." >&2
      exit 2 ;;
    *) echo "ha-convert: unknown argument: $1 (./lib/ha-convert.sh --help)" >&2; exit 2 ;;
  esac
done

# ── Output, and where a failure stopped ───────────────────────────────────────
c_red=$'\033[31m'; c_green=$'\033[32m'; c_yellow=$'\033[33m'; c_bold=$'\033[1m'; c_reset=$'\033[0m'
if [ ! -t 2 ]; then c_red=""; c_green=""; c_yellow=""; c_bold=""; c_reset=""; fi
say()  { printf 'ha-convert: %s\n' "$*"; }
info() { printf 'ha-convert: %s\n' "$*"; }   # images.sh speaks through info / ok
ok()   { printf 'ha-convert:   %s✓%s %s\n' "${c_green}" "${c_reset}" "$*"; }
warn() { printf 'ha-convert: %s⚠%s  %s\n' "${c_yellow}" "${c_reset}" "$*" >&2; }
STEP=""; STEP_NO=0; STEP_OF=0; STATE_NOTE="Nothing was changed."
step() { STEP_NO=$((STEP_NO + 1)); STEP="$*"; printf '%s\n' "ha-convert: ${c_bold}[${STEP_NO}/${STEP_OF}] $*${c_reset}"; }
# fail <what, why, how> — the step it stopped at and the state of the node come with it.
fail() {
  printf '%s\n' "${c_red}ha-convert: ✗ $*${c_reset}" >&2
  [ -z "${STEP}" ] || printf '%s\n' "ha-convert: stopped at step ${STEP_NO}/${STEP_OF} (${STEP}). ${STATE_NOTE}" >&2
  exit "${FAIL_RC:-1}"
}
# An unexpected error under set -e names its line and the step, never a silent exit.
trap 'rc=$?; printf "%s\n" "${c_red}ha-convert: ✗ unexpected failure (exit ${rc}, line ${LINENO}) at step ${STEP_NO}/${STEP_OF} (${STEP:-start}). ${STATE_NOTE}${c_reset}" >&2' ERR
set -E

# ── .env, read and written through its own inode (owner and mode 600 stay) ──
# An absent key is an empty value, never an error (taranac: getenv under pipefail).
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
backup_env() {  # once per run, before the first change
  [ -z "${ENV_BACKED_UP:-}" ] || return 0
  local b; b="${ENV_FILE}.bak-$(date -u +%Y%m%dT%H%M%SZ)"
  ( umask 077; cp -p "${ENV_FILE}" "${b}" ); ENV_BACKED_UP=1
  say "  .env saved as ${b##*/} before it is changed"
}

valid_name() { printf '%s' "$1" | grep -Eqx '[A-Za-z0-9][A-Za-z0-9._-]{0,62}'; }
valid_addr() {  # IPv4 (each octet <= 255) or a DNS name; never IPv6, never empty
  local a="$1" o
  if printf '%s' "$a" | grep -Eqx '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+'; then
    for o in ${a//./ }; do [ "$o" -le 255 ] 2>/dev/null || return 1; done; return 0
  fi
  printf '%s' "$a" | grep -Eqx '[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*'
}
is_ipv4() { printf '%s' "$1" | grep -Eqx '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+'; }

# Parse "name=scheme://addr:2380,…" → "name<TAB>addr" per member.
etcd_members() {
  printf '%s\n' "$1" | tr ',' '\n' | while IFS= read -r m; do
    [ -n "$m" ] || continue
    local name url addr
    name="${m%%=*}"; url="${m#*=}"; addr="${url#*://}"; addr="${addr%%:*}"
    [ -n "$name" ] && [ -n "$addr" ] && printf '%s\t%s\n' "$name" "$addr"
  done
}

# compose with an explicit file set (the project and every relative path as the wrapper has them).
compose() { docker compose --project-directory "${HERE}" --env-file "${ENV_FILE}" "$@"; }
F_NET=(-f "${HERE}/docker-compose.yml" -f "${HERE}/docker-compose.ha-network.yml")
F_HA=(-f "${HERE}/docker-compose.yml" -f "${HERE}/docker-compose.ha.yml")

running() { [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = true ]; }
db_image() { docker inspect -f '{{.Config.Image}}' okyouin-db 2>/dev/null || true; }
db_sql() { docker exec okyouin-db psql -U okyouin -d okyouin -tAc "$1" 2>/dev/null; }
is_primary() { db_sql "select not pg_is_in_recovery()" | grep -qi '^t'; }

# A data volume Patroni has run on carries patroni.dynamic.json at its root.
VOL_LS_OUT=""
volume_ls() {  # → 0 and VOL_LS_OUT = `ls -A` of okyouin_pg_data; 1 when it cannot be read
  local img; img="$(pg_image)"
  VOL_LS_OUT="$(docker run --rm -v "${PROJECT}_pg_data:/d:ro" "${img}" sh -c 'ls -A /d' 2>&1)"
}

# Every IPv4 network Docker has (other than this stack's own default) that overlaps <cidr>.
cidr_overlaps() {  # <a/len> <b/len> → 0 when they overlap
  local a="$1" b="$2" x y la lb n1 n2 m
  _ip2n() { local IFS=.; set -- $1; echo $(( ($1 << 24) | ($2 << 16) | ($3 << 8) | $4 )); }
  x="${a%/*}"; la="${a#*/}"; y="${b%/*}"; lb="${b#*/}"
  is_ipv4 "$x" && is_ipv4 "$y" || return 1
  m=$(( la < lb ? la : lb ))
  [ "$m" -gt 0 ] || return 0
  n1=$(( $(_ip2n "$x") >> (32 - m) )); n2=$(( $(_ip2n "$y") >> (32 - m) ))
  [ "$n1" -eq "$n2" ]
}
network_clashes() {  # <cidr> → "name subnet" lines of other Docker networks overlapping it
  local want="$1" id name subnets s
  for id in $(docker network ls -q 2>/dev/null); do
    name="$(docker network inspect -f '{{.Name}}' "$id" 2>/dev/null || true)"
    [ "$name" = "${PROJECT}_default" ] && continue
    subnets="$(docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}} {{end}}' "$id" 2>/dev/null || true)"
    for s in $subnets; do cidr_overlaps "$s" "$want" && printf '%s %s\n' "$name" "$s"; done
  done
  return 0
}

# ── Guards every phase shares ─────────────────────────────────────────────────
[ -n "${PHASE}" ] || { usage >&2; echo "ha-convert: say which phase: --prepare (first) or --continue (after the witness is up)." >&2; exit 2; }
[ -f "${ENV_FILE}" ] || fail "no .env in ${HERE}. This runs on an installed, running standalone OkYouIn, from its
  bundle directory. Install first (./okyouin install), then run this again."
for f in docker-compose.yml docker-compose.ha.yml docker-compose.ha-network.yml lib/ha-etcd-ca.sh lib/ha-probe.sh \
         lib/ha-compose.sh lib/stack-network.sh lib/env-secrets.sh lib/images.sh lib/host-checks.sh; do
  [ -f "${HERE}/${f}" ] || fail "${f} is missing from this bundle (${HERE}). Nothing was changed. Unpack the release
  bundle this node was installed from over this directory again (.env, secrets/ and config/ are not in it), then
  run the same command again."
done
# shellcheck source=lib/ha-compose.sh
. "${LIB}/ha-compose.sh"
STATE="$(ha_state "${ENV_FILE}")"
[ "${STATE}" != witness ] || fail "this host is an HA witness (OKYOUIN_ROLE=witness in .env): only a database node is
  converted. Run this on the standalone OkYouIn server that becomes the first node."
command -v openssl >/dev/null 2>&1 || fail "openssl is not installed; it makes the cluster's etcd certificates. Nothing was changed.
  Install it (Debian/Ubuntu: sudo apt-get install openssl · RHEL/Fedora: sudo dnf install openssl) and run this again."
docker version >/dev/null 2>&1 || fail "cannot reach the Docker daemon (run as root, or as a member of the docker group). Nothing was changed."

# The database volume must hold this standalone's data, and Patroni must not have run on it
# yet (a converted node continues with --continue / ./okyouin up -d, see below).
check_data_volume() {
  docker volume inspect "${PROJECT}_pg_data" >/dev/null 2>&1 || fail "the database volume ${PROJECT}_pg_data does not exist.
  A convert turns an INSTALLED standalone server with its data into the first node; nothing was changed.
  Install and start this server first (./okyouin install), then run this again."
  volume_ls || fail "the database volume ${PROJECT}_pg_data could not be read (Docker's words below). Nothing was changed.
$(printf '%s\n' "${VOL_LS_OUT}" | tail -3 | sed 's/^/    | /')
  The probe runs the standalone database image ($(pg_image)): load the
  release's image archive if it is missing (./okyouin install --images <archive>), then run this again."
  printf '%s\n' "${VOL_LS_OUT}" | grep -qx PG_VERSION || fail "the database volume ${PROJECT}_pg_data holds no PostgreSQL
  data directory. A convert adopts a populated standalone database; nothing was changed. Start the standalone
  server once (./okyouin up -d) so it initialises its database, then run this again."
  if printf '%s\n' "${VOL_LS_OUT}" | grep -qx patroni.dynamic.json && [ "${STATE}" != ha ]; then
    fail "this node's database already carries Patroni's patroni.dynamic.json, but .env has no OKYOUIN_HA=1.
  Patroni has run on this data before (a conversion or a shrink that did not finish), so it is not a
  plain standalone directory any more, and nothing was changed.
  · If this node WAS converted and only lost the line: put OKYOUIN_HA=1 back into .env (a copy is in
    .env.bak-*), then:  ./okyouin up -d
  · If it is a leftover and this data never served a cluster since, remove the file, then run this again:
      docker run --rm -v ${PROJECT}_pg_data:/d $(pg_image) rm -f /d/patroni.dynamic.json"
  fi
}

# This node's own public address in the cluster (nobody is asked: owner decision 2026-11-27) —
# its system.base_url, else https://<this host's IP> (ha-compose.sh ha_own_public_url): found
# by --prepare, kept in config/ha-convert.manifest, set in the roster by --continue.
MANIFEST="${HERE}/config/ha-convert.manifest"
manifest_url() { sed -n 's/^public_url=//p' "${MANIFEST}" 2>/dev/null | tail -1; }
[ -z "${PU_IGNORED}" ] || printf '%s\n' "ha-convert: ! --public-url is no longer needed and is ignored: this node's address is its system.base_url (change it later with  ./okyouin cluster public-url --node <n> --url <u>)."
own_public_url() {  # → PUBLIC_URL ("" when this host has no address to take it from)
  local port; port="$(getenv OKYOUIN_HTTPS_PORT)"
  ha_own_public_url "$(ha_db_base_url)" "${port:-443}"
  PUBLIC_URL="${OWN_URL%/}"
  [ -z "${PUBLIC_URL}" ] || [ -z "$(ha_public_url_problem "${PUBLIC_URL}")" ] || PUBLIC_URL=""
}
write_manifest() {
  ( umask 077; mkdir -p "${HERE}/config"; cat > "${MANIFEST}" <<MANIFEST
# Written by ha-convert.sh — the record of this node's conversion into a cluster's first node. Do not edit;
# its public address is changed with  ./okyouin cluster public-url --node <n> --url <u>.
role=seed
node_name=${NODE_NAME}
node_address=${NODE_ADDRESS}
public_url=${PUBLIC_URL}
cluster_name=$(getenv OKYOUIN_CLUSTER_NAME)
cluster_id=$(getenv OKYOUIN_CLUSTER_ID)
written_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
MANIFEST
  )
}
# The address --continue sets: the prepare's, else found now (a node prepared by an older release).
resolve_public_url() {
  PUBLIC_URL="$(manifest_url)"
  [ -n "${PUBLIC_URL}" ] && return 0
  own_public_url
  return 0
}
# The roster's public address of this node, through the api's cluster tool (it retries while
# the api starts). 0 set · 1 not set (CLUSTER_PU_ERR says why).
CLUSTER_PU_ERR=""
set_public_url() {
  local out="" _
  for _ in $(seq 1 "${OKYOUIN_CONVERT_API_TRIES:-20}"); do
    if out="$(docker exec okyouin-api python -m app.scripts.cluster public-url --node "${NODE_NAME}" --url "${PUBLIC_URL}" </dev/null 2>&1)"; then
      return 0
    fi
    sleep 3
  done
  CLUSTER_PU_ERR="$(printf '%s\n' "${out}" | tail -1)"
  return 1
}

# The seed's address also becomes the server's address when system.base_url is EMPTY (D-8: a node
# installed before install.sh filled it). Never overwrites a value; one line; silent when it is set.
fill_empty_base_url() {
  [ -n "${PUBLIC_URL}" ] || return 0
  if db_base_url_fill "${PUBLIC_URL}"; then
    ok "the server address (system.base_url) was empty: set to ${PUBLIC_URL} — change it in Settings > General"
  elif [ "${DB_BASE_URL_ERR}" != "UPDATE 0" ]; then
    warn "the server address (system.base_url) could not be filled (${DB_BASE_URL_ERR}) — set it in Settings > General"
  fi
}

# Writable config dirs: Docker creates a missing bind-mount source as root (taranac #31).
require_writable_dir() {  # <dir>
  local d="$1"
  mkdir -p "$d" 2>/dev/null || true
  [ -d "$d" ] && [ -w "$d" ] && return 0
  ha_reclaim_config "${HERE}" "${ENV_FILE}" && mkdir -p "$d" 2>/dev/null && [ -w "$d" ] && { ok "config/ was root's (Docker created it): given back to $(id -un)"; return 0; }
  fail "cannot write to ${d}: it is not writable by $(id -un) (uid $(id -u)). Docker most likely created it as root on an
  earlier start, and no release image on this host could give it back (load the release's images: --images <archive>).
  Nothing else was changed. Run this again once one is here."
}

# =============================================================================
# --prepare
# =============================================================================
prepare() {
  STEP_OF=4
  # ── Parameters: everything that can be wrong with them is said before anything is written.
  case "${STATE}" in
    ha) fail "this node is already converted (OKYOUIN_HA=1 in .env): Patroni owns its data and the cluster's
  identity is fixed. Nothing was changed. Start it with  ./okyouin up -d  (or finish an interrupted
  conversion:  ./lib/ha-convert.sh --continue)." ;;
  esac
  [ -n "${NODE_ADDRESS}" ] || fail "--node-address is missing: this host's address on the cluster interconnect, where the other
  nodes and the witness reach it. Nothing was changed. Example:
      ./lib/ha-convert.sh --prepare --node-address 192.0.2.40 --witness witness=192.0.2.41 --peer okyouin-node-2=192.0.2.42"
  [ -n "${WITNESS}" ] || fail "--witness <name>=<address> is missing. Two database nodes keep a majority only with a third etcd
  voter in a separate failure domain (a 3rd host or VM): without it the loss of either node stops the
  cluster, or both sides promote (split-brain). Nothing was changed."
  [ "${#PEERS[@]}" -ge 1 ] || fail "no --peer <name>=<address> was given. Declare every database node that will join this cluster
  (at least one): etcd needs >= 3 declared members (this node, the peers, the witness) to keep quorum
  through the loss of one. Nothing was changed. (The peers join later with ha-join.sh; until then this
  node and the witness carry the ring.)"
  [ -n "${NODE_NAME}" ] || NODE_NAME="$(getenv OKYOUIN_NODE_NAME)"
  NODE_NAME="${NODE_NAME:-okyouin-node-1}"
  [ -n "${CLUSTER_NAME}" ] || CLUSTER_NAME="$(getenv OKYOUIN_CLUSTER_NAME)"
  CLUSTER_NAME="${CLUSTER_NAME:-okyouin}"
  valid_name "${NODE_NAME}" || fail "--node-name '${NODE_NAME}' is not a valid member name: letters, digits, '.', '_', '-', starting with a letter or digit, at most 63. Nothing was changed."
  valid_name "${CLUSTER_NAME}" || fail "--cluster-name '${CLUSTER_NAME}' is not a valid name: letters, digits, '.', '_', '-', starting with a letter or digit. Nothing was changed."
  valid_addr "${NODE_ADDRESS}" || fail "--node-address '${NODE_ADDRESS}' is not an IPv4 address or a DNS name (IPv6 is not supported by the HA database image). Nothing was changed."
  local -a names=("${NODE_NAME}") addrs=("${NODE_ADDRESS}") peer_names=() peer_addrs=()
  local spec n a i j
  for spec in "${WITNESS}" "${PEERS[@]}"; do
    case "${spec}" in *=*) ;; *) fail "'${spec}' is not <name>=<address> (e.g. okyouin-node-2=192.0.2.42). Nothing was changed." ;; esac
    n="${spec%%=*}"; a="${spec#*=}"
    valid_name "$n" || fail "the member name '${n}' (in ${spec}) is not valid: letters, digits, '.', '_', '-', starting with a letter or digit. Nothing was changed."
    valid_addr "$a" || fail "the address '${a}' (in ${spec}) is not an IPv4 address or a DNS name. Nothing was changed."
    names+=("$n"); addrs+=("$a")
  done
  for ((i = 0; i < ${#names[@]}; i++)); do
    for ((j = i + 1; j < ${#names[@]}; j++)); do
      [ "${names[i]}" != "${names[j]}" ] || fail "the member name '${names[i]}' is given twice: every node and the witness need their own. Nothing was changed."
      [ "${addrs[i]}" != "${addrs[j]}" ] || fail "the address '${addrs[i]}' is given twice: the witness must be a separate host (a separate failure domain), and every node its own. Nothing was changed."
    done
  done
  local wname="${names[1]}" waddr="${addrs[1]}"
  for ((i = 2; i < ${#names[@]}; i++)); do peer_names+=("${names[i]}"); peer_addrs+=("${addrs[i]}"); done
  if [ -z "${PG_ALLOW}" ]; then
    for a in "${NODE_ADDRESS}" "${peer_addrs[@]}"; do
      is_ipv4 "$a" || fail "PG_ALLOW_CIDR cannot be derived from the host name '${a}': name the database nodes' networks
  explicitly, e.g.  --pg-allow-cidr 192.0.2.40/32,192.0.2.42/32 . Nothing was changed."
      PG_ALLOW="${PG_ALLOW:+${PG_ALLOW},}${a}/32"
    done
  else
    printf '%s' "${PG_ALLOW}" | grep -Eqx '[0-9./,]+' || fail "--pg-allow-cidr '${PG_ALLOW}' is not a comma-separated list of IPv4 CIDRs. Nothing was changed."
  fi
  own_public_url
  check_data_volume
  # The address plan --continue moves the stack to: a clash found then would be found with
  # the standalone already taken down.
  local prefix clash; prefix="$(getenv EDGE_NET_PREFIX)"; prefix="${prefix:-10.254.90}"
  clash="$(network_clashes "${prefix}.32/27")"
  [ -z "${clash}" ] || fail "the HA network plan ${prefix}.32/27 (EDGE_NET_PREFIX=${prefix}) overlaps a Docker network of this host:
$(printf '%s\n' "${clash}" | sed 's/^/      /')
  --continue could not start the stack again on that plan. Nothing was changed. Pick a free prefix
  (three octets; it moves ${prefix}.0/28 of the edge network too):  EDGE_NET_PREFIX=<a.b.c> in .env,
  then  ./okyouin up -d  (the edge network moves now), and run this --prepare again."
  # This node's own 2379/8008 from the HA network plan, before anything is written (HA-08 D1):
  # the one host-firewall rule a database node needs is found here, not at --continue's 7th
  # step. Stand-in listeners and a throwaway network on the plan, both removed again.
  HA_PROBE_IMAGE="$(pg_image)"
  # shellcheck source=lib/ha-probe.sh
  . "${LIB}/ha-probe.sh"
  trap 'ha_probe_listen_stop; [ -z "${HA_SELF_NET_MADE}" ] || docker network rm "${HA_SELF_NET_MADE}" >/dev/null 2>&1 || true' EXIT
  local hrc=0; ha_probe_self_hairpin "${NODE_ADDRESS}" "${prefix}" okyouin-convert-probe || hrc=$?
  trap - EXIT
  case "${hrc}" in
    1) fail "this node's own address ${NODE_ADDRESS} cannot be reached from its HA network plan on tcp/2379 and tcp/8008.
  Once converted, Patroni and the api dial this node's etcd (2379) and Patroni its own REST API (8008) at
  ${NODE_ADDRESS} from the Docker network; a host firewall that admits only the LAN drops that:
${HA_SELF_FINDINGS}
  Nothing was changed. Add that rule, then run the same --prepare again." ;;
    2) warn "this node's own 2379/8008 could not be checked from the HA network plan yet (${HA_SELF_FINDINGS});
  --continue checks it again before it changes anything." ;;
    *) say "  this node's own ${NODE_ADDRESS}:2379 and :8008 answer from the HA network plan (the host firewall admits it)" ;;
  esac

  step "the cluster's keys in .env (the stack keeps running standalone)"
  STATE_NOTE="The stack was not touched; only .env and config/ change in this phase (.env.bak-* holds the previous .env)."
  backup_env
  # shellcheck source=lib/env-secrets.sh
  . "${LIB}/env-secrets.sh"
  # POSTGRES_REPLICATION_PASSWORD and PATRONI_REST_PASSWORD, when an older install has none.
  reconcile_env_secrets "${ENV_FILE}" >/dev/null
  # Under HA PostgreSQL is always on 5432: Patroni advertises NODE_ADDRESS:5432 to its peers
  # (postgres-ha/patroni.yml.tmpl connect_address), so the overlay publishes exactly that. A
  # POSTGRES_PORT line (it never had a meaning on a single node either) is dropped here.
  local port=5432
  if [ -n "$(getenv POSTGRES_PORT)" ]; then
    say "  POSTGRES_PORT=$(getenv POSTGRES_PORT) removed from .env: a cluster node always publishes PostgreSQL on 5432"
    local tmp; tmp="$(umask 077; mktemp "${ENV_FILE}.XXXXXX")"
    grep -av '^POSTGRES_PORT=' "${ENV_FILE}" > "${tmp}" || true
    cat "${tmp}" > "${ENV_FILE}"; rm -f "${tmp}"
  fi
  local db_hosts="${NODE_ADDRESS}:${port}" etcd_hosts="${NODE_ADDRESS}:2379" ic="${NODE_NAME}=https://${NODE_ADDRESS}:2380"
  for ((i = 0; i < ${#peer_names[@]}; i++)); do
    db_hosts="${db_hosts},${peer_addrs[i]}:${port}"
    etcd_hosts="${etcd_hosts},${peer_addrs[i]}:2379"
    ic="${ic},${peer_names[i]}=https://${peer_addrs[i]}:2380"
  done
  etcd_hosts="${etcd_hosts},${waddr}:2379"; ic="${ic},${wname}=https://${waddr}:2380"
  setenv OKYOUIN_NODE_NAME "${NODE_NAME}"
  setenv NODE_ADDRESS "${NODE_ADDRESS}"
  setenv ETCD_NAME "${NODE_NAME}"
  setenv OKYOUIN_CLUSTER_NAME "${CLUSTER_NAME}"
  # The ring's identity: drawn once per cluster, never from its name, never overwritten
  # (a re-run of --prepare keeps it; every member must agree on it). taranac field case.
  [ -n "$(getenv OKYOUIN_CLUSTER_ID)" ] || setenv OKYOUIN_CLUSTER_ID "$(openssl rand -hex 16)"
  [ -n "$(getenv OKYOUIN_CLUSTER_FORMED_AT)" ] || setenv OKYOUIN_CLUSTER_FORMED_AT "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  setenv DB_HOSTS "${db_hosts}"
  setenv ETCD_HOSTS "${etcd_hosts}"
  setenv ETCD_INITIAL_CLUSTER "${ic}"
  setenv ETCD_INITIAL_CLUSTER_STATE new
  setenv PG_ALLOW_CIDR "${PG_ALLOW}"
  setenv ETCD_PEER_SCHEME https
  setenv ETCD_PEER_AUTO_TLS true
  setenv ETCD_CLIENT_SCHEME https
  setenv ETCD_SERVER_CERT_FILE /etc/etcd/tls/etcd-server.crt
  setenv ETCD_SERVER_KEY_FILE /etc/etcd/tls/etcd-server.key
  setenv ETCD_CLIENT_CACERT /etc/etcd/tls/ca.crt
  ok "cluster '${CLUSTER_NAME}' (id $(getenv OKYOUIN_CLUSTER_ID)): this node ${NODE_NAME} (${NODE_ADDRESS}), witness ${wname} (${waddr}), peers: ${peer_names[*]}"

  step "the etcd CA and every member's certificate"
  STATE_NOTE="The stack was not touched; .env already carries the cluster's keys (.env.bak-* holds the previous one). Run the same --prepare again."
  require_writable_dir "${CA_DIR}"; require_writable_dir "${TLS_DIR}"; require_writable_dir "${SECRETS_DIR}"
  chmod 700 "${CA_DIR}" "${SECRETS_DIR}" 2>/dev/null || true
  bash "${LIB}/ha-etcd-ca.sh" init-ca "${CA_DIR}" >/dev/null
  bash "${LIB}/ha-etcd-ca.sh" issue "${CA_DIR}" "${TLS_DIR}" "okyouin-etcd-${NODE_NAME}" "${NODE_ADDRESS},127.0.0.1,localhost" >/dev/null
  mkdir -p "${SECRETS_DIR}/etcd"; cp -f "${CA_DIR}/ca.crt" "${SECRETS_DIR}/etcd/ca.crt"
  for ((i = 1; i < ${#names[@]}; i++)); do
    bash "${LIB}/ha-etcd-ca.sh" issue "${CA_DIR}" "${SECRETS_DIR}/etcd/${names[i]}" "okyouin-etcd-${names[i]}" "${addrs[i]},127.0.0.1,localhost" >/dev/null
  done
  ok "CA in config/etcd-ca/ (ca.key: keep it like secrets/master_key), this node's leaf in config/etcd-tls/, the others in config/cluster-secrets/etcd/<name>/"
  # Every configuration backup of a cluster node carries the CA, sealed under the master key
  # (HA-14; the api mounts only the sealed copy). Sealed now, while nothing has changed yet.
  if ha_sealed_ca_stale "${HERE}"; then
    ha_seal_etcd_ca "${HERE}" "${ENV_FILE}" || fail "the etcd CA could not be sealed for this node's backups: ${HA_SEAL_ERR}.
  Without it every backup of the cluster lacks the CA that signs a joining node's certificate.
  Fix the cause, then run the same ./lib/ha-convert.sh --prepare … again (it keeps the CA and the cluster id)."
  fi
  ok "the CA sealed for this node's backups (config/etcd-ca-sealed/, the api reads only that copy)"
  write_manifest
  if [ -n "${PUBLIC_URL}" ]; then
    ok "this node's public address ${PUBLIC_URL} (${OWN_URL_FROM}) kept in config/ha-convert.manifest (--continue sets it in the roster)"
  else
    warn "this node has no address to answer under (system.base_url is empty, no IPv4 address here): it answers under
  system.base_url once that is set (Settings > General), or set its own later:  ./okyouin cluster public-url --node ${NODE_NAME} --url <u>"
  fi

  step "the witness kit (its .env and certificate)"
  local kitdir="${SECRETS_DIR}/witness-${wname}" kit="${SECRETS_DIR}/okyouin-witness-${wname}.tar" edge img
  rm -rf "${kitdir}"; ( umask 077; mkdir -p "${kitdir}/config/etcd-tls" )
  cp -p "${SECRETS_DIR}/etcd/${wname}/ca.crt" "${SECRETS_DIR}/etcd/${wname}/etcd-server.crt" \
        "${SECRETS_DIR}/etcd/${wname}/etcd-server.key" "${kitdir}/config/etcd-tls/"
  edge="$(getenv EDGE_NET_PREFIX)"; img="$(etcd_image)"
  ( umask 077; cat > "${kitdir}/.env" <<EOF
# The .env of the HA witness ${wname} (${waddr}) of cluster ${CLUSTER_NAME}, written by
# ha-convert.sh --prepare on ${NODE_NAME} at $(date -u +%Y-%m-%dT%H:%M:%SZ). Every key: .env.witness.example.
OKYOUIN_ROLE=witness
OKYOUIN_VERSION=$(getenv OKYOUIN_VERSION)
OKYOUIN_IMAGE_PREFIX=$(img_prefix)
OKYOUIN_CLUSTER_NAME=${CLUSTER_NAME}
OKYOUIN_CLUSTER_ID=$(getenv OKYOUIN_CLUSTER_ID)
NODE_ADDRESS=${waddr}
ETCD_NAME=${wname}
ETCD_INITIAL_CLUSTER=${ic}
ETCD_INITIAL_CLUSTER_STATE=new
ETCD_PEER_SCHEME=https
ETCD_PEER_AUTO_TLS=true
ETCD_CLIENT_SCHEME=https
ETCD_SERVER_CERT_FILE=/etc/etcd/tls/etcd-server.crt
ETCD_SERVER_KEY_FILE=/etc/etcd/tls/etcd-server.key
ETCD_CLIENT_CACERT=/etc/etcd/tls/ca.crt
${edge:+EDGE_NET_PREFIX=${edge}}
OKYOUIN_ETCD_IMAGE=${img}
EOF
  )
  ( umask 077; tar -cf "${kit}" -C "${kitdir}" .env config )
  cat > "${SECRETS_DIR}/README.txt" <<'RDME'
OkYouIn HA cluster secret set (ha-convert.sh --prepare). Carry it OVER A SECURE CHANNEL; never commit it.

  okyouin-witness-<name>.tar  the witness's .env and etcd certificate, ready: unpack it inside the
                              witness host's bundle directory (tar -xf … there), then ./okyouin up -d
  etcd/ca.crt                 the etcd client-TLS CA certificate (public)
  etcd/<member>/              that member's etcd server leaf (ca.crt, etcd-server.crt/.key)

The CA private key is NOT here: it stays in config/etcd-ca/ on this node. A leaf for a node
added later:  ./lib/ha-etcd-ca.sh issue config/etcd-ca <out-dir> okyouin-etcd-<name> <addr>,127.0.0.1,localhost
RDME
  ok "witness kit: ${kit#"${HERE}/"}"

  STATE_NOTE=""
  # Under the wizard (./okyouin cluster init) its own last step names the one next command
  # (add-witness): the by-hand runbook below would contradict it (S8-05).
  if [ -n "${OKYOUIN_WIZARD:-}" ]; then
    step "done"
    echo "ha-convert: ✅ prepare complete. This node is still a standalone server; nothing was restarted."
    return 0
  fi
  step "done — the next steps"
  cat <<NEXT
ha-convert: ✅ prepare complete. This node is still a standalone server; nothing was restarted.
  1) On the WITNESS host ${wname} (${waddr}) — a separate machine with Docker. Either over the join
     channel (no file to carry): here  ./lib/cluster-broker.py --role witness --node-name ${wname} --node-address ${waddr}
     and there, in the unpacked bundle, the ./witness-join.sh command it prints. Or by hand:
       • copy there the release bundle and image archive this node was installed from, and
         ${kit#"${HERE}/"} (OVER A SECURE CHANNEL: it holds the witness's private key)
       • tar -xzf okyouin-bundle-<version>.tar.gz && cd okyouin
       • tar -xf /path/to/okyouin-witness-${wname}.tar           (writes .env and config/etcd-tls/)
       • zstd -dc /path/to/okyouin-images-<version>.tar.zst | docker load     (offline; it holds etcd)
       • ./okyouin up -d                                          (starts the witness's etcd only)
  2) Firewall: the link between this node, the peers and the witness must be TRUSTED (a private
     network or a VPN): PostgreSQL replication (5432) and Patroni's REST API (8008) are not
     encrypted. Admit 2379, 2380, 5432 and 8008 between them, and nothing else to those ports.
  3) Back HERE:   ./lib/ha-convert.sh --continue   (with --images <archive> on a host without a registry);
     it ends by setting this node's public address ${PUBLIC_URL:-(system.base_url)} in the cluster roster
  Do not edit the cluster keys in .env by hand; run --prepare again to change them.
NEXT
}

# =============================================================================
# --continue
# =============================================================================
still_says() {  # what a refusal before the stop must say about the standalone, as Docker reports it now
  if running okyouin-api && running okyouin-db; then
    echo "The standalone stack is still running and nothing was converted."
  else
    echo "Nothing was converted. The standalone stack is NOT fully running (this command did not stop it): ./okyouin up -d starts it again."
  fi
}

continue_convert() {
  if [ "${STATE}" = ha ]; then STEP_OF=3; resolve_public_url; finish_converted; return 0; fi
  STEP_OF=13
  case "${STATE}" in
    standalone) fail "no completed --prepare found: .env declares no cluster. Nothing was changed. Run first:
      ./lib/ha-convert.sh --prepare --node-address <this host> --witness <name>=<address> --peer <name>=<address>
  then bring the witness up and run --continue again." ;;
    ha) finish_converted; return 0 ;;
  esac
  NODE_NAME="$(getenv OKYOUIN_NODE_NAME)"; NODE_ADDRESS="$(getenv NODE_ADDRESS)"
  local etcd_name; etcd_name="$(getenv ETCD_NAME)"; etcd_name="${etcd_name:-${NODE_NAME}}"
  local rerun="./lib/ha-convert.sh --continue${IMAGES_ARG:+ --images ${IMAGES_ARG}}"
  STATE_NOTE="The standalone stack was not touched."

  step "the prepare's results and the bundle"
  local k miss=""
  for k in OKYOUIN_NODE_NAME NODE_ADDRESS ETCD_NAME OKYOUIN_CLUSTER_NAME OKYOUIN_CLUSTER_ID DB_HOSTS ETCD_HOSTS \
           ETCD_INITIAL_CLUSTER PG_ALLOW_CIDR POSTGRES_REPLICATION_PASSWORD PATRONI_REST_PASSWORD POSTGRES_PASSWORD; do
    [ -n "$(getenv "$k")" ] || miss="${miss} ${k}"
  done
  [ -z "${miss}" ] || fail "these keys are empty or missing in .env:${miss}. --prepare writes them; nothing was changed.
  Run the same ./lib/ha-convert.sh --prepare … again (it keeps the cluster id), then --continue."
  [ "$(getenv ETCD_CLIENT_SCHEME)" = https ] && [ -s "${CA_DIR}/ca.crt" ] && [ -s "${TLS_DIR}/ca.crt" ] \
    && [ -s "${TLS_DIR}/etcd-server.crt" ] && [ -s "${TLS_DIR}/etcd-server.key" ] \
    || fail "no completed --prepare found (the etcd CA in config/etcd-ca/, this node's leaf in config/etcd-tls/,
  ETCD_CLIENT_SCHEME=https in .env). Nothing was changed. Run ./lib/ha-convert.sh --prepare … first."
  openssl verify -CAfile "${CA_DIR}/ca.crt" "${TLS_DIR}/etcd-server.crt" >/dev/null 2>&1 \
    || fail "config/etcd-tls/etcd-server.crt is not signed by the CA in config/etcd-ca/. Nothing was changed.
  Run ./lib/ha-convert.sh --prepare … again: it issues this node's leaf from the CA again."
  openssl x509 -in "${TLS_DIR}/etcd-server.crt" -noout -text 2>/dev/null | grep -A1 'Subject Alternative Name' \
    | grep -Eq "(IP Address|DNS):${NODE_ADDRESS}(,|$)" \
    || fail "this node's etcd certificate does not cover NODE_ADDRESS=${NODE_ADDRESS}. Nothing was changed.
  Run ./lib/ha-convert.sh --prepare … again with this address: it issues the leaf again."
  local mcount; mcount="$(getenv ETCD_INITIAL_CLUSTER | tr ',' '\n' | grep -c '=' || true)"
  [ "${mcount}" -ge 3 ] || fail "ETCD_INITIAL_CLUSTER declares ${mcount} member(s); HA needs >= 3 (the database nodes and a witness in
  a separate failure domain) or a partition cannot keep a majority. Nothing was changed. Run --prepare again
  with the --witness and every --peer."
  local cfg_err
  cfg_err="$(compose "${F_HA[@]}" config -q 2>&1)" || fail "docker compose rejects this node's HA configuration (its words below). Nothing was changed.
$(printf '%s\n' "${cfg_err}" | sed 's/^/    | /')
  Run ./lib/ha-convert.sh --prepare … again (it writes every key the overlay needs)."
  resolve_public_url
  ok "the prepare is complete; ${mcount} etcd members declared; this node's public address: ${PUBLIC_URL:-system.base_url}"

  step "the images the HA overlay runs"
  # shellcheck source=lib/images.sh
  . "${LIB}/images.sh"
  local ver; ver="$(getenv OKYOUIN_VERSION)"; IMG_ARCHIVE_NAME_HINT="okyouin-images-${ver}.tar.zst"
  local -a refs=() missing=()
  mapfile -t refs < <(compose "${F_HA[@]}" config --images 2>/dev/null | sed '/^$/d' | sort -u)
  [ ${#refs[@]} -gt 0 ] || fail "docker compose named no image for the HA overlay. Nothing was changed. See why:
      docker compose --env-file .env -f docker-compose.yml -f docker-compose.ha.yml config --images"
  if [ -n "${IMAGES_ARG}" ]; then
    case "${IMAGES_ARG}" in /*) ;; *) IMAGES_ARG="${OKYOUIN_CALLER_PWD:-${PWD}}/${IMAGES_ARG}" ;; esac
    img_check_archive "${IMAGES_ARG}" || fail "the image archive was refused (above). Nothing was changed."
    say "  ${IMAGES_ARG##*/}: ${IMG_VERIFY_NOTE}"
    img_load_archive "${IMAGES_ARG}" || fail "the image archive could not be loaded (above). Nothing was changed."
    mapfile -t missing < <(img_missing "${refs[@]}")
    [ ${#missing[@]} -eq 0 ] || { img_refuse_missing archive "${IMAGES_ARG}" "./lib/ha-convert.sh --continue" "${missing[@]}" || true
      fail "the images above are still missing. Nothing was changed except loaded images."; }
  else
    mapfile -t missing < <(img_missing "${refs[@]}")
    if [ ${#missing[@]} -gt 0 ] && [ "${SKIP_PULL:-0}" = 1 ]; then
      img_refuse_missing skip-pull "" "./lib/ha-convert.sh --continue" "${missing[@]}" || true
      fail "the HA overlay's images are not on this host. Nothing was changed."
    elif [ ${#missing[@]} -gt 0 ]; then
      say "  pulling ${missing[*]} from $(img_registries "${missing[@]}") (the running stack is not touched) ..."
      compose "${F_HA[@]}" pull etcd postgres || true
      mapfile -t missing < <(img_missing "${refs[@]}")
      [ ${#missing[@]} -eq 0 ] || { img_refuse_pull_failed "./lib/ha-convert.sh --continue" "${missing[@]}" || true
        fail "the HA overlay's images could not be pulled. Nothing was changed except downloaded layers."; }
    fi
  fi
  ok "every image the HA overlay runs is on this host (${#refs[@]})"

  step "the standalone database, the host ports and the address plan"
  check_data_volume
  running okyouin-db && running okyouin-api || fail "the standalone stack is not running (okyouin-db / okyouin-api). The checks that come next run
  BESIDE the running standalone, and the replicator role is set in its database. Nothing was changed.
  Start it, then run this again:
      ./okyouin up -d
      ${rerun}"
  case "$(db_image)" in *postgres-ha*) fail "okyouin-db runs the HA image ($(db_image)) though .env has no OKYOUIN_HA=1. Nothing was changed.
  Start the standalone again with  ./okyouin up -d , then run this again." ;; esac
  is_primary || fail "the standalone database answers as a read-only standby (pg_is_in_recovery). A convert adopts a
  writable standalone; nothing was changed. Check:  ./okyouin logs --tail 80 postgres"
  # shellcheck source=lib/host-checks.sh
  . "${LIB}/host-checks.sh"
  local busy="" p holders pg_port=5432
  for p in 2379 2380 8008 "${pg_port}"; do
    case "$p" in 2379|2380) running okyouin-etcd && continue ;; esac   # this node's etcd from an earlier run
    local hrc=0; holders="$(hc_port_holders "$p" tcp)" || hrc=$?
    [ "${hrc}" != 2 ] || { warn "ss is not installed: the host ports 2379, 2380, 8008 and ${pg_port} were not checked."; break; }
    [ -z "${holders}" ] || busy="${busy} ${p}/tcp"
  done
  [ -z "${busy}" ] || fail "these host ports, which the HA overlay publishes, are already in use:${busy}. Nothing was changed.
  The overlay could not start after the standalone was stopped. See who holds them:  sudo ss -ltnp 'sport = :<port>'
  Under HA these ports are fixed on every node (Patroni advertises NODE_ADDRESS:5432). Free them, then run this again:
      ${rerun}"
  local prefix clash; prefix="$(getenv EDGE_NET_PREFIX)"; prefix="${prefix:-10.254.90}"
  clash="$(network_clashes "${prefix}.32/27")"
  [ -z "${clash}" ] || fail "the HA network plan ${prefix}.32/27 overlaps another Docker network of this host:
$(printf '%s\n' "${clash}" | sed 's/^/      /')
  Nothing was changed. Set a free EDGE_NET_PREFIX=<a.b.c> in .env, ./okyouin up -d, then --prepare and --continue again."
  ok "standalone running and writable; 2379, 2380, 8008 and ${pg_port} free; ${prefix}.32/27 free"

  step "the replicator role, from .env (inert until a replica connects)"
  STATE_NOTE="The standalone stack is still running; the replicator role may have been created or re-keyed (inert on its own). Run the same command again."
  # Patroni does not create roles when it adopts a data directory (HA-01), and an install
  # older than the HA baseline has none. The password is .env's, always: read by psql from
  # its environment (\getenv), never on a command line.
  ha_replicator_role "${ENV_FILE}" || fail "the replicator role could not be created or re-keyed in the standalone database (its words below).
$(printf '%s\n' "${HA_REPL_ROLE_ERR}" | sed 's/^/    | /')
  The standalone stack is still running. Check  ./okyouin logs --tail 80 postgres , then run this again:
      ${rerun}"
  ok "role replicator: REPLICATION LOGIN, password = POSTGRES_REPLICATION_PASSWORD"

  step "the stack's network on the HA address plan"
  # The HA overlay pins okyouin_default (docker-compose.ha.yml); docker-compose.ha-network.yml
  # is the same block alone. Moved here, on the standalone, so the checks below run from the
  # addresses the converted node uses. One short restart, only when the plan differs.
  # shellcheck source=lib/stack-network.sh
  . "${LIB}/stack-network.sh"
  if stack_network_differs "${ENV_FILE}" "" "${F_NET[@]}"; then
    STATE_NOTE="The standalone stack is being moved to the HA network plan (it restarts once). If it is not running afterwards:  ./okyouin up -d   (back:  ./ha-deconvert.sh --abandon)."
    say "  okyouin_default moves from ${SN_HAVE} to ${SN_WANT}: the standalone restarts once (about a minute) ..."
    docker rm -f okyouin-etcd >/dev/null 2>&1 || true   # an earlier run's etcd holds the old network
    stack_network_reconcile "${ENV_FILE}" "" "${F_NET[@]}" \
      || fail "the stack could not be taken down to move its network (Docker's words above). Nothing was converted.
  Start it again on the plan of this phase:  ./okyouin up -d   then run this again:  ${rerun}"
    compose "${F_NET[@]}" up -d --pull never \
      || fail "the standalone stack did not come back on the HA network plan (Docker's words above). Nothing was converted.
  Find out why:  ./okyouin ps   ·   ./okyouin logs --tail 80 api
  Forward, once it runs (./okyouin up -d):  ${rerun}
  Back to the plain standalone (its old network, the cluster keys out of .env):  ./ha-deconvert.sh --abandon"
    ok "the standalone runs on ${SN_WANT}"
  else
    ok "okyouin_default already has the HA plan"
  fi

  # From here: the checks of taranac's do_convert, beside the running standalone.
  # The probes run the standalone database image as .env names it (a digest pin included).
  HA_PROBE_IMAGE="$(pg_image)"
  # shellcheck source=lib/ha-probe.sh
  . "${LIB}/ha-probe.sh"
  local still; still="$(still_says)"
  STATE_NOTE="${still}"

  step "etcd beside the running standalone, and quorum with the witness"
  # ETCD_INITIAL_CLUSTER declares every future member, but only this node and the witness
  # run now: etcd does not raise its cluster version until every declared member has
  # reported one, and Patroni refuses the 3.0.0 default ("watches are not supported").
  # So the ring is GROWN: started with all declared, the unstarted ones dropped below
  # once quorum is seen, and each re-added by its join (taranac's reasoning, kept).
  local etcd_up_at etcd_ok=""
  etcd_up_at="$(date -u +%s)"
  compose "${F_HA[@]}" up -d --no-deps --pull never etcd \
    || fail "this node's etcd could not be started (Docker's words above). $(still_says) Fix the cause, then run this again:
      ${rerun}"
  for _ in $(seq 1 "${OKYOUIN_CONVERT_ETCD_TRIES:-30}"); do
    docker exec okyouin-etcd etcdctl endpoint health >/dev/null 2>&1 && { etcd_ok=1; break; }
    sleep 2
  done
  if [ -z "${etcd_ok}" ]; then
    still="$(still_says)"; STATE_NOTE="${still} This node's etcd (okyouin-etcd) is running beside it."
    local saidf said="" sid scnt _f _l ssample _ln
    saidf="$(mktemp)"
    docker logs --timestamps --since "${etcd_up_at}" okyouin-etcd > "${saidf}" 2>&1 || true
    while IFS=$'\t' read -r sid scnt _f _l ssample; do
      [ -n "${sid}" ] || continue
      said+=$'\n'"  okyouin-etcd's log: [${sid}] ${scnt}× — $(printf '%s' "${ssample}" | cut -c1-200)"
      if [ "${sid}" = ETCD-ID ]; then
        # Both rings are new during a convert: neither holds anything worth keeping.
        said+=$'\n'"    this node's etcd and the witness's belong to different rings — one kept an etcd volume"
        said+=$'\n'"    from an earlier attempt. Both are new; clear both:"
        said+=$'\n'"      docker rm -f okyouin-etcd && docker volume rm ${PROJECT}_etcd_data            # on this node"
        said+=$'\n'"      ./okyouin down -v --confirm=DELETE-ALL-DATA                                    # on the witness (its etcd only)"
        said+=$'\n'"    then on the witness:  ./okyouin up -d     and here:  ${rerun}"
      else
        while IFS= read -r _ln; do said+=$'\n'"    ${_ln}"; done < <(ha_sig_cure "${sid}")
      fi
    done < <(ha_sig_scan "${saidf}" etcd)
    rm -f "${saidf}"
    [ -z "${said}" ] || fail "this node's etcd did not become healthy, and its own log says why:${said}"
    fail "this node's etcd did not become healthy: it needs quorum (2 of the 3 declared members), so the WITNESS etcd
  must be up FIRST, on its own host, from the kit --prepare made. Bring the witness up, then run this again:
      ${rerun}
  Check:  ./okyouin logs --tail 50 etcd   ·   on the witness:  ./okyouin ps"
  fi
  # Witness-presence guard (taranac #28): another member must have advertised a client URL,
  # or pruning below would strand this node as a 1-member ring the witness never joins.
  local members started_others
  members="$(docker exec okyouin-etcd etcdctl member list 2>/dev/null || true)"
  started_others="$(printf '%s\n' "${members}" \
    | awk -F',' -v me="${etcd_name}" '{u=$5;gsub(/ /,"",u); n=$3;gsub(/^[ \t]+|[ \t]+$/,"",n); if(u!="" && n!=me) c++} END{print c+0}')"
  [ "${started_others:-0}" -ge 1 ] || fail "quorum has not formed with the WITNESS yet (no other etcd member has advertised a client URL).
  Refusing to drop the unstarted members: this node would be left a 1-member ring the witness can never join.
  Bring the witness up (./okyouin up -d there, from the kit), then run this again:
      ${rerun}"
  ok "etcd healthy, quorum with ${started_others} other member(s)"

  step "every started etcd member and this node's own 2379/8008, from the Docker network"
  # Patroni and the api dial ETCD_HOSTS — this node's own NODE_ADDRESS:2379 among them —
  # from okyouin_default, and Patroni its own NODE_ADDRESS:8008 during a switchover. A host
  # firewall admitting only the LAN drops that "hairpin" while every check from the host
  # passes (taranac 1.3.2 / 1.3.3-rc3, field).
  local ca="${TLS_DIR}/ca.crt" url host hport src subnet witness_addr="" findings="" line
  ha_probe_network
  subnet="$(ha_probe_docker_subnet)"
  for url in $(printf '%s\n' "${members}" | awk -F',' '{u=$5; gsub(/ /,"",u); if (u!="") print u}' | tr ',' '\n' | sort -u); do
    host="${url#*://}"; host="${host%%/*}"; hport="${host##*:}"; host="${host%:*}"
    if [ "${host}" = "${NODE_ADDRESS}" ]; then src="the Docker network ${subnet:-${PROJECT}_default}"; else src="${NODE_ADDRESS}"; witness_addr="${witness_addr:-${host}}"; fi
    if ha_probe_etcd "${url}" "${ca}"; then ok "${url}"; continue; fi
    local etcd_said="${PROBE_DETAIL}"
    ha_probe_tcp "${host}" "${hport}" || true
    [ "${PROBE_CLASS}" = ok ] && PROBE_CLASS=other   # the port answers; etcd's own words say why
    findings+=$'\n'"  ✗ ${url} — ${PROBE_CLASS}"
    while IFS= read -r line; do findings+=$'\n'"      | ${line}"; done < <(printf '%s\n' "${etcd_said}" | tail -2)
    while IFS= read -r line; do findings+=$'\n'"      ${line}"; done < <(ha_probe_cure "${host}" "${hport}" "${src}")
  done
  # This node's Patroni does not exist yet: a stand-in listener publishes 8008 the way the
  # overlay will; removed whatever happens (a listener left on 8008 is a Patroni that cannot start).
  local lrc=0
  trap 'ha_probe_listen_stop' EXIT
  ha_probe_listen_start 8008 || lrc=$?
  if [ "${lrc}" = 0 ]; then
    if ha_probe_tcp "${NODE_ADDRESS}" 8008; then
      ok "${NODE_ADDRESS}:8008 (this node's Patroni, as Patroni itself will call it)"
    else
      findings+=$'\n'"  ✗ ${NODE_ADDRESS}:8008 (this node's Patroni, which it calls by this address) — ${PROBE_CLASS}"
      while IFS= read -r line; do findings+=$'\n'"      | ${line}"; done < <(printf '%s\n' "${PROBE_DETAIL}" | tail -2)
    fi
    ha_probe_listen_stop
  else
    # DEVIATION from taranac (which probes what listens there and goes on): before the
    # conversion nothing of OkYouIn's holds 8008, so a holder is foreign and Patroni could
    # not bind it after the standalone was stopped.
    findings+=$'\n'"  ✗ a stand-in listener on this host's port 8008 could not be started — this node's own 8008 could not be checked"
    while IFS= read -r line; do findings+=$'\n'"      | ${line}"; done < <(printf '%s\n' "${PROBE_DETAIL}" | tail -2)
    [ "${lrc}" = 2 ] && findings+=$'\n'"      port 8008 is taken on this host; Patroni needs it: free it (sudo ss -ltnp 'sport = :8008')"
  fi
  trap - EXIT
  if [ -n "${findings}" ]; then
    fail "the Docker network cannot reach every etcd member and this node's own Patroni port — Patroni and the api dial them from there.${findings}
  ${still}
  When the unreachable address is this node's own (${NODE_ADDRESS}), $(ha_probe_self_cure "${NODE_ADDRESS}" "${subnet}")
  Then run this again:
      ${rerun}"
  fi

  step "drop the declared members that have not started (each joins later)"
  STATE_NOTE="${still} This node's etcd runs beside it; members not started yet may have been dropped from the ring (their join re-adds them). Run the same command again."
  # Read again, not reused: a member that started during the probes must not be dropped.
  local prune mid
  members="$(docker exec okyouin-etcd etcdctl member list 2>/dev/null || true)"
  prune="$(printf '%s\n' "${members}" | awk -F',' '{c=$5; gsub(/ /,"",c); if(c==""){id=$1; gsub(/ /,"",id); print id}}')"
  for mid in ${prune}; do
    say "  dropping not-yet-started etcd member ${mid} (its join adds it again) ..."
    docker exec okyouin-etcd etcdctl member remove "${mid}" >/dev/null 2>&1 || true
  done
  ok "ring: $(docker exec okyouin-etcd etcdctl member list 2>/dev/null | awk -F', ' '{printf "%s%s", (NR>1?", ":""), $3}')"

  step "stop the standalone (etcd keeps running)"
  STATE_NOTE="The standalone is being stopped; OKYOUIN_HA is NOT set, Patroni has not touched the data. Start the standalone again:  ./okyouin up -d   (or run this again to convert)."
  compose "${F_NET[@]}" rm -s -f "${BASE_SERVICES[@]}" >/dev/null 2>&1 || true
  if docker inspect okyouin-db >/dev/null 2>&1; then
    fail "the standalone database container okyouin-db is still there after the stop. Nothing was converted
  (OKYOUIN_HA is not set). Start the standalone again:  ./okyouin up -d   then run this again:  ${rerun}"
  fi
  ok "standalone stopped"
  # Patroni rewrites pg_hba.conf from PG_ALLOW_CIDR and the HA network. The standalone's own
  # file is kept beside it in the data directory, for the way back (ha-deconvert.sh): a
  # standalone runs on Docker's network again, which Patroni's file does not admit.
  local img; img="$(pg_image)"
  docker run --rm -v "${PROJECT}_pg_data:/d" "${img}" sh -c \
      '[ -e /d/okyouin-standalone.pg_hba.conf ] || cp -p /d/pg_hba.conf /d/okyouin-standalone.pg_hba.conf' >/dev/null 2>&1 \
    || fail "the standalone's pg_hba.conf could not be kept in the data directory (for the way back). Nothing was
  converted (OKYOUIN_HA is not set). Start the standalone again:  ./okyouin up -d   then run this again:  ${rerun}"

  step "OKYOUIN_HA=1 — Patroni owns this node's data from here"
  # 🔑 Written BEFORE the overlay starts (taranac 1.3.2): an overlay `up` that failed after
  # the adoption, with the marker absent, left a node with no way forward or back. With it
  # every failure from here has both: ./okyouin up -d, or ./ha-deconvert.sh.
  backup_env
  setenv OKYOUIN_HA 1
  ok "marked converted in .env"
  finish_converted
}

# The overlay up and the wait for the primary: the end of --continue, and what a re-run on a
# node already marked converted does again (taranac: ./taranac up -d; here the same command
# continues, so "where it stopped" is never a different command).
finish_converted() {
  NODE_NAME="${NODE_NAME:-$(getenv OKYOUIN_NODE_NAME)}"
  local again="./okyouin cluster status"
  if running okyouin-db && running okyouin-api && is_primary && [ -n "$(db_image | grep postgres-ha || true)" ]; then
    if [ -z "${PUBLIC_URL}" ]; then
      say "this node is converted and its database is the primary already — nothing to do."
      say "  Its public address is not known here (system.base_url empty, no IPv4 address). To set it:"
      say "      ./okyouin cluster public-url --node ${NODE_NAME} --url https://<this node's own name>"
    else
      set_public_url || { STATE_NOTE=""; FAIL_RC=3 fail "this node is converted and the primary, but its public address could not be set (${CLUSTER_PU_ERR}).
  Set it once the api answers:
      ./okyouin cluster public-url --node ${NODE_NAME} --url ${PUBLIC_URL}"; }
      say "this node is converted and its database is the primary already — nothing to do (it answers under ${PUBLIC_URL})."
      fill_empty_base_url
    fi
    say "  status:  ${again}"
    return 0
  fi
  step "the HA overlay (Patroni adopts the data and creates the cluster)"
  STATE_NOTE="OKYOUIN_HA=1 is set: this node's database belongs to Patroni now."
  # The api's mount of the sealed CA must exist before the overlay creates it (a source Docker
  # creates is root-owned); a prepare of an older bundle sealed nothing — sealed here then.
  ha_sealed_dir "${HERE}" || warn "config/etcd-ca-sealed cannot be created (config/ is not writable by $(id -un))"
  # PG_ALLOW_CIDR for the database's every start (HA-16): the mount's directory before the overlay.
  ha_pg_allow_file "${HERE}" "${ENV_FILE}" || warn "PG_ALLOW_CIDR could not be written for the database's restarts: ${HA_PG_ALLOW_ERR}. Once fixed:  ./okyouin up -d"
  if ha_sealed_ca_stale "${HERE}" && ! ha_seal_etcd_ca "${HERE}" "${ENV_FILE}"; then
    warn "the etcd CA was not sealed for this node's backups: ${HA_SEAL_ERR}. Backups go on without it (alert
  'Backup without the etcd CA'). Once the cause is fixed:  ./okyouin seal-etcd-ca"
  fi
  local up_rc=0
  compose "${F_HA[@]}" up -d --pull never || up_rc=$?

  step "this node as the PRIMARY"
  local primary=""
  for _ in $(seq 1 "${OKYOUIN_CONVERT_PRIMARY_TRIES:-60}"); do
    if is_primary; then primary=1; break; fi
    sleep 5
  done
  if [ -z "${primary}" ]; then
    STATE_NOTE=""
    fail "this node's database belongs to Patroni now (OKYOUIN_HA=1 is set), and it did not become the primary
  within the timeout. The usual cause is etcd without quorum (the witness down or unreachable). Check both:
      ./okyouin diagnose --ha
      ./okyouin logs --tail 80 postgres
  Forward — once the cause is fixed (the overlay is merged from now on):
      ./lib/ha-convert.sh --continue        (or ./okyouin up -d)
  Back — to a standalone server (this node keeps its data):
      ./ha-deconvert.sh --force --confirm NO-OTHER-NODES
    then on the witness host:   ./okyouin down -v --confirm=DELETE-ALL-DATA   (its etcd only)"
  fi
  if [ "${up_rc}" -ne 0 ]; then
    STATE_NOTE=""
    FAIL_RC=3 fail "the database is converted and this node is the primary, but the overlay's 'up -d' failed: the
  services Docker names above did not become healthy (its public address is not set yet). Find out why:
      ./okyouin logs --tail 80 api
  Forward — once the cause is fixed:
      ./lib/ha-convert.sh --continue        (or ./okyouin up -d)
  Back — to a standalone server (this node keeps its data):
      ./ha-deconvert.sh
    then on the witness host:   ./okyouin down -v --confirm=DELETE-ALL-DATA   (its etcd only)"
  fi
  step "this node's own public address"
  if [ -z "${PUBLIC_URL}" ]; then
    warn "this node's public address is not known (system.base_url empty, no IPv4 address): it answers under
  system.base_url until it is set:  ./okyouin cluster public-url --node ${NODE_NAME} --url https://<this node's own name>"
  elif set_public_url; then
    ok "${NODE_NAME} answers under ${PUBLIC_URL}"
    fill_empty_base_url
  else
    STATE_NOTE=""
    FAIL_RC=3 fail "the database is converted and this node is the primary, but its public address could not be set
  (${CLUSTER_PU_ERR}). Until it is, this node answers under system.base_url. Set it:
      ./okyouin cluster public-url --node ${NODE_NAME} --url ${PUBLIC_URL}
  (or run  ./lib/ha-convert.sh --continue  again)"
  fi
  STATE_NOTE=""
  if [ -n "${OKYOUIN_WIZARD:-}" ]; then
    # Under the wizard its own done text names the next command (add-node) and the way back: one
    # runbook, not two (S8-05, S8b-04).
    echo "ha-convert: ✅ done — ${NODE_NAME:-this node} is the primary of cluster '$(getenv OKYOUIN_CLUSTER_NAME)' (etcd secured: client TLS + peer auto-TLS)."
    return 0
  fi
  cat <<DONE
ha-convert: ✅ done — ${NODE_NAME:-this node} is the primary of cluster '$(getenv OKYOUIN_CLUSTER_NAME)' (etcd secured: client TLS + peer auto-TLS).
  Status:            ${again}
  Day to day:        ./okyouin ps · ./okyouin logs -f api — the wrapper merges the HA overlay from now on.
  Next nodes:        each declared peer joins with ha-join.sh (its leaf: config/cluster-secrets/etcd/<name>/).
  Back (this node still the only database node):  ./ha-deconvert.sh
  Keep the inter-node link TRUSTED: 5432 and 8008 are not encrypted.
DONE
}

case "${PHASE}" in
  prepare)  prepare ;;
  continue) continue_convert ;;
esac
