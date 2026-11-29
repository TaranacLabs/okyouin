#!/usr/bin/env bash
# =============================================================================
# OkYouIn installer (single node)
#
# First run:   checks the host, generates every secret, makes sure every image is on
#              this host (pull, or --images), THEN writes .env and secrets/master_key
#              and starts the stack. A run that stops before the start writes nothing.
# Later runs:  detects the existing .env, NEVER regenerates a secret (a new
#              MASTER_KEY could not open a single secret in the database), adds
#              only a missing backfillable one, repairs file modes, and (re)starts
#              the stack. A first install that did not finish is said so and continued.
#              Updating to a new release: ./okyouin update. Removing: ./okyouin uninstall.
# Images, in this order (said in one line): --images <archive> → that archive; else every
#              image of the release already on this host (an appliance) → used, nothing pulled;
#              else okyouin-images-<version>.tar.zst beside this bundle directory → loaded,
#              nothing pulled; else pulled from the registry.
# --images <file>  install offline from the release's image archive
#              (okyouin-images-<version>.tar.zst, next to the bundle tarball): checked
#              against the SHA256SUMS beside it, loaded, nothing pulled (implies SKIP_PULL).
# --no-start:  write / repair the configuration, do not pull, load or start anything.
# --dry-run:   run every check and write the configuration a real run would write
#              into ./dry-run/ instead of here — .env and secrets/ are not touched,
#              nothing is pulled, loaded, started or created in Docker. A refusal is
#              reported ("a real install would stop here") and the run goes on; the exit
#              status is 2 when there was one. Generated values are never printed.
#
# Pre-seeding (unattended install; all optional, read on the FIRST run only):
#   INITIAL_ADMIN_USERNAME             the first administrator (default: asked, else admin)
#   OKYOUIN_MASTER_KEY_FILE=<path>     install with an EXISTING master key (a new host
#                                      that will restore a backup made with that key)
#   OKYOUIN_HTTPS_PORT, OKYOUIN_HTTP_PORT, OKYOUIN_HTTP_BIND, RADIUS_AUTH_PORT,
#   RADIUS_ACCT_PORT, STUN_PORT, OKYOUIN_HTTP_REDIRECT_PORT (HTTP -> HTTPS redirect, default 80;
#   an EMPTY value switches it off: OKYOUIN_HTTP_REDIRECT_PORT= ./install.sh), EDGE_NET_PREFIX, OKYOUIN_IMAGE_PREFIX, OKYOUIN_VERSION,
#   HTTPS_PROXY, HTTP_PROXY, NO_PROXY  (outbound proxy of the api)
#   OUTGOING_CA_CERTFILE=<pem>         CA of a TLS-inspecting proxy (outbound HTTPS of the api)
#   SKIP_PULL=1                        use images already on this host (every one must be
#                                      here: a missing one is a refusal that names it)
#   OKYOUIN_BASE_URL=https://<name>    the server's address for system.base_url (read on any
#                                      run that finds it empty; default https://<this host's IP>)
# The server's address (system.base_url: OIDC issuer, SAML entity IDs, Web Push, e-mail links):
#              every run that starts the stack fills it when it is EMPTY — https://<the source
#              address of the default route>[:OKYOUIN_HTTPS_PORT when not 443] — and says so in
#              one line. A value already set is never changed. Change it in Settings > General.
#
# Requires: docker (Engine + the compose plugin), openssl; zstd for a .tar.zst archive.
# =============================================================================
set -euo pipefail

# Where the operator stood: a relative --images path is relative to it.
CALLER_PWD="${OKYOUIN_CALLER_PWD:-${PWD}}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

ENV_FILE="${SCRIPT_DIR}/.env"
SECRETS_DIR="${SCRIPT_DIR}/secrets"
KEY_FILE="${SECRETS_DIR}/master_key"
COMPOSE_FILE="${SCRIPT_DIR}/docker-compose.yml"
PROJECT=okyouin
# Present from the moment a first install writes .env until its stack has started: a
# later run then knows the directory holds an install that never finished (D2).
INCOMPLETE_MARK="${SCRIPT_DIR}/.okyouin-install-incomplete"

c_bold=$'\033[1m'; c_green=$'\033[32m'; c_yellow=$'\033[33m'; c_red=$'\033[31m'; c_reset=$'\033[0m'
if [ ! -t 1 ]; then c_bold=""; c_green=""; c_yellow=""; c_red=""; c_reset=""; fi
info()  { printf '%s\n' "${c_bold}==>${c_reset} $*"; }
ok()    { printf '%s\n' "${c_green}✓${c_reset} $*"; }
warn()  { printf '%s\n' "${c_yellow}!${c_reset} $*"; }
die()   { printf '%s\n' "${c_red}✗ $*${c_reset}" >&2; exit 1; }

# ── Arguments (before the prerequisite checks, so --help works without docker) ──
NO_START=0
DRY_RUN=0
IMAGES_ARG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --no-start) NO_START=1; shift ;;
    --dry-run)  DRY_RUN=1; NO_START=1; shift ;;
    --images)   [ $# -ge 2 ] && [ -n "$2" ] || die "--images needs the image archive: --images okyouin-images-<version>.tar.zst"
                IMAGES_ARG="$2"; shift 2 ;;
    --images=*) IMAGES_ARG="${1#--images=}"; [ -n "${IMAGES_ARG}" ] || die "--images= needs the image archive"; shift ;;
    -h|--help)  awk 'NR > 2 && /^# =====/ { exit } NR > 2 { sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    *)          die "unknown argument: $1 (supported: --images <file>, --no-start, --dry-run, --help)" ;;
  esac
