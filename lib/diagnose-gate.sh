#!/usr/bin/env bash
# Single-quoted python / sh -c scripts run inside the containers on purpose; sections are called by name.
# shellcheck disable=SC2016,SC2329
# =============================================================================
# diagnose-gate.sh — the Oky-Gate host's diagnostic collector:
#
#   sudo ./oky-gate-install.sh diagnose                  everything, logs of the last 24 h
#   sudo ./oky-gate-install.sh diagnose --since 2h
#   sudo ./oky-gate-install.sh diagnose --capture 60     + tcpdump on the gate's public port(s) for 60 s
#
# Run by gate/oky-gate-install.sh (OKY_GATE_DIR = its directory). Like ./okyouin diagnose on a
# core node it hands back ONE archive (<gate dir>/diagnostics/oky-gate-diag-<UTC>.tar.gz) and prints
# what it noticed in plain words. It only reads: the host, Docker, the gate's directory and its two
# containers (docker exec of read-only commands). Nothing is started, pulled, restarted or written
# outside the output directory; sudo only for tcpdump (--capture).
#
#   host/        OS, resources, clock + NTP, Docker
#   containers/  gate-agent and gate-web: state, health, restarts, image + version, clock skew
#   gate/        the agent's status.json (state, versions, pins), trust: the pinned core certificate's
#                facts, the gate identity certificate's facts, which state files exist (names only)
#   config/      .env (secrets masked), the agents' OKY_GATE_* settings, the compose file, nginx -T
#   tls/         the browser certificate's facts, the one actually served, its files (names, modes)
#   network/     listening ports, addresses, routes, DNS; reachability of the core FROM THIS HOST and
#                FROM THE AGENT CONTAINER: DNS, TCP connect, TLS handshake (peer certificate vs the pin)
#   logs/        both containers' logs of the window (--since), newest --max-size MB each
#   capture/     --capture SEC only: tcpdump on the gate's public port(s), the raw pcap
#
# SECRETS — the filter is diagnose-common.sh's (the same as ./okyouin diagnose). A gate host has no
# api container and no database, so there is no `diag scrub` and no DB scrub: the host's filter is
# the whole filter. It learns every secret-named value of .env and of the two containers'
# environments, passwords inside URLs and the join token (join/join.token), and applies the
# patterns (tokens, cookies, JWTs, Authorization headers, …). Never read into the archive: the
# gate's identity key (identity/key.pem), the browser key (tls/key.pem), the join token, the
# enrolled token's hash, container environments as such. The final check drops a file in which a
# learned value or a private-key header survived. summary.txt says all this.
#
# EXIT  0 = the archive was written; 1 = refused (an option, the output directory).
# =============================================================================
set -euo pipefail

LIB="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
GATE_DIR="${OKY_GATE_DIR:-$(cd "${LIB}/../gate" 2>/dev/null && pwd || echo "${LIB}/../gate")}"
BUNDLE_ROOT="$(cd "${GATE_DIR}/.." && pwd)"
ENV_FILE="${GATE_DIR}/.env"
CALLER_PWD="${OKYOUIN_CALLER_PWD:-${PWD}}"
SELF="${OKY_GATE_CMD:-./oky-gate-install.sh} diagnose"
# How a finding names the gate's commands: the wrapper (`./okyouin gate`, elevates itself) or the script with sudo.
GATE_CMD="${OKY_GATE_CMD:-sudo ./oky-gate-install.sh}"

for f in diagnose-common.sh host-checks.sh; do
  [ -f "${LIB}/${f}" ] || { echo "✗ ${f} is missing from the bundle's lib/ (${LIB}). Unpack the complete release bundle again." >&2; exit 1; }
done
# shellcheck source=lib/diagnose-common.sh
. "${LIB}/diagnose-common.sh"
# shellcheck source=lib/host-checks.sh
. "${LIB}/host-checks.sh"

SINCE="24h"; OUT_DIR="${GATE_DIR}/diagnostics"; MAX_LOG_MB=20; CAPTURE_SEC=""; CAPTURE_MB=100
DIAG_TIMEOUT="${OKYOUIN_DIAG_TIMEOUT:-30}"
DIAG_MINLEN=6
GATE_TCPDUMP="${OKYOUIN_DIAG_TCPDUMP:-tcpdump}"

usage() {
  cat <<EOF
Usage: ${SELF} [--since 24h] [--out DIR] [--max-size MB] [--capture SEC]

  Collects what support needs to explain a problem of THIS Oky-Gate into ONE archive
  (${GATE_DIR}/diagnostics/oky-gate-diag-<UTC>.tar.gz) and prints what it noticed. Read-only.

  --since N[m|h|d]  the logs' window (default 24h)
  --out DIR         where the archive goes (default: diagnostics/ beside the installer)
  --max-size MB     each container's log: its newest MB at most (default 20)
  --capture SEC     also capture the traffic on the gate's public HTTPS port(s) for SEC seconds
                    (1..3600; tcpdump, root or sudo -n). Reproduce the problem meanwhile.

  No secret leaves the host: the values of .env, of the containers' environments and the join
  token are masked, keys are never read; a raw capture (--capture) is the exception: it is the
  traffic as captured (HTTPS, so encrypted). Send the archive to support.
EOF
}
need_value() { [ $# -ge 2 ] && [ -n "$2" ] || { echo "✗ $1 needs a value." >&2; usage >&2; exit 1; }; }
while [ $# -gt 0 ]; do
  case "$1" in
    --since)    need_value "$@"; SINCE="$2"; shift 2 ;;
    --out)      need_value "$@"; OUT_DIR="$2"; shift 2 ;;
    --max-size) need_value "$@"; MAX_LOG_MB="$2"; shift 2 ;;
    --capture)  need_value "$@"; CAPTURE_SEC="$2"; shift 2 ;;
    --protocol|--device|--duration|--user|--app|--ha|--host-filter-logs)
      echo "✗ $1 belongs to ./okyouin diagnose on the core. On a gate: --since, --out, --max-size, --capture SEC." >&2; exit 1 ;;
    -h|--help)  usage; exit 0 ;;
    *) echo "✗ Unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done
if ! [[ "${SINCE}" =~ ^([0-9]+)([mhd])$ ]] || [ "$(( 10#${BASH_REMATCH[1]} ))" -eq 0 ]; then
  echo "✗ --since takes a number with m, h or d (90m, 24h, 7d), got '${SINCE}'." >&2; exit 1
fi
case "${BASH_REMATCH[2]}" in
  m) SINCE_MIN="$(( 10#${BASH_REMATCH[1]} ))" ;;
  h) SINCE_MIN="$(( 10#${BASH_REMATCH[1]} * 60 ))" ;;
  d) SINCE_MIN="$(( 10#${BASH_REMATCH[1]} * 1440 ))" ;;
esac
if ! [[ "${MAX_LOG_MB}" =~ ^[0-9]+$ ]] || [ "$(( 10#${MAX_LOG_MB} ))" -lt 1 ] || [ "$(( 10#${MAX_LOG_MB} ))" -gt 1024 ]; then
  echo "✗ --max-size takes a whole number of MB from 1 to 1024, got '${MAX_LOG_MB}'." >&2; exit 1
