# shellcheck shell=bash
# shellcheck disable=SC2016,SC2153,SC2034  # sh -c scripts expanded in the container; globals shared with diagnose.sh
# =============================================================================
# diagnose-capture.sh — the protocol mode of ./okyouin diagnose (sourced by diagnose.sh).
#
#   ./okyouin diagnose --protocol radius --device 192.0.2.41
#
# Start it, reproduce the problem, press Enter (or --duration SEC). Port of taranac
# deploy/dist/lib/diagnose.sh (its --protocol tacacs|radius|nac --device IP branch):
#   1. preflight: what the database says about the device / protocol (the api's diag
#      report of the subject), on screen, before anything is captured;
#   2. the ports the containers ACTUALLY listen on (read from the running container and
#      `docker port`, never from the documented defaults);
#   3. tcpdump on the HOST on `any` (the images carry no tcpdump; `any` sees the physical
#      interface AND the docker bridge: one copy = never reached the container), full
#      packets, -C/-W 1 size cap (--max-size, default 100 MB), -Z the invoking account;
#   4. the window [start, stop] then drives the rest of the collector: the containers'
#      logs of the protocol sliced to it (docker logs --since/--until), the facts of the
#      protocol's subject for it, the other sections as usual;
#   5. verdicts in plain words, an empty capture first: "[EMPTY] NOT WORTH SENDING".
#
# THE RAW CAPTURE (capture/capture.pcap) IS SHIPPED, as taranac ships it. It is binary: it
# does not pass diag_scrub (a filter of text would corrupt it), but it does pass the final
# check (a known secret value found in it in clear drops the file). RADIUS User-Password
# and MS-CHAP fields are inside, protected only by the shared secret, which is not in the
# archive; HTTPS payloads are encrypted. summary.txt says so.
#
# RADIUS: the capture is also DECODED inside the api (taranac diag decode): piped into
# `python -m app.scripts.diag decode --pcap -`, which checks every request and answer against
# the shared secrets the database holds and prints capture/decoded.txt (no secret, no
# credential value). Its `verdict <code>:` lines become the FIRST findings — a wrong shared
# secret ([KEY]) before anything else. A decode that fails is a finding; the capture still ships.
#
# Root: tcpdump needs it. Not root → `sudo -n` when that works, else (and when tcpdump is
# missing) the reason and the cure are printed and the rest is still collected over the
# same window — a capture-less archive is still an archive (taranac stops there instead).
# =============================================================================

CAPTURE_PROTOCOLS=(radius ldap kerberos oidc saml push agent)
# The api's diag subject of each protocol, and the services whose logs belong to it.
declare -A CAPTURE_SUBJECT=([radius]=radius [ldap]=ldap [kerberos]=kerberos [oidc]=oidc [saml]=saml
                            [push]=mfa [agent]=agents)
declare -A CAPTURE_LOG_SERVICES=([radius]="radius api winbind" [ldap]="api winbind" [kerberos]="web api winbind"
                                 [oidc]="web api" [saml]="web api" [push]="api stun web" [agent]="web api")
# What the api and winbind speak to a directory server: LDAP, LDAPS, Global Catalog (+TLS),
# Kerberos (krb_as.py, kpasswd), SMB and the RPC endpoint mapper (winbind), DNS (SRV lookups).
CAPTURE_LDAP_PORTS=(389 636 3268 3269 88 464 445 135 53)
CAPTURE_MB_DEFAULT=100
CAPTURE_SNAPLEN=0        # full packets (taranac): a truncated body is useless
CAPTURE_TCPDUMP="${OKYOUIN_DIAG_TCPDUMP:-tcpdump}"   # the tests point it at a missing name

capture_known() { local p; for p in "${CAPTURE_PROTOCOLS[@]}"; do [ "$p" = "$1" ] && return 0; done; return 1; }
# The protocols whose client speaks HTTPS to the console: the capture proves reachability and timing only.
capture_is_tls() { case "$1" in kerberos|oidc|saml|agent) return 0 ;; esac; return 1; }
# --device is the address of the other side; push alone works without one (STUN from any phone).
capture_needs_device() { [ "$1" != push ]; }

# taranac valid_ip: the octets are range-checked (10.0.0.999 would otherwise fail deep in tcpdump);
# a host name is refused on purpose — the daemons match clients by address.
capture_valid_ip() {
  local address="$1" part
  case "${address}" in
    *:*) printf '%s' "${address}" | grep -Eq '^[0-9a-fA-F:]+$' && return 0; return 1 ;;
  esac
  printf '%s' "${address}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
  local IFS=.
  for part in ${address}; do
    [ "$((10#${part}))" -le 255 ] 2>/dev/null || return 1
  done
  return 0
}

# <container> <tcp|udp> → the ports it listens on inside, loopback-only sockets left out
# (FreeRADIUS' status server, Docker's DNS), one per line. ss / netstat when the image has
# one (taranac), else /proc/net (the api image has neither).
capture_listen_ports() {
  local ct="$1" proto="$2" out
  out="$(diag_exec "${ct}" sh -c '(ss -lntu 2>/dev/null || netstat -lntu 2>/dev/null)' 2>/dev/null || true)"
  if printf '%s\n' "${out}" | grep -qiE "^${proto}"; then
    # netstat: Proto Recv-Q Send-Q Local …; ss: Netid State Recv-Q Send-Q Local …
    printf '%s\n' "${out}" | awk -v p="${proto}" 'tolower($1) ~ "^" p {
        a = ($2 ~ /^[0-9]+$/) ? $4 : $5
        if (a ~ /^127\./ || a ~ /^\[?::1\]?[:%]/ || a ~ /^\[?::ffff:127\./) next
        sub(/.*:/, "", a); if (a ~ /^[0-9]+$/) print a }'
  else
    diag_exec "${ct}" sh -c 'cat "/proc/net/$1" "/proc/net/${1}6" 2>/dev/null' sh "${proto}" 2>/dev/null \
      | awk -v p="${proto}" '
        function hex(s,   i, n) { n = 0; s = toupper(s)
          for (i = 1; i <= length(s); i++) n = n * 16 + index("0123456789ABCDEF", substr(s, i, 1)) - 1
          return n }
        $2 ~ /:/ && $1 ~ /:$/ {
          split($2, a, ":")
          if (p == "tcp" && $4 != "0A") next          # LISTEN
          if (p == "udp" && $4 != "07") next          # unconnected
          if (length(a[1]) == 8 && a[1] ~ /7F$/) next # 127.x.x.x (little endian)
          if (a[1] == "00000000000000000000000001000000") next   # ::1
          print hex(a[2]) }'
  fi
}
# <container> <tcp|udp> → its published ports, the container's number and the host's (an override
# can remap host 1820 → container 1812: one number on the wire, the other on the bridge after DNAT).
capture_published_ports() {
  diag_t docker port "$1" 2>/dev/null | awk -v p="/$2" 'index($1, p) {
      c = $1; sub(/\/.*/, "", c); print c; h = $NF; sub(/.*:/, "", h); print h }' | grep -E '^[0-9]+$'
}
capture_ports_of() {  # <container> <tcp|udp> → listening ∪ published, sorted, unique
  { capture_listen_ports "$1" "$2"; capture_published_ports "$1" "$2"; } | sort -un
}