done
case "${IMAGES_ARG}" in ''|/*) ;; *) IMAGES_ARG="${CALLER_PWD}/${IMAGES_ARG}" ;; esac
if [ -n "${IMAGES_ARG}" ] && [ "${NO_START}" = "1" ] && [ "${DRY_RUN}" != "1" ]; then
    die "--images and --no-start together: --no-start loads no image, so the archive would be ignored. Nothing was changed.
   Install and start:  ./install.sh --images <archive>   ·   configuration only:  ./install.sh --no-start"
fi
# The command to repeat, as the operator would type it (in the refusals): ./okyouin install
# sets it when it runs this script.
AGAIN="${OKYOUIN_INSTALL_AGAIN:-./install.sh}"

# ── Prerequisites ────────────────────────────────────────────────────
command -v docker  >/dev/null 2>&1 || die "docker is not installed. Install Docker Engine with its compose plugin:
   curl -fsSL https://get.docker.com | sudo sh"
command -v openssl >/dev/null 2>&1 || die "openssl is not installed (it generates the secrets). Install it, e.g.  sudo apt-get install openssl"
docker compose version >/dev/null 2>&1 || die "the docker compose plugin is not available. Install it, e.g.  sudo apt-get install docker-compose-plugin"

# `docker` on PATH does not prove this shell can reach the daemon. The usual first-run
# failure: the user was just added to the `docker` group, which only applies to a NEW
# login session (taranac install.sh, same wording).
if ! docker version >/dev/null 2>&1; then
    in_group_db=0; in_group_now=0
    if id -nG "$(id -un)" 2>/dev/null | tr ' ' '\n' | grep -qx docker; then in_group_db=1; fi
    if id -nG          2>/dev/null | tr ' ' '\n' | grep -qx docker; then in_group_now=1; fi
    if [ "$(id -u)" -ne 0 ] && [ "${in_group_db}" -eq 1 ] && [ "${in_group_now}" -eq 0 ]; then
        printf '%s\n' "${c_red}${c_bold}STOP — you need to start a new login session first.${c_reset}" >&2
        printf '%s\n' "  You ARE in the 'docker' group, but THIS terminal hasn't picked it" >&2
        printf '%s\n' "  up yet — group membership only applies to a NEW login session." >&2
        printf '%s\n' "  Do ONE of these, then run  ./install.sh  again:" >&2
        printf '%s\n' "     ${c_bold}• log out and log back in${c_reset}, or" >&2
        printf '%s\n' "     ${c_bold}• run:   newgrp docker${c_reset}" >&2
        exit 1
    fi
    die "Cannot reach the Docker daemon. Make sure it is installed and running, and that
   your user may access it (root, or a member of the docker group)."
fi

# shellcheck source=lib/env-secrets.sh
. "${SCRIPT_DIR}/lib/env-secrets.sh"
# shellcheck source=lib/host-checks.sh
. "${SCRIPT_DIR}/lib/host-checks.sh"
[ -f "${SCRIPT_DIR}/lib/images.sh" ] || die "images.sh is missing from the bundle — re-extract the complete bundle."
# shellcheck source=lib/images.sh
. "${SCRIPT_DIR}/lib/images.sh"
[ -f "${SCRIPT_DIR}/lib/ha-compose.sh" ] || die "ha-compose.sh is missing from the bundle — re-extract the complete bundle."
# shellcheck source=lib/ha-compose.sh
. "${SCRIPT_DIR}/lib/ha-compose.sh"
# A witness host runs only the cluster's 3rd etcd voter (docker-compose.witness.yml): the
# product is never installed on it (B-092).
if [ "$(ha_state "${ENV_FILE}")" = witness ]; then
    die "This host is an HA witness (OKYOUIN_ROLE=witness in .env): it runs only the cluster's 3rd etcd voter,
   and OkYouIn itself is not installed on it. Nothing was changed. Start or restart the witness with
     ./okyouin up -d"
fi

# Where this run writes: here, or ./dry-run/ for a dry run.
if [ "${DRY_RUN}" = "1" ]; then
    OUT_DIR="${SCRIPT_DIR}/dry-run"
    # env-secrets.sh then changes no permission and asks for nothing; it says what a real
    # run would do, by the same privilege ladder (D7).
    export OKYOUIN_DRY_RUN=1
else
    OUT_DIR="${SCRIPT_DIR}"
fi
OUT_ENV="${OUT_DIR}/.env"
OUT_SECRETS="${OUT_DIR}/secrets"
OUT_KEY="${OUT_SECRETS}/master_key"

# The compose files of the state <env file> describes (ha-compose.sh): docker-compose.yml on a
# single node; an HA node's re-run adds the overlay — on the base file alone its database
# would start as a plain Postgres on Patroni's data (and refuse, by design).
install_files() {  # <env file> → HA_COMPOSE_FILES
    HA_COMPOSE_FILES=(-f "${COMPOSE_FILE}")
    [ -f "$1" ] || return 0
    ha_compose_files "${SCRIPT_DIR}" "$1" up || exit 1
}
compose() { install_files "${OUT_ENV}"; docker compose --project-directory "${OUT_DIR}" --env-file "${OUT_ENV}" "${HA_COMPOSE_FILES[@]}" "$@"; }
compose_env() {  # <env file> <args…> — compose against a given .env (the first run's, before it is in place)
    local env_file="$1"; shift
    install_files "${env_file}"
    docker compose --project-directory "${OUT_DIR}" --env-file "${env_file}" "${HA_COMPOSE_FILES[@]}" "$@"
}

# A setting's value: the existing .env's, else the environment's, else the default.
cfg() {  # <KEY> <default>
    local v=""
    [ -f "${ENV_FILE}" ] && v="$(_env_secret_value "${ENV_FILE}" "$1")"
    [ -n "${v}" ] || v="${!1:-}"
    printf '%s' "${v:-$2}"
}

# ── Installations this script must not overwrite ─────────────────────
# Each refusal names what was found and the way out; none changes anything.
if [ ! -f "${ENV_FILE}" ] && [ -e "${KEY_FILE}" ]; then
    die "secrets/master_key exists but .env does not: this directory holds the master key of an
   earlier installation. Nothing was changed. A first install would leave it in place and
   could not explain which database it opens.
   · Put that installation's .env back here and run  ./install.sh  again, or
   · if that key is truly unwanted (keep a copy if any backup was made with it):
       rm '${KEY_FILE}'   then  ./install.sh"
fi
if [ ! -f "${ENV_FILE}" ] && docker volume inspect "${PROJECT}_pg_data" >/dev/null 2>&1; then
    # Where that installation lives: its containers carry compose's working_dir label.
    other_dir="$(docker ps -a --filter "label=com.docker.compose.project=${PROJECT}" \
                 --format '{{.Label "com.docker.compose.project.working_dir"}}' 2>/dev/null | sed '/^$/d' | sort -u | head -1)"
    vols="$(docker volume ls -q --filter "label=com.docker.compose.project=${PROJECT}" 2>/dev/null | paste -sd' ' -)"
    if [ -n "${other_dir}" ] && [ "${other_dir}" != "${SCRIPT_DIR}" ]; then
        where="   It is installed from ${other_dir}$([ -d "${other_dir}" ] || echo ' (that directory no longer exists)'):
   its containers say so. Manage it from there:  cd ${other_dir} && ./okyouin ps"
    else
        where="   No directory of this host claims it (no .env here, no container naming another one)."
    fi
    die "This host already holds an OkYouIn database (docker volume ${PROJECT}_pg_data), but this
   directory has no .env. Nothing was changed.
${where}
   A fresh install would generate a NEW master key that cannot read that database's secrets,
   and a new database password the existing database does not know. It would also reuse the
   other volumes of that installation: ${vols:-${PROJECT}_pg_data}.
   · To keep it: put its .env and secrets/master_key back here, then  ./install.sh
   · Only if that data is truly unwanted, remove that installation (asks you to confirm;
     run it from its directory when it has one, else from here), then  ./install.sh  again:
       ./okyouin uninstall"
fi
if [ -f "${ENV_FILE}" ]; then
    [ -f "${KEY_FILE}" ] || die ".env exists but secrets/master_key does not. Nothing was changed.
   A new key cannot open the secrets this installation's database holds, so none is generated.
   Put the master key back (a copy kept off this host) into ${KEY_FILE}
   — one line, the key only — and run  ./install.sh  again."
    missing=""
    for key in POSTGRES_PASSWORD SECRET_KEY; do
        [ -n "$(_env_secret_value "${ENV_FILE}" "${key}")" ] || missing="${missing} ${key}"
    done
    [ -z "${missing}" ] || die ".env has no value for:${missing}. Nothing was changed.
   They are written on the first install only — a new database password does not change the
   existing database's, and a new SECRET_KEY must be a deliberate choice. Restore them from a
   copy of .env (or set them by hand), then run  ./install.sh  again."
fi

# ── Host checks (before anything is written) ─────────────────────────
HTTPS_PORT="$(cfg OKYOUIN_HTTPS_PORT 443)"
HTTP_PORT="$(cfg OKYOUIN_HTTP_PORT 8080)"
HTTP_BIND="$(cfg OKYOUIN_HTTP_BIND 127.0.0.1)"
RADIUS_AUTH="$(cfg RADIUS_AUTH_PORT 1812)"
RADIUS_ACCT="$(cfg RADIUS_ACCT_PORT 1813)"
STUN="$(cfg STUN_PORT 3478)"
# The pre-seeded server address: refused here, before anything is written.
OKYOUIN_BASE_URL="${OKYOUIN_BASE_URL:-}"; OKYOUIN_BASE_URL="${OKYOUIN_BASE_URL%/}"
if [ -n "${OKYOUIN_BASE_URL}" ]; then
    bu_problem="$(ha_public_url_problem "${OKYOUIN_BASE_URL}")"
    [ -z "${bu_problem}" ] || die "OKYOUIN_BASE_URL='${OKYOUIN_BASE_URL}': ${bu_problem}. Nothing was changed.
   Example:  OKYOUIN_BASE_URL=https://mfa.example.com ${AGAIN}   (or leave it out: https://<this host's IP>)"
fi
for p in "${HTTPS_PORT}" "${HTTP_PORT}" "${RADIUS_AUTH}" "${RADIUS_ACCT}" "${STUN}"; do
    case "${p}" in ''|*[!0-9]*) die "port '${p}' is not a number (check the *_PORT values)" ;; esac
done
# The HTTP -> HTTPS redirect: read RAW (cfg turns empty into the default; empty = off).
# .env decides on a re-run (absent = 80, the compose default); the environment on a first install.
if [ -f "${ENV_FILE}" ]; then
    if grep -qaE '^[[:space:]]*(export[[:space:]]+)?OKYOUIN_HTTP_REDIRECT_PORT=' "${ENV_FILE}"; then
        HTTP_REDIRECT_PORT="$(_env_secret_value "${ENV_FILE}" OKYOUIN_HTTP_REDIRECT_PORT)"
    else
        HTTP_REDIRECT_PORT=80
    fi
else
    HTTP_REDIRECT_PORT="${OKYOUIN_HTTP_REDIRECT_PORT-80}"
fi
case "${HTTP_REDIRECT_PORT}" in
    '') ;;
    *[!0-9]*|0*) die "OKYOUIN_HTTP_REDIRECT_PORT='${HTTP_REDIRECT_PORT}' is not a port (1-65535). Nothing was changed.
   It is the host port of the HTTP -> HTTPS redirect (default 80). To switch the redirect off, set it
   EMPTY — not 0 (docker would publish a random port):  OKYOUIN_HTTP_REDIRECT_PORT= ${AGAIN}
   (on an existing install: the line  OKYOUIN_HTTP_REDIRECT_PORT=  in .env)" ;;
    *) [ "${HTTP_REDIRECT_PORT}" -le 65535 ] || die "OKYOUIN_HTTP_REDIRECT_PORT='${HTTP_REDIRECT_PORT}' is not a port (1-65535). Nothing was changed.
   Empty switches the redirect off:  OKYOUIN_HTTP_REDIRECT_PORT= ${AGAIN}" ;;
esac
# A host file docker would otherwise create as an empty DIRECTORY at the mount.
OUTGOING_CA="$(cfg OUTGOING_CA_CERTFILE "")"
if [ -n "${OUTGOING_CA}" ]; then
    # compose takes a bare name for a named volume: a relative path is written as ./<path>.
    case "${OUTGOING_CA}" in /*|./*|../*) ;; *) OUTGOING_CA="./${OUTGOING_CA}" ;; esac
    # The environment beats --env-file in compose: what this run validates is the written form.
    export OUTGOING_CA_CERTFILE="${OUTGOING_CA}"
    case "${OUTGOING_CA}" in /*) ca_path="${OUTGOING_CA}" ;; *) ca_path="${SCRIPT_DIR}/${OUTGOING_CA}" ;; esac
    { [ -f "${ca_path}" ] && [ -r "${ca_path}" ] && grep -q -- '-----BEGIN CERTIFICATE-----' "${ca_path}"; } \
        || die "OUTGOING_CA_CERTFILE='${OUTGOING_CA}' is not a readable PEM file with a certificate
   (${ca_path}). Nothing was changed. Point it at the CA bundle of the inspecting proxy, or empty it."
fi
HC_DRY_RUN="${DRY_RUN}"
hc_require "${HTTPS_PORT}/tcp=OKYOUIN_HTTPS_PORT" "${HTTP_PORT}/tcp@${HTTP_BIND}=OKYOUIN_HTTP_PORT" \
           ${HTTP_REDIRECT_PORT:+"${HTTP_REDIRECT_PORT}/tcp=OKYOUIN_HTTP_REDIRECT_PORT"} \
           "${RADIUS_AUTH}/udp=RADIUS_AUTH_PORT" "${RADIUS_ACCT}/udp=RADIUS_ACCT_PORT" "${STUN}/udp=STUN_PORT" || exit 1
ok "$(hc_summary)"

# ── Validation of the result, without starting anything ──────────────
validate_compose() {  # [<env file>] (default: this run's .env)
    local env_file="${1:-${OUT_ENV}}" err
    if ! err="$(compose_env "${env_file}" config -q 2>&1)"; then
        printf '%s\n' "${err}" | sed 's/^/     /' >&2
        die "docker compose rejected the configuration (above). Nothing was started."
    fi
    ok "docker compose accepts the configuration. Images:"
    compose_env "${env_file}" config --images 2>/dev/null | sort -u | sed 's/^/     /'
}

# ── Every image the stack runs: on this host BEFORE anything starts ──
# From the archive (--images), from the host already (SKIP_PULL=1), or pulled. The stack
# is then started with `up --pull never`: nothing is ever pulled behind the operator's back.
# 0 = every image is here (a dry run: would be); 1 = refused, what/why/how printed.
prepare_images() {  # <env file>
    local env_file="$1" how=pull r
    local -a refs=() missing=() held=()
    local ver; ver="$(_env_secret_value "${env_file}" OKYOUIN_VERSION)"
    [ -z "${ver}" ] || IMG_ARCHIVE_NAME_HINT="okyouin-images-${ver}.tar.zst"
    mapfile -t refs < <(compose_env "${env_file}" config --images 2>/dev/null | sed '/^$/d' | sort -u)
    if [ ${#refs[@]} -eq 0 ]; then
        printf '%s\n' "✗ docker compose named no image for this configuration, so none can be checked. Nothing was started." \
                      "  See why:  docker compose --env-file ${env_file} -f ${COMPOSE_FILE} config --images" >&2
        return 1
    fi
    # The image source, in the documented order: --images; the images already here (an
    # appliance); the release archive beside the bundle directory; the registry.
    if [ -z "${IMAGES_ARG}" ] && [ "${SKIP_PULL:-0}" != "1" ]; then
        mapfile -t missing < <(img_missing "${refs[@]}")
        local beside; beside="$(dirname "${SCRIPT_DIR}")/okyouin-images-${ver:-<version>}.tar.zst"
        if [ ${#missing[@]} -eq 0 ]; then
            info "Images: every image of ${ver:-this release} is already on this host — nothing is pulled or loaded."
        elif [ -n "${ver}" ] && [ -f "${beside}" ]; then
            IMAGES_ARG="${beside}"
            info "Images: ${#missing[@]} not on this host — loading the release archive beside the bundle (${beside}); nothing is pulled."
        else
            info "Images: ${#missing[@]} not on this host and no ${beside##*/} beside the bundle ($(dirname "${SCRIPT_DIR}")/) — pulled from the registry."
        fi
    elif [ -n "${IMAGES_ARG}" ]; then
        info "Images: from ${IMAGES_ARG} (--images); nothing is pulled."
    fi
    if [ -n "${IMAGES_ARG}" ]; then
        how=archive
        img_check_archive "${IMAGES_ARG}" || return 1
        case "${IMG_VERIFY_NOTE}" in
            "checksum verified"*) ok "${IMAGES_ARG##*/}: ${IMG_VERIFY_NOTE}." ;;
            *)                    warn "${IMAGES_ARG##*/}: ${IMG_VERIFY_NOTE}." ;;
        esac
        if [ "${DRY_RUN}" = "1" ]; then
            mapfile -t IMG_LOADED < <(img_archive_refs "${IMAGES_ARG}")
            info "(dry run) ${IMAGES_ARG##*/} holds ${#IMG_LOADED[@]} image(s); a real run loads them."
        else
            # An archive of another release is refused from its manifest, before the load (N3).
            local lrc=0
            img_archive_lacks "${IMAGES_ARG}" "${refs[@]}" || lrc=$?
            if [ "${lrc}" = 1 ]; then
                img_refuse_missing archive "${IMAGES_ARG}" "${AGAIN}" "${IMG_LACKING[@]}"
                printf '%s\n' "  Nothing was loaded and nothing was changed." >&2
                return 1
            fi
            img_load_archive "${IMAGES_ARG}" || return 1
        fi
    elif [ "${SKIP_PULL:-0}" = "1" ]; then
        how=skip-pull
        info "Using the images already on this host (nothing is downloaded)."
    fi
    mapfile -t missing < <(img_missing "${refs[@]}")
    if [ "${DRY_RUN}" = "1" ] && [ "${how}" = archive ] && [ ${#missing[@]} -gt 0 ]; then
        held=("${missing[@]}"); missing=()
        for r in "${held[@]}"; do printf '%s\n' "${IMG_LOADED[@]}" | grep -qxF -- "${r}" || missing+=("${r}"); done
    fi
    if [ ${#missing[@]} -eq 0 ]; then
        ok "Every image the stack runs is on this host (${#refs[@]})$([ "${DRY_RUN}" = 1 ] && [ "${how}" = archive ] && echo ' once the archive is loaded')."
        return 0
    fi
    case "${how}" in
        archive|skip-pull) img_refuse_missing "${how}" "${IMAGES_ARG}" "${AGAIN}" "${missing[@]}"; return 1 ;;
    esac
    if [ "${DRY_RUN}" = "1" ]; then
        info "(dry run) a real run pulls from $(img_registries "${missing[@]}"):"
        printf '     %s\n' "${missing[@]}"
        notice_offline
        return 0
    fi
    info "Pulling the images from $(img_registries "${missing[@]}") ..."
    if ! compose_env "${env_file}" pull; then
        img_refuse_pull_failed "${AGAIN}" "${missing[@]}"; return 1
    fi
    mapfile -t missing < <(img_missing "${refs[@]}")
    if [ ${#missing[@]} -gt 0 ]; then
        img_refuse_pull_failed "${AGAIN}" "${missing[@]}"; return 1
    fi
    ok "Every image the stack runs is on this host (${#refs[@]})."
    return 0
}
notice_offline() {
    printf '%s\n' "     A host that cannot reach it installs from the release's image archive instead:" \
                  "       ${AGAIN} --images /path/to/${IMG_ARCHIVE_NAME_HINT}"
}
# In a dry run a refusal is counted and the run goes on (as the host checks do).
images_or_stop() {  # <env file>
    if prepare_images "$1"; then return 0; fi
    if [ "${DRY_RUN}" = "1" ]; then
        HC_REFUSALS=$((HC_REFUSALS + 1))
        warn "(dry run: a real install would stop at the images above)"
        return 0
    fi
    return 1
}

finish_dry_run() {
    if [ "$(ha_state "${ENV_FILE}")" != ha ]; then
        info "(dry run: a real run sets the server address system.base_url to ${OKYOUIN_BASE_URL:-$(host_public_url "${HTTPS_PORT}")} when it is empty)"
    fi
    echo
    ok "Dry run finished. .env and secrets/ here were not touched; nothing was pulled, loaded or started."
    info "What a real run would write is in ${OUT_DIR}/ (generated secrets: delete it when done):"
    ( cd "${OUT_DIR}" && stat -c '     %A %U:%G  %n' .env secrets secrets/master_key 2>/dev/null ) || true
    if [ "${HC_REFUSALS}" -gt 0 ]; then
        warn "A real install would have stopped at ${HC_REFUSALS} check(s) above."
        exit 2
    fi
    exit 0
}

# Start the stack; the images were checked, so nothing is pulled here.
start_stack() {
    info "Starting the stack..."
    if ! compose up -d --pull never; then
        printf '%s\n' "${c_red}✗ The stack did not start (Docker's error above). This install is NOT finished.${c_reset}" \
            "  The configuration stays (.env, secrets/; nothing is regenerated by a re-run)." \
            "  Fix the cause, then run  ${AGAIN}  again: it continues this install." \
            "  See also:  ./okyouin ps  and  ./okyouin logs --tail 100 <service>" \
            "  To start over instead:  ./okyouin uninstall   (asks you to confirm)" >&2
        exit 1
    fi
    rm -f "${INCOMPLETE_MARK}"
}

# ── The server's address: system.base_url, filled when it is EMPTY (owner decision 2026-11-27) ──
# Never overwrites a value (the operator's, or an earlier run's); changed in Settings > General.
# Written straight into this host's database (psql in okyouin-db: no api command, no image
# change); the api creates the setting at its first start, so a fresh install waits for it.
# Not on an HA node: there each node answers under its own address in the cluster roster.
BASE_URL_SET=""
fill_base_url() {
    [ "$(ha_state "${ENV_FILE}")" != ha ] || return 0
    local want="${OKYOUIN_BASE_URL}" have="" said="" _
    for _ in $(seq 1 "${OKYOUIN_BASE_URL_TRIES:-100}"); do
        have="$(docker exec okyouin-db psql -U okyouin -d okyouin -tAqc \
            "select 'v=' || coalesce(value, '') from system_settings where key = 'system.base_url'" </dev/null 2>/dev/null | head -1 || true)"
        case "${have}" in v=*) break ;; esac
        [ -n "${said}" ] || { info "Waiting for the api to create its settings (the first start migrates the database)..."; said=1; }
        sleep "${OKYOUIN_BASE_URL_SLEEP:-3}"
    done
    case "${have}" in
        v=) ;;
        v=*) ok "Server address (system.base_url): ${have#v=} — already set, kept."; return 0 ;;
        *) warn "Server address (system.base_url) not set: the api has not created its settings yet. Run  ${AGAIN}  again once it is up (./okyouin ps), or set it in Settings > General."
           return 0 ;;
    esac
    [ -n "${want}" ] || want="$(host_public_url "${HTTPS_PORT}")"
    if [ -z "${want}" ]; then
        warn "Server address (system.base_url) not set: this host has no IPv4 address to take it from. Set it in Settings > General."
        return 0
    fi
    if db_base_url_fill "${want}"; then
        BASE_URL_SET="${want}"
        ok "Server address (system.base_url) set to ${want} — change it in Settings > General."
    else
        warn "Server address (system.base_url) could not be set (${DB_BASE_URL_ERR}). Set it in Settings > General."
    fi
}

