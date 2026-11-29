#!/usr/bin/env bash
# =============================================================================
# oky-gate-install.sh — make THIS host an Oky-Gate: the gateway in the DMZ that relays the self-service
# pages (sign-in, MFA setup, Web Push pairing), application sign-ins (OIDC, SAML, forward auth, Verify API)
# and Windows agents to the OkYouIn core, signed as this gate.
# Port of taranac deploy/dist/collector-join.sh (install, token hygiene, pre-flight, --reset-trust,
# --status) with OkYouIn's install.sh conventions (--dry-run, --no-start, --images, refusals that
# say what, why and how).
#
# The core hands you the command: Settings > Oky-Gate > Add (or a gate > Connect > Issue new
# token) shows ONE command with a join code in it (okyg1.…: the core's address, the gate's public
# name and the one-time token; single-use, 60 minutes). In the bundle root (appliance: /opt/okyouin):
#
#   ./okyouin gate install okyg1.xxxxx          (the wrapper hands the token to this script on stdin)
#
# This script takes the code too:  sudo ./oky-gate-install.sh --join-code okyg1.xxxxx  (or the bare code).
# The long form, for scripts:
#
#   sudo ./oky-gate-install.sh --core https://core.example.lan --token-file - --public-host mfa.example.com
#
# then paste the token at the prompt. The bare token is never an argument (shell history, `ps`): a file
# (--token-file <path>), '-' (stdin, or a hidden prompt on a terminal), OKY_GATE_JOIN_TOKEN in the
# environment, or a hidden prompt on a terminal when none is given.
#
# Install, each step checked before the next; nothing is written before the checks pass:
#   1. host: Docker + compose, openssl, curl; the clock NTP-synchronised (signatures allow ±300 s);
#      the HTTPS port free;
#   2. the core and the token: POST /api/v1/gate/enroll/check (a dead token is said here);
#   3. the images: already on this host (the appliance has them), or --images <archive>, or pulled;
#   4. the contract: the gate image must speak the core's gate contract (an outdated bundle is refused,
#      naming the release to use);
#   5. the browser certificate: --tls-cert/--tls-key, or kept from an earlier run, or a generated
#      self-signed one for --public-host (phones need a trusted one for Web Push);
#   6. .env, join/join.token, tls/, trust/ beside this script; start; wait until the gate is RUNNING
#      (exit 0), else print its state, the reason and the fix (exit 1).
# Re-run: idempotent. Without a token it keeps the gate's enrollment and only re-applies the
# configuration; with a FRESH token it re-enrolls (new key pair). Another --core needs a fresh token.
#
# Usage
#   oky-gate-install.sh --join-code <okyg1.…> | <okyg1.…>   (instead of --core/--token-file/--public-host;
#                                                            an explicit --core/--public-host wins)
#   oky-gate-install.sh --core <https://core> [--token-file <path>|-] [--public-host <name>]
#       [--tls-cert <pem> --tls-key <pem> [--tls-chain <pem>]] [--https-port 443]
#       [--core-trust pin|ca|any] [--core-ca <pem>] [--images <okyouin-gate-images-<ver>.tar.zst>]
#       [--accept-unsynced-clock] [--reset-trust] [--no-start] [--dry-run]
#   oky-gate-install.sh status                          state, versions, pins, TLS certificate (local only)
#   oky-gate-install.sh tls --cert <pem> --key <pem> [--chain <pem>] [--yes] [--dry-run]
#                                                       replace the browser certificate (old pair -> .prev)
#   oky-gate-install.sh tls --rollback                  put the .prev pair back
#   oky-gate-install.sh --reset-trust                   re-pin the core's key (its certificate got a new key)
#   oky-gate-install.sh diagnose [--since 24h] [--capture SEC] [--out DIR] [--max-size MB]
#                                                       ONE support archive of this gate (read-only; --help)
#   oky-gate-install.sh --update                        not available in this release (refused, says why).
#                                                       To move a gate to a new release: unpack that release's
#                                                       bundle over this one (gate/.env, tls/, join/, trust/ are
#                                                       kept), issue a fresh join token and run the install again
#
#   --core-trust   pin (default: the core's certificate is pinned on first contact), ca (checked against
#                  --core-ca, hostname included), any (nothing checked — a lab setting)
#   --images FILE  load the gate's image archive first (an offline host). Given the full
#                  okyouin-images-<ver>.tar.zst, the okyouin-gate-images-<ver> beside it is taken when there.
#                  Not needed on the appliance: its images are already loaded.
#   --dry-run      every check; the configuration is written into ./dry-run/ (never the token); nothing is
#                  loaded, pulled or started. A refusal is reported and the run goes on; exit 2 when there was one.
#   --no-start     write the configuration only (no image step, no contract check, nothing started).
#   status         exit 0 when the gate is RUNNING, 1 otherwise.
#
# Environment (first install; recorded in .env and kept on a re-run): SKIP_PULL=1 (never pull: a
# missing image is a refusal), OKYOUIN_IMAGE_PREFIX, OKY_GATE_PROJECT (compose project, default
# okyouin-gate), OKY_GATE_HTTPS_BIND (default 0.0.0.0). Lab only: OKYOUIN_GATE_IMAGE / OKYOUIN_WEB_IMAGE
# (other image references), OKY_GATE_COMPOSE_OVERRIDE (an extra compose file).
# =============================================================================
set -euo pipefail

CALLER_PWD="${OKYOUIN_CALLER_PWD:-${PWD}}"
HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
LIB="$(cd "${HERE}/.." && pwd)/lib"
# diagnose: the gate host's collector (lib/diagnose-gate.sh) — read-only, its own options.
if [ "${1:-}" = diagnose ]; then
    shift
    [ -f "${LIB}/diagnose-gate.sh" ] || { echo "oky-gate-install: lib/diagnose-gate.sh is missing (${LIB}). Unpack the complete release bundle again." >&2; exit 1; }
    OKY_GATE_DIR="${HERE}" OKYOUIN_CALLER_PWD="${CALLER_PWD}" exec bash "${LIB}/diagnose-gate.sh" "$@"
fi
cd "${HERE}"
COMPOSE_FILE="${HERE}/docker-compose.gate.yml"
ENV_FILE="${HERE}/.env"
TAG=oky-gate-install
SELF="./oky-gate-install.sh"      # how the operator names this script (no sudo form)
SSELF="sudo ${SELF}"              # ... and with sudo, where a hint needs root
RERUN="${SSELF} --core …"         # ... a (re)install
RERUN_FULL="${SSELF} --core <the core's address> --token-file -"
START="${SSELF}"
# Run through `./okyouin gate …` the wrapper names itself (and elevates itself: no sudo in a hint).
if [ -n "${OKY_GATE_CMD:-}" ]; then
    SELF="${OKY_GATE_CMD}"; SSELF="${SELF}"
    RERUN="${SELF} install <join code>"; RERUN_FULL="${RERUN}"; START="${SELF} install"
fi
STATE_DIR=/var/lib/oky-gate
CORE_UI="Settings > Oky-Gate > <this gate> > Connect > Issue new token"

