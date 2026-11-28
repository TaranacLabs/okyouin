#!/usr/bin/env bash
# =============================================================================
# ha-compose.sh — which compose files drive THIS host (B-092, stage HA-06). A library:
# sourced by okyouin, install.sh, okyouin-update.sh, diagnose.sh and the HA scripts,
# never run. Port of taranac's ha_is_configured / ha_compose_files (deploy/dist/taranac,
# taranac-update.sh), plus the two host kinds OkYouIn's convert adds.
#
# WHY
#   Under HA the database is Patroni's (docker-compose.ha.yml over docker-compose.yml).
#   A command on the base file alone would start a plain, writable Postgres on Patroni's
#   data directory: on the primary a second write history, which no failover can
#   reconcile. So once .env says HA every tool merges the overlay, and a missing overlay
#   refuses every command that starts containers. The base file's postgres refuses too
#   (docker-compose.yml, its command), so a hand-typed `docker compose up` cannot do it.
#
# The state of a host, from its .env (ha_state):
#   standalone   no cluster in .env                       docker-compose.yml
#   converting   ha-convert.sh --prepare ran (DB_HOSTS /  docker-compose.yml +
#                ETCD_INITIAL_CLUSTER written), Patroni   docker-compose.ha-network.yml
#                does not own the data yet (no OKYOUIN_HA=1): the standalone stack, on the
#                network plan HA needs (ha-convert.sh --continue pins it before its checks)
#   ha           OKYOUIN_HA=1 (Patroni owns the data)     docker-compose.yml +
#                                                         docker-compose.ha.yml
#   witness      OKYOUIN_ROLE=witness                     docker-compose.witness.yml
# DEVIATION from taranac: taranac treats a non-empty DB_HOSTS without the marker as HA
# (defence in depth) and then refuses `up` as "half-way". Here that state is `converting`
# and runs the standalone stack, because the base postgres itself refuses data Patroni has
# run on (patroni.dynamic.json) — the danger the fallback guarded against — so the
# half-way node keeps serving instead of being refused.
#
# The marker and the role are read the way taranac reads them: an uncommented line, with
# or without `export`, spaces around `=` and quotes tolerated; never the last line only.
# =============================================================================

# ha_env_value <env file> <key> → the last assignment's value, unquoted, CR stripped.
# -a: one byte that is not UTF-8 anywhere in .env (a stray \xd0 typed on a Cyrillic layout)
# makes GNU grep in a UTF-8 locale call the file binary and print no line at all: every key
# would read as empty, silently.
ha_env_value() {
    [ -f "$1" ] || return 0
    grep -aE "^[[:space:]]*(export[[:space:]]+)?$2[[:space:]]*=" "$1" 2>/dev/null | tail -1 \
        | sed -E 's/^[^=]*=[[:space:]]*//; s/[[:space:]]*$//' | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/" | tr -d '\r'
}

# ha_state <env file> → standalone | converting | ha | witness
ha_state() {
    local env="$1"
    if [ ! -f "${env}" ]; then echo standalone; return 0; fi
    if grep -Eq '^[[:space:]]*(export[[:space:]]+)?OKYOUIN_ROLE[[:space:]]*=[[:space:]]*"?witness"?[[:space:]]*$' "${env}"; then
        echo witness; return 0
    fi
    if grep -Eq '^[[:space:]]*(export[[:space:]]+)?OKYOUIN_HA[[:space:]]*=[[:space:]]*"?1"?[[:space:]]*$' "${env}"; then
        echo ha; return 0
    fi
    if grep -Eq '^[[:space:]]*(export[[:space:]]+)?(DB_HOSTS|ETCD_INITIAL_CLUSTER)[[:space:]]*=[[:space:]]*"?[^"[:space:]#]' "${env}"; then
        echo converting; return 0
    fi
    echo standalone
}