if [ "${DRY_RUN}" = "1" ]; then
    rm -rf "${OUT_DIR}"
    ( umask 077; mkdir -p "${OUT_DIR}" )
    info "Dry run: writing into ${OUT_DIR}/"
fi

# ── What a re-run changed (its verdict): never a value, only names, modes and containers ──
# .env as "<KEY> <hash of its line>" (the hash only tells a changed value; nothing is printed of it).
env_fingerprint() {
    local line
    grep -aE '^[[:space:]]*(export[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*=' "${ENV_FILE}" 2>/dev/null | while IFS= read -r line; do
        line="${line#export }"
        printf '%s %s\n' "${line%%=*}" "$(printf '%s' "${line}" | sha256sum | cut -c1-16)"
    done | sort || true
}
file_modes() {  # mode and group of what a re-run repairs
    local f
    for f in "${ENV_FILE}" "${SECRETS_DIR}" "${KEY_FILE}"; do stat -c '%n %a %g' "${f}" 2>/dev/null || true; done
}
# The stack's running containers (ids): the same list before and after = nothing was (re)started.
running_ids() { compose ps -q 2>/dev/null | sort || true; }
rerun_verdict() {  # <fingerprint before> <modes before> <containers before>
    local v bv added changed modes
    local -a did=()
    v="$(_env_secret_value "${ENV_FILE}" OKYOUIN_VERSION)"
    added="$(join -v2 <(printf '%s\n' "$1" | cut -d' ' -f1 | sed '/^$/d') <(env_fingerprint | cut -d' ' -f1) | paste -sd' ' - || true)"
    changed="$(join <(printf '%s\n' "$1" | sed '/^$/d') <(env_fingerprint) | awk '$2 != $3 { print $1 }' | paste -sd' ' - || true)"
    modes="$(diff <(printf '%s\n' "$2") <(file_modes) | sed -n 's/^> \([^ ]*\) .*/\1/p' | sed "s|^${SCRIPT_DIR}/||" | paste -sd' ' - || true)"
    [ -z "${added}" ]   || did+=("added to .env: ${added}")
    [ -z "${changed}" ] || did+=("changed in .env: ${changed} (values not shown)")
    [ -z "${modes}" ]   || did+=("repaired the mode or group of: ${modes}")
    [ -z "${BASE_URL_SET}" ] || did+=("set the server address (system.base_url): ${BASE_URL_SET}")
    if [ "$3" != "$(running_ids)" ]; then
        if [ -z "$3" ]; then did+=("started the stack (it was not running)")
        else did+=("started or recreated containers that were stopped or out of date (./okyouin ps)"); fi
    fi
    echo
    if [ ${#did[@]} -eq 0 ]; then
        ok "OkYouIn ${v} is already installed here and running — nothing changed."
    else
        ok "OkYouIn ${v} is installed here and running. This run:"
        printf '     · %s\n' "${did[@]}"
    fi
    bv="$(head -1 "${SCRIPT_DIR}/VERSION" 2>/dev/null | tr -d '[:space:]')"
    [ -z "${bv}" ] || [ "${bv}" = "${v}" ] \
        || warn "This bundle is ${bv}; the installation stays on ${v} (.env decides). Moving to a release is  ./okyouin update."
    info "Next:  ./okyouin status  (health of every service)  ·  ./okyouin update  (a newer release)"
}

# ── Re-run: .env already present ─────────────────────────────────────
if [ -f "${ENV_FILE}" ]; then
    # Settings a first install takes from the environment: on a re-run .env decides. Said
    # when they differ, so nobody believes a value took effect that did not.
    pin_diff=""
    for k in OKYOUIN_VERSION OKYOUIN_IMAGE_PREFIX; do
        have="$(_env_secret_value "${ENV_FILE}" "${k}")"; want="${!k:-}"
        [ -n "${want}" ] && [ "${want}" != "${have}" ] && pin_diff="${pin_diff}   ${k}=${want} in your environment; .env says ${k}=${have:-<not set>}"$'\n'
    done
    if [ -f "${INCOMPLETE_MARK}" ]; then
        warn "The first install in this directory did not finish: $(head -1 "${INCOMPLETE_MARK}" 2>/dev/null)"
        warn "This run continues it with the configuration that install wrote (.env, secrets/); nothing is regenerated."
        if [ -n "${pin_diff}" ]; then
            printf '%s' "${pin_diff}" >&2
            die "These settings differ from the unfinished install's .env (above). Nothing was changed.
   A first install reads them from the environment once; this directory already has its .env.
   · To continue that install as it is configured: run  ${AGAIN}  without them.
   · To install with the new values instead, start over (nothing worth keeping exists yet):
       ./okyouin uninstall      then the same  ${AGAIN}  with your settings"
        fi
    else
        warn ".env already exists — treating this as a re-run of an existing installation."
        warn "Secrets (including the master key) are left untouched."
        if [ -n "${pin_diff}" ]; then
            printf '%s' "${pin_diff}" >&2
            warn "Ignored (above): an installation's image settings live in .env. A new release: ./okyouin update --from <bundle>."
        fi
    fi
    # …and really ignored: docker compose prefers the environment to --env-file, so a value
    # left exported here would otherwise reach the containers behind .env's back.
    unset OKYOUIN_VERSION OKYOUIN_IMAGE_PREFIX OKYOUIN_HTTPS_PORT OKYOUIN_HTTP_PORT OKYOUIN_HTTP_BIND OKYOUIN_HTTP_REDIRECT_PORT \
          RADIUS_AUTH_PORT RADIUS_ACCT_PORT STUN_PORT EDGE_NET_PREFIX HTTPS_PROXY HTTP_PROXY NO_PROXY DOCS_ENABLED
    if [ "${DRY_RUN}" = "1" ]; then
        ( umask 077; mkdir -p "${OUT_SECRETS}"; cp "${ENV_FILE}" "${OUT_ENV}"; cp "${KEY_FILE}" "${OUT_KEY}" )
    else
        # What is here before this run touches anything: the verdict compares against it.
        before_env="$(env_fingerprint)"; before_modes="$(file_modes)"; before_running="$(running_ids)"
        was_incomplete=0; [ -f "${INCOMPLETE_MARK}" ] && was_incomplete=1
    fi
    is_fernet_key "$(tr -d '\r\n' < "${OUT_KEY}")" \
        || die "secrets/master_key does not hold a valid Fernet key (44 characters of urlsafe base64).
   The api will not start with it. Nothing was changed. Put the right key back and run ./install.sh again."
    # Backfill a missing backfillable secret (never touches an existing key).
    reconcile_env_secrets "${OUT_ENV}"
    # The dedicated host group of .env and the key (created when missing; its gid -> .env
    # OKYOUIN_FILES_GID, the api's group_add). Moves an older install's gid-999 files to it.
    files_group_setup "${OUT_ENV}"
    # .env: the files group, mode 640 — the api carries it in every backup. A dry run judges the real file.
    if [ "${DRY_RUN}" = "1" ]; then secure_env_file "${ENV_FILE}"; else secure_env_file "${OUT_ENV}"; fi
    secure_secret_dir "${OUT_SECRETS}"
    # A dry run judges the REAL key file (it changes nothing), so it says what a real run does.
    if [ "${DRY_RUN}" = "1" ]; then secure_master_key_file "${KEY_FILE}"; else secure_master_key_file "${OUT_KEY}"; fi
    validate_compose
    if [ "${DRY_RUN}" = "1" ]; then images_or_stop "${OUT_ENV}"; finish_dry_run; fi
    if [ "${NO_START}" = "1" ]; then
        ok "--no-start: configuration checked and left in place; the stack was NOT started."
        exit 0
    fi
    images_or_stop "${OUT_ENV}" || exit 1
    start_stack
    fill_base_url
    if [ "${was_incomplete}" = 1 ]; then
        ok "Done. The install that did not finish is finished: the stack is up (./okyouin ps shows its health)."
        exit 0
    fi
    rerun_verdict "${before_env}" "${before_modes}" "${before_running}"
    exit 0
fi

# ── First run: gather input ──────────────────────────────────────────
info "First-time install."

if [ -z "${INITIAL_ADMIN_USERNAME:-}" ] && [ -t 0 ] && [ "${DRY_RUN}" != "1" ]; then
    read -rp "Initial admin username [admin]: " INITIAL_ADMIN_USERNAME
fi
INITIAL_ADMIN_USERNAME="$(printf '%s' "${INITIAL_ADMIN_USERNAME:-admin}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
# The rule the api applies (users.service._USERNAME_RE): refused here, not at the first start.
printf '%s' "${INITIAL_ADMIN_USERNAME}" | grep -Eq '^[a-z0-9][a-z0-9._@-]{0,149}$' \
    || die "'${INITIAL_ADMIN_USERNAME}' is not a valid username: lowercase letters, digits and . _ @ -, starting with a letter or digit."

# Registry and tag are bundle properties, not questions (taranac): the tag comes from the
# bundle's VERSION file; both stay overridable from the environment (mirrors, air gap).
OKYOUIN_IMAGE_PREFIX="${OKYOUIN_IMAGE_PREFIX:-ghcr.io/taranaclabs/okyouin}"
if [ -z "${OKYOUIN_VERSION:-}" ]; then
    [ -f "${SCRIPT_DIR}/VERSION" ] || die "VERSION file is missing from the bundle — cannot tell which image tag to install. Re-extract a complete bundle."
    OKYOUIN_VERSION="$(head -1 "${SCRIPT_DIR}/VERSION" | tr -d '[:space:]')"
    [ -n "${OKYOUIN_VERSION}" ] || die "VERSION file is empty — cannot tell which image tag to install."
fi
EDGE_NET_PREFIX="$(cfg EDGE_NET_PREFIX 10.254.90)"
printf '%s' "${EDGE_NET_PREFIX}" | grep -Eq '^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$' \
    || die "EDGE_NET_PREFIX '${EDGE_NET_PREFIX}' must be the first three octets of a free /28 (e.g. 10.254.90)."
if [ -n "${IMAGES_ARG:-}" ]; then
    info "Installing OkYouIn ${c_bold}${OKYOUIN_VERSION}${c_reset} from ${IMAGES_ARG}"
elif [ "${SKIP_PULL:-0}" = "1" ]; then
    info "Installing OkYouIn ${c_bold}${OKYOUIN_VERSION}${c_reset} from the images already on this host"
else
    info "Installing OkYouIn ${c_bold}${OKYOUIN_VERSION}${c_reset} from ${OKYOUIN_IMAGE_PREFIX}-<service>"
fi

# ── Master key: an existing one (new host for a restore), or a new one ──
if [ -n "${OKYOUIN_MASTER_KEY_FILE:-}" ]; then
    [ -r "${OKYOUIN_MASTER_KEY_FILE}" ] || die "OKYOUIN_MASTER_KEY_FILE: cannot read ${OKYOUIN_MASTER_KEY_FILE}"
    MASTER_KEY="$(tr -d '\r\n' < "${OKYOUIN_MASTER_KEY_FILE}")"
    is_fernet_key "${MASTER_KEY}" || die "OKYOUIN_MASTER_KEY_FILE does not hold a valid Fernet key (44 characters of urlsafe base64). Nothing was written."
    ok "Using the master key from ${OKYOUIN_MASTER_KEY_FILE}."
else
    MASTER_KEY="$(gen_fernet)"
    is_fernet_key "${MASTER_KEY}" || die "openssl did not produce a valid key. Nothing was written."
fi

# ── Generate secrets ─────────────────────────────────────────────────
info "Generating secrets..."
POSTGRES_PASSWORD="$(gen_hex 24)"
SECRET_KEY="$(gen_hex 48)"
INITIAL_ADMIN_PASSWORD="$(gen_password)"
ok "Secrets generated."

# ── Deployment environment: production, or demo (a public demo stand) ──
# APP_ENV=demo ./install.sh  writes it into .env; anything else than production|demo is refused
# (development hands the admin password to the login page — never on an installed host).
APP_ENV_VALUE="$(cfg APP_ENV production)"
case "${APP_ENV_VALUE}" in
    production) APP_ENV_LINE="# Public demo stand (read-only demo/demo account, see .env.example): APP_ENV=demo
#APP_ENV=demo" ;;
    demo) APP_ENV_LINE="# Public demo stand: read-only demo account reset every start (see .env.example).
