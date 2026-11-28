#!/usr/bin/env bash
# ============================================================================
# env-secrets.sh — the generated secrets of an OkYouIn installation: their
# generators, the registry of the ones a re-run may backfill, and the file
# permissions. Sourced by install.sh (and later by the update path); never run.
#
# Port of taranac deploy/dist/env-secrets.sh. Existing values are NEVER touched: a new MASTER_KEY
# cannot open a single secret already sealed in the database, and a new
# POSTGRES_PASSWORD does not change the password of an initialised database.
#
# What install.sh generates on a first run, and where it lives:
#   secrets/master_key       MASTER_KEY — Fernet key sealing every secret in the DB
#                            (LDAP bind passwords, RADIUS secrets, TOTP seeds, TLS
#                            and OIDC/SAML keys, …) and every backup archive.
#   .env POSTGRES_PASSWORD   the okyouin database role (initdb reads it once)
#   .env SECRET_KEY          HS256 signing key of console tokens; also the STUN
#                            ICE passwords. >= 32 chars (app.core.tokens).
#   .env RADIUS_INTERNAL_TOKEN  radius container -> api /internal/radius/render
#   .env INITIAL_ADMIN_PASSWORD the first administrator's password (must be changed
#                            at first login; ignored once an administrators group exists)
#   .env POSTGRES_REPLICATION_PASSWORD  the replicator role (created at first init by
#                            postgres-initdb/05-replication.sh); inert until HA (B-092)
#   .env PATRONI_REST_PASSWORD  Basic auth of Patroni's REST API on an HA node; inert on a
#                            single node, which runs no Patroni. CLUSTER-WIDE (derived below)
# ============================================================================

# ── Generators (guarded: never clobber a caller's definition) ───────────────
# Hex: URL-safe, so it can sit inside DATABASE_URL unquoted.
type gen_hex >/dev/null 2>&1 || gen_hex() { openssl rand -hex "${1:-32}"; }
# Fernet key: urlsafe base64 of 32 random bytes (= Fernet.generate_key()).
type gen_fernet >/dev/null 2>&1 || gen_fernet() { openssl rand -base64 32 | tr '+/' '-_'; }
# A password that satisfies every composition rule OkYouIn can be set to
# (upper, lower, digit, special; 20 characters: 16 random + "Aa1!", as taranac's).
type gen_password >/dev/null 2>&1 || gen_password() { printf '%sAa1!' "$(openssl rand -base64 24 | tr -d '/+=' | cut -c1-16)"; }

# ── Secrets that must be IDENTICAL on every node of a cluster (B-092) ────────
# A drawn value is right for a node-local secret and WRONG for a cluster-wide one:
# two nodes with their own PATRONI_REST_PASSWORD answer each other's /switchover,
# /failover and /restart with a quiet 401, and the node looks healthy right up to the
# failover that needs it. So a cluster-wide secret that has to be BACKFILLED is
# derived: an HMAC-SHA256 over the master key, which every node of a cluster shares
# by construction. Same key + same label = the same value on every node, with no
# coordination. The label keeps it independent of any other value derived this way,
# and the master key is not weakened (SHA-256 does not run backwards).
# Computed only when the key is ABSENT from .env (the reconciler's rule): an
# existing value is never recomputed. Port of taranac's derive_cluster_secret; the
# master key is read from secrets/master_key beside .env (OkYouIn keeps it there,
# not in .env).
derive_cluster_secret() {  # <label> [hex-chars] → deterministic per master key
    local label="$1" width="${2:-48}" kek="" key_file=""
    # $env_file is the reconciler's local, visible here by bash's dynamic scope —
    # deliberate, so the registry below stays one line per secret.
    if [ -n "${env_file:-}" ]; then
        key_file="$(dirname "${env_file}")/secrets/master_key"
        [ -r "${key_file}" ] && kek="$(tr -d '\r\n' < "${key_file}")"
    fi
    # No master key yet = no installation yet (install.sh's first run reconciles .env
    # before it writes the key): a random value is then both safe (no cluster to
    # disagree with) and correct (the join hands a joining node the cluster's value).
    [ -n "${kek}" ] || { gen_hex $((width / 2)); return 0; }
    printf '%s' "okyouin:${label}" \
        | openssl dgst -sha256 -mac HMAC -macopt "key:${kek}" -r 2>/dev/null \
        | cut -c1-"${width}"
}