fi
MAX_LOG_MB="$(( 10#${MAX_LOG_MB} ))"
if [ -n "${CAPTURE_SEC}" ]; then
  if ! [[ "${CAPTURE_SEC}" =~ ^[0-9]+$ ]] || [ "$(( 10#${CAPTURE_SEC} ))" -lt 1 ] || [ "$(( 10#${CAPTURE_SEC} ))" -gt 3600 ]; then
    echo "✗ --capture takes a whole number of seconds from 1 to 3600, got '${CAPTURE_SEC}'." >&2; exit 1
  fi
  CAPTURE_SEC="$(( 10#${CAPTURE_SEC} ))"
fi
case "${OUT_DIR}" in /*) ;; *) OUT_DIR="${CALLER_PWD}/${OUT_DIR}" ;; esac
OUT_NEW=""; [ -e "${OUT_DIR}" ] || OUT_NEW="${OUT_DIR}"   # created by this run: handed on under sudo
umask 077
mkdir -p "${OUT_DIR}" 2>/dev/null && [ -w "${OUT_DIR}" ] \
  || { echo "✗ Cannot write into ${OUT_DIR} — run with sudo, or choose another directory with --out." >&2; exit 1; }

# ── Small helpers ────────────────────────────────────────────────────────────
envv() {  # <key> → the .env value (last one wins), quotes stripped
  [ -f "${ENV_FILE}" ] || return 0
  grep -aE "^[[:space:]]*(export[[:space:]]+)?$1=" "${ENV_FILE}" 2>/dev/null | tail -1 \
    | sed -E 's/^[^=]*=//; s/^"(.*)"$/\1/; s/^'"'"'(.*)'"'"'$/\1/' | tr -d '\r' || true
}
PROJECT="$(envv OKY_GATE_PROJECT)"; PROJECT="${PROJECT:-${OKY_GATE_PROJECT:-okyouin-gate}}"
# The container of a compose service of the gate's project; else the names of the dev stack.
declare -A GATE_CT=()
gate_find() {  # <service>
  local id name dev
  id="$(diag_t docker ps -aq --filter "label=com.docker.compose.project=${PROJECT}" \
          --filter "label=com.docker.compose.service=$1" 2>/dev/null | head -1 || true)"
  if [ -n "${id}" ]; then
    name="$(diag_t docker inspect -f '{{.Name}}' "${id}" 2>/dev/null || true)"; name="${name#/}"
    [ -z "${name}" ] || { printf '%s' "${name}"; return 0; }
  fi
  case "$1" in gate-agent) dev=okyouin-gate-dev ;; *) dev=okyouin-gate-web-dev ;; esac
  if diag_t docker inspect -f '{{.Name}}' "${dev}" >/dev/null 2>&1; then printf '%s' "${dev}"; return 0; fi
  return 1
}
ct_running() { diag_t docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null | grep -q true; }
# The containers' environment, one KEY=VALUE per line (read, never written out as such).
ct_env() { diag_t docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$1" 2>/dev/null || true; }
# A setting: .env first, else the agent container's environment.
setting() {  # <key>
  local v; v="$(envv "$1")"
  if [ -z "${v}" ] && [ -n "${GATE_CT[gate-agent]:-}" ]; then
    v="$(ct_env "${GATE_CT[gate-agent]}" | sed -n "s/^$1=//p" | tail -1)"
  fi
  printf '%s' "${v}"
}
# A file of a container (the public certificates of the state volume), on stdout.
ct_cat() { diag_t docker exec "$1" sh -c 'cat "$1" 2>/dev/null' sh "$2" 2>/dev/null; }
cert_facts() {  # stdin: a PEM certificate → its facts (never a key: x509 reads the certificate only)
  local f="${DIAG_TMP}/cert.$$"
  cat > "${f}"
  if ! openssl x509 -in "${f}" -noout 2>/dev/null; then echo "  (not a readable certificate)"; rm -f "${f}"; return 1; fi
  printf '  subject     : %s\n' "$(openssl x509 -in "${f}" -noout -subject 2>/dev/null | sed 's/^subject=[[:space:]]*//')"
  printf '  issuer      : %s\n' "$(openssl x509 -in "${f}" -noout -issuer 2>/dev/null | sed 's/^issuer=[[:space:]]*//')"
  printf '  san         : %s\n' "$(openssl x509 -in "${f}" -noout -ext subjectAltName 2>/dev/null | tail -n +2 | sed 's/^[[:space:]]*//' | paste -sd' ' -)"
  printf '  not_before  : %s\n' "$(openssl x509 -in "${f}" -noout -startdate 2>/dev/null | cut -d= -f2)"
  printf '  not_after   : %s\n' "$(openssl x509 -in "${f}" -noout -enddate 2>/dev/null | cut -d= -f2)"
  printf '  key         : %s\n' "$(openssl x509 -in "${f}" -noout -text 2>/dev/null | grep -m1 -E 'Public Key Algorithm|Public-Key' | sed 's/^[[:space:]]*//')"
  printf '  sha256      : %s\n' "$(cert_sha "${f}")"
  printf '  in_chain    : %s certificate(s)\n' "$(grep -c -- '-----BEGIN CERTIFICATE-----' "${f}")"
  rm -f "${f}"
}
cert_sha() { openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2 | tr -d ':' | tr 'A-F' 'a-f'; }
cert_days_left() {  # <pem file> → whole days until not_after (negative = expired)
  local na; na="$(date -d "$(openssl x509 -in "$1" -noout -enddate 2>/dev/null | cut -d= -f2)" +%s 2>/dev/null || echo "")"
  [ -n "${na}" ] && echo $(( (na - $(date +%s)) / 86400 ))
}
# The core's address → host and port (https default 443, http 80).
core_host() {
  local hp; hp="$(printf '%s' "$1" | sed -E 's#^[a-zA-Z]+://##; s#/.*$##; s#^.*@##')"
  case "${hp}" in \[*) hp="${hp#\[}"; printf '%s' "${hp%%]*}" ;; *) printf '%s' "${hp%%:*}" ;; esac
}
core_port() {
  local hp p; hp="$(printf '%s' "$1" | sed -E 's#^[a-zA-Z]+://##; s#/.*$##; s#^.*@##')"
  p="$(printf '%s' "${hp}" | sed -nE 's#^.*\]:([0-9]+)$#\1#p; s#^[^]:]*:([0-9]+)$#\1#p')"
  if [ -n "${p}" ]; then printf '%s' "${p}"; elif [[ "$1" == http://* ]]; then printf 80; else printf 443; fi
}

# ── Sections ─────────────────────────────────────────────────────────────────
sec_host() {
  {
    echo "hostname   : $(hostname 2>/dev/null || echo unknown)"
    echo "kernel     : $(uname -srmv 2>/dev/null)"
    [ -r /etc/os-release ] && echo "os         : $(. /etc/os-release; printf '%s (%s %s)' "${PRETTY_NAME:-?}" "${ID:-?}" "${VERSION_ID:-?}")"
    echo "virt       : $(systemd-detect-virt 2>/dev/null || echo none/unknown)"
    echo "uptime     : $(uptime 2>/dev/null)"
    echo "cpus       : $(nproc 2>/dev/null || echo ?)"
    echo "user       : $(id -un 2>/dev/null) (uid $(id -u))"
    echo "gate_dir   : ${GATE_DIR}"
  } | diag_put os.txt
  {
    echo "--- disk (df -hP) ---"; df -hP / "${GATE_DIR}" /var/lib/docker 2>/dev/null | awk '!seen[$0]++'
    echo; echo "--- memory (free -m) ---"; free -m 2>/dev/null || head -5 /proc/meminfo 2>/dev/null
    echo; echo "--- load ---"; cat /proc/loadavg 2>/dev/null
  } | diag_put resources.txt
  {
    echo "local      : $(date '+%Y-%m-%d %H:%M:%S %Z %z')"
    echo "utc        : $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    echo "zone name  : $(hc_timezone 2>/dev/null || true)"
    if command -v timedatectl >/dev/null 2>&1; then
      echo; echo "--- timedatectl show ---"
      timedatectl show 2>/dev/null | grep -E '^(Timezone|LocalRTC|CanNTP|NTP|NTPSynchronized|TimeUSec)=' || true
    fi
    if command -v chronyc >/dev/null 2>&1; then echo; echo "--- chronyc tracking ---"; diag_t chronyc tracking 2>/dev/null || true; fi
  } | diag_put time.txt
  {
    echo "--- docker version ---"; diag_t docker version 2>&1 || true
    echo; echo "--- docker compose version ---"; diag_t docker compose version 2>&1 || true
    echo; echo "--- docker info (selected) ---"
    diag_t docker info --format 'server={{.ServerVersion}} os={{.OperatingSystem}} kernel={{.KernelVersion}}
storage={{.Driver}} root={{.DockerRootDir}} logging={{.LoggingDriver}}
http_proxy={{.HTTPProxy}} https_proxy={{.HTTPSProxy}} no_proxy={{.NoProxy}}' 2>&1 || true
  } | diag_put docker.txt
  local v free sync
  v="$(hc_docker_version 2>/dev/null || true)"
  [ -n "${v}" ] || diag_finding docker "Docker does not answer here (no server version): every container fact is missing. Is the daemon running, and does this account may use it (run with sudo)?"
  free="$(hc_free_mb /var/lib/docker 2>/dev/null || hc_free_mb / 2>/dev/null || true)"
  if [ -n "${free}" ] && [ "${free}" -lt 1024 ]; then
    diag_finding disk "Only ${free} MiB free under /var/lib/docker: the containers' logs and the agent's state can no longer be written below that."
  fi
  sync="$(hc_clock_synced 2>/dev/null || true)"
  [ "${sync}" != "no" ] || diag_finding clock "The clock is not NTP-synchronised (timedatectl): the core accepts the gate's signatures only within ±300 s of its own clock."
  return 0
}

sec_containers() {
  local svc ct st health rc skew now t ver
  {
    echo "compose project: ${PROJECT}"
    diag_t docker ps -a --filter "label=com.docker.compose.project=${PROJECT}" --format '{{.Names}}\t{{.Status}}\t{{.Image}}\t{{.Ports}}' 2>/dev/null || true
    for svc in gate-agent gate-web; do
      [ -n "${GATE_CT[${svc}]:-}" ] || echo "${svc}: NO CONTAINER"
    done
  } | diag_put ps.txt
  for svc in gate-agent gate-web; do
    ct="${GATE_CT[${svc}]:-}"
    if [ -z "${ct}" ]; then
      diag_finding containers "The ${svc} container does not exist (compose project ${PROJECT}). The gate is not installed or was removed: ${GATE_CMD} status says which."
      continue
    fi
    {
      diag_t docker inspect -f 'name          : {{.Name}}
service       : '"${svc}"'
image         : {{.Config.Image}}
image_id      : {{.Image}}
created       : {{.Created}}
status        : {{.State.Status}}
running       : {{.State.Running}}
started_at    : {{.State.StartedAt}}
finished_at   : {{.State.FinishedAt}}
exit_code     : {{.State.ExitCode}}
oom_killed    : {{.State.OOMKilled}}
restart_count : {{.RestartCount}}
restart_policy: {{.HostConfig.RestartPolicy.Name}}
health        : {{if .State.Health}}{{.State.Health.Status}} (failing streak {{.State.Health.FailingStreak}}){{else}}-{{end}}
health_log    :{{if .State.Health}}{{range .State.Health.Log}}
  {{.Start}} exit={{.ExitCode}} {{printf "%.200s" .Output}}{{end}}{{end}}' "${ct}" 2>&1 || true
      ver="$(diag_t docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.version"}}' \
             "$(diag_t docker inspect -f '{{.Image}}' "${ct}" 2>/dev/null)" 2>/dev/null || true)"
      echo "image_version : ${ver:--}"
    } | diag_put "${svc}.txt"
    st="$(diag_t docker inspect -f '{{.State.Status}}' "${ct}" 2>/dev/null || echo unknown)"
    health="$(diag_t docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "${ct}" 2>/dev/null || true)"
    rc="$(diag_t docker inspect -f '{{.RestartCount}}' "${ct}" 2>/dev/null || echo 0)"
    if [ "${st}" != running ]; then
      diag_finding containers "${ct} (${svc}) is ${st}, not running: containers/${svc}.txt has its exit code, logs/${ct}.log its last words."
    elif [ "${health}" = unhealthy ]; then
      diag_finding containers "${ct} (${svc}) runs but is UNHEALTHY: containers/${svc}.txt has the health checks' output."
    fi
    case "${rc}" in ''|*[!0-9]*) ;; 0) ;; *) diag_finding containers "${ct} (${svc}) was restarted ${rc} time(s) by Docker: it crashed or failed its health check." ;; esac
    if [ "${st}" = running ]; then
      now="$(date -u +%s)"; t="$(diag_t docker exec "${ct}" date -u +%s 2>/dev/null | tr -d '[:space:]' || true)"
      case "${t}" in
        ''|*[!0-9]*) echo "clock: not read" ;;
        *) skew=$(( t - now )); echo "clock: container $(date -u -d "@${t}" +%Y-%m-%dT%H:%M:%SZ), host $(date -u -d "@${now}" +%Y-%m-%dT%H:%M:%SZ), skew ${skew} s" ;;
      esac | diag_put "${svc}-clock.txt"
    fi
  done
  return 0
}