APP_ENV=demo" ;;
    *) die "APP_ENV '${APP_ENV_VALUE}' (from your environment) is not supported by an install: production (the default) or demo. Nothing was written.
   unset APP_ENV, or run  APP_ENV=demo ./install.sh  for a public demo stand." ;;
esac

# ── API documentation (Swagger /docs, Redoc /redoc, /openapi.json): off unless asked for ──
# DOCS_ENABLED=true ./install.sh  writes it on; anything but true|false is refused.
DOCS_ENABLED_VALUE="$(cfg DOCS_ENABLED false)"
case "${DOCS_ENABLED_VALUE}" in
    true|false) ;;
    *) die "DOCS_ENABLED '${DOCS_ENABLED_VALUE}' (from your environment) is not true or false. Nothing was written.
   unset DOCS_ENABLED (the API documentation stays off), or run  DOCS_ENABLED=true ./install.sh" ;;
esac

# ── Write .env and the master key ────────────────────────────────────
# Written to a temporary file in the same directory, then renamed: an interrupted run
# leaves no half-written .env (which the next run would take for an installation).
info "Preparing ${OUT_ENV} (it is written once the images are here)..."
tmp_env="$(umask 077; mktemp "${OUT_DIR}/.env.XXXXXX")"
trap 'rm -f "${tmp_env}"' EXIT
cat > "${tmp_env}" <<EOF
# Generated by install.sh — do not commit, do not share. Mode 600 (docker compose reads it).
# The master key is NOT here: it is secrets/master_key. Keep a copy of that file off this host.
# Every variable: .env.example next to this file.