# A Fernet key: 44 characters of urlsafe base64 that decode to exactly 32 bytes.
is_fernet_key() {
    local k="$1" n
    printf '%s' "$k" | grep -Eq '^[A-Za-z0-9_-]{43}=$' || return 1
    n="$(printf '%s' "$k" | tr -- '-_' '+/' | openssl base64 -d -A 2>/dev/null | wc -c | tr -d ' ')"
    [ "$n" = "32" ]
}

_env_secret_value() {  # <env-file> <key> → raw value, or empty
    [ -n "${1:-}" ] && [ -f "$1" ] || return 0
    grep -aE "^[[:space:]]*(export[[:space:]]+)?$2=" "$1" 2>/dev/null \
        | tail -1 | sed -E 's/^[^=]*=//' | tr -d '"'"'"'\r'
}

# ── Secrets a re-run may add when they are missing ───────────────────────────
# One line per secret:  KEY:generator-command. Only secrets whose regeneration
# loses nothing belong here: both sides read the value from .env at their next
# start. POSTGRES_PASSWORD, SECRET_KEY and the master key do NOT: they are
# written on the first run only, and a missing one is a refusal (install.sh).
MANAGED_SECRETS=(
    # radius container <-> api /internal/radius/render (both read it from .env).
    "RADIUS_INTERNAL_TOKEN:gen_hex 32"
    # The replicator role's password (B-092). Generated even on a single node, so a later
    # convert to HA already has a strong one. Backfilling it loses nothing: an install
    # whose .env never had it has no replicator role yet (05-replication.sh creates the
    # role only with a password), and the convert step creates or re-keys the role from
    # .env. Node-drawn: a joining node takes the cluster's value over the join channel.
    "POSTGRES_REPLICATION_PASSWORD:gen_hex 24"
    # Patroni's REST API credential (B-092): the HA database image REFUSES to start
    # without it. Generated even on a single node (inert there) so a convert has it, and
    # derived so that a node of a cluster whose .env lost the line gets the cluster's
    # value back instead of a new one that 401s.
    "PATRONI_REST_PASSWORD:derive_cluster_secret patroni-rest-api 48"
)

# reconcile_env_secrets <env-file>
# Append every managed secret that is absent from <env-file>. Idempotent and
# forward-only: a key already present (any form) is left exactly as it is.
reconcile_env_secrets() {
    local env_file="$1" entry key gen value
    [ -f "$env_file" ] || return 0
    for entry in "${MANAGED_SECRETS[@]}"; do
        key="${entry%%:*}"
        gen="${entry#*:}"
        if grep -qE "^[[:space:]]*(export[[:space:]]+)?${key}=[^[:space:]]" "$env_file"; then
            continue
        fi
        value="$($gen)"
        [ -n "$value" ] || continue
        if grep -qE "^[[:space:]]*(export[[:space:]]+)?${key}=" "$env_file"; then
            # Present but empty: fill that line rather than add a second one.
            sed -i -E "s|^([[:space:]]*(export[[:space:]]+)?${key}=).*$|\\1${value}|" "$env_file"
        else
            printf '%s=%s\n' "$key" "$value" >> "$env_file"
        fi
        if type ok >/dev/null 2>&1; then ok "Added ${key} to .env (generated)"; else echo "Added ${key} to .env (generated)"; fi
    done
    return 0
}