# ha_compose_files <dir holding the compose files> <env file> [<the compose subcommand>]
# Sets HA_COMPOSE_FILES (-f <absolute path> pairs) and HA_STATE. Returns 1 — after saying
# what, why and how on stderr — when the state's files are not all in <dir> and the
# command would start containers (up, start, restart, run, create, or "" = the caller
# starts them); a read-only command is warned and gets the base file.
# The .env is a separate argument: an update renders the NEW bundle's files (still in
# its temporary directory) while the state is a fact of THIS host's .env.
HA_COMPOSE_FILES=(); HA_STATE=standalone
ha_compose_files() {
    local dir="$1" env="$2" sub="${3-}" f missing=""
    local -a hcf_files=()
    HA_STATE="$(ha_state "${env}")"
    case "${HA_STATE}" in
        witness)    hcf_files=(docker-compose.witness.yml) ;;
        ha)         hcf_files=(docker-compose.yml docker-compose.ha.yml) ;;
        converting) hcf_files=(docker-compose.yml docker-compose.ha-network.yml) ;;
        *)          hcf_files=(docker-compose.yml) ;;
    esac
    HA_COMPOSE_FILES=()
    for f in "${hcf_files[@]}"; do
        [ -f "${dir}/${f}" ] || missing="${missing} ${f}"
        HA_COMPOSE_FILES+=(-f "${dir}/${f}")
    done
    [ -n "${missing}" ] || return 0
    case "${HA_STATE}" in
        witness)
            printf '%s\n' "✗ This host is an HA witness (OKYOUIN_ROLE=witness in .env), but${missing} is missing in ${dir}." \
                "  Nothing was run. Put the bundle's files back (unpack the release bundle over this directory;" \
                "  .env and config/ are yours and are not in it), then run the same command again." >&2
            return 1 ;;
        ha)
            case "${sub}" in
                up|start|restart|run|create|"")
                    printf '%s\n' "✗ This node is part of an HA cluster (OKYOUIN_HA=1 in .env), but${missing} is missing in ${dir}." \
                        "  Nothing was started. On the base file alone the database would start as a plain, writable" \
                        "  Postgres on the data Patroni manages: a second write history next to the cluster's primary." \
                        "  Put the release bundle's files back (unpack it over this directory; .env, secrets/ and" \
                        "  config/ are not in it), then run the same command again." >&2
                    return 1 ;;
            esac
            printf '%s\n' "! This node is part of an HA cluster, but${missing} is missing in ${dir} — acting on the base file" \
                "  only (read-only command). Put the release bundle's files back before starting anything." >&2
            HA_COMPOSE_FILES=(-f "${dir}/docker-compose.yml"); return 0 ;;
        converting)
            # Base postgres either way; only the network plan is missing. Said, not refused.
            printf '%s\n' "! ha-convert.sh --prepare ran on this node, but${missing} is missing in ${dir}: using the base file;" \
                "  the stack's network may change back. Put the release bundle's files back before ./lib/ha-convert.sh --continue." >&2
            HA_COMPOSE_FILES=(-f "${dir}/docker-compose.yml"); return 0 ;;
    esac
    return 0
}

# ── The sealed etcd CA (B-092 HA-14 for DEPLOY; lab defect D13) ─────────────────
# Every database node's configuration backup carries the cluster's etcd CA, so a cluster
# that lost machines can still sign a joining node's certificate (taranac HA.md §4.2). The
# long-running api never reads the CA's private key (HA-12b): a ONE-OFF container of the api
# image seals config/etcd-ca (Fernet under secrets/master_key, `app.scripts.etcd_ca seal`)
# into config/etcd-ca-sealed/etcd-ca.sealed, which alone is mounted into the api (read-only,
# docker-compose.ha.yml). DEVIATION from taranac (its api mounts config/etcd-ca, ca.key
# group 999 — TARANAC-PROPOSALS T-045). DEVIATION from the HA-14 note (`compose run`): a
# plain `docker run --network none` — a compose run on a node whose network plan is about to
# change (convert, join) would make Compose reconcile okyouin_default first (HA-06).
# Modes: the directory 0755 (the api's uid 999 must traverse it), the file 0640 owned by the
# operator who runs the tooling, group 999 (the api's gid) — ciphertext, but no wider than that.
# Written after every CA write: ha-convert.sh --prepare (init-ca), ha-join.sh (the CA
# arrives), `./okyouin restore` (the archive's CA installed), and by `./okyouin up|start|
# restart` on an HA node whenever the sealed copy is missing or older than ca.crt, ca.key or
# secrets/master_key; by hand: `./okyouin seal-etcd-ca`. A witness holds the CA but has no
# api and no backups: nothing is sealed there.
HA_SEALED_REL="config/etcd-ca-sealed/etcd-ca.sealed"
HA_SEAL_ERR=""