# ─── Images ───
OKYOUIN_IMAGE_PREFIX=${OKYOUIN_IMAGE_PREFIX}
OKYOUIN_VERSION=${OKYOUIN_VERSION}
# Digest pins (optional; a full reference overrides prefix + version for that service):
#OKYOUIN_API_IMAGE=${OKYOUIN_IMAGE_PREFIX}-api:${OKYOUIN_VERSION}@sha256:<digest>
#OKYOUIN_WEB_IMAGE=${OKYOUIN_IMAGE_PREFIX}-web:${OKYOUIN_VERSION}@sha256:<digest>
#OKYOUIN_RADIUS_IMAGE=${OKYOUIN_IMAGE_PREFIX}-radius:${OKYOUIN_VERSION}@sha256:<digest>
#OKYOUIN_WINBIND_IMAGE=${OKYOUIN_IMAGE_PREFIX}-winbind:${OKYOUIN_VERSION}@sha256:<digest>
# (the database runs ${OKYOUIN_IMAGE_PREFIX}-postgres:16-alpine, the stock image under OkYouIn's name)
#POSTGRES_IMAGE=postgres:16-alpine@sha256:<digest>

# ─── Ports published on this host ───
OKYOUIN_HTTPS_PORT=${HTTPS_PORT}
# Plain HTTP (no redirect to HTTPS): loopback only unless a TLS-terminating proxy is in front.
OKYOUIN_HTTP_BIND=${HTTP_BIND}
OKYOUIN_HTTP_PORT=${HTTP_PORT}
# HTTP -> HTTPS redirect only (a 301, nothing served); empty = off.
OKYOUIN_HTTP_REDIRECT_PORT=${HTTP_REDIRECT_PORT}
RADIUS_AUTH_PORT=${RADIUS_AUTH}
RADIUS_ACCT_PORT=${RADIUS_ACCT}
STUN_PORT=${STUN}