# Preflight (taranac step 1): the api's report of the subject, before the capture — when the
# device is not configured, one query answers what an hour of packet trace would. On screen
# only (the window's report goes into facts/). Kept in DIAG_TMP/preflight (ldap ports).
capture_preflight() {
  local subject="${CAPTURE_SUBJECT[${PROTOCOL}]}" ct args=(--since 24h --format text)
  : > "${DIAG_TMP}/preflight"
  if ! ct="$(diag_running api)"; then
    echo "! The api container is not running — skipping the configuration check."
    echo "  The capture still works, but nothing verifies how ${DIAG_DEVICE:-the device} is set up."
    return 0
  fi
  [ -z "${DIAG_DEVICE}" ] || [ "${PROTOCOL}" = ldap ] || args+=(--device "${DIAG_DEVICE}")
  [ -z "${DIAG_APP}" ] || args+=(--app "${DIAG_APP}")
  echo "→ Checking what the database says (${subject}${DIAG_DEVICE:+, ${DIAG_DEVICE}})…"
  if DIAG_TIMEOUT="${DIAG_DB_TIMEOUT}" diag_t docker exec "${ct}" python -m app.scripts.diag "${subject}" "${args[@]}" \
       > "${DIAG_TMP}/preflight" 2>/dev/null; then
    if grep -q "^${subject} finding " "${DIAG_TMP}/preflight"; then
      grep "^${subject} finding " "${DIAG_TMP}/preflight" | sed -E \
        -e 's/^[a-z]+ finding (code=([^ ]*) )?//' -e 's/^text="(([^"\\]|\\.)*)".*/\1/' -e 's/^text=([^ ]*).*/\1/' \
        -e 's/\\"/"/g; s/\\\\/\\/g' | cut -c1-300 | diag_scrub | sed 's/^/  ! /'
    else
      echo "  nothing wrong noticed in the configuration"
    fi
  else
    echo "  ! The check failed — continuing with the capture anyway."
    : > "${DIAG_TMP}/preflight"
  fi
}
# The ports of the directory servers as configured (ldap_config servers=ldap[s]://host[:port],…).
capture_ldap_config_ports() {
  grep -E '^ldap ldap_config ' "${DIAG_TMP}/preflight" 2>/dev/null \
    | grep -oE 'ldaps?://[^ ,"]+' | awk '{
        s = $0; scheme = (s ~ /^ldaps:/) ? 636 : 389; sub(/^ldaps?:\/\//, "", s); sub(/\/.*/, "", s)
        if (match(s, /:[0-9]+$/)) print substr(s, RSTART + 1); else print scheme }'
}

# Decides CAPTURE_PORTS / CAPTURE_FILTER / CAPTURE_WHAT; 1 = nothing could listen (refused).
capture_plan() {
  local ct ports=() p ipf="" ip apis=() stun=()
  CAPTURE_PORTS=(); CAPTURE_FILTER=""; CAPTURE_WHAT=""
  [ -z "${DIAG_DEVICE}" ] || ipf="host ${DIAG_DEVICE} and "
  case "${PROTOCOL}" in
    radius)
      if ! ct="$(diag_running radius)"; then
        echo "✗ The radius container is not running." >&2
        echo "  Nothing would be captured, because nothing is listening. Start the stack first (./okyouin up)," >&2
        echo "  or collect the node's state without a capture: ./okyouin diagnose" >&2
        return 1
      fi
      mapfile -t ports < <(capture_ports_of "${ct}" udp)
      CAPTURE_WHAT="${ct} listens on (udp)"
      ;;
    ldap)
      if ! diag_running api >/dev/null && ! diag_running winbind >/dev/null; then
        echo "✗ Neither the api nor the winbind container is running: nothing talks to a directory." >&2
        echo "  Start the stack first (./okyouin up), or run ./okyouin diagnose without --protocol." >&2
        return 1
      fi
      mapfile -t ports < <({ printf '%s\n' "${CAPTURE_LDAP_PORTS[@]}"; capture_ldap_config_ports; } | sort -un)
      CAPTURE_WHAT="directory ports (configured + LDAP/GC/Kerberos/SMB/RPC/DNS)"
      ;;
    kerberos|oidc|saml|agent)
      if ! ct="$(diag_running web)"; then
        echo "✗ The web container (the console's HTTPS) is not running: no client could reach OkYouIn." >&2
        echo "  Start the stack first (./okyouin up), or run ./okyouin diagnose without --protocol." >&2
        return 1
      fi
      mapfile -t ports < <(capture_ports_of "${ct}" tcp)
      CAPTURE_WHAT="${ct} listens on (tcp)"
      ;;
    push)
      if ct="$(diag_running stun)"; then mapfile -t stun < <(capture_ports_of "${ct}" udp); fi
      if ct="$(diag_running api)"; then
        read -r -a apis <<< "$(diag_t docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "${ct}" 2>/dev/null)"
      fi
      if [ "${#stun[@]}" -eq 0 ] && [ "${#apis[@]}" -eq 0 ]; then
        echo "✗ Neither the stun nor the api container is running: no push traffic could flow." >&2
        echo "  Start the stack first (./okyouin up), or run ./okyouin diagnose without --protocol." >&2
        return 1
      fi
      CAPTURE_PORTS=("${stun[@]}")
      local parts=()
      if [ "${#stun[@]}" -gt 0 ]; then
        parts+=("(${ipf}(udp port $(printf '%s\n' "${stun[@]}" | paste -sd' ' - | sed 's/ / or udp port /g')))")
      fi
      for ip in "${apis[@]}"; do
        [ -n "${ip}" ] && parts+=("(host ${ip} and tcp port 443)")
      done
      CAPTURE_FILTER="$(printf '%s\n' "${parts[@]}" | paste -sd'|' - | sed 's/|/ or /g')"
      [ -z "${DIAG_DEVICE}" ] || CAPTURE_FILTER="(${CAPTURE_FILTER}) or (host ${DIAG_DEVICE} and icmp)"
      CAPTURE_WHAT="STUN (udp ${stun[*]:-none}) + the api's outgoing HTTPS (${apis[*]:-api not running})"
      return 0
      ;;
  esac
  [ "${#ports[@]}" -gt 0 ] && [ -n "${ports[0]}" ] || {
    echo "✗ ${ct:-the container} is running but is not listening on any port." >&2
    echo "  Its own log says why (it likely failed to load its configuration): ./okyouin logs" >&2
    return 1
  }
  CAPTURE_PORTS=("${ports[@]}")
  local plist; plist="port $(printf '%s\n' "${ports[@]}" | paste -sd' ' - | sed 's/ / or port /g')"
  # ICMP belongs in it (taranac): a "port unreachable" is how the other side says nothing listens.
  CAPTURE_FILTER="${ipf}((${plist}) or icmp)"
  # Kerberos: the api's own exchanges with a KDC (ad_password second opinion, krb_as.py) too.
  [ "${PROTOCOL}" != kerberos ] || CAPTURE_FILTER="(${CAPTURE_FILTER}) or port 88"
  return 0
}

