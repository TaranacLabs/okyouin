#!/usr/bin/env bash
# Single-quoted docker templates and `sh -c` scripts are expanded by Docker / the container's
# shell on purpose; sections are called through the registry (DIAG_SECTION_FN).
# shellcheck disable=SC2016,SC2329
# =============================================================================
# diagnose.sh — OkYouIn diagnostic collector (`./okyouin diagnose`).
#
#   ./okyouin diagnose                       everything, logs of the last 24 h
#   ./okyouin diagnose --since 2h --only logs,containers
#   ./okyouin diagnose --user alice --device 192.0.2.41    the database facts narrowed to them
#   ./okyouin diagnose --ha                  HA: this node's view of the cluster (diagnose-ha.sh)
#   ./okyouin diagnose --protocol radius --device 192.0.2.41   capture while you reproduce
#                                            (diagnose-capture.sh: tcpdump, logs and facts of the window)
#
# Run it on the host where something does not work. It hands back ONE archive
# (diagnostics/okyouin-diag-<UTC>.tar.gz) with what support needs to explain the
# problem, and prints, in plain words, what it noticed. It changes nothing: it only
# reads — the host, Docker, the bundle directory and the running containers (docker
# exec of read-only commands). No container is started, nothing is pulled; sudo only
# for tcpdump in the protocol mode (--protocol, diagnose-capture.sh).
#
# Adapted from taranac deploy/dist/diagnose.sh. Kept: the archive layout (one
# directory, summary.txt with Findings + Contents, environment.txt), the --out /
# --since / --max-size options and their syntax, container lookup by production name
# then -dev, the context log tails of winbind, the daemon's rendered config with every
# secret masked, the daemon's version and clock, "Send this file to support.".
# taranac collects per protocol and per device (TACACS+/RADIUS/NAC capture, NCM,
# SNMP, LDAP); OkYouIn's core is a snapshot of the whole node instead, built from
# SECTIONS (below) — the protocol parts are sections too (diagnose.d/).
#
# SECTIONS
#   One subject each, one directory of the archive each, selectable with --only /
#   --skip. The core ones are defined in this file; a file diagnose.d/<NN>-<name>.sh
#   beside it adds one more without touching this file:
#       diag_section <name> "<one line for --list>" <function>
#       diag_describe "<name>/<glob>" "<what that file is, for summary.txt>"
#       <function>() { … }        # $1 = the section's directory in the archive
#   Inside a section: diag_put <relpath> (stdin → scrubbed file of the section),
#   diag_put_log <relpath> (a log: the api's filter first, fail closed), diag_put_facts
#   <relpath> (the api's diag report only: without the name-based patterns),
#   diag_finding <tag> <text…>, diag_ct / diag_running <service>, diag_exec, diag_t.
#   A section runs in a subshell: its failure is a finding, never the end of the run.
#
# SECRETS — NOTHING SECRET MAY REACH THE ARCHIVE
#   1. Never collected at all: secrets/master_key, the TLS private key, container
#      environments (`docker inspect` is read through fixed --format fields only),
#      database rows as such (the facts section reads the api's own report, below).
#   2. Every byte written into the archive goes through diag_scrub:
#      a) every secret VALUE this host knows — the secret-named keys of .env and of
#         the containers' environments, passwords inside URLs (DATABASE_URL, proxies),
#         the master key, the RADIUS shared secrets of the rendered clients.conf —
#         replaced wherever it occurs, also JSON-escaped and URL-encoded;
#      b) PEM private-key blocks removed;
#      c) patterns: key=value / "key": "value" for secret-like names, Authorization /
#         Cookie headers, OkYouIn's cookies, secret-bearing query parameters
#         (token, secret, code, SAMLResponse, …), long opaque query values, URL
#         passwords, JWTs, Fernet tokens, password hashes, otpauth URIs, the RADIUS
#         attributes that carry credentials (User-Password, MS-CHAP*, State, …).
#      Before that, every LOG (diag_put_log) passes the api's own filter,
#      `python -m app.scripts.diag scrub`, which knows the secrets stored in the
#      database (LDAP bind passwords, OIDC/SAML keys, TOTP seeds, …) that this host
#      cannot learn. It fails closed: when it cannot run (api down, an error, a
#      timeout) that log is NOT collected, and a finding says why — unless the operator
#      asked for --host-filter-logs: then that log ships through the host's filter
#      alone, and summary.txt and the console say so (the api's own log is what explains
#      why it does not start; the operator decides whether to send it).
#      The facts section (diagnose.d/30-facts.sh) ships the api's report
#      (`python -m app.scripts.diag all`): an allow-list of columns, stored secrets
#      only as set/length/keyed fingerprint, filtered by the api before it prints.
#   3. Before packing, the archive is searched for every known secret value and for
#      a private-key header: a file that still holds one is DROPPED (and summary.txt
#      says which). A file the filter has not cleared does not leave the host.
#   Secrets appear only as <MASKED> (no fingerprint: an unkeyed hash of a short
#   secret can be brute-forced). Usernames, IP addresses and host names ARE included.
#
# EXIT  0 = the archive was written; 1 = refused (an option, the output directory).
# =============================================================================
set -euo pipefail

LIB="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"   # this code's own directory (lib/)
HERE="$(dirname "${LIB}")"                                # the install root: .env, config/, compose files

# ── --ha forks before anything else (taranac diagnose.sh) ───────────────────
# HA is a snapshot of cluster state, collected on EVERY node (the witness too) and
# compared afterwards: none of the sections below applies to it, so it forks here.
for arg in "$@"; do
  case "${arg}" in
    --ha)
      [ -f "${LIB}/diagnose-ha.sh" ] || {
        echo "✗ diagnose-ha.sh is missing from the bundle." >&2
        echo "  Unpack this release's bundle over the directory again, then retry." >&2
        exit 1
      }
      exec bash "${LIB}/diagnose-ha.sh" "$@"
      ;;
  esac
done

ENV_FILE="${HERE}/.env"
COMPOSE_FILE="${HERE}/docker-compose.yml"
COMPOSE=(docker compose --project-directory "${HERE}" --env-file "${ENV_FILE}" -f "${COMPOSE_FILE}")
# This host's compose files (ha-compose.sh, B-092): + the HA overlay on a converted node, the
# witness's file on a witness. Read-only here: a missing overlay is warned, never refused.
HA_STATE=standalone
if [ -f "${LIB}/ha-compose.sh" ]; then
  # shellcheck source=lib/ha-compose.sh
  . "${LIB}/ha-compose.sh"
  ha_compose_files "${HERE}" "${ENV_FILE}" ps 2>/dev/null || true
  COMPOSE=(docker compose --project-directory "${HERE}" --env-file "${ENV_FILE}" "${HA_COMPOSE_FILES[@]}")
fi
CALLER_PWD="${OKYOUIN_CALLER_PWD:-${PWD}}"
# Read-only facts about the host (versions, disk, RAM, clock, time zone, port holders).
# shellcheck source=lib/host-checks.sh
[ -f "${LIB}/host-checks.sh" ] && . "${LIB}/host-checks.sh"
# The secret filter and the helpers shared with the gate's collector (diagnose-gate.sh).
[ -f "${LIB}/diagnose-common.sh" ] || {
  echo "✗ diagnose-common.sh is missing from the bundle." >&2
  echo "  Unpack this release's bundle over the directory again, then retry." >&2
  exit 1
}
# shellcheck source=lib/diagnose-common.sh
. "${LIB}/diagnose-common.sh"

SINCE="24h"
OUT_DIR="${HERE}/diagnostics"
MAX_LOG_MB=20
ONLY=""
SKIP=""
LIST_ONLY=""
DIAG_TIMEOUT="${OKYOUIN_DIAG_TIMEOUT:-30}"   # seconds per docker / openssl call
DIAG_DB_TIMEOUT="${OKYOUIN_DIAG_DB_TIMEOUT:-180}"  # seconds per call of the api's diag (report, scrub)
DIAG_USER=""; DIAG_APP=""; DIAG_DEVICE=""   # selectors of the facts section (--user / --app / --device)
PROTOCOL=""; CAPTURE_DURATION=""; MAX_SIZE_GIVEN=""   # the protocol mode (diagnose-capture.sh)
DIAG_LOG_UNTIL=""                           # protocol mode: the logs end with the capture window
DIAG_MINLEN=6                               # shorter secret values: patterns only (handoff)
HOST_FILTER_LOGS=""                         # --host-filter-logs: a log the api cannot filter ships host-filtered

# The compose services and their container names (docker-compose.yml container_name).
DIAG_SERVICES=(postgres api web radius winbind stun)
declare -A DIAG_CT_NAME=([postgres]=okyouin-db [api]=okyouin-api [web]=okyouin-web
                         [radius]=okyouin-radius [winbind]=okyouin-winbind [stun]=okyouin-stun
                         [etcd]=okyouin-etcd)
case "${HA_STATE}" in
  ha|converting) DIAG_SERVICES+=(etcd) ;;                                # this node's etcd member
  witness)       DIAG_SERVICES=(etcd); DIAG_CT_NAME[etcd]=okyouin-witness-etcd ;;
esac
DIAG_LOG_SERVICES=("${DIAG_SERVICES[@]}")   # whose logs the logs section reads (--protocol narrows it)

# ── Section registry ─────────────────────────────────────────────────────────
DIAG_SECTIONS=()
declare -A DIAG_SECTION_FN=() DIAG_SECTION_DESC=()
DIAG_DESC_GLOBS=(); DIAG_DESC_TEXTS=()
diag_section() {  # <name> <description> <function>
  case "$1" in ''|*[!a-z0-9-]*) echo "✗ diagnose: bad section name '$1'" >&2; exit 1 ;; esac
  [ -z "${DIAG_SECTION_FN[$1]:-}" ] || { echo "✗ diagnose: section '$1' is defined twice" >&2; exit 1; }
  DIAG_SECTIONS+=("$1"); DIAG_SECTION_DESC[$1]="$2"; DIAG_SECTION_FN[$1]="$3"
}
diag_describe() { DIAG_DESC_GLOBS+=("$1"); DIAG_DESC_TEXTS+=("$2"); }