# ─── Network ───
# nginx <-> api /28 (first three octets); change only when it clashes with a network here.
EDGE_NET_PREFIX=${EDGE_NET_PREFIX}
# Load balancers / TLS terminators in front of nginx (IPs / CIDRs, comma-separated).
WEB_TRUSTED_PROXIES=$(cfg WEB_TRUSTED_PROXIES "")
# DNS for the winbind sidecar, only when this host cannot resolve the AD domain.
WINBIND_DNS=$(cfg WINBIND_DNS "")
# Outbound proxy of the api (downloads, Web Push, Telegram, Microsoft Entra); empty = direct.
# NO_PROXY adds to the stack's own names, which are always excluded.
HTTPS_PROXY=$(cfg HTTPS_PROXY "")
HTTP_PROXY=$(cfg HTTP_PROXY "")
NO_PROXY=$(cfg NO_PROXY "")
# PEM file on this host with the CA of a TLS-inspecting proxy; empty = the system store.
OUTGOING_CA_CERTFILE=${OUTGOING_CA}

# ─── Application ───
# Stable name of this node (the default AD machine account name derives from it).
OKYOUIN_NODE_NAME=$(cfg OKYOUIN_NODE_NAME okyouin-node-1)
${APP_ENV_LINE}
# API documentation (Swagger /docs, Redoc /redoc, /openapi.json): keep off in production. It shows the
# schema of every endpoint (each still needs its own sign-in). Apply a change: ./okyouin up -d api
DOCS_ENABLED=${DOCS_ENABLED_VALUE}
DOMAIN_AUTO_JOIN=$(cfg DOMAIN_AUTO_JOIN false)
SUPPORTED_LOCALES=$(cfg SUPPORTED_LOCALES en,de,fr,es,pt)
LOG_LEVEL=$(cfg LOG_LEVEL INFO)
# Container log caps, per service (json-file): at most MAX_FILE files of MAX_SIZE.
OKYOUIN_LOG_MAX_SIZE=$(cfg OKYOUIN_LOG_MAX_SIZE 100m)
OKYOUIN_LOG_MAX_FILE=$(cfg OKYOUIN_LOG_MAX_FILE 10)