# tcpdump present and root reachable? Sets CAPTURE_SUDO; 1 = no capture (message + finding).
capture_can_run() {
  CAPTURE_SUDO=""
  if ! command -v "${CAPTURE_TCPDUMP}" >/dev/null 2>&1; then
    local cure="install the 'tcpdump' package with this system's package manager"
    if command -v apt-get >/dev/null 2>&1; then cure="sudo apt-get install -y tcpdump"
    elif command -v dnf >/dev/null 2>&1; then cure="sudo dnf install -y tcpdump"
    elif command -v yum >/dev/null 2>&1; then cure="sudo yum install -y tcpdump"; fi
    echo "✗ tcpdump is not installed on this host — it is what captures the traffic:"
    echo "      ${cure}"
    echo "  The logs and the database facts of the window are still collected."
    diag_finding capture "NO CAPTURE: tcpdump is not installed on this host. Install it (${cure}) and collect again; this archive holds the window's logs and facts only."
    return 1
  fi
  if [ "$(id -u)" -ne 0 ]; then
    if sudo -n true 2>/dev/null; then
      CAPTURE_SUDO="sudo -n"
    else
      echo "✗ Capturing packets needs root, and this account cannot sudo without a password."
      echo "  Re-run as root:   sudo ./okyouin diagnose --protocol ${PROTOCOL}${DIAG_DEVICE:+ --device ${DIAG_DEVICE}}"
      echo "  The logs and the database facts of the window are still collected."
      diag_finding capture "NO CAPTURE: capturing packets needs root, and this account cannot sudo without a password. Re-run as root: sudo ./okyouin diagnose --protocol ${PROTOCOL}${DIAG_DEVICE:+ --device ${DIAG_DEVICE}}"
      return 1
    fi
  fi
  return 0
}

capture_alive() { [ -n "${CAPTURE_PID:-}" ] && [ -d "/proc/${CAPTURE_PID}" ]; }   # kill -0 fails on root's pid
capture_stop() {
  if capture_alive; then
    ${CAPTURE_SUDO} kill -INT "${CAPTURE_PID}" 2>/dev/null || true
    wait "${CAPTURE_PID}" 2>/dev/null || true
  fi
}