usage() {
  cat <<'USAGE'
Collect a diagnostic archive of this OkYouIn node, to send to support.

  ./okyouin diagnose [--since 24h] [--only a,b | --skip a,b] [--out DIR] [--max-size MB]
                     [--user NAME] [--app NAME|ID] [--device IP] [--host-filter-logs]
  ./okyouin diagnose --protocol P [--device IP] [--duration SEC] [--max-size MB]
                     [--user NAME] [--app NAME|ID] [--only a,b | --skip a,b] [--out DIR]
  ./okyouin diagnose --list
  ./okyouin diagnose --ha [--out DIR] [--log-lines N]

Options:
  --since WINDOW   how far back container logs are read: 90m, 24h, 7d (default 24h)
  --only LIST      collect only these sections (comma-separated; see --list)
  --skip LIST      collect every section but these
  --out DIR        where to write the archive (default: ./diagnostics of the bundle)
  --max-size MB    at most this much log per container, the newest part (default 20);
                   with --protocol: stop the capture past this size (default 100)
  --user NAME      the database facts of this account too: its state, MFA, sessions and
                   one timeline of its sign-ins over every journal (facts/user.txt)
  --app NAME|ID    narrow the database facts to this application (its rules, its journals)
  --device IP      narrow the database facts to this device / client address (RADIUS
                   client, which application serves it, its journals)
  --protocol P     capture while you reproduce the problem (see below): radius, ldap,
                   kerberos, oidc, saml, push, agent
  --duration SEC   with --protocol: capture for SEC seconds instead of waiting for Enter
  --host-filter-logs  when the api's filter of the secrets stored in the database cannot
                   run (the api is down, it fails), ship the logs through this host's
                   filter alone instead of leaving them out. Secrets only the database
                   knows (LDAP bind passwords, OIDC/SAML client secrets, …) may then
                   remain in them: read logs/ before you send the archive.
  --list           the sections, and exit
  --ha             a snapshot of this node's view of the HA cluster instead (see below)
  -h, --help       this text

What it does (--protocol):
  Start it, reproduce the problem, press Enter. It checks first what the database says
  about the device, reads the ports the containers ACTUALLY listen on, then captures
  (tcpdump on this host, all interfaces; needs root or sudo without a password) the
  traffic with --device on those ports. The window from start to Enter then drives the
  rest: the logs of the protocol's containers of exactly that window, the database facts
  of its subject for that window, the other sections as usual. It says in plain words
  what it noticed — first of all when nothing was captured ("NOT WORTH SENDING").
    radius    --device = the NAS (RADIUS client) address; the radius container's ports
    ldap      --device = the directory server (DC); LDAP/LDAPS/GC, Kerberos, SMB, RPC, DNS
    kerberos  --device = the user's computer: its HTTPS to the console + every KDC exchange
    oidc saml --device = the browser (or the relying party's server): HTTPS to the console
    agent     --device = the Windows computer of the logon agent: HTTPS to the console
    push      --device = the phone (optional): STUN + the api's outgoing HTTPS to push services
  HTTPS is encrypted: for kerberos, oidc, saml and agent the capture proves reachability
  and timing only. The raw capture is in the archive (capture/capture.pcap): RADIUS
  password fields in it are protected by the shared secret only, which is not included.
  Without tcpdump or root the window's logs and facts are still collected.

What it does (--ha):
  Takes a snapshot of what THIS node believes about the cluster: its own role and
  timeline, the etcd ring, Patroni's view, replication and slots, reachability to
  every declared member, certificates, clocks and logs. Run the SAME command on every
  node, including the witness, and send all the archives: most HA faults are
  disagreements between nodes. Secrets appear only as 12-hex fingerprints.
  ./okyouin diagnose --ha --help says more.

What it does:
  Reads, and changes nothing: host facts (OS, disk, memory, clock, time zone, Docker),
  every container's state, health, restarts, image and version, the configuration
  (.env and the effective compose file, secrets masked), the containers' logs of the
  window, listening ports and Docker networks, the console's TLS certificate (the
  certificate, never its key), and the sections of diagnose.d/ (RADIUS: its rendered
  configuration, secrets masked, and its status; facts: what the database says per
  protocol — RADIUS, LDAP, Kerberos, OIDC, SAML, MFA, Windows agents — read by the
  api, read only). Then it packs one .tar.gz (mode 600) and prints what it noticed.
  Every log first passes the api's filter of the secrets stored in the database:
  when the api is not running, the logs are left out (a finding says so), or with
  --host-filter-logs shipped through this host's filter only (the summary says so).

What it never collects:
  secrets/master_key, private keys, passwords, shared secrets, tokens, cookies,
  TOTP seeds, password hashes, database tables as such. Secret values that still appear
  in a log or a configuration file are replaced by <MASKED>, and a file in which a
  known secret survives is left out of the archive. Usernames, IP addresses and
  host names are included.
USAGE
}

# ── Small helpers ────────────────────────────────────────────────────────────
diag_exec() {  # <container> <cmd…>
  local ct="$1"; shift
  diag_t docker exec "${ct}" "$@"
}
# The container of a service: the production name, then -dev (taranac find_container),
# running or not. diag_running: only a running one.
diag_ct() {
  local base="${DIAG_CT_NAME[$1]:-okyouin-$1}" c
  for c in "${base}" "${base}-dev"; do
    if diag_t docker inspect -f '{{.Name}}' "${c}" >/dev/null 2>&1; then printf '%s' "${c}"; return 0; fi
  done
  return 1
}
diag_running() {
  local base="${DIAG_CT_NAME[$1]:-okyouin-$1}" c
  for c in "${base}" "${base}-dev"; do
    if diag_t docker inspect -f '{{.State.Running}}' "${c}" 2>/dev/null | grep -q true; then
      printf '%s' "${c}"; return 0
    fi
  done
  return 1
}
env_val() {  # <key> → the .env value (last one wins), quotes stripped
  [ -f "${ENV_FILE}" ] || return 0
  grep -aE "^[[:space:]]*(export[[:space:]]+)?$1=" "${ENV_FILE}" 2>/dev/null | tail -1 \
    | sed -E 's/^[^=]*=//; s/^"(.*)"$/\1/; s/^'"'"'(.*)'"'"'$/\1/' | tr -d '\r'
}

# ── Findings ─────────────────────────────────────────────────────────────────

# ── The secret filter ────────────────────────────────────────────────────────
DIAG_TMP=""; WORK=""; DIAG_DONE=""
diag_cleanup() {
  [ -n "${DIAG_TMP}" ] && rm -rf "${DIAG_TMP}"
  # An unfinished collection is not kept: it never went through the final check.
  if [ -z "${DIAG_DONE}" ] && [ -n "${WORK}" ]; then rm -rf "${WORK}"; fi
  return 0
}

# The values this node knows (SECRETS 2a) → the filter's list (diagnose-common.sh).
learn_secrets() {
  : > "${DIAG_TMP}/secrets.raw"
  local line k v ct svc
  # .env: every secret-named key, and passwords inside URL values.
  if [ -f "${ENV_FILE}" ]; then
    while IFS= read -r line || [ -n "${line}" ]; do
      line="${line%$'\r'}"
      case "${line}" in ''|'#'*) continue ;; esac
      line="${line#export }"
      k="${line%%=*}"; v="${line#*=}"
      [ "${k}" != "${line}" ] || continue
      v="${v#\"}"; v="${v%\"}"; v="${v#\'}"; v="${v%\'}"
      if is_secret_key "${k}"; then printf '%s\n' "${v}"; fi
      printf '%s\n' "${v}" | url_passwords
    done < "${ENV_FILE}" | diag_learn
  fi
  # The master key, when this account can read it (its content is never collected).
  [ -r "${HERE}/secrets/master_key" ] && tr -d '\r' < "${HERE}/secrets/master_key" | diag_learn
  # The containers' environments (a dev stack has no .env): read here, never written out.
  for svc in "${DIAG_SERVICES[@]}"; do
    ct="$(diag_ct "${svc}")" || continue
    diag_t docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "${ct}" 2>/dev/null \
      | while IFS= read -r line; do
          k="${line%%=*}"; v="${line#*=}"
          if is_secret_key "${k}"; then printf '%s\n' "${v}"; fi
          printf '%s\n' "${v}" | url_passwords
        done | diag_learn
  done
  # The RADIUS shared secrets, as the rendered clients.conf holds them (escaped and not).
  if ct="$(diag_running radius)"; then
    diag_exec "${ct}" sh -c 'cat /etc/raddb/clients.conf 2>/dev/null' 2>/dev/null \
      | sed -nE 's/^[[:space:]]*secret[[:space:]]*=[[:space:]]*"(.*)"[[:space:]]*$/\1/p' \
      | while IFS= read -r v; do printf '%s\n' "${v}"; printf '%s\n' "${v}" | unescape_fr; done | diag_learn
  fi
  diag_expand_secrets  # the expanded list, shared by the filter and the final check
}


# stdin (the api's `diag` report) → <relpath>: diag_put without the name-based patterns
# (scrub-facts.sed, write_filters). Only for that report; everything else uses diag_put.
diag_put_facts() {
  local dest="${DIAG_SECTION_DIR}/$1"
  mkdir -p "$(dirname "${dest}")"
  LC_ALL=C awk -v SECRETS="${DIAG_TMP}/secrets" -f "${DIAG_TMP}/scrub.awk" \
    | LC_ALL=C sed -E -f "${DIAG_TMP}/scrub-facts.sed" > "${dest}"
  [ -s "${dest}" ] || rm -f "${dest}"
}

