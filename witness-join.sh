#!/usr/bin/env bash
# =============================================================================
# witness-join.sh — make THIS host the witness of an OkYouIn HA cluster (B-092, stage HA-07).
# Port of taranac deploy/dist/witness-join.sh (develop 522f14470); --leave since HA-16.
#
# The witness is the cluster's 3rd etcd VOTING member: it runs no PostgreSQL and no OkYouIn,
# only etcd, in a SEPARATE failure domain, so two database nodes keep a majority when one is
# lost. On a database node that holds the etcd CA (the seed right after
# `ha-convert.sh --prepare`, before `--continue`; or any node later):
#   ./lib/cluster-broker.py --role witness --node-name witness --node-address 192.0.2.41
# It prints the command for this host. Here, in an unpacked bundle of the cluster's release:
#   ./witness-join.sh --broker 192.0.2.40:9443 --token <secret> --pin sha256:<fingerprint> \
#                     [--images okyouin-witness-images-X.tar.zst] [--accept-unsynced-clock]
#
# What it does, each step checked before the next:
#   1. refuses a host that is (or was) an OkYouIn database node — an okyouin-db / okyouin-api
#      container, a product .env, or the database volume beside one: losing that host would take
#      a database node AND the tiebreaker at once (and both would publish 2379/2380);
#   2. NTP (etcd leases and TLS validity), the etcd and etcd-agent images (pulled, or from
#      --images), 2379/2380;
#   3. pins the broker's certificate BEFORE saying anything to it; authenticates with
#      HKDF(token, "…auth-v1") — the raw token never travels;
#   4. takes the etcd topology from the broker (never asked of you), refuses a token issued for
#      another machine or a host that is the live witness of ANOTHER cluster;
#   5. makes its OWN etcd key, sends only a CSR, stores the cluster's etcd CA key (0600, for the
#      renewal of its own certificate, HA-18);
#   6. joins the live ring (`member add`, the ring that answer names) or — the order of a new
#      cluster — bootstraps with the declared list and waits for the seed's --continue;
#   7. writes .env WHOLE (every variable docker-compose.witness.yml names, defaults included,
#      checked against the compose file itself) and proves the result.
# A witness holds no database, no master key and no application secret: the broker serves it
# none, and none is written here.
#
# Parameters
#   --broker H:P · --token T · --pin sha256:F    the command the broker printed
#   --images FILE      load the release's witness image archive first (an offline host):
#                      okyouin-witness-images-X.tar.zst (etcd and its agent); given the full
#                      okyouin-images-X, the witness archive beside it is taken when there is one.
#                      Refused when Docker's disk lacks room (+256 MiB). SKIP_PULL=1 pulls nothing
#   --accept-unsynced-clock   the clock is kept by other means than NTP (checked by you)
#   --print-auth       with --token: print the X-OkYouIn-Join-Auth value it derives, then exit
#   --leave [--confirm NOT-A-MEMBER]   this host STOPS being the witness, after
#                      `./okyouin cluster remove-witness` on a database node: its etcd goes down with
#                      its state, its key material and OkYouIn's witness images are deleted, .env is
#                      retired as .env.left-<UTC>. Refused while the ring still lists this host; when
#                      no database node answers, only with --confirm NOT-A-MEMBER. Exit 0 / 1 / 2.
#   ADDRESS_NOT_LOCAL_OK=1 (environment)  this host is reached at the named address through NAT
#
# DEVIATIONS from taranac: --leave removes only images under OkYouIn's prefix (the etcd-agent's is one
# of them); the CA key is opened with the host's python3-cryptography, not inside the etcd-agent
# image (HA-07's way, kept by HA-18; the agent image is checked in step 2 all the same); the time zone is
# not asked (a witness carries neither schedules nor PostgreSQL/Patroni traffic, only TLS etcd);
# the ring a joining member starts with is the one `member add` prints; the witness kit of
# ha-convert.sh --prepare is the hand-carried alternative of the same result.
# =============================================================================
set -euo pipefail

HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
cd "${HERE}"
ENV_FILE="${HERE}/.env"
COMPOSE_FILE="docker-compose.witness.yml"
TLS_DIR="${HERE}/config/etcd-tls"
CA_DIR="${HERE}/config/etcd-ca"
ETCD_CONTAINER="okyouin-witness-etcd"
ETCD_VOLUME="okyouin-witness_etcd_data"    # compose project okyouin-witness + etcd_data
JOIN_TAG=witness-join
ADMIT="./lib/cluster-broker.py --role witness --node-name <witness name> --node-address <this host>   (on a database node of the cluster)"

IMAGES_ARG=""; PRINT_AUTH=""; CLOCK_OK=""; _broker=""; _token=""; _pin=""; LEAVE=""; CONFIRM=""
usage() { awk 'NR > 2 && /^# =====/ { exit } NR > 2 { sub(/^# ?/, ""); print }' "$0"; }
need_arg() { [ $# -ge 2 ] && [ -n "$2" ] || { echo "witness-join: $1 needs a value (./witness-join.sh --help)" >&2; exit 2; }; }
while [ $# -gt 0 ]; do
  case "$1" in
    --broker)     need_arg "$@"; _broker="$2"; shift 2 ;;
    --token)      need_arg "$@"; _token="$2"; shift 2 ;;
    --token=*)    _token="${1#--token=}"; shift ;;
    --pin)        need_arg "$@"; _pin="$2"; shift 2 ;;
    --images)     need_arg "$@"; IMAGES_ARG="$2"; shift 2 ;;
    --images=*)   IMAGES_ARG="${1#--images=}"; shift ;;
    --accept-unsynced-clock) CLOCK_OK=1; shift ;;
    --print-auth) PRINT_AUTH=1; shift ;;
    --leave)      LEAVE=1; shift ;;
    # Every other step takes --yes (S8-14); nothing here asks, so it changes nothing.
    --yes|-y)     shift ;;
    --confirm)    need_arg "$@"; CONFIRM="$2"; shift 2 ;;
    --confirm=*)  CONFIRM="${1#--confirm=}"; shift ;;
    -h|--help)    usage; exit 0 ;;
    *) echo "witness-join: unknown argument: $1 (./witness-join.sh --help)" >&2; exit 2 ;;
  esac