_STATUS_PY='import json, sys
try:
    print(json.dumps(json.load(open("/var/lib/oky-gate/status.json")), indent=2, sort_keys=True))
except Exception as exc:
    print("no status.json yet (%s)" % type(exc).__name__)'
_STATE_LS_PY='import os, stat, time
root = "/var/lib/oky-gate"
for d, _, files in os.walk(root):
    for n in sorted(files):
        p = os.path.join(d, n); s = os.stat(p)
        print("%s %6d %s %s" % (stat.filemode(s.st_mode), s.st_size,
              time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(s.st_mtime)), os.path.relpath(p, root)))'
sec_gate() {
  local ag="${GATE_CT[gate-agent]:-}" status state msg pin trust pem sha jt
  if [ -z "${ag}" ] || ! ct_running "${ag}"; then
    echo "The gate agent is not running: its status.json, pins and identity were not read (they live in its volume)." | diag_put status.txt
    return 0
  fi
  status="$(diag_t docker exec "${ag}" python -c "${_STATUS_PY}" 2>&1 || true)"
  printf '%s\n' "${status}" | diag_put status.txt
  state="$(printf '%s\n' "${status}" | sed -nE 's/^  "state": "([^"]*)".*/\1/p' | head -1)"
  msg="$(printf '%s\n' "${status}" | sed -nE 's/^  "message": "(.*)",?$/\1/p' | head -1 | cut -c1-300)"
  pin="$(printf '%s\n' "${status}" | sed -nE 's/^  "core_pin_sha256": "([^"]*)".*/\1/p' | head -1)"
  trust="$(printf '%s\n' "${status}" | sed -nE 's/^  "core_trust": "([^"]*)".*/\1/p' | head -1)"
  printf '%s' "${pin}" > "${DIAG_TMP}/pin"
  case "${state}" in
    RUNNING) ;;
    '') diag_finding gate "The agent reports no state yet (gate/status.txt): it has not finished starting, or its status file is unreadable." ;;
    *)  diag_finding gate "The agent's state is ${state}$( [ -z "${msg}" ] || printf ': %s' "${msg}" | diag_scrub). ${GATE_CMD} status prints what to do about it; network/reachability.txt shows whether the core answers from here." ;;
  esac
  {
    echo "core_trust      : ${trust:--} (pin = the core's certificate pinned on first contact; ca = checked against trust/ca.pem; any = nothing checked)"
    echo "core_pin_sha256 : ${pin:-(none)}"
    echo "reset_trust     : $(diag_t docker exec "${ag}" sh -c 'test -e /var/lib/oky-gate/reset-trust && echo "PENDING (the next start forgets the pin)" || echo no' 2>/dev/null || echo '?')"
    echo
    echo "--- the pinned core certificate (identity/core.pem) ---"
    pem="$(ct_cat "${ag}" /var/lib/oky-gate/identity/core.pem || true)"
    if [ -n "${pem}" ]; then printf '%s\n' "${pem}" | cert_facts; else echo "  (none)"; fi
    echo
    echo "--- this gate's identity certificate (identity/cert.pem; its key is never read) ---"
    pem="$(ct_cat "${ag}" /var/lib/oky-gate/identity/cert.pem || true)"
    if [ -n "${pem}" ]; then printf '%s\n' "${pem}" | cert_facts; else echo "  (none: not enrolled)"; fi
    echo "  fingerprint : $(ct_cat "${ag}" /var/lib/oky-gate/identity/fingerprint | head -c 128 || true)"
    echo "  core_version: $(ct_cat "${ag}" /var/lib/oky-gate/identity/core-version | head -c 64 || true)"
    if [ -f "${GATE_DIR}/trust/ca.pem" ]; then
      echo; echo "--- trust/ca.pem (--core-trust ca) ---"; cert_facts < "${GATE_DIR}/trust/ca.pem"
    fi
    echo
    jt="$(diag_t docker exec "${ag}" sh -c 'f="${OKY_GATE_JOIN_TOKEN_FILE:-/etc/oky-gate/join/join.token}"; if [ -s "$f" ]; then echo "present ($(wc -c < "$f") bytes: not redeemed yet)"; elif [ -e "$f" ]; then echo "blank (redeemed)"; else echo absent; fi' 2>/dev/null || echo '?')"
    echo "join file       : ${jt} — its value is never collected"
    echo
    echo "--- the state volume (names, modes, sizes: no content) ---"
    diag_t docker exec "${ag}" python -c "${_STATE_LS_PY}" 2>&1 || true
  } | diag_put trust.txt
  return 0
}

sec_config() {
  local ct svc k v line
  if [ -f "${ENV_FILE}" ]; then
    # Secret-named values masked here already (the value filter masks them anyway).
    while IFS= read -r line || [ -n "${line}" ]; do
      k="${line%%=*}"
      if [ "${k}" != "${line}" ] && is_secret_key "${k#export }"; then printf '%s=<MASKED>\n' "${k}"; else printf '%s\n' "${line}"; fi
    done < "${ENV_FILE}" | diag_put env.txt
  else
    echo "(no ${ENV_FILE}: the gate was not installed by oky-gate-install.sh here; the containers' settings below are what counts)" | diag_put env.txt
  fi
  for svc in gate-agent gate-web; do
    ct="${GATE_CT[${svc}]:-}"; [ -n "${ct}" ] || continue
    ct_env "${ct}" | while IFS= read -r line; do
      k="${line%%=*}"; v="${line#*=}"
      case "${k}" in OKY_GATE_*|OKYOUIN_*|TZ|HTTP_PROXY|HTTPS_PROXY|NO_PROXY|http_proxy|https_proxy|no_proxy) ;; *) continue ;; esac
      if is_secret_key "${k}"; then printf '%s=<MASKED> (set, %d chars)\n' "${k}" "${#v}"; else printf '%s=%s\n' "${k}" "${v}"; fi
    done | diag_put "${svc}-settings.txt"
  done
  [ ! -f "${GATE_DIR}/docker-compose.gate.yml" ] || diag_put docker-compose.gate.yml < "${GATE_DIR}/docker-compose.gate.yml"
  {
    echo "bundle VERSION : $(tr -d '[:space:]' < "${BUNDLE_ROOT}/VERSION" 2>/dev/null || echo '?')"
    echo "compose override: $(envv OKY_GATE_COMPOSE_OVERRIDE)"
    echo; echo "--- sha256 of the gate's bundle files ---"
    ( cd "${GATE_DIR}" && sha256sum oky-gate-install.sh docker-compose.gate.yml 2>/dev/null ) || true
    ( cd "${BUNDLE_ROOT}" && sha256sum lib/diagnose-gate.sh lib/diagnose-common.sh lib/host-checks.sh lib/images.sh 2>/dev/null ) || true
  } | diag_put bundle.txt
  ct="${GATE_CT[gate-web]:-}"
  if [ -n "${ct}" ] && ct_running "${ct}"; then
    diag_t docker exec "${ct}" nginx -T -c /etc/nginx/gate-nginx.conf 2>&1 | diag_put nginx-T.txt
  fi
  return 0
}

sec_tls() {
  local cert="${GATE_DIR}/tls/cert.pem" web="${GATE_CT[gate-web]:-}" tmp="${DIAG_TMP}/tls.cert" served host port bind days a b
  : > "${tmp}"
  if [ -r "${cert}" ]; then cat "${cert}" > "${tmp}"
  elif [ -n "${web}" ] && ct_running "${web}"; then ct_cat "${web}" /etc/oky-gate/tls/cert.pem > "${tmp}" || true; fi
  host="$(setting OKY_GATE_PUBLIC_HOST)"
  port="$(setting OKY_GATE_HTTPS_PORT)"; bind="$(setting OKY_GATE_HTTPS_BIND)"
  if [ -n "${web}" ] && [ -z "${port}" ]; then
    port="$(diag_t docker port "${web}" 8443/tcp 2>/dev/null | head -1 | sed -E 's/.*:([0-9]+)$/\1/')"
    bind="$(diag_t docker port "${web}" 8443/tcp 2>/dev/null | head -1 | sed -E 's/:[0-9]+$//; s/^\[(.*)\]$/\1/')"
  fi
  case "${bind}" in ''|0.0.0.0|::) bind=127.0.0.1 ;; esac
  served="$(diag_t openssl s_client -connect "${bind}:${port:-443}" ${host:+-servername "${host}"} </dev/null 2>/dev/null | openssl x509 2>/dev/null || true)"
  {
    echo "public host : ${host:-(not set)}"
    echo "--- the browser certificate (tls/cert.pem) ---"
    if [ -s "${tmp}" ]; then cert_facts < "${tmp}"; else echo "  (none readable)"; fi
    if [ -s "${tmp}" ] && [ -r "${GATE_DIR}/tls/key.pem" ]; then
      # Only the PUBLIC halves are compared (the key's content never leaves openssl).
      a="$(openssl x509 -in "${tmp}" -noout -pubkey 2>/dev/null | openssl pkey -pubin -outform der 2>/dev/null | sha256sum | cut -d' ' -f1)"
      b="$(openssl pkey -in "${GATE_DIR}/tls/key.pem" -pubout -outform der 2>/dev/null | sha256sum | cut -d' ' -f1)"
      if [ "${a}" = "${b}" ]; then echo "  key_match   : yes (tls/key.pem belongs to it)"; else echo "  key_match   : NO"; diag_finding tls "tls/key.pem does not belong to tls/cert.pem: nginx refuses to start with them. Install a matching pair: ${GATE_CMD} tls --cert <pem> --key <pem>"; fi
    fi
    echo
    echo "--- tls/ (names, modes, sizes) ---"
    if [ -d "${GATE_DIR}/tls" ]; then ( cd "${GATE_DIR}/tls" && find . -maxdepth 1 -type f -printf '%M %u:%g %6s %TY-%Tm-%Td %f\n' 2>/dev/null | sort -k5 ) || true; else echo "  (no tls/ directory)"; fi
    echo
    echo "--- the certificate served now ---"
    echo "  address     : ${bind}:${port:-443}${host:+ (SNI ${host})}"
    if [ -n "${served}" ]; then printf '%s\n' "${served}" | cert_facts; else echo "  (no TLS answer)"; fi
  } | diag_put certificate.txt
  if [ -s "${tmp}" ]; then
    days="$(cert_days_left "${tmp}")"
    if [ -n "${days}" ] && [ "${days}" -lt 0 ]; then diag_finding tls "The browser certificate (tls/cert.pem) has EXPIRED: browsers and phones refuse the gate. ${GATE_CMD} tls --cert <pem> --key <pem>"
    elif [ -n "${days}" ] && [ "${days}" -lt 30 ]; then diag_finding tls "The browser certificate expires in ${days} days: renew it (${GATE_CMD} tls --cert <pem> --key <pem>)."; fi
    if [ -n "${host}" ] && ! openssl x509 -in "${tmp}" -noout -checkhost "${host}" 2>/dev/null | grep -q 'does match'; then
      diag_finding tls "The browser certificate does not name ${host} (OKY_GATE_PUBLIC_HOST): browsers warn, and Web Push on phones fails."
    fi
    if [ -n "${served}" ]; then
      printf '%s\n' "${served}" > "${DIAG_TMP}/served.pem"
      [ "$(cert_sha "${DIAG_TMP}/served.pem")" = "$(cert_sha "${tmp}")" ] \
        || diag_finding tls "The gate serves another certificate than tls/cert.pem (tls/certificate.txt): nginx did not reload after a change. ${GATE_CMD} tls --rollback, or the tls command again."
    elif [ -n "${web}" ] && ct_running "${web}"; then
      diag_finding tls "Nothing answers TLS on ${bind}:${port:-443} on this host although gate-web runs: the published port (docker port ${web}) or a local firewall."
    fi
  fi
  return 0
}