# The api's filter of the secrets stored in the database (SECRETS 2). The api container
# it runs in: looked up once, "-" = none running.
DIAG_SCRUB_CT=""
diag_scrub_ct() {
  if [ -z "${DIAG_SCRUB_CT}" ]; then DIAG_SCRUB_CT="$(diag_running api)" || DIAG_SCRUB_CT="-"; fi
  [ "${DIAG_SCRUB_CT}" != "-" ]
}
# stdin (a log) → the api's `diag scrub` → diag_put <relpath>. Fails closed: when the
# filter cannot run or ends with rc≠0, NOTHING of that log is kept (return 1) and the
# reason is a finding (diag_unscrubbed_finding: one per reason, after the section's logs).
# With --host-filter-logs the log is kept through the host's filter alone instead (return 0;
# its own finding, and the console warns). One call per log (its start-up costs ~6 s).
diag_put_log() {  # <relpath>
  local rel="$1" err="${DIAG_TMP}/scrub.err" buf="${DIAG_TMP}/log.buf" rc why
  if ! diag_scrub_ct; then
    diag_put_log_unfiltered "${rel}" "-"
    return
  fi
  : > "${err}"
  if [ -n "${HOST_FILTER_LOGS}" ]; then
    # Kept (DIAG_TMP is mode 700) so that a failing filter still has the log to fall back to.
    cat > "${buf}"
    DIAG_TIMEOUT="${DIAG_DB_TIMEOUT}" diag_t docker exec -i "${DIAG_SCRUB_CT}" python -m app.scripts.diag scrub \
      < "${buf}" 2> "${err}" | diag_put "${rel}"
  else
    DIAG_TIMEOUT="${DIAG_DB_TIMEOUT}" diag_t docker exec -i "${DIAG_SCRUB_CT}" python -m app.scripts.diag scrub 2> "${err}" \
      | diag_put "${rel}"
  fi
  rc="${PIPESTATUS[0]}"
  if [ "${rc}" -ne 0 ]; then
    rm -f "${DIAG_SECTION_DIR}/${rel}"
    case "${rc}" in
      124) why="the filter did not finish within ${DIAG_DB_TIMEOUT} s (OKYOUIN_DIAG_DB_TIMEOUT)" ;;
      *)   why="$(grep -m1 -E 'ERROR|Error|error|No module' "${err}" | diag_scrub | cut -c1-200)"
           why="exit ${rc}${why:+: ${why}}" ;;
    esac
    if [ -n "${HOST_FILTER_LOGS}" ]; then
      diag_put_log_unfiltered "${rel}" "${why}" < "${buf}"; rc=$?
    else
      diag_put_log_unfiltered "${rel}" "${why}" < /dev/null; rc=$?
    fi
    rm -f "${buf}"
    return "${rc}"
  fi
  rm -f "${buf}"
  if [ ! -f "${DIAG_TMP}/scrub-warned" ] && grep -q '^WARNING' "${err}"; then
    touch "${DIAG_TMP}/scrub-warned"
    diag_finding secrets "The api's log filter warns: $(grep -m1 '^WARNING' "${err}" | sed 's/^WARNING: //' | diag_scrub | cut -c1-200) — those secrets may still read in clear in a log."
  fi
  return 0
}
# The api's filter could not run on <relpath> (<why>, "-" = no api running): without
# --host-filter-logs the log is dropped (return 1); with it, stdin goes through the host's
# filter only (return 0). Either way the reason is recorded for diag_unscrubbed_finding.
diag_put_log_unfiltered() {  # <relpath> <why>
  local why="${2//$'\t'/ }"
  if [ -z "${HOST_FILTER_LOGS}" ]; then
    cat > /dev/null
    printf '%s\t%s\n' "$1" "${why}" >> "${DIAG_TMP}/logs-unscrubbed"
    return 1
  fi
  diag_put "$1"
  printf '%s\t%s\n' "$1" "${why}" >> "${DIAG_TMP}/logs-hostfiltered"
  printf '%s\n' "${DIAG_SECTION_DIR#"${WORK}/"}/$1" >> "${DIAG_TMP}/logs-hostfiltered.all"   # summary + console
  return 0
}
diag_unscrubbed_finding() {  # the logs diag_put_log left out (or host-filtered): one finding per reason
  local f why logs cause
  local again="To collect them anyway through this host's filter alone, run again with --host-filter-logs (secrets only the database knows, such as LDAP bind passwords, may then remain in them; you decide whether to send that archive)."
  f="${DIAG_TMP}/logs-unscrubbed"
  if [ -s "${f}" ]; then
    while IFS= read -r why; do
      logs="$(awk -F'\t' -v w="${why}" '$2 == w { print $1 }' "${f}" | paste -sd' ' -)"
      if [ "${why}" = "-" ]; then
        diag_finding logs "These logs were NOT collected: ${logs}. Every log first passes the api's filter of the secrets stored in the database, and the api container is not running. Start the stack (./okyouin up) and run diagnose again; why the api does not run is in containers/ (state, health, exit code). ${again}"
      else
        diag_finding logs "These logs were NOT collected: ${logs}. The api's filter of the secrets stored in the database failed (${why}); nothing unfiltered is shipped. ${again}"
      fi
    done < <(cut -f2 "${f}" | awk '!seen[$0]++')
    rm -f "${f}"
  fi
  f="${DIAG_TMP}/logs-hostfiltered"
  if [ -s "${f}" ]; then
    while IFS= read -r why; do
      logs="$(awk -F'\t' -v w="${why}" '$2 == w { print $1 }' "${f}" | paste -sd' ' -)"
      if [ "${why}" = "-" ]; then cause="the api container is not running"; else cause="it failed: ${why}"; fi
      diag_finding SECRETS "These logs passed THIS HOST'S FILTER ONLY (--host-filter-logs): ${logs}. The api's filter of the secrets stored in the database could not run (${cause}). Values this host knows (.env, clients.conf, URL passwords) are masked as usual, but secrets only the database knows — LDAP bind passwords, OIDC/SAML client secrets and keys, TOTP seeds — may still read in clear in them. Read those logs before you send the archive."
    done < <(cut -f2 "${f}" | awk '!seen[$0]++')
    rm -f "${f}"
  fi
}

# ── Core sections ────────────────────────────────────────────────────────────

sec_host() {
  {
    echo "hostname   : $(hostname 2>/dev/null || echo unknown)"
    echo "kernel     : $(uname -srmv 2>/dev/null)"
    [ -r /etc/os-release ] && echo "os         : $(. /etc/os-release; printf '%s (%s %s)' "${PRETTY_NAME:-?}" "${ID:-?}" "${VERSION_ID:-?}")"
    echo "virt       : $(systemd-detect-virt 2>/dev/null || echo none/unknown)"
    echo "uptime     : $(uptime 2>/dev/null)"
    echo "cpus       : $(nproc 2>/dev/null || echo ?)"
    command -v getenforce >/dev/null 2>&1 && echo "selinux    : $(getenforce 2>/dev/null)"
    command -v aa-enabled >/dev/null 2>&1 && echo "apparmor   : $(aa-enabled 2>/dev/null)"
    echo "user       : $(id -un 2>/dev/null) (uid $(id -u)), groups: $(id -Gn 2>/dev/null)"
    echo "bundle_dir : ${HERE}"
  } | diag_put os.txt

  local root=""
  root="$(diag_t docker info --format '{{.DockerRootDir}}' 2>/dev/null || true)"
  {
    echo "--- disk (df -hP) ---"
    df -hP / "${HERE}" ${root:+"${root}"} 2>/dev/null | awk '!seen[$0]++'
    echo; echo "--- inodes (df -iP) ---"
    df -iP / ${root:+"${root}"} 2>/dev/null | awk '!seen[$0]++'
    echo; echo "--- memory (free -m) ---"
    free -m 2>/dev/null || head -5 /proc/meminfo 2>/dev/null
    echo; echo "--- load ---"
    cat /proc/loadavg 2>/dev/null
  } | diag_put resources.txt

  {
    echo "local      : $(date '+%Y-%m-%d %H:%M:%S %Z %z')"
    echo "utc        : $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    echo "zone name  : $(type hc_timezone >/dev/null 2>&1 && hc_timezone || true)"
    echo "localtime  : $(readlink /etc/localtime 2>/dev/null || echo 'not a link')"
    if command -v timedatectl >/dev/null 2>&1; then
      echo; echo "--- timedatectl show ---"
      timedatectl show 2>/dev/null | grep -E '^(Timezone|LocalRTC|CanNTP|NTP|NTPSynchronized|TimeUSec)=' || true
    fi
    if command -v chronyc >/dev/null 2>&1; then echo; echo "--- chronyc tracking ---"; diag_t chronyc tracking 2>/dev/null || true; fi
  } | diag_put time.txt

  {
    echo "--- docker version ---"
    diag_t docker version 2>&1 || true
    echo; echo "--- docker compose version ---"
    diag_t docker compose version 2>&1 || true
    echo; echo "--- docker info (selected) ---"
    diag_t docker info --format 'server={{.ServerVersion}} os={{.OperatingSystem}} kernel={{.KernelVersion}}
storage={{.Driver}} root={{.DockerRootDir}} logging={{.LoggingDriver}} cgroup={{.CgroupDriver}}/v{{.CgroupVersion}}
cpus={{.NCPU}} mem={{.MemTotal}} containers={{.Containers}} running={{.ContainersRunning}} images={{.Images}}
security={{.SecurityOptions}} live_restore={{.LiveRestoreEnabled}}
http_proxy={{.HTTPProxy}} https_proxy={{.HTTPSProxy}} no_proxy={{.NoProxy}}' 2>&1 || true
    echo; echo "--- docker system df ---"
    diag_t docker system df 2>&1 || true
  } | diag_put docker.txt

  # Findings — the thresholds install.sh refuses / warns at (host-checks.sh).
  local v free ram sync tz
  v="$(type hc_docker_version >/dev/null 2>&1 && hc_docker_version || true)"
  if [ -z "${v}" ]; then
    diag_finding docker "Docker does not answer here (docker version gives no server version): every container fact below is missing. Is the daemon running, and is this account in the docker group (a new login after joining it)?"
  elif type _hc_ver_ge >/dev/null 2>&1 && ! _hc_ver_ge "${v}" "${HC_DOCKER_MIN}"; then
    diag_finding docker "Docker Engine ${v} is older than the ${HC_DOCKER_MIN} OkYouIn needs."
  fi
  if type hc_docker_is_podman >/dev/null 2>&1 && hc_docker_is_podman; then
    diag_finding docker "Podman answers the docker command on this host; OkYouIn is made for Docker Engine."
  fi
  free="$(type hc_free_mb >/dev/null 2>&1 && hc_free_mb "${root:-/var/lib/docker}" || true)"
  if [ -n "${free}" ] && [ "${free}" -lt "${HC_DISK_MIN_MB:-3072}" ]; then
    diag_finding disk "Only ${free} MiB free under ${root:-/var/lib/docker}: below ${HC_DISK_MIN_MB:-3072} MiB the database and the logs can no longer be written."
  elif [ -n "${free}" ] && [ "${free}" -lt "${HC_DISK_WARN_MB:-10240}" ]; then
    diag_finding disk "${free} MiB free under ${root:-/var/lib/docker} (${HC_DISK_WARN_MB:-10240} MiB recommended)."
  fi
  ram="$(type hc_ram_mb >/dev/null 2>&1 && hc_ram_mb || true)"
  if [ -n "${ram}" ] && [ "${ram}" -lt "${HC_RAM_WARN_MB:-2048}" ]; then
    diag_finding memory "${ram} MiB of RAM (${HC_RAM_WARN_MB:-2048} MiB recommended)."
  fi
  sync="$(type hc_clock_synced >/dev/null 2>&1 && hc_clock_synced || true)"
  if [ "${sync}" = "no" ]; then
    diag_finding clock "The clock is not NTP-synchronised (timedatectl): TOTP codes, Kerberos (5 min skew) and certificates depend on it."
  fi
  tz="$(type hc_timezone >/dev/null 2>&1 && hc_timezone || true)"
  if [ -z "${tz}" ]; then
    diag_finding timezone "The host's time zone has no name (/etc/localtime is no link into zoneinfo, no /etc/timezone): OkYouIn shows and evaluates times in UTC while the containers' clocks run in the real zone."
  fi
  return 0
}