done

# =============================================================================
# --leave — this host stops being the witness (B-092 HA-16; port of taranac witness-join.sh --leave)
# =============================================================================
# The other half of `./okyouin cluster remove-witness`: that command takes this member out of the
# ring; it cannot (and must not) reach in here and stop the etcd that runs on this machine. Left
# running, a removed etcd starts, is turned away, exits and is restarted forever — harmless, but
# the leader reports it (cluster:departed_witness_running) until this has run.
# Refused while the ring still lists this host (stopping a voting member is not leaving): asked
# of the DATABASE nodes' endpoints from this .env, never of this host's own etcd. When none answers,
# only with --confirm NOT-A-MEMBER. Nothing here is kept: a witness holds Raft membership, its own
# etcd key pair and the cluster's etcd CA key — no database, no master key. So the compose project
# goes down WITH its volume, the key material is deleted, OkYouIn's witness images go (only those
# under OKYOUIN_IMAGE_PREFIX that no container uses), and .env is renamed .env.left-<UTC> (the
# record of which cluster this machine served; the wrapper then sees no installation).
if [ -n "${LEAVE}" ]; then
  envv() { grep -aE "^$1=" "${ENV_FILE}" 2>/dev/null | tail -1 | cut -d= -f2- | tr -d '\r' || true; }
  lfail() { echo "witness-join: ✗ $*" >&2; exit 1; }
  lok() { echo "witness-join:     ✓ $*"; }
  if [ ! -f "${ENV_FILE}" ]; then
    left="$(ls -1t "${ENV_FILE}".left-* 2>/dev/null | head -1 || true)"
    if [ -n "${left}" ]; then
      echo "witness-join: this host already left its cluster — its .env was retired as $(basename "${left}"). Nothing to do."
      exit 0
    fi
    lfail "there is no .env here, so this host is not a witness — there is nothing to leave.
  Run this in the bundle directory of the witness host (where docker-compose.witness.yml is)."
  fi
  if grep -Eq '^[[:space:]]*(export[[:space:]]+)?(POSTGRES_PASSWORD|SECRET_KEY|RADIUS_INTERNAL_TOKEN)[[:space:]]*=' "${ENV_FILE}" \
     || [ "$(envv OKYOUIN_ROLE)" != witness ]; then
    lfail "this host is an OkYouIn DATABASE node (or no witness), not the witness — --leave is only for the witness.
  To take a database node out of its cluster, on a node that stays:  ./okyouin cluster remove-node --node <its name>"
  fi
  [ -f "${HERE}/lib/ha-compose.sh" ] || lfail "ha-compose.sh is missing from this bundle (${HERE}). Nothing was changed. Unpack the release bundle over it again."
  # shellcheck source=lib/ha-compose.sh
  . "${HERE}/lib/ha-compose.sh"
  command -v docker >/dev/null 2>&1 || lfail "docker is not installed on this host, so there is nothing running to stop."
  W_SELF="$(envv NODE_ADDRESS)"; W_NAME="$(envv ETCD_NAME)"
  W_IMG="$(ha_etcd_image "${ENV_FILE}")"
  W_PREFIX="$(envv OKYOUIN_IMAGE_PREFIX)"; W_PREFIX="${W_PREFIX:-ghcr.io/taranaclabs/okyouin}"

  echo "witness-join: [1] asking the cluster's database nodes whether this host is still in the ring …"
  ringf="$(mktemp)"
  if ha_ring_from_peers "${HERE}" "${ENV_FILE}" "${ringf}"; then
    if grep -qF "//${W_SELF}:2380" "${ringf}"; then
      rm -f "${ringf}"
      lfail "this host (${W_SELF}) is STILL a voting member of the ring (asked at ${HA_RING_EP}) — leaving now would be a
  member going down, not leaving. Nothing was changed. On any database node of the cluster, first:
    ./okyouin cluster remove-witness
  then run this again here."
    fi
    lok "the ring (asked at ${HA_RING_EP}) no longer lists ${W_SELF} — it is safe to go"
  elif [ "${CONFIRM}" = NOT-A-MEMBER ]; then
    echo "witness-join:     · none of the database nodes answered (${HA_RING_TRIED:-no endpoint in .env}) — going on on your confirmation"
  else
    rm -f "${ringf}"
    lfail "none of the cluster's database nodes answered (${HA_RING_TRIED:-no endpoint in .env}), so whether this host is
  still a member of the ring cannot be checked. Nothing was changed. If the cluster is merely unreachable from
  here, fix that and run this again — leaving while still a member takes a vote away from the cluster.
  If you HAVE removed this witness (./okyouin cluster remove-witness on a database node), or that cluster is
  gone for good, say so:
    ./witness-join.sh --leave --confirm NOT-A-MEMBER"
  fi
  rm -f "${ringf}"

  echo "witness-join: [2] stopping the witness etcd and deleting its state …"
  [ -f "${HERE}/${COMPOSE_FILE}" ] || lfail "${COMPOSE_FILE} is missing from ${HERE} — run this in the witness bundle directory."
  WCOMPOSE=(docker compose --project-directory "${HERE}" --env-file "${ENV_FILE}" -f "${HERE}/${COMPOSE_FILE}")
  # Read while .env still names them; removed last (etcdctl below still runs from the etcd image).
  W_IMAGES="$("${WCOMPOSE[@]}" config --images 2>/dev/null || true)"
  "${WCOMPOSE[@]}" down -v --remove-orphans || lfail "docker compose could not take the witness down (above). Nothing else was changed; run this again."
  # What 'down' left (a container under another name of the project, a volume still held) is
  # removed here; a failure names Docker's words and the same command again (never a docker line).
  if docker inspect "${ETCD_CONTAINER}" >/dev/null 2>&1; then
    out="$(docker rm -f "${ETCD_CONTAINER}" 2>&1)" || lfail "the container ${ETCD_CONTAINER} is still there after 'down' and could not be removed: ${out}
  Once Docker can remove it, run this again:  ./witness-join.sh --leave${CONFIRM:+ --confirm ${CONFIRM}}"
  fi
  if docker volume inspect "${ETCD_VOLUME}" >/dev/null 2>&1; then
    out="$(docker volume rm "${ETCD_VOLUME}" 2>&1)" || lfail "the etcd volume ${ETCD_VOLUME} could not be removed: ${out}
  Once nothing uses it (Docker names the container above), run this again:  ./witness-join.sh --leave${CONFIRM:+ --confirm ${CONFIRM}}"
  fi
  lok "container ${ETCD_CONTAINER} and volume ${ETCD_VOLUME} removed"
  # The departure record remove-witness left for the leader: this host is what it waited for.
  CLEANED_RECORD=""
  if [ -n "${HA_RING_EP}" ] && [ -n "${W_SELF}" ]; then
    tls=(); [ ! -s "${TLS_DIR}/ca.crt" ] || tls=(-v "${TLS_DIR}:/tls:ro")
    if docker run --rm ${tls[@]+"${tls[@]}"} "${W_IMG}" etcdctl --endpoints="${HA_RING_EP}" ${tls[@]+--cacert=/tls/ca.crt} \
         --command-timeout=5s del "/okyouin/departed/${W_SELF}" >/dev/null 2>&1 </dev/null; then
      CLEANED_RECORD=1
    fi
    [ -z "${W_NAME}" ] || docker run --rm ${tls[@]+"${tls[@]}"} "${W_IMG}" etcdctl --endpoints="${HA_RING_EP}" ${tls[@]+--cacert=/tls/ca.crt} \
         --command-timeout=5s del "/okyouin/update/members/${W_NAME}" >/dev/null 2>&1 </dev/null || true
  fi

  echo "witness-join: [3] retiring this host's witness identity …"
  # A file Docker wrote as root is removed through a one-off container of the etcd image (still
  # here: the images go last) — no sudo line for the operator.
  rm_key_file() {  # <dir> <name>
    rm -f "$1/$2" 2>/dev/null && return 0
    docker run --rm --network none --user 0 -v "$1:/d" --entrypoint rm "${W_IMG}" -f "/d/$2" >/dev/null 2>&1 </dev/null
    [ ! -e "$1/$2" ]
  }
  removed_tls=""; undeleted=""
  for f in etcd-server.key etcd-server.crt ca.crt; do
    [ -e "${TLS_DIR}/${f}" ] || continue
    if rm_key_file "${TLS_DIR}" "${f}"; then removed_tls="${removed_tls:+${removed_tls}, }${f}"
    else undeleted="${undeleted} config/etcd-tls/${f}"; fi
  done
  removed_ca=""
  for f in ca.key ca.crt next.key next.crt; do
    [ -e "${CA_DIR}/${f}" ] || continue
    if rm_key_file "${CA_DIR}" "${f}"; then removed_ca="${removed_ca:+${removed_ca}, }${f}"
    else undeleted="${undeleted} config/etcd-ca/${f}"; fi
  done
  [ -z "${undeleted}" ] || lfail "could not delete${undeleted} (neither as $(id -un) nor through Docker). The witness etcd is already
  stopped and its state deleted; .env is still in place, so the same command finishes the job once these
  files can be deleted (are they on a read-only or foreign mount?):  ./witness-join.sh --leave --confirm NOT-A-MEMBER"
  # OkYouIn's own images only (its name prefix): never an image of anyone else's, never one a
  # container still uses.
  removed_img=0; kept_img=""; seen_ids=" "
  for ref in ${W_IMAGES}; do
    case "${ref}" in "${W_PREFIX}-"*) ;; *) continue ;; esac
    id="$(docker image inspect --format '{{.Id}}' "${ref}" 2>/dev/null)" || continue
    case "${seen_ids}" in *" ${id} "*) continue ;; esac
    seen_ids="${seen_ids}${id} "
    if [ -n "$(docker ps -aq --filter "ancestor=${id}" 2>/dev/null)" ]; then kept_img="${kept_img:+${kept_img}, }${ref} (a container uses it)"
    elif docker rmi "${ref}" >/dev/null 2>&1; then removed_img=$((removed_img + 1))
    else kept_img="${kept_img:+${kept_img}, }${ref}"; fi
  done
  LEFT="${ENV_FILE}.left-$(date -u +%Y%m%dT%H%M%SZ)"
  mv -f "${ENV_FILE}" "${LEFT}" || lfail "could not rename .env to ${LEFT##*/} (is ${HERE} writable by $(id -un)?). Everything else is done;
  run this again once it is:  ./witness-join.sh --leave --confirm NOT-A-MEMBER"
  lok ".env retired as ${LEFT##*/}"
  if [ -n "${removed_tls}" ]; then tls_line="its own etcd certificate and key in config/etcd-tls (${removed_tls})"
  else tls_line="no etcd certificate was left in config/etcd-tls"; fi
  cat <<LEFTMSG