_PROBE_PY='import socket, ssl, sys, hashlib, time
host, port = sys.argv[1], int(sys.argv[2])
try:
    addrs = sorted({a[4][0] for a in socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)})
    print("dns     : ok %s -> %s" % (host, " ".join(addrs)))
except Exception as exc:
    print("dns     : FAILED %s (%s)" % (host, exc)); sys.exit(0)
t = time.monotonic()
try:
    s = socket.create_connection((host, port), timeout=8)
    print("tcp     : ok %s:%d in %d ms (from %s)" % (host, port, (time.monotonic() - t) * 1000, s.getsockname()[0]))
except Exception as exc:
    print("tcp     : FAILED %s:%d (%s)" % (host, port, exc)); sys.exit(0)
if sys.argv[3] != "https":
    print("tls     : - (http://)"); sys.exit(0)
ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
try:
    w = ctx.wrap_socket(s, server_hostname=host)
    der = w.getpeercert(binary_form=True)
    print("tls     : ok %s %s" % (w.version(), w.cipher()[0]))
    print("peer_sha256: %s" % hashlib.sha256(der).hexdigest())
except Exception as exc:
    print("tls     : FAILED (%s)" % exc)'
sec_network() {
  local url host port scheme ag="${GATE_CT[gate-agent]:-}" web="${GATE_CT[gate-web]:-}" hsha csha pin hres cres
  {
    echo "--- listening (ss -ltnup) ---"
    if command -v ss >/dev/null 2>&1; then ss -ltnup 2>/dev/null || ss -ltn 2>/dev/null; else netstat -ltnup 2>/dev/null || echo "(no ss / netstat)"; fi
    if [ -n "${web}" ]; then echo; echo "--- docker port ${web} ---"; diag_t docker port "${web}" 2>/dev/null || true; fi
  } | diag_put listening.txt
  {
    echo "--- ip -brief addr ---"; ip -brief addr 2>/dev/null || true
    echo; echo "--- ip route ---"; ip route 2>/dev/null || true
    echo; echo "--- /etc/resolv.conf ---"; grep -vE '^[[:space:]]*(#|$)' /etc/resolv.conf 2>/dev/null || true
  } | diag_put addresses.txt
  url="$(setting OKY_GATE_CORE_URL)"
  if [ -z "${url}" ]; then
    diag_finding network "No core address is configured (OKY_GATE_CORE_URL neither in .env nor in the agent's environment): nothing to probe."
    return 0
  fi
  host="$(core_host "${url}")"; port="$(core_port "${url}")"; scheme="${url%%://*}"
  pin="$(cat "${DIAG_TMP}/pin" 2>/dev/null || true)"
  {
    echo "core        : ${url} → ${host} port ${port}"
    echo "pinned      : ${pin:-(none read)}"
    echo
    echo "=== from THIS HOST ==="
    local ip; ip="$(getent ahosts "${host}" 2>/dev/null | awk '{print $1}' | sort -u | paste -sd' ' -)"
    if [ -n "${ip}" ]; then echo "dns     : ok ${host} -> ${ip}"; else echo "dns     : FAILED ${host} (getent ahosts)"; fi
    if [ -n "${ip}" ]; then
      if diag_t timeout 8 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "${host}" "${port}" 2>/dev/null; then echo "tcp     : ok ${host}:${port}"; else echo "tcp     : FAILED ${host}:${port}"; fi
      if [ "${scheme}" = https ]; then
        local hs; hs="$(diag_t openssl s_client -connect "${host}:${port}" -servername "${host}" </dev/null 2>&1 || true)"
        printf '%s\n' "${hs}" | grep -m3 -E '^(New|Protocol|    Protocol|    Cipher|Verify return code)' | sed 's/^[[:space:]]*/tls     : /'
        printf '%s\n' "${hs}" | openssl x509 2>/dev/null > "${DIAG_TMP}/core-host.pem" || true
        [ -s "${DIAG_TMP}/core-host.pem" ] && echo "peer_sha256: $(cert_sha "${DIAG_TMP}/core-host.pem")"
        if [ -s "${DIAG_TMP}/core-host.pem" ]; then echo "--- the core's certificate as seen from this host ---"; cert_facts < "${DIAG_TMP}/core-host.pem"; fi
      fi
    fi
    echo
    echo "=== from the AGENT CONTAINER (the path the gate really uses) ==="
    if [ -n "${ag}" ] && ct_running "${ag}"; then
      diag_t docker exec "${ag}" python -c "${_PROBE_PY}" "${host}" "${port}" "${scheme}" 2>&1 || true
    else
      echo "(the agent is not running: not probed from inside)"
    fi
  } > "${DIAG_TMP}/reach.txt"
  diag_put reachability.txt < "${DIAG_TMP}/reach.txt"
  hres="$(sed -n '/=== from THIS HOST/,/=== from the AGENT/p' "${DIAG_TMP}/reach.txt")"
  cres="$(sed -n '/=== from the AGENT/,$p' "${DIAG_TMP}/reach.txt")"
  hsha="$(printf '%s\n' "${hres}" | sed -n 's/^peer_sha256: //p' | head -1)"
  csha="$(printf '%s\n' "${cres}" | sed -n 's/^peer_sha256: //p' | head -1)"
  if printf '%s\n' "${cres}" | grep -q 'FAILED'; then
    diag_finding network "The agent container does NOT reach the core (${url}): $(printf '%s\n' "${cres}" | grep -m1 FAILED | diag_scrub | cut -c1-200). Check DNS, the route and the firewall from this host to ${host}:${port} (outbound)."
  elif printf '%s\n' "${hres}" | grep -q 'FAILED' && printf '%s\n' "${cres}" | grep -q '^tcp *: ok'; then
    diag_finding network "From this host the core (${host}:${port}) is not reached ($(printf '%s\n' "${hres}" | grep -m1 FAILED | cut -c1-120)), but the agent container reaches it — the container's path is what the gate uses (a Docker-network name or a DNS server only the containers see)."
  fi
  if [ -n "${pin}" ]; then
    local sha
    for sha in "${csha}" "${hsha}"; do
      [ -n "${sha}" ] || continue
      [ "${sha}" = "${pin}" ] || diag_finding trust "The core presents a certificate (sha256 ${sha}) other than the pinned one (${pin}). If the core's certificate was replaced on purpose: ${GATE_CMD} --reset-trust. If not, find out who answers at ${host}:${port} first."
      break
    done
  fi
  return 0
}

