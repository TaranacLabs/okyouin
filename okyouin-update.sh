#!/usr/bin/env bash
# =============================================================================
# okyouin-update.sh — version report and update of a single-node OkYouIn.
# Normally run through the wrapper:
#
#   ./okyouin version                  the bundle's version, the image tag .env pins, whether
#                                      every container runs that tag, and the latest release
#                                      on GitHub (a failed check is a notice, never an error)
#   ./okyouin update --check           the same report; changes nothing
#   ./okyouin update [--yes] [--no-backup] [--images <okyouin-images-X.tar.zst>]
#                                      ONLINE: update to the latest stable release on GitHub
#                                      (OKYOUIN_RELEASE_REPO below): its bundle and SHA256SUMS
#                                      are downloaded and verified, then it runs as --from
#   ./okyouin update --version X [--yes] [--no-backup]
#                                      release X (a pre-release too): from GitHub, or — when the
#                                      bundle files here are X already — no download (finishing
#                                      an interrupted update works offline)
#   ./okyouin update --from <okyouin-bundle-X.tar.gz | unpacked bundle dir> [--yes] [--no-backup]
#                                      OFFLINE: update to release X: the images AND the bundle files
#   ./okyouin update --from <bundle> --images <okyouin-images-X.tar.zst> [--yes]
#                                      offline: load the release's image archive (checked
#                                      against the SHA256SUMS beside it), pull nothing
#   SKIP_PULL=1 ./okyouin update ...   use images already on this host (every one must be here)
#   ./okyouin update --from <bundle> [--images <archive>] --reinstall-same
#                                      the SAME version again (a rebuilt release, a damaged
#                                      install): the full update — backup and dump while the
#                                      stack runs, the files, the images — where a run on the
#                                      version it runs would otherwise do nothing
#
# Without --images the images are pulled from OKYOUIN_IMAGE_PREFIX in .env (the public
# registry by default). Only `version` and `update` ever reach the network.
#
# The order of an update, and why (taranac taranac-update.sh):
#   1. refuse what cannot work, with nothing changed: no .env, a downgrade (migrations only
#      go forward), an image reference in .env that would not follow the new tag
#   2. pull the new images with OKYOUIN_VERSION=<target> in the ENVIRONMENT (compose prefers
#      it to .env), so .env still pins the running version — a failed pull changes nothing;
#      or load them from --images; then every one must be present (images.sh)
#   3. safety backup: a configuration archive (the console's Backups list) and a full dump of
#      the database, the rollback point, into .okyouin-update-<time>/ with ROLLBACK.txt
#   4. only then replace the bundle files (never .env, secrets/, earlier update dirs) and pin
#      OKYOUIN_VERSION=<target> in .env, through the file's own inode (owner and mode stay)
#   5. `up -d --wait --pull never`: the api's entrypoint runs `alembic upgrade head` before the app
#      starts (backend/docker-entrypoint.sh) — that is the database migration
#   6. done only when every container runs the target images; a re-run finishes an update
#      that stopped half way, because "already on X" is decided by what the containers RUN
# Volumes (database, backups, TLS certificate, RADIUS and winbind state) are never touched.
#
# On a member of an HA cluster (B-092 HA-17, taranac's rolling update; cluster-versions.sh):
#   the same command, one machine at a time — every replica, then the leader, then the
#   witness. A run on the wrong member is refused before anything is written and names where
#   to start; one run at a time cluster-wide (an etcd lock); each member records its version
#   in etcd. The dump and ROLLBACK.txt's database step are the LEADER's only. A replica whose
#   api waits for the leader's schema hands its last `up -d` to the update finisher
#   (docker-compose.update-finisher.yml). --allow-out-of-order --confirm OUT-OF-ORDER skips
#   the order (repairs only), never the lock.
# =============================================================================
set -euo pipefail

SELF="$(readlink -f "${BASH_SOURCE[0]}")"
SELF_DIR="$(dirname "${SELF}")"
BUNDLE_DIR="${OKYOUIN_BUNDLE_DIR:-${SELF_DIR}}"
# The services that run OkYouIn's own images (postgres is the upstream image).
is_okyouin_service() { case "$1" in api|web|radius|winbind|stun) return 0 ;; esac; return 1; }
DB_NAME=okyouin
DB_USER=okyouin
# The update directory (dump, .env copy, image list) is the operator's alone (D9).
UPDATE_UMASK=077

c_bold=$'\033[1m'; c_green=$'\033[32m'; c_yellow=$'\033[33m'; c_red=$'\033[31m'; c_dim=$'\033[2m'; c_reset=$'\033[0m'
if [ ! -t 1 ]; then c_bold=""; c_green=""; c_yellow=""; c_red=""; c_dim=""; c_reset=""; fi
info()   { printf '%s\n' "${c_bold}==>${c_reset} $*"; }
ok()     { printf '%s\n' "${c_green}✓${c_reset} $*"; }
warn()   { printf '%s\n' "${c_yellow}!${c_reset} $*"; }
notice() { printf '%s\n' "${c_dim}· $*${c_reset}"; }
die()    { printf '%s\n' "${c_red}✗ $*${c_reset}" >&2; exit 1; }

# Where the releases are published (taranac GITHUB_REPO / RELEASE_LATEST_API / RELEASE_DL_BASE):
# the one place the repository is named; the URLs below derive from it. Override points for
# tests and for a mirror of the GitHub releases (same paths: /releases/download/v<ver>/<file>).
OKYOUIN_RELEASE_REPO="${OKYOUIN_GITHUB_REPO:-TaranacLabs/okyouin}"
RELEASE_PAGE="https://github.com/${OKYOUIN_RELEASE_REPO}/releases"
RELEASE_LATEST_API="${OKYOUIN_RELEASE_API:-https://api.github.com/repos/${OKYOUIN_RELEASE_REPO}/releases/latest}"
RELEASE_DL_BASE="${OKYOUIN_RELEASE_DL_BASE:-${RELEASE_PAGE}/download}"
CURL_TIMEOUT="${OKYOUIN_CURL_TIMEOUT:-6}"

[ -f "${SELF_DIR}/lib/images.sh" ] || die "lib/images.sh is missing beside ${SELF} — re-extract the complete bundle."
# shellcheck source=lib/images.sh
. "${SELF_DIR}/lib/images.sh"
[ -f "${SELF_DIR}/lib/ha-compose.sh" ] || die "lib/ha-compose.sh is missing beside ${SELF} — re-extract the complete bundle."
# shellcheck source=lib/ha-compose.sh
. "${SELF_DIR}/lib/ha-compose.sh"
# The rolling update of a cluster (B-092 HA-17): the navigator, the update lock, the records.
# Sourced from the updater that runs — under `apply` that is the TARGET release's.
if [ -f "${SELF_DIR}/lib/cluster-versions.sh" ]; then
    # shellcheck source=lib/cluster-versions.sh
    . "${SELF_DIR}/lib/cluster-versions.sh"
fi

env_value() {  # <env file> <key> → the last assignment's value, unquoted
    [ -f "$1" ] || return 0
    grep -aE "^[[:space:]]*(export[[:space:]]+)?$2=" "$1" 2>/dev/null \
        | tail -1 | sed -E 's/^[^=]*=//' | sed -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/" | tr -d '\r'
}
bundle_version() { [ -f "$1/VERSION" ] && head -1 "$1/VERSION" | tr -d '[:space:]'; return 0; }

# The compose files of <dir> for THIS host's state (ha-compose.sh): docker-compose.yml on a
# single node, + the HA overlay on a converted one (taranac ha_compose_files: the files come
# from the bundle being rendered, the state from the installed .env). Exits on an HA node
# whose overlay is missing there: a pull or an up on the base file alone would start a plain
# Postgres on Patroni's data.
files_in() {  # <dir> → HA_COMPOSE_FILES
    ha_compose_files "$1" "${BUNDLE_DIR}/.env" up || exit 1
}
compose_in() {  # <bundle dir whose compose files to use> <args…> — always this install's .env and project
    local dir="$1"; shift
    files_in "${dir}"
    docker compose --project-directory "${BUNDLE_DIR}" --env-file "${BUNDLE_DIR}/.env" "${HA_COMPOSE_FILES[@]}" "$@"
}