c_amber=$'\033[38;5;214m'; c_bold=$'\033[1m'; c_yellow=$'\033[33m'; c_red=$'\033[31m'; c_reset=$'\033[0m'
if [ ! -t 1 ]; then c_amber=""; c_bold=""; c_yellow=""; c_red=""; c_reset=""; fi
step()  { printf '%s\n' "${c_bold}==>${c_reset} $*"; }
info()  { printf '    %s\n' "$*"; }
ok()    { printf '%s\n' "${c_amber}✓${c_reset} $*"; }
warn()  { printf '%s\n' "${c_yellow}!${c_reset} $*" >&2; }
die()   { printf '%s\n' "${c_red}✗ ${TAG}: $*${c_reset}" >&2; exit 1; }
usage() { awk 'NR > 2 && /^# =====/ { exit } NR > 2 { sub(/^# ?/, ""); print }' "$0"; }
need_arg() { [ $# -ge 2 ] && [ -n "$2" ] || { echo "${TAG}: $1 needs a value (${SELF} --help)" >&2; exit 2; }; }

# A refusal: stops a real run; a dry run reports it and goes on (exit 2 at the end).
DRY_RUN=0; DRY_REFUSED=0; ASSUME_YES=0
refuse() {
    if [ "${DRY_RUN}" = 1 ]; then
        printf '%s\n' "${c_red}✗ (dry run: a real install would stop here) $*${c_reset}" >&2
        DRY_REFUSED=1
        return 0
    fi
    die "$@"
}

# ── Arguments ──────────────────────────────────────────────────────────────────
# A join code (okyg1. + base64url of {"core":…,"host":…,"token":…}) -> JC_CORE, JC_HOST, JC_TOKEN.
# The same decoder is in ../okyouin (gate install). Returns 1 when it is not a valid code.
decode_join_code() {  # <code>
    local c b json
    c="$(printf '%s' "$1" | tr -d '[:space:]')"
    case "${c}" in okyg1.?*) ;; *) return 1 ;; esac
    b="${c#okyg1.}"
    case "${b}" in *[!A-Za-z0-9_-]*) return 1 ;; esac
    b="$(printf '%s' "${b}" | tr '_-' '/+')"
    case $(( ${#b} % 4 )) in 1) return 1 ;; 2) b="${b}==" ;; 3) b="${b}=" ;; esac
    json="$(printf '%s' "${b}" | base64 -d 2>/dev/null)" || return 1
    case "${json}" in *\\*) return 1 ;; esac   # no escapes: an address, a name and a token have none
    JC_CORE="$(printf '%s\n' "${json}" | sed -n 's/.*"core":"\([^"]*\)".*/\1/p')"
    JC_HOST="$(printf '%s\n' "${json}" | sed -n 's/.*"host":"\([^"]*\)".*/\1/p')"
    JC_TOKEN="$(printf '%s\n' "${json}" | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')"
    [ -n "${JC_CORE}" ] && [ -n "${JC_TOKEN}" ]
}
JOIN_CODE=""; JC_CORE=""; JC_HOST=""; JC_TOKEN=""
MODE=install
case "${1:-}" in
    status) MODE=status; shift ;;
    tls)    MODE=tls; shift ;;
esac
CORE=""; TOKEN_FILE=""; PUBLIC_HOST=""; TLS_CERT=""; TLS_KEY=""; TLS_CHAIN=""; HTTPS_PORT=""
CORE_TRUST=""; CORE_CA=""; IMAGES_ARG=""; CLOCK_OK=""; RESET_TRUST=0; NO_START=0; ROLLBACK=0
while [ $# -gt 0 ]; do
    case "$1" in
        --core)          need_arg "$@"; CORE="$2"; shift 2 ;;
        --core=*)        CORE="${1#--core=}"; shift ;;
        --token-file)    need_arg "$@"; TOKEN_FILE="$2"; shift 2 ;;
        --token-file=*)  TOKEN_FILE="${1#--token-file=}"; shift ;;
        --token|--token=*|--join-token|--join-token=*)
            die "the join token is never passed as an argument (it would sit in shell history and in 'ps' for every
  user of this host). Nothing was changed. Run the command without it and paste the token at the prompt,
  or give it as a file (--token-file <path>, '-' = stdin) or in the environment (OKY_GATE_JOIN_TOKEN)." ;;
        --join-code)     need_arg "$@"; JOIN_CODE="$2"; shift 2 ;;
        --join-code=*)   JOIN_CODE="${1#--join-code=}"; shift ;;
        okyg1.*)         JOIN_CODE="$1"; shift ;;
        --public-host)   need_arg "$@"; PUBLIC_HOST="$2"; shift 2 ;;
        --public-host=*) PUBLIC_HOST="${1#--public-host=}"; shift ;;
        --tls-cert|--cert)   need_arg "$@"; TLS_CERT="$2"; shift 2 ;;
        --tls-key|--key)     need_arg "$@"; TLS_KEY="$2"; shift 2 ;;
        --tls-chain|--chain) need_arg "$@"; TLS_CHAIN="$2"; shift 2 ;;
        --rollback)      ROLLBACK=1; shift ;;
        --https-port)    need_arg "$@"; HTTPS_PORT="$2"; shift 2 ;;
        --https-port=*)  HTTPS_PORT="${1#--https-port=}"; shift ;;
        --core-trust)    need_arg "$@"; CORE_TRUST="$2"; shift 2 ;;
        --core-trust=*)  CORE_TRUST="${1#--core-trust=}"; shift ;;
        --core-ca)       need_arg "$@"; CORE_CA="$2"; shift 2 ;;
        --images)        need_arg "$@"; IMAGES_ARG="$2"; shift 2 ;;
        --images=*)      IMAGES_ARG="${1#--images=}"; shift ;;
        --accept-unsynced-clock) CLOCK_OK=1; shift ;;
        --reset-trust)   RESET_TRUST=1; shift ;;
        --no-start)      NO_START=1; shift ;;
        --dry-run)       DRY_RUN=1; NO_START=1; shift ;;
        --yes|-y)        ASSUME_YES=1; shift ;;
        --update|--check|--from|--version)
            die "$1: updating a gate in place is not available in this release. Nothing was changed.
  Why: the in-place gate update (--update, --check, --from, --version) is not part of this release.
  How: unpack the bundle of the core's release over this one (the gate's .env, tls/, join/ and trust/ in gate/
  are kept), issue a fresh join token on the core (${CORE_UI}) and run the command it shows:
      cd <the bundle> && ./okyouin gate install <join code>     (appliance: cd /opt/okyouin)
  or, in gate/:  sudo ./oky-gate-install.sh --join-code <join code>" ;;
        status|tls|diagnose) die "'$1' must come first: ${SELF} $1 …" ;;
        -h|--help)       usage; exit 0 ;;
        *) echo "${TAG}: unknown argument: $1 (${SELF} --help)" >&2; exit 2 ;;
    esac
done
if [ -n "${JOIN_CODE}" ]; then
    [ "${MODE}" = install ] || die "${MODE} takes no join code (${SELF} ${MODE} …)"
    [ -z "${TOKEN_FILE}" ] || die "--join-code carries the token: give it or --token-file, not both. Nothing was changed."
    decode_join_code "${JOIN_CODE}" || die "that is not a join code (okyg1.… as the core shows it). Copy the whole command
  again from the core (Settings > Oky-Gate > Add, or ${CORE_UI}). Nothing was changed."
    CORE="${CORE:-${JC_CORE}}"; PUBLIC_HOST="${PUBLIC_HOST:-${JC_HOST}}"
fi
unset JOIN_CODE
case "${IMAGES_ARG}" in ''|/*) ;; *) IMAGES_ARG="${CALLER_PWD}/${IMAGES_ARG}" ;; esac
for v in TLS_CERT TLS_KEY TLS_CHAIN CORE_CA; do
    case "${!v}" in ''|/*) ;; *) printf -v "${v}" '%s/%s' "${CALLER_PWD}" "${!v}" ;; esac
done
if [ -n "${IMAGES_ARG}" ] && [ "${NO_START}" = 1 ] && [ "${DRY_RUN}" != 1 ]; then
    die "--images and --no-start together: --no-start loads no image, so the archive would be ignored. Nothing was changed.
  Install and start:  ${SELF} … --images <archive>   ·   configuration only:  ${SELF} … --no-start"
fi
case "${MODE}" in
    status) [ -z "${CORE}${TOKEN_FILE}${TLS_CERT}${IMAGES_ARG}" ] || die "status takes no other argument (${SELF} status)" ;;
    tls)    [ -z "${CORE}${TOKEN_FILE}${IMAGES_ARG}" ] && [ "${RESET_TRUST}" = 0 ] \
                || die "tls takes only --cert, --key, --chain, --rollback, --yes, --dry-run (${SELF} tls --cert <pem> --key <pem>)" ;;
esac

# ── Prerequisites ─────────────────────────────────────────────────────────────
[ -f "${COMPOSE_FILE}" ] || die "docker-compose.gate.yml is missing beside this script (${HERE}). Nothing was changed.
  Unpack the complete release bundle and run the command from its gate/ directory."
for f in host-checks.sh images.sh; do
    [ -f "${LIB}/${f}" ] || die "${f} is missing from the bundle's lib/ (${LIB}). Nothing was changed. Unpack the complete
  release bundle (it holds gate/ and lib/ side by side) and run the command from its gate/ directory."
done
# shellcheck source=../lib/host-checks.sh
. "${LIB}/host-checks.sh"
# shellcheck source=../lib/images.sh
. "${LIB}/images.sh"

command -v docker >/dev/null 2>&1 || die "docker is not installed. Install Docker Engine with its compose plugin, then run this again:
     curl -fsSL https://get.docker.com | sudo sh"
command -v openssl >/dev/null 2>&1 || die "openssl is not installed (it checks and generates the browser certificate).
  Install it (sudo apt-get install openssl) and run this again."
docker version >/dev/null 2>&1 || die "cannot reach the Docker daemon. Run this as root (${SSELF} …) or as a member
  of the docker group (in a NEW login session after being added), and make sure Docker runs (sudo systemctl start docker)."
docker compose version >/dev/null 2>&1 || die "the docker compose plugin is not available. Install it, e.g.
     sudo apt-get install docker-compose-plugin"

WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
envv() { grep -aE "^$1=" "${2:-${ENV_FILE}}" 2>/dev/null | tail -1 | cut -d= -f2- | tr -d '\r' || true; }
INSTALLED=0; [ -f "${ENV_FILE}" ] && [ -n "$(envv OKY_GATE_CORE_URL)" ] && INSTALLED=1
PROJECT="$(envv OKY_GATE_PROJECT)"; PROJECT="${PROJECT:-${OKY_GATE_PROJECT:-okyouin-gate}}"
printf '%s' "${PROJECT}" | grep -qxE '[a-z0-9][a-z0-9_-]{0,62}' \
    || die "OKY_GATE_PROJECT '${PROJECT}' is not a compose project name (lower-case letters, digits, '-', '_')."
OVERRIDE="$(envv OKY_GATE_COMPOSE_OVERRIDE)"; OVERRIDE="${OVERRIDE:-${OKY_GATE_COMPOSE_OVERRIDE:-}}"
CFILES=(-f "${COMPOSE_FILE}")
if [ -n "${OVERRIDE}" ]; then
    [ -f "${OVERRIDE}" ] || die "OKY_GATE_COMPOSE_OVERRIDE names ${OVERRIDE}, which does not exist. Nothing was changed."
    CFILES+=(-f "${OVERRIDE}")
fi
gcompose() {  # <env file> <compose args…>
    local e="$1"; shift
    docker compose -p "${PROJECT}" --project-directory "${HERE}" --env-file "${e}" "${CFILES[@]}" "$@"
}
dc() { gcompose "${ENV_FILE}" "$@"; }
running() { [ -n "$(dc ps -q --status running "$1" 2>/dev/null || true)" ]; }
need_installed() {
    if [ "${INSTALLED}" = 0 ] && [ -e "${ENV_FILE}" ] && [ ! -r "${ENV_FILE}" ]; then
        die "${ENV_FILE} is not readable by $(id -un), so this cannot tell what is installed here.
  Why: the gate's files are root's (and the containers' group). How:  ${SSELF} ${MODE}"
    fi
    [ "${INSTALLED}" = 1 ] || die "no gate is installed here (${ENV_FILE} not found). Install it first:
      ${RERUN_FULL}    (the core shows the command: Settings > Oky-Gate)"
}

# The agent's status.json, rendered by the agent's own Python (no python3 needed on this host).
# Read from the running container, else from a one-off container on the same volume.
_STATUS_PY='import json, sys
try:
    s = json.load(open("/var/lib/oky-gate/status.json"))
except Exception as exc:
    print("state=UNKNOWN"); print("message=no status yet (%s)" % type(exc).__name__); sys.exit(0)
t = s.get("tls_cert") or {}
for k in ("state", "message", "gate_name", "release", "contract", "core_version", "core_url", "core_trust",
          "core_pin_sha256", "core_key_pin_sha256", "fingerprint", "started_at", "last_heartbeat_at"):
    print("%s=%s" % (k, ("" if s.get(k) is None else str(s.get(k))).replace("\n", " ")))
print("tls_sha256=%s" % (t.get("sha256") or ""))'
agent_status() {  # → key=value lines on stdout
    if running gate-agent; then
        dc exec -T gate-agent python -c "${_STATUS_PY}" 2>/dev/null
    else
        dc run --rm --no-deps -T --entrypoint python gate-agent -c "${_STATUS_PY}" 2>/dev/null
    fi
}
sval() { printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -1; }
# The core key pin (SHA-256 of the core's public key); an agent older than the key pin reports the certificate's.
key_pin() {  # <status lines>
    local p; p="$(sval "$1" core_key_pin_sha256)"
    if [ -n "${p}" ]; then echo "${p}"; else p="$(sval "$1" core_pin_sha256)"; [ -z "${p}" ] || echo "certificate ${p}"; fi
}
# The state of the agent started at or after <epoch>; STARTING while status.json is still the previous run's.
fresh_state() {  # <status lines> <epoch>
    local started; started="$(sval "$1" started_at)"
    if [ -n "${started}" ] && [ "$(epoch_of "${started}")" -ge $(( $2 - 1 )) ]; then sval "$1" state; else echo STARTING; fi
}

# What to do about each state (spec §4.4).
state_fix() {  # <state> <message>
    case "$1" in
        RUNNING) ;;
        ENROLLING) printf '%s\n' "  The gate has not enrolled with the core yet: ${2:-no reason given}." \
            "  How: issue a FRESH join token in the core (${CORE_UI}; a token is single-use and" \
            "  expires after 60 minutes) and run the install command again with it." ;;
        CORE_UNREACHABLE) printf '%s\n' "  The core does not answer from this host: ${2:-}" \
            "  How: check the address in .env (OKY_GATE_CORE_URL), DNS, and the firewall from this host to the core" \
            "  (outbound HTTPS). The gate retries every 30 s; nothing else to do once the path is open." ;;
        TRUST_MISMATCH) printf '%s\n' "  The core presents a certificate with another key than the one pinned at enrollment: ${2:-}" \
            "  How: if the core's certificate (and key) was replaced on purpose, re-pin it:  ${SSELF} --reset-trust" \
            "  If it was not, find out who answers at the core's address before doing anything." ;;
        UPDATE_REQUIRED) printf '%s\n' "  The core speaks another gate contract than this gate: ${2:-}" \
            "  How: unpack the bundle of the core's release on this host and reinstall from its gate/ directory" \
            "  with a fresh join token (${CORE_UI})." ;;
        REENROLL_REQUIRED) printf '%s\n' "  The core refuses this gate's identity (revoked, deleted, or re-registered elsewhere): ${2:-}" \
            "  How: issue a fresh join token (${CORE_UI}) and run the install command again with it." ;;
        *) printf '%s\n' "  ${2:-the agent reports no state yet}" \
            "  How: look at the agent's log:  docker compose -p ${PROJECT} logs --tail 50 gate-agent" ;;
    esac
}

# ── The browser certificate (spec §4.7) ─────────────────────────────────────────
sha256_of() { openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2 | tr -d ':' | tr 'A-F' 'a-f'; }
cert_sans() { openssl x509 -in "$1" -noout -ext subjectAltName 2>/dev/null | tail -n +2 | tr ',' '\n' | sed 's/^[[:space:]]*//' | sed -n 's/^DNS://p; s/^IP Address://p'; }
host_in_sans() {  # <host> <cert> → 0 when a SAN names it (one-label wildcards included)
    local h s
    h="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
    while IFS= read -r s; do
        s="$(printf '%s' "${s}" | tr '[:upper:]' '[:lower:]')"
        [ "${s}" = "${h}" ] && return 0
        case "${s}" in "*."*) [ "${h#*.}" = "${s#\*.}" ] && [ "${h%%.*}" != "${h}" ] && return 0 ;; esac
    done < <(cert_sans "$2")
    return 1
}
epoch_of() { date -d "$1" +%s 2>/dev/null || echo 0; }