sec_logs() {
  local svc ct flag cap_bytes=$(( MAX_LOG_MB * 1048576 ))
  for svc in gate-agent gate-web; do
    ct="${GATE_CT[${svc}]:-}"; [ -n "${ct}" ] || continue
    flag="${DIAG_TMP}/trimmed.${svc}"; rm -f "${flag}"
    diag_t docker logs --timestamps --since "${SINCE_MIN}m" "${ct}" 2>&1 | cap_lines "${cap_bytes}" "${flag}" | diag_put "${ct}.log"
    [ ! -f "${flag}" ] || diag_finding logs "The log of ${ct} in the window was larger than ${MAX_LOG_MB} MB: logs/${ct}.log holds its newest ${MAX_LOG_MB} MB (--max-size)."
    if [ ! -s "${DIAG_SECTION_DIR}/${ct}.log" ]; then
      diag_t docker logs --timestamps --tail 200 "${ct}" 2>&1 | cap_lines "${cap_bytes}" /dev/null | diag_put "${ct}.log"
      [ ! -s "${DIAG_SECTION_DIR}/${ct}.log" ] || diag_finding logs "No log line of ${ct} in the window (${SINCE}): its last 200 lines are included instead."
    fi
  done
  return 0
}

# ── --capture: tcpdump on the public port(s) (diagnose-capture.sh's handling: root or
# sudo -n, -Z the invoking account, -C/-W 1 size cap, the rotation suffix, packets counted).
CAPTURE_RAN=""; CAPTURE_PKTS=0; CAPTURE_PID=""; CAPTURE_SUDO=""
capture_alive() { [ -n "${CAPTURE_PID}" ] && [ -d "/proc/${CAPTURE_PID}" ]; }
capture_stop() { if capture_alive; then ${CAPTURE_SUDO} kill -INT "${CAPTURE_PID}" 2>/dev/null || true; wait "${CAPTURE_PID}" 2>/dev/null || true; fi; }
gate_capture() {
  local dir="${WORK}/capture" pcap ports=() p web="${GATE_CT[gate-web]:-}" filter rotated started ended
  mkdir -p "${dir}"; pcap="${dir}/capture.pcap"
  p="$(setting OKY_GATE_HTTPS_PORT)"; [ -z "${p}" ] || ports+=("${p}")
  if [ -n "${web}" ]; then
    while IFS= read -r p; do [ -n "${p}" ] && ports+=("${p}"); done < <(diag_t docker port "${web}" 2>/dev/null | sed -nE 's/^[0-9]+\/tcp -> .*:([0-9]+)$/\1/p')
  fi
  ports+=(8443)   # the container's own port: the bridge side of the same connections
  mapfile -t ports < <(printf '%s\n' "${ports[@]}" | awk '!seen[$0]++')
  filter="(tcp port $(printf '%s\n' "${ports[@]}" | paste -sd' ' - | sed 's/ / or tcp port /g')) or icmp"
  echo "→ capture: ${CAPTURE_SEC} s on all interfaces, filter: ${filter}"
  if ! command -v "${GATE_TCPDUMP}" >/dev/null 2>&1; then
    echo "✗ tcpdump is not installed on this host (sudo apt-get install -y tcpdump). The rest is collected."
    diag_finding capture "NO CAPTURE: tcpdump is not installed on this host (sudo apt-get install -y tcpdump)."
    return 0
  fi
  if [ "$(id -u)" -ne 0 ]; then
    if sudo -n true 2>/dev/null; then CAPTURE_SUDO="sudo -n"
    else
      echo "✗ Capturing needs root, and this account cannot sudo without a password: sudo ${SELF} --capture ${CAPTURE_SEC}"
      diag_finding capture "NO CAPTURE: capturing packets needs root. Re-run as root: sudo ${SELF} --capture ${CAPTURE_SEC}"
      return 0
    fi
  fi
  # shellcheck disable=SC2086  # CAPTURE_SUDO is "" or "sudo -n"
  ${CAPTURE_SUDO} "${GATE_TCPDUMP}" -i any -s 0 -Z "$(id -un)" -w "${pcap}" -C "${CAPTURE_MB}" -W 1 -U "${filter}" \
    > "${DIAG_TMP}/tcpdump.stderr" 2>&1 &
  CAPTURE_PID=$!
  sleep 1
  if ! capture_alive; then
    diag_finding capture "NO CAPTURE: tcpdump exited immediately ($(head -1 "${DIAG_TMP}/tcpdump.stderr" | diag_scrub | cut -c1-200))."
    CAPTURE_PID=""
  else
    CAPTURE_RAN=1
  fi
  started="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if [ -n "${CAPTURE_RAN}" ]; then
    trap 'capture_stop; echo; echo "Interrupted — collecting what we have."' INT TERM
    echo "  Capturing for ${CAPTURE_SEC} s. Reproduce the problem now (open the gate's page, sign in, pair the phone)."
    sleep "${CAPTURE_SEC}" || true
    capture_stop
    trap 'echo; echo "Interrupted — nothing was kept."; exit 130' INT TERM
  fi
  ended="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if [ -n "${CAPTURE_RAN}" ]; then
    if [ ! -f "${pcap}" ]; then
      rotated="$(find "${dir}" -maxdepth 1 -name 'capture.pcap*' | head -1)"
      [ -z "${rotated}" ] || ${CAPTURE_SUDO} mv "${rotated}" "${pcap}"
    fi
    if [ -f "${pcap}" ]; then
      ${CAPTURE_SUDO} chown "$(id -u):$(id -g)" "${pcap}" 2>/dev/null || true
      chmod 600 "${pcap}" 2>/dev/null || true
      CAPTURE_PKTS="$("${GATE_TCPDUMP}" -r "${pcap}" 2>/dev/null | wc -l | tr -d '[:space:]')"
    fi
    case "${CAPTURE_PKTS}" in ''|*[!0-9]*) CAPTURE_PKTS=0 ;; esac
    [ "${CAPTURE_PKTS}" -gt 0 ] || diag_finding EMPTY "The capture holds no packet: nothing reached the gate's port(s) ${ports[*]} in ${CAPTURE_SEC} s. Either the problem was not reproduced meanwhile, or the traffic never arrives here (DNS of the public name, a firewall or NAT in front of the gate)."
  fi
  DIAG_SECTION_DIR="${dir}"
  [ ! -s "${DIAG_TMP}/tcpdump.stderr" ] || diag_put tcpdump.stderr < "${DIAG_TMP}/tcpdump.stderr"
  {
    echo "window   : ${started} .. ${ended} (UTC)"
    echo "filter   : ${filter}"
    echo "captured : $([ -n "${CAPTURE_RAN}" ] && echo "yes, ${CAPTURE_PKTS} packet(s)" || echo "NO (see summary.txt)")"
    echo "size cap : ${CAPTURE_MB} MB"
  } | diag_put capture.txt
  rmdir "${dir}" 2>/dev/null || true
  return 0
}