# ── Which of two versions is newer (taranac version_cmp, verbatim semantics) ─────
# Semantic-version order, pre-releases included: 1.3.1 < 1.3.2-rc1 < 1.3.2-rc2 < 1.3.2.
# Prints -1, 0 or 1 (a < b, a = b, a > b); rc 2 when either is not a version.
version_cmp() {  # <a> <b>
    local a="${1#v}" b="${2#v}" re='^[0-9]+(\.[0-9]+)*(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$'
    [[ "${a}" =~ ${re} ]] && [[ "${b}" =~ ${re} ]] || return 2
    a="${a%%+*}"; b="${b%%+*}"
    local am="${a%%-*}" bm="${b%%-*}" ap="" bp=""
    [ "${a}" = "${am}" ] || ap="${a#*-}"
    [ "${b}" = "${bm}" ] || bp="${b#*-}"
    local -a x y; local i n xa ya xp xn
    IFS=. read -r -a x <<<"${am}"; IFS=. read -r -a y <<<"${bm}"
    n=${#x[@]}; [ ${#y[@]} -gt "${n}" ] && n=${#y[@]}
    for ((i = 0; i < n; i++)); do
        xa=$((10#${x[i]:-0})); ya=$((10#${y[i]:-0}))
        [ "${xa}" -lt "${ya}" ] && { echo -1; return 0; }
        [ "${xa}" -gt "${ya}" ] && { echo 1; return 0; }
    done
    if [ -z "${ap}" ] && [ -z "${bp}" ]; then echo 0; return 0; fi
    [ -z "${ap}" ] && { echo 1; return 0; }
    [ -z "${bp}" ] && { echo -1; return 0; }
    IFS=. read -r -a x <<<"${ap}"; IFS=. read -r -a y <<<"${bp}"
    n=${#x[@]}; [ ${#y[@]} -gt "${n}" ] && n=${#y[@]}
    for ((i = 0; i < n; i++)); do
        xa="${x[i]:-}"; ya="${y[i]:-}"
        [ -z "${xa}" ] && { echo -1; return 0; }
        [ -z "${ya}" ] && { echo 1; return 0; }
        [ "${xa}" = "${ya}" ] && continue
        if [[ "${xa}" =~ ^[0-9]+$ ]] && [[ "${ya}" =~ ^[0-9]+$ ]]; then
            [ $((10#${xa})) -lt $((10#${ya})) ] && echo -1 || echo 1
        elif [[ "${xa}" =~ ^[0-9]+$ ]]; then echo -1
        elif [[ "${ya}" =~ ^[0-9]+$ ]]; then echo 1
        elif [[ "${xa}" =~ ^([A-Za-z-]*)([0-9]+)$ ]] && xp="${BASH_REMATCH[1]}" && xn="${BASH_REMATCH[2]}" \
             && [[ "${ya}" =~ ^([A-Za-z-]*)([0-9]+)$ ]] && [ "${BASH_REMATCH[1]}" = "${xp}" ]; then
            [ $((10#${xn})) -lt $((10#${BASH_REMATCH[2]})) ] && echo -1 || echo 1
        else local LC_ALL=C; [[ "${xa}" < "${ya}" ]] && echo -1 || echo 1
        fi
        return 0
    done
    echo 0
}

# ── What the stack runs, and what it is supposed to run ─────────────────────────
# `service<TAB>image` of every service of a compose file for <version> (empty = .env's pin),
# parsed from `config`'s canonical output (two-space service keys, `image:` four spaces in) —
# taranac compose_service_images; no jq or python needed on the host.
service_images() {  # <bundle dir> <version or "">
    local dir="$1" ver="$2"
    local -a pre=(); [ -n "${ver}" ] && pre=("OKYOUIN_VERSION=${ver}")
    files_in "${dir}"
    env ${pre[@]+"${pre[@]}"} docker compose --project-directory "${BUNDLE_DIR}" --env-file "${BUNDLE_DIR}/.env" \
        "${HA_COMPOSE_FILES[@]}" config 2>/dev/null \
        | awk '
            /^services:[[:space:]]*$/  { ins = 1; next }
            /^[^[:space:]#]/           { ins = 0 }
            ins && /^  [^[:space:]#][^:]*:[[:space:]]*$/ { svc = $1; sub(/:$/, "", svc); next }
            ins && /^    image:[[:space:]]/ {
                img = $0; sub(/^    image:[[:space:]]*/, "", img); gsub(/["'\'']/, "", img)
                if (svc != "" && img != "") print svc "\t" img
            }' || true
}

# Does every service's container run the image the compose file names for <version>?
# 0 = yes; 1 = no (STACK_DRIFT says which); 2 = cannot tell (STACK_DRIFT[0] says why).
# A stopped container on the old image is still the old version; a missing one is not on it.
STACK_DRIFT=()
stack_drift() {  # <bundle dir> <version>
    local dir="$1" ver="$2" wanted running svc img found c_svc c_img
    STACK_DRIFT=()
    wanted="$(service_images "${dir}" "${ver}")"
    [ -n "${wanted}" ] || { STACK_DRIFT=("docker compose could not render ${dir}/docker-compose.yml"); return 2; }
    running="$(compose_in "${dir}" ps -a --format '{{.Service}} {{.Image}}' 2>/dev/null)" \
        || { STACK_DRIFT=("the Docker daemon did not answer"); return 2; }
    while IFS=$'\t' read -r svc img; do
        [ -n "${svc}" ] || continue
        found=0
        while read -r c_svc c_img; do
            [ "${c_svc}" = "${svc}" ] || continue
            found=1
            [ "${c_img}" = "${img}" ] || STACK_DRIFT+=("${svc}: runs ${c_img}, not ${img}")
        done <<<"${running}"
        [ "${found}" = 1 ] || STACK_DRIFT+=("${svc}: no container")
    done <<<"${wanted}"
    [ ${#STACK_DRIFT[@]} -eq 0 ]
}

# ── `version` ───────────────────────────────────────────────────────────────────
cmd_version() {
    local cur pin drc=0
    cur="$(bundle_version "${BUNDLE_DIR}")"; pin="$(env_value "${BUNDLE_DIR}/.env" OKYOUIN_VERSION)"
    info "Bundle (the files here): ${c_bold}${cur:-unknown}${c_reset}   image tag in .env: ${c_bold}${pin:-not set}${c_reset}"
    [ -f "${BUNDLE_DIR}/.env" ] || { notice "No .env here — not installed yet (./okyouin install)."; return 0; }
    if [ -n "${pin}" ] && [ -n "${cur}" ] && [ "${pin}" != "${cur}" ]; then
        warn "The bundle files are ${cur}, but .env pins ${pin}: an update did not run to the end."
        warn "Finish it with:  ./okyouin update --version ${cur}"
    fi
    stack_drift "${BUNDLE_DIR}" "" || drc=$?
    case "${drc}" in
        0) ok "Every container runs the ${pin} images." ;;
        1) warn "Not every container runs the ${pin} images:"; printf '      %s\n' "${STACK_DRIFT[@]}"
           notice "Start what is missing with  ./okyouin up -d  (or finish an update with  ./okyouin update --version ${cur})." ;;
        *) notice "Could not check what the containers run (${STACK_DRIFT[0]:-unknown})." ;;
    esac
    release_check "${cur}"
}

# ── The newest published release (taranac fetch_latest_version / cmd_check) ────────────
# GitHub's releases/latest names the newest STABLE release — never a pre-release (…-rcN), and
# 404 while there is none (or the repository is not public). Sets FETCH_TAG (the version, no
# "v"); rc 2 = not reachable (FETCH_WHY says why), rc 3 = no stable release published. Globals,
# not stdout: a $(…) would lose FETCH_WHY.
FETCH_WHY=""; FETCH_TAG=""
fetch_latest_version() {
    local out code rc=0 tag
    FETCH_TAG=""
    command -v curl >/dev/null 2>&1 || { FETCH_WHY="curl is not installed"; return 2; }
    out="$(mktemp)" || { FETCH_WHY="no temporary file"; return 2; }
    code="$(curl -sS --max-time "${CURL_TIMEOUT}" -H 'Accept: application/vnd.github+json' \
        -o "${out}" -w '%{http_code}' "${RELEASE_LATEST_API}" 2>/dev/null)" || rc=$?
    tag="$(grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"[^"]+"' "${out}" 2>/dev/null | head -1 \
        | sed -E 's/.*"tag_name"[[:space:]]*:[[:space:]]*"v?([^"]+)".*/\1/')"
    rm -f "${out}"
    if [ "${rc}" != 0 ]; then FETCH_WHY="curl exit ${rc} for ${RELEASE_LATEST_API}"; return 2; fi
    case "${code}" in
        404) return 3 ;;
        200) [ -n "${tag}" ] && { FETCH_TAG="${tag}"; return 0; }
             FETCH_WHY="the answer of ${RELEASE_LATEST_API} names no tag_name"; return 2 ;;
        *)   FETCH_WHY="HTTP ${code:-none} from ${RELEASE_LATEST_API}"; return 2 ;;
    esac
}

# `version` / `update --check`: a failed check is a NOTICE, never an error — appliances often
# have no internet, and nothing but `version`/`update` ever reaches the network.
release_check() {  # <installed bundle version>
    local cur="$1" latest rc=0
    fetch_latest_version || rc=$?; latest="${FETCH_TAG}"
    case "${rc}" in
        0) ;;
        3) notice "No stable release is published at ${RELEASE_PAGE} (pre-releases are installed by name:  ./okyouin update --version <version>)."
           return 0 ;;
        *) notice "Could not check for updates (${FETCH_WHY}; offline or restricted network) — this is not an error."
           notice "To update without internet:  ./okyouin update --from okyouin-bundle-<version>.tar.gz --images okyouin-images-<version>.tar.zst"
           return 0 ;;
    esac
    if [ "${latest}" = "${cur}" ]; then
        ok "Up to date: ${cur} is the latest release."
    elif [ "$(version_cmp "${cur}" "${latest}" 2>/dev/null)" = 1 ]; then
        ok "${cur} is newer than the latest stable release (${latest})."
    else
        warn "A newer release is available: ${c_bold}${latest}${c_reset} (installed: ${cur})."
        printf '%s\n' "    Update with:  ${c_bold}./okyouin update${c_reset}"
    fi
}

# ── Download + verify a release's bundle (taranac download_bundle) ─────────────────────
# rc 0 = <dir>/okyouin-bundle-<ver>.tar.gz is there and matches the release's SHA256SUMS;
# 2 = not downloadable (offline, no such release); 1 = no SHA256SUMS, or it does not match.
# DEVIATION from taranac: a release without SHA256SUMS is refused, not applied unverified —
# every OkYouIn release ships one (build-release.sh).
download_bundle() {  # <version> <dir>
    local ver="$1" dir="$2" tb="okyouin-bundle-$1.tar.gz" base="${RELEASE_DL_BASE}/v$1"
    info "Downloading ${tb} from ${base}/ ..."
    curl -fsSL --retry 3 --retry-delay 2 --max-time 300 -o "${dir}/${tb}" "${base}/${tb}" || return 2
    if ! curl -fsSL --retry 3 --retry-delay 2 --max-time 60 -o "${dir}/SHA256SUMS" "${base}/SHA256SUMS"; then
        DL_WHY="the release v${ver} has no SHA256SUMS (${base}/SHA256SUMS)"; return 1
    fi
    grep -qE "^[0-9a-f]{64} [ *]${tb//./\\.}\$" "${dir}/SHA256SUMS" \
        || { DL_WHY="SHA256SUMS of v${ver} does not list ${tb}"; return 1; }
    ( cd "${dir}" && grep -E "^[0-9a-f]{64} [ *]${tb//./\\.}\$" SHA256SUMS | sha256sum -c --quiet - >/dev/null 2>&1 ) \
        || { DL_WHY="${tb} does not match its checksum in SHA256SUMS (damaged download, or not the published file)"; return 1; }
    ok "Checksum verified (SHA256SUMS of v${ver})."
}

# ── `update` without --from: the release comes from GitHub (taranac cmd_update) ─────────
# No --version: the latest STABLE release; a bundle here at or past it stays (a plain `update`
# never goes back). --version X: that release, pre-releases included. When the target is the
# bundle already here, nothing is downloaded (ONLINE_TARGET, the local path: finishing an
# interrupted update works offline). Otherwise the bundle and SHA256SUMS are downloaded and
# verified, and the SAME command runs again with --from <that bundle> — the existing path,
# which hands the whole command line to the incoming bundle's updater (S8c-01). The images
# then come as they do with --from: pulled from OKYOUIN_IMAGE_PREFIX, or --images <archive>.
ONLINE_TARGET=""
update_online() {  # <--version or ""> <bundle version here> <the update arguments…>
    local want="$1" here="$2"; shift 2
    local again_here="./okyouin update --version ${here}" offline
    offline="./okyouin update --from okyouin-bundle-<version>.tar.gz --images okyouin-images-<version>.tar.zst"
    if [ -z "${want}" ]; then
        local latest rc=0
        info "Looking up the latest release (${RELEASE_PAGE}) ..."
        fetch_latest_version || rc=$?; latest="${FETCH_TAG}"
        case "${rc}" in
            0) ;;
            3) die "No stable OkYouIn release is published at ${RELEASE_PAGE} yet. Nothing was changed.
   Why: 'latest' names stable releases only (or the repository is not public); a pre-release
   (…-rcN) is installed by name.
   How:  ./okyouin update --version <version>   (the versions are listed at ${RELEASE_PAGE})" ;;
            *) die "Could not reach GitHub to find the latest release (${FETCH_WHY}). Nothing was changed.
   Why: this host has no internet access, a firewall or proxy blocks https://api.github.com and
   https://github.com, or GitHub does not answer. Normal operation never needs the internet.
   How, one of:
     · offline: on a machine with internet download okyouin-bundle-<version>.tar.gz,
       okyouin-images-<version>.tar.zst and SHA256SUMS from ${RELEASE_PAGE},
       copy them here, then:  ${offline}
     · finish or re-apply the release whose files are already here (${here}):  ${again_here}
     · behind an HTTP proxy: export https_proxy=http://<proxy>:<port> and retry (under sudo: sudo -E)"
               ;;
        esac
        if [ "$(version_cmp "${here}" "${latest}" 2>/dev/null)" = 1 ]; then
            notice "The bundle here (${here}) is newer than the latest stable release (${latest}) — staying on ${here}."
            want="${here}"
        else
            want="${latest}"
        fi
    fi
    if [ "${want}" = "${here}" ]; then ONLINE_TARGET="${want}"; return 0; fi

    command -v curl >/dev/null 2>&1 || die "curl is required to download the ${want} release. Nothing was changed.
   Install curl, or update offline:  ${offline}"
    local dl drc=0 rc=0
    dl="$(mktemp -d)" || die "Could not create a temporary directory. Nothing was changed."
    # shellcheck disable=SC2064
    trap "rm -rf '${dl}'" EXIT
    DL_WHY=""
    download_bundle "${want}" "${dl}" || drc=$?
    case "${drc}" in
        0) ;;
        2) local sudo_hint=""
           [ -z "${SUDO_USER:-}" ] || sudo_hint="
     · you ran under sudo, which drops http_proxy/https_proxy of your shell: retry with  sudo -E …"
           die "Could not download the ${want} bundle (curl's error above). Update ABORTED, nothing was changed.
   Why: no such release (${RELEASE_PAGE}/tag/v${want}), or this host cannot reach github.com.
   A release is its images AND its bundle files (compose file, scripts): we never update one half.
   How, one of:
     · check the version, network or proxy and re-run:  ./okyouin update --version ${want}
     · offline: download okyouin-bundle-${want}.tar.gz, okyouin-images-${want}.tar.zst and SHA256SUMS
       from ${RELEASE_PAGE}/tag/v${want} on a machine with internet, copy them here, then:
         ./okyouin update --from okyouin-bundle-${want}.tar.gz --images okyouin-images-${want}.tar.zst${sudo_hint}" ;;
        *) die "Checksum verification FAILED — refusing to apply: ${DL_WHY}. Nothing was changed.
   Re-run the update; if it fails again, download the release by hand from ${RELEASE_PAGE}/tag/v${want}
   and check it with  sha256sum -c SHA256SUMS --ignore-missing  before  ./okyouin update --from <bundle>." ;;
    esac
    OKYOUIN_UPDATE_ONLINE=1 OKYOUIN_BUNDLE_DIR="${BUNDLE_DIR}" bash "${SELF}" update --from "${dl}/okyouin-bundle-${want}.tar.gz" "$@" || rc=$?
    exit "${rc}"
}

# ── OKYOUIN_VERSION=<v> into .env, through the file's own inode (taranac write_version_pin) ──
# Not `sed -i`: that renames a new file over .env and loses its owner. Writing THROUGH the
# existing file keeps inode, owner and mode (600).
write_version_pin() {  # <env file> <version>
    local env_file="$1" ver="$2" tmp src
    tmp="$(umask 077; mktemp "${env_file}.XXXXXX")"
    src="${env_file}"
    if ! grep -Eq '^[[:space:]]*(export[[:space:]]+)?OKYOUIN_VERSION[[:space:]]*=' "${env_file}"; then
        src="$(umask 077; mktemp "${env_file}.XXXXXX")"
        { cat "${env_file}"; [ -z "$(tail -c1 "${env_file}")" ] || echo; echo "OKYOUIN_VERSION=${ver}"; } > "${src}"
    fi
    if sed -E "s/^OKYOUIN_VERSION=.*/OKYOUIN_VERSION=${ver}/" "${src}" > "${tmp}" \
       && grep -q "^OKYOUIN_VERSION=${ver}$" "${tmp}"; then
        cat "${tmp}" > "${env_file}"
        ok "Pinned OKYOUIN_VERSION=${ver} in .env"
    fi
    rm -f "${tmp}"; [ "${src}" = "${env_file}" ] || rm -f "${src}"
    [ "$(env_value "${env_file}" OKYOUIN_VERSION)" = "${ver}" ]
}

# Keys the new .env.example documents that this .env has no line for (commented or not):
# they take their defaults; listed so the operator can decide (taranac report_new_env_keys).
# Only keys NEW in this release: one the previous bundle's .env.example documented already
# was reported by an earlier update or chosen at install, and is not news (N6: every update
# listed PATRONI_REST_USERNAME). Without the previous example every missing key is listed.
report_new_env_keys() {  # <new .env.example> <env file> [<previous .env.example>]
    local example="$1" env_file="$2" old="${3:-}" key new=""
    [ -f "${example}" ] || return 0
    while IFS= read -r key; do
        grep -Eq "^[[:space:]#]*(export[[:space:]]+)?${key}=" "${env_file}" && continue
        [ -n "${old}" ] && [ -f "${old}" ] && grep -Eq "^[[:space:]#]*(export[[:space:]]+)?${key}=" "${old}" && continue
        new="${new} ${key}"
    done < <(sed -nE 's/^[[:space:]#]*([A-Z][A-Z0-9_]*)=.*/\1/p' "${example}" | sort -u)
    [ -z "${new}" ] || notice "Settings this release documents that your .env does not set (their defaults apply; see .env.example):${new}"
}

