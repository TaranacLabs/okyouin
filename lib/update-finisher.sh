#!/bin/sh
# =============================================================================
# update-finisher.sh — the last step of an HA DB node's update (B-092 HA-17), run inside
# the okyouin-update-finisher container (docker-compose.update-finisher.yml), never by
# hand. Port of taranac deploy/dist/update-finisher.sh (develop 522f14470).
#
#   update-finisher.sh <bundle dir> <version>
#   env: FINISHER_KEY     this node's etcd record key (/okyouin/update/members/<ETCD_NAME>)
#        FINISHER_RECORD  the record's fixed fields (version=…;role=…;node=…;address=…;override=…)
#        FINISHER_ETCD    the local etcd container to write through
#
# POSIX sh, not bash: the docker:*-cli image is Alpine (busybox sh). So this file does only
# what has to happen AFTER the api is healthy, and nothing the bash updater already did
# (pull, pin, recreate, the image check). Its record format must match
# cluster-versions.sh (cv_record_value).
#
# The container's restart policy is unless-stopped, so EVERY exit means "run me again" (a
# reboot, an etcd write that did not land) and the only way out is finish() — removing its
# own container (taranac measured: on-failure does not come back after a reboot).
# =============================================================================
set -u

D="${1:?usage: update-finisher.sh <bundle dir> <version>}"
V="${2:?usage: update-finisher.sh <bundle dir> <version>}"
LOG="${D}/.okyouin-update.log"
STARTED="${D}/.okyouin-update-finisher.started"
POLL="${FINISHER_POLL_S:-15}"
CEILING="${FINISHER_CEILING_S:-86400}"
HB_EVERY="${FINISHER_HB_S:-60}"
ETCD="${FINISHER_ETCD:-okyouin-etcd}"
SELF=okyouin-update-finisher

# `docker stop` (and so a reboot) sends TERM. PID 1 ignores it without a handler; exit
# non-zero so the log reads as an interruption, not a finish.
trap 'exit 143' TERM INT

now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }
now() { date -u +%s; }
say() { printf '%s finisher[%s]: %s\n' "$(now_iso)" "${V}" "$*" | tee -a "${LOG}"; }

# The first start for this version, carried over restarts so the ceiling is real.
START="$(awk -v v="${V}" '$2 == v { print $1 }' "${STARTED}" 2>/dev/null)"
[ -n "${START}" ] || { START="$(now)"; printf '%s %s\n' "${START}" "${V}" > "${STARTED}"; }

put() {  # <state> [reason]
    val="${FINISHER_RECORD};state=$1;at=$(now_iso);hb=$(now_iso)"
    [ -n "${2:-}" ] && val="${val};reason=$(printf '%s' "$2" | tr ';' ',')"
    i=0
    while [ "${i}" -lt 3 ]; do
        docker exec "${ETCD}" etcdctl --command-timeout=5s put "${FINISHER_KEY}" "${val}" >/dev/null 2>&1 && return 0
        i=$((i + 1)); sleep 5
    done
    return 1
}

compose() {
    # Always with the HA overlay: this finisher exists only on an HA DB node, and it stands
    # down before any call here if .env says otherwise. Never `up -d` on the base file alone
    # (a second writable Postgres on the Patroni data directory).
    OKYOUIN_VERSION="${V}" docker compose --env-file "${D}/.env" --project-directory "${D}" \
        -f "${D}/docker-compose.yml" -f "${D}/docker-compose.ha.yml" "$@"
}

# ── Still mine to finish? ────────────────────────────────────────────────────
# The operator may have rolled the node back (the files and .env from its
# .okyouin-update-*/, `./okyouin up -d`), detached it or deconverted it since. Each leaves
# its mark in the bundle's VERSION and in the pin and HA marker in .env — and an `up -d` on
# ${V} after any of them would undo the operator's work. So both are read again before every
# write, and a mismatch ends this WITHOUT touching etcd.
env_of() {  # <key> → its value in ${D}/.env, quotes and trailing blanks stripped
    sed -n "s/^[[:space:]]*\(export[[:space:]]\{1,\}\)\{0,1\}$1[[:space:]]*=[[:space:]]*//p" "${D}/.env" 2>/dev/null \
        | tail -1 | sed -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/"
}
superseded_why() {  # → prints why this run is no longer the finisher's, or nothing
    pin="$(env_of OKYOUIN_VERSION)"
    bundle="$(head -1 "${D}/VERSION" 2>/dev/null | tr -d '[:space:]')"
    if [ ! -f "${D}/.env" ]; then echo "${D}/.env is gone"; return; fi
    if [ "$(env_of OKYOUIN_HA)" != 1 ]; then
        echo "this node is no longer configured for HA (no OKYOUIN_HA=1 in .env — detached or deconverted)"; return
    fi
    [ "${pin}" = "${V}" ] || { echo "the pin in .env is now OKYOUIN_VERSION=${pin:-<unset>}, not ${V} (rolled back or re-updated)"; return; }
    [ "${bundle}" = "${V}" ] || { echo "the bundle files are now ${bundle:-<no VERSION>}, not ${V} (restored from the update directory?)"; return; }
}
stand_down_if_superseded() {
    why="$(superseded_why)"
    [ -n "${why}" ] || return 0
    say "SUPERSEDED: ${why}. Not starting anything and not writing to etcd — this node is the operator's now. See it with  ./okyouin ps  and the cluster with  ./okyouin cluster status"
    finish
}