witness-join: this host is no longer the cluster's witness. Cleaned up:
  · the witness etcd container (${ETCD_CONTAINER}) and its state (${ETCD_VOLUME})
  · ${tls_line}
  · .env → ${LEFT##*/}  (kept as the record of which cluster it served)
LEFTMSG
  [ -z "${removed_ca}" ] || echo "  · the cluster's etcd CA key in config/etcd-ca (${removed_ca})"
  [ "${removed_img}" -eq 0 ] || echo "  · the witness's images (${removed_img})"
  [ -z "${kept_img}" ] || echo "  · left in place: ${kept_img}"
  if [ -n "${CLEANED_RECORD}" ]; then
    echo "  · the cluster's departure record for ${W_SELF} — its alert clears within a minute"
  elif [ -n "${HA_RING_EP}" ]; then
    echo "  · the cluster's departure record could not be cleared from here, so its leader keeps reporting"
    echo "    ${W_SELF}. Clear it on any database node:   ./okyouin cluster remove-witness --forget ${W_SELF}"
  else
    # No database node answered (S8-15: after ha-deconvert there is no cluster left to clear it in).
    echo "  · no database node answered, so no departure record was cleared. Nothing to do if that cluster is"
    echo "    gone (ha-deconvert.sh ran on its last node). Only if it still runs, on one of its database nodes:"
    echo "        ./okyouin cluster remove-witness --forget ${W_SELF}"
  fi
  cat <<'LEFTEND'

  Nothing of the cluster's is left here: a witness never held its data, and the one key it did hold
  (the etcd CA's) is gone with its certificate. This machine can be reused or switched off; the
  bundle directory is yours to delete (rm -rf it).
LEFTEND
  exit 0
fi

for f in lib/ha-join-common.sh lib/host-checks.sh lib/ha-probe.sh lib/images.sh lib/ha-etcd-ca.sh "${COMPOSE_FILE}"; do
  [ -f "${HERE}/${f}" ] || { echo "witness-join: ✗ ${f} is missing from this bundle (${HERE}). Nothing was changed. Unpack the release
  bundle of the cluster's version on this host (a fresh directory is fine) and run the command from there." >&2; exit 1; }
done
# shellcheck source=lib/ha-join-common.sh
. "${HERE}/lib/ha-join-common.sh"
# shellcheck source=lib/host-checks.sh
. "${HERE}/lib/host-checks.sh"
# shellcheck source=lib/ha-probe.sh
. "${HERE}/lib/ha-probe.sh"
BROKER="${_broker}"; TOKEN="${_token}"; PIN="${_pin}"
envv() { grep -aE "^$1=" "${ENV_FILE}" 2>/dev/null | tail -1 | cut -d= -f2- | tr -d '\r' || true; }

on_exit() {
  local rc=$?
  if [ "${rc}" -ne 0 ]; then broker_complete false "failed at step [${STEP_N}] ${STEP:-start} (exit ${rc})" || true; fi
  [ -z "${WORK}" ] || rm -rf "${WORK}"
  return 0
}
trap on_exit EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

if [ -n "${PRINT_AUTH}" ]; then
  [ -n "${TOKEN}" ] || { echo "witness-join: --print-auth needs --token <secret>." >&2; exit 2; }
  hkdf_b64 "${TOKEN}" "${JOIN_INFO_AUTH}"; echo
  exit 0
fi
join_check_channel_args "${ADMIT}"
join_work_dir

# =============================================================================
step "checking this host is a suitable witness"
join_require_tools
for c in okyouin-db okyouin-api; do
  if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "${c}"; then
    fail "this host runs OkYouIn (it has an '${c}' container), so it cannot be the witness.
  Why: the arbiter must live in a SEPARATE failure domain from the database nodes — losing this host would take a
  database node and the tiebreaker at once, exactly the event the witness is for; both would also publish 2379/2380.
  How: run this on a third host (a small VM is enough — the witness stores kilobytes)."
  fi
done
if [ -f "${ENV_FILE}" ] && grep -Eq '^[[:space:]]*(export[[:space:]]+)?(POSTGRES_PASSWORD|SECRET_KEY|RADIUS_INTERNAL_TOKEN)[[:space:]]*=' "${ENV_FILE}"; then
  fail "this directory's .env is an OkYouIn server's (it carries the product's keys), so this host is a database node
  whose stack is merely stopped. The witness belongs on a THIRD machine: unpack the release bundle there and run the
  command the broker printed. (If this server is a cluster node, start it again: ./okyouin up -d)"
fi
if docker volume inspect okyouin_pg_data >/dev/null 2>&1; then
  note "a database volume of an earlier OkYouIn install is still here (okyouin_pg_data); the witness does not use it"
fi
ok "no OkYouIn server on this host; docker + compose, curl (--pinnedpubkey), openssl, python3-cryptography"

step "the clock, the etcd and etcd-agent images and the ports 2379/2380"
JOIN_CLOCK=""
join_check_clock "${CLOCK_OK}"
# The upstream etcd under OkYouIn's own name (N1: the release archive carries it only so), with
# the image prefix this bundle was built for (.env.example, stamped by build-release.sh).
W_PREFIX="${OKYOUIN_IMAGE_PREFIX:-$(envv OKYOUIN_IMAGE_PREFIX)}"
[ -n "${W_PREFIX}" ] || W_PREFIX="$(grep -aE '^OKYOUIN_IMAGE_PREFIX=' "${HERE}/.env.example" 2>/dev/null | tail -1 | cut -d= -f2- | tr -d '\r' || true)"
W_ETCD_IMAGE="${OKYOUIN_ETCD_IMAGE:-$(envv OKYOUIN_ETCD_IMAGE)}"; W_ETCD_IMAGE="${W_ETCD_IMAGE:-${W_PREFIX:-ghcr.io/taranaclabs/okyouin}-etcd:v3.5.17}"
# shellcheck source=lib/images.sh
. "${HERE}/lib/images.sh"
IMG_ARCHIVE_NAME_HINT="okyouin-witness-images-$(join_bundle_version).tar.zst"
if [ -n "${IMAGES_ARG}" ]; then
  IMAGES_ARG="$(img_witness_archive "$(img_abs_path "${IMAGES_ARG}" "${OKYOUIN_CALLER_PWD:-${PWD}}")")"
  img_check_archive "${IMAGES_ARG}" || fail "the image archive was refused (above)."
  note "${IMAGES_ARG##*/}: ${IMG_VERIFY_NOTE}"
  img_check_space "${IMAGES_ARG}" 256 || fail "not enough free disk for the images (above).$(img_witness_hint "${IMAGES_ARG}")"
  img_load_archive "${IMAGES_ARG}" || fail "the image archive could not be loaded (above)."
fi
# HA-18: the etcd agent beside it (renews this witness's leaf), this bundle's release under the
# same prefix — present BEFORE the ring is touched, as taranac has it (a refusal after `member
# add` would leave the cluster on a quorum of 2 of 3 until the join is repeated).
W_AGENT_IMAGE="${W_PREFIX:-ghcr.io/taranaclabs/okyouin}-etcd-agent:$(join_bundle_version)"
for w_img in "${W_ETCD_IMAGE}" "${W_AGENT_IMAGE}"; do
  [ -n "$(img_missing "${w_img}")" ] || continue
  if [ "${SKIP_PULL:-0}" = 1 ]; then
    img_refuse_missing skip-pull "" "./witness-join.sh …" "${w_img}" || true
    fail "the image ${w_img} is not on this host."
  fi
  docker pull -q "${w_img}" >/dev/null || true
  [ -z "$(img_missing "${w_img}")" ] || { img_refuse_pull_failed "./witness-join.sh …" "${w_img}" || true; fail "the image ${w_img} could not be pulled."; }
done
busy=""
if ! docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "${ETCD_CONTAINER}"; then
  for p in 2379 2380; do
    hrc=0; holders="$(hc_port_holders "${p}" tcp)" || hrc=$?
    [ "${hrc}" != 2 ] || { warn "ss is not installed: the host ports 2379/2380 were not checked."; break; }
    [ -z "${holders}" ] || busy="${busy} ${p}/tcp"
  done
fi
[ -z "${busy}" ] || fail "these host ports, which the witness's etcd publishes, are in use:${busy}.
  See who holds them:  sudo ss -ltnp 'sport = :<port>'  — free them, then run the same command again."
ok "etcd image ${W_ETCD_IMAGE}, etcd-agent image ${W_AGENT_IMAGE}; 2379 and 2380 free"

step "verifying the broker's certificate fingerprint against --pin"
broker_pin "${ADMIT}"
ok "${BROKER} presents exactly the certificate the broker printed"

step "fetching the cluster's etcd topology from the broker"
broker_post /join/config "{\"bundle_version\": \"$(join_bundle_version)\"}" "${ADMIT}"
eval "$(JSON_FILE="${BROKER_RESP}" python3 - <<'PY'
import json, os, shlex, sys

with open(os.environ["JSON_FILE"], encoding="utf-8") as fh:
    cfg = json.load(fh).get("config") or {}
for key in ("OKYOUIN_CLUSTER_NAME", "OKYOUIN_CLUSTER_ID", "OKYOUIN_VERSION", "ETCD_HOSTS", "ETCD_INITIAL_CLUSTER",
            "ETCD_CLIENT_SCHEME", "NODE_NAME", "NODE_ADDRESS", "NODE_ROLE", "SEED_CONTINUES"):
    sys.stdout.write("CFG_%s=%s\n" % (key, shlex.quote(str(cfg.get(key, "")))))
PY
)" || fail "the broker's configuration answer could not be read. Look at the broker's console."
[ -n "${CFG_NODE_NAME}" ] && [ -n "${CFG_NODE_ADDRESS}" ] || fail "the broker did not say who this witness is meant to be. Start it again (${ADMIT})."
[ "${CFG_NODE_ROLE}" = witness ] || fail "the broker was started for a DATABASE node (role '${CFG_NODE_ROLE}'), not a witness. A database node runs
  OkYouIn and ha-join.sh; this script sets up an etcd arbiter only. Start the broker again with --role witness."
[ -n "${CFG_OKYOUIN_CLUSTER_ID}" ] && [ -n "${CFG_ETCD_INITIAL_CLUSTER}" ] || fail "the broker served no cluster identity / etcd topology: its node has not run ./lib/ha-convert.sh --prepare."
[ "${CFG_ETCD_CLIENT_SCHEME}" = https ] || fail "the cluster's etcd client scheme is '${CFG_ETCD_CLIENT_SCHEME:-unset}', not https; OkYouIn clusters are always secured. Check the broker node's .env."
[ "$(join_bundle_version)" = "${CFG_OKYOUIN_VERSION}" ] || fail "this bundle is $(join_bundle_version), the cluster runs ${CFG_OKYOUIN_VERSION}. Unpack okyouin-bundle-${CFG_OKYOUIN_VERSION}.tar.gz on this host in a fresh
  directory and run the same command from there."
W_NAME="${CFG_NODE_NAME}"; W_ADDR="${CFG_NODE_ADDRESS}"; W_ID="${CFG_OKYOUIN_CLUSTER_ID}"
W_PEER="https://${W_ADDR}:2380"
ok "cluster '${CFG_OKYOUIN_CLUSTER_NAME}' (${W_ID}); this member is '${W_NAME}' at ${W_ADDR}"

step "checking that this host is the machine the broker named, and serves no other cluster"
mine="$(envv NODE_ADDRESS)"
if [ -n "${mine}" ] && [ "${mine}" != "${W_ADDR}" ]; then
  vm=0; join_address_is_local "${mine}" || vm=$?
  vw=0; join_address_is_local "${W_ADDR}" || vw=$?
  if [ "${vm}" = 1 ] && [ "${vw}" = 0 ]; then
    note "this host's address changed (${mine} → ${W_ADDR}) — joining under the new one"
  else
    fail "this command was issued for a DIFFERENT machine.
      the broker named:  ${W_NAME} (${W_ADDR})
      this host is:      $(envv ETCD_NAME) (${mine}), by its .env
  Run it on ${W_ADDR}, or start the broker for THIS host: --role witness --node-address ${mine}"
  fi
fi
NAT=""; al=0; join_address_is_local "${W_ADDR}" || al=$?
if [ "${al}" = 1 ]; then
  [ "${ADDRESS_NOT_LOCAL_OK:-}" = 1 ] || [ "$(envv ADDRESS_NOT_LOCAL_OK)" = 1 ] || fail "the broker named ${W_NAME} (${W_ADDR}), but no interface of this host has that address.
  Almost always the command was pasted on the wrong machine: run it on ${W_ADDR}.
  If the cluster really reaches THIS host at ${W_ADDR} (NAT in front of it), say so and run it again:
      ADDRESS_NOT_LOCAL_OK=1 ./witness-join.sh …   (the same arguments)"
  NAT=1; note "${W_ADDR} is not an address of this host — going on because ADDRESS_NOT_LOCAL_OK=1 (kept in .env)"
fi
their_id="$(envv OKYOUIN_CLUSTER_ID)"
if [ -n "${their_id}" ] && [ "${their_id}" != "${W_ID}" ] \
   && docker exec "${ETCD_CONTAINER}" etcdctl --command-timeout=5s endpoint health >/dev/null 2>&1 </dev/null; then
  fail "this host is the live witness of ANOTHER cluster — '$(envv OKYOUIN_CLUSTER_NAME)' (${their_id}), not '${CFG_OKYOUIN_CLUSTER_NAME}' (${W_ID}).
  Joining here would take that cluster's arbiter away without a word to it. Run this on the host meant to be this
  cluster's witness; or, when that other cluster is gone or has another witness, stop this one first:
      ./okyouin down -v --confirm=DELETE-ALL-DATA      (its etcd only)"
fi
[ -z "${their_id}" ] || [ "${their_id}" = "${W_ID}" ] || note "this host was the witness of cluster ${their_id}, whose etcd no longer answers — taking it over"
ok "this host is ${W_ADDR}, and it is not the live witness of another cluster"

step "obtaining this witness's etcd certificate (its key stays here, only a request travels)"
STAGE="${WORK}/stage"; ( umask 077; mkdir -p "${STAGE}" )
CSR_PATH="$(bash "${HERE}/lib/ha-etcd-ca.sh" make-csr "${STAGE}" "okyouin-etcd-${W_NAME}")" \
  || fail "could not make this witness's etcd key and request (openssl, above)."
CSR_BODY="$(CSR_FILE="${CSR_PATH}" python3 -c 'import json, os, sys; sys.stdout.write(json.dumps({"csr": open(os.environ["CSR_FILE"], encoding="utf-8").read()}))')"
broker_post /join/sign-csr "${CSR_BODY}" "${ADMIT}"
json_field "${BROKER_RESP}" certificate > "${STAGE}/etcd-server.crt"
json_field "${BROKER_RESP}" ca > "${STAGE}/ca.crt"
rm -f "${CSR_PATH}"
grep -q 'BEGIN CERTIFICATE' "${STAGE}/etcd-server.crt" || fail "the broker's answer held no certificate. Look at its console."
openssl verify -CAfile "${STAGE}/ca.crt" "${STAGE}/etcd-server.crt" >/dev/null 2>&1 || fail "the signed certificate does not verify against the CA the broker returned."
[ "$(openssl x509 -noout -pubkey -in "${STAGE}/etcd-server.crt" 2>/dev/null)" = "$(openssl pkey -pubout -in "${STAGE}/etcd-server.key" 2>/dev/null)" ] \
  || fail "the signed certificate does not match the key made here; run the same command again."
broker_post /join/etcd-ca '{}' "${ADMIT}"
blob="$(json_field "${BROKER_RESP}" etcd_ca_key)"
[ -n "${blob}" ] || fail "the broker's answer held no etcd CA key. Look at its console."
( umask 077; unwrap_secret "${TOKEN}" "${blob}" > "${STAGE}/ca.key" ) || fail "the etcd CA key could not be unwrapped (above)."
[ "$(openssl pkey -pubout -in "${STAGE}/ca.key" 2>/dev/null)" = "$(openssl x509 -noout -pubkey -in "${STAGE}/ca.crt" 2>/dev/null)" ] \
  || fail "the CA key the broker sent does not belong to the CA that signed this witness's certificate."
ok "etcd certificate signed for ${W_ADDR}; the cluster's CA key checked against it"

step "looking for an etcd ring that is already running"
join_etcdctl_tls "${STAGE}"
EP=""
for hp in $(printf '%s' "${CFG_ETCD_HOSTS}" | tr ',' ' '); do
  [ "${hp%:*}" = "${W_ADDR}" ] && continue
  if join_etcdctl "${W_ETCD_IMAGE}" "https://${hp}" endpoint health >/dev/null 2>&1; then EP="https://${hp}"; break; fi
done
if [ -n "${EP}" ]; then
  W_STATE=existing; ok "a live ring answers at ${EP} — this witness is added to it"
else
  W_STATE=new
  ok "no member answers yet — this witness bootstraps the ring with the declared members and waits for the seed"
  note "that is the order of a NEW cluster: the witness is live BEFORE the seed converts its database."
  note "If the database nodes ARE already running, stop here: none of ${CFG_ETCD_HOSTS} answered on 2379 (a firewall?),"
  note "and bootstrapping 'new' beside a running ring forms a SECOND ring that never merges."
fi

# A leftover etcd volume is stale membership — except when the live ring already lists this host
# as a started member (an interrupted earlier run): wiping it then strands the ring (taranac).
KEEP=""
if docker volume inspect "${ETCD_VOLUME}" >/dev/null 2>&1; then
  if [ -n "${EP}" ]; then
    join_etcdctl "${W_ETCD_IMAGE}" "${EP}" member list 2>/dev/null \
      | awk -F', ' -v p="${W_PEER}" '$2 == "started" && $3 != "" && index($4, p) { f = 1 } END { exit !f }' && KEEP=1
  elif [ "$(envv OKYOUIN_CLUSTER_ID)" = "${W_ID}" ]; then
    KEEP=1
  fi
fi

changing "This host CHANGED: it is becoming the witness (config/etcd-tls, config/etcd-ca, .env; .env.bak-* holds a previous .env). Run the same command again with a fresh broker command to go on."
mkdir -p "${TLS_DIR}" "${CA_DIR}"
if ! { [ -w "${TLS_DIR}" ] && [ -w "${CA_DIR}" ]; }; then
  # Docker created it as root on an earlier start: given back through a one-off root container of
  # the etcd image (loaded by now) — no sudo line for the operator.
  docker run --rm --network none --user 0 -v "${HERE}/config:/c" --entrypoint chown "${W_ETCD_IMAGE}" -R "$(id -u):$(id -g)" /c >/dev/null 2>&1 </dev/null || true
  [ -w "${TLS_DIR}" ] && [ -w "${CA_DIR}" ] || fail "config/etcd-tls or config/etcd-ca is not writable by $(id -un): Docker created it as root on an earlier start,
  and the etcd image could not give it back. Run the same command again (with --images <archive>) and a fresh broker command."
fi
if [ -n "${KEEP}" ]; then
  step "keeping this host's etcd state"
  ok "the ring lists this host already (an earlier run got this far) — it rejoins with the state it has"
elif docker volume inspect "${ETCD_VOLUME}" >/dev/null 2>&1; then
  step "removing this host's previous etcd state"
  docker rm -f "${ETCD_CONTAINER}" >/dev/null 2>&1 || true
  docker volume rm "${ETCD_VOLUME}" >/dev/null 2>&1 \
    || fail "could not remove the etcd volume ${ETCD_VOLUME} — a container still uses it: $(docker ps -a --filter "volume=${ETCD_VOLUME}" --format '{{.Names}}' 2>/dev/null | paste -sd' ' -)
  (a witness stores only Raft membership). Stop that container, then run the same command again with a fresh broker command."
  ok "previous etcd state removed — this member joins with a clean slate"
fi
cp -f "${STAGE}/ca.crt" "${STAGE}/etcd-server.crt" "${TLS_DIR}/"
( umask 077; cp -f "${STAGE}/etcd-server.key" "${TLS_DIR}/etcd-server.key" )
chmod 644 "${TLS_DIR}/ca.crt" "${TLS_DIR}/etcd-server.crt"; chmod 600 "${TLS_DIR}/etcd-server.key"
chmod 700 "${CA_DIR}"; cp -f "${STAGE}/ca.crt" "${CA_DIR}/ca.crt"; chmod 644 "${CA_DIR}/ca.crt"
( umask 077; cp -f "${STAGE}/ca.key" "${CA_DIR}/ca.key" ); chmod 600 "${CA_DIR}/ca.key"
rm -f "${CA_DIR}/next.key" "${CA_DIR}/next.crt"

RING="${CFG_ETCD_INITIAL_CLUSTER}"
case ",${RING}," in *",${W_NAME}=${W_PEER},"*) ;; *) RING="${RING:+${RING},}${W_NAME}=${W_PEER}" ;; esac
if [ "${W_STATE}" = existing ]; then
  step "registering '${W_NAME}' (${W_ADDR}) as a member of the running ring"
  join_etcdctl_tls "${TLS_DIR}"
  mlist="$(join_etcdctl "${W_ETCD_IMAGE}" "${EP}" member list 2>/dev/null || true)"
  if printf '%s\n' "${mlist}" | grep -qF -- "${W_ADDR}:2380"; then
    RING="$(join_ring_from_list "${mlist}" "${W_NAME}" "${W_PEER}")"
    ok "already a declared member — membership left as it is"
  else
    addout="$(join_etcdctl "${W_ETCD_IMAGE}" "${EP}" member add "${W_NAME}" --peer-urls="${W_PEER}" 2>&1)" \
      || fail "etcdctl member add failed via ${EP}: $(printf '%s' "${addout}" | tail -2 | tr '\n' ' ')
  Check that ${W_NAME} / ${W_ADDR} is not already a member with another peer URL:  ./okyouin diagnose --ha  (on a database node)"
    RING="$(join_ring_from_add "${addout}")"
    ok "declared in the ring; it now expects this member to start"
  fi
  [ -n "${RING}" ] || fail "etcd did not say which members the ring has; cannot start this member. Look at:  ./okyouin diagnose --ha  (on a database node)"