# ha_api_image <env file> → the api image reference, as docker-compose.yml names it.
ha_api_image() {
    local img pfx ver
    img="$(ha_env_value "$1" OKYOUIN_API_IMAGE)"
    if [ -n "${img}" ]; then printf '%s' "${img}"; return 0; fi
    pfx="$(ha_env_value "$1" OKYOUIN_IMAGE_PREFIX)"; ver="$(ha_env_value "$1" OKYOUIN_VERSION)"
    printf '%s' "${pfx:-ghcr.io/taranaclabs/okyouin}-api:${ver}"
}

# ha_files_gid <env file> → the files group's gid (.env OKYOUIN_FILES_GID; 999 before it).
ha_files_gid() {
    local g; g="$(ha_env_value "$1" OKYOUIN_FILES_GID)"
    case "${g}" in ''|*[!0-9]*) echo 999 ;; *) echo "${g}" ;; esac
}

# ha_sealed_ca_stale <bundle dir> → 0 when config/etcd-ca holds a CA and its sealed copy is
# missing, older than ca.crt, ca.key or secrets/master_key, or not on the files group of
# .env (an install moved to the dedicated group, rc4 R4-02); 1 when it is current or there
# is no CA here to seal.
ha_sealed_ca_stale() {
    local d="$1" s="$1/${HA_SEALED_REL}"
    [ -s "${d}/config/etcd-ca/ca.crt" ] && [ -s "${d}/config/etcd-ca/ca.key" ] || return 1
    [ -s "${s}" ] || return 0
    # Only once .env names a files group (an install before it keeps the seal's gid 999 as it was).
    if [ -n "$(ha_env_value "${d}/.env" OKYOUIN_FILES_GID)" ] && [ "$(stat -c %g "${s}" 2>/dev/null)" != "$(ha_files_gid "${d}/.env")" ]; then
        return 0
    fi
    [ "${d}/config/etcd-ca/ca.crt" -nt "${s}" ] || [ "${d}/config/etcd-ca/ca.key" -nt "${s}" ] \
        || [ "${d}/secrets/master_key" -nt "${s}" ]
}

# ha_sealed_dir <bundle dir> — config/etcd-ca-sealed, made by the operator BEFORE any `up`
# (a mount source Docker creates is root-owned). 0 when it exists afterwards.
ha_sealed_dir() {
    mkdir -p "$1/config/etcd-ca-sealed" 2>/dev/null || return 1
    chmod 755 "$1/config/etcd-ca-sealed" 2>/dev/null || true
    return 0
}

# ha_seal_etcd_ca <bundle dir> <env file> → 0 sealed; 1 not, with HA_SEAL_ERR = what and why
# (the seal tool's own words go to stderr). Needs the api image on this host; no network.
# shellcheck disable=SC2034  # HA_SEAL_ERR is read by the sourcing scripts
ha_seal_etcd_ca() {
    local d="$1" env="$2" ca="$1/config/etcd-ca" out="$1/config/etcd-ca-sealed" mk="$1/secrets/master_key" img
    HA_SEAL_ERR=""
    if ! { [ -s "${ca}/ca.crt" ] && [ -s "${ca}/ca.key" ]; }; then
        HA_SEAL_ERR="config/etcd-ca holds no CA (ca.crt + ca.key) on this node"; return 1
    fi
    if [ ! -s "${mk}" ]; then
        HA_SEAL_ERR="secrets/master_key is missing or empty: the CA is sealed with it"; return 1
    fi
    if ! ha_sealed_dir "${d}" && ! { ha_reclaim_config "${d}" "${env}" && ha_sealed_dir "${d}"; }; then
        HA_SEAL_ERR="config/etcd-ca-sealed cannot be created by $(id -un): config/ is root's, and no release image here could give it back"; return 1
    fi
    img="$(ha_api_image "${env}")"
    # Root inside, to read ca.key / master_key whoever owns them; the result is handed to the
    # operator (uid) and the files group (.env OKYOUIN_FILES_GID, the api's group_add; an
    # install from before it: 999, the api's own gid).
    if ! docker run --rm --network none --user 0 \
            -e MASTER_KEY_FILE=/run/secrets/master_key -v "${mk}:/run/secrets/master_key:ro" \
            -v "${ca}:/etcd-ca:ro" -v "${out}:/sealed" --entrypoint sh "${img}" -c \
            'python -m app.scripts.etcd_ca seal --ca-dir /etcd-ca --out /sealed/etcd-ca.sealed && chown "$1" /sealed/etcd-ca.sealed && chmod 0640 /sealed/etcd-ca.sealed' \
            sh "$(id -u):$(ha_files_gid "${env}")" >&2; then
        HA_SEAL_ERR="the one-off seal container (image ${img}) failed — its words are above; the api image must be on this host"
        return 1
    fi
    return 0
}