# The whole capture: plan, tcpdump, the window, the packet count. Sets CAPTURE_STARTED /
# CAPTURE_ENDED (UTC), CAPTURE_RAN (1 = tcpdump ran), CAPTURE_PKTS, CAPTURE_TRUNCATED.
# 1 = refused before anything was captured (the caller exits 1).
capture_run() {
  local dir="${WORK}/capture" pcap rotated size
  CAPTURE_RAN=""; CAPTURE_PKTS=0; CAPTURE_TRUNCATED=""; CAPTURE_PID=""
  capture_preflight
  echo
  capture_plan || return 1
  if [ "${#CAPTURE_PORTS[@]}" -gt 0 ]; then
    echo "→ ${CAPTURE_WHAT}: $(IFS=,; echo "${CAPTURE_PORTS[*]}")"
  else
    echo "→ ${CAPTURE_WHAT}"
  fi
  mkdir -p "${dir}"
  pcap="${dir}/capture.pcap"
  if capture_can_run; then
    echo
    echo "→ Capturing on all interfaces, filter: ${CAPTURE_FILTER}"
    # -Z: Debian/Ubuntu tcpdump drops to the 'tcpdump' user after opening the socket, which cannot
    # create the file in this account's directory (taranac). -C/-W 1: the size cap; -U: flushed per packet.
    # shellcheck disable=SC2086  # CAPTURE_SUDO is "" or "sudo -n"
    ${CAPTURE_SUDO} "${CAPTURE_TCPDUMP}" -i any -s "${CAPTURE_SNAPLEN}" -Z "$(id -un)" -w "${pcap}" \
      -C "${CAPTURE_MB}" -W 1 -U "${CAPTURE_FILTER}" > "${DIAG_TMP}/tcpdump.stderr" 2>&1 &
    CAPTURE_PID=$!
    sleep 1
    if ! capture_alive; then
      echo "✗ tcpdump exited immediately:"
      sed 's/^/    /' "${DIAG_TMP}/tcpdump.stderr" | diag_scrub
      diag_finding capture "NO CAPTURE: tcpdump exited immediately ($(head -1 "${DIAG_TMP}/tcpdump.stderr" | diag_scrub | cut -c1-200)); capture/tcpdump.stderr has its output."
      CAPTURE_PID=""
    else
      CAPTURE_RAN=1
    fi
  fi
  CAPTURE_STARTED="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  # Ctrl-C ends the capture, not the collection (taranac): what was captured is collected.
  trap 'capture_stop; echo; echo "Interrupted — collecting what we have."' INT TERM
  echo
  echo "════════════════════════════════════════════════════════════════"
  if [ -n "${CAPTURE_RAN}" ]; then
    echo "  Capturing. Reproduce the problem${DIAG_DEVICE:+ on ${DIAG_DEVICE}} now."
  else
    echo "  NOT capturing (see above). Reproduce the problem${DIAG_DEVICE:+ on ${DIAG_DEVICE}} now anyway:"
    echo "  the logs and facts of this window are collected."
  fi
  if [ -n "${CAPTURE_DURATION}" ]; then
    echo "  Stopping automatically in ${CAPTURE_DURATION}s."
    echo "════════════════════════════════════════════════════════════════"
    sleep "${CAPTURE_DURATION}" || true
  else
    echo "  Press Enter when you are done."
    echo "════════════════════════════════════════════════════════════════"
    read -r _ || true
  fi
  capture_stop
  trap 'echo; echo "Interrupted — nothing was kept."; exit 130' INT TERM
  CAPTURE_ENDED="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo
  echo "→ Capture window ${CAPTURE_STARTED} .. ${CAPTURE_ENDED}."

  # The file tcpdump really wrote (-C appends a rotation suffix), under its canonical name.
  if [ -n "${CAPTURE_RAN}" ]; then
    if [ ! -f "${pcap}" ]; then
      rotated="$(find "${dir}" -maxdepth 1 -name 'capture.pcap*' | head -1)"
      [ -z "${rotated}" ] || ${CAPTURE_SUDO} mv "${rotated}" "${pcap}"
    fi
    if [ -f "${pcap}" ]; then
      ${CAPTURE_SUDO} chown "$(id -u):$(id -g)" "${pcap}" 2>/dev/null || true
      chmod 600 "${pcap}" 2>/dev/null || true
      # Counted, not assumed: an empty capture is still a 24-byte file.
      CAPTURE_PKTS="$("${CAPTURE_TCPDUMP}" -r "${pcap}" 2>/dev/null | wc -l | tr -d '[:space:]')"
      size="$(stat -c %s "${pcap}" 2>/dev/null || echo 0)"
      # At the cap, -W 1 wraps: the tail survived, the beginning did not (-C counts 1,000,000 bytes).
      [ "$((size / 1000000))" -lt "${CAPTURE_MB}" ] || CAPTURE_TRUNCATED=1
    fi
    case "${CAPTURE_PKTS}" in ''|*[!0-9]*) CAPTURE_PKTS=0 ;; esac
  fi

  DIAG_SECTION_DIR="${dir}"
  [ ! -s "${DIAG_TMP}/tcpdump.stderr" ] || diag_put tcpdump.stderr < "${DIAG_TMP}/tcpdump.stderr"
  {
    echo "protocol       : ${PROTOCOL}"
    echo "device         : ${DIAG_DEVICE:-(any)}"
    echo "window         : ${CAPTURE_STARTED} .. ${CAPTURE_ENDED} (UTC)"
    echo "ports          : $(IFS=,; echo "${CAPTURE_PORTS[*]}") — ${CAPTURE_WHAT}"
    echo "filter         : ${CAPTURE_FILTER}"
    echo "captured       : $([ -n "${CAPTURE_RAN}" ] && echo "yes, ${CAPTURE_PKTS} packet(s)" || echo "NO (see summary.txt)")"
    echo "size cap       : ${CAPTURE_MB} MB (--max-size)${CAPTURE_TRUNCATED:+ — REACHED, the earliest packets were overwritten}"
    echo "tool           : $("${CAPTURE_TCPDUMP}" --version 2>&1 | head -1 || echo none)"
    echo "reply_route    : $([ -n "${DIAG_DEVICE}" ] && ip route get "${DIAG_DEVICE}" 2>/dev/null | head -1 | sed 's/[[:space:]]*$//' || echo -)"
    echo "logs of        : ${CAPTURE_LOG_SERVICES[${PROTOCOL}]} (sliced to the window)"
    echo "facts subject  : ${CAPTURE_SUBJECT[${PROTOCOL}]}"
  } | diag_put capture.txt
  DIAG_SECTION_DIR="${WORK}"
  return 0
}

# The file of one service's window log in the archive.
capture_log_file() { local ct; ct="$(diag_ct "$1")" || return 1; printf '%s' "${WORK}/logs/${ct}.log"; }
# Does a window log (not a 200-line tail) of these services name the device? (taranac LOG_NAMES_DEVICE:
# a literal with non-address boundaries, so 10.0.0.1 does not match 10.0.0.12.)
capture_logs_name_device() {
  local svc f re
  re="$(printf '%s' "${DIAG_DEVICE}" | sed 's/[.[\*^$()+?{}|]/\\&/g')"
  for svc in "$@"; do
    f="$(capture_log_file "${svc}")" || continue
    [ -f "${f}" ] || continue
    grep -qxF "${f##*/}" "${DIAG_TMP}/logs-tail-only" 2>/dev/null && continue
    grep -qE "(^|[^0-9A-Fa-f:.])${re}([^0-9A-Fa-f:]|\$)" "${f}" 2>/dev/null && return 0
  done
  return 1
}