finish() {  # the only exit 0
    rm -f "${STARTED}"
    docker rm -f "${SELF}" >/dev/null 2>&1
    exit 0
}

give_up() {  # <reason with its cure>
    stand_down_if_superseded
    say "GAVE UP: $1"
    put failed "$1" || say "could not record state=failed in etcd either"
    finish
}

say "waiting for okyouin-api to be healthy (then: start what is not running, check, record state=updated)"
last_hb=0
while :; do
    stand_down_if_superseded
    h="$(docker inspect --format '{{.State.Health.Status}}' okyouin-api 2>/dev/null)"
    [ "${h}" = "healthy" ] && break
    if [ $(( $(now) - START )) -ge "${CEILING}" ]; then
        give_up "the api on this node was not healthy ${CEILING}s after the update (last: ${h:-no container}). Cure: ./okyouin logs --tail 100 api on this node, fix what it says, then ./okyouin update --version ${V} on this node"
    fi
    if [ $(( $(now) - last_hb )) -ge "${HB_EVERY}" ]; then
        put awaiting-schema || say "etcd did not take the heartbeat (will retry)"
        last_hb="$(now)"
    fi
    sleep "${POLL}"
done

# START, never recreate — and never touch a voter. The updater already recreated every
# container on ${V} (`up -d --no-start`) and started the api with its database and etcd;
# what is left is to start what is still Created. This container's compose is not the
# host's and computes other config hashes (seen in the field: a plain `up -d` recreated
# both replicas' etcd two seconds apart, quorum lost). So the call names exactly the
# services that are not running, never etcd, postgres or api, with --no-recreate --no-deps.
VOTERS=" etcd postgres api "
host_compose="$(docker inspect --format '{{index .Config.Labels "com.docker.compose.version"}}' okyouin-api 2>/dev/null)"
own_compose="$(docker compose version --short 2>/dev/null)"
if [ -n "${host_compose}" ] && [ -n "${own_compose}" ] && [ "${host_compose#v}" != "${own_compose#v}" ]; then
    say "note: this stack was created by compose ${host_compose}, this finisher runs compose ${own_compose} — their config hashes differ, so it only starts what is not running (--no-recreate --no-deps) and recreates nothing"
fi

not_running() {  # → every service of this node with no running container, one per line
    running=" $(compose ps --status running --services 2>/dev/null | tr '\n' ' ') "
    compose config --services 2>/dev/null | while read -r svc; do
        [ -n "${svc}" ] || continue
        case "${running}" in *" ${svc} "*) ;; *) echo "${svc}" ;; esac
    done
}

say "okyouin-api is healthy — starting the rest of the stack"
last_hb=0
while :; do
    stand_down_if_superseded
    services="$(compose config --services 2>/dev/null | wc -l)"
    down="$(not_running | tr '\n' ' ')"
    if [ -z "${down% }" ] && [ "${services}" -gt 0 ]; then
        break
    fi
    start=""; held=""
    for svc in ${down}; do
        case "${VOTERS}" in *" ${svc} "*) held="${held} ${svc}" ;; *) start="${start} ${svc}" ;; esac
    done
    if [ -n "${start}" ]; then
        # shellcheck disable=SC2086  # one service per word, on purpose
        compose up -d --no-recreate --no-deps ${start} >>"${LOG}" 2>&1 \
            || say "docker compose up -d --no-recreate --no-deps${start} failed (will retry)"
    fi
    [ -z "${held}" ] || say "not starting${held}: the database, etcd and the api are the updater's and their restart policy's, never this finisher's"
    down="$(not_running | tr '\n' ' ')"
    [ -n "${down% }" ] || break
    if [ $(( $(now) - START )) -ge "${CEILING}" ]; then
        give_up "these services did not start: ${down:-unknown}. Cure: ./okyouin ps and ./okyouin logs --tail 100 <service> on this node, then ./okyouin update --version ${V} on this node"
    fi
    say "not running yet: ${down} — retrying in ${POLL}s"
    # The witness's gate reads a silent hb as a dead finisher after three minutes.
    if [ $(( $(now) - last_hb )) -ge "${HB_EVERY}" ]; then
        put awaiting-schema || say "etcd did not take the heartbeat (will retry)"
        last_hb="$(now)"
    fi
    sleep "${POLL}"
done

stand_down_if_superseded
if ! put updated; then
    say "the stack is up, but etcd did not take state=updated — retrying after a restart"
    exit 1
fi
say "done — every service runs ${V}; recorded state=updated"
finish