# ── Permissions ──────────────────────────────────────────────────────────────
# .env is read by docker compose (the operator) and by the api (uid/gid 999 inside its
# container): every backup carries it inside its encrypted payload (owner decision,
# taranac's env/env; docker-compose.yml mounts ./.env read-only at /app/host/env). So:
# the files group, mode 0640. Without the privilege to change the group it stays 0600 —
# never wider (the bundle directory is not 0700, unlike secrets/) — and the backups
# go on without it (alert "Backup without the host's .env") until it is given the group.
#
# The files group (rc4 R4-02, owner decision): a DEDICATED host group, `okyouin`, never the
# raw gid 999 — on Ubuntu that is `systemd-journal`, an unrelated system group. Created
# when missing (`groupadd -r`: the system picks a free gid; 999 is not assumed free),
# reused when present. Its gid goes into .env as OKYOUIN_FILES_GID, and the api container
# gets it as a supplementary group (docker-compose.yml `group_add`), so it reads .env and
# secrets/master_key through it; inside the container the api is still uid/gid 999.
# An `okyouin` group that is a login user's own (primary) group — the appliance's
# `okyouin` user has one — is not dedicated: `okyouin-files` is used instead.
# Without the privilege to create the group (no root, no sudo): the legacy gid 999 (the
# api's own gid, readable without group_add), said with how to fix it.
OKYOUIN_LEGACY_GID=999          # keep in sync with backend/Dockerfile (groupadd -r -g 999 okyouin)
OKYOUIN_CONTAINER_GID="${OKYOUIN_LEGACY_GID}"   # the files gid; files_group_setup resolves it
OKYOUIN_FILES_GROUP=""          # its host name once resolved; empty = the legacy gid 999
OKYOUIN_FILES_GROUP_PREFERRED="${OKYOUIN_FILES_GROUP_PREFERRED:-okyouin}"
OKYOUIN_FILES_GROUP_ALT="${OKYOUIN_FILES_GROUP_ALT:-okyouin-files}"

# The group's gid, or empty when this host has no such group.
_group_gid() { { getent group "$1" 2>/dev/null || true; } | head -1 | cut -d: -f3; }
# 0 when some login user has <gid> as its primary group (a user-private group: not dedicated).
_gid_is_primary_of_user() { getent passwd 2>/dev/null | awk -F: -v g="$1" '$4 == g { f = 1 } END { exit !f }'; }

# The name to use: `okyouin` unless that is a user's own group, then `okyouin-files`.
files_group_name() {
    local g
    g="$(_group_gid "${OKYOUIN_FILES_GROUP_PREFERRED}")"
    if [ -n "$g" ] && _gid_is_primary_of_user "$g"; then echo "${OKYOUIN_FILES_GROUP_ALT}"; else echo "${OKYOUIN_FILES_GROUP_PREFERRED}"; fi
}

# How THIS run can create a system group: root | sudo-n | sudo-ask | none (asks nothing).
_group_create_way() {
    [ "$(id -u)" = "0" ] && { echo root; return 0; }
    if [ "${OKYOUIN_NO_SUDO:-0}" != "1" ] && command -v sudo >/dev/null 2>&1; then
        sudo -n true 2>/dev/null && { echo sudo-n; return 0; }
        [ -t 0 ] && { echo sudo-ask; return 0; }
    fi
    echo none
}

# The group as words for the messages: "okyouin (gid 988)", or the bare legacy gid.
_files_group_label() {
    if [ -n "${OKYOUIN_FILES_GROUP}" ]; then printf '%s (gid %s)' "${OKYOUIN_FILES_GROUP}" "${OKYOUIN_CONTAINER_GID}"
    else printf '%s' "${OKYOUIN_CONTAINER_GID}"; fi
}