# ── PG_ALLOW_CIDR as a file the database reads at every start (B-092 HA-16 fix) ─────────
# The wizard widens PG_ALLOW_CIDR in .env and applies it to the RUNNING Patroni (add-node, sync)
# without recreating okyouin-db — recreating it on the leader is a failover. The container's
# environment keeps the value it was created with, so a plain `docker restart` or a host reboot
# rendered the NARROW pg_hba again (HA-15a side note). Now the value is also kept in
# config/pg-allow-cidr/PG_ALLOW_CIDR, mounted read-only into okyouin-db (docker-compose.ha.yml,
# a DIRECTORY: the file is replaced by rename); the entrypoint prefers it to its environment.
# .env stays the one source: this file is only ever written FROM .env — by the wizard right
# after it writes .env, and by `./okyouin up|start|restart|restore`, ha-convert --continue and
# ha-join before they start the overlay. Not a secret (addresses and networks): 0644, dir 0755.
HA_PG_ALLOW_REL="config/pg-allow-cidr/PG_ALLOW_CIDR"
HA_PG_ALLOW_ERR=""

# ha_pg_allow_file <bundle dir> <env file> → 0 written (or nothing to write: .env has no value);
# 1 not, with HA_PG_ALLOW_ERR = what and why. Also makes the directory: a mount source Docker
# creates is root-owned, and the tooling could never write the file into it again.
# shellcheck disable=SC2034  # HA_PG_ALLOW_ERR is read by the sourcing scripts
ha_pg_allow_file() {
    local d="$1" env="$2" dir="$1/config/pg-allow-cidr" v tmp
    HA_PG_ALLOW_ERR=""
    if { ! mkdir -p "${dir}" 2>/dev/null || [ ! -w "${dir}" ]; } \
       && ! { ha_reclaim_config "${d}" "${env}" && mkdir -p "${dir}" 2>/dev/null && [ -w "${dir}" ]; }; then
        HA_PG_ALLOW_ERR="${dir} cannot be written by $(id -un): Docker created it as root, and no release image here could give it back"
        return 1
    fi
    chmod 755 "${dir}" 2>/dev/null || true
    v="$(ha_env_value "${env}" PG_ALLOW_CIDR)"
    [ -n "${v}" ] || return 0
    [ "$(cat "${d}/${HA_PG_ALLOW_REL}" 2>/dev/null)" = "${v}" ] && return 0
    tmp="$(mktemp "${dir}/.PG_ALLOW_CIDR.XXXXXX" 2>/dev/null)" || { HA_PG_ALLOW_ERR="no temporary file in ${dir}"; return 1; }
    printf '%s\n' "${v}" > "${tmp}" && chmod 644 "${tmp}" && mv -f "${tmp}" "${d}/${HA_PG_ALLOW_REL}" \
        || { rm -f "${tmp}"; HA_PG_ALLOW_ERR="${d}/${HA_PG_ALLOW_REL} could not be replaced"; return 1; }
    return 0
}