sec_containers() {
  [ -n "${DIAG_DOCKER}" ] || { echo "Docker does not answer: no container facts." | diag_put ps.txt; return 0; }
  local pin svc ct
  pin="$(env_val OKYOUIN_VERSION)"
  {
    echo "--- docker ps -a (okyouin) ---"
    diag_t docker ps -a --filter name=okyouin --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}\t{{.RunningFor}}\t{{.Ports}}' 2>&1 || true
    if [ -f "${ENV_FILE}" ]; then
      echo; echo "--- compose ps -a ---"
      diag_t "${COMPOSE[@]}" ps -a --format 'table {{.Service}}\t{{.Name}}\t{{.State}}\t{{.Health}}\t{{.Image}}' 2>&1 || true
    fi
  } | diag_put ps.txt

  for svc in "${DIAG_SERVICES[@]}"; do
    if ! ct="$(diag_ct "${svc}")"; then
      diag_finding "${svc}" "No ${DIAG_CT_NAME[${svc}]} container on this host (not created, or removed)."
      continue
    fi
    # Fixed fields only: .Config.Env holds the secrets and is never written out.
    diag_t docker inspect --format 'name          : {{.Name}}
image         : {{.Config.Image}}
image_id      : {{.Image}}
created       : {{.Created}}
status        : {{.State.Status}} (running={{.State.Running}} restarting={{.State.Restarting}} paused={{.State.Paused}})
oom_killed    : {{.State.OOMKilled}}
exit_code     : {{.State.ExitCode}}
error         : {{.State.Error}}
started_at    : {{.State.StartedAt}}
finished_at   : {{.State.FinishedAt}}
restart_count : {{.RestartCount}}
restart_policy: {{.HostConfig.RestartPolicy.Name}}
health        : {{if .State.Health}}{{.State.Health.Status}} (failing streak {{.State.Health.FailingStreak}}){{else}}no healthcheck{{end}}
log_config    : {{.HostConfig.LogConfig.Type}} {{.HostConfig.LogConfig.Config}}
networks      :{{range $k, $v := .NetworkSettings.Networks}} {{$k}}={{$v.IPAddress}}{{end}}
ports         :{{range $p, $b := .NetworkSettings.Ports}} {{$p}}{{range $b}}->{{.HostIp}}:{{.HostPort}}{{end}}{{end}}
mounts        :{{range .Mounts}}
  {{.Type}} {{.Source}} -> {{.Destination}} rw={{.RW}}{{end}}
health_log    :{{if .State.Health}}{{range .State.Health.Log}}
  {{.Start}} exit={{.ExitCode}} {{.Output}}{{end}}{{end}}' "${ct}" 2>&1 | diag_put "${svc}.txt"

    local state health restarts oom image
    state="$(diag_t docker inspect -f '{{.State.Status}}' "${ct}" 2>/dev/null || true)"
    health="$(diag_t docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "${ct}" 2>/dev/null || true)"
    restarts="$(diag_t docker inspect -f '{{.RestartCount}}' "${ct}" 2>/dev/null || true)"
    oom="$(diag_t docker inspect -f '{{.State.OOMKilled}}' "${ct}" 2>/dev/null || true)"
    image="$(diag_t docker inspect -f '{{.Config.Image}}' "${ct}" 2>/dev/null || true)"
    case "${state}" in
      running) ;;
      restarting) diag_finding "${svc}" "${ct} is restarting in a loop: the reason is at the end of logs/${ct}.log." ;;
      '') ;;
      *) diag_finding "${svc}" "${ct} is ${state} (exit code $(diag_t docker inspect -f '{{.State.ExitCode}}' "${ct}" 2>/dev/null || echo ?)): see logs/${ct}.log." ;;
    esac
    [ "${health}" = "unhealthy" ] && diag_finding "${svc}" "${ct} is unhealthy: the healthcheck's last answers are in containers/${svc}.txt (health_log)."
    case "${restarts}" in ''|0|*[!0-9]*) ;; *) diag_finding "${svc}" "${ct} was restarted ${restarts} time(s) by Docker since it was created." ;; esac
    [ "${oom}" = "true" ] && diag_finding "${svc}" "${ct} was killed for lack of memory (OOMKilled)."
    # Only OkYouIn's own images carry the release's version: the upstream postgres and etcd (an HA
    # node's and a witness's etcd) keep their own tags (HA-08 D4: etcd was reported as an
    # unfinished update); an HA node's database runs postgres-ha:<version>, which is checked.
    local versioned=1
    case "${svc}" in
      etcd) versioned=0 ;;
      postgres) case "${image}" in *-postgres-ha:*) ;; *) versioned=0 ;; esac ;;
    esac
    if [ -n "${pin}" ] && [ "${versioned}" = 1 ] && [ -n "${image}" ]; then
      case "${image}" in
        *":${pin}"|*":${pin}@"*) ;;
        *) diag_finding version "${ct} runs ${image}, but .env pins OKYOUIN_VERSION=${pin}: an update did not finish, or an image is pinned in .env." ;;
      esac
    fi

    # The image: id, tags, digests, build labels (version / revision).
    if [ -n "${image}" ]; then
      diag_t docker image inspect --format '{{.Id}}
tags    : {{.RepoTags}}
digests : {{.RepoDigests}}
created : {{.Created}}
labels  : {{json .Config.Labels}}' "${image}" 2>&1 | diag_put "images/${svc}.txt"
    fi
  done

  # Versions and clocks as each container sees them (taranac: daemon_version, daemon_time).
  {
    printf '%-10s %-28s %s\n' service clock version
    for svc in "${DIAG_SERVICES[@]}"; do
      ct="$(diag_running "${svc}")" || { printf '%-10s %s\n' "${svc}" "(not running)"; continue; }
      local clock ver
      clock="$(diag_exec "${ct}" date '+%Y-%m-%d %H:%M:%S %Z %z' 2>/dev/null || echo '?')"
      case "${svc}" in
        postgres) ver="$(diag_exec "${ct}" postgres --version 2>/dev/null | head -1)" ;;
        api|stun) ver="$(diag_exec "${ct}" python --version 2>&1 | head -1)" ;;
        web)      ver="$(diag_exec "${ct}" nginx -v 2>&1 | head -1)" ;;
        radius)   ver="$(diag_exec "${ct}" sh -c 'radiusd -v 2>&1 | head -1' 2>/dev/null)" ;;
        winbind)  ver="$(diag_exec "${ct}" sh -c 'winbindd --version 2>&1 | head -1' 2>/dev/null)" ;;
      esac
      printf '%-10s %-28s %s\n' "${svc}" "${clock}" "${ver:-?}"
    done
    echo
    echo "host       $(date '+%Y-%m-%d %H:%M:%S %Z %z')"
  } | diag_put versions-and-clocks.txt
  return 0
}

