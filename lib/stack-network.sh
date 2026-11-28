#!/usr/bin/env bash
# =============================================================================
# stack-network.sh — the stack's Docker network brought to the plan the compose files
# declare, BEFORE the containers are recreated on it. Port of taranac
# deploy/dist/stack-network.sh (B-092, stage HA-01). A library: sourced, never run.
#
# NOT WIRED YET. It is meant to be sourced by install.sh's re-run path and by
# okyouin-update.sh right before their `up`, in the same release that pins the
# `default` network in docker-compose.yml (the HA host-firewall rule names that
# network's address range). Until both happen it changes nothing.
#
# WHY
#   Docker never changes the address plan of an existing network, and whether `up`
#   replaces one that differs depends on the Compose release: recent ones do, but
#   reattach the containers without their fixed ipv4_address; older ones keep the old
#   network and the fixed addresses outside it fail. So a network whose plan is not
#   the one the compose files declare is taken down here, with the containers on it
#   (the caller's very next step recreates them), before the recreate. Volumes stay.
#
#   The plan is compared as a SET of subnets in canonical form: `docker network
#   inspect` prints Docker's canonical text in Docker's order, `compose config` the
#   file's text in the file's order. Compared as strings, every update would take the
#   stack down for nothing.
#
# DEVIATION from taranac: no python3. OkYouIn's host scripts need only bash, docker
# and openssl, so the compose plan is read from `compose config`'s YAML and IPv4
# subnets are canonicalised in bash. OkYouIn's networks are IPv4-only; an IPv6
# subnet is compared lower-cased as written (canonicalise it in the compose file).
# =============================================================================

_sn_info() {
    if declare -F info >/dev/null; then info "$@"; else printf '==> %s\n' "$*"; fi
}

# _sn_canon <subnet> → the canonical network text (host bits cleared for IPv4).
_sn_canon() {
    local s="$1" ip len a b c d n mask
    case "${s}" in
        *:*) printf '%s' "${s,,}"; return 0 ;;
    esac
    ip="${s%/*}"; len="${s#*/}"
    [ "${ip}" != "${s}" ] || len=32
    IFS=. read -r a b c d <<<"${ip}"
    [[ "${a}.${b}.${c}.${d}/${len}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]] || { printf '%s' "${s}"; return 0; }
    n=$(( (a << 24) | (b << 16) | (c << 8) | d ))
    if [ "${len}" -eq 0 ]; then mask=0; else mask=$(( (0xFFFFFFFF << (32 - len)) & 0xFFFFFFFF )); fi
    n=$(( n & mask ))
    printf '%d.%d.%d.%d/%d' $(( (n >> 24) & 255 )) $(( (n >> 16) & 255 )) $(( (n >> 8) & 255 )) $(( n & 255 )) "${len}"
}

# _sn_set <subnet…> → the sorted, de-duplicated canonical set, space-separated.
_sn_set() {
    local s
    for s in "$@"; do [ -n "${s}" ] && _sn_canon "${s}" && printf '\n'; done | sort -u | paste -sd' ' -
}

# _sn_want_subnets — reads `docker compose config` (YAML) on stdin and prints the
# subnets of networks.default.ipam.config, one per line. Compose prints a fixed layout:
# top-level `networks:`, two-space network names, deeper keys below them.
_sn_want_subnets() {
    awk '
        /^[^[:space:]#]/ { top = $0; net = ""; next }
        top ~ /^networks:/ && /^  [^[:space:]#][^:]*:[[:space:]]*$/ {
            net = $1; sub(/:$/, "", net); next
        }
        top ~ /^networks:/ && net == "default" && /^[[:space:]]+(-[[:space:]]+)?subnet:[[:space:]]/ {
            v = $0; sub(/^[^:]*subnet:[[:space:]]*/, "", v); gsub(/["'\'']/, "", v); print v
        }
    '
}

# stack_network_differs <env-file> <target version, or "" for the one .env pins> <compose -f args…>
# 0 = the live network's plan is not the one the compose files declare (SN_HAVE and
# SN_WANT then say both); 1 = the same, no network yet, no plan declared (Docker
# chooses one), or nothing could be read.
stack_network_differs() {
    local env_file="$1" target="$2" cfg project want have
    shift 2
    SN_HAVE=""; SN_WANT=""
    local -a pre=(); [ -n "${target}" ] && pre=("OKYOUIN_VERSION=${target}")
    cfg="$(env ${pre[@]+"${pre[@]}"} docker compose --env-file "${env_file}" \
        --project-directory "$(dirname "${env_file}")" "$@" config 2>/dev/null)" || return 1
    project="$(awk '/^name:[[:space:]]/ { print $2; exit }' <<<"${cfg}")"
    [ -n "${project}" ] || return 1
    have="$(docker network inspect "${project}_default" -f '{{range .IPAM.Config}}{{.Subnet}} {{end}}' 2>/dev/null)" \
        || return 1
    # shellcheck disable=SC2086  # one subnet per word, on purpose
    have="$(_sn_set ${have})"
    # shellcheck disable=SC2046  # one subnet per line → one per word
    want="$(_sn_set $(_sn_want_subnets <<<"${cfg}"))"
    # A file that declares IPv4 only does not ask about IPv6: a daemon whose
    # default-network-opts enable it adds an IPv6 subnet of its own, and that is not a
    # reason to take the stack down on every update.
    case "${want}" in *:*) ;; *) have="$(tr ' ' '\n' <<<"${have}" | grep -v ':' | paste -sd' ' -)" ;; esac
    [ -n "${have}" ] && [ -n "${want}" ] && [ "${have}" != "${want}" ] || return 1
    SN_HAVE="${have}"; SN_WANT="${want}"
}

# stack_network_reconcile <env-file> <target version, or ""> <compose -f args…>
# 0 = nothing needed, nothing could be read, or done; 1 = the down failed (the caller
# stops and says so: the containers may be half down, `up -d` brings them back).
stack_network_reconcile() {
    local env_file="$1" target="$2"
    shift 2
    local -a pre=(); [ -n "${target}" ] && pre=("OKYOUIN_VERSION=${target}")
    stack_network_differs "${env_file}" "${target}" "$@" || return 0
    _sn_info "The stack's Docker network changes from ${SN_HAVE} to ${SN_WANT} — replacing it (the containers are recreated next; data volumes stay) ..."
    env ${pre[@]+"${pre[@]}"} docker compose --env-file "${env_file}" \
        --project-directory "$(dirname "${env_file}")" "$@" down || return 1
}