# ha_public_url_problem <url> → empty when <url> is a node's public address as the cluster
# tool takes it (http(s)://host[:port], nothing else), else what is wrong with it. One check
# for the seed (ha-convert.sh) and a joining node (ha-join.sh).
ha_public_url_problem() {
    PU="$1" python3 - <<'PY' 2>/dev/null || echo "python3 could not check it"
import os, re
from urllib.parse import urlsplit
t = os.environ["PU"].strip()
bad = "it must be http(s)://host[:port] — no path, query, fragment or user info"
try:
    p = urlsplit(t); port = p.port
except ValueError:
    print(bad); raise SystemExit
host = p.hostname or ""
label = r"[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?"
if (any(c.isspace() for c in t) or "?" in t or "#" in t or p.scheme.lower() not in ("http", "https") or not host
        or "@" in p.netloc or p.path not in ("", "/") or p.netloc.endswith(":")
        or (port is not None and not 1 <= port <= 65535) or not re.fullmatch(rf"{label}(\.{label})*", host)):
    print(bad)
PY
}

# ── This server's own address (owner decision 2026-11-27, D-2) ──────────────────────────────
# install.sh fills an EMPTY system.base_url with it; the HA tools give each node its own
# cluster_nodes.public_url from it — nobody is asked for an address.
# host_public_ipv4 → the source address of the default route; a host without one (offline):
# the first global IPv4 that is not a container bridge; "" when there is none.
host_public_ipv4() {
    local a=""
    if command -v ip >/dev/null 2>&1; then
        a="$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([^ ]*\).*/\1/p' | head -1)" || a=""
        [ -n "${a}" ] || a="$(ip -4 -o addr show scope global 2>/dev/null \
            | awk '$2 !~ /^(docker|br-|veth|virbr|cni|flannel|cali)/ { sub(/\/.*/, "", $4); print $4; exit }')" || a=""
    fi
    [ -n "${a}" ] || a="$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.' | head -1)" || a=""
    printf '%s' "${a}"
}
# host_public_url <https port> → https://<host_public_ipv4>[:<port> when not 443]; "" without one.
host_public_url() {
    local ip port="${1:-443}"; ip="$(host_public_ipv4)"
    [ -n "${ip}" ] || return 0
    if [ "${port}" = 443 ]; then printf 'https://%s' "${ip}"; else printf 'https://%s:%s' "${ip}" "${port}"; fi
}
# ha_own_public_url <system.base_url of THIS node's own database, or ""> <https port>
# → OWN_URL: the address THIS node answers under in a cluster ("" when there is none);
#   OWN_URL_FROM: where it came from. Its own system.base_url (the install filled it, or the
#   operator set it) — unless that is an IP literal no interface of this host has (a cloned
#   disk of another node carries that node's): then, as when it is empty, this host's address.
# shellcheck disable=SC2034  # read by the scripts that source this library
OWN_URL=""; OWN_URL_FROM=""
# shellcheck disable=SC2034  # OWN_URL / OWN_URL_FROM are read by the caller
ha_own_public_url() {
    local base="${1%/}" host
    host="$(printf '%s' "${base}" | sed -E 's|^[A-Za-z]+://||; s|[:/].*$||')"
    if [ -n "${base}" ] && [ -z "$(ha_public_url_problem "${base}")" ]; then
        if ! printf '%s' "${host}" | grep -Eqx '[0-9]+(\.[0-9]+){3}' \
           || ip -4 -o addr show 2>/dev/null | awk '{ sub(/\/.*/, "", $4); print $4 }' | grep -Fqx "${host}"; then
            OWN_URL="${base}"; OWN_URL_FROM="its system.base_url"; return 0
        fi
    fi
    OWN_URL="$(host_public_url "$2")"; OWN_URL_FROM="this host's address"
}
# ha_db_base_url → system.base_url as THIS host's own database holds it; "" when it is empty,
# not there yet (the api creates its settings at its first start) or the database does not answer.
ha_db_base_url() {
    { docker exec okyouin-db psql -U okyouin -d okyouin -tAqc \
        "select coalesce(value, '') from system_settings where key = 'system.base_url'" </dev/null 2>/dev/null || true; } \
        | head -1 | tr -d '[:space:]'
}
# db_base_url_fill <url> → sets system.base_url in THIS host's database to <url> when it is EMPTY
# (psql in okyouin-db; a value already set is never changed). Shared by install.sh (a fresh
# install) and ha-convert.sh --continue (the seed, D-8). 0 = set; 1 = not set, DB_BASE_URL_ERR =
# psql's last line ("UPDATE 0": it was not empty, or the api has not created the setting yet).
# shellcheck disable=SC2034  # DB_BASE_URL_ERR is read by the scripts that source this library
DB_BASE_URL_ERR=""
# shellcheck disable=SC2034  # DB_BASE_URL_ERR is the caller's
db_base_url_fill() {
    local out
    out="$(printf '%s\n' "update system_settings set value = :'u', updated_at = now() where key = 'system.base_url' and coalesce(value, '') = '';" \
        | docker exec -i okyouin-db psql -U okyouin -d okyouin -tA -v u="$1" 2>&1 || true)"
    DB_BASE_URL_ERR=""
    printf '%s\n' "${out}" | grep -q '^UPDATE 1' && return 0
    DB_BASE_URL_ERR="$(printf '%s' "${out}" | tail -1)"
    return 1
}