# resolve_files_group — sets OKYOUIN_CONTAINER_GID / OKYOUIN_FILES_GROUP; creates the group
# when missing (not in a dry run, OKYOUIN_DRY_RUN=1: says what a real run does). 0 always.
resolve_files_group() {
    local name gid way
    name="$(files_group_name)"
    gid="$(_group_gid "$name")"
    if [ -z "$gid" ]; then
        way="$(_group_create_way)"
        if [ "${OKYOUIN_DRY_RUN:-0}" = "1" ]; then
            if [ "$way" = none ]; then
                type warn >/dev/null 2>&1 && warn "(dry run) the host group '${name}' does not exist and a real run cannot create it (no root, no sudo): the files would keep the legacy gid ${OKYOUIN_LEGACY_GID}. Run as root, or from a terminal where sudo may ask for your password."
            else
                type ok >/dev/null 2>&1 && ok "(dry run) a real run creates the host group '${name}' (a free system gid) for the files the containers read."
            fi
            OKYOUIN_FILES_GROUP=""; OKYOUIN_CONTAINER_GID="${OKYOUIN_LEGACY_GID}"
            return 0
        fi
        case "$way" in
            root)     groupadd -r "$name" >/dev/null 2>&1 || true ;;
            sudo-n)   sudo -n groupadd -r "$name" >/dev/null 2>&1 || true ;;
            sudo-ask)
                type info >/dev/null 2>&1 && info "The files the containers read get a host group of their own, '${name}' — sudo is needed once, for: groupadd -r ${name}"
                sudo groupadd -r "$name" || true ;;
        esac
        gid="$(_group_gid "$name")"
        if [ -z "$gid" ]; then
            OKYOUIN_FILES_GROUP=""; OKYOUIN_CONTAINER_GID="${OKYOUIN_LEGACY_GID}"
            type warn >/dev/null 2>&1 && warn "the host group '${name}' could not be created ($( [ "$way" = none ] && echo 'no root, no password-less sudo, no terminal for sudo' || echo 'groupadd did not succeed')).
   ${OKYOUIN_FILES_WHAT:-.env and secrets/master_key} keep the legacy gid ${OKYOUIN_LEGACY_GID} (the api's own; on this host: $({ getent group "${OKYOUIN_LEGACY_GID}" 2>/dev/null || true; } | cut -d: -f1 | grep . || echo 'no group')).
   Why it matters: gid ${OKYOUIN_LEGACY_GID} may be an unrelated system group here, whose members could read them.
   Fix:  sudo groupadd -r ${name}   then run  ${OKYOUIN_FILES_RERUN:-./install.sh --no-start}  again (it moves the files to it)."
            return 0
        fi
        type ok >/dev/null 2>&1 && ok "created the host group '${name}' (gid ${gid}) for the files the containers read."
    fi
    OKYOUIN_FILES_GROUP="$name"; OKYOUIN_CONTAINER_GID="$gid"
    return 0
}

# record_files_gid <env-file> — OKYOUIN_FILES_GID=<the resolved gid> in .env (the compose
# group_add reads it). Untouched when it already says so. Before secure_env_file: an edit
# by a non-member may drop the file's group, which secure_env_file then puts back.
record_files_gid() {
    local env_file="$1" cur
    [ -f "$env_file" ] || return 0
    cur="$(_env_secret_value "$env_file" OKYOUIN_FILES_GID || true)"
    [ "$cur" = "$OKYOUIN_CONTAINER_GID" ] && return 0
    if grep -qE "^[[:space:]]*(export[[:space:]]+)?OKYOUIN_FILES_GID=" "$env_file"; then
        sed -i -E "s|^([[:space:]]*(export[[:space:]]+)?OKYOUIN_FILES_GID=).*$|\\1${OKYOUIN_CONTAINER_GID}|" "$env_file"
    else
        printf '%s=%s\n' OKYOUIN_FILES_GID "$OKYOUIN_CONTAINER_GID" >> "$env_file"
    fi
    type ok >/dev/null 2>&1 && ok "OKYOUIN_FILES_GID=${OKYOUIN_CONTAINER_GID} in .env (the api container gets group $(_files_group_label))."
    return 0
}

# files_group_setup <env-file> — resolve (create when missing) + record. The one call for
# install.sh, the update and ha-join, before secure_env_file / secure_master_key_file.
files_group_setup() {
    resolve_files_group
    [ "${OKYOUIN_DRY_RUN:-0}" = "1" ] || record_files_gid "$1"
    return 0
}