# RADIUS: the capture through the api's decoder (taranac step 5: docker cp + diag decode; here
# stdin, so no copy is left in the container). Sets CAPTURE_DECODED=1 when capture/decoded.txt
# was written. Failure → a [decode] finding (DIAG_TMP/findings.decode, written first by
# capture_decode_findings); capture.pcap is shipped either way.
capture_decode() {
  local pcap="${WORK}/capture/capture.pcap" ct rc=0 why args
  local out="${DIAG_TMP}/decoded" err="${DIAG_TMP}/decode.stderr"
  CAPTURE_DECODED=""
  [ "${PROTOCOL}" = radius ] && [ -n "${CAPTURE_RAN}" ] && [ "${CAPTURE_PKTS}" -gt 0 ] && [ -f "${pcap}" ] || return 0
  if ! ct="$(diag_running api)"; then
    printf 'decode\t%s\n' "The capture was NOT decoded: the api container (it holds the shared secrets) is not running. capture/capture.pcap is in the archive." > "${DIAG_TMP}/findings.decode"
    return 0
  fi
  args=(--pcap - --ports "$(IFS=,; echo "${CAPTURE_PORTS[*]}")")
  [ -z "${DIAG_DEVICE}" ] || args+=(--device "${DIAG_DEVICE}")
  echo "→ Decoding the capture inside the api (the shared secrets stay there)…"
  DIAG_TIMEOUT="${DIAG_DB_TIMEOUT}" diag_t docker exec -i "${ct}" python -m app.scripts.diag decode "${args[@]}" \
    < "${pcap}" > "${out}" 2> "${err}" || rc=$?
  if [ "${rc}" -ne 0 ] || [ ! -s "${out}" ]; then
    case "${rc}" in
      124) why="it did not finish within ${DIAG_DB_TIMEOUT} s (OKYOUIN_DIAG_DB_TIMEOUT)" ;;
      *)   why="$(grep -m1 -E 'ERROR|Error|error|No module' "${err}" | diag_scrub | cut -c1-200)"
           why="exit ${rc}${why:+: ${why}}" ;;
    esac
    printf 'decode\t%s\n' "The capture was NOT decoded (${why}); capture/decode.stderr has the decoder's output. capture/capture.pcap is in the archive." > "${DIAG_TMP}/findings.decode"
    DIAG_SECTION_DIR="${WORK}/capture"; diag_put decode.stderr < "${err}"; DIAG_SECTION_DIR="${WORK}"
    return 0
  fi
  DIAG_SECTION_DIR="${WORK}/capture"; diag_put_facts decoded.txt < "${out}"; DIAG_SECTION_DIR="${WORK}"
  [ -f "${WORK}/capture/decoded.txt" ] && CAPTURE_DECODED=1
  return 0
}
# decoded.txt's `verdict <code>: <text>` → tab-separated findings, in the decoder's order
# (it prints the most important first); `answered` is no finding (it feeds the correlation).
capture_decode_findings() {
  local f="${WORK}/capture/decoded.txt"
  [ ! -s "${DIAG_TMP}/findings.decode" ] || cat "${DIAG_TMP}/findings.decode"
  [ -n "${CAPTURE_DECODED}" ] || return 0
  sed -nE 's/^verdict ([a-z_]+): (.*)$/\1\t\2/p' "${f}" | while IFS=$'\t' read -r code text; do
    case "${code}" in
      config_outdated)          printf 'STALE\t%s (capture/decoded.txt)\n' "${text}" ;;
      key_mismatch|other_entry) printf 'KEY\t%s (capture/decoded.txt)\n' "${text}" ;;
      decode_failed)            printf 'decode\t%s\n' "${text}" ;;
      unknown_client|message_authenticator|reply_mismatch|unanswered) printf '!\t%s (capture/decoded.txt)\n' "${text}" ;;
      retransmit|no_radius)     printf '?\t%s (capture/decoded.txt)\n' "${text}" ;;
      no_message_authenticator) printf 'note\t%s\n' "${text}" ;;
      answered) ;;
      *)                        printf 'decode\t%s (capture/decoded.txt)\n' "${text}" ;;
    esac
  done
  if ! grep -qE '^verdict (key_mismatch|other_entry|decode_failed):' "${f}"; then
    printf 'decode\t%s\n' "The RADIUS exchange is decoded into readable text, every request checked against the shared secret OkYouIn holds — see capture/decoded.txt."
  fi
}
# The addresses the decode saw the device's datagrams reach the daemon as (NAT on the way: decoded.txt
# "on the wire  : W reaches the daemon as A, B (NAT)"), the device's own address left out; at most 3.
capture_nat_addresses() {
  [ -n "${CAPTURE_DECODED}" ] || return 0
  sed -nE 's/^on the wire  : ([^ ]+) reaches the daemon as (.*) \(NAT\)$/\1 \2/p' "${WORK}/capture/decoded.txt" \
    | awk -v d="${DIAG_DEVICE}" '{ if (d != "" && $1 != d) next; for (i = 2; i <= NF; i++) { a = $i; sub(/,$/, "", a); print a } }' \
    | grep -vxF "${DIAG_DEVICE:-}" | awk '!seen[$0]++' | head -3 || true
}
# <address> → the journal rows (auth_log, acct_log, dropped) of the window under that address, from one more
# `diag radius --device <address>` call; its report goes to facts/radius-as-<address>.txt. Empty = no report.
capture_rows_under() {
  local addr="$1" ct raw="${DIAG_TMP}/facts.nat" n
  ct="$(diag_running api)" || return 0
  facts_call radius "${ct}" "${raw}" --since "${CAPTURE_STARTED}" --until "${CAPTURE_ENDED}" --format text \
    --device "${addr}" 2>> "${DIAG_TMP}/facts-nat.err" || return 0
  n="$(grep -cE '^radius (auth_log|acct_log|dropped) ' "${raw}")" || n=0
  DIAG_SECTION_DIR="${WORK}/facts"; diag_put_facts "radius-as-${addr//[.:]/_}.txt" < "${raw}"; DIAG_SECTION_DIR="${WORK}"
  rm -f "${raw}"
  printf '%s' "${n}"
}
# <facts file> <record kind regex> <key>… → "N<TAB>value1<TAB>value2…" per distinct combination of those keys'
# values in the facts' text records ("<subject> <kind> k=v k=\"quoted v\" …"), most frequent first.
capture_group_rows() {
  local file="$1" kinds="$2"; shift 2
  [ -f "${file}" ] || return 0
  awk -v kinds="${kinds}" -v keys="$*" '
    function val(line, key,   i, rest, out) {
      i = index(line, " " key "=")
      if (!i) return "-"
      rest = substr(line, i + length(key) + 2)
      if (substr(rest, 1, 1) == "\"") {
        out = ""; rest = substr(rest, 2)
        while (length(rest) > 0) {
          if (substr(rest, 1, 2) == "\\\"") { out = out "\""; rest = substr(rest, 3); continue }
          if (substr(rest, 1, 1) == "\"") break
          out = out substr(rest, 1, 1); rest = substr(rest, 2)
        }
        return out == "" ? "-" : out
      }
      sub(/ .*/, "", rest)
      return (rest == "" || rest == "null") ? "-" : rest
    }
    $2 ~ "^(" kinds ")$" {
      n = split(keys, k, " "); combo = ""
      for (j = 1; j <= n; j++) combo = combo (j > 1 ? "\t" : "") val($0, k[j])
      count[combo]++
    }
    END { for (c in count) printf "%d\t%s\n", count[c], c }
  ' "${file}" | sort -t$'\t' -k1,1nr -k2
}
# RADIUS: the journal rows of a facts report in one line — "sign-ins: reject at policy (deny) ×1 — 'Linux SSH';
# dropped: bad_secret (message_authenticator) ×1 — 'Linux SSH'; accounting: 2". Empty = no row.
capture_radius_story() {
  local file="$1" out="" txt line n a b c app
  txt=""
  while IFS=$'\t' read -r n a b c app; do
    [ -n "${n}" ] || continue
    line="${a}"; [ "${b}" = - ] || line="${line} at ${b}"; [ "${c}" = - ] || line="${line} (${c})"
    [ "${app}" = - ] || line="${line} — '${app}'"
    txt="${txt:+${txt}, }${line} ×${n}"
  done < <(capture_group_rows "${file}" auth_log outcome stage reason application_name)
  [ -z "${txt}" ] || out="sign-ins: ${txt}"
  txt=""
  while IFS=$'\t' read -r n a b app; do
    [ -n "${n}" ] || continue
    line="${a}"; [ "${b}" = - ] || line="${line} (${b})"
    [ "${app}" = - ] || line="${line} — '${app}'"
    txt="${txt:+${txt}, }${line} ×${n}"
  done < <(capture_group_rows "${file}" dropped reason kind application_name)
  [ -z "${txt}" ] || out="${out:+${out}; }dropped before processing: ${txt}"
  n="$(grep -cE '^radius acct_log ' "${file}" 2>/dev/null)" || n=0
  [ "${n}" -eq 0 ] || out="${out:+${out}; }accounting: ${n} row(s)"
  printf '%s' "${out}"
}
# A sign-in or accounting row in one of the reports (else only dropped packets: OkYouIn did not process it).
capture_journal_answered() { grep -qE '^radius (auth_log|acct_log) ' "$@" 2>/dev/null; }
# A journal row of the report without an application: the address (or NAS-Identifier) matched none.
capture_radius_unattributed() { grep -qE '^radius (auth_log|acct_log|dropped) .* application_id=null( |$)' "$1" 2>/dev/null; }
# HTTPS protocols: the sign-in journal rows of --device in the facts (sso_log / agent_log), in one line.
capture_sso_story() {
  local file="$1" txt="" n r why app line
  while IFS=$'\t' read -r n r why app; do
    [ -n "${n}" ] || continue
    line="${r}"; [ "${why}" = - ] || line="${line} (${why})"
    [ "${app}" = - ] || line="${line} — '${app}'"
    txt="${txt:+${txt}, }${line} ×${n}"
  done < <(capture_group_rows "${file}" 'sso_log|agent_log' result reason application_name)
  printf '%s' "${txt}"
}
capture_daemon_answered() { [ -n "${CAPTURE_DECODED}" ] && grep -q '^verdict answered:' "${WORK}/capture/decoded.txt"; }