sec_config() {
  if [ -f "${HERE}/.okyouin-install-incomplete" ]; then
    diag_finding config "The first install did not finish: its stack never started (.okyouin-install-incomplete). ./okyouin install continues it; ./okyouin uninstall starts over."
  fi
  if [ ! -f "${ENV_FILE}" ]; then
    diag_finding config "There is no .env in ${HERE}: this directory is not an installed bundle (./okyouin install writes it)."
  else
    # Secret-named keys → <MASKED> (an empty one stays empty: "not set" is a fact).
    local line k v
    while IFS= read -r line || [ -n "${line}" ]; do
      line="${line%$'\r'}"
      case "${line}" in ''|'#'*) printf '%s\n' "${line}"; continue ;; esac
      k="${line%%=*}"; v="${line#*=}"
      if [ "${k}" != "${line}" ] && is_secret_key "${k#export }"; then
        if [ -n "${v}" ]; then printf '%s=<MASKED>\n' "${k}"; else printf '%s=\n' "${k}"; fi
      else
        printf '%s\n' "${line}"
      fi
    done < "${ENV_FILE}" | diag_put env.redacted

    if [ -f "${HERE}/.env.example" ]; then
      # Set difference with grep -Fxv -f, not comm: comm wants both sides sorted in ITS collation
      # and wrote "file 1 is not in sorted order" into config/errors.txt on the lab (HA-08 D4);
      # a difference needs no order (taranac report_new_env_keys says the same).
      local k_ex k_env
      k_ex="$(grep -aoE '^[A-Z_][A-Z0-9_]*=' "${HERE}/.env.example" | LC_ALL=C sort -u || true)"
      k_env="$(grep -aoE '^[A-Z_][A-Z0-9_]*=' "${ENV_FILE}" | LC_ALL=C sort -u || true)"
      {
        echo "Keys of .env.example missing from .env (their defaults apply):"
        printf '%s\n' "${k_ex}" | grep -Fxv -f <(printf '%s\n' "${k_env}") | sed '/^$/d; s/=$//; s/^/  /' || true
        echo "Keys of .env that .env.example does not know:"
        printf '%s\n' "${k_env}" | grep -Fxv -f <(printf '%s\n' "${k_ex}") | sed '/^$/d; s/=$//; s/^/  /' || true
      } | diag_put env-keys.txt
    fi

    # The effective compose file: every interpolation resolved, so secrets inside.
    diag_t "${COMPOSE[@]}" config 2>&1 | diag_put compose-config.yml
    local pin bundle
    pin="$(env_val OKYOUIN_VERSION)"; bundle="$(tr -d '[:space:]' < "${HERE}/VERSION" 2>/dev/null || true)"
    if [ -n "${pin}" ] && [ -n "${bundle}" ] && [ "${pin}" != "${bundle}" ]; then
      diag_finding version "The bundle files are ${bundle}, but .env pins ${pin}: an update did not run to the end (./okyouin update finishes it)."
    fi
    local mode; mode="$(stat -c %a "${ENV_FILE}" 2>/dev/null || true)"
    if [ -n "${mode}" ] && [ "${mode}" != 600 ]; then
      diag_finding config ".env has mode ${mode}, not 600: other users of this host can read its secrets (./okyouin install repairs it)."
    fi
  fi

  # The bundle's files: modes, owners, sizes, checksums (an edited script shows here).
  # Names and metadata only for .env and secrets/ — never their content.
  {
    echo "--- ls -la ${HERE} ---"
    ls -la "${HERE}" 2>&1
    echo; echo "--- secrets/ (metadata only) ---"
    ls -lan "${HERE}/secrets" 2>&1 || true
    if [ -e "${HERE}/secrets/master_key" ]; then
      echo "master_key: $(stat -c '%a %U:%G (%u:%g) %s bytes' "${HERE}/secrets/master_key" 2>/dev/null)"
      if [ -r "${HERE}/secrets/master_key" ]; then
        if grep -Eqx '[A-Za-z0-9_-]{43}=' "${HERE}/secrets/master_key" 2>/dev/null; then
          echo "master_key: a well-formed Fernet key (content not collected)"
        else
          echo "master_key: NOT a well-formed Fernet key (content not collected)"
        fi
      else
        echo "master_key: not readable by $(id -un) (content not collected either way)"
      fi
    fi
    echo; echo "--- sha256 of the bundle's scripts ---"
    ( cd "${HERE}" && sha256sum VERSION docker-compose*.yml ./*.sh okyouin .env.example lib/*.sh lib/*.py lib/diagnose.d/*.sh 2>/dev/null ) || true
    echo; echo "--- HA state of this host (ha-compose.sh: standalone | converting | ha | witness) ---"
    echo "${HA_STATE}"
    echo; echo "--- update directories ---"
    ( cd "${HERE}" && for d in .okyouin-update-*/; do [ -d "${d}" ] && du -sh "${d}" 2>/dev/null; done; ls -la .okyouin-update.lock 2>/dev/null ) || true
  } | diag_put bundle-files.txt
  if [ -f "${ENV_FILE}" ] && [ ! -e "${HERE}/secrets/master_key" ]; then
    diag_finding config "secrets/master_key is missing: the api cannot read any stored secret and no backup can be restored. Put the saved copy back (INSTALL.md, section 8)."
  fi
  return 0
}


sec_logs() {
  [ -n "${DIAG_DOCKER}" ] || return 0
  local svc ct cap_bytes flag window=(--since "${SINCE_MIN}m")
  cap_bytes=$(( MAX_LOG_MB * 1048576 ))
  # The protocol mode: its containers only, exactly the capture window (taranac: docker logs
  # --since START --until END).
  [ -z "${DIAG_LOG_UNTIL}" ] || window=(--since "${DIAG_LOG_SINCE}" --until "${DIAG_LOG_UNTIL}")
  for svc in "${DIAG_LOG_SERVICES[@]}"; do
    ct="$(diag_ct "${svc}")" || continue
    flag="${DIAG_TMP}/trimmed.${svc}"; rm -f "${flag}"
    # Newest part of the window, at most --max-size, in whole lines: the oldest lines are
    # dropped in a stream (never on disk) BEFORE the filter, so no cut line — and no half
    # secret the filter could not recognise — reaches it. (Not `tail -c`: some tails
    # return more than asked from a pipe, and it cuts mid-line.)
    # Then the api's filter (diag_put_log, fail closed), then the host's own.
    diag_t docker logs --timestamps "${window[@]}" "${ct}" 2>&1 \
      | cap_lines "${cap_bytes}" "${flag}" \
      | diag_put_log "${ct}.log"
    [ "${PIPESTATUS[2]}" -eq 0 ] || continue
    [ -f "${flag}" ] && diag_finding logs "The log of ${ct} in the window was larger than ${MAX_LOG_MB} MB: logs/${ct}.log holds its newest ${MAX_LOG_MB} MB (--max-size)."
    if [ ! -s "${DIAG_SECTION_DIR}/${ct}.log" ]; then
      # Nothing in the window: the last lines instead, so "did it even run?" has an answer.
      diag_t docker logs --timestamps --tail 200 "${ct}" 2>&1 | cap_lines "${cap_bytes}" /dev/null \
        | diag_put_log "${ct}.log"
      [ "${PIPESTATUS[2]}" -eq 0 ] || continue
      [ -s "${DIAG_SECTION_DIR}/${ct}.log" ] && printf '%s\n' "${ct}.log" >> "${DIAG_TMP}/logs-tail-only"
    fi
  done
  # Winbind first-hand: samba and its agent keep log files (taranac context_tail).
  if [[ " ${DIAG_LOG_SERVICES[*]} " == *" winbind "* ]] && ct="$(diag_running winbind)"; then
    local f base
    while IFS= read -r f; do
      [ -n "${f}" ] || continue
      base="$(printf '%s' "${ct}${f}" | tr '/' '_')"
      diag_exec "${ct}" sh -c 'tail -c 65536 "$1" 2>/dev/null' sh "${f}" 2>/dev/null | diag_put_log "context/${base}"
    done < <(diag_exec "${ct}" sh -c \
      "find /var/log/samba /var/log/okyouin -maxdepth 2 -type f \\( -name '*.log' -o -name 'log.*' \\) -mmin -${SINCE_MIN} 2>/dev/null | head -12" 2>/dev/null || true)
  fi
  diag_unscrubbed_finding
  return 0
}

port_or_default() {  # <value> <default>
  case "$1" in ''|*[!0-9]*) printf '%s' "$2" ;; *) printf '%s' "$1" ;; esac
}