# ── Leaving a cluster (B-092 HA-16: cluster-remove.sh --detach, ha-deconvert.sh, the wrapper's
# uninstall, witness-join.sh --leave) ───────────────────────────────────────────────────────

# ha_etcd_image <env file> → the etcd image as the compose files name it (OkYouIn's own name, N1).
ha_etcd_image() {
    local i p
    i="$(ha_env_value "$1" OKYOUIN_ETCD_IMAGE)"; [ -z "${i}" ] || { printf '%s' "${i}"; return 0; }
    p="$(ha_env_value "$1" OKYOUIN_IMAGE_PREFIX)"; printf '%s-etcd:v3.5.17' "${p:-ghcr.io/taranaclabs/okyouin}"
}

# ha_ring_from_peers <bundle dir> <env file> <out file> → the ring as the OTHER members see it.
# Asks each ETCD_HOSTS endpoint except this host's own (a removed member's own etcd holds the
# stale view) with a one-off etcdctl of the etcd image, TLS verified with config/etcd-tls/ca.crt.
# Writes `member list` (the plain format) to <out file>; sets HA_RING_EP = the endpoint that answered;
# HA_RING_TRIED = the endpoints asked. Returns 1 when none answered (= UNKNOWN, never "no").
# OKYOUIN_RING_TIMEOUT_S bounds each ask (default 5).
# shellcheck disable=SC2034  # HA_RING_EP / HA_RING_TRIED are read by the sourcing scripts
HA_RING_EP=""; HA_RING_TRIED=""
# shellcheck disable=SC2034
ha_ring_from_peers() {
    local d="$1" env="$2" dest="$3" self scheme hp out img
    local -a tls=()
    HA_RING_EP=""; HA_RING_TRIED=""
    self="$(ha_env_value "${env}" NODE_ADDRESS)"
    scheme="$(ha_env_value "${env}" ETCD_CLIENT_SCHEME)"; scheme="${scheme:-https}"
    [ "${scheme}" != https ] || [ ! -s "${d}/config/etcd-tls/ca.crt" ] || tls=(-v "${d}/config/etcd-tls:/tls:ro")
    img="$(ha_etcd_image "${env}")"
    for hp in $(ha_env_value "${env}" ETCD_HOSTS | tr ',' ' '); do
        [ -n "${hp}" ] || continue
        case "${hp}" in "${self:-__none__}:"*) continue ;; esac
        HA_RING_TRIED="${HA_RING_TRIED:+${HA_RING_TRIED}, }${hp}"
        if out="$(docker run --rm ${tls[@]+"${tls[@]}"} "${img}" etcdctl --endpoints="${scheme}://${hp}" \
                    ${tls[@]+--cacert=/tls/ca.crt} --command-timeout="${OKYOUIN_RING_TIMEOUT_S:-5}s" member list 2>/dev/null </dev/null)" \
           && [ -n "${out}" ]; then
            HA_RING_EP="${scheme}://${hp}"; printf '%s\n' "${out}" > "${dest}"; return 0
        fi
    done
    return 1
}