# Checks a pair; prints its refusal (what/why/how) and returns 1. TLS_NOTE: what was checked.
TLS_NOTE=""
tls_check() {  # <cert> <key> <chain or ""> <public host>
    local cert="$1" key="$2" chain="$3" host="$4" a b nb na now days
    for f in "${cert}" "${key}" ${chain:+"${chain}"}; do
        [ -r "${f}" ] || { printf '%s\n' "${f}: no such readable file. Give the PEM file's path (as root when only root may read it)."; return 1; }
    done
    openssl x509 -in "${cert}" -noout 2>/dev/null || { printf '%s\n' "${cert} is not a PEM certificate (openssl x509 cannot read it). Give the certificate, not the key or a DER file (convert: openssl x509 -inform der -in <file> -out cert.pem)."; return 1; }
    openssl pkey -in "${key}" -noout 2>/dev/null || { printf '%s\n' "${key} is not an unencrypted PEM private key. Give the key without a passphrase (openssl pkey -in <key> -out key.pem removes it)."; return 1; }
    if [ -n "${chain}" ]; then
        { grep -q -- '-----BEGIN CERTIFICATE-----' "${chain}" && openssl x509 -in "${chain}" -noout 2>/dev/null; } \
            || { printf '%s\n' "${chain} holds no PEM certificate. --chain is the intermediate certificate(s) of the CA, PEM."; return 1; }
    fi
    a="$(openssl x509 -in "${cert}" -noout -pubkey 2>/dev/null | openssl pkey -pubin -outform der 2>/dev/null | sha256sum | cut -d' ' -f1)"
    b="$(openssl pkey -in "${key}" -pubout -outform der 2>/dev/null | sha256sum | cut -d' ' -f1)"
    [ -n "${a}" ] && [ "${a}" = "${b}" ] || { printf '%s\n' "the key ${key} does not belong to the certificate ${cert} (their public keys differ)." \
        "Why: nginx would refuse to start with them. How: give the key the certificate was issued for (the CSR's key)."; return 1; }
    nb="$(epoch_of "$(openssl x509 -in "${cert}" -noout -startdate | cut -d= -f2)")"
    na="$(epoch_of "$(openssl x509 -in "${cert}" -noout -enddate | cut -d= -f2)")"
    now="$(date +%s)"
    [ "${now}" -ge "${nb}" ] || { printf '%s\n' "${cert} is not valid yet (from $(openssl x509 -in "${cert}" -noout -startdate | cut -d= -f2))." \
        "Why: browsers refuse it. How: check this host's clock (timedatectl), or wait until it is valid."; return 1; }
    [ "${now}" -lt "${na}" ] || { printf '%s\n' "${cert} has expired ($(openssl x509 -in "${cert}" -noout -enddate | cut -d= -f2))." \
        "How: give the renewed certificate."; return 1; }
    host_in_sans "${host}" "${cert}" || { printf '%s\n' "${cert} does not name ${host} in its Subject Alternative Names (it names: $(cert_sans "${cert}" | paste -sd' ' -))." \
        "Why: browsers and phones check the SAN against the gate's address; Web Push needs it to match." \
        "How: give a certificate issued for ${host}, or install for the host it names (--public-host)."; return 1; }
    days=$(( (na - now) / 86400 ))
    TLS_NOTE="matches its key, valid until $(openssl x509 -in "${cert}" -noout -enddate | cut -d= -f2) (${days} days), SAN names ${host}"
    [ "${days}" -ge 30 ] || TLS_NOTE="${TLS_NOTE} — expires in ${days} days, renew soon"
    return 0
}

# Is the leaf trusted by this host's CA store (the chain's certificates as untrusted intermediates)?
# Prints the warning text and returns 1 when not; prints nothing and returns 0 when trusted.
tls_trust_warning() {  # <cert> <chain or "">
    local cert="$1" chain="$2" leaf="${WORK}/leaf.pem" extra="${WORK}/untrusted.pem" out reason subj iss
    subj="$(openssl x509 -in "${cert}" -noout -subject 2>/dev/null | sed 's/^subject=//')"
    iss="$(openssl x509 -in "${cert}" -noout -issuer 2>/dev/null | sed 's/^issuer=//')"
    if [ "${subj}" = "${iss}" ]; then
        echo "self-signed: browsers and phones will not trust it unless the device is told to (Web Push needs a trusted certificate)"
        return 1
    fi
    openssl x509 -in "${cert}" -out "${leaf}" 2>/dev/null
    cat "${cert}" ${chain:+"${chain}"} > "${extra}"
    out="$(openssl verify -untrusted "${extra}" "${leaf}" 2>&1)" && return 0
    reason="$(printf '%s\n' "${out}" | sed -n 's/^error [0-9]* at [0-9]* depth lookup: //p' | head -1)"
    [ -n "${reason}" ] || reason="$(printf '%s\n' "${out}" | tail -1)"
    printf 'not trusted by this host'"'"'s CA store: %s\n' "${reason}"
    printf '%s\n' "  browsers and phones will likely refuse it. Usually the intermediate certificate is missing: add --chain <ca-chain.pem>." \
        "  If it is issued by a private CA, every device must trust that CA."
    return 1
}