fi

step "writing .env for ${COMPOSE_FILE}"
[ ! -f "${ENV_FILE}" ] || { ( umask 077; cp -p "${ENV_FILE}" "${ENV_FILE}.bak-$(date -u +%Y%m%dT%H%M%SZ)" ); note "the previous .env is kept as .env.bak-*"; }
W_EDGE="${EDGE_NET_PREFIX:-$(envv EDGE_NET_PREFIX)}"; W_EDGE="${W_EDGE:-10.254.90}"
W_LOG_SIZE="$(envv OKYOUIN_LOG_MAX_SIZE)"; W_LOG_FILE="$(envv OKYOUIN_LOG_MAX_FILE)"
( umask 077; cat > "${ENV_FILE}.join" <<EOF
# =============================================================================
# OkYouIn HA WITNESS — written by witness-join.sh on $(date -u +%Y-%m-%dT%H:%M:%SZ). Machine-written:
# to re-point this witness, run ./witness-join.sh again with a fresh broker command rather
# than editing here (the member list, the cluster id and the schemes must match every member).
# This host is an etcd ARBITER: a voting member with no PostgreSQL and no OkYouIn services,
# in a separate failure domain from the database nodes. Firewall 2379/2380 to the cluster's
# private interconnect. Day to day:  ./okyouin ps · ./okyouin logs -f etcd
# =============================================================================
# Read by the bundle's tools (ha-compose.sh): this host drives ${COMPOSE_FILE} only.
OKYOUIN_ROLE=witness
OKYOUIN_VERSION=$(join_bundle_version)
# The cluster's name and the ring's identity (etcd's token) — IDENTICAL on every member.
OKYOUIN_CLUSTER_NAME=${CFG_OKYOUIN_CLUSTER_NAME}
OKYOUIN_CLUSTER_ID=${W_ID}
# This host's address as the database nodes reach it (Raft 2380, clients 2379).
NODE_ADDRESS=${W_ADDR}
# This member's etcd name; it MUST be its key in ETCD_INITIAL_CLUSTER below.
ETCD_NAME=${W_NAME}
# 'new' = this member helps bootstrap a ring that does not exist yet; 'existing' = added to a live one.
ETCD_INITIAL_CLUSTER=${RING}
ETCD_INITIAL_CLUSTER_STATE=${W_STATE}
# Peer channel (2380): auto-TLS. Client channel (2379): one-way TLS with the cluster's CA.
ETCD_PEER_SCHEME=https
ETCD_PEER_AUTO_TLS=true
ETCD_CLIENT_SCHEME=https
ETCD_SERVER_CERT_FILE=/etc/etcd/tls/etcd-server.crt
ETCD_SERVER_KEY_FILE=/etc/etcd/tls/etcd-server.key
ETCD_CLIENT_CACERT=/etc/etcd/tls/ca.crt
ETCD_CLIENT_CERT_AUTH=false
# The other members' client endpoints (kept for the tooling, not read by the compose file).
ETCD_HOSTS=${CFG_ETCD_HOSTS}
OKYOUIN_IMAGE_PREFIX=${W_PREFIX:-ghcr.io/taranaclabs/okyouin}
OKYOUIN_ETCD_IMAGE=${W_ETCD_IMAGE}
# The witness network's plan (three octets; ${W_EDGE}.32/27).
EDGE_NET_PREFIX=${W_EDGE}
OKYOUIN_LOG_MAX_SIZE=${W_LOG_SIZE:-100m}
OKYOUIN_LOG_MAX_FILE=${W_LOG_FILE:-10}
EOF
  [ -z "${NAT}" ] || printf '# Reached at NODE_ADDRESS through NAT (accepted at the join).\nADDRESS_NOT_LOCAL_OK=1\n' >> "${ENV_FILE}.join"
  printf '# The record of this join (B-092 HA-07): clock %s, admitted by broker %s.\n' "${JOIN_CLOCK}" "${BROKER}" >> "${ENV_FILE}.join"
)
mv -f "${ENV_FILE}.join" "${ENV_FILE}"; chmod 600 "${ENV_FILE}"
# Assert the artefact, not the act: every variable the compose file names, read out of the
# compose file itself (comment lines stripped) — never out of compose's warning wording.
unset_vars=""
for v in $(grep -v '^[[:space:]]*#' "${HERE}/${COMPOSE_FILE}" | grep -oE '\$\{[A-Za-z_][A-Za-z0-9_]*' | sed 's/^\${//' | sort -u); do
  grep -qE "^${v}=" "${ENV_FILE}" || unset_vars="${unset_vars} ${v}"