# ─── Secrets (generated; never change them on a running installation) ───
# Read by PostgreSQL on the first start only.
POSTGRES_PASSWORD=${POSTGRES_PASSWORD}
SECRET_KEY=${SECRET_KEY}

# The first administrator: created on the first start, must change the password at the
# first login; ignored once an administrators group exists. Delete the password line after.
INITIAL_ADMIN_USERNAME=${INITIAL_ADMIN_USERNAME}
INITIAL_ADMIN_PASSWORD=${INITIAL_ADMIN_PASSWORD}
EOF
# The backfillable ones (RADIUS_INTERNAL_TOKEN, …) from the shared registry — the same
# pass a re-run makes, so fresh and repaired installs converge on one key set.
reconcile_env_secrets "${tmp_env}" >/dev/null
chmod 600 "${tmp_env}"
validate_compose "${tmp_env}"

# ── Images, BEFORE anything is written: a host that cannot get them keeps no half install ──
if [ "${DRY_RUN}" = "1" ] || [ "${NO_START}" != "1" ]; then
    images_or_stop "${tmp_env}" || exit 1   # the EXIT trap removes the unwritten .env
fi

# From here the configuration exists; until the stack has started, the mark says so (D2).
if [ "${DRY_RUN}" != "1" ]; then
    printf 'begun %s%s; its stack has not started yet.\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        "$([ "${NO_START}" = 1 ] && echo ', configuration written with --no-start')" > "${INCOMPLETE_MARK}"