# After the sections: the verdicts, in plain words (taranac step 6), written FIRST in summary.txt.
# Push: "<requests> <answers>" — UDP datagrams TO a STUN port (from --device when given) and FROM one
# (to --device), read from the capture's text form. A datagram crossing two interfaces counts twice.
capture_stun_counts() {
  local pcap="${WORK}/capture/capture.pcap"
  [ -f "${pcap}" ] || { echo "0 0"; return 0; }
  "${CAPTURE_TCPDUMP}" -nr "${pcap}" 2>/dev/null | LC_ALL=C awk -v ports="$(IFS=,; echo "${CAPTURE_PORTS[*]}")" -v dev="${DIAG_DEVICE}" '
    function split_ep(ep, r) { sub(/:$/, "", ep); r[1] = ep; sub(/\.[0-9]+$/, "", r[1]); r[2] = substr(ep, length(r[1]) + 2) }
    BEGIN { n = split(ports, p, ","); for (i = 1; i <= n; i++) stun[p[i]] = 1; q = 0; a = 0 }
    { for (i = 2; i < NF; i++) if ($i == ">") break
      if (i >= NF) next
      split_ep($(i - 1), s); split_ep($(i + 1), d)
      if ((d[2] in stun) && (dev == "" || s[1] == dev)) q++
      else if ((s[2] in stun) && (dev == "" || d[1] == dev)) a++ }
    END { print q, a }'
}