sec_network() {
  local https http auth acct stun p proto holders svc ct
  https="$(port_or_default "$(env_val OKYOUIN_HTTPS_PORT)" 443)"
  http="$(port_or_default "$(env_val OKYOUIN_HTTP_PORT)" 8080)"
  auth="$(port_or_default "$(env_val RADIUS_AUTH_PORT)" 1812)"
  acct="$(port_or_default "$(env_val RADIUS_ACCT_PORT)" 1813)"
  stun="$(port_or_default "$(env_val STUN_PORT)" 3478)"
  # The HTTP -> HTTPS redirect: absent from .env = 80 (the compose default), EMPTY = off.
  local redirect="80" redirect_spec=""
  if grep -qaE '^[[:space:]]*(export[[:space:]]+)?OKYOUIN_HTTP_REDIRECT_PORT=' "${ENV_FILE}" 2>/dev/null; then
    redirect="$(env_val OKYOUIN_HTTP_REDIRECT_PORT)"
  fi
  case "${redirect}" in ''|*[!0-9]*) ;; *) redirect_spec="${redirect}/tcp/web, HTTP -> HTTPS redirect" ;; esac
  {
    echo "Who listens on the published ports of this host (ss):"
    [ -n "${redirect_spec}" ] || echo "  HTTP -> HTTPS redirect: off (OKYOUIN_HTTP_REDIRECT_PORT='${redirect}' in .env)"
    for p in "${https}/tcp/web" "${http}/tcp/web" ${redirect_spec:+"${redirect_spec}"} "${auth}/udp/radius" "${acct}/udp/radius" "${stun}/udp/stun"; do
      proto="${p#*/}"; proto="${proto%%/*}"
      holders="$(type hc_port_holders >/dev/null 2>&1 && hc_port_holders "${p%%/*}" "${proto}" || true)"
      printf '  %s/%s (%s):\n' "${p%%/*}" "${proto}" "${p##*/}"
      if [ -n "${holders}" ]; then printf '%s\n' "${holders}" | sed 's/^/    /'; else echo "    nothing"; fi
    done
    echo; echo "--- docker port ---"
    for svc in web radius stun; do
      ct="$(diag_ct "${svc}")" || continue
      echo "${ct}:"; diag_t docker port "${ct}" 2>&1 | sed 's/^/  /'
    done
  } | diag_put listeners.txt
  # A published port nobody holds while its container runs: Docker could not publish it.
  for p in "${https}/tcp/web" "${auth}/udp/radius" "${stun}/udp/stun"; do
    proto="${p#*/}"; proto="${proto%%/*}"; svc="${p##*/}"
    diag_running "${svc}" >/dev/null || continue
    type hc_port_holders >/dev/null 2>&1 || continue
    holders="$(hc_port_holders "${p%%/*}" "${proto}" 2>/dev/null)"; [ $? -ne 2 ] || continue
    [ -n "${holders}" ] || diag_finding network "${DIAG_CT_NAME[${svc}]} runs, but nothing listens on ${p%%/*}/${proto} of this host: the port is not published (see network/listeners.txt)."
  done

  {
    local nets n
    nets="$(for svc in "${DIAG_SERVICES[@]}"; do ct="$(diag_ct "${svc}")" || continue
      diag_t docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{"\n"}}{{end}}' "${ct}" 2>/dev/null; done | sed '/^$/d' | sort -u)"
    for n in ${nets}; do
      diag_t docker network inspect --format 'network {{.Name}}: driver={{.Driver}} ipv6={{.EnableIPv6}} internal={{.Internal}}
  ipam:{{range .IPAM.Config}} subnet={{.Subnet}} gateway={{.Gateway}} range={{.IPRange}}{{end}}
  containers:{{range .Containers}} {{.Name}}={{.IPv4Address}}{{end}}' "${n}" 2>&1
      echo
    done
  } | diag_put docker-networks.txt

  {
    echo "--- ip -brief address ---"; ip -brief address 2>&1 || true
    echo; echo "--- ip route ---"; ip route 2>&1 || true
    echo; echo "--- ip -6 route ---"; ip -6 route 2>&1 || true
    echo; echo "--- /etc/resolv.conf (nameservers) ---"; grep -E '^(nameserver|search|domain)' /etc/resolv.conf 2>/dev/null || true
    echo; echo "--- firewall ---"
    if [ "$(id -u)" -eq 0 ]; then
      command -v iptables >/dev/null 2>&1 && { echo "iptables -S DOCKER-USER:"; iptables -S DOCKER-USER 2>&1 || true; }
      command -v ufw >/dev/null 2>&1 && { echo "ufw status:"; ufw status verbose 2>&1 || true; }
    else
      echo "(not root: the firewall rules are not read; run it as root to include them)"
    fi
  } | diag_put host-network.txt

  # Inside the stack: the api answers its own health endpoint, and reaches the database.
  if ct="$(diag_running api)"; then
    diag_exec "${ct}" python -c '
import socket, sys, urllib.request
for name, port in (("postgres", 5432), ("web", 8443), ("radius", 1812)):
    kind = socket.SOCK_DGRAM if name == "radius" else socket.SOCK_STREAM
    try:
        if kind == socket.SOCK_STREAM:
            socket.create_connection((name, port), timeout=3).close(); print(f"{name}:{port}/tcp reachable")
        else:
            print(f"{name}: resolves to {socket.gethostbyname(name)}")
    except Exception as exc:
        print(f"{name}:{port} NOT reachable: {exc}")
try:
    print("api /healthz:", urllib.request.urlopen("http://localhost:8000/healthz", timeout=4).status)
except Exception as exc:
    print("api /healthz FAILED:", exc)
' 2>&1 | diag_put stack-reachability.txt
    if grep -q 'FAILED\|NOT reachable' "${DIAG_SECTION_DIR}/stack-reachability.txt" 2>/dev/null; then
      diag_finding network "Inside the stack something does not answer: $(grep -h 'FAILED\|NOT reachable' "${DIAG_SECTION_DIR}/stack-reachability.txt" | head -3 | paste -sd';' -)"
    fi
  fi
  return 0
}

# x509 facts of every certificate in a PEM stream (stdin), never anything else of it.
cert_facts() {
  LC_ALL=C awk -v dir="${DIAG_TMP}/certs" '
    /-----BEGIN CERTIFICATE-----/ { n++; f = sprintf("%s/%03d.pem", dir, n); on = 1 }
    on { print > f }
    /-----END CERTIFICATE-----/ { on = 0; close(f) }'
}
print_certs() {  # <what> — the certificates cert_facts saved
  local f i=0
  for f in "${DIAG_TMP}"/certs/*.pem; do
    [ -f "${f}" ] || continue
    i=$((i + 1))
    echo "[$1 #${i}]"
    openssl x509 -in "${f}" -noout -subject -issuer -serial -dates -fingerprint -sha256 \
      -ext subjectAltName,basicConstraints,keyUsage,extendedKeyUsage 2>&1 | sed 's/^/  /'
    echo
  done
}

sec_tls() {
  command -v openssl >/dev/null 2>&1 || { diag_finding tls "openssl is not installed on this host: the certificate facts are missing."; return 0; }
  local https out end_epoch now
  https="$(port_or_default "$(env_val OKYOUIN_HTTPS_PORT)" 443)"
  mkdir -p "${DIAG_TMP}/certs"; rm -f "${DIAG_TMP}"/certs/*.pem
  out="$(diag_t openssl s_client -connect "127.0.0.1:${https}" -showcerts </dev/null 2>&1 || true)"
  {
    echo "What the console serves on 127.0.0.1:${https} (openssl s_client, no SNI):"
    printf '%s\n' "${out}" | grep -E '^(depth=|verify|Verify return code|    Protocol|    Cipher|New, |Server public key|Peer signature)' || true
    printf '%s\n' "${out}" | cert_facts
    echo
    print_certs served
  } | diag_put console-certificate.txt
  if [ -f "${DIAG_TMP}/certs/001.pem" ]; then
    end_epoch="$(date -d "$(openssl x509 -in "${DIAG_TMP}/certs/001.pem" -noout -enddate 2>/dev/null | cut -d= -f2)" +%s 2>/dev/null || true)"
    now="$(date +%s)"
    if [ -n "${end_epoch}" ] && [ "${end_epoch}" -lt "${now}" ]; then
      diag_finding tls "The console's certificate has EXPIRED: browsers, Web Push and the SSO clients refuse it (Settings > General)."
    elif [ -n "${end_epoch}" ] && [ "${end_epoch}" -lt $(( now + 30 * 86400 )) ]; then
      diag_finding tls "The console's certificate expires within 30 days (Settings > General)."
    fi
    if [ "$(openssl x509 -in "${DIAG_TMP}/certs/001.pem" -noout -subject 2>/dev/null | sed 's/^subject=//')" = \
         "$(openssl x509 -in "${DIAG_TMP}/certs/001.pem" -noout -issuer 2>/dev/null | sed 's/^issuer=//')" ]; then
      diag_finding tls "The console serves a self-signed certificate (the temporary one until a certificate is installed in Settings > General)."
    fi
  elif diag_running web >/dev/null; then
    diag_finding tls "Nothing answered TLS on 127.0.0.1:${https} although the web container runs (tls/console-certificate.txt)."
  fi

  # The certificate files nginx and the api share: names, modes, sizes — never content.
  local ct
  if ct="$(diag_running web)"; then
    diag_exec "${ct}" sh -c 'ls -ln /var/lib/okyouin/tls /tmp/okyouin-tls/live 2>&1' 2>&1 | diag_put tls-files.txt
  fi

  # The CA of a TLS-inspecting proxy (OUTGOING_CA_CERTFILE): its certificates' facts.
  local ca; ca="$(env_val OUTGOING_CA_CERTFILE)"
  if [ -n "${ca}" ]; then
    case "${ca}" in /*) ;; *) ca="${HERE}/${ca#./}" ;; esac
    rm -f "${DIAG_TMP}"/certs/*.pem
    { echo "OUTGOING_CA_CERTFILE=$(env_val OUTGOING_CA_CERTFILE)"
      if [ -r "${ca}" ]; then cert_facts < "${ca}"; print_certs outgoing-ca
      else echo "(not readable: ${ca})"; fi
    } | diag_put outgoing-ca.txt
  fi
  return 0
}

diag_section host       "the host: OS, disk, memory, clock and time zone, Docker"          sec_host
diag_section containers "every container: state, health, restarts, image, version, clock" sec_containers
diag_section config     ".env and the effective compose file (secrets masked), bundle files" sec_config
diag_section logs       "every container's log of the window (--since, --max-size), winbind's files; through the api's secret filter" sec_logs
diag_section network    "published ports and who holds them, Docker networks, routes, stack reachability" sec_network
diag_section tls        "the console's certificate as served (never its key), the outgoing CA"  sec_tls

diag_describe "host/os.txt"            "host name, kernel, OS, virtualisation, uptime, this account"
diag_describe "host/resources.txt"     "disk, inodes, memory, load"
diag_describe "host/time.txt"          "local time, UTC, time zone, NTP state"
diag_describe "host/docker.txt"        "Docker and compose versions, docker info, disk use"
diag_describe "containers/ps.txt"      "the containers and their status"
diag_describe "containers/images/*"    "the image a service runs: id, tags, digests, build labels"
diag_describe "containers/versions-and-clocks.txt" "each container's software version and clock"
diag_describe "containers/*"           "one container: state, health and its last answers, restarts, mounts, ports"
diag_describe "config/env.redacted"    ".env, every secret <MASKED>"
diag_describe "config/env-keys.txt"    ".env against .env.example"
diag_describe "config/compose-config.yml" "the effective compose file (docker compose config), secrets masked"
diag_describe "config/bundle-files.txt" "the bundle's files: modes, owners, checksums; master key metadata only"
diag_describe "logs/context/*"         "a log file of the winbind container (tail)"
diag_describe "logs/*"                 "a container's log in the window, secrets masked"
diag_describe "network/listeners.txt"  "who listens on the published ports, docker port"
diag_describe "network/docker-networks.txt" "the stack's Docker networks"
diag_describe "network/host-network.txt" "addresses, routes, resolvers, firewall (root only)"
diag_describe "network/stack-reachability.txt" "from the api: database, nginx, radius, its own /healthz"
diag_describe "tls/console-certificate.txt" "the certificate chain the console serves (no key)"
diag_describe "tls/tls-files.txt"      "the TLS files nginx reads: names, modes, sizes"
diag_describe "tls/outgoing-ca.txt"    "the outgoing CA's certificates"

# Protocol sections (one file each; later releases add more).
if [ -d "${LIB}/diagnose.d" ]; then
  for _f in "${LIB}"/diagnose.d/*.sh; do
    [ -f "${_f}" ] || continue
    # shellcheck source=/dev/null
    . "${_f}"
  done
  unset _f
fi
# The protocol mode (--protocol): capture, verdicts.
if [ -f "${LIB}/diagnose-capture.sh" ]; then
  # shellcheck source=lib/diagnose-capture.sh
  . "${LIB}/diagnose-capture.sh"
fi

# ── Options ──────────────────────────────────────────────────────────────────
need_value() { [ $# -ge 2 ] && [ -n "$2" ] || { echo "✗ $1 needs a value." >&2; usage >&2; exit 1; }; }
while [ $# -gt 0 ]; do
  case "$1" in
    --since)    need_value "$@"; SINCE="$2"; SINCE_GIVEN=1; shift 2 ;;
    --only)     need_value "$@"; ONLY="$2"; shift 2 ;;
    --skip)     need_value "$@"; SKIP="$2"; shift 2 ;;
    --out)      need_value "$@"; OUT_DIR="$2"; shift 2 ;;
    --max-size) need_value "$@"; MAX_LOG_MB="$2"; MAX_SIZE_GIVEN=1; shift 2 ;;
    --protocol) need_value "$@"; PROTOCOL="$2"; shift 2 ;;
    --duration) need_value "$@"; CAPTURE_DURATION="$2"; shift 2 ;;
    --user)     need_value "$@"; DIAG_USER="$2"; shift 2 ;;
    --app)      need_value "$@"; DIAG_APP="$2"; shift 2 ;;
    --device)   need_value "$@"; DIAG_DEVICE="$2"; shift 2 ;;
    --host-filter-logs) HOST_FILTER_LOGS=1; shift ;;
    --list)     LIST_ONLY=1; shift ;;
    -h|--help)  usage; exit 0 ;;
    *) echo "✗ Unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

if [ -n "${LIST_ONLY}" ]; then
  echo "Sections (all collected unless --only / --skip):"
  for s in "${DIAG_SECTIONS[@]}"; do printf '  %-11s %s\n' "${s}" "${DIAG_SECTION_DESC[${s}]}"; done
  exit 0
fi

# --since as taranac's ldap branch: a number with m, h or d.
if ! [[ "${SINCE}" =~ ^([0-9]+)([mhd])$ ]] || [ "$(( 10#${BASH_REMATCH[1]} ))" -eq 0 ]; then
  echo "✗ --since takes a number with m, h or d (90m, 24h, 7d), got '${SINCE}'." >&2
  exit 1
fi
case "${BASH_REMATCH[2]}" in
  m) SINCE_MIN="$(( 10#${BASH_REMATCH[1]} ))" ;;
  h) SINCE_MIN="$(( 10#${BASH_REMATCH[1]} * 60 ))" ;;
  d) SINCE_MIN="$(( 10#${BASH_REMATCH[1]} * 1440 ))" ;;
esac
if ! [[ "${MAX_LOG_MB}" =~ ^[0-9]+$ ]] || [ "$(( 10#${MAX_LOG_MB} ))" -lt 1 ] || [ "$(( 10#${MAX_LOG_MB} ))" -gt 1024 ]; then
  echo "✗ --max-size takes a whole number of MB from 1 to 1024, got '${MAX_LOG_MB}'." >&2
  exit 1
fi
MAX_LOG_MB="$(( 10#${MAX_LOG_MB} ))"
if [ -n "${CAPTURE_DURATION}" ] && [ -z "${PROTOCOL}" ]; then
  echo "✗ --duration applies to the capture: it needs --protocol." >&2
  exit 1
fi
if [ -n "${PROTOCOL}" ]; then
  if ! declare -F capture_known >/dev/null; then
    echo "✗ diagnose-capture.sh is missing from the bundle: the protocol mode cannot run." >&2
    echo "  Unpack this release's bundle over the directory again, then retry." >&2
    exit 1
  fi
  if ! capture_known "${PROTOCOL}"; then
    echo "✗ Unknown protocol '${PROTOCOL}' — expected one of: ${CAPTURE_PROTOCOLS[*]}." >&2
    exit 1
  fi
  if capture_needs_device "${PROTOCOL}" && [ -z "${DIAG_DEVICE}" ]; then
    echo "✗ --protocol ${PROTOCOL} needs --device — the IP address of the other side (./okyouin diagnose --help)." >&2
    exit 1
  fi
  if [ -n "${DIAG_DEVICE}" ] && ! capture_valid_ip "${DIAG_DEVICE}"; then
    echo "✗ '${DIAG_DEVICE}' is not an IP address. OkYouIn matches devices by IP, not by name." >&2
    exit 1
  fi
  # The window is the capture: --since has no meaning here (taranac: --since is ldap-only).
  if [ -n "${SINCE_GIVEN:-}" ]; then
    echo "✗ --since does not apply to --protocol: the window is the capture (start .. Enter / --duration)." >&2
    exit 1
  fi
  if [ -n "${CAPTURE_DURATION}" ] && { ! [[ "${CAPTURE_DURATION}" =~ ^[0-9]+$ ]] \
       || [ "$(( 10#${CAPTURE_DURATION} ))" -lt 1 ] || [ "$(( 10#${CAPTURE_DURATION} ))" -gt 86400 ]; }; then
    echo "✗ --duration takes a whole number of seconds from 1 to 86400, got '${CAPTURE_DURATION}'." >&2
    exit 1
  fi
  [ -z "${CAPTURE_DURATION}" ] || CAPTURE_DURATION="$(( 10#${CAPTURE_DURATION} ))"
  if [ -z "${CAPTURE_DURATION}" ] && ! [ -t 0 ]; then
    echo "✗ Without a terminal there is no Enter to stop the capture: give --duration SEC." >&2
    exit 1
  fi
  # --max-size is the capture's cap here (taranac); the logs keep their 20 MB.
  CAPTURE_MB="${CAPTURE_MB_DEFAULT}"
  if [ -n "${MAX_SIZE_GIVEN}" ]; then CAPTURE_MB="${MAX_LOG_MB}"; MAX_LOG_MB=20; fi
  read -r -a DIAG_LOG_SERVICES <<< "${CAPTURE_LOG_SERVICES[${PROTOCOL}]}"
fi
# The selectors go to the api's diag as separate arguments (never through a shell); the
# api validates them again. Here: a plain value, not an option, of a sane length.
for _sel in "--user:${DIAG_USER}" "--app:${DIAG_APP}"; do
  _v="${_sel#*:}"
  [ -z "${_v}" ] && continue
  if [ "${#_v}" -gt 255 ] || [[ "${_v}" == -* ]] || [[ "${_v}" =~ [[:cntrl:]] ]]; then
    echo "✗ ${_sel%%:*} takes a name or an id (at most 255 characters, no leading '-'), got '${_v}'." >&2
    exit 1
  fi
done
unset _sel _v
if [ -n "${DIAG_DEVICE}" ] && ! [[ "${DIAG_DEVICE}" =~ ^[0-9A-Fa-f:.]{2,45}$ ]]; then
  echo "✗ --device takes an IP address (192.0.2.41), got '${DIAG_DEVICE}'." >&2
  exit 1
fi

# The sections to run, in their order.
known_section() { [ -n "${DIAG_SECTION_FN[$1]:-}" ]; }
check_list() {  # <option> <list>
  local s
  for s in ${2//,/ }; do
    known_section "${s}" || { echo "✗ $1: no section '${s}'. The sections: ${DIAG_SECTIONS[*]}" >&2; exit 1; }
  done
}
[ -z "${ONLY}" ] || check_list --only "${ONLY}"
[ -z "${SKIP}" ] || check_list --skip "${SKIP}"
RUN=()
for s in "${DIAG_SECTIONS[@]}"; do
  if [ -n "${ONLY}" ] && [[ ",${ONLY}," != *",${s},"* ]]; then continue; fi
  if [ -n "${SKIP}" ] && [[ ",${SKIP}," == *",${s},"* ]]; then continue; fi
  # The protocol mode: the radius section (its rendered configuration) belongs to radius only.
  if [ -n "${PROTOCOL}" ] && [ "${PROTOCOL}" != radius ] && [ "${s}" = radius ] && [ -z "${ONLY}" ]; then continue; fi
  RUN+=("${s}")
done
[ "${#RUN[@]}" -gt 0 ] || { echo "✗ --only / --skip leave no section to collect." >&2; exit 1; }

case "${OUT_DIR}" in /*) ;; *) OUT_DIR="${CALLER_PWD}/${OUT_DIR}" ;; esac
OUT_NEW=""; [ -e "${OUT_DIR}" ] || OUT_NEW="${OUT_DIR}"   # created by this run: handed on under sudo
umask 077
mkdir -p "${OUT_DIR}" 2>/dev/null && [ -w "${OUT_DIR}" ] \
  || { echo "✗ Cannot write into ${OUT_DIR} — choose another directory with --out." >&2; exit 1; }

# ── Collect ──────────────────────────────────────────────────────────────────
STAMP="$(date -u +%Y%m%d-%H%M%S)"
BUNDLE="okyouin-diag-${STAMP}"
[ -z "${ONLY}" ] || BUNDLE="okyouin-diag-$(IFS=+; echo "${RUN[*]}")-${STAMP}"
[ -z "${PROTOCOL}" ] || BUNDLE="okyouin-diag-${PROTOCOL}${DIAG_DEVICE:+-${DIAG_DEVICE//[.:]/_}}-${STAMP}"
WORK="${OUT_DIR}/${BUNDLE}"
DIAG_TMP="$(mktemp -d)"
trap diag_cleanup EXIT
trap 'echo; echo "Interrupted — nothing was kept."; exit 130' INT TERM
mkdir -p "${WORK}"
DIAG_FINDINGS="${DIAG_TMP}/findings"; : > "${DIAG_FINDINGS}"

echo "OkYouIn diagnostic collector"
if [ -n "${PROTOCOL}" ]; then
  echo "  protocol : ${PROTOCOL}"
  echo "  device   : ${DIAG_DEVICE:-(any)}"
fi
echo "  sections : ${RUN[*]}"
[ -n "${PROTOCOL}" ] || echo "  window   : ${SINCE}"
[ -z "${DIAG_USER}${DIAG_APP}${DIAG_DEVICE}" ] \
  || echo "  narrowed : ${DIAG_USER:+user=${DIAG_USER} }${DIAG_APP:+app=${DIAG_APP} }${DIAG_DEVICE:+device=${DIAG_DEVICE}} (the facts section)"
[ -z "${HOST_FILTER_LOGS}" ] \
  || echo "  logs     : --host-filter-logs — a log the api's filter cannot clear ships through this host's filter only"
echo "  bundle   : ${HERE}"
echo

# Does Docker answer at all? (Without it the container sections say so once, in host.)
DIAG_DOCKER=""
[ -n "$(diag_t docker info --format '{{.ServerVersion}}' 2>/dev/null || true)" ] && DIAG_DOCKER=1

write_filters
learn_secrets

# The protocol mode: the capture first; its window then drives the logs and the facts.
if [ -n "${PROTOCOL}" ]; then
  capture_run || exit 1
  DIAG_LOG_SINCE="${CAPTURE_STARTED}"; DIAG_LOG_UNTIL="${CAPTURE_ENDED}"
  _secs=$(( $(date -u -d "${CAPTURE_ENDED}" +%s) - $(date -u -d "${CAPTURE_STARTED}" +%s) ))
  SINCE_MIN=$(( _secs / 60 + 2 ))          # winbind's log files touched in the window (-mmin)
  SINCE="${CAPTURE_STARTED} .. ${CAPTURE_ENDED}"
  unset _secs
  echo
fi

DIAG_SECTION_DIR="${WORK}"
{
  echo "collected_at   : $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if [ -n "${PROTOCOL}" ]; then
    echo "window         : ${SINCE} (the capture, UTC)"
    echo "protocol       : ${PROTOCOL}"
    echo "device         : ${DIAG_DEVICE:-(any)}"
  else
    echo "window         : ${SINCE} (${SINCE_MIN} min)"
  fi
  echo "sections       : ${RUN[*]}"
  echo "host           : $(hostname 2>/dev/null || echo unknown)"
  echo "host_kernel    : $(uname -sr)"
  [ -f "${HERE}/VERSION" ] && echo "okyouin_version: $(tr -d '[:space:]' < "${HERE}/VERSION") (bundle files)"
  echo "version_pin    : $(env_val OKYOUIN_VERSION) (.env OKYOUIN_VERSION)"
  echo "host_time      : $(date '+%Y-%m-%d %H:%M:%S %Z %z')"
  echo "docker         : $(type hc_docker_version >/dev/null 2>&1 && hc_docker_version || true), compose $(type hc_compose_version >/dev/null 2>&1 && hc_compose_version || true)"
  echo "NOTE           : container log lines carry Docker's UTC timestamps; a container's own times may be in the host zone."
  echo
  echo "--- containers ---"
  diag_t docker ps -a --filter "name=okyouin" --format '{{.Names}}\t{{.Status}}\t{{.Image}}' 2>/dev/null || true
} | diag_put environment.txt

for s in "${RUN[@]}"; do
  echo "→ ${s}: ${DIAG_SECTION_DESC[${s}]}"
  DIAG_SECTION_DIR="${WORK}/${s}"
  mkdir -p "${DIAG_SECTION_DIR}"
  rc=0
  ( set +e; "${DIAG_SECTION_FN[${s}]}" "${DIAG_SECTION_DIR}" ) 2> "${DIAG_TMP}/stderr.${s}" || rc=$?
  if [ -s "${DIAG_TMP}/stderr.${s}" ]; then diag_put errors.txt < "${DIAG_TMP}/stderr.${s}"; fi
  [ "${rc}" -eq 0 ] || diag_finding "${s}" "The ${s} section stopped early (exit ${rc}); what it collected is kept, its errors are in ${s}/errors.txt."
  rmdir "${DIAG_SECTION_DIR}" 2>/dev/null || true
done
# Not in the protocol mode: a short capture window rarely has a line of every container, and the
# finding came in nearly every capture (D2 side note; taranac falls back silently there too).
if [ -z "${PROTOCOL}" ] && [ -s "${DIAG_TMP}/logs-tail-only" ]; then
  diag_finding logs "No log line in the window for $(paste -sd' ' - < "${DIAG_TMP}/logs-tail-only" | sed 's/\.log//g'): their last 200 lines are included instead."
fi
[ -z "${PROTOCOL}" ] || capture_verdicts

diag_final_check

# ── summary.txt ──────────────────────────────────────────────────────────────
describe() {  # <relpath>
  local i
  for i in "${!DIAG_DESC_GLOBS[@]}"; do
    # shellcheck disable=SC2053  # the glob is a pattern on purpose
    if [[ "$1" == ${DIAG_DESC_GLOBS[$i]} ]]; then printf '%s' "${DIAG_DESC_TEXTS[$i]}"; return 0; fi
  done
  case "$1" in
    */errors.txt) printf 'what the section printed on errors' ;;
    environment.txt) printf 'versions, containers, the window' ;;
  esac
}
SUMMARY="${WORK}/summary.txt"
{
  echo "OkYouIn diagnostic bundle"
  echo "========================="
  echo
  echo "collected : $(date -u +%Y-%m-%dT%H:%M:%SZ) on $(hostname 2>/dev/null || echo unknown)"
  echo "version   : $(tr -d '[:space:]' < "${HERE}/VERSION" 2>/dev/null || echo unknown) (bundle), $(v="$(env_val OKYOUIN_VERSION)"; echo "${v:-no}") (.env pin)"
  echo "window    : ${SINCE}"
  if [ -n "${PROTOCOL}" ]; then
    echo "protocol  : ${PROTOCOL}"
    echo "device    : ${DIAG_DEVICE:-(any)}"
    echo "packets   : $([ -n "${CAPTURE_RAN}" ] && echo "${CAPTURE_PKTS}" || echo "not captured")"
  fi
  [ -z "${DIAG_USER}${DIAG_APP}${DIAG_DEVICE}" ] \
    || echo "narrowed  : ${DIAG_USER:+user=${DIAG_USER} }${DIAG_APP:+app=${DIAG_APP} }${DIAG_DEVICE:+device=${DIAG_DEVICE}}"
  echo "sections  : ${RUN[*]}"
  echo
  echo "Findings"
  echo "--------"
  if [ -s "${DIAG_FINDINGS}" ]; then
    while IFS=$'\t' read -r tag text; do
      printf '%s\n' "${text}" | fold -s -w 66 \
        | awk -v t="[${tag}]" 'NR == 1 { printf "  %-10s %s\n", t, $0; next } { print "             " $0 }'
    done < "${DIAG_FINDINGS}"
  else
    echo "  Nothing wrong noticed. The files below still tell support what this node looks like."
  fi
  echo
  echo "Contents"
  echo "--------"
  ( cd "${WORK}" && find . -type f ! -name summary.txt | sed 's|^\./||' | sort ) | while IFS= read -r item; do
    d="$(describe "${item}")"
    if [ -n "${d}" ]; then echo "  ${item}  — ${d}"; else echo "  ${item}"; fi
  done
  echo
  echo "Note on secrets: no password, shared secret, key, token, cookie or TOTP seed is"
  echo "included; where one appeared in a log or a configuration file it reads <MASKED>"
  echo "(<redacted:…> where the api's filter found a secret stored in the database)."
  echo "facts/ holds stored secrets only as set / length / a keyed 12-hex fingerprint."
  echo "secrets/master_key and private keys are never read into the archive. Usernames,"
  echo "IP addresses and host names are included."
  if [ -s "${DIAG_TMP}/logs-hostfiltered.all" ]; then
    echo
    echo "EXCEPT: $(paste -sd' ' - < "${DIAG_TMP}/logs-hostfiltered.all") passed this host's filter"
    echo "only (--host-filter-logs; the api's filter could not run). Secrets only the database"
    echo "knows (LDAP bind passwords, OIDC/SAML client secrets, TOTP seeds) may remain in them."
  fi
  if [ -f "${WORK}/capture/capture.pcap" ]; then
    echo
    echo "Note on the capture: capture/capture.pcap is the RAW traffic of the window, as"
    echo "captured (it is binary: the text filters above do not apply to it; a file in which"
    echo "a known secret value appears in clear is still left out). RADIUS hides User-Password"
    echo "and the MS-CHAP fields only with the shared secret, which is NOT in this archive;"
    echo "HTTPS payloads are encrypted. Share the archive with support only."
  fi
  if [ -f "${WORK}/capture/decoded.txt" ]; then
    echo
    echo "capture/decoded.txt is the same traffic decoded inside the api, which holds the"
    echo "shared secrets: each request and answer checked against them, credential"
    echo "attributes as <present, N bytes>, no secret value (keyed fingerprints only)."
  fi
} > "${SUMMARY}"