# ── Collect ──────────────────────────────────────────────────────────────────
STAMP="$(date -u +%Y%m%d-%H%M%S)"
BUNDLE="oky-gate-diag-${STAMP}"
WORK="${OUT_DIR}/${BUNDLE}"
DIAG_TMP="$(mktemp -d)"
DIAG_DONE=""
gate_cleanup() { rm -rf "${DIAG_TMP}"; [ -n "${DIAG_DONE}" ] || rm -rf "${WORK}"; return 0; }
trap gate_cleanup EXIT
trap 'echo; echo "Interrupted — nothing was kept."; exit 130' INT TERM
mkdir -p "${WORK}"
DIAG_FINDINGS="${DIAG_TMP}/findings"; : > "${DIAG_FINDINGS}"

for s in gate-agent gate-web; do
  if c="$(gate_find "${s}")"; then GATE_CT[${s}]="${c}"; fi
done
echo "Oky-Gate diagnostic collector"
echo "  gate dir   : ${GATE_DIR} (compose project ${PROJECT})"
echo "  containers : gate-agent=${GATE_CT[gate-agent]:-none} gate-web=${GATE_CT[gate-web]:-none}"
echo "  window     : ${SINCE}"
[ -z "${CAPTURE_SEC}" ] || echo "  capture    : ${CAPTURE_SEC} s on the public port(s)"
echo