# Bundle entries that are the operator's state, never replaced by an update (nor copied
# into the update directory). config/ holds an HA node's etcd CA and certificates (B-092).
# retired_bundle_entries <installed dir> <new bundle dir> — one name per line: the root entries
# of the installed bundle that the new one no longer ships. Only the bundle's OWN files count:
# the names in the installed release's lib/BUNDLE-FILES (its root file list, written by the
# build), and — for a release from before that list — a root entry the new bundle keeps in lib/
# instead (the flat layout of 1.0.0-rc2 and older). Never an operator-owned path (.env, secrets/,
# config/, backups, update directories) and never a name the new bundle has at its root.
retired_bundle_entries() {  # <dest> <src>
    local dest="$1" src="$2" name candidates=""
    if [ -f "${dest}/lib/BUNDLE-FILES" ]; then
        candidates="$(grep -Ev '^[[:space:]]*(#|$)' "${dest}/lib/BUNDLE-FILES" 2>/dev/null || true)"
    fi
    if [ -d "${src}/lib" ]; then
        candidates="${candidates}${candidates:+$'\n'}$(cd "${src}/lib" && ls -A 2>/dev/null)"
    fi
    printf '%s\n' "${candidates}" | sort -u | while IFS= read -r name; do
        case "${name}" in ''|.|..|lib|*/*) continue ;; esac
        is_operator_owned "${name}" && continue
        [ -e "${src}/${name}" ] && continue
        [ -e "${dest}/${name}" ] || [ -L "${dest}/${name}" ] || continue
        printf '%s\n' "${name}"
    done
}

is_operator_owned() {  # <basename>
    case "$1" in
        .env|.env.bak-*|secrets|config|dry-run|diagnostics|.okyouin-update-*|.okyouin-update.lock|.okyouin-update.log|.okyouin-install-incomplete) return 0 ;;
    esac
    return 1
}

# ── A node being converted is not updated ───────────────────────────────────────
# A cluster member (OKYOUIN_HA=1) or a witness is updated by the rolling update below; a node
# half-way through ha-convert.sh is neither a single server nor a member yet.
refuse_cluster_update() {
    case "$(ha_state "${BUNDLE_DIR}/.env")" in
        converting) die "A conversion to HA is open on this node (ha-convert.sh --prepare ran; OKYOUIN_HA=1 is not set yet).
   Nothing was changed. Finish it or take it back first, then update as a single server:
     ./lib/ha-convert.sh --continue        or        ./ha-deconvert.sh --abandon" ;;
    esac
    if [ -n "$(ha_kind_of_env "${BUNDLE_DIR}/.env")" ] && ! type cv_plan >/dev/null 2>&1; then
        die "This host is part of an HA cluster, but lib/cluster-versions.sh is missing beside ${SELF}. Nothing was changed.
   The cluster's update order and its update lock live in that file. Re-extract the complete bundle."
    fi
    return 0
}

# ══ The rolling update of an HA cluster (B-092 HA-17; taranac taranac-update.sh) ═══════════
# Every replica, then the leader, then the witness; one member at a time under the cluster's
# update lock in etcd; each member records its own version (cluster-versions.sh). The
# pre-update dump and its ROLLBACK.txt database step exist on the LEADER only: a replica's
# database is the leader's copy, and dropdb there is never right.
HA_KIND=""   # db | witness | "" (single server)
ha_kind_of_env() {  # <env file> → db | witness | ""
    case "$(ha_state "$1")" in ha) echo db ;; witness) echo witness ;; *) echo "" ;; esac
}

# How long a DB node waits, in this shell, for its own api after the restart (taranac
# TARANAC_UPDATE_API_WAIT_S). Past it, the finisher container takes over and this shell returns.
HA_API_WAIT_S="${OKYOUIN_UPDATE_API_WAIT_S:-120}"
api_health() { docker inspect --format '{{.State.Health.Status}}' okyouin-api 2>/dev/null || true; }

# Placeholders that let compose render the finisher's file outside the finisher (its
# variables are required, and only cv_start_finisher knows the real values).
finisher_env() {
    FINISHER_DIR="${FINISHER_DIR:-/nonexistent}" FINISHER_VERSION="${FINISHER_VERSION:-0}" \
    FINISHER_KEY="${FINISHER_KEY:-/}" FINISHER_RECORD="${FINISHER_RECORD:-none}" "$@"
}
finisher_compose() {  # <dir holding the finisher file> <args…>
    local dir="$1"; shift
    finisher_env docker compose -p okyouin-update-finisher --project-directory "${BUNDLE_DIR}" \
        --env-file "${BUNDLE_DIR}/.env" -f "${dir}/docker-compose.update-finisher.yml" "$@"
}

_ha_override() {  # <dest> <what is being skipped>
    printf '%s\n' "${c_yellow}! --allow-out-of-order: skipping cluster order: $2${c_reset}" >&2
    CV_OVERRIDE=1
    cv_log "$1" "update --allow-out-of-order on ${CV_SELF_NAME:-this node}: skipping cluster order: $2"
}

# Not in the ring: say what this host IS, from what the cluster recorded about it.
_ha_not_a_member() {  # <dest> <why>
    local why="$2" departed="" status=""
    printf '\n%s\n' "${c_red}✗ NOT updating: ${why}.${c_reset}" >&2
    if [ "${HA_KIND}" = witness ] && [ -n "${CV_SELF_ADDR}" ] \
       && cv_etcdctl get "/okyouin/departed/${CV_SELF_ADDR}" --print-value-only && [ -n "${CV_OUT}" ]; then
        departed="${CV_OUT}"
    fi
    if [ "${HA_KIND}" = db ]; then
        status="$(docker exec okyouin-db psql -U okyouin -d okyouin -tA -c \
            "SELECT status FROM cluster_nodes WHERE name = '${CV_SELF_NODE//\'/}' ORDER BY updated_at DESC LIMIT 1" 2>/dev/null </dev/null | head -1 | tr -d '[:space:]' || true)"
    fi
    if [ -n "${departed}" ]; then
        printf '%s\n' "  This witness was removed from the cluster ($(cv_field "${departed}" at) — remove-witness on a DB node)," \
                      "  but it still runs here. Retire it on this host:" \
                      "      ./witness-join.sh --leave" >&2
    elif [ "${HA_KIND}" = witness ]; then
        printf '%s\n' "  The ring does not count this witness. If it was removed on purpose, retire it here:" \
                      "      ./witness-join.sh --leave" \
                      "  If it should still be the arbiter, add it again: on a DB node  ./okyouin cluster add-witness --address <this host>" >&2
    elif [ -n "${status}" ] && [ "${status}" != active ]; then
        printf '%s\n' "  This node was removed from the cluster (its roster row is '${status}'), but it still" \
                      "  runs as a cluster member. Turn it into a standalone install (it keeps its data):" \
                      "      ./okyouin cluster detach --confirm FORK-MY-DATA" >&2
    else
        printf '%s\n' "  See what this node is to the cluster:  ./okyouin diagnose" >&2
    fi
    printf '%s\n' "  Nothing was changed here." >&2
}

# Another member holds the cluster's update lock. Never overridable: the order may be
# skipped with --allow-out-of-order, but two members restarting together is a lost quorum.
ha_refuse_locked() {  # <target> — CV_LOCK_HOLDER says who
    echo >&2
    if [ -n "${CV_LOCK_HOLDER_OP}" ]; then
        # Not an update: a topology command, or `cluster rotate-ca` replacing the CA on
        # every member (HA-18). Restarting this node under either is what the lock prevents.
        printf '%s\n' "${c_red}✗ NOT updating: another command is changing this cluster right now — ${CV_LOCK_HOLDER}.${c_reset}" >&2
        if [ "${CV_LOCK_HOLDER_OP}" = rotate-ca ]; then
            printf '%s\n' "  It is replacing the cluster's etcd CA on every member, this one included; restarting" \
                          "  this node's containers now would cut that short. Nothing was changed here." >&2
        else
            printf '%s\n' "  It changes the cluster's ring; restarting this node's containers under it could cost" \
                          "  the cluster its quorum. Nothing was changed here." >&2
        fi
        printf '%s\n' "  Wait for it to end (it prints its result there), then run here:" \
                      "      $(cv_update_cmd "$1")" \
                      "  A command that died frees the lock by itself within $(( CV_LOCK_TTL_S / 60 > 0 ? CV_LOCK_TTL_S / 60 : 1 )) minute(s)." >&2
        return 0
    fi
    printf '%s\n' "${c_red}✗ NOT updating: ${CV_LOCK_HOLDER%% (*} is being updated right now — ${CV_LOCK_HOLDER}.${c_reset}" >&2
    printf '%s\n' "  Two members restarting together can cost the cluster its quorum and take RADIUS and the" \
                  "  console down on both, so one member at a time. Nothing was changed here." \
                  "  Wait for that run to end (it prints the cluster's table there), then run here:" \
                  "      $(cv_update_cmd "$1")" \
                  "  A run that died frees its slot by itself within $(( CV_LOCK_TTL_S / 60 > 0 ? CV_LOCK_TTL_S / 60 : 1 )) minute(s)." >&2
    cv_plan "$1" >/dev/null 2>&1 || true
    cv_table "$1" >&2
}

# Would applying <compose file> recreate the witness's etcd? Decided the way compose decides
# it: the service's config hash against the label on the running container. No etcd
# container at all: no — whoever removed it did so on purpose.
witness_etcd_changes() {  # <compose file> <dest> → 0 = it would
    local f="$1" dest="$2" want have
    [ -f "${f}" ] || return 1
    have="$(docker inspect --format '{{index .Config.Labels "com.docker.compose.config-hash"}}' okyouin-witness-etcd 2>/dev/null || true)"
    [ -n "${have}" ] || return 1
    want="$(docker compose --env-file "${dest}/.env" --project-directory "${dest}" -f "${f}" config --hash etcd 2>/dev/null </dev/null \
        | awk '$1 == "etcd" { print $2; exit }')"
    [ -n "${want}" ] || return 0
    [ "${want}" != "${have}" ]
}
_ha_witness_ring_ok() {  # <dir holding the new witness compose file>
    witness_etcd_changes "$1/docker-compose.witness.yml" "${BUNDLE_DIR}" || return 0
    if cv_etcdctl endpoint health --cluster; then return 0; fi
    echo >&2
    printf '%s\n' "${c_red}✗ NOT updating the witness: this release changes its etcd in docker-compose.witness.yml, which recreates this${c_reset}" >&2
    printf '%s\n' "  arbiter — and the etcd ring is not healthy now:" >&2
    printf '%s\n' "${CV_OUT}" "${CV_ERR}" | grep -E 'unhealthy|^Error' | sed 's/^/      /' >&2
    printf '%s\n' "  Recreating the witness now could cost the cluster its quorum. Nothing was changed here." \
                  "  Cure: ./okyouin diagnose on a DB node; once the ring is healthy, run the update here again." >&2
    return 1
}

# ── The cluster navigator ────────────────────────────────────────────────────
# Which member is the right one to update now, from the cluster's LIVE state each run,
# enforced before anything is written. 0 = go, 1 = refused (printed), 2 = this witness is
# already on <target> and finished. With <allow>=1 a refusal of ORDER becomes one line and
# a trail (.okyouin-update.log, override=1 in this node's record); the lock never is.
ha_navigate() {  # <dest> <env-file> <target> <allow 0|1> <dir of the new compose files>
    local dest="$1" env_file="$2" target="$3" allow="$4" files_dir="$5"
    [ -n "${HA_KIND}" ] && [ -n "${target}" ] || return 0
    cv_init "${dest}" "${env_file}" "${HA_KIND}"

    local why=""
    if ! cv_plan "${target}"; then
        why="${CV_REFUSAL#*|}"
        if [ "${allow}" = 1 ]; then
            _ha_override "${dest}" "${why}"
            return 0
        fi
        echo >&2
        printf '%s\n' "${c_red}✗ NOT updating: ${why}.${c_reset}" >&2
        case "${CV_REFUSAL%%|*}" in
            quorum) printf '%s\n' "  This is a fault of the cluster itself (also raised as the etcd ring alert)." \
                                  "  See what is wrong:  ./okyouin diagnose" >&2 ;;
        esac
        printf '%s\n' "  Nothing was changed here." >&2
        [ ${#M_NAME[@]} -gt 0 ] && cv_table "${target}" >&2
        return 1
    fi

    local self="${CV_SELF_IDX}"
    if [ -z "${self}" ]; then
        why="this node's etcd member '${CV_SELF_NAME:-?}' (ETCD_NAME in .env) is not in the ring's member list"
        if [ "${allow}" = 1 ]; then _ha_override "${dest}" "${why}"; return 0; fi
        _ha_not_a_member "${dest}" "${why}"
        cv_summary "${target}" >&2
        return 1
    fi

    # A witness on the target whose record says so is finished: a re-run is a no-op.
    if [ "${HA_KIND}" = witness ] && [ "${M_DONE[self]}" = 1 ] && [ "${M_STATE[self]}" = updated ] \
       && [ "$(bundle_version "${dest}")" = "${target}" ] \
       && [ "$(env_value "${env_file}" OKYOUIN_VERSION)" = "${target}" ]; then
        ok "Already on ${target} — this witness and its record agree. Nothing to do."
        cv_summary "${target}"
        return 2
    fi

    # The LOCK decides. A member's `updating` record with the lock read FREE is a run that
    # died: shown in the table, never a refusal. Only when etcd could not tell (no answer)
    # does the record's own age stand in for it.
    local prc=0
    cv_lock_peek || prc=$?
    if [ "${prc}" = 0 ]; then
        ha_refuse_locked "${target}"
        return 1
    fi
    if [ "${prc}" = 2 ] && cv_other_running; then
        if [ "${allow}" = 1 ]; then _ha_override "${dest}" "another member is being updated: ${CV_BUSY}"; return 0; fi
        echo >&2
        printf '%s\n' "${c_red}✗ NOT updating: another member of the cluster is being updated right now — ${CV_BUSY}.${c_reset}" >&2
        printf '%s\n' "  Two members restarting together can cost the cluster its quorum, so one run at a time." >&2
        printf '%s\n' "  Let that run finish, then re-run here:  $(cv_update_cmd "${target}")" >&2
        printf '%s\n' "  A run that died leaves this mark for at most $(( CV_UPDATING_STALE_S / 60 )) minutes. Nothing was changed here." >&2
        cv_table "${target}" >&2
        return 1
    fi

    # A CA rotation that stopped part way (HA-18; taranac taranac-update.sh): said, never
    # refused. Its members still trust both CAs or already the new one, and a restart re-reads
    # the same files — and an update is how a fixed etcd agent arrives when the rotation
    # stopped on a defect of the agent itself. Refusing here would lock that cure out.
    if cv_rotation_pending; then
        warn "An etcd CA rotation (started by ${CV_ROTATION_BY} at ${CV_ROTATION_AT}) has not finished: the members"
        printf '%s\n' "  may still disagree about the cluster's CA. The update goes on — it changes no CA file." \
                      "  Once every member runs ${target}, finish the rotation, on a database node:" \
                      "      ./okyouin cluster rotate-ca"
    fi

    # This node is on the target already (a re-apply, a repair) — never in the way.
    [ "${M_DONE[self]}" = 1 ] && return 0

    if ! cv_is_next "${self}"; then
        if [ "${allow}" = 1 ]; then
            _ha_override "${dest}" "$(cv_role_of "${self}") ${M_NAME[self]} before ${M_NAME[CV_NEXT[0]]:-?} ($(cv_role_of "${CV_NEXT[0]:-0}"))"
            return 0
        fi
        cv_refuse_wrong_node "${target}"
        cv_table "${target}" >&2
        return 1
    fi

    if [ "${HA_KIND}" = witness ]; then
        if ! cv_witness_gate "${target}"; then
            [ "${allow}" = 1 ] && { _ha_override "${dest}" "witness before every DB node finished"; return 0; }
            cv_summary "${target}" >&2
            return 1
        fi
        if ! _ha_witness_ring_ok "${files_dir}"; then
            [ "${allow}" = 1 ] && { _ha_override "${dest}" "witness with an unhealthy etcd ring"; return 0; }
            cv_summary "${target}" >&2
            return 1
        fi
    fi
    return 0
}

# Is THIS node the leader? From the plan (Patroni's leader key); when the plan was skipped
# (--allow-out-of-order over a refusal), from its own database. Unknown counts as leader:
# the dump is then taken (harmless), and ROLLBACK.txt says to restore on the current leader.
HA_IS_LEADER=0
ha_decide_leader() {
    HA_IS_LEADER=0
    [ "${HA_KIND}" = db ] || return 0
    if [ -n "${CV_SELF_IDX:-}" ] && [ -n "${CV_LEADER_IDX:-}" ]; then
        [ "${CV_SELF_IDX}" = "${CV_LEADER_IDX}" ] && HA_IS_LEADER=1
        return 0
    fi
    local r
    r="$(docker exec okyouin-db psql -U okyouin -d okyouin -tAc 'select pg_is_in_recovery()' 2>/dev/null </dev/null | tr -d '[:space:]' || true)"
    [ "${r}" = t ] || HA_IS_LEADER=1
    return 0
}

# Right before anything restarts: the slot must still be this run's (the lease may have
# expired while etcd lost its quorum during a long pull).
ha_require_lock() {  # <target>
    [ -n "${HA_KIND}" ] && [ -n "${CV_LOCK_LEASE:-}" ] || return 0
    cv_lock_held && return 0
    trap - ERR
    printf '\n%s\n' "${c_red}✗ NOT restarting: this run no longer holds the cluster's update slot — ${CV_LOCK_WHY}.${c_reset}" >&2
    printf '%s\n' "  Restarting now could take this node down together with the member that holds it," \
                  "  which is what costs the cluster its quorum. Nothing was restarted here; the bundle" \
                  "  files and the pin are already $1. When no other member is being updated (see" \
                  "  ./okyouin cluster status), finish here with:  ./okyouin update --version $1" >&2
    exit 1
}

HA_TARGET=""; APPLY_WORKDIR=""
_ha_exit_summary() {  # <exit status>
    [ -z "${APPLY_WORKDIR}" ] || rm -rf "${APPLY_WORKDIR}"
    cv_release
    [ "$1" != 0 ] && [ -n "${HA_KIND}" ] && [ "${CV_SHOWN:-0}" != 1 ] || return 0
    echo >&2
    if cv_plan "${HA_TARGET}" >/dev/null 2>&1; then cv_summary "${HA_TARGET}" >&2; fi
    return 0
}

# ── The bootstrap topology, from the cluster, right before the planned restart ─
# DB_HOSTS, ETCD_HOSTS and ETCD_INITIAL_CLUSTER are read by containers only when they START.
# After add-node every older member keeps the shorter values — harmless while it runs, and
# this restart is the moment that stops being true. Derived, never copied from a peer: the
# roster for DB_HOSTS, the live ring for the etcd keys. A source that does not answer in
# full leaves its key as it is; this never writes a SHORTER list than the truth.
env_set_value() {  # <env file> <key> <value> — in place, so owner, group and mode survive
    local f="$1" tmp lines want_lines
    tmp="$(mktemp "${f}.XXXXXX")" || return 1
    chmod 600 "${tmp}" 2>/dev/null || true
    lines="$(wc -l < "${f}")"; want_lines="${lines}"
    if grep -q "^$2=" "${f}"; then
        K="$2" V="$3" awk 'index($0, ENVIRON["K"] "=") == 1 { print ENVIRON["K"] "=" ENVIRON["V"]; next } { print }' \
            "${f}" > "${tmp}" || { rm -f "${tmp}"; return 1; }
    else
        [ -z "$(tail -c1 "${f}")" ] || want_lines=$((want_lines + 1))
        want_lines=$((want_lines + 1))
        { cat "${f}" && { [ -z "$(tail -c1 "${f}")" ] || echo; } && printf '%s=%s\n' "$2" "$3"; } > "${tmp}" \
            || { rm -f "${tmp}"; return 1; }
    fi
    if [ "$(wc -l < "${tmp}")" != "${want_lines}" ] || ! grep -qxF "$2=$3" "${tmp}"; then
        rm -f "${tmp}"; return 1
    fi
    if ! cat "${tmp}" > "${f}" || ! cmp -s "${tmp}" "${f}"; then
        printf '%s\n' "${c_red}✗ .env could not be written back in full (disk full?). Its complete, verified content is in ${tmp}.${c_reset}" \
                      "  Free space, then restore it:  cat ${tmp} > ${f} && rm ${tmp}" >&2
        return 1
    fi
    rm -f "${tmp}"
}

ha_roster_addresses() {  # → active roster addresses, one per line (empty = no answer)
    docker exec okyouin-db psql -U okyouin -d okyouin -tA -c \
        "SELECT address FROM cluster_nodes WHERE status = 'active' AND address IS NOT NULL ORDER BY address" \
        2>/dev/null </dev/null || true
}

ha_ring_rows() {  # → "name<TAB>first peerURL<TAB>client host:port,…" per member (empty = no answer)
    cv_etcdctl member list || return 0
    printf '%s\n' "${CV_OUT}" | awk -F', ' 'NF >= 5 {
        split($4, p, ","); n = split($5, c, ","); clients = ""
        for (i = 1; i <= n; i++) { u = c[i]; sub(/^[a-z]+:\/\//, "", u); if (u != "") clients = clients (clients == "" ? "" : ",") u }
        print $3 "\t" p[1] "\t" clients
    }' || true
}

ha_refresh_bootstrap() {  # <env file>
    local env_file="$1" roster rows key have want changed=""
    roster="$(ha_roster_addresses)"
    rows="$(ha_ring_rows)"
    for key in DB_HOSTS ETCD_HOSTS ETCD_INITIAL_CLUSTER; do
        want=""
        case "${key}" in
            DB_HOSTS)
                # Each host on the port the current DB_HOSTS gives it, else the cluster's
                # most common port, else 5432.
                [ -z "${roster}" ] || want="$(printf '%s\n' "${roster}" | awk -v old="$(env_value "${env_file}" DB_HOSTS)" '
                    BEGIN {
                        n = split(old, e, ",")
                        for (i = 1; i <= n; i++) {
                            h = e[i]; gsub(/[[:space:]]/, "", h); if (h == "") continue
                            p = 5432
                            if (match(h, /:[0-9]+$/)) { p = substr(h, RSTART + 1); h = substr(h, 1, RSTART - 1) }
                            port[h] = p; cnt[p]++
                            if (cnt[p] > best) { best = cnt[p]; cport = p }
                        }
                        if (cport == "") cport = 5432
                    }
                    NF { print $1 ":" (($1 in port) ? port[$1] : cport) }' | paste -sd, - || true)" ;;
            ETCD_HOSTS)
                [ -z "${rows}" ] || want="$(printf '%s\n' "${rows}" | cut -f3 | tr ',' '\n' \
                    | grep -E '^[^:]+:[0-9]+$' | sort -u | paste -sd, - || true)" ;;
            ETCD_INITIAL_CLUSTER)
                # Only when every member has a name and a peer URL (one added but not started has neither).
                if [ -n "${rows}" ] && ! printf '%s\n' "${rows}" | awk -F'\t' '$1 == "" || $2 == "" { bad = 1 } END { exit !bad }'; then
                    want="$(printf '%s\n' "${rows}" | awk -F'\t' '{ print $1 "=" $2 }' | paste -sd, - || true)"
                fi ;;
        esac
        [ -n "${want}" ] || continue
        have="$(env_value "${env_file}" "${key}")"
        [ "${want}" = "${have}" ] && continue
        if ! env_set_value "${env_file}" "${key}" "${want}"; then
            printf '%s\n' "${c_red}✗ Could not write ${key} into .env (disk full or read-only?) — .env is unchanged and no container was recreated.${c_reset}" >&2
            return 1
        fi
        changed="${changed:+${changed}, }${key}"
    done
    if [ -n "${changed}" ]; then
        ok "Brought this node's bootstrap topology up to the cluster's (${changed}) — from the node roster and the live etcd ring"
    fi
    [ -n "${roster}" ] || notice "The node roster did not answer — DB_HOSTS left as it is."
    [ -n "${rows}" ] || notice "The etcd ring did not answer — ETCD_HOSTS / ETCD_INITIAL_CLUSTER left as they are."
    return 0
}

stack_not_running() {  # <dir> → services of this node with no running container, one per line
    local running svc
    running=" $(compose_in "$1" ps --status running --services 2>/dev/null | tr '\n' ' ') "
    compose_in "$1" config --services 2>/dev/null | while read -r svc; do
        [ -n "${svc}" ] || continue
        case "${running}" in *" ${svc} "*) ;; *) echo "${svc}" ;; esac
    done
}

# ── A service the target does not have goes with the version that had it (taranac 8f0db76e1) ──
# The `up` that recreates a stack on the target (the standalone restart, the HA DB node's
# --no-start, the witness's up) carries --remove-orphans: a plain `up -d` leaves running every
# container of a service the new compose files no longer define (a rollback, a retired service).
# It removes only containers labelled with that compose PROJECT (okyouin, okyouin-witness; the
# finisher is a project of its own), never a one-off `run` container, never a volume. Safe only
# because compose_in always passes the full file set (the HA overlay merged).

# ── An HA DB node's restart: recreate everything, start the api, hand over ───
#   1. `up -d --no-start` — every container recreated on the new images, left Created:
#      nothing old keeps running against a schema it does not know.
#   2. the images are checked (stack_drift).
#   3. `up -d api` — only the api and what IT depends on (postgres, etcd).
#   4. up to HA_API_WAIT_S for the api: healthy → `up -d` here and done (updated);
#      not yet → state=awaiting-schema, and the finisher container starts the rest later.
HA_FINAL_STATE=""
ha_db_restart() {  # <dest> <target>
    local dest="$1" target="$2"
    _phase="recreating the containers on ${target}"
    info "Recreating every container on ${target} (nothing starts until the api is up) ..."
    compose_in "${dest}" up -d --no-start --pull never --remove-orphans
    local drc=0
    stack_drift "${dest}" "${target}" || drc=$?
    if [ "${drc}" = 1 ]; then
        trap - ERR
        printf '\n%s\n' "${c_red}✗ The update DID NOT FINISH: the containers were recreated, but these are not on ${target}:${c_reset}" >&2
        printf '      %s\n' "${STACK_DRIFT[@]}" >&2
        printf '%s\n' "  Re-run  ./okyouin update --version ${target}  to complete it." >&2
        exit 1
    fi
    _phase="starting the api on ${target}"
    info "Starting the api (and the database and etcd it needs) ..."
    compose_in "${dest}" up -d --pull never api

    local waited=0 h=""
    while :; do
        h="$(api_health)"
        [ "${h}" = healthy ] && break
        [ "${waited}" -lt "${HA_API_WAIT_S}" ] || break
        [ "${waited}" -gt 0 ] && [ $(( waited % 30 )) -eq 0 ] && notice "  ${waited}s: api is ${h:-not up yet}"
        sleep 5; waited=$((waited + 5))
    done

    if [ "${h}" = healthy ]; then
        _phase="starting the rest of the stack on ${target}"
        info "The api is healthy — starting the rest of the stack ..."
        compose_in "${dest}" up -d --pull never
        if [ -z "$(stack_not_running "${dest}")" ]; then
            ok "Every container runs the ${target} images."
            cv_record_put updated "${target}"
            HA_FINAL_STATE=updated
            return 0
        fi
    fi

    # Not healthy yet: the normal case on a replica of a release that migrates.
    _phase="handing over to the update finisher"
    cv_record_put awaiting-schema "${target}"
    if ! cv_start_finisher "${dest}" "${target}"; then
        trap - ERR
        printf '\n%s\n' "${c_red}✗ The update DID NOT FINISH: the containers are on ${target} and the api is starting, but the finisher container could not be started.${c_reset}" >&2
        printf '%s\n' "  Without it the services that wait for the api (web, stun) stay in Created. See why:" \
                      "      docker compose -p okyouin-update-finisher -f docker-compose.update-finisher.yml up" \
                      "  then re-run  ./okyouin update --version ${target}  on this node; it starts the finisher again." >&2
        exit 1
    fi
    ok "This node runs ${target}; its api is waiting for the schema (state: awaiting-schema)."
    notice "A finisher container (okyouin-update-finisher) starts the rest of the stack the moment"
    notice "the api is healthy, records 'updated' and removes itself — no second run needed."
    HA_FINAL_STATE=awaiting-schema
    return 0
}

# The closing lines of a DB node's run: what is down, and where to go next.
ha_db_epilogue() {  # <target>
    local target="$1"
    echo
    if ! cv_plan "${target}" 2>/dev/null; then
        notice "Could not read the cluster's state back (${CV_REFUSAL#*|}) — see ./okyouin cluster status."
        return 0
    fi
    if [ "${HA_FINAL_STATE}" = awaiting-schema ] && [ ${#CV_NEXT[@]} -gt 0 ] && [ "${M_KIND[CV_NEXT[0]]}" = db ]; then
        local n="${CV_NEXT[0]}" who="the next node"
        [ "${n}" = "${CV_LEADER_IDX}" ] && who="the leader"
        printf '%s\n' "${c_bold}Next:${c_reset} update ${who} now: ${M_NAME[n]} (${M_ADDR[n]}) → $(cv_update_cmd "${target}")"
        warn "RADIUS and the console (web) on this node are down until the leader is updated."
        cv_table "${target}"
    else
        [ "${HA_FINAL_STATE}" = awaiting-schema ] \
            && notice "This node's remaining services start by themselves as soon as its api is healthy."
        cv_summary "${target}"
    fi
}

# On the no-op path: a DB node whose record says awaiting-schema needs its finisher, not
# another `up -d` (which would block on the api).
ha_ensure_finisher() {  # <dest> <target> → 0 = handled (awaiting), 1 = not awaiting
    local dest="$1" target="$2"
    [ -n "${CV_SELF_IDX:-}" ] || return 1
    [ "${M_STATE[CV_SELF_IDX]}" = awaiting-schema ] && [ "${M_VER[CV_SELF_IDX]}" = "${target}" ] || return 1
    if cv_finisher_running; then
        ok "This node runs ${target} and is awaiting its schema; its finisher is running and completes it."
    elif cv_start_finisher "${dest}" "${target}"; then
        ok "This node runs ${target} and was awaiting its schema with no finisher — started it again."
    else
        warn "This node is awaiting its schema and the finisher container could not be started:"
        printf '%s\n' "      docker compose -p okyouin-update-finisher -f docker-compose.update-finisher.yml up"
    fi
    return 0
}

# A DB node on the target with something not running: start it, recreate nothing. Starting a
# stopped etcd or Postgres is a voter coming back — under the cluster's update lock like any
# restart. The api goes first; a replica's api may wait for the leader — then the finisher.
ha_start_missing() {  # <target> → 0 = started (or handed to the finisher); 1 = failed; 3 = refused (said)
    local target="$1" lrc=0 waited=0
    cv_lock_acquire "${target}" || lrc=$?
    case "${lrc}" in
        0) ;;
        1) ha_refuse_locked "${target}"; return 3 ;;
        *) warn "Could not take the cluster's update lock (${CV_ETCD_ERR:-no answer}) — nothing was started."
           printf '%s\n' "      Check the ring with  ./okyouin cluster status , then run:  ./okyouin update --version ${target}"
           return 3 ;;
    esac
    compose_in "${BUNDLE_DIR}" up -d --no-recreate --pull never api || return 1
    while [ "$(api_health)" != healthy ] && [ "${waited}" -lt "${HA_API_WAIT_S}" ]; do sleep 5; waited=$((waited + 5)); done
    if [ "$(api_health)" != healthy ]; then
        cv_start_finisher "${BUNDLE_DIR}" "${target}" || return 1
        return 0
    fi
    compose_in "${BUNDLE_DIR}" up -d --no-recreate --pull never || return 1
    return 0
}

# A cluster member already on <target> (bundle, pin and images agree). 0 = handled, stop;
# 1 = go on with the update (a witness whose record does not say updated).
ha_already_on() {  # <target>
    local target="$1"
    cv_init "${BUNDLE_DIR}" "${BUNDLE_DIR}/.env" "${HA_KIND}"
    cv_plan "${target}" >/dev/null 2>&1 || true
    if [ "${HA_KIND}" = db ] && ha_ensure_finisher "${BUNDLE_DIR}" "${target}"; then
        echo; cv_summary "${target}"
        return 0
    fi
    if [ "${HA_KIND}" = witness ] && [ -n "${CV_SELF_IDX:-}" ] && [ "${M_STATE[CV_SELF_IDX]:-}" != updated ]; then
        warn "The bundle and the pin say ${target}, but this witness's update record is '${M_STATE[CV_SELF_IDX]:-missing}' — finishing its update."
        return 1
    fi
    # A DB node whose images are right only needs its containers started: never a re-apply
    # (a new update directory, the whole stack recreated, the database restarted) for what is
    # a Created or stopped container (taranac already_on_target / stack_start_missing).
    local notrun=""
    [ "${HA_KIND}" != db ] || notrun="$(stack_not_running "${BUNDLE_DIR}")"
    if [ -n "${notrun}" ]; then
        warn "The bundle, the pin and the images say ${target}, but these containers are not running:"
        printf '%s\n' "${notrun}" | sed 's/^/      /'
        info "Starting only what is not running — nothing is recreated or re-applied ..."
        local smrc=0
        ha_start_missing "${target}" || smrc=$?
        cv_lock_release
        [ "${smrc}" = 3 ] && exit 1
        if [ "${smrc}" = 0 ]; then
            notrun="$(stack_not_running "${BUNDLE_DIR}")"
            if [ -n "${notrun}" ]; then
                if cv_finisher_running; then
                    ok "Started the api; the finisher starts the rest once it is healthy: $(printf '%s\n' "${notrun}" | paste -sd' ' -)."
                else
                    warn "Still not running: $(printf '%s\n' "${notrun}" | paste -sd' ' -). See why:  ./okyouin ps  then  ./okyouin logs --tail 100 <service>"
                fi
                cv_plan "${target}" >/dev/null 2>&1 || true
                echo; cv_summary "${target}"
                return 0
            fi
            ok "Started them — every container of this node runs ${target}."
        else
            warn "docker compose up -d --no-recreate did not start them (above). See why:  ./okyouin ps  then  ./okyouin logs --tail 100 <service>"
            return 0
        fi
    fi
    ok "Already on ${target} — the bundle, the pin in .env and the running containers agree. Nothing to do."
    # The one thing a finished DB node may still lack is its own record (the put failed at
    # the end of its run). It runs the target — checked by the caller — so it says so now.
    if [ "${HA_KIND}" = db ] && [ -n "${CV_SELF_IDX:-}" ] \
       && { [ "${M_VER[CV_SELF_IDX]}" != "${target}" ] || [ "${M_STATE[CV_SELF_IDX]}" != updated ]; } \
       && cv_record_put updated "${target}" && [ "${CV_RECORD_OK}" = 1 ]; then
        ok "Recorded this node's version in etcd (state=updated) — nothing was restarted."
        cv_plan "${target}" >/dev/null 2>&1 || true
    fi
    if [ ${#M_NAME[@]} -gt 0 ]; then echo; cv_summary "${target}"; fi
    return 0
}

# ── A witness after the file refresh: its etcd only when its definition changed; its etcd agent always ──
# HA-18 (taranac witness_post_update): the etcd-agent is the one image of OURS a witness runs,
# tagged with OKYOUIN_VERSION — so it moves on every update, whether the compose file changed or
# not. Its image came with the release's images (pulled or loaded above, as every image the
# witness file names); then only that container is recreated (--no-deps): etcd is not touched.
WITNESS_REASON=""
witness_post_update() {  # <dest> <version>
    local dest="$1" ver="$2" state=updated reason="" waited=0 h=""
    echo
    info "This host is an HA ${c_bold}WITNESS${c_reset} — an etcd arbiter: no OkYouIn service runs here but its etcd agent."
    # Docker would create a missing bind-mount source as root; the agent keeps the CA key here,
    # owned by the operator.
    mkdir -p "${dest}/config/etcd-ca" 2>/dev/null || true
    if witness_etcd_changes "${dest}/docker-compose.witness.yml" "${dest}"; then
        # Asked HERE as well as by the navigator: a run repeated after a failure passes the
        # navigator as done for this version and never reaches that gate.
        if ! cv_etcdctl endpoint health --cluster; then
            state=failed
            reason="the etcd ring is not healthy, and this step recreates the witness etcd — that could cost the cluster its quorum. Nothing was recreated. Cure: ./okyouin diagnose on a DB node; once the ring is healthy, run the update again here: ./okyouin update --version ${ver}"
            printf '%s\n' "${CV_OUT}" "${CV_ERR}" | grep -E 'unhealthy|^Error' | sed 's/^/      /' >&2
            warn "${reason}"
        else
            info "This version changes the witness etcd's definition — applying it (the ring is healthy) ..."
            # The whole witness file (taranac witness_etcd_up): etcd and its agent.
            if compose_in "${dest}" up -d --remove-orphans; then
                while h="$(docker inspect --format '{{.State.Health.Status}}' okyouin-witness-etcd 2>/dev/null || true)"; \
                      [ "${h}" != healthy ] && [ "${waited}" -lt 120 ]; do sleep 5; waited=$((waited + 5)); done
                if [ "${h}" = healthy ]; then ok "The witness etcd runs the new compose file and is healthy."
                else
                    state=failed
                    reason="the witness etcd is ${h:-not running} 120s after its compose file was applied. Cure: ./okyouin logs etcd on this host, and ./okyouin cluster status on a DB node; once it is fixed, run the update again: ./okyouin update --version ${ver}"
                    warn "${reason}"
                fi
            else
                state=failed
                reason="docker compose up -d of docker-compose.witness.yml failed here (the error is above). Cure: once it is fixed, run the update again: ./okyouin update --version ${ver}"
                warn "${reason}"
            fi
        fi
    else
        notice "docker-compose.witness.yml leaves the witness etcd unchanged in this version — etcd is not restarted."
        if compose_in "${dest}" up -d --no-deps etcd-agent; then
            ok "The etcd agent runs ${ver:-the new version}."
        else
            state=failed
            reason="the etcd agent could not be started on the new version (the docker compose error is above; its own log: ./okyouin logs etcd-agent). Cure: once it is fixed, run the update again: ./okyouin update --version ${ver}"
            warn "${reason}"
        fi
    fi
    cv_record_put "${state}" "${ver}" "${reason}"
    WITNESS_REASON="${reason}"
    [ "${state}" = updated ]
}

# ── The HTTP -> HTTPS redirect's host port, before the restart (Task C, 2026-11-27) ─────
# A release whose compose publishes it (default 80) on an install whose .env does not name
# it would start publishing :80 at the restart, and `up` fails half-way when something else
# holds that port. Refused here, while nothing is changed; okyouin-web holding it is fine.
redirect_port_preflight() {  # <dir of the new compose file> <env file> <again>
    local files_dir="$1" env_file="$2" again="$3" port holders
    [ "${HA_KIND:-}" != witness ] || return 0
    grep -q 'OKYOUIN_HTTP_REDIRECT_PORT' "${files_dir}/docker-compose.yml" 2>/dev/null || return 0
    if grep -qaE '^[[:space:]]*(export[[:space:]]+)?OKYOUIN_HTTP_REDIRECT_PORT=' "${env_file}"; then
        port="$(env_value "${env_file}" OKYOUIN_HTTP_REDIRECT_PORT)"
    else
        port=80
    fi
    case "${port}" in ''|*[!0-9]*) return 0 ;; esac   # empty = off
    if ! command -v ss >/dev/null 2>&1; then
        notice "ss is not installed: host port ${port}/tcp (HTTP -> HTTPS redirect) was not checked."
        return 0
    fi
    holders="$(ss -Hltn "sport = :${port}" 2>/dev/null || true)"
    [ -n "${holders}" ] || return 0
    docker port okyouin-web 2>/dev/null | grep -qE ":${port}\$" && return 0
    printf '%s\n' "${holders}" | sed 's/^/      /' >&2
    die "Host port ${port}/tcp is in use by something other than OkYouIn (above; sudo ss -lntp 'sport = :${port}' names it). Nothing was changed.
   ${target:-This release} publishes an HTTP -> HTTPS redirect (okyouin-web) on host port ${port}: OKYOUIN_HTTP_REDIRECT_PORT,
   $(grep -qaE '^[[:space:]]*(export[[:space:]]+)?OKYOUIN_HTTP_REDIRECT_PORT=' "${env_file}" && echo "set to ${port} in .env" || echo "not in .env, so 80")
   — the restart would fail on the busy port. Choose one, in ${env_file}:
   · the redirect off — the line  OKYOUIN_HTTP_REDIRECT_PORT=  (empty), or
   · another free port — e.g.  OKYOUIN_HTTP_REDIRECT_PORT=8081 , or stop what holds ${port}/tcp,
   then run  ${again}  again."
}

# ── `update`: resolve the target, then hand over to the NEW bundle's updater ─────
# The new release's updater applies it (taranac: never overwrite the file being executed,
# and the release decides how it is installed).
cmd_update() {
    local target="" from="" assume_yes=0 no_backup=0 images="" allow_ooo=0 confirm_word="" same=0
    local -a orig=("$@")   # an online update runs this same command again, with --from <download>
    while [ $# -gt 0 ]; do
        case "$1" in
            --allow-out-of-order) allow_ooo=1; shift ;;
            --reinstall-same) same=1; shift ;;
            --confirm)   [ $# -ge 2 ] || die "--confirm needs the word"; confirm_word="$2"; shift 2 ;;
            --confirm=*) confirm_word="${1#--confirm=}"; shift ;;
            --images)    [ $# -ge 2 ] && [ -n "$2" ] || die "--images needs the release's image archive (okyouin-images-<version>.tar.zst)"
                         images="$2"; shift 2 ;;
            --images=*)  images="${1#--images=}"; shift ;;
            --version)   [ $# -ge 2 ] || die "--version needs a version"; target="$2"; shift 2 ;;
            --version=*) target="${1#--version=}"; shift ;;
            --from)      [ $# -ge 2 ] || die "--from needs a bundle file or directory"; from="$2"; shift 2 ;;
            --from=*)    from="${1#--from=}"; shift ;;
            --yes|-y)    assume_yes=1; shift ;;
            --no-backup) no_backup=1; shift ;;
            --check)     cmd_version; return 0 ;;
            -h|--help)   awk 'NR > 2 && /^# =====/ { exit } NR > 2 { sub(/^# ?/, ""); print }' "${SELF}"; return 0 ;;
            *) die "unknown option: $1 (supported: --from, --images, --version, --yes, --no-backup, --reinstall-same, --check, --allow-out-of-order)" ;;
        esac
    done
    [ -f "${BUNDLE_DIR}/.env" ] || die "No .env in ${BUNDLE_DIR} — nothing is installed here. Install with ./okyouin install."
    refuse_cluster_update
    # --allow-out-of-order skips the cluster's order (taranac): for repairs only, and a word
    # typed, not a flag typed "just in case". It never passes the update lock.
    if [ "${allow_ooo}" = 1 ] && [ "${confirm_word}" != "OUT-OF-ORDER" ]; then
        local ooo=""
        if [ -t 0 ]; then
            printf '%s\n' "${c_yellow}! --allow-out-of-order skips the cluster's update order.${c_reset}" \
                "  The order (replicas, then the leader, then the witness) is what keeps RADIUS up while" \
                "  the cluster moves; skipped, a node can start on a schema it cannot run, or the leader" \
                "  migrate under replicas that cannot follow. Use it only on a cluster you are repairing." >&2
            printf '%s' "  Type OUT-OF-ORDER to continue: " >&2
            read -r ooo || ooo=""
        fi
        [ "${ooo}" = "OUT-OF-ORDER" ] || die "--allow-out-of-order needs a typed confirmation — nothing was changed.
   Run it in a terminal and type OUT-OF-ORDER, or add  --confirm OUT-OF-ORDER  to the command."
    fi
    if [ -n "${images}" ]; then
        images="$(img_abs_path "${images}" "${OKYOUIN_CALLER_PWD:-${PWD}}")"
        img_check_archive "${images}" || exit 1
    fi

    local src="" workdir=""
    if [ -n "${from}" ]; then
        case "${from}" in /*) ;; *) from="${OKYOUIN_CALLER_PWD:-${PWD}}/${from}" ;; esac
        if [ -d "${from}" ]; then
            src="$(cd "${from}" && pwd)"
        elif [ -f "${from}" ]; then
            command -v tar >/dev/null 2>&1 || die "tar is required to read ${from}."
            workdir="$(mktemp -d)"
            tar -xf "${from}" -C "${workdir}" || { rm -rf "${workdir}"; die "${from} is not a readable bundle archive. Nothing was changed."; }
            # The bundle at the top of the archive, or in its one top-level directory.
            if [ -f "${workdir}/VERSION" ]; then src="${workdir}"
            else
                local -a tops=("${workdir}"/*/VERSION)
                [ ${#tops[@]} -eq 1 ] && [ -f "${tops[0]}" ] && src="$(dirname "${tops[0]}")"
            fi
        else
            die "Bundle not found: ${from}. Nothing was changed."
        fi
        if [ -z "${src}" ] || [ ! -f "${src}/docker-compose.yml" ] || [ ! -f "${src}/okyouin-update.sh" ]; then
            [ -z "${workdir}" ] || rm -rf "${workdir}"
            die "${from} is not an OkYouIn bundle (no VERSION, docker-compose.yml or okyouin-update.sh). Nothing was changed."
        fi
        [ "${src}" != "${BUNDLE_DIR}" ] || src=""
    fi

    local bver
    if [ -n "${src}" ]; then
        # The version is the bundle's own VERSION file, never its file name (taranac: a renamed
        # tarball once made the target its file name).
        bver="$(bundle_version "${src}")"
        [ -n "${bver}" ] || die "${from} has an empty VERSION file. Nothing was changed."
        if [ -n "${target}" ] && [ "${target}" != "${bver}" ]; then
            warn "--version ${target} ignored: ${from} is the ${bver} bundle (its own VERSION file says so)."
        fi
        target="${bver}"
    else
        bver="$(bundle_version "${BUNDLE_DIR}")"
        [ -n "${bver}" ] || die "The VERSION file of this bundle is missing or empty. Re-extract the complete bundle."
        if [ -z "${from}" ]; then
            update_online "${target}" "${bver}" ${orig[@]+"${orig[@]}"}
            target="${ONLINE_TARGET}"
        fi
        if [ -n "${target}" ] && [ "${target}" != "${bver}" ]; then
            die "--version ${target}, but the bundle files here are ${bver}. Nothing was changed.
   A release is its images AND its bundle files (compose file, scripts); one without the other
   is a half update. Get the ${target} bundle and run:  ./okyouin update --from <okyouin-bundle-${target}.tar.gz>"
        fi
        target="${bver}"
    fi

    local -a flags=(); [ "${assume_yes}" = 1 ] && flags+=(--yes); [ "${no_backup}" = 1 ] && flags+=(--no-backup)
    [ "${allow_ooo}" = 1 ] && flags+=(--allow-out-of-order)
    [ "${same}" = 1 ] && flags+=(--reinstall-same)
    [ -z "${images}" ] || flags+=(--images "${images}")
    if [ -n "${src}" ]; then
        exec env OKYOUIN_BUNDLE_DIR="${BUNDLE_DIR}" bash "${src}/okyouin-update.sh" apply "${src}" "${target}" "${workdir}" ${flags[@]+"${flags[@]}"}
    fi
    cmd_apply "" "${target}" "" ${flags[@]+"${flags[@]}"}
}

# ── apply (internal): run by the target release's updater ───────────────────────
cmd_apply() {  # <src bundle dir or ""> <target> <workdir to remove or ""> [--yes] [--no-backup] [--images <file>]
    local src="$1" target="$2" workdir="$3"; shift 3
    local assume_yes=0 no_backup=0 images="" allow_ooo=0 same=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --yes) assume_yes=1 ;;
            --reinstall-same) same=1 ;;
            --no-backup) no_backup=1 ;;
            --images) images="${2:-}"; shift ;;
            --allow-out-of-order) allow_ooo=1 ;;
        esac
        shift
    done
    # The command to repeat, as the operator types it (in the refusals).
    local again="./okyouin update --version ${target}"
    [ -z "${src}" ] || [ -n "${OKYOUIN_UPDATE_ONLINE:-}" ] || again="./okyouin update --from <okyouin-bundle-${target}.tar.gz>"
    IMG_ARCHIVE_NAME_HINT="okyouin-images-${target}.tar.zst"
    APPLY_WORKDIR="${workdir}"
    # shellcheck disable=SC2064
    [ -z "${workdir}" ] || trap "rm -rf '${workdir}'" EXIT
    local dest="${BUNDLE_DIR}" env_file="${BUNDLE_DIR}/.env"
    local files_dir="${src:-${dest}}"   # the compose file of the target release
    [ -f "${env_file}" ] || die "No .env in ${dest}. Nothing was changed."
    refuse_cluster_update

    # One update at a time on this host.
    if command -v flock >/dev/null 2>&1; then
        exec 9>"${dest}/.okyouin-update.lock"
        flock -n 9 || die "Another ./okyouin update is running on this host right now. Nothing was changed."
    fi

    local from; from="$(env_value "${env_file}" OKYOUIN_VERSION)"
    [ -n "${from}" ] || die "OKYOUIN_VERSION is not set in .env, so the running version is unknown. Nothing was changed.
   Set it to the version this host runs (./okyouin ps shows the image tags), then re-run."
    HA_KIND="$(ha_kind_of_env "${env_file}")"
    # A witness runs etcd and its agent only: it loads the witness's archive (M2-17).
    if [ "${HA_KIND}" = witness ]; then
        IMG_ARCHIVE_NAME_HINT="okyouin-witness-images-${target}.tar.zst"
        [ -z "${images}" ] || images="$(img_witness_archive "${images}")"
    fi

    # ── 1. refusals, nothing changed ──
    local cmp crc=0
    cmp="$(version_cmp "${target}" "${from}")" || crc=$?
    [ "${crc}" = 0 ] || die "Cannot compare '${from}' (in .env) with '${target}' as versions. Nothing was changed."
    if [ "${cmp}" = "-1" ]; then
        local rb="" d
        for d in "${dest}"/.okyouin-update-*/; do [ -f "${d}ROLLBACK.txt" ] && rb="${d%/}"; done
        die "Refusing to go from ${from} back to ${target}: this is a downgrade. Nothing was changed.
   Database migrations only go forward, and an older api does not start on a newer schema.
   To undo an update, use the rollback it left${rb:+ (${rb}/ROLLBACK.txt)}: it puts the database
   back as it was before that update, with the previous files."
    fi
    local drc=0
    stack_drift "${files_dir}" "${target}" || drc=$?
    if [ "${same}" = 1 ] && [ -n "${HA_KIND}" ]; then
        die "--reinstall-same is for a single server; this host is a cluster ${HA_KIND} node. Nothing was changed.
   A cluster member takes a release through the rolling update only (a new version)."
    fi
    if [ "${cmp}" = 0 ] && [ "${drc}" = 0 ] && [ "$(bundle_version "${dest}")" = "${target}" ] && [ "${same}" = 1 ]; then
        # The same version again, asked for in words: every step below runs as for a new one.
        info "--reinstall-same: ${target} again — the files, the images and the containers are replaced, with the backup first."
    elif [ "${cmp}" = 0 ] && [ "${drc}" = 0 ] && [ "$(bundle_version "${dest}")" = "${target}" ]; then
        if [ -z "${HA_KIND}" ]; then
            ok "Already on ${target} — the bundle, the pin in .env and the running containers agree. Nothing to do."
            notice "To install this same version again (a rebuilt release, a damaged install):  ${again} --reinstall-same"
            return 0
        fi
        ha_already_on "${target}" && return 0
    fi

    # Every OkYouIn image must follow OKYOUIN_VERSION. A full reference in .env (a digest pin,
    # OKYOUIN_<SERVICE>_IMAGE) does not, and would keep that service on the old release.
    local wanted svc img stale=""
    wanted="$(service_images "${files_dir}" "${target}")"
    [ -n "${wanted}" ] || die "docker compose could not render ${files_dir}/docker-compose.yml with this .env. Nothing was changed.
   See why:  docker compose --env-file ${env_file} -f ${files_dir}/docker-compose.yml config"
    while IFS=$'\t' read -r svc img; do
        is_okyouin_service "${svc}" || continue
        case "${img%%@*}" in *":${target}") ;; *) stale="${stale}      ${svc}: ${img}"$'\n' ;; esac
    done <<<"${wanted}"
    if [ -n "${stale}" ]; then
        printf '%s' "${stale}" >&2
        die "These images would not be the ${target} release (above). Nothing was changed.
   A full image reference in .env (OKYOUIN_API_IMAGE, OKYOUIN_WEB_IMAGE, OKYOUIN_RADIUS_IMAGE,
   OKYOUIN_WINBIND_IMAGE — e.g. a digest pin) overrides the tag: set it to the ${target}
   reference (or remove the line), then re-run."
    fi
    redirect_port_preflight "${files_dir}" "${env_file}" "${again}"

    # ── The cluster's order and its one update slot — before anything is written ──
    if [ -n "${HA_KIND}" ]; then
        local nrc=0
        ha_navigate "${dest}" "${env_file}" "${target}" "${allow_ooo}" "${files_dir}" || nrc=$?
        case "${nrc}" in
            0) ;;
            2) return 0 ;;
            *) exit 1 ;;
        esac
        # Taken ATOMICALLY: the check above only reads, and two members can read "free" in
        # the same second.
        local lrc=0
        cv_lock_acquire "${target}" || lrc=$?
        if [ "${lrc}" != 0 ]; then
            if [ "${lrc}" = 1 ]; then ha_refuse_locked "${target}"; exit 1; fi
            die "Could not take the cluster's update lock in etcd (${CV_ETCD_ERR:-no answer}). Nothing was changed.
   One member at a time is what keeps the cluster's quorum, so this does not go ahead without it.
   Check the ring with  ./okyouin cluster status , then run:  $(cv_update_cmd "${target}")"
        fi
        # Freed on every exit from here on (a refusal, a failure, a kill), with the table.
        HA_TARGET="${target}"
        trap '_ha_exit_summary $?' EXIT
        cv_claim "${target}"
        ha_decide_leader
    fi

    info "Updating OkYouIn ${c_bold}${from} → ${target}${c_reset}"
    if [ "${assume_yes}" != 1 ]; then
        [ -t 0 ] || die "No terminal to confirm on. Nothing was changed. Re-run with --yes to confirm up front."
        local reply=""
        printf '%s' "Proceed with the update ${from} → ${target}? The services restart (a short outage). [y/N] "
        read -r reply || reply=""
        case "${reply}" in y|Y|yes|YES) ;; *) die "Aborted. Nothing was changed." ;; esac
    fi

    set -E
    _phase="preparing"; _state="Nothing was changed yet."
    # shellcheck disable=SC2154  # rc is assigned inside the trap
    trap 'rc=$?; printf "\n%s\n" "${c_red}✗ The update DID NOT FINISH (exit ${rc}) while ${_phase}. ${_state}${c_reset}" >&2' ERR

    # ── 2. the images: pulled or loaded, then every one present — the running stack and .env are not touched ──
    _phase="getting the ${target} images"
    local -a refs=() missing=()
    # An HA DB node may hand its last `up -d` to the finisher container, so its image
    # travels with the release's — fetched here, while nothing has changed (taranac).
    local fin_image=""
    if [ "${HA_KIND}" = db ]; then
        [ -f "${files_dir}/docker-compose.update-finisher.yml" ] || die "docker-compose.update-finisher.yml is missing in ${files_dir}. Nothing was changed.
   An HA node's update needs it (the update finisher). Use the complete ${target} bundle."
        fin_image="$(finisher_compose "${files_dir}" config --images 2>/dev/null </dev/null | head -1 || true)"
        [ -n "${fin_image}" ] || die "docker compose could not render ${files_dir}/docker-compose.update-finisher.yml. Nothing was changed."
        wanted="${wanted}"$'\n'"finisher	${fin_image}"
    fi
    mapfile -t refs < <(printf '%s\n' "${wanted}" | cut -f2 | sed '/^$/d' | sort -u)
    if [ -n "${images}" ]; then
        img_check_archive "${images}" || die "Nothing was changed."
        case "${IMG_VERIFY_NOTE}" in "checksum verified"*) ok "${images##*/}: ${IMG_VERIFY_NOTE}." ;; *) warn "${images##*/}: ${IMG_VERIFY_NOTE}." ;; esac
        trap - ERR
        # An archive of another release is refused from its manifest, before the load (N3).
        local lrc=0
        img_archive_lacks "${images}" "${refs[@]}" || lrc=$?
        if [ "${lrc}" = 1 ]; then
            img_refuse_missing archive "${images}" "${again}" "${IMG_LACKING[@]}" || true
            die "Nothing was loaded and nothing was changed."
        fi
        if [ "${HA_KIND}" = witness ]; then
            img_check_space "${images}" 256 || die "Nothing was changed.$(img_witness_hint "${images}")"
        else
            img_check_space "${images}" 1024 || die "Nothing was changed."
        fi
        img_load_archive "${images}" || die "Nothing was changed."
        mapfile -t missing < <(img_missing "${refs[@]}")
        [ ${#missing[@]} -eq 0 ] || { img_refuse_missing archive "${images}" "${again}" "${missing[@]}" || true; die "Nothing was changed except loaded images."; }
    elif [ "${SKIP_PULL:-0}" = 1 ]; then
        warn "SKIP_PULL=1 — not pulling; checking that the ${target} images are on this host."
        mapfile -t missing < <(img_missing "${refs[@]}")
        [ ${#missing[@]} -eq 0 ] || { trap - ERR; img_refuse_missing skip-pull "" "${again}" "${missing[@]}" || true; die "Nothing was changed."; }
    else
        info "Pulling the ${target} images (the running stack is not touched yet) ..."
        local pull_rc=0
        OKYOUIN_VERSION="${target}" compose_in "${files_dir}" pull || pull_rc=$?
        [ -z "${fin_image}" ] || finisher_compose "${files_dir}" pull </dev/null || pull_rc=$?
        mapfile -t missing < <(img_missing "${refs[@]}")
        if [ ${#missing[@]} -gt 0 ]; then
            trap - ERR
            img_refuse_pull_failed "${again}" "${missing[@]}" || true
            die "Pulling the ${target} images failed (above). Nothing was changed except downloaded layers."
        fi
        # The registry failed, but the release's tags are here already (loaded earlier): the same as SKIP_PULL=1.
        [ "${pull_rc}" = 0 ] || warn "The pull failed (above), but every ${target} image is already on this host — going on with those."
    fi
    trap 'rc=$?; printf "\n%s\n" "${c_red}✗ The update DID NOT FINISH (exit ${rc}) while ${_phase}. ${_state}${c_reset}" >&2' ERR
    ok "Every ${target} image is on this host (${#refs[@]})."
    [ -z "${HA_KIND}" ] || cv_beat

    # ── 3. safety backup ──
    local stamp ud
    umask "${UPDATE_UMASK}"   # the dump, the image list and ROLLBACK.txt: mode 600 (D9)
    stamp="$(date -u +%Y%m%dT%H%M%SZ)"
    ud="${dest}/.okyouin-update-${stamp}"
    ( umask 077; mkdir -p "${ud}" )
    _phase="taking the safety backup"; _state="Nothing was changed yet (${ud} holds what was saved so far)."
    cp -p "${env_file}" "${ud}/env.before"
    compose_in "${dest}" ps -a --format '{{.Service}} {{.Image}}' > "${ud}/images-before.txt" 2>/dev/null || true
    local dump="" archive_note="not taken" rb_kind=single
    [ -z "${HA_KIND}" ] || rb_kind="${HA_KIND}"
    [ "${HA_KIND}" = db ] && { [ "${HA_IS_LEADER}" = 1 ] && rb_kind=leader || rb_kind=replica; }
    if [ "${rb_kind}" = witness ]; then
        notice "HA witness: no database here — the update directory keeps .env and the files only."
    elif [ "${rb_kind}" = replica ]; then
        # A replica's database is the leader's copy: its rollback point is the leader's dump,
        # taken when the leader is updated (the schema changes only then). Never dropdb here.
        notice "HA replica: its database is the leader's copy — no dump here. The rollback point is the"
        notice "leader's dump, taken when the leader is updated (its schema changes only then)."
    elif [ "${no_backup}" = 1 ]; then
        warn "--no-backup: no safety backup and no database dump — this update leaves no rollback point."
    else
        info "Safety backup 1/2: a configuration archive (Backups list in the console) ..."
        local out
        if out="$(compose_in "${dest}" exec -T api python -m app.scripts.backup create 2>&1)"; then
            printf '%s\n' "${out}" | sed 's/^/     /'
            archive_note="$(printf '%s\n' "${out}" | sed -n 's/^Created \([^ ]*\).*/\1/p' | head -1)"
        else
            printf '%s\n' "${out}" | sed 's/^/     /'
            warn "No configuration archive (the api did not answer). The database dump below is the rollback point."
        fi
        info "Safety backup 2/2: a dump of the whole database (the rollback point) ..."
        local size free_kb
        size="$(compose_in "${dest}" exec -T postgres psql -U "${DB_USER}" -d "${DB_NAME}" -tAc 'select pg_database_size(current_database())' 2>/dev/null | tr -d '[:space:]' || true)"
        free_kb="$(df -Pk "${ud}" 2>/dev/null | awk 'NR == 2 { print $4 }')"
        if [ -n "${size}" ] && [ -n "${free_kb}" ] && [ "${size}" -gt $((free_kb * 1024)) ] 2>/dev/null; then
            die "The database is $((size / 1048576)) MiB and ${dest} has $((free_kb / 1024)) MiB free: not enough for its dump.
   Free space there and re-run. Nothing was changed except downloaded images."
        fi
        dump="${ud}/okyouin-db-${from}.dump"
        compose_in "${dest}" exec -T postgres pg_dump -U "${DB_USER}" -d "${DB_NAME}" -Fc > "${dump}" \
            && [ -s "${dump}" ] \
            || die "The database dump failed (above). Nothing was changed except downloaded images.
   Is the database running?  ./okyouin ps   (--no-backup updates without a rollback point.)"
        ok "Database dumped → ${dump} ($(du -h "${dump}" | cut -f1))"
    fi
    write_rollback "${ud}" "${from}" "${target}" "${dump}" "${src}" "${archive_note}" "${rb_kind}"
    [ -z "${HA_KIND}" ] || cv_beat

    # ── 4. bundle files, then the pin ──
    if [ -n "${src}" ]; then
        _phase="replacing the bundle files"
        _state="The previous files are being saved in ${ud}/bundle; .env still pins ${from}."
        info "Replacing the bundle files (.env, secrets/ and earlier update directories stay) ..."
        mkdir -p "${ud}/bundle"
        local entry name retired
        retired="$(retired_bundle_entries "${dest}" "${src}")"
        for entry in "${dest}"/* "${dest}"/.[!.]*; do
            [ -e "${entry}" ] || continue
            name="$(basename "${entry}")"
            is_operator_owned "${name}" && continue
            cp -a "${entry}" "${ud}/bundle/"
        done
        for entry in "${src}"/* "${src}"/.[!.]*; do
            [ -e "${entry}" ] || continue
            name="$(basename "${entry}")"
            is_operator_owned "${name}" && continue
            rm -rf "${dest:?}/${name}"
            cp -a "${entry}" "${dest}/${name}"
        done
        # The previous release's root files this one no longer ships (moved into lib/, or gone):
        # removed, so no stale copy sits beside the current one. Saved above with the rest.
        if [ -n "${retired}" ]; then
            while IFS= read -r name; do
                [ -n "${name}" ] && rm -rf "${dest:?}/${name}"
            done <<< "${retired}"
            ok "Removed the previous release's files this one no longer ships: $(printf '%s\n' "${retired}" | paste -sd' ' -) (saved in ${ud}/bundle)."
        fi
        chmod +x "${dest}/okyouin" "${dest}"/*.sh "${dest}"/lib/*.sh "${dest}"/lib/*.py 2>/dev/null || true
        ok "Bundle files are ${target} (the previous ones: ${ud}/bundle)."
    fi
    _phase="writing the version pin into .env"
    _state="The bundle files are ${target}; .env still pins ${from}. Rollback: ${ud}/ROLLBACK.txt"
    # A secret the new release needs, generated when missing (never an existing one changed).
    # Not on a witness: of its .env only the version line is written (taranac).
    # From this updater's own lib/ (the target release's under `apply`), never from ${dest}.
    if [ "${HA_KIND}" != witness ] && [ -f "${SELF_DIR}/lib/env-secrets.sh" ]; then
        # shellcheck source=lib/env-secrets.sh
        . "${SELF_DIR}/lib/env-secrets.sh"
        reconcile_env_secrets "${env_file}"
        # The dedicated host group of .env and secrets/master_key (rc4 R4-02): created when
        # missing, its gid -> .env OKYOUIN_FILES_GID (the api's group_add, applied by the
        # restart below); files an older release gave gid 999 are moved to it.
        files_group_setup "${env_file}"
        secure_env_file "${env_file}"
        secure_master_key_file "$(dirname "${env_file}")/secrets/master_key"
    fi
    write_version_pin "${env_file}" "${target}" \
        || die "Could not pin OKYOUIN_VERSION=${target} in .env (is it written as 'export OKYOUIN_VERSION=…'?).
   The ${target} images are here and the bundle files are in place; the containers were NOT restarted.
   Set  OKYOUIN_VERSION=${target}  in .env by hand, then re-run  ./okyouin update --version ${target}"
    [ "${HA_KIND}" = witness ] || report_new_env_keys "${dest}/.env.example" "${env_file}" "${ud}/bundle/.env.example"

    # ── 5. restart (HA: the cluster's slot must still be this run's) ──
    if [ -n "${HA_KIND}" ]; then
        ha_require_lock "${target}"
        if [ "${HA_KIND}" = witness ]; then
            _phase="finishing the witness"
            local wrc=0
            witness_post_update "${dest}" "${target}" || wrc=$?
            trap - ERR
            echo
            if [ "${wrc}" = 0 ]; then ok "Updated the witness ${from} → ${target}."
            else printf '%s\n' "${c_red}✗ The witness update did NOT finish: ${WITNESS_REASON}${c_reset}" >&2; fi
            notice "Rollback, if needed: ${ud}/ROLLBACK.txt"
            echo
            cv_plan "${target}" >/dev/null 2>&1 && cv_summary "${target}"
            return "${wrc}"
        fi
        _phase="bringing the bootstrap topology up to the cluster's"
        if ! ha_refresh_bootstrap "${env_file}"; then
            trap - ERR
            printf '%s\n' "  The bundle files and the pin are ${target}; the containers still run the previous version." \
                          "  Free space on this host ( df -h ${dest} ), then finish with:  ./okyouin update --version ${target}" >&2
            exit 1
        fi
        _state="The bundle files and .env are ${target}; containers may still run ${from}.
  See why:  ./okyouin ps  and  ./okyouin logs --tail 100 api
  Then re-run  ./okyouin update --version ${target}  to finish, or go back:  ${ud}/ROLLBACK.txt"
        ha_db_restart "${dest}" "${target}"
        trap - ERR
        echo
        ok "Updated OkYouIn ${from} → ${target} on this node (${HA_FINAL_STATE})."
        notice "Rollback, if this release misbehaves: ${ud}/ROLLBACK.txt"
        [ -z "${dump}" ] || notice "That directory holds a database dump: keep it while you may need it, then delete it."
        ha_db_epilogue "${target}"
        return 0
    fi

    # ── 5. restart: the api migrates the database before it starts ──
    _phase="starting the stack on ${target}"
    _state="The bundle files and .env are ${target}; the database may be migrated already.
  See why:  ./okyouin ps  and  ./okyouin logs --tail 100 api
  Then re-run  ./okyouin update  to finish, or go back:  ${ud}/ROLLBACK.txt"
    info "Restarting on ${target} (the api migrates the database first; a big one takes minutes) ..."
    compose_in "${dest}" up -d --wait --wait-timeout "${OKYOUIN_UPDATE_WAIT:-600}" --pull never --remove-orphans

    # ── 6. done is what RUNS ──
    trap - ERR
    drc=0
    stack_drift "${dest}" "${target}" || drc=$?
    case "${drc}" in
        0) ok "Every container runs the ${target} images." ;;
        1) printf '%s\n' "${c_red}✗ The update DID NOT FINISH: these containers are not on ${target}:${c_reset}" >&2
           printf '      %s\n' "${STACK_DRIFT[@]}" >&2
           printf '%s\n' "  Re-run  ./okyouin update  to complete it, or go back:  ${ud}/ROLLBACK.txt" >&2
           exit 1 ;;
        *) notice "Could not confirm what the containers run (${STACK_DRIFT[0]:-unknown}) — check with  ./okyouin ps" ;;
    esac
    echo
    ok "Updated OkYouIn ${from} → ${target}."
    notice "Rollback, if this release misbehaves: ${ud}/ROLLBACK.txt (it loses what was written since)."
    # Said only where there is one (S8b-01): --no-backup took no dump, and ROLLBACK.txt says so.
    [ -z "${dump}" ] || notice "That directory holds a database dump: keep it while you may need it, then delete it."
}

write_rollback() {  # <update dir> <from> <target> <dump or ""> <src or ""> <archive name> [single|leader|replica|witness]
    local ud="$1" from="$2" target="$3" dump="$4" src="$5" archive="$6" kind="${7:-single}"
    if [ "${kind}" != single ]; then
        write_rollback_ha "$@"
        return 0
    fi
    {
        echo "Rollback of the OkYouIn update ${from} -> ${target}, started $(date -u +%Y-%m-%dT%H:%M:%SZ)."
        echo "Bundle directory: ${BUNDLE_DIR}"
        echo
        if [ -z "${dump}" ]; then
            echo "This update ran with --no-backup: there is NO database dump to go back to. The"
            echo "database is migrated to ${target} and an older api does not start on it."
        else
        echo "It puts the database back EXACTLY as it was before the update: everything written"
        echo "since (users, settings, the journals and the audit log) is lost. Run from the bundle"
        echo "directory, in this order:"
        echo
        echo "  cd ${BUNDLE_DIR}"
        echo "  # 1. stop everything but the database"
        echo "  ./okyouin stop api web stun radius winbind"
        echo "  # 2. the database as it was (${from} schema)"
        echo "  ./okyouin exec -T postgres dropdb -U ${DB_USER} --force ${DB_NAME}"
        echo "  ./okyouin exec -T postgres createdb -U ${DB_USER} -O ${DB_USER} ${DB_NAME}"
        echo "  ./okyouin exec -T postgres pg_restore -U ${DB_USER} -d ${DB_NAME} --exit-on-error < ${dump}"
        echo "  # 3. the ${from} files and .env (.env pins OKYOUIN_VERSION=${from})"
        [ -z "${src}" ] || echo "  cp -a ${ud}/bundle/. ./"
        echo "  cp -p ${ud}/env.before .env"
        echo "  # 4. start ${from}"
        echo "  ./okyouin up -d"
        echo
        [ -n "${src}" ] || echo "(The bundle files were already ${target} before this update ran: put the ${from} bundle's files back yourself before step 4.)"
        echo "Configuration archive taken before the update: ${archive:-not taken} (./okyouin backup list)."
        fi
    } > "${ud}/ROLLBACK.txt"
}

# The ROLLBACK.txt of a cluster member. The database step exists on the LEADER's only: a
# replica's database is the leader's copy (read-only, replayed from the leader), so a dropdb
# there is never right — the leader's restore reaches every replica by streaming.
write_rollback_ha() {  # same arguments as write_rollback
    local ud="$1" from="$2" target="$3" dump="$4" src="$5" archive="$6" kind="$7" what="$7"
    [ "${kind}" != leader ] || what="node (the cluster's leader)"
    {
        echo "Rollback of the OkYouIn update ${from} -> ${target} on this ${what}, started $(date -u +%Y-%m-%dT%H:%M:%SZ)."
        echo "Bundle directory: ${BUNDLE_DIR}"
        echo
        echo "This host is a member of an HA cluster. A rollback is a rollback of the WHOLE cluster:"
        echo "every node goes back to ${from}, each with the files in its own .okyouin-update-*/ directory."
        echo
        case "${kind}" in
        witness)
            echo "This is the witness (etcd only): no database here. Run, last, after every database node:"
            echo "  cd ${BUNDLE_DIR}"
            [ -z "${src}" ] || echo "  cp -a ${ud}/bundle/. ./"
            echo "  cp -p ${ud}/env.before .env"
            echo "  ./okyouin up -d" ;;
        replica)
            echo "This node was a REPLICA when it was updated. Its database is the leader's copy, so there"
            echo "is NO database step here: never run dropdb on a replica. The database goes back on the"
            echo "leader (its ROLLBACK.txt), and reaches this node by replication."
            echo
            echo "  cd ${BUNDLE_DIR}"
            echo "  # 1. before the leader restores its dump: stop everything but the database and etcd"
            echo "  ./okyouin stop api web stun radius winbind"
            echo "  # 2. the ${from} files and .env (.env pins OKYOUIN_VERSION=${from})"
            [ -z "${src}" ] || echo "  cp -a ${ud}/bundle/. ./"
            echo "  cp -p ${ud}/env.before .env"
            echo "  # 3. once the leader's database is back: start ${from}"
            echo "  ./okyouin up -d"
            [ -n "${src}" ] || echo "(The bundle files were already ${target} before this update ran: put the ${from} bundle's files back yourself before step 3.)" ;;
        leader)
            if [ -z "${dump}" ]; then
                echo "This update ran with --no-backup: there is NO database dump to go back to. The"
                echo "database is migrated to ${target} and an older api does not start on it."
            else
            echo "This node was the cluster's LEADER when it was updated: the dump below is the cluster's"
            echo "rollback point. It puts the database back EXACTLY as it was before the update: everything"
            echo "written since (users, settings, the journals and the audit log) is lost. In this order:"
            echo
            echo "  # 1. on EVERY database node: stop everything but the database and etcd"
            echo "  ./okyouin stop api web stun radius winbind"
            echo "  # 2. on the CURRENT leader only (./okyouin cluster status says which; if it is another"
            echo "  #    node, copy ${dump} there and run these from its bundle directory):"
            echo "  cd ${BUNDLE_DIR}"
            echo "  ./okyouin exec -T postgres dropdb -U ${DB_USER} --force ${DB_NAME}"
            echo "  ./okyouin exec -T postgres createdb -U ${DB_USER} -O ${DB_USER} ${DB_NAME}"
            echo "  ./okyouin exec -T postgres pg_restore -U ${DB_USER} -d ${DB_NAME} --exit-on-error < ${dump}"
            echo "  #    the replicas receive it by streaming; never run these three on a replica"
            echo "  # 3. on every node, its own ${from} files and .env (its .okyouin-update-*/ROLLBACK.txt):"
            [ -z "${src}" ] || echo "  cp -a ${ud}/bundle/. ./"
            echo "  cp -p ${ud}/env.before .env"
            echo "  # 4. start ${from}: here, then every replica, then the witness"
            echo "  ./okyouin up -d"
            echo
            [ -n "${src}" ] || echo "(The bundle files were already ${target} before this update ran: put the ${from} bundle's files back yourself before step 4.)"
            echo "Configuration archive taken before the update: ${archive:-not taken} (./okyouin backup list)."
            fi ;;
        esac
    } > "${ud}/ROLLBACK.txt"
}

# ── A container under compose's temporary recreate name, renamed back (taranac 47cdd8965) ──
# (`<12 hex>_okyouin-db`, lib/container-names.sh.) Every `docker exec okyouin-db` below addresses
# containers by their real names, and the wrapper hands `update` over before it heals. From this
# install's lib/ when there is one. Not for `version`: it only reads.
update_heal_names() {
    [ -f "${BUNDLE_DIR}/lib/container-names.sh" ] || return 0
    # shellcheck source=lib/container-names.sh
    ( . "${BUNDLE_DIR}/lib/container-names.sh" && heal_container_names ) || true
}

# ── `update --from B`: the INCOMING bundle's updater parses the command (S8c-01) ──
# The installed updater knows only the options of its own release: one the new release
# introduces (--reinstall-same came that way) was refused as "unknown option" before the new
# updater could see it. So before parsing anything, this hands the WHOLE command line to B's
# okyouin-update.sh — the one that will apply the release anyway — when it differs from this
# file. OKYOUIN_UPDATE_HANDED_OVER stops a second hand-over; nothing is changed before it.
update_handover() {  # "$@" = the update arguments
    [ -z "${OKYOUIN_UPDATE_HANDED_OVER:-}" ] || return 0
    local from="" a prev=""
    for a in "$@"; do
        case "${prev}" in --from) from="${a}" ;; esac
        case "${a}" in --from=*) from="${a#--from=}" ;; esac
        prev="${a}"
    done
    [ -n "${from}" ] || return 0
    case "${from}" in /*) ;; *) from="${OKYOUIN_CALLER_PWD:-${PWD}}/${from}" ;; esac
    local dir="" tmp=""
    if [ -d "${from}" ]; then
        dir="${from}"
    elif [ -f "${from}" ] && command -v tar >/dev/null 2>&1; then
        tmp="$(mktemp -d)" || return 0
        if tar -xf "${from}" -C "${tmp}" 2>/dev/null; then
            if [ -f "${tmp}/okyouin-update.sh" ]; then dir="${tmp}"
            else
                local -a tops=("${tmp}"/*/okyouin-update.sh)
                [ ${#tops[@]} -eq 1 ] && [ -f "${tops[0]}" ] && dir="$(dirname "${tops[0]}")"
            fi
        fi
    fi
    # Anything unreadable is left to cmd_update, which says what is wrong with B. B's updater
    # runs from B's own directory (it sources its lib/ beside it).
    if [ -z "${dir}" ] || [ ! -f "${dir}/okyouin-update.sh" ] || cmp -s "${dir}/okyouin-update.sh" "${SELF}"; then
        [ -z "${tmp}" ] || rm -rf "${tmp}"
        return 0
    fi
    printf '%s\n' "Using the updater of the incoming bundle ($(bundle_version "${dir}")): it knows that release's options." >&2
    local rc=0
    OKYOUIN_UPDATE_HANDED_OVER=1 OKYOUIN_BUNDLE_DIR="${BUNDLE_DIR}" bash "${dir}/okyouin-update.sh" update "$@" || rc=$?
    [ -z "${tmp}" ] || rm -rf "${tmp}"
    exit "${rc}"
}

case "${1:-}" in
    version|check) cmd_version ;;
    update)        shift; update_handover "$@"; update_heal_names; cmd_update "$@" ;;
    apply)         shift; cmd_apply "$@" ;;   # internal: the target release's updater
    *) die "usage: okyouin-update.sh {version | update [--check] [--from <bundle>] [--version X] [--images <archive>] [--yes] [--no-backup]}" ;;
esac