ARCHIVE="${OUT_DIR}/${BUNDLE}.tar.gz"
tar -czf "${ARCHIVE}" -C "${OUT_DIR}" "${BUNDLE}" || { echo "✗ Could not write ${ARCHIVE}." >&2; exit 1; }
chmod 600 "${ARCHIVE}" 2>/dev/null || true
HANDED_TO="$(diag_hand_to_sudo_user "${ARCHIVE}" "${OUT_NEW}")"
DIAG_DONE=1
echo
cat "${SUMMARY}"
rm -rf "${WORK}"
echo
echo "Archive: ${ARCHIVE}  ($(du -h "${ARCHIVE}" | cut -f1))"
[ -z "${HANDED_TO}" ] || echo "         owned by ${HANDED_TO} (the user who called sudo), mode 0600"
if [ -s "${DIAG_TMP}/logs-hostfiltered.all" ]; then
  echo
  echo "⚠  HOST FILTER ONLY (--host-filter-logs): $(paste -sd' ' - < "${DIAG_TMP}/logs-hostfiltered.all")"
  echo "   did not pass the api's filter of the secrets stored in the database. LDAP bind"
  echo "   passwords and other secrets only the database knows may be in them: read them"
  echo "   before you send the archive."
fi
if [ -n "${PROTOCOL}" ] && [ -n "${CAPTURE_RAN}" ] && [ "${CAPTURE_PKTS}" -eq 0 ]; then
  # Not "send this to support": that is how a useless archive gets mailed and a day lost (taranac).
  echo
  echo "⚠  DO NOT SEND THIS ONE — it captured no traffic (see the finding above)."
  echo "   Reproduce the problem while the collector is running, then collect again."
else
  echo "Send this file to support."
fi
exit 0