done
[ -z "${unset_vars}" ] || fail "the written .env does not cover ${COMPOSE_FILE}:${unset_vars}.
  This is a defect of witness-join.sh: report it with this line. Do not edit .env by hand — the same gap returns."
WCOMPOSE=(docker compose --project-directory "${HERE}" --env-file "${ENV_FILE}" -f "${HERE}/${COMPOSE_FILE}")
"${WCOMPOSE[@]}" config -q 2>"${WORK}/compose.err" || fail "docker compose cannot read ${COMPOSE_FILE} with the written .env: $(head -3 "${WORK}/compose.err")"
ok "every variable ${COMPOSE_FILE} names is in .env, and the file resolves"

step "starting the witness etcd"
"${WCOMPOSE[@]}" up -d --pull never 2>"${WORK}/up.err" || fail "docker compose could not start the witness: $(tail -3 "${WORK}/up.err")
  The usual causes: 2379/2380 taken, an unreadable config/etcd-tls, or another Docker network holding
  ${W_EDGE}.32/27 (\"Pool overlaps\") — set EDGE_NET_PREFIX=<a.b.c> in the environment and run the same command again."

state_of() { docker inspect -f '{{.State.Status}}' "${ETCD_CONTAINER}" 2>/dev/null || echo missing; }
health_of() { docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "${ETCD_CONTAINER}" 2>/dev/null || echo none; }
etcd_says() {
  local f id cnt _a _b sample
  f="$(mktemp)"; docker logs --timestamps --tail 200 "${ETCD_CONTAINER}" > "${f}" 2>&1 || true
  IFS=$'\t' read -r id cnt _a _b sample < <(ha_sig_scan "${f}" etcd | head -1) || true
  rm -f "${f}"
  [ -z "${id:-}" ] || { printf '[%s] %s× in its log — %s\n' "${id}" "${cnt}" "$(printf '%s' "${sample}" | cut -c1-200)"; ha_sig_cure "${id}" | sed 's/^/    /'; }
  return 0
}
if [ "${W_STATE}" = existing ]; then
  step "waiting for this witness to become a live member of the ring"
  live=""
  for _ in $(seq 1 "${OKYOUIN_WITNESS_TRIES:-40}"); do
    [ "$(health_of)" = healthy ] && { live=1; break; }
    [ "$(state_of)" = exited ] && break
    sleep 3
  done
  [ -n "${live}" ] || fail "this witness did not become a live member within the timeout (container: $(state_of), health: $(health_of)).
  $(etcd_says)
  Look at:  ./okyouin logs --tail 80 etcd   — the usual causes: 2380 blocked between here and the database nodes,
  or a member declared with another peer URL."
  members="$(docker exec "${ETCD_CONTAINER}" etcdctl member list 2>/dev/null </dev/null || true)"
  printf '%s\n' "${members}" | grep -qF -- "${W_ADDR}:2380" || fail "this witness is healthy but the ring does not list ${W_ADDR}:2380. Check:  ./okyouin diagnose --ha"
  ok "live member of the ring:"
  printf '%s\n' "${members}" | sed 's/^/witness-join:       /'
  broker_complete true "witness is a live etcd member of the ring"
  printf '\nwitness-join: ✅ this host is a voting etcd member of cluster %s.\n  ./okyouin ps · ./okyouin logs -f etcd — firewall 2379/2380 to the cluster'"'"'s interconnect.\n' "'${CFG_OKYOUIN_CLUSTER_NAME}'"
  exit 0
fi

step "confirming the witness etcd is up and waiting for the rest of the ring"
sleep "${OKYOUIN_WITNESS_SETTLE_S:-5}"
[ "$(state_of)" = running ] || fail "the witness etcd is not running (state: $(state_of)).
  $(etcd_says)
  Read:  ./okyouin logs --tail 80 etcd"
said="$(etcd_says)"
[ -z "${said}" ] || fail "the witness etcd rejected its configuration:
      ${said}"
# (tests point the probe at another local listener: OKYOUIN_WITNESS_PROBE_ADDR=<ip>/<port>)
(exec 3<>"/dev/tcp/${OKYOUIN_WITNESS_PROBE_ADDR:-127.0.0.1/2380}") 2>/dev/null || fail "the witness etcd runs, but nothing listens on 2380, so the database nodes cannot reach it. Check:  ./okyouin ps"
ok "etcd is up and its Raft port 2380 accepts connections"
broker_complete true "witness etcd is up and waits for the rest of the ring (bootstrap state 'new')"
cat <<EOF

witness-join: ✅ the witness etcd runs on this host and waits for the ring to form. It is NOT part of a
  working quorum yet — it cannot be until the seed starts its etcd; that is the expected state now.
  Watch it here:       ./okyouin logs -f etcd
  Firewall 2379/2380 to the cluster's private interconnect. TLS is not a substitute.
EOF
if [ "${CFG_SEED_CONTINUES:-}" = 1 ]; then
  echo "  Nothing to type on the seed: its ./okyouin cluster add-witness goes on by itself now."
else
  echo "  Next, on the seed:   ./lib/ha-convert.sh --continue"
fi
exit 0