fi
mv "${tmp_env}" "${OUT_ENV}"
trap - EXIT
ok ".env written (mode 600)."
# The dedicated host group (created when missing; its gid -> .env OKYOUIN_FILES_GID, the api's
# group_add), then mode 640: the api carries .env in every backup (stays 600 with a warning when it cannot).
files_group_setup "${OUT_ENV}"
secure_env_file "${OUT_ENV}"

( umask 077; mkdir -p "${OUT_SECRETS}" )
secure_secret_dir "${OUT_SECRETS}"
( umask 077; printf '%s\n' "${MASTER_KEY}" > "${OUT_KEY}" )
unset MASTER_KEY
ok "secrets/master_key written."
secure_master_key_file "${OUT_KEY}"

[ "${DRY_RUN}" = "1" ] && finish_dry_run

if [ "${NO_START}" = "1" ]; then
    echo
    ok "Configuration written; the stack was NOT started (--no-start)."
    info "Start it with:  ./install.sh   (with --images <archive> on a host without registry access)"
    exit 0
fi

# ── Start ────────────────────────────────────────────────────────────
start_stack
fill_base_url

# ── Summary ──────────────────────────────────────────────────────────
# A host without a default route (an offline appliance) has no route to 1.1.1.1: `ip route get`
# fails, and under set -e that ended a finished install with exit 2 (seen on an ESXi appliance). The helper
# (ha-compose.sh host_public_ipv4) falls back to the first global address of this host.
ADDR="$(host_public_ipv4)" || ADDR=""
ADDR="${ADDR:-<this host>}"
PORT_SUFFIX=""; [ "${HTTPS_PORT}" = "443" ] || PORT_SUFFIX=":${HTTPS_PORT}"
echo
ok "OkYouIn is starting (the first start migrates the database: give it a minute)."
cat <<EOF

${c_yellow}${c_bold}SAVE YOUR ADMIN CREDENTIALS NOW${c_reset}
  Console:  https://${ADDR}${PORT_SUFFIX}
  Username: ${INITIAL_ADMIN_USERNAME}
  Password: ${c_yellow}${c_bold}${INITIAL_ADMIN_PASSWORD}${c_reset}

  You must change the password at the first login.
  (Also stored in ${ENV_FILE} as INITIAL_ADMIN_PASSWORD; delete that line afterwards.)

${c_bold}HTTPS certificate${c_reset}
  The console serves a temporary self-signed certificate until you install one:
  Settings > General > HTTPS certificate (upload, or create a CSR there).

${c_bold}RADIUS${c_reset}
  NAS devices send to UDP ${RADIUS_AUTH} (authentication) and ${RADIUS_ACCT} (accounting) on this host.

${c_bold}Back up the master key now${c_reset}
  ${c_bold}Copy ${KEY_FILE} somewhere other than this host.${c_reset}
  Every secret in the database and every backup archive is encrypted with it: losing the
  host AND the key leaves nothing that can open them. Never edit it after the first start.

${c_bold}Day to day${c_reset}
  ./okyouin ps · ./okyouin logs -f api · ./okyouin backup · ./okyouin help
EOF