capture_verdicts() {
  local out="${DIAG_TMP}/findings.capture" ports subject facts rows=""
  capture_decode
  ports="$(IFS=,; echo "${CAPTURE_PORTS[*]}")"
  subject="${CAPTURE_SUBJECT[${PROTOCOL}]}"
  facts="${WORK}/facts/${subject}.txt"
  {
    capture_decode_findings
    if [ -n "${CAPTURE_RAN}" ] && [ "${CAPTURE_PKTS}" -eq 0 ]; then
      printf 'EMPTY\t%s\n' "NOT WORTH SENDING — no traffic${DIAG_DEVICE:+ from ${DIAG_DEVICE}} was captured at all. This archive cannot show what went wrong, because nothing arrived on ports ${ports:-of the filter} during the window: support's answer would be 'please collect it again'. Before re-running, check that: the problem was reproduced while the collector was running; ${DIAG_DEVICE:-the address} is the address the other side sends FROM (often a loopback or management interface, or a proxy / NAT in front); it points at THIS server on the port(s) above; no firewall or ACL on the path drops it."
    elif [ -n "${CAPTURE_RAN}" ]; then
      printf 'traffic\t%s\n' "${CAPTURE_PKTS} packets captured (capture/capture.pcap; a packet crossing the physical interface and the docker bridge shows twice — once only = it never reached the container)."
    fi
    if [ -n "${CAPTURE_TRUNCATED}" ]; then
      printf 'traffic\t%s\n' "The capture hit the ${CAPTURE_MB} MB cap and wrapped — the EARLIEST packets were overwritten. Re-run with a shorter window or a larger --max-size if the start of the exchange matters."
    fi
    if [ -n "${CAPTURE_RAN}" ] && [ "${CAPTURE_PKTS}" -gt 0 ] && capture_is_tls "${PROTOCOL}"; then
      printf 'note\t%s\n' "The ${PROTOCOL} exchange is HTTPS: the capture proves that ${DIAG_DEVICE} reached this server, on which port and when (TCP handshake, resets, retransmissions, TLS alerts) — not what was said. What was said is in logs/ and facts/."
      # The sign-in journal of the device (the api records the client's address as nginx forwards it).
      local sso_rows=0 story
      if [ -n "${DIAG_DEVICE}" ] && [ -f "${facts}" ]; then
        sso_rows="$(grep -cE "^${subject} (sso_log|agent_log) " "${facts}" 2>/dev/null)" || sso_rows=0
      fi
      if [ "${sso_rows}" -gt 0 ]; then
        story="$(capture_sso_story "${facts}")"
        if grep -E "^${subject} (sso_log|agent_log) " "${facts}" | grep -qvE ' result=(allow|ok|success)( |$)'; then
          printf '!\t%s\n' "OkYouIn refused or failed sign-ins of ${DIAG_DEVICE} in the window — ${sso_rows} journal row(s): ${story} (facts/${subject}.txt; the reason codes are the journal's)."
        else
          printf 'ok\t%s\n' "OkYouIn journalled ${sso_rows} sign-in(s) of ${DIAG_DEVICE} in the window: ${story} (facts/${subject}.txt)."
        fi
      elif [ -n "${DIAG_DEVICE}" ] && [ -f "$(capture_log_file web)" ] && ! capture_logs_name_device web api; then
        printf '?\t%s\n' "Traffic from ${DIAG_DEVICE} arrived, but no log line of the window (web, api) names that address. Usual causes: a proxy or NAT in front of OkYouIn (the console sees ITS address), or the connection ended before a request (TLS refused — see the certificate in tls/)."
      fi
    fi
    # Push: did the phone's STUN Binding requests reach the stun container, and did it answer? It answers
    # only a request carrying the USERNAME of a live push check (app/stun/server.py), drops every other.
    if [ "${PROTOCOL}" = push ] && [ -n "${CAPTURE_RAN}" ] && [ "${#CAPTURE_PORTS[@]}" -gt 0 ]; then
      local stun_q stun_a stun_ports
      read -r stun_q stun_a <<< "$(capture_stun_counts)"
      stun_ports="udp $(IFS=,; echo "${CAPTURE_PORTS[*]}")"
      if [ "${stun_q:-0}" -eq 0 ]; then
        printf '?\t%s\n' "No STUN request${DIAG_DEVICE:+ from ${DIAG_DEVICE}} reached ${stun_ports} in the window: the phone's live check never got here (a firewall / NAT on the way drops UDP, the phone never opened the check, or it sends from another address)."
      elif [ "${stun_a:-0}" -eq 0 ]; then
        printf '!\t%s\n' "STUN requests${DIAG_DEVICE:+ from ${DIAG_DEVICE}} reached ${stun_ports} (${stun_q} datagram(s)), the stun container answered none: it answers only a request of a live push check (the check had expired or was never opened — see logs/ of api and stun)."
      else
        printf 'ok\t%s\n' "STUN: ${stun_q} request datagram(s)${DIAG_DEVICE:+ from ${DIAG_DEVICE}} reached ${stun_ports}, the stun container answered ${stun_a} (capture/capture.pcap)."
      fi
    fi
    # LDAP: the directory's answers to the sign-ins of the window, as the api logged them (it logs every LDAP
    # login's result with the configuration). LDAPS and the Global Catalog over TLS are encrypted on the wire.
    if [ "${PROTOCOL}" = ldap ] && [ -n "${CAPTURE_RAN}" ] && [ "${CAPTURE_PKTS}" -gt 0 ]; then
      printf 'note\t%s\n' "LDAPS (636) and the Global Catalog over TLS (3269) are encrypted: the capture shows the connections to ${DIAG_DEVICE}, resets and timing, not what was asked. What was asked and answered is in logs/ (api, winbind) and facts/ldap.txt."
      local ldap_log ldap_story
      ldap_log="$(capture_log_file api)" || ldap_log=""
      if [ -n "${ldap_log}" ] && [ -f "${ldap_log}" ] && ! grep -qxF "${ldap_log##*/}" "${DIAG_TMP}/logs-tail-only" 2>/dev/null; then
        ldap_story="$(sed -nE "s/.*LDAP login for '[^']*' on config '([^']*)': ([^(:]{1,80}).*/\1: \2/p" "${ldap_log}" \
          | sed -E 's/ — .*//; s/[[:space:]]+$//' | sort | uniq -c | sort -rn | head -5 \
          | awk '{ n = $1; $1 = ""; sub(/^ /, ""); printf "%s%s ×%d", (NR > 1 ? ", " : ""), $0, n }')"
        if [ -n "${ldap_story}" ]; then
          local ldap_tag=ok
          printf '%s\n' "${ldap_story}" | tr ',' '\n' | grep -qvE ': ok ×[0-9]+$' && ldap_tag='!'
          printf '%s\t%s\n' "${ldap_tag}" "The directory's answers to the sign-ins of the window, as the api logged them (configuration: result) — ${ldap_story} (logs/${ldap_log##*/}: 'LDAP login for')."
        fi
      fi
    fi
    # RADIUS (taranac's correlation): traffic arrived — did OkYouIn react to it?
    if [ "${PROTOCOL}" = radius ] && [ -n "${CAPTURE_RAN}" ] && [ "${CAPTURE_PKTS}" -gt 0 ]; then
      if [ -f "${facts}" ]; then
        rows="$(grep -cE '^radius (auth_log|acct_log|dropped) ' "${facts}" 2>/dev/null)" || rows=0
      fi
      # Behind NAT the journal holds the address the daemon saw, not --device: ask for those too (D3 note).
      local nat_seen="" nat_hit="" nat_rows=0 addr n nat_files=() f story="" tag unattributed=""
      if [ -n "${rows}" ] && [ "${rows}" -eq 0 ]; then
        while IFS= read -r addr; do
          [ -n "${addr}" ] || continue
          nat_seen="${nat_seen:+${nat_seen} }${addr}"
          n="$(capture_rows_under "${addr}")"
          if [ -n "${n}" ] && [ "${n}" -gt 0 ]; then
            nat_hit="${nat_hit:+${nat_hit}, }${addr} (${n} row(s), facts/radius-as-${addr//[.:]/_}.txt)"
            nat_rows=$((nat_rows + n))
            nat_files+=("${WORK}/facts/radius-as-${addr//[.:]/_}.txt")
          fi
        done < <(capture_nat_addresses)
      fi
      if [ -n "${nat_hit}" ]; then
        # What the rows say (outcome, stage, reason, application), and whether one matched no application: only
        # then does the address matter (a NAS-Identifier-selected application does not care about it).
        for f in "${nat_files[@]}"; do
          story="${story:+${story} | }$(capture_radius_story "${f}")"
          ! capture_radius_unattributed "${f}" || unattributed=1
        done
        tag=ok; capture_journal_answered "${nat_files[@]}" || tag='!'
        printf '%s\t%s\n' "${tag}" "OkYouIn reacted, but not under ${DIAG_DEVICE}: ${nat_rows} journal row(s) of the window are under ${nat_hit} — the address the daemon sees this device as (NAT between the device and OkYouIn, see capture/decoded.txt 'reaches the daemon as'). The journal says: ${story}.${unattributed:+ A row matched no application: the application must hold the address the daemon sees (or select it by NAS-Identifier).} facts/radius.txt (for ${DIAG_DEVICE}) has no row."
      elif [ -z "${rows}" ]; then
        printf '?\t%s\n' "Traffic arrived, but whether OkYouIn recorded it is unknown: the database facts of the window are missing (see the [facts] finding)."
      elif [ "${rows}" -eq 0 ] && capture_daemon_answered; then
        # taranac: the decode holds the daemon's answers, so "dropped before processing" would be
        # wrong; what is missing is an OUTCOME — an exchange that started and never completed.
        printf '!\t%s\n' "${CAPTURE_PKTS} packets arrived and the daemon DID answer (capture/decoded.txt), but no journal row (sign-ins, accounting, dropped packets) was written for ${DIAG_DEVICE}${nat_seen:+ (nor for ${nat_seen}, the address the daemon sees it as)} in the window. The exchange started and never completed — the device stopped mid-conversation (an MFA challenge it did not answer), or the answers went to another address (NAT)."
      elif [ "${rows}" -eq 0 ] && ! capture_logs_name_device radius api; then
        printf '!\t%s\n' "${CAPTURE_PKTS} packets arrived from ${DIAG_DEVICE}, but OkYouIn recorded NOTHING for that address${nat_seen:+ (nor for ${nat_seen}, the address the decode saw it reach the daemon as)} — no journal row (sign-ins, accounting, dropped packets) and no log line naming it. Usual causes: the packets never reached the radius container (a firewall on this host: compare the copies in capture.pcap), they reach it from ANOTHER address (NAT between the device and OkYouIn), or the device sends a different protocol to this port."
        # The NAT case names itself: radiusd logs the address it saw ("from client X").
        local others f
        f="$(capture_log_file radius)" || f=""
        if [ -n "${f}" ] && [ -f "${f}" ]; then
          others="$(grep -oE 'from client [0-9A-Fa-f:.]+' "${f}" 2>/dev/null | awk '{ print $3 }' \
                    | grep -vxF "${DIAG_DEVICE}" | awk '!seen[$0]++' | head -5 | paste -sd' ' -)" || others=""
          [ -z "${others}" ] || printf '?\t%s\n' "In the window radiusd logged requests from: ${others}. If one of them is this device behind NAT, OkYouIn sees it under that address: collect again with --device <that address>, and configure the application for it."
        fi
      elif [ "${rows}" -eq 0 ]; then
        printf '!\t%s\n' "The logs name ${DIAG_DEVICE}, but no journal row (sign-ins, accounting, dropped packets) was written for it in the window. Look for the address in logs/ of radius and api: a database write that failed, or an exchange that never finished (the device gave up)."
      else
        tag=ok; capture_journal_answered "${facts}" || tag='!'
        printf '%s\t%s\n' "${tag}" "OkYouIn reacted: ${rows} journal row(s) of ${DIAG_DEVICE} in the window — $(capture_radius_story "${facts}") (facts/radius.txt: auth_log, acct_log, dropped)."
      fi
    fi
  } > "${out}"
  # The decode's STALE line says what the facts' config_outdated finding says: once is enough.
  if grep -q '^STALE' "${out}"; then
    grep -v '^radius	the daemon serves an outdated configuration' "${DIAG_FINDINGS}" > "${out}.rest" || true
    mv "${out}.rest" "${DIAG_FINDINGS}"
  fi
  # First in summary.txt: an empty capture is the one thing to read before anything else.
  cat "${out}" "${DIAG_FINDINGS}" > "${out}.all" && mv "${out}.all" "${DIAG_FINDINGS}"
}

# Which file is what (summary.txt Contents).
diag_describe "capture/capture.pcap"   "the raw traffic of the window (open in Wireshark); RADIUS credential fields inside, protected by the shared secret only"
diag_describe "capture/capture.txt"    "the capture: protocol, device, window, ports, filter, packet count, size cap"
diag_describe "capture/tcpdump.stderr" "the capture tool's own output: its start line, packet counts, errors if any"
diag_describe "capture/decoded.txt"    "the RADIUS exchange decoded inside the api: every packet, its attributes (no credential value), the shared-secret check, verdicts"
diag_describe "capture/decode.stderr"  "what the api's decoder printed when it failed"