# The keys --prepare / a join wrote; a node that goes back to standalone clears them.
# NODE_ADDRESS, OKYOUIN_NODE_NAME and OKYOUIN_CLUSTER_NAME stay (harmless on a single node).
# OKYOUIN_CLUSTER_ID goes: a later rebuild must be a NEW ring, never the old identity (taranac).
# shellcheck disable=SC2034  # read by the sourcing scripts
HA_CLUSTER_KEYS=(DB_HOSTS ETCD_HOSTS ETCD_INITIAL_CLUSTER ETCD_INITIAL_CLUSTER_STATE ETCD_NAME ETCD_PEER_SCHEME
                 ETCD_PEER_AUTO_TLS ETCD_CLIENT_SCHEME ETCD_SERVER_CERT_FILE ETCD_SERVER_KEY_FILE ETCD_CLIENT_CACERT
                 PG_ALLOW_CIDR OKYOUIN_CLUSTER_ID OKYOUIN_CLUSTER_FORMED_AT)

# ha_pg_data_unpatroni <volume> <image> → 1 when it could not be done. Patroni's marks in the data
# directory, removed while nothing runs on it: patroni.dynamic.json (the base postgres refuses data
# that carries it) and the recovery signals (standby.signal / recovery.signal) — left there, the
# standalone starts as a read-only standby of nobody (seen live, HA-06; taranac T-051's --force case).
ha_pg_data_unpatroni() {
    docker run --rm -v "$1:/d" "$2" rm -f /d/patroni.dynamic.json /d/standby.signal /d/recovery.signal >/dev/null 2>&1
}
# ha_pg_data_is_standby <volume> <image> → 0 when standby.signal is in the data directory.
ha_pg_data_is_standby() {
    docker run --rm -v "$1:/d:ro" "$2" sh -c 'test -e /d/standby.signal' >/dev/null 2>&1
}

# ha_standalone_hba <volume> <image> → 1 when it could not be written. Patroni's pg_hba.conf admits
# PG_ALLOW_CIDR and the HA network only; the standalone runs on Docker's own network again, so it
# gets the file it had before the convert (okyouin-standalone.pg_hba.conf, removed once back), or —
# a node that was cloned, never a standalone — the official image's default (initdb's local lines
# + `host all all all scram-sha-256`) with the HA baseline's replication line.
# shellcheck disable=SC2016  # the script is the container's, its $ are its own
HA_STANDALONE_HBA='# TYPE  DATABASE        USER            ADDRESS                 METHOD
local   all             all                                     trust
host    all             all             127.0.0.1/32            trust
host    all             all             ::1/128                 trust
local   replication     all                                     trust
host    replication     all             127.0.0.1/32            trust
host    replication     all             ::1/128                 trust
host all all all scram-sha-256
host    replication     replicator      samenet                 scram-sha-256'
ha_standalone_hba() {
    # shellcheck disable=SC2016
    docker run --rm -e HBA="${HA_STANDALONE_HBA}" -v "$1:/d" "$2" sh -c '
      if [ -e /d/okyouin-standalone.pg_hba.conf ]; then cp -p /d/okyouin-standalone.pg_hba.conf /d/pg_hba.conf && rm -f /d/okyouin-standalone.pg_hba.conf
      else printf "%s\n" "$HBA" > /d/pg_hba.conf && chown "$(stat -c %u:%g /d/PG_VERSION)" /d/pg_hba.conf && chmod 600 /d/pg_hba.conf
      fi' >/dev/null 2>&1
}

# ── The replicator role, from .env (shared: ha-convert --continue, ./okyouin cluster replicator-role) ──
# Created when missing, else re-keyed: REPLICATION LOGIN with POSTGRES_REPLICATION_PASSWORD of
# <env file> — read by psql from its environment (\getenv), never on a command line. Only on a
# primary (a replica's catalog is read-only; the role reaches it by replication).
# 0 = done; 1 with HA_REPL_ROLE_ERR = the database's last words (no password in them).
HA_REPL_ROLE_ERR=""
ha_replicator_role() {  # <env file>
    local out pw
    pw="$(ha_env_value "$1" POSTGRES_REPLICATION_PASSWORD)"
    HA_REPL_ROLE_ERR=""
    [ -n "${pw}" ] || { HA_REPL_ROLE_ERR="POSTGRES_REPLICATION_PASSWORD is not set in .env"; return 1; }
    out="$(POSTGRES_REPLICATION_PASSWORD="${pw}" \
           docker exec -i -e POSTGRES_REPLICATION_PASSWORD okyouin-db psql -v ON_ERROR_STOP=1 -U okyouin -d okyouin -tA 2>&1 <<'SQL'
\getenv repl_pw POSTGRES_REPLICATION_PASSWORD
SELECT format('CREATE ROLE replicator WITH REPLICATION LOGIN PASSWORD %L', :'repl_pw')
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'replicator')
\gexec
SELECT format('ALTER ROLE replicator WITH REPLICATION LOGIN PASSWORD %L', :'repl_pw')
\gexec
SELECT 'replicator-ok:' || rolreplication::text || rolcanlogin::text FROM pg_roles WHERE rolname = 'replicator';
SQL
)" || true
    printf '%s\n' "${out}" | grep -qx 'replicator-ok:truetrue' && return 0
    HA_REPL_ROLE_ERR="$(printf '%s\n' "${out}" | grep -v -i 'password' | tail -3)"
    return 1
}