# The files group: OkYouIn's own host group `okyouin` (`okyouin-files` where that is
# a login user's own group), created when missing, never the raw gid 999 (Ubuntu: systemd-journal).
# Both containers get it as a supplementary group (OKY_GATE_FILES_GID, compose group_add).
# status / tls use the gid the running containers were given (.env); a non-root install: id -g.
FILES_GID=""; FILES_GROUP=""
if [ "${MODE}" != install ] && [ -n "$(envv OKY_GATE_FILES_GID)" ]; then
    FILES_GID="$(envv OKY_GATE_FILES_GID)"
    FILES_GROUP="$({ getent group "${FILES_GID}" 2>/dev/null || true; } | cut -d: -f1)"
elif [ "$(id -u)" -ne 0 ]; then
    FILES_GID="$(id -g)"; FILES_GROUP="$(id -gn)"
elif [ -f "${LIB}/env-secrets.sh" ]; then
    # shellcheck source=../lib/env-secrets.sh
    . "${LIB}/env-secrets.sh"
    OKYOUIN_FILES_WHAT="tls/, join/ and trust/" OKYOUIN_FILES_RERUN="${RERUN}" OKYOUIN_DRY_RUN="${DRY_RUN}" \
        resolve_files_group
    FILES_GID="${OKYOUIN_CONTAINER_GID}"; FILES_GROUP="${OKYOUIN_FILES_GROUP}"
fi
[ -n "${FILES_GID}" ] || FILES_GID=999
FILES_LABEL="${FILES_GROUP:+${FILES_GROUP} (gid ${FILES_GID})}"; FILES_LABEL="${FILES_LABEL:-gid ${FILES_GID}}"
# Write <dest> from stdin by rename (atomic; works on a file the agent wrote through the bind mount).
put_file() {  # <dest> <mode>
    local dst="$1" mode="$2" tmp="$1.tmp.$$"
    ( umask 077; cat > "${tmp}" ) || { rm -f "${tmp}"; die "cannot write ${tmp} — is $(dirname "${dst}") writable by $(id -un)? Run with sudo."; }
    chmod "${mode}" "${tmp}"; chgrp "${FILES_GID}" "${tmp}" 2>/dev/null || true
    mv -f "${tmp}" "${dst}" || { rm -f "${tmp}"; die "cannot replace ${dst}."; }
}
mk_dir() {  # <dir>
    mkdir -p "$1" || die "cannot create $1 — run with sudo."
    chmod 750 "$1"; chgrp "${FILES_GID}" "$1" 2>/dev/null || true
}
# Install a checked pair into <dir>: cert.pem = leaf (+ chain), key.pem; the current pair -> .prev.
tls_put() {  # <dir> <cert> <key> <chain or "">
    local d="$1"
    mk_dir "${d}"
    if [ -f "${d}/cert.pem" ] && [ -f "${d}/key.pem" ]; then
        cp -p "${d}/cert.pem" "${d}/cert.pem.prev"; cp -p "${d}/key.pem" "${d}/key.pem.prev"
    fi
    { cat "$2"; [ -z "$4" ] || { echo; cat "$4"; }; } | sed '/^[[:space:]]*$/d' | put_file "${d}/cert.pem" 644
    put_file "${d}/key.pem" 640 < "$3"
}
self_signed() {  # <dir> <host>
    local d="$1" h="$2" san work
    case "${h}" in *[!0-9.]*) san="DNS:${h}" ;; *) san="IP:${h}" ;; esac
    case "${h}" in *:*) san="IP:${h}" ;; esac
    work="$(mktemp -d)"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 825 \
        -subj "/CN=${h}" -addext "subjectAltName=${san}" -addext "basicConstraints=critical,CA:FALSE" \
        -addext "extendedKeyUsage=serverAuth" -keyout "${work}/key.pem" -out "${work}/cert.pem" >/dev/null 2>&1 \
        || { rm -rf "${work}"; die "openssl could not generate a self-signed certificate for ${h} (OpenSSL 1.1.1 or newer is needed for -addext)."; }
    mk_dir "${d}"
    put_file "${d}/cert.pem" 644 < "${work}/cert.pem"
    put_file "${d}/key.pem" 640 < "${work}/key.pem"
    rm -rf "${work}"
}
cert_lines() {  # <cert> → the operator's view of it
    local c="$1"
    printf '  Subject:     %s\n' "$(openssl x509 -in "${c}" -noout -subject 2>/dev/null | sed 's/^subject=[[:space:]]*//')"
    printf '  SAN:         %s\n' "$(cert_sans "${c}" | paste -sd' ' -)"
    printf '  Issuer:      %s%s\n' "$(openssl x509 -in "${c}" -noout -issuer 2>/dev/null | sed 's/^issuer=[[:space:]]*//')" \
        "$([ "$(openssl x509 -in "${c}" -noout -subject 2>/dev/null | sed 's/^subject=//')" = "$(openssl x509 -in "${c}" -noout -issuer 2>/dev/null | sed 's/^issuer=//')" ] && echo '  (self-signed: phones need a trusted certificate for Web Push)')"
    printf '  Valid until: %s\n' "$(openssl x509 -in "${c}" -noout -enddate 2>/dev/null | cut -d= -f2)"
    printf '  SHA-256:     %s\n' "$(sha256_of "${c}")"
}
served_sha() {  # the certificate the gate serves now, by its SHA-256
    local port bind
    port="$(envv OKY_GATE_HTTPS_PORT)"; bind="$(envv OKY_GATE_HTTPS_BIND)"
    case "${bind}" in ''|0.0.0.0) bind=127.0.0.1 ;; esac
    openssl s_client -connect "${bind}:${port:-443}" -servername "$(envv OKY_GATE_PUBLIC_HOST)" </dev/null 2>/dev/null \
        | openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2 | tr -d ':' | tr 'A-F' 'a-f'
}
nginx_reload() {  # 0 = the running gate-web loaded the files; else its error on stdout
    local out
    out="$(dc exec -T gate-web nginx -t -c /etc/nginx/gate-nginx.conf 2>&1)" || { printf '%s' "${out}" | tail -2; return 1; }
    out="$(dc exec -T gate-web nginx -c /etc/nginx/gate-nginx.conf -s reload 2>&1)" || { printf '%s' "${out}" | tail -2; return 1; }
    return 0
}
# After a certificate change: the heartbeat that carries it (2xx = the core stored it). The agent is asked to
# heartbeat at once (one-shot flag file <state>/heartbeat-now, looked for every second; an older agent ignores it
# and confirms within its 30 s interval). 2 = the agent is in a state no wait fixes (LAST_STATUS has it).
wait_core_sees() {  # <sha256> <since epoch> → 0 when the core has it, 1 not yet, 2 stuck
    local want="$1" since="$2" st hb waited=0
    dc exec -T gate-agent sh -c "touch ${STATE_DIR}/heartbeat-now" >/dev/null 2>&1 || true
    while [ "${waited}" -lt "${OKY_GATE_TLS_WAIT_S:-75}" ]; do
        st="$(agent_status || true)"
        hb="$(sval "${st}" last_heartbeat_at)"
        if [ "$(sval "${st}" tls_sha256)" = "${want}" ] && [ -n "${hb}" ] && [ "$(epoch_of "${hb}")" -ge "${since}" ] \
           && [ "$(sval "${st}" state)" = RUNNING ]; then
            return 0
        fi
        case "$(sval "${st}" state)" in
            TRUST_MISMATCH|REENROLL_REQUIRED|UPDATE_REQUIRED|ENROLLING) LAST_STATUS="${st}"; return 2 ;;
        esac
        sleep 1; waited=$((waited + 1))
    done
    LAST_STATUS="${st:-}"
    return 1
}

# =============================================================================
# status — answered from this host only (no call to the core)
# =============================================================================
if [ "${MODE}" = status ]; then
    need_installed
    st="$(agent_status || true)"
    state="$(sval "${st}" state)"
    echo "Oky-Gate on this host (${HERE}, compose project ${PROJECT})"
    printf '  State:       %s%s%s\n' "${c_bold}" "${state:-UNKNOWN}" "${c_reset}"
    [ -z "$(sval "${st}" message)" ] || printf '  Message:     %s\n' "$(sval "${st}" message)"
    printf '  Gate:        %s\n' "$(sval "${st}" gate_name)"
    printf '  Public URL:  https://%s%s\n' "$(envv OKY_GATE_PUBLIC_HOST)" "$(p="$(envv OKY_GATE_HTTPS_PORT)"; [ "${p:-443}" = 443 ] || printf ':%s' "${p}")"
    printf '  Versions:    gate %s (contract %s), core %s, bundle %s\n' "$(sval "${st}" release)" "$(sval "${st}" contract)" \
        "$(sval "${st}" core_version)" "$(envv OKYOUIN_VERSION)"
    printf '  Core:        %s (trust %s)\n' "$(envv OKY_GATE_CORE_URL)" "$(envv OKY_GATE_CORE_TRUST)"
    printf '  Core key pin: %s\n' "$(p="$(key_pin "${st}")"; echo "${p:-(none)}")"
    printf '  Identity:    %s\n' "$(p="$(sval "${st}" fingerprint)"; echo "${p:-(not enrolled)}")"
    printf '  Heartbeat:   %s\n' "$(p="$(sval "${st}" last_heartbeat_at)"; echo "${p:-never}")"
    for s in gate-agent gate-web; do
        printf '  %-12s %s\n' "${s}:" "$(id="$(dc ps -aq "${s}" 2>/dev/null | head -1)"; [ -n "${id}" ] \
            && docker inspect -f '{{.State.Status}}{{if .State.Health}} ({{.State.Health.Status}}){{end}}' "${id}" 2>/dev/null || echo 'not created')"
    done
    echo "TLS certificate (tls/cert.pem):"
    # Never "(none)" for a file this user cannot see: tls/ is 750, root and the files group.
    if [ -d "${HERE}/tls" ] && { [ ! -r "${HERE}/tls" ] || [ ! -x "${HERE}/tls" ]; } \
       || { [ -e "${HERE}/tls/cert.pem" ] && [ ! -r "${HERE}/tls/cert.pem" ]; }; then
        echo "  (not readable by $(id -un): tls/ is $(stat -c '%a %U:%G' "${HERE}/tls" 2>/dev/null) — root and the gate's containers only)"
        echo "  Why: it holds the certificate's private key. How:  ${SSELF} status   (shows the certificate)"
    elif [ -f "${HERE}/tls/cert.pem" ]; then cert_lines "${HERE}/tls/cert.pem"; else echo "  (none)"; fi
    [ ! -f "${HERE}/tls/cert.pem.prev" ] || echo "  Previous pair kept as tls/*.prev (${SELF} tls --rollback)"
    [ -z "$(envv OKY_GATE_FILES_GID)" ] || printf '  Files group: %s\n' "${FILES_LABEL}"
    if [ "${state}" = RUNNING ]; then exit 0; fi
    state_fix "${state}" "$(sval "${st}" message)"
    exit 1