secure_env_file() {  # <env-file> [<file the real run will secure>]
    local env_file="$1" shown="${2:-$1}" mode group way
    [ -f "$env_file" ] || return 0
    mode="$(stat -c %a "$env_file" 2>/dev/null)"; group="$(stat -c %g "$env_file" 2>/dev/null)"
    if [ "$group" = "$OKYOUIN_CONTAINER_GID" ] && [ "$mode" = "640" ]; then return 0; fi
    if [ "$group" = "$OKYOUIN_CONTAINER_GID" ]; then
        if [ "${OKYOUIN_DRY_RUN:-0}" = "1" ]; then
            type ok >/dev/null 2>&1 && ok "(dry run) .env: a real run sets mode 640 (group $(_files_group_label): the api reads it for the backups)."
            return 0
        fi
        chmod 640 "$env_file" 2>/dev/null \
            && { type ok >/dev/null 2>&1 && ok ".env: mode 640, group $(_files_group_label) (the api reads it for the backups)."; return 0; }
    else
        way="$(_container_chgrp_way)"
        if [ "${OKYOUIN_DRY_RUN:-0}" = "1" ]; then
            if [ "$way" = "none" ]; then
                type warn >/dev/null 2>&1 && warn "(dry run) .env: a real run cannot give it group $(_files_group_label) $(_container_chgrp_way_words "$way"):
   it would stay mode 600 and the backups would not carry it. Run ./install.sh as root, or from a terminal where sudo may ask for your password."
            else
                type ok >/dev/null 2>&1 && ok "(dry run) .env: a real run gives it group $(_files_group_label) $(_container_chgrp_way_words "$way"), mode 640 (the api reads it for the backups)."
            fi
            return 0
        fi
        if [ "$way" != "none" ] && _container_chgrp "$env_file" "$way"; then
            chmod 640 "$env_file"
            type ok >/dev/null 2>&1 && ok ".env: mode 640, group $(_files_group_label) (the api reads it for the backups)."
            return 0
        fi
        _legacy_keep "$env_file" "$shown" .env && return 0
    fi
    [ "$mode" = "600" ] || chmod 600 "$env_file" 2>/dev/null \
        || { type warn >/dev/null 2>&1 && warn ".env could not be set to mode 600 (owner: $(stat -c %U "$env_file" 2>/dev/null)). Run:  sudo chmod 600 '${shown}'"; return 0; }
    if type warn >/dev/null 2>&1; then
        local why="it needs root, password-less sudo, or a terminal to ask for a sudo password on"
        [ "${way:-}" = "sudo-ask" ] && why="sudo did not succeed"
        warn ".env could not be given to group $(_files_group_label) (${why}). It stays mode 600, so the
   api cannot read it and the backups go on WITHOUT .env (alert 'Backup without the host's .env').
   To include it, either run  ./install.sh --no-start  again from a terminal (it asks for sudo once), or:
      sudo chgrp ${OKYOUIN_CONTAINER_GID} '${shown}' && sudo chmod 640 '${shown}'"
    fi
    return 0
}

# _legacy_keep <file> <shown> <what> — a file still on the legacy gid 999 that this run could
# not move to the dedicated group: left readable to the api (its own gid 999 inside the
# container), mode 640, never narrowed — with what/why/how. 1 = not that case.
_legacy_keep() {
    local f="$1" shown="$2" what="$3"
    [ -n "${OKYOUIN_FILES_GROUP}" ] && [ "$(stat -c %g "$f" 2>/dev/null)" = "${OKYOUIN_LEGACY_GID}" ] || return 1
    chmod 640 "$f" 2>/dev/null || true
    type warn >/dev/null 2>&1 && warn "${what} stays on the legacy gid ${OKYOUIN_LEGACY_GID} (the api still reads it): this run could not move it to group $(_files_group_label) (no root, no password-less sudo, no terminal for sudo).
   Why: on this host gid ${OKYOUIN_LEGACY_GID} is $({ getent group "${OKYOUIN_LEGACY_GID}" 2>/dev/null || true; } | cut -d: -f1 | sed "s/.*/'&'/" | grep . || echo 'no group'), not OkYouIn's. Fix:  sudo chgrp ${OKYOUIN_CONTAINER_GID} '${shown}'   (or re-run from a terminal)"
    return 0
}

# How THIS run can give a file group 999 — the privilege ladder of taranac: plain
# chgrp (root, or a member of that group), sudo -n (NOPASSWD), then one interactive
# sudo with a TTY. One word: root | member | sudo-n | sudo-ask | none. Asks nothing:
# a dry run reports it, a real run then does exactly that (D7: both say the same).
# OKYOUIN_NO_SUDO=1 (the stub tests only) takes sudo off the ladder.
_container_chgrp_way() {
    [ "$(id -u)" = "0" ] && { echo root; return 0; }
    id -G 2>/dev/null | tr ' ' '\n' | grep -qx "$OKYOUIN_CONTAINER_GID" && { echo member; return 0; }
    if [ "${OKYOUIN_NO_SUDO:-0}" != "1" ] && command -v sudo >/dev/null 2>&1; then
        sudo -n true 2>/dev/null && { echo sudo-n; return 0; }
    fi
    # A caller that has the release's api image on this host (ha-join.sh) names it in
    # OKYOUIN_CHGRP_IMAGE: a one-off root container on the bind-mounted directory does it,
    # without a password and without a terminal (S8-07: a scripted join).
    if [ -n "${OKYOUIN_CHGRP_IMAGE:-}" ] && command -v docker >/dev/null 2>&1 \
            && docker image inspect "${OKYOUIN_CHGRP_IMAGE}" >/dev/null 2>&1; then
        echo docker; return 0
    fi
    if [ "${OKYOUIN_NO_SUDO:-0}" != "1" ] && command -v sudo >/dev/null 2>&1; then
        [ -t 0 ] && { echo sudo-ask; return 0; }
    fi
    echo none
}

# The way, in words (for "a real run gives it group 999 <…>").
_container_chgrp_way_words() {
    case "$1" in
        root)     echo "as root" ;;
        member)   echo "as a member of group $(_files_group_label)" ;;
        sudo-n)   echo "with sudo (no password needed here)" ;;
        sudo-ask) echo "with sudo, asking your password once" ;;
        docker)   echo "through a one-off container of the api image (Docker)" ;;
        *)        echo "not at all: no root, no password-less sudo, and no terminal to ask for a sudo password on" ;;
    esac
}