# ── config/ given back to the operator (Docker creates a missing bind-mount source as root) ──
# A one-off root container of a release image this host has (the api's, else etcd's) runs
# `chown -R <uid>:<gid>` on <bundle>/config — the printed cure is then the same command again,
# never a sudo line. 0 when config/ (and every directory under it) is writable afterwards.
ha_reclaim_config() {  # <bundle dir> <env file>
    local d="$1/config" img
    mkdir -p "${d}" 2>/dev/null || true
    [ -d "${d}" ] || return 1
    for img in "$(ha_api_image "$2")" "$(ha_etcd_image "$2")"; do
        docker image inspect "${img}" >/dev/null 2>&1 || continue
        docker run --rm --network none --user 0 -v "${d}:/c" --entrypoint chown "${img}" -R "$(id -u):$(id -g)" /c \
            >/dev/null 2>&1 </dev/null && break
    done
    [ -w "${d}" ] && [ -z "$(find "${d}" -type d ! -writable 2>/dev/null | head -1)" ]
}

# ── The cluster's key material, removed at the end of a teardown (F2) ──
# After ha-deconvert.sh (shrink / abandon) or `cluster detach` the cluster is gone from this
# machine: its etcd CA (ca.key), this node's etcd certificate and key, the sealed copy, the
# wizard's cluster-secrets and every CA copy a restore or an init-ca set aside
# (etcd-ca.before-restore-* / .restored-* / .unusable-*, .etcd-ca-restore.* staging) have
# nothing left to secure, and an old CA key lying around is one more copy to leak. Nothing a
# rollback reads: a teardown has none once it succeeded, and a later `cluster init` makes a new
# CA. Files Docker wrote as root are retried after config/ is given back (ha_reclaim_config).
# Sets HA_KEYS_REMOVED / HA_KEYS_LEFT (space-separated, relative to the bundle); 1 = some left.
ha_remove_cluster_keys() {  # <bundle dir> <env file>
    local d="$1" env="$2" p rel reclaimed=0
    HA_KEYS_REMOVED=""; HA_KEYS_LEFT=""
    for p in "${d}/config/etcd-ca" "${d}/config/etcd-tls" "${d}/config/etcd-ca-sealed" "${d}/config/cluster-secrets" \
             "${d}"/config/etcd-ca.before-restore-* "${d}"/config/etcd-ca.restored-* "${d}"/config/etcd-ca.unusable-* \
             "${d}"/config/.etcd-ca-restore.*; do
        [ -e "${p}" ] || [ -L "${p}" ] || continue
        rel="${p#"${d}/"}"
        if ! rm -rf "${p}" 2>/dev/null && [ "${reclaimed}" = 0 ]; then
            reclaimed=1; ha_reclaim_config "${d}" "${env}" >/dev/null 2>&1 || true
            rm -rf "${p}" 2>/dev/null || true
        fi
        if [ -e "${p}" ]; then HA_KEYS_LEFT="${HA_KEYS_LEFT:+${HA_KEYS_LEFT} }${rel}"
        else HA_KEYS_REMOVED="${HA_KEYS_REMOVED:+${HA_KEYS_REMOVED} }${rel}"; fi
    done
    [ -z "${HA_KEYS_LEFT}" ]
}