fi

# =============================================================================
# tls — replace the browser certificate (spec §4.7)
# =============================================================================
if [ "${MODE}" = tls ]; then
    need_installed
    host="$(envv OKY_GATE_PUBLIC_HOST)"
    T="${HERE}/tls"
    if [ "${ROLLBACK}" = 1 ]; then
        [ -z "${TLS_CERT}${TLS_KEY}${TLS_CHAIN}" ] || die "--rollback takes no certificate: it puts tls/*.prev back."
        [ -f "${T}/cert.pem.prev" ] && [ -f "${T}/key.pem.prev" ] || die "there is no previous pair (tls/cert.pem.prev, tls/key.pem.prev) to roll back to."
        [ "${DRY_RUN}" = 0 ] || { ok "(dry run) would swap tls/{cert,key}.pem with tls/*.prev and reload nginx"; exit 0; }
        for f in cert key; do
            mv -f "${T}/${f}.pem" "${T}/${f}.pem.swap" && mv -f "${T}/${f}.pem.prev" "${T}/${f}.pem" && mv -f "${T}/${f}.pem.swap" "${T}/${f}.pem.prev" \
                || die "cannot swap tls/${f}.pem — run with sudo."
        done
        err="$(nginx_reload)" || die "nginx refused the previous pair: ${err}
  The pairs are swapped back on disk as they were (tls/*.prev = the one just refused). Give a working pair:  ${SELF} tls --cert <pem> --key <pem>"
        ok "rolled back: the gate serves the previous certificate again ($(sha256_of "${T}/cert.pem"))"
        exit 0
    fi
    [ -n "${TLS_CERT}" ] && [ -n "${TLS_KEY}" ] || die "tls needs --cert <pem> and --key <pem> (and --chain <pem> for the CA's intermediates)."
    [ -n "${host}" ] || die ".env names no OKY_GATE_PUBLIC_HOST, so the certificate's SAN cannot be checked. Re-run the install with --public-host <name> first."
    step "checking the new certificate for ${host}"
    tls_check "${TLS_CERT}" "${TLS_KEY}" "${TLS_CHAIN}" "${host}" > "${WORK}/tls.reason" || die "the certificate was refused. Nothing was changed.
$(sed 's/^/  /' "${WORK}/tls.reason")"
    ok "${TLS_NOTE}"
    want="$(sha256_of "${TLS_CERT}")"
    # The same pair again: nothing to do, and tls/*.prev must keep the pair before it (not a copy of this one).
    same=0; [ ! -r "${T}/cert.pem" ] || [ "$(sha256_of "${T}/cert.pem")" != "${want}" ] || same=1
    if [ "${same}" = 1 ] && [ "$(served_sha)" = "${want}" ]; then
        ok "this certificate is already installed and served — nothing changed (SHA-256 ${want})"
        exit 0
    fi
    echo; echo "New certificate:"; cert_lines "${TLS_CERT}"
    if trust_msg="$(tls_trust_warning "${TLS_CERT}" "${TLS_CHAIN}")"; then
        echo "  Trust:       trusted by this host's CA store"
    else
        printf '%s\n' "${trust_msg}" | sed '1s/^/  Warning:     /' | sed '2,$s/^/  /' >&2
    fi
    echo "Replaces (served now):"
    if [ -r "${T}/cert.pem" ] && openssl x509 -in "${T}/cert.pem" -noout 2>/dev/null; then
        printf '  %s, issued by %s, valid until %s\n' "$(openssl x509 -in "${T}/cert.pem" -noout -subject | sed 's/^subject=[[:space:]]*//')" \
            "$([ "$(openssl x509 -in "${T}/cert.pem" -noout -subject | sed 's/^subject=//')" = "$(openssl x509 -in "${T}/cert.pem" -noout -issuer | sed 's/^issuer=//')" ] && echo 'itself (self-signed)' || openssl x509 -in "${T}/cert.pem" -noout -issuer | sed 's/^issuer=[[:space:]]*//')" \
            "$(openssl x509 -in "${T}/cert.pem" -noout -enddate | cut -d= -f2)"
    else echo "  (not readable by $(id -un): run with sudo to see it)"; fi
    echo
    if [ "${DRY_RUN}" = 1 ]; then ok "(dry run) a real run installs it (old pair -> tls/*.prev), reloads nginx and waits for the core to see ${want}"; exit 0; fi
    if [ "${ASSUME_YES}" = 0 ] && { [ -n "${OKYOUIN_ASSUME_TTY:-}" ] || [ -t 0 ]; }; then
        printf 'Apply this certificate on the gate? [y/N]: '
        read -r answer || answer=""
        case "${answer}" in y|Y|yes|YES|Yes) ;; *) echo "cancelled. Nothing was changed."; exit 1 ;; esac
    fi
    [ -w "${T}" ] || die "${T} is not writable by $(id -un). Nothing was changed. Run:  ${SSELF} tls …"
    running gate-web || die "the gate's web container is not running, so nginx cannot be reloaded. Nothing was changed.
  Start the gate first (${RERUN} reinstalls; or: docker compose -p ${PROJECT} --project-directory ${HERE} --env-file ${ENV_FILE} -f ${COMPOSE_FILE} up -d)."
    since="$(date +%s)"
    # Installed but not served (nginx not reloaded yet): reload only, tls/*.prev stays the pair before it.
    if [ "${same}" = 1 ]; then info "tls/cert.pem is already this certificate — only reloading nginx"
    else tls_put "${T}" "${TLS_CERT}" "${TLS_KEY}" "${TLS_CHAIN}"; fi
    if ! err="$(nginx_reload)"; then
        if [ "${same}" = 0 ] && [ -f "${T}/cert.pem.prev" ]; then
            mv -f "${T}/cert.pem.prev" "${T}/cert.pem"; mv -f "${T}/key.pem.prev" "${T}/key.pem"
            nginx_reload >/dev/null || true
        fi
        die "nginx refused the new pair: ${err}
  The previous pair is back in place and still served. Check the files (PEM, key without passphrase) and run this again."
    fi
    for _ in 1 2 3 4 5; do [ "$(served_sha)" = "${want}" ] && break; sleep 1; done
    if [ "$(served_sha)" = "${want}" ]; then ok "nginx reloaded: the gate serves the new certificate (SHA-256 ${want})"
    else warn "nginx reloaded, but https on port $(envv OKY_GATE_HTTPS_PORT) did not show the new certificate from this host (a proxy in front?)."; fi
    [ "${same}" = 1 ] || info "old pair kept as tls/*.prev (${SELF} tls --rollback puts it back)"
    step "asking the agent to heartbeat now, so the core sees it (waiting up to ${OKY_GATE_TLS_WAIT_S:-75} s) …"
    seen=0; wait_core_sees "${want}" "${since}" || seen=$?
    if [ "${seen}" = 0 ]; then
        ok "the core has it: Settings > Oky-Gate > $(sval "$(agent_status)" gate_name) > Certificate shows SHA-256 ${want}"
        exit 0
    fi
    if [ "${seen}" = 2 ]; then
        warn "the certificate is installed and served, but the gate cannot talk to the core (state $(sval "${LAST_STATUS}" state)):"
        state_fix "$(sval "${LAST_STATUS}" state)" "$(sval "${LAST_STATUS}" message)" >&2
        exit 1
    fi
    warn "the core has not confirmed the new certificate yet (gate state $(sval "${LAST_STATUS}" state))."
    state_fix "$(sval "${LAST_STATUS}" state)" "$(sval "${LAST_STATUS}" message)" >&2
    exit 1
fi

# =============================================================================
# --reset-trust alone: forget the pinned core certificate (spec §4.3)
# =============================================================================
if [ "${RESET_TRUST}" = 1 ] && [ -z "${CORE}${TOKEN_FILE}${JC_TOKEN}${OKY_GATE_JOIN_TOKEN:-}" ]; then
    need_installed
    [ "$(envv OKY_GATE_CORE_TRUST)" = pin ] || die "this gate does not pin the core's certificate (OKY_GATE_CORE_TRUST=$(envv OKY_GATE_CORE_TRUST)), so there is no pin to reset."
    [ "${DRY_RUN}" = 0 ] || { ok "(dry run) would set the one-shot reset-trust flag and restart the agent"; exit 0; }
    step "clearing the core key pin (one-shot; the next contact pins the key the core presents)"
    running gate-agent || dc up -d --no-deps --pull never gate-agent >/dev/null
    dc exec -T gate-agent sh -c "touch ${STATE_DIR}/reset-trust" || die "could not set the reset flag in the agent's state volume."
    since="$(date +%s)"
    dc restart gate-agent >/dev/null 2>&1
    for _ in $(seq 1 30); do
        st="$(agent_status || true)"; [ "$(fresh_state "${st}" "${since}")" = RUNNING ] && break; sleep 3
    done
    if [ "$(fresh_state "${st}" "${since}")" = RUNNING ]; then
        ok "re-pinned: core key pin $(key_pin "${st}") — the gate is RUNNING"; exit 0
    fi
    warn "the gate is $(sval "${st}" state) after the reset."; state_fix "$(sval "${st}" state)" "$(sval "${st}" message)" >&2; exit 1