# _container_chgrp <path> <way> — do it that way. 1 = could not.
_container_chgrp() {
    local path="$1" way="$2"
    case "$way" in
        root|member) chgrp "$OKYOUIN_CONTAINER_GID" "$path" 2>/dev/null ;;
        sudo-n)      sudo -n chgrp "$OKYOUIN_CONTAINER_GID" "$path" 2>/dev/null ;;
        sudo-ask)
            type info >/dev/null 2>&1 && info "The api container (group $(_files_group_label)) must read ${path##*/} — sudo is needed once, for: chgrp ${OKYOUIN_CONTAINER_GID} '${path}'"
            sudo chgrp "$OKYOUIN_CONTAINER_GID" "$path" ;;
        docker)
            docker run --rm --network none --user 0 -v "$(dirname "$path"):/s" --entrypoint sh "${OKYOUIN_CHGRP_IMAGE}" \
                -c 'chgrp "$1" "/s/$2"' sh "$OKYOUIN_CONTAINER_GID" "$(basename "$path")" >/dev/null 2>&1 \
                && [ "$(stat -c %g "$path" 2>/dev/null)" = "$OKYOUIN_CONTAINER_GID" ] ;;
        *) return 1 ;;
    esac
}

# What the files group is on THIS host. The dedicated group: OkYouIn's own. The legacy gid
# 999: the api container's group inside the container, but on the host it may be another
# group (systemd-journal on Ubuntu, …). Said, not hidden (D3): its members still cannot
# reach the key, because secrets/ is mode 700 and the operator's.
_container_gid_note() {
    local name
    if [ -n "${OKYOUIN_FILES_GROUP}" ]; then
        printf "group %s — a host group of OkYouIn's own; the api container gets it as a supplementary group (OKYOUIN_FILES_GID in .env)" "$(_files_group_label)"
        return 0
    fi
    name="$(getent group "$OKYOUIN_CONTAINER_GID" 2>/dev/null | cut -d: -f1)"
    if [ -n "$name" ]; then
        printf "group %s — the api container's group; on this host gid %s is the group '%s', whose members cannot reach the key either: secrets/ is mode 700, yours alone" \
            "$OKYOUIN_CONTAINER_GID" "$OKYOUIN_CONTAINER_GID" "$name"
    else
        printf "group %s — the api container's group (no group of this host has that gid)" "$OKYOUIN_CONTAINER_GID"
    fi
}