# The filter: diagnose-common.sh's rules + what THIS host knows (no api, no database here).
write_filters
learn_gate_secrets() {
  local line k v svc
  if [ -f "${ENV_FILE}" ]; then
    while IFS= read -r line || [ -n "${line}" ]; do
      line="${line%$'\r'}"; case "${line}" in ''|'#'*) continue ;; esac
      line="${line#export }"; k="${line%%=*}"; v="${line#*=}"
      [ "${k}" != "${line}" ] || continue
      v="${v#\"}"; v="${v%\"}"; v="${v#\'}"; v="${v%\'}"
      if is_secret_key "${k}"; then printf '%s\n' "${v}"; fi
      printf '%s\n' "${v}" | url_passwords
    done < "${ENV_FILE}" | diag_learn
  fi
  for svc in gate-agent gate-web; do
    [ -n "${GATE_CT[${svc}]:-}" ] || continue
    ct_env "${GATE_CT[${svc}]}" | while IFS= read -r line; do
      k="${line%%=*}"; v="${line#*=}"
      if is_secret_key "${k}"; then printf '%s\n' "${v}"; fi
      printf '%s\n' "${v}" | url_passwords
    done | diag_learn
  done
  # The join token (blanked once redeemed): from the file beside the installer, else the agent's mount.
  if [ -r "${GATE_DIR}/join/join.token" ]; then tr -d '\r\n' < "${GATE_DIR}/join/join.token" | diag_learn; echo | diag_learn
  elif [ -n "${GATE_CT[gate-agent]:-}" ]; then
    diag_t docker exec "${GATE_CT[gate-agent]}" sh -c 'cat "${OKY_GATE_JOIN_TOKEN_FILE:-/etc/oky-gate/join/join.token}" 2>/dev/null' 2>/dev/null \
      | tr -d '\r' | diag_learn
    echo | diag_learn
  fi
  diag_expand_secrets
}
learn_gate_secrets