fi

# =============================================================================
# install
# =============================================================================
ENV_OUT="${ENV_FILE}"; OUT="${HERE}"
if [ "${DRY_RUN}" = 1 ]; then OUT="${HERE}/dry-run"; ENV_OUT="${OUT}/.env"; fi
BUNDLE_VER="$(head -1 "${HERE}/../VERSION" 2>/dev/null | tr -d '[:space:]' || true)"
[ -n "${BUNDLE_VER}" ] || BUNDLE_VER="$(envv OKYOUIN_VERSION)"
[ -n "${BUNDLE_VER}" ] || die "no VERSION file in the bundle (${HERE}/../VERSION). Unpack the complete release bundle."
PREFIX="$(envv OKYOUIN_IMAGE_PREFIX)"; PREFIX="${PREFIX:-${OKYOUIN_IMAGE_PREFIX:-$(envv OKYOUIN_IMAGE_PREFIX "${HERE}/../.env.example")}}"
PREFIX="${PREFIX:-ghcr.io/taranaclabs/okyouin}"

# Values: the command line, else the installed .env, else the defaults.
OLD_CORE="$(envv OKY_GATE_CORE_URL)"
CORE="${CORE:-${OLD_CORE}}"; CORE="${CORE%/}"
PUBLIC_HOST="${PUBLIC_HOST:-$(envv OKY_GATE_PUBLIC_HOST)}"
HTTPS_PORT="${HTTPS_PORT:-$(envv OKY_GATE_HTTPS_PORT)}"; HTTPS_PORT="${HTTPS_PORT:-443}"
HTTPS_BIND="$(envv OKY_GATE_HTTPS_BIND)"; HTTPS_BIND="${HTTPS_BIND:-${OKY_GATE_HTTPS_BIND:-0.0.0.0}}"
CORE_TRUST="${CORE_TRUST:-$(envv OKY_GATE_CORE_TRUST)}"; CORE_TRUST="${CORE_TRUST:-pin}"
GATE_IMAGE_OVR="$(envv OKYOUIN_GATE_IMAGE)"; GATE_IMAGE_OVR="${GATE_IMAGE_OVR:-${OKYOUIN_GATE_IMAGE:-}}"
WEB_IMAGE_OVR="$(envv OKYOUIN_WEB_IMAGE)"; WEB_IMAGE_OVR="${WEB_IMAGE_OVR:-${OKYOUIN_WEB_IMAGE:-}}"

[ -n "${CORE}" ] || die "missing --core <url>: the core's address as this host reaches it, e.g. https://core.example.lan.
  The core prints the whole command: Settings > Oky-Gate > Add (or ${CORE_UI})."
case "${CORE}" in
    https://*) ;;
    *) die "--core must be an https:// address; got '${CORE}'. The gate signs every request, but its channel to the core is TLS." ;;