# secure_secret_dir <dir> — the secrets/ directory: 0700, the operator's. A file
# secret is bind-mounted by its own path, so the container never needs to
# traverse this directory, and no other host user can.
secure_secret_dir() {
    local dir="$1"
    [ -d "$dir" ] || return 0
    [ "$(stat -c %a "$dir" 2>/dev/null)" = "700" ] && return 0
    chmod 700 "$dir" 2>/dev/null \
        || { type warn >/dev/null 2>&1 && warn "${dir} could not be set to mode 700. Run:  sudo chmod 700 '${dir}'"; }
    return 0
}

# secure_master_key_file <file> [<file the real run will secure>] — the api (uid/gid
# 999) must read it through the bind mount, which keeps the host file's owner and mode.
# Preferred: group 999, mode 0640. Without the privilege to change the group: mode 0644,
# which inside the 0700 secrets/ directory is still unreadable to every other host user.
# Silent when the file is already right. Every run that finds it otherwise tries again
# (a re-run of ./install.sh is the documented repair) and says what it did; nothing is
# ever left as it was without a word (D5).
# OKYOUIN_DRY_RUN=1 (set by install.sh --dry-run): changes nothing, says what a real run
# would do — by the same ladder, so the two agree (D7).
secure_master_key_file() {
    local f="$1" shown="${2:-$1}" mode group way
    [ -f "$f" ] || return 0
    mode="$(stat -c %a "$f" 2>/dev/null)"; group="$(stat -c %g "$f" 2>/dev/null)"
    if [ "$group" = "$OKYOUIN_CONTAINER_GID" ] && [ "$mode" = "640" ]; then return 0; fi
    if [ "$group" = "$OKYOUIN_CONTAINER_GID" ]; then
        # Already the group: the mode alone, which the owner may always set.
        if [ "${OKYOUIN_DRY_RUN:-0}" = "1" ]; then
            type ok >/dev/null 2>&1 && ok "(dry run) secrets/master_key: a real run sets mode 640 ($(_container_gid_note))."
            return 0
        fi
        chmod 640 "$f"
        type ok >/dev/null 2>&1 && ok "secrets/master_key: mode 640, $(_container_gid_note)."
        return 0
    fi
    way="$(_container_chgrp_way)"
    if [ "${OKYOUIN_DRY_RUN:-0}" = "1" ]; then
        if [ "$way" = "none" ]; then
            type warn >/dev/null 2>&1 && warn "(dry run) secrets/master_key: a real run can give it group $(_files_group_label) $(_container_chgrp_way_words "$way"),
   so it would be mode 644 (readable by the api container; on this host only through secrets/, mode 700, yours).
   For 640 instead, run ./install.sh as root, or from a terminal where sudo may ask for your password."
        else
            # The host's own name for that gid, as the real run says it (N5).
            type ok >/dev/null 2>&1 && ok "(dry run) secrets/master_key: a real run gives it group $(_files_group_label) $(_container_chgrp_way_words "$way"), mode 640: $(_container_gid_note)."
        fi
        return 0
    fi
    if [ "$way" != "none" ] && _container_chgrp "$f" "$way"; then
        chmod 640 "$f"
        type ok >/dev/null 2>&1 && ok "secrets/master_key: mode 640, $(_container_gid_note)."
        return 0
    fi
    _legacy_keep "$f" "$shown" secrets/master_key && return 0
    chmod 644 "$f"
    if type warn >/dev/null 2>&1; then
        local why="it needs root, password-less sudo, or a terminal to ask for a sudo password on"
        [ "$way" = "sudo-ask" ] && why="sudo did not succeed"
        warn "secrets/master_key could not be given to group $(_files_group_label) (${why}). It is mode 644:
   readable by the api container and, on this host, only through secrets/ (mode 700, yours).
   To tighten it, either run  ./install.sh --no-start  again from a terminal (it asks for sudo once), or:
      sudo chgrp ${OKYOUIN_CONTAINER_GID} '${shown}' && sudo chmod 640 '${shown}'"
    fi
    return 0
}