DIAG_SECTION_DIR="${WORK}"
{
  echo "collected_at   : $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "window         : ${SINCE} (${SINCE_MIN} min)"
  echo "host           : $(hostname 2>/dev/null || echo unknown)"
  echo "role           : Oky-Gate (DMZ edge; no api, no database on this host)"
  echo "bundle_version : $(tr -d '[:space:]' < "${BUNDLE_ROOT}/VERSION" 2>/dev/null || echo '?') (bundle files)"
  echo "version_pin    : $(envv OKYOUIN_VERSION) (.env OKYOUIN_VERSION)"
  echo "project        : ${PROJECT}"
  echo "gate-agent     : ${GATE_CT[gate-agent]:-none}"
  echo "gate-web       : ${GATE_CT[gate-web]:-none}"
  echo "host_time      : $(date '+%Y-%m-%d %H:%M:%S %Z %z')"
  echo "docker         : $(hc_docker_version 2>/dev/null || true), compose $(hc_compose_version 2>/dev/null || true)"
} | diag_put environment.txt

[ -z "${CAPTURE_SEC}" ] || { gate_capture; echo; }

SECTIONS=(host containers gate config tls network logs)
declare -A DESC=([host]="OS, resources, clock, Docker" [containers]="the gate's containers: state, health, versions, clock"
  [gate]="the agent's state, the trust (pinned core certificate, identity)" [config]=".env and settings (secrets masked), compose, nginx -T"
  [tls]="the browser certificate, the one served" [network]="listening ports, routes, DNS, reachability of the core" [logs]="the containers' logs of the window")
for s in "${SECTIONS[@]}"; do
  echo "→ ${s}: ${DESC[${s}]}"
  DIAG_SECTION_DIR="${WORK}/${s}"; mkdir -p "${DIAG_SECTION_DIR}"
  rc=0
  ( set +e; "sec_${s}" ) 2> "${DIAG_TMP}/stderr.${s}" || rc=$?
  [ ! -s "${DIAG_TMP}/stderr.${s}" ] || diag_put errors.txt < "${DIAG_TMP}/stderr.${s}"
  [ "${rc}" -eq 0 ] || diag_finding "${s}" "The ${s} section stopped early (exit ${rc}); what it collected is kept, its errors are in ${s}/errors.txt."
  rmdir "${DIAG_SECTION_DIR}" 2>/dev/null || true
done

diag_final_check

# ── summary.txt ──────────────────────────────────────────────────────────────
describe() {
  case "$1" in
    environment.txt) echo "versions, containers, the window" ;;
    host/*) echo "the host: OS, resources, clock + NTP, Docker" ;;
    containers/*-clock.txt) echo "the container's clock against the host's" ;;
    containers/*) echo "state, health checks, restarts, image and version" ;;
    gate/status.txt) echo "the agent's status.json: state, message, versions, pins, last heartbeat" ;;
    gate/trust.txt) echo "trust: mode, pinned core certificate, this gate's identity certificate (facts only), state files (names)" ;;
    config/env.txt) echo ".env, secret values masked" ;;
    config/*-settings.txt) echo "the container's OKY_GATE_* settings (secret ones as set/length)" ;;
    config/nginx-T.txt) echo "gate-web's effective nginx configuration (nginx -T)" ;;
    config/*) echo "the gate's bundle files" ;;
    tls/*) echo "the browser certificate (file and served): facts, key match, files" ;;
    network/reachability.txt) echo "the core from this host and from the agent container: DNS, TCP, TLS, certificate vs pin" ;;
    network/*) echo "listening ports, addresses, routes, DNS" ;;
    logs/*) echo "the container's log of the window (host-filtered)" ;;
    capture/capture.pcap) echo "the RAW traffic of the capture (binary)" ;;
    capture/tcpdump.stderr) echo "the capture tool's own output: start line, packet counts, errors" ;;
    capture/*) echo "the capture: window, filter, packets" ;;
    */errors.txt) echo "what the section printed on errors" ;;
  esac
}
SUMMARY="${WORK}/summary.txt"
{
  echo "Oky-Gate diagnostic bundle"
  echo "=========================="
  echo
  echo "collected : $(date -u +%Y-%m-%dT%H:%M:%SZ) on $(hostname 2>/dev/null || echo unknown)"
  echo "version   : $(tr -d '[:space:]' < "${BUNDLE_ROOT}/VERSION" 2>/dev/null || echo unknown) (bundle), $(v="$(envv OKYOUIN_VERSION)"; echo "${v:-no}") (.env pin)"
  echo "window    : ${SINCE}"
  [ -z "${CAPTURE_SEC}" ] || echo "capture   : ${CAPTURE_SEC} s, $([ -n "${CAPTURE_RAN}" ] && echo "${CAPTURE_PKTS} packet(s)" || echo "not captured")"
  echo
  echo "Findings"
  echo "--------"
  if [ -s "${DIAG_FINDINGS}" ]; then
    while IFS=$'\t' read -r tag text; do
      printf '%s\n' "${text}" | fold -s -w 66 \
        | awk -v t="[${tag}]" 'NR == 1 { printf "  %-10s %s\n", t, $0; next } { print "             " $0 }'
    done < "${DIAG_FINDINGS}"
  else
    echo "  Nothing wrong noticed. The files below still tell support what this gate looks like."
  fi
  echo
  echo "Contents"
  echo "--------"
  ( cd "${WORK}" && find . -type f ! -name summary.txt | sed 's|^\./||' | sort ) | while IFS= read -r item; do
    d="$(describe "${item}")"
    if [ -n "${d}" ]; then echo "  ${item}  — ${d}"; else echo "  ${item}"; fi
  done
  echo
  echo "Note on secrets: this is a gate host — no api and no database run here, so the"
  echo "filter is THIS HOST'S ALONE (there is no database scrub, and none is needed: the"
  echo "gate stores no database secret). It masks every secret-named value of .env and of"
  echo "the gate containers' environments, passwords inside URLs and the join token, and"
  echo "the patterns (tokens, cookies, JWTs, Authorization headers, …): they read <MASKED>."
  echo "The gate's identity key, the browser certificate's key, the join token and its hash"
  echo "are never read into the archive. Usernames, IP addresses and host names are included."
  if [ -f "${WORK}/capture/capture.pcap" ]; then
    echo
    echo "Note on the capture: capture/capture.pcap is the RAW traffic as captured (binary:"
    echo "the text filters do not apply to it; a file in which a known secret value appears"
    echo "in clear is still left out). It is HTTPS, so the payloads are encrypted."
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
if [ -n "${CAPTURE_RAN}" ] && [ "${CAPTURE_PKTS}" -eq 0 ]; then
  echo "⚠  The capture holds no packet (see the finding above): reproduce the problem while it runs, then collect again."
fi
echo "Send this file to support."
exit 0