esac
case "${CORE}" in *'?'*|*'#'*|*[[:space:]]*) die "--core '${CORE}' must be a plain address (no query, fragment or space)." ;; esac
case "${CORE}" in */api/v1|*/api/v1/*) die "--core '${CORE}' ends in /api/v1: give the core's address without it (e.g. ${CORE%%/api/v1*}). The gate adds the path itself." ;; esac
case "${CORE_TRUST}" in pin|ca|any) ;; *) die "--core-trust must be pin, ca or any; got '${CORE_TRUST}'." ;; esac
if [ "${CORE_TRUST}" = ca ]; then
    [ -n "${CORE_CA}" ] || [ -f "${HERE}/trust/ca.pem" ] || die "--core-trust ca needs --core-ca <pem>: the CA bundle the core's certificate is issued from."
    if [ -n "${CORE_CA}" ]; then
        [ -r "${CORE_CA}" ] || die "--core-ca ${CORE_CA}: no such readable file."
        openssl x509 -in "${CORE_CA}" -noout 2>/dev/null || die "--core-ca ${CORE_CA} is not a PEM certificate."
    fi
elif [ -n "${CORE_CA}" ]; then
    die "--core-ca is used only with --core-trust ca (now: ${CORE_TRUST}). Give both, or neither."
fi
case "${HTTPS_PORT}" in ''|*[!0-9]*) die "--https-port must be a port number; got '${HTTPS_PORT}'." ;; esac
[ "${HTTPS_PORT}" -ge 1 ] && [ "${HTTPS_PORT}" -le 65535 ] || die "--https-port ${HTTPS_PORT} is out of range (1-65535)."
if [ -z "${PUBLIC_HOST}" ]; then
    PUBLIC_HOST="$(hostname -f 2>/dev/null || hostname)"
    warn "no --public-host: using this host's name '${PUBLIC_HOST}'. Give the name users' browsers and phones reach the gate by."
fi
printf '%s' "${PUBLIC_HOST}" | grep -qxE '[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?|[0-9a-fA-F:]+' \
    || die "--public-host '${PUBLIC_HOST}' is not a host name or IP address (no scheme, no port: mfa.example.com)."
if { [ -n "${TLS_CERT}" ] || [ -n "${TLS_KEY}" ] || [ -n "${TLS_CHAIN}" ]; } && { [ -z "${TLS_CERT}" ] || [ -z "${TLS_KEY}" ]; }; then
    die "--tls-cert and --tls-key go together (and --tls-chain only with them)."
fi

# The token: a file, '-' (stdin; a hidden prompt on a terminal), the environment, a prompt on a terminal.
TOKEN="${JC_TOKEN}"; JC_TOKEN=""
read_hidden() { printf '%s' "${TAG}: join token (shown once in the core beside the command; input is hidden): " >&2; read -rs TOKEN || TOKEN=""; printf '\n' >&2; }
if [ -n "${TOKEN}" ]; then
    :  # from the join code
elif [ -n "${TOKEN_FILE}" ]; then
    if [ "${TOKEN_FILE}" = - ]; then
        if [ -t 0 ]; then read_hidden; else TOKEN="$(cat)"; fi
    else
        case "${TOKEN_FILE}" in /*) ;; *) TOKEN_FILE="${CALLER_PWD}/${TOKEN_FILE}" ;; esac
        [ -r "${TOKEN_FILE}" ] || die "--token-file ${TOKEN_FILE}: not readable."
        TOKEN="$(cat -- "${TOKEN_FILE}")"
    fi
elif [ -n "${OKY_GATE_JOIN_TOKEN:-}" ]; then
    TOKEN="${OKY_GATE_JOIN_TOKEN}"
elif [ "${INSTALLED}" = 0 ] && [ -t 0 ]; then
    read_hidden
fi
unset OKY_GATE_JOIN_TOKEN
TOKEN="$(printf '%s' "${TOKEN}" | tr -d '[:space:]')"
if [ -z "${TOKEN}" ]; then
    [ "${INSTALLED}" = 1 ] || refuse "no join token. Nothing was changed. The core shows it once beside the install command
  (Settings > Oky-Gate > Add, or ${CORE_UI}; single-use, 60 minutes). Paste it at the prompt
  (--token-file -), or give --token-file <path>, or set OKY_GATE_JOIN_TOKEN."
    [ "${INSTALLED}" = 0 ] || [ "${CORE}" = "${OLD_CORE}" ] || die "--core changes the core (${OLD_CORE} -> ${CORE}): moving a gate needs a FRESH join token from the
  new core (${CORE_UI}), and --reset-trust when it presents another certificate. Nothing was changed."
fi
[ -z "${TOKEN}" ] || printf '%s' "${TOKEN}" | grep -qxE '[A-Za-z0-9_-]{16,256}' \
    || die "that is not a join token (it is a URL-safe string of 43 characters). Copy it again from the core; nothing was changed."

# ── 1. the host ──────────────────────────────────────────────────────────────────
step "[1/6] this host"
v="$(hc_docker_version)"
if [ -n "${v}" ] && ! _hc_ver_ge "${v}" "${HC_DOCKER_MIN}"; then
    refuse "Docker ${v} is too old — the gate needs Docker Engine ${HC_DOCKER_MIN} or newer. Nothing was changed. Update it:
$(hc_docker_update_cure)"
fi
c="$(hc_compose_version)"
if [ -n "${c}" ] && ! _hc_ver_ge "${c}" "${HC_COMPOSE_MIN}"; then
    refuse "Docker Compose ${c} is too old — the gate's compose file needs ${HC_COMPOSE_MIN} or newer. Update it:
$(hc_docker_update_cure)"
fi
command -v curl >/dev/null 2>&1 || refuse "curl is not installed (it asks the core whether the token is good before anything is written).
  Install it (sudo apt-get install curl) and run this again."
clock="$(hc_clock_synced)"
case "${clock}" in
    yes) ok "Docker ${v:-?}, Compose ${c:-?}; the clock is NTP-synchronised" ;;
    *)  if [ -n "${CLOCK_OK}" ]; then
            warn "the clock is not reported as NTP-synchronised (${clock:-cannot tell}); going on because --accept-unsynced-clock was given"
        elif [ -z "${clock}" ]; then
            warn "cannot tell whether the clock is synchronised (no timedatectl). The core refuses signatures more than 300 s off: keep NTP running."
        else
            refuse "this host's clock is not NTP-synchronised (timedatectl NTPSynchronized=${clock}).
  Why: every request the gate signs carries a timestamp; the core refuses one more than 300 s off, and the gate
  then answers every user with an error. How: turn time synchronisation on and wait until it says yes:
      sudo timedatectl set-ntp true      ·      timedatectl show -p NTPSynchronized
  If the time is kept by other means (the hypervisor) and you checked it, add --accept-unsynced-clock."
        fi ;;
esac
if [ -n "$(dc ps -q gate-web 2>/dev/null || true)" ] && [ "$(envv OKY_GATE_HTTPS_PORT)" = "${HTTPS_PORT}" ]; then
    info "port ${HTTPS_PORT}: held by this gate already"
else
    holders="$(hc_port_holders "${HTTPS_PORT}" tcp "${HTTPS_BIND}" || true)"
    [ -z "${holders}" ] || refuse "port ${HTTPS_PORT}/tcp is already in use on this host:
${holders}
  Why: the gate publishes its HTTPS there. How: stop what holds it (sudo ss -lntp 'sport = :${HTTPS_PORT}'), or install
  on another port with --https-port <port> (then publish that one to the internet)."
    ok "port ${HTTPS_PORT}/tcp is free"
fi

# ── 2. the core and the token ─────────────────────────────────────────────────────
step "[2/6] the core at ${CORE} and the join token"
GATE_NAME=""; CORE_CONTRACT=""; CORE_VERSION=""
jfield() {  # <json file> <key> → a flat string value
    sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" "$1" | head -1
}
if [ -z "${TOKEN}" ]; then
    if [ "${INSTALLED}" = 1 ]; then info "no token given: the gate keeps its enrollment (a fresh token re-enrolls it)"
    else info "no token: the core and the token were not checked"; fi
else
    tls_opt=(-k); [ "${CORE_TRUST}" = ca ] && tls_opt=(--cacert "${CORE_CA:-${HERE}/trust/ca.pem}")
    rc=0
    code="$(printf '{"token":"%s"}' "${TOKEN}" | curl -sS --max-time 15 "${tls_opt[@]}" -o "${WORK}/check.json" -w '%{http_code}' \
        -X POST -H 'Content-Type: application/json' --data @- "${CORE}/api/v1/gate/enroll/check" 2>"${WORK}/curl.err")" || rc=$?
    err="$(head -c 300 "${WORK}/curl.err" 2>/dev/null || true)"
    if [ "${rc}" -ne 0 ]; then
        case "${rc}" in
            6)  refuse "cannot resolve the core's name in '${CORE}'. Nothing was changed. Use a name or address this host can resolve and reach." ;;
            7)  case "${CORE}" in
                    *://localhost[:/]*|*://localhost|*://127.*|*://\[::1\]*)
                        refuse "nothing answers at '${CORE}'. 'localhost' here is this gate host, not the core — use the core's address as seen from here." ;;
                    *)  refuse "nothing answers at '${CORE}' (connection refused or no route). Check the address, the port and the firewall from this host to the core." ;;
                esac ;;
            28) refuse "the core at '${CORE}' did not answer within 15 seconds. Check the address, the port and any firewall between this host and the core." ;;
            35|56|58|59|60|77|80|83|90|91)
                refuse "the TLS handshake with '${CORE}' failed: ${err}
  Something answers there, but not as https${CORE_CA:+ — or not with a certificate --core-ca signed}." ;;
            *)  refuse "could not reach the core at '${CORE}': ${err}" ;;
        esac
    else
        detail="$(jfield "${WORK}/check.json" detail)"
        case "${code}" in
            200)
                GATE_NAME="$(jfield "${WORK}/check.json" gate_name)"
                CORE_CONTRACT="$(jfield "${WORK}/check.json" contract_version)"
                CORE_VERSION="$(jfield "${WORK}/check.json" core_version)"
                ok "core reachable (OkYouIn ${CORE_VERSION:-?}); the token is valid for gate '${GATE_NAME}' until $(jfield "${WORK}/check.json" expires_at)" ;;
            404)
                refuse "'${CORE}' answers, but not as an OkYouIn core with Oky-Gate (HTTP 404 on /api/v1/gate/enroll/check).
  Check the address (the console's address, without /api/v1), and that the core runs a release with Oky-Gate." ;;
            400|409|410|422)
                refuse "the core refused the token: ${detail:-HTTP ${code}}
  How: issue a FRESH join token (${CORE_UI}); a token is single-use, expires after 60 minutes, and a newer one
  replaces the older. Then run this command again." ;;
            429) refuse "the core rate-limits enrollment checks from this address (HTTP 429). Wait a minute and run this again." ;;
            403) refuse "the core refused this host (HTTP 403${detail:+: ${detail}}). Its IP may be blocked for the console in the core's access rules." ;;
            *)   refuse "the core at '${CORE}' answered HTTP ${code}${detail:+: ${detail}}." ;;
        esac
    fi
fi

# ── 3. the images ─────────────────────────────────────────────────────────────────
# The environment compose renders from — the .env a real run writes (here, or ./dry-run/).
write_env() {  # <file>
    {
        echo "# Oky-Gate — written by oky-gate-install.sh $(date -u +%Y-%m-%dT%H:%M:%SZ). Re-run the installer to change it."
        echo "OKY_GATE_PROJECT=${PROJECT}"
        echo "OKYOUIN_VERSION=${BUNDLE_VER}"
        echo "OKYOUIN_IMAGE_PREFIX=${PREFIX}"
        [ -z "${GATE_IMAGE_OVR}" ] || echo "OKYOUIN_GATE_IMAGE=${GATE_IMAGE_OVR}"
        [ -z "${WEB_IMAGE_OVR}" ] || echo "OKYOUIN_WEB_IMAGE=${WEB_IMAGE_OVR}"
        [ -z "${OVERRIDE}" ] || echo "OKY_GATE_COMPOSE_OVERRIDE=${OVERRIDE}"
        echo "OKY_GATE_CORE_URL=${CORE}"
        echo "OKY_GATE_CORE_TRUST=${CORE_TRUST}"
        [ "${CORE_TRUST}" != ca ] || echo "OKY_GATE_CORE_CA=/etc/oky-gate/trust/ca.pem"
        echo "OKY_GATE_PUBLIC_HOST=${PUBLIC_HOST}"
        echo "OKY_GATE_HTTPS_PORT=${HTTPS_PORT}"
        echo "OKY_GATE_HTTPS_BIND=${HTTPS_BIND}"
        echo "OKY_GATE_FILES_GID=${FILES_GID}"
    } > "$1"
}
write_env "${WORK}/env"
mapfile -t REFS < <(gcompose "${WORK}/env" config --images 2>"${WORK}/cfg.err" | sed '/^$/d' | sort -u)
[ ${#REFS[@]} -gt 0 ] || die "docker compose could not read docker-compose.gate.yml: $(tail -3 "${WORK}/cfg.err")"
GATE_IMAGE="$(gcompose "${WORK}/env" config --images gate-agent 2>/dev/null | head -1)"
[ -n "${GATE_IMAGE}" ] || GATE_IMAGE="${GATE_IMAGE_OVR:-${PREFIX}-gate:${BUNDLE_VER}}"
if [ "${NO_START}" = 1 ] && [ "${DRY_RUN}" = 0 ]; then
    step "[3/6] images: not checked (--no-start)"
else
    step "[3/6] the images: ${REFS[*]}"
    IMG_ARCHIVE_NAME_HINT="okyouin-gate-images-${BUNDLE_VER}.tar.zst"
    if [ -n "${IMAGES_ARG}" ]; then
        IMAGES_ARG="$(img_gate_archive "${IMAGES_ARG}")"
        if img_check_archive "${IMAGES_ARG}"; then
            ok "${IMAGES_ARG##*/}: ${IMG_VERIFY_NOTE}"
            if [ "${DRY_RUN}" = 1 ]; then
                lrc=0; img_archive_lacks "${IMAGES_ARG}" "${REFS[@]}" || lrc=$?
                if [ "${lrc}" = 1 ]; then img_refuse_missing archive "${IMAGES_ARG}" "${SELF} …" "${IMG_LACKING[@]}" || true; refuse "the archive lacks images (above)."
                else info "(dry run) ${IMAGES_ARG##*/} holds what the gate runs; a real run loads it"; fi
            else
                img_check_space "${IMAGES_ARG}" 256 || die "not enough free disk for the images (above)."
                img_load_archive "${IMAGES_ARG}" || die "the image archive could not be loaded (above)."
            fi
        else
            refuse "the image archive was refused (above)."
        fi
    fi
    mapfile -t MISSING < <(img_missing "${REFS[@]}")
    if [ ${#MISSING[@]} -gt 0 ] && [ "${DRY_RUN}" = 1 ]; then
        [ -n "${IMAGES_ARG}" ] || info "(dry run) not on this host yet: ${MISSING[*]} — a real run pulls them$([ "${SKIP_PULL:-0}" = 1 ] && echo ' (SKIP_PULL=1: it would refuse)')"
    elif [ ${#MISSING[@]} -gt 0 ]; then
        if [ -n "${IMAGES_ARG}" ]; then
            img_refuse_missing archive "${IMAGES_ARG}" "${SELF} …" "${MISSING[@]}" || true; die "the images above are not on this host."
        elif [ "${SKIP_PULL:-0}" = 1 ]; then
            img_refuse_missing skip-pull "" "${SELF} …" "${MISSING[@]}" || true; die "the images above are not on this host."
        fi
        step "pulling ${MISSING[*]} …"
        gcompose "${WORK}/env" pull -q || true
        mapfile -t MISSING < <(img_missing "${REFS[@]}")
        [ ${#MISSING[@]} -eq 0 ] || { img_refuse_pull_failed "${SELF} …" "${MISSING[@]}" || true; die "the gate's images could not be pulled."; }
    fi
    [ ${#MISSING[@]} -gt 0 ] || ok "every image is on this host (nothing pulled)"
fi

# ── 4. the contract ──────────────────────────────────────────────────────────────
if [ -z "${CORE_CONTRACT}" ]; then
    step "[4/6] contract: not checked (no token, so the core was not asked)"
elif [ "${NO_START}" = 1 ]; then
    step "[4/6] contract: the core speaks gate contract ${CORE_CONTRACT}; $([ "${DRY_RUN}" = 1 ] && echo 'a real run checks the image against it' || echo 'not checked (--no-start)')"
else
    step "[4/6] the gate contract"
    mine="$(docker run --rm --network none --entrypoint python "${GATE_IMAGE}" -c \
        'from app.modules.gates.versioning import GATE_CONTRACT_VERSION as c; print(c)' 2>/dev/null | tr -d '[:space:]' || true)"
    if [ -z "${mine}" ]; then
        die "could not read the gate contract from ${GATE_IMAGE}. Nothing was written. The image is not an Oky-Gate agent of this
  bundle; load the bundle's own images (--images okyouin-gate-images-${BUNDLE_VER}.tar.zst) and run this again."
    elif [ "${mine}" != "${CORE_CONTRACT}" ]; then
        die "this bundle's gate (release ${BUNDLE_VER}) speaks gate contract ${mine}, the core (OkYouIn ${CORE_VERSION:-?}) speaks ${CORE_CONTRACT}.
  Nothing was written. Why: a gate on another contract forwards nothing (the core answers it 'being updated').
  How: unpack the bundle of release ${CORE_VERSION:-<the core release>} on this host (with okyouin-gate-images-${CORE_VERSION:-<ver>}.tar.zst)
  and run this command from its gate/ directory."
    fi
    ok "the gate image speaks contract ${mine}, as the core does$([ "${CORE_VERSION}" = "${BUNDLE_VER}" ] || echo " (bundle ${BUNDLE_VER}, core ${CORE_VERSION} — the contract decides)")"
fi

# ── 5. the browser certificate ────────────────────────────────────────────────────
step "[5/6] the browser certificate for ${PUBLIC_HOST}"
mkdir -p "${OUT}"
if [ -n "${TLS_CERT}" ]; then
    if tls_check "${TLS_CERT}" "${TLS_KEY}" "${TLS_CHAIN}" "${PUBLIC_HOST}" > "${WORK}/tls.reason"; then
        ok "${TLS_NOTE}"
        tls_put "${OUT}/tls" "${TLS_CERT}" "${TLS_KEY}" "${TLS_CHAIN}"
        ok "installed into ${OUT#"${HERE}"/}/tls/ (an earlier pair -> tls/*.prev)"
    else
        refuse "the certificate (--tls-cert/--tls-key) was refused.
$(sed 's/^/  /' "${WORK}/tls.reason")"
    fi
elif [ -f "${HERE}/tls/cert.pem" ] && [ -f "${HERE}/tls/key.pem" ] && host_in_sans "${PUBLIC_HOST}" "${HERE}/tls/cert.pem"; then
    ok "kept: tls/cert.pem (it names ${PUBLIC_HOST}; replace it with: ${SELF} tls --cert <pem> --key <pem>)"
    [ "${DRY_RUN}" = 0 ] || { mk_dir "${OUT}/tls"; cp -p "${HERE}/tls/cert.pem" "${HERE}/tls/key.pem" "${OUT}/tls/"; }
else
    [ ! -f "${HERE}/tls/cert.pem" ] || [ "${DRY_RUN}" = 1 ] || { cp -p "${HERE}/tls/cert.pem" "${HERE}/tls/cert.pem.prev"; cp -p "${HERE}/tls/key.pem" "${HERE}/tls/key.pem.prev" 2>/dev/null || true; }
    self_signed "${OUT}/tls" "${PUBLIC_HOST}"
    ok "generated a self-signed certificate for ${PUBLIC_HOST} (825 days)"
    warn "self-signed: browsers warn, and phones refuse Web Push pairing without a trusted certificate. Install one for
  ${PUBLIC_HOST} when you have it:  ${SSELF} tls --cert <pem> --key <pem> [--chain <pem>]"
fi

# ── 6. write, start, wait ─────────────────────────────────────────────────────────
step "[6/6] configuration$([ "${NO_START}" = 1 ] || echo ', start')"
write_env "${WORK}/env.final"; put_file "${ENV_OUT}" 644 < "${WORK}/env.final"
mk_dir "${OUT}/join"; mk_dir "${OUT}/trust"
if [ "${DRY_RUN}" = 1 ]; then
    info "(dry run) the join token is not written; a real run writes it to join/join.token (0660, blanked by the agent)"
else
    if [ -n "${TOKEN}" ]; then printf '%s' "${TOKEN}" | put_file "${OUT}/join/join.token" 660
    elif [ ! -f "${OUT}/join/join.token" ]; then : | put_file "${OUT}/join/join.token" 660; fi
fi
[ -z "${CORE_CA}" ] || put_file "${OUT}/trust/ca.pem" 644 < "${CORE_CA}"
# Everything the containers read on the files group — also what an earlier release gave gid 999
# (a kept certificate, *.prev): a re-run of the install moves it.
[ "${DRY_RUN}" = 1 ] || chgrp -R "${FILES_GID}" "${OUT}/tls" "${OUT}/join" "${OUT}/trust" 2>/dev/null || true
ok "wrote $([ "${DRY_RUN}" = 1 ] && echo dry-run/).env, join/, tls/, trust/ (files group ${FILES_LABEL}: the containers read them; root and the containers only)"
TOKEN=""

if [ "${DRY_RUN}" = 1 ]; then
    if [ "${DRY_REFUSED}" = 1 ]; then
        printf '\n%s\n' "${c_red}Dry run: a real install would stop at the refusal(s) above.${c_reset} The configuration it would write is in ./dry-run/." >&2
        exit 2
    fi
    printf '\n%s\n' "${c_amber}✓ Dry run: every check passed.${c_reset} The configuration a real run writes is in ./dry-run/; nothing was started."
    exit 0
fi
if [ "${NO_START}" = 1 ]; then
    ok "configuration written; nothing started (--no-start). Start:  ${START}   (re-run without --no-start)"
    exit 0
fi

since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"; since_s="$(date +%s)"
dc up -d --force-recreate --pull never --remove-orphans >/dev/null 2>"${WORK}/up.err" || die "docker compose could not start the gate:
$(tail -5 "${WORK}/up.err")"
if [ "${RESET_TRUST}" = 1 ]; then
    since_s="$(date +%s)"
    dc exec -T gate-agent sh -c "touch ${STATE_DIR}/reset-trust" && dc restart gate-agent >/dev/null 2>&1 && info "reset-trust: the core's certificate is pinned anew"
fi
ok "started (compose project ${PROJECT}); waiting for the gate to reach RUNNING (up to ${OKY_GATE_WAIT_S:-90} s) …"
waited=0; st=""
while [ "${waited}" -lt "${OKY_GATE_WAIT_S:-90}" ]; do
    st="$(agent_status || true)"; state="$(fresh_state "${st}" "${since_s}")"
    [ "${state}" = RUNNING ] && break
    case "${state}" in TRUST_MISMATCH|REENROLL_REQUIRED|UPDATE_REQUIRED) [ "${waited}" -ge 9 ] && break ;; esac
    if [ -z "$(dc ps -q --status running gate-agent 2>/dev/null)" ] && [ "${waited}" -ge 9 ]; then break; fi
    sleep 3; waited=$((waited + 3))
done
state="$(fresh_state "${st}" "${since_s}")"
web_code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 "https://$([ "${HTTPS_BIND}" = 0.0.0.0 ] && echo 127.0.0.1 || echo "${HTTPS_BIND}"):${HTTPS_PORT}/" 2>/dev/null || true)"
if [ "${state}" = RUNNING ] && [ "${web_code}" = 200 ]; then
    url="https://${PUBLIC_HOST}$([ "${HTTPS_PORT}" = 443 ] || printf ':%s' "${HTTPS_PORT}")"
    cat <<EOF

${c_amber}✓ The gate '$(sval "${st}" gate_name)' is RUNNING${c_reset} — the core shows it Online (Settings > Oky-Gate).
  Portal:      ${url}   (publish TCP ${HTTPS_PORT} to the internet; outbound only to ${CORE})
  Versions:    gate $(sval "${st}" release), contract $(sval "${st}" contract), core $(sval "${st}" core_version)
  Core key pin: $(p="$(key_pin "${st}")"; echo "${p:-(trust ${CORE_TRUST})}")
  Certificate: $(sha256_of "${HERE}/tls/cert.pem")

  ${SELF} status                                  # what it is doing (no network call)
  ${SELF} tls --cert <pem> --key <pem>            # install a trusted certificate
EOF
    exit 0
fi
{
    echo
    echo "${c_red}✗ The gate did not reach RUNNING${c_reset} (state ${state:-unknown} after ${waited} s; HTTPS on ${HTTPS_PORT}: ${web_code:-no answer})."
    state_fix "${state}" "$(sval "${st}" message)"
    if [ "${web_code}" != 200 ]; then
        echo "  The web container (nginx) says:"
        dc logs --no-color --since "${since}" --tail 8 gate-web 2>&1 | sed 's/^/    /'
    fi
    if [ -z "$(dc ps -q --status running gate-agent 2>/dev/null)" ] || [ -z "${state}" ] || [ "${state}" = UNKNOWN ]; then
        echo "  The agent says:"
        dc logs --no-color --since "${since}" --tail 8 gate-agent 2>&1 | sed 's/^/    /'
    fi
    echo "  It keeps retrying; once the cause is fixed nothing else is needed.  ${SELF} status  shows where it is."
} >&2
exit 1
